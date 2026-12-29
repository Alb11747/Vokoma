import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:vokoma/api/token_store.dart';
import 'package:vokoma/sync/watch_state.dart';

/// A small in-process stand-in for the M0 server API (docs/milestones/M0.md),
/// enough to exercise the client: login, rotating refresh tokens, listings
/// and ranged file content. Tokens are opaque counters.
class FakeServer {
  FakeServer._(this._server) {
    _server.listen(_handle);
  }

  static const username = 'user';
  static const password = 'secret';

  static Future<FakeServer> start() async => FakeServer._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));

  final HttpServer _server;
  int accessTtlSeconds = 900;

  /// The bytes of file `f1`.
  Uint8List content = Uint8List.fromList(List.generate(256 * 1024, (i) => i % 251));

  /// The bytes of file `f2`, with the same ETag as `f1`.
  Uint8List? otherContent;

  /// The version of [content], sent as its ETag. Null like an older server.
  String? etag;

  final validAccess = <String>{};
  String? validRefresh;
  int refreshCalls = 0;
  int logoutCalls = 0;
  int _counter = 0;

  // Like the real server, a retry with the previous refresh token gets the same
  // new refresh token (and a new access token) until that one is used.
  String? _previousRefresh;

  /// Every request: method, full URI, Authorization, Accept-Encoding and Range.
  final requests = <({String method, Uri uri, String? auth, String? acceptEncoding, String? range})>[];

  /// Every sync request that arrived, with its body.
  final syncRequests = <Map<String, dynamic>>[];

  /// Answers sync requests with this status instead, like an older server
  /// (404) or a broken one.
  int? syncError;

  /// Runs after a sync request was used and before it is answered.
  Future<void> Function()? beforeSyncAnswer;

  /// The server's clock.
  int Function() clock = () => DateTime.now().millisecondsSinceEpoch;

  int syncPageSize = 200;

  /// State by item, with the change number. Like the real server, an item is
  /// sent complete, and only once it has state.
  final items = <String, ({int seq, WatchItem item})>{};
  final trackPrefs = <({int seq, Map<String, Object?> pref})>[];
  int _seq = 0;

  void put(WatchItem item) => items[item.itemId] = (seq: ++_seq, item: item);

  static WatchItem newItem(String id, {String kind = 'anime'}) => WatchItem(
    itemId: id,
    name: 'Video $id',
    place: MediaPlace('r1', 'Season 1', kind: kind),
    durationMs: 1440000,
  );

  /// Bodies of benchmark uploads received.
  final benchmarkUploads = <Map<String, dynamic>>[];

  /// Completes with the number of bytes written when a content response
  /// ends, early or not.
  final contentResponses = StreamController<({int written, bool complete})>.broadcast();

  /// Pause after each 4 KB content chunk, to model a slow network.
  Duration chunkDelay = Duration.zero;

  /// Delays each refresh response, to let parallel callers pile up.
  Duration refreshDelay = Duration.zero;

  Uri get uri => Uri(scheme: 'http', host: '127.0.0.1', port: _server.port);

  /// Makes every access token issued so far invalid, as after 15 minutes.
  void expireAccessTokens() => validAccess.clear();

  Future<void> close() async {
    await _server.close(force: true);
    await contentResponses.close();
  }

  Map<String, Object> _grant({String? refresh}) {
    final access = 'access-${++_counter}';
    refresh ??= 'refresh-${++_counter}';
    validAccess.add(access);
    validRefresh = refresh;
    return {'accessToken': access, 'expiresInSeconds': accessTtlSeconds, 'refreshToken': refresh, 'deviceId': 'dev-1'};
  }

  Future<void> _handle(HttpRequest request) async {
    final auth = request.headers.value('authorization');
    requests.add((
      method: request.method,
      uri: request.uri,
      auth: auth,
      acceptEncoding: request.headers.value('accept-encoding'),
      range: request.headers.value('range'),
    ));
    final path = request.uri.path;
    final res = request.response;

    if (path == '/api/server') return _json(res, 200, {'name': 'Test', 'version': '0.0.0', 'apiVersion': 1});

    if (path == '/api/auth/login' && request.method == 'POST') {
      final body = await _body(request);
      if (body['username'] != username || body['password'] != password) {
        return _error(res, 401, 'invalid_credentials');
      }
      return _json(res, 200, _grant());
    }

    if (path == '/api/auth/refresh' && request.method == 'POST') {
      refreshCalls++;
      final body = await _body(request);
      await Future<void>.delayed(refreshDelay);
      final presented = body['refreshToken'];
      if (presented == validRefresh && presented != null) {
        _previousRefresh = presented as String;
        return _json(res, 200, _grant());
      }
      // validRefresh is null once the device is revoked, which ends both.
      if (presented == _previousRefresh && validRefresh != null) {
        return _json(res, 200, _grant(refresh: validRefresh));
      }
      return _error(res, 401, 'invalid_token');
    }

    final token = auth != null && auth.startsWith('Bearer ') ? auth.substring(7) : null;
    if (token == null || !validAccess.contains(token)) return _error(res, 401, 'invalid_token');

    if (path == '/api/auth/logout' && request.method == 'POST') {
      logoutCalls++;
      validAccess.clear();
      validRefresh = null;
      res.statusCode = 204;
      return res.close();
    }

    if (path == '/api/roots') {
      return _json(res, 200, {
        'roots': [
          {'id': 'r1', 'name': 'Anime', 'kind': 'anime'},
        ],
      });
    }

    if (path == '/api/roots/r1/entries') {
      final folder = request.uri.queryParameters['path'] ?? '';
      if (folder.contains('..')) return _error(res, 400, 'unsafe_path');
      return _json(res, 200, {
        'path': folder,
        'entries': [
          {'name': 'Season 1', 'type': 'folder'},
          {
            'name': 'a.mkv',
            'type': 'file',
            'fileId': 'f1',
            'itemId': 'i1',
            'sizeBytes': content.length,
            'durationMs': 1440000,
          },
          {'name': 'b.ts', 'type': 'file', 'fileId': 'f2', 'itemId': 'i2', 'sizeBytes': 10},
        ],
      });
    }

    if (path == '/api/sync' && request.method == 'POST') {
      final body = await _body(request);
      syncRequests.add(body);
      if (syncError case final status?) return _error(res, status, 'fake');
      final answer = _sync(body);
      await beforeSyncAnswer?.call();
      return _json(res, 200, answer);
    }

    if (path == '/api/files/f1/chat') {
      return _json(res, 200, {
        'state': 'ready',
        'heatmap': [2],
      });
    }
    if (path == '/api/files/f1/chat/messages') {
      res.headers.contentType = ContentType.json;
      res.write('[{"positionMs":42}]');
      return res.close();
    }
    if (path == '/api/chat/images/7tv/wave') {
      res.add([1, 2, 3]);
      return res.close();
    }

    if (path == '/api/files/f1/content') return _content(request, content);
    if (path == '/api/files/f2/content') return _content(request, otherContent!);

    if (path == '/api/diagnostics/benchmark' && request.method == 'POST') {
      benchmarkUploads.add(await _body(request));
      return _json(res, 201, {'name': 'benchmark-1.jsonl'});
    }

    return _error(res, 404, 'not_found');
  }

  Map<String, Object?> _sync(Map<String, dynamic> body) {
    final offset = clock() - (body['deviceTime'] as int);
    final ignored = <Map<String, Object?>>[];
    for (final (index, change) in (body['changes'] as List).cast<Map<String, dynamic>>().indexed) {
      final at = change['at'] as int;
      if (change['type'] == 'trackPref') {
        trackPrefs.add((
          seq: ++_seq,
          pref: {'rootId': change['rootId'], 'folder': change['folder'], 'at': at + offset, 'choice': change['choice']},
        ));
        continue;
      }
      final id = change['itemId'] as String;
      if (id.startsWith('unknown')) {
        ignored.add({'index': index, 'reason': 'unknown_item'});
        continue;
      }
      final Change parsed = switch (change['type']) {
        'position' => PositionChange(at, change['positionMs'] as int, change['durationMs'] as int?),
        'range' => RangeChange(
          at,
          RangeKind.values.byName(change['kind'] as String),
          change['startMs'] as int,
          change['endMs'] as int,
        ),
        'markWatched' => MarkChange(at, watched: true),
        'markUnwatched' => MarkChange(at, watched: false),
        final type => throw StateError('$type'),
      };
      put(applyChanges(items[id]?.item ?? newItem(id), [parsed], clockOffset: offset));
    }
    final since = body['since'] as int;
    final rows = [
      for (final i in items.values)
        if (i.seq > since) (seq: i.seq, item: i.item, pref: null),
      for (final p in trackPrefs)
        if (p.seq > since) (seq: p.seq, item: null, pref: p.pref),
    ]..sort((a, b) => a.seq.compareTo(b.seq));
    final page = rows.take(syncPageSize).toList();
    return {
      'serverTime': clock(),
      'cursor': page.isEmpty ? since : page.last.seq,
      'more': rows.length > page.length,
      'items': [
        for (final row in page)
          if (row.item case final item?) itemJson(item),
      ],
      'trackPrefs': [for (final row in page) ?row.pref],
      'ignored': ignored,
    };
  }

  static Map<String, Object?> itemJson(WatchItem item) => {
    'itemId': item.itemId,
    'name': item.name,
    'rootId': item.place!.rootId,
    'folder': item.place!.folder,
    'kind': item.place!.kind,
    'file': item.file == null
        ? null
        : {'fileId': item.file!.fileId, 'name': item.file!.name, 'sizeBytes': item.file!.sizeBytes},
    'durationMs': item.durationMs,
    'position': item.position == null ? null : {'positionMs': item.position!.ms, 'at': item.position!.at},
    'watched': item.watched,
    'markedWatchedAt': item.markedWatchedAt,
    'markedUnwatchedAt': item.markedUnwatchedAt,
    'ranges': [for (final r in item.ranges) r.toJson()],
  };

  Future<void> _content(HttpRequest request, Uint8List content) async {
    final res = request.response;
    var start = 0, end = content.length - 1;
    final condition = request.headers.value('if-range');
    final range = condition != null && condition != etag
        ? null
        : RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(request.headers.value('range') ?? '');
    if (etag case final etag?) res.headers.set('etag', etag);
    res.headers.set('accept-ranges', 'bytes');
    res.headers.contentType = ContentType.binary;
    if (range != null) {
      start = int.parse(range[1]!);
      if (range[2]!.isNotEmpty) end = int.parse(range[2]!);
      res.statusCode = 206;
      res.headers.set('content-range', 'bytes $start-$end/${content.length}');
    }
    res.contentLength = end - start + 1;
    if (request.method == 'HEAD') return res.close();
    // The socket is closed after the body. Unannounced, the proxy could reuse
    // the closing connection, which failed a later request now and then.
    res.persistentConnection = false;
    // Write the body on the raw socket: in testing, HttpResponse.flush() never
    // reported a client that had hung up, and the hang-up test must see it.
    final socket = await res.detachSocket();
    var gone = false;
    socket.listen((_) {}, onDone: () => gone = true, onError: (Object _) => gone = true);
    var written = 0;
    try {
      for (var i = start; i <= end && !gone; i += 4096) {
        final chunk = content.sublist(i, i + 4096 > end + 1 ? end + 1 : i + 4096);
        socket.add(chunk);
        await socket.flush();
        written += chunk.length;
        // Yield so a hang-up is noticed even without a delay.
        await Future<void>.delayed(chunkDelay);
      }
      await socket.close();
    } on SocketException {
      gone = true;
    }
    contentResponses.add((written: written, complete: !gone && written == end - start + 1));
  }

  static Future<Map<String, dynamic>> _body(HttpRequest request) async =>
      jsonDecode(await utf8.decodeStream(request)) as Map<String, dynamic>;

  static Future<void> _json(HttpResponse res, int status, Object body) {
    res
      ..statusCode = status
      ..headers.contentType = ContentType.json
      ..write(jsonEncode(body));
    return res.close();
  }

  static Future<void> _error(HttpResponse res, int status, String code) => _json(res, status, {
    'error': {'code': code, 'message': 'fake $code'},
  });
}

class MemoryTokenStore implements TokenStore {
  StoredSession? session;
  int writes = 0;

  @override
  Future<StoredSession?> read() async => session;

  @override
  Future<void> write(StoredSession value) async {
    session = value;
    writes++;
  }

  @override
  Future<void> clear() async => session = null;
}
