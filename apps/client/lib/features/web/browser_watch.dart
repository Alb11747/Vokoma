import 'dart:async';
import 'dart:js_interop';

import 'package:flutter/foundation.dart';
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
    try {
      if (release.isCompleted) return;
      sqlite.registerVirtualFileSystem(files, makeDefault: true);
      final db = sqlite.open('watch.sqlite');
      try {
        final store = WatchStore(db);
        await files.flush();
        if (release.isCompleted) return;
        ready.complete(
          SyncedWebWatch(
            SyncClient(api, store),
            flush: files.flush,
            release: () {
              release.complete();
              return lifetime;
            },
          ),
        );
        await release.future;
      } finally {
        db.close();
        await files.flush();
      }
    } finally {
      await files.close();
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
        ready.complete(WebWatch(warning: 'Watch history is unavailable. Playback will not be saved.'));
      }
    }
  }

  lifetime = acquire();
  return ready.future.timeout(
    const Duration(seconds: 5),
    onTimeout: () {
      // A late module or IndexedDB open must neither sync nor retain the lock.
      release.complete();
      return WebWatch(warning: 'Watch history took too long to open. Playback will not be saved.');
    },
  );
}
