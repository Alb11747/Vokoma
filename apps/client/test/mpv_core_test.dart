import 'dart:async';
import 'dart:ffi' hide Size;
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/ffi/ffi.dart';
import 'package:vokoma/engine/mpv_engine.dart';
import 'package:vokoma/engine/player_engine.dart';

/// Silence.
Uint8List _wav({int seconds = 10}) {
  const rate = 8000;
  final size = rate * 2 * seconds;
  final header = ByteData(44);
  void text(int at, String s) => header.buffer.asUint8List().setAll(at, s.codeUnits);
  text(0, 'RIFF');
  header.setUint32(4, 36 + size, Endian.little);
  text(8, 'WAVEfmt ');
  header
    ..setUint32(16, 16, Endian.little)
    ..setUint16(20, 1, Endian.little)
    ..setUint16(22, 1, Endian.little)
    ..setUint32(24, rate, Endian.little)
    ..setUint32(28, rate * 2, Endian.little)
    ..setUint16(32, 2, Endian.little)
    ..setUint16(34, 16, Endian.little);
  text(36, 'data');
  header.setUint32(40, size, Endian.little);
  return Uint8List.fromList([...header.buffer.asUint8List(), ...Uint8List(size)]);
}

/// An engine that is ready, without a picture.
Future<MpvEngine> _engine(WidgetTester tester) async {
  // Stands in for the native side of media_kit, which makes the texture.
  const video = MethodChannel('com.alexmercerind/media_kit_video');
  final messenger = tester.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(video, (call) async {
    if (call.method != 'VideoOutputManager.Create') return null;
    final size = MethodCall('VideoOutput.Resize', {
      'handle': int.parse((call.arguments as Map)['handle'] as String),
      'id': 1,
      'rect': {'left': 0, 'top': 0, 'width': 1, 'height': 1},
    });
    unawaited(messenger.handlePlatformMessage(video.name, video.codec.encodeMethodCall(size), null));
    return null;
  });
  final engine = (await tester.runAsync(() async {
    MpvEngine.initialize();
    return MpvEngine();
  }))!;
  // media_kit finishes its setup after a frame.
  await tester.pumpWidget(const SizedBox());
  return engine;
}

/// Why this cannot run here, or null. CI always has a libmpv for it.
String? _missing() {
  if (!Platform.isLinux) return 'needs a named pipe and a libmpv on the library path';
  if (Platform.environment['CI'] != null) return null;
  try {
    MpvEngine.initialize();
    return null;
  } catch (_) {
    return 'needs libmpv: apt install libmpv2';
  }
}

/// Keeps PipeWire out of this process. mpv tries every sound system of Linux to
/// list the sound devices, also with another output, and where PipeWire is
/// installed but not running it starts and stops a thread of PipeWire.
/// Stopping it can hang for good (`pw_thread_loop_stop` in libpipewire 1.6.2,
/// about once in 1000 times): mpv's core then waits for that thread, and
/// media_kit's setup waits for the core, in this thread, where not even the
/// timeout of a test gets through. Android and Windows have no PipeWire.
///
/// Without its plugins PipeWire fails before it starts the thread.
void _withoutPipeWire() {
  final setenv = DynamicLibrary.process()
      .lookupFunction<
        Int32 Function(Pointer<Utf8>, Pointer<Utf8>, Int32),
        int Function(Pointer<Utf8>, Pointer<Utf8>, int)
      >('setenv');
  using((memory) {
    final name = 'SPA_PLUGIN_DIR'.toNativeUtf8(allocator: memory);
    if (setenv(name, '/nonexistent'.toNativeUtf8(allocator: memory), 1) != 0) throw StateError('setenv failed');
  });
}

