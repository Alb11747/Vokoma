import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../api/api.dart';
import '../../api/token_store.dart';
import '../../sync/sync_client.dart';
import '../../sync/watch_state.dart';
import '../../sync/watch_store.dart';
import '../../updates/update_service.dart';
import '../player/broadcast.dart';
import '../player/broadcast_api.dart';
import '../player/broadcast_session.dart';
import '../player/player_screen.dart';
import '../player/player_settings.dart';

part 'scoped_downloads.dart';

typedef Json = Map<String, dynamic>;

/// What a download keeps about its file. The item and the folder are stored
/// too, because the server forgets the file when an archive replaces it.
Json describeFile(FileEntry file, MediaPlace place) => {
  'id': file.fileId,
  'name': file.name,
  'size': file.sizeBytes,
  'itemId': ?file.itemId,
  'rootId': place.rootId,
  'folder': place.folder,
  'kind': ?place.kind,
  'copySize': ?file.smallerCopyBytes,
  'series': ?file.series?.toJson(),
};

SeriesInfo? _savedSeries(Json row) => row['series'] == null ? null : SeriesInfo.fromJson(row['series'] as Json);

FileEntry asFile(Json row, {SeriesInfo? series}) => FileEntry(
  row['name'],
  fileId: row['id'],
  sizeBytes: row['size'],
  itemId: row['itemId'],
  series: series ?? _savedSeries(row),
);

/// The key of a folder's auto-download setting.
String folderKey(MediaPlace place) => jsonEncode([place.rootId, place.folder]);

typedef _Episode = ({int season, num number});

_Episode? _episode(Json? series) {
  if (series == null || series['special'] != null || series['episode'] is! num) return null;
  final season = series['season'] as int? ?? 1;
  return season > 0 ? (season: season, number: series['episode'] as num) : null;
}

int _compareEpisodes(_Episode a, _Episode b) =>
    a.season == b.season ? a.number.compareTo(b.number) : a.season.compareTo(b.season);

/// Only the opted-in folder's cached listing participates, even offline.
/// Both sets can contain file and item ids, including those of other variants.
List<Json> nextFiles(
  List<Json> folder,
  String? after,
  int count,
  Set<String> existing, {
  Set<String> watched = const {},
  Iterable<SeriesInfo> watchedSeries = const [],
  Iterable<SeriesInfo> existingSeries = const [],
}) {
  return _nextWindow(folder, after, count, existing, watched, watchedSeries, existingSeries).files;
}

typedef _Window = ({List<Json> files, bool complete});

_Window _nextWindow(
  List<Json> folder,
  String? after,
  int count,
  Set<String> existing,
  Set<String> watched,
  Iterable<SeriesInfo> watchedSeries,
  Iterable<SeriesInfo> existingSeries,
) {
  const empty = (files: <Json>[], complete: false);
  final index = after == null ? -1 : folder.indexWhere((e) => e['id'] == after);
  if (after != null && (index < 0 || folder.lastIndexWhere((e) => e['id'] == after) != index)) return empty;
  bool matches(Json row, Set<String> ids) => ids.contains(row['id']) || ids.contains(row['itemId']);

  // Count saved groups too. On paged results the last group can still
  // acquire a watched or saved variant until a different group follows it.
  _Window window<T>(Map<T, List<Json>> groups, Iterable<T> order, {Set<T>? seen, Set<T>? saved}) {
    final files = <Json>[];
    var slots = 0;
    for (final id in order) {
      if (slots >= count) return (files: files, complete: true);
      final variants = groups[id]!;
      if (seen?.contains(id) == true || variants.any((row) => matches(row, watched))) continue;
      slots++;
      if (saved?.contains(id) != true && !variants.any((row) => matches(row, existing))) files.add(variants.first);
    }
    // Each stream candidate already carries every same-start variant.
    return (files: files, complete: slots >= count && folder.firstOrNull?['kind'] == 'stream');
  }

  if (folder.any((row) => row['series'] != null) && folder.first['kind'] != 'stream') {
    // A new opt-in can start from the beginning only with an unambiguous series.
    final anchor = index < 0 ? null : folder[index];
    final start = anchor == null ? null : _episode(anchor['series']);
    if (anchor != null && start == null) return empty;
    var key = anchor?['series']?['key'] as String?;
    if (anchor != null && (key == null || key.isEmpty)) return empty;

    final episodes = <_Episode, List<Json>>{};
    for (final row in folder) {
      final episode = _episode(row['series']);
      if (episode == null) continue;
      final candidate = row['series']['key'] as String?;
      if (anchor == null) {
        key ??= candidate;
        if (candidate == null || candidate.isEmpty || candidate != key) return empty;
      }
      if (candidate != key) continue;
      if (start != null && _compareEpisodes(episode, start) <= 0) continue;
      (episodes[episode] ??= []).add(row);
    }
    // Replacement files can change both ids. Only compare episode numbers
    // within the selected series and the scope that supplied the history.
    Set<_Episode> known(Iterable<SeriesInfo> history) => {
      for (final series in history)
        if (series.key == key) ?_episode(series.toJson()),
    };
    final order = episodes.keys.toList()..sort(_compareEpisodes);
    return window(episodes, order, seen: known(watchedSeries), saved: known(existingSeries));
  }

  // Streams and old listings keep the server's natural order.
  final items = <String, List<Json>>{};
  final current = index < 0 ? null : folder[index]['itemId'];
  for (final row in folder.skip(index + 1)) {
    if (current != null && row['itemId'] == current) continue;
    (items[row['itemId'] ?? row['id']] ??= []).add(row);
  }
  return window(items, items.keys);
}

