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
    _controller.onStep = _onStep;
    _controller.seekTarget.addListener(_landed);
    _subscriptions = [
      engine.positionStream.listen((position) {
        if (!_live || _controller.timeline != null && _controller.scrubbing) return;
        if (_stepFrom != null) _checkStep();
        _tracker.position(_controller.globalSample(position), playing: engine.playing, speed: engine.speed);
        // The position still moves a little after a pause, and with frame
        // steps. Saved only when the app is left, maybe hours later, it would
        // count as newer than what another device did in between.
        if (!engine.playing && _touched) _saveSoon();
      }),
      engine.seekingStream.listen((seeking) {
        if (!_recording) return;
        _tracker.seeking = seeking;
        if (!seeking && _transport != null && _live && _transport!.settled) {
          _tracker.position(_controller.globalSample(engine.position), playing: engine.playing, speed: engine.speed);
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
  Timer? _saveTimer;
  Timer? _send;
  bool _recording = false;
  final bool Function()? canRecord;
  bool get _live => _recording && (canRecord?.call() ?? true);

  /// Whether the user did anything. Only opening a video, as the app does on
  /// its start, must not make it the last one played.
  bool _touched = false;
  Duration? _stepFrom;
  TransportPlayback? _transport;
  Duration? _jumpFrom;
  Duration? _saved;
  String? _savedOwner;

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
    _stepFrom = null;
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

  void _landed() {
    if (_transport != null && _controller.seekTarget.value == null) save();
  }

  void _onStep(Duration from) {
    if (!_live) return;
    // mpv can confirm a stuck back step. The new position can arrive on
    // either side of completion, so check now and on subsequent samples.
    _stepFrom = from;
    _checkStep();
    if (_touched) _saveSoon();
  }

  void _checkStep() {
    if (_controller.actualPosition == _stepFrom) return;
    _stepFrom = null;
    _touched = true;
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
    if (_transport != null && (!_transport!.settled || _controller.seekTarget.value != null)) return;
    final position = _transport == null
        ? at ?? (timeline == null ? _controller.position : _controller.actualPosition)
        : _controller.globalSample(_controller.engine.position);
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
      for (final local in transport.gaps) {
        final offset = _controller.offset.inMilliseconds;
        final gap = (startMs: local.startMs + offset, endMs: local.endMs + offset);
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
    _controller.seekTarget.removeListener(_landed);
    _controller.onSeek = null;
    _controller.onStep = null;
    _settle?.cancel();
    _stopTimers();
    for (final s in _subscriptions) {
      unawaited(s.cancel());
    }
    _sync.store.removeListener(_showRanges);
    ranges.dispose();
  }
}
