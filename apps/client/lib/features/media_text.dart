import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

const _family = 'Vokoma Japanese';
final _japanese = RegExp(r'[\u3000-\u30ff\u31f0-\u31ff\u4e00-\u9fff\uff01-\uffef𠮟]', unicode: true);
Future<void>? _loading;
bool _ready = false;

Future<void> _load() async {
  try {
    final loader = FontLoader(_family)..addFont(rootBundle.load('japanese/regular.woff2'));
    await loader.load().timeout(const Duration(seconds: 15));
    _ready = true;
  } catch (error) {
    _loading = null;
    debugPrint('Could not load Japanese text: ${error.runtimeType}');
    rethrow;
  }
}

/// Theme styles can opt out of inheritance, so set the fallback directly on
/// the label. Registering a font in pubspec would delay Latin-only pages.
Widget mediaText(String text, {TextStyle? style, int? maxLines, TextOverflow? overflow, TextScaler? textScaler}) =>
    _label(text, style, (s) => Text(text, style: s, maxLines: maxLines, overflow: overflow, textScaler: textScaler));

Widget mediaRichText(TextSpan span, {required TextStyle style}) =>
    _label(kIsWeb ? span.toPlainText() : '', style, (s) => Text.rich(span, style: s));

Widget _label(String text, TextStyle? style, Widget Function(TextStyle?) build) {
  if (!kIsWeb || !_japanese.hasMatch(text)) return build(style);
  final label = build((style ?? const TextStyle()).copyWith(fontFamilyFallback: const [_family]));
  if (_ready) return label;
  return FutureBuilder<void>(
    future: _loading ??= _load(),
    // Wait before layout so CanvasKit doesn't request its own CJK subsets.
    builder: (_, snapshot) => snapshot.connectionState == ConnectionState.done ? label : const Text('…'),
  );
}
