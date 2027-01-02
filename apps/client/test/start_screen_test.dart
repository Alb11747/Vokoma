import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vokoma/api/api.dart';
import 'package:vokoma/api/token_store.dart';
import 'package:vokoma/engine/player_engine.dart';
import 'package:vokoma/features/browser/browser_screen.dart';
import 'package:vokoma/features/downloads/downloads.dart';
import 'package:vokoma/features/downloads/downloads_screen.dart';
import 'package:vokoma/features/player/player_screen.dart';
import 'package:vokoma/features/player/player_settings.dart';
import 'package:vokoma/main_native.dart';
import 'package:vokoma/platform/player_host.dart';
import 'package:vokoma/sync/sync_client.dart';
import 'package:vokoma/sync/watch_state.dart';
import 'package:vokoma/sync/native_watch_store.dart';
import 'package:vokoma/updates/update_service.dart';

import 'fake_engine.dart';
import 'fake_server.dart';

const place = MediaPlace('r1', 'Season 1', kind: 'anime');
FileEntry fileOf(String id) => FileEntry('Episode $id.mkv', fileId: 'f-$id', sizeBytes: 100, itemId: id);

void main() {
  var reportsStart = true;

  /// Rows of the download queue.
  var downloads = <Json>[];
  var folders = <String, Object?>{};
  final engines = <FakeEngine>[];
  late WatchStore store;
  SyncClient? running;

  /// The server's answers by path; a missing one is a lost connection.
  final answers = <String, FutureOr<Object?> Function()>{};
  final requested = <String>[];
  final probes = <http.Request>[];

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    PlayerSettings.reset();
    downloads = [];
    folders = {};
    reportsStart = true;
    answers.clear();
    requested.clear();
    probes.clear();
    engines.clear();
    store = NativeWatchStore.inMemory();
    PlayerScreen.createEngine = () {
      final engine = FakeEngine()
        ..duration = const Duration(minutes: 24)
        ..reportsStart = reportsStart;
      engines.add(engine);
      return engine;
    };
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    // Windows activates the numpad when playback recovers. A missing runner
    // would queue an unrelated shortcut warning ahead of the playback error.
    const window = MethodChannel('vokoma/window');
    messenger.setMockMethodCallHandler(window, (call) async {
      expect(call.method, 'setNumpad');
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(window, null));
    messenger.setMockMethodCallHandler(
      SecureTokenStore.channel,
      (_) async => jsonEncode({'skipped': 0, 'items': downloads, 'folders': folders}),
    );
    addTearDown(() => messenger.setMockMethodCallHandler(SecureTokenStore.channel, null));
  });

  Future<Api> signedIn({String? username}) async {
    final session = MemoryTokenStore()
      ..session = StoredSession(
        server: Uri.https('media.example'),
        refreshToken: 'r',
        deviceId: 'd',
        username: username,
      );
    final api = await Api.restore(
      session,
      client: MockClient((request) async {
        final path = request.url.path;
        if (path == '/api/auth/refresh') {
          return http.Response(
            jsonEncode({'accessToken': 'a', 'expiresInSeconds': 900, 'refreshToken': 'r', 'deviceId': 'd'}),
            200,
          );
        }
        requested.add(path);
        if (path.endsWith('/content')) probes.add(request);
        final answer = answers[path];
        if (answer == null) throw http.ClientException('offline');
        final body = await answer();
        if (body is http.Response) return body;
        return body == null ? http.Response('', 404) : http.Response(jsonEncode(body), 200);
      }),
    );
    return api!;
  }

  Json download(String id, {bool old = false}) => {
    'id': 'f-$id',
    'name': 'Episode $id.mkv',
    'size': 100,
    'bytes': 100,
    'status': 'completed',
    'path': '/videos/Episode $id.mkv',
    if (!old) ...{'itemId': id, 'rootId': 'r1', 'folder': 'Season 1', 'kind': 'anime'},
  };

  void watched(String id, {int minutes = 5}) => store
    ..remember(id, fileOf(id), place)
    ..saveProgress(
      id,
      position: Duration(minutes: minutes),
      duration: const Duration(minutes: 24),
    );

  Json answer(List<WatchItem> items) => {
    'serverTime': DateTime.now().millisecondsSinceEpoch,
    'cursor': 5,
    'more': false,
    'items': items.map(FakeServer.itemJson).toList(),
    'trackPrefs': <Object>[],
    'ignored': <Object>[],
  };

  WatchItem fromServer(String id, {int minutes = 10, bool gone = false, int? at}) => WatchItem(
    itemId: id,
    name: 'Episode $id',
    place: place,
    file: gone ? null : fileOf(id),
    durationMs: 24 * 60000,
    position: (ms: minutes * 60000, at: at ?? DateTime.now().millisecondsSinceEpoch + 1000),
  );

  Future<void> start(WidgetTester tester, {bool? unmetered = true, bool open = true}) async {
    final api = await signedIn();
    final sync = running = SyncClient(api, store);
    unawaited(sync.sync());
    await tester.pumpWidget(
      MaterialApp(
        home: BrowserScreen(
          api: api,
          sync: sync,
          onSignedOut: (_) => fail('signed out'),
          openLastAfter: open ? Future.value() : null,
          unmetered: () async => unmetered,
        ),
      ),
    );
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> leave(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    running?.close();
    await tester.pump(const Duration(seconds: 1));
  }

  final player = find.byType(PlayerScreen);

  testWidgets('without a connection Continue and Downloads work', (tester) async {
    downloads = [download('i1')];
    watched('i1');
    await start(tester, unmetered: null, open: false);
    expect(find.text('Episode i1'), findsOneWidget);
    expect(find.text('5:00 / 24:00'), findsOneWidget);
    expect(find.text('1 video saved'), findsOneWidget);
    expect(find.text('Not synced with other devices'), findsOneWidget);
    expect(find.text('Cannot reach the server.'), findsOneWidget);
    expect(find.text('Try again'), findsOneWidget, reason: 'only the library needs the server');
    await tester.tap(find.text('Episode i1'));
    await tester.pumpAndSettle();
    expect(engines.single.calls.first, 'open Episode i1.mkv 300');
    expect(engines.single.playing, isTrue);
    await leave(tester);
  });

  testWidgets('Continue reads a sync that lands after navigation but before the player builds', (tester) async {
    downloads = [download('i1')];
    watched('i1');
    await start(tester, open: false);
    await tester.tap(find.text('Episode i1'));
    await tester.idle();
    expect(tester.state<NavigatorState>(find.byType(Navigator)).canPop(), isTrue);
    expect(engines, isEmpty);

    answers['/api/sync'] = () => answer([fromServer('i1')]);
    await running!.sync();
    await tester.pumpAndSettle();
    expect(engines.single.calls.first, 'open Episode i1.mkv 600');
    await leave(tester);
  });

  for (final open in [true, false]) {
    testWidgets('offline ${open ? 'startup' : 'Continue'} uses the saved recording while its archive queues', (
      tester,
    ) async {
      watched('i1');
      downloads = [
        {...download('i1'), 'id': 'original', 'name': 'Episode i1.ts', 'path': '/videos/Episode i1.ts'},
        {...download('i1'), 'status': 'queued', 'bytes': 0}..remove('path'),
      ];
      await start(tester, unmetered: null, open: open);
      if (!open) {
        await tester.tap(find.text('Episode i1'));
        await tester.pumpAndSettle();
      }
      expect(engines.single.uri, Uri.file('/videos/Episode i1.ts'));
      expect(engines.single.calls.first, 'open Episode i1.ts 300');
      expect(engines.single.playing, !open);
      await leave(tester);
    });
  }

  testWidgets('the app opens the last video paused, at the place from the other device', (tester) async {
    watched('i1');
    answers['/api/sync'] = () => answer([fromServer('i2')]);
    downloads = [download('i2')];
    await start(tester);
    expect(player, findsOneWidget);
    expect(engines.single.calls.first, 'open Episode i2.mkv 600');
    expect(engines.single.playing, isFalse);
    // Only looking must not make it the last one played on this device.
    await tester.pump(const Duration(seconds: 40));
    expect(store.lastItemHere, 'i1');
    expect(store.unsent().changes, isEmpty);
    tester.state<NavigatorState>(find.byType(Navigator)).pop();
    await tester.pumpAndSettle();
    expect(find.text('Continue'), findsOneWidget);
    await leave(tester);
  });

  for (final seek in [false, true]) {
    testWidgets('reconsiders the newest remote pause after slow startup, local seek: $seek', (tester) async {
      downloads = [download('i1')];
      answers['/api/sync'] = () => answer([fromServer('i1')]);
      PlayerScreen.createEngine = () {
        final engine = FakeEngine()..opens = false;
        engines.add(engine);
        return engine;
      };
      await start(tester);
      final engine = engines.single;
      final at = store.item('i1')!.position!.at;
      for (final minutes in [11, 12]) {
        final response = answer([fromServer('i1')]);
        response['items'].single['position'] = {'at': at + minutes, 'positionMs': minutes * 60000, 'deviceId': 'other'};
        answers['/api/sync'] = () => response;
        await running!.sync();
      }
      await tester.pump();
      expect(find.textContaining('Continue at '), findsNothing);
      if (seek) {
        (tester.state(player) as PlayerHostEvents).onSeekRequested(forward: true);
        engine.finishSeek();
        await tester.pump();
      }
      engine.tracks = [const MediaTrack(id: '1', kind: TrackKind.video)];
      engine.tracksOpened.add(engine.tracks);
      await tester.pumpAndSettle();
      expect(find.text('Continue at 12:00'), seek ? findsNothing : findsOneWidget);
      expect(engine.playing, isFalse);
      expect(engine.calls.where((c) => c.startsWith('settle')), hasLength(seek ? 1 : 0));
      await leave(tester);
    });
  }

  testWidgets('only a new remote pause offers a jump, and the jump stays paused', (tester) async {
    downloads = [download('i1')];
    answers['/api/sync'] = () => answer([fromServer('i1')]);
    await start(tester);
    final engine = engines.single;
    final offer = find.textContaining('Continue at ');
    final now = store.item('i1')!.position!.at;
    Future<void> sync(int time, int seconds, {String device = 'other', String id = 'i1'}) async {
      final response = answer([fromServer(id)]);
      response['items'].single['position'] = {'at': now + time, 'positionMs': seconds * 1000, 'deviceId': device};
      answers['/api/sync'] = () => response;
      await running!.sync();
      await tester.pump();
    }

    await sync(1, 700, id: 'i2');
    expect(offer, findsNothing);
    await sync(2, 700, device: 'd');
    expect(offer, findsNothing);
    await sync(3, 609);
    expect(offer, findsNothing);
    await sync(4, 610);
    expect(find.text('Continue at 10:10'), findsOneWidget);
    expect(engine.pendingSeeks, isEmpty);
    await tester.tap(find.byTooltip('Dismiss'));
    await tester.pump();
    await sync(4, 610);
    expect(offer, findsNothing);
    await sync(5, 720);
    await tester.tap(find.text('Continue at 12:00'));
    await tester.pump();
    expect(offer, findsNothing);
    expect(engine.calls, contains('settle 720 exact'));
    expect(engine.playing, isFalse);
    engine.finishSeek();
    await tester.pump();
    await sync(6, 750);
    expect(offer, findsOneWidget);
    await engine.play();
    await tester.pump();
    expect(offer, findsNothing);
    await sync(7, 800);
    expect(offer, findsNothing);
    await leave(tester);
  });

  testWidgets('the start screen shows the new place after Back', (tester) async {
    watched('i1');
    downloads = [download('i1')];
    await start(tester, unmetered: null);
    engines.single
      ..position = const Duration(minutes: 9)
      ..positions.add(const Duration(minutes: 9));
    await engines.single.play();
    await tester.pump();
    engines.single
      ..position = const Duration(minutes: 9, seconds: 1)
      ..positions.add(const Duration(minutes: 9, seconds: 1));
    tester.state<NavigatorState>(find.byType(Navigator)).pop();
    await tester.pumpAndSettle();
    expect(find.text('9:01 / 24:00'), findsOneWidget);
    await leave(tester);
  });

  testWidgets('a slow server is waited for at most 2 s', (tester) async {
    watched('i1');
    downloads = [download('i1')];
    final never = Completer<Object?>();
    answers['/api/sync'] = () => never.future;
    await start(tester);
    expect(player, findsNothing);
    await tester.pump(const Duration(seconds: 1));
    expect(player, findsNothing);
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump();
    await tester.pump();
    expect(player, findsOneWidget);
    // The late answer changes nothing in the open player.
    never.complete(answer([fromServer('i1', minutes: 20)]));
    await tester.pump(const Duration(seconds: 1));
    expect(engines.single.calls.where((c) => c.startsWith('open')), ['open Episode i1.mkv 300']);
    expect(engines.single.position, const Duration(minutes: 5));
    await leave(tester);
  });

  testWidgets('on a metered network the last video is only a card, unless it is saved', (tester) async {
    SharedPreferences.setMockInitialValues({'player.allowMetered': true});
    answers['/api/sync'] = () => answer([fromServer('i1')]);
    await start(tester, unmetered: false);
    expect(find.text('Episode i1'), findsOneWidget);
    expect(player, findsNothing);
    expect(engines, isEmpty);
    await leave(tester);
    downloads = [download('i1')];
    await start(tester, unmetered: false);
    expect(player, findsOneWidget);
    await leave(tester);
  });

  testWidgets('a touch keeps the start screen', (tester) async {
    watched('i1');
    downloads = [download('i1')];
    answers['/api/sync'] = () => Future<Object?>.delayed(const Duration(milliseconds: 1500), () => answer([]));
    await start(tester);
    await tester.tapAt(tester.getCenter(find.text('Continue')));
    await tester.pump(const Duration(seconds: 3));
    expect(player, findsNothing);
    await leave(tester);
  });

  testWidgets('the loudness is known before the sound, or left for the next time', (tester) async {
    // Beside a local copy, only this allows a request without a network test.
    SharedPreferences.setMockInitialValues({'player.allowMetered': true});
    watched('i1');
    downloads = [download('i1')];
    final late = Completer<Object?>();
    answers['/api/files/f-i1/previews'] = () => late.future;
    await start(tester);
    final engine = engines.single;
    engine.tracks = const [MediaTrack(id: '1', kind: TrackKind.audio, isSelected: true)];
    // Still paused: the late answer may count at once.
    late.complete({
      'previewId': 'p',
      'state': 'ready',
      'images': null,
      'loudness': [-20],
    });
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(engine.calls, contains('gain 4.0'));
    await leave(tester);

    downloads = [
      {
        ...download('i1'),
        'previews': {
          'previewId': 'p',
          'state': 'ready',
          'images': null,
          'loudness': [-10],
        },
      },
    ];
    answers.remove('/api/files/f-i1/previews');
    PlayerScreen.createEngine = () {
      final engine = FakeEngine(audio: true);
      engines.add(engine);
      return engine;
    };
    await start(tester, unmetered: null);
    expect(engines.last.calls.where((c) => c.startsWith('gain')), ['gain -6.0']);
    await leave(tester);
  });

  for (final saved in [true, false]) {
    testWidgets('a ${saved ? 'saved' : 'streamed'} recording shows its stream chapters', (tester) async {
      const chapters = [
        {'startMs': 0, 'endMs': 240000, 'title': 'Sky Garden'},
        {'startMs': 240000, 'endMs': 1440000, 'title': 'Ending'},
      ];
      const streams = MediaPlace('r2', 'mock_cast', kind: 'stream');
      store
        ..remember('s1', FileEntry('Recording.ts', fileId: 'f-s1', sizeBytes: 100, itemId: 's1'), streams)
        ..saveProgress('s1', position: const Duration(minutes: 5), duration: const Duration(minutes: 24));
      if (saved) {
        downloads = [
          {
            ...download('s1'),
            'name': 'Recording.ts',
            'path': '/videos/Recording.ts',
            'rootId': 'r2',
            'folder': 'mock_cast',
            'kind': 'stream',
            'previews': {
              'previewId': 'p',
              'state': 'ready',
              'images': null,
              'loudness': [-20],
              'streamChapters': chapters,
            },
          },
        ];
      } else {
        answers['/api/sync'] = () => answer([store.item('s1')!]);
        answers['/api/files/f-s1/chapters'] = () => {'chapters': chapters};
      }
      await start(tester, unmetered: saved ? null : true);
      expect(player, findsOneWidget);
      // Paused, so the controls show.
      expect(find.textContaining('5:00 / 24:00  ·  Ending'), findsOneWidget);
      expect(find.text('Skip ending'), findsNothing, reason: 'only a chapter of the file is an ending');
      expect(requested.where((p) => p.endsWith('/chapters')), saved ? isEmpty : hasLength(1));
      await leave(tester);
    });
  }

  testWidgets('a deleted video says so instead of failing', (tester) async {
    answers['/api/sync'] = () => answer([fromServer('i1', gone: true)]);
    await start(tester);
    expect(player, findsNothing);
    expect(find.text('No longer on the server'), findsOneWidget);
    await tester.tap(find.text('Episode i1'));
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('This video is no longer on the server'), findsOneWidget);
    expect(player, findsNothing);
    await leave(tester);
  });

  Future<void> openBookmark(WidgetTester tester, String folder, String name) async {
    for (final text in ['Bookmarks', folder, name]) {
      await tester.tap(find.text(text));
      await tester.pumpAndSettle();
    }
  }

  testWidgets('a bookmark opens its saved copy there, and Continue still goes on where the user left', (tester) async {
    // The server has no file any more; the item leads to the copy.
    // Continue shows only the most recent episode. Keep i1 newer even
    // when constructing the two server rows crosses a millisecond boundary.
    final latest = DateTime.now().millisecondsSinceEpoch + 1000;
    answers['/api/sync'] = () => answer([fromServer('i1', gone: true, at: latest), fromServer('i2', at: latest - 1)]);
    downloads = [download('i1')];
    store.addBookmark('i1', positionMs: 754000, name: 'the fight');
    await start(tester, open: false);
    await openBookmark(tester, 'Anime', 'the fight');
    expect(engines.single.uri, Uri.file('/videos/Episode i1.mkv'));
    expect(engines.single.calls.first, 'open Episode i1.mkv 754');
    expect(engines.single.playing, isTrue);

    final navigator = tester.state<NavigatorState>(find.byType(Navigator))..pop();
    await tester.pumpAndSettle();
    expect(find.text('the fight'), findsOneWidget, reason: 'Back leads to the bookmarks');
    navigator.popUntil((route) => route.isFirst);
    await tester.pumpAndSettle();
    final left = store.item('i1')!.resumeAt.inSeconds;
    await tester.tap(find.text('Episode i1'));
    await tester.pumpAndSettle();
    expect(engines.last.calls.first, 'open Episode i1.mkv $left');
    await leave(tester);
  });

  testWidgets('a bookmark at the start of a video does not resume it', (tester) async {
    watched('i1');
    downloads = [download('i1')];
    store.addBookmark('i1', positionMs: 0, name: 'the start');
    await start(tester, open: false);
    await openBookmark(tester, 'Anime', 'the start');
    expect(engines.single.calls.first, 'open Episode i1.mkv 0');
    await leave(tester);
  });

  testWidgets('a bookmark whose video is gone or unknown says so and opens nothing', (tester) async {
    answers['/api/sync'] = () => answer([fromServer('i1', gone: true)]);
    // Another video, which must not be opened in its place.
    downloads = [download('i2')];
    store
      ..addBookmark('i1', positionMs: 1000, name: 'gone')
      ..addBookmark('i3', positionMs: 1000, name: 'unknown');
    await start(tester, open: false);
    await openBookmark(tester, 'Anime', 'gone');
    expect(find.textContaining('This video is no longer on the server'), findsOneWidget);
    tester.state<NavigatorState>(find.byType(Navigator)).popUntil((route) => route.isFirst);
    await tester.pumpAndSettle(const Duration(seconds: 5));
    await openBookmark(tester, 'Unknown videos', 'unknown');
    expect(find.textContaining('This video is not known on this device yet'), findsOneWidget);
    expect(player, findsNothing);
    expect(engines, isEmpty);
    await leave(tester);
  });

  testWidgets('a download of an older version plays, keeps its place and gets its item later', (tester) async {
    downloads = [download('i1', old: true)];
    folders = {
      '["r1","Season 1"]': [
        {'id': 'f-i1', 'name': 'Episode i1.mkv', 'size': 100},
      ],
    };
    await start(tester, unmetered: null);
    await tester.tap(find.text('Downloads'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Episode i1.mkv'));
    await tester.pumpAndSettle();
    expect(engines.single.calls.first, 'open Episode i1.mkv 0');
    engines.single
      ..position = const Duration(minutes: 3)
      ..positions.add(const Duration(minutes: 3));
    await engines.single.pause();
    await leave(tester);
    expect(store.unsent().changes, isEmpty, reason: 'nothing to tell the server yet');

    answers['/api/roots'] = () => {
      'roots': [
        {'id': 'r1', 'name': 'Anime', 'kind': 'anime'},
      ],
    };
    answers['/api/roots/r1/entries'] = () => {
      'path': 'Season 1',
      'entries': [
        {'type': 'file', 'name': 'Episode i1.mkv', 'fileId': 'f-i1', 'itemId': 'i1', 'sizeBytes': 100},
      ],
    };
    await start(tester, open: false);
    expect(store.item('i1')!.position!.ms, 180000);
    expect(store.unsent().changes.map((c) => c['itemId']).toSet(), {'i1'});
    expect(find.text('Anime · Season 1'), findsOneWidget);
    await leave(tester);
  });

  testWidgets('old individual downloads learn their item from file details when available', (tester) async {
    downloads = [
      for (final id in ['gone', 'older', 'i1']) download(id, old: true),
    ];
    answers['/api/roots'] = () => {
      'roots': [
        {'id': 'r1', 'name': 'Anime', 'kind': 'anime'},
      ],
    };
    answers['/api/files/f-gone'] = () => null;
    answers['/api/files/f-older'] = () => {'sizeBytes': 100};
    answers['/api/files/f-i1'] = () => {'itemId': 'i1', 'rootId': 'r1', 'folder': 'Season 1'};
    await start(tester, open: false);
    expect(store.itemOfFile('f-older'), isNull);
    final known = store.itemOfFile('f-i1')!;
    expect([known.itemId, known.place.rootId, known.place.folder, known.place.kind], ['i1', 'r1', 'Season 1', 'anime']);
    await leave(tester);
  });

  testWidgets('a saved copy that ends has no connection to lose', (tester) async {
    watched('i1');
    downloads = [download('i1')];
    await start(tester, unmetered: null);
    final engine = engines.single;
    engine
      ..ended = true
      ..states.add(EngineState.ended);
    await tester.pump();
    expect(find.byType(ConnectionLostPanel), findsNothing);
    await leave(tester);
  });

  group('a slow connection, where the engine knows the tracks before the position,', () {
    // The media proxy opens a real socket.
    Future<void> io(WidgetTester tester) async {
      for (var i = 0; i < 5; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    Future<FakeEngine> stream(WidgetTester tester) async {
      reportsStart = false;
      watched('i1');
      await start(tester, open: false);
      await tester.tap(find.text('Episode i1'));
      await io(tester);
      expect(engines.single.calls.first, 'open Episode i1.mkv 300');
      expect((engines.single.playing, engines.single.position), (true, Duration.zero));
      return engines.single;
    }

    int saved() => store.item('i1')!.position!.ms;

    testWidgets('keeps the place on Back', (tester) async {
      await stream(tester);
      tester.state<NavigatorState>(find.byType(Navigator)).pop();
      await tester.pumpAndSettle();
      await io(tester);
      expect(saved(), 300000);
      expect(find.text('5:00 / 24:00'), findsOneWidget);
      await leave(tester);
    });

    testWidgets('keeps the place on pause and at the regular save', (tester) async {
      final engine = await stream(tester);
      await tester.pump(const Duration(seconds: 6));
      expect(saved(), 300000);
      await engine.pause();
      expect(saved(), 300000);
      await leave(tester);
      await io(tester);
    });

    testWidgets('keeps the place when the network becomes metered', (tester) async {
      final engine = await stream(tester);
      (tester.state(player) as PlayerHostEvents).onNetwork(false);
      await tester.pump();
      expect(find.text('Stream on mobile data?'), findsOneWidget);
      expect(saved(), 300000);
      await tester.tap(find.text('Stream this time'));
      await io(tester);
      expect(engine.calls.where((c) => c.startsWith('open')), hasLength(2));
      expect(engine.calls.lastWhere((c) => c.startsWith('open')), 'open Episode i1.mkv 300');
      await leave(tester);
      await io(tester);
    });

    testWidgets('a bookmark starts at its time, also after the question about mobile data', (tester) async {
      watched('i1');
      store.addBookmark('i1', positionMs: 754000, name: 'the fight');
      await start(tester, open: false);
      await tester.tap(find.text('Bookmarks'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Anime'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('the fight'));
      await io(tester);
      final engine = engines.single;
      expect(engine.calls.firstWhere((c) => c.startsWith('open')), 'open Episode i1.mkv 754');
      (tester.state(player) as PlayerHostEvents).onNetwork(false);
      await tester.pump();
      expect(find.text('Stream on mobile data?'), findsOneWidget);
      await tester.tap(find.text('Stream this time'));
      await io(tester);
      expect(engine.calls.lastWhere((c) => c.startsWith('open')), 'open Episode i1.mkv 754');
      await leave(tester);
      await io(tester);
    });

    testWidgets('and breaks off, goes on at the place', (tester) async {
      final engine = await stream(tester);
      engine
        ..position = const Duration(minutes: 7)
        ..positions.add(const Duration(minutes: 7))
        ..ended = true
        ..states.add(EngineState.ended);
      await tester.pump();
      expect(find.byType(ConnectionLostPanel), findsOneWidget);
      expect(saved(), 420000);
      await tester.tap(find.descendant(of: find.byType(ConnectionLostPanel), matching: find.text('Try again')));
      await io(tester);
      expect(engine.calls.lastWhere((c) => c.startsWith('open')), 'open Episode i1.mkv 420');
      await leave(tester);
      await io(tester);
    });

    PlayerHostEvents phone(WidgetTester tester) => tester.state(player) as PlayerHostEvents;
    int opened() => engines.single.calls.where((c) => c.startsWith('open')).length;
    final panel = find.byType(ConnectionLostPanel);

    /// Seeks from 7:00 to 7:10 without a network. The seek never ends.
    Future<FakeEngine> loseWhileSeeking(WidgetTester tester, {bool playing = true}) async {
      final engine = await stream(tester);
      engine
        ..position = const Duration(minutes: 7)
        ..positions.add(const Duration(minutes: 7));
      if (!playing) await engine.pause();
      phone(tester)
        ..onNetwork(null)
        ..onSeekRequested(forward: true);
      await tester.pump();
      expect(panel, findsNothing);
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      expect(find.text('No connection'), findsOneWidget);
      expect(saved(), 430000);
      return engine;
    }

    for (final playing in [true, false]) {
      testWidgets('and gone during a seek, goes on there by itself, ${playing ? 'playing' : 'paused'}', (tester) async {
        final engine = await loseWhileSeeking(tester, playing: playing);
        phone(tester).onNetwork(true);
        engine.finishSeek();
        await io(tester);
        expect(panel, findsNothing);
        expect(engine.calls.lastWhere((c) => c.startsWith('open')), 'open Episode i1.mkv 430');
        expect(engine.playing, playing);
        await leave(tester);
        await io(tester);
      });
    }

    for (final playing in [true, false]) {
      testWidgets('remembers a queued ${playing ? 'pause' : 'play'} tap across a network change', (tester) async {
        final engine = await stream(tester);
        if (!playing) await engine.pause();
        final earlier = Completer<void>();
        engine.pauseAfter = earlier.future;
        phone(tester).onToggleRequested();
        expect(engine.playing, playing);
        phone(tester).onNetwork(false);
        earlier.complete();
        await tester.pump();
        await tester.tap(find.text('Stream this time'));
        await io(tester);
        expect((opened(), engine.playing), (2, !playing));
        await leave(tester);
        await io(tester);
      });
    }

    testWidgets('and gone, keeps the target of a seek that ended where it began', (tester) async {
      final engine = await stream(tester);
      engine
        ..position = const Duration(minutes: 7)
        ..positions.add(const Duration(minutes: 7));
      phone(tester).onNetwork(null);
      for (var i = 0; i < 6; i++) {
        phone(tester).onSeekRequested(forward: true);
      }
      engine.finishSeek();
      await tester.pump();
      expect(panel, findsNothing, reason: 'the newest seek is on its way');
      engine.finishSeek();
      await tester.pump();
      await tester.pump();
      expect(find.text('No connection'), findsOneWidget);
      expect(saved(), 480000);
      phone(tester).onNetwork(true);
      await io(tester);
      expect(engine.calls.lastWhere((c) => c.startsWith('open')), 'open Episode i1.mkv 480');
      await leave(tester);
      await io(tester);
    });

    testWidgets('and back as mobile data, asks before anything is streamed', (tester) async {
      final engine = await loseWhileSeeking(tester);
      answers['/api/files/f-i1'] = () => <String, Object?>{};
      requested.clear();
      phone(tester).onNetwork(false);
      engine.finishSeek();
      await tester.pump(const Duration(seconds: 11));
      expect(find.text('Stream on mobile data?'), findsOneWidget);
      expect(opened(), 1);
      expect(requested.where((r) => r.contains('/files/')), isEmpty);
      await tester.tap(find.text('Stream this time'));
      await io(tester);
      expect((opened(), engine.playing), (2, true));
      await leave(tester);
      await io(tester);
    });

    /// A button that is still on the screen when something has just changed.
    VoidCallback button(WidgetTester tester, String text) =>
        tester.widget<FilledButton>(find.widgetWithText(FilledButton, text)).onPressed!;

    testWidgets('and left while the engine is busy, closes the way to the server first', (tester) async {
      final engine = await stream(tester);
      final busy = Completer<void>();
      engine.busy = busy.future;
      Future<bool> reachable() async => (await tester.runAsync(() async {
        try {
          (await Socket.connect(engine.uri!.host, engine.uri!.port)).destroy();
          return true;
        } on SocketException {
          return false;
        }
      }))!;
      expect(await reachable(), isTrue);
      tester.state<NavigatorState>(find.byType(Navigator)).pop();
      await tester.pumpAndSettle();
      await io(tester);
      expect((engine.disposed, await reachable()), (false, false));
      expect(UpdateService.instance.playerOpen, isTrue, reason: 'mpv is still there');
      busy.complete();
      await io(tester);
      expect(UpdateService.instance.playerOpen, isFalse);
      await leave(tester);
      await io(tester);
    });

    testWidgets('ignores buttons that were for another network', (tester) async {
      final engine = await loseWhileSeeking(tester);
      final retry = button(tester, 'Try again');
      phone(tester).onNetwork(false);
      retry();
      engine.finishSeek();
      await io(tester);
      expect(opened(), 1);
      expect(find.text('Stream on mobile data?'), findsOneWidget);

      final allow = button(tester, 'Stream this time');
      phone(tester).onNetwork(true);
      allow();
      await io(tester);
      expect((opened(), panel.evaluate().length), (2, 0));
      phone(tester).onNetwork(false);
      await io(tester);
      expect(find.text('Stream on mobile data?'), findsOneWidget);
      await leave(tester);
      await io(tester);
    });

    testWidgets('keeps the place where a paused seek landed, not its target', (tester) async {
      final engine = await stream(tester);
      await engine.pause();
      phone(tester).onSeekRequested(forward: true);
      engine
        ..position = const Duration(minutes: 5, seconds: 7)
        ..positions.add(const Duration(minutes: 5, seconds: 7))
        ..finishSeek();
      await tester.pump();
      phone(tester).onNetwork(false);
      await tester.pump();
      expect(saved(), 307000);
      await tester.tap(find.text('Stream this time'));
      await io(tester);
      expect(engine.calls.lastWhere((c) => c.startsWith('open')), 'open Episode i1.mkv 307');
      await leave(tester);
      await io(tester);
    });

    testWidgets('stays paused when headphones were unplugged while it waited', (tester) async {
      final engine = await loseWhileSeeking(tester);
      phone(tester)
        ..onPauseRequested()
        ..onNetwork(true);
      engine.finishSeek();
      await io(tester);
      expect((opened(), engine.playing), (2, false));
      await leave(tester);
      await io(tester);
    });

    testWidgets('does not take the late failure of the last opening for one of this', (tester) async {
      final engine = await loseWhileSeeking(tester);
      final old = engine.uri!;
      await tester.tap(find.text('Try again'));
      engine.failures.add(old); // Before the next one is opened.
      await tester.pump();
      phone(tester).onNetwork(true);
      engine.finishSeek();
      await io(tester);
      engine.failures.add(old);
      await tester.pump();
      expect((opened(), panel.evaluate().length, engine.playing), (2, 0, true));
      expect(find.text("This video can't be played"), findsNothing);
      await leave(tester);
      await io(tester);
    });

    testWidgets('stays paused when the pause for the headphones was still waiting', (tester) async {
      final engine = await stream(tester);
      final earlier = Completer<void>();
      engine.pauseAfter = earlier.future;
      phone(tester)
        ..onPauseRequested()
        ..onNetwork(false);
      earlier.complete();
      await tester.pump();
      await tester.tap(find.text('Stream this time'));
      await io(tester);
      expect((opened(), engine.playing), (2, false));
      await leave(tester);
      await io(tester);
    });

    testWidgets('says that a file cannot be played, and does not try by itself', (tester) async {
      answers['/api/files/f-i1/content'] = () => http.Response('', 200);
      PlayerScreen.createEngine = () {
        final engine = FakeEngine()..opens = false;
        engines.add(engine);
        return engine;
      };
      watched('i1');
      await start(tester, open: false);
      await tester.tap(find.text('Episode i1'));
      await io(tester);
      engines.single.failures.add(engines.single.uri!);
      await tester.pump();
      expect(find.text("This video can't be played"), findsOneWidget);
      phone(tester).onNetwork(null);
      phone(tester).onNetwork(true);
      for (var i = 0; i < 40; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      expect((opened(), panel.evaluate().length), (1, 0));

      // A video that has played is not damaged: that is a lost connection, and
      // the player goes on by itself.
      engines.single.opens = true;
      await tester.tap(find.text('Try again'));
      await io(tester);
      expect(opened(), 2);
      engines.single.failures.add(engines.single.uri!);
      await io(tester);
      expect((opened(), panel.evaluate().length, engines.single.playing), (3, 0, true));
      expect(find.text("This video can't be played"), findsNothing);
      await leave(tester);
      await io(tester);
    });

    testWidgets('does not play a finished video again when the network becomes metered', (tester) async {
      final engine = await stream(tester);
      engine
        ..position = const Duration(minutes: 24)
        ..positions.add(const Duration(minutes: 24))
        ..playing = false
        ..ended = true
        ..states.add(EngineState.ended);
      phone(tester).onNetwork(false);
      await tester.pump();
      await tester.tap(find.text('Stream this time'));
      await io(tester);
      expect((opened(), engine.playing), (2, false));
      await leave(tester);
      await io(tester);
    });

    for (final playing in [true, false]) {
      testWidgets('waits for content after a far seek, playing: $playing', (tester) async {
        answers['/api/files/f-i1'] = () => <String, Object?>{};
        var status = 503;
        answers['/api/files/f-i1/content'] = () => http.Response('', status);
        final engine = await stream(tester);
        if (!playing) await engine.pause();
        for (var i = 0; i < 12; i++) {
          phone(tester).onSeekRequested(forward: true);
        }
        engine.failures.add(engine.uri!);
        await tester.pump();
        await tester.pump(const Duration(seconds: 5));
        expect(opened(), 1);
        expect(probes.length, greaterThanOrEqualTo(2));
        for (final request in probes) {
          expect(request.method, 'HEAD');
          expect(request.url, Uri.https('media.example', '/api/files/f-i1/content'));
          expect(request.headers['Authorization'], 'Bearer a');
        }
        status = 200;
        await tester.pump(const Duration(seconds: 5));
        await io(tester);
        expect(opened(), 2);
        expect(engine.calls.lastWhere((c) => c.startsWith('open')), 'open Episode i1.mkv 420');
        expect(engine.playing, playing);
        engine.finishSeek();
        await leave(tester);
        await io(tester);
      });
    }

    testWidgets('and silent, is opened again once and not in a loop', (tester) async {
      answers['/api/files/f-i1/content'] = () => http.Response('', 200);
      await stream(tester);
      await tester.pump(const Duration(seconds: 1));
      for (var i = 0; i < 15; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      expect((opened(), panel.evaluate().length), (1, 0), reason: 'the server may be slow');
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      await io(tester);
      expect((opened(), panel.evaluate().length), (2, 0));
      for (var i = 0; i < 90; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      expect((opened(), panel.evaluate().length), (2, 1));
      await leave(tester);
      await io(tester);
    });

    testWidgets('and missing from the start, offers the downloads', (tester) async {
      PlayerScreen.createEngine = () {
        final engine = FakeEngine()..opens = false;
        engines.add(engine);
        return engine;
      };
      watched('i1');
      await start(tester, open: false);
      await tester.tap(find.text('Episode i1'));
      await io(tester);
      phone(tester).onNetwork(null);
      final engine = engines.single..errors.add('Failed to open http://127.0.0.1:4242/files/f-i1.');
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      expect(find.byType(SnackBar), findsNothing);
      expect(find.text("This video isn't downloaded"), findsOneWidget);
      expect(find.text('Connect to the internet to watch it.'), findsOneWidget);

      engine.opens = true;
      phone(tester).onNetwork(true);
      await io(tester);
      expect((panel.evaluate().length, engine.playing), (0, true));

      // With a network, an error is shown, but in plain words.
      engine.errors.add('Failed to open http://127.0.0.1:4242/files/f-i1.');
      await tester.pump();
      expect(find.text('This video could not be loaded.'), findsOneWidget);
      expect(find.textContaining('127.0.0.1'), findsNothing);
      await leave(tester);
      await io(tester);
    });

    testWidgets('and missing from the start, leads to the downloads', (tester) async {
      PlayerScreen.createEngine = () {
        final engine = FakeEngine()..opens = false;
        engines.add(engine);
        return engine;
      };
      watched('i1');
      await start(tester, open: false);
      await tester.tap(find.text('Episode i1'));
      await io(tester);
      phone(tester).onNetwork(null);
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      await tester.tap(find.descendant(of: panel, matching: find.text('Downloads')));
      await io(tester);
      await io(tester);
      expect(player, findsNothing);
      expect(find.byType(DownloadsScreen), findsOneWidget);
      await leave(tester);
      await io(tester);
    });

    testWidgets('and is opened again, does not get louder after it was heard', (tester) async {
      PlayerScreen.createEngine = () {
        final engine = FakeEngine(audio: true)..duration = const Duration(minutes: 24);
        engines.add(engine);
        return engine;
      };
      final late = Completer<Object?>();
      answers['/api/files/f-i1/previews'] = () => late.future;
      watched('i1');
      await start(tester, open: false);
      await tester.tap(find.text('Episode i1'));
      // Opening waits up to 500 ms for the loudness.
      await io(tester);
      await io(tester);
      final engine = engines.single;
      expect(engine.playing, isTrue);
      late.complete({
        'previewId': 'p',
        'state': 'ready',
        'images': null,
        'loudness': [-31],
      });
      await io(tester);
      engine
        ..ended = true
        ..states.add(EngineState.ended);
      await tester.pump();
      await tester.tap(find.descendant(of: find.byType(ConnectionLostPanel), matching: find.text('Try again')));
      await io(tester);
      expect(engine.calls.where((c) => c.startsWith('open')), hasLength(2));
      expect(engine.calls.where((c) => c.startsWith('gain') && c != 'gain 0.0'), isEmpty);
      await leave(tester);
      await io(tester);
    });
  });

  testWidgets('Back from direct folder playback refreshes combined completion at the same position', (tester) async {
    const folder = MediaPlace('r1', '', kind: 'stream');
    String name(int i) => '[2026-01-01T00-0$i-00.000Z] sample - part.ts';
    final first = WatchItem(
      itemId: 'i0',
      name: name(0),
      place: folder,
      file: FileEntry(name(0), fileId: 'f-i0', itemId: 'i0', sizeBytes: 100),
      durationMs: 60000,
      position: (ms: 20000, at: 100),
    );
    answers['/api/sync'] = () => answer([first]);
    answers['/api/roots'] = () => {
      'roots': [
        {'id': 'r1', 'name': 'Recordings', 'kind': 'stream'},
      ],
    };
    answers['/api/roots/r1/entries'] = () => {
      'path': '',
      'entries': [
        for (var i = 0; i < 2; i++)
          {'type': 'file', 'name': name(i), 'fileId': 'f-i$i', 'itemId': 'i$i', 'sizeBytes': 100},
      ],
    };
    var complete = false;
    answers['/api/items/i0/broadcast'] = () => {
      'revision': 'same',
      'durationMs': 120000,
      'watched': complete,
      'parts': [
        for (var i = 0; i < 2; i++) {'itemId': 'i$i', 'fileId': 'f-i$i', 'offsetMs': i * 60000, 'durationMs': 60000},
      ],
    };
    downloads = [
      {...download('i0'), 'name': name(0), 'kind': 'stream', 'folder': ''},
    ];
    await start(tester, open: false);
    expect(find.text('Continue'), findsOneWidget);
    await tester.tap(find.widgetWithText(ListTile, 'Recordings'));
    await tester.pumpAndSettle();
    await tester.tap(find.text(name(0)));
    await tester.pumpAndSettle();
    expect(player, findsOneWidget);
    complete = true;
    tester.state<NavigatorState>(find.byType(Navigator)).pop();
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.arrow_back));
    await tester.pumpAndSettle();
    expect(find.text('Continue'), findsNothing);
    expect(find.text('Recordings'), findsOneWidget);
    await leave(tester);
  });

  testWidgets('syncing marks on sibling recordings without positions refreshes Continue without refetching on no-ops', (
    tester,
  ) async {
    const folder = MediaPlace('r1', '', kind: 'stream');
    String name(int i) => '[2026-01-01T00-0$i-00.000Z] sample - part.ts';
    FileEntry entry(int i) => FileEntry(name(i), fileId: 'f-i$i', itemId: 'i$i', sizeBytes: 100);
    final first = WatchItem(
      itemId: 'i0',
      name: name(0),
      place: folder,
      file: entry(0),
      durationMs: 60000,
      position: (ms: 20000, at: 100),
    );
    var syncedItems = <WatchItem>[first];
    var complete = false;
    var broadcastCalls = 0;
    answers['/api/sync'] = () => answer(syncedItems);
    answers['/api/roots'] = () => {
      'roots': [
        {'id': 'r1', 'name': 'Recordings', 'kind': 'stream'},
      ],
    };
    answers['/api/roots/r1/entries'] = () => {
      'path': '',
      'entries': [
        for (var i = 0; i < 3; i++)
          {'type': 'file', 'name': name(i), 'fileId': 'f-i$i', 'itemId': 'i$i', 'sizeBytes': 100},
      ],
    };
    answers['/api/items/i0/broadcast'] = () {
      broadcastCalls++;
      return {
        'revision': 'same',
        'durationMs': 180000,
        'watched': complete,
        'parts': [
          for (var i = 0; i < 3; i++) {'itemId': 'i$i', 'fileId': 'f-i$i', 'offsetMs': i * 60000, 'durationMs': 60000},
        ],
      };
    };

    await start(tester, open: false);
    expect(find.text('Continue'), findsOneWidget);
    expect(broadcastCalls, 1);

    // A no-op sync must not refetch broadcast metadata.
    syncedItems = const [];
    await running!.sync();
    await tester.pumpAndSettle();
    expect(broadcastCalls, 1);

    // Marking one sibling watched leaves the unfinished broadcast visible.
    await tester.tap(find.widgetWithText(ListTile, 'Recordings'));
    await tester.pumpAndSettle();
    syncedItems = [
      WatchItem(itemId: 'i1', name: name(1), place: folder, file: entry(1), watched: true, markedWatchedAt: 200),
    ];
    await tester.longPress(find.text(name(1)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Mark watched'));
    await tester.pumpAndSettle();
    expect(broadcastCalls, 2);
    await tester.tap(find.byIcon(Icons.arrow_back));
    await tester.pumpAndSettle();
    expect(find.text('Continue'), findsOneWidget);

    // Marking the final sibling watched hides the completed broadcast.
    await tester.tap(find.widgetWithText(ListTile, 'Recordings'));
    await tester.pumpAndSettle();
    complete = true;
    syncedItems = [
      WatchItem(itemId: 'i2', name: name(2), place: folder, file: entry(2), watched: true, markedWatchedAt: 300),
    ];
    await tester.longPress(find.text(name(2)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Mark watched'));
    await tester.pumpAndSettle();
    expect(broadcastCalls, 3);
    await tester.tap(find.byIcon(Icons.arrow_back));
    await tester.pumpAndSettle();
    expect(find.text('Continue'), findsNothing);

    // Marking a sibling unwatched brings the broadcast back to Continue.
    await tester.tap(find.widgetWithText(ListTile, 'Recordings'));
    await tester.pumpAndSettle();
    complete = false;
    syncedItems = [
      WatchItem(itemId: 'i2', name: name(2), place: folder, file: entry(2), watched: false, markedUnwatchedAt: 400),
    ];
    await tester.longPress(find.text(name(2)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Mark unwatched'));
    await tester.pumpAndSettle();
    expect(broadcastCalls, 4);
    await tester.tap(find.byIcon(Icons.arrow_back));
    await tester.pumpAndSettle();
    expect(find.text('Continue'), findsOneWidget);
    await leave(tester);
  });

  testWidgets('startup auto-open refreshes stale broadcast discovery after queued sibling mark syncs', (tester) async {
    const folder = MediaPlace('r1', '', kind: 'stream');
    String name(int i) => '[2026-01-01T00-0$i-00.000Z] sample - part.ts';
    FileEntry entry(int i) => FileEntry(name(i), fileId: 'f-i$i', itemId: 'i$i', sizeBytes: 100);
    final first = WatchItem(
      itemId: 'i0',
      name: name(0),
      place: folder,
      file: entry(0),
      durationMs: 60000,
      position: (ms: 20000, at: 100),
    );
    store
      ..apply(answer([first]), sent: const [], clockOffset: 0)
      ..remember('i1', entry(1), folder)
      ..mark('i1', watched: true);

    var complete = false;
    var broadcastCalls = 0;
    final syncGate = Completer<Object?>();
    answers['/api/sync'] = () => syncGate.future;
    answers['/api/items/i0/broadcast'] = () {
      broadcastCalls++;
      return {
        'revision': 'same',
        'durationMs': 120000,
        'watched': complete,
        'parts': [
          for (var i = 0; i < 2; i++) {'itemId': 'i$i', 'fileId': 'f-i$i', 'offsetMs': i * 60000, 'durationMs': 60000},
        ],
      };
    };

    await start(tester);
    expect(broadcastCalls, 1, reason: 'initial discovery ran before startup sync settled');
    expect(player, findsNothing);

    complete = true;
    syncGate.complete(
      answer([
        WatchItem(itemId: 'i1', name: name(1), place: folder, file: entry(1), watched: true, markedWatchedAt: 200),
      ]),
    );
    await tester.pumpAndSettle();

    expect(broadcastCalls, 2);
    expect(player, findsNothing);
    expect(find.text('Continue'), findsNothing);
    await leave(tester);
  });

  testWidgets('file lists show progress and the watched mark, and the menu changes it', (tester) async {
    answers['/api/roots'] = () => {
      'roots': [
        {'id': 'r1', 'name': 'Anime', 'kind': 'anime'},
      ],
    };
    answers['/api/roots/r1/entries'] = () => {
      'path': 'Season 1',
      'entries': [
        for (final id in ['i1', 'i2'])
          {'type': 'file', 'name': 'Episode $id.mkv', 'fileId': 'f-$id', 'itemId': id, 'sizeBytes': 100},
      ],
    };
    watched('i1', minutes: 6);
    await start(tester, open: false);
    await tester.tap(find.widgetWithText(ListTile, 'Anime'));
    await tester.pumpAndSettle();
    final progress = find.byWidgetPredicate((w) => w is LinearProgressIndicator && w.value == 0.25);
    expect(progress, findsOneWidget);
    expect(find.bySemanticsLabel('Watched'), findsNothing);

    await tester.longPress(find.text('Episode i2.mkv'));
    await tester.pumpAndSettle();
    expect(find.text('Mark unwatched'), findsNothing);
    await tester.tap(find.text('Mark watched'));
    await tester.pumpAndSettle();
    expect(store.item('i2')!.watched, isTrue);
    expect(find.byIcon(Icons.check_circle), findsOneWidget);

    await tester.longPress(find.text('Episode i2.mkv'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Mark unwatched'));
    await tester.pumpAndSettle();
    expect(store.item('i2')!.watched, isFalse);
    expect(store.unsent().changes.map((c) => c['type']), ['position', 'markWatched', 'markUnwatched']);
    await leave(tester);
  });

  testWidgets('after signing out nothing of the last user is shown or sent', (tester) async {
    final stores = <String?, WatchStore>{};
    watched('i1');
    stores['one'] = store;
    final api = await signedIn(username: 'one');
    // The server cannot be reached, so the position cannot be sent either.
    Future<void> show(Api? api) async {
      await tester.pumpWidget(
        VokomaApp(
          key: UniqueKey(),
          store: MemoryTokenStore(),
          initialApi: api,
          updatesChecked: Completer<void>().future,
          openWatchStore: (api) => stores[api.username] ??= NativeWatchStore.inMemory(),
        ),
      );
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 100));
    }

    await show(api);
    expect(find.text('Episode i1'), findsOneWidget);
    await tester.tap(find.byType(PopupMenuButton<void>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Sign out'));
    await tester.pumpAndSettle();
    expect(find.byType(BrowserScreen), findsNothing);
    expect(find.text('Episode i1'), findsNothing);

    await show(await signedIn(username: 'two'));
    expect(find.byType(BrowserScreen), findsOneWidget);
    expect(find.text('Continue'), findsNothing);
    expect(stores['two']!.hasUnsent, isFalse);

    await show(await signedIn(username: 'one'));
    expect(find.text('Episode i1'), findsOneWidget, reason: 'the first user gets everything back');
    expect(stores['one']!.hasUnsent, isTrue);
    await leave(tester);
  });
}
