import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:vokoma/engine/player_engine.dart';

/// Records calls. Steps and touch seeks complete only when the test releases
/// them.
class FakeEngine implements PlayerEngine {
  final calls = <String>[];
  final pendingSteps = <Completer<bool>>[];
  final pendingSeeks = <Completer<void>>[];
  final _playing = StreamController<bool>.broadcast(sync: true);
  final positions = StreamController<Duration>.broadcast(sync: true);

  @override
  double speed = 1.0;
  @override
  bool muted = false;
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

  @override
  Future<void> setSpeed(double value) async {
    calls.add('speed $value');
    speed = value;
  }

  @override
  Future<void> setMuted(bool value) async {
    calls.add('mute $value');
    muted = value;
  }

  @override
  Future<void> seekBy(Duration offset, {SeekMode mode = SeekMode.exact}) async =>
      calls.add('seekBy ${offset.inSeconds} ${mode.name}');

  @override
  Future<void> seekAndSettle(Duration position, {SeekMode mode = SeekMode.responsive}) {
    calls.add('settle ${position.inSeconds} ${mode.name}');
    final c = Completer<void>();
    pendingSeeks.add(c);
    return c.future;
  }

  @override
  Future<void> play() async => _setPlaying(true);
  @override
  Future<void> pause() async => _setPlaying(false);
  @override
  Future<void> playOrPause() async {
    calls.add('playOrPause');
    _setPlaying(!playing);
  }

  void _setPlaying(bool value) {
    playing = value;
    _playing.add(value);
  }

  @override
  Future<void> selectTrack(TrackKind kind, String? id) async => tracks = [
    for (final t in tracks)
      t.kind != kind
          ? t
          : MediaTrack(id: t.id, kind: t.kind, title: t.title, language: t.language, isSelected: t.id == id),
  ];

  @override
  Stream<bool> get playingStream => _playing.stream;
  @override
  Stream<EngineState> get stateStream => states.stream;
  @override
  Stream<Duration> get positionStream => positions.stream;
  @override
  Stream<Duration> get durationStream => const Stream.empty();
  @override
  Stream<List<Chapter>> get chaptersStream => const Stream.empty();
  @override
  Stream<List<MediaTrack>> get tracksStream => const Stream.empty();
  @override
  Widget buildView({BoxFit fit = BoxFit.contain}) => Text('video ${fit.name}', textDirection: TextDirection.ltr);

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError('${invocation.memberName}');
}
