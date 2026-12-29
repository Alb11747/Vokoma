import 'package:flutter_test/flutter_test.dart';
import 'package:vokoma/engine/direct_seek.dart';

void main() {
  const hour = Duration(hours: 1);
  Duration s(num seconds) => Duration(milliseconds: (seconds * 1000).round());

  test('jumps a little before the target', () {
    final exact = DirectSeek(s(1800), hour, exact: true);
    expect(exact.percent * 36, closeTo(1797.5, 0.01));
    expect(exact.landed(s(1799)), isTrue);
    expect(DirectSeek(s(1800), hour, exact: false).percent * 36, closeTo(1799, 0.01));
    expect(DirectSeek(s(1), hour, exact: true).percent, 0);
    expect(DirectSeek(s(0.2), hour, exact: true).landed(s(0.021)), isTrue);
  });

  test('an exact seek needs the target ahead, a keyframe seek only near', () {
    for (final (at, exact, keyframe) in [
      (1791, false, false),
      (1793, true, false),
      (1798, true, true),
      (1799.9, false, true),
      (1802, false, true),
      (1804, false, false),
    ]) {
      expect(DirectSeek(s(1800), hour, exact: true).landed(s(at)), exact, reason: '$at');
      expect(DirectSeek(s(1800), hour, exact: false).landed(s(at)), keyframe, reason: '$at');
    }
  });

  test('a changing bitrate is corrected', () {
    // The first half of the time has a quarter of the bytes.
    Duration timeAt(double percent) => s(percent <= 25 ? percent * 72 : 1800 + (percent - 25) * 24);
    for (final target in [100, 900, 1700, 1900, 2700, 3500]) {
      final jump = DirectSeek(s(target), hour, exact: true);
      var jumps = 1;
      while (!jump.landed(timeAt(jump.percent))) {
        jumps++;
      }
      expect(jumps, lessThanOrEqualTo(DirectSeek.maxJumps), reason: '$target');
    }
  });

  test('landing at the same place again does not end in an error', () {
    final jump = DirectSeek(s(1800), hour, exact: true);
    for (var i = 0; i < 5; i++) {
      expect(jump.landed(s(1799.9)), isFalse);
      expect(jump.percent, inInclusiveRange(0, 100));
    }
  });

  test('what mpv can seek to without the file', () {
    const state = '{"seekable-ranges":[{"start":0.0,"end":5.0},{"start":100.5,"end":110.0}],"eof-cached":false}';
    for (final (time, cached) in [(3, true), (4.9, false), (50, false), (100.4, false), (101, true), (109.9, false)]) {
      expect(isCached(state, s(time)), cached, reason: '$time');
    }
    expect(isCached(state.replaceFirst('false', 'true'), s(109.9)), isTrue, reason: 'the end of the file');
    const start = '{"seekable-ranges":[{"start":0.021,"end":5.0}],"bof-cached":true,"eof-cached":false}';
    expect((isCached(start, s(0)), isCached(start.replaceFirst('true', 'false'), s(0))), (true, false));
    expect(isCached('', s(1)), isFalse);
    expect(isCached('{"cache-end":1.0}', s(1)), isFalse);
  });

  test('an exact seek counts only at the target', () {
    for (final (at, paused, playing) in [
      (99.8, false, false),
      (99.95, true, true),
      (100.022, true, true),
      (100.5, false, true),
      (102, false, false),
    ]) {
      expect((isExact(s(at), s(100)), isExact(s(at), s(100), playing: true)), (paused, playing), reason: '$at');
    }
  });

  group('the steps', () {
    /// Runs one with an mpv that lands at [landings], and notes what it was
    /// told. After [replaceAfter] answers another file is open.
    Future<({bool shown, String told})> run({
      List<double> landings = const [1799],
      bool exact = true,
      bool cached = true,
      bool inCache = true,
      bool jumps = true,
      Duration? length = hour,
      int? replaceAfter,
    }) async {
      final told = <String>[];
      var answers = 0;
      var landing = 0;
      Future<T> answer<T>(String? name, T value) async {
        if (name != null) told.add(name);
        await Future<void>.delayed(Duration.zero);
        answers++;
        return value;
      }

      final shown = await runDirectSeek(
        target: s(1800),
        length: length,
        exact: exact,
        jump: (_) => answer('jump', jumps),
        position: () => answer(null, s(landings[landing < landings.length - 1 ? landing++ : landing])),
        untilCached: () => answer('wait', cached),
        seekInCache: () => answer('cache', inCache),
        ordinary: () => answer('ordinary', true),
        replaced: () => replaceAfter != null && answers >= replaceAfter,
      );
      return (shown: shown, told: told.join(' '));
    }

    test('end in the cache, or in an ordinary seek', () async {
      expect(await run(), (shown: true, told: 'jump wait cache'));
      expect(await run(exact: false), (shown: true, told: 'jump'));
      expect(await run(landings: [1810, 1799]), (shown: true, told: 'jump jump wait cache'));
      expect(await run(landings: [1810]), (shown: true, told: 'jump jump jump ordinary'));
      expect(await run(jumps: false), (shown: true, told: 'jump ordinary'));
      expect(await run(cached: false), (shown: true, told: 'jump wait ordinary'));
      expect(await run(inCache: false), (shown: true, told: 'jump wait cache ordinary'));
      expect(await run(length: null), (shown: true, told: 'ordinary'));
      expect(await run(length: s(1800)), (shown: true, told: 'ordinary'));
    });

    test('nothing is sent once another file is open, whenever that is', () async {
      for (final (after, told) in [(0, ''), (1, 'jump'), (2, 'jump'), (3, 'jump wait'), (4, 'jump wait cache')]) {
        expect(await run(replaceAfter: after, inCache: false), (shown: false, told: told), reason: '$after');
      }
      expect(await run(landings: [1810], replaceAfter: 3), (shown: false, told: 'jump jump'));
      expect(await run(cached: false, replaceAfter: 3), (shown: false, told: 'jump wait'));
    });
  });
}
