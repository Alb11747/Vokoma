import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import 'api.dart';

/// A loopback HTTP proxy that lets the player stream file bytes across
/// access-token refreshes.
///
/// Why: mpv (through FFmpeg) reads `http-header-fields` once when it opens a
/// file and reuses those headers for every later range request, including
/// the ones a seek makes an hour into a stream. Access tokens live 15
/// minutes, so a header holding the real token would start failing with 401
/// mid-playback, and mpv has no way to swap headers on an open stream.
///
/// So the player opens `http://127.0.0.1:<port>/files/<fileId>` and sends a
/// random per-run secret in its `Authorization` header (still through mpv's
/// header option, never in the URL). For each request the proxy checks that
/// secret, then forwards it to the server with the *current* access token
/// (refreshing after a 401) and streams the response back. The real tokens
/// never reach mpv, and only file content routes are reachable through it.
class MediaProxy {
  MediaProxy._(this._api, this._server, this._secret, this._client, this._ends);

  final Api _api;
  final HttpServer _server;
  final String _secret;
  final HttpClient _client;

  /// Null unless the ends of the file are kept.
  final _FileEnds? _ends;

  /// The number of the player's requests. It reads one after the other, so a
  /// new one means that it no longer wants the last.
  int _requests = 0;

  /// Bytes of the file that the server has sent so far.
  int get received => _received;
  int _received = 0;

  /// Whether the last request to the server failed or its answer broke off.
  bool get broken => _broken;
  bool _broken = false;

