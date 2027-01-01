import 'dart:math';

import '../api/library.dart';

/// Watch state as it is shown and stored, and the pure functions that put it
/// together. Times named `at` are milliseconds since 1970: on the server's
/// clock in a [WatchItem], on this device's clock in a [Change].

enum RangeKind { played, skimmed }

/// A part of a video that was seen. Milliseconds from the start of the video.
class WatchRange {
  const WatchRange(this.startMs, this.endMs, this.kind, this.at);

  factory WatchRange.fromJson(Map<String, dynamic> json) => WatchRange(
    (json['startMs'] as num).round(),
    (json['endMs'] as num).round(),
    RangeKind.values.byName(json['kind'] as String),
    (json['at'] as num).round(),
  );

  final int startMs;
  final int endMs;
  final RangeKind kind;
  final int at;

  Map<String, Object?> toJson() => {'startMs': startMs, 'endMs': endMs, 'kind': kind.name, 'at': at};

  @override
  bool operator ==(Object other) =>
      other is WatchRange && other.startMs == startMs && other.endMs == endMs && other.kind == kind && other.at == at;
  @override
  int get hashCode => Object.hash(startMs, endMs, kind, at);
  @override
  String toString() => '${kind.name} $startMs-$endMs @$at';
}

/// The folder a file is in, with the kind of its library.
class MediaPlace {
  const MediaPlace(this.rootId, this.folder, {this.kind});

  final String rootId;

  /// Relative to the root, '' for the root itself.
  final String folder;

  /// `anime`, `stream`, `movie` or `tv`. Null when not known yet.
  final String? kind;
}

/// One episode, movie or recording with everything known about watching it.
class WatchItem {
  const WatchItem({
    required this.itemId,
    required this.name,
    this.place,
    this.file,
    this.series,
    this.provisionalSeries,
    this.displayTitle,
    this.durationMs,
    this.position,
    this.watched = false,
    this.markedWatchedAt,
    this.markedUnwatchedAt,
    this.ranges = const [],
  });

  factory WatchItem.fromJson(Map<String, dynamic> json) {
    final series = json['series'] == null ? null : SeriesInfo.fromJson(json['series'] as Map<String, dynamic>);
    final file = json['file'] as Map<String, dynamic>?;
    final position = json['position'] as Map<String, dynamic>?;
    int? number(String key) => (json[key] as num?)?.round();
    return WatchItem(
      itemId: json['itemId'] as String,
      name: json['name'] as String,
      place: MediaPlace(json['rootId'] as String, json['folder'] as String, kind: json['kind'] as String),
      series: series,
      file: file == null
          ? null
          : FileEntry(
              file['name'] as String,
              series: series,
              fileId: file['fileId'] as String,
              sizeBytes: (file['sizeBytes'] as num).round(),
              itemId: json['itemId'] as String,
            ),
      durationMs: number('durationMs'),
      position: position == null
          ? null
          : (ms: (position['positionMs'] as num).round(), at: (position['at'] as num).round()),
      watched: json['watched'] as bool,
      markedWatchedAt: number('markedWatchedAt'),
      markedUnwatchedAt: number('markedUnwatchedAt'),
      ranges: [for (final r in json['ranges'] as List) WatchRange.fromJson(r as Map<String, dynamic>)],
    );
  }

  final String itemId;
  final String name;

  /// Null only for a file whose folder is not known yet.
  final MediaPlace? place;

  /// The file on the server. Null when it is deleted or its disk is away.
  final FileEntry? file;
  final SeriesInfo? series;
  final SeriesInfo? provisionalSeries;
  final String? displayTitle;

  SeriesInfo? get labelSeries => displayTitle == null ? series : series ?? provisionalSeries;
  String get identifyingName => displayTitle == null ? name : [?labelSeries?.details, name].join(' · ');
  final int? durationMs;
  final ({int ms, int at})? position;
  final bool watched;
  final int? markedWatchedAt;
  final int? markedUnwatchedAt;

  /// Sorted, without overlaps.
  final List<WatchRange> ranges;

  bool get isStream => place?.kind == 'stream';

  /// How far into the video the position is, null when unknown.
  double? get progress {
    final position = this.position, duration = durationMs;
    if (position == null || duration == null || duration <= 0) return null;
    return (position.ms / duration).clamp(0.0, 1.0);
  }

  /// Whether the video was left at its very end: in the last 2%, at most a
  /// minute. It then starts from the beginning and is nothing to continue.
  /// A position far beyond the end means that the duration is wrong.
  bool get finished {
    final position = this.position, duration = durationMs;
    if (position == null || duration == null) return false;
    return (duration - position.ms).abs() <= min(60000, duration * 0.02);
  }

