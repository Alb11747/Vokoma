part of 'downloads.dart';

/// The title is display metadata. Renaming it must not change consent.
class DownloadScope {
  DownloadScope._read(Json json)
    : rootId = json['rootId'] as String,
      kind = json['kind'] as String,
      title = json['title'] as String?,
      seriesKey = json['seriesKey'] as String?,
      channel = json['channel'] as String? {
    if (rootId.isEmpty ||
        (kind == 'stream'
            ? channel == null || channel!.trim().isEmpty || seriesKey != null
            : !const {'anime', 'tv', 'movie'}.contains(kind) || channel != null || (seriesKey ?? '').isEmpty)) {
      throw const FormatException('Invalid download scope');
    }
  }

  final String rootId;
  final String kind;
  final String? title;
  final String? seriesKey;
  final String? channel;

  String get label {
    final text = (channel ?? title ?? '')
        .replaceAll(RegExp(r'[\x00-\x1f\x7f-\x9f\u2028-\u202e\u2066-\u2069]'), ' ')
        .trim();
    return text.isEmpty ? (kind == 'stream' ? 'Channel' : 'Series') : text;
  }

  String get _key => jsonEncode([rootId, kind, seriesKey, channel]);
  Json get _json => {'rootId': rootId, 'kind': kind, 'title': title, 'seriesKey': seriesKey, 'channel': channel};

  Json _file(Json row) => describeFile(
    FileEntry(
      row['name'] as String,
      fileId: row['fileId'] as String,
      itemId: row['itemId'] as String,
      sizeBytes: row['sizeBytes'] as int,
      smallerCopyBytes: row['copySize'] as int?,
      series: kind == 'stream'
          ? null
          : SeriesInfo(title: label, key: seriesKey, season: row['season'] as int?, episode: row['episode'] as num),
    ),
    MediaPlace(rootId, row['folder'] as String, kind: kind),
  );
}

extension ScopedDownloads on Downloads {
  /// Called on intentional playback. A listing or a paused restore alone
  /// should never prompt or request candidates.
  Future<DownloadScope?> downloadScope(Api api, String itemId) async {
    if (_disposed || api.server != server || !_store.belongsTo(api.server, api.username)) return null;
    final anchor = _store.resolve(itemId);
    if (anchor.startsWith('file:')) return null;
    try {
      final page = await api.downloadCandidates(anchor, limit: 1);
      return _disposed ? null : DownloadScope._read(page['scope'] as Json);
    } on ApiException catch (e) {
      if (e.statusCode == 404) return null;
      rethrow;
    }
  }

