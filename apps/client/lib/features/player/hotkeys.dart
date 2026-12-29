import 'package:flutter/services.dart';

/// What a key does in the player. The M0 set from docs/milestones/M0.md.
sealed class PlayerAction {
  const PlayerAction();

  /// Whether holding the key repeats the action.
  bool get repeats => false;
}

class TogglePlay extends PlayerAction {
  const TogglePlay();
}

class SeekBy extends PlayerAction {
  const SeekBy(this.offset);
  final Duration offset;
  @override
  bool get repeats => true;
  @override
  bool operator ==(Object other) => other is SeekBy && other.offset == offset;
  @override
  int get hashCode => offset.hashCode;
}

class StepFrame extends PlayerAction {
  const StepFrame({required this.forward});
  final bool forward;
  @override
  bool get repeats => true;
  @override
  bool operator ==(Object other) => other is StepFrame && other.forward == forward;
  @override
  int get hashCode => forward.hashCode;
}

class ChangeSpeed extends PlayerAction {
  const ChangeSpeed(this.delta);
  final double delta;
  @override
  bool get repeats => true;
  @override
  bool operator ==(Object other) => other is ChangeSpeed && other.delta == delta;
  @override
  int get hashCode => delta.hashCode;
}

/// Normal speed, or back to the speed before it.
class ToggleNormalSpeed extends PlayerAction {
  const ToggleNormalSpeed();
}

class ToggleFullscreen extends PlayerAction {
  const ToggleFullscreen();
}

class ToggleMute extends PlayerAction {
  const ToggleMute();
}

class AddBookmark extends PlayerAction {
  const AddBookmark();
}

/// Leaves fullscreen, or the player when not fullscreen.
class Back extends PlayerAction {
  const Back();
}

/// How far the arrow and speed keys go. The defaults are from
/// docs/ARCHITECTURE.md, section 8.
class KeySteps {
  const KeySteps({
    this.seek = const Duration(seconds: 5),
    this.seekShift = const Duration(seconds: 30),
    this.seekCtrl = const Duration(seconds: 90),
    this.seekAlt = const Duration(seconds: 1),
    this.speed = 0.1,
  });

  final Duration seek;
  final Duration seekShift;
  final Duration seekCtrl;
  final Duration seekAlt;
  final double speed;
}

/// Maps a key press to an action, or null when the key does nothing.
///
/// Modifiers must match exactly, so for example plain `M` and number keys do
/// nothing (PLAN.md: number keys must not jump around the timeline). No
/// binding uses [meta] (the Windows key), so any key held with it does nothing.
PlayerAction? actionFor(
  LogicalKeyboardKey key, {
  bool shift = false,
  bool ctrl = false,
  bool alt = false,
  bool meta = false,
  KeySteps steps = const KeySteps(),
}) {
  final none = !shift && !ctrl && !alt && !meta;
  final count = (shift ? 1 : 0) + (ctrl ? 1 : 0) + (alt ? 1 : 0) + (meta ? 1 : 0);

  if (key == LogicalKeyboardKey.arrowLeft || key == LogicalKeyboardKey.arrowRight) {
    if (count > 1 || meta) return null;
    final size = shift
        ? steps.seekShift
        : ctrl
        ? steps.seekCtrl
        : alt
        ? steps.seekAlt
        : steps.seek;
    return SeekBy(key == LogicalKeyboardKey.arrowLeft ? -size : size);
  }
  if (key == LogicalKeyboardKey.keyM) {
    return (count == 1 && (shift || ctrl)) ? const ToggleMute() : null;
  }
  if (!none) return null;
  return switch (key) {
    LogicalKeyboardKey.space => const TogglePlay(),
    LogicalKeyboardKey.comma => const StepFrame(forward: false),
    LogicalKeyboardKey.period => const StepFrame(forward: true),
    LogicalKeyboardKey.bracketLeft => ChangeSpeed(-steps.speed),
    LogicalKeyboardKey.bracketRight => ChangeSpeed(steps.speed),
    LogicalKeyboardKey.slash => const ToggleNormalSpeed(),
    LogicalKeyboardKey.keyF => const ToggleFullscreen(),
    LogicalKeyboardKey.keyB => const AddBookmark(),
    LogicalKeyboardKey.escape => const Back(),
    _ => null,
  };
}

/// [actionFor] with the modifiers currently held on [keyboard].
PlayerAction? actionForKeyboard(
  LogicalKeyboardKey key,
  HardwareKeyboard keyboard, {
  KeySteps steps = const KeySteps(),
}) => actionFor(
  key,
  shift: keyboard.isShiftPressed,
  ctrl: keyboard.isControlPressed,
  alt: keyboard.isAltPressed,
  meta: keyboard.isMetaPressed,
  steps: steps,
);
