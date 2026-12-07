import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http_parser/http_parser.dart';
import 'package:mime/mime.dart';

import 'config.dart';
import 'session.dart';
import 'widgets.dart' show AwayGuard;

/// A normal app identity. Dart's default ("Dart/3.x (dart:io)") is what server bot protection (Imunify360) blocks.
const String kAppUserAgent = 'Mozilla/5.0 (Linux; Android 14; SM-S938B) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0 Mobile Safari/537.36 MRTCRM/1.0';

/// One answer from the server: {status, data, msg} (+ the HTTP code).
class ApiRes {
  final int code;
  final Map<String, dynamic> json;
  final Map<String, String> headers;
  ApiRes(this.code, this.json, [this.headers = const {}]);

  factory ApiRes.offline() => ApiRes(0, {'status': false, 'msg': 'No internet connection. Please try again.'});

  factory ApiRes.from(http.Response r) {
    Map<String, dynamic> j = {};
    try {
      final d = jsonDecode(utf8.decode(r.bodyBytes));
      if (d is Map<String, dynamic>) j = d;
    } catch (_) {}
    return ApiRes(r.statusCode, j, r.headers);
  }

  bool get ok => json['status'] == true || json['ok'] == true;
  dynamic get data => json['data'];
  bool get needCode => json['needCode'] == true;
  bool get locked => json['locked'] == true;

  String get msg {
    if (code == 429) return 'The server is busy right now. Please wait a moment and try again.';
    final m = json['msg'];
    if (m is String && m.isNotEmpty) {
      return RegExp(r'/home/|/var/|/usr/|\.php|SQLSTATE|vendor/|storage/|Stack trace', caseSensitive: false).hasMatch(m) ? 'The server had a problem. Please try again in a moment.' : m;
    }
    final e = json['errors'];
    if (e is Map && e.isNotEmpty) {
      final f = e.values.first;
      if (f is List && f.isNotEmpty) return f.first.toString();
    }
    final er = json['error'];
    if (er is String && er.isNotEmpty) return er == 'no_file' ? 'The file could not be read. Please try again.' : 'Could not complete this. Please try again.';
    final mm = json['message'];
    // a raw server error (file paths, SQL, exception names) must never be shown to the user
    if (mm is String && mm.isNotEmpty && !RegExp(r'[\\/]|\.php|SQLSTATE|Exception|vendor|Stack trace|Call to|Undefined', caseSensitive: false).hasMatch(mm)) return mm;
    if (code >= 500) return 'The server had a problem. Please try again in a moment.';
    return code == 0 ? 'No internet connection. Please try again.' : 'Something went wrong. Please try again.';
  }
}

String mimeOf(String path) => lookupMimeType(path) ?? 'application/octet-stream';

/// Employee chat / CRM API (Bearer login).
class Api {
  static void Function()? onUnauthorized;

  /// for downloads done elsewhere (stickers)
  static Map<String, String> headers() => _h(json: false);

  static Map<String, String> _h({bool json = true}) {
    final t = Session.token;
    return {
      'Accept': 'application/json', 'User-Agent': kAppUserAgent,
      if (json) 'Content-Type': 'application/json',
      if (t != null) 'Authorization': 'Bearer $t',
    };
  }

  static Future<ApiRes> _run(Future<http.Response> Function() f, {int secs = 40}) async {
    try {
      final r = await f().timeout(Duration(seconds: secs));
      var res = ApiRes.from(r);
      if (res.code == 401 && !res.needCode && Session.token != null) {
        // One "401" can be a server hiccup (the app was just resumed, a cache reset ...). Ask again twice before ever logging out,
        // so a person who logged in once stays logged in.
        for (var i = 0; i < 2 && res.code == 401; i++) {
          await Future.delayed(Duration(seconds: 2));
          res = ApiRes.from(await f().timeout(Duration(seconds: secs)));
        }
        if (res.code == 401 && Session.token != null) onUnauthorized?.call();
      }
      return res;
    } catch (_) {
      return ApiRes.offline();
    }
  }

  static Future<ApiRes> get(String path) => _run(() => http.get(Uri.parse(kApi + path), headers: _h()));

  static Future<ApiRes> post(String path, [Map<String, dynamic>? body]) =>
      _run(() => http.post(Uri.parse(kApi + path), headers: _h(), body: jsonEncode(body ?? {})));

