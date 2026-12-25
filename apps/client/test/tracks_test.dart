import 'package:flutter_test/flutter_test.dart';
import 'package:vokoma/engine/player_engine.dart';
import 'package:vokoma/features/player/tracks.dart';

MediaTrack audio(String id, {String? lang, String? title, bool isDefault = false, bool isSelected = false}) =>
    MediaTrack(
      id: id,
      kind: TrackKind.audio,
      language: lang,
      title: title,
      isDefault: isDefault,
      isSelected: isSelected,
    );

MediaTrack sub(String id, {String? lang, String? title, bool isDefault = false, bool isForced = false}) => MediaTrack(
  id: id,
  kind: TrackKind.subtitle,
  language: lang,
  title: title,
  isDefault: isDefault,
  isForced: isForced,
);

/// Track lists in the style of real releases.
final dualAudio = [
  const MediaTrack(id: '1', kind: TrackKind.video),
  audio('1', lang: 'jpn', title: 'Japanese 2.0', isDefault: true),
  audio('2', lang: 'eng', title: 'English 5.1'),
  audio('3', lang: 'eng', title: "Director's Commentary"),
  sub('1', lang: 'eng', title: 'Full Subtitles', isDefault: true),
  sub('2', lang: 'eng', title: 'Signs & Songs', isForced: true),
  sub('3', lang: 'eng', title: 'Commentary'),
];
final fansub = [
  audio('1', lang: 'jpn', isDefault: true),
  sub('1', lang: 'ger', title: 'Deutsch', isDefault: true),
  sub('2', lang: 'eng', title: 'English (SDH)'),
  sub('3', lang: 'eng', title: 'English'),
];

(String?, String?) choose(List<MediaTrack> tracks, {TrackPreference? preference, String? language}) {
  final s = chooseTracks(tracks, preference: preference, audioLanguage: language);
  return (s.audio?.id, s.subtitle?.id);
}

