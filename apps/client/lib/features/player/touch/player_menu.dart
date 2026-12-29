import 'dart:async';

import 'package:flutter/material.dart';

import '../../../engine/player_engine.dart';
import '../hotkeys.dart';
import '../player_controller.dart';
import '../player_settings.dart';
import '../tracks.dart';

enum _Page { main, speed, audio, subtitles }

/// The ⋮ menu: speed, crop to fill, audio, subtitles, night mode, the
/// opacity of picture-in-picture and lock rotation.
class PlayerMenu extends StatefulWidget {
  const PlayerMenu({
    super.key,
    required this.controller,
    required this.speedStep,
    required this.crop,
    required this.onCrop,
    required this.rotationLocked,
    required this.onLockRotation,
    required this.onNight,
    this.onAutoSpeed,
    this.pipOpacity,
    this.onPipOpacity,
  });

  final PlayerController controller;

  /// How much Slower and Faster change.
  final double speedStep;
  final bool crop;
  final ValueChanged<bool> onCrop;
  final bool rotationLocked;

  /// Null where the screen does not turn.
  final ValueChanged<bool>? onLockRotation;
  final ValueChanged<bool> onNight;

  /// Null where auto speed is not offered.
  final ValueChanged<bool>? onAutoSpeed;

  /// Null where the system decides how picture-in-picture looks.
  final double? pipOpacity;
  final ValueChanged<double>? onPipOpacity;

  @override
  State<PlayerMenu> createState() => _PlayerMenuState();
}

