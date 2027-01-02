import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

import '../../api/api.dart';
import '../../updates/update_screen.dart';
import '../../format.dart';
import '../benchmark/benchmark_screen.dart';
import '../benchmark/benchmark_section.dart';
import '../benchmark/results.dart';
import '../bookmarks/bookmarks_screen.dart';
import '../downloads/downloads.dart';
import '../downloads/downloads_screen.dart';
import '../player/broadcast.dart';
import '../player/broadcast_api.dart';
import '../player/player_settings.dart';
import '../../platform/player_host.dart';
import '../../sync/sync_client.dart';
import '../../sync/watch_state.dart';
import '../../sync/watch_store.dart';
import '../media_text.dart';
import 'anime_title_dialog.dart';
import 'continue_watching.dart';
import 'watch_marks.dart';

enum _FileAction { markWatched, markUnwatched, editTitle, benchmark }

/// The start screen with what to continue, downloads and the media roots, then
/// folders inside a root. Folders first, as the server sorts. All but the roots
/// comes from this device, so the start screen works without a connection.
class BrowserScreen extends StatefulWidget {
  const BrowserScreen({
    super.key,
    required this.api,
    required this.sync,
    required this.onSignedOut,
    this.openLastAfter,
    this.unmetered = PlayerHost.unmetered,
  });

  /// How long opening the last video waits for the first sync. Without it the
  /// app would open what was newest on this device.
  static const syncWait = Duration(seconds: 2);

  final Api api;
  final SyncClient sync;

  /// Opens the last video by itself once this completes; null to stay here.
  final Future<void>? openLastAfter;
  final Future<bool?> Function() unmetered;
  final void Function(String? message) onSignedOut;

  @override
  State<BrowserScreen> createState() => _BrowserScreenState();
}

class _BrowserScreenState extends State<BrowserScreen> {
  Downloads? _downloads;
  MediaRoot? _root;
  final _folders = <String>[];
  Future<Object>? _load;

  /// The folder listing on screen, for "Add current folder's files" in About.
  Listing? _shown;

  /// The user did something here, so nothing may open by itself any more.
  bool _touched = false;

  WatchStore get _store => widget.sync.store;

  Map<String, BroadcastTimeline> _groups = {};
  String? _groupKey;
  int _groupGeneration = 0;
  Future<void>? _discovering;

  // Bound discovery independently of the number of rows or rebuilds. Share
  // in-flight work with startup and resolve lastHere even outside the lane.
  Future<void> _discover() {
    final recent = _store.recent();
    final candidates = recent.where(
      (i) => i.isStream && i.file != null && !i.itemId.startsWith('file:') && broadcastCandidate(i.file!.name),
    );
    final lastHere = _store.lastItemHere;
    final ids = {
      ...candidates.take(2).map((i) => i.itemId),
      for (final item in candidates)
        if (item.itemId == lastHere) item.itemId,
    };
    final key = jsonEncode([
      _groupGeneration,
      _store.watchRevision,
      widget.sync.result.value == SyncResult.failed,
      for (final i in candidates)
        if (ids.contains(i.itemId))
          [i.itemId, i.file!.fileId, i.position?.at, i.watched, i.markedWatchedAt, i.markedUnwatchedAt],
    ]);
    if (key == _groupKey) return _discovering ?? Future.value();
    _groupKey = key;
    _groups = {};
    if (ids.isEmpty || widget.sync.result.value == SyncResult.failed) return _discovering = Future<void>.value();
    return _discovering = _loadGroups(ids, key);
  }

  Future<void> _loadGroups(Set<String> ids, String key) async {
    final api = widget.api;
    final groups = <String, BroadcastTimeline>{};
    await Future.wait(
      ids.map((id) async {
        try {
          final group = await api.broadcast(id).timeout(BrowserScreen.syncWait);
          if (group == null) return;
          for (final part in group.parts) {
            groups[part.itemId] = group;
          }
        } on Exception catch (error) {
          debugPrint('Standalone Continue entry: ${error.runtimeType}');
        }
      }),
    );
    if (mounted && key == _groupKey) setState(() => _groups = groups);
  }

  void _refreshGroups() {
    if (mounted && ModalRoute.of(context)?.isCurrent == true) unawaited(_discover());
  }