/// The images for the seek bar that were saved with a download.
File? previewFile(Json? row) => row?['previewPath'] == null ? null : File(row!['previewPath']);

/// What a smaller copy is waiting for, as far as this device knows.
String describePreparation(Json row, {required bool wifiOnly, DateTime? now}) {
  final server = row['server'] as Json?;
  final asked = row['askedAt'] == null ? null : DateTime.fromMillisecondsSinceEpoch(row['askedAt']);
  final age = asked == null ? Duration.zero : (now ?? DateTime.now()).difference(asked);
  final what = switch (server) {
    null => wifiOnly ? 'Waiting for Wi-Fi to ask the server' : 'Waiting to ask the server',
    {'state': 'running', 'remainingSeconds': final int seconds} =>
      'Preparing on the server, ${_about(Duration(seconds: seconds) - age)}',
    {'state': 'running'} => 'Preparing on the server',
    {'waitingFor': 'recording'} => 'The server waits until the recording is finished',
    {'waitingFor': 'copies'} => 'The server waits for space; other copies must be downloaded first',
    {'waitingFor': 'encoder'} => 'The server cannot make smaller copies now. It is asked again.',
    {'waitingFor': 'disk'} => 'The server waits for space on its disk',
    {'state': 'queued', 'ahead': final int ahead} when ahead > 0 =>
      ahead == 1 ? 'Waiting for another copy on the server' : 'Waiting for $ahead other copies on the server',
    {'state': 'ready'} => 'Ready on the server',
    _ => 'Waiting on the server',
  };
  return [
    what,
    if (row['unreachable'] == true) 'The server could not be reached',
    if (asked != null && age >= const Duration(minutes: 2)) 'Last asked ${_ago(age)}',
  ].join('\n');
}

String _about(Duration left) {
  if (left < const Duration(minutes: 2)) return 'almost done';
  // In steps that match how well this can be known.
  if (left < const Duration(minutes: 55)) return 'about ${(left.inMinutes / 5).ceil() * 5} min left';
  final halves = (left.inMinutes / 30).round();
  return 'about ${halves ~/ 2}${halves.isOdd ? '.5' : ''} h left';
}

String _ago(Duration age) => age < const Duration(hours: 1)
    ? '${age.inMinutes} min ago'
    : age < const Duration(days: 1)
    ? '${age.inHours} h ago'
    : '${age.inDays} d ago';

Uri? playbackFile(Json? row) {
  if (row == null || row['status'] != 'completed') return null;
  return Uri.file(row['path']);
}

/// A queued replacement must not hide an older playable copy of this item.
Json? preferredDownload(Map<String, Json> index, String? fileId, String? itemId) {
  final exact = index[fileId];
  final item = index[itemId];
  if (exact?['status'] == 'completed') return exact;
  if (item?['status'] == 'completed') return item;
  return exact ?? item;
}

class Downloads extends ChangeNotifier {
  Downloads(this.server, this._store);

  final Uri server;
  final WatchStore _store;
  Json state = {};
  bool _disposed = false;
  Timer? _timer;
  int _ticks = 0;
  String? error;
  bool snapshotAvailable = false;
  List<Json> get rows => (state['items'] as List? ?? []).cast<Json>();
  Json get folders => state['folders'] ?? <String, dynamic>{};
  int get count => state['count'] ?? 3;
  bool get wifi => state['wifi'] ?? true;