  /// Login has no token yet.
  static Future<ApiRes> login(String user, String pass, String? code) => _run(() => http.post(
        Uri.parse('${kApi}login'),
        headers: {'Accept': 'application/json', 'User-Agent': kAppUserAgent, 'Content-Type': 'application/json'},
        body: jsonEncode({'username': user, 'password': pass, if (code != null && code.isNotEmpty) 'code': code, 'device': 'Android app'}),
      ));

  /// Files are streamed from disk (never loaded into memory).
  static Future<ApiRes> upload(String path, Map<String, String> fields, List<File> files, {String field = 'files[]'}) async {
    try {
      final req = http.MultipartRequest('POST', Uri.parse(kApi + path));
      req.headers.addAll(_h(json: false));
      req.fields.addAll(fields);
      for (final f in files) {
        req.files.add(await http.MultipartFile.fromPath(field, f.path, contentType: MediaType.parse(mimeOf(f.path))));
      }
      final s = await req.send().timeout(Duration(minutes: 8));
      final res = ApiRes.from(await http.Response.fromStream(s));
      if (res.code == 401 && Session.token != null) onUnauthorized?.call();
      return res;
    } catch (_) {
      return ApiRes.offline();
    }
  }

  static Future<Uint8List?> bytes(String path) async {
    try {
      final r = await http.get(Uri.parse(kApi + path), headers: _h(json: false)).timeout(Duration(seconds: 60));
      return r.statusCode == 200 ? r.bodyBytes : null;
    } catch (_) {
      return null;
    }
  }
}

/// Private chat API. Owner = token in memory only (unlocked with the PIN). Guest = room login kept until sign out.
class PcApi {
  static String? token;
  static bool owner = false;
  static int roomId = 0;
  static void Function(String why)? onLocked;

  /// Which server the private side talks to: the Desk (through the CRM) or the workspace server (kCbApi, direct).
  static String base = kPcApi;
  static bool get cb => base == kCbApi;
  static void useDesk() => base = kPcApi;
  static void useCobalt() => base = kCbApi;

  /// A workspace login name (it ends with the mark): it must never be sent to the CRM.
  static bool isCbName(String u) => u.trim().toLowerCase().endsWith(kCbMark.toLowerCase());

  /// Workspace owner sign-in. First time on a phone: username + password + PIN. Remembered phone: slip + PIN.
  /// Returns null when it worked, else the error text.
  static Future<String?> cbLogin({String? username, String? password, String? slip, required String pin, bool remember = true}) async {
    useCobalt();
    final r = await _run(() => http.post(
          _u('login'),
          headers: {'Accept': 'application/json', 'User-Agent': kAppUserAgent, 'Content-Type': 'application/json'},
          body: jsonEncode(slip != null ? {'slip': slip, 'pin': pin} : {'username': username, 'password': password, 'pin': pin, 'remember': remember}),
        ));
    if (r.ok && r.data is Map && (r.data as Map)['token'] != null) {
      token = (r.data as Map)['token'].toString();
      owner = true;
      final s = (r.data as Map)['slip'];
      if (s is String && s.isNotEmpty) {
        await Session.setString('cb_slip', s);
      } else if (slip == null) {
        await Session.remove('cb_slip');
      }
      return null;
    }
    if (slip != null && r.code == 401) await Session.remove('cb_slip');   // signed out / password changed: ask again
    return r.msg.isEmpty ? 'Could not sign in.' : r.msg;
  }

  /// A remembered workspace phone may hear and answer calls without the PIN (no messages). true = it worked.
  static Future<bool> cbWake() async {
    final slip = Session.getString('cb_slip');
    if (slip == null || slip.isEmpty) return false;
    final old = base;
    useCobalt();
    final r = await _run(() => http.post(
          _u('wake'),
          headers: {'Accept': 'application/json', 'User-Agent': kAppUserAgent, 'Content-Type': 'application/json'},
          body: jsonEncode({'slip': slip}),
        ));
    if (r.ok && r.data is Map && (r.data as Map)['token'] != null) {
      token = (r.data as Map)['token'].toString();
      owner = true;
      return true;
    }
    base = old;
    if (r.code == 401) await Session.remove('cb_slip');
    return false;
  }

  static void useOwner(String t) {
    token = t;
    owner = true;
  }

  /// false = the owner's secret key has not been made yet (told by the unlock answer)
  static bool hasKey = true;