  void _playerReturned() {
    if (!mounted) return;
    // A server watch decision can change without a new local position.
    // Never let an older response with the same position replace this one.
    final generation = _groupGeneration;
    // Disposal starts a final sync. Its result may change watched without
    // changing any of the timestamps used as discovery keys.
    unawaited(
      widget.sync.settled.timeout(BrowserScreen.syncWait, onTimeout: () => null).then((_) async {
        if (mounted && generation == _groupGeneration) {
          _groupGeneration++;
          await _discover();
        }
      }),
    );
  }

  bool _resumeSaved(WatchItem item) {
    final group = _groups[item.itemId];
    if (group == null) return _isSaved(item);
    final part = group.locate(item.position!.ms).part;
    final copies = _downloads?.index();
    return copies != null && preferredDownload(copies, part.fileId, part.itemId)?['status'] == 'completed';
  }

  @override
  void initState() {
    super.initState();
    Future<void> ready = Future.value();
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      final downloads = _downloads = Downloads(widget.api.server, _store);
      ready = downloads.start();
      unawaited(ready.then((_) => _identifyDownloads(downloads)));
    }
    _reload();
    _store.addListener(_refreshGroups);
    widget.sync.result.addListener(_refreshGroups);
    unawaited(_discover());
    if (widget.openLastAfter case final after?) unawaited(_openLast(after, ready));
  }

  Future<void> _openLast(Future<void> after, Future<void> downloadsReady) async {
    final elapsed = Stopwatch()..start();
    final settings = await PlayerSettings.load();
    if (settings.onStart == OnStart.startScreen) return;
    final synced = widget.sync.settled.timeout(BrowserScreen.syncWait, onTimeout: () => null);
    await Future.wait([after, downloadsReady]);
    final result = await synced;
    if (!mounted || _touched) return;
    final recent = _store.recent();
    final lastHere = _store.lastItemHere;
    final last = settings.onStart == OnStart.lastHere
        ? recent.where((i) => i.itemId == lastHere).firstOrNull
        : recent.firstOrNull;
    if (last != null && last.isStream && last.file != null && broadcastCandidate(last.file!.name)) await _discover();
    if (!mounted || _touched) return;
    final unmetered = await widget.unmetered();
    if (!mounted || _touched || !(ModalRoute.of(context)?.isCurrent ?? true)) return;
    // Installing an update can take long, and the user can have left the app.
    if (elapsed.elapsed > const Duration(seconds: 10)) return;
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (lifecycle != null && lifecycle != AppLifecycleState.resumed && lifecycle != AppLifecycleState.inactive) return;
    final item = itemToOpen(
      projectRecent(_store.recent(), _groups),
      onStart: settings.onStart,
      lastHere: _store.lastItemHere,
      isSaved: _resumeSaved,
      unmetered: unmetered,
      serverReachable: result != SyncResult.failed,
    );
    if (item != null) {
      await _openItem(item, play: false, savedOnly: unmetered != true || result == SyncResult.failed);
    }
  }

  /// Resolve whole automatic folders first (also works with older servers),
  /// then look up individual downloads that have no folder listing.
  Future<void> _identifyDownloads(Downloads downloads) async {
    final wanted = downloads.unidentified;
    if (wanted.isEmpty) return;
    try {
      final kinds = {for (final r in await widget.api.roots()) r.id: r.kind};
      if (!mounted) return;
      for (final MapEntry(:key, :value) in downloads.folders.entries.toList()) {
        if (!(value as List).any((e) => wanted.contains(e['id']))) continue;
        final [String rootId, String folder] = (jsonDecode(key) as List).cast<String>();
        final Listing listing;
        try {
          listing = await widget.api.entries(rootId, path: folder);
        } on ApiException catch (error) {
          if (error.statusCode == 404) continue;
          rethrow;
        }
        if (!mounted) return;
        final moved = _store.learn(
          MediaPlace(rootId, folder, kind: kinds[rootId]),
          listing.entries.whereType<FileEntry>(),
          wanted: wanted,
        );
        if (moved) unawaited(widget.sync.sync());
      }
      for (final row in downloads.rows) {
        final id = row['id'] as String;
        if (downloads.itemIdOf(row) != null) continue;
        try {
          final metadata = await widget.api.readMetadata(id);
          if (!mounted) return;
          if (metadata case {'itemId': String itemId, 'rootId': String rootId, 'folder': String folder}) {
            final moved = _store.learn(MediaPlace(rootId, folder, kind: kinds[rootId]), [
              asFile({...row, 'itemId': itemId}),
            ], wanted: wanted);
            if (moved) unawaited(widget.sync.sync());
          }
        } on ApiException catch (error) {
          if (error.statusCode != 404) rethrow;
          // An archived original may be gone. Other downloads can still match.
        }
      }
    } catch (error) {
      // Not needed for anything now; the next start tries again.
      debugPrint('Could not identify old downloads: ${error.runtimeType}');
    }
  }

  Json? _copyOf(WatchItem item) {
    final copies = _downloads?.index();
    return copies == null ? null : preferredDownload(copies, item.file?.fileId, item.itemId);
  }

  bool _isSaved(WatchItem item) => _copyOf(item)?['status'] == 'completed';

  /// [at] is where to start instead of where the user left it.
  Future<void> _openItem(WatchItem item, {bool play = true, Duration? at, bool savedOnly = false}) async {
    final copy = _copyOf(item);
    final file = item.file ?? (copy == null ? null : asFile({...copy, 'itemId': item.itemId}));
    if (file == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('This video is no longer on the server, or its disk is not available right now.')),
      );
      return;
    }
    await playFile(
      context,
      widget.api,
      file,
      _downloads,
      sync: widget.sync,
      place: item.place,
      verified: at == null ? _groups[item.itemId] : null,
      discover: play,
      savedOnly: savedOnly,
      requireLocal: item.file == null,
      play: play,
      start: at,
      onDownloads: _onDownloads,
      onClosed: _playerReturned,
    );
  }

  /// A download can still lead to a video that the server has not sent yet.
  static WatchItem _itemOf(Bookmark bookmark) => bookmark.item ?? WatchItem(itemId: bookmark.itemId, name: '');

  Future<void> _openBookmark(Bookmark bookmark) async {
    if (bookmark.item == null && _copyOf(_itemOf(bookmark)) == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('This video is not known on this device yet. Try again after the next sync.')),
      );
      return;
    }
    await _openItem(_itemOf(bookmark), at: Duration(milliseconds: bookmark.positionMs));
  }

  void _showBookmarks() => Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) => BookmarksScreen(
        store: _store,
        downloads: _downloads,
        isSaved: (bookmark) => _isSaved(_itemOf(bookmark)),
        onOpen: _openBookmark,
      ),
    ),
  );

  @override
  void dispose() {
    _store.removeListener(_refreshGroups);
    widget.sync.result.removeListener(_refreshGroups);
    _downloads?.dispose();
    super.dispose();
  }

  /// For the player, which closes itself first. Null where nothing can be
  /// downloaded.
  VoidCallback? get _onDownloads => switch (_downloads) {
    final downloads? => () {
      if (mounted) _showDownloads(downloads);
    },
    null => null,
  };

  void _showDownloads(Downloads downloads) {
    unawaited(downloads.command('snapshot'));
    Navigator.of(context)
        .push(
          MaterialPageRoute<void>(
            builder: (_) => DownloadsScreen(api: widget.api, downloads: downloads, sync: widget.sync),
          ),
        )
        .whenComplete(_playerReturned);
  }

  /// Queues [files], after asking which version if the server offers one.
  Future<void> _download(Downloads downloads, List<Json> files) async {
    bool? smaller;
    if (files.length == 1 && files.single['copySize'] != null) {
      // The list only knows that a copy is likely.
      try {
        final size = await widget.api.smallerCopyBytes(files.single['id']);
        files = [
          {...files.single, 'copySize': size},
        ];
      } catch (error) {
        debugPrint('Could not ask about a smaller copy: ${error.runtimeType}');
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Cannot reach the server.')));
        return;
      }
      if (!mounted) return;
    }
    if (files.any((f) => f['copySize'] != null)) {
      smaller = await showModalBottomSheet<bool>(
        context: context,
        showDragHandle: true,
        builder: (_) => _VersionSheet(files: files, smaller: downloads.smaller),
      );
      if (smaller == null || !mounted) return;
    }
    unawaited(downloads.enqueue(files, smaller: smaller));
    _showDownloads(downloads);
  }

  void _reload() {
    final root = _root;
    _shown = null;
    setState(() {
      _load = root == null ? widget.api.roots() : _loadFolder(root, _folders.join('/'));
    });
  }

  void _retry() {
    _reload();
    unawaited(widget.sync.sync());
  }

  Future<Listing> _loadFolder(MediaRoot root, String path) async {
    final listing = await widget.api.entries(root.id, path: path);
    final moved = _store.learn(
      MediaPlace(root.id, listing.path, kind: root.kind),
      listing.entries.whereType<FileEntry>(),
      // Existing copies can have an item id but predate series descriptors.
      wanted: {for (final row in _downloads?.rows ?? const <Json>[]) row['id'] as String},
    );
    if (moved) unawaited(widget.sync.sync());
    return listing;
  }

  void _openRoot(MediaRoot root) {
    _root = root;
    _folders.clear();
    _reload();
  }

  void _openFolder(String name) {
    _folders.add(name);
    _reload();
  }

  void _up() {
    if (_folders.isNotEmpty) {
      _folders.removeLast();
    } else {
      _root = null;
    }
    _reload();
  }

  Future<void> _signOut() async {
    String? message;
    // What cannot be sent now waits until the same user signs in again.
    await widget.sync.sync().timeout(const Duration(seconds: 5), onTimeout: () => SyncResult.failed);
    try {
      await widget.api.logout();
    } catch (error) {
      message = 'Signed out on this device, but the server did not confirm it: $error';
    }
    widget.onSignedOut(message);
  }

  List<BenchFile> _folderFiles() {
    final root = _root, shown = _shown;
    if (root == null || shown == null) return const [];
    return [
      for (final e in shown.entries)
        if (e is FileEntry) BenchFile.of(root.id, shown.path, e),
    ];
  }

  void _openAbout() => Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) => UpdateScreen(
        benchmark: BenchmarkSection(api: widget.api, folderFiles: _folderFiles()),
      ),
    ),
  );

  /// Long press (Android) or right click (Windows) on a file.
  Future<void> _fileMenu(MediaRoot root, String folder, FileEntry file, Offset position) async {
    final overlay = Overlay.of(context).context.findRenderObject()! as RenderBox;
    final itemId = file.itemId;
    final item = itemId == null ? null : _store.item(itemId);
    final action = await showMenu<_FileAction>(
      context: context,
      position: RelativeRect.fromRect(position & Size.zero, Offset.zero & overlay.size),
      items: [
        // An older server has no items to mark.
        if (itemId != null) ...[
          if (!(item?.watched ?? false))
            const PopupMenuItem(value: _FileAction.markWatched, child: Text('Mark watched')),
          // Also for a video that was only started.
          if (item != null && (item.watched || item.ranges.isNotEmpty))
            const PopupMenuItem(value: _FileAction.markUnwatched, child: Text('Mark unwatched')),
        ],
        if (root.kind == 'anime' && itemId != null && file.series?.key != null && file.canEditTitle)
          const PopupMenuItem(value: _FileAction.editTitle, child: Text('Edit display title')),
        const PopupMenuItem(value: _FileAction.benchmark, child: Text('Run engine benchmark')),
      ],
    );
    if (action == null || !mounted) return;
    switch (action) {
      case _FileAction.editTitle:
        final saved = await showDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder: (_) => AnimeTitleDialog(
            folder: [root.name, if (folder.isNotEmpty) folder].join(' / '),
            file: file,
            save: (title) => widget.api.setAnimeTitle(file, title),
          ),
        );
        if (mounted && saved == true) _retry();
      case _FileAction.benchmark:
        startBenchmark(context, widget.api, [BenchFile.of(root.id, folder, file)]);
      case _FileAction.markWatched || _FileAction.markUnwatched:
        _store
          ..remember(itemId!, file, MediaPlace(root.id, folder, kind: root.kind))
          ..mark(itemId, watched: action == _FileAction.markWatched);
        unawaited(widget.sync.sync());
    }
  }

  @override
  Widget build(BuildContext context) {
    final root = _root;
    final atTop = root == null;
    return PopScope(
      canPop: atTop,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _up();
      },
      child: Scaffold(
        appBar: AppBar(
          leading: atTop ? null : IconButton(icon: const Icon(Icons.arrow_back), onPressed: _up),
          title: Text(atTop ? 'Vokoma' : [root.name, ..._folders].join(' / '), overflow: TextOverflow.ellipsis),
          actions: [
            if (_downloads case final Downloads downloads)
              IconButton(
                tooltip: 'Downloads',
                icon: const Icon(Icons.download_for_offline_outlined),
                onPressed: () => _showDownloads(downloads),
              ),
            IconButton(tooltip: 'About / updates', icon: const Icon(Icons.system_update), onPressed: _openAbout),
            IconButton(icon: const Icon(Icons.refresh), tooltip: 'Reload', onPressed: _retry),
            PopupMenuButton<void>(
              itemBuilder: (_) => [
                PopupMenuItem(
                  onTap: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => PlayerSettingsScreen(phone: PlayerHost.supported, downloads: _downloads),
                    ),
                  ),
                  child: const Text('Settings'),
                ),
                PopupMenuItem(onTap: _signOut, child: const Text('Sign out')),
              ],
            ),
          ],
        ),
        body: Listener(
          onPointerDown: (_) => _touched = true,
          child: atTop ? _startScreen() : _loaded((data) => _entryList(root, data as Listing)),
        ),
      ),
    );
  }

  /// What [_load] brings, or its progress or error.
  Widget _loaded(Widget Function(Object data) builder) => FutureBuilder<Object>(
    future: _load,
    builder: (context, snapshot) {
      if (snapshot.hasError) return _ErrorView(error: snapshot.error!, onRetry: _retry);
      final data = snapshot.data;
      if (snapshot.connectionState != ConnectionState.done || data == null) {
        return const Padding(
          padding: EdgeInsets.all(24),
          child: Center(child: CircularProgressIndicator()),
        );
      }
      return builder(data);
    },
  );

  Widget _startScreen() => ListView(
    children: [
      ListenableBuilder(
        listenable: Listenable.merge([_store, _downloads, widget.sync.result]),
        builder: (context, _) {
          final items = itemsToContinue(projectRecent(_store.recent(), _groups));
          final saved = _downloads?.rows.where((row) => row['status'] == 'completed').length ?? 0;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (items.isNotEmpty) ...[
                _Heading('Continue', note: _syncNote()),
                ContinueRow(items: items, isSaved: _resumeSaved, onOpen: _openItem),
              ],
              if (_downloads case final downloads?)
                ListTile(
                  leading: const Icon(Icons.download_for_offline_outlined),
                  title: const Text('Downloads'),
                  subtitle: Text(saved == 1 ? '1 video saved' : '$saved videos saved'),
                  onTap: () => _showDownloads(downloads),
                ),
            ],
          );
        },
      ),
      ListTile(
        leading: const Icon(Icons.bookmarks_outlined),
        title: const Text('Bookmarks'),
        subtitle: const Text('In all videos'),
        onTap: _showBookmarks,
      ),
      const _Heading('Library'),
      _loaded((data) => _rootList(data as List<MediaRoot>)),
    ],
  );

  String? _syncNote() => switch (widget.sync.result.value) {
    SyncResult.failed => 'Not synced with other devices',
    SyncResult.unsupported => 'The server is too old to sync this',
    _ => null,
  };

  Widget _rootList(List<MediaRoot> roots) {
    if (roots.isEmpty) return const Center(child: Text('The server has no media folders.'));
    return Column(
      children: [
        for (final r in roots)
          ListTile(
            leading: const Icon(Icons.video_library_outlined),
            title: Text(r.name),
            subtitle: Text(r.kind),
            onTap: () => _openRoot(r),
          ),
      ],
    );
  }

  Widget _entryList(MediaRoot root, Listing listing) {
    _shown = listing;
    if (listing.entries.isEmpty) return const Center(child: Text('This folder is empty.'));
    final downloads = _downloads;
    final place = MediaPlace(root.id, listing.path, kind: root.kind);
    final key = folderKey(place);
    final files = [for (final e in listing.entries.whereType<FileEntry>()) describeFile(e, place)];
    return Column(
      children: [
        if (downloads != null && files.isNotEmpty)
          ListenableBuilder(
            listenable: downloads,
            builder: (context, _) => Row(
              children: [
                TextButton.icon(
                  icon: const Icon(Icons.download),
                  label: Text('All (${files.length})'),
                  onPressed: () {
                    unawaited(_download(downloads, files));
                  },
                ),
                Expanded(
                  child: CheckboxListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text('Auto-download next ${downloads.count}'),
                    value: downloads.folders.containsKey(key),
                    onChanged: (_) async {
                      await downloads.toggle(key, files);
                      if (context.mounted && downloads.error != null) {
                        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(downloads.error!)));
                      }
                    },
                  ),
                ),
              ],
            ),
          ),
        Expanded(
          child: ListenableBuilder(
            listenable: Listenable.merge([_store, downloads]),
            builder: (context, _) {
              final watch = _store.folder(root.id, listing.path);
              final copies = downloads?.index() ?? const <String, Json>{};
              return ListView.builder(
                itemCount: listing.entries.length,
                itemBuilder: (context, i) => switch (listing.entries[i]) {
                  FolderEntry(:final name) => ListTile(
                    leading: const Icon(Icons.folder_outlined),
                    title: Text(name),
                    onTap: () => _openFolder(name),
                  ),
                  final FileEntry file => GestureDetector(
                    onLongPressStart: (d) => _fileMenu(root, listing.path, file, d.globalPosition),
                    onSecondaryTapUp: (d) => _fileMenu(root, listing.path, file, d.globalPosition),
                    child: _fileTile(
                      file,
                      place,
                      watch: watch[file.itemId ?? WatchStore.provisionalId(file.fileId)],
                      copy: preferredDownload(copies, file.fileId, file.itemId),
                      files: files,
                    ),
                  ),
                },
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _fileTile(FileEntry file, MediaPlace place, {WatchItem? watch, Json? copy, required List<Json> files}) {
    final downloads = _downloads;
    final series = file.series;
    return ListTile(
      leading: WatchedIcon(watch, otherwise: Icons.movie_outlined),
      title: mediaText(file.displayTitle ?? series?.title ?? file.name),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (series != null) ...[
            if (series.details case final details?)
              Text(details, style: TextStyle(color: Theme.of(context).colorScheme.onSurface)),
            // Versions of one episode differ only here.
            mediaText(file.name),
          ],
          Text([formatSize(file.sizeBytes), if (file.duration != null) formatDuration(file.duration!)].join(' · ')),
          if (watch != null) WatchProgress(watch),
        ],
      ),
      trailing: downloads == null
          ? null
          : IconButton(
              tooltip: copy == null ? 'Download' : 'Show downloads',
              icon: Icon(
                copy == null
                    ? Icons.download_outlined
                    : copy['status'] == 'completed'
                    ? Icons.offline_pin
                    : Icons.downloading,
              ),
              onPressed: () {
                if (copy == null) {
                  unawaited(_download(downloads, [describeFile(file, place)]));
                } else {
                  _showDownloads(downloads);
                }
              },
            ),
      onTap: () => playFile(
        context,
        widget.api,
        file,
        downloads,
        sync: widget.sync,
        place: place,
        listing: files,
        onDownloads: _onDownloads,
        onClosed: _playerReturned,
      ),
    );
  }
}

/// Pops with true for smaller copies and false for originals.
class _VersionSheet extends StatelessWidget {
  const _VersionSheet({required this.files, required this.smaller});

  final List<Json> files;

  /// The choice of last time.
  final bool smaller;

  @override
  Widget build(BuildContext context) {
    final original = files.fold<int>(0, (sum, f) => sum + (f['size'] as int));
    final copies = files.fold<int>(0, (sum, f) => sum + ((f['copySize'] ?? f['size']) as int));
    Widget option(bool value, String title, String text) => ListTile(
      leading: Icon(value == smaller ? Icons.radio_button_checked : Icons.radio_button_off),
      title: Text(title),
      subtitle: Text(text),
      onTap: () => Navigator.pop(context, value),
    );
    return SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          option(
            true,
            files.length == 1
                ? 'Smaller copy · about ${formatSize(copies)}'
                : 'Smaller copies · about ${formatSize(copies)}',
            'The server prepares it first, which takes about half as long as the video.',
          ),
          option(
            false,
            files.length == 1 ? 'Original · ${formatSize(original)}' : 'Originals · ${formatSize(original)}',
            'Starts at once.',
          ),
        ],
      ),
    );
  }
}

class _Heading extends StatelessWidget {
  const _Heading(this.title, {this.note});

  final String title;
  final String? note;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
      child: Row(
        children: [
          Text(title, style: theme.textTheme.titleMedium),
          if (note != null)
            Expanded(
              child: Text(
                note!,
                textAlign: TextAlign.end,
                style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
              ),
            ),
        ],
      ),
    );
  }
}

class _ErrorView extends StatelessWidget {
  const _ErrorView({required this.error, required this.onRetry});

  final Object error;
  final VoidCallback onRetry;

  // On Android the token comes from Kotlin, with its own kind of error.
  static String _describe(Object error) => switch (error) {
    PlatformException() || SocketException() || http.ClientException() => 'Cannot reach the server.',
    _ => '$error',
  };

  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(_describe(error), textAlign: TextAlign.center),
          const SizedBox(height: 16),
          OutlinedButton(onPressed: onRetry, child: const Text('Try again')),
        ],
      ),
    ),
  );
}
