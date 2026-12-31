import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:sqlite3/common.dart';
import 'package:uuid/uuid.dart';

import '../api/library.dart';
import '../features/player/tracks.dart';
import 'watch_state.dart';

/// A visible bookmark. Its item can arrive on a later page, and the item
/// can outlive the file that was playing when the bookmark was made.
class Bookmark {
  const Bookmark._(this.bookmarkId, this.itemId, this.positionMs, this.name, this.subfolder, this.item);

  factory Bookmark._read(String itemId, Map<String, dynamic> body, WatchItem? item) => Bookmark._(
    body['bookmarkId'] as String,
    itemId,
    body['positionMs'] as int,
    body['name'] as String,
    body['subfolder'] as String?,
    item,
  );

  final String bookmarkId;
  final String itemId;
  final int positionMs;
  final String name;
  final String? subfolder;
  final WatchItem? item;

  String get category => item?.isStream == true ? 'Streams' : 'Anime';

  /// Both fields must round-trip through server storage for conflict ties.
  /// Runes combine valid pairs, leaving only unpaired surrogates in this range.
  static bool isValidText(String value) => value.runes.every((rune) => rune != 0 && (rune < 0xd800 || rune > 0xdfff));

  Map<String, Object?> _body(bool deleted) => {
    'bookmarkId': bookmarkId,
    'positionMs': positionMs,
    'name': name,
    'subfolder': subfolder,
    'deleted': deleted,
  };
}

/// Changes to send, with their numbers in the database.
typedef ChangeBatch = ({List<int> ids, List<Map<String, Object?>> changes, bool more});

/// This device's copy of the watch state and the changes the server does not
/// have yet, in SQLite.
///
/// Every user of every server has a database of their own. Signing in as
/// somebody else therefore shows and sends nothing of the last user, and
/// unsent changes wait for their owner to come back.
///
/// Calls are synchronous. Browser storage must also flush to IndexedDB.
class WatchStore extends ChangeNotifier {
  WatchStore(this._db, [this._owner]) {
    final version = _db.userVersion;
    if (version > _version) throw StateError('The watch state was written by a newer version of the app');
    if (version < 1) {
      _transaction(() {
        _db
          ..execute(_schema)
          ..userVersion = 1;
      });
    }
    if (version < 2) {
      _transaction(() {
        _db
          ..execute(_bookmarkSchema)
          ..userVersion = 2;
      });
    }
    _db.execute(_seriesSchema);
  }

  static const _version = 2;

  // Keep v2 readable by the previous app. In particular it inserts item
  // rows positionally and sends every non-bookmark row in change.
  static const _seriesSchema = '''
CREATE TABLE IF NOT EXISTS item_series(item_id TEXT PRIMARY KEY, series TEXT NOT NULL) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS anime_title(
  series_key TEXT NOT NULL, season INTEGER NOT NULL, title TEXT NOT NULL, PRIMARY KEY(series_key,season)
) WITHOUT ROWID;
-- A provisional file can have parsed details but cannot authorize a series preference.
CREATE TABLE IF NOT EXISTS provisional_series(item_id TEXT PRIMARY KEY, series TEXT NOT NULL) WITHOUT ROWID;
CREATE TEMP VIEW described_item AS
  SELECT i.*,s.series,p.series AS provisional,t.title AS display_title FROM item i
  LEFT JOIN item_series s ON s.item_id=i.id
  LEFT JOIN provisional_series p ON p.item_id=i.id
  LEFT JOIN anime_title t ON i.kind='anime'
    AND t.series_key=json_extract(coalesce(s.series,p.series),'\$.key')
    AND t.season=coalesce(json_extract(coalesce(s.series,p.series),'\$.season'),-1);
CREATE TABLE IF NOT EXISTS series_pref(
  series_key TEXT PRIMARY KEY, at INTEGER NOT NULL, choice TEXT NOT NULL
) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS series_change(
  id INTEGER PRIMARY KEY AUTOINCREMENT, series_key TEXT UNIQUE NOT NULL, item_id TEXT NOT NULL,
  at INTEGER NOT NULL, choice TEXT NOT NULL, acknowledged INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS series_change_item ON series_change(item_id);
UPDATE series_change SET series_key='item:'||item_id||':'||series_key
  WHERE acknowledged=2 AND series_key NOT LIKE 'item:%';
''';

  // Never overwrite a confirmed value with a local edit. A losing write
  // can be acknowledged without the winner appearing after our cursor.
  static const _bookmarkSchema = '''
CREATE TABLE bookmark(
  bookmark_id TEXT PRIMARY KEY, item_id TEXT NOT NULL,
  at INTEGER NOT NULL, device_id TEXT NOT NULL, body TEXT NOT NULL
) WITHOUT ROWID;
CREATE INDEX bookmark_item ON bookmark(item_id);
ALTER TABLE change ADD COLUMN bookmark_id TEXT;
CREATE UNIQUE INDEX change_bookmark ON change(bookmark_id) WHERE bookmark_id IS NOT NULL;
''';

