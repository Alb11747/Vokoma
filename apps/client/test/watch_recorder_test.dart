import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vokoma/api/api.dart';
import 'package:vokoma/api/token_store.dart';
import 'package:vokoma/features/player/hotkeys.dart';
import 'package:vokoma/features/player/player_controller.dart';
import 'package:vokoma/features/player/watch_recorder.dart';
import 'package:vokoma/features/player/watch_tracker.dart';
import 'package:vokoma/sync/sync_client.dart';
import 'package:vokoma/sync/watch_state.dart';
import 'package:vokoma/sync/native_watch_store.dart';

import 'fake_engine.dart';
import 'fake_server.dart';

void main() {
  /// Runs [body] with a video of 24 minutes that is open and paused at 60 s.
  void withVideo(void Function(FakeAsync async, _Video video) body) => fakeAsync((async) {
    late Api api;
    final session = MemoryTokenStore()
      ..session = StoredSession(server: Uri.https('media.example'), refreshToken: 'r', deviceId: 'd');
    Api.restore(session, client: MockClient((_) async => throw http.ClientException('offline'))).then((a) => api = a!);
    async.flushMicrotasks();
    final video = _Video(async, _CountingSync(api, NativeWatchStore.inMemory()));
    body(async, video);
    video.recorder.dispose();
    video.controller.dispose();
  });

  test('only opening a video saves nothing', () {
    withVideo((async, video) {
      async.elapse(const Duration(minutes: 5));
      video.recorder.saveAndSend();
      expect(video.item, isNull);
      expect(video.sync.calls, 0);
    });
  });

  test('a confirmed paused step saves the landing without a watched interval', () {
    withVideo((async, video) {
      video.controller.step(forward: true);
      video.engine
        ..position = const Duration(milliseconds: 60040)
        ..positions.add(const Duration(milliseconds: 60040))
        ..finishStep();
      async.elapse(WatchRecorder.settleTime);
      expect(video.item!.position!.ms, 60040);
      expect(video.item!.ranges, isEmpty);
      expect(video.sync.calls, 1);
    });
  });

  test('a successful stationary back step creates no history or sync', () {
    withVideo((async, video) {
      video.controller.step(forward: false);
      video.engine.finishStep();
      async.flushMicrotasks();
      video.engine.positions.add(video.engine.position);
      async.elapse(WatchRecorder.settleTime);
      video.recorder.saveAndSend();
      expect(video.item, isNull);
      expect(video.sync.calls, 0);
    });
  });

  test('a delayed paused step sample saves only after the position moves', () {
    withVideo((async, video) {
      video.controller.step(forward: false);
      video.engine.finishStep();
      async.elapse(WatchRecorder.settleTime);
      expect(video.item, isNull);
      expect(video.sync.calls, 0);
      video.engine
        ..position = const Duration(milliseconds: 59960)
        ..positions.add(const Duration(milliseconds: 59960));
      async.elapse(WatchRecorder.settleTime);
      expect(video.item!.position!.ms, 59960);
      expect(video.item!.ranges, isEmpty);
      expect(video.sync.calls, 1);
    });
  });

  test('playing saves every 5 s and sends every 30 s', () {
    withVideo((async, video) {
      video.play(seconds: 14);
      expect(video.item!.position!.ms, inInclusiveRange(69000, 70100));
      expect(video.sync.calls, 0);
      video.play(seconds: 17);
      expect(video.sync.calls, 1);
      expect(video.item!.ranges.single.kind, RangeKind.played);
      expect(video.item!.ranges.single.startMs, 60000);
    });
  });

  test('a pause saves the exact place and sends it', () {
    withVideo((async, video) {
      video.play(seconds: 3);
      video.engine.pause();
      expect(video.item!.position!.ms, video.engine.position.inMilliseconds);
      expect(video.sync.calls, 1);
      final at = video.item!.position!.at;
      async.elapse(const Duration(minutes: 5));
      expect(video.item!.position!.at, at, reason: 'nothing happened since');
    });
  });

  test('until the engine reports a position, the place it was opened at counts', () {
    withVideo((async, video) {
      video.controller.opened(const Duration(minutes: 10));
      video.engine
        ..position = Duration.zero
        ..play()
        ..positions.add(Duration.zero);
      async.elapse(const Duration(seconds: 12));
      expect(video.item!.position!.ms, 600000);
      expect(video.item!.ranges, isEmpty);
      // A jump counts from there, too.
      video.controller.perform(const SeekBy(Duration(seconds: 30)));
      expect(video.item!.position!.ms, 630000);
      async.elapse(const Duration(seconds: 6));
      expect(video.item!.position!.ms, 630000);
      video.engine.finishSeek();
      async.flushMicrotasks();
      video.engine
        ..position = const Duration(seconds: 629)
        ..positions.add(const Duration(seconds: 629))
        ..pause();
      expect(video.item!.position!.ms, 629000);
    });
  });

  test('nothing is saved over and over while paused, but a failed save is repeated', () {
    withVideo((async, video) {
      video.play(seconds: 3);
      final errors = <Object>[];
      video.recorder.onError = errors.add;
      // Like a full disk.
      final db = video.sync.store.database
        ..execute("CREATE TEMP TRIGGER full BEFORE INSERT ON change BEGIN SELECT RAISE(ABORT, 'full'); END");
      video.engine.pause();
      expect(video.item, isNull);
      expect(errors, hasLength(1));
      async.elapse(const Duration(minutes: 1));
      expect(errors, hasLength(1));
      db.execute('DROP TRIGGER full');
      // As when the app is left.
      video.recorder.saveAndSend();
      expect(video.item!.position!.ms, 63000);
      expect(video.item!.ranges.single.endMs, 63000);
    });
  });

  test('what still moves after a pause is saved then, not when the app is left', () {
    withVideo((async, video) {
      var now = 1000;
      video.sync.store.now = () => now;
      video.play(seconds: 3);
      video.engine.pause();
      video.engine
        ..position += const Duration(milliseconds: 166)
        ..positions.add(video.engine.position);
      now = 2000;
      async.elapse(const Duration(seconds: 1));
      expect(video.item!.position, (ms: 63166, at: 2000));
      expect(video.sync.calls, 2);
      now = 9000;
      // As when the app is left. Another device may have gone on meanwhile.
      video.recorder.saveAndSend();
      expect(video.item!.position!.at, 2000);
    });
  });

  test('a seek saves its target at once and sends it when it has settled', () {
    withVideo((async, video) {
      video.controller.touchSeek(const Duration(seconds: 90));
      expect(video.item!.position!.ms, 90000);
      expect(video.item!.ranges, const [WatchRange(60000, 90000, RangeKind.skimmed, 5)]);
      async.elapse(const Duration(seconds: 3));
      expect(video.sync.calls, 0, reason: 'the seek still runs');
      video.engine.position = const Duration(seconds: 90);
      video.engine.finishSeek();
      async.elapse(const Duration(seconds: 1));
      expect(video.sync.calls, 1);
    });
  });

  test('arrow keys report their jumps as well', () {
    withVideo((async, video) {
      video.controller.perform(const SeekBy(Duration(seconds: 30)));
      video.controller.perform(const SeekBy(Duration(seconds: -5000)));
      expect(video.item!.ranges, const [WatchRange(60000, 90000, RangeKind.skimmed, 5)]);
      expect(video.item!.position!.ms, 0);
      async.elapse(const Duration(seconds: 1));
    });
  });

  test('scrubbing saves only where it ends and marks nothing', () {
    withVideo((async, video) {
      final c = video.controller..scrubStart();
      for (var s = 100; s < 130; s += 5) {
        c.scrubTo(Duration(seconds: s));
      }
      async.elapse(const Duration(seconds: 12));
      expect(video.item, isNull);
      c.scrubEnd(const Duration(seconds: 130));
      while (video.engine.pendingSeeks.isNotEmpty) {
        video.engine.finishSeek();
        async.flushMicrotasks();
      }
      video.engine.position = const Duration(seconds: 130);
      async.elapse(const Duration(seconds: 2));
      expect(video.item!.position!.ms, 130000);
      expect(video.item!.ranges, isEmpty);
    });
  });

  test('the recorder forwards the scrub target so the first second after landing counts', () {
    withVideo((async, video) {
      const target = Duration(seconds: 130);
      video.engine.positions.add(video.engine.position);
      video.controller
        ..scrubStart()
        ..scrubEnd(target);
      video.engine.finishSeek();
      async.flushMicrotasks();
      video.engine.position = target;
      video.engine.positions.add(target);
      video.engine.play();
      // A one-second step exceeds rounding slack and is inside the two-second
      // seek window. Only a recognised landing lets elapsed playback explain it.
      async.elapse(const Duration(seconds: 1));
      video.engine.position += const Duration(seconds: 1);
      video.engine.positions.add(video.engine.position);
      video.recorder.save();
      expect(video.item!.ranges, const [WatchRange(130000, 131000, RangeKind.played, 5)]);
    });
  });

  test('positions while the file is closed are not saved', () {
    withVideo((async, video) {
      video.play(seconds: 7);
      video.recorder.stop();
      final saved = video.item!.position!.ms;
      expect(saved, video.engine.position.inMilliseconds);
      video.engine
        ..pause()
        ..position = Duration.zero
        ..positions.add(Duration.zero);
      async.elapse(const Duration(seconds: 10));
      expect(video.item!.position!.ms, saved);
      final calls = video.sync.calls;
      async.elapse(const Duration(minutes: 2));
      expect(video.sync.calls, calls, reason: 'nothing is sent while playback is held back');
    });
  });

  test('an answer from the server does not move the video', () {
    withVideo((async, video) {
      video.play(seconds: 6);
      video.sync.store.apply(
        {
          'cursor': 1,
          'items': [
            FakeServer.itemJson(
              const WatchItem(
                itemId: 'i1',
                name: 'x',
                place: MediaPlace('r', '', kind: 'anime'),
                position: (ms: 900000, at: 99999),
                ranges: [WatchRange(800000, 900000, RangeKind.played, 99999)],
              ),
            ),
          ],
          'trackPrefs': <Object>[],
        },
        sent: const [],
        clockOffset: 0,
      );
      async.flushMicrotasks();
      expect(video.engine.calls, isEmpty);
      expect(video.engine.position, const Duration(seconds: 66));
      expect(video.recorder.ranges.value.last.endMs, 900000, reason: 'but the seek bar shows it');
    });
  });
}

