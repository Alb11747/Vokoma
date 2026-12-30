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