  /// `item`: as the server sent it, or a stand-in for one it has not sent yet.
  /// `change`: not sent yet. AUTOINCREMENT, so the number of a sent change is
  /// never used again for one made while the request ran.
  /// `known_file`: items of downloads that were saved without one.
  static const _schema = '''
CREATE TABLE meta(key TEXT PRIMARY KEY, value) WITHOUT ROWID;
CREATE TABLE item(
  id TEXT PRIMARY KEY, name TEXT NOT NULL, root_id TEXT, folder TEXT, kind TEXT,
  file_id TEXT, file_name TEXT, file_size INTEGER, duration INTEGER,
  position INTEGER, position_at INTEGER, watched INTEGER NOT NULL DEFAULT 0,
  marked_at INTEGER, reset_at INTEGER, ranges TEXT NOT NULL DEFAULT '[]'
) WITHOUT ROWID;
CREATE INDEX item_folder ON item(root_id, folder);
CREATE INDEX item_recent ON item(position_at);
CREATE INDEX item_file ON item(file_id);
CREATE TABLE change(
  id INTEGER PRIMARY KEY AUTOINCREMENT, type TEXT NOT NULL, item_id TEXT,
  at INTEGER NOT NULL, body TEXT NOT NULL
);
CREATE INDEX change_item ON change(item_id);
CREATE TABLE track_pref(
  root_id TEXT, folder TEXT, at INTEGER NOT NULL, choice TEXT NOT NULL,
  PRIMARY KEY(root_id, folder)
) WITHOUT ROWID;
CREATE TABLE known_file(
  file_id TEXT PRIMARY KEY, item_id TEXT NOT NULL, root_id TEXT NOT NULL,
  folder TEXT NOT NULL, kind TEXT
) WITHOUT ROWID;
''';

  /// Neighbouring played parts are one change up to this length. Longer ones
  /// would give old parts the time of the newest one.
  static const _maxRangeMs = 5 * 60 * 1000;

  final CommonDatabase _db;

  void close() => _db.close();
  final (Uri, String?)? _owner;

  bool belongsTo(Uri server, String? username) => _owner == null || _owner == (server, username);

  @visibleForTesting
  CommonDatabase get database => _db;

  /// Overridable clock for tests.
  int Function() now = () => DateTime.now().millisecondsSinceEpoch;

  bool _notifying = false;

  /// A moment later, because the player saves for the last time while Flutter
  /// removes it, and no widget can be rebuilt then.
  @override
  void notifyListeners() {
    if (_notifying) return;
    _notifying = true;
    scheduleMicrotask(() {
      _notifying = false;
      super.notifyListeners();
    });
  }

