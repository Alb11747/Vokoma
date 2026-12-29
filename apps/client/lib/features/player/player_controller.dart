import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';

import '../../engine/player_engine.dart';
import 'broadcast.dart';
import 'hotkeys.dart';
import 'loudness.dart';
import 'tracks.dart';

/// Player behaviour on top of a [PlayerEngine]: speed rules, the pacing of
/// frame steps and touch seeks, holding, and track choices. Window actions
/// (fullscreen, leaving) belong to the screen.
class PlayerController {
  PlayerController(
    this.engine, {
    TrackPreference? tracks,
    this.onTracksChosen,
    this.timeline,
    this.activePart,
    this.switchPart,
  })
    : trackPreference = tracks ?? TrackPreference() {
    _positions = engine.positionStream.listen((position) {
      // A 0 can also be left from before the engine went to the start position.
      if (position > Duration.zero || _openedAt == Duration.zero) _openedAt = null;
    });
  }

  static const minSpeed = 0.25;
  static const maxSpeed = 4.0;

  final PlayerEngine engine;
  final BroadcastTimeline? timeline;
  BroadcastPart? activePart;
  final Future<void> Function(PartPosition target, bool play, bool Function() current, VoidCallback onOpened)? switchPart;
  bool switching = false;

  // A paused engine can already contain a different file while its tracks
  // are loading. Until commit, even returning to activePart needs an open.
  BroadcastPart? staging;
  VoidCallback? cancelReadiness;
  Future<void>? resumedSwitch;
  int _seekVersion = 0;
  bool pauseRequested = false;

  Duration get offset => Duration(milliseconds: activePart?.offsetMs ?? 0);
  Duration get duration => timeline == null ? engine.duration : Duration(milliseconds: timeline!.durationMs);
  Duration globalSample(Duration local) => timeline?.enginePosition(activePart!.itemId, local) ?? local;
  Duration get localPosition => position - offset;
  List<Chapter> get chapters => timeline == null
      ? engine.chapters
      : [for (final c in engine.chapters) Chapter(start: c.start + offset, title: c.title)];

  final TrackPreference trackPreference;

  /// Called after the user changed [trackPreference].
  final void Function(void Function(TrackPreference) edit)? onTracksChosen;

  // Playback may have started with a folder fallback. Persist only what the
  // user chose, even when it equals the fallback that was already playing.
  void _choose(void Function(TrackPreference) edit) {
    edit(trackPreference);
    onTracksChosen?.call(edit);
  }

  /// Called for every seek before it is sent, also with each place the finger
  /// passes on the seek bar ([scrubbing]).
  void Function(Duration from, Duration to, {required bool scrubbing})? onSeek;

  /// Where a seek is going until it has ended, so the seek bar shows the new
  /// place at once. Without a connection it stays.
  final seekTarget = ValueNotifier<Duration?>(null);

  /// Called when a seek ended far from where it should. When mpv cannot reach
  /// the target it goes on where it was, without an error. [seekTarget] still
  /// has the target.
  VoidCallback? onSeekMissed;

  /// More than keyframes are apart.
  static const _missedBy = Duration(seconds: 30);

  /// Loudness of the audio tracks in the order of the file, or null if unknown.
  /// The gain belongs to a track and must not change while it plays, so a new
  /// value counts from the next [applyTracks] or change of the track.
  List<double?>? loudness;
  double _gain = 0;
  bool _night = false;

  ({Duration position, SeekMode mode, bool scrub, bool advance})? _nextSeek;
  Future<void>? _seeking;
  bool _disposed = false;
  late final StreamSubscription<Duration> _positions;

  /// Where the file was opened, until the engine reports a position of its
  /// own. On a slow connection that can take long after the tracks are known,
  /// and the engine says 0 until then.
  Duration? _openedAt;

  Duration _tapBase = Duration.zero;
  Duration _tapTotal = Duration.zero;

  ({double speed, bool playing})? _held;

  /// Whether to play on after scrubbing; null when not scrubbing.
  bool? _scrubResumes;

  /// The speed `/` returns to after switching to normal speed.
  double? previousSpeed;

  final _steps = Queue<bool>();
  Future<void>? _stepping;

