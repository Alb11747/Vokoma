import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../media_text.dart';

Color nameColor(String? hex) {
  final rgb = int.tryParse(hex?.replaceFirst('#', '') ?? '', radix: 16);
  if (rgb == null) return const Color(0xffb0bcff);
  var color = Color(0xff000000 | rgb);
  while (color.computeLuminance() < .22) {
    color = Color.lerp(color, Colors.white, .2)!;
  }
  return color;
}

class ChatMessage extends StatelessWidget {
  const ChatMessage({super.key, required this.message, required this.image});
  final Map<String, dynamic> message;
  final Future<Uint8List> Function(String path) image;

  @override
  Widget build(BuildContext context) {
    final deleted = message['deleted'] as bool;
    final parent = message['replyParent'] as Map<String, dynamic>?;
    final style = TextStyle(color: deleted ? Colors.white38 : Colors.white, fontSize: 14, height: 1.35);
    var slot = 0;
    InlineSpan piece(String text, String? path) {
      if (path == null || deleted) return TextSpan(text: text);
      final fallback = mediaText(text, style: style, textScaler: TextScaler.noScaling);
      return WidgetSpan(
        alignment: PlaceholderAlignment.middle,
        child: FutureBuilder<Uint8List>(
          key: ValueKey((slot++, path)),
          future: image(path),
          builder: (context, snapshot) {
            final bytes = snapshot.data;
            if (bytes == null) return fallback;
            return Image.memory(
              bytes,
              height: 20,
              semanticLabel: text,
              frameBuilder: (_, child, frame, _) => frame == null ? fallback : child,
              errorBuilder: (_, _, _) => fallback,
            );
          },
        ),
      );
    }

    final name = message['displayName'] as String;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (parent != null)
            Row(
              children: [
                const Icon(Icons.reply, size: 14, color: Colors.white54),
                const SizedBox(width: 4),
                Expanded(
                  child: mediaText(
                    '${parent['displayName']}  ${parent['text']}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 12, color: Colors.white54),
                  ),
                ),
              ],
            ),
          mediaRichText(
            TextSpan(
              children: [
                for (final badge in message['badges'] as List) ...[
                  piece(badge['name'], badge['image']),
                  const TextSpan(text: ' '),
                ],
                TextSpan(
                  text: '${name.isEmpty ? message['login'] : name}  ',
                  style: TextStyle(
                    fontWeight: FontWeight.bold,
                    color: deleted ? Colors.white38 : nameColor(message['colour']),
                  ),
                ),
                for (final part in message['pieces'] as List) piece(part['text'], part['image']),
              ],
            ),
            style: style,
          ),
        ],
      ),
    );
  }
}
