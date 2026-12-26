import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vokoma/engine/mpv_engine.dart';
import 'package:vokoma/engine/player_engine.dart';

// MpvEngine's decisions that do not need libmpv or a GPU.
void main() {
  test('seek commands use exact or keyframe flags', () {
    expect(seekCommand(const Duration(seconds: -5), relative: true, mode: SeekMode.exact), [
      'seek',
      '-5.000000',
      'relative+exact',
    ]);
    expect(seekCommand(const Duration(milliseconds: 30123), relative: false, mode: SeekMode.keyframe), [
      'seek',
      '30.123000',
      'absolute+keyframes',
    ]);
  });

  test('responsive seeks use keyframes only where exact ones are slow on a phone', () {
    SeekMode mode({bool ts = false, String codec = 'h264', bool hw = false, int w = 1920, int h = 1080}) =>
        responsiveSeekMode(mpegTs: ts, codec: codec, hardware: hw, width: w, height: h);
    expect(mode(ts: true, hw: true), SeekMode.keyframe);
    expect(mode(codec: 'av1'), SeekMode.keyframe);
    expect(mode(codec: 'av1', h: 800), SeekMode.keyframe, reason: 'cropped 1080p');
    expect(mode(codec: 'av1', hw: true), SeekMode.exact);
    expect(mode(codec: 'av1', w: 1280, h: 720), SeekMode.exact);
    expect(mode(codec: 'hevc'), SeekMode.exact);
  });

  test('gain and night mode', () {
    expect(loudnessFilter(gain: 0, night: false), '');
    final loud = loudnessFilter(gain: 7.94, night: false);
    expect(loud, contains('volume=7.9dB'));
    expect(loud, contains('alimiter'));
    expect(loud, isNot(contains('acompressor')));
    expect(loudnessFilter(gain: 0, night: true), contains('acompressor'));
    expect((volumeFor(5), volumeFor(0), volumeFor(-6)), ('100.0', '100.0', '79.4'));
  });

  test('tracks from mpv, with their marks', () {
    final tracks = parseTracks(
      '[{"id":1,"type":"video","codec":"hevc","selected":true},'
      '{"id":2,"type":"video","albumart":true},'
      '{"id":1,"type":"audio","lang":"jpn","title":"Stereo","default":true,"forced":false,"selected":true},'
      '{"id":1,"type":"sub","lang":"eng","default":false,"forced":true,"selected":false}]',
    );
    expect(tracks.map((t) => (t.kind, t.id)), [
      (TrackKind.video, '1'),
      (TrackKind.audio, '1'),
      (TrackKind.subtitle, '1'),
    ]);
    expect(
      (tracks[1].title, tracks[1].language, tracks[1].isDefault, tracks[1].isSelected),
      ('Stereo', 'jpn', true, true),
    );
    expect((tracks[2].isForced, tracks[2].isDefault, tracks[2].isSelected), (true, false, false));
  });

  test('chapters from mpv', () {
    final chapters = parseChapters('[{"title":"OP","time":90.5},{"time":0}]');
    expect(chapters.map((c) => (c.start.inMilliseconds, c.title)), [(0, null), (90500, 'OP')]);
  });

  group('back step with retry', () {
    late List<String> calls;
    late Duration position;
    Future<bool> run(List<int> moves) => stepBackWithRetry(
      step: () async {
        calls.add('step');
        position += Duration(milliseconds: moves.removeAt(0));
        return true;
      },
      position: () async => position,
      setOffset: (offset) async => calls.add(offset),
      normalOffset: '3',
    );
    setUp(() {
      calls = [];
      position = const Duration(seconds: 10);
    });

    test('one step is enough when the picture moved', () async {
      expect(await run([-16]), isTrue);
      expect(calls, ['0', 'step', '3']);
    });

    test('a stuck step is repeated with the normal offset', () async {
      await run([0, -16]);
      expect(calls, ['0', 'step', '3', 'step']);
      expect(position.inMilliseconds, 9984);
    });
  });

  test('MPEG-TS gets a demuxer offset longer than its keyframe interval', () {
    expect(hrSeekDemuxerOffsetFor('[2026-11-10T20:00:00Z] ch - title.TS'), '3');
    expect(hrSeekDemuxerOffsetFor('episode.mkv'), '0');
    expect(hrSeekDemuxerOffsetFor('clip.mp4'), '0');
    expect(hrSeekDemuxerOffsetFor(null), '0');
  });

  test('hardware decoding is auto-safe on Windows, media_kit default elsewhere', () {
    expect(defaultHwdec('windows'), 'auto-safe');
    expect(defaultHwdec('android'), isNull);
  });

  test('engine state from mpv flags', () {
    EngineState s({bool opened = true, bool playing = false, bool buffering = false, bool completed = false}) =>
        engineStateOf(opened: opened, playing: playing, buffering: buffering, completed: completed);
    expect(s(opened: false, playing: true), EngineState.idle);
    expect(s(completed: true, buffering: true), EngineState.ended);
    expect(s(buffering: true, playing: true), EngineState.buffering);
    expect(s(playing: true), EngineState.playing);
    expect(s(), EngineState.paused);
  });

  group('frame step completion', () {
    late StreamController<Duration> positions;
    late StreamController<bool> seeking;
    late bool isSeeking;
    late Duration current;
    late bool sent;
    late bool replaced;
    bool? result;

    /// The questions whether mpv is seeking, for the test to answer.
    late List<Completer<bool>> questions;
    late int asked;

    void start(
      FrameCommand kind, {
      Duration from = const Duration(seconds: 10),
      bool seekingAtStart = false,
      bool accepted = true,
    }) {
      positions = StreamController<Duration>.broadcast(sync: true);
      seeking = StreamController<bool>.broadcast(sync: true);
      isSeeking = seekingAtStart;
      current = from;
      sent = false;
      replaced = false;
      questions = [];
      result = null;
      runUntilFrameShown(
        kind: kind,
        send: () async {
          sent = true;
          return accepted;
        },
        replaced: () => replaced,
        askSeeking: () {
          questions.add(Completer());
          return questions.last.future;
        },
        askAfter: const Duration(milliseconds: 500),
        positions: positions.stream,
        position: () => current,
        seeking: seeking.stream,
        isSeeking: () => isSeeking,
        timeout: const Duration(seconds: 3),
      ).then((s) => result = s);
    }

    void seek(bool on) {
      isSeeking = on;
      seeking.add(on);
    }

    void move(int ms) {
      current = Duration(milliseconds: ms);
      positions.add(current);
    }

    test('a back step completes on its own seek, not on position ticks', () {
      fakeAsync((async) {
        start(FrameCommand.backward);
        async.flushMicrotasks();
        move(10016); // playback still ticking forward
        seek(true);
        move(9983);
        async.flushMicrotasks();
        expect(result, isNull);
        seek(false);
        async.flushMicrotasks();
        expect(result, isTrue);
        expect(positions.hasListener || seeking.hasListener, isFalse);
      });
    });

    test('an initial or stale seeking=false does not complete a back step or seek', () {
      for (final kind in [FrameCommand.backward, FrameCommand.seek]) {
        fakeAsync((async) {
          start(kind);
          async.flushMicrotasks();
          seek(false); // mpv's initial notification, or a late one
          async.flushMicrotasks();
          expect(result, isNull, reason: '$kind');
          seek(true);
          seek(false);
          async.flushMicrotasks();
          expect(result, isTrue, reason: '$kind');
        });
      }
    });

    test('a fast back step whose seek notifications coalesced completes on the move', () {
      fakeAsync((async) {
        start(FrameCommand.backward);
        async.flushMicrotasks();
        move(9983);
        async.flushMicrotasks();
        expect(result, isTrue);
        expect(async.elapsed, lessThan(const Duration(seconds: 1)));
      });
    });

    test('a command sent while a seek runs waits for that seek to end first', () {
      fakeAsync((async) {
        start(FrameCommand.backward, seekingAtStart: true);
        async.flushMicrotasks();
        expect(sent, isFalse);
        seek(false); // the earlier seek ends; not ours
        async.flushMicrotasks();
        expect(sent, isTrue);
        expect(result, isNull);
        seek(true);
        seek(false);
        async.flushMicrotasks();
        expect(result, isTrue);
      });
    });

    test('a back step slower than the timeout is not released before its seek ends', () {
      fakeAsync((async) {
        start(FrameCommand.backward);
        async.flushMicrotasks();
        seek(true);
        async.elapse(const Duration(seconds: 10));
        expect(result, isNull);
        seek(false);
        async.flushMicrotasks();
        expect(result, isTrue);
      });
    });

    test('a forward frame delivered during a seek counts once the seek clears', () {
      fakeAsync((async) {
        start(FrameCommand.forward);
        async.flushMicrotasks();
        move(10000); // same frame reported again
        seek(true);
        move(10016);
        async.flushMicrotasks();
        expect(result, isNull);
        seek(false); // no further position event follows
        async.flushMicrotasks();
        expect(result, isTrue);
        expect(async.elapsed, lessThan(const Duration(seconds: 1)));
      });
    });

    test('a command ends without a frame when the engine closes', () {
      fakeAsync((async) {
        start(FrameCommand.backward);
        async.flushMicrotasks();
        seek(true);
        seeking.close();
        async.flushMicrotasks();
        expect(result, isFalse);
      });
    });

    test('a seek ends with its own events, not with the late position of the one before', () {
      fakeAsync((async) {
        start(FrameCommand.seek);
        async.flushMicrotasks();
        move(20000); // where the seek before landed
        async.flushMicrotasks();
        expect(result, isNull);
        seek(true);
        move(30000);
        async.flushMicrotasks();
        expect(result, isNull);
        seek(false);
        async.flushMicrotasks();
        expect(result, isTrue);
      });
    });

    test('a seek that mpv does not carry out ends, too', () {
      fakeAsync((async) {
        start(FrameCommand.seek);
        async.flushMicrotasks();
        move(20000);
        async.elapse(const Duration(milliseconds: 500));
        asked = questions.length;
        questions.last.complete(false);
        async.elapse(const Duration(milliseconds: 99));
        expect(questions, hasLength(asked), reason: 'mpv could still be in the same pass');
        async.elapse(const Duration(milliseconds: 1));
        expect((questions.length, result), (2, null), reason: 'one answer can come before mpv looked at the seek');
        questions.last.complete(false);
        async.elapse(Duration.zero);
        expect(result, isFalse);
      });
    });

    test('a seek that a busy mpv starts late stays open', () {
      fakeAsync((async) {
        start(FrameCommand.seek);
        async.elapse(const Duration(seconds: 20));
        expect((questions.length, result), (1, null), reason: 'no answer, no end');
        asked = questions.length;
        questions.last.complete(false);
        async.elapse(const Duration(milliseconds: 99));
        expect(questions, hasLength(asked), reason: 'mpv could still be in the same pass');
        async.elapse(const Duration(milliseconds: 1));
        seek(true); // before the second answer
        questions.last.complete(false);
        async.elapse(const Duration(seconds: 20));
        expect(result, isNull);
        seek(false);
        async.flushMicrotasks();
        expect(result, isTrue);
      });
    });

    test('a seek held back by another one is asked about again after that', () {
      fakeAsync((async) {
        start(FrameCommand.seek);
        async.elapse(const Duration(milliseconds: 500));
        questions.last.complete(true);
        async.elapse(const Duration(seconds: 20));
        expect((questions.length, result), (1, null));
        seek(false); // the other one, whose start was before
        async.flushMicrotasks();
        asked = questions.length;
        questions.last.complete(false);
        async.elapse(const Duration(milliseconds: 99));
        expect(questions, hasLength(asked), reason: 'mpv could still be in the same pass');
        async.elapse(const Duration(milliseconds: 1));
        questions.last.complete(false);
        async.elapse(Duration.zero);
        expect((questions.length, result), (3, false));
      });
    });

    test('a refused seek ends at once', () {
      fakeAsync((async) {
        start(FrameCommand.seek, accepted: false);
        async.flushMicrotasks();
        expect((questions.length, result), (0, false));
      });
    });

    test('nothing is sent to a file that was opened while it waited, and what runs ends', () {
      fakeAsync((async) {
        start(FrameCommand.forward, seekingAtStart: true);
        async.flushMicrotasks();
        replaced = true;
        seek(false);
        async.flushMicrotasks();
        expect((sent, result), (false, false));

        start(FrameCommand.backward);
        async.flushMicrotasks();
        replaced = true;
        seek(false);
        async.flushMicrotasks();
        expect(result, isFalse);
      });
    });

    test('a forward step completes on a move outside a seek', () {
      fakeAsync((async) {
        start(FrameCommand.forward);
        async.flushMicrotasks();
        move(10016);
        async.flushMicrotasks();
        expect(result, isTrue);
      });
    });

    test('a step that cannot move (first frame) completes false after the timeout', () {
      fakeAsync((async) {
        start(FrameCommand.backward, from: Duration.zero);
        async.elapse(const Duration(milliseconds: 2999));
        expect(result, isNull);
        async.elapse(const Duration(milliseconds: 1));
        expect(result, isFalse); // the benchmark counts this as a timeout
      });
    });
  });
}