class _PlayerMenuState extends State<PlayerMenu> {
  static const _speeds = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0];

  var _page = _Page.main;
  late var _crop = widget.crop;
  late var _locked = widget.rotationLocked;
  late var _night = widget.controller.night;
  late var _pipOpacity = widget.pipOpacity;

  PlayerEngine get _engine => widget.controller.engine;

  void _show(_Page page) => setState(() => _page = page);

  void _closeAfter(Future<void> action) {
    unawaited(action);
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) => StreamBuilder<List<MediaTrack>>(
    stream: _engine.tracksStream,
    // Auto speed changes the speed while the menu is open.
    builder: (context, _) => StreamBuilder<double>(
      stream: _engine.speedStream,
      builder: (context, _) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.symmetric(vertical: 8),
          children: switch (_page) {
            _Page.main => _main(),
            _Page.speed => _speed(),
            _Page.audio => _audio(),
            _Page.subtitles => _subtitles(),
          },
        ),
      ),
    ),
  );

  List<Widget> _main() {
    final audio = selected(_engine.tracks, TrackKind.audio);
    final subtitle = selected(_engine.tracks, TrackKind.subtitle);
    return [
      ListTile(
        leading: const Icon(Icons.speed),
        title: const Text('Speed'),
        trailing: Text(
          [if (widget.controller.autoSpeed) 'Auto', PlayerController.speedLabel(_engine.speed)].join(' · '),
        ),
        onTap: () => _show(_Page.speed),
      ),
      SwitchListTile(
        secondary: const Icon(Icons.crop),
        title: const Text('Crop to fill'),
        value: _crop,
        onChanged: (value) {
          setState(() => _crop = value);
          widget.onCrop(value);
        },
      ),
      ListTile(
        leading: const Icon(Icons.audiotrack),
        title: const Text('Audio'),
        subtitle: Text(audio == null ? 'None' : trackLabel(audio)),
        onTap: () => _show(_Page.audio),
      ),
      ListTile(
        leading: const Icon(Icons.subtitles_outlined),
        title: const Text('Subtitles'),
        subtitle: Text(subtitle == null ? 'Off' : trackLabel(subtitle)),
        onTap: () => _show(_Page.subtitles),
      ),
      SwitchListTile(
        secondary: const Icon(Icons.nightlight_outlined),
        title: const Text('Night mode'),
        value: _night,
        onChanged: (value) {
          setState(() => _night = value);
          widget.onNight(value);
        },
      ),
      if (_pipOpacity case final opacity?)
        ListTile(
          leading: const Icon(Icons.picture_in_picture_alt),
          title: const Text('Picture-in-picture opacity'),
          subtitle: Slider(
            value: opacity,
            min: PlayerSettings.minPipOpacity,
            divisions: 14,
            label: '${(opacity * 100).round()}%',
            semanticFormatterCallback: (value) => '${(value * 100).round()}%',
            onChanged: (value) => setState(() => _pipOpacity = value),
            onChangeEnd: widget.onPipOpacity,
          ),
        ),
      if (widget.onLockRotation case final lock?)
        SwitchListTile(
          secondary: const Icon(Icons.screen_lock_rotation),
          title: const Text('Lock rotation'),
          value: _locked,
          onChanged: (value) {
            setState(() => _locked = value);
            lock(value);
          },
        ),
    ];
  }

  Widget _header(String title) => ListTile(
    leading: IconButton(icon: const Icon(Icons.arrow_back), tooltip: 'Menu', onPressed: () => _show(_Page.main)),
    title: Text(title, style: Theme.of(context).textTheme.titleMedium),
  );

  List<Widget> _speed() {
    Future<void> change(double delta) async {
      await widget.controller.perform(ChangeSpeed(delta));
      if (mounted) setState(() {});
    }

    return [
      _header('Speed'),
      if (widget.onAutoSpeed case final set?)
        SwitchListTile(
          secondary: const Icon(Icons.fast_forward_outlined),
          title: const Text('Auto speed'),
          subtitle: Text(
            widget.controller.auto?.available ?? false
                ? 'Faster in silence, normal when the chat is busy.'
                : 'Silence in this video is not known yet.',
          ),
          value: widget.controller.autoSpeed,
          onChanged: (on) => setState(() => set(on)),
        ),
      Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          IconButton(icon: const Icon(Icons.remove), tooltip: 'Slower', onPressed: () => change(-widget.speedStep)),
          SizedBox(
            width: 88,
            child: Text(
              PlayerController.speedLabel(_engine.speed),
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.titleLarge,
            ),
          ),
          IconButton(icon: const Icon(Icons.add), tooltip: 'Faster', onPressed: () => change(widget.speedStep)),
        ],
      ),
      Padding(
        padding: const EdgeInsets.all(16),
        child: Wrap(
          alignment: WrapAlignment.center,
          spacing: 8,
          children: [
            for (final speed in _speeds.where((s) => s <= widget.controller.maxSpeed))
              ChoiceChip(
                label: Text(speed == 1 ? 'Normal' : '$speed×'),
                selected: !widget.controller.autoSpeed && _engine.speed == speed,
                onSelected: (_) => _closeAfter(widget.controller.setSpeed(speed)),
              ),
          ],
        ),
      ),
    ];
  }

  Widget _choice(String label, {required bool isSelected, required VoidCallback onTap}) => ListTile(
    leading: isSelected ? const Icon(Icons.check) : const SizedBox(width: 24),
    title: Text(label),
    selected: isSelected,
    onTap: onTap,
  );

  List<Widget> _audio() => [
    _header('Audio'),
    if (switchTarget(_engine.tracks) case final target?)
      ListTile(
        leading: const Icon(Icons.swap_horiz),
        title: const Text('Switch audio language'),
        subtitle: Text(target == 'en' ? 'To English' : 'To Japanese'),
        onTap: () => _closeAfter(widget.controller.switchAudioLanguage()),
      ),
    for (final t in _engine.tracks.where((t) => t.kind == TrackKind.audio))
      _choice(trackLabel(t), isSelected: t.isSelected, onTap: () => _closeAfter(widget.controller.pickAudio(t))),
  ];

  List<Widget> _subtitles() => [
    _header('Subtitles'),
    _choice(
      'Off',
      isSelected: selected(_engine.tracks, TrackKind.subtitle) == null,
      onTap: () => _closeAfter(widget.controller.pickSubtitle(null)),
    ),
    for (final t in _engine.tracks.where((t) => t.kind == TrackKind.subtitle))
      _choice(trackLabel(t), isSelected: t.isSelected, onTap: () => _closeAfter(widget.controller.pickSubtitle(t))),
  ];
}
