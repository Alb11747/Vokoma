import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// How the player uses the app's window. Only one applies at a time.
enum WindowMode {
  normal,

  /// Borderless on the window's monitor.
  fullscreen,

  /// Small, borderless, always on top, and clicks pass through.
  pip,
}

/// Window actions implemented in the Windows runner
/// (windows/runner/flutter_window.cpp).
class AppWindow {
  static const _channel = MethodChannel('vokoma/window');

  static bool get supported => debugSupported ?? Platform.isWindows;

  @visibleForTesting
  static bool? debugSupported;

  static final _pipExits = StreamController<({bool left, String? error})>.broadcast();

  /// The window left [WindowMode.pip] by itself, or could not when its exit
  /// button was clicked. The button is still there then. Without an error it
  /// was only the click.
  static Stream<({bool left, String? error})> get pipExits {
    _channel.setMethodCallHandler((call) async {
      final left = switch (call.method) {
        'pipExited' => true,
        'pipExitFailed' => false,
        _ => throw MissingPluginException(call.method),
      };
      _pipExits.add((left: left, error: call.arguments as String?));
    });
    return _pipExits.stream;
  }

  /// Fails with a [PlatformException]; see [modeAfter]. [opacity] is for
  /// [WindowMode.pip].
  static Future<void> setMode(WindowMode mode, {double opacity = 1}) =>
      _channel.invokeMethod<void>('setMode', {'mode': mode.name, 'opacity': opacity});

  /// What the window is after [setMode] failed: normal, or the mode that could
  /// not be undone. Asking again tries again.
  static WindowMode modeAfter(Object error) => switch (error) {
    PlatformException(:final String details) => WindowMode.values.asNameMap()[details] ?? WindowMode.normal,
    _ => WindowMode.normal,
  };
}
