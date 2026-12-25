import 'package:flutter/material.dart';

import '../../api/api.dart';
import '../../format.dart';
import '../../sync/sync_client.dart';
import '../../sync/watch_store.dart';
import '../browser/watch_marks.dart';
import 'downloads.dart';

class DownloadsScreen extends StatelessWidget {
  const DownloadsScreen({super.key, required this.api, required this.downloads, required this.sync});
  final Api api;
  final SyncClient sync;
  final Downloads downloads;

  Future<void> _edit(BuildContext context, String key, String title, int value, int max) async {
    final form = GlobalKey<FormState>();
    final result = await showDialog<int>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: Form(
          key: form,
          child: TextFormField(
            initialValue: '$value',
            autofocus: true,
            keyboardType: TextInputType.number,
            validator: (s) {
              final number = int.tryParse(s ?? '') ?? 0;
              if (number < 1 || number > max) return 'Enter 1 to $max';
              value = number;
              return null;
            },
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
          FilledButton(
            onPressed: () {
              if (form.currentState!.validate()) Navigator.pop(context, value);
            },
            child: const Text('Save'),
          ),
        ],
      ),
    );
    if (result != null) await downloads.command(key, {'value': result});
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('Downloads'),
      actions: [
        IconButton(
          tooltip: 'Refresh storage',
          icon: const Icon(Icons.refresh),
          onPressed: () => downloads.command('start'),
        ),
      ],
    ),
    body: ListenableBuilder(
      listenable: Listenable.merge([downloads, sync.store]),
      builder: (context, _) {
        final state = downloads.state;
        final budget = state['budget'] as int? ?? 20;
        final used = downloads.rows.fold<int>(
          0,
          (sum, e) => sum + (e['bytes'] as int? ?? 0) + (e['previewBytes'] as int? ?? 0),
        );
        final sd = state['sd'] == true;
        return ListView(
          padding: const EdgeInsets.only(bottom: 32),
          children: [
            SwitchListTile(
              title: const Text('Wi-Fi only'),
              subtitle: Text(downloads.wifi ? 'Unmetered Wi-Fi required' : 'Mobile data may be used'),
              value: downloads.wifi,
              onChanged: (v) => downloads.command('wifi', {'value': v}),
            ),
            SwitchListTile(
              title: const Text('Save new downloads to SD card'),
              subtitle: Text(
                sd
                    ? 'SD card'
                    : state['hasCard'] == true
                    ? 'Internal storage'
                    : 'Internal storage · No SD card detected',
              ),
              value: sd,
              onChanged: sd || state['hasCard'] == true ? (v) => downloads.command('sd', {'value': v}) : null,
            ),
            ListTile(
              title: Text('Storage budget · $budget GB'),
              subtitle: Text(
                '${formatSize(used)} used · ${formatSize(state['remaining'] ?? 0)} unreserved\n${formatSize(state['free'] ?? 0)} free on selected storage',
              ),
              trailing: const Icon(Icons.edit_outlined),
              onTap: () => _edit(context, 'budget', 'Storage budget (GB)', budget, 10000),
            ),
            ListTile(
              title: Text('Auto-download next ${downloads.count} files'),
              subtitle: Text('${downloads.folders.length} folders enabled in the browser'),
              trailing: const Icon(Icons.edit_outlined),
              onTap: () => _edit(context, 'count', 'Files to download', downloads.count, 100),
            ),
            const Divider(),
            if (downloads.error case final String message)
              ListTile(
                title: Text(message, style: TextStyle(color: Theme.of(context).colorScheme.error)),
              ),
            if (downloads.rows.isEmpty)
              const ListTile(
                title: Text('No downloads yet'),
                subtitle: Text('Choose a file or folder in the browser to save it here.'),
              ),
            for (final row in downloads.rows) _item(context, row),
          ],
        );
      },
    ),
  );

  Widget _item(BuildContext context, Json row) {
    final file = asFile(row);
    final bytes = row['bytes'] as int? ?? 0;
    final status = row['status'] as String;
    final done = status == 'completed';
    final itemId = downloads.itemIdOf(row) ?? WatchStore.provisionalId(file.fileId);
    final watch = sync.store.item(itemId);
    final busy = status == 'queued' || status == 'active';
    final preparing = status == 'preparing';
    final copy = row['copy'] == true;
    final progress = preparing ? (row['server']?['progress'] as num?)?.toDouble() : bytes / file.sizeBytes;
    void action(String command) => downloads.command(command, {'id': file.fileId});
    return ListTile(
      onTap: done ? () => playFile(context, api, file, downloads, sync: sync, requireLocal: true) : null,
      leading: done ? WatchedIcon(watch, otherwise: Icons.play_circle_outline) : null,
      title: Text(file.name, maxLines: 2, overflow: TextOverflow.ellipsis),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text([status, row['sd'] == true ? 'SD card' : 'Internal', if (copy) 'Smaller copy'].join(' · ')),
          if (row['error'] != null) Text(row['error']),
          if (preparing) ...[
            Text(describePreparation(row, wifiOnly: downloads.wifi)),
            Text('About ${formatSize(file.sizeBytes)}, original ${formatSize(row['original'])}'),
          ] else
            Text('${formatSize(bytes)} / ${formatSize(file.sizeBytes)}'),
          if (done && watch != null) WatchProgress(watch),
          if (!done) LinearProgressIndicator(value: (progress ?? 0).clamp(0, 1)),
          if (copy && (preparing || status == 'failed'))
            TextButton(
              onPressed: () => action('original'),
              child: Text('Download the original instead (${formatSize(row['original'])})'),
            ),
        ],
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (busy)
            IconButton(tooltip: 'Pause', onPressed: () => action('pause'), icon: const Icon(Icons.pause))
          else if (status == 'paused' || status == 'failed')
            IconButton(
              tooltip: status == 'paused' ? 'Resume' : 'Retry',
              onPressed: () => action('resume'),
              icon: const Icon(Icons.refresh),
            ),
          IconButton(
            tooltip: status == 'unavailable'
                ? 'Forget missing copy'
                : done
                ? 'Delete local copy'
                : 'Cancel download',
            onPressed: () => action('remove'),
            icon: Icon(done ? Icons.delete_outline : Icons.close),
          ),
        ],
      ),
    );
  }
}
