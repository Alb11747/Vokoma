import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:sqlite3/sqlite3.dart';

import 'watch_store.dart';

export 'watch_store.dart';

abstract final class NativeWatchStore {
  static WatchStore _configure(Database db, [(Uri, String?)? owner]) {
    // In WAL mode NORMAL keeps committed changes across app termination.
    db.execute('PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA busy_timeout=2000;');
    return WatchStore(db, owner);
  }

  /// [server] and [username] own the database. The name is null in sessions
  /// that started before it was stored.
  static WatchStore open(Directory folder, {required Uri server, required String? username}) {
    final path = '${folder.path}/${sha256.convert(utf8.encode(jsonEncode(['$server', username])))}.sqlite';
    // One connection for each file as long as the app runs. After signing out
    // the player can still write its last position.
    return _open[path] ??= () {
      folder.createSync(recursive: true);
      final db = sqlite3.open(path);
      try {
        return _configure(db, (server, username));
      } catch (_) {
        db.close();
        rethrow;
      }
    }();
  }

  /// Forgets everything when the app ends.
  static WatchStore inMemory() => _configure(sqlite3.openInMemory());

  static final _open = <String, WatchStore>{};

  /// Windows cannot delete a file that is open.
  @visibleForTesting
  static void closeAll() {
    for (final store in _open.values) {
      store.close();
    }
    _open.clear();
  }
}
