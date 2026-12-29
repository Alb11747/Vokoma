import 'dart:math';

import '../../api/api.dart';
import '../../sync/watch_state.dart';
import 'watch_tracker.dart';

typedef BroadcastPart = ({String itemId, String fileId, int durationMs, int offsetMs});
typedef PartPosition = ({BroadcastPart part, int positionMs});

bool broadcastCandidate(String name) => RegExp(r'^\[\d{4}-\d\d-\d\dT').hasMatch(name);

extension BroadcastApi on Api {
  /// Call once when opening an item. Keep the returned snapshot through all
  /// file switches, even if a later lookup returns a different revision.
  /// Null means play the requested item alone. Other errors propagate.
  Future<BroadcastTimeline?> broadcast(String itemId) async {
    if (!_validId(itemId)) throw ArgumentError.value(itemId, 'itemId');
    final json = await broadcastMetadata(itemId);
    return json == null ? null : BroadcastTimeline.fromJson(itemId, json);
  }
}

// IDs are opaque path segments. In particular a provisional local file: ID
// cannot identify an item in a verified server response.
bool _validId(String id) => RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(id);

/// One immutable mapping between broadcast time and existing per-item state.
/// All positions are milliseconds. Only the server decides [watched].
final class BroadcastTimeline {
  BroadcastTimeline._(this.revision, this.durationMs, this.watched, this.parts);

  final String revision;
  final int durationMs;
  final bool watched;
  final List<BroadcastPart> parts;

  factory BroadcastTimeline.fromJson(String itemId, Map<String, dynamic> json) {
    final revision = json['revision'], duration = json['durationMs'], watched = json['watched'], rows = json['parts'];
    // Keep millisecond arithmetic exact on web as well as native clients.
    if (revision is! String ||
        revision.trim().isEmpty ||
        watched is! bool ||
        duration is! int ||
        duration <= 0 ||
        duration > 9007199254740991 ||
        rows is! List ||
        rows.length < 2) {
      throw const FormatException('Invalid broadcast metadata');
    }

    final items = <String>{}, files = <String>{};
    final parts = <BroadcastPart>[];
    var offset = 0;
    for (final row in rows) {
      if (row case {'itemId': String item, 'fileId': String file, 'durationMs': int length, 'offsetMs': int start}) {
        // Check against the remaining duration before adding to avoid overflow.
        if (!_validId(item) ||
            !_validId(file) ||
            !items.add(item) ||
            !files.add(file) ||
            start != offset ||
            length <= 0 ||
            length > duration - offset) {
          throw const FormatException('Invalid broadcast part');
        }
        parts.add((itemId: item, fileId: file, durationMs: length, offsetMs: start));
        offset += length;
      } else {
        throw const FormatException('Incomplete broadcast part');
      }
    }
    if (offset != duration || !items.contains(itemId)) {
      throw const FormatException('Incomplete broadcast membership');
    }
    return BroadcastTimeline._(revision, duration, watched, List.unmodifiable(parts));
  }

  BroadcastPart _part(String itemId) =>
      parts.firstWhere((p) => p.itemId == itemId, orElse: () => throw ArgumentError.value(itemId, 'itemId'));

  /// Seek or create a bookmark. An internal boundary belongs to the next
  /// file, while the final endpoint belongs to the last file.
  PartPosition locate(int globalMs) {
    RangeError.checkValueInInterval(globalMs, 0, durationMs, 'globalMs');
    final part = parts.lastWhere((p) => p.offsetMs <= globalMs);
    return (part: part, positionMs: globalMs - part.offsetMs);
  }

  /// Pass this to WatchTracker.position for every sample from the active
  /// file. Clamp before adding the offset so decoder drift cannot count as
  /// playback of either neighbour. Use locate for intentional seeks.
  Duration enginePosition(String activeItemId, Duration local) {
    final part = _part(activeItemId);
    final ms = min(part.durationMs, max(0, local.inMilliseconds));
    return Duration(milliseconds: part.offsetMs + ms);
  }

  /// Project a validated local position or bookmark for display. Keep the original
  /// bookmark and its ID alongside this value for edits and deletion.
  int globalMs(String itemId, int positionMs) {
    final part = _part(itemId);
    return part.offsetMs + RangeError.checkValueInInterval(positionMs, 0, part.durationMs, 'positionMs');
  }

  /// Edit within the original owner, including its exact end. Reassigning
  /// that endpoint through locate would move the bookmark to another item.
  int bookmarkLocalMs(String ownerItemId, int globalMs) {
    final part = _part(ownerItemId);
    return RangeError.checkValueInInterval(globalMs - part.offsetMs, 0, part.durationMs, 'positionMs');
  }

  /// Use raw positions, since finishing an intermediate file is not finishing
  /// the broadcast. Equal timestamps at a file switch prefer the later part.
  int? latestResumeMs(Iterable<WatchItem> items) => latestPosition(items)?.ms;

  ({int ms, int at})? latestPosition(Iterable<WatchItem> items) {
    int? latestAt, result;
    for (final item in items) {
      final position = item.position;
      if (position == null) continue;
      final part = parts.where((p) => p.itemId == item.itemId).firstOrNull;
      if (part == null) continue;
      final ms = part.offsetMs + position.ms.clamp(0, part.durationMs).toInt();
      if (latestAt == null || position.at > latestAt || (position.at == latestAt && ms > result!)) {
        latestAt = position.at;
        result = ms;
      }
    }
    return latestAt == null ? null : (ms: result!, at: latestAt);
  }

  // Apply the usual near-end rule only inside the last file. Even a very
  // short last part has a playable start at the preceding endpoint.
  bool completeAt(int ms) =>
      watched || ms == durationMs || (ms > parts.last.offsetMs && durationMs - ms <= min(60000, durationMs * .02));

  /// Feed one [WatchTracker] global positions and jumps, then split its
  /// take() output. This applies the 45 s limit once per jump, even across
  /// several files. Scrubs never produce ranges.
  Map<String, List<SeenRange>> split(Iterable<SeenRange> seen) {
    final byItem = <String, List<SeenRange>>{};
    for (final range in seen) {
      RangeError.checkValueInInterval(range.startMs, 0, durationMs, 'startMs');
      RangeError.checkValueInInterval(range.endMs, range.startMs, durationMs, 'endMs');
      for (final part in parts) {
        if (part.offsetMs >= range.endMs) break;
        final start = max(0, range.startMs - part.offsetMs);
        final end = min(part.durationMs, range.endMs - part.offsetMs);
        if (start < end) {
          (byItem[part.itemId] ??= []).add((startMs: start, endMs: end, kind: range.kind));
        }
      }
    }
    return byItem;
  }

  /// Historical ranges can predate a duration correction. Display only
  /// their intersection with this part, leaving the stored range intact.
  WatchRange? globalRange(String itemId, WatchRange range) {
    final part = _part(itemId);
    final start = max(0, range.startMs);
    final end = min(part.durationMs, range.endMs);
    if (start >= end) return null;
    return WatchRange(part.offsetMs + start, part.offsetMs + end, range.kind, range.at);
  }
}
