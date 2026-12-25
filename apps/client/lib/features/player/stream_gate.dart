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

  void network(bool? value) {
    unmetered = value;
    if (value == true) _consent = false;
  }

  void allowOnce() => _consent = true;
}
