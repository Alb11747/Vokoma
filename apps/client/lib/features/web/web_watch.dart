import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../api/library.dart';
import '../../engine/browser_engine.dart';
import '../../engine/player_engine.dart';
import '../../sync/sync_client.dart';
import '../../sync/watch_state.dart';
import '../../sync/watch_store.dart';
import '../player/player_controller.dart';
import '../player/tracks.dart';
import '../player/watch_recorder.dart';

/// One browser session. When storage is unavailable the library and player
/// still work, with an explicit warning and a way to retry.
class WebWatch {
  WebWatch({String? warning}) : warning = ValueNotifier(warning);

  final ValueNotifier<String?> warning;

  void listed(MediaPlace place, Iterable<FileEntry> files) {}
  Future<Duration> startOf(FileEntry file, MediaPlace place) async => Duration.zero;

  /// The user's track choices for this file. Read it after [startOf], which
  /// waits for the first sync.
  TrackPreference tracks(FileEntry file, MediaPlace place) => TrackPreference();

  /// Changes the user's track choices for the series of this file, or its folder.
  void editTracks(FileEntry file, MediaPlace place, void Function(TrackPreference) edit) {}

  /// Tells when [recent] and [folder] can have changed.
  Listenable? get changes => null;

  /// Completes once the first sync had its chance, so that what another
  /// device played last does not appear while the user already chooses.
  Future<void> get ready async {}

  /// As in [WatchStore.recent]. Nothing without storage.
  List<WatchItem> recent() => const [];

  /// As in [WatchStore.folder]. Nothing without storage.
  Map<String, WatchItem> folder(MediaPlace place) => const {};

  /// Each successful opening owns a recorder until failure or player exit.
  VoidCallback? opened(PlayerController controller, FileEntry file, MediaPlace place) => null;
  void active(bool value) {}
  bool get mayHaveUnsentChanges => warning.value != null;
  Future<void> beforeSignOut() async {}
  Future<void> close() async {}
}

/// The browser owns the database and its lifetime lock until the release callback completes.
class SyncedWebWatch extends WebWatch {
  SyncedWebWatch(this._sync, {required this._flush, required this._release, this.markHistory}) {
    _mark();
    _store.addListener(_changed);
    _sync.result.addListener(_status);
  }

  // Only a status hint leaves the device database. Never transfer an outbox.
  final void Function(String? state)? markHistory;

  void _mark({bool committed = true}) {
    if (_storageFailed) {
      markHistory?.call('unknown');
    } else if (_store.hasLocalEdits) {
      markHistory?.call('pending');
    } else if (committed) {
      markHistory?.call(null);
    }
  }

  final SyncClient _sync;
  WatchStore get _store => _sync.store;
  final Future<void> Function() _flush;
  final Future<void> Function() _release;
  static const _syncWait = Duration(seconds: 2);

  Future<SyncResult?>? _initial;
  Future<void> _pending = Future.value();
  Future<void>? _closing;
  bool _closed = false;
  bool _storageFailed = false;
  bool _flushFailed = false;
  WatchRecorder? _recorder;

  void _storageError(Object error) {
    debugPrint('Browser watch storage failed: ${error.runtimeType}');
    _storageFailed = true;
    _mark();
    warning.value = _flushFailed
        ? 'Watch history stopped saving. Retry to reopen the last saved copy.'
        : 'Watch history may not be saved on this device.';
  }

  void _status() {
    if (_storageFailed) return;
    warning.value = _sync.result.value == SyncResult.ok ? null : 'Watch history could not sync. Changes stay here.';
  }

  // SQLite writes are synchronous. IndexedDB persists them asynchronously.
  // Queue a fresh flush even when another transaction is in flight.
  Future<void> _persist() {
    // Record risk before IndexedDB yields. Only clear after a clean snapshot
    // commits and a second look rules out edits made during that commit.
    _mark(committed: false);
    return _pending = _pending.then((_) async {
      // Check inside the queue: writes, hide and close may already be waiting.
      if (_flushFailed) return;
      try {
        final clean = !_store.hasLocalEdits;
        await _flush();
        _mark(committed: clean);
      } catch (error) {
        _flushFailed = true;
        _storageError(error);
        // IndexedDB discarded a batch. Only a fresh open can safely resume.
        unawaited(close());
      }
    });
  }

