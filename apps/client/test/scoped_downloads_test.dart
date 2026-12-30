import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vokoma/api/api.dart';
import 'package:vokoma/api/token_store.dart';
import 'package:vokoma/features/downloads/downloads.dart';
import 'package:vokoma/sync/watch_state.dart';
import 'package:vokoma/sync/native_watch_store.dart';

import 'fake_server.dart';

void main() {
  final messenger = TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  final server = Uri.https('media.example');
  late WatchStore store;
  late Downloads downloads;
  late Api api;
  late Json scope;
  late List<Json> candidates;
  late List<Json> calls;
  late http.Response Function(Uri) respond;
  http.Response json(Json body) => http.Response(jsonEncode(body), 200, headers: {'content-type': 'application/json'});
  http.Response page(List<Json> files, [String? next]) =>
      json({'scope': scope, 'candidates': files, 'nextCursor': next});

  Json file(String id, [num? episode]) => {
    'itemId': id,
    'fileId': 'file-$id',
    'name': '$id.mkv',
    'folder': 'folder',
    'sizeBytes': 100,
    'season': null,
    'episode': episode,
    'startMs': episode == null ? 1000 : null,
    'watched': false,
  };

  Future<DownloadScope> resolve() async => (await downloads.downloadScope(api, 'a'))!;
  List<Json> queued() => (calls.last['files'] as List).cast<Json>();
  Iterable<String> ids() => queued().map((row) => row['itemId'] as String);

  setUp(() async {
    store = NativeWatchStore.inMemory();
    downloads = Downloads(server, store)..state = {'skipped': 0};
    calls = [];
    scope = {'rootId': 'r', 'kind': 'anime', 'seriesKey': 'key', 'title': 'Show\nOne'};
    candidates = [file('a', 1), file('b', 2)];
    respond = (_) => page(candidates);
    final tokens = MemoryTokenStore()..session = StoredSession(server: server, refreshToken: 'r', deviceId: 'd');
    api = (await Api.restore(
      tokens,
      client: MockClient((request) async {
        if (request.url.path == '/api/auth/refresh') {
          return json({'accessToken': 'a', 'refreshToken': 'r', 'deviceId': 'd', 'expiresInSeconds': 900});
        }
        expect(request.method, 'GET');
        expect(request.url.path, '/api/items/a/download-candidates');
        expect(request.headers['Authorization'], 'Bearer a');
        return respond(request.url);
      }),
    ))!;
    messenger.setMockMethodCallHandler(SecureTokenStore.channel, (call) async {
      expect(call.method, 'enqueue');
      calls.add(jsonDecode(call.arguments as String) as Json);
      return jsonEncode(downloads.state);
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(SecureTokenStore.channel, null);
    downloads.dispose();
    api.close();
    store.database.close();
  });

  test('answers survive a new controller, stay local and never inherit folder consent', () async {
    downloads.state['folders'] = {folderKey(const MediaPlace('r', 'folder')): []};
    final show = await resolve();
    expect(show.label, 'Show One');
    expect(downloads.consent(show), isNull);
    var changes = 0;
    downloads.addListener(() => changes++);
    downloads.setConsent(show, false);
    await downloads.prefetchScope(api, 'a', show);
    expect(calls, isEmpty);
    scope['title'] = 'Renamed';
    expect(downloads.consent(await resolve()), isFalse);
    scope['rootId'] = 'other';
    expect(downloads.consent(await resolve()), isNull);
    scope = {...scope, 'rootId': 'r', 'seriesKey': 'other'};
    expect(downloads.consent(await resolve()), isNull);
    downloads.setConsent(show, true);
    final reopened = Downloads(server, store);
    addTearDown(reopened.dispose);
    expect(reopened.consent(reopened.rememberedScopes.single), isTrue);
    final other = NativeWatchStore.inMemory();
    addTearDown(other.database.close);
    expect(other.downloadDecisions, isEmpty);
    downloads.setConsent(show, null);
    expect(reopened.rememberedScopes, isEmpty);
    expect(changes, 3);
  });

  test('paged episode variants, pending edits and replaced editions determine a fixed window', () async {
    final show = await resolve();
    downloads.setConsent(show, true);
    const old = FileEntry(
      'old',
      fileId: 'old',
      sizeBytes: 1,
      itemId: 'old',
      series: SeriesInfo(key: 'key', title: 'Show', episode: 3),
    );
    const place = MediaPlace('r', 'elsewhere', kind: 'anime');
    store.remember('old', old, place);
    store.mark('old', watched: true);
    store.mark('b', watched: false);
    store.mark('variant', watched: true);
    downloads.state['items'] = [
      {
        ...describeFile(old, place),
        'id': 'saved',
        'itemId': 'saved',
        'status': 'queued',
        'series': const SeriesInfo(key: 'key', title: 'Show', episode: 4).toJson(),
      },
    ];
    final cursors = <String?>[];
    respond = (uri) {
      expect(uri.queryParameters['limit'], '50');
      final cursor = uri.queryParameters['cursor'];
      cursors.add(cursor);
      return switch (cursor) {
        null => page([
          file('a', 0),
          {...file('b', 0.5), 'watched': true},
          file('c', 2),
          file('d', 3),
          file('e', 4),
        ], 'opaque+&/'),
        'opaque+&/' => page([
          {...file('variant', 4), 'season': 1},
          file('f', 5),
          file('g', 6),
        ], 'more'),
        _ => fail('Fetched beyond the window'),
      };
    };
    await downloads.prefetchScope(api, 'a', show);
    expect(cursors, [null, 'opaque+&/']);
    expect(ids(), ['b', 'c', 'f']);
    expect(queued().first['series']['episode'], 0.5);
    expect(calls.single['automatic'], isTrue);
    store.mark('variant', watched: false);
    await downloads.prefetchScope(api, 'a', show);
    expect(ids(), ['b', 'c']);
  });

  for (final watched in [true, false]) {
    test('acknowledging watched=$watched between pages invalidates the earlier flag', () async {
      final show = await resolve();
      downloads.setConsent(show, true);
      downloads.state['count'] = 1;
      store.mark('b', watched: watched);
      final sent = store.unsent().ids;
      expect(sent, hasLength(1));
      var acknowledged = false;
      var starts = 0;
      respond = (uri) {
        if (uri.queryParameters['cursor'] == null) {
          starts++;
          return page([
            file('a', 1),
            {...file('b', 2), 'watched': acknowledged ? watched : !watched},
          ], 'next');
        }
        if (!acknowledged) {
          store.apply({'cursor': 1, 'items': [], 'more': true, 'trackPrefs': []}, sent: sent, clockOffset: 0);
          acknowledged = true;
          expect(store.pendingMarks(), isEmpty);
        }
        return page([file('c', 3)]);
      };
      await downloads.prefetchScope(api, 'a', show);
      expect(starts, 2);
      expect(calls, hasLength(1));
      expect(ids(), [watched ? 'c' : 'b']);
    });
  }

  test('continuing sync cannot cause an unbounded restart or a stale enqueue', () async {
    final show = await resolve();
    downloads.setConsent(show, true);
    var requests = 0;
    respond = (_) {
      requests++;
      if (requests > 2) fail('Unbounded candidate requests');
      store.mark('b', watched: true);
      store.apply({'cursor': requests, 'items': [], 'trackPrefs': []}, sent: store.unsent().ids, clockOffset: 0);
      return page(candidates);
    };
    await expectLater(downloads.prefetchScope(api, 'a', show), throwsStateError);
    expect(calls, isEmpty);
  });

  test('manual and folder commands omit automatic', () async {
    const place = MediaPlace('r', 'folder');
    final key = folderKey(place);
    final files = <Json>[
      {'id': 'one'},
    ];
    downloads.state['folders'] = {key: files};
    await downloads.enqueue(files);
    await downloads.prefetch(key);
    expect(calls, hasLength(2));
    expect(calls.any((args) => args.containsKey('automatic')), isFalse);
  });

  test('watched and saved stream variants apply after the anchor, never backfill earlier streams', () async {
    scope = {'rootId': 'r', 'kind': 'stream', 'channel': 'example'};
    final channel = await resolve();
    downloads.setConsent(channel, true);
    downloads.state['smaller'] = false;
    respond = (uri) => uri.queryParameters['cursor'] == null
        ? page([file('earlier')], 'next')
        : page([
            {
              ...file('a'),
              'variants': [
                {'itemId': 'alt', 'watched': true},
              ],
            },
            file('b'),
            file('c'),
            file('d'),
          ]);
    await downloads.prefetchScope(api, 'a', channel);
    expect(ids(), ['b', 'c']);
    expect(calls.single['smaller'], isFalse);
    store.mark('alt', watched: false);
    await downloads.prefetchScope(api, 'a', channel);
    expect(ids(), ['a', 'b']);
    downloads.state['items'] = [
      {'id': 'archive', 'itemId': 'alt', 'status': 'completed'},
    ];
    await downloads.prefetchScope(api, 'a', channel);
    expect(ids(), ['b']);
    scope['channel'] = 'another';
    expect(downloads.consent(await resolve()), isNull);
  });

  test('only exact cached estimates qualify and deferred streams keep their slot', () async {
    scope = {'rootId': 'r', 'kind': 'stream', 'channel': 'example'};
    candidates = [
      {...file('a'), 'copySize': 25},
      file('b'),
      file('c'),
    ];
    final channel = await resolve();
    downloads.setConsent(channel, true);
    final listing = <String, dynamic>{'rootId': 'r', 'itemId': 'b', 'id': 'file-b', 'size': 100, 'copySize': 30};
    for (final field in ['rootId', 'itemId', 'id', 'size']) {
      expect(
        await downloads.prefetchScope(
          api,
          'a',
          channel,
          listing: [
            {...listing, field: 'wrong'},
          ],
        ),
        (deferred: 1, error: null),
      );
      expect(ids(), ['a']);
      expect(queued().single['copySize'], 25);
      expect(calls.last['smaller'], isTrue);
    }
    expect(await downloads.prefetchScope(api, 'a', channel, listing: [listing]), (deferred: 0, error: null));
    expect(ids(), ['a', 'b']);
    expect(queued().last['copySize'], 30);
    downloads.state['items'] = [
      {'id': 'file-b', 'status': 'queued'},
    ];
    expect(await downloads.prefetchScope(api, 'a', channel), (deferred: 0, error: null));
    expect(ids(), ['a']);
  });

  test('losing playback eligibility while paging cancels the whole selection', () async {
    final show = await resolve();
    downloads.setConsent(show, true);
    var eligible = true;
    respond = (uri) {
      if (uri.queryParameters['cursor'] == null) return page(candidates, 'next');
      eligible = false;
      return page([file('c', 3)]);
    };
    final result = await downloads.prefetchScope(api, 'a', show, eligible: () => eligible);
    expect(eligible, isFalse);
    expect(result, isNull);
    expect(calls, isEmpty);
  });

  test('losing playback eligibility during the native command keeps its result', () async {
    final show = await resolve();
    downloads.setConsent(show, true);
    var eligible = true;
    messenger.setMockMethodCallHandler(SecureTokenStore.channel, (call) async {
      calls.add(jsonDecode(call.arguments as String) as Json);
      eligible = false;
      return jsonEncode({'skipped': 1});
    });
    final result = await downloads.prefetchScope(api, 'a', show, eligible: () => eligible);
    expect(eligible, isFalse);
    expect(result!.error, contains('budget'));
    expect(calls, hasLength(1));
  });

  test('native rejection belongs to the scoped request even if a listener replaces the error', () async {
    final show = await resolve();
    downloads.setConsent(show, true);
    downloads.addListener(() => downloads.error = 'unrelated');
    messenger.setMockMethodCallHandler(SecureTokenStore.channel, (call) async {
      throw PlatformException(code: 'unavailable', message: 'Insert storage');
    });
    final result = await downloads.prefetchScope(api, 'a', show);
    expect(downloads.error, 'unrelated');
    expect(result, (deferred: 0, error: 'Insert storage'));
  });

  test('budget skips and missing estimates are both returned, without stale errors', () async {
    scope = {'rootId': 'r', 'kind': 'stream', 'channel': 'example'};
    candidates = [
      {...file('a'), 'copySize': 25},
      file('b'),
    ];
    final channel = await resolve();
    downloads.setConsent(channel, true);
    downloads.state['skipped'] = 1;
    final result = (await downloads.prefetchScope(api, 'a', channel))!;
    expect(result.deferred, 1);
    expect(result.error, contains('budget'));
    downloads.state['skipped'] = 0;
    expect(await downloads.prefetchScope(api, 'a', channel), (deferred: 1, error: null));
  });

  test('old servers, changed scopes and revoked consent cannot enqueue', () async {
    respond = (_) => http.Response('', 404);
    expect(await downloads.downloadScope(api, 'a'), isNull);
    respond = (_) => page(candidates);
    final show = await resolve();
    downloads.setConsent(show, true);
    scope['rootId'] = 'other';
    await downloads.prefetchScope(api, 'a', show);
    scope['rootId'] = 'r';
    respond = (_) {
      downloads.setConsent(show, false);
      return page(candidates);
    };
    await downloads.prefetchScope(api, 'a', show);
    expect(calls, isEmpty);
  });
}
