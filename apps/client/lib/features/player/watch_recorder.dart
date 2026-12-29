import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:sqlite3/common.dart';

import '../../sync/sync_client.dart';
import '../../sync/watch_state.dart';
import 'player_controller.dart';
import 'watch_tracker.dart';

/// Saves where the user is and what was seen while a file is open, and decides
/// when to send it.
class WatchRecorder {
  WatchRecorder(this._controller, this._sync, this.itemId, {this.onError, this.canRecord, WatchTracker? tracker})
    : _tracker = tracker ?? WatchTracker() {
    final engine = _controller.engine;
    // Read before subscribing so a storage error cannot strand listeners.
    _showRanges();
    _controller.onSeek = _onSeek;
    _subscriptions = [
      engine.positionStream.listen((position) {
        if (!_live || _controller.timeline != null && _controller.scrubbing) return;
        _tracker.position(_controller.globalSample(position), playing: engine.playing, speed: engine.speed);
        // The position still moves a little after a pause, and with frame
        // steps. Saved only when the app is left, maybe hours later, it would
        // count as newer than what another device did in between.
        if (!engine.playing && _touched) _saveSoon();
      }),
      engine.seekingStream.listen((seeking) {
        if (_recording) _tracker.seeking = seeking;
      }),
      engine.playingStream.listen(_onPlaying),
    ];
    _sync.store.addListener(_showRanges);
  }

  static const saveEvery = Duration(seconds: 5);
  static const sendEvery = Duration(seconds: 30);

  /// How long after the last seek it counts as settled.
  static const settleTime = Duration(seconds: 1);

  final PlayerController _controller;
  final SyncClient _sync;
  final String itemId;
  final WatchTracker _tracker;

  /// Told once when saving fails, for example because the storage is full.
  void Function(Object error)? onError;

  /// What was seen before and now, for the seek bar.
  final ranges = ValueNotifier<List<WatchRange>>(const []);

  late final List<StreamSubscription<Object?>> _subscriptions;
  Timer? _settle;

  /// Both run only while the video plays. Everything else that changes the
  /// place saves by itself.
  Timer? _saveTimer;
  Timer? _send;
  bool _recording = false;
  final bool Function()? canRecord;
  bool get _live => _recording && (canRecord?.call() ?? true);

  /// Whether the user did anything. Only opening a video, as the app does on
  /// its start, must not make it the last one played.
  bool _touched = false;
  Duration? _saved;
  String? _savedOwner;

  /// Seen but not saved because of an error. The next save tries again.
  List<SeenRange> _unsaved = const [];

  /// Call when the file is open at its start position. Before that the engine
  /// reports positions that mean nothing, such as 0.
  void start() {
    _tracker.reset();
    _recording = true;
    if (_controller.engine.playing) _onPlaying(true);
  }

  /// Call before the file is closed or opened again. Saves first.
  void stop() {
    // A switch can close the old owner before the finger lifts. Flush
    // what actually played there, without saving a tentative scrub frame.
    if (_controller.scrubOrigin case final origin?) {
      _save(at: origin);
    } else {
      save();
    }
    _settle?.cancel();
    _recording = false;
    _stopTimers();
  }

  void _stopTimers() {
    _saveTimer?.cancel();
    _send?.cancel();
    _saveTimer = _send = null;
  }

  void _onPlaying(bool playing) {
    if (!_live) return;
    _tracker.playingChanged();
    if (playing) {
      _touched = true;
      _saveTimer ??= Timer.periodic(saveEvery, (_) => save());
      _send ??= Timer.periodic(sendEvery, (_) => saveAndSend());
    } else {
      _stopTimers();
      saveAndSend();
    }
  }

  void _onSeek(Duration from, Duration to, {required bool scrubbing}) {
    if (!_live) return;
    _touched = true;
    scrubbing ? _tracker.scrub(to) : _tracker.jump(from, to, absolute: _controller.timeline != null);
    // While the finger moves nothing is saved: the user may still go back.
    if (!scrubbing) save(at: to);
    _saveSoon();
  }

  /// Saves and sends once nothing has moved for [settleTime].
  void _saveSoon() {
    _settle?.cancel();
    _settle = Timer(settleTime, () {
      if (_controller.seekTarget.value != null) {
        _saveSoon();
      } else if (_live) {
        save();
        if (_sync.store.hasUnsent) unawaited(_sync.sync());
      }
    });
  }

  void save({Duration? at}) {
    if (!_controller.scrubbing) _save(at: at);
  }

  void _save({Duration? at}) {
    if (!_live || !_touched) return;
    final timeline = _controller.timeline;
    final position = at ?? (timeline == null ? _controller.position : _controller.actualPosition);
    final seen = [..._unsaved, ..._tracker.take()];
    if (seen.isEmpty && position == _saved && _savedOwner == _controller.activePart?.itemId) return;
    try {
      if (timeline == null) {
        _sync.store.saveProgress(itemId, position: position, duration: _controller.engine.duration, seen: seen);
      } else {
        final part = _controller.activePart!;
        _sync.store.saveBroadcastProgress(
          part.itemId,
          position: position - _controller.offset,
          duration: Duration(milliseconds: part.durationMs),
          seenByItem: timeline.split(seen),
        );
      }
      _saved = position;
      _savedOwner = _controller.activePart?.itemId;
      _unsaved = const [];
    } on SqliteException catch (error) {
      // The video goes on, and the next call tries again.
      _unsaved = seen;
      onError?.call(error);
      onError = null;
    }
  }

  void saveAndSend() {
    save();
    if (_touched) unawaited(_sync.sync());
  }

  void _showRanges() {
    final timeline = _controller.timeline;
    final now = timeline == null
        ? _sync.store.item(itemId)?.ranges ?? const <WatchRange>[]
        : [
            for (final part in timeline.parts)
              for (final local in _sync.store.item(part.itemId)?.ranges ?? const <WatchRange>[])
                ?timeline.globalRange(part.itemId, local),
          ];
    if (!listEquals(now, ranges.value)) ranges.value = now;
  }

  /// Call before the controller is disposed.
  void dispose() {
    saveAndSend();
    _recording = false;
    _controller.onSeek = null;
    _settle?.cancel();
    _stopTimers();
    for (final s in _subscriptions) {
      unawaited(s.cancel());
    }
    _sync.store.removeListener(_showRanges);
    ranges.dispose();
  }
}
