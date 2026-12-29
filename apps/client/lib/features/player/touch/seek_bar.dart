import 'dart:async';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../../engine/player_engine.dart';
import '../../../format.dart';
import '../../../sync/watch_state.dart';
import '../../../sync/watch_store.dart';
import '../broadcast.dart';
import '../chapters.dart';
import '../chat/heatmap.dart';
import '../previews.dart';

/// The seek bar, with the file's chapters as gaps, watched parts brighter and
/// bookmarks marked below it. While a finger moves on it or the mouse is over it, the time and a preview
/// image are above it.
class SeekBar extends StatefulWidget {
  const SeekBar({
    super.key,
    required this.position,
    required this.duration,
    required this.chapters,
    this.timeline,
    this.activePart,
    this.watched = const [],
    this.bookmarks = const [],
    this.heatmap = const [],
    this.previews,
    this.shape,
    required this.onStart,
    required this.onMove,
    required this.onEnd,
    required this.onSeek,
  });

  final Duration position;
  final Duration duration;
  final List<Chapter> chapters;
  final BroadcastTimeline? timeline;
  final BroadcastPart? activePart;
  final List<WatchRange> watched;
  final List<Bookmark> bookmarks;
  final List<double> heatmap;

  final Previews? previews;

  /// Width of the video by its height, if known.
  final double? shape;

  /// A drag: [onStart], any number of [onMove], then [onEnd].
  final VoidCallback onStart;
  final ValueChanged<Duration> onMove;
  final ValueChanged<Duration> onEnd;

  /// A tap on the bar.
  final ValueChanged<Duration> onSeek;

  @override
  State<SeekBar> createState() => _SeekBarState();
}

class _SeekBarState extends State<SeekBar> {
  Duration? _drag;

  /// The place under the mouse.
  Duration? _hover;

  /// The controls can go away under the finger, for example when the network
  /// changes. The drag must still end, or the video would stay paused.
  @override
  void dispose() {
    final position = _drag, onEnd = widget.onEnd;
    if (position != null) scheduleMicrotask(() => onEnd(position));
    super.dispose();
  }

  int _timeMs(Bookmark b) => widget.timeline?.globalMs(b.itemId, b.positionMs) ?? b.positionMs;

  /// The name of the bookmark at [shown], as near as a mouse can point.
  String? _bookmarkAt(Duration shown, double width) {
    final near = widget.duration * (6 / width);
    int distance(Bookmark b) => (_timeMs(b) - shown.inMilliseconds).abs();
    final named = widget.bookmarks.where((b) => b.name.isNotEmpty && distance(b) <= near.inMilliseconds);
    return named.isEmpty ? null : named.reduce((a, b) => distance(b) < distance(a) ? b : a).name;
  }

  void _end() {
    final position = _drag;
    if (position == null) return;
    setState(() => _drag = null);
    widget.onEnd(position);
  }

