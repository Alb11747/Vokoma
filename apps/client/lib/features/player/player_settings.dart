import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Player settings of this device.
class PlayerSettings extends ChangeNotifier {
  PlayerSettings._(this._prefs);

  static PlayerSettings? _instance;
  static Future<PlayerSettings> load() async => _instance ??= PlayerSettings._(await SharedPreferences.getInstance());

  @visibleForTesting
  static void reset() => _instance = null;

  static const seekSeconds = [5, 10, 15, 20, 30];
  static const holdSpeeds = [1.5, 2.0, 2.5, 3.0, 4.0];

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

  Future<void> _save(Future<bool> write) async {
    if (!await write) throw StateError('Could not save the setting');
    notifyListeners();
  }
}

class PlayerSettingsScreen extends StatelessWidget {
  const PlayerSettingsScreen({super.key});

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Player settings')),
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
                title: const Text('Double-tap jump'),
                trailing: DropdownButton<int>(
                  value: settings.doubleTapSeek.inSeconds,
                  items: [for (final s in PlayerSettings.seekSeconds) DropdownMenuItem(value: s, child: Text('$s s'))],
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
          ),
        );
      },
    ),
  );
}
