import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'library.dart';
import 'response.dart';
import 'sync_api.dart';

export 'library.dart';
export 'response.dart';

/// Client for the server that this page came from.
///
/// The browser adds the session cookie itself, and scripts cannot read it. So
/// nothing here holds, stores or sends a credential, and nothing may add an
/// `Authorization` header: the server refuses a request that has both.
class WebApi implements SyncApi {
  /// [page] is the address of the page. Only its origin is used.
  WebApi(Uri page, this._http) : _origin = Uri.parse(page.origin);

  final Uri _origin;
  final http.Client _http;

  /// Called once, when the server no longer accepts the session.
  void Function()? onSignedOut;
  bool _signedOut = false;

  /// `GET /api/auth/session`: the id that the server knows this browser by.
  Future<String> session() async {
    final id = (await _getJson(['auth', 'session']))['deviceId'] as String;
    if (id.isEmpty) throw const FormatException('Missing browser device.');
    if ((_deviceId ??= id) != id) _expired();
    return id;
  }

  // A different tab can replace the origin cookie. Never relabel this
  // tab's changes, or sign out a replacement session.
  String? _deviceId;

  @override
  Future<Map<String, dynamic>> sync(Map<String, Object?> Function() body, {required Duration timeout}) async =>
      decodeResponse(await _post(['sync'], timeout, body: body));

  Future<http.Response> _post(List<String> path, Duration timeout, {Map<String, Object?> Function()? body}) async {
    final id = _deviceId;
    if (_signedOut) throw const SessionExpiredException();
    if (id == null) throw StateError('Browser session not initialized.');
    final abort = Completer<void>();
    final request = http.AbortableRequest('POST', _uri(path), abortTrigger: abort.future);
    request.headers['X-Vokoma-Device'] = id;
    if (body != null) {
      request.headers['Content-Type'] = 'application/json';
      request.bodyBytes = utf8.encode(jsonEncode(body()));
    }
    return _send(request).timeout(
      timeout,
      onTimeout: () {
        abort.complete();
        throw TimeoutException('Browser request timed out.');
      },
    );
  }

  /// `POST /api/auth/logout`. Only the server can delete the cookie, so after
  /// an error the browser may still be signed in.
  Future<void> logout() async {
    final response = await _post(['auth', 'logout'], const Duration(seconds: 8));
    if (response.statusCode != 204) decodeResponse(response);
    _endSession();
  }

  Future<List<MediaRoot>> roots() async {
    final json = await _getJson(['roots']);
    offersConversion = json['conversion'] == true;
    offersSubtitles = json['subtitles'] == true;
    return [for (final r in json['roots'] as List) MediaRoot.fromJson(r as Map<String, dynamic>)];
  }

  /// What [details] is worth asking for, as of the last [roots].
  bool offersConversion = false;
  bool offersSubtitles = false;

  /// What the server knows about a file, with how it can help the browser play
  /// it and which subtitles it can extract, if asked for. Null if the file is
  /// not on its disk or cannot be read. Completing [abort] ends the request.
  Future<Map<String, dynamic>?> details(
    String fileId, {
    bool conversion = false,
    bool subtitles = false,
    required Future<void> abort,
  }) async {
    final uri = _uri(['files', fileId], query: {if (conversion) 'conversion': '1', if (subtitles) 'subtitles': '1'});
    final response = await _send(http.AbortableRequest('GET', uri, abortTrigger: abort));
    if (response.statusCode == 404 || response.statusCode == 422) return null;
    return decodeResponse(response);
  }

  /// How often and how long to wait when the server is busy. A video that was
  /// just closed still counts there for up to 30 s.
  static const _busyPause = Duration(seconds: 15);
  static const _busyPauses = 4;

  /// A subtitle track or, as [part] `fonts`, the fonts in a file. The first
  /// request for a file takes as long as the server needs to read all of it.
  /// Any other failure than a busy server is final: a new request would make
  /// the server read the whole file again.
  Future<http.Response> subtitles(
    String fileId, {
    required String revision,
    required String part,
    required Future<void> abort,
  }) async {
    final uri = _uri(['files', fileId, 'subtitles'], query: {'revision': revision, 'part': part});
    var aborted = false;
    unawaited(abort.then((_) => aborted = true));
    for (var pauses = 0; ; pauses++) {
      final response = await _send(http.AbortableRequest('GET', uri, abortTrigger: abort));
      if (response.statusCode == 200) return response;
      if (response.statusCode != 503 || pauses == _busyPauses) decodeResponse(response);
      final pause = Completer<void>();
      final timer = Timer(_busyPause, pause.complete);
      await Future.any([abort, pause.future]);
      timer.cancel();
      if (aborted) throw http.RequestAbortedException(uri);
    }
  }

  /// An empty [path] means the root.
  Future<Listing> entries(String rootId, {String path = ''}) async =>
      Listing.fromJson(await _getJson(['roots', rootId, 'entries'], query: path.isEmpty ? null : {'path': path}));

  /// What a `<video>` element opens. The cookie goes with its requests too.
  Uri contentUri(String fileId) => _uri(['files', fileId, 'content']);

  /// Whether the server can send the file now. A media element does not say
  /// why it failed, so this tells a missing file from an unsupported one.
  Future<bool> contentAvailable(String fileId) async {
    final status = (await _send(http.Request('HEAD', contentUri(fileId)))).statusCode;
    // A busy server says nothing about whether the file still exists.
    if (status == 429 || status >= 500 && status < 600) {
      throw http.ClientException('Media temporarily unavailable.');
    }
    return status == 200;
  }

  Future<Map<String, dynamic>> _getJson(List<String> path, {Map<String, String>? query}) async =>
      decodeResponse(await _send(http.Request('GET', _uri(path, query: query))));

  Future<http.Response> _send(http.BaseRequest request) async {
    if (_signedOut) throw const SessionExpiredException();
    final response = await http.Response.fromStream(await _http.send(request));
    if (_signedOut || response.statusCode == 401) _expired();
    return response;
  }

  void _endSession() {
    if (!_signedOut) {
      _signedOut = true;
      onSignedOut?.call();
    }
  }

  Never _expired() {
    _endSession();
    throw const SessionExpiredException();
  }

  Uri _uri(List<String> path, {Map<String, String>? query}) =>
      _origin.replace(pathSegments: ['api', ...path], queryParameters: query);
}
