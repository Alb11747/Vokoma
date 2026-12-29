import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// What starting the app opens.
enum OnStart {
  lastAnywhere('Last video on any device'),
  lastHere('Last video on this device'),
  startScreen('Start screen');

  const OnStart(this.label);
  final String label;
}

/// Player settings of this device.
class PlayerSettings extends ChangeNotifier {
  PlayerSettings._(this._prefs);

  static PlayerSettings? _instance;
  static Future<PlayerSettings> load() async => _instance ??= PlayerSettings._(await SharedPreferences.getInstance());

  @visibleForTesting
  static void reset() => _instance = null;

  static const seekSeconds = [5, 10, 15, 20, 30];
  static const holdSpeeds = [1.5, 2.0, 2.5, 3.0, 4.0];
  static const minPipOpacity = 0.3;

  final SharedPreferences _prefs;

  /// How far a double-tap jumps.
  Duration get doubleTapSeek => Duration(seconds: _prefs.getInt('player.doubleTapSeconds') ?? 10);
  Future<void> setDoubleTapSeek(int seconds) => _save(_prefs.setInt('player.doubleTapSeconds', seconds));

  /// The speed while a finger holds the video.
  double get holdSpeed => _prefs.getDouble('player.holdSpeed') ?? 2.0;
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
  const PlayerSettingsScreen({super.key, required this.touch});

  /// Whether there are touch controls and a metered-network test.
  final bool touch;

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
              if (touch) ...[
                ListTile(
                  title: const Text('Double-tap jump'),
                  trailing: DropdownButton<int>(
                    value: settings.doubleTapSeek.inSeconds,
                    items: [
                      for (final s in PlayerSettings.seekSeconds) DropdownMenuItem(value: s, child: Text('$s s')),
                    ],
                    onChanged: (value) => settings.setDoubleTapSeek(value!),
                  ),
                ),
                ListTile(
                  title: const Text('Speed while holding'),
                  trailing: DropdownButton<double>(
                    value: settings.holdSpeed,
                    items: [for (final s in PlayerSettings.holdSpeeds) DropdownMenuItem(value: s, child: Text('$s×'))],
                    onChanged: (value) => settings.setHoldSpeed(value!),
                  ),
                ),
                SwitchListTile(
                  title: const Text('Always stream on mobile data'),
                  subtitle: const Text('Also on Wi-Fi marked as metered. Off: ask each time.'),
                  value: settings.allowMetered,
                  onChanged: settings.setAllowMetered,
                ),
              ],
            ],
          ),
        );
      },
    ),
  );
}
