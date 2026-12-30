// Standalone release-mode Chrome fixture. See remux.cjs for the wire inputs.
import 'dart:async';
import 'dart:js_interop';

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
    if (Uri.base.query == 'producers') {
      await Future.wait(['recoverProducer', 'exhaustProducer'].map(producer));
    } else if (Uri.base.query == 'inflight') {
      await Future.wait(['headers', 'body', 'timeout'].map(inflight));
    } else if (Uri.base.query == 'refusals') {
      await refusals();
    } else if (Uri.base.query == 'recover') {
      await recovery();
    } else {
      await exercise();
    }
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
  await engine.open(Uri.base.resolve('/api/files/old/content'), play: false, fileName: 'old.ts');
  check(engine.failure == PlaybackFailure.format, 'unbounded server');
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

// Each case has a separate HTTP request ledger. The local fixture server
// physically cuts the first transfer or finishes it early at a box boundary.
Future<void> recovery() async {
  final sqlite = await WasmSqlite3.loadFromUrlString('/sqlite3.wasm');
  sqlite.registerVirtualFileSystem(InMemoryFileSystem(), makeDefault: true);
  final store = WatchStore(sqlite.open('/recovery.sqlite'));
  const file = FileEntry('fixture.ts', fileId: 'gap', itemId: 'item', sizeBytes: 100);
  store.remember('item', file, null);
  final sync = SyncClient(_Offline(), store);
  final engine = WebEngine();
  final controller = PlayerController(engine);
  final recorder = WatchRecorder(controller, sync, 'item', canRecord: () => engine.failure == null);
  Future<void> open(String name, {int start = 0}) => engine.open(
    Uri.base.resolve('/api/files/$name/content'),
    fileName: file.name,
    start: Duration(milliseconds: start),
    play: false,
  );
  Future<void> reach(int ms) async {
    await engine.positionStream.firstWhere((p) => p.inMilliseconds >= ms).timeout(const Duration(seconds: 15));
    check(engine.failure == null && engine.playing, 'failed at $ms');
  }

  await engine.setSpeed(4);
  await engine.setMuted(true);
  await open('gap', start: 12700);
  recorder.start();
  await engine.play();
  // The server holds the retry until after this real save. Chrome can
  // advance through the extended sample while VOK1 is still missing.
  await reach(30000);
  await Future<void>.delayed(const Duration(seconds: 3));
  check(engine.gaps.isEmpty && engine.settled, 'gap marker arrived before the save');
  recorder.save();
  final pending = store.item('item')!;
  check(pending.position?.ms == 30000, 'unconfirmed position ${pending.position?.ms}');
  check(
    pending.ranges.isNotEmpty && pending.ranges.every((r) => r.endMs <= 30000),
    'unconfirmed history ${pending.ranges}',
  );
  final release = await web.window.fetch('/release'.toJS).toDart.timeout(const Duration(seconds: 3));
  check(release.ok, 'no pending gap recovery');
  await reach(45000);
  await engine.pause();
  recorder.save();
  final ranges = store.item('item')!.ranges;
  check(ranges.any((r) => r.startMs >= 42000), 'no progress past gap $ranges');
  check(ranges.every((r) => r.endMs <= 30000 || r.startMs >= 42000), 'gap credited $ranges');
  recorder.dispose();
  // With both tracks interrupted Chrome runs out of audio before the
  // picture edge. Hold the real, unmodified prefix until it stalls.
  await open('paired', start: 12700);
  await engine.play();
  await reach(29000);
  await Future<void>.delayed(const Duration(seconds: 2));
  check(engine.state == EngineState.buffering && engine.gaps.isEmpty, 'expected a stalled paired gap');
  final resume = await web.window.fetch('/release/paired'.toJS).toDart.timeout(const Duration(seconds: 3));
  check(resume.ok, 'paired reconnect missing');
  await reach(45000);
  check(engine.gaps.any((g) => g.startMs == 30000 && g.endMs == 42000), 'paired marker missing');
  Future<void> cut(String name) async {
    final result = await web.window.fetch('/cut/$name'.toJS).toDart.timeout(const Duration(seconds: 3));
    check(result.ok, 'missing active response for $name');
  }

  await open('paused');
  await engine.play();
  await reach(4000);
  await engine.pause();
  final held = engine.position;
  await cut('paused');
  await Future<void>.delayed(const Duration(seconds: 70));
  check(engine.failure == null && !engine.playing && engine.videoSize != null, 'lost paused picture');
  check((engine.position - held).abs().inMilliseconds < 100, 'paused position moved');
  await engine.play();
  // The cut lands inside the GOP ending at 25.72s.
  await reach(28000);
  check(engine.speed == 4 && engine.muted, 'lost playback preferences');
  await open('empty');
  await engine.play();
  await reach(1500);
  for (final name in ['exhaust', '401', '409', 'revision', 'duration-ms', 'origin-ms', 'codecs']) {
    await open(name);
    check(engine.failure == PlaybackFailure.transfer, 'unexpected recovery for $name');
  }
  await open('padding');
  check(engine.failure == PlaybackFailure.format, 'no playable progress');
  for (final name in ['seek', 'replace', 'dispose']) {
    await open(name);
    await engine.play();
    await cut(name);
    // Wait until the server has accepted the retry, but sent no headers.
    await web.window.fetch('/pending/$name'.toJS).toDart.timeout(const Duration(seconds: 8));
    if (name == 'seek') {
      await engine.seekAndSettle(const Duration(milliseconds: 86600));
      check(engine.position.inMilliseconds >= 86600 && engine.failure == null, 'seek lost');
    } else if (name == 'replace') {
      await open('replacement');
      check(engine.failure == null && engine.videoSize != null, 'replacement lost');
    } else {
      await engine.dispose();
    }
  }
  controller.dispose();
  sync.close();
  store.close();
}

