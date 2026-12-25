import 'dart:ui';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vokoma/features/player/touch_gestures.dart';

class Log implements TouchActions {
  final calls = <String>[];
  ZoomState last = ZoomState.none;

  @override
  void toggleControls() => calls.add('toggle');
  @override
  void undoToggle() => calls.add('undo');
  @override
  void tapSeek({required bool forward, required bool first}) =>
      calls.add('${first ? 'first' : 'more'} ${forward ? 'forward' : 'back'}');
  @override
  void holdStart() => calls.add('hold');
  @override
  void holdEnd() => calls.add('release');
  @override
  void zoom(ZoomState zoom) => last = zoom;
}

const left = Offset(50, 100);
const center = Offset(300, 100);
const right = Offset(550, 100);

void main() {
  late Log log;
  late TouchGestures g;

  setUp(() {
    log = Log();
    g = TouchGestures(log)..size = const Size(600, 200);
  });

  void run(void Function(FakeAsync async) body) => fakeAsync((async) {
    body(async);
    g.dispose();
  });

  void tap(Offset at) {
    g.down(1, at);
    g.up(1);
  }

  test('a tap toggles the controls at once, everywhere', () {
    run((async) {
      for (final at in [left, center, right]) {
        tap(at);
        async.elapse(const Duration(seconds: 1));
      }
      expect(log.calls, ['toggle', 'toggle', 'toggle']);
    });
  });

  test('a double-tap takes the toggle back and jumps; more taps add up', () {
    run((async) {
      tap(right);
      async.elapse(const Duration(milliseconds: 200));
      tap(right);
      expect(log.calls, ['toggle', 'undo', 'first forward']);
      for (var i = 0; i < 3; i++) {
        async.elapse(const Duration(milliseconds: 700)); // slower than a double-tap
        tap(right);
      }
      expect(log.calls.skip(3), ['more forward', 'more forward', 'more forward']);
      async.elapse(const Duration(seconds: 1));
      tap(right);
      expect(log.calls.last, 'toggle', reason: 'the series is over');
    });
  });

  test('the other side turns the series around', () {
    run((async) {
      tap(right);
      tap(right);
      tap(left);
      tap(left);
      expect(log.calls, ['toggle', 'undo', 'first forward', 'first back', 'more back']);
    });
  });

  test('two slow taps, two sides, or the centre never jump', () {
    run((async) {
      tap(right);
      async.elapse(const Duration(milliseconds: 301));
      tap(right);
      async.elapse(const Duration(seconds: 1));
      tap(left);
      tap(right);
      async.elapse(const Duration(seconds: 1));
      tap(center);
      tap(center);
      expect(log.calls, List.filled(6, 'toggle'));
    });
  });

  test('holding lasts until release and is no tap', () {
    run((async) {
      g.down(1, left);
      async.elapse(const Duration(milliseconds: 499));
      expect(log.calls, isEmpty);
      async.elapse(const Duration(milliseconds: 1));
      g.move(1, right); // the finger may wander
      async.elapse(const Duration(seconds: 5));
      expect(log.calls, ['hold']);
      g.up(1);
      expect(log.calls, ['hold', 'release']);
    });
  });

  test('a hold ends when the system takes the touch or a second finger lands', () {
    run((async) {
      g.down(1, left);
      async.elapse(const Duration(seconds: 1));
      g.cancel(1);
      expect(log.calls, ['hold', 'release']);
      g.down(1, left);
      async.elapse(const Duration(seconds: 1));
      g.down(2, right);
      g.up(1);
      g.up(2);
      expect(log.calls, ['hold', 'release', 'hold', 'release']);
    });
  });

  test('a swipe does nothing', () {
    run((async) {
      g.down(1, center);
      g.move(1, center + const Offset(0, 60));
      async.elapse(const Duration(seconds: 1));
      g.up(1);
      expect(log.calls, isEmpty);
    });
  });

  // In small steps, as a real screen reports it.
  void spread(double from, double to) {
    for (var i = 1; i <= 100; i++) {
      final half = Offset((from + (to - from) * i / 100) / 2, 0);
      g.move(1, center - half);
      g.move(2, center + half);
    }
  }

  void pinch(double from, double to) {
    g.down(1, center - Offset(from / 2, 0));
    g.down(2, center + Offset(from / 2, 0));
    spread(from, to);
  }

  void lift() {
    g.up(1);
    g.up(2);
  }

  test('two clumsy fingers neither zoom nor tap', () {
    run((async) {
      pinch(200, 226);
      lift();
      expect(log.last, ZoomState.none);
      expect(log.calls, isEmpty);
    });
  });

  test('zoom starts without a jump after 15%, follows the fingers and has a limit', () {
    run((async) {
      pinch(200, 230);
      expect(log.last.scale, closeTo(1, 0.01));
      spread(230, 460);
      expect(log.last.scale, closeTo(2, 0.02));
      lift();
      final kept = log.last.scale;
      expect(kept, greaterThan(1.8));
      pinch(20, 580);
      expect(log.last.scale, TouchGestures.maxZoom);
      lift();
    });
  });

  test('zoom below 1.1 returns to normal on release', () {
    run((async) {
      pinch(200, 400);
      lift();
      expect(log.last.scale, greaterThan(1.5));
      pinch(400, 100);
      lift();
      expect(log.last, ZoomState.none);
    });
  });

  test('two fingers move a zoomed picture, but not past its edge', () {
    run((async) {
      pinch(200, 400);
      lift();
      final zoomed = log.last;
      g.down(1, const Offset(200, 100));
      g.down(2, const Offset(400, 100));
      for (var i = 1; i <= 30; i++) {
        g.move(1, Offset(200.0 + i, 100));
        g.move(2, Offset(400.0 + i, 100));
      }
      expect(log.last.scale, zoomed.scale);
      expect(log.last.offset.dx, closeTo(zoomed.offset.dx + 30, 0.001));
      for (var i = 1; i <= 100; i++) {
        g.move(1, Offset(230.0 + i * 20, 100));
        g.move(2, Offset(430.0 + i * 20, 100));
      }
      expect(log.last.offset.dx, closeTo(300 * (zoomed.scale - 1), 0.001));
      lift();
    });
  });

  test('without zoom two fingers do not move the picture', () {
    run((async) {
      g.down(1, const Offset(200, 100));
      g.down(2, const Offset(400, 100));
      g.move(1, const Offset(220, 120));
      g.move(2, const Offset(420, 120));
      expect(log.last, ZoomState.none);
      lift();
    });
  });
}
