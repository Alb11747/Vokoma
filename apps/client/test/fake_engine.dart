import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:vokoma/engine/player_engine.dart';

/// Records calls. Steps and touch seeks complete only when the test releases
/// them.
class FakeEngine implements PlayerEngine {
  FakeEngine({this.audio = false});

  /// Whether an opened file has an audio track.
  final bool audio;

  final calls = <String>[];
  final pendingSteps = <Completer<bool>>[];
  final pendingSeeks = <Completer<void>>[];
  final _playing = StreamController<bool>.broadcast(sync: true);
  final positions = StreamController<Duration>.broadcast(sync: true);

  @override
  double speed = 1.0;
  final speeds = StreamController<double>.broadcast(sync: true);
  @override
  Stream<double> get speedStream => speeds.stream;
  @override
  bool muted = false;
  final mutes = StreamController<bool>.broadcast(sync: true);
  @override
  Stream<bool> get mutedStream => mutes.stream;
  @override
  bool playing = false;
  @override
  Duration position = Duration.zero;
  @override
  Duration duration = Duration.zero;
  @override
  List<MediaTrack> tracks = const [];
  @override
  List<Chapter> chapters = const [];
  @override
  EngineState get state => ended
      ? EngineState.ended
      : playing
      ? EngineState.playing
      : EngineState.paused;
  bool ended = false;
  final states = StreamController<EngineState>.broadcast(sync: true);

  void finishStep() => pendingSteps.removeAt(0).complete(true);
  void finishSeek() => pendingSeeks.removeAt(0).complete();

  @override
  Future<bool> stepBackward() => _step('back');
  @override
  Future<bool> stepForward() => _step('forward');
  Future<bool> _step(String name) {
    calls.add(name);
    final c = Completer<bool>();
    pendingSteps.add(c);
    return c.future;
  }

  /// An earlier command that [setSpeed] waits for.
  Future<void>? speedAfter;

  @override
  Future<void> setSpeed(double value) async {
    calls.add('speed $value');
    if (speedAfter case final earlier?) await earlier;
    speed = value;
    speeds.add(value);
  }

  @override
  Future<void> setMuted(bool value) async {
    calls.add('mute $value');
    muted = value;
    mutes.add(value);
  }

  @override
  Future<void> setLoudness({required double gain, required bool night}) async =>
      calls.add('gain ${gain.toStringAsFixed(1)}${night ? ' night' : ''}');

  @override
  Future<void> seekAndSettle(Duration position, {SeekMode mode = SeekMode.responsive}) {
    calls.add('settle ${position.inSeconds} ${mode.name}');
    final c = Completer<void>();
    pendingSeeks.add(c);
    return c.future;
  }

  final tracksOpened = StreamController<List<MediaTrack>>.broadcast(sync: true);
  final errors = StreamController<String>.broadcast(sync: true);
  final failures = StreamController<Uri>.broadcast(sync: true);
  bool disposed = false;

  /// Holds [dispose] back, as an engine that waits for data.
  Future<void>? busy;

  /// What was opened last.
  Uri? uri;

  /// False for a slow connection: the tracks are known, the position is not.
  bool reportsStart = true;

  /// False without a connection: an opened file never gets its tracks.
  bool opens = true;
  bool throwOnOpen = false;

  /// Opens at once, as an engine that has read the file.
  @override
  Future<void> open(
    Uri uri, {
    Map<String, String> httpHeaders = const {},
    String? fileName,
    bool play = true,
    Duration start = Duration.zero,
  }) async {
    calls.add('open $fileName ${start.inSeconds}');
    ended = false;
    this.uri = uri;
    position = reportsStart ? start : Duration.zero;
    tracks = const [];
    if (throwOnOpen) {
      errors.add('Decoder failed');
      throw StateError('Open failed');
    }
    if (!opens) return;
    tracks = [
      const MediaTrack(id: '1', kind: TrackKind.video),
      if (audio) const MediaTrack(id: '1', kind: TrackKind.audio, language: 'eng'),
    ];
  }

  @override
  Future<void> dispose() async {
    await busy;
    disposed = true;
  }

  @override
  Stream<Uri> get failedStream => failures.stream;
  @override
  Stream<String> get errorStream => errors.stream;
  @override
  Size? get videoSize => null;
  @override
  Stream<Size?> get videoSizeStream => const Stream.empty();

  @override
  Future<void> play() async => _setPlaying(true);
  @override
  Future<void> pause() async {
    if (pauseAfter case final earlier?) await earlier;
    _setPlaying(false);
  }

  /// An earlier command that [pause] and [playOrPause] wait for.
  Future<void>? pauseAfter;

  @override
  Future<void> playOrPause() async {
    calls.add('playOrPause');
    if (pauseAfter case final earlier?) await earlier;
    _setPlaying(!playing);
  }

  void _setPlaying(bool value) {
    playing = value;
    _playing.add(value);
  }

  @override
  Future<void> selectTrack(TrackKind kind, String? id) async {
    if (kind == TrackKind.audio) calls.add('audio $id');
    tracks = [
      for (final t in tracks)
        t.kind != kind
            ? t
            : MediaTrack(id: t.id, kind: t.kind, title: t.title, language: t.language, isSelected: t.id == id),
    ];
  }

  @override
  Stream<bool> get playingStream => _playing.stream;
  final seeks = StreamController<bool>.broadcast(sync: true);
  @override
  Stream<bool> get seekingStream => seeks.stream;
  @override
  Stream<EngineState> get stateStream => states.stream;
  @override
  Stream<Duration> get positionStream => positions.stream;
  @override
  Stream<Duration> get durationStream => const Stream.empty();
  @override
  Stream<List<Chapter>> get chaptersStream => const Stream.empty();
  @override
  Stream<List<MediaTrack>> get tracksStream => tracksOpened.stream;
  @override
  Widget buildView({BoxFit fit = BoxFit.contain}) => Text('video ${fit.name}', textDirection: TextDirection.ltr);

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError('${invocation.memberName}');
}
