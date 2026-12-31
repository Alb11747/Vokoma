// The page of the offline browser gate for converted playback. Built as a
// release target and served by server/test/conversion-browser.ts, which runs
// the real server on generated media. Plays through WebEngine and reports back,
// so any browser can run it without a driver.
import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:math' as math;

import 'package:http/http.dart' as http;
import 'package:vokoma/api/web_api.dart';
import 'package:vokoma/engine/browser_engine.dart';
import 'package:vokoma/engine/media_details.dart';
import 'package:vokoma/engine/player_engine.dart';
import 'package:vokoma/engine/web_engine.dart';
import 'package:vokoma/features/player/tracks.dart';
import 'package:web/web.dart' as web;

@JS('probe')
external JSObject get _probe;

num _number(String property) => (_probe[property]! as JSNumber).toDartDouble;
int get counter => (_probe.callMethod<JSNumber>('counter'.toJS)).toDartInt;
String get tone => (_probe.callMethod<JSString>('tone'.toJS)).toDart;
void listen() => _probe.callMethod<JSAny?>('reset'.toJS);
web.HTMLVideoElement get video => _probe['video']! as web.HTMLVideoElement;
Object? _json(String property) =>
    jsonDecode((globalContext['JSON']! as JSObject).callMethod<JSString>('stringify'.toJS, _probe[property]).toDart);
List<double> get beeps => [for (final b in _json('beeps')! as List) (b as num).toDouble()];
List<({double time, int count})> get frames => [
  for (final f in _json('frames')! as List) (time: (f['time'] as num).toDouble(), count: f['count'] as int),
];

final _client = http.Client();
Future<String> gate(String command, [Object? body]) async =>
    (await _client.post(Uri.base.resolve('/gate/$command'), body: body is String ? body : jsonEncode(body))).body;
Future<void> note(Object text) => gate('note', '$text');

final failures = <String>[];
void check(bool ok, String text) {
  if (ok) return;
  failures.add(text);
  unawaited(note('  FAILED $text'));
}

/// The transfers since the last call: `copy.1.aac@33000`, or `direct`.
Future<List<String>> sent() async {
  final result = <String>[];
  for (final r in jsonDecode(await gate('log')) as List) {
    final uri = Uri.parse(r['url'] as String);
    if (uri.path.endsWith('/content') && !result.contains('direct')) result.add('direct');
    if (uri.queryParameters['part']?.endsWith('.0') ?? false) {
      final start = uri.queryParameters['startMs']!.substring(1);
      result.add('${uri.queryParameters['convert']}@$start${r['status'] == 200 ? '' : '=${r['status']}'}');
    }
  }
  return result;
}

const frame = 1001 / 24000;

/// Which files start where: container and first picture in file time.
final starts = <String, double>{
  for (final name in ['tracks.mkv', 'anime.mkv']) name: 5.5085,
};

class Player {
  Player(this.api, this.files);
  final WebApi api;
  final Map<String, String> files;
  final engine = WebEngine();
  MediaDetails? details;
  String name = '';

  Future<void> open(
    String name, {
    double at = 0,
    bool play = false,
    String? language,
    MediaDetails Function(MediaDetails)? change,
  }) async {
    this.name = name;
    final json = await api.details(files[name]!, conversion: true, abort: Completer<void>().future);
    var d = MediaDetails.fromJson(json!);
    final preference = TrackPreference()..audioLanguage = language;
    d = d.withAudio(chooseTracks(d.tracks, preference: preference).audio?.id);
    details = d = change?.call(d) ?? d;
    listen();
    await engine.open(
      api.contentUri(files[name]!),
      fileName: name,
      play: play,
      start: Duration(milliseconds: (at * 1000).round()),
      details: d,
    );
  }

  Future<void> seek(double to) => engine.seekAndSettle(Duration(milliseconds: (to * 1000).round()));
  double get position => engine.position.inMicroseconds / 1e6;

  /// Plays for a while, listening.
  Future<void> play(double seconds) async {
    listen();
    await engine.play();
    await reach(position + seconds);
    await engine.pause();
  }

  Future<void> reach(double to, {Duration limit = const Duration(seconds: 25)}) async {
    if (position < to) {
      await engine.positionStream
          .firstWhere((p) => p.inMicroseconds / 1e6 >= to)
          .timeout(limit, onTimeout: () => engine.position);
    }
    check(position >= to - 0.01, '$name stopped at $position before $to, ${engine.state}, ${engine.failure}');
  }

