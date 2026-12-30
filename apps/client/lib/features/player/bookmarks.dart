import 'dart:async';

import 'package:flutter/material.dart';

import '../../engine/player_engine.dart';
import '../../format.dart';
import '../../sync/sync_client.dart';
import '../../sync/watch_store.dart';
import 'broadcast.dart';
import 'player_controller.dart';

/// What the user has entered in the editor and not saved.
class BookmarkDraft {
  BookmarkDraft({this.bookmark, required this.position})
    : name = bookmark?.name ?? '',
      subfolder = bookmark?.subfolder ?? '';

  /// The bookmark to change, null for a new one.
  final Bookmark? bookmark;
  Duration position;
  String name;
  String subfolder;
}

/// The bookmarks of the open video, by time.
class PlayerBookmarks extends ValueNotifier<List<Bookmark>> {
  PlayerBookmarks(this._sync, this._itemId, {this.timeline}) : super(const []) {
    _sync.store.addListener(_read);
    _read();
  }

  final SyncClient _sync;
  final String _itemId;
  final BroadcastTimeline? timeline;

  /// Set while the editor is open. The player closes the editor when the
  /// connection is lost, and opens it again with this.
  BookmarkDraft? get draft => _draft;
  BookmarkDraft? _draft;

  // The item can get another id while the video is open.
  String get _item => _sync.store.resolve(_itemId);

  int timeMs(Bookmark b) => timeline?.globalMs(b.itemId, b.positionMs) ?? b.positionMs;

  void _read() {
    final group = timeline;
    value = [
      if (group == null)
        ..._sync.store.bookmarks(itemId: _item)
      else
        for (final part in group.parts)
          for (final mark in _sync.store.bookmarks(itemId: part.itemId))
            if (mark.positionMs >= 0 && mark.positionMs <= part.durationMs) mark,
    ]..sort((a, b) => timeMs(a).compareTo(timeMs(b)));
  }

  /// The subfolders in use for the same kind of video.
  List<String> get subfolders {
    // The item knows its folder before it has a bookmark.
    final category = switch (_sync.store.item(_itemId)?.place?.kind) {
      null => null,
      'stream' => 'Streams',
      _ => 'Anime',
    };
    return {
      for (final b in _sync.store.bookmarks())
        if (category == null || b.category == category) ?b.subfolder,
    }.toList()..sort();
  }

  void add(Duration position, {required String name, required String? subfolder}) {
    final target = timeline?.locate(_ms(position));
    _write(
      (store) => store.addBookmark(
        target?.part.itemId ?? _item,
        positionMs: target?.positionMs ?? _ms(position),
        name: name,
        subfolder: subfolder,
      ),
    );
  }

  void edit(Bookmark bookmark, Duration position, {required String name, required String? subfolder}) {
    final ms = timeline?.bookmarkLocalMs(bookmark.itemId, _ms(position)) ?? _ms(position);
    _write((store) => store.editBookmark(bookmark.bookmarkId, positionMs: ms, name: name, subfolder: subfolder));
  }

  void delete(Bookmark bookmark) => _write((store) => store.deleteBookmark(bookmark.bookmarkId));

  static int _ms(Duration position) => position.isNegative ? 0 : position.inMilliseconds;

  void _write(void Function(WatchStore store) change) {
    change(_sync.store);
    unawaited(_sync.sync());
  }

  @override
  void dispose() {
    _sync.store.removeListener(_read);
    super.dispose();
  }
}

/// The bookmarks of the open video. A tap jumps to one.
class BookmarkPanel extends StatelessWidget {
  const BookmarkPanel({super.key, required this.bookmarks, required this.controller});

  final PlayerBookmarks bookmarks;
  final PlayerController controller;

