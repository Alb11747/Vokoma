import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vokoma/features/player/hotkeys.dart';

typedef K = LogicalKeyboardKey;

void main() {
  test('only global numpad 1–6 use the plain jump and configured speed step', () {
    const steps = KeySteps(seek: Duration(seconds: 10), speed: 0.25);
    expect(numpadAction(0, steps), isNull);
    expect(numpadAction(1, steps), const SeekBy(Duration(seconds: -10)));
    expect(numpadAction(2, steps), const TogglePlay());
    expect(numpadAction(3, steps), const SeekBy(Duration(seconds: 10)));
    expect(numpadAction(4, steps), const ChangeSpeed(-0.25));
    expect(numpadAction(5, steps), const ToggleNormalSpeed());
    expect(numpadAction(6, steps), const ChangeSpeed(0.25));
    expect(numpadAction(7, steps), isNull);
    expect(actionFor(K.numpad2), isNull);
  });

  const left = K.arrowLeft, right = K.arrowRight;

  test('arrow seek sizes: 5 s, Shift 30 s, Ctrl 90 s, Alt 1 s', () {
    expect(actionFor(right), const SeekBy(Duration(seconds: 5)));
    expect(actionFor(left), const SeekBy(Duration(seconds: -5)));
    expect(actionFor(right, shift: true), const SeekBy(Duration(seconds: 30)));
    expect(actionFor(left, ctrl: true), const SeekBy(Duration(seconds: -90)));
    expect(actionFor(right, alt: true), const SeekBy(Duration(seconds: 1)));
    expect(actionFor(right, shift: true, ctrl: true), isNull);
  });

  test('the settings change the size of each jump and the speed step', () {
    const steps = KeySteps(
      seek: Duration(seconds: 10),
      seekShift: Duration(seconds: 60),
      seekCtrl: Duration(seconds: 120),
      seekAlt: Duration(seconds: 2),
      speed: 0.25,
    );
    expect(actionFor(left, steps: steps), const SeekBy(Duration(seconds: -10)));
    expect(actionFor(right, shift: true, steps: steps), const SeekBy(Duration(seconds: 60)));
    expect(actionFor(left, ctrl: true, steps: steps), const SeekBy(Duration(seconds: -120)));
    expect(actionFor(right, alt: true, steps: steps), const SeekBy(Duration(seconds: 2)));
    expect(actionFor(K.bracketLeft, steps: steps), const ChangeSpeed(-0.25));
    expect(actionFor(K.bracketRight, steps: steps), const ChangeSpeed(0.25));
  });

  test('audio and section keys require exact modifiers and do not repeat', () {
    expect(actionFor(K.keyA), isA<ToggleAudioLanguage>());
    expect(actionFor(K.keyA, shift: true), isA<CycleAudio>());
    expect((actionFor(K.pageUp, shift: true) as SeekSection).forward, isFalse);
    expect((actionFor(K.pageDown, shift: true) as SeekSection).forward, isTrue);
    expect(actionFor(K.pageUp), isNull);
    expect(actionFor(K.pageDown), isNull);
    expect(actionFor(K.keyA)!.repeats, isFalse);
    for (final key in [K.keyA, K.pageUp, K.pageDown]) {
      expect(actionFor(key, shift: true)!.repeats, isFalse);
      for (final shift in [false, true]) {
        expect(actionFor(key, shift: shift, ctrl: true), isNull);
        expect(actionFor(key, shift: shift, alt: true), isNull);
        expect(actionFor(key, shift: shift, meta: true), isNull);
      }
    }
  });

  test('plain keys', () {
    expect(actionFor(K.space), isA<TogglePlay>());
    expect(actionFor(K.comma), const StepFrame(forward: false));
    expect(actionFor(K.period), const StepFrame(forward: true));
    expect(actionFor(K.bracketLeft), const ChangeSpeed(-0.1));
    expect(actionFor(K.bracketRight), const ChangeSpeed(0.1));
    expect(actionFor(K.slash), isA<ToggleNormalSpeed>());
    expect(actionFor(K.keyF), isA<ToggleFullscreen>());
    expect(actionFor(K.keyB), isA<AddBookmark>());
    expect(actionFor(K.escape), isA<Back>());
  });

  test('mute is Shift+M or Ctrl+M; plain M and Alt+M do nothing', () {
    expect(actionFor(K.keyM, shift: true), isA<ToggleMute>());
    expect(actionFor(K.keyM, ctrl: true), isA<ToggleMute>());
    expect(actionFor(K.keyM), isNull);
    expect(actionFor(K.keyM, alt: true), isNull);
    expect(actionFor(K.keyM, shift: true, ctrl: true), isNull);
  });

  test('number keys do nothing, with or without modifiers', () {
    final digits = [
      K.digit0, K.digit1, K.digit2, K.digit3, K.digit4, K.digit5, K.digit6, K.digit7, K.digit8, K.digit9, //
      K.numpad0, K.numpad1, K.numpad2, K.numpad3, K.numpad4, K.numpad5, K.numpad6, K.numpad7, K.numpad8, K.numpad9,
    ];
    for (final d in digits) {
      expect(actionFor(d), isNull, reason: d.debugName);
      expect(actionFor(d, shift: true), isNull, reason: d.debugName);
      expect(actionFor(d, alt: true), isNull, reason: d.debugName);
    }
  });

  test('modified plain keys do nothing', () {
    expect(actionFor(K.space, ctrl: true), isNull);
    expect(actionFor(K.keyF, ctrl: true), isNull);
    expect(actionFor(K.keyB, shift: true), isNull);
    expect(actionFor(K.comma, alt: true), isNull);
    expect(actionFor(K.escape, ctrl: true), isNull);
    expect(actionFor(K.escape, alt: true), isNull);
  });

  test('nothing is bound with the Windows (Meta) key', () {
    for (final key in [K.space, K.comma, K.keyF, K.escape, left, right, K.keyM]) {
      expect(actionFor(key, meta: true), isNull, reason: key.debugName);
    }
    expect(actionFor(K.keyM, shift: true, meta: true), isNull);
  });

  testWidgets('the player reads Meta from the keyboard', (tester) async {
    expect(actionForKeyboard(K.space, HardwareKeyboard.instance), isA<TogglePlay>());
    await simulateKeyDownEvent(K.metaLeft);
    expect(actionForKeyboard(K.space, HardwareKeyboard.instance), isNull);
    await simulateKeyUpEvent(K.metaLeft);
  });

  test('held keys repeat seeks, steps and speed only', () {
    expect(actionFor(right)!.repeats, isTrue);
    expect(actionFor(K.comma)!.repeats, isTrue);
    expect(actionFor(K.bracketRight)!.repeats, isTrue);
    for (final key in [K.space, K.slash, K.keyF, K.keyB, K.escape]) {
      expect(actionFor(key)!.repeats, isFalse, reason: key.debugName);
    }
    expect(actionFor(K.keyM, shift: true)!.repeats, isFalse);
  });
}
