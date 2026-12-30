import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:vokoma/engine/player_engine.dart';
import 'package:vokoma/features/player/auto_speed.dart';
import 'package:vokoma/features/player/hotkeys.dart';
import 'package:vokoma/features/player/loudness.dart';
import 'package:vokoma/features/player/player_controller.dart';
import 'package:vokoma/features/player/tracks.dart';

import 'fake_engine.dart';

Future<void> settle() => Future<void>.delayed(Duration.zero);

void main() {
  late FakeEngine engine;
  late PlayerController c;

  setUp(() {
    engine = FakeEngine();
    c = PlayerController(engine);
  });

  test('section seeks follow pending targets through distinct markers to both ends', () async {
    Duration seconds(int n) => Duration(seconds: n);
    engine
      ..duration = seconds(100)
      ..position = seconds(15)
      ..chapters = [Chapter(start: seconds(60)), Chapter(start: seconds(20))];
    final bookmarks = [seconds(40), seconds(20), seconds(40)];
    Future<void> jump(bool forward, int target) async {
      await c.perform(SeekSection(forward: forward), bookmarks: bookmarks);
      expect(c.position, seconds(target));
    }

    await jump(true, 20);
    await jump(true, 40);
    await jump(true, 60);
    await jump(true, 100);
    await jump(true, 100);
    await jump(false, 60);
    await jump(false, 40);
    await jump(false, 20);
    await jump(false, 0);
    await jump(false, 0);
    engine.finishSeek();
    await settle();
    expect(engine.calls, ['settle 20 exact', 'settle 0 exact']);
    engine.finishSeek();
  });

  test('section seeks use stream chapters instead of those of the file', () async {
    engine
      ..duration = const Duration(seconds: 100)
      ..position = const Duration(seconds: 15)
      ..chapters = const [Chapter(start: Duration(seconds: 20))];
    expect(c.chapters.single.start, const Duration(seconds: 20));
    c.streamChapters = const [Chapter(start: Duration.zero), Chapter(start: Duration(seconds: 70))];
    await c.perform(const SeekSection(forward: true));
    expect(c.position, const Duration(seconds: 70));
    engine.finishSeek();
  });

  test('next section never jumps back to zero when duration is unknown', () async {
    engine.position = const Duration(seconds: 30);
    await c.perform(const SeekSection(forward: true));
    expect(engine.calls, isEmpty);
  });

  test('arrow seeks are exact', () async {
    await c.perform(const SeekBy(Duration(seconds: -30)));
    expect(engine.calls, ['settle 0 exact']);
  });

  test('an arrow seek counts as on its way until it has ended, then the engine knows the place', () async {
    engine
      ..position = const Duration(seconds: 100)
      ..duration = const Duration(minutes: 20);
    await c.perform(const SeekBy(Duration(seconds: 5)));
    await c.perform(const SeekBy(Duration(seconds: 5)));
    expect((c.seekTarget.value?.inSeconds, c.position.inSeconds), (110, 110));
    engine.finishSeek();
    await settle();
    engine
      ..position = const Duration(seconds: 109)
      ..finishSeek();
    await settle();
    expect(engine.calls, ['settle 105 exact', 'settle 110 exact']);
    expect((c.seekTarget.value, c.position.inSeconds), (null, 109));
  });

  test('a pause during a hold or a scrub lasts longer than the touch', () async {
    await engine.play();
    c.holdStart(2);
    await c.pause();
    c.holdEnd();
    expect(engine.playing, isFalse);
    await engine.play();
    c.holdStart(2);
    await c.pause();
    expect(c.suspend(), isFalse);
    await engine.play();
    c.scrubStart();
    await c.pause();
    c.scrubEnd(const Duration(seconds: 9));
    expect(engine.playing, isFalse);
  });

  test('a hold in a paused video leaves it paused, also when the stream breaks off', () async {
    c.holdStart(2);
    expect(engine.playing, isTrue);
    expect(c.suspend(playing: true), isFalse);
  });

  test('a finger still on the bar does nothing after its scrub was ended', () async {
    await engine.play();
    c.scrubStart();
    c.suspend();
    c
      ..scrubTo(const Duration(seconds: 5))
      ..scrubEnd(const Duration(seconds: 9));
    expect((engine.calls, engine.playing, c.seekTarget.value).toString(), '([], false, null)');
  });

  test('speed steps by 0.1 without drift and stays within 0.25–4', () async {
    for (var i = 0; i < 7; i++) {
      await c.perform(const ChangeSpeed(0.1));
    }
    expect(engine.speed, 1.7);
    engine.speed = 3.95;
    await c.perform(const ChangeSpeed(0.1));
    expect(engine.speed, 4.0);
    engine.speed = 0.3;
    await c.perform(const ChangeSpeed(-0.1));
    expect(engine.speed, 0.25);
    expect(await c.perform(const ChangeSpeed(-0.1)), '0.25×');
  });

  test('/ switches to normal speed and back to the previous speed', () async {
    expect(await c.perform(const ToggleNormalSpeed()), '1.00×');
    expect(engine.calls, isEmpty, reason: 'no previous speed yet');
    engine.speed = 1.8;
    await c.perform(const ToggleNormalSpeed());
    expect(engine.speed, 1.0);
    await c.perform(const ToggleNormalSpeed());
    expect(engine.speed, 1.8);
  });

  test('steps stop at normal speed instead of passing it', () async {
    engine.speed = 0.25;
    for (final expected in [0.75, 1.0, 1.5]) {
      await c.perform(const ChangeSpeed(0.5));
      expect(engine.speed, expected);
    }
    engine.speed = 1.1;
    await c.perform(const ChangeSpeed(-0.25));
    expect(engine.speed, 1.0);
    await c.perform(const ChangeSpeed(-0.25));
    expect(engine.speed, 0.75);
  });

  group('while an earlier speed is on its way', () {
    late Completer<void> earlier;
    setUp(() {
      earlier = Completer<void>();
      engine.speedAfter = earlier.future;
    });

    // Whole doubles stringify differently on the VM and in Chrome.
    void expectSpeeds(List<double> speeds) {
      expect(engine.calls, [for (final speed in speeds) 'speed $speed']);
    }

    Future<void> carryOut() async {
      earlier.complete();
      await settle();
    }

    test('/ still returns to normal speed', () async {
      unawaited(c.setSpeed(1.25));
      expect(engine.speed, 1.0);
      unawaited(c.perform(const ToggleNormalSpeed()));
      expectSpeeds([1.25, 1.0]);
      await carryOut();
      expect((engine.speed, c.speed, c.previousSpeed), (1.0, 1.0, 1.25));
    });

    test('/ also ends a speed that auto speed asked for', () async {
      final auto = AutoSpeed(enabled: true)
        ..use(
          silenceByTrack: [
            [(startMs: 0, endMs: 60000)],
          ],
        )
        ..track = 0;
      final c = PlayerController(engine, auto: auto);
      addTearDown(c.dispose);
      engine.positions
        ..add(const Duration(seconds: 10))
        ..add(const Duration(milliseconds: 10500));
      expect((engine.speed, c.speed), (1.0, 1.25));
      unawaited(c.perform(const ToggleNormalSpeed()));
      expectSpeeds([1.25, 1.0]);
      await carryOut();
      expect((engine.speed, c.autoSpeed, c.previousSpeed), (1.0, false, null));
    });

    test('slower and faster count from it', () async {
      unawaited(c.setSpeed(1.5));
      unawaited(c.perform(const ChangeSpeed(0.1)));
      unawaited(c.perform(const ChangeSpeed(0.1)));
      unawaited(c.perform(const ChangeSpeed(-0.25)));
      expectSpeeds([1.5, 1.6, 1.7, 1.45]);
      await carryOut();
      expect(engine.speed, 1.45);
    });

    test('a lower maximum and the end of a hold count from it', () async {
      unawaited(c.setSpeed(3));
      c.maxSpeed = 2;
      c
        ..holdStart(1.5)
        ..holdEnd();
      expectSpeeds([3.0, 2.0, 1.5, 2.0]);
      await carryOut();
      expect(engine.speed, 2.0);
    });
  });

  test('no speed is above the maximum, also when it is lowered later', () async {
    engine.speed = 3;
    await c.perform(const ToggleNormalSpeed());
    c.maxSpeed = 2;
    expect(engine.speed, 1.0, reason: 'already below it');
    expect(await c.perform(const ToggleNormalSpeed()), '2.00×', reason: 'the previous speed was 3');
    expect(await c.perform(const ChangeSpeed(0.1)), '2.00×');
    expect(await c.setSpeed(4), 2.0);

    // Lowered during a hold: neither the hold nor the speed after it is above.
    c.holdStart(3);
    expect(engine.speed, 2.0);
    c.maxSpeed = 1.5;
    expect(engine.speed, 1.5);
    c.holdEnd();
    expect(engine.speed, 1.5);
    await c.perform(const ToggleNormalSpeed());
    expect(engine.speed, 1.0);
  });

  test('mute toggles', () async {
    expect(await c.perform(const ToggleMute()), 'Muted');
    expect(await c.perform(const ToggleMute()), 'Sound on');
  });

  test('auto-repeat is ignored for non-repeating actions', () async {
    await c.perform(const TogglePlay(), isRepeat: true);
    await c.perform(const ToggleMute(), isRepeat: true);
    expect(engine.calls, isEmpty);
    await c.perform(const TogglePlay());
    expect(engine.calls, ['playOrPause']);
  });

  test('every press steps once, in order, one at a time', () async {
    c.step(forward: false);
    c.step(forward: false);
    c.step(forward: true);
    await settle();
    expect(engine.calls, ['back'], reason: 'the next step waits for the frame');
    engine.finishStep();
    await settle();
    engine.finishStep();
    await settle();
    expect(engine.calls, ['back', 'back', 'forward']);
    engine.finishStep();
    await c.stepsIdle;
  });

  test('holding the key repeats only when the last step has landed', () async {
    c.step(forward: false); // key down
    for (var i = 0; i < 10; i++) {
      c.step(forward: false, isRepeat: true); // OS auto-repeat during a slow step
    }
    await settle();
    engine.finishStep();
    await c.stepsIdle;
    expect(engine.calls, ['back']);
    c.step(forward: false, isRepeat: true);
    await settle();
    expect(engine.calls, ['back', 'back']);
    engine.finishStep();
    await c.stepsIdle;
  });

  test('a step queued right as the queue drains still runs', () async {
    c.step(forward: true);
    await settle();
    engine.finishStep();
    c.step(forward: true);
    await settle();
    expect(engine.calls, ['forward', 'forward']);
    engine.finishStep();
    await c.stepsIdle;
  });

  test('leaving drops waiting steps and hides only errors of the disposal', () async {
    c.step(forward: true);
    c.step(forward: true);
    c.dispose();
    engine.pendingSteps.removeAt(0).completeError(AssertionError('disposed'));
    await c.stepsIdle;
    c.step(forward: true);
    expect(engine.calls, ['forward']);

    final open = PlayerController(engine)..step(forward: true);
    final idle = open.stepsIdle;
    engine.pendingSteps.removeAt(0).completeError(StateError('real'));
    await expectLater(idle, throwsStateError);
  });

  group('touch seeks', () {
    setUp(() {
      engine.duration = const Duration(minutes: 20);
      engine.position = const Duration(minutes: 1);
    });

    test('only the newest position waits while a seek runs', () async {
      c.scrubStart();
      for (final s in [100, 200, 300, 400]) {
        c.scrubTo(Duration(seconds: s));
      }
      expect(engine.calls, ['settle 100 keyframe']);
      expect(c.position, const Duration(seconds: 400), reason: 'the bar follows the finger');
      engine.finishSeek();
      await settle();
      expect(engine.calls, ['settle 100 keyframe', 'settle 400 keyframe']);
      c.scrubEnd(const Duration(seconds: 401));
      engine.finishSeek();
      await settle();
      expect(engine.calls.last, 'settle 401 responsive');
      engine.finishSeek();
      await c.seeksIdle;
      expect(c.seekTarget.value, isNull);
    });

    test('scrubbing rests playback and plays on only if it was playing', () {
      engine.playing = true;
      c.scrubStart();
      expect(engine.playing, isFalse);
      c.scrubEnd(Duration.zero);
      expect(engine.playing, isTrue);
      engine.playing = false;
      c.scrubStart();
      c.scrubEnd(Duration.zero);
      expect(engine.playing, isFalse);
    });

    test('double-taps count from the position at the first one', () async {
      const ten = Duration(seconds: 10);
      expect(c.tapSeek(ten, first: true), ten);
      engine.position = const Duration(seconds: 68); // a keyframe short of the target
      engine.finishSeek();
      await settle();
      expect(c.tapSeek(ten, first: false), ten * 2);
      expect(c.tapSeek(ten, first: false), ten * 3);
      expect(engine.calls, ['settle 70 responsive', 'settle 80 responsive']);
      engine.finishSeek();
      await settle();
      expect(engine.calls.last, 'settle 90 responsive');
      expect(c.tapSeek(-ten, first: true), -ten);
      engine.finishSeek();
      await settle();
      expect(engine.calls.last, 'settle 80 responsive', reason: 'turning around starts from the target');
    });

    test('targets stay inside the file', () async {
      c.touchSeek(const Duration(seconds: -5));
      engine.finishSeek();
      await settle();
      c.touchSeek(const Duration(hours: 1));
      expect(engine.calls, ['settle 0 responsive', 'settle 1200 responsive']);
      engine.finishSeek();
      await settle();
      engine.duration = Duration.zero;
      c.touchSeek(const Duration(seconds: 30));
      expect(engine.calls.last, 'settle 30 responsive', reason: 'the length is not known yet');
    });
  });

  test('holding returns to the earlier speed and to pause', () {
    engine
      ..playing = true
      ..speed = 1.3;
    c.holdStart(2);
    expect(engine.speed, 2);
    c.holdEnd();
    expect((engine.speed, engine.playing), (1.3, true));
    engine.playing = false;
    c.holdStart(2);
    expect(engine.playing, isTrue);
    c.holdEnd();
    expect((engine.speed, engine.playing), (1.3, false));
  });

  test('suspending ends a hold or a scrub and tells whether it was playing', () {
    engine.playing = true;
    c.holdStart(2);
    expect(c.suspend(), isTrue);
    expect((engine.speed, engine.playing), (1.0, false));
    engine.playing = true;
    c.scrubStart();
    expect(c.suspend(), isTrue);
    expect(engine.playing, isFalse);
    expect(c.suspend(), isFalse);
  });

  group('tracks', () {
    MediaTrack track(TrackKind kind, String id, String lang, [String? title]) =>
        MediaTrack(id: id, kind: kind, language: lang, title: title);
    MediaTrack subtitle(String title) => engine.tracks.firstWhere((t) => t.title == title);
    (String?, String?) playing() =>
        (selected(engine.tracks, TrackKind.audio)?.id, selected(engine.tracks, TrackKind.subtitle)?.id);

    setUp(() {
      engine.tracks = [
        track(TrackKind.audio, '1', 'jpn'),
        track(TrackKind.audio, '2', 'eng'),
        track(TrackKind.subtitle, '1', 'eng', 'Full'),
        track(TrackKind.subtitle, '2', 'eng', 'Signs & Songs'),
      ];
    });

    test('audio keys toggle languages and cycle every track with remembered subtitles', () async {
      engine.tracks.add(track(TrackKind.audio, '3', 'eng', 'Commentary'));
      await c.applyTracks();
      await c.perform(const ToggleAudioLanguage());
      expect(playing(), ('1', '2'));
      await c.pickSubtitle(subtitle('Full'));
      await c.perform(const ToggleAudioLanguage());
      expect(playing(), ('2', '2'));
      await c.perform(const CycleAudio());
      expect(playing(), ('3', '2'));
      await c.perform(const CycleAudio());
      expect(playing(), ('1', '1'));
      expect(c.trackPreference.audioLanguage, languageOf(engine.tracks.first));
    });

    test('switching uses the subtitles chosen for that language', () async {
      await c.applyTracks();
      expect(playing(), ('2', '2'));
      await c.switchAudioLanguage();
      expect(playing(), ('1', '2'), reason: 'nothing chosen yet, so the default');
      await c.pickSubtitle(subtitle('Full'));
      await c.switchAudioLanguage();
      expect(playing(), ('2', '2'));
      await c.switchAudioLanguage();
      expect(playing(), ('1', '1'));
    });

    test('the next file of the folder starts with the changed tracks', () async {
      await c.applyTracks();
      await c.pickAudio(engine.tracks.first);
      await c.pickSubtitle(null);
      final next = PlayerController(engine, tracks: c.trackPreference);
      await next.applyTracks();
      expect(playing(), ('1', null));
    });

    test('a track gets its own gain, and neither is heard with too much of it', () async {
      c.loudness = [-26, -14];
      await c.applyTracks();
      await c.switchAudioLanguage();
      await c.switchAudioLanguage();
      expect(engine.calls, ['gain -2.0', 'audio 2', 'audio 1', 'gain 10.0', 'gain -2.0', 'audio 2']);
      engine.calls.clear();
      await c.setNight(true);
      await c.setNight(true);
      expect(engine.calls, ['gain -2.0 night']);
    });

    test('without a loudness the sound is left alone', () async {
      await c.setNight(false);
      await c.applyTracks();
      c.loudness = [null];
      await c.switchAudioLanguage();
      expect(engine.calls, ['audio 2', 'audio 1']);
      expect((gainFor(-60), gainFor(0)), (15, -16));
    });
  });
}
