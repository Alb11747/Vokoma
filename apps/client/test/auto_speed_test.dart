import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vokoma/engine/player_engine.dart';
import 'package:vokoma/features/player/auto_speed.dart';
import 'package:vokoma/features/player/hotkeys.dart';
import 'package:vokoma/features/player/player_controller.dart';
import 'package:vokoma/features/player/player_settings.dart';
import 'package:vokoma/features/player/touch/touch_player.dart';

import 'fake_engine.dart';

SpeedWindow window(int start, int end) => (startMs: start * 1000, endMs: end * 1000);

void main() {
  group('quiet gaps', () {
    test('are the silence without bursts of chat', () {
      expect(quietGaps([window(10, 40)], [window(20, 30)]), [window(10, 20), window(30, 40)]);
      expect(quietGaps([window(10, 40)], [window(0, 15), window(35, 50)]), [window(15, 35)]);
      expect(quietGaps([window(10, 40)], [window(0, 60)]), isEmpty);
      expect(quietGaps([window(10, 40)], [window(0, 10), window(40, 50)]), [window(10, 40)], reason: 'half-open');
    });

    test('one burst can cover the end of a silence and the start of the next', () {
      expect(quietGaps([window(0, 20), window(22, 40)], [window(15, 30)]), [window(0, 15), window(30, 40)]);
    });

    test('are left out when too short', () {
      expect(quietGaps([window(0, 2), window(10, 20)], [window(12, 18)]), isEmpty);
    });
  });

  test('the speed rises and falls smoothly, and is normal at both ends', () {
    final auto = AutoSpeed(enabled: true)
      ..use(
        silenceByTrack: [
          [window(10, 40)],
        ],
      )
      ..track = 0;
    double at(double seconds) => auto.speedAt(Duration(milliseconds: (seconds * 1000).round()), maxSpeed: 3)!;
    expect([0.0, 9.9, 10.0, 11.0, 12.0, 14.0, 25.0, 38.0, 39.0, 39.9, 40.0].map(at), [
      1, 1, 1, 1.5, 2, 3, 3, 2, 1.5, 1, 1, //
    ]);
    var last = at(0);
    for (var t = 0.0; t < 45; t += 0.1) {
      final speed = at(t);
      expect((speed - last).abs(), lessThanOrEqualTo(0.25));
      last = speed;
    }
  });

  group('in the player', () {
    late FakeEngine engine;
    late PlayerController c;

    setUp(() async {
      engine = FakeEngine()
        ..duration = const Duration(minutes: 20)
        ..playing = true
        ..tracks = const [
          MediaTrack(id: '1', kind: TrackKind.audio),
          MediaTrack(id: '2', kind: TrackKind.audio),
          MediaTrack(id: '3', kind: TrackKind.audio),
        ];
      c = PlayerController(engine, maxSpeed: 3, auto: AutoSpeed());
      await c.selectAudio('1');
      c.setSpeedSignals(
        silenceByTrack: [
          [window(10, 60)],
          [window(100, 160)],
        ],
        chatSpikes: [window(40, 50)],
      );
    });
    tearDown(() => c.dispose());

    /// Plays on to [seconds].
    void at(double seconds) {
      engine.position = Duration(milliseconds: (seconds * 1000).round());
      engine.positions.add(engine.position);
    }

    /// Turns it on and plays into the silence.
    void speedUp() {
      c.autoSpeed = true;
      at(5);
      at(20);
      expect(engine.speed, 3);
    }

    test('nothing changes until it is turned on', () {
      at(5);
      at(20);
      expect(c.autoSpeed, isFalse);
      expect(engine.calls.where((call) => call.startsWith('speed')), isEmpty);
    });

    test('silence is fast up to the maximum, and a burst of chat normal', () {
      speedUp();
      at(40);
      expect(engine.speed, 1);
      at(45);
      expect(engine.speed, 1);
      at(55);
      expect(engine.speed, 3);
      c.maxSpeed = 1.5;
      expect((engine.speed, c.autoSpeed), (1.5, true));
      at(56);
      expect(engine.speed, 1.5);
      at(60);
      expect(engine.speed, 1);
    });

    test('the engine is only told about changes', () {
      speedUp();
      engine.calls.clear();
      at(21);
      at(22);
      expect(engine.calls, isEmpty);
    });

    test('turned on inside a silence, it starts from normal speed', () {
      c.autoSpeed = true;
      at(20);
      expect(engine.speed, 1);
      at(21);
      expect(engine.speed, 1.5);
    });

    test('turning it off returns to normal speed', () {
      speedUp();
      c.autoSpeed = false;
      expect(engine.speed, 1);
      at(21);
      expect(engine.speed, 1);
    });

    test('a speed chosen by hand ends it', () async {
      speedUp();
      await c.perform(const ChangeSpeed(-0.5));
      expect((engine.speed, c.autoSpeed), (2.5, false));
      at(45);
      expect(engine.speed, 2.5);

      c.autoSpeed = true;
      await c.setSpeed(1.25);
      at(20);
      expect((engine.speed, c.autoSpeed), (1.25, false));
    });

    test('/ ends it at normal speed and does not remember its speed', () async {
      speedUp();
      await c.perform(const ToggleNormalSpeed());
      expect((engine.speed, c.autoSpeed, c.previousSpeed), (1, false, null));
      at(21);
      expect(engine.speed, 1);
    });

    test('a hold wins until release, then it goes on from normal speed', () {
      speedUp();
      c.holdStart(2);
      at(22);
      at(41);
      expect(engine.speed, 2);
      c.holdEnd();
      expect((engine.speed, c.autoSpeed), (1, true));
      at(50);
      at(54);
      expect(engine.speed, 3);
    });

    test('a seek returns to normal speed and speeds up again after it has landed', () async {
      speedUp();
      c.touchSeek(const Duration(seconds: 30));
      expect(engine.speed, 1);
      at(21);
      expect(engine.speed, 1, reason: 'still the old place');
      at(30);
      engine.finishSeek();
      await c.seeksIdle;
      at(30);
      expect(engine.speed, 1);
      at(31);
      expect(engine.speed, 1.5);
    });

    test('the silence is that of the playing track', () async {
      speedUp();
      await c.selectAudio('2');
      expect(engine.speed, 1);
      at(30);
      expect(engine.speed, 1);
      at(110);
      expect(engine.speed, 3);
      await c.selectAudio('3');
      expect((engine.speed, c.auto!.available), (1, false));
    });

    test('another file starts anew, also when nothing is known about it', () {
      speedUp();
      c.opened(const Duration(seconds: 30));
      expect(engine.speed, 1);
      at(0);
      expect(engine.speed, 1);
      at(30);
      at(31);
      expect(engine.speed, 1.5);
      c.setSpeedSignals();
      expect((engine.speed, c.autoSpeed), (1, true));
      at(35);
      expect(engine.speed, 1);
    });

    test('without the silence of the track the chosen speed stays', () async {
      await c.setSpeed(1.5);
      c
        ..setSpeedSignals(chatSpikes: [window(0, 60)])
        ..autoSpeed = true;
      at(5);
      at(20);
      c.touchSeek(const Duration(seconds: 25));
      engine.finishSeek();
      await c.seeksIdle;
      at(26);
      c.autoSpeed = false;
      expect(engine.speed, 1.5);
    });

    test('the same signals again do not slow it down', () {
      final silence = [
        [window(10, 60)],
      ];
      c
        ..setSpeedSignals(silenceByTrack: silence)
        ..autoSpeed = true;
      at(5);
      at(20);
      c.setSpeedSignals(silenceByTrack: silence);
      expect(engine.speed, 3);
      c.setSpeedSignals(silenceByTrack: silence, chatSpikes: [window(15, 30)]);
      expect(engine.speed, 1);
    });
  });

  group('in the menu', () {
    late PlayerSettings settings;
    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      PlayerSettings.reset();
      settings = await PlayerSettings.load();
    });

    Future<PlayerController> open(WidgetTester tester, {AutoSpeed? auto}) async {
      final c = PlayerController(FakeEngine(), auto: auto);
      addTearDown(c.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: TouchPlayer(
              controller: c,
              settings: settings,
              title: 'Stream',
              inPictureInPicture: false,
              onPictureInPicture: null,
              showControls: true,
            ),
          ),
        ),
      );
      await tester.tap(find.byTooltip('More'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Speed'));
      await tester.pumpAndSettle();
      return c;
    }

    testWidgets('it is off, can be turned on, and a chosen speed turns it off', (tester) async {
      expect(settings.autoSpeed, isFalse);
      final c = await open(tester, auto: AutoSpeed());
      bool shown() => tester.widget<SwitchListTile>(find.widgetWithText(SwitchListTile, 'Auto speed')).value;
      expect(shown(), isFalse);
      await tester.tap(find.text('Auto speed'));
      await tester.pumpAndSettle();
      expect((shown(), c.autoSpeed, settings.autoSpeed), (true, true, true));
      await tester.tap(find.byTooltip('Faster'));
      await tester.pumpAndSettle();
      expect((shown(), c.autoSpeed, settings.autoSpeed), (false, false, true), reason: 'only for this video');
    });

    testWidgets('it is not offered for anything but streams', (tester) async {
      await open(tester);
      expect(find.text('Auto speed'), findsNothing);
    });
  });
}