  /// [keepEndsOf] is the file, with its size, if its beginning and its end should be
  /// kept in memory: the player reads both, and the beginning twice, before it
  /// can show a `.ts` file. The end is then loaded along with the beginning.
  /// [startsLater] is whether the player goes to another place right away.
  static Future<MediaProxy> start(Api api, {({String fileId, int size})? keepEndsOf, bool startsLater = false}) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final random = Random.secure();
    final secret = base64Url.encode(List.generate(32, (_) => random.nextInt(256)));
    final client = HttpClient()..autoUncompress = false;
    final proxy = MediaProxy._(api, server, secret, client, switch (keepEndsOf) {
      (:final fileId, :final size) when size > _FileEnds.tailBytes => _FileEnds(fileId, size, startsLater: startsLater),
      _ => null,
    });
    server.listen(proxy._handle);
    return proxy;
  }

  /// Where the player should open [fileId].
  Uri uriFor(String fileId) =>
      Uri(scheme: 'http', host: '127.0.0.1', port: _server.port, pathSegments: ['files', fileId]);

  /// Headers the player must send with every request to [uriFor].
  Map<String, String> get playerHeaders => {'Authorization': 'Bearer $_secret'};

  Future<void> close() async {
    await _server.close(force: true);
    _client.close(force: true);
  }

  static const _forwardedRequestHeaders = ['range', 'if-range'];
  static const _forwardedResponseHeaders = ['content-type', 'content-range', 'accept-ranges', 'last-modified', 'etag'];

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    try {
      final segments = request.uri.pathSegments;
      if (!_authorized(request.headers.value('authorization'))) {
        return _fail(response, HttpStatus.forbidden);
      }
      if ((request.method != 'GET' && request.method != 'HEAD') || segments.length != 2 || segments[0] != 'files') {
        return _fail(response, HttpStatus.notFound);
      }
      await _forward(request, segments[1]);
    } on SessionExpiredException {
      _fail(response, HttpStatus.unauthorized);
    } catch (error) {
      // The player sees a failed request and reports a playback error. The
      // cause (no network, server down) is not something the proxy can fix.
      debugPrint('MediaProxy: request failed: $error');
      _broken = true;
      _fail(response, HttpStatus.badGateway);
    }
  }

  Future<void> _forward(HttpRequest request, String fileId) async {
    final target = _api.contentUri(fileId);
    final number = ++_requests;
    final ends = request.method == 'GET' && request.headers.value('if-range') == null && fileId == _ends?.fileId
        ? _ends
        : null;
    final range = ends?.range(request.headers.value('range'));
    if (ends != null && range != null) {
      ends.tail ??= _loadTail(ends, target);
      if (await _forwardKept(request, target, ends, range, number)) return;
    }
    final upstream = await _open(request.method, target, {
      for (final name in _forwardedRequestHeaders) name: ?request.headers.value(name),
    });
    final sameFile = ends != null && range != null && ends.accepts(upstream, range.start, range.end);
    final fillsHead = sameFile && range.start == 0;

    // A proxy in front of the server answers while the server restarts.
    _broken = upstream.statusCode >= HttpStatus.internalServerError;
    final response = request.response
      ..statusCode = upstream.statusCode
      ..contentLength = upstream.contentLength;
    for (final name in _forwardedResponseHeaders) {
      final value = upstream.headers.value(name);
      if (value != null) response.headers.set(name, value);
    }
    try {
      // addStream applies backpressure, so the proxy never buffers more than
      // the player reads. When the player hangs up (it seeked or stopped),
      // addStream ends early and cancels its subscription to the upstream
      // response, which closes that connection, so the server stops sending
      // the rest of the file (covered by a test).
      await response.addStream(
        upstream
            .map((bytes) {
              _received += bytes.length;
              if (fillsHead && number == _requests) ends.addHead(bytes);
              return bytes;
            })
            .handleError((Object error, StackTrace stack) {
              _broken = true;
              Error.throwWithStackTrace(error, stack);
            }),
      );
      await response.close();
    } on Object {
      // The player is gone; there is no one left to report to.
    }
  }

  /// Answers from what is kept of the file, and with what follows the beginning.
  /// False if nothing of [range] is kept.
  Future<bool> _forwardKept(
    HttpRequest request,
    Uri target,
    _FileEnds ends,
    ({int start, int end}) range,
    int number,
  ) async {
    final kept = await ends.from(range.start);
    if (kept == null) return false;
    final (:start, :end) = range;
    final first = kept.length > end + 1 - start ? Uint8List.sublistView(kept, 0, end + 1 - start) : kept;
    final response = request.response
      ..statusCode = HttpStatus.partialContent
      ..contentLength = end + 1 - start
      ..headers.set(HttpHeaders.contentTypeHeader, 'application/octet-stream')
      ..headers.set(HttpHeaders.acceptRangesHeader, 'bytes')
      ..headers.set(HttpHeaders.etagHeader, ends.etag!)
      ..headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/${ends.size}');
    Stream<List<int>> body() async* {
      yield first;
      final next = start + first.length;
      if (next > end) return;
      // The player often leaves after the beginning. A request for more would
      // then be for nothing, and a slow storage has to answer it all the same.
      if (ends.startsLater) await Future<void>.delayed(const Duration(milliseconds: 300));
      if (number != _requests) return;
      try {
        final upstream = await _open('GET', target, {'range': 'bytes=$next-$end', 'if-range': ends.etag!});
        // The answer has begun, so all that is left for another file is to break it off.
        if (!ends.accepts(upstream, next, end)) {
          await upstream.listen(null).cancel();
          throw const HttpException('The file has changed');
        }
        _broken = false;
        await for (final bytes in upstream) {
          _received += bytes.length;
          yield bytes;
        }
      } catch (_) {
        _broken = true;
        rethrow;
      }
    }

    try {
      await response.addStream(body());
      await response.close();
    } on Object {
      // As in [_forward].
    }
    return true;
  }

  /// Null if it cannot be had. The player then asks for it as usual, so a
  /// failure here says nothing about the connection.
  Future<Uint8List?> _loadTail(_FileEnds ends, Uri target) async {
    try {
      final start = ends.tailStart, end = ends.size - 1;
      final upstream = await _open('GET', target, {'range': 'bytes=$start-$end'});
      if (!ends.accepts(upstream, start, end)) {
        // Not read: without ranges it could be the whole file.
        await upstream.listen(null).cancel();
        return null;
      }
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in upstream) {
        _received += chunk.length;
        bytes.add(chunk);
      }
      return bytes.length == end + 1 - start ? bytes.takeBytes() : null;
    } catch (error) {
      debugPrint('MediaProxy: could not load the end of the file: ${error.runtimeType}');
      return null;
    }
  }

  /// Sends a request with the current access token.
  Future<HttpClientResponse> _open(String method, Uri target, Map<String, String> headers) async {
    final token = await _api.accessToken();
    final response = await _send(method, target, headers, token);
    if (response.statusCode != HttpStatus.unauthorized) return response;
    await response.drain<void>();
    return _send(method, target, headers, await _api.accessTokenAfterRejection(token));
  }

  Future<HttpClientResponse> _send(String method, Uri target, Map<String, String> headers, String token) async {
    final request = await _client.openUrl(method, target);
    request.followRedirects = false;
    request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
    // The proxy does not forward Content-Encoding (autoUncompress is off so
    // byte ranges stay exact), so the body must arrive unencoded. HttpClient
    // asks for gzip by default.
    request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
    headers.forEach(request.headers.set);
    return request.close();
  }

  bool _authorized(String? header) {
    final expected = utf8.encode('Bearer $_secret');
    final actual = utf8.encode(header ?? '');
    if (actual.length != expected.length) return false;
    var diff = 0;
    for (var i = 0; i < expected.length; i++) {
      diff |= expected[i] ^ actual[i];
    }
    return diff == 0;
  }

  static void _fail(HttpResponse response, int status) {
    response
      ..statusCode = status
      ..contentLength = 0;
    // close() fails when the player already hung up; nothing is left to tell it.
    unawaited(response.close().then((_) {}, onError: (Object _) {}));
  }
}