  /// Whether smaller copies were chosen last, which also counts for automatic
  /// downloads.
  bool get smaller => state['smaller'] ?? true;

  /// Null for a download of an older version until [WatchStore.learn] has seen
  /// its folder.
  String? itemIdOf(Json row) => row['itemId'] ?? _store.itemOfFile(row['id'])?.itemId;

  /// A saved copy can predate series metadata or refer to a replaced file.
  /// Prefer the current listing, then the synced item, then the saved row.
  FileEntry playbackEntry(Json row, {FileEntry? current}) {
    final id = itemIdOf(row) ?? current?.itemId;
    return asFile({
      ...row,
      'itemId': id,
      'size': row['original'] ?? row['size'],
    }, series: current?.series ?? (id == null ? null : _store.seriesOf(id)));
  }

  MediaPlace? placeOf(Json row) {
    if (row['rootId'] case final String rootId) return MediaPlace(rootId, row['folder'], kind: row['kind']);
    if (_store.itemOfFile(row['id'])?.place case final place?) return place;
    for (final MapEntry(:key, :value) in folders.entries) {
      if ((value as List).any((e) => e['id'] == row['id'])) {
        final [String rootId, String folder] = (jsonDecode(key) as List).cast<String>();
        return MediaPlace(rootId, folder);
      }
    }
    return null;
  }

  /// Files whose item is not known.
  Set<String> get unidentified => {
    for (final row in rows)
      if (itemIdOf(row) == null) row['id'] as String,
  };

  /// Downloads by the ids of their files and items. After an archive replaced
  /// a recording, only the item still leads to the copy on the phone.
  Map<String, Json> index() {
    final result = <String, Json>{};
    for (final row in rows) {
      result[row['id']] = row;
      final itemId = itemIdOf(row);
      if (itemId != null && result[itemId]?['status'] != 'completed') result[itemId] = row;
    }
    return result;
  }

  Json? find(FileEntry file) => preferredDownload(index(), file.fileId, file.itemId);

  /// For a smaller copy or for preview images.
  static bool _waitsForServer(Json row) =>
      row['status'] == 'preparing' ||
      row['previewsDone'] != true && ['queued', 'active', 'completed'].contains(row['status']);

  Future<void> start() async {
    await command('start');
    if (_disposed) return;
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      final visible = WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
      // Someone may be looking, so ask the server more often than the
      // background job does, which 'ask' wakes.
      if (visible && ++_ticks % 30 == 0 && rows.any(_waitsForServer)) {
        unawaited(command('ask'));
      } else if (rows.any((e) => ['queued', 'active', 'preparing'].contains(e['status']))) {
        unawaited(command('snapshot'));
      }
    });
  }

  Future<void> command(String action, [Json args = const {}]) async {
    await _command(action, args);
  }

  // A listener or another in-flight command can replace the shared error
  // before the caller resumes. Return this command's own result as well.
  Future<String?> _command(String action, Json args) async {
    String? failure;
    try {
      final raw = await SecureTokenStore.channel.invokeMethod<String>(
        action == 'enqueue' ? 'enqueue' : 'command',
        jsonEncode({'server': server.toString(), 'action': action, ...args}),
      );
      state = jsonDecode(raw!) as Json;
      if (action == 'snapshot') snapshotAvailable = true;
      final skipped = state['skipped'] as int;
      if (!['snapshot', 'ask'].contains(action)) {
        failure = skipped == 0 ? null : '$skipped skipped because they exceed your budget.';
        error = failure;
      }
    } on PlatformException catch (e) {
      if (action == 'snapshot') snapshotAvailable = false;
      failure = e.message ?? 'Downloads unavailable';
      error = failure;
    }
    if (!_disposed) notifyListeners();
    return failure;
  }

  /// [smaller] is remembered for the next downloads; null uses the last choice.
  Future<void> enqueue(Iterable<Json> files, {bool? smaller}) async {
    if (files.isNotEmpty) await command('enqueue', {'files': files.toList(), 'smaller': ?smaller});
  }

  List<DownloadScope> get rememberedScopes => _store.downloadDecisions.map(DownloadScope._read).toList();

  bool? consent(DownloadScope scope) => _store.downloadDecision(scope._key)?['answer'] as bool?;

  void setConsent(DownloadScope scope, bool? answer) {
    if (_disposed) return;
    _store.saveDownloadDecision(scope._key, answer == null ? null : {...scope._json, 'answer': answer});
    notifyListeners();
  }

  Future<void> toggle(String key, List<Json> files) async {
    final updated = {...folders};
    if (updated.containsKey(key)) {
      updated.remove(key);
    } else {
      updated[key] = files;
    }
    await command('folders', {'value': updated});
    if (updated.containsKey(key)) await prefetch(key);
  }

  Future<void> prefetch(String key, {String? after, List<Json>? listing}) async {
    if (!folders.containsKey(key)) return;
    if (listing != null) {
      await command('folders', {
        'value': {...folders, key: listing},
      });
    }
    final files = (folders[key] as List?)?.cast<Json>();
    if (files == null) return;
    final [String rootId, String folder] = (jsonDecode(key) as List).cast<String>();
    final items = _store.folder(rootId, folder);
    final watched = items.values.where((item) => item.watched);
    Iterable<SeriesInfo> savedSeries() sync* {
      for (final row in rows) {
        final id = itemIdOf(row);
        final item = items[id];
        final place = placeOf(row) ?? item?.place;
        if (place?.rootId != rootId || place?.folder != folder) continue;
        final series = item?.series ?? _savedSeries(row) ?? (id == null ? null : _store.seriesOf(id));
        if (series != null) yield series;
      }
    }

    await enqueue(
      nextFiles(
        files,
        after,
        count,
        index().keys.toSet(),
        watched: {
          for (final item in watched) ...[item.itemId, ?item.file?.fileId],
        },
        watchedSeries: watched.map((item) => item.series).nonNulls,
        existingSeries: savedSeries(),
      ),
    );
  }

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    super.dispose();
  }
}

