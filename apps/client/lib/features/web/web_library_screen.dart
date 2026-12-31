import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

import '../../api/web_api.dart';
import '../../engine/browser_engine.dart';
import '../../platform/web_page.dart';
import '../../sync/watch_state.dart';
import '../../sync/watch_store.dart';
import '../media_text.dart';
import 'web_library_rows.dart';
import 'web_player_screen.dart';
import 'web_watch.dart';

/// What to continue and the media roots, then the folders inside one, in the order of the server.
/// The native `BrowserScreen` also has downloads, updates and the benchmark,
/// which do not exist in a browser.
class WebLibraryScreen extends StatefulWidget {
  const WebLibraryScreen({
    super.key,
    required this.api,
    required this.page,
    required this.watch,
    required this.retryWatch,
    required this.createEngine,
  });

  final WebApi api;
  final WebPage page;
  final WebWatch watch;
  final VoidCallback retryWatch;
  final BrowserEngine Function() createEngine;

  @override
  State<WebLibraryScreen> createState() => _WebLibraryScreenState();
}

class _WebLibraryScreenState extends State<WebLibraryScreen> {
  MediaRoot? _root;
  final _folders = <String>[];
  late Future<Object> _load;
  bool _signingOut = false;

  @override
  void initState() {
    super.initState();
    _start();
  }

  void _start() {
    final root = _root;
    // The builder below shows an error. It can come before that listens.
    _load = (root == null ? _loadRoots() : _loadFolder(root, _folders.join('/')))..ignore();
  }

  void _reload() => setState(_start);

  Future<List<MediaRoot>> _loadRoots() async {
    final roots = widget.api.roots()..ignore();
    await widget.watch.ready;
    return roots;
  }

  Future<Listing> _loadFolder(MediaRoot root, String path) async {
    final listing = await widget.api.entries(root.id, path: path);
    widget.watch.listed(_placeOf(root, listing), listing.entries.whereType<FileEntry>());
    return listing;
  }

  static MediaPlace _placeOf(MediaRoot root, Listing listing) => MediaPlace(root.id, listing.path, kind: root.kind);

  void _openRoot(MediaRoot root) {
    _root = root;
    _folders.clear();
    _reload();
  }