  /// Owner's secret key (after the PIN): gives a token that carries this phone's key slip.
  /// [slip] = the one kept from an earlier "Remember on this phone". Returns null when it worked, else the error text.
  static Future<String?> useKey({String? key, String? slip, bool remember = false}) async {
    final r = await post('key', slip != null ? {'slip': slip} : {'key': key, 'remember': remember});
    if (r.ok && r.data is Map && (r.data as Map)['token'] != null) {
      token = (r.data as Map)['token'].toString();
      owner = true;
      hasKey = true;
      final s = (r.data as Map)['slip'];
      if (s is String && s.isNotEmpty) await Session.setString('pc_slip', s);
      return null;
    }
    if (slip != null && r.code != 0) await Session.remove('pc_slip');   // expired / key changed: ask for the key again
    return r.msg;
  }

  static void useGuest(String t) {
    token = t;
    owner = false;
  }

  static void forget() {
    token = null;
    owner = false;
    roomId = 0;
    base = kPcApi;
  }

  /// Path of a room endpoint for the current person.
  static String room(String p) => owner ? 'rooms/$roomId/api/$p' : 'room/api/$p';

  static Map<String, String> _h({bool json = true}) => {
        'Accept': 'application/json', 'User-Agent': kAppUserAgent,
        if (json) 'Content-Type': 'application/json',
        if (token != null) 'X-PC-Token': token!,
        if (owner && AwayGuard.keepOpen) 'X-PC-Keep': '1',
      };

  static ApiRes _handle(http.Response r) {
    final res = ApiRes.from(r);
    final t = res.headers['x-pc-token'];
    if (t != null && owner) token = t;
    if (res.code == 401 && res.locked) onLocked?.call(res.msg);
    return res;
  }

  static Future<ApiRes> _run(Future<http.Response> Function() f, {int secs = 40}) async {
    try {
      return _handle(await f().timeout(Duration(seconds: secs)));
    } catch (_) {
      return ApiRes.offline();
    }
  }

  static Uri _u(String path, [Map<String, String>? q]) => Uri.parse(base + path).replace(queryParameters: q);

  /// for downloads done elsewhere (stickers)
  static Uri uri(String path) => _u(path);
  static Map<String, String> headers() => _h(json: false);

  static Future<ApiRes> get(String path, [Map<String, String>? q]) => _run(() => http.get(_u(path, q), headers: _h()));

  static Future<ApiRes> post(String path, [Map<String, dynamic>? body]) =>
      _run(() => http.post(_u(path), headers: _h(), body: jsonEncode(body ?? {})));

  static Future<ApiRes> delete(String path, [Map<String, dynamic>? body]) =>
      _run(() => http.delete(_u(path), headers: _h(), body: jsonEncode(body ?? {})));

  /// Public: no token yet. A workspace name (with the mark) goes to the workspace server, any other name to the CRM.
  static Future<ApiRes> roomLogin(String user, String pass) {
    if (isCbName(user)) {
      useCobalt();
    } else {
      useDesk();
    }
    return _roomLogin(user, pass);
  }

  static Future<ApiRes> _roomLogin(String user, String pass) => _run(() => http.post(
        _u('room-login'),
        headers: {'Accept': 'application/json', 'User-Agent': kAppUserAgent, 'Content-Type': 'application/json'},
        body: jsonEncode({'username': user, 'password': pass}),
      ));

  /// Needs the employee Bearer login (admin 3) + the PIN / master password.
  static Future<ApiRes> unlock(String q) => _run(() => http.post(
        Uri.parse('${kPcApi}unlock'),   // always the CRM (it answers which side the PIN opens)
        headers: Api._h(),
        body: jsonEncode({'q': q}),
      ));

  static Future<ApiRes> upload(String path, Map<String, String> fields, List<File> files, {String field = 'file'}) async {
    try {
      final req = http.MultipartRequest('POST', _u(path));
      req.headers.addAll(_h(json: false));
      req.fields.addAll(fields);
      for (final f in files) {
        req.files.add(await http.MultipartFile.fromPath(field, f.path, contentType: MediaType.parse(mimeOf(f.path))));
      }
      final s = await req.send().timeout(Duration(minutes: 10));
      return _handle(await http.Response.fromStream(s));
    } catch (_) {
      return ApiRes.offline();
    }
  }

  static Future<Uint8List?> bytes(String path, [Map<String, String>? q]) async {
    try {
      final r = await http.get(_u(path, q), headers: _h(json: false)).timeout(Duration(minutes: 3));
      if (r.statusCode == 200) {
        final t = r.headers['x-pc-token'];
        if (t != null && owner) token = t;
        return r.bodyBytes;
      }
      if (r.statusCode == 401) onLocked?.call('Locked');
      return null;
    } catch (_) {
      return null;
    }
  }
}
