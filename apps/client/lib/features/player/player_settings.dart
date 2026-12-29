import 'dart:math';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../downloads/downloads.dart';
import '../downloads/scope_consent.dart';
import 'hotkeys.dart';
import 'player_controller.dart';

/// What starting the app opens.
enum OnStart {
  lastAnywhere('Last video on any device'),
  lastHere('Last video on this device'),
  startScreen('Start screen');

  const OnStart(this.label);
  final String label;
}

/// The arrow keys, each with the modifier it is held with.
enum ArrowJump {
  plain('Arrow keys', 'player.arrowSeconds', 5),
  shift('Shift + arrow keys', 'player.arrowShiftSeconds', 30),
  ctrl('Ctrl + arrow keys', 'player.arrowCtrlSeconds', 90),
  alt('Alt + arrow keys', 'player.arrowAltSeconds', 1);

  const ArrowJump(this.label, this._key, this._default);
  final String label;
  final String _key;
  final int _default;
}

/// Player settings of this device.
class PlayerSettings extends ChangeNotifier {
  PlayerSettings._(this._prefs);

  static PlayerSettings? _instance;
  static Future<PlayerSettings> load() async => _instance ??= PlayerSettings._(await SharedPreferences.getInstance());

  @visibleForTesting
  static void reset() => _instance = null;

  static const seekSeconds = [5, 10, 15, 20, 30];
  static const arrowSeconds = [1, 2, 3, 5, 10, 15, 20, 30, 45, 60, 90, 120, 180, 300];

  /// Also the choices for [maxSpeed], so a hold speed above a lower maximum
  /// becomes another choice. All are above normal speed, which must stay
  /// possible.
  static const holdSpeeds = [1.5, 2.0, 2.5, 3.0, PlayerController.topSpeed];

  /// Multiples of 0.05, as [PlayerController] rounds to that.
  static const speedSteps = [0.05, 0.1, 0.25, 0.5];
  static const minPipOpacity = 0.3;

  final SharedPreferences _prefs;

  /// A stored value that is no choice (any more) counts as not set.
  static T _choice<T>(T? stored, List<T> choices, T otherwise) =>
      stored != null && choices.contains(stored) ? stored : otherwise;

  /// How far a double-tap jumps.
  Duration get doubleTapSeek => Duration(seconds: _choice(_prefs.getInt('player.doubleTapSeconds'), seekSeconds, 10));
  Future<void> setDoubleTapSeek(int seconds) => _save(_prefs.setInt('player.doubleTapSeconds', seconds));

  /// How far an arrow key jumps.
  Duration arrowJump(ArrowJump jump) =>
      Duration(seconds: _choice(_prefs.getInt(jump._key), arrowSeconds, jump._default));
  Future<void> setArrowJump(ArrowJump jump, int seconds) => _save(_prefs.setInt(jump._key, seconds));

  /// How much one press of a speed key or button changes.
  double get speedStep => _choice(_prefs.getDouble('player.speedStep'), speedSteps, const KeySteps().speed);
  Future<void> setSpeedStep(double step) => _save(_prefs.setDouble('player.speedStep', step));

  KeySteps get keySteps => KeySteps(
    seek: arrowJump(ArrowJump.plain),
    seekShift: arrowJump(ArrowJump.shift),
    seekCtrl: arrowJump(ArrowJump.ctrl),
    seekAlt: arrowJump(ArrowJump.alt),
    speed: speedStep,
  );

  /// No speed of the player is above this.
  double get maxSpeed => _choice(_prefs.getDouble('player.maxSpeed'), holdSpeeds, PlayerController.topSpeed);
  Future<void> setMaxSpeed(double speed) => _save(_prefs.setDouble('player.maxSpeed', speed));

  /// The speed while a finger holds the video, at most [maxSpeed]. The chosen
  /// one stays stored and returns with a higher maximum.
  double get holdSpeed => min(_choice(_prefs.getDouble('player.holdSpeed'), holdSpeeds, 2.0), maxSpeed);
  Future<void> setHoldSpeed(double speed) => _save(_prefs.setDouble('player.holdSpeed', speed));

  /// Stream over metered networks without asking.
  bool get allowMetered => _prefs.getBool('player.allowMetered') ?? false;
  Future<void> setAllowMetered(bool allow) => _save(_prefs.setBool('player.allowMetered', allow));

  /// Without a choice it is shown, but not on a phone held sideways.
  bool showChat(Orientation orientation, {bool desktop = false}) =>
      _prefs.getBool('player.chat.${orientation.name}') ?? (desktop || orientation == Orientation.portrait);
  Future<void> setChat(Orientation orientation, bool show) =>
      _save(_prefs.setBool('player.chat.${orientation.name}', show));