  /// Whether to offer going on with it.
  bool get continuable {
    final position = this.position, marked = markedWatchedAt;
    return position != null && !finished && (marked == null || marked < position.at);
  }

  Duration get resumeAt => position == null || finished ? Duration.zero : Duration(milliseconds: position!.ms);
}

/// What the start screen offers to go on with: the last unfinished stream and
/// the last unfinished anime, movie or episode, the most recent first.
/// [recent] is sorted, newest first.
List<WatchItem> itemsToContinue(List<WatchItem> recent) {
  final unfinished = recent.where((i) => i.continuable);
  return [?unfinished.where((i) => i.isStream).firstOrNull, ?unfinished.where((i) => !i.isStream).firstOrNull]
    ..sort((a, b) => b.position!.at.compareTo(a.position!.at));
}

/// Something the user did on this device. [at] is on this device's clock.
sealed class Change {
  const Change(this.at);
  final int at;
}

class PositionChange extends Change {
  const PositionChange(super.at, this.positionMs, this.durationMs);
  final int positionMs;
  final int? durationMs;
}

class RangeChange extends Change {
  const RangeChange(super.at, this.kind, this.startMs, this.endMs);
  final RangeKind kind;
  final int startMs;
  final int endMs;
}

class MarkChange extends Change {
  const MarkChange(super.at, {required this.watched});
  final bool watched;
}

/// Puts this device's unsent [changes] on top of the [item] the server sent,
/// by the same rules as the server. [clockOffset] is the server's clock minus
/// this device's.
///
/// What is watched because enough was seen stays the server's decision, so all
/// devices agree; only a mark set by hand shows at once.
WatchItem applyChanges(WatchItem item, Iterable<Change> changes, {int clockOffset = 0}) {
  if (changes.isEmpty) return item;
  var position = item.position;
  var duration = item.durationMs;
  var marked = item.markedWatchedAt;
  var reset = item.markedUnwatchedAt;
  var newReset = false;
  final added = <WatchRange>[];
  for (final change in changes) {
    final at = change.at + clockOffset;
    switch (change) {
      case PositionChange(:final positionMs, :final durationMs):
        duration ??= durationMs;
        if (position == null || at >= position.at) position = (ms: positionMs, at: at);
      case RangeChange(:final kind, :final startMs, :final endMs):
        added.add(WatchRange(startMs, endMs, kind, at));
      case MarkChange(watched: true):
        marked = max(marked ?? at, at);
      case MarkChange(watched: false):
        if (reset == null || at > reset) {
          reset = at;
          newReset = true;
        }
    }
  }
  bool live(int at) => reset == null || at > reset;
  if (marked != null && !live(marked)) marked = null;
  return WatchItem(
    itemId: item.itemId,
    name: item.name,
    place: item.place,
    file: item.file,
    series: item.series,
    provisionalSeries: item.provisionalSeries,
    displayTitle: item.displayTitle,
    durationMs: duration,
    position: position,
    watched: marked != null || (item.watched && !newReset),
    markedWatchedAt: marked,
    markedUnwatchedAt: reset,
    ranges: added.isEmpty && !newReset ? item.ranges : joinRanges([...item.ranges, ...added].where((r) => live(r.at))),
  );
}

/// Joins ranges that touch, which keep the later time. Played wins over
/// skimmed. Sorted and without overlaps, like `joinRanges` on the server.
List<WatchRange> joinRanges(Iterable<WatchRange> ranges) {
  List<WatchRange> joined(RangeKind kind) {
    final result = <WatchRange>[];
    final sorted = ranges.where((r) => r.kind == kind && r.endMs > r.startMs).toList()
      ..sort((a, b) => a.startMs.compareTo(b.startMs));
    for (final r in sorted) {
      final last = result.lastOrNull;
      if (last != null && r.startMs <= last.endMs) {
        result.last = WatchRange(last.startMs, max(last.endMs, r.endMs), kind, max(last.at, r.at));
      } else {
        result.add(r);
      }
    }
    return result;
  }

  final played = joined(RangeKind.played);
  final skimmed = <WatchRange>[];
  var first = 0;
  for (final r in joined(RangeKind.skimmed)) {
    var start = r.startMs;
    while (first < played.length && played[first].endMs <= start) {
      first++;
    }
    for (var i = first; i < played.length && played[i].startMs < r.endMs; i++) {
      if (played[i].startMs > start) skimmed.add(WatchRange(start, played[i].startMs, r.kind, r.at));
      start = played[i].endMs;
    }
    if (start < r.endMs) skimmed.add(WatchRange(start, r.endMs, r.kind, r.at));
  }
  return [...played, ...skimmed]..sort((a, b) => a.startMs.compareTo(b.startMs));
}
