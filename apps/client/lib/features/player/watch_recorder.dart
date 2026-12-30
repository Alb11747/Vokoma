import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:sqlite3/common.dart';

import '../../engine/browser_engine.dart';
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
    _controller.seekTarget.addListener(_landed);
    _subscriptions = [
      engine.positionStream.listen((position) {
        if (!_live) return;
        _tracker.position(position, playing: engine.playing, speed: engine.speed);
        // The position still moves a little after a pause, and with frame
        // steps. Saved only when the app is left, maybe hours later, it would
        // count as newer than what another device did in between.
        if (!engine.playing && _touched) _saveSoon();
      }),
      engine.seekingStream.listen((seeking) {
        _tracker.seeking = seeking;
        if (!seeking && _transport != null && _live && _transport!.settled) {
          _tracker.position(engine.position, playing: engine.playing, speed: engine.speed);
        }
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
  Timer? _save;
  Timer? _send;
  bool _recording = false;
  final bool Function()? canRecord;
  bool get _live => _recording && (canRecord?.call() ?? true);

  /// Whether the user did anything. Only opening a video, as the app does on
  /// its start, must not make it the last one played.
  bool _touched = false;
  TransportPlayback? _transport;
  Duration? _jumpFrom;
  Duration? _saved;

  /// Seen but not saved because of an error. The next save tries again.
  List<SeenRange> _unsaved = const [];

  /// Call when the file is open at its start position. Before that the engine
  /// reports positions that mean nothing, such as 0.
  void start() {
    final engine = _controller.engine;
    _transport = switch (engine) {
      TransportPlayback transport when transport.remuxing => transport,
      _ => null,
    };
    _tracker.reset();
    _recording = true;
    if (_controller.engine.playing) _onPlaying(true);
  }

  /// Call before the file is closed or opened again. Saves first.
  void stop() {
    save();
    _recording = false;
    _stopTimers();
  }

  void _stopTimers() {
    _save?.cancel();
    _send?.cancel();
    _save = _send = null;
  }

  void _onPlaying(bool playing) {
    if (!_live) return;
    _tracker.playingChanged();
    if (playing) {
      _touched = true;
      _save ??= Timer.periodic(saveEvery, (_) => save());
      _send ??= Timer.periodic(sendEvery, (_) => saveAndSend());
    } else {
      _stopTimers();
      saveAndSend();
    }
  }

  void _landed() {
    if (_transport != null && _controller.seekTarget.value == null) save();
  }

  void _onSeek(Duration from, Duration to, {required bool scrubbing}) {
    if (!_live) return;
    _touched = true;
    if (_transport != null) {
      // A requested TS position may be in a gap or fail to load entirely.
      // Close the current interval. Save only the actual landing after settle.
      if (scrubbing) {
        _jumpFrom = null;
      } else {
        _jumpFrom ??= from;
      }
      _tracker.scrub();
      _saveSoon();
      return;
    }
    scrubbing ? _tracker.scrub() : _tracker.jump(from, to);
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
    if (!_live || !_touched || _controller.scrubbing) return;
    if (_transport != null && (!_transport!.settled || _controller.seekTarget.value != null)) return;
    final position = _transport == null ? at ?? _controller.position : _controller.engine.position;
    var seen = [..._unsaved, ..._tracker.take()];
    if (_jumpFrom case final from?) {
      _jumpFrom = null;
      if (position > from && position - from <= WatchTracker.maxSkim) {
        seen.add((startMs: from.inMilliseconds, endMs: position.inMilliseconds, kind: RangeKind.skimmed));
      }
    }
    // Chrome can report a continuous buffered range across missing pictures,
    // even if a throttled tab receives no events during the entire gap.
    if (_transport case final transport?) {
      for (final gap in transport.gaps) {
        seen = [
          for (final range in seen)
            if (range.endMs <= gap.startMs || range.startMs >= gap.endMs)
              range
            else ...[
              if (range.startMs < gap.startMs) (startMs: range.startMs, endMs: gap.startMs, kind: range.kind),
              if (range.endMs > gap.endMs) (startMs: gap.endMs, endMs: range.endMs, kind: range.kind),
            ],
        ];
      }
    }
    if (seen.isEmpty && position == _saved) return;
    try {
      _sync.store.saveProgress(itemId, position: position, duration: _controller.engine.duration, seen: seen);
      _saved = position;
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
    final now = _sync.store.item(itemId)?.ranges ?? const <WatchRange>[];
    if (!listEquals(now, ranges.value)) ranges.value = now;
  }

  /// Call before the controller is disposed.
  void dispose() {
    saveAndSend();
    _recording = false;
    _controller.seekTarget.removeListener(_landed);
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