Future<void> refusals() async {
  final engine = WebEngine();
  try {
    for (final name in ['temporary502', 'temporary429', 'persistent429', 'persistent502']) {
      await engine.open(
        Uri.base.resolve('/api/files/$name/content'),
        fileName: 'fixture.ts',
        start: const Duration(milliseconds: 12700),
        play: false,
      );
      if (name.startsWith('temporary')) {
        check(engine.failure == null && engine.settled && !engine.playing, 'failed to recover $name');
        check(engine.position.inMilliseconds == 12700, 'lost resume for $name');
        await engine.play();
        await engine.positionStream.firstWhere((p) => p.inMilliseconds >= 13500).timeout(const Duration(seconds: 4));
      } else {
        check(engine.failure == PlaybackFailure.transfer && engine.state == EngineState.idle, 'unbounded $name');
      }
    }
  } finally {
    await engine.dispose();
  }
}

// All three retries stall at the server. Only the actively playing one
// should time out before we release the other two.
Future<void> inflight(String name) async {
  final engine = WebEngine();
  try {
    await engine.setSpeed(2);
    await engine.setMuted(true);
    await engine.open(Uri.base.resolve('/api/files/$name/content'), fileName: 'fixture.ts', play: false);
    await engine.play();
    await web.window.fetch('/pending/$name'.toJS).toDart.timeout(const Duration(seconds: 12));
    if (name == 'timeout') {
      final active = Stopwatch()..start();
      await engine.stateStream.firstWhere((s) => s == EngineState.idle).timeout(const Duration(seconds: 33));
      check(active.elapsed.inSeconds >= 28 && engine.failure == PlaybackFailure.transfer, 'wrong active deadline');
      return;
    }
    await engine.pause();
    final held = engine.position;
    check(held.inSeconds >= 10 && engine.videoSize != null, 'missing retry frame $name');
    await Future<void>.delayed(const Duration(seconds: 34));
    check(engine.position == held && engine.failure == null && !engine.playing, 'lost paused retry $name');
    await engine.play();
    final release = await web.window.fetch('/resume/$name'.toJS).toDart.timeout(const Duration(seconds: 3));
    check(release.ok, 'abandoned paused retry $name');
    await engine.positionStream.firstWhere((p) => p.inSeconds >= 20).timeout(const Duration(seconds: 10));
    check(engine.failure == null && engine.playing, 'failed after resume $name');
  } finally {
    await engine.dispose();
  }
}

// Each short-lived producer returns the same playable prefix before 410.
// Repeated overlap must neither replenish the budget nor end playback early.
Future<void> producer(String name) async {
  final engine = WebEngine();
  try {
    await engine.setSpeed(4);
    await engine.setMuted(true);
    await engine.open(Uri.base.resolve('/api/files/$name/content'), fileName: 'fixture.ts', play: false);
    await engine.play();
    await engine.positionStream.firstWhere((p) => p.inSeconds >= 2).timeout(const Duration(seconds: 5));
    if (name == 'recoverProducer') {
      await engine.positionStream.firstWhere((p) => p.inSeconds >= 25).timeout(const Duration(seconds: 14));
      check(engine.failure == null && engine.playing, 'producer recovery failed');
    } else {
      await engine.stateStream.firstWhere((s) => s == EngineState.idle).timeout(const Duration(seconds: 36));
      check(engine.failure == PlaybackFailure.transfer, 'wrong producer exhaustion');
    }
  } finally {
    await engine.dispose();
  }
}
