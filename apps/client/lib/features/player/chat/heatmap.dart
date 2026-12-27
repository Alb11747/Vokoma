import 'dart:math';

import 'package:flutter/material.dart';

/// Clip at the upper tail of active bins before smoothing so a single raid
/// cannot drown out quieter stretches, even in a mostly silent recording.
List<double> activity(List<int> counts) {
  final active = counts.where((n) => n > 0).toList()..sort();
  if (active.isEmpty) return const [];
  final cap = active[((active.length - 1) * .98).floor()];
  double at(int i) => sqrt(min(counts[i.clamp(0, counts.length - 1)], cap) / cap);
  return List.generate(counts.length, (i) => (at(i - 1) + 2 * at(i) + at(i + 1)) / 4);
}

class ChatHeatmap extends CustomPainter {
  ChatHeatmap(this.values);
  final List<double> values;

  @override
  void paint(Canvas canvas, Size size) {
    final path = Path()..moveTo(0, size.height);
    // Keep local peaks when many five-second bins share a pixel.
    final steps = min(values.length, size.width.ceil());
    for (var i = 0; i < steps; i++) {
      var peak = 0.0;
      for (var j = i * values.length ~/ steps; j < (i + 1) * values.length ~/ steps; j++) {
        peak = max(peak, values[j]);
      }
      final x = size.width * (i + .5) / steps;
      final y = size.height * (1 - peak);
      path.quadraticBezierTo(x, y, size.width * (i + 1) / steps, y);
    }
    path.lineTo(size.width, size.height);
    canvas.drawPath(path, Paint()..color = Colors.white30);
  }

  @override
  bool shouldRepaint(ChatHeatmap old) => values != old.values;
}
