import 'package:flutter_test/flutter_test.dart';
import 'package:vokoma/engine/player_engine.dart';
import 'package:vokoma/features/player/chapters.dart';

Duration at(int minutes, int seconds) => Duration(minutes: minutes, seconds: seconds);

List<(String, Duration, Duration)> sections(List<(Duration, String?)> chapters, Duration duration) => [
  for (final s in skipSections([for (final (start, title) in chapters) Chapter(start: start, title: title)], duration))
    (s.label, s.start, s.end),
];

void main() {
  final episode = at(23, 40);

  test('named opening and ending', () {
    expect(
      sections([
        (Duration.zero, 'Prologue'),
        (at(1, 30), 'OP'),
        (at(3, 0), 'Part A'),
        (at(12, 0), 'Part B'),
        (at(21, 40), 'ED'),
        (at(23, 10), 'Preview'),
      ], episode),
      [('Skip opening', at(1, 30), at(3, 0)), ('Skip ending', at(21, 40), at(23, 10))],
    );
  });

  test('other names', () {
    for (final (name, label) in [
      ('Opening', 'Skip opening'),
      ('OP1', 'Skip opening'),
      ('Opening Credits', 'Skip opening'),
      ('intro', 'Skip opening'),
      ('Ending', 'Skip ending'),
      ('End Credits', 'Skip ending'),
      ('ED 2', 'Skip ending'),
      ('Outro', 'Skip ending'),
    ]) {
      expect(sections([(Duration.zero, name), (at(1, 30), 'Episode')], episode).map((s) => s.$1), [
        label,
      ], reason: name);
    }
    for (final name in ['Episode', 'Edge of the World', 'Operation', 'Preview', 'Part A']) {
      expect(sections([(Duration.zero, name), (at(1, 30), 'Episode')], episode), isEmpty, reason: name);
    }
  });

  test('an intro next to a named opening is a scene', () {
    expect(sections([(Duration.zero, 'Intro'), (at(2, 0), 'Opening'), (at(3, 30), 'Episode')], episode), [
      ('Skip opening', at(2, 0), at(3, 30)),
    ]);
  });

  test('unhelpful names use length and place', () {
    expect(
      sections([
        (Duration.zero, 'Chapter 1'),
        (at(2, 0), 'Chapter 2'),
        (at(3, 30), 'Chapter 3'),
        (at(12, 0), 'Chapter 4'),
        (at(13, 30), 'Chapter 5'), // 90 s, but in the middle
        (at(21, 50), null),
        (at(23, 20), '00:23:20.000'),
      ], episode),
      [('Skip opening', at(2, 0), at(3, 30)), ('Skip ending', at(21, 50), at(23, 20))],
    );
  });

  test('a short scene in a film is not an opening', () {
    expect(
      sections([(at(0, 0), 'Chapter 1'), (at(20, 0), 'Chapter 2'), (at(21, 30), 'Chapter 3')], at(120, 0)),
      isEmpty,
    );
  });

  test('a last chapter ends with the file; without a duration nothing is known', () {
    expect(sections([(at(22, 10), 'ED')], episode), [('Skip ending', at(22, 10), episode)]);
    expect(sections([(at(22, 10), 'ED')], Duration.zero), isEmpty);
    expect(sections([], episode), isEmpty);
  });

  test('the button covers the section except its last seconds', () {
    final all = [SkipSection('Skip opening', at(1, 0), at(2, 30))];
    expect(skipAt(all, at(0, 59)), isNull);
    expect(skipAt(all, at(1, 0)), all.single);
    expect(skipAt(all, at(2, 26)), all.single);
    expect(skipAt(all, at(2, 27)), isNull);
  });
}
