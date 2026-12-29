import 'package:flutter_test/flutter_test.dart';
import 'package:vokoma/features/player/watch_tracker.dart';
import 'package:vokoma/sync/watch_state.dart';

void main() {
  var clock = Duration.zero;
  late WatchTracker tracker;

  setUp(() {
    clock = Duration.zero;
    tracker = WatchTracker(clock: () => clock);
  });

  Duration ms(int value) => Duration(milliseconds: value);

  /// Plays from [from] to [to], with an update every [every] ms of real time.
  void play(int from, int to, {double speed = 1, int every = 40}) {
    for (var p = from.toDouble(); p < to; p += every * speed) {
      tracker.position(ms(p.round()), playing: true, speed: speed);
      clock += ms(every);
    }
    tracker.position(ms(to), playing: true, speed: speed);
  }

  /// What was seen, as the seek bar would show it.
  List<String> seen() => [
    for (final r in joinRanges([for (final r in tracker.take()) WatchRange(r.startMs, r.endMs, r.kind, 0)]))
      '${r.kind.name} ${r.startMs}-${r.endMs}',
  ];

  test('playback is one range, also when it is read in pieces', () {
    play(1000, 6000);
    final first = tracker.take();
    play(6000, 11000);
    expect(
      [...first, ...tracker.take()],
      [(startMs: 1000, endMs: 6000, kind: RangeKind.played), (startMs: 6000, endMs: 11000, kind: RangeKind.played)],
    );
    expect(tracker.take(), isEmpty);
  });

  test('2x and faster playback leaves no gaps', () {
    play(0, 60000, speed: 2, every: 250);
    play(60000, 120000, speed: 4, every: 250);
    expect(seen(), ['played 0-120000']);
  });

  test('a busy phone that reports late loses nothing', () {
    play(0, 5000);
    clock += ms(4000);
    play(9000, 12000);
    expect(seen(), ['played 0-12000']);
  });

  test('buffering adds nothing', () {
    play(0, 5000);
    clock += ms(60000);
    play(5000, 8000);
    expect(seen(), ['played 0-8000']);
  });

  test('a pause does not break the range, and time spent paused explains no step', () {
    play(0, 5000);
    tracker.playingChanged();
    clock += ms(3600000);
    tracker.playingChanged();
    play(5000, 6000);
    expect(seen(), ['played 0-6000']);
    clock += ms(3600000);
    tracker.playingChanged();
    play(900000, 901000);
    expect(seen(), ['played 900000-901000'], reason: 'an unannounced jump is a gap');
  });

  test('a jump of up to 45 s is skimmed, a longer one is a gap', () {
    play(0, 5000);
    tracker.jump(ms(5000), ms(50000));
    play(50000, 52000);
    expect(seen(), ['played 0-5000', 'skimmed 5000-50000', 'played 50000-52000']);
    tracker.jump(ms(52000), ms(97001));
    play(97001, 98000);
    expect(seen(), ['played 97001-98000']);
  });

  test('a jump back marks nothing', () {
    play(60000, 65000);
    tracker.jump(ms(65000), ms(35000));
    play(35000, 36000);
    expect(seen(), ['played 35000-36000', 'played 60000-65000']);
  });

  test('playback that goes on until the seek takes effect still counts', () {
    play(0, 5000);
    tracker.jump(ms(5000), ms(105000));
    play(5000, 5400);
    tracker.seeking = true;
    // mpv reports the target while it still looks for the frame.
    tracker.position(ms(105000), playing: true, speed: 1);
    clock += ms(6000);
    tracker.seeking = false;
    play(104000, 106000);
    expect(seen(), ['played 0-5400', 'played 104000-106000']);
  });

  test('a seek nobody announced or reported is noticed by the position', () {
    play(0, 5000);
    play(15000, 16000);
    play(3000, 3500);
    expect(seen(), ['played 0-5000', 'played 15000-16000']);
  });

  test('a small jump too quick for the engine to report is not played', () {
    play(0, 5000);
    // The clock alone would explain this second.
    clock += ms(1000);
    tracker.jump(ms(5000), ms(6000));
    play(6000, 7000);
    expect(seen(), ['played 0-5000', 'skimmed 5000-6000', 'played 6000-7000']);
  });

  test('double-taps in a row are short jumps, however far they lead', () {
    play(0, 5000);
    for (var i = 0; i < 8; i++) {
      tracker.jump(ms(5000 + i * 10000), ms(15000 + i * 10000));
    }
    play(85000, 86000);
    expect(seen(), ['played 0-5000', 'skimmed 5000-85000', 'played 85000-86000']);
  });

  test('a held arrow key repeats from the old position', () {
    play(0, 5000);
    for (var i = 0; i < 4; i++) {
      tracker.jump(ms(5000), ms(35000));
    }
    play(125000, 126000);
    expect(seen(), ['played 0-5000', 'skimmed 5000-125000', 'played 125000-126000']);
  });

  test('a jump that goes nowhere does not shift a later one', () {
    play(0, 1000);
    tracker.jump(ms(1000), ms(1000));
    play(1000, 60000);
    tracker.jump(ms(60000), ms(70000));
    play(70000, 71000);
    expect(seen(), ['played 0-60000', 'skimmed 60000-70000', 'played 70000-71000']);
  });

  test('a keyframe after the target leaves no gap', () {
    play(0, 5000);
    tracker.jump(ms(5000), ms(15000));
    play(16800, 18000);
    expect(seen(), ['played 0-5000', 'skimmed 5000-16800', 'played 16800-18000']);
  });

  test('scrubbing marks nothing', () {
    play(0, 5000);
    tracker.playingChanged();
    for (final p in [6000, 9000, 20000, 12000]) {
      tracker.scrub();
      tracker.seeking = true;
      tracker.position(ms(p), playing: false, speed: 1);
      tracker.seeking = false;
      tracker.position(ms(p - 200), playing: false, speed: 1);
      clock += ms(300);
    }
    tracker.playingChanged();
    play(12000, 13000);
    expect(seen(), ['played 0-5000', 'played 11800-13000']);
  });

  test('fast playback counts at once after a seek has landed', () {
    void seek(int from, int to, {bool reported = true, int? lands}) {
      tracker.jump(ms(from), ms(to));
      if (reported) {
        tracker.seeking = true;
        clock += ms(200);
        tracker.seeking = false;
      }
      play(lands ?? to, (lands ?? to) + 2100, speed: 1.75, every: 300);
    }

    play(0, 5000);
    seek(5000, 105000);
    seek(107100, 205000, lands: 203000);
    seek(205100, 305000, reported: false);
    expect(seen(), ['played 0-5000', 'played 105000-107100', 'played 203000-205100', 'played 305000-307100']);

    tracker.scrub(ms(405000));
    tracker.seeking = true;
    clock += ms(200);
    tracker.seeking = false;
    play(405000, 407100, speed: 1.75, every: 300);
    expect(seen(), ['played 405000-407100']);
  });

  test('an old position after a seek does not make the jump look played', () {
    play(0, 5000);
    tracker.jump(ms(5000), ms(9000));
    tracker.seeking = true;
    tracker.seeking = false;
    tracker.position(ms(5040), playing: true, speed: 2);
    // Long enough to explain the jump, if this had been the landing.
    clock += ms(1800);
    play(9000, 10000, speed: 2);
    expect(seen(), ['played 0-5000', 'skimmed 5000-9000', 'played 9000-10000']);
  });

  test('an old position after a scrub does not make the scrubbed part look played', () {
    play(0, 5000);
    tracker.scrub(ms(7000));
    tracker.seeking = true;
    tracker.seeking = false;
    tracker.position(ms(5040), playing: true, speed: 1);
    clock += ms(1800);
    play(7000, 8050, speed: 1.75, every: 300);
    expect(seen(), ['played 0-5000', 'played 7000-8050']);
  });

  test('a new jump after a landing is not played either', () {
    play(0, 5000);
    tracker.jump(ms(5000), ms(105000));
    tracker.seeking = true;
    tracker.seeking = false;
    play(105000, 106000);
    clock += ms(1500);
    tracker.jump(ms(106000), ms(107000));
    play(107000, 108000);
    expect(seen(), [
      'played 0-5000', 'played 105000-106000', 'skimmed 106000-107000', 'played 107000-108000', //
    ]);
  });

  test('a position that moves while paused after a landing is not played', () {
    play(0, 5000);
    tracker.playingChanged();
    tracker.jump(ms(5000), ms(105000));
    tracker.seeking = true;
    tracker.seeking = false;
    tracker.position(ms(105000), playing: false, speed: 1.75);
    clock += ms(1000);
    tracker.position(ms(106000), playing: false, speed: 1.75);
    expect(seen(), ['played 0-5000']);
  });

  test('frame steps count as shown', () {
    for (var p = 1000; p <= 1400; p += 40) {
      tracker.position(ms(p), playing: false, speed: 1);
      clock += ms(800);
    }
    expect(seen(), ['played 1000-1400']);
  });
}
