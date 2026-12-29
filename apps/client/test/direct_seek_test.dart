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
}
