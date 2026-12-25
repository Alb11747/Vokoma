import 'dart:async';

import 'package:flutter/material.dart';

import '../../../engine/player_engine.dart';
import '../../../format.dart';
import '../../../sync/watch_state.dart';
import '../chapters.dart';

/// The seek bar of the touch controls, with the file's chapters as gaps and
/// watched parts brighter. Part 4 of docs/milestones/PHONE.md adds preview
/// images above the finger.
class SeekBar extends StatefulWidget {
  const SeekBar({
    super.key,
    required this.position,
    required this.duration,
    required this.chapters,
    this.watched = const [],
    required this.onStart,
    required this.onMove,
    required this.onEnd,
    required this.onSeek,
  });

  final Duration position;
  final Duration duration;
  final List<Chapter> chapters;
  final List<WatchRange> watched;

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

  /// The controls can go away under the finger, for example when the network
  /// changes. The drag must still end, or the video would stay paused.
  @override
  void dispose() {
    final position = _drag, onEnd = widget.onEnd;
    if (position != null) scheduleMicrotask(() => onEnd(position));
    super.dispose();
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
    final position = _drag ?? widget.position;
    final fraction = total > Duration.zero ? (position.inMicroseconds / total.inMicroseconds).clamp(0.0, 1.0) : 0.0;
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
          return GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapUp: enabled ? (d) => widget.onSeek(at(d.localPosition)) : null,
            onHorizontalDragStart: enabled
                ? (d) {
                    setState(() => _drag = at(d.localPosition));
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
                CustomPaint(
                  size: Size(width, 36),
                  painter: _BarPainter(
                    fraction: fraction,
                    gaps: [
                      if (enabled)
                        for (final c in widget.chapters)
                          if (c.start > Duration.zero && c.start < total) c.start.inMicroseconds / total.inMicroseconds,
                    ],
                    watched: enabled ? widget.watched : const [],
                    durationMs: total.inMilliseconds,
                    active: _drag != null,
                    color: Theme.of(context).colorScheme.primary,
                  ),
                ),
                if (_drag != null)
                  Positioned(
                    bottom: 40,
                    left: 0,
                    right: 0,
                    child: Align(
                      alignment: Alignment(fraction * 2 - 1, 0),
                      child: _Preview(position: position, chapter: chapterAt(widget.chapters, position)?.title),
                    ),
                  ),
              ],
            ),
          );
        },
      ),
    );
  }
}

class _Preview extends StatelessWidget {
  const _Preview({required this.position, this.chapter});

  final Duration position;
  final String? chapter;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(color: Colors.black87, borderRadius: BorderRadius.circular(6)),
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      child: Text(
        [formatDuration(position), if (chapter?.isNotEmpty ?? false) chapter!].join('  '),
        style: const TextStyle(color: Colors.white, fontFeatures: [FontFeature.tabularFigures()]),
      ),
    ),
  );
}

class _BarPainter extends CustomPainter {
  _BarPainter({
    required this.fraction,
    required this.gaps,
    required this.watched,
    required this.durationMs,
    required this.active,
    required this.color,
  });

  final double fraction;
  final List<double> gaps;
  final List<WatchRange> watched;
  final int durationMs;
  final bool active;
  final Color color;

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
    canvas.drawCircle(Offset(played, y), active ? 10 : 7, Paint()..color = color);
  }

  @override
  bool shouldRepaint(_BarPainter old) =>
      old.fraction != fraction ||
      old.watched != watched ||
      old.durationMs != durationMs ||
      old.active != active ||
      old.color != color ||
      old.gaps.length != gaps.length;
}
