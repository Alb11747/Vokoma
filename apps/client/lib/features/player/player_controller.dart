import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';

import '../../engine/player_engine.dart';
import 'auto_speed.dart';
import 'broadcast.dart';
import 'hotkeys.dart';
import 'loudness.dart';
import 'tracks.dart';

/// Identity is the generation of this attempt. Replacing a destination also
/// replaces its classification, but carries the last committed origin and intent.
class PartSwitch {
  PartSwitch(this.origin, this.target, this.kind, this.play);

  final Duration origin;
  final PartPosition target;
  final SwitchKind kind;
  bool play;
  Duration get position => Duration(milliseconds: target.part.offsetMs + target.positionMs);
}

enum SwitchKind { jump, scrub, advance }

/// Player behaviour on top of a [PlayerEngine]: speed rules, the pacing of
/// frame steps and touch seeks, holding, and track choices. Window actions
/// (fullscreen, leaving) belong to the screen.
class PlayerController {
  PlayerController(
    this.engine, {
    TrackPreference? tracks,
    this.onTracksChosen,
    this._maxSpeed = topSpeed,
    this.auto,
    this.timeline,
    this.activePart,
    this.switchPart,
    this.beginSwitch,
    this.cancelReadiness,
  }) : trackPreference = tracks ?? TrackPreference() {
    _positions = engine.positionStream.listen((position) {
      if (switching) return;
      // A 0 can also be left from before the engine went to the start position.
      if (position > Duration.zero || _openedAt == Duration.zero) _openedAt = null;
      _followAuto(position);
    });
  }

  static const minSpeed = 0.25;

  /// The highest [maxSpeed] there is, and the default.
  static const topSpeed = 4.0;

  final PlayerEngine engine;
  final BroadcastTimeline? timeline;
  BroadcastPart? activePart;
  final Future<void> Function(PartSwitch request)? switchPart;
  final bool Function()? beginSwitch;
  PartSwitch? _switch;
  PartSwitch? get pendingSwitch => _switch;
  bool get switching => _switch != null;
  final VoidCallback? cancelReadiness;

  bool pauseRequested = false;

  Duration get offset => Duration(milliseconds: activePart?.offsetMs ?? 0);
  Duration get duration => timeline == null ? engine.duration : Duration(milliseconds: timeline!.durationMs);
  Duration globalSample(Duration local) => timeline?.enginePosition(activePart!.itemId, local) ?? local;
  Duration get localPosition => position - offset;

  /// The categories of a recorded broadcast, from the server. The file's own
  /// chapters, which skipping an opening depends on, are in [engine].
  List<Chapter> streamChapters = const [];

  List<Chapter> get chapters => timeline == null
      ? (streamChapters.isEmpty ? engine.chapters : streamChapters)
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

  /// Called when the engine confirms a frame step.
  ValueChanged<Duration>? onStep;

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

  ({Duration position, SeekMode mode, PartSwitch? request, bool scrub})? _nextSeek;
  Future<void>? _seeking;
  Completer<void>? _replaceSeek;
  bool _disposed = false;
  late final StreamSubscription<Duration> _positions;

  /// Where the file was opened, until the engine reports a position of its
  /// own. On a slow connection that can take long after the tracks are known,
  /// and the engine says 0 until then.
  Duration? _openedAt;

  Duration _tapBase = Duration.zero;
  Duration _tapTotal = Duration.zero;

  ({double speed, bool playing})? _held;

  /// Whether a finger holds the video, which plays it even if it was paused.
  bool get holding => _held != null;

  /// Whether to play on after scrubbing; null when not scrubbing.
  bool? _scrubResumes;

  /// The speed `/` returns to after switching to normal speed.
  double? previousSpeed;

  /// No speed of the player is above this, whatever asks for it.
  double get maxSpeed => _maxSpeed;
  double _maxSpeed;
  set maxSpeed(double speed) {
    _maxSpeed = speed;
    // [previousSpeed] and the speed after a hold are limited when they return.
    if (this.speed > speed) unawaited(_applySpeed(speed));
  }

