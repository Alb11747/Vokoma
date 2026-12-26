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

  test('an answer that comes after the network has changed does not count', () {
    for (final now in [true, null]) {
      final gate = StreamGate(streaming: true, alwaysAllow: false, unmetered: false)
        ..network(now)
        ..allowOnce()
        ..network(false);
      expect(gate.allowed, isFalse, reason: '$now');
    }
  });

  test('always allow', () {
    expect(StreamGate(streaming: true, alwaysAllow: true, unmetered: false).allowed, isTrue);
  });

  test('images beside a local copy only without cost', () {
    final gate = StreamGate(streaming: false, alwaysAllow: false);
    expect(gate.mayLoadExtras, isFalse);
    gate.network(false);
    expect(gate.mayLoadExtras, isFalse);
    gate.network(true);
    expect(gate.mayLoadExtras, isTrue);
    final streaming = StreamGate(streaming: true, alwaysAllow: false, unmetered: false);
    expect(streaming.mayLoadExtras, isFalse);
    streaming.allowOnce();
    expect(streaming.mayLoadExtras, isTrue);
  });
}
