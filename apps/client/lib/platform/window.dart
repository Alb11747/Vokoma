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

  static final _pipExits = StreamController<String?>.broadcast();

  /// The window left [WindowMode.pip] by itself: with null after a click on its
  /// exit button, else with what failed. It is normal again.
  static Stream<String?> get pipExits {
    _channel.setMethodCallHandler((call) async {
      if (call.method != 'pipExited') throw MissingPluginException(call.method);
      _pipExits.add(call.arguments as String?);
    });
    return _pipExits.stream;
  }

  /// Fails with a [PlatformException]; the window is normal then. [opacity]
  /// is for [WindowMode.pip].
  static Future<void> setMode(WindowMode mode, {double opacity = 1}) =>
      _channel.invokeMethod<void>('setMode', {'mode': mode.name, 'opacity': opacity});
}