  void _changed() {
    if (!_closed) unawaited(_persist());
  }

  @override
  void listed(MediaPlace place, Iterable<FileEntry> files) {
    if (_closed) return;
    try {
      if (_store.learn(place, files)) unawaited(_sync.sync());
    } catch (error) {
      _storageError(error);
    }
  }

  @override
  Listenable get changes => _store;

  @override
  Future<void> get ready async => _initial?.timeout(_syncWait, onTimeout: () => null);

  @override
  List<WatchItem> recent() => _read(_store.recent) ?? const [];

  @override
  Map<String, WatchItem> folder(MediaPlace place) => _read(() => _store.folder(place.rootId, place.folder)) ?? const {};

  T? _read<T>(T Function() read) {
    if (_closed) return null;
    try {
      return read();
    } catch (error) {
      // Widgets read while they build, and cannot show the warning then.
      scheduleMicrotask(() => _storageError(error));
      return null;
    }
  }

  String _id(FileEntry file) =>
      file.itemId ?? _store.itemOfFile(file.fileId)?.itemId ?? WatchStore.provisionalId(file.fileId);

  @override
  Future<Duration> startOf(FileEntry file, MediaPlace place) async {
    if (_closed) return Duration.zero;
    await (_initial ??= _sync.sync()).timeout(_syncWait, onTimeout: () => SyncResult.failed);
    if (_closed) return Duration.zero;
    try {
      final id = _id(file);
      _store.remember(id, file, place);
      _changed();
      return _store.item(id)?.resumeAt ?? Duration.zero;
    } catch (error) {
      _storageError(error);
      return Duration.zero;
    }
  }

  @override
  TrackPreference tracks(FileEntry file, MediaPlace place) =>
      _read(() => _store.tracks(place.rootId, place.folder, itemId: _id(file))) ?? TrackPreference();

  @override
  void editTracks(FileEntry file, MediaPlace place, void Function(TrackPreference) edit) {
    if (_closed) return;
    try {
      _store.editTracks(place, _id(file), edit);
      unawaited(_sync.sync());
    } catch (error) {
      _storageError(error);
    }
  }

  @override
  VoidCallback? opened(PlayerController controller, FileEntry file, MediaPlace place) {
    if (_closed) return null;
    _detach();
    final engine = controller.engine as BrowserEngine;
    try {
      final recorder = _recorder = WatchRecorder(
        controller,
        _sync,
        _id(file),
        onError: _storageError,
        // Failure resets the element before the screen hears about it.
        // An intentional seek to zero while paused must still be saved.
        canRecord: () => !_flushFailed && engine.state != EngineState.idle && engine.failure == null,
      );
      recorder.start();
      return () {
        if (_recorder == recorder) _detach();
      };
    } catch (error) {
      _storageError(error);
      return null;
    }
  }

  void _detach() {
    _recorder?.dispose();
    _recorder = null;
  }

  @override
  void active(bool value) {
    if (_closed) return;
    // Start only after the app accepts this session. A late storage open
    // after disposal must release the lock without sending the outbox.
    _sync.active = value;
    if (value) _initial ??= _sync.settled;
    if (!value) {
      _recorder?.saveAndSend();
      _changed();
    }
  }

  @override
  bool get mayHaveUnsentChanges => _closed || _storageFailed || warning.value != null || _store.hasLocalEdits;

  @override
  Future<void> beforeSignOut() async {
    if (_closed) return;
    _recorder?.save();
    await _persist();
    if (_closed) return;
    await _sync.sync();
    if (!_closed) await _persist();
  }

  @override
  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    _closed = true;
    _sync.result.removeListener(_status);
    _store.removeListener(_changed);
    _sync.close();
    try {
      _detach();
      await _persist();
    } finally {
      await _release();
    }
  }
}
