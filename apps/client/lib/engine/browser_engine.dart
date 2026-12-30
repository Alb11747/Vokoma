import 'player_engine.dart';

/// Why browser playback failed, as far as the media element tells.
enum PlaybackFailure {
  /// The browser refused the file or could not decode it.
  format,

  /// The transfer broke off.
  transfer,

  /// No picture came in time.
  timeout,
}

/// What the web player needs beyond [PlayerEngine]. Kept apart from
/// `WebEngine`, whose libraries only exist in a browser.
abstract interface class BrowserEngine implements PlayerEngine {
  /// Set before a failure is reported and before the failed `open` completes.
  /// Null again once a file is opened.
  PlaybackFailure? get failure;
}

/// A transport seek can replace the underlying element and fail before a
/// picture arrives. Only a confirmed landing may change watch history.
abstract interface class TransportPlayback {
  bool get remuxing;
  bool get settled;
  List<({int startMs, int endMs})> get gaps;
}
