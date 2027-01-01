import 'package:flutter/material.dart';

import '../../api/library.dart';
import '../../format.dart';
import '../../sync/watch_state.dart';
import '../media_text.dart';

/// How a file is named in the library: what tells it apart first.
typedef MediaLabel = ({String title, String? detail});

// The types that the server lists. The name of a synced item has no extension,
// so any other ending belongs to the name.
final _extension = RegExp(r'\.(mkv|mp4|ts|webm|mov|avi|m4v)$', caseSensitive: false);

// As in the server's chat/clock.ts. Any other name is shown as it is.
final _recording = RegExp(r'^\[(\d{4}-\d\d-\d\dT\d\d)-(\d\d)-(\d\d\.\d{3}Z)\] ([a-zA-Z0-9_]{1,25}) - (?=.*\S)');

/// [full] keeps everything that tells two files of the same video apart: the
/// whole name of an episode, the second and the file type of a recording.
MediaLabel labelOf(String name, {SeriesInfo? series, String? displayTitle, bool withSeries = true, bool full = false}) {
  final stem = name.replaceFirst(_extension, '');
  if (series != null) {
    return (
      // A correction can disagree with the folder. The filename still uses the parsed title.
      title: [
        if (displayTitle != null || withSeries || series.details == null) displayTitle ?? series.title,
        ?series.details,
      ].join(' · '),
      detail: full ? name : _withoutSeries(stem, series),
    );
  }
  if (_recording.firstMatch(stem) case final match?) {
    final iso = '${match[1]}:${match[2]}:${match[3]}';
    final start = DateTime.tryParse(iso);
    // Parsing turns February 30 into March 2.
    if (start != null && start.toIso8601String() == iso) {
      return (
        title: stem.substring(match.end),
        detail: [
          start.toLocal().toIso8601String().substring(0, full ? 19 : 16).replaceFirst('T', ' '),
          match[4],
          if (full && stem != name) name.substring(stem.length),
        ].join(' · '),
      );
    }
  }
  return (title: full ? name : stem, detail: null);
}

/// The rest of a file name after the release group, the series and the number,
/// which the title already says. The whole name if it starts differently.
String? _withoutSeries(String stem, SeriesInfo series) {
  final title = series.title.split(RegExp(r'\s+')).map(RegExp.escape).join(r'[\s._]+');
  final prefix = RegExp('^(?:\\[[^\\]]*\\][\\s._]*)*$title(?:[\\s._–—-]+|\$)', caseSensitive: false).firstMatch(stem);
  if (prefix == null) return stem;
  var rest = stem.substring(prefix.end);
  // The number alone can also be a part of the episode's name, as in "4 Days".
  if (series.episode case final episode? when series.special == null) {
    final number = RegExp.escape(episode == episode.truncate() ? '${episode.toInt()}' : '$episode');
    final marker = RegExp(
      '^(?:S\\d{1,2}[\\s._-]*)?(?:E|EP|Episode)?[\\s._]*0*$number(?:v\\d+)?(?:[\\s._]*[–—-]+[\\s._]*|[\\s._]*(?=[\\[(])|\$)',
      caseSensitive: false,
    ).firstMatch(rest);
    rest = rest.substring(marker?.end ?? 0);
  }
  return rest.isEmpty ? null : rest;
}

/// The labels of one folder, in the order of [files]. The series is left out
/// where the folder says it, and equal labels become full ones.
List<MediaLabel> folderLabels(List<FileEntry> files, {required bool isRoot}) {
  final withSeries = isRoot || {for (final f in files) ?f.series?.title}.length > 1;
  MediaLabel label(FileEntry f, {bool full = false}) =>
      labelOf(f.name, series: f.series, displayTitle: f.displayTitle, withSeries: withSeries, full: full);
  // Versions of an episode are the same one even if the rest of the name differs.
  Object identity(FileEntry f) => f.series == null ? label(f) : label(f).title;
  final counts = <Object, int>{};
  for (final f in files) {
    counts.update(identity(f), (n) => n + 1, ifAbsent: () => 1);
  }
  return [for (final f in files) label(f, full: counts[identity(f)]! > 1)];
}

/// `Resume at 9:07 of 24:00`, exactly where the player opens it. A mark set by
/// hand does not change that. Null if it opens at the start.
String? resumeText(WatchItem? item) {
  if (item == null || item.resumeAt.inSeconds == 0) return null;
  final duration = item.durationMs;
  return [
    'Resume at ${formatDuration(item.resumeAt)}',
    if (duration != null && duration > 0) 'of ${formatDuration(Duration(milliseconds: duration))}',
  ].join(' ');
}

class _Progress extends StatelessWidget {
  const _Progress(this.item, {this.color});
  final WatchItem item;
  final Color? color;