  /// Plays at the [speed] that the user chose, as far as it is allowed, and
  /// returns the speed used. The choice ends auto speed.
  Future<double> setSpeed(double speed) {
    auto?.enabled = false;
    return _applySpeed(speed);
  }

  /// The speed asked for last. The engine reports an older one until it has
  /// carried out the command, so decisions must not use its value.
  double get speed => _pendingSpeed ?? engine.speed;
  double? _pendingSpeed;
  int _speedChanges = 0;

  /// Every change of the speed goes through here.
  Future<double> _applySpeed(double speed) async {
    final change = ++_speedChanges;
    final allowed = _pendingSpeed = _clampSpeed(speed);
    try {
      await engine.setSpeed(allowed);
    } finally {
      // A newer change is still on its way.
      if (change == _speedChanges) _pendingSpeed = null;
    }
    return allowed;
  }

  /// Decides the speed while the user has turned it on. Null where it is not
  /// offered: only streams have it.
  final AutoSpeed? auto;

  /// Whether auto speed is turned on. It can still have nothing to go by; then
  /// the speed stays as it is.
  bool get autoSpeed => auto?.enabled ?? false;
  set autoSpeed(bool on) => _changeAuto((auto) => auto.enabled = on);

  /// Tells [auto] what is known about the open file, also when that is nothing
  /// (any more). The times are those of the engine, so for a broadcast they
  /// are inside the active part. When another part is opened, call this with
  /// what is known of that part; [opened] then starts anew.
  void setSpeedSignals({List<List<SpeedWindow>>? silenceByTrack, List<SpeedWindow>? chatSpikes}) {
    // Told repeatedly. The same again must not slow down a silence.
    if (auto case final auto?) {
      final drove = auto.driving;
      if (auto.use(silenceByTrack: silenceByTrack, chatSpikes: chatSpikes)) _restartAuto(drove);
    }
  }

  void _changeAuto(void Function(AutoSpeed auto) change) {
    if (auto case final auto?) {
      final drove = auto.driving;
      change(auto);
      _restartAuto(drove);
    }
  }

  /// Ends a speed that no longer fits the place, track or file. [drove] is
  /// whether auto speed had set it; what the user chose stays.
  void _restartAuto(bool drove) {
    auto?.restart();
    if (drove && _held == null && speed != 1) unawaited(_applySpeed(1));
  }

