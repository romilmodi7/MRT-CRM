/// Change this one line if your CRM domain differs.
const String kHost = 'https://crm.mindrippletech.com';
const String kApi = '$kHost/api/mobile/';
const String kPcApi = '${kApi}pc/';

/// The workspace server (its own server, never stored in the CRM). Change this line to your new domain.
const String kCbHost = 'https://your-new-domain.com';
const String kCbApi = '$kCbHost/api/m/';

/// Every login name of the workspace ends with this mark (same as SPACE_USER_MARK on that server).
/// A login name with this mark goes straight to the workspace server and is never sent to the CRM.
const String kCbMark = '@cb';

/// GIF search (private chat only). Free key from https://developers.giphy.com  (Create an App > API). Paste it between the quotes.
/// Empty = the app asks your server instead (needs SC_GIF_KEY in the server .env).
const String kGiphyKey = 'GJtHSSKVP3rPmYh7Z73PtZhmouy0iZk1';
