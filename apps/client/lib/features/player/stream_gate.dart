/// Whether a video may be streamed over the current network.
///
/// A local copy may always play. Otherwise a metered network needs the user's
/// consent, which lasts until the phone is back on an unmetered one.
class StreamGate {
  StreamGate({required this.streaming, required this.alwaysAllow, this.unmetered});

  final bool streaming;
  bool alwaysAllow;
  bool _consent = false;

  /// Null when unknown or without a network: no data can be used then.
  bool? unmetered;

  bool get allowed => !streaming || alwaysAllow || _consent || unmetered != false;

  /// Whether preview images may be loaded. Beside a local copy they are the
  /// only data, and not worth a question.
  bool get mayLoadExtras => streaming ? allowed : alwaysAllow || unmetered == true;

  void network(bool? value) {
    unmetered = value;
    if (value == true) _consent = false;
  }

  /// The answer to the question. It counts only while that is still open: the
  /// button can be pressed when the network has just changed.
  void allowOnce() => _consent = unmetered == false;
}
