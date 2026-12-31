import 'package:flutter/material.dart';

import '../../format.dart';
import '../../sync/watch_store.dart';

/// Where a bookmark is listed. Null while the kind of its video is not known:
/// calling it Anime until then would be a guess that a later sync takes back.
String? _categoryOf(Bookmark bookmark) => bookmark.item?.place?.kind == null ? null : bookmark.category;

/// The bookmarks of all videos, in the fixed folders Anime and Streams with
/// the user's subfolders below. Each folder is a screen of its own. They are
/// changed in the player, where the place in the video can be seen.
class BookmarksScreen extends StatelessWidget {
  const BookmarksScreen({super.key, required this.store, this.downloads, required this.isSaved, required this.onOpen})
    : _folder = null;

  const BookmarksScreen._({
    required this.store,
    required this.downloads,
    required this.isSaved,
    required this.onOpen,
    required this._folder,
  });

  final WatchStore store;

  /// Tells when [isSaved] may have changed.
  final Listenable? downloads;
  final bool Function(Bookmark bookmark) isSaved;
  final ValueChanged<Bookmark> onOpen;

  /// Null for the top.
  final ({String? category, String? subfolder})? _folder;

  static String _title(String? category) => category ?? 'Unknown videos';

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(switch (_folder) {
        null => 'Bookmarks',
        (:final category, subfolder: null) => _title(category),
        (:final category, :final subfolder?) => '${_title(category)} / $subfolder',
      }, overflow: TextOverflow.ellipsis),
    ),
    body: ListenableBuilder(
      listenable: Listenable.merge([store, downloads]),
      builder: (context, _) {
        final all = store.bookmarks();
        final rows = switch (_folder) {
          null => _top(context, all),
          final folder => _inside(context, all, folder.category, folder.subfolder),
        };
        if (rows.isEmpty) return const Center(child: Text('There are no bookmarks here.'));
        return ListView.builder(itemCount: rows.length, itemBuilder: (_, i) => rows[i]);
      },
    ),
  );

  List<Widget> _top(BuildContext context, List<Bookmark> all) {
    int count(String? category) => all.where((b) => _categoryOf(b) == category).length;
    final unknown = count(null);
    return [
      for (final category in const ['Anime', 'Streams']) _folderTile(context, category, null, count(category)),
      if (unknown > 0) _folderTile(context, null, null, unknown),
      if (all.isEmpty)
        const ListTile(
          title: Text('No bookmarks yet'),
          subtitle: Text('Open a video and use its Bookmarks button to add one.'),
        ),
    ];
  }

  List<Widget> _inside(BuildContext context, List<Bookmark> all, String? category, String? subfolder) {
    final here = all.where((b) => _categoryOf(b) == category);
    final counts = <String, int>{};
    if (subfolder == null) {
      for (final b in here) {
        if (b.subfolder case final name?) counts[name] = (counts[name] ?? 0) + 1;
      }
    }
    final names = counts.keys.toList()..sort(_compareNames);
    // By video, then by time.
    final bookmarks = here.where((b) => b.subfolder == subfolder).toList()
      ..sort((a, b) {
        var order = _compareNames(a.item?.name ?? '', b.item?.name ?? '');
        if (order == 0) order = a.itemId.compareTo(b.itemId);
        if (order == 0) order = a.positionMs.compareTo(b.positionMs);
        return order != 0 ? order : a.bookmarkId.compareTo(b.bookmarkId);
      });
    return [
      for (final name in names) _folderTile(context, category, name, counts[name]!),
      for (final b in bookmarks) _bookmarkTile(context, b),
    ];
  }

  static int _compareNames(String a, String b) {
    final order = a.toLowerCase().compareTo(b.toLowerCase());
    return order != 0 ? order : a.compareTo(b);
  }

  Widget _folderTile(BuildContext context, String? category, String? subfolder, int count) => ListTile(
    leading: const Icon(Icons.folder_outlined),
    title: Text(subfolder ?? _title(category), maxLines: 2, overflow: TextOverflow.ellipsis),
    subtitle: Text(count == 1 ? '1 bookmark' : '$count bookmarks'),
    onTap: () => Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => BookmarksScreen._(
          store: store,
          downloads: downloads,
          isSaved: isSaved,
          onOpen: onOpen,
          folder: (category: category, subfolder: subfolder),
        ),
      ),
    ),
  );

  Widget _bookmarkTile(BuildContext context, Bookmark bookmark) {
    final item = bookmark.item;
    final time = formatDuration(Duration(milliseconds: bookmark.positionMs));
    final saved = isSaved(bookmark);
    final problem = saved || item?.file != null
        ? null
        : item == null
        ? 'Not known on this device yet'
        : 'No longer on the server';
    final colors = Theme.of(context).colorScheme;
    return ListTile(
      key: ValueKey(bookmark.bookmarkId),
      leading: const Icon(Icons.bookmark_outline),
      title: Text(
        bookmark.name.isEmpty ? time : bookmark.name,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: problem == null ? null : TextStyle(color: colors.onSurfaceVariant),
      ),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (bookmark.name.isNotEmpty) Text(time),
          if (item?.displayTitle case final title?) Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
          if (item != null) Text(item.identifyingName, maxLines: 2, overflow: TextOverflow.ellipsis),
          if (problem != null) Text(problem, style: TextStyle(color: colors.error)),
        ],
      ),
      trailing: saved ? const Icon(Icons.offline_pin, semanticLabel: 'Saved on this device') : null,
      onTap: () => onOpen(bookmark),
    );
  }
}
