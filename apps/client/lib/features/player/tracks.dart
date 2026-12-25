import '../../engine/player_engine.dart';

/// What a subtitle track is for.
enum SubtitleKind { full, signs, commentary, off }

/// A subtitle choice as a description. Track numbers differ between files and
/// release groups, so they are never remembered.
class SubtitleChoice {
  const SubtitleChoice(this.kind, {this.language});

  static const off = SubtitleChoice(SubtitleKind.off);

  final SubtitleKind kind;

  /// Normalized, see [languageOf]. Null when unknown or [kind] is off.
  final String? language;

  @override
  bool operator ==(Object other) => other is SubtitleChoice && other.kind == kind && other.language == language;
  @override
  int get hashCode => Object.hash(kind, language);
  @override
  String toString() => 'SubtitleChoice(${kind.name}, $language)';
}

/// The user's own choices for one folder. Empty until a track is changed.
class TrackPreference {
  TrackPreference();

  /// The form the server stores (`trackPref` in contracts/openapi.json).
  factory TrackPreference.fromJson(Map<String, dynamic> json) {
    final result = TrackPreference()..audioLanguage = json['audioLanguage'] as String?;
    (json['subtitles'] as Map<String, dynamic>).forEach((audio, choice) {
      result.subtitles[audio] = SubtitleChoice(
        SubtitleKind.values.byName(choice['kind'] as String),
        language: choice['language'] as String?,
      );
    });
    return result;
  }

  String? audioLanguage;

  /// The subtitle choice for each audio language; '' is an unknown one.
  final subtitles = <String, SubtitleChoice>{};

  Map<String, Object?> toJson() => {
    'audioLanguage': audioLanguage,
    'subtitles': {
      for (final MapEntry(key: audio, value: choice) in subtitles.entries)
        audio: {'kind': choice.kind.name, 'language': choice.language},
    },
  };
}

/// Remembered choices by folder. For now they live as long as the app runs;
/// part 2b of docs/milestones/PHONE.md stores and syncs them (`track_pref`).
class TrackMemory {
  static final instance = TrackMemory();

  final _byFolder = <String, TrackPreference>{};

  TrackPreference of(String folder) => _byFolder.putIfAbsent(folder, TrackPreference.new);
}

/// The tracks to play. A null [audio] means the file has none.
typedef TrackSelection = ({MediaTrack? audio, MediaTrack? subtitle});

/// Picks the tracks for a file from its [tracks] and what the user chose
/// before. [audioLanguage] forces an audio language, for switching.
///
/// Audio: the remembered language, else English, else Japanese, else the
/// file's default. Never commentary unless there is nothing else.
///
/// Subtitles: the remembered choice for that audio language, else English
/// "Signs & Songs". Without any English audio in the file it is full English
/// subtitles, because signs alone would leave the dialogue untranslated.
TrackSelection chooseTracks(List<MediaTrack> tracks, {TrackPreference? preference, String? audioLanguage}) {
  final audio = _chooseAudio(tracks, [?audioLanguage, ?preference?.audioLanguage, 'en', 'ja']);
  return (audio: audio, subtitle: chooseSubtitle(tracks, audio, preference: preference));
}

MediaTrack? chooseSubtitle(List<MediaTrack> tracks, MediaTrack? audio, {TrackPreference? preference}) {
  final subtitles = tracks.where((t) => t.kind == TrackKind.subtitle).toList();
  final remembered = preference?.subtitles[audio == null ? null : languageOf(audio) ?? ''];
  if (remembered != null) {
    if (remembered.kind == SubtitleKind.off) return null;
    final match = _find(subtitles, remembered.kind, remembered.language);
    if (match != null) return match;
  }

  if (playableLanguages(tracks).contains('en')) {
    return _find(subtitles, SubtitleKind.signs, 'en') ?? _find(subtitles, SubtitleKind.signs, null);
  }
  return _find(subtitles, SubtitleKind.full, 'en') ??
      _find(subtitles, SubtitleKind.signs, 'en') ??
      // Many fansubs leave the language out. One without a name is most
      // likely the translation; one marked as another language is not.
      _find(subtitles, SubtitleKind.full, null);
}

/// The audio languages a file offers, commentary aside.
Set<String> playableLanguages(List<MediaTrack> tracks) => {
  for (final t in tracks)
    if (t.kind == TrackKind.audio && !isCommentary(t)) ?languageOf(t),
};

/// The language "Switch audio language" goes to, or null when the file does
/// not have both English and Japanese.
String? switchTarget(List<MediaTrack> tracks) {
  if (!playableLanguages(tracks).containsAll(const ['en', 'ja'])) return null;
  final current = selected(tracks, TrackKind.audio);
  return current != null && languageOf(current) == 'en' ? 'ja' : 'en';
}

