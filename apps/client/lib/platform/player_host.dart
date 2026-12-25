import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

/// How the screen turns while the player is open.
enum ScreenRotation { follow, lock, landscape, portrait }

/// What the phone tells the player.
abstract interface class PlayerHostEvents {
  /// A call or another player took the sound, or headphones were unplugged.
  void onPauseRequested();

  /// Buttons of the picture-in-picture window.
  void onToggleRequested();
  void onSeekRequested({required bool forward});

  void onPictureInPicture(bool inside);

  /// True on unmetered Wi-Fi by the same test as downloads, null without a
  /// network.
  void onNetwork(bool? unmetered);
}

/// Android's side of the player, in PlayerHost.kt.
class PlayerHost {
  PlayerHost(this._events);

  static bool get supported => Platform.isAndroid;

  static const _channel = MethodChannel('app.vokoma/player');

  final PlayerHostEvents _events;

  Future<({bool pip, bool? unmetered})> start() async {
    _channel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'pause':
          _events.onPauseRequested();
        case 'toggle':
          _events.onToggleRequested();
        case 'seek':
          _events.onSeekRequested(forward: call.arguments as bool);
        case 'pip':
          _events.onPictureInPicture(call.arguments as bool);
        case 'network':
          _events.onNetwork(call.arguments as bool?);
        default:
          throw MissingPluginException(call.method);
      }
    });
    final result = (await _channel.invokeMapMethod<String, Object?>('start'))!;
    return (pip: result['pip'] as bool, unmetered: result['unmetered'] as bool?);
  }

  /// Whether the network is unmetered, without opening a player. True where
  /// there is no such test, null without a network.
  static Future<bool?> unmetered() async => supported ? _channel.invokeMethod<bool>('unmetered') : true;

  Future<void> stop() {
    _channel.setMethodCallHandler(null);
    return _channel.invokeMethod<void>('stop');
  }

  /// Reports the player's state. While playing, the app holds the sound and
  /// enters picture-in-picture when the user leaves. False when Android
  /// refuses the sound, as it does during a call.
  Future<bool> setPlayback({required bool playing, Size? video}) async => (await _channel.invokeMethod<bool>(
    'playback',
    {'playing': playing, 'width': video?.width.round(), 'height': video?.height.round()},
  ))!;

  /// False when the user has turned picture-in-picture off for the app.
  Future<bool> enterPictureInPicture() async => (await _channel.invokeMethod<bool>('enterPip'))!;

  Future<void> rotate(ScreenRotation rotation) => _channel.invokeMethod<void>('rotation', rotation.name);
}
