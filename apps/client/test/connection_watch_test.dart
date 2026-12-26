import 'package:flutter_test/flutter_test.dart';
import 'package:vokoma/features/player/connection_watch.dart';

void main() {
  /// The seconds until the stream counts as stuck, or null within 3 minutes.
  int? stuckAfter({bool waiting = true, bool broken = false, int bytes = 0, int position = 0}) {
    final watch = ConnectionWatch();
    for (var i = 0; i < 180; i++) {
      final stuck = watch.stuck(
        waiting: waiting,
        received: i * bytes,
        position: Duration(milliseconds: i * position),
        broken: broken,
      );
      if (stuck) return i;
    }
    return null;
  }

  test('a broken connection shows soon, silence later', () {
    expect(stuckAfter(broken: true), ConnectionWatch.whenBroken.inSeconds);
    expect(stuckAfter(), ConnectionWatch.whenSilent.inSeconds);
  });

  test('a slow connection, playback from the buffer and a pause are not stuck', () {
    expect(stuckAfter(bytes: 1), isNull);
    expect(stuckAfter(broken: true, position: 40), isNull);
    expect(stuckAfter(broken: true, waiting: false), isNull);
  });
}
