import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vokoma/engine/player_engine.dart';
import 'package:vokoma/engine/web_engine.dart';

void main() {
  // Flutter's Chrome runner serves files in test/ at the origin root.
  final fixture = Uri.base.resolve('/engine_fixture.webm');
  final invalid = Uri.base.resolve('/engine_invalid.webm');
  late PlayerEngine engine;

  setUp(() => engine = WebEngine());
  tearDown(() => engine.dispose());

  test('rejects external origins, credentials and headers before opening', () async {
    for (final uri in [
      fixture.replace(port: fixture.port == 80 ? 81 : 80),
      fixture.replace(userInfo: 'invalid'),
      fixture.replace(query: 'invalid'),
      fixture.replace(fragment: 'invalid'),
      Uri.parse('data:video/webm,invalid'),
    ]) {
      await expectLater(engine.open(uri), throwsArgumentError);
    }
    await expectLater(engine.open(fixture, httpHeaders: {'X-Test': 'invalid'}), throwsArgumentError);
    expect(engine.state, EngineState.idle);
  });

  test('opens paused, seeks, steps, plays and ends', () async {
    final errors = <String>[];
    engine.errorStream.listen(errors.add);
    await engine.setMuted(true);
    await engine.open(fixture, play: false, start: const Duration(milliseconds: 500));
    expect(engine.state, EngineState.paused);
    expect(engine.muted, isTrue);
    expect(engine.duration.inMilliseconds, closeTo(2000, 50));
    expect(engine.position.inMilliseconds, closeTo(500, 50));
    expect(engine.videoSize, const Size(160, 90));
    final settled = engine.seekingStream.skipWhile((seeking) => !seeking).take(2).toList();
    await engine.seekAndSettle(const Duration(seconds: 1));
    expect(await settled, [true, false]);
    final before = engine.position;
    expect(await engine.stepForward(), isTrue);
    expect(engine.position, greaterThan(before));
    expect(await engine.stepBackward(), isTrue);
    expect(engine.position.inMilliseconds, closeTo(1000, 5));
    await engine.setSpeed(2);
    expect(engine.speed, 2);
    await engine.playOrPause();
    expect(engine.playing, isTrue);
    await engine.pause();
    expect(engine.playing, isFalse);
    final ended = engine.stateStream.firstWhere((s) => s == EngineState.ended);
    await engine.play();
    await ended;
    expect(engine.playing, isFalse);
    expect(errors, isEmpty);
  });

  test('reports an undecodable response once and can reopen', () async {
    final failures = <Uri>[];
    final errors = <String>[];
    engine.failedStream.listen(failures.add);
    engine.errorStream.listen(errors.add);
    await engine.open(invalid, play: false);
    await Future<void>.delayed(Duration.zero);
    expect(failures, [invalid]);
    expect(errors.single, contains('native app'));
    expect(engine.state, EngineState.idle);
    await engine.open(fixture, play: false);
    expect(engine.state, EngineState.paused);
    expect(failures, [invalid]);
  });

  test('replacement and disposal settle outstanding operations without stale failures', () async {
    final failures = <Uri>[];
    final errors = <String>[];
    engine.failedStream.listen(failures.add);
    engine.errorStream.listen(errors.add);
    final first = engine.open(invalid);
    final second = engine.open(fixture, play: false);
    await Future.wait([first, second]);
    expect(engine.state, EngineState.paused);
    final pending = engine.open(invalid);
    await engine.dispose();
    await pending;
    expect(errors, isEmpty);
    expect(failures, isEmpty);
    await expectLater(engine.open(fixture), throwsStateError);
  });
}
