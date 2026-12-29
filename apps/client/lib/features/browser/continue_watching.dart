import 'package:flutter/material.dart';

import '../../format.dart';
import '../../sync/watch_state.dart';
import '../player/broadcast.dart';
import '../player/player_settings.dart';

/// Display-only projection. Keep the original item as the lookup key so
/// lastHere still finds the group even if another device moved to a sibling.
List<WatchItem> projectRecent(List<WatchItem> recent, Map<String, BroadcastTimeline> groups) => [
  for (final item in recent)
    if (groups[item.itemId] case final group?)
      _BroadcastCard(item, group, group.latestPosition(recent)!)
    else
      item,
];

class _BroadcastCard extends WatchItem {
  _BroadcastCard(WatchItem item, this.group, ({int ms, int at}) position)
    : super(
        itemId: item.itemId,
        name: item.name,
        file: item.file,
        place: item.place,
        position: position,
        durationMs: group.durationMs,
        watched: group.watched,
      );

  final BroadcastTimeline group;

  @override
  bool get continuable => !group.completeAt(position!.ms);
}

/// What the start screen offers to go on with: the last unfinished stream and
/// the last unfinished anime, movie or episode, the most recent first.
/// [recent] is sorted, newest first.
List<WatchItem> itemsToContinue(List<WatchItem> recent) {
  final unfinished = recent.where((i) => i.continuable);
  return [?unfinished.where((i) => i.isStream).firstOrNull, ?unfinished.where((i) => !i.isStream).firstOrNull]
    ..sort((a, b) => b.position!.at.compareTo(a.position!.at));
}

/// What the app opens when it starts, or null for the start screen.
///
/// Only the very last video counts. If that was finished, opening an older one
/// would surprise.
///
/// A video that is not saved on this device needs an unmetered network
/// ([unmetered] is null without any) and a server that was not just found to
/// be unreachable. Not even "always stream on mobile data" changes that: the
/// user has not asked for this video yet.
WatchItem? itemToOpen(
  List<WatchItem> recent, {
  required OnStart onStart,
  required String? lastHere,
  required bool Function(WatchItem item) isSaved,
  required bool? unmetered,
  required bool serverReachable,
}) {
  final item = switch (onStart) {
    OnStart.lastAnywhere => recent.firstOrNull,
    OnStart.lastHere => recent.where((i) => i.itemId == lastHere).firstOrNull,
    OnStart.startScreen => null,
  };
  if (item == null || !item.continuable) return null;
  if (isSaved(item)) return item;
  return item.file != null && unmetered == true && serverReachable ? item : null;
}

/// The "Continue" row of the start screen.
class ContinueRow extends StatelessWidget {
  const ContinueRow({super.key, required this.items, required this.isSaved, required this.onOpen});

  final List<WatchItem> items;
  final bool Function(WatchItem item) isSaved;
  final ValueChanged<WatchItem> onOpen;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
    child: IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final (i, item) in items.indexed) ...[
            if (i > 0) const SizedBox(width: 12),
            Expanded(
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 148),
                child: _Card(item: item, saved: isSaved(item), onTap: () => onOpen(item)),
              ),
            ),
          ],
        ],
      ),
    ),
  );
}

class _Card extends StatelessWidget {
  const _Card({required this.item, required this.saved, required this.onTap});

  final WatchItem item;
  final bool saved;
  final VoidCallback onTap;

  static const _kinds = {'stream': 'Stream', 'anime': 'Anime', 'movie': 'Movie', 'tv': 'TV'};

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final faded = theme.colorScheme.onSurfaceVariant;
    final missing = item.file == null && !saved;
    final position = formatDuration(Duration(milliseconds: item.position!.ms));
    final caption = [_kinds[item.place?.kind], item.place?.folder.split('/').last].nonNulls.where((s) => s.isNotEmpty);
    return Card.filled(
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      caption.join(' · '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelMedium?.copyWith(color: faded),
                    ),
                  ),
                  if (saved) Icon(Icons.offline_pin, size: 18, color: faded, semanticLabel: 'Saved on this device'),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                item.name,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.titleSmall?.copyWith(color: missing ? faded : null),
              ),
              const Spacer(),
              const SizedBox(height: 10),
              Text(
                missing
                    ? 'No longer on the server'
                    : item.durationMs == null
                    ? position
                    : '$position / ${formatDuration(Duration(milliseconds: item.durationMs!))}',
                style: theme.textTheme.bodySmall?.copyWith(color: missing ? theme.colorScheme.error : faded),
              ),
              const SizedBox(height: 6),
              LinearProgressIndicator(value: item.progress ?? 0, minHeight: 3, borderRadius: BorderRadius.circular(2)),
            ],
          ),
        ),
      ),
    );
  }
}
