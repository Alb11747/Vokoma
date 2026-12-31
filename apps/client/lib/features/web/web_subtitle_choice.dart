import 'dart:async';
import 'dart:convert';

import 'dart:ui' show Size;

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../../api/web_api.dart';
import '../../engine/browser_engine.dart';
import '../../engine/media_details.dart';
import '../../engine/player_engine.dart';
import '../player/tracks.dart';

/// The audio track that certainly plays, or null. [playing] are the engine's
/// tracks and [inventory] all tracks in the file.
MediaTrack? knownAudio(List<MediaTrack> playing, List<MediaTrack> inventory) {
  final audio = inventory.where((t) => t.kind == TrackKind.audio);
  final id = selected(playing, TrackKind.audio)?.id;
  return audio.where((t) => t.id == id).firstOrNull ?? audio.singleOrNull;
}

/// The subtitle track that the native player would choose. Without a known
/// [audio] the browser may play any audio track. If they all share a language,
/// the choice for that language is a good guess. Otherwise it is full English,
/// because signs alone could leave the dialogue untranslated.
MediaTrack? chooseWebSubtitle(List<MediaTrack> inventory, MediaTrack? audio, TrackPreference preference) {
  if (audio != null) return chooseSubtitle(inventory, audio, preference: preference);
  final main = inventory.where((t) => t.kind == TrackKind.audio && !isCommentary(t)).toList();
  final languages = {for (final t in main) languageOf(t)};
  if (languages.length == 1 && languages.single != null) {
    return chooseSubtitle(inventory, main.first, preference: preference);
  }
  return chooseSubtitle(inventory.where((t) => t.kind == TrackKind.subtitle).toList(), null);
}

/// [chosen], or a track of the same kind and language that is in [drawable].
/// Full subtitles never silently become signs.
MediaTrack? drawableFor(MediaTrack chosen, List<MediaTrack> inventory, Set<String> drawable) {
  if (drawable.contains(chosen.id)) return chosen;
  final wanted = describeSubtitle(chosen, inventory);
  final others = inventory.where(
    (t) => t.kind == TrackKind.subtitle && drawable.contains(t.id) && describeSubtitle(t, inventory) == wanted,
  );
  return others.where((t) => t.isDefault).firstOrNull ?? others.firstOrNull;
}

/// The subtitle tracks of the file in the web player, and which one is shown.
/// The engine loads and draws them. This decides, and tells the user.
class WebSubtitleChoice extends ChangeNotifier {
  WebSubtitleChoice({
    required this.engine,
    required this.load,
    required this.source,
    required this.preference,
    required this.save,
    required this.report,
  }) {
    _drawing?.subtitleState.addListener(_stateChanged);
  }

  final BrowserEngine engine;

  /// Asks the server for the tracks again. Null if it has nothing to offer.
  final Future<MediaDetails?> Function(Future<void> abort) load;
  final SubtitleSource Function(MediaDetails details, void Function(int count) onOmittedFonts) source;
  final TrackPreference Function() preference;
  final void Function(void Function(TrackPreference) edit) save;

  /// Shows a message once.
  final void Function(String message) report;

  /// Null in a test without subtitles.
  SubtitlePlayback? get _drawing => switch (engine) {
    final SubtitlePlayback drawing => drawing,
    _ => null,
  };

  MediaDetails? _details;

  /// What the user chose in this file. A null track is Off.
  ({MediaTrack? track})? _manual;
  MediaTrack? _wanted;
  Completer<void>? _request;
  bool _requestFailed = false;
  bool _toldFonts = false;
  bool _disposed = false;

  /// All subtitle tracks in the file, whether they can be drawn or not. Empty
  /// until they are known.
  List<MediaTrack> get tracks => [...?_details?.tracks.where((t) => t.kind == TrackKind.subtitle)];
  bool canDraw(MediaTrack track) => _details?.subtitles?.tracks.contains(track.id) ?? false;
  bool isWanted(MediaTrack? track) => _wanted?.id == track?.id;

  bool get loading => _request != null || _drawing?.subtitleState.value == SubtitleState.loading;
  bool get failed => !loading && (_requestFailed || _drawing?.subtitleState.value == SubtitleState.failed);
  bool get shown => _drawing?.subtitleState.value == SubtitleState.shown;