  /// The picture on screen is the one that belongs to this position.
  Future<void> landed(double at, String text) async {
    check(engine.failure == null && engine.videoSize != null, '$text did not open: ${engine.failure}');
    if (engine.failure != null) return;
    // The canvas can lag behind the event.
    await Future<void>.delayed(const Duration(milliseconds: 150));
    final conversion = details!.conversion;
    final origin = (conversion?.containerStart.inMicroseconds ?? 0) / 1e6;
    final shown = (starts[name] ?? 0) + counter * frame - origin;
    if (name == 'anime.mkv' && !engine.remuxing) {
      // After a seek in an HEVC file that it opened itself, Firefox 152 can keep
      // showing an earlier picture until it plays.
      return note('$text: position $position shows $shown');
    }
    check((position - at).abs() <= 0.045, '$text: position $position');
    // Firefox shows pictures of an MKV file that it opened itself up to three
    // frames early.
    final loose = !engine.remuxing && name.endsWith('.mkv') && web.window.navigator.userAgent.contains('Firefox');
    check((shown - position).abs() <= (loose ? 3.5 : 1) * frame + 0.003, '$text: position $position shows $shown');
    if (engine.fileTimeOffset case final offset?) {
      final fileTime = video.currentTime + offset.inMicroseconds / 1e6;
      check((fileTime - origin - position).abs() < 0.002, '$text: file time $fileTime at $position');
    }
  }

  String get selected => engine.tracks.where((t) => t.isSelected).map((t) => t.id).join(',');
}

/// Makes the engine ask for a copy although the file would play as it is.
MediaDetails copied(MediaDetails d, {bool aac = false}) {
  final c = d.conversion!;
  return MediaDetails(
    tracks: d.tracks,
    matroska: d.matroska,
    duration: d.duration,
    audio: d.audio,
    conversion: ConversionDetails(
      revision: c.revision,
      videoCodec: c.videoCodec,
      containerStart: c.containerStart,
      firstPicture: c.firstPicture,
      mediaOffset: c.mediaOffset,
      // A second track that is not there: the browser may not choose.
      audio: {...c.audio, d.audio!: (codec: c.audio[d.audio]!.codec, copy: !aac && c.audio[d.audio]!.copy)},
    ),
  ).withExtraTrack();
}

extension on MediaDetails {
  MediaDetails withExtraTrack() => MediaDetails(
    tracks: [
      ...tracks,
      const MediaTrack(id: '99', kind: TrackKind.audio, codec: 'mp3'),
    ],
    matroska: matroska,
    duration: duration,
    conversion: conversion,
    audio: audio,
  );
}

/// Median difference between where beeps were heard and the second they are at.
({double offset, double spread, int count}) sync(double zero) {
  final offsets = [
    for (final b in beeps)
      if ((b - zero) - (b - zero).roundToDouble() case final d when d.abs() < 0.3) d,
  ]..sort();
  if (offsets.isEmpty) return (offset: double.nan, spread: double.nan, count: 0);
  return (offset: offsets[offsets.length ~/ 2], spread: offsets.last - offsets.first, count: offsets.length);
}

String ms(double seconds) => '${(seconds * 1000).toStringAsFixed(1)} ms';