  @override
  Widget build(BuildContext context) {
    final total = widget.duration;
    final part = widget.activePart;
    final position = _drag ?? widget.position;
    final fraction = total > Duration.zero ? (position.inMicroseconds / total.inMicroseconds).clamp(0.0, 1.0) : 0.0;
    final shown = _drag ?? _hover;
    void step(int seconds) => widget.onSeek(position + Duration(seconds: seconds));
    return Semantics(
      slider: true,
      label: 'Seek bar',
      value: formatDuration(position),
      increasedValue: formatDuration(position + const Duration(seconds: 10)),
      decreasedValue: formatDuration(position - const Duration(seconds: 10)),
      onIncrease: () => step(10),
      onDecrease: () => step(-10),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final width = constraints.maxWidth;
          Duration at(Offset local) => total * (local.dx / width).clamp(0.0, 1.0);
          final enabled = total > Duration.zero;
          return MouseRegion(
            cursor: enabled ? SystemMouseCursors.click : MouseCursor.defer,
            onEnter: (_) => widget.previews?.retry(),
            onHover: enabled ? (e) => setState(() => _hover = at(e.localPosition)) : null,
            onExit: (_) => setState(() => _hover = null),
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTapUp: enabled ? (d) => widget.onSeek(at(d.localPosition)) : null,
              onHorizontalDragStart: enabled
                  ? (d) {
                      setState(() {
                        _drag = at(d.localPosition);
                        _hover = null;
                      });
                      widget.onStart();
                      widget.onMove(_drag!);
                    }
                  : null,
              onHorizontalDragUpdate: enabled
                  ? (d) {
                      setState(() => _drag = at(d.localPosition));
                      widget.onMove(_drag!);
                    }
                  : null,
              onHorizontalDragEnd: (_) => _end(),
              onHorizontalDragCancel: _end,
              child: Stack(
                clipBehavior: Clip.none,
                children: [
                  if (widget.heatmap.isNotEmpty)
                    Positioned(
                      bottom: 20,
                      left: part == null ? 0 : width * part.offsetMs / total.inMilliseconds,
                      width: part == null ? width : width * part.durationMs / total.inMilliseconds,
                      height: 24,
                      child: IgnorePointer(
                        child: RepaintBoundary(child: CustomPaint(painter: ChatHeatmap(widget.heatmap))),
                      ),
                    ),
                  CustomPaint(
                    size: Size(width, 36),
                    painter: _BarPainter(
                      fraction: fraction,
                      gaps: [
                        if (enabled)
                          for (final c in widget.chapters)
                            if (c.start > Duration.zero && c.start < total)
                              c.start.inMicroseconds / total.inMicroseconds,
                      ],
                      marks: [
                        if (enabled)
                          for (final b in widget.bookmarks)
                            if (_timeMs(b) <= total.inMilliseconds) _timeMs(b) / total.inMilliseconds,
                      ],
                      watched: enabled ? widget.watched : const [],
                      durationMs: total.inMilliseconds,
                      active: _drag != null,
                      color: Theme.of(context).colorScheme.primary,
                      markColor: Theme.of(context).colorScheme.tertiary,
                    ),
                  ),
                  if (shown != null && enabled)
                    Positioned(
                      bottom: 40,
                      left: 0,
                      right: 0,
                      child: Align(
                        alignment: Alignment((shown.inMicroseconds / total.inMicroseconds).clamp(0.0, 1.0) * 2 - 1, 0),
                        child: _Preview(
                          position: shown,
                          label: _bookmarkAt(shown, width) ?? chapterAt(widget.chapters, shown)?.title,
                          previews: widget.previews,
                          shape: widget.shape,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}

class _Preview extends StatefulWidget {
  const _Preview({required this.position, this.label, this.previews, this.shape});

  final Duration position;

  /// The name of the bookmark or chapter there.
  final String? label;
  final Previews? previews;
  final double? shape;

  @override
  State<_Preview> createState() => _PreviewState();
}

/// Lives as long as the drag or the visit of the mouse.
class _PreviewState extends State<_Preview> {
  /// The picture shown last. A handle of its own, because [Previews] disposes
  /// sheets that it drops.
  ui.Image? _last;
  Rect _lastPlace = Rect.zero;

  @override
  void dispose() {
    _last?.dispose();
    super.dispose();
  }

  /// The exact picture, or the last one while that is on its way.
  _FramePainter _painter(PreviewFrame? frame) {
    final image = frame?.image;
    if (frame != null && image != null) {
      if (!(_last?.isCloneOf(image) ?? false)) {
        _last?.dispose();
        _last = image.clone();
      }
      _lastPlace = frame.place;
    }
    return _FramePainter(_last, _lastPlace, exact: image != null);
  }

  /// The images have 320 x 180 pixels, so they do not gain from more space.
  static const _space = Size(192, 108);

  @override
  Widget build(BuildContext context) {
    final label = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      child: Text(
        [formatDuration(widget.position), if (widget.label?.isNotEmpty ?? false) widget.label!].join('  '),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(color: Colors.white, fontFeatures: [FontFeature.tabularFigures()]),
      ),
    );
    return DecoratedBox(
      decoration: BoxDecoration(color: Colors.black87, borderRadius: BorderRadius.circular(6)),
      child: switch (widget.previews) {
        null => label,
        final previews => ListenableBuilder(
          listenable: previews,
          builder: (context, _) {
            final frame = previews.frame(widget.position);
            // Nor does the last one go when the next cannot be loaded.
            if (frame == null && _last == null) return label;
            // The server stretches every image to one size.
            final shape = widget.shape ?? 16 / 9;
            final width = min(_space.width, _space.height * shape);
            return Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                ClipRRect(
                  borderRadius: const BorderRadius.vertical(top: Radius.circular(6)),
                  child: CustomPaint(size: Size(width, width / shape), painter: _painter(frame)),
                ),
                ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: _space.width),
                  child: label,
                ),
              ],
            );
          },
        ),
      },
    );
  }
}

class _FramePainter extends CustomPainter {
  _FramePainter(this.image, this.place, {required this.exact});

  /// Null for an empty box, which must be visible on a black video.
  final ui.Image? image;
  final Rect place;

  /// False while another picture stands in for the right one; it is dimmed.
  final bool exact;

  @override
  void paint(Canvas canvas, Size size) {
    final image = this.image;
    if (image == null) {
      canvas.drawRect(Offset.zero & size, Paint()..color = Colors.white24);
      return;
    }
    // Half a pixel less, or the edge of the next image would shine through.
    canvas.drawImageRect(
      image,
      place.deflate(0.5),
      Offset.zero & size,
      Paint()
        ..filterQuality = FilterQuality.medium
        ..color = Colors.black.withValues(alpha: exact ? 1 : 0.6),
    );
  }

  @override
  bool shouldRepaint(_FramePainter old) => old.image != image || old.place != place || old.exact != exact;
}

class _BarPainter extends CustomPainter {
  _BarPainter({
    required this.fraction,
    required this.gaps,
    required this.marks,
    required this.watched,
    required this.durationMs,
    required this.active,
    required this.color,
    required this.markColor,
  });

  final double fraction;
  final List<double> gaps;

  /// The bookmarks.
  final List<double> marks;
  final List<WatchRange> watched;
  final int durationMs;
  final bool active;
  final Color color;
  final Color markColor;

  @override
  void paint(Canvas canvas, Size size) {
    final y = size.height / 2;
    final half = active ? 3.0 : 2.0;
    const gap = 1.5;
    final played = fraction * size.width;
    final edges = [0.0, for (final g in gaps) g * size.width, size.width];
    void segment(double from, double to, Color color) {
      if (to > from) canvas.drawRect(Rect.fromLTRB(from, y - half, to, y + half), Paint()..color = color);
    }

    for (var i = 0; i + 1 < edges.length; i++) {
      final from = edges[i] + (i == 0 ? 0 : gap);
      final to = edges[i + 1] - (i + 2 == edges.length ? 0 : gap);
      segment(from, to, Colors.white24);
      segment(from, to < played ? to : played, color.withValues(alpha: 0.45));
      // Skimmed parts count as watched but look a little darker.
      for (final r in watched) {
        final start = (r.startMs / durationMs * size.width).clamp(from, to);
        final end = (r.endMs / durationMs * size.width).clamp(from, to);
        final alpha = r.kind == RangeKind.played ? 1.0 : 0.75;
        segment(start, end < played ? end : played, color.withValues(alpha: alpha));
        segment(start > played ? start : played, end, Colors.white.withValues(alpha: alpha * 0.8));
      }
    }
    // Below the bar, where neither the handle nor the chat activity hides them.
    for (final mark in marks) {
      final x = mark * size.width;
      canvas.drawPath(
        Path()..addPolygon([Offset(x, y + 6), Offset(x + 4, y + 14), Offset(x - 4, y + 14)], true),
        Paint()..color = markColor,
      );
    }
    canvas.drawCircle(Offset(played, y), active ? 10 : 7, Paint()..color = color);
  }

  @override
  bool shouldRepaint(_BarPainter old) =>
      old.fraction != fraction ||
      old.watched != watched ||
      old.durationMs != durationMs ||
      old.active != active ||
      old.color != color ||
      old.markColor != markColor ||
      !listEquals(old.marks, marks) ||
      old.gaps.length != gaps.length;
}