  T _transaction<T>(T Function() body) {
    _db.execute('BEGIN IMMEDIATE');
    try {
      final result = body();
      _db.execute('COMMIT');
      return result;
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  Object? _meta(String key) => _db.select('SELECT value FROM meta WHERE key=?', [key]).firstOrNull?['value'];
  void _setMeta(String key, Object? value) =>
      _db.execute('INSERT OR REPLACE INTO meta(key,value) VALUES(?,?)', [key, value]);

  // Local to this server and account. Keep the display metadata with the
  // decision so settings can list and revoke it without contacting the server.
  Map<String, dynamic>? downloadDecision(String key) {
    final raw = _meta('download:$key') as String?;
    return raw == null ? null : jsonDecode(raw) as Map<String, dynamic>;
  }

  Iterable<Map<String, dynamic>> get downloadDecisions => _db
      .select("SELECT value FROM meta WHERE key GLOB 'download:*'")
      .map((row) => jsonDecode(row['value'] as String) as Map<String, dynamic>);

  void saveDownloadDecision(String key, Map<String, dynamic>? decision) {
    if (decision == null) {
      _db.execute('DELETE FROM meta WHERE key=?', ['download:$key']);
    } else {
      _setMeta('download:$key', jsonEncode(decision));
    }
  }

  String? get titleRevision => _meta('titleRevision') as String?;

  // The snapshot is authoritative even for items no longer published by the server.
  // Never seed it from folder results, which may predate a clear.
  void _applyTitles(Map<String, dynamic> answer) {
    final revision = answer['titleRevision'] as String?;
    if (revision == titleRevision) return;
    _db.execute('DELETE FROM anime_title');
    if (revision != null) {
      for (final row in answer['animeTitles'] as List) {
        _db.execute('INSERT INTO anime_title VALUES(?,?,?)', [
          row['seriesKey'] as String,
          (row['season'] as int?) ?? -1,
          row['title'] as String,
        ]);
      }
    }
    _setMeta('titleRevision', revision);
  }

  /// The last change number seen from the server.
  int get cursor => _meta('cursor') as int? ?? 0;

  /// The server's clock minus this device's, as of the last sync.
  int get clockOffset => _meta('clockOffset') as int? ?? 0;

  /// What was played last on this device.
  String? get lastItemHere => switch (_meta('lastItem')) {
    final String id => resolve(id),
    _ => null,
  };

  // Which item a file is

  /// The id under which state is kept for a file of an unknown item. It is
  /// never sent. [learn] moves the state to the item once that is known.
  static String provisionalId(String fileId) => 'file:$fileId';
  static bool _isProvisional(String itemId) => itemId.startsWith('file:');

  /// [itemId], or the item that turned out to belong to a provisional one.
  String resolve(String itemId) => _isProvisional(itemId) ? itemOfFile(itemId.substring(5))?.itemId ?? itemId : itemId;

  /// What is known about a file without asking the server.
  ({String itemId, MediaPlace place})? itemOfFile(String fileId) {
    final row =
        _db.select('SELECT item_id,root_id,folder,kind FROM known_file WHERE file_id=?', [fileId]).firstOrNull ??
        _db.select('SELECT id AS item_id,root_id,folder,kind FROM item WHERE file_id=? AND id NOT LIKE ?', [
          fileId,
          'file:%',
        ]).firstOrNull;
    if (row == null || row['root_id'] == null) return null;
    return (
      itemId: row['item_id'] as String,
      place: MediaPlace(row['root_id'] as String, row['folder'] as String, kind: row['kind'] as String?),
    );
  }

  /// Keeps the items of [files] for good if they matter: those in [wanted],
  /// and those with state from before their item was known. The server forgets
  /// a file when an archive replaces it, a download does not.
  ///
  /// Returns whether changes can be sent now that could not before.
  bool learn(MediaPlace place, Iterable<FileEntry> files, {Set<String> wanted = const {}}) {
    var changed = false;
    var moved = false;
    _transaction(() {
      final evidence = {
        for (final row in _db.select('SELECT item_id FROM series_change WHERE acknowledged<>1')) row['item_id'],
      };
      for (final file in files) {
        if (file.itemId case final itemId?) {
          final isWanted = wanted.contains(file.fileId);
          final adopted = _adopt(file.fileId, itemId, place, wanted: isWanted);
          if (adopted || isWanted || evidence.contains(itemId)) moved |= _rememberSeries(itemId, file.series);
          moved |= adopted;
          changed |= adopted || isWanted;
        }
      }
    });
    if (changed || moved) notifyListeners();
    return moved;
  }

  /// Returns whether there was state to move.
  bool _adopt(String fileId, String itemId, MediaPlace place, {bool wanted = false}) {
    final old = provisionalId(fileId);
    final hasState = _db.select('SELECT 1 FROM item WHERE id=?', [old]).isNotEmpty;
    if (!hasState && !wanted) return false;
    _db.execute('INSERT OR REPLACE INTO known_file(file_id,item_id,root_id,folder,kind) VALUES(?,?,?,?,?)', [
      fileId,
      itemId,
      place.rootId,
      place.folder,
      place.kind,
    ]);
    if (hasState) {
      _db
        ..execute('UPDATE OR IGNORE item SET id=?,root_id=?,folder=?,kind=? WHERE id=?', [
          itemId,
          place.rootId,
          place.folder,
          place.kind,
          old,
        ])
        // Left over if the server's copy was here already.
        ..execute('DELETE FROM item WHERE id=?', [old])
        ..execute('DELETE FROM provisional_series WHERE item_id=?', [old])
        ..execute('UPDATE change SET item_id=? WHERE item_id=?', [itemId, old]);
    }
    return hasState;
  }

  // Reading

  /// The item with this device's unsent changes on top.
  WatchItem? item(String itemId) {
    final row = _db.select('SELECT * FROM described_item WHERE id=?', [resolve(itemId)]).firstOrNull;
    if (row == null) return null;
    final changes = _db.select('SELECT type,at,body FROM change WHERE item_id=? AND bookmark_id IS NULL ORDER BY id', [
      row['id'],
    ]);
    return applyChanges(_item(row, ranges: true), changes.map(_change), clockOffset: clockOffset);
  }

  /// Candidate pages have fresher watched flags than our last sync. Only
  /// locally pending edits should override those flags. A reset wins a tie.
  Map<String, bool> pendingMarks() => {
    for (final row in _db.select("""
SELECT item_id,type FROM change WHERE type IN ('markWatched','markUnwatched')
ORDER BY at, type='markUnwatched'
"""))
      row['item_id'] as String: row['type'] == 'markWatched',
  };

  /// Watched editions that may no longer appear in the candidate listing.
  List<WatchItem> seriesHistory(String rootId, String key) => _withoutRanges(
    _db.select("SELECT * FROM described_item WHERE root_id=? AND json_extract(series,'\$.key')=?", [rootId, key]),
  );

  /// The items of a folder that have any state, without their ranges.
  Map<String, WatchItem> folder(String rootId, String folder) => {
    for (final item in _withoutRanges(
      _db.select('SELECT * FROM described_item WHERE root_id=? AND folder=?', [rootId, folder]),
    ))
      item.itemId: item,
  };

  /// Reads the unsent changes once for all [rows]: lists are read again at
  /// every save.
  List<WatchItem> _withoutRanges(Iterable<Row> rows) {
    final changes = <String, List<Change>>{};
    for (final row in _db.select(
      "SELECT item_id,type,at,body FROM change WHERE bookmark_id IS NULL AND type NOT IN('range','trackPref') ORDER BY id",
    )) {
      (changes[row['item_id'] as String] ??= []).add(_change(row));
    }
    final offset = clockOffset;
    return [for (final row in rows) applyChanges(_item(row), changes[row['id']] ?? const [], clockOffset: offset)];
  }

  /// What was played most recently on any device, newest first, without ranges.
  List<WatchItem> recent() {
    // Unsent positions can be newer than the stored ones. The limit only
    // bounds the work: finished ones are skipped to find something to continue.
    final rows = _db.select('''
SELECT * FROM described_item WHERE id IN (
  SELECT id FROM (SELECT id FROM item WHERE position_at IS NOT NULL AND kind='stream' ORDER BY position_at DESC LIMIT 50)
  UNION SELECT id FROM (SELECT id FROM item WHERE position_at IS NOT NULL AND kind<>'stream' ORDER BY position_at DESC LIMIT 50)
  UNION SELECT item_id FROM change WHERE type='position')''');
    return _withoutRanges(rows).where((i) => i.position != null).toList()
      ..sort((a, b) => b.position!.at.compareTo(a.position!.at));
  }

  static WatchItem _item(Row row, {bool ranges = false}) {
    final fileId = row['file_id'] as String?, rootId = row['root_id'] as String?;
    final id = row['id'] as String;
    final series = _series(row['series']);
    return WatchItem(
      series: series,
      provisionalSeries: _series(row['provisional']),
      displayTitle: row['display_title'] as String?,
      itemId: id,
      name: row['name'] as String,
      place: rootId == null ? null : MediaPlace(rootId, row['folder'] as String, kind: row['kind'] as String?),
      file: fileId == null
          ? null
          : FileEntry(
              row['file_name'] as String,
              fileId: fileId,
              series: series,
              sizeBytes: row['file_size'] as int,
              itemId: _isProvisional(id) ? null : id,
            ),
      durationMs: row['duration'] as int?,
      position: row['position_at'] == null ? null : (ms: row['position'] as int, at: row['position_at'] as int),
      watched: row['watched'] == 1,
      markedWatchedAt: row['marked_at'] as int?,
      markedUnwatchedAt: row['reset_at'] as int?,
      ranges: !ranges
          ? const []
          : [
              for (final r in jsonDecode(row['ranges'] as String) as List)
                WatchRange.fromJson(r as Map<String, dynamic>),
            ],
    );
  }

  static Change _change(Row row) {
    final at = row['at'] as int;
    final body = jsonDecode(row['body'] as String) as Map<String, dynamic>;
    return switch (row['type']) {
      'position' => PositionChange(at, body['positionMs'] as int, body['durationMs'] as int?),
      'range' => RangeChange(
        at,
        RangeKind.values.byName(body['kind'] as String),
        body['startMs'] as int,
        body['endMs'] as int,
      ),
      'markWatched' => MarkChange(at, watched: true),
      'markUnwatched' => MarkChange(at, watched: false),
      final type => throw StateError('Unknown change $type'),
    };
  }

  static SeriesInfo? _series(Object? value) =>
      value == null ? null : SeriesInfo.fromJson(jsonDecode(value as String) as Map<String, dynamic>);

  SeriesInfo? seriesOf(String itemId) =>
      _series(_db.select('SELECT series FROM item_series WHERE item_id=?', [resolve(itemId)]).firstOrNull?['series']);

  // A parser upgrade can move a pending edit to a different series. Only
  // its evidence item can authorize that move. Allocate a fresh batch id
  // so a reply for the old key cannot acknowledge the replacement.
  bool _rememberSeries(String id, SeriesInfo? series) {
    if (series == null || _isProvisional(id)) return false;
    _db.execute('INSERT OR REPLACE INTO item_series VALUES(?,?)', [id, jsonEncode(series)]);
    final key = series.key;
    if (key == null || !_validKey.hasMatch(key)) return false;
    final old = _db.select('SELECT * FROM series_change WHERE item_id=? AND series_key<>? AND acknowledged<>1', [
      id,
      key,
    ]).firstOrNull;
    // Replaying the rejected descriptor is not new evidence.
    if (old == null || old['series_key'] == 'item:$id:$key') return false;
    _db.execute('DELETE FROM series_change WHERE id=?', [old['id']]);
    // Two old keys may converge. Keep the most recent user choice.
    final existing = _db.select('SELECT id,at FROM series_change WHERE series_key=?', [key]).firstOrNull;
    if (existing != null &&
        ((existing['at'] as int) > (old['at'] as int) ||
            (existing['at'] == old['at'] && (existing['id'] as int) > (old['id'] as int)))) {
      return false;
    }
    _db.execute('INSERT OR REPLACE INTO series_change(series_key,item_id,at,choice) VALUES(?,?,?,?)', [
      key,
      id,
      old['at'],
      old['choice'],
    ]);
    return true;
  }

  static final _validKey = RegExp(r'^[A-Za-z0-9_-]{43}$');

  String? _seriesKey(String? itemId) {
    if (itemId == null) return null;
    final id = resolve(itemId);
    // A rejected membership belongs only to this item. Its local key is
    // outside the server alphabet and cannot mask another edition's choice.
    final deferred = _db.select('SELECT series_key FROM series_change WHERE item_id=? AND acknowledged=2', [id]);
    if (deferred.isNotEmpty) return deferred.first['series_key'] as String;
    final key = seriesOf(id)?.key;
    return key != null && _validKey.hasMatch(key) ? key : null;
  }

  TrackPreference? _seriesTracks(String key) {
    final row = _db
        .select(
          '''
SELECT choice FROM series_change WHERE series_key=?
UNION ALL SELECT choice FROM series_pref WHERE series_key=? LIMIT 1
''',
          [key, key],
        )
        .firstOrNull;
    if (row != null) return TrackPreference.fromJson(jsonDecode(row['choice'] as String) as Map<String, dynamic>);
    return null;
  }

  /// Apply a manual edit to the latest explicit choices for this scope.
  void editTracks(MediaPlace place, String itemId, void Function(TrackPreference) edit) {
    final key = _seriesKey(itemId);
    final explicit = key == null ? tracks(place.rootId, place.folder) : _seriesTracks(key) ?? TrackPreference();
    edit(explicit);
    saveTracks(place.rootId, place.folder, explicit, itemId: itemId);
  }

  /// A folder choice is only a fallback. Reading it never creates a series preference.
  TrackPreference tracks(String rootId, String folder, {String? itemId}) {
    if (_seriesKey(itemId) case final key?) {
      if (_seriesTracks(key) case final choice?) return choice;
    }
    final stored = _db.select('SELECT at,choice FROM track_pref WHERE root_id=? AND folder=?', [
      rootId,
      folder,
    ]).firstOrNull;
    final unsent = _unsentTracks(rootId, folder);
    if (unsent != null && (stored == null || unsent.at + clockOffset >= (stored['at'] as int))) {
      return TrackPreference.fromJson(unsent.choice);
    }
    if (stored == null) return TrackPreference();
    return TrackPreference.fromJson(jsonDecode(stored['choice'] as String) as Map<String, dynamic>);
  }

  ({int id, int at, Map<String, dynamic> choice})? _unsentTracks(String rootId, String folder) {
    for (final row in _db.select("SELECT id,at,body FROM change WHERE type='trackPref' ORDER BY id DESC")) {
      final body = jsonDecode(row['body'] as String) as Map<String, dynamic>;
      if (body['rootId'] == rootId && body['folder'] == folder) {
        return (id: row['id'] as int, at: row['at'] as int, choice: body['choice'] as Map<String, dynamic>);
      }
    }
    return null;
  }

  // Changes made on this device

  void _add(String type, String? itemId, Map<String, Object?> body) =>
      _db.execute('INSERT INTO change(type,item_id,at,body) VALUES(?,?,?,?)', [type, itemId, now(), jsonEncode(body)]);

  /// Makes a stand-in for an item the server has not sent, so that it can be
  /// shown and continued without a connection.
  void remember(String itemId, FileEntry file, MediaPlace? place) => _transaction(() {
    final id = resolve(itemId);
    if (_isProvisional(id) && file.series != null) {
      _db.execute('INSERT OR REPLACE INTO provisional_series VALUES(?,?)', [id, jsonEncode(file.series)]);
    } else {
      _rememberSeries(id, file.series);
    }
    final dot = file.name.lastIndexOf('.');
    _db.execute(
      'INSERT OR IGNORE INTO item(id,name,root_id,folder,kind,file_id,file_name,file_size,duration) VALUES(?,?,?,?,?,?,?,?,?)',
      [
        id,
        dot > 0 ? file.name.substring(0, dot) : file.name,
        place?.rootId,
        place?.folder,
        place?.kind,
        file.fileId,
        file.name,
        file.sizeBytes,
        file.duration?.inMilliseconds,
      ],
    );
  });

  /// Saves where the user is and what was seen since the last call, together.
  /// The engine can report times just below 0, which the server refuses.
  ///
  /// [duration] is not trusted when it is shorter than the known one or than
  /// [position]. When the end of a `.ts` cannot be read, the engine takes a
  /// few seconds for a recording of hours, and the server would call that
  /// recording watched. At the end the position may be a little past the
  /// duration, though: without one the server never calls a video watched.
  void saveProgress(
    String itemId, {
    required Duration position,
    required Duration duration,
    List<({int startMs, int endMs, RangeKind kind})> seen = const [],
  }) => saveBroadcastProgress(itemId, position: position, duration: duration, seenByItem: {itemId: seen});

  /// Saves one resume point and all ranges since the last save atomically.
  /// [position] and [duration] are local to the active part [itemId]. Each
  /// range is local to its owner, which may have no resume point of its own.
  void saveBroadcastProgress(
    String itemId, {
    required Duration position,
    required Duration duration,
    required Map<String, List<({int startMs, int endMs, RangeKind kind})>> seenByItem,
  }) {
    _transaction(() {
      final id = resolve(itemId);
      final known = _db.select('SELECT duration FROM item WHERE id=?', [id]).firstOrNull?['duration'] as int? ?? 0;
      final durationMs = max(known, duration.inMilliseconds);
      // A new number each time: the old one may be on its way to the server.
      _db.execute("DELETE FROM change WHERE item_id=? AND type='position'", [id]);
      _add('position', id, {
        'positionMs': max(0, position.inMilliseconds),
        'durationMs': durationMs > 0 && durationMs + 5000 >= position.inMilliseconds ? durationMs : null,
      });
      for (final entry in seenByItem.entries) {
        final owner = entry.key == itemId ? id : resolve(entry.key);
        for (final range in entry.value) {
          _addRange(owner, range.kind, range.startMs, range.endMs);
        }
      }
      _setMeta('lastItem', id);
    });
    notifyListeners();
  }

  void _addRange(String id, RangeKind kind, int startMs, int endMs) {
    startMs = max(0, startMs);
    if (endMs <= startMs) return;
    final last = _db.select(
      "SELECT id,type,at,body FROM change WHERE item_id=? AND type IN('range','markUnwatched') ORDER BY id DESC LIMIT 1",
      [id],
    ).firstOrNull;
    // Joined to a range from before "mark unwatched", the new time would
    // bring that one back.
    if (last != null && last['type'] == 'range') {
      final body = jsonDecode(last['body'] as String) as Map<String, dynamic>;
      if (body['kind'] == kind.name &&
          body['endMs'] == startMs &&
          endMs - (body['startMs'] as int) <= _maxRangeMs &&
          (now() - (last['at'] as int)).abs() < 60000) {
        _db.execute('DELETE FROM change WHERE id=?', [last['id']]);
        startMs = body['startMs'] as int;
      }
    }
    _add('range', id, {'kind': kind.name, 'startMs': startMs, 'endMs': endMs});
  }

  /// Marks an item by hand. Call [remember] first.
  void mark(String itemId, {required bool watched}) {
    _add(watched ? 'markWatched' : 'markUnwatched', resolve(itemId), const {});
    notifyListeners();
  }

  void saveTracks(String rootId, String folder, TrackPreference choice, {String? itemId}) => _transaction(() {
    if (_seriesKey(itemId) case final key?) {
      _db.execute('INSERT OR REPLACE INTO series_change(series_key,item_id,at,choice,acknowledged) VALUES(?,?,?,?,?)', [
        key,
        resolve(itemId!),
        now(),
        jsonEncode(choice),
        key.startsWith('item:') ? 2 : 0,
      ]);
      return;
    }
    if (_unsentTracks(rootId, folder) case final old?) _db.execute('DELETE FROM change WHERE id=?', [old.id]);
    _add('trackPref', null, {'rootId': rootId, 'folder': folder, 'choice': choice.toJson()});
  });

  // Bookmarks

  List<Bookmark> bookmarks({String? itemId}) => _bookmarks(itemId: itemId == null ? null : resolve(itemId));

  List<Bookmark> _bookmarks({String? itemId, String? bookmarkId}) {
    final filter = itemId != null
        ? 'item_id=?'
        : bookmarkId != null
        ? 'bookmark_id=?'
        : '1';
    final args = [?itemId, ?bookmarkId];
    final visible = <Bookmark>[];
    // Read the item at display time. A later page or a newly adopted
    // provisional file can change the category without a bookmark write.
    final rows = _db.select(
      '''
WITH visible AS (
  SELECT bookmark_id,item_id,body FROM bookmark b WHERE $filter
    AND NOT EXISTS(SELECT 1 FROM change c WHERE c.bookmark_id=b.bookmark_id)
  UNION ALL
  SELECT bookmark_id,item_id,body FROM change c WHERE bookmark_id IS NOT NULL AND $filter
    -- An edit queued before we learned of a deletion cannot undo it locally.
    -- Only show it again if the server confirms a newer live version.
    AND NOT EXISTS(SELECT 1 FROM bookmark b WHERE b.bookmark_id=c.bookmark_id AND json_extract(b.body,'\$.deleted'))
)
SELECT v.*,i.* FROM visible v LEFT JOIN described_item i ON i.id=v.item_id
''',
      [...args, ...args],
    );
    // Apply pending watch changes once per item, even with many markers.
    final itemRows = {
      for (final row in rows)
        if (row['id'] != null) row['id']: row,
    };
    final items = {for (final item in _withoutRanges(itemRows.values)) item.itemId: item};
    for (final row in rows) {
      final body = jsonDecode(row['body'] as String) as Map<String, dynamic>;
      if (body['deleted'] as bool) continue;
      visible.add(Bookmark._read(row['item_id'] as String, body, items[row['item_id']]));
    }
    return visible..sort((a, b) {
      final byTime = a.positionMs.compareTo(b.positionMs);
      return byTime != 0 ? byTime : a.bookmarkId.compareTo(b.bookmarkId);
    });
  }

  Bookmark addBookmark(String itemId, {required int positionMs, String name = '', String? subfolder}) {
    final id = resolve(itemId);
    final bookmark = Bookmark._(const Uuid().v4(), id, positionMs, name, subfolder, item(id));
    _queueBookmark(bookmark);
    return bookmark;
  }

  void editBookmark(String bookmarkId, {required int positionMs, required String name, required String? subfolder}) {
    final old = _bookmarks(bookmarkId: bookmarkId).firstOrNull;
    if (old == null) return;
    _queueBookmark(Bookmark._(bookmarkId, old.itemId, positionMs, name, subfolder, old.item));
  }

  void deleteBookmark(String bookmarkId) {
    final old = _bookmarks(bookmarkId: bookmarkId).firstOrNull;
    if (old != null) _queueBookmark(old, deleted: true);
  }

  void _queueBookmark(Bookmark bookmark, {bool deleted = false}) {
    RangeError.checkValueInInterval(bookmark.positionMs, 0, 9007199254740991, 'positionMs');
    RangeError.checkValueInInterval(bookmark.name.length, 0, 256, 'name.length');
    if (!Bookmark.isValidText(bookmark.name)) throw ArgumentError('Invalid bookmark name');
    if (bookmark.subfolder case final folder?) {
      if (!Bookmark.isValidText(folder)) throw ArgumentError('Invalid bookmark subfolder');
      RangeError.checkValueInInterval(folder.length, 1, 128, 'subfolder.length');
    }
    // REPLACE allocates a fresh outbox number even during an in-flight sync.
    _db.execute("INSERT OR REPLACE INTO change(type,item_id,at,body,bookmark_id) VALUES('bookmark',?,?,?,?)", [
      bookmark.itemId,
      now(),
      jsonEncode(bookmark._body(deleted)),
      bookmark.bookmarkId,
    ]);
    notifyListeners();
  }

  // The server compares JavaScript strings (UTF-16), not SQLite's UTF-8
  // byte order. Keep tombstones to reject older pages during a backfill.
  void _confirmBookmark(Map<String, dynamic> json) {
    // Decode before committing the cursor so a malformed page can be retried.
    final bookmark = Bookmark._read(json['itemId'] as String, json, null);
    final id = bookmark.bookmarkId;
    final body = bookmark._body(json['deleted'] as bool);
    final at = json['at'] as int;
    final device = json['deviceId'] as String;
    final old = _db.select('SELECT * FROM bookmark WHERE bookmark_id=?', [id]).firstOrNull;
    if (old != null) {
      var order = at.compareTo(old['at'] as int);
      if (order == 0) order = device.compareTo(old['device_id'] as String);
      if (order == 0) {
        String rank(Map<String, dynamic> b) => jsonEncode([b['deleted'], b['positionMs'], b['name'], b['subfolder']]);
        order = rank(json).compareTo(rank(jsonDecode(old['body'] as String) as Map<String, dynamic>));
      }
      if (order <= 0) return;
    }
    _db.execute('INSERT OR REPLACE INTO bookmark VALUES(?,?,?,?,?)', [
      id,
      bookmark.itemId,
      at,
      device,
      jsonEncode(body),
    ]);
  }

  // Exchange with the server

  // Provisional ids mean nothing to the server.
  bool get _bookmarkSupport => _meta('bookmarkSupport') == 1;
  // A downgraded app can advance the shared cursor without reading series.
  bool get _seriesSupport => _meta('seriesSupport') == 1 && _meta('seriesCursor') == cursor;
  static const _knownItem = "(item_id IS NULL OR item_id NOT LIKE 'file:%')";
  String get _sendable =>
      _bookmarkSupport ? "$_knownItem AND type <> 'bookmarkAck'" : '$_knownItem AND bookmark_id IS NULL';

  /// Leaving a session also strands edits awaiting file identity or support.
  /// Keep this separate from the retry predicate to avoid futile sync loops.
  bool get hasLocalEdits =>
      _db.select("SELECT 1 FROM change WHERE type <> 'bookmarkAck' LIMIT 1").isNotEmpty ||
      _db.select('SELECT 1 FROM series_change WHERE acknowledged<>1 LIMIT 1').isNotEmpty;

  // Retry a failed first capability probe, and finish fetching a paged
  // acknowledgement even if there is nothing left to upload.
  bool get hasUnsent {
    final filter = _meta('bookmarkSupport') == 0 ? 'AND bookmark_id IS NULL' : '';
    return _db.select('SELECT 1 FROM change WHERE $_knownItem $filter LIMIT 1').isNotEmpty ||
        (_meta('seriesSupport') != 0 &&
            _db.select('SELECT 1 FROM series_change WHERE acknowledged<>2 LIMIT 1').isNotEmpty);
  }

  // Negative batch ids distinguish the independent AUTOINCREMENT sequences.
  Iterable<Row> _outbox(int limit) sync* {
    yield* _db.select('SELECT * FROM change WHERE $_sendable ORDER BY id LIMIT ?', [limit]);
    if (_seriesSupport && _meta('refreshSeries') != 1) {
      yield* _db.select(
        '''SELECT -id AS id,'seriesTrackPref' AS type,item_id,at,
        json_object('seriesKey',series_key,'choice',json(choice)) AS body
        FROM series_change WHERE acknowledged=0 ORDER BY series_change.id LIMIT ?''',
        [limit],
      );
    }
  }

  /// Unsent changes within the limits of one request.
  ChangeBatch unsent({int maxCount = 10000, int maxBytes = 900 * 1024}) {
    final ids = <int>[];
    final changes = <Map<String, Object?>>[];
    var bytes = 0;
    for (final row in _outbox(maxCount + 1)) {
      final change = {
        'type': row['type'],
        'at': row['at'],
        'itemId': ?row['item_id'],
        ...jsonDecode(row['body'] as String) as Map<String, dynamic>,
      };
      bytes += utf8.encode(jsonEncode(change)).length + 1;
      if (ids.length == maxCount || (ids.isNotEmpty && bytes > maxBytes)) {
        return (ids: ids, changes: changes, more: true);
      }
      ids.add(row['id'] as int);
      changes.add(change);
    }
    return (ids: ids, changes: changes, more: false);
  }

  // Unlike the server cursor this also advances for acknowledgments whose
  // confirmed items may still be on a later sync page.
  int _watchRevision = 0;
  int get watchRevision => _watchRevision;

  /// Acknowledge supported changes by outbox number so edits made during
  /// the request stay queued. True means sync needs another request for a
  /// backfill or for changes that are now ready to send.
  bool apply(Map<String, dynamic> answer, {required List<int> sent, required int clockOffset}) {
    var moved = false;
    _transaction(() {
      _applyTitles(answer);
      final bookmarks = answer['bookmarks'] as List?;
      final supported = bookmarks != null;
      final seriesPrefs = answer['seriesTrackPrefs'] as List?;
      final seriesUpgrade = seriesPrefs != null && !_seriesSupport;
      final upgraded = (supported && !_bookmarkSupport) || seriesUpgrade;
      final refreshing = seriesUpgrade || _meta('refreshSeries') == 1;
      final backfill = upgraded && cursor != 0;
      final paging = backfill || answer['more'] == true;
      // A pre-bookmark server ignores unknown changes individually. If it
      // replaced a newer server mid-request, only acknowledge watch state.
      final delete = _db.prepare(
        supported && !paging
            ? 'DELETE FROM change WHERE id=?'
            : 'DELETE FROM change WHERE id=? AND bookmark_id IS NULL',
      );
      // Keep the overlay through pagination. Otherwise an accepted delete
      // could briefly revive its old value before the tombstone arrives.
      final acknowledge = supported && paging
          ? _db.prepare("UPDATE change SET type='bookmarkAck' WHERE id=? AND bookmark_id IS NOT NULL")
          : null;
      try {
        final ignored = {for (final entry in answer['ignored'] as List? ?? const []) entry['index'] as int};
        for (final (index, id) in sent.indexed) {
          if (id < 0) {
            // 0 queued, 1 accepted pending final page, 2 deferred by item.
            if (seriesPrefs != null) {
              if (ignored.contains(index)) {
                _db.execute(
                  "UPDATE series_change SET acknowledged=2,series_key='item:'||item_id||':'||series_key WHERE id=? AND acknowledged=0",
                  [-id],
                );
              } else {
                _db.execute('UPDATE series_change SET acknowledged=1 WHERE id=?', [-id]);
              }
            }
            continue;
          }
          delete.execute([id]);
          acknowledge?.execute([id]);
        }
      } finally {
        delete.close();
        acknowledge?.close();
      }
      if (supported) {
        for (final json in bookmarks) {
          _confirmBookmark(json as Map<String, dynamic>);
        }
        if (!paging) _db.execute("DELETE FROM change WHERE type='bookmarkAck'");
      }
      if (seriesPrefs != null) {
        for (final pref in seriesPrefs.cast<Map<String, dynamic>>()) {
          final choice = TrackPreference.fromJson(pref['choice'] as Map<String, dynamic>);
          _db.execute(
            '''INSERT INTO series_pref VALUES(?,?,?)
            ON CONFLICT(series_key) DO UPDATE SET at=excluded.at,choice=excluded.choice
            WHERE excluded.at >= series_pref.at''',
            [pref['seriesKey'] as String, (pref['at'] as num).round(), jsonEncode(choice)],
          );
        }
        if (!paging) _db.execute('DELETE FROM series_change WHERE acknowledged=1');
      }
      // Wait through the whole upgrade backfill before sending edits made
      // against older listings. Persist the hold across process restarts.
      _setMeta('refreshSeries', refreshing && paging ? 1 : 0);
      _setMeta('seriesSupport', seriesPrefs == null ? 0 : 1);
      // Persist the capability and cursor in the same transaction, so a
      // restart resumes the backfill instead of skipping it or starting over.
      _setMeta('bookmarkSupport', supported ? 1 : 0);
      moved = backfill || ((upgraded || (refreshing && !paging)) && hasUnsent);
      for (final json in answer['items'] as List) {
        final item = WatchItem.fromJson(json as Map<String, dynamic>);
        moved |= _rememberSeries(item.itemId, item.series);
        final file = item.file;
        if (file != null) moved |= _adopt(file.fileId, item.itemId, item.place!);
        _db.execute('INSERT OR REPLACE INTO item VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)', [
          item.itemId,
          item.name,
          item.place!.rootId,
          item.place!.folder,
          item.place!.kind,
          file?.fileId,
          file?.name,
          file?.sizeBytes,
          item.durationMs,
          item.position?.ms,
          item.position?.at,
          item.watched ? 1 : 0,
          item.markedWatchedAt,
          item.markedUnwatchedAt,
          jsonEncode(item.ranges),
        ]);
      }
      for (final pref in answer['trackPrefs'] as List) {
        _db.execute('INSERT OR REPLACE INTO track_pref(root_id,folder,at,choice) VALUES(?,?,?,?)', [
          pref['rootId'],
          pref['folder'],
          (pref['at'] as num).round(),
          jsonEncode(pref['choice']),
        ]);
      }
      _setMeta('cursor', backfill ? 0 : (answer['cursor'] as num).round());
      _setMeta('seriesCursor', cursor);
      _setMeta('clockOffset', clockOffset);
    });
    if (sent.isNotEmpty || (answer['items'] as List).isNotEmpty) _watchRevision++;
    notifyListeners();
    return moved;
  }
}
