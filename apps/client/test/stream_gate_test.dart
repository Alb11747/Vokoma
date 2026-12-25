import 'package:flutter_test/flutter_test.dart';
import 'package:vokoma/features/player/stream_gate.dart';

void main() {
  test('a local copy never asks', () {
    expect(StreamGate(streaming: false, alwaysAllow: false, unmetered: false).allowed, isTrue);
  });

  test('streaming asks only on a metered network', () {
    final gate = StreamGate(streaming: true, alwaysAllow: false);
    expect(gate.allowed, isTrue, reason: 'no network, or a platform without the test');
    gate.network(true);
    expect(gate.allowed, isTrue);
    gate.network(false);
    expect(gate.allowed, isFalse);
    gate.network(null);
    expect(gate.allowed, isTrue);
  });

  test('consent ends when Wi-Fi returns, but not in a gap', () {
    final gate = StreamGate(streaming: true, alwaysAllow: false, unmetered: false)..allowOnce();
    expect(gate.allowed, isTrue);
    gate
      ..network(null)
      ..network(false);
    expect(gate.allowed, isTrue);
    gate
      ..network(true)
      ..network(false);
    expect(gate.allowed, isFalse);
  });

  test('always allow', () {
    expect(StreamGate(streaming: true, alwaysAllow: true, unmetered: false).allowed, isTrue);
  });
}
