import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../api/api.dart';
import '../../api/token_store.dart';
import '../../updates/update_service.dart';
import '../player/player_screen.dart';
import '../player/player_settings.dart';

typedef Json = Map<String, dynamic>;

Json describeFile(FileEntry file) => {'id': file.fileId, 'name': file.name, 'size': file.sizeBytes};

FileEntry asFile(Json row) => FileEntry(row['name'], fileId: row['id'], sizeBytes: row['size']);

/// The server supplies natural order. Cache the listing on opt-in so playing
/// from Downloads can move the window without even a metadata request.
List<Json> nextFiles(List<Json> folder, String? after, int count, Set<String> existing) {
  final index = after == null ? -1 : folder.indexWhere((e) => e['id'] == after);
  if (after != null && index < 0) return [];
  return folder.skip(index + 1).take(count).where((e) => !existing.contains(e['id'])).toList();
}

Uri? playbackFile(Json? row) {
  if (row == null || row['status'] != 'completed') return null;
  return Uri.file(row['path']);
}

class Downloads extends ChangeNotifier {
  Downloads(this.server);

  final Uri server;
  Json state = {};
  bool _disposed = false;
  Timer? _timer;
  String? error;
  List<Json> get rows => (state['items'] as List? ?? []).cast<Json>();
  Json get folders => state['folders'] ?? <String, dynamic>{};
  int get count => state['count'] ?? 3;
  bool get wifi => state['wifi'] ?? true;
  Json? find(String id) => rows.where((row) => row['id'] == id).firstOrNull;

  Future<void> start() async {
    await command('start');
    if (_disposed) return;
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (rows.any((e) => ['queued', 'active'].contains(e['status']))) unawaited(command('snapshot'));
    });
  }

  Future<void> command(String action, [Json args = const {}]) async {
    try {
      final raw = await SecureTokenStore.channel.invokeMethod<String>(
        action == 'enqueue' ? 'enqueue' : 'command',
        jsonEncode({'server': server.toString(), 'action': action, ...args}),
      );
      state = jsonDecode(raw!) as Json;
      final skipped = state['skipped'] as int;
      if (action != 'snapshot') error = skipped == 0 ? null : '$skipped skipped because they exceed your budget.';
    } on PlatformException catch (e) {
      error = e.message ?? 'Downloads unavailable';
    }
    if (!_disposed) notifyListeners();
  }

  Future<void> enqueue(Iterable<Json> files) async {
    if (files.isNotEmpty) await command('enqueue', {'files': files.toList()});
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
    await enqueue(nextFiles(files, after, count, rows.map((row) => row['id'] as String).toSet()));
  }

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    super.dispose();
  }
}

Future<void> playFile(
  BuildContext context,
  Api api,
  FileEntry file,
  Downloads? downloads, {
  String? folder,
  List<Json>? listing,
  bool requireLocal = false,
}) async {
  final updates = UpdateService.instance;
  if (updates.installing || updates.playerOpen) return;
  // Own the reservation before the snapshot yields. PlayerScreen takes
  // responsibility for releasing it only after successful navigation.
  final release = updates.reservePlayer();
  var handedOff = false;
  try {
    Uri? local;
    String? key = folder;
    if (downloads != null) {
      await downloads.command('snapshot');
      if (!context.mounted) return;
      final row = downloads.find(file.fileId);
      local = playbackFile(row);
      // Missing media (including a removed card) must never silently stream.
      if ((requireLocal || ['missing', 'unavailable'].contains(row?['status'])) && local == null) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('Local copy unavailable. Check storage.')));
        return;
      }
      key ??= downloads.folders.keys
          .where((k) => (downloads.folders[k] as List).any((e) => e['id'] == file.fileId))
          .firstOrNull;
      if (key != null) unawaited(downloads.prefetch(key, after: file.fileId, listing: listing));
    }
    final settings = await PlayerSettings.load();
    if (!context.mounted) return;
    final route = Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => PlayerScreen(
          api: api,
          file: file,
          releasePlayback: release,
          settings: settings,
          // A file from no known folder remembers its tracks alone.
          folder: key ?? file.fileId,
          localFile: local,
        ),
      ),
    );
    handedOff = true;
    await route;
  } finally {
    if (!handedOff) release();
  }
}