  /// Call it once the first picture is there, so that reading the file does not
  /// delay the video. Without [details] it asks the server for them.
  Future<void> opened(MediaDetails? details) async {
    if (_drawing == null) return;
    var found = details;
    if (found == null) {
      _request?.complete();
      final request = _request = Completer();
      _requestFailed = false;
      _changed();
      try {
        found = await load(request.future);
      } catch (error) {
        if (_request != request) return;
        debugPrint('Could not ask for the subtitles: ${error.runtimeType}');
        _request = null;
        _requestFailed = true;
        if (error is! SessionExpiredException) report(_failedMessage);
        return _changed();
      }
      if (_request != request) return;
      _request = null;
    }
    _details = found;
    if (found == null) return _changed();
    if (found.subtitles != null) {
      _drawing!.offerSubtitles(
        source(found, (count) {
          if (_toldFonts || count == 0) return;
          _toldFonts = true;
          report('Some fonts in this video cannot be used. Subtitles may look different.');
        }),
      );
    }
    final chosen = switch (_manual) {
      (:final track) => track,
      null => chooseWebSubtitle(found.tracks, knownAudio(engine.tracks, found.tracks), preference()),
    };
    if (chosen == null) return _show(null);
    final drawable = drawableFor(chosen, found.tracks, {...?found.subtitles?.tracks});
    if (drawable == null) report('The subtitles for this video are only available in the app');
    return _show(drawable);
  }

  /// The file is no longer open. What the user chose stays for when it opens
  /// again.
  void stopped() {
    _request?.complete();
    _request = null;
    _changed();
  }

  /// Shows [track], or none. Remembered for the series like in the other apps,
  /// but only if it is certain which audio track plays.
  Future<void> pick(MediaTrack? track) async {
    final inventory = _details!.tracks;
    _manual = (track: track);
    if (knownAudio(engine.tracks, inventory) case final audio?) {
      final choice = describeSubtitle(track, inventory);
      save((preference) => preference.subtitles[languageOf(audio) ?? ''] = choice);
    }
    await _show(track);
  }

  /// Asks again from the beginning, because the file may have changed.
  Future<void> retry() => opened(null);

  Future<void> _show(MediaTrack? track) async {
    _wanted = track;
    // A menu can still be open when the video fails, which takes the tracks away.
    if (engine.tracks.any((t) => t.kind == TrackKind.subtitle)) {
      await engine.selectTrack(TrackKind.subtitle, track?.id);
    }
    _changed();
  }

  static const _failedMessage = 'Subtitles could not be loaded. Open the subtitle menu to try again.';

  void _stateChanged() {
    switch (_drawing!.subtitleState.value) {
      case SubtitleState.failed:
        report(_failedMessage);
      case SubtitleState.unknownClock:
        report('This browser cannot show the subtitles of this video in time with the picture. Try the app.');
      case SubtitleState.off || SubtitleState.loading || SubtitleState.shown:
    }
    _changed();
  }

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _request?.complete();
    _drawing?.subtitleState.removeListener(_stateChanged);
    super.dispose();
  }
}

/// The subtitles of a file as the server extracts them.
class ServerSubtitles implements SubtitleSource {
  ServerSubtitles(this._api, this._fileId, MediaDetails details, {required this.onOmittedFonts})
    : _revision = details.subtitles!.revision,
      codedSize = details.codedSize,
      tracks = [
        for (final t in details.tracks)
          if (details.subtitles!.tracks.contains(t.id)) t,
      ];

  final WebApi _api;
  final String _fileId;
  final String _revision;
  final void Function(int count) onOmittedFonts;
  @override
  final List<MediaTrack> tracks;
  @override
  final Size? codedSize;

  Future<http.Response> _get(String part, Future<void> abort) =>
      _api.subtitles(_fileId, revision: _revision, part: part, abort: abort);

  @override
  Future<({String text, Duration containerStart})> track(String id, {required Future<void> abort}) async {
    final response = await _get(id, abort);
    final start = double.parse(response.headers['x-vokoma-container-start-ms']!);
    // A damaged file can have damaged text.
    final text = utf8.decode(response.bodyBytes, allowMalformed: true);
    return (text: text, containerStart: Duration(microseconds: (start * 1000).round()));
  }

  @override
  Future<List<Uint8List>> fonts({required Future<void> abort}) async {
    final response = await _get('fonts', abort);
    final body = response.bodyBytes;
    final view = ByteData.sublistView(body);
    final fonts = <Uint8List>[];
    for (var at = 0; at < body.length;) {
      final end = at + 4 + view.getUint32(at);
      fonts.add(Uint8List.sublistView(body, at + 4, end));
      at = end;
    }
    onOmittedFonts(int.parse(response.headers['x-vokoma-omitted-fonts'] ?? '0'));
    return fonts;
  }
}