  // The text next to it says the same to a screen reader.
  @override
  Widget build(BuildContext context) => item.progress == null
      ? const SizedBox.shrink()
      : ExcludeSemantics(
          child: Padding(
            padding: const EdgeInsets.only(top: 6),
            child: LinearProgressIndicator(
              value: item.progress,
              color: color,
              minHeight: 4,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
        );
}

/// A file in a folder. Names wrap and are never cut: what tells two files
/// apart is often at the end.
class FileRow extends StatelessWidget {
  const FileRow({super.key, required this.file, required this.label, this.watch, required this.onTap});

  final FileEntry file;
  final MediaLabel label;
  final WatchItem? watch;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final watched = watch?.watched ?? false;
    final resume = resumeText(watch);
    final duration =
        file.duration ??
        switch (watch?.durationMs) {
          final int ms => Duration(milliseconds: ms),
          null => null,
        };
    final state = [if (watched) 'Watched', ?resume].join(' · ');
    // The accent is for what is left to watch, so one look finds it.
    final accent = watched ? colors.onSurfaceVariant : colors.primary;
    final status = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text.rich(
          TextSpan(
            children: [
              if (state.isNotEmpty)
                TextSpan(
                  text: '$state · ',
                  style: TextStyle(color: accent),
                ),
              TextSpan(
                text: [
                  if (resume == null && duration != null) formatDuration(duration),
                  formatSize(file.sizeBytes),
                ].join(' · '),
              ),
            ],
          ),
          style: theme.textTheme.bodyMedium?.copyWith(color: colors.onSurfaceVariant),
        ),
        if (resume != null) _Progress(watch!, color: accent),
      ],
    );
    final text = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        mediaText(
          label.title,
          style: theme.textTheme.titleMedium?.copyWith(color: watched ? colors.onSurfaceVariant : null),
        ),
        if (label.detail case final detail?)
          mediaText(detail, style: theme.textTheme.bodyMedium?.copyWith(color: colors.onSurfaceVariant)),
      ],
    );
    return MergeSemantics(
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          child: LayoutBuilder(
            builder: (context, box) {
              final wide = box.maxWidth >= 600;
              return Row(
                crossAxisAlignment: wide ? CrossAxisAlignment.center : CrossAxisAlignment.start,
                children: [
                  Icon(
                    watched
                        ? Icons.check_circle
                        : resume != null
                        ? Icons.play_circle_outline
                        : Icons.movie_outlined,
                    color: watched || resume != null ? colors.primary : colors.onSurfaceVariant,
                  ),
                  const SizedBox(width: 16),
                  if (wide) ...[
                    Expanded(flex: 5, child: text),
                    const SizedBox(width: 24),
                    Expanded(flex: 3, child: status),
                  ] else
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [text, const SizedBox(height: 2), status],
                      ),
                    ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}

/// What to go on with, one below the other on a phone.
class ContinueCards extends StatelessWidget {
  const ContinueCards({super.key, required this.items, required this.onOpen, required this.onOpenFolder});

  final List<WatchItem> items;
  final ValueChanged<WatchItem> onOpen;

  /// Null for an item whose folder cannot be opened.
  final VoidCallback? Function(WatchItem item) onOpenFolder;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final cards = [
        for (final item in items)
          _ContinueCard(item: item, onTap: () => onOpen(item), onOpenFolder: onOpenFolder(item)),
      ];
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: box.maxWidth < 600
            ? Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 12, children: cards)
            : IntrinsicHeight(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 12,
                  children: [for (final card in cards) Expanded(child: card)],
                ),
              ),
      );
    },
  );
}

class _ContinueCard extends StatelessWidget {
  const _ContinueCard({required this.item, required this.onTap, required this.onOpenFolder});

  final WatchItem item;
  final VoidCallback onTap;
  final VoidCallback? onOpenFolder;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final missing = item.file == null;
    // Nothing around a card shows which version of a video this is.
    final label = labelOf(
      item.file?.name ?? item.name,
      series: item.labelSeries,
      displayTitle: item.displayTitle,
      full: true,
    );
    return Card.filled(
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: missing ? null : onTap,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 8, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    mediaText(label.title, style: theme.textTheme.titleMedium),
                    if (label.detail case final detail?)
                      mediaText(detail, style: theme.textTheme.bodySmall?.copyWith(color: colors.onSurfaceVariant)),
                  ],
                ),
              ),
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const SizedBox(height: 8),
                        Text(
                          missing ? 'No longer on the server' : resumeText(item) ?? 'Start from the beginning',
                          style: theme.textTheme.bodyMedium?.copyWith(color: missing ? colors.error : colors.primary),
                        ),
                        _Progress(item),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  if (onOpenFolder != null)
                    IconButton(
                      tooltip: 'Open folder',
                      icon: const Icon(Icons.folder_open_outlined),
                      onPressed: onOpenFolder,
                    )
                  else
                    const SizedBox(height: 48),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