final cases = <String, Future<void> Function(Player)>{
  // 1 and 2: which route, which track, never silent.
  'audible': (p) async {
    for (final name in [
      ...['aac.mkv', 'flac.mkv', 'opus.mkv', 'mp3.mkv', 'vorbis.mkv', 'ac3.mkv', 'eac3.mkv', 'dts.mkv'],
      ...['single.mp4', 'opus.mp4', 'flac.mp4', 'mp3.mp4', 'tracks.mkv', 'commentary.mkv', 'mixed.mkv'],
    ]) {
      final expected = name == 'tracks.mkv' ? 'second' : 'main';
      await p.open(name, at: 5);
      if (p.engine.failure != null) {
        check(false, '$name failed ${p.engine.failure}');
        continue;
      }
      await p.landed(5, name);
      await p.play(0.8);
      final heard = tone;
      await p.seek(40);
      await p.landed(40, '$name after a seek');
      await p.play(0.5);
      await note('$name ${await sent()} $heard $tone, tracks ${p.engine.tracks.length} selected ${p.selected}');
      check(heard == expected && tone == expected, '$name sounds $heard then $tone');
      check(p.selected == p.details!.audio, '$name selected');
    }
    await p.open('tracks.mkv', at: 5, language: 'ja');
    await p.play(0.5);
    check(tone == 'main' && p.selected == '1', 'Japanese on request: $tone');
    check(p.engine.tracks.map((t) => t.language).join(',') == 'jpn,eng,eng', 'inventory');
  },
  'copied': (p) async {
    for (final name in ['aac.mkv', 'flac.mkv', 'opus.mkv', 'mp3.mkv', 'vorbis.mkv', 'single.mp4', 'opus.mp4']) {
      for (final aac in [false, true]) {
        await p.open(name, at: 5, change: (d) => copied(d, aac: aac));
        if (p.engine.failure != null) {
          check(false, '$name copy failed ${p.engine.failure}');
          continue;
        }
        await p.landed(5, name);
        await p.play(0.5);
        final heard = tone;
        await p.seek(41);
        await p.landed(41, '$name after a seek');
        await p.play(0.5);
        await note('$name ${await sent()} $heard $tone');
        check(heard == 'main' && tone == 'main', '$name copy sounds $heard then $tone');
      }
    }
  },
  // 4 and 11: files the server does not help with.
  'unchanged': (p) async {
    for (final name in ['high10.mkv', 'vp9.mkv']) {
      await p.open(name);
      final failure = p.engine.failure;
      await note('$name ${await sent()} failure $failure tracks ${p.engine.tracks.length} selected "${p.selected}"');
      if (name == 'vp9.mkv' && failure == null) {
        check(p.engine.tracks.length == 2 && p.selected.isEmpty, 'vp9 inventory');
      }
    }
  },
  // A known limit of Chrome (server/README.md). Firefox can do it.
  'pyramid': (p) async {
    await p.open('pyramid.mkv', at: 33, change: copied);
    await p.landed(33, 'pyramid');
    await p.seek(61);
    await note('pyramid ${await sent()} ${p.engine.failure}');
    check(p.engine.failure == null || p.engine.failure == PlaybackFailure.format, 'pyramid ${p.engine.failure}');
    await p.open('pyramid.mkv', at: 55, change: copied);
    await p.landed(55, 'pyramid again');
  },
  // 8: the same picture has the same position on every route.
  'clock': (p) async {
    for (final name in ['tracks.mkv', 'single.mp4', 'early-aac.mkv', 'early-opus.mkv', 'anime.mkv']) {
      for (final copy in [false, true]) {
        MediaDetails change(MediaDetails d) => copy
            ? copied(d)
            // One track, so that the browser may open it.
            : MediaDetails(
                tracks: d.tracks.take(1).toList(),
                matroska: d.matroska,
                duration: d.duration,
                conversion: d.conversion,
                audio: d.tracks.first.id,
              );
        await p.open(name, change: change);
        final first = p.details!.conversion!.firstPicture.inMicroseconds / 1e6;
        await note(
          '$name ${await sent()} ${p.engine.failure} position ${p.position} raw ${video.currentTime} '
          'offset ${p.engine.fileTimeOffset}',
        );
        if (p.engine.failure != null) {
          check(name == 'anime.mkv', '$name copy $copy: ${p.engine.failure}');
          continue;
        }
        await p.landed(first, '$name copy $copy start');
        for (final to in [33.3, 10.02, 61.0, 0.3, 88.5]) {
          await p.seek(to);
          await p.landed(math.max(first, to), '$name copy $copy seek $to');
        }
        await sent();
      }
    }
  },
  // 9: silence under the picture where the file has no sound.
  'late': (p) async {
    for (final name in ['late-aac.mkv', 'late-ac3.mkv']) {
      final route = name.contains('aac') ? copied : null;
      await p.open(name, change: route);
      await p.landed(0, name);
      final clock = Stopwatch()..start();
      await p.play(4);
      final starts = beeps;
      check(clock.elapsedMilliseconds < 6000, '$name was late: ${clock.elapsed}');
      check(starts.isNotEmpty && (starts.first - 2).abs() < 0.12, '$name first beep $starts');
      await p.seek(60);
      await p.seek(1);
      await p.landed(1, '$name before its sound');
      await p.play(1.5);
      await note('$name ${await sent()} beeps $starts, after a seek $beeps');
      check(beeps.isNotEmpty && (beeps.first - 2).abs() < 0.12, '$name beep after a seek $beeps');
    }
  },
  'holes': (p) async {
    for (final name in ['holes-aac.mkv', 'holes-ac3.mkv']) {
      final route = name.contains('aac') ? copied : null;
      await p.open(name, at: 17, change: route);
      await p.engine.setSpeed(2);
      listen();
      final clock = Stopwatch()..start();
      await p.engine.play();
      await p.reach(79, limit: const Duration(seconds: 40));
      await p.engine.pause();
      await p.engine.setSpeed(1);
      final requests = await sent();
      await note('$name ${clock.elapsed} $requests beeps ${beeps.map((b) => b.toStringAsFixed(2))}');
      check(clock.elapsedMilliseconds < 35000, '$name stalled: ${clock.elapsed}');
      if (route != null) check(requests.where((r) => r.contains('.aac@')).length == 1, '$name switches $requests');
      for (final to in [20.0, 25.0, 33.5, 45.0, 60.0, 76.5, 30.0, 50.0]) {
        await p.seek(to);
        await p.landed(to, '$name at $to');
      }
      await p.seek(74.5);
      await p.play(3);
      check(beeps.isNotEmpty && (beeps.first - 76).abs() < 0.12, '$name beep after a hole $beeps');
      await sent();
      // Lose the producer inside a hole.
      await p.seek(47);
      await gate('kill', 'SIGKILL');
      await p.engine.play();
      await p.reach(49);
      await p.engine.pause();
    }
  },
  // Silence for minutes, and more picture in it than the browser may keep.
  'quiet': (p) async {
    for (final (name, from, seeks, sound) in [
      ('quiet-hole.mkv', 16.0, [35.0, 60.0, 100.0, 165.0], 171.0),
      ('quiet-end.mkv', 16.0, [45.0, 100.0, 190.0], null),
      ('quiet-rate.mkv', 8.0, [20.0, 30.0], 76.0),
    ]) {
      final aac = name.contains('hole');
      await p.open(name, at: from, change: aac ? null : copied);
      await p.engine.setSpeed(2);
      await p.engine.play();
      // Past what fits after the last sound.
      final to = name.contains('rate') ? 50.0 : 80.0;
      final clock = Stopwatch()..start();
      await p.reach(to, limit: const Duration(seconds: 45));
      await p.engine.pause();
      await p.engine.setSpeed(1);
      final requests = await sent();
      await note('$name $requests ${clock.elapsed}');
      check(clock.elapsedMilliseconds < (to - from) * 500 + 4000, '$name stalled ${clock.elapsed}');
      for (final to in seeks) {
        await p.seek(to);
        await p.landed(to, '$name at $to');
        await p.play(1);
      }
      if (sound == null) continue;
      await p.seek(sound - 1.5);
      await p.play(3);
      check(beeps.isNotEmpty && (beeps.first - sound).abs() < 0.12, '$name beep after the silence $beeps');
      await sent();
    }
  },
  'switch': (p) async {
    await p.open('holes-rate.mkv', at: 2, change: copied);
    listen();
    final clock = Stopwatch()..start();
    var last = p.position;
    final jumps = <String>[];
    final watch = p.engine.positionStream.listen((_) {
      if (p.position < last - 0.05 || p.position > last + 1) jumps.add('$last to ${p.position}');
      last = p.position;
    });
    await p.engine.play();
    await p.reach(36, limit: const Duration(seconds: 50));
    await p.engine.pause();
    await watch.cancel();
    final requests = await sent();
    await note('switch $requests ${clock.elapsed} beeps ${beeps.map((b) => b.toStringAsFixed(2))} jumps $jumps');
    check(requests.length == 2 && requests.last.contains('.aac@'), 'switches $requests');
    check(jumps.isEmpty && clock.elapsedMilliseconds < 37500, 'the switch lost its place or time');
    await p.landed(p.position, 'after the switch');
  },
  'short': (p) async {
    for (final name in ['end-0.5.mkv', 'end-5.mkv', 'short-aac.mkv', 'short-ac3.mkv']) {
      await p.open(name, at: 66, change: name.contains('ac3') ? null : copied);
      final ended = p.engine.stateStream.firstWhere((s) => s == EngineState.ended);
      final clock = Stopwatch()..start();
      await p.engine.setSpeed(2);
      await p.engine.play();
      await ended.timeout(const Duration(seconds: 25), onTimeout: () => p.engine.state);
      final last = frames.map((f) => f.count).reduce(math.max);
      final requests = await sent();
      await note('$name $requests ${clock.elapsed} ended ${p.engine.state} at ${p.position}, picture $last');
      check(p.engine.state == EngineState.ended && p.position > 89.5, '$name ended ${p.engine.state} ${p.position}');
      // 2158 pictures. The callback can miss the last ones at this speed.
      check(last >= 2150, '$name last picture $last');
      check(clock.elapsedMilliseconds < 14000, '$name stalled ${clock.elapsed}');
      // Firefox needs sound up to the end at this speed (remux.dart).
      final firefox = web.window.navigator.userAgent.contains('Firefox');
      if (!name.contains('ac3')) {
        check(requests.where((r) => r.contains('.aac')).length == (firefox ? 1 : 0), '$name $requests');
      }
      await p.engine.setSpeed(1);
      for (final to in [82.0, 89.7]) {
        await p.seek(to);
        await p.landed(to, '$name at $to');
      }
      final again = p.engine.stateStream.firstWhere((s) => s == EngineState.ended);
      await p.engine.play();
      await again.timeout(const Duration(seconds: 5), onTimeout: () => p.engine.state);
      check(p.engine.state == EngineState.ended, '$name does not end again');
    }
  },
  'archive': (p) async {
    await p.open('archive.mkv', at: 28, change: copied);
    listen();
    final clock = Stopwatch()..start();
    await p.engine.play();
    await p.reach(44);
    await p.engine.pause();
    await note('archive ${await sent()} ${clock.elapsed} gaps ${p.engine.gaps}');
    check(clock.elapsedMilliseconds < 9000, 'the gap was not skipped');
    await p.open('archive.mkv', at: 36, change: copied);
    check((p.position - 42).abs() < 0.1, 'inside the gap: ${p.position}');
    await p.open('still.mkv', at: 34, change: copied);
    clock.reset();
    await p.engine.play();
    await p.reach(40);
    check(clock.elapsedMilliseconds > 5500 && p.engine.gaps.isEmpty, 'the still picture was skipped');
  },
  // 10: picture and sound together, compared with the browser's own playback.
  'sync': (p) async {
    double? reference;
    for (final (name, route) in <(String, MediaDetails Function(MediaDetails)?)>[
      ('single.mp4', null),
      ('aac.mkv', copied),
      ('opus.mkv', copied),
      ('flac.mkv', copied),
      ('ac3.mkv', null),
    ]) {
      await p.open(name, at: 2.5, change: route);
      final results = <({double offset, double spread, int count})>[];
      Future<void> measure() async {
        await p.play(4);
        results.add(sync(0));
      }

      await measure();
      for (final to in [70.5, 12.5, 50.5]) {
        await p.seek(to);
        await measure();
      }
      final offsets = results.map((r) => r.offset).toList();
      reference ??= offsets.first;
      await note('$name ${offsets.map(ms).join(' ')}, spread ${results.map((r) => ms(r.spread)).join(' ')}');
      check(offsets.every((o) => (o - reference!).abs() < 0.045), '$name sound is off by $offsets');
      check(p.engine.failure == null, '$name ${p.engine.failure}');
      final wrong = frames.where((f) => (f.time - f.count * frame).abs() > frame * 1.5);
      check(wrong.isEmpty, '$name pictures at the wrong time $wrong');
    }
  },
  // A new producer overlaps the sound that is there.
  'join': (p) async {
    for (final aac in [false, true]) {
      await p.open('rate-6.mkv', at: 2.5, change: (d) => copied(d, aac: aac));
      await p.play(4);
      final before = sync(0);
      await sent();
      await gate('kill', 'SIGKILL');
      listen();
      await p.engine.play();
      await p.reach(44, limit: const Duration(seconds: 60));
      await p.engine.pause();
      final after = sync(0);
      final requests = await sent();
      final heard = beeps;
      final steps = [for (var i = 1; i < heard.length; i++) heard[i] - heard[i - 1]];
      await note('aac $aac $requests ${ms(before.offset)} then ${ms(after.offset)} spread ${ms(after.spread)}');
      check(requests.length == 1, 'no new producer $requests');
      check((after.offset - before.offset).abs() < 0.045 && after.spread < 0.06, 'aac $aac join $after');
      check(steps.every((s) => (s - 1).abs() < 0.06), 'aac $aac beeps repeat or are lost $heard');
    }
  },
  // 14
  'first': (p) async {
    for (final name in ['rate-10.mkv', 'rate-50.mkv']) {
      for (final (at, aac) in [(2.0, false), (39.0, false), (71.0, true)]) {
        final clock = Stopwatch()..start();
        await p.open(
          name,
          at: at,
          change: (d) => copied(d, aac: aac),
        );
        await note(
          '$name at $at aac $aac first picture ${clock.elapsedMilliseconds} ms ${p.engine.failure} ${await sent()}',
        );
        check(p.engine.failure == null, '$name at $at');
      }
    }
  },
  'drift': (p) async {
    await p.open('long.mkv', at: 1, change: copied);
    await p.play(4);
    final before = sync(0);
    // Faster than the player offers. The same bytes get appended.
    video.muted = true;
    await p.engine.play();
    video.playbackRate = 16;
    await p.reach(1200, limit: const Duration(seconds: 200));
    video.playbackRate = 1;
    video.muted = false;
    await Future<void>.delayed(const Duration(seconds: 1));
    listen();
    await p.reach(p.position + 5);
    final after = sync(0);
    await note(
      'drift ${ms(before.offset)} to ${ms(after.offset)} at ${p.position}, ${(await sent()).length} transfers',
    );
    check((after.offset - before.offset).abs() < 0.045, 'drift');
  },
  // 5: one more way, and only for the right reasons.
  'fallback': (p) async {
    Future<void> fault(String match, int status, String code, {int times = 1}) => gate('fault', [
      {'match': match, 'status': status, 'code': code, 'times': times},
    ]);
    for (final (code, status, failure, direct) in [
      ('unsafe_start', 422, null, true),
      ('unsupported_remux', 422, null, true),
      ('remux_failed', 422, null, true),
      ('source_changed', 409, PlaybackFailure.transfer, false),
      ('unauthorized', 401, PlaybackFailure.transfer, false),
      ('not_found', 404, PlaybackFailure.transfer, false),
    ]) {
      for (final name in ['commentary.mkv', 'mixed.mkv']) {
        await sent();
        await fault('convert=', status, code);
        final reports = <String>[];
        final errors = p.engine.errorStream.listen(reports.add);
        await p.open(name, at: 5);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        await errors.cancel();
        final requests = await sent();
        await note('$name $code $requests ${p.engine.failure}, selected "${p.selected}"');
        final helped = direct && name == 'commentary.mkv';
        // The browser may have the file in its cache.
        check((p.engine.failure == null && !p.engine.remuxing) == helped, '$name $code: $requests');
        if (helped) {
          check(p.engine.failure == null && p.selected.isEmpty && p.engine.tracks.length == 2, '$name $code result');
        } else {
          check(p.engine.failure == (failure ?? PlaybackFailure.format), '$name $code: ${p.engine.failure}');
          check(reports.length == 1, '$name $code reports $reports');
        }
      }
    }
    // One track that the browser cannot open itself.
    await fault('/content', 415, 'x', times: 3);
    await p.open('aac.mkv', at: 5);
    await note('direct refused ${await sent()} ${p.engine.failure}');
    check(p.engine.failure == null && p.engine.remuxing && p.selected == '1', 'copy after direct');
    await fault('/content', 415, 'x', times: 9);
    await p.open('aac.mkv', at: 5, play: true);
    await p.reach(6);
    check(p.engine.playing, 'play survives the second attempt');
    // Nothing changes after the first picture.
    await fault('convert=', 422, 'unsafe_start', times: 9);
    await sent();
    await p.seek(60);
    final requests = await sent();
    check(p.engine.failure == PlaybackFailure.format && !requests.contains('direct'), 'late failure $requests');
    await fault('none', 200, '', times: 0);
  },
  // 12
  'buffer': (p) async {
    for (final (name, from, to) in [('sparse.mkv', 1.0, 66.0), ('burst.mkv', 24.0, 50.0), ('rate.mkv', 30.0, 62.0)]) {
      final clock = Stopwatch()..start();
      await p.open(name, at: from, change: copied);
      final opened = clock.elapsedMilliseconds;
      if (p.engine.failure == null) await p.landed(from, name);
      await p.engine.setSpeed(2);
      await p.engine.play();
      var most = 0.0;
      final watch = Timer.periodic(const Duration(milliseconds: 250), (_) {
        final ranges = (_probe.callMethod<JSObject>('buffered'.toJS) as JSArray).toDart;
        var total = 0.0;
        for (final r in ranges) {
          final range = (r! as JSArray).toDart;
          total += (range[1]! as JSNumber).toDartDouble - (range[0]! as JSNumber).toDartDouble;
        }
        most = math.max(most, total);
      });
      if (p.engine.failure == null) {
        await Future.any([
          p.reach(to, limit: const Duration(seconds: 60)),
          p.engine.stateStream.firstWhere((s) => s == EngineState.idle),
        ]);
      }
      watch.cancel();
      await p.engine.setSpeed(1);
      await note(
        '$name first picture $opened ms, ${clock.elapsed}, at most $most s buffered, ${p.engine.failure}, ${await sent()}',
      );
      check(p.engine.failure == null || p.engine.failure == PlaybackFailure.tooLarge, '$name ${p.engine.failure}');
      if (name == 'sparse.mkv') check(p.engine.failure == null, name);
      final lost = frames.where((f) => (f.time - f.count * frame).abs() > frame * 1.5);
      check(lost.isEmpty, '$name pictures $lost');
    }
    _probe.callMethod<JSAny?>('refuse'.toJS, 3.toJS);
    await p.open('aac.mkv', at: 30, change: copied);
    // Nothing is buffered yet, so there is nothing to wait for.
    check(p.engine.failure == null || p.engine.failure == PlaybackFailure.tooLarge, 'quota ${p.engine.failure}');
    _probe.callMethod<JSAny?>('refuse'.toJS, 0.toJS);
    await p.open('rate-6.mkv', at: 5, change: copied);
    await p.engine.play();
    _probe.callMethod<JSAny?>('refuse'.toJS, 2.toJS);
    await p.reach(35, limit: const Duration(seconds: 40));
    final quota = _json('quota')! as Map;
    await note('quota $quota');
    check(quota['refuse'] == 0 && quota['accepted'] == (quota['refused'] as List).first, 'other bytes after a refusal');
  },
  // 13
  'paused': (p) async {
    await p.open('rate-6.mkv', at: 5, change: copied);
    await p.play(2);
    await Future<void>.delayed(const Duration(seconds: 5));
    await sent();
    await Future<void>.delayed(const Duration(seconds: 122));
    final during = jsonDecode(await gate('log')) as List;
    check(during.isEmpty, 'requests while paused $during');
    await p.engine.setSpeed(2);
    listen();
    await p.engine.play();
    await p.reach(50, limit: const Duration(seconds: 30));
    await p.engine.pause();
    await note('after a lost lease ${await sent()} at ${p.position}');
    check(p.engine.failure == null && tone == 'main', 'resume after a lost lease');
  },
};

Future<void> main() async {
  try {
    final api = WebApi(Uri.base, _client);
    final files = <String, String>{};
    for (final root in await api.roots()) {
      for (final file in (await api.entries(root.id)).entries.whereType<FileEntry>()) {
        files[file.name] = file.fileId;
      }
    }
    check(api.offersConversion, 'the switch is off');
    final sound = await _probe.callMethod<JSPromise<JSString>>('start'.toJS).toDart;
    await note('${web.window.navigator.userAgent} sound ${sound.toDart}');
    for (final name in Uri.base.query.split(',')) {
      await note('== $name');
      final player = Player(api, files);
      final clock = Stopwatch()..start();
      try {
        await cases[name]!(player);
      } catch (error, stack) {
        check(false, '$name: $error ${'$stack'.split('\n').take(4).join(' ')}');
      }
      await player.engine.dispose();
      await sent();
      await note('== $name ${clock.elapsed} elements ${_number('elements')}');
    }
    await gate('done', failures.isEmpty ? 'passed' : 'FAILED\n${failures.join('\n')}');
  } catch (error, stack) {
    await gate('done', 'FAILED $error $stack');
  }
}