  @override
  Widget build(BuildContext context) => SafeArea(
    child: ValueListenableBuilder(
      valueListenable: bookmarks,
      builder: (context, list, _) => ListView(
        shrinkWrap: true,
        padding: const EdgeInsets.symmetric(vertical: 8),
        children: [
          ListTile(
            title: Text('Bookmarks', style: Theme.of(context).textTheme.titleMedium),
            trailing: FilledButton.tonalIcon(
              icon: const Icon(Icons.bookmark_add_outlined),
              label: const Text('Add'),
              onPressed: () => unawaited(showBookmarkEditor(context, bookmarks, controller)),
            ),
          ),
          if (list.isEmpty) const ListTile(title: Text('No bookmarks in this video yet.')),
          for (final b in list) _tile(context, b),
        ],
      ),
    ),
  );

  Widget _tile(BuildContext context, Bookmark bookmark) {
    final position = Duration(milliseconds: bookmarks.timeMs(bookmark));
    final time = formatDuration(position);
    final label = bookmark.name.isEmpty ? time : bookmark.name;
    final details = [if (bookmark.name.isNotEmpty) time, ?bookmark.subfolder].join('  ·  ');
    return ListTile(
      key: ValueKey(bookmark.bookmarkId),
      leading: const Icon(Icons.bookmark_outline),
      title: Text(label, maxLines: 2, overflow: TextOverflow.ellipsis),
      subtitle: details.isEmpty ? null : Text(details, maxLines: 1, overflow: TextOverflow.ellipsis),
      onTap: () {
        controller.touchSeek(position, mode: SeekMode.exact);
        Navigator.of(context).pop();
      },
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            icon: const Icon(Icons.edit_outlined),
            tooltip: 'Edit $label',
            onPressed: () => unawaited(
              showBookmarkEditor(
                context,
                bookmarks,
                controller,
                draft: BookmarkDraft(bookmark: bookmark, position: position),
              ),
            ),
          ),
          IconButton(
            icon: const Icon(Icons.delete_outline),
            tooltip: 'Delete $label',
            onPressed: () => unawaited(
              showDialog<void>(
                context: context,
                builder: (_) => _DeleteDialog(label: label, onDelete: () => bookmarks.delete(bookmark)),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Asks for the name and subfolder of a new bookmark at the current place, or
/// goes on with [draft]. Nothing is stored before the user chooses Save.
Future<void> showBookmarkEditor(
  BuildContext context,
  PlayerBookmarks bookmarks,
  PlayerController controller, {
  BookmarkDraft? draft,
}) async {
  // A second key press can come before the dialog has the focus.
  if (bookmarks._draft != null) return;
  // Playback goes on under the dialog, so the place is taken now.
  final open = bookmarks._draft = draft ?? BookmarkDraft(position: controller.position);
  await showDialog<void>(
    context: context,
    builder: (_) => _Editor(bookmarks: bookmarks, controller: controller, draft: open),
  );
  bookmarks._draft = null;
}

class _Editor extends StatefulWidget {
  const _Editor({required this.bookmarks, required this.controller, required this.draft});

  final PlayerBookmarks bookmarks;
  final PlayerController controller;
  final BookmarkDraft draft;

  @override
  State<_Editor> createState() => _EditorState();
}

class _EditorState extends State<_Editor> {
  // The server's limits, in UTF-16 units like String.length.
  static const _maxName = 256;
  static const _maxSubfolder = 128;

  /// More would push the buttons away on a phone; typing narrows them down.
  static const _maxSuggestions = 6;

  final _form = GlobalKey<FormState>();
  late final _draft = widget.draft;
  late final _name = TextEditingController(text: _draft.name);
  late final _subfolder = TextEditingController(text: _draft.subfolder);
  late final _subfolders = widget.bookmarks.subfolders;
  String? _error;

  @override
  void initState() {
    super.initState();
    _name.addListener(() => _draft.name = _name.text);
    _subfolder.addListener(() => _draft.subfolder = _subfolder.text);
  }

  @override
  void dispose() {
    _name.dispose();
    _subfolder.dispose();
    super.dispose();
  }

  void _save() {
    if (!_form.currentState!.validate()) return;
    final name = _name.text.trim(), subfolder = _subfolder.text.trim();
    final folder = subfolder.isEmpty ? null : subfolder;
    try {
      if (_draft.bookmark case final bookmark?) {
        // The store ignores such a change, and the text would be lost.
        if (!widget.bookmarks.value.any((b) => b.bookmarkId == bookmark.bookmarkId)) {
          setState(() => _error = 'This bookmark was deleted on another device.');
          return;
        }
        widget.bookmarks.edit(bookmark, _draft.position, name: name, subfolder: folder);
      } else {
        widget.bookmarks.add(_draft.position, name: name, subfolder: folder);
      }
    } catch (error) {
      debugPrint('Could not save the bookmark: ${error.runtimeType}');
      setState(() => _error = 'Could not save the bookmark.');
      return;
    }
    Navigator.of(context).pop();
  }

  static FormFieldValidator<String> _valid({required int atMost}) => (value) {
    final text = value!.trim();
    if (text.length > atMost) return 'Use at most $atMost characters.';
    return Bookmark.isValidText(text) ? null : 'This has a character that cannot be saved.';
  };

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: Text(_draft.bookmark == null ? 'Add bookmark' : 'Edit bookmark'),
    content: Form(
      key: _form,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('At ${formatDuration(_draft.position)}'),
          if (_draft.bookmark != null &&
              (widget.controller.activePart == null || widget.controller.activePart!.itemId == _draft.bookmark!.itemId))
            TextButton(
              onPressed: () {
                final owner = widget.controller.activePart?.itemId;
                if (owner != null && owner != _draft.bookmark!.itemId) return;
                setState(() => _draft.position = widget.controller.position);
              },
              child: const Text('Use current position'),
            ),
          TextFormField(
            controller: _name,
            autofocus: true,
            decoration: const InputDecoration(labelText: 'Name (optional)'),
            validator: _valid(atMost: _maxName),
            onFieldSubmitted: (_) => _save(),
          ),
          const SizedBox(height: 8),
          TextFormField(
            controller: _subfolder,
            decoration: const InputDecoration(labelText: 'Subfolder (optional)'),
            validator: _valid(atMost: _maxSubfolder),
            onFieldSubmitted: (_) => _save(),
          ),
          if (_subfolders.isNotEmpty)
            ValueListenableBuilder(
              valueListenable: _subfolder,
              builder: (context, value, _) => Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Wrap(
                  spacing: 8,
                  children: [
                    for (final folder
                        in _subfolders
                            .where((f) => f != value.text && f.toLowerCase().contains(value.text.trim().toLowerCase()))
                            .take(_maxSuggestions))
                      ActionChip(
                        label: Text(folder, overflow: TextOverflow.ellipsis),
                        onPressed: () => _subfolder.text = folder,
                      ),
                  ],
                ),
              ),
            ),
          if (_error case final error?) _ErrorText(error),
        ],
      ),
    ),
    actions: [
      TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
      FilledButton(onPressed: _save, child: const Text('Save')),
    ],
  );
}

class _DeleteDialog extends StatefulWidget {
  const _DeleteDialog({required this.label, required this.onDelete});

  final String label;
  final VoidCallback onDelete;

  @override
  State<_DeleteDialog> createState() => _DeleteDialogState();
}

class _DeleteDialogState extends State<_DeleteDialog> {
  bool _failed = false;

  void _delete() {
    try {
      widget.onDelete();
    } catch (error) {
      debugPrint('Could not delete the bookmark: ${error.runtimeType}');
      setState(() => _failed = true);
      return;
    }
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: const Text('Delete this bookmark?'),
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [Text(widget.label), if (_failed) const _ErrorText('Could not delete the bookmark.')],
    ),
    actions: [
      TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
      FilledButton(onPressed: _delete, child: const Text('Delete')),
    ],
  );
}

class _ErrorText extends StatelessWidget {
  const _ErrorText(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 8),
    child: Semantics(
      liveRegion: true,
      child: Text(text, style: TextStyle(color: Theme.of(context).colorScheme.error)),
    ),
  );
}
