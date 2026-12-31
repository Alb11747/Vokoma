import 'package:flutter/material.dart';

import '../../api/api.dart';
import '../media_text.dart';

class AnimeTitleDialog extends StatefulWidget {
  const AnimeTitleDialog({super.key, required this.folder, required this.file, required this.save});

  final String folder;
  final FileEntry file;
  final Future<void> Function(String?) save;

  @override
  State<AnimeTitleDialog> createState() => _AnimeTitleDialogState();
}

class _AnimeTitleDialogState extends State<AnimeTitleDialog> {
  late final _title = TextEditingController(text: widget.file.displayTitle ?? widget.file.series!.title);
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _title.dispose();
    super.dispose();
  }

  Future<void> _save(String? title) async {
    if (_saving) return;
    if (title != null &&
        (title.isEmpty || title.length > 200 || RegExp(r'[\p{Cc}\p{Cs}\p{Zl}\p{Zp}]', unicode: true).hasMatch(title))) {
      setState(() => _error = 'Enter a single line of 1 to 200 characters.');
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await widget.save(title);
      if (mounted) Navigator.pop(context, true);
    } on Exception catch (error) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = switch (error) {
          ApiException(statusCode: 404 || 409) => 'This item changed. Reload the folder and try again.',
          _ => 'Could not confirm the change. Check your connection and try again.',
        };
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final file = widget.file;
    final series = file.series!;
    final theme = Theme.of(context);
    return PopScope(
      canPop: !_saving,
      child: AlertDialog(
        constraints: const BoxConstraints(minWidth: 280, maxWidth: 560),
        scrollable: true,
        title: const Text('Edit display title'),
        content: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            mediaText(widget.folder, style: theme.textTheme.bodySmall),
            mediaText(file.name),
            const SizedBox(height: 16),
            mediaText('Parsed as ${series.title}', style: theme.textTheme.titleMedium),
            Text(series.season == null ? 'Season unknown' : 'Season ${series.season}'),
            const SizedBox(height: 8),
            Text(
              series.season == null
                  ? 'All files in this group without a detected season share this title across folders, including specials and future additions.'
                  : 'This title applies across folders to all files in this group and season, including specials and future additions.',
            ),
            const SizedBox(height: 20),
            if (file.displayTitle case final saved?) ...[mediaText('Saved title: $saved'), const SizedBox(height: 12)],
            TextField(
              controller: _title,
              enabled: !_saving,
              decoration: const InputDecoration(labelText: 'Display title', border: OutlineInputBorder()),
              onSubmitted: (value) => _save(value.trim()),
            ),
            if (_error case final error?) ...[
              const SizedBox(height: 8),
              Text(error, style: TextStyle(color: theme.colorScheme.error)),
            ],
          ],
        ),
        actions: [
          if (file.displayTitle != null)
            TextButton(onPressed: _saving ? null : () => _save(null), child: const Text('Clear')),
          TextButton(onPressed: _saving ? null : () => Navigator.pop(context), child: const Text('Cancel')),
          FilledButton(
            onPressed: _saving ? null : () => _save(_title.text.trim()),
            child: Text(_saving ? 'Saving…' : 'Save'),
          ),
        ],
      ),
    );
  }
}
