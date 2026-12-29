import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vokoma/api/api.dart';
import 'package:vokoma/api/token_store.dart';
import 'package:vokoma/features/downloads/downloads.dart';
import 'package:vokoma/features/player/player_screen.dart';
import 'package:vokoma/features/player/player_settings.dart';
import 'package:vokoma/platform/player_host.dart';
import 'package:vokoma/sync/sync_client.dart';
import 'package:vokoma/sync/watch_state.dart';
import 'package:vokoma/sync/watch_store.dart';

import 'fake_engine.dart';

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

  Json page(String kind, {int? copySize}) => {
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
          'copySize': ?copySize,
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
    sync = SyncClient(api, WatchStore.inMemory());
    downloads = Downloads(api.server, sync.store);
  });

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
      ),
    );
    await settle(tester);
    expect(find.byType(PlayerScreen), findsOneWidget);
  }

  /// Two seconds of playback.
  Future<void> watch(WidgetTester tester) async {
    final from = engine.position;
    for (var i = 0; i <= 4; i++) {
      engine
        ..position = from + Duration(milliseconds: 500 * i)
        ..positions.add(engine.position);
    }
    await settle(tester);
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
  PlayerHostEvents phone(WidgetTester tester) => tester.state(find.byType(PlayerScreen)) as PlayerHostEvents;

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