  /// Runs an engine action. [isRepeat] is true for auto-repeat while the key
  /// is held. Returns a short description for the on-screen display.
  Future<String?> perform(PlayerAction action, {bool isRepeat = false, Iterable<Duration> bookmarks = const []}) async {
    if (isRepeat && !action.repeats) return null;
    switch (action) {
      case TogglePlay():
        await togglePlay();
        return null;
      case SeekBy(:final offset):
        touchSeek(position + offset, mode: SeekMode.exact);
        return null;
      case SeekSection(:final forward):
        // Keep bookmarks out of the embedded chapter list used for intro skipping.
        final markers = {for (final chapter in chapters) chapter.start, ...bookmarks}.toList()..sort();
        final at = position;
        final target = forward
            ? markers.firstWhere((time) => time > at, orElse: () => duration)
            : markers.lastWhere((time) => time < at, orElse: () => Duration.zero);
        // A zero duration can mean the end is still unknown.
        if (forward ? target > at : target < at) touchSeek(target, mode: SeekMode.exact);
        return null;
      case ToggleAudioLanguage():
        await switchAudioLanguage();
        return null;
      case CycleAudio():
        final audio = engine.tracks.where((track) => track.kind == TrackKind.audio).toList();
        final current = audio.indexWhere((track) => track.isSelected);
        if (audio.isNotEmpty && (audio.length > 1 || current < 0)) {
          await pickAudio(audio[(current + 1) % audio.length]);
        }
        return null;
      case StepFrame(:final forward):
        step(forward: forward, isRepeat: isRepeat);
        return null;
      case ChangeSpeed(:final delta):
        final speed = clampSpeed(engine.speed + delta);
        await engine.setSpeed(speed);
        return speedLabel(speed);
      case ToggleNormalSpeed():
        final current = engine.speed;
        if (current != 1.0) {
          previousSpeed = current;
          await engine.setSpeed(1.0);
          return speedLabel(1.0);
        }
        final previous = previousSpeed;
        if (previous == null) return speedLabel(1.0);
        await engine.setSpeed(previous);
        return speedLabel(previous);
      case ToggleMute():
        final muted = !engine.muted;
        await engine.setMuted(muted);
        return muted ? 'Muted' : 'Sound on';
      case ToggleFullscreen() || AddBookmark() || Back():
        return null;
    }
  }

  /// Queues one frame step. Each key press steps once, however slow the step
  /// is; while the key is held, a repeat is only taken when no step is
  /// running, so releasing the key stops stepping at once instead of
  /// draining a backlog. Back steps cost 20–500 ms depending on the file.
  void step({required bool forward, bool isRepeat = false}) {
    if (_disposed || switching) return;
    if (isRepeat && _stepping != null) return;
    _steps.add(forward);
    _stepping ??= _drainSteps();
  }

  /// Completes when no step is queued or running.
  Future<void> get stepsIdle => _stepping ?? Future.value();

  Future<void> _drainSteps() async {
    try {
      while (_steps.isNotEmpty) {
        final forward = _steps.removeFirst();
        await (forward ? engine.stepForward() : engine.stepBackward());
      }
    } catch (_) {
      // The engine rejects commands once it is disposed.
      if (!_disposed) rethrow;
    } finally {
      // Cleared in the same synchronous run as the final empty check, so a
      // step queued later always starts a new drain.
      _stepping = null;
    }
  }

  void dispose() {
    _disposed = true;
    _steps.clear();
    _nextSeek = null;
    unawaited(_positions.cancel());
    seekTarget.dispose();
  }

  // A failed seek can settle at the old time after the stream was closed.
  Duration? _suspendedAt;
  Duration get position => _suspendedAt ?? seekTarget.value ?? actualPosition;
  Duration get actualPosition => _openedAt ?? globalSample(engine.position);

  /// Call right after the engine opened a file at [start].
  void opened(Duration start) {
    _suspendedAt = null;
    _openedAt = start;
  }

  bool get scrubbing => _scrubResumes != null;

  Duration _inside(Duration position) {
    final end = duration;
    return position < Duration.zero
        ? Duration.zero
        : end > Duration.zero && position > end
        ? end
        : position;
  }

  /// Seeks to [position]. While a seek runs, only the newest position waits.
  void touchSeek(Duration position, {SeekMode mode = SeekMode.responsive}) =>
      _touchSeek(position, mode: mode, scrubbing: false);

  /// Only the screen can distinguish EOF from a broken network stream.
  void advance({bool play = true}) {
    final part = activePart!;
    final end = Duration(milliseconds: part.offsetMs + part.durationMs);
    if (end < duration && seekTarget.value == null && !scrubbing) {
      _touchSeek(end, mode: SeekMode.exact, scrubbing: !play, advance: true);
    }
  }

