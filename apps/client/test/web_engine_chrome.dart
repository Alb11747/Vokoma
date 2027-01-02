import 'dart:async';
import 'dart:js_interop';
import 'dart:ui_web' as ui_web;

import 'package:fake_async/fake_async.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vokoma/engine/browser_engine.dart';
import 'package:vokoma/engine/player_engine.dart';
import 'package:vokoma/engine/web_engine.dart';
import 'package:web/web.dart' as web;

void main() {
  // Flutter's Chrome runner serves files in test/ at the origin root.
  final fixture = Uri.base.resolve('/engine_fixture.webm');
  final invalid = Uri.base.resolve('/engine_invalid.webm');
  late BrowserEngine engine;

  setUpAll(() async {
    final workers = web.window.navigator.serviceWorker;
    final registration = await workers.register('/engine_ranges.js'.toJS).toDart;
    addTearDown(() async {
      await registration.unregister().toDart;
    });
    if (workers.controller == null) {
      final controlled = Completer<void>();
      workers.addEventListener(
        'controllerchange',
        ((web.Event _) => controlled.complete()).toJS,
        web.AddEventListenerOptions(once: true),
      );
      await controlled.future;
    }
  });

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

  for (final replace in [false, true]) {
    final expected = replace ? 'preserves a newer seek' : 'leaves the position alone';
    test('a seek that times out during opening $expected', () async {
      final opening = engine.open(fixture, play: false);
      // Advance just the first deadline before Chrome can deliver media
      // events. The actual file and any newer seek use the browser clock.
      final clock = FakeAsync();
      bool? result;
      clock.run((_) {
        final seek = engine.seekAndWait(const Duration(seconds: 1), relative: false);
        unawaited(seek.then<void>((moved) => result = moved));
      });
      final newer = replace ? engine.seekAndSettle(const Duration(milliseconds: 500)) : null;
      clock.elapse(const Duration(seconds: 5));
      expect(result, isFalse);
      await opening;
      clock.flushMicrotasks();
      if (newer != null) await newer;
      expect(engine.state, EngineState.paused);
      expect(engine.position.inMilliseconds, closeTo(replace ? 500 : 0, 5));
    });
  }

  testWidgets('mounts the decoded video with crop and leaves input to Flutter', (tester) async {
    // Flutter's widget test environment discards platform messages, including
    // the one that creates the actual HTML host. Enable it for this test only.
    final environment = ui_web.TestEnvironment.instance;
    addTearDown(() => ui_web.TestEnvironment.setUp(environment));
    ui_web.TestEnvironment.setUp(
      ui_web.TestEnvironment(
        forceTestFonts: environment.forceTestFonts,
        disableFontFallbacks: environment.disableFontFallbacks,
        keepSemanticsDisabledOnUpdate: environment.keepSemanticsDisabledOnUpdate,
        defaultToTestUrlStrategy: environment.defaultToTestUrlStrategy,
      ),
    );
    await tester.runAsync(() => engine.open(fixture, play: false));
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: engine.buildView(fit: BoxFit.cover),
      ),
    );
    await tester.pumpAndSettle();
    final surface = tester.widget<PlatformViewSurface>(find.byType(PlatformViewSurface));
    final host = ui_web.platformViewRegistry.getViewById(surface.controller.viewId) as web.HTMLDivElement;
    final video = host.querySelector('video') as web.HTMLVideoElement;
    expect(video.currentSrc, fixture.toString());
    expect(video.videoWidth, 160);
    expect(video.style.objectFit, 'cover');
    expect(host.style.pointerEvents, 'none');
    await tester.pumpWidget(const SizedBox.shrink());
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

  test('a second toggle cancels queued Play while checking a TS file', () async {
    await engine.setMuted(true);
    final opening = engine.open(Uri.base.resolve('/renamed/content'), fileName: 'renamed.ts', play: true);
    expect(engine.playing, isTrue);
    await engine.playOrPause();
    await opening;
    expect(engine.playing, isFalse);
  });

  test('keeps Play that comes while a wrong .ts name is checked', () async {
    await engine.setMuted(true);
    final opening = engine.open(Uri.base.resolve('/renamed/content'), fileName: 'renamed.ts', play: false);
    // The answer to what the file is cannot be here yet.
    await engine.play();
    await opening;
    await engine.positionStream
        .firstWhere((position) => position > const Duration(milliseconds: 200))
        .timeout(const Duration(seconds: 5));
    expect(engine.playing, isTrue);
  });

  test('reports an undecodable response once and can reopen', () async {
    final failures = <Uri>[];
    final errors = <String>[];
    engine.failedStream.listen(failures.add);
    engine.errorStream.listen(errors.add);
    await engine.open(invalid, play: false);
    await Future<void>.delayed(Duration.zero);
    expect(failures, [invalid]);
    expect(engine.failure, PlaybackFailure.format);
    expect(errors.single, contains('native app'));
    expect(engine.state, EngineState.idle);
    await engine.open(fixture, play: false);
    expect(engine.state, EngineState.paused);
    expect(engine.failure, isNull);
    expect(failures, [invalid]);
  });

  test('a video that does not load in time is not called unsupported', () async {
    // The deadline passes before Chrome can deliver any media event.
    FakeAsync().run((clock) {
      unawaited(engine.open(fixture, play: false));
      clock.elapse(const Duration(seconds: 30));
    });
    expect(engine.state, EngineState.idle);
    expect(engine.failure, PlaybackFailure.timeout);
    await engine.open(fixture, play: false);
    expect(engine.failure, isNull);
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