  /// Takes the engine's own position: the target of a seek, which the
  /// controller's says at once, is not a place that plays yet.
  void _followAuto(Duration position) {
    if (_held != null || scrubbing || _seeking != null || _openedAt != null || _suspendedAt != null) return;
    final wanted = auto?.speedAt(position, maxSpeed: maxSpeed);
    if (wanted != null && wanted != speed) unawaited(_applySpeed(wanted));
  }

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
        final current = speed;
        final next = current + delta;
        // Large steps, and those after a stop at the limits, could skip it.
        final passesNormal = current < 1 && next > 1 || current > 1 && next < 1;
        return speedLabel(await setSpeed(passesNormal ? 1 : next));
      case ToggleNormalSpeed():
        final current = speed;
        final automatic = auto?.driving ?? false;
        auto?.enabled = false;
        if (current != 1.0) {
          // Only a speed that the user chose is worth returning to.
          if (!automatic) previousSpeed = current;
          return speedLabel(await setSpeed(1));
        }
        final previous = previousSpeed;
        if (previous == null) return speedLabel(1.0);
        return speedLabel(await setSpeed(previous));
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
        final from = actualPosition;
        final shown = await (forward ? engine.stepForward() : engine.stepBackward());
        if (shown && !_disposed && !switching) onStep?.call(from);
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
    _switch = null;
    _replaceSeek?.complete();
    _replaceSeek = null;
    unawaited(_positions.cancel());
    seekTarget.dispose();
  }

  // A failed seek can settle at the old time after the stream was closed.
  Duration? _suspendedAt;
  Duration get position => _suspendedAt ?? seekTarget.value ?? actualPosition;
  Duration get actualPosition => _switch?.origin ?? _openedAt ?? globalSample(engine.position);

  /// Call right after the engine opened a file at [start].
  void opened(Duration start) {
    _suspendedAt = null;
    _openedAt = start;
    _restartAuto(auto?.driving ?? false);
  }

  bool get scrubbing => _scrubResumes != null;

  // The engine may already show a tentative local frame when the gesture
  // crosses a boundary. Only the pre-gesture owner can save this origin.
  Duration? _scrubOrigin;
  Duration? get scrubOrigin => scrubbing ? _scrubOrigin : null;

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
  void advance() {
    final part = activePart!;
    final end = Duration(milliseconds: part.offsetMs + part.durationMs);
    if (end < duration && seekTarget.value == null && !scrubbing) {
      _touchSeek(end, mode: SeekMode.exact, scrubbing: false, advance: true);
    }
  }

  void _touchSeek(Duration position, {required SeekMode mode, required bool scrubbing, bool advance = false}) {
    if (_disposed) return;
    final target = _inside(position);
    final local = timeline?.locate(target.inMilliseconds);
    if (local == null) {
      onSeek?.call(this.position, target, scrubbing: scrubbing);
      if (_openedAt != null) _openedAt = target;
    } else if (switching || local.part != activePart) {
      final previous = _switch;
      final play =
          previous?.play ??
          (!_pausing &&
              !pauseRequested &&
              (advance || (_held?.playing ?? _scrubResumes ?? _wantedPlaying ?? engine.playing)));
      final kind = advance
          ? SwitchKind.advance
          : scrubbing
          ? SwitchKind.scrub
          : SwitchKind.jump;
      final request = PartSwitch(scrubOrigin ?? actualPosition, local, kind, play);
      if (previous == null) {
        if (beginSwitch?.call() == false) return;
        _toggle++;
        _wantedPlaying = null;
        _steps.clear();
        _replaceSeek?.complete();
        _replaceSeek = null;
      }
      _switch = request;
      cancelReadiness?.call();
    }
    _queue(target, mode, scrub: scrubbing);
  }

  // The panel interrupts the gesture. Its eventual pointer-up must not
  // replace a retry or wake the engine behind the panel.
  void holdSwitch() {
    _scrubResumes = null;
    holdEnd();
  }

  void retrySwitch({required bool play}) {
    final previous = _switch!;
    _switch = PartSwitch(previous.origin, previous.target, previous.kind, previous.play && play);
    _queue(previous.position, SeekMode.exact);
  }

  void _queue(Duration target, SeekMode mode, {bool scrub = false}) {
    _nextSeek = (position: target, mode: mode, request: _switch, scrub: scrub);
    seekTarget.value = target;
    _restartAuto(auto?.driving ?? false);
    _seeking ??= _drainSeeks();
  }

  /// Publish the owner before the recorder observes the winning seek.
  bool commitSwitch(PartSwitch request, VoidCallback startRecording) {
    assert(request == _switch);
    _scrubOrigin = null;
    activePart = request.target.part;
    opened(request.position);
    _switch = null;
    startRecording();
    if (request.kind != SwitchKind.advance) {
      onSeek?.call(request.origin, request.position, scrubbing: request.kind == SwitchKind.scrub);
    }
    return request.play && !scrubbing;
  }

  /// Completes when no touch seek is waiting or running.
  Future<void> get seeksIdle => _seeking ?? Future.value();

  Future<void> _drainSeeks() async {
    try {
      for (var next = _nextSeek; next != null; next = _nextSeek) {
        _nextSeek = null;
        if (next.request case final request?) {
          await switchPart!(request);
          continue;
        }
        if (timeline != null) {
          onSeek?.call(actualPosition, next.position, scrubbing: next.scrub);
          if (_openedAt != null) _openedAt = next.position;
        }
        // A seek without data can only settle when another file opens.
        // Release this same drain for replacement, never for another local
        // seek. Late results cannot report a miss against the new owner.
        final replace = _replaceSeek = timeline == null ? null : Completer<void>();
        final settled = engine.seekAndSettle(next.position - offset, mode: next.mode);
        if (replace == null) {
          await settled;
        } else {
          try {
            await Future.any<void>([replace.future, settled]);
          } catch (_) {
            // Closing the abandoned stream can also fail its seek.
            if (!replace.isCompleted) rethrow;
          } finally {
            _replaceSeek = null;
          }
        }
        if (_disposed || _nextSeek != null) continue;
        if ((globalSample(engine.position) - next.position).abs() > _missedBy) onSeekMissed?.call();
      }
    } catch (_) {
      // The engine rejects commands once it is disposed.
      if (!_disposed) rethrow;
    } finally {
      _seeking = null;
      if (!_disposed && !switching && !scrubbing) seekTarget.value = null;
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
    _scrubOrigin = timeline == null ? null : actualPosition;
    _scrubResumes = _switch?.play ?? _wantedPlaying ?? engine.playing;
    if (engine.playing) unawaited(engine.pause());
  }

  /// Does nothing after [suspend] has ended the scrub under the finger.
  void scrubTo(Duration position) {
    if (scrubbing) _touchSeek(position, mode: SeekMode.keyframe, scrubbing: true);
  }

  void scrubEnd(Duration position) {
    final resume = _scrubResumes;
    if (_disposed || resume == null) return;
    _touchSeek(position, mode: SeekMode.responsive, scrubbing: true);
    _scrubResumes = null;
    if (resume && !switching) {
      if (timeline == null) {
        unawaited(engine.play());
      } else {
        final command = ++_toggle;
        _wantedPlaying = true;
        unawaited(
          seeksIdle.then((_) async {
            if (_disposed || command != _toggle) return;
            _wantedPlaying = null;
            if (_suspendedAt == null && !scrubbing && !switching) await engine.play();
          }),
        );
      }
    }
  }

  void holdStart(double speed) {
    if (switching || _held != null || engine.state == EngineState.ended) return;
    // Auto speed goes on from normal speed after the hold.
    _held = (speed: (auto?.driving ?? false) ? 1.0 : this.speed, playing: engine.playing);
    unawaited(_applySpeed(speed));
    if (!engine.playing) unawaited(engine.play());
  }

  void holdEnd() {
    final held = _held;
    if (held == null) return;
    _held = null;
    auto?.restart();
    unawaited(_applySpeed(held.speed));
    if (!held.playing) unawaited(engine.pause());
  }

  // A second tap can arrive before the first command finishes. Only the
  // last command can clear the intent used when reopening the stream.
  bool? _wantedPlaying;
  int _toggle = 0;

  Future<void> togglePlay() async {
    if (_switch case final request?) {
      request.play = !request.play;
      pauseRequested = !request.play;
      if (scrubbing) _scrubResumes = request.play;
      return;
    }
    final parts = timeline?.parts;
    if (parts != null && parts.length > 1 && activePart == parts.last && engine.state == EngineState.ended) {
      // Replay is an EOF transition, not a seek within the last recording.
      pauseRequested = false;
      _touchSeek(Duration.zero, mode: SeekMode.exact, scrubbing: false, advance: true);
      return;
    }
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
    _switch?.play = false;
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
    _changeAuto((auto) => auto.track = index);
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

  /// Clamps to [minSpeed]–[maxSpeed] and rounds to 0.05 so repeated steps do
  /// not drift (0.1 is not exact in binary). Every step and speed that the
  /// settings and the menu offer must therefore be a multiple of 0.05.
  double _clampSpeed(double speed) {
    final rounded = (speed * 20).round() / 20;
    return rounded.clamp(minSpeed, maxSpeed);
  }

  static String speedLabel(double speed) => '${speed.toStringAsFixed(2)}×';
}
