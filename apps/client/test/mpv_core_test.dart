import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vokoma/engine/mpv_engine.dart';
import 'package:vokoma/engine/player_engine.dart';

/// Ten seconds of silence.
Uint8List _wav() {
  const rate = 8000, size = rate * 2 * 10;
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

void main() {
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
}