  void _touchSeek(Duration position, {required SeekMode mode, required bool scrubbing, bool advance = false}) {
    if (_disposed) return;
    _seekVersion++;
    cancelReadiness?.call();
    final target = _inside(position);
    // A cross-file target is only a proposal until its source is available.
    if (timeline == null) {
      onSeek?.call(this.position, target, scrubbing: scrubbing);
      if (_openedAt != null) _openedAt = target;
    }
    _nextSeek = (position: target, mode: mode, scrub: scrubbing, advance: advance);
    seekTarget.value = target;
    _seeking ??= _drainSeeks();
  }

  /// Completes when no touch seek is waiting or running.
  Future<void> get seeksIdle => _seeking ?? Future.value();

  Future<void> _drainSeeks() async {
    Duration? origin;
    bool? interruptedPlay;
    try {
      // Consent and retry can continue a switch outside the original drain.
      // Let its cancellation finish before dispatching the replacement.
      if (resumedSwitch case final opening?) await opening;
      for (var next = _nextSeek; next != null; next = _nextSeek) {
        _nextSeek = null;
        final target = timeline?.locate(next.position.inMilliseconds);
        if (target != null && (staging != null || target.part != activePart)) {
          final from = origin ?? actualPosition;
          final version = _seekVersion;
          bool current() => !_disposed && version == _seekVersion;
          switching = true;
          final request = next;
          final play = !_pausing && !pauseRequested && !request.scrub &&
              (request.advance || (_wantedPlaying ?? interruptedPlay ?? engine.playing));
          await switchPart!(target, play, current, () {
            if (current() && !request.advance) onSeek?.call(from, request.position, scrubbing: request.scrub);
          });
          interruptedPlay = current() ? null : play;
          origin = current() ? null : from;
          switching = false;
          continue;
        }
        if (target != null) {
          onSeek?.call(origin ?? actualPosition, next.position, scrubbing: next.scrub);
          origin = null;
          if (_openedAt != null) _openedAt = next.position;
        }
        await engine.seekAndSettle(next.position - offset, mode: next.mode);
        if (_disposed || _nextSeek != null) continue;
        if ((globalSample(engine.position) - next.position).abs() > _missedBy) onSeekMissed?.call();
      }
    } catch (_) {
      // The engine rejects commands once it is disposed.
      if (!_disposed) rethrow;
    } finally {
      switching = false;
      _seeking = null;
      if (!_disposed && _scrubResumes == null) seekTarget.value = null;
    }
  }

  /// One jump of a double-tap series. All jumps count from the position at its
  /// [first] one, because keyframe seeks added to each other would drift.
  /// Returns the total.
  Duration tapSeek(Duration step, {required bool first}) {
    if (first) {
      _tapBase = position;
      _tapTotal = Duration.zero;
    }
    _tapTotal += step;
    touchSeek(_tapBase + _tapTotal);
    return _tapTotal;
  }

  /// Playback rests while the finger moves, so nothing but the seeks changes
  /// the picture.
  void scrubStart() {
    if (_scrubResumes != null) return;
    _scrubResumes = engine.playing;
    if (engine.playing) unawaited(engine.pause());
  }

  /// Does nothing after [suspend] has ended the scrub under the finger.
  void scrubTo(Duration position) {
    if (scrubbing) _touchSeek(position, mode: SeekMode.keyframe, scrubbing: true);
  }

  void scrubEnd(Duration position) {
    final resume = _scrubResumes;
    if (_disposed || resume == null) return;
    _scrubResumes = null;
    _touchSeek(position, mode: SeekMode.responsive, scrubbing: true);
    if (resume) {
      if (timeline == null) {
        unawaited(engine.play());
      } else {
        final command = _toggle;
        unawaited(seeksIdle.then((_) async {
          if (!_disposed && command == _toggle && _suspendedAt == null && !scrubbing) await engine.play();
        }));
      }
    }
  }

  void holdStart(double speed) {
    if (switching || _held != null || engine.state == EngineState.ended) return;
    _held = (speed: engine.speed, playing: engine.playing);
    unawaited(engine.setSpeed(speed));
    if (!engine.playing) unawaited(engine.play());
  }

  void holdEnd() {
    final held = _held;
    if (held == null) return;
    _held = null;
    unawaited(engine.setSpeed(held.speed));
    if (!held.playing) unawaited(engine.pause());
  }

  // A second tap can arrive before the first command finishes. Only the
  // last command can clear the intent used when reopening the stream.
  bool? _wantedPlaying;
  int _toggle = 0;

