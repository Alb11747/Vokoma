// Standalone release-mode Chrome fixture. See remux.cjs for the wire inputs.
import 'dart:async';

import 'package:sqlite3/wasm.dart';
import 'package:vokoma/api/library.dart';
import 'package:vokoma/api/sync_api.dart';
import 'package:vokoma/engine/browser_engine.dart';
import 'package:vokoma/engine/player_engine.dart';
import 'package:vokoma/engine/web_engine.dart';
import 'package:vokoma/features/player/player_controller.dart';
import 'package:vokoma/features/player/watch_recorder.dart';
import 'package:vokoma/sync/sync_client.dart';
import 'package:vokoma/sync/watch_store.dart';
import 'package:web/web.dart' as web;

class _Offline implements SyncApi {
  @override
  Future<Map<String, dynamic>> sync(Map<String, Object?> Function() body, {required Duration timeout}) async =>
      throw StateError('offline');
}

void check(bool ok, String detail) {
  if (!ok) throw StateError(detail);
}

Future<void> main() async {
  try {
    await exercise();
    web.document.title = 'passed';
  } catch (error, stack) {
    web.document.title = 'failed $error $stack';
  }
}

Future<void> exercise() async {
  final sqlite = await WasmSqlite3.loadFromUrlString('/sqlite3.wasm');
  sqlite.registerVirtualFileSystem(InMemoryFileSystem(), makeDefault: true);
  final store = WatchStore(sqlite.open('/watch.sqlite'));
  const file = FileEntry('fixture.ts', fileId: 'test', itemId: 'item', sizeBytes: 100);
  store.remember('item', file, null);
  final sync = SyncClient(_Offline(), store);
  final engine = WebEngine();
  final controller = PlayerController(engine);
  final uri = Uri.base.resolve('/api/files/test/content');
  final recorder = WatchRecorder(controller, sync, 'item', canRecord: () => engine.failure == null);
  Future<void> open(int ms) => engine.open(
    uri,
    play: false,
    fileName: file.name,
    start: Duration(milliseconds: ms),
  );
  void at(int ms) {
    final actual = engine.position.inMilliseconds;
    check(
      engine.settled && engine.failure == null && (actual - ms).abs() <= 40,
      '$ms landed $actual ${engine.failure}',
    );
    web.document.body!.appendChild(web.Text('landed $actual '));
  }

  Future<void> seek(int ms) async {
    controller.touchSeek(Duration(milliseconds: ms));
    await controller.seeksIdle;
    at(ms);
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }

  await open(0);
  at(0);
  check(engine.duration.inMilliseconds == 102000, 'duration');
  recorder.start();
  // Leave the initial file paused long enough to exercise backpressure.
  await Future<void>.delayed(const Duration(milliseconds: 750));
  await seek(86600);
  await seek(12700);
  recorder.save();
  final resume = store.item('item')!.resumeAt;
  check(resume.inMilliseconds == 12700, 'resume $resume');
  recorder.stop();
  await open(resume.inMilliseconds);
  at(12700);
  recorder.start();
  await engine.positionStream
      .firstWhere((_) => engine.gaps.isNotEmpty)
      .timeout(const Duration(seconds: 2), onTimeout: () => engine.position);
  check(engine.gaps.isNotEmpty, 'missing gap');
  await seek(28500);
  await engine.play();
  await engine.positionStream.firstWhere((p) => p.inMilliseconds >= 43300).timeout(const Duration(seconds: 7));
  await engine.pause();
  recorder.save();
  final ranges = store.item('item')!.ranges;
  web.document.body!.appendChild(web.Text('ranges $ranges '));
  check(ranges.any((r) => r.endMs > 29000 && r.endMs <= 30000), 'before $ranges');
  check(ranges.any((r) => r.startMs >= 42000), 'after $ranges');
  check(ranges.every((r) => r.endMs <= 30000 || r.startMs >= 42000), 'gap credited $ranges');
  final last = store.item('item')!.position!.ms;
  controller.touchSeek(const Duration(seconds: 75));
  await controller.seeksIdle;
  recorder.dispose();
  check(engine.failure == PlaybackFailure.transfer && store.item('item')!.position!.ms == last, 'stale revision');
  await open(86600);
  at(86600);
  await engine.setSpeed(4);
  final ended = engine.stateStream.firstWhere((s) => s == EngineState.ended);
  await engine.play();
  await ended.timeout(const Duration(seconds: 8));
  await engine.setSpeed(1);
  await controller.togglePlay();
  await engine.positionStream
      .firstWhere((p) => engine.playing && p.inMilliseconds > 100 && p.inMilliseconds < 1000)
      .timeout(const Duration(seconds: 3));
  await engine.pause();
  check(engine.remuxing && engine.duration.inMilliseconds == 102000, 'replay');
  await open(36000);
  at(42000);
  await Future<void>.delayed(const Duration(milliseconds: 100));
  await open(70000);
  check(engine.failure == PlaybackFailure.format, 'unsupported');
  final delayed = open(60000);
  await Future<void>.delayed(const Duration(milliseconds: 200));
  await engine.open(Uri.base.resolve('/engine_fixture.webm'), play: false, fileName: 'direct.webm');
  await delayed;
  await engine.seekAndSettle(const Duration(seconds: 1));
  at(1000);
  check(!engine.remuxing && engine.duration.inSeconds == 2, 'direct');
  await engine.open(Uri.base.resolve('/api/files/unsupported/content'), play: false, fileName: 'unsupported.ts');
  check(engine.failure == PlaybackFailure.format, 'ineligible transport');
  await engine.open(
    Uri.base.resolve('/api/files/replaced/content'),
    play: false,
    fileName: 'replaced.ts',
    start: const Duration(seconds: 1),
  );
  at(1000);
  check(!engine.remuxing && engine.videoSize != null, 'MP4 under transport name');
  await engine.seekAndSettle(const Duration(milliseconds: 500));
  at(500);
  controller.dispose();
  await engine.dispose();
  sync.close();
  store.close();
}