class _CountingSync extends SyncClient {
  _CountingSync(super.api, super.store);
  int calls = 0;
  @override
  Future<SyncResult> sync() async {
    calls++;
    return SyncResult.ok;
  }
}

class _Video {
  _Video(this.async, this.sync) {
    sync.store.now = () => 5;
    sync.store.remember('i1', const FileEntry('a.mkv', fileId: 'f1', sizeBytes: 1), null);
    recorder.start();
  }

  final FakeAsync async;
  final _CountingSync sync;
  final engine = FakeEngine()
    ..duration = const Duration(minutes: 24)
    ..position = const Duration(seconds: 60);
  late final controller = PlayerController(engine);
  late final recorder = WatchRecorder(controller, sync, 'i1', tracker: WatchTracker(clock: () => async.elapsed));

  /// The saved state, null when nothing was saved.
  WatchItem? get item => switch (sync.store.item('i1')) {
    final item? when item.position != null => item,
    _ => null,
  };

  void play({required int seconds}) {
    if (!engine.playing) engine.play();
    for (var i = 0; i < seconds * 10; i++) {
      engine.positions.add(engine.position);
      async.elapse(const Duration(milliseconds: 100));
      engine.position += const Duration(milliseconds: 100);
    }
    engine.positions.add(engine.position);
  }
}
