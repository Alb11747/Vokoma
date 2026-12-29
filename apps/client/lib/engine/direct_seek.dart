import 'dart:convert';

/// Where to jump in a file whose times are only found by reading it.
///
/// FFmpeg looks for a time in a `.ts` file with up to 30 small reads, one
/// after the other. Over a slow connection that took 24 s. This estimates the
/// place from the length instead, and corrects it with the time found there.
class DirectSeek {
  DirectSeek(this.target, Duration duration, {required this.exact}) : _high = (at: duration, percent: 100) {
    final aim = target - (exact ? _preroll : _keyframePreroll);
    _aim = aim < Duration.zero ? Duration.zero : aim;
    _estimate();
  }

  /// Playback starts at the first keyframe after the place, and Twitch has one
  /// every 2 s. Every extra second has to be loaded, too.
  static const _preroll = Duration(milliseconds: 2500);
  static const _keyframePreroll = Duration(seconds: 1);

  /// Times count from the start of the sound, and the picture can follow a
  /// little later. Nothing comes before that.
  static const _firstPicture = Duration(milliseconds: 100);

  /// How many jumps are worth it. In a file with bitrates from 2.5 to 10 Mb/s
  /// two were enough.
  static const maxJumps = 3;

  final Duration target;

  /// Whether an exact seek follows, for which the target has to be ahead.
  final bool exact;

  late final Duration _aim;
  ({Duration at, double percent}) _low = (at: Duration.zero, percent: 0);
  ({Duration at, double percent}) _high;

  /// The place to jump to, in percent of the bytes.
  double get percent => _percent;
  double _percent = 0;

  /// Takes the time at which a jump to [percent] landed. True if that is near
  /// enough; otherwise [percent] is a better place.
  bool landed(Duration at) {
    final before = target - at;
    if (exact
        // Sound can start a little later than the picture.
        ? (before >= const Duration(milliseconds: 300) || at <= _firstPicture) && before <= const Duration(seconds: 8)
        : before.abs() <= const Duration(seconds: 3)) {
      return true;
    }
    if (at < _aim) {
      _low = (at: at, percent: _percent);
    } else {
      _high = (at: at, percent: _percent);
    }
    _estimate();
    return false;
  }

  void _estimate() {
    final span = (_high.at - _low.at).inMicroseconds;
    final part = span <= 0 ? 0.0 : (_aim - _low.at).inMicroseconds / span;
    _percent = _low.percent + (_high.percent - _low.percent) * part.clamp(0.0, 1.0);
  }
}

/// Whether mpv can seek to [target] without reading from the file, by its
/// `demuxer-cache-state` property.
bool isCached(String cacheState, Duration target) {
  if (cacheState.isEmpty) return false;
  final state = jsonDecode(cacheState) as Map<String, dynamic>;
  final ranges = [
    for (final r in (state['seekable-ranges'] as List? ?? const []).cast<Map<String, dynamic>>())
      (start: (r['start'] as num).toDouble(), end: (r['end'] as num).toDouble()),
  ];
  final time = target.inMicroseconds / Duration.microsecondsPerSecond;
  // The file can begin a little after 0 and end a little before its length.
  bool first(double start) => state['bof-cached'] == true && ranges.every((r) => r.start >= start);
  bool last(double end) => state['eof-cached'] == true && ranges.every((r) => r.end <= end);
  return ranges.any(
    // A little more than the target, so that its picture is surely there.
    (r) => (r.start <= time || first(r.start)) && (r.end >= time + 0.2 || last(r.end)),
  );
}
