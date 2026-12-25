import 'package:flutter/material.dart';

import '../../sync/watch_state.dart';

/// A check mark for a watched video, else the icon [otherwise].
class WatchedIcon extends StatelessWidget {
  const WatchedIcon(this.item, {super.key, required this.otherwise});

  final WatchItem? item;
  final IconData otherwise;

  @override
  Widget build(BuildContext context) => item?.watched ?? false
      ? Icon(Icons.check_circle, semanticLabel: 'Watched', color: Theme.of(context).colorScheme.primary)
      : Icon(otherwise);
}

/// How far into a video the user is; nothing for one at its start or end.
class WatchProgress extends StatelessWidget {
  const WatchProgress(this.item, {super.key});

  final WatchItem item;

  @override
  Widget build(BuildContext context) {
    final progress = item.progress;
    if (progress == null || !item.continuable) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: LinearProgressIndicator(
        value: progress,
        minHeight: 3,
        borderRadius: BorderRadius.circular(2),
        semanticsLabel: 'Watched up to',
      ),
    );
  }
}
