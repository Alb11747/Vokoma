import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vokoma/api/api.dart';
import 'package:vokoma/api/token_store.dart';
import 'package:vokoma/features/player/player_controller.dart';
import 'package:vokoma/features/player/player_screen.dart';
import 'package:vokoma/features/player/player_settings.dart';
import 'package:vokoma/features/player/touch/player_menu.dart';
import 'package:vokoma/sync/sync_client.dart';
import 'package:vokoma/sync/native_watch_store.dart';

import 'fake_engine.dart';
import 'fake_server.dart';

void main() {
  Future<PlayerSettings> load([Map<String, Object>? stored]) {
    if (stored != null) SharedPreferences.setMockInitialValues(stored);
    PlayerSettings.reset();
    return PlayerSettings.load();
  }

  List<int> jumps(PlayerSettings s) => [for (final j in ArrowJump.values) s.arrowJump(j).inSeconds];

  test('the defaults', () async {
    final s = await load({});
    expect(jumps(s), [5, 30, 90, 1]);
    expect(s.doubleTapSeek, const Duration(seconds: 10));
    expect((s.holdSpeed, s.speedStep, s.maxSpeed), (2.0, 0.1, 4.0));
  });

  test('values stored by earlier versions still count', () async {
    final s = await load({'player.doubleTapSeconds': 30, 'player.holdSpeed': 3.0});
    expect((s.doubleTapSeek.inSeconds, s.holdSpeed), (30, 3.0));
  });

  test('changes are still there after a restart', () async {
    var s = await load({});
    for (final (i, jump) in ArrowJump.values.indexed) {
      await s.setArrowJump(jump, PlayerSettings.arrowSeconds[i + 4]);
    }
    await s.setDoubleTapSeek(20);
    await s.setHoldSpeed(2.5);
    await s.setSpeedStep(0.25);
    await s.setMaxSpeed(3);
    s = await load();
    expect(jumps(s), [10, 15, 20, 30]);
    expect((s.doubleTapSeek.inSeconds, s.holdSpeed, s.speedStep, s.maxSpeed), (20, 2.5, 0.25, 3.0));
    final keys = s.keySteps;
    expect([keys.seek, keys.seekShift, keys.seekCtrl, keys.seekAlt].map((d) => d.inSeconds), [
      10,
      15,
      20,
      30,
    ], reason: 'each key has its own size');
    expect(keys.speed, 0.25);
  });

  test('a stored value that is no choice counts as not set', () async {
    final s = await load({
      'player.doubleTapSeconds': -7,
      'player.arrowSeconds': 0,
      'player.holdSpeed': 99.0,
      'player.speedStep': 0.0,
      'player.maxSpeed': 0.1,
    });
    expect((s.doubleTapSeek.inSeconds, jumps(s).first), (10, 5));
    expect((s.holdSpeed, s.speedStep, s.maxSpeed), (2.0, 0.1, 4.0));
  });

  test('a lower maximum limits the hold speed and a higher one brings it back', () async {
    final s = await load({'player.holdSpeed': 3.0});
    await s.setMaxSpeed(1.5);
    expect(s.holdSpeed, 1.5);
    await s.setMaxSpeed(4);
    expect(s.holdSpeed, 3.0);
  });

  test('all speeds on offer survive the rounding of the player', () async {
    final engine = FakeEngine();
    final c = PlayerController(engine);
    addTearDown(c.dispose);
    for (final speed in PlayerSettings.holdSpeeds) {
      expect(await c.setSpeed(speed), speed);
    }
    for (final step in PlayerSettings.speedSteps) {
      expect(await c.setSpeed(1 + step), closeTo(1 + step, 1e-9));
    }
  });

  for (final phone in [true, false]) {
    testWidgets('the settings screen changes them on a ${phone ? 'phone' : 'computer'}', (tester) async {
      tester.view.physicalSize = const Size(400, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final s = await load({'player.holdSpeed': 3.0});
      await tester.pumpWidget(MaterialApp(home: PlayerSettingsScreen(phone: phone)));
      await tester.pumpAndSettle();

      Finder shown(String title, String value) =>
          find.descendant(of: find.widgetWithText(ListTile, title), matching: find.text(value).hitTestable());
      Future<void> choose(String title, String from, String to) async {
        await tester.tap(shown(title, from));
        await tester.pumpAndSettle();
        await tester.tap(find.text(to).hitTestable().last);
        await tester.pumpAndSettle();
        expect(shown(title, to), findsOneWidget);
      }

      await choose('Double-tap', '10 s', '15 s');
      await choose('Arrow keys', '5 s', '3 s');
      await choose('Shift + arrow keys', '30 s', '45 s');
      await choose('Ctrl + arrow keys', '90 s', '60 s');
      await choose('Alt + arrow keys', '1 s', '2 s');
      await choose('Step of slower and faster', '0.1×', '0.25×');
      await choose('Maximum', '4.0×', '2.0×');
      expect(shown('While holding a finger on the video', '2.0×'), findsOneWidget, reason: '3× is above the maximum');
      await choose('While holding a finger on the video', '2.0×', '1.5×');

      expect(s.doubleTapSeek.inSeconds, 15);
      expect(jumps(s), [3, 45, 60, 2]);
      expect((s.holdSpeed, s.speedStep, s.maxSpeed), (1.5, 0.25, 2.0));
      expect(find.text('Always stream on mobile data'), phone ? findsOneWidget : findsNothing);
    });
  }

  testWidgets('the menu offers no speed above the maximum and uses the step', (tester) async {
    final engine = FakeEngine();
    final c = PlayerController(engine, maxSpeed: 1.5);
    addTearDown(c.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PlayerMenu(
            controller: c,
            speedStep: 0.25,
            crop: false,
            onCrop: (_) {},
            rotationLocked: false,
            onLockRotation: null,
            onNight: (_) {},
          ),
        ),
      ),
    );
    await tester.tap(find.text('Speed'));
    await tester.pumpAndSettle();
    expect(find.text('Normal'), findsOneWidget);
    expect(find.text('1.5×'), findsOneWidget);
    expect(find.text('1.75×'), findsNothing);
    for (final expected in [1.25, 1.5, 1.5]) {
      await tester.tap(find.byTooltip('Faster'));
      await tester.pump();
      expect(engine.speed, expected);
    }
  });

  testWidgets('the open player uses the settings, also when they change', (tester) async {
    final s = await load({'player.maxSpeed': 3.0});
    await s.setArrowJump(ArrowJump.plain, 10);
    await s.setArrowJump(ArrowJump.shift, 60);
    final engine = FakeEngine()..duration = const Duration(minutes: 24);
    final earlier = PlayerScreen.createEngine;
    PlayerScreen.createEngine = () => engine;
    addTearDown(() => PlayerScreen.createEngine = earlier);
    final api = await Api.restore(
      MemoryTokenStore()
        ..session = StoredSession(server: Uri.https('media.example'), refreshToken: 'r', deviceId: 'd', username: 'u'),
      client: MockClient((_) async => throw http.ClientException('offline')),
    );
    final sync = SyncClient(api!, NativeWatchStore.inMemory());
    await tester.pumpWidget(
      MaterialApp(
        home: PlayerScreen(
          api: api,
          file: const FileEntry('Episode 1.mkv', fileId: 'f1', sizeBytes: 100, itemId: 'i1'),
          releasePlayback: () {},
          settings: s,
          sync: sync,
          itemId: 'i1',
          start: const Duration(minutes: 5),
          play: false,
          localFile: Uri.file('/videos/Episode 1.mkv'),
        ),
      ),
    );
    await tester.pump(const Duration(seconds: 1));

    Future<void> press(LogicalKeyboardKey key) async {
      await tester.sendKeyEvent(key);
      await tester.pump();
    }

    engine.calls.clear();
    await press(LogicalKeyboardKey.arrowRight);
    engine
      ..position = const Duration(seconds: 310)
      ..finishSeek();
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await press(LogicalKeyboardKey.arrowLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    engine
      ..position = const Duration(seconds: 250)
      ..finishSeek();
    await tester.pump();
    expect(engine.calls, ['settle 310 exact', 'settle 250 exact']);

    await s.setSpeedStep(0.5);
    for (final expected in [1.5, 2.0, 2.5, 3.0, 3.0]) {
      await press(LogicalKeyboardKey.bracketRight);
      expect(engine.speed, expected);
    }
    await s.setMaxSpeed(2);
    expect(engine.speed, 2.0);
    await tester.pumpWidget(const SizedBox());
    await s.setMaxSpeed(1.5);
    expect(engine.speed, 2.0, reason: 'a closed player no longer listens');
    // Its retry timer would outlive the test.
    sync.close();
    await tester.pump(const Duration(seconds: 1));
  });
}