/// Only the downloader's naming convention can match on the server. Leave
/// Downloads, anonymous files and unrelated videos on their offline path.
Future<BroadcastSession?> _broadcast(
  Api api,
  WatchStore store,
  FileEntry selected,
  String itemId,
  MediaPlace place,
  List<Json>? listing,
  Downloads? downloads,
  Duration? start,
  BroadcastTimeline? verified,
  bool automatic,
) async {
  // Bound the entire lookup, including missing descriptors. Stop requesting
  // more metadata as soon as the optional lookup has expired.
  const budget = Duration(seconds: 2);
  final elapsed = Stopwatch()..start();
  final timeline = verified ?? await api.broadcast(itemId).timeout(budget);
  if (timeline == null) return null;
  final files = <String, (FileEntry, MediaPlace)>{};
  for (final part in timeline.parts) {
    final known = store.item(part.itemId);
    final row = listing?.where((r) => r['id'] == part.fileId && r['itemId'] == part.itemId).firstOrNull;
    if (selected.itemId == part.itemId && selected.fileId == part.fileId) {
      files[part.itemId] = (selected, place);
    } else if (row != null) {
      files[part.itemId] = (asFile(row), place);
    } else if (known != null && known.file?.fileId == part.fileId && known.place != null) {
      files[part.itemId] = (known.file!, known.place!);
    } else {
      // Continue and bookmarks can open without a listing, even across roots.
      final remaining = budget - elapsed.elapsed;
      if (remaining <= Duration.zero) return null;
      final data = await api.readMetadata(part.fileId).timeout(remaining);
      if (data
          case {
            'fileId': String id,
            'itemId': String item,
            'name': String name,
            'sizeBytes': int size,
            'rootId': String root,
            'folder': String folder,
            'durationMs': int duration,
          }
          when id == part.fileId && item == part.itemId && duration == part.durationMs && size > 0) {
        files[item] = (
          FileEntry(name, fileId: id, itemId: item, sizeBytes: size),
          MediaPlace(root, folder, kind: 'stream'),
        );
      } else {
        return null;
      }
    }
  }

  PartSource? source(BroadcastPart part) {
    final (file, folder) = files[part.itemId]!;
    final row = downloads?.find(file);
    if (['missing', 'unavailable'].contains(row?['status'])) return null;
    final local = playbackFile(row);
    return (
      file: file,
      place: folder,
      local: local,
      previews: local == null ? null : row?['previews'] as Json?,
      image: local == null ? null : previewFile(row),
    );
  }

  final requested = timeline.parts.firstWhere((p) => p.itemId == itemId);
  if (start != null && (start.isNegative || start.inMilliseconds > requested.durationMs)) return null;
  final latest = timeline.latestResumeMs(files.keys.map(store.item).whereType<WatchItem>());
  if (automatic && timeline.completeAt(latest ?? 0)) return null;
  final ms = start != null
      ? timeline.globalMs(itemId, start.inMilliseconds)
      : timeline.completeAt(latest ?? 0)
      ? 0
      : latest ?? requested.offsetMs;
  final first = source(timeline.locate(ms).part);
  if (first == null) return null;
  return BroadcastSession(timeline, Map.unmodifiable(files), first, Duration(milliseconds: ms), (part) async {
    if (downloads != null) {
      await downloads.command('snapshot');
      if (!downloads.snapshotAvailable) return null;
    }
    return source(part);
  });
}

