import '../../engine/player_engine.dart';

/// A part of the video the user can jump over.
class SkipSection {
  const SkipSection(this.label, this.start, this.end);

  final String label;
  final Duration start;
  final Duration end;

  /// Whether the button makes sense at [position]. Not in the last seconds,
  /// when it would save nothing.
  bool contains(Duration position) => position >= start && position < end - const Duration(seconds: 3);
}

/// How long a skip button stays when the controls are hidden.
const skipButtonTime = Duration(seconds: 8);

/// An opening or ending is about 90 s. A named one may be longer (a double
/// opening, film credits), but a 20-minute part called "The Opening" is not.
const _longestOpening = Duration(minutes: 5);
const _shortestUnnamed = Duration(seconds: 80);
const _longestUnnamed = Duration(seconds: 100);

final _opening = RegExp(r'\b(op|ncop|opening)\s*\d*\b|\bopening credits\b', caseSensitive: false);
final _ending = RegExp(r'\b(ed|nced|ending|credits)\s*\d*\b', caseSensitive: false);
final _intro = RegExp(r'\bintro(duction)?\b', caseSensitive: false);
final _outro = RegExp(r'\boutro\b', caseSensitive: false);

/// A name that says nothing: none, a number, a time, or "Chapter 1".
final _unhelpful = RegExp(r'^\W*(chapter|part|section)?[\s\d:.,_-]*$', caseSensitive: false);

/// The opening and ending of a file, from its embedded chapters only
/// (docs/ARCHITECTURE.md, section 6).
List<SkipSection> skipSections(List<Chapter> chapters, Duration duration) {
  if (duration <= Duration.zero) return const [];
  final parts = [
    for (final (i, c) in chapters.indexed)
      (title: c.title ?? '', start: c.start, end: i + 1 < chapters.length ? chapters[i + 1].start : duration),
  ];
  // "Near" the start or end: a quarter of an episode, never more than 8
  // minutes, so a 90 s scene inside a film does not count.
  const cap = Duration(minutes: 8);
  final quarter = duration ~/ 4;
  final near = quarter < cap ? quarter : cap;

  Iterable<SkipSection> named(String label, RegExp pattern, {RegExp? except}) => parts
      .where((p) => pattern.hasMatch(p.title) && !(except?.hasMatch(p.title) ?? false))
      .where((p) => p.end > p.start && (label == 'Skip ending' || p.end - p.start <= _longestOpening))
      .map((p) => SkipSection(label, p.start, p.end));

  Iterable<SkipSection> unnamed(String label, bool Function(Duration start, Duration end) isNear) => parts
      .where((p) => _unhelpful.hasMatch(p.title) && isNear(p.start, p.end))
      .where((p) => p.end - p.start >= _shortestUnnamed && p.end - p.start <= _longestUnnamed)
      .map((p) => SkipSection(label, p.start, p.end));

  // "Intro" and "Outro" are often a scene before or after the song, so they
  // count only when nothing carries the real name.
  List<SkipSection> first(List<Iterable<SkipSection>> candidates) =>
      candidates.firstWhere((c) => c.isNotEmpty, orElse: () => const []).toList();

  return [
    ...first([
      named('Skip opening', _opening),
      named('Skip opening', _intro),
      unnamed('Skip opening', (start, _) => start <= near).take(1),
    ]),
    ...first([
      named('Skip ending', _ending, except: _opening),
      named('Skip ending', _outro),
      unnamed('Skip ending', (_, end) => end >= duration - near).toList().reversed.take(1),
    ]),
  ];
}

SkipSection? skipAt(List<SkipSection> sections, Duration position) =>
    sections.where((s) => s.contains(position)).firstOrNull;

Chapter? chapterAt(List<Chapter> chapters, Duration position) => chapters.where((c) => c.start <= position).lastOrNull;
