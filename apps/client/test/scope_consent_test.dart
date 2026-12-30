import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vokoma/api/api.dart';
import 'package:vokoma/api/token_store.dart';
import 'package:vokoma/engine/player_engine.dart';
import 'package:vokoma/features/downloads/downloads.dart';
import 'package:vokoma/features/player/broadcast.dart';
import 'package:vokoma/features/player/player_screen.dart';
import 'package:vokoma/features/player/player_settings.dart';
import 'package:vokoma/features/player/touch/touch_player.dart';
import 'package:vokoma/platform/player_host.dart';
import 'package:vokoma/sync/sync_client.dart';
import 'package:vokoma/sync/watch_state.dart';
import 'package:vokoma/sync/native_watch_store.dart';

import 'fake_engine.dart';
import 'fake_server.dart';

void main() {
  late FakeEngine engine;
  late Api api;
  late SyncClient sync;
  late Downloads downloads;
  late Json queue;

  /// The commands that Android got, without asking for its state.
  final commands = <Json>[];

  /// Requests for the next downloads; the lookup of the scope is one, too.
  final lookups = <Uri>[];

  /// The server's answer to them.
  late FutureOr<http.Response> Function() answer;

  /// Why Android refuses to queue anything.
  String? refusal;

  /// Holds back Android's answer to a request to queue something.
  Completer<void>? answering;

  /// How often the player led to the downloads.
  var shown = 0;

  Json page(String kind) => {
    'scope': kind == 'stream'
        ? {'rootId': 'r1', 'kind': 'stream', 'title': null, 'seriesKey': null, 'channel': 'Example'}
        : {'rootId': 'r1', 'kind': 'anime', 'title': 'Sky', 'seriesKey': 'sky', 'channel': null},
    'candidates': [
      for (final n in [1, 2])
        {
          'itemId': 'i$n',
          'fileId': 'f$n',
          'name': 'Video $n.mkv',
          'folder': 'Folder',
          'sizeBytes': 100,
          'season': kind == 'stream' ? null : 1,
          'episode': kind == 'stream' ? null : n,
          'watched': false,
        },
    ],
    'nextCursor': null,
  };
  void serve(Json body) => answer = () => http.Response(jsonEncode(body), 200);

  List<Object?> queued() => [
    for (final command in commands)
      if (command['action'] == 'enqueue')
        for (final file in command['files'] as List) file['id'],
  ];

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    PlayerSettings.reset();
    commands.clear();
    lookups.clear();
    refusal = null;
    answering = null;
    shown = 0;
    serve(page('anime'));
    final earlier = PlayerScreen.createEngine;
    PlayerScreen.createEngine = () => engine = FakeEngine()..duration = const Duration(minutes: 24);
    addTearDown(() => PlayerScreen.createEngine = earlier);
    // The first video is saved, so that playing it needs no server.
    queue = {
      'skipped': 0,
      'count': 3,
      'folders': <String, Object?>{},
      'items': [
        {
          'id': 'f1',
          'itemId': 'i1',
          'name': 'Video 1.mkv',
          'size': 100,
          'bytes': 100,
          'status': 'completed',
          'path': '/videos/Video 1.mkv',
          'rootId': 'r1',
          'folder': 'Folder',
        },
      ],
    };
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SecureTokenStore.channel, (call) async {
      final command = jsonDecode(call.arguments as String) as Json;
      if (command['action'] != 'snapshot') commands.add(command);
      if (command['action'] == 'enqueue') await answering?.future;
      if (refusal case final message? when command['action'] == 'enqueue') {
        throw PlatformException(code: 'downloads', message: message);
      }
      return jsonEncode(queue);
    });
    addTearDown(() => messenger.setMockMethodCallHandler(SecureTokenStore.channel, null));
    api = (await Api.restore(
      MemoryTokenStore()
        ..session = StoredSession(server: Uri.https('media.example'), refreshToken: 'r', deviceId: 'd', username: 'u'),
      client: MockClient((request) async {
        final path = request.url.path;
        if (path == '/api/auth/refresh') {
          return http.Response(
            jsonEncode({'accessToken': 'a', 'expiresInSeconds': 900, 'refreshToken': 'r', 'deviceId': 'd'}),
            200,
          );
        }
        if (!path.endsWith('/download-candidates')) throw http.ClientException('offline');
        lookups.add(request.url);
        return answer();
      }),
    ))!;
    sync = SyncClient(api, NativeWatchStore.inMemory());
    downloads = Downloads(api.server, sync.store);
  });

  PlayerHostEvents phone(WidgetTester tester) => tester.state(find.byType(PlayerScreen)) as PlayerHostEvents;

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> open(
    WidgetTester tester, {
    String kind = 'anime',
    bool play = true,
    bool requireLocal = false,
    BroadcastTimeline? verified,
    List<Json>? listing,
  }) async {
    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: Text('Library'))));
    unawaited(
      playFile(
        tester.element(find.text('Library')),
        api,
        const FileEntry('Video 1.mkv', fileId: 'f1', itemId: 'i1', sizeBytes: 100),
        downloads,
        sync: sync,
        place: MediaPlace('r1', 'Folder', kind: kind),
        listing: listing,
        play: play,
        requireLocal: requireLocal,
        verified: verified,
        onDownloads: () => shown++,
      ),
    );
    await settle(tester);
    expect(find.byType(PlayerScreen), findsOneWidget);
    // A saved copy needs a free network for anything else.
    phone(tester).onNetwork(true);
    await tester.pump();
  }

  /// Two seconds of playback, and then until the controls have hidden.
  Future<void> watch(WidgetTester tester, {bool hide = true}) async {
    final from = engine.position;
    for (var i = 0; i <= 4; i++) {
      engine
        ..position = from + Duration(milliseconds: 500 * i)
        ..positions.add(engine.position);
    }
    await settle(tester);
    if (!hide) return;
    await tester.pump(const Duration(seconds: 4));
    await tester.pump(const Duration(milliseconds: 200));
  }

  void leavePlayer(WidgetTester tester) => tester.state<NavigatorState>(find.byType(Navigator)).pop();

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    downloads.dispose();
    sync.close();
    api.close();
    await tester.pump(const Duration(seconds: 1));
  }

  final question = find.text('Download the next videos of Sky?');
  final yes = find.widgetWithText(TextButton, 'Download');
  final no = find.widgetWithText(TextButton, 'No');
  testWidgets('asks once after real playback, and Yes queues now and the next time', (tester) async {
    await open(tester);
    expect(engine.playing, isTrue);
    expect(lookups, isEmpty, reason: 'nothing has been shown yet');
    engine.positions.add(const Duration(minutes: 5));
    await settle(tester);
    expect(lookups, isEmpty, reason: 'a jump is not playback');
    await watch(tester);
    expect(question, findsOneWidget);
    expect(engine.playing, isTrue);
    expect(queued(), isEmpty);

    await tester.tap(yes);
    await settle(tester);
    expect(question, findsNothing);
    expect(queued(), ['f2']);
    expect(downloads.consent(downloads.rememberedScopes.single), isTrue);
    expect(find.byType(SnackBar), findsNothing);

    leavePlayer(tester);
    await settle(tester);
    await open(tester);
    await watch(tester);
    expect(question, findsNothing);
    expect(queued(), ['f2', 'f2']);
    await close(tester);
  });

  testWidgets('No is remembered and leaves the folder option alone', (tester) async {
    const place = MediaPlace('r1', 'Folder', kind: 'anime');
    final listing = [
      for (final n in [1, 2])
        describeFile(FileEntry('Video $n.mkv', fileId: 'f$n', itemId: 'i$n', sizeBytes: 100), place),
    ];
    queue['folders'] = {folderKey(place): listing};
    await open(tester, listing: listing);
    expect(queued(), ['f2'], reason: 'the folder does not wait for an answer');
    await watch(tester);
    await tester.tap(no);
    await settle(tester);
    expect(queued(), ['f2']);
    leavePlayer(tester);
    await settle(tester);
    await open(tester, listing: listing);
    await watch(tester);
    expect(question, findsNothing);
    expect(queued(), ['f2', 'f2']);
    await close(tester);
  });

  testWidgets('leaving without an answer asks again', (tester) async {
    for (var i = 0; i < 2; i++) {
      await open(tester);
      await watch(tester);
      expect(question, findsOneWidget);
      leavePlayer(tester);
      await settle(tester);
      expect(question, findsNothing);
      expect(downloads.rememberedScopes, isEmpty);
    }
    await close(tester);
  });

  testWidgets('a video opened paused asks nothing until the user plays it', (tester) async {
    await open(tester, play: false);
    await watch(tester);
    expect(lookups, isEmpty);
    await engine.play();
    await watch(tester);
    expect(question, findsOneWidget);
    await close(tester);
  });

  testWidgets('a saved video opened from Downloads looks nothing up', (tester) async {
    await open(tester, requireLocal: true);
    await watch(tester);
    expect(engine.playing, isTrue);
    expect(lookups, isEmpty);
    await close(tester);
  });

  testWidgets('waits for the end of picture-in-picture and dialogs', (tester) async {
    await open(tester);
    phone(tester).onPictureInPicture(true);
    await tester.pump();
    await watch(tester);
    expect(lookups, isEmpty);
    phone(tester).onPictureInPicture(false);
    await tester.pump();

    unawaited(
      showDialog<void>(
        context: tester.element(find.byType(PlayerScreen)),
        builder: (_) => const AlertDialog(title: Text('Dialog')),
      ),
    );
    await settle(tester);
    await watch(tester);
    expect(lookups, isEmpty);
    leavePlayer(tester); // Only the dialog.
    await settle(tester);
    await watch(tester);
    expect(question, findsOneWidget);

    // The small window has no room for a question that is already there.
    phone(tester).onPictureInPicture(true);
    await tester.pump();
    expect(question, findsNothing);
    phone(tester).onPictureInPicture(false);
    await tester.pump();
    expect(question, findsOneWidget);
    await close(tester);
  });

  testWidgets('recovered playback asks nothing until the user plays again', (tester) async {
    await open(tester);
    engine.failures.add(engine.uri!);
    await settle(tester);
    await tester.tap(find.text('Try again'));
    await settle(tester);
    expect(engine.playing, isTrue);
    await watch(tester);
    expect(lookups, isEmpty);
    await engine.pause();
    await engine.play();
    await tester.pump();
    await watch(tester);
    expect(question, findsOneWidget);
    await close(tester);
  });

  testWidgets('an answer of the server after the player has closed shows nothing', (tester) async {
    final late = Completer<http.Response>();
    answer = () => late.future;
    await open(tester);
    await watch(tester);
    expect(lookups, hasLength(1));
    leavePlayer(tester);
    await settle(tester);
    late.complete(http.Response(jsonEncode(page('anime')), 200));
    await settle(tester);
    expect(question, findsNothing);
    expect(queued(), isEmpty);
    await close(tester);
  });

  testWidgets('a saved video on a metered network looks nothing up without the consent for it', (tester) async {
    await open(tester);
    phone(tester).onNetwork(false);
    await tester.pump();
    await watch(tester);
    expect(engine.playing, isTrue);
    expect(lookups, isEmpty);
    phone(tester).onNetwork(true);
    await tester.pump();
    await watch(tester);
    expect(question, findsOneWidget);
    phone(tester).onNetwork(false);
    await tester.pump();
    expect(question, findsNothing);
    await close(tester);
  });

  /// What can begin during a lookup, and how it ends.
  final interruptions = <String, (void Function(WidgetTester), Future<void> Function(WidgetTester))>{
    'picture-in-picture': (
      (tester) => phone(tester).onPictureInPicture(true),
      (tester) async => phone(tester).onPictureInPicture(false),
    ),
    'a metered network': ((tester) => phone(tester).onNetwork(false), (tester) async => phone(tester).onNetwork(true)),
    'a dialog': (
      (tester) => unawaited(
        showDialog<void>(
          context: tester.element(find.byType(PlayerScreen)),
          builder: (_) => const AlertDialog(title: Text('Dialog')),
        ),
      ),
      (tester) async => leavePlayer(tester),
    ),
    'recovery': (
      (tester) => engine.failures.add(engine.uri!),
      (tester) async {
        await tester.tap(find.text('Try again'));
        await settle(tester);
        await engine.pause();
        await engine.play();
      },
    ),
  };
  for (final MapEntry(key: name, value: (begin, end)) in interruptions.entries) {
    testWidgets('$name during the lookup ends it until more playback', (tester) async {
      final late = Completer<http.Response>();
      answer = () => late.future;
      await open(tester);
      await watch(tester);
      expect(lookups, hasLength(1));
      begin(tester);
      // The answer comes before the next frame.
      late.complete(http.Response(jsonEncode(page('anime')), 200));
      await settle(tester);
      expect(question, findsNothing);
      serve(page('anime'));
      await end(tester);
      await settle(tester);
      expect(question, findsNothing);
      expect(lookups, hasLength(1));
      await watch(tester);
      expect(question, findsOneWidget);
      expect(lookups, hasLength(2));
      await close(tester);
    });

    testWidgets('$name between two pages queues nothing until more playback', (tester) async {
      await open(tester);
      await watch(tester);
      final late = Completer<http.Response>();
      final first = {...page('anime'), 'nextCursor': 'more'};
      first['candidates'] = [(first['candidates'] as List).first];
      final second = page('anime');
      second['candidates'] = [(second['candidates'] as List).last];
      answer = () =>
          lookups.last.queryParameters['cursor'] == null ? http.Response(jsonEncode(first), 200) : late.future;
      await tester.tap(yes);
      await settle(tester);
      expect(lookups.last.queryParameters['cursor'], 'more');
      begin(tester);
      late.complete(http.Response(jsonEncode(second), 200));
      await settle(tester);
      expect(queued(), isEmpty);
      serve(page('anime'));
      await end(tester);
      await settle(tester);
      expect(queued(), isEmpty);
      await watch(tester);
      expect(question, findsNothing, reason: 'the answer is remembered');
      expect(queued(), ['f2']);
      await close(tester);
    });
  }

  for (final MapEntry(key: name, value: (begin, end)) in interruptions.entries) {
    for (final native in [true, false]) {
      testWidgets('$name while Android queues holds back ${native ? 'its error' : 'a full budget'}, without a retry', (
        tester,
      ) async {
        await open(tester);
        await watch(tester);
        final held = answering = Completer<void>();
        await tester.tap(yes);
        await settle(tester);
        expect(queued(), ['f2']);
        final before = lookups.length;
        begin(tester);
        if (native) {
          refusal = 'Storage is unavailable';
        } else {
          queue['skipped'] = 1;
        }
        held.complete();
        await settle(tester);
        expect(find.byType(SnackBar), findsNothing);
        await end(tester);
        await settle(tester);
        expect(find.textContaining(native ? 'Storage is unavailable' : 'exceed your budget'), findsOneWidget);
        await watch(tester);
        expect(queued(), ['f2']);
        expect(lookups, hasLength(before));
        await close(tester);
      });
    }
  }

  Future<Completer<void>> confirmAcrossParts(WidgetTester tester) async {
    // Parts 1 and 3 are saved. The real enqueue command is for the next
    // recording (2), independent of the switch to the second saved part.
    const place = MediaPlace('r1', 'Folder', kind: 'stream');
    const next = FileEntry('Video 3.mkv', fileId: 'f3', itemId: 'i3', sizeBytes: 100);
    sync.store.remember('i3', next, place);
    queue['smaller'] = false;
    queue['items'] = [
      ...queue['items'] as List,
      {...describeFile(next, place), 'status': 'completed', 'path': '/videos/Video 3.mkv'},
    ];
    final timeline = BroadcastTimeline.fromJson('i1', {
      'revision': 'one',
      'durationMs': 60000,
      'watched': false,
      'parts': [
        {'itemId': 'i1', 'fileId': 'f1', 'durationMs': 30000, 'offsetMs': 0},
        {'itemId': 'i3', 'fileId': 'f3', 'durationMs': 30000, 'offsetMs': 30000},
      ],
    });
    serve(page('stream'));
    await open(tester, kind: 'stream', verified: timeline);
    await watch(tester);
    final held = answering = Completer<void>();
    await tester.tap(yes);
    await settle(tester);
    expect(queued(), ['f2']);
    return held;
  }

  for (final timing in ['before', 'during', 'after']) {
    testWidgets('a confirmed enqueue failure arriving $timing a part switch is shown once', (tester) async {
      final held = await confirmAcrossParts(tester);
      final before = lookups.length;
      final controller = tester.widget<TouchPlayer>(find.byType(TouchPlayer)).controller;
      refusal = 'Storage is unavailable';
      if (timing == 'before') {
        phone(tester).onNetwork(false);
        held.complete();
        await settle(tester);
        expect(find.byType(SnackBar), findsNothing);
      }
      engine.opens = false;
      controller.touchSeek(const Duration(seconds: 31));
      await settle(tester);
      expect(controller.switching, isTrue);
      expect(tester.widget<TouchPlayer>(find.byType(TouchPlayer)).offer, isNull);
      if (timing == 'during') {
        held.complete();
        await settle(tester);
      }
      expect(find.byType(SnackBar), findsNothing);
      engine.tracks = const [MediaTrack(id: '1', kind: TrackKind.video)];
      engine.tracksOpened.add(engine.tracks);
      await settle(tester);
      expect(controller.activePart!.itemId, 'i3');
      if (timing == 'after') {
        expect(find.byType(SnackBar), findsNothing);
        held.complete();
        await settle(tester);
      }
      if (timing == 'before') {
        expect(find.byType(SnackBar), findsNothing);
        phone(tester).onNetwork(true);
        await settle(tester);
      }
      expect(find.text('Storage is unavailable'), findsOneWidget);
      final messenger = ScaffoldMessenger.of(tester.element(find.byType(PlayerScreen)));
      messenger.removeCurrentSnackBar();
      phone(tester).onNetwork(false);
      await settle(tester);
      phone(tester).onNetwork(true);
      await settle(tester);
      expect(find.byType(SnackBar), findsNothing);
      expect(queued(), ['f2']);
      expect(lookups, hasLength(before));
      expect(tester.takeException(), isNull);
      await close(tester);
    });
  }

  testWidgets('a confirmed enqueue finishing after player disposal has no listener', (tester) async {
    final held = await confirmAcrossParts(tester);
    leavePlayer(tester);
    await settle(tester);
    refusal = 'Storage is unavailable';
    held.complete();
    await settle(tester);
    expect(find.byType(SnackBar), findsNothing);
    expect(tester.takeException(), isNull);
    expect(queued(), ['f2']);
    await close(tester);
  });

  testWidgets('the message still leads to Downloads after Back, and closes no other page', (tester) async {
    await open(tester);
    await watch(tester);
    refusal = 'Storage is unavailable';
    await tester.tap(yes);
    await settle(tester);
    leavePlayer(tester);
    await settle(tester);
    expect(find.byType(PlayerScreen, skipOffstage: false), findsNothing);
    unawaited(
      tester
          .state<NavigatorState>(find.byType(Navigator))
          .push(
            PageRouteBuilder<void>(
              transitionDuration: Duration.zero,
              pageBuilder: (_, _, _) => const Scaffold(body: Text('Another page')),
            ),
          ),
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.widgetWithText(SnackBarAction, 'Downloads'));
    await tester.pump();
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(shown, 1);
    expect(find.text('Another page'), findsOneWidget);
    await close(tester);
  });

  for (final native in [true, false]) {
    testWidgets('after Download, ${native ? 'an error of Android' : 'a full budget'} is shown and leads to Downloads', (
      tester,
    ) async {
      await open(tester);
      await watch(tester);
      if (native) {
        refusal = 'Storage is unavailable';
      } else {
        queue['skipped'] = 1;
      }
      await tester.tap(yes);
      await settle(tester);
      expect(find.textContaining(native ? 'Storage is unavailable' : 'exceed your budget'), findsOneWidget);
      expect(engine.playing, isTrue);
      await tester.tap(find.widgetWithText(SnackBarAction, 'Downloads'));
      await settle(tester);
      expect(find.byType(PlayerScreen), findsNothing);
      expect(shown, 1);

      // Without a new answer it does not come up with every video.
      await open(tester);
      await watch(tester, hide: false);
      expect(queued(), ['f2', 'f2']);
      expect(find.byType(SnackBar), findsNothing);
      await close(tester);
    });
  }

  testWidgets('a server error after Download is shown', (tester) async {
    await open(tester);
    await watch(tester);
    answer = () => http.Response('{}', 500);
    await tester.tap(yes);
    await settle(tester);
    expect(find.textContaining('Could not queue the next videos'), findsOneWidget);
    expect(engine.playing, isTrue);
    await close(tester);
  });

  testWidgets('the question makes room for the controls', (tester) async {
    await open(tester);
    await watch(tester);
    expect(question, findsOneWidget);
    await tester.tapAt(tester.getCenter(find.byType(PlayerScreen)));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byTooltip('Back'), findsOneWidget);
    expect(question, findsNothing);
    await tester.pump(const Duration(seconds: 4));
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.byTooltip('Back'), findsNothing);
    expect(question, findsOneWidget);
    await close(tester);
  });

  for (final status in [404, 500]) {
    testWidgets('a lookup with status $status leaves playback alone', (tester) async {
      answer = () => http.Response('{}', status);
      await open(tester);
      await watch(tester);
      expect(lookups, isNotEmpty);
      expect(question, findsNothing);
      expect(find.byType(SnackBar), findsNothing);
      expect(engine.playing, isTrue);
      await close(tester);
    });
  }

  for (final listed in [false, true]) {
    testWidgets('a stream ${listed ? 'uses the size in the listing' : 'without a smaller copy is not queued'}', (
      tester,
    ) async {
      serve(page('stream'));
      const place = MediaPlace('r1', 'Folder', kind: 'stream');
      await open(
        tester,
        kind: 'stream',
        listing: [
          if (listed)
            describeFile(
              const FileEntry('Video 2.mkv', fileId: 'f2', itemId: 'i2', sizeBytes: 100, smallerCopyBytes: 30),
              place,
            ),
        ],
      );
      await watch(tester);
      expect(find.text('Download the next videos of Example?'), findsOneWidget);
      await tester.tap(yes);
      await settle(tester);
      expect(queued(), listed ? ['f2'] : isEmpty);
      expect(find.textContaining('1 stream was not queued'), listed ? findsNothing : findsOneWidget);
      expect(engine.playing, isTrue);
      await close(tester);
    });
  }

  testWidgets('the settings change and forget an answer', (tester) async {
    tester.view.physicalSize = const Size(400, 2000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    downloads.setConsent((await downloads.downloadScope(api, 'i1'))!, true);
    await tester.pumpWidget(MaterialApp(home: PlayerSettingsScreen(phone: true, downloads: downloads)));
    await tester.pumpAndSettle();
    final row = find.widgetWithText(ListTile, 'Sky');
    final toggle = find.descendant(of: row, matching: find.byType(Switch));
    expect(tester.widget<Switch>(toggle).value, isTrue);
    for (final value in [false, true]) {
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(tester.widget<Switch>(toggle).value, value);
      expect(downloads.consent(downloads.rememberedScopes.single), value);
    }
    await tester.tap(find.byTooltip('Forget and ask again'));
    await tester.pumpAndSettle();
    expect(row, findsNothing);
    expect(downloads.rememberedScopes, isEmpty);
    expect(commands, isEmpty, reason: 'neither the queue nor the folders change');
    await close(tester);
  });
}