void main() {
  test('dual audio plays English with signs, whatever the file marks as default', () {
    expect(choose(dualAudio), ('2', '2'));
  });

  test('without signs, English audio has no subtitles', () {
    expect(choose(dualAudio.where((t) => t.title != 'Signs & Songs').toList()), ('2', null));
  });

  test('without English audio, full English subtitles, preferably without sound descriptions', () {
    expect(choose(fansub), ('1', '3'));
    expect(choose(fansub.where((t) => t.id != '3').toList()), ('1', '2'));
  });

  test('English commentary is not English audio', () {
    expect(
      choose([
        audio('1', lang: 'eng', title: 'Staff Commentary', isDefault: true),
        audio('2', lang: 'jpn'),
        sub('1', lang: 'eng', title: 'Signs'),
        sub('2', lang: 'eng', title: 'Dialogue'),
      ]),
      ('2', '2'),
    );
  });

  test('another language falls back to the default track', () {
    expect(choose([audio('1', lang: 'chi'), audio('2', lang: 'kor', isDefault: true)]), ('2', null));
  });

  test('missing language codes', () {
    expect(choose([audio('1', title: 'Japanese'), audio('2', title: 'English Dub')]), ('2', null));
    expect(choose([audio('1', lang: 'und'), sub('1')]), ('1', '1'), reason: 'a lone unnamed subtitle track');
    expect(choose([audio('1'), sub('1', lang: 'fre')]), ('1', null));
  });

  test('a stream recording and a file without tracks', () {
    expect(choose([const MediaTrack(id: '1', kind: TrackKind.video), audio('1')]), ('1', null));
    expect(choose([]), (null, null));
  });

  test('signs without a language are used with English audio, full ones are not', () {
    final signs = sub('2', title: 'Signs & Songs');
    expect(choose([audio('1', lang: 'eng'), sub('1', title: 'Full Subtitles'), signs]), ('1', '2'));
    expect(choose([audio('1', lang: 'eng'), signs, sub('3', lang: 'eng', title: 'Signs')]), ('1', '3'));
  });

  test('a forced mark on the full track does not hide the real signs track', () {
    final subtitles = [
      sub('1', lang: 'eng', title: 'English', isDefault: true, isForced: true),
      sub('2', lang: 'eng', title: 'Signs & Songs'),
    ];
    expect(choose([audio('1', lang: 'eng'), ...subtitles]), ('1', '2'));
    expect(choose([audio('1', lang: 'jpn'), ...subtitles]), ('1', '1'));
    expect(describeSubtitle(subtitles[0], subtitles).kind, SubtitleKind.full);
    expect(choose([audio('1', lang: 'eng'), subtitles[0]]), ('1', '1'), reason: 'alone, the mark is all there is');
  });

  test('subtitle kinds', () {
    SubtitleKind kind(String? title, {bool forced = false}) => subtitleKindOf(sub('1', title: title, isForced: forced));
    for (final t in ['Signs & Songs', 'Signs/Songs [Group]', 'S&S', 'Songs', 'English (Forced)', 'Non-Dialogue']) {
      expect(kind(t), SubtitleKind.signs, reason: t);
    }
    for (final t in ['Full Subtitles', 'Dialogue', 'Full Subs + Signs & Songs', 'English', 'Honorifics', null]) {
      expect(kind(t), SubtitleKind.full, reason: '$t');
    }
    expect(kind(null, forced: true), SubtitleKind.signs);
    expect(kind('Full', forced: true), SubtitleKind.full);
    expect(kind('Commentary Subs'), SubtitleKind.commentary);
  });

  test('language codes in all forms', () {
    for (final code in ['en', 'eng', 'en-US', 'ENG']) {
      expect(languageOf(audio('1', lang: code)), 'en');
    }
    expect(languageOf(audio('1', lang: 'jpn')), 'ja');
    expect(languageOf(audio('1', lang: 'de')), 'de');
    expect(languageOf(audio('1', title: 'Stereo')), isNull);
  });

  group('remembered choices', () {
    test('carry over to a file with other track numbers', () {
      final p = TrackPreference()..audioLanguage = 'ja';
      p.subtitles['ja'] = describeSubtitle(dualAudio[4], dualAudio);
      expect(choose(dualAudio, preference: p), ('1', '1'));
      final reordered = [
        audio('1', lang: 'en'),
        audio('2', lang: 'ja'),
        sub('1', lang: 'en', title: 'Signs'),
        sub('7', lang: 'en', title: 'Dialogue'),
      ];
      expect(choose(reordered, preference: p), ('2', '7'));
    });

    test('off stays off', () {
      final p = TrackPreference()..subtitles['en'] = SubtitleChoice.off;
      expect(choose(dualAudio, preference: p), ('2', null));
    });

    test('a file without them uses the defaults', () {
      final p = TrackPreference()..audioLanguage = 'fr';
      p.subtitles['ja'] = const SubtitleChoice(SubtitleKind.commentary, language: 'en');
      expect(choose(fansub, preference: p), ('1', '3'));
    });

    test('each audio language has its own', () {
      final p = TrackPreference()
        ..subtitles['ja'] = const SubtitleChoice(SubtitleKind.full, language: 'en')
        ..subtitles['en'] = SubtitleChoice.off;
      expect(choose(dualAudio, preference: p, language: 'ja'), ('1', '1'));
      expect(choose(dualAudio, preference: p, language: 'en'), ('2', null));
    });
  });

  test('switching needs both languages', () {
    expect(switchTarget(fansub), isNull);
    expect(switchTarget([audio('1', lang: 'en', isSelected: true), audio('2', lang: 'ja')]), 'ja');
    expect(switchTarget([audio('1', lang: 'en'), audio('2', lang: 'ja', isSelected: true)]), 'en');
  });

  test('menu labels', () {
    expect(trackLabel(dualAudio[2]), 'English 5.1');
    expect(trackLabel(dualAudio[5]), 'English · Signs & Songs');
    expect(trackLabel(audio('4')), 'Track 4');
  });
}