  /// Makes quiet parts louder and loud ones quieter.
  bool get nightMode => _prefs.getBool('player.nightMode') ?? false;
  Future<void> setNightMode(bool on) => _save(_prefs.setBool('player.nightMode', on));

  /// Whether auto speed was last turned on in the player. A speed chosen by
  /// hand ends it only for the open video.
  bool get autoSpeed => _prefs.getBool('player.autoSpeed') ?? false;
  Future<void> setAutoSpeed(bool on) => _save(_prefs.setBool('player.autoSpeed', on));

  /// How solid the picture-in-picture window on Windows is.
  double get pipOpacity => (_prefs.getDouble('player.pipOpacity') ?? 0.8).clamp(minPipOpacity, 1.0);
  Future<void> setPipOpacity(double opacity) => _save(_prefs.setDouble('player.pipOpacity', opacity));

  OnStart get onStart => OnStart.values.asNameMap()[_prefs.getString('start.open')] ?? OnStart.lastAnywhere;
  Future<void> setOnStart(OnStart value) => _save(_prefs.setString('start.open', value.name));

  Future<void> _save(Future<bool> write) async {
    if (!await write) throw StateError('Could not save the setting');
    notifyListeners();
  }
}

class PlayerSettingsScreen extends StatelessWidget {
  const PlayerSettingsScreen({super.key, required this.phone, this.downloads});

  /// Whether there is a metered-network test. Everything else is shown on every
  /// device: a computer can have a touch screen, and a phone a keyboard.
  final bool phone;

  /// Null where nothing can be downloaded.
  final Downloads? downloads;

  static Widget _heading(BuildContext context, String text) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 24, 16, 8),
    child: Text(text, style: Theme.of(context).textTheme.titleSmall),
  );

  static Widget _dropdown<T>(
    String title, {
    required T value,
    required Iterable<T> choices,
    required String unit,
    required ValueChanged<T> onChanged,
  }) => ListTile(
    title: Text(title),
    trailing: DropdownButton<T>(
      value: value,
      items: [for (final c in choices) DropdownMenuItem(value: c, child: Text('$c$unit'))],
      onChanged: (value) => onChanged(value as T),
    ),
  );

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Settings')),
    body: FutureBuilder(
      future: PlayerSettings.load(),
      builder: (context, snapshot) {
        final settings = snapshot.data;
        if (settings == null) return const SizedBox.shrink();
        return ListenableBuilder(
          listenable: settings,
          builder: (context, _) => ListView(
            children: [
              ListTile(
                title: const Text('When the app starts, open'),
                subtitle: DropdownButton<OnStart>(
                  value: settings.onStart,
                  isExpanded: true,
                  items: [for (final s in OnStart.values) DropdownMenuItem(value: s, child: Text(s.label))],
                  onChanged: (value) => settings.setOnStart(value!),
                ),
              ),
              SwitchListTile(
                title: const Text('Night mode'),
                subtitle: const Text('Quiet speech becomes louder and loud scenes quieter.'),
                value: settings.nightMode,
                onChanged: settings.setNightMode,
              ),
              _heading(context, 'Jumps'),
              _dropdown(
                'Double-tap',
                value: settings.doubleTapSeek.inSeconds,
                choices: PlayerSettings.seekSeconds,
                unit: ' s',
                onChanged: settings.setDoubleTapSeek,
              ),
              for (final jump in ArrowJump.values)
                _dropdown(
                  jump.label,
                  value: settings.arrowJump(jump).inSeconds,
                  choices: PlayerSettings.arrowSeconds,
                  unit: ' s',
                  onChanged: (seconds) => settings.setArrowJump(jump, seconds),
                ),
              _heading(context, 'Speed'),
              _dropdown(
                'While holding a finger on the video',
                value: settings.holdSpeed,
                choices: PlayerSettings.holdSpeeds.where((s) => s <= settings.maxSpeed),
                unit: '×',
                onChanged: settings.setHoldSpeed,
              ),
              _dropdown(
                'Step of slower and faster',
                value: settings.speedStep,
                choices: PlayerSettings.speedSteps,
                unit: '×',
                onChanged: settings.setSpeedStep,
              ),
              _dropdown(
                'Maximum',
                value: settings.maxSpeed,
                choices: PlayerSettings.holdSpeeds,
                unit: '×',
                onChanged: settings.setMaxSpeed,
              ),
              if (phone) ...[
                _heading(context, 'Network'),
                SwitchListTile(
                  title: const Text('Always stream on mobile data'),
                  subtitle: const Text('Also on Wi-Fi marked as metered. Off: ask each time.'),
                  value: settings.allowMetered,
                  onChanged: settings.setAllowMetered,
                ),
              ],
              if (downloads case final downloads?) ...[
                _heading(context, 'Automatic downloads'),
                ScopeConsentSettings(downloads: downloads),
              ],
            ],
          ),
        );
      },
    ),
  );
}