  void _openPlace(MediaRoot root, MediaPlace place) {
    _root = root;
    _folders
      ..clear()
      ..addAll(place.folder.split('/').where((name) => name.isNotEmpty));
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

  void _openFile(FileEntry file, MediaPlace place) => unawaited(
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => WebPlayerScreen(
          api: widget.api,
          page: widget.page,
          watch: widget.watch,
          createEngine: widget.createEngine,
          file: file,
          place: place,
        ),
      ),
    ),
  );

  Future<void> _signOut() async {
    setState(() => _signingOut = true);
    try {
      var timedOut = false;
      await widget.watch.beforeSignOut().timeout(
        const Duration(seconds: 3),
        onTimeout: () {
          timedOut = true;
          debugPrint('Watch sync did not finish before sign-out.');
        },
      );
      if (!mounted) return;
      if (timedOut || widget.watch.mayHaveUnsentChanges) {
        final leave = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('Sign out before syncing?'),
            content: const Text(
              'Your synced history is safe. Changes that haven’t synced will stay in this session and won’t appear after you sign in again.',
            ),
            actions: [
              TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Stay signed in')),
              TextButton(onPressed: () => Navigator.pop(context, true), child: const Text('Sign out anyway')),
            ],
          ),
        );
        if (!mounted) return;
        if (leave != true) {
          setState(() => _signingOut = false);
          return;
        }
      }
      await widget.api.logout();
    } on SessionExpiredException {
      // The sign-in page is already on its way.
    } catch (error) {
      // The server can have ended the session even if its answer was lost.
      debugPrint('Could not sign out: ${error.runtimeType}');
      if (!mounted) return;
      setState(() => _signingOut = false);
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('Couldn’t confirm sign-out. Try again.')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final root = _root;
    return PopScope(
      canPop: root == null,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _up();
      },
      child: Scaffold(
        appBar: AppBar(
          leading: root == null ? null : IconButton(tooltip: 'Up', icon: const Icon(Icons.arrow_back), onPressed: _up),
          // The rows leave out the series or channel because it is here. Two
          // lines and no name of the library keep it readable on a phone.
          toolbarHeight: 68,
          title: mediaText(
            root == null
                ? 'Vokoma'
                : _folders.isEmpty
                ? root.name
                : _folders.join(' / '),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: _folders.isEmpty ? null : Theme.of(context).textTheme.titleMedium,
          ),
          actions: [
            IconButton(tooltip: 'Reload', icon: const Icon(Icons.refresh), onPressed: _reload),
            IconButton(tooltip: 'Sign out', icon: const Icon(Icons.logout), onPressed: _signingOut ? null : _signOut),
          ],
        ),
        bottomNavigationBar: ValueListenableBuilder(
          valueListenable: widget.watch.warning,
          builder: (context, warning, _) => warning == null
              ? const SizedBox.shrink()
              : SafeArea(
                  child: ListTile(
                    title: Text(warning),
                    trailing: TextButton(
                      onPressed: _signingOut ? null : widget.retryWatch,
                      child: const Text('Retry history'),
                    ),
                  ),
                ),
        ),
        body: FutureBuilder<Object>(
          future: _load,
          builder: (context, snapshot) {
            if (snapshot.connectionState != ConnectionState.done) {
              return const Center(child: CircularProgressIndicator());
            }
            if (snapshot.error case final error?) return WebErrorView(error: error, onRetry: _reload);
            return switch (snapshot.data) {
              final List<MediaRoot> roots => _rootList(roots),
              final Listing listing when root != null => _entryList(root, listing),
              _ => const SizedBox.shrink(),
            };
          },
        ),
      ),
    );
  }

  Widget _rootList(List<MediaRoot> roots) => _list([
    ListenableBuilder(
      listenable: Listenable.merge([widget.watch.changes]),
      builder: (context, _) {
        final items = itemsToContinue(widget.watch.recent());
        if (items.isEmpty) return const SizedBox.shrink();
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const _Heading('Continue'),
            ContinueCards(
              items: items,
              onOpen: (item) => _openFile(item.file!, item.place!),
              onOpenFolder: (item) {
                final place = item.place;
                final root = roots.where((r) => r.id == place?.rootId).firstOrNull;
                return place == null || root == null ? null : () => _openPlace(root, place);
              },
            ),
            const SizedBox(height: 8),
          ],
        );
      },
    ),
    const _Heading('Library'),
    if (roots.isEmpty) const ListTile(title: Text('The server has no media folders.')),
    for (final r in roots)
      ListTile(leading: const Icon(Icons.video_library_outlined), title: mediaText(r.name), onTap: () => _openRoot(r)),
  ]);

  Widget _entryList(MediaRoot root, Listing listing) {
    if (listing.entries.isEmpty) return const Center(child: Text('This folder is empty.'));
    final place = _placeOf(root, listing);
    final files = listing.entries.whereType<FileEntry>().toList();
    final labels = Map.fromIterables(files, folderLabels(files, isRoot: listing.path.isEmpty));
    return ListenableBuilder(
      listenable: Listenable.merge([widget.watch.changes]),
      builder: (context, _) {
        final watch = widget.watch.folder(place);
        return _centred(
          (padding) => ListView.builder(
            padding: padding,
            itemCount: listing.entries.length,
            itemBuilder: (context, i) => switch (listing.entries[i]) {
              FolderEntry(:final name) => ListTile(
                leading: const Icon(Icons.folder_outlined),
                title: mediaText(name),
                onTap: () => _openFolder(name),
              ),
              final FileEntry file => FileRow(
                file: file,
                label: labels[file]!,
                watch: watch[file.itemId ?? WatchStore.provisionalId(file.fileId)],
                onTap: () => _openFile(file, place),
              ),
            },
          ),
        );
      },
    );
  }

  Widget _list(List<Widget> children) => _centred((padding) => ListView(padding: padding, children: children));

  /// Lines stay short on a wide screen, and the whole width still scrolls.
  static Widget _centred(Widget Function(EdgeInsets padding) list) => LayoutBuilder(
    builder: (context, box) => list(EdgeInsets.symmetric(horizontal: max(0, (box.maxWidth - 960) / 2), vertical: 8)),
  );
}

class _Heading extends StatelessWidget {
  const _Heading(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
    child: Semantics(header: true, child: Text(text, style: Theme.of(context).textTheme.titleSmall)),
  );
}

class WebErrorView extends StatelessWidget {
  const WebErrorView({super.key, required this.error, required this.onRetry});

  final Object error;
  final VoidCallback onRetry;

  static String describe(Object error) => switch (error) {
    http.ClientException() || TimeoutException() => 'Cannot reach the server.',
    _ => '$error',
  };

  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(describe(error), textAlign: TextAlign.center),
          const SizedBox(height: 16),
          OutlinedButton(onPressed: onRetry, child: const Text('Try again')),
        ],
      ),
    ),
  );
}