void main() {
  if (Platform.isLinux) _withoutPipeWire();

  // Track changes, sound outputs and fonts can keep mpv's core busy for
  // seconds, and every blocking call of its API waits for the core.
  testWidgets(
    'a busy mpv never holds up the user interface',
    (tester) async {
      final folder = Directory.systemTemp.createTempSync('vokoma-mpv');
      addTearDown(() => folder.deleteSync(recursive: true));
      final audio = File('${folder.path}/a.wav')..writeAsBytesSync(_wav());
      // Opening a pipe for writing waits for its reader. As mpv's sound output
      // it stops the core for as long as the test likes.
      final pipe = '${folder.path}/pipe';
      expect(Process.runSync('mkfifo', [pipe]).exitCode, 0);

      final engine = await _engine(tester);
      await tester.runAsync(() async {
        final errors = <String>[];
        engine.errorStream.listen(errors.add);
        await engine.setProperty('ao', 'pcm');
        await engine.setProperty('ao-pcm-file', '${folder.path}/out');
        await engine.open(audio.uri, play: false);
        if (engine.tracks.isEmpty) await engine.tracksStream.firstWhere((t) => t.isNotEmpty);
        while (await engine.getProperty('current-ao') != 'pcm') {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        await engine.setProperty('ao-pcm-file', pipe);

        final reader = await Process.start('sh', ['-c', 'sleep 4; exec cat "\$0" >/dev/null', pipe]);
        final clock = Stopwatch()..start();
        var last = Duration.zero, longest = Duration.zero;
        void tick() {
          final now = clock.elapsed;
          if (now - last > longest) longest = now - last;
          last = now;
        }

        final ticks = Timer.periodic(const Duration(milliseconds: 10), (_) => tick());
        // For another format mpv opens its sound output again.
        await engine.setProperty('audio-samplerate', '11025');
        // It does that a moment later. From then on it answers
        // nothing, until the reader comes.
        var busy = false;
        while (!busy && clock.elapsed < const Duration(seconds: 3)) {
          busy = await Future.any([
            engine.currentPosition().then((_) => false),
            Future<bool>.delayed(const Duration(milliseconds: 400), () => true),
          ]);
        }
        final since = clock.elapsed;
        await Future.wait([
          engine.selectTrack(TrackKind.subtitle, null),
          engine.setMuted(true),
          engine.setLoudness(gain: -3, night: false),
          engine.seekAndSettle(const Duration(seconds: 5)),
          engine.currentPosition(),
        ]);
        final waited = clock.elapsed - since;
        ticks.cancel();
        tick();
        expect(longest, lessThan(const Duration(milliseconds: 1500)));
        expect(busy, isTrue);
        expect(waited, greaterThan(const Duration(milliseconds: 500)), reason: 'mpv was busy');

        // Everything has arrived, in its order.
        if (!engine.muted) await engine.mutedStream.firstWhere((m) => m);
        expect((await engine.currentPosition()).inMilliseconds, closeTo(5000, 100));
        expect(engine.tracks.single.isSelected, isTrue);
        expect(errors, isEmpty);

        await engine.selectTrack(TrackKind.audio, 'nonsense');
        await Future<void>.delayed(Duration.zero);
        expect(errors.single, contains('aid'));

        // The same file has the same tracks, and the player waits for them.
        await engine.setProperty('ao-pcm-file', '${folder.path}/out');
        final again = engine.tracksStream.firstWhere((t) => t.isNotEmpty);
        await engine.open(audio.uri, play: false);
        await again.timeout(const Duration(seconds: 5));
        reader.kill();
        await engine.dispose();
      });
    },
    skip: _missing() != null,
    timeout: const Timeout(Duration(seconds: 30)),
  );

  // Without a connection mpv reports the target as the position at once.
  testWidgets(
    'a seek is over when its data is there, not when mpv names the place',
    (tester) async {
      final engine = await _engine(tester);
      await tester.runAsync(() async {
        final bytes = _wav(seconds: 1200);
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        var data = Completer<void>();
        server.listen((request) async {
          final from = int.parse(RegExp(r'bytes=(\d+)-').firstMatch(request.headers.value('range') ?? 'bytes=0-')![1]!);
          final response = request.response
            ..statusCode = HttpStatus.partialContent
            ..bufferOutput = false
            ..contentLength = bytes.length - from
            ..headers.set('accept-ranges', 'bytes')
            ..headers.set('content-range', 'bytes $from-${bytes.length - 1}/${bytes.length}');
          try {
            if (from == 0) response.add(Uint8List.sublistView(bytes, 0, 1000000));
            await response.flush();
            await data.future;
            response.add(Uint8List.sublistView(bytes, from == 0 ? 1000000 : from));
            await response.close();
          } on Object {
            // mpv has hung up, as it does at every seek.
          }
        });
        await engine.setProperty('ao', 'null');
        await engine.open(Uri.http('127.0.0.1:${server.port}', '/a.wav'), play: false);
        if (engine.tracks.isEmpty) await engine.tracksStream.firstWhere((t) => t.isNotEmpty);
        await Future<void>.delayed(const Duration(milliseconds: 500));

        var over = false;
        final seek = engine.seekAndSettle(const Duration(seconds: 1000)).whenComplete(() => over = true);
        await Future<void>.delayed(const Duration(seconds: 2));
        expect((engine.position.inSeconds, over), (1000, false));
        data.complete();
        await seek.timeout(const Duration(seconds: 10));
        expect(engine.position.inMilliseconds, closeTo(1000000, 200));

        // The same from the end of the file, where media_kit has to seek.
        await engine.seekAndSettle(const Duration(milliseconds: 1199500));
        final ended = engine.stateStream.firstWhere((s) => s == EngineState.ended);
        await engine.play();
        await ended.timeout(const Duration(seconds: 5));
        data = Completer();
        over = false;
        final back = engine.seekAndSettle(const Duration(seconds: 500)).whenComplete(() => over = true);
        await Future<void>.delayed(const Duration(seconds: 1));
        expect((engine.state == EngineState.ended, over), (false, false));
        data.complete();
        await back.timeout(const Duration(seconds: 10));
        expect(engine.position.inMilliseconds, closeTo(500000, 200));

        // Quick ones, some of which mpv may merge, all end.
        await Future.wait([for (var i = 0; i < 5; i++) engine.seekAndSettle(Duration(seconds: 600 + i))])
            .timeout(const Duration(seconds: 10));
        expect(engine.position.inMilliseconds, closeTo(604000, 200));
        // So does one whose file is replaced.
        data = Completer();
        final gone = engine.seekAndSettle(const Duration(seconds: 100));
        await Future<void>.delayed(const Duration(milliseconds: 200));
        data.complete();
        await engine.open(Uri.http('127.0.0.1:${server.port}', '/b.wav'), play: false);
        await gone.timeout(const Duration(seconds: 10));
        await engine.dispose();
        await server.close(force: true);
      });
    },
    skip: _missing() != null,
    timeout: const Timeout(Duration(seconds: 30)),
  );

  testWidgets(
    'a file that is no video is reported, closing one is not',
    (tester) async {
      final engine = await _engine(tester);
      final folder = Directory.systemTemp.createTempSync('vokoma-mpv');
      addTearDown(() => folder.deleteSync(recursive: true));
      await tester.runAsync(() async {
        var failures = 0;
        engine.failedStream.listen((_) => failures++);
        await engine.setProperty('ao', 'null');
        final good = File('${folder.path}/a.wav')..writeAsBytesSync(_wav());
        for (var i = 0; i < 2; i++) {
          await engine.open(good.uri, play: false);
          if (engine.tracks.isEmpty) await engine.tracksStream.firstWhere((t) => t.isNotEmpty);
        }
        expect(failures, 0);
        final failed = engine.failedStream.first;
        await engine.open((File('${folder.path}/b.mkv')..writeAsStringSync('no video ' * 5000)).uri, play: false);
        await failed.timeout(const Duration(seconds: 5));
        expect(failures, 1);

        // The next file is opened before the failure of this one was told. When
        // mpv knows it depends on a callback, so some waits hit the moment.
        var next = false;
        final late = engine.failedStream.where((_) => next).length;
        for (var wait = 0; wait < 24; wait += 2) {
          next = false;
          await engine.open(File('${folder.path}/b.mkv').uri, play: false);
          await Future<void>.delayed(Duration(milliseconds: wait));
          sleep(const Duration(milliseconds: 60));
          next = true;
          await engine.open(good.uri, play: false);
          if (engine.tracks.isEmpty) await engine.tracksStream.firstWhere((t) => t.isNotEmpty);
        }
        await engine.dispose();
        expect(await late, 0);
      });
    },
    skip: _missing() != null,
    timeout: const Timeout(Duration(seconds: 30)),
  );

  testWidgets(
    'seeks and steps run one after the other and never reach another file',
    (tester) async {
      final engine = await _engine(tester);
      await tester.runAsync(() async {
        final bytes = _wav(seconds: 1200);
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        // What lies after 800 s is held back.
        var late = Completer<void>();
        server.listen((request) async {
          final from = int.parse(RegExp(r'bytes=(\d+)-').firstMatch(request.headers.value('range') ?? 'bytes=0-')![1]!);
          final response = request.response
            ..statusCode = HttpStatus.partialContent
            ..bufferOutput = false
            ..contentLength = bytes.length - from
            ..headers.set('accept-ranges', 'bytes')
            ..headers.set('content-range', 'bytes $from-${bytes.length - 1}/${bytes.length}');
          try {
            if (from > 800 * 16000) await late.future;
            for (var at = from; at < bytes.length; at += 200000) {
              response.add(Uint8List.sublistView(bytes, at, at + 200000 > bytes.length ? bytes.length : at + 200000));
              await response.flush();
              await Future<void>.delayed(const Duration(milliseconds: 20));
            }
            await response.close();
          } on Object {
            // mpv has hung up, as it does at every seek.
          }
        });
        final uri = Uri.http('127.0.0.1:${server.port}', '/a.wav');
        Future<void> open(Uri uri) async {
          await engine.open(uri, play: false);
          if (engine.tracks.isEmpty) await engine.tracksStream.firstWhere((t) => t.isNotEmpty);
          await Future<void>.delayed(const Duration(milliseconds: 300));
        }

        await engine.setProperty('ao', 'null');
        await open(uri);

        final ended = <String>[];
        Future<void> note(String name, Future<Object?> command) => command.whenComplete(() => ended.add(name));
        var all = Future.wait([
          note('near', engine.seekAndSettle(const Duration(seconds: 400))),
          note('far', engine.seekAndSettle(const Duration(seconds: 1000))),
          note('step', engine.stepForward()),
        ]);
        await Future<void>.delayed(const Duration(milliseconds: 1500));
        expect(ended.join(' '), 'near');
        late.complete();
        await all.timeout(const Duration(seconds: 10));
        expect(ended.join(' '), 'near far step');

        // One runs and two wait when another file is opened.
        late = Completer();
        await open(uri);
        all = Future.wait([
          engine.seekAndSettle(const Duration(seconds: 1100)),
          engine.seekAndSettle(const Duration(seconds: 200)),
          engine.stepBackward(),
        ]);
        await Future<void>.delayed(const Duration(milliseconds: 300));
        await open(uri.replace(path: '/b.wav'));
        await all.timeout(const Duration(seconds: 2));
        await Future<void>.delayed(const Duration(milliseconds: 500));
        expect((await engine.currentPosition()).inMilliseconds, 0);
        late.complete();
        await engine.dispose();
        await server.close(force: true);
      });
    },
    skip: _missing() != null,
    timeout: const Timeout(Duration(seconds: 30)),
  );

  testWidgets(
    'a seek that mpv skips ends',
    (tester) async {
      final engine = await _engine(tester);
      await tester.runAsync(() async {
        final bytes = _wav(seconds: 1200);
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final end = Completer<void>();
        // Without ranges mpv cannot seek beyond what it has.
        server.listen((request) async {
          request.response
            ..bufferOutput = false
            ..headers.set('accept-ranges', 'none')
            ..add(Uint8List.sublistView(bytes, 0, 400000));
          await request.response.flush();
          await end.future;
          await request.response.close().catchError((Object _) {});
        });
        await engine.setProperty('ao', 'null');
        await engine.open(Uri.http('127.0.0.1:${server.port}', '/a.wav'), play: false);
        if (engine.tracks.isEmpty) await engine.tracksStream.firstWhere((t) => t.isNotEmpty);
        await Future<void>.delayed(const Duration(milliseconds: 500));
        final clock = Stopwatch()..start();
        expect(await engine.seekAndWait(const Duration(seconds: 1000), relative: false), isFalse);
        expect(clock.elapsed, greaterThan(MpvEngine.askAfter), reason: 'it was not refused');
        expect(clock.elapsed, lessThan(const Duration(seconds: 3)));
        end.complete();
        await engine.dispose();
        await server.close(force: true);
      });
    },
    skip: _missing() != null,
    timeout: const Timeout(Duration(seconds: 30)),
  );

  // The sound file only stands in for a recording: what matters here is what
  // the player is told. The jumps themselves are checked on Windows.
  testWidgets(
    'the steps of a direct seek look like one seek',
    (tester) async {
      MpvEngine.debugDirect = true;
      addTearDown(() => MpvEngine.debugDirect = null);
      final engine = await _engine(tester);
      await tester.runAsync(() async {
        final bytes = _wav(seconds: 1200);
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final requests = <String>[];
        server.listen((request) async {
          requests.add(request.uri.path);
          final from = int.parse(RegExp(r'bytes=(\d+)-').firstMatch(request.headers.value('range') ?? 'bytes=0-')![1]!);
          final response = request.response
            ..statusCode = HttpStatus.partialContent
            ..bufferOutput = false
            ..contentLength = bytes.length - from
            ..headers.set('accept-ranges', 'bytes')
            ..headers.set('content-range', 'bytes $from-${bytes.length - 1}/${bytes.length}');
          try {
            for (var at = from; at < bytes.length; at += 100000) {
              response.add(Uint8List.sublistView(bytes, at, at + 100000 > bytes.length ? bytes.length : at + 100000));
              await response.flush();
              await Future<void>.delayed(const Duration(milliseconds: 50));
            }
            await response.close();
          } on Object {
            // mpv has hung up, as it does at every seek.
          }
        });
        await engine.setProperty('ao', 'null');
        // Without a picture mpv takes the time from the sound, less what waits in
        // the sound device. Paused, it goes on using the amount from before the
        // pause, also after a seek has emptied the device: up to 200 ms, the
        // size of this one by default. The seek itself is exact.
        await engine.setProperty('ao-null-buffer', '0.08');
        final positions = <Duration>[];
        final playing = <bool>[];
        engine.positionStream.listen(positions.add);
        engine.playingStream.listen(playing.add);

        // As the player does it: open, choose the tracks, play.
        await engine.open(
          Uri.http('127.0.0.1:${server.port}', '/a'),
          fileName: 'a.ts',
          play: false,
          start: const Duration(milliseconds: 600500),
        );
        positions.clear();
        if (engine.tracks.isEmpty) await engine.tracksStream.firstWhere((t) => t.isNotEmpty);
        await engine.play();
        expect(engine.playing, isTrue);
        await engine.positionStream.first.timeout(const Duration(seconds: 10));
        await Future<void>.delayed(const Duration(milliseconds: 300));
        expect(positions.first.inMilliseconds, closeTo(600500, 100));
        expect(playing.toSet(), {true});

        // A far one while playing, which the user pauses on the way.
        await engine.seekAndSettle(const Duration(seconds: 100));
        positions.clear();
        final seek = engine.seekAndSettle(const Duration(seconds: 1000), mode: SeekMode.exact);
        await Future<void>.delayed(Duration.zero);
        await engine.pause();
        await seek.timeout(const Duration(seconds: 10));
        await Future<void>.delayed(const Duration(milliseconds: 300));
        expect(engine.playing, isFalse);
        expect((await engine.currentPosition()).inMilliseconds, closeTo(1000000, 100));
        // Nothing but the way it still played, and the target.
        expect(positions.where((p) => p.inSeconds > 105 && p.inSeconds < 999), isEmpty);
        expect(await engine.getProperty('hr-seek-demuxer-offset'), startsWith('3'));

        // Another file ends the steps, and nothing of them is left.
        final gone = engine.seekAndSettle(const Duration(seconds: 300), mode: SeekMode.exact);
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await engine.open(Uri.http('127.0.0.1:${server.port}', '/b'), fileName: 'b.wav', play: false);
        await gone.timeout(const Duration(seconds: 10));
        await Future<void>.delayed(const Duration(milliseconds: 500));
        expect((engine.playing, (await engine.currentPosition()).inMilliseconds), (false, 0));
        await engine.play();
        await engine.positionStream.firstWhere((p) => p > Duration.zero).timeout(const Duration(seconds: 5));

        // Replace the file before its open has finished configuring mpv.
        final stale = engine.open(
          Uri.http('127.0.0.1:${server.port}', '/stale'),
          fileName: 'stale.ts',
          play: false,
          start: const Duration(seconds: 200),
        );
        final latest = Uri.http('127.0.0.1:${server.port}', '/latest');
        await Future.wait([stale, engine.open(latest, fileName: 'latest.wav', play: false)]);
        expect(await engine.getProperty('path'), latest.toString());
        expect(requests, isNot(contains('/stale')));

        // Files that replace each other at any moment of the steps.
        for (var i = 0; i < 12; i++) {
          await engine.open(
            Uri.http('127.0.0.1:${server.port}', '/$i'),
            fileName: 'a.ts',
            play: false,
            start: Duration(seconds: 200 + 10 * i),
          );
          await engine.play();
          await Future<void>.delayed(Duration(milliseconds: 25 * i));
        }
        // The last one can have arrived already.
        if (engine.position == Duration.zero) await engine.positionStream.first.timeout(const Duration(seconds: 10));
        expect(engine.position.inMilliseconds, inInclusiveRange(309900, 312000));
        expect(engine.playing, isTrue);
        expect(await engine.getProperty('hr-seek-demuxer-offset'), startsWith('3'));
        expect(double.parse(await engine.getProperty('demuxer-readahead-secs')), greaterThan(0));
        await engine.dispose();
        await server.close(force: true);
      });
    },
    skip: _missing() != null,
    timeout: const Timeout(Duration(seconds: 60)),
  );
}