  Future<void> togglePlay() async {
    if (switching) return;
    final command = ++_toggle;
    _wantedPlaying = !(_wantedPlaying ?? engine.playing);
    pauseRequested = !_wantedPlaying!;
    try {
      await engine.playOrPause();
    } finally {
      if (command == _toggle) _wantedPlaying = null;
    }
  }

  /// Whether a [pause] is on its way. The engine may be busy with an earlier
  /// command and still say that it plays.
  bool _pausing = false;

  /// Pauses, also for after a touch that is in progress.
  Future<void> pause() {
    _toggle++;
    _wantedPlaying = null;
    pauseRequested = true;
    _pausing = true;
    if (_held case final held?) _held = (speed: held.speed, playing: false);
    if (_scrubResumes != null) _scrubResumes = false;
    return engine.pause().whenComplete(() => _pausing = false);
  }

  /// Ends any touch in progress and pauses. Returns whether the video was
  /// playing; [playing] says it when the engine has stopped by itself.
  bool suspend({bool? playing, Duration? at}) {
    _suspendedAt = at ?? position;
    playing = !_pausing && (_held?.playing ?? _scrubResumes ?? _wantedPlaying ?? playing ?? engine.playing);
    _wantedPlaying = null;
    holdEnd();
    _scrubResumes = null;
    _nextSeek = null;
    if (_seeking == null) seekTarget.value = null;
    unawaited(engine.pause());
    return playing;
  }

  /// Selects the tracks for a file that was just opened.
  Future<void> applyTracks() => _select(chooseTracks(engine.tracks, preference: trackPreference));

  /// English to Japanese or back, with the subtitle choice for that language.
  Future<void> switchAudioLanguage() async {
    final language = switchTarget(engine.tracks);
    if (language == null) return;
    _choose((tracks) => tracks.audioLanguage = language);
    await _select(chooseTracks(engine.tracks, preference: trackPreference));
  }

  /// Selects an audio track and its gain. Around the change the lower gain of
  /// both applies, so neither is heard with the gain of a quieter one.
  Future<void> selectAudio(String id) async {
    final index = engine.tracks.where((t) => t.kind == TrackKind.audio).toList().indexWhere((t) => t.id == id);
    final known = loudness;
    final gain = gainFor(known != null && index >= 0 && index < known.length ? known[index] : null);
    if (gain < _gain) await _setGain(gain);
    await engine.selectTrack(TrackKind.audio, id);
    if (gain > _gain) await _setGain(gain);
  }

  Future<void> _setGain(double gain) {
    _gain = gain;
    return engine.setLoudness(gain: gain, night: _night);
  }

  /// Compresses the sound, for quiet dialogue at a low volume.
  bool get night => _night;
  Future<void> setNight(bool night) async {
    if (night == _night) return;
    _night = night;
    await _setGain(_gain);
  }

  Future<void> _select(TrackSelection selection) async {
    if (selection.audio case final audio?) await selectAudio(audio.id);
    await engine.selectTrack(TrackKind.subtitle, selection.subtitle?.id);
  }

  /// Plays [track] and remembers its language. The subtitles change only if
  /// the user has chosen some for that language before.
  Future<void> pickAudio(MediaTrack track) async {
    final language = languageOf(track);
    _choose((tracks) => tracks.audioLanguage = language);
    await selectAudio(track.id);
    if (trackPreference.subtitles.containsKey(language ?? '')) {
      final subtitle = chooseSubtitle(engine.tracks, track, preference: trackPreference);
      await engine.selectTrack(TrackKind.subtitle, subtitle?.id);
    }
  }

  /// Shows [track], or none, and remembers it for the current audio language.
  Future<void> pickSubtitle(MediaTrack? track) async {
    final audio = selected(engine.tracks, TrackKind.audio);
    final language = (audio == null ? null : languageOf(audio)) ?? '';
    final subtitle = describeSubtitle(track, engine.tracks);
    _choose((tracks) => tracks.subtitles[language] = subtitle);
    await engine.selectTrack(TrackKind.subtitle, track?.id);
  }

  /// Clamps to [minSpeed]–[maxSpeed] and rounds to 0.05 so repeated ±0.1
  /// steps do not drift (0.1 is not exact in binary).
  static double clampSpeed(double speed) {
    final rounded = (speed * 20).round() / 20;
    return rounded.clamp(minSpeed, maxSpeed);
  }

  static String speedLabel(double speed) => '${speed.toStringAsFixed(2)}×';
}
