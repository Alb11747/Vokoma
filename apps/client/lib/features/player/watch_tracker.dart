import '../../sync/watch_state.dart';

typedef SeenRange = ({int startMs, int endMs, RangeKind kind});

/// Turns the engine's position updates into the parts that were really shown.
///
/// Every seek is announced through [jump] or [scrub]. The positions around it
/// are ambiguous: updates from before it still arrive, and the engine reports
/// the target while it is still seeking. So a part only grows while the
/// position moves as fast as playback explains, and never during a seek.
/// Updates can also come late and in one lump when the phone is busy; then the
/// time that passed explains the step.
class WatchTracker {
  WatchTracker({Duration Function()? clock}) : _clock = clock ?? _stopwatch();

  /// A forward jump up to this far counts as skimming (docs/ARCHITECTURE.md,
  /// section 8).
  static const maxSkim = Duration(seconds: 45);

  /// What a position may move without being explained by playback, for example
  /// a frame step or rounding.
  static const _slack = Duration(milliseconds: 500);

  /// How long after a jump the elapsed time explains nothing, unless the jump
  /// is known to have landed. Slow seeks are covered by [seeking]; this is for
  /// ones too quick to be reported.
  static const _strictTime = Duration(seconds: 2);

  static Duration Function() _stopwatch() {
    final watch = Stopwatch()..start();
    return () => watch.elapsed;
  }

  final Duration Function() _clock;
  final _seen = <SeenRange>[];

  /// The played part that is growing.
  Duration? _start;
  Duration? _last;

  Duration _updated = Duration.zero;
  double _speed = 1;
  Duration _strictUntil = Duration.zero;
  bool _seeking = false;
  bool _broken = false;

  /// Whether the engine has reported a seek since the last jump.
  bool _reported = false;

  /// Where skimming should have ended. A keyframe seek can land after it.
  Duration? _skimEnd;

  /// Where the seek that has not landed yet is going.
  Duration? _target;

  /// Where the last jump or scrub should land, until it surely has. Kept apart
  /// from [_target], which decides what counts as skimmed: scrubbing has none.
  Duration? _landing;

  /// The engine's own report of a running seek.
  set seeking(bool value) {
    _seeking = value;
    if (value) _broken = _reported = true;
  }

  void position(Duration position, {required bool playing, required double speed}) {
    if (_seeking) return;
    final now = _clock();
    final last = _last;
    if (now >= _strictUntil) _target = null;
    final explained = playing && now >= _strictUntil
        ? (now - _updated) * (speed > _speed ? speed : _speed) * 1.25
        : Duration.zero;
    final step = last == null ? Duration.zero : position - last;
    if (last == null || _broken || step < -_slack || step > explained + _slack) {
      if (_isLanding(position)) {
        _strictUntil = now;
        _landing = null;
      }
      _land(position);
    } else if (step > Duration.zero) {
      _last = position;
    }
    _updated = now;
    _speed = speed;
  }

  /// Whether the last jump or scrub has surely ended at [position], so playback explains
  /// the steps from there on. Positions from before the jump can still arrive;
  /// they are nearer to the place it started from.
  bool _isLanding(Duration position) {
    final landing = _landing;
    if (landing == null) return false;
    final off = (position - landing).abs();
    final last = _last;
    return (_reported || off <= _slack) && (last == null || off < (position - last).abs());
  }

  /// Playback started or stopped. Time spent paused explains no step.
  void playingChanged() => _updated = _clock();

  /// The user jumps forward or back from what was shown. A jump made before
  /// the last one has landed starts at the target of that one: while an arrow
  /// key is held, [from] is still the old position.
  /// With [absolute] the caller already resolved the target on a cumulative
  /// timeline. Rebasing it again could credit time beyond the last part.
  void jump(Duration from, Duration to, {bool absolute = false}) {
    if (_target case final target? when !absolute) {
      to = target + (to - from);
      from = target;
    }
    _end();
    _target = _landing = to;
    final skim = to > from && to - from <= maxSkim;
    if (skim) _add(from, to, RangeKind.skimmed);
    _skimEnd = skim ? to : null;
  }

  /// The user looks for a place on the seek bar, now at [to]. That counts for
  /// nothing.
  void scrub([Duration? to]) {
    _end();
    _landing = to;
    _broken = true;
    _target = _skimEnd = null;
  }

  /// Another file, or the same one opened again.
  void reset() {
    scrub();
    _seeking = false;
  }

  /// Everything seen since the last call.
  List<SeenRange> take() {
    if (_start case final start?) {
      _add(start, _last!, RangeKind.played);
      _start = _last;
    }
    final result = [..._seen];
    _seen.clear();
    return result;
  }

  void _end() {
    if (_start case final start?) _add(start, _last!, RangeKind.played);
    // [_last] stays: playback goes on from there until the seek takes effect.
    _start = _last;
    _strictUntil = _clock() + _strictTime;
    _reported = false;
  }

  void _land(Duration position) {
    if (_start case final start?) _add(start, _last!, RangeKind.played);
    if (_skimEnd case final end? when position > end && position - end <= const Duration(seconds: 10)) {
      _add(end, position, RangeKind.skimmed);
    }
    _target = _skimEnd = null;
    _start = _last = position;
    _broken = false;
  }

  void _add(Duration start, Duration end, RangeKind kind) {
    if (end.inMilliseconds > start.inMilliseconds) {
      _seen.add((startMs: start.inMilliseconds, endMs: end.inMilliseconds, kind: kind));
    }
  }
}
