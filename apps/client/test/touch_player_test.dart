import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vokoma/engine/player_engine.dart';
import 'package:vokoma/features/player/player_controller.dart';
import 'package:vokoma/features/player/player_settings.dart';
import 'package:vokoma/features/player/touch/seek_bar.dart';
import 'package:vokoma/features/player/touch/touch_player.dart';
import 'package:vokoma/platform/player_host.dart';

import 'fake_engine.dart';

void main() {
  late FakeEngine engine;
  late PlayerSettings settings;
  final rotations = <ScreenRotation>[];

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    PlayerSettings.reset();
    settings = await PlayerSettings.load();
    rotations.clear();
    engine = FakeEngine()
      ..playing = true
      ..duration = const Duration(minutes: 20);
  });

  Future<void> show(WidgetTester tester, {bool pip = false}) => tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: TouchPlayer(
          controller: PlayerController(engine),
          settings: settings,
          title: 'Episode 1',
          inPictureInPicture: pip,
          onPictureInPicture: () {},
          onRotate: rotations.add,
        ),
      ),
    ),
  );

  final play = find.byTooltip('Play'), pause = find.byTooltip('Pause');

  // Outside the centre, where the play button is; the screen is 800 x 600.
  Future<void> tap(WidgetTester tester) async {
    await tester.tapAt(const Offset(700, 300));
    await tester.pump(const Duration(milliseconds: 150));
  }

  testWidgets('the blocked seek bar keeps the target after the engine reports another time', (tester) async {
    await show(tester);
    await tap(tester);
    final controller = tester.widget<TouchPlayer>(find.byType(TouchPlayer)).controller;
    controller.touchSeek(const Duration(seconds: 310));
    controller.suspend();
    engine.finishSeek();
    engine
      ..position = const Duration(minutes: 15)
      ..positions.add(const Duration(minutes: 15));
    await tester.pump();
    expect(tester.widget<SeekBar>(find.byType(SeekBar)).position, const Duration(seconds: 310));
    expect(find.textContaining('5:10 / '), findsOneWidget);
  });

  testWidgets('a queued on-screen pause is remembered when the stream closes', (tester) async {
    await show(tester);
    await tap(tester);
    final earlier = Completer<void>();
    engine.pauseAfter = earlier.future;
    await tester.tap(pause);
    expect(engine.playing, isTrue);
    final controller = tester.widget<TouchPlayer>(find.byType(TouchPlayer)).controller;
    expect(controller.suspend(), isFalse);
    earlier.complete();
    await tester.pump();
  });

  testWidgets('a tap shows the controls and they hide after 4 s of playback', (tester) async {
    await show(tester);
    expect(pause, findsNothing);
    await tap(tester);
    expect(pause, findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
    expect(pause, findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(milliseconds: 150));
    expect(pause, findsNothing);
  });

  testWidgets('paused controls stay and offer frame steps', (tester) async {
    await show(tester);
    await tap(tester);
    expect(find.byTooltip('Next frame'), findsNothing);
    await tester.tap(pause);
    await tester.pump(const Duration(seconds: 10));
    expect(play, findsOneWidget);
    await tester.tap(find.byTooltip('Next frame'));
    expect(engine.calls, ['playOrPause', 'forward']);
    engine.finishStep();
  });

  testWidgets('the replay icon goes away after seeking back while paused', (tester) async {
    engine
      ..playing = false
      ..ended = true;
    await show(tester);
    await tap(tester);
    expect(find.byIcon(Icons.replay), findsOneWidget);
    engine.ended = false;
    engine.states.add(engine.state);
    await tester.pump();
    expect(find.byIcon(Icons.play_arrow), findsOneWidget);
  });

  testWidgets('a double-tap jumps by the setting and leaves the controls hidden', (tester) async {
    await settings.setDoubleTapSeek(15);
    await show(tester);
    await tester.tapAt(const Offset(700, 300));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tapAt(const Offset(700, 300));
    await tester.pump(const Duration(milliseconds: 150));
    expect(engine.calls, ['settle 15 responsive']);
    expect(find.text('+15 s'), findsOneWidget);
    expect(pause, findsNothing);
    engine.finishSeek();
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('+15 s'), findsNothing);
  });

  testWidgets('dragging the bar seeks, and playback goes on after it', (tester) async {
    await show(tester);
    await tap(tester);
    final bar = tester.getRect(find.byType(SeekBar));
    final finger = await tester.startGesture(bar.centerLeft);
    await finger.moveTo(bar.center);
    await tester.pump();
    expect(engine.playing, isFalse);
    expect(engine.calls.first, endsWith('keyframe'));
    expect(find.text('10:00'), findsOneWidget, reason: 'the preview above the finger');
    await finger.up();
    expect(engine.playing, isTrue);
    for (; engine.pendingSeeks.isNotEmpty; await tester.pump()) {
      engine.finishSeek();
    }
    expect(engine.calls.last, 'settle 600 responsive');
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('the skip button shows for a moment, then with the controls', (tester) async {
    engine.chapters = const [
      Chapter(start: Duration.zero, title: 'OP'),
      Chapter(start: Duration(seconds: 90), title: 'Part A'),
    ];
    await show(tester);
    final skip = find.text('Skip opening');
    expect(skip, findsOneWidget);
    await tester.pump(const Duration(seconds: 9));
    expect(skip, findsNothing);
    await tap(tester);
    await tester.tap(skip);
    expect(engine.calls, ['settle 90 exact']);
    await tester.pump();
    expect(skip, findsNothing);
    engine.finishSeek();
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('the menu crops, locks rotation and changes the speed', (tester) async {
    await show(tester);
    await tap(tester);
    await tester.tap(find.byTooltip('More'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Crop to fill'));
    await tester.tap(find.text('Lock rotation'));
    await tester.pumpAndSettle();
    expect(find.text('video cover', skipOffstage: false), findsOneWidget);
    expect(rotations, [ScreenRotation.lock]);
    await tester.tap(find.text('Speed'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('1.5×'));
    await tester.pumpAndSettle();
    expect(engine.speed, 1.5);
  });

  testWidgets('picture-in-picture shows only the picture', (tester) async {
    await show(tester);
    await tap(tester);
    await show(tester, pip: true);
    await tester.pump(const Duration(milliseconds: 150));
    expect(find.byType(IconButton), findsNothing);
    expect(find.text('video contain'), findsOneWidget);
  });

  group('with a mouse', () {
    var fullscreen = 0;
    late TestGesture mouse;

    Future<void> showDesktop(WidgetTester tester) async {
      fullscreen = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: TouchPlayer(
              controller: PlayerController(engine),
              settings: settings,
              title: 'Episode 1',
              inPictureInPicture: false,
              onPictureInPicture: null,
              onFullscreen: () => fullscreen++,
            ),
          ),
        ),
      );
      mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(400, 300));
      addTearDown(mouse.removePointer);
      await tester.pump();
    }

    Future<void> move(WidgetTester tester, Offset to) async {
      await mouse.moveTo(to);
      await tester.pump(const Duration(milliseconds: 150));
    }

    testWidgets('moving shows the controls, resting hides them and the pointer', (tester) async {
      await showDesktop(tester);
      await move(tester, const Offset(410, 300));
      expect(pause, findsOneWidget);
      MouseCursor cursor() => RendererBinding.instance.mouseTracker.debugDeviceActiveCursor(1)!;
      expect(cursor(), isNot(SystemMouseCursors.none));
      await tester.pump(TouchPlayer.hideAfter);
      await tester.pump(const Duration(milliseconds: 150));
      expect(pause, findsNothing);
      expect(cursor(), SystemMouseCursors.none);
      await move(tester, const Offset(410, 300));
      expect(pause, findsNothing, reason: 'the mouse did not move');
    });

    testWidgets('a click or a long press on the video does nothing', (tester) async {
      await showDesktop(tester);
      await move(tester, const Offset(700, 300));
      for (var i = 0; i < 2; i++) {
        await mouse.down(const Offset(700, 300));
        await mouse.up();
        await tester.pump(const Duration(milliseconds: 100));
      }
      await mouse.down(const Offset(700, 300));
      await tester.pump(const Duration(seconds: 1));
      await mouse.up();
      expect(engine.calls, isEmpty);
      expect(engine.playing, isTrue);
      expect(pause, findsOneWidget);
    });

    testWidgets('the buttons pause, mute and change fullscreen; nothing turns the screen', (tester) async {
      await showDesktop(tester);
      await move(tester, const Offset(410, 300));
      await tester.tap(find.byTooltip('Fullscreen'), kind: PointerDeviceKind.mouse);
      expect(fullscreen, 1);
      await tester.tap(find.byTooltip('Mute'), kind: PointerDeviceKind.mouse);
      expect(engine.muted, isTrue);
      await tester.tap(pause, kind: PointerDeviceKind.mouse);
      expect(engine.playing, isFalse);
      await tester.tap(find.byTooltip('More'), kind: PointerDeviceKind.mouse);
      await tester.pumpAndSettle();
      expect(find.text('Speed'), findsOneWidget);
      expect(find.text('Lock rotation'), findsNothing);
    });

    testWidgets('the seek bar shows the time under the mouse and a click goes there', (tester) async {
      await showDesktop(tester);
      await move(tester, const Offset(410, 300));
      final bar = tester.getRect(find.byType(SeekBar));
      await move(tester, bar.center);
      expect(find.text('10:00'), findsOneWidget);
      expect(engine.calls, isEmpty);
      await mouse.down(bar.center);
      await mouse.up();
      expect(engine.calls.single, startsWith('settle 600'));
      engine.finishSeek();
      await move(tester, const Offset(410, 300));
      expect(find.text('10:00'), findsNothing);
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('a finger still toggles the controls', (tester) async {
      await showDesktop(tester);
      await tap(tester);
      expect(pause, findsOneWidget);
    });
  });
}
