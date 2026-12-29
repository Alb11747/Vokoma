import 'dart:math';

/// A half-open part of the open file, counted like the engine's positions.
typedef SpeedWindow = ({int startMs, int endMs});

/// Reads windows as the server sends them. Null when there are none to know.
List<SpeedWindow>? speedWindows(Object? json) => json == null
    ? null
    : [for (final w in json as List) (startMs: (w as Map)['startMs'] as int, endMs: w['endMs'] as int)];

/// What is left of [silence] outside [spikes], without parts too short to be
/// worth a change. Both lists are in order and do not overlap themselves.
List<SpeedWindow> quietGaps(List<SpeedWindow> silence, List<SpeedWindow> spikes) {
  final gaps = <SpeedWindow>[];
  void add(int startMs, int endMs) {
    if (endMs - startMs >= AutoSpeed.sustainedMs) gaps.add((startMs: startMs, endMs: endMs));
  }

  var next = 0;
  for (final window in silence) {
    var start = window.startMs;
    while (next < spikes.length && spikes[next].endMs <= start) {
      next++;
    }
    // [next] stays, because a spike can reach into the following silence.
    for (var i = next; i < spikes.length && spikes[i].startMs < window.endMs; i++) {
      add(start, spikes[i].startMs);
      start = max(start, spikes[i].endMs);
    }
    add(start, window.endMs);
  }
  return gaps;
}

/// Decides how fast a stream plays at each position: normally, and faster in
/// silence that no burst of chat protects. It never touches the engine;
/// `PlayerController` applies the result.
///
/// The speed depends only on the position, so it is back to normal exactly
/// where a silence ends, whatever happened before. Everything here counts in
/// the time of the open file. For a broadcast of several files that is the
/// time inside the active part, not the time of the whole broadcast.
class AutoSpeed {
  AutoSpeed({this.enabled = false});

  /// As short as the silence that the server reports.
  static const sustainedMs = 3000;

  /// How much the speed changes per second of video, up and down.
  static const _slope = 0.5;

  /// The speed changes in steps, so the engine does not get a command for
  /// every frame. A multiple of 0.05, as `PlayerController` rounds to that.
  static const _step = 0.25;

  bool enabled;

  List<List<SpeedWindow>>? _silenceByTrack;
  List<SpeedWindow>? _chatSpikes;
  int _track = -1;

  /// Null when nothing is known about the silence of the track.
  List<SpeedWindow>? _gaps;

  /// Where playback started, or went on after a jump. It speeds up from there.
  int? _from;

  /// Whether there is anything to go by for the audio track that plays. Chat
  /// alone is not enough: it only says where not to be fast.
  bool get available => _gaps != null;

  /// Whether the speed is decided here and not by the user.
  bool get driving => enabled && available;

  /// Replaces what is known about the open file. [silenceByTrack] has the
  /// audio tracks in the order of the file. Returns whether that is new.
  bool use({List<List<SpeedWindow>>? silenceByTrack, List<SpeedWindow>? chatSpikes}) {
    if (identical(silenceByTrack, _silenceByTrack) && identical(chatSpikes, _chatSpikes)) return false;
    _silenceByTrack = silenceByTrack;
    _chatSpikes = chatSpikes;
    _findGaps();
    return true;
  }

  /// The audio track that plays, counted like the silence; -1 for none.
  set track(int index) {
    _track = index;
    _findGaps();
  }

  void _findGaps() {
    final tracks = _silenceByTrack;
    _gaps = tracks == null || _track < 0 || _track >= tracks.length
        ? null
        : quietGaps(tracks[_track], _chatSpikes ?? const []);
  }

  /// Forgets where playback came from: after a jump it starts at normal speed.
  void restart() => _from = null;

  /// The speed at [position], or null while the user decides.
  double? speedAt(Duration position, {required double maxSpeed}) {
    final gaps = _gaps;
    if (!enabled || gaps == null) return null;
    final now = position.inMilliseconds;
    final from = _from = min(_from ?? now, now);
    // Runs for every position, and a long stream has thousands of gaps.
    var low = 0, high = gaps.length;
    while (low < high) {
      final mid = (low + high) ~/ 2;
      if (gaps[mid].startMs <= now) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    if (low == 0 || now >= gaps[low - 1].endMs) return 1;
    final gap = gaps[low - 1];
    final room = min(now - max(gap.startMs, from), gap.endMs - now) / 1000;
    return min(maxSpeed, 1 + (room * _slope / _step).floor() * _step);
  }
}