/// Opens [file] at [start], or without one where the user left it, on whatever
/// device that was.
Future<void> playFile(
  BuildContext context,
  Api api,
  FileEntry file,
  Downloads? downloads, {
  required SyncClient sync,
  MediaPlace? place,
  List<Json>? listing,
  BroadcastTimeline? verified,
  bool discover = true,
  bool savedOnly = false,
  bool requireLocal = false,
  bool play = true,
  Duration? start,
  VoidCallback? onDownloads,
  VoidCallback? onClosed,
}) async {
  final updates = UpdateService.instance;
  if (updates.installing || updates.playerOpen) return;
  // Own the reservation before the snapshot yields. PlayerScreen takes
  // responsibility for releasing it only after successful navigation.
  final release = updates.reservePlayer();
  var handedOff = false;
  try {
    final store = sync.store;
    if (requireLocal && downloads == null) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('Local copy unavailable. Check storage.')));
      return;
    }
    final selected = file;
    Uri? local;
    Json? saved;
    if (downloads != null) {
      await downloads.command('snapshot');
      if (!context.mounted) return;
      final row = downloads.find(file);
      local = playbackFile(row);
      if (local != null) saved = row;
      // Missing media (including a removed card) must never silently stream.
      if (requireLocal && !downloads.snapshotAvailable ||
          (requireLocal || ['missing', 'unavailable'].contains(row?['status'])) && local == null) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('Local copy unavailable. Check storage.')));
        return;
      }
      if (row != null) place ??= downloads.placeOf(row);
      if (place != null) {
        unawaited(downloads.prefetch(folderKey(place), after: file.fileId, listing: listing));
      }
      if (local != null) file = downloads.playbackEntry(row!, current: requireLocal ? null : file);
    }
    final known = store.itemOfFile(file.fileId);
    place ??= known?.place;
    final itemId = file.itemId ?? known?.itemId ?? WatchStore.provisionalId(file.fileId);
    place ??= store.item(itemId)?.place;
    BroadcastSession? session;
    if (!requireLocal &&
        (downloads == null || downloads.snapshotAvailable) &&
        place != null &&
        place.kind == 'stream' &&
        !itemId.startsWith('file:') &&
        (verified != null || discover && broadcastCandidate(file.name))) {
      try {
        session = await _broadcast(api, store, selected, itemId, place, listing, downloads, start, verified, !play);
      } on Exception catch (error) {
        // Optional on older servers and when offline. Never use a partial map.
        debugPrint('Playing a standalone recording: ${error.runtimeType}');
      }
      if (!context.mounted) return;
    }
    // Startup was authorized for this saved copy only. A more recent
    // position on another part cannot silently turn it into a stream.
    if (!play && verified == null && local != null && session?.initial.local == null) session = null;
    if (!play && verified != null && session == null) return;
    final initial = session?.initial;
    if (savedOnly && (initial == null ? local : initial.local) == null) return;
    final settings = await PlayerSettings.load();
    if (!context.mounted) return;
    if (session == null) {
      store.remember(itemId, file, place);
    } else {
      for (final entry in session.files.entries) {
        store.remember(entry.key, entry.value.$1, entry.value.$2);
      }
    }
    final route = Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => PlayerScreen(
          api: api,
          broadcast: session,
          file: initial?.file ?? file,
          releasePlayback: () {
            release();
            onClosed?.call();
          },
          settings: settings,
          sync: sync,
          itemId: initial?.file.itemId ?? itemId,
          place: initial?.place ?? place,
          // Sync can finish between pushing this route and building the player.
          start: session?.start ?? start ?? store.item(itemId)?.resumeAt ?? Duration.zero,
          play: play,
          localFile: initial == null ? local : initial.local,
          savedPreviews: initial == null ? (saved?['previews']) : initial.previews,
          previewFile: initial == null ? previewFile(saved) : initial.image,
          onDownloads: onDownloads,
          // Opening a saved copy from Downloads asks and looks up nothing.
          downloads: requireLocal ? null : downloads,
          listing: listing,
        ),
      ),
    );
    handedOff = true;
    await route;
  } finally {
    if (!handedOff) release();
  }
}