  /// Reports missing estimates separately from this enqueue's native error.
  /// [eligible] lets the player withdraw a request while a page is in flight.
  /// Null means that it was withdrawn before anything was sent to Android, so
  /// it may be repeated. Once sent, its result is always returned.
  Future<({int deferred, String? error})?> prefetchScope(
    Api api,
    String itemId,
    DownloadScope scope, {
    List<Json>? listing,
    bool Function()? eligible,
  }) async {
    const empty = (deferred: 0, error: null);
    bool allowed() =>
        !_disposed &&
        (eligible?.call() ?? true) &&
        api.server == server &&
        _store.belongsTo(api.server, api.username) &&
        consent(scope) == true;
    if (!allowed()) return null;
    final anchor = _store.resolve(itemId);
    if (anchor.startsWith('file:')) return empty;
    var revision = _store.watchRevision;
    var restarted = false;
    final files = <Json>[];
    final variants = <String, Map<String, bool>>{};
    final cursors = <String>{};
    String? cursor;
    while (true) {
      final Json page;
      try {
        page = await api.downloadCandidates(anchor, cursor: cursor);
      } on ApiException catch (e) {
        if (e.statusCode == 404) return empty;
        rethrow;
      }
      if (!allowed()) return null;
      if (DownloadScope._read(page['scope'] as Json)._key != scope._key) return empty;
      // Sync can acknowledge an edit before returning the confirmed item.
      // Re-read earlier pages whose flags predate that acknowledgment. If
      // sync is still changing the window, defer until the next playback.
      if (revision != _store.watchRevision) {
        if (restarted) throw StateError('Watch state changed during download selection');
        restarted = true;
        revision = _store.watchRevision;
        files.clear();
        variants.clear();
        cursors.clear();
        cursor = null;
        continue;
      }
      for (final row in (page['candidates'] as List).cast<Json>()) {
        files.add(scope._file(row));
        final id = row['itemId'] as String;
        variants[id] = {
          id: row['watched'] as bool,
          for (final variant in (row['variants'] as List? ?? []).cast<Json>())
            variant['itemId'] as String: variant['watched'] as bool,
        };
      }
      cursor = page['nextCursor'] as String?;
      if (cursor != null && !cursors.add(cursor)) throw const FormatException('Repeated download cursor');

      final window = _select(scope, anchor, files, variants);
      if (cursor != null && !window.complete) continue;

      final selected = window.files;
      final total = selected.length;
      if (total == 0) return empty;
      final preferSmaller = scope.kind == 'stream' ? smaller : null;
      if (preferSmaller == true) {
        // A probe can open remote media before Android checks the network.
        // Use only a cached estimate for this exact file, never silently
        // substitute a full-size recording when the estimate is missing.
        // Listing estimates are provisional. Android refuses automatic
        // fallback to the original if the server cannot make the copy.
        for (final file in selected) {
          file['copySize'] ??= listing
              ?.where(
                (row) =>
                    row['rootId'] == scope.rootId &&
                    row['itemId'] == file['itemId'] &&
                    row['id'] == file['id'] &&
                    row['size'] == file['size'],
              )
              .firstOrNull?['copySize'];
        }
        selected.removeWhere((file) => (file['copySize'] as int? ?? 0) <= 0);
      }
      String? failure;
      if (selected.isNotEmpty) {
        if (!allowed()) return null;
        failure = await _command('enqueue', {'automatic': true, 'smaller': ?preferSmaller, 'files': selected});
      }
      return (deferred: total - selected.length, error: failure);
    }
  }

  _Window _select(DownloadScope scope, String anchor, List<Json> files, Map<String, Map<String, bool>> variants) {
    final stream = scope.kind == 'stream';
    final start = files.indexWhere((file) => file['itemId'] == anchor);
    if (start < 0) return (files: <Json>[], complete: false);

    final marks = _store.pendingMarks();
    final seen = <String>{};
    final existing = index().keys.toSet();
    for (final file in files) {
      final id = file['itemId'] as String;
      final provisional = WatchStore.provisionalId(file['id'] as String);
      // The endpoint offers one file per recording start. A different
      // edition may already be saved or have its own pending reset.
      for (final variant in variants[id]!.entries) {
        final local = marks[variant.key] ?? (variant.key == id ? marks[provisional] : null);
        if (local ?? variant.value) seen.add(id);
        if (existing.contains(variant.key)) existing.add(id);
      }
    }
    final history = stream ? const <WatchItem>[] : _store.seriesHistory(scope.rootId, scope.seriesKey!);
    // For current items the candidate endpoint supersedes stale synced
    // state. Retain watched history for editions that have disappeared.
    final replaced = history.where((item) => !variants.containsKey(item.itemId) && item.watched);
    Iterable<SeriesInfo> saved() sync* {
      for (final row in rows) {
        final id = itemIdOf(row);
        if ((placeOf(row) ?? (id == null ? null : _store.item(id)?.place))?.rootId != scope.rootId) continue;
        final series = (id == null ? null : _store.seriesOf(id)) ?? _savedSeries(row);
        if (series != null) yield series;
      }
    }

    return _nextWindow(
      stream ? files.sublist(start) : files,
      stream ? null : files[start]['id'] as String,
      stream ? 2 : count,
      existing,
      seen,
      replaced.map((item) => item.series).nonNulls,
      saved(),
    );
  }
}
