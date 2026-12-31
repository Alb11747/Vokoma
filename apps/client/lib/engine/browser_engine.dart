import 'dart:ui' show Size;

import 'package:flutter/foundation.dart';

import 'media_details.dart';
import 'player_engine.dart';

/// Why browser playback failed, as far as the media element tells.
enum PlaybackFailure {
  /// The browser refused the file or could not decode it.
  format,

  /// The browser cannot hold enough of the file at once.
  tooLarge,

  /// The transfer broke off.
  transfer,

  /// No picture came in time.
  timeout,
}

/// What the web player needs beyond [PlayerEngine]. Kept apart from
/// `WebEngine`, whose libraries only exist in a browser.
abstract interface class BrowserEngine implements PlayerEngine {
  /// [details] lets the engine ask the server for a copy that the browser can
  /// play, with the audio track chosen there. Without them it plays the file as
  /// it is. The first picture must come within [timeout].
  @override
  Future<void> open(
    Uri uri, {
    Map<String, String> httpHeaders = const {},
    String? fileName,
    bool play = true,
    Duration start = Duration.zero,
    MediaDetails? details,
    Duration timeout = openTimeout,
  });

  static const openTimeout = Duration(seconds: 30);

  /// Set before a failure is reported and before the failed `open` completes.
  /// Null again once a file is opened.
  PlaybackFailure? get failure;

  /// What to add to the time of the media element to get the file's own
  /// timestamps, which subtitles use. Constant while a file is open. Null if it
  /// is not known.
  Duration? get fileTimeOffset;
}

/// A transport seek can replace the underlying element and fail before a
/// picture arrives. Only a confirmed landing may change watch history.
abstract interface class TransportPlayback {
  bool get remuxing;
  bool get settled;
  List<({int startMs, int endMs})> get gaps;
}

enum SubtitleState {
  off,
  loading,
  shown,

  /// The video goes on without subtitles. Selecting a track tries again.
  failed,

  /// It is not known how this browser counts the time of this file, so the
  /// lines could be off.
  unknownClock,
}

/// Styled subtitles that the engine draws itself, over any video element that
/// it uses for the open file.
abstract interface class SubtitlePlayback {
  /// Adds the tracks of [source] to [PlayerEngine.tracks] until another file is
  /// opened. [PlayerEngine.selectTrack] then accepts them. Nothing is loaded
  /// before that.
  void offerSubtitles(SubtitleSource source);
  ValueListenable<SubtitleState> get subtitleState;
}

/// The subtitles of one file.
abstract interface class SubtitleSource {
  /// Those that can be drawn, all of them ASS.
  List<MediaTrack> get tracks;

  /// The size of the picture as it is in the file, before pixels that are not
  /// square are stretched. ASS measures with it. Null if it is not known.
  Size? get codedSize;

  /// [containerStart] is where the file starts in the times of the track.
  /// Completing [abort] ends the request.
  Future<({String text, Duration containerStart})> track(String id, {required Future<void> abort});

  /// The fonts in the file.
  Future<List<Uint8List>> fonts({required Future<void> abort});
}