/// The beginning and the end of one version of a file. Everything here comes
/// from answers with the same strong ETag and the size that was announced.
class _FileEnds {
  _FileEnds(this.fileId, this.size, {required this.startsLater});

  /// FFmpeg reads the last 250000 bytes for the duration.
  static const tailBytes = 256 * 1024;

  /// It needed a third of this to find the tracks.
  static const headBytes = 1024 * 1024;

  /// Nothing is kept of any other file, whatever its ETag says.
  final String fileId;
  final int size;
  final bool startsLater;
  int get tailStart => size - tailBytes;

  /// Null before the first answer.
  String? etag;
  bool _changed = false;
  final _head = BytesBuilder();
  Future<Uint8List?>? tail;

  /// The bytes that a Range header asks for, or null if it is none that the
  /// player sends.
  ({int start, int end})? range(String? header) {
    final match = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(header ?? '');
    final start = int.tryParse(match?[1] ?? '');
    if (start == null || start >= size) return null;
    final end = match![2]!.isEmpty ? size - 1 : int.tryParse(match[2]!) ?? -1;
    return end < start ? null : (start: start, end: end < size ? end : size - 1);
  }

  /// Whether [answer] has exactly these bytes of the same version. Any other
  /// version, or none that can be told apart, ends the use of what is kept.
  bool accepts(HttpClientResponse answer, int start, int end) {
    final tag = answer.headers.value('etag');
    // Errors say nothing about the file.
    if (answer.statusCode != HttpStatus.partialContent && answer.statusCode != HttpStatus.ok) return false;
    final same =
        tag != null &&
        tag.startsWith('"') &&
        tag == (etag ?? tag) &&
        answer.statusCode == HttpStatus.partialContent &&
        answer.contentLength == end + 1 - start &&
        answer.headers.value('content-range') == 'bytes $start-$end/$size';
    if (same) {
      etag = tag;
    } else {
      _changed = true;
    }
    return same && !_changed;
  }

  void addHead(List<int> bytes) {
    final room = headBytes - _head.length;
    if (room > 0) _head.add(bytes.length > room ? bytes.sublist(0, room) : bytes);
  }

  /// What is kept from [start] on without a gap, or null.
  Future<Uint8List?> from(int start) async {
    if (start >= tailStart) {
      final bytes = await tail;
      return bytes == null || _changed ? null : Uint8List.sublistView(bytes, start - tailStart);
    }
    if (_changed || etag == null) return null;
    if (start >= _head.length) return null;
    final head = _head.toBytes();
    return Uint8List.sublistView(head, start);
  }
}
