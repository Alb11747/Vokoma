import 'dart:async';
import 'dart:js_interop';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint, listEquals;
import 'package:sqlite3/wasm.dart';
import 'package:web/web.dart' as web;

import '../../api/sync_api.dart';
import '../../sync/sync_client.dart';
import '../../sync/watch_store.dart';
import 'web_watch.dart';

/// IndexedDbFileSystem reads the whole database into memory. Two snapshots
/// could overwrite one another, so hold the lock through the final flush.
Future<WebWatch> openBrowserWatch(SyncApi api, String deviceId) async {
  final name = 'vokoma-watch-$deviceId';
  // A non-secret, per-device flag lets the sign-in page warn after expiry
  // without opening another session's database or reading its history.
  void markHistory(String? state) {
    final key = 'vokoma-history-$deviceId';
    try {
      final storage = web.window.localStorage;
      if (state == null) {
        storage.removeItem(key);
      } else {
        storage.setItem(key, state);
      }
    } catch (error) {
      // Login requires an explicit choice even when no marker can be read.
      debugPrint('Watch history status unavailable: ${error.runtimeType}');
    }
  }

  final ready = Completer<WebWatch>();
  final release = Completer<void>();
  late final Future<void> lifetime;

  Future<void> run(web.Lock? lock) async {
    if (release.isCompleted) return;
    if (lock == null) {
      ready.complete(WebWatch(warning: 'Watch history is open in another tab. Close that tab and retry.'));
      return;
    }
    final sqlite = await WasmSqlite3.loadFromUrlString('/sqlite3.wasm').timeout(const Duration(seconds: 5));
    if (release.isCompleted) return;
    final files = await IndexedDbFileSystem.open(dbName: name, writeAutomatically: false);
    // In sqlite3 3.9.4 even an explicit flush drains any work queued
    // during it, including after an abort. Keep live SQL off that VFS.
    final memory = InMemoryFileSystem();
    const path = '/watch.sqlite';
    const flags = SqlFlag.SQLITE_OPEN_READWRITE | SqlFlag.SQLITE_OPEN_CREATE;
    var staging = false;
    try {
      if (release.isCompleted) return;
      staging = true; // xOpen itself may enqueue file creation.
      final disk = files.xOpen(Sqlite3Filename(path), flags).file;
      final live = memory.xOpen(Sqlite3Filename(path), flags).file;
      // Match the IndexedDbFileSystem block size. Copy the initial image
      // in chunks so opening does not require a third full database buffer.
      const block = 4096;
      final current = Uint8List(block);
      final old = Uint8List(block);
      final initialSize = disk.xFileSize();
      for (var offset = 0; offset < initialSize; offset += block) {
        final bytes = Uint8List.sublistView(current, 0, min(block, initialSize - offset));
        disk.xRead(bytes, offset);
        live.xWrite(bytes, offset);
      }

      Future<void> flush() async {
        // Stage exactly one committed snapshot synchronously. Only this
        // function can enqueue IndexedDB writes, and the caller serializes it.
        staging = true;
        final size = live.xFileSize();
        final previous = disk.xFileSize();
        if (size < previous) disk.xTruncate(size);
        for (var offset = 0; offset < size; offset += block) {
          final length = min(block, size - offset);
          final bytes = Uint8List.sublistView(current, 0, length);
          live.xRead(bytes, offset);
          // Truncation drops even a partially retained trailing block.
          if (length == block && offset + length <= previous) {
            disk.xRead(old, offset);
            if (listEquals(bytes, old)) continue;
          }
          disk.xWrite(bytes, offset);
        }
        // flush takes the pending batch before yielding. Even on failure,
        // close now has no queued writes to send.
        final commit = files.flush();
        staging = false;
        await commit;
      }

      sqlite.registerVirtualFileSystem(memory, makeDefault: true);
      final db = sqlite.open(path);
      try {
        final store = WatchStore(db);
        await flush();
        if (release.isCompleted) return;
        ready.complete(
          SyncedWebWatch(
            SyncClient(api, store),
            flush: flush,
            markHistory: markHistory,
            release: () {
              release.complete();
              return lifetime;
            },
          ),
        );
        await release.future;
      } finally {
        db.close();
        live.xClose();
        disk.xClose();
      }
    } finally {
      // If staging itself threw, close would commit a partial batch. The
      // package has no discard operation, so abandon that handle instead.
      if (!staging) await files.close();
    }
  }

  Future<void> acquire() async {
    try {
      await web.window.navigator.locks
          .request(name, web.LockOptions(ifAvailable: true), ((web.Lock? lock) => run(lock).toJS).toJS)
          .toDart;
    } catch (error) {
      debugPrint('Browser database unavailable: ${error.runtimeType}');
      if (!ready.isCompleted) {
        markHistory('unknown');
        ready.complete(WebWatch(warning: 'Watch history is unavailable. Playback will not be saved.'));
      }
    }
  }

  lifetime = acquire();
  return ready.future.timeout(
    const Duration(seconds: 5),
    onTimeout: () {
      // A late module or IndexedDB open must neither sync nor retain the lock.
      markHistory('unknown');
      release.complete();
      return WebWatch(warning: 'Watch history took too long to open. Playback will not be saved.');
    },
  );
}
