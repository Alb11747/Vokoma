/// Notices a stream that will not go on by itself. After some failures mpv
/// neither reports an error nor asks for the data again.
///
/// Data that still arrives, however slowly, is a working connection.
class ConnectionWatch {
  /// How long nothing may happen while the connection is known to be broken.
  static const whenBroken = Duration(seconds: 3);

  /// The same without a known failure. A server may have to start a disk first.
  static const whenSilent = Duration(seconds: 20);

  /// How often to call [stuck].
  static const interval = Duration(seconds: 1);

  Duration _still = Duration.zero;
  int? _received;
  Duration? _position;

  void reset() => _still = Duration.zero;

  /// [waiting] is whether the player needs data to do what the user wants,
  /// [received] how many bytes have come so far.
  bool stuck({required bool waiting, required int received, required Duration position, required bool broken}) {
    final moved = received != _received || position != _position;
    _received = received;
    _position = position;
    _still = !waiting || moved ? Duration.zero : _still + interval;
    return _still >= (broken ? whenBroken : whenSilent);
  }
}