MediaTrack? selected(List<MediaTrack> tracks, TrackKind kind) =>
    tracks.where((t) => t.kind == kind && t.isSelected).firstOrNull;

SubtitleChoice describeSubtitle(MediaTrack? track, List<MediaTrack> tracks) =>
    track == null ? SubtitleChoice.off : SubtitleChoice(_kindAmong(track, tracks), language: languageOf(track));

MediaTrack? _chooseAudio(List<MediaTrack> tracks, List<String> languages) {
  final audio = tracks.where((t) => t.kind == TrackKind.audio).toList();
  final main = audio.where((t) => !isCommentary(t)).toList();
  for (final language in languages) {
    final match = _preferDefault(main.where((t) => languageOf(t) == language));
    if (match != null) return match;
  }
  return _preferDefault(main) ?? _preferDefault(audio);
}

MediaTrack? _find(List<MediaTrack> subtitles, SubtitleKind kind, String? language) {
  final matches = subtitles.where((t) => _kindAmong(t, subtitles) == kind && languageOf(t) == language);
  // Captions for the hard of hearing also describe sounds.
  return _preferDefault(matches.where((t) => !_captions.hasMatch(t.title ?? ''))) ?? _preferDefault(matches);
}

MediaTrack? _preferDefault(Iterable<MediaTrack> tracks) =>
    tracks.where((t) => t.isDefault).firstOrNull ?? tracks.firstOrNull;

final _commentary = RegExp(r'comment|audio descri|descriptive', caseSensitive: false);
final _captions = RegExp(r'\b(sdh|cc|closed captions?|hearing)\b', caseSensitive: false);
final _signs = RegExp(r'\b(signs?|songs?|s&s|karaoke|forced)\b', caseSensitive: false);
final _full = RegExp(r'\b(full|dialog(ue)?s?)\b', caseSensitive: false);
final _noDialogue = RegExp(r'\b(no|non|without)[ -]+dialog', caseSensitive: false);

bool isCommentary(MediaTrack track) => _commentary.hasMatch(track.title ?? '');

/// The title decides first ("Full Subtitles + Songs" is full), then the
/// file's forced mark, which groups also put on full tracks.
SubtitleKind subtitleKindOf(MediaTrack track) {
  final title = track.title ?? '';
  if (isCommentary(track)) return SubtitleKind.commentary;
  if (_full.hasMatch(title) && !_noDialogue.hasMatch(title)) return SubtitleKind.full;
  if (_signs.hasMatch(title) || _noDialogue.hasMatch(title) || track.isForced) return SubtitleKind.signs;
  return SubtitleKind.full;
}

/// [subtitleKindOf], unless the forced mark is the only sign and another track
/// of that language is named signs. Then the mark is wrong and [track] is full.
SubtitleKind _kindAmong(MediaTrack track, List<MediaTrack> tracks) {
  final kind = subtitleKindOf(track);
  if (kind != SubtitleKind.signs || _signs.hasMatch(track.title ?? '')) return kind;
  final named = tracks.any(
    (t) =>
        t.kind == TrackKind.subtitle &&
        languageOf(t) == languageOf(track) &&
        subtitleKindOf(t) == SubtitleKind.signs &&
        _signs.hasMatch(t.title ?? ''),
  );
  return named && !_noDialogue.hasMatch(track.title ?? '') ? SubtitleKind.full : kind;
}

const _languages = {
  'en': 'en', 'eng': 'en', 'english': 'en', //
  'ja': 'ja', 'jpn': 'ja', 'jp': 'ja', 'jap': 'ja', 'japanese': 'ja',
};

/// `en`, `ja`, or the file's own code in lower case without its region. Falls
/// back to a language named in the title; null when unknown.
String? languageOf(MediaTrack track) {
  final code = track.language?.toLowerCase().split(RegExp('[-_]')).first ?? '';
  if (code.isNotEmpty && code != 'und') return _languages[code] ?? code;
  for (final word in (track.title ?? '').toLowerCase().split(RegExp('[^a-z]+'))) {
    // Only longer names: "en" or "jp" in a title can mean anything.
    if (word.length > 2 && _languages[word] != null) return _languages[word];
  }
  return null;
}

/// How a track is called in the menus.
String trackLabel(MediaTrack track) {
  final language = switch (languageOf(track)) {
    'en' => 'English',
    'ja' => 'Japanese',
    final other => other,
  };
  final title = track.title?.trim() ?? '';
  final parts = [
    if (language != null && !title.toLowerCase().contains(language.toLowerCase())) language,
    if (title.isNotEmpty) title,
  ];
  return parts.isEmpty ? 'Track ${track.id}' : parts.join(' · ');
}
