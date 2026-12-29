import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vokoma/api/api.dart';
import 'package:vokoma/features/browser/browser_screen.dart';
import 'package:vokoma/api/token_store.dart';
import 'package:vokoma/features/downloads/downloads.dart';
import 'package:vokoma/sync/sync_client.dart';
import 'package:vokoma/sync/native_watch_store.dart';
import 'package:vokoma/sync/watch_state.dart';
import 'package:vokoma/updates/update_service.dart';

import 'fake_server.dart';

void main() {
  test('prefetch follows server order and skips existing files and unknown anchors', () {
    final folder = <Json>[
      for (final id in ['1', '2', '10', '11', '12']) {'id': id},
    ];
    expect(nextFiles(folder, null, 3, {}), folder.take(3));
    expect(nextFiles(folder, '1', 2, {'10'}), [folder[1]]);
    expect(nextFiles(folder, '1', 2, {'2', '10'}), isEmpty);
    expect(nextFiles(folder, 'gone', 2, {}), isEmpty);
    expect(nextFiles(folder, '12', 2, {}), isEmpty);
  });

  Json episode(String id, num? number, {int? season, String? key = 'show', String? special}) => {
    'id': id,
    'itemId': 'item-$id',
    'series': SeriesInfo(title: 'Same title', key: key, season: season, episode: number, special: special).toJson(),
  };

  test('only later regular episodes of the anchored series qualify, even across seasons', () {
    final folder = [
      episode('next season', 1, season: 2),
      episode('ten', 10),
      episode('two', 2),
      episode('another edit', 2, season: 1),
      episode('one', 1),
      episode('recap', 2.5),
      episode('bonus', 3, special: 'ova'),
      episode('special', 4, season: 0),
      episode('movie', null),
      episode('unknown', 5, key: null),
      episode('different', 6, key: 'other'),
      <String, dynamic>{'id': 'unparsed'},
    ];
    expect(nextFiles(folder, 'two', 5, {}), [folder[5], folder[1], folder[0]]);
    for (final anchor in [null, 'gone', 'next season', 'bonus', 'special', 'movie', 'unknown', 'unparsed']) {
      expect(nextFiles(folder, anchor, 3, {}), isEmpty, reason: 'anchor $anchor');
    }
    expect(nextFiles([...folder, episode('two', 3)], 'two', 3, {}), isEmpty);
    expect(nextFiles([folder[2], folder[10]], null, 3, {}), isEmpty);
  });

  test('watched variants free slots, downloaded variants occupy them and server order breaks ties', () {
    final folder = [
      episode('end', 4),
      episode('first', 1),
      episode('second', 2),
      episode('alternate', 2),
      episode('third', 3),
    ];
    expect(nextFiles(folder, null, 3, {}), [folder[1], folder[2], folder[4]]);
    expect(nextFiles(folder, 'first', 2, {'item-alternate'}), [folder[4]]);
    expect(nextFiles(folder, 'first', 2, {'third'}, watched: {'item-alternate'}), [folder[0]]);
  });

  test('streams and legacy files keep natural order and skip watched items before counting', () {
    for (final kind in ['stream', 'anime']) {
      final folder = <Json>[
        for (final id in ['1', '2', '10', '11', '12']) {'id': id, 'kind': kind, 'itemId': 'item-$id'},
      ];
      expect(nextFiles(folder, '1', 2, {'item-11'}, watched: {'2'}), [folder[2]]);
    }
  });

  testWidgets('only opted-in folders prefetch and pending marks and resets change the window', (tester) async {
    const place = MediaPlace('root', 'folder', kind: 'anime');
    final key = folderKey(place);
    final store = NativeWatchStore.inMemory();
    final downloads = Downloads(Uri.https('media.example'), store);
    addTearDown(downloads.dispose);
    final files = [episode('one', 1), episode('two', 2), episode('three', 3)];
    store.remember('item-two', const FileEntry('Two', fileId: 'two', sizeBytes: 1, itemId: 'item-two'), place);
    store.mark('item-two', watched: true);
    final queued = <String>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SecureTokenStore.channel, (call) async {
      expect(call.method, 'enqueue');
      final args = jsonDecode(call.arguments as String) as Json;
      queued.add((args['files'] as List).single['id'] as String);
      return jsonEncode(downloads.state);
    });
    addTearDown(() => messenger.setMockMethodCallHandler(SecureTokenStore.channel, null));
    await downloads.prefetch(key, after: 'one', listing: files);
    expect(queued, isEmpty);
    downloads.state = {
      'folders': {key: files},
      'count': 1,
      'skipped': 0,
    };
    await downloads.prefetch(key, after: 'one');
    store.mark('item-two', watched: false);
    await downloads.prefetch(key, after: 'one');
    expect(queued, ['three', 'two']);
  });

  testWidgets('replaced variants count by episode only in the opted-in folder', (tester) async {
    const place = MediaPlace('root', 'folder', kind: 'anime');
    const old = FileEntry(
      'Sky - 02.mkv',
      fileId: 'old',
      itemId: 'old-item',
      sizeBytes: 10,
      series: SeriesInfo(title: 'Sky', key: 'show', season: 1, episode: 2),
    );
    final key = folderKey(place);
    final store = NativeWatchStore.inMemory();
    final downloads = Downloads(Uri.https('media.example'), store);
    addTearDown(downloads.dispose);
    final files = [episode('one', 1), episode('two-v2', 2), episode('three', 3), episode('four', 4)];
    final saved = {...describeFile(old, place), 'status': 'completed'};
    downloads.state = {
      'folders': {key: files},
      'items': [saved],
      'count': 2,
      'skipped': 0,
    };
    final queued = <List<String>>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SecureTokenStore.channel, (call) async {
      final args = jsonDecode(call.arguments as String) as Json;
      queued.add([for (final row in args['files'] as List) row['id'] as String]);
      return jsonEncode(downloads.state);
    });
    addTearDown(() => messenger.setMockMethodCallHandler(SecureTokenStore.channel, null));

    await downloads.prefetch(key, after: 'one');
    expect(queued.single, ['three']);
    downloads.state['items'] = [
      {...saved, 'folder': 'elsewhere'},
      {...saved, 'rootId': 'other'},
      episode('different', 2, key: 'other')..addAll({'rootId': 'root', 'folder': 'folder'}),
      episode('later', 2, season: 2)..addAll({'rootId': 'root', 'folder': 'folder'}),
    ];
    await downloads.prefetch(key, after: 'one');
    expect(queued.last, ['two-v2', 'three']);

    // Older downloads can have only a file id and a previously learned listing.
    store.learn(place, [old], wanted: {'old'});
    downloads.state['items'] = [
      {'id': 'old', 'status': 'completed'},
    ];
    await downloads.prefetch(key, after: 'one');
    expect(queued.last, ['three']);

    downloads.state['items'] = [];
    store.remember('old-item', old, place);
    store.mark('old-item', watched: true);
    await downloads.prefetch(key, after: 'one');
    expect(queued.last, ['three', 'four']);
    store.mark('old-item', watched: false);
    await downloads.prefetch(key, after: 'one');
    expect(queued.last, ['two-v2', 'three']);
    expect(queued, hasLength(5));
  });

  test('completed exact downloads win, then completed item copies, then the exact queue row', () {
    final exact = <String, dynamic>{'status': 'completed'};
    final item = <String, dynamic>{'status': 'completed'};
    final index = {'file': exact, 'item': item};
    expect(preferredDownload(index, 'file', 'item'), same(exact));
    exact['status'] = 'queued';
    expect(preferredDownload(index, 'file', 'item'), same(item));
    item['status'] = 'active';
    expect(preferredDownload(index, 'file', 'item'), same(exact));
  });

  test('only completed downloads bypass the media proxy', () {
    final path = File('local video.ts').absolute.path;
    expect(playbackFile({'status': 'completed', 'path': path})?.toFilePath(), path);
    expect(playbackFile({'status': 'active', 'path': path}), isNull);
    expect(playbackFile(null), isNull);
  });

  testWidgets('playback reserves once while checking storage and releases on a missing copy', (tester) async {
    final store = MemoryTokenStore()
      ..session = StoredSession(server: Uri.https('media.example'), refreshToken: 'r', deviceId: 'd');
    final api = (await Api.restore(store))!;
    addTearDown(api.close);
    final sync = SyncClient(api, NativeWatchStore.inMemory());
    final downloads = Downloads(api.server, sync.store);
    addTearDown(downloads.dispose);
    final pending = Completer<String>();
    final messenger = tester.binding.defaultBinaryMessenger;
    var calls = 0;
    messenger.setMockMethodCallHandler(SecureTokenStore.channel, (_) {
      calls++;
      return pending.future;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(SecureTokenStore.channel, null));
    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: Text('Play'))));
    final context = tester.element(find.text('Play'));
    Future<void> tap() => playFile(
      context,
      api,
      const FileEntry('Movie.ts', fileId: 'a', sizeBytes: 10),
      downloads,
      sync: sync,
      requireLocal: true,
    );
    final first = tap();
    expect(UpdateService.instance.playerOpen, isTrue);
    final second = tap();
    pending.complete(jsonEncode({'items': [], 'skipped': 0}));
    await Future.wait([first, second]);
    expect(calls, 1);
    expect(UpdateService.instance.playerOpen, isFalse);
    await tester.pump();
    expect(find.textContaining('Local copy unavailable'), findsOneWidget);
  });

  testWidgets('stored session opens Downloads without a server and sends queue controls', (tester) async {
    final store = MemoryTokenStore()
      ..session = StoredSession(
        server: Uri(scheme: 'https', host: 'media.example'),
        refreshToken: 'r',
        deviceId: 'd',
      );
    final pending = Completer<http.Response>();
    final api = (await Api.restore(store, client: MockClient((_) => pending.future)))!;
    addTearDown(api.close);

    final actions = <String>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SecureTokenStore.channel, (call) async {
      final args = jsonDecode(call.arguments as String) as Json;
      actions.add(args['action']);
      return jsonEncode({
        'skipped': 0,
        'items': [
          {
            'id': 'a',
            'name': 'Movie.ts',
            'size': 500,
            'bytes': 100,
            'status': actions.last == 'pause' ? 'paused' : 'active',
          },
        ],
      });
    });
    addTearDown(() => messenger.setMockMethodCallHandler(SecureTokenStore.channel, null));

    await tester.pumpWidget(
      MaterialApp(
        home: BrowserScreen(
          api: api,
          sync: SyncClient(api, NativeWatchStore.inMemory()),
          onSignedOut: (_) => fail("unexpected logout"),
        ),
      ),
    );
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    await tester.tap(find.byTooltip('Downloads'));
    await tester.pumpAndSettle();
    expect(find.text('Unmetered Wi-Fi required'), findsOneWidget);
    expect(find.text('100 B / 500 B'), findsOneWidget);
    await tester.tap(find.byTooltip('Pause'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Resume'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Cancel download'));
    await tester.pumpAndSettle();
    expect(actions, containsAllInOrder(['start', 'snapshot', 'pause', 'resume', 'remove']));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('the state of a smaller copy says what it waits for', () {
    final asked = DateTime(2026, 1, 1, 12);
    String text(Json? server, {int minutes = 0, bool wifi = true, bool unreachable = false}) => describePreparation(
      {'server': server, if (server != null) 'askedAt': asked.millisecondsSinceEpoch, 'unreachable': unreachable},
      wifiOnly: wifi,
      now: asked.add(Duration(minutes: minutes)),
    );
    expect(text(null), 'Waiting for Wi-Fi to ask the server');
    expect(text(null, wifi: false, unreachable: true), 'Waiting to ask the server\nThe server could not be reached');
    final running = {'state': 'running', 'ahead': 0, 'waitingFor': null, 'remainingSeconds': 7100};
    expect(text(running), 'Preparing on the server, about 2 h left');
    // Counts on since the server was asked.
    expect(text(running, minutes: 75), 'Preparing on the server, about 45 min left\nLast asked 1 h ago');
    expect(text(running, minutes: 300), startsWith('Preparing on the server, almost done\n'));
    expect(text({...running, 'remainingSeconds': 9000}), endsWith('about 2.5 h left'));
    expect(text({...running, 'remainingSeconds': null}), 'Preparing on the server');
    expect(text({'state': 'queued', 'ahead': 2, 'waitingFor': null}), 'Waiting for 2 other copies on the server');
    expect(text({'state': 'queued', 'ahead': 0, 'waitingFor': 'encoder'}), contains('cannot make smaller copies'));
    expect(text({'state': 'queued', 'ahead': 0, 'waitingFor': 'disk'}), contains('space on its disk'));
  });

  group('choosing a version', () {
    final actions = <Json>[];
    Json state = {};

    /// Opens a folder with one stream, whose details give [offered].
    Future<void> openFolder(WidgetTester tester, {required int? listed, int? offered}) async {
      final store = MemoryTokenStore()
        ..session = StoredSession(server: Uri.https('media.example'), refreshToken: 'r', deviceId: 'd');
      http.Response json(Object body) =>
          http.Response(jsonEncode(body), 200, headers: {'content-type': 'application/json'});
      final api = (await Api.restore(
        store,
        client: MockClient(
          (request) async => switch (request.url.path) {
            '/api/auth/refresh' => json({
              'accessToken': 'a',
              'expiresInSeconds': 900,
              'refreshToken': 'r',
              'deviceId': 'd',
            }),
            '/api/roots' => json({
              'roots': [
                {'id': 's', 'name': 'Streams', 'kind': 'stream'},
              ],
            }),
            '/api/roots/s/entries' => json({
              'path': '',
              'entries': [
                {
                  'name': 'Stream.ts',
                  'type': 'file',
                  'fileId': 'f',
                  'itemId': 'i',
                  'sizeBytes': 23000000000,
                  'smallerCopyBytes': ?listed,
                },
              ],
            }),
            '/api/files/f' => json({'fileId': 'f', 'smallerCopyBytes': offered}),
            _ => http.Response('{}', 404),
          },
        ),
      ))!;
      addTearDown(api.close);
      actions.clear();
      state = {'items': <Json>[], 'skipped': 0};
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SecureTokenStore.channel, (call) async {
        actions.add(jsonDecode(call.arguments as String) as Json);
        return jsonEncode(state);
      });
      addTearDown(() => messenger.setMockMethodCallHandler(SecureTokenStore.channel, null));
      await tester.pumpWidget(
        MaterialApp(
          home: BrowserScreen(api: api, sync: SyncClient(api, NativeWatchStore.inMemory()), onSignedOut: (_) {}),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Streams'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Download'));
      await tester.pumpAndSettle();
    }

    Json queued() => actions.singleWhere((a) => a['action'] == 'enqueue');

    testWidgets('an older server offers only the original', (tester) async {
      await openFolder(tester, listed: null);
      expect(find.textContaining('Smaller copy'), findsNothing);
      expect(queued().containsKey('smaller'), isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('a file that turns out to be small already has no choice', (tester) async {
      await openFolder(tester, listed: 7000000000);
      expect(find.textContaining('Smaller copy'), findsNothing);
      expect((queued()['files'] as List).single['copySize'], isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('the choice is sent, and a copy in preparation can be exchanged', (tester) async {
      await openFolder(tester, listed: 6900000000, offered: 6800000000);
      expect(actions.where((a) => a['action'] == 'enqueue'), isEmpty);
      expect(find.text('Original · 23.0 GB'), findsOneWidget);
      state = {
        'skipped': 0,
        'items': [
          {
            'id': 'f',
            'name': 'Stream.ts',
            'size': 6800000000,
            'original': 23000000000,
            'copy': true,
            'bytes': 0,
            'status': 'preparing',
          },
        ],
      };
      await tester.tap(find.text('Smaller copy · about 6.8 GB'));
      await tester.pumpAndSettle();
      expect(queued()['smaller'], isTrue);
      expect((queued()['files'] as List).single['copySize'], 6800000000);
      expect(find.textContaining('Waiting for Wi-Fi'), findsOneWidget);
      expect(find.byTooltip('Pause'), findsNothing);
      await tester.tap(find.text('Download the original instead (23.0 GB)'));
      await tester.pump();
      expect(actions.last['action'], 'original');
      await tester.pumpWidget(const SizedBox.shrink());
    });
  });
}
