import 'package:http/http.dart' as http;

import 'library.dart';
import 'response.dart';

export 'library.dart';
export 'response.dart';

/// Client for the server that this page came from.
///
/// The browser adds the session cookie itself, and scripts cannot read it. So
/// nothing here holds, stores or sends a credential, and nothing may add an
/// `Authorization` header: the server refuses a request that has both.
class WebApi {
  /// [page] is the address of the page. Only its origin is used.
  WebApi(Uri page, this._http) : _origin = Uri.parse(page.origin);

  final Uri _origin;
  final http.Client _http;

  /// Called once, when the server no longer accepts the session.
  void Function()? onSignedOut;
  bool _signedOut = false;

  /// `GET /api/auth/session`: the id that the server knows this browser by.
  Future<String> session() async => (await _getJson(['auth', 'session']))['deviceId'] as String;

  /// `POST /api/auth/logout`. Only the server can delete the cookie, so after
  /// an error the browser may still be signed in.
  Future<void> logout() async {
    final response = await _send('POST', ['auth', 'logout']);
    if (response.statusCode != 204) decodeResponse(response);
  }

  Future<List<MediaRoot>> roots() async {
    final json = await _getJson(['roots']);
    return [for (final r in json['roots'] as List) MediaRoot.fromJson(r as Map<String, dynamic>)];
  }

  /// An empty [path] means the root.
  Future<Listing> entries(String rootId, {String path = ''}) async =>
      Listing.fromJson(await _getJson(['roots', rootId, 'entries'], query: path.isEmpty ? null : {'path': path}));

  /// What a `<video>` element opens. The cookie goes with its requests too.
  Uri contentUri(String fileId) => _uri(['files', fileId, 'content']);

  /// Whether the server can send the file now. A media element does not say
  /// why it failed, so this tells a missing file from an unsupported one.
  Future<bool> contentAvailable(String fileId) async =>
      (await _send('HEAD', ['files', fileId, 'content'])).statusCode == 200;

  Future<Map<String, dynamic>> _getJson(List<String> path, {Map<String, String>? query}) async =>
      decodeResponse(await _send('GET', path, query: query));

  Future<http.Response> _send(String method, List<String> path, {Map<String, String>? query}) async {
    final response = await http.Response.fromStream(await _http.send(http.Request(method, _uri(path, query: query))));
    if (response.statusCode != 401) return response;
    if (!_signedOut) {
      _signedOut = true;
      onSignedOut?.call();
    }
    throw const SessionExpiredException();
  }

  Uri _uri(List<String> path, {Map<String, String>? query}) =>
      _origin.replace(pathSegments: ['api', ...path], queryParameters: query);
}
