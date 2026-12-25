import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../api/api.dart';
import '../../api/media_proxy.dart';
import '../../engine/mpv_engine.dart';
import '../../engine/player_engine.dart';
import '../../format.dart';
import '../../platform/player_host.dart';
import '../../platform/window.dart';
import 'hotkeys.dart';
import 'player_controller.dart';
import 'player_settings.dart';
import 'stream_gate.dart';
import 'touch/touch_player.dart';
import 'tracks.dart';

/// Plays one file. Keyboard: the M0 hotkeys. Mouse clicks on the video do
/// nothing. Touch (Android): see [TouchPlayer].
class PlayerScreen extends StatefulWidget {
  const PlayerScreen({
    super.key,
    required this.api,
    required this.file,
    required this.releasePlayback,
    required this.settings,
    required this.folder,
    this.localFile,
  });

  final Uri? localFile;
  final Api api;
  final FileEntry file;
  final VoidCallback releasePlayback;
  final PlayerSettings settings;

  /// What track choices are remembered for.
  final String folder;

  @override
  State<PlayerScreen> createState() => _PlayerScreenState();
}

class _PlayerScreenState extends State<PlayerScreen> with WidgetsBindingObserver implements PlayerHostEvents {
  final PlayerEngine _engine = MpvEngine();
  late final PlayerController _controller = PlayerController(_engine, tracks: TrackMemory.instance.of(widget.folder));
  late final _gate = StreamGate(streaming: widget.localFile == null, alwaysAllow: widget.settings.allowMetered);
  MediaProxy? _proxy;
  final _subscriptions = <StreamSubscription<Object?>>[];
  bool _fullscreen = false;

  PlayerHost? _host;
  bool _pipAvailable = false;
  bool _inPip = false;
  bool? _barsHidden;

  /// Counts openings, so an outdated one does not go on after its wait.
  int _opening = 0;

  /// Where and how to go on once the network may be used; null unless
  /// playback is held back. Part 2b can start from a saved position here.
  ({Duration position, bool play, String? audio, String? subtitle})? _blocked;

  /// Set until an opened file has its tracks and plays.
  ({Duration position, bool play})? _pending;

  String? _osd;
  Timer? _osdTimer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _subscriptions.add(_engine.errorStream.listen(_showError));
    unawaited(_start());
  }

  Future<void> _start() async {
    if (PlayerHost.supported) {
      final host = _host = PlayerHost(this);
      _subscriptions.addAll([
        _engine.playingStream.listen((_) => _reportPlayback()),
        _engine.videoSizeStream.listen((_) => _reportPlayback()),
      ]);
      final info = await host.start();
      if (!mounted) return;
      _gate.network(info.unmetered);
      setState(() => _pipAvailable = info.pip);
    }
    if (_gate.allowed) return _open(Duration.zero, play: true);
    setState(() => _blocked = (position: Duration.zero, play: true, audio: null, subtitle: null));
  }

  /// Opens the file paused, chooses its tracks, then plays, so nothing is
  /// heard from the wrong track.
  Future<void> _open(Duration position, {required bool play, String? audio, String? subtitle}) async {
    final opening = ++_opening;
    bool outdated() => !mounted || opening != _opening;
    _pending = (position: position, play: play);
    try {
      var uri = widget.localFile;
      var headers = const <String, String>{};
      if (uri == null) {
        final proxy = await MediaProxy.start(widget.api);
        if (outdated()) return unawaited(proxy.close());
        _proxy = proxy;
        uri = proxy.uriFor(widget.file.fileId);
        headers = proxy.playerHeaders;
      }
      await _engine.open(uri, httpHeaders: headers, fileName: widget.file.name, play: false, start: position);
      // Never completes for a file that cannot be opened. The engine reports
      // that error, and the wait ends with the engine.
      if (_engine.tracks.isEmpty) {
        await _engine.tracksStream.firstWhere((t) => t.isNotEmpty, orElse: () => const []);
      }
      if (outdated()) return;
      if (audio == null) {
        await _controller.applyTracks();
      } else {
        await _engine.selectTrack(TrackKind.audio, audio);
        await _engine.selectTrack(TrackKind.subtitle, subtitle);
      }
      if (outdated()) return;
      final resume = _pending!.play && _visible;
      _pending = null;
      if (resume) await _engine.play();
    } catch (error) {
      _showError('Could not open the file: $error');
    }
  }

  /// False once Android has stopped the app: nothing may start playing then.
  bool get _visible =>
      !Platform.isAndroid ||
      switch (WidgetsBinding.instance.lifecycleState) {
        AppLifecycleState.paused || AppLifecycleState.hidden || AppLifecycleState.detached => false,
        _ => true,
      };

  /// The phone moved to a metered network. Closing the proxy is what stops
  /// the reading: a paused engine would keep filling its buffer. The file is
  /// opened again afterwards, because the engine treats the lost connection as
  /// the end of the file.
  void _block() {
    if (_blocked != null) return;
    final pending = _pending;
    final position = pending?.position ?? _controller.position;
    final playing = _controller.suspend();
    _opening++;
    _pending = null;
    // An open menu would hide the question.
    final route = ModalRoute.of(context);
    if (route != null && route.isActive) Navigator.of(context).popUntil((r) => r == route);
    final proxy = _proxy;
    _proxy = null;
    if (proxy != null) unawaited(proxy.close());
    setState(
      () => _blocked = (
        position: position,
        play: pending?.play ?? playing,
        audio: selected(_engine.tracks, TrackKind.audio)?.id,
        subtitle: selected(_engine.tracks, TrackKind.subtitle)?.id,
      ),
    );
  }

  void _unblock({bool play = true}) {
    final from = _blocked;
    if (from == null) return;
    setState(() => _blocked = null);
    unawaited(_open(from.position, play: from.play && play, audio: from.audio, subtitle: from.subtitle));
  }

  Future<void> _reportPlayback() async {
    final granted = await _host!.setPlayback(playing: _engine.playing, video: _engine.videoSize);
    if (!granted && mounted) {
      await _engine.pause();
      _showError('Another app is using the sound, for example a call.');
    }
  }

  // PlayerHostEvents

  @override
  void onPauseRequested() {
    if (_pending case final pending?) _pending = (position: pending.position, play: false);
    unawaited(_engine.pause());
  }

  @override
  void onToggleRequested() {
    if (_blocked == null) unawaited(_engine.playOrPause());
  }

  @override
  void onSeekRequested({required bool forward}) {
    if (_blocked != null) return;
    const step = Duration(seconds: 10);
    _controller.touchSeek(_controller.position + (forward ? step : -step));
  }

  @override
  void onPictureInPicture(bool inside) {
    if (mounted) setState(() => _inPip = inside);
  }

  @override
  void onNetwork(bool? unmetered) {
    if (!mounted) return;
    _gate.network(unmetered);
    if (!_gate.allowed) {
      _block();
    } else if (unmetered == true && _visible) {
      _unblock();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Wi-Fi may have come back while the app was away. It was left on
    // purpose, so the video waits for the user.
    if (state == AppLifecycleState.resumed && _gate.unmetered == true) _unblock(play: false);
  }

  Future<void> _enterPip() async {
    if (!await _host!.enterPictureInPicture()) {
      _showError('Picture-in-picture is turned off for Vokoma in the Android settings.');
    }
  }

  void _showError(String message) {
    // Without a connection the engine reports errors that the user expects.
    if (!mounted || _blocked != null) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _osdTimer?.cancel();
    for (final s in _subscriptions) {
      unawaited(s.cancel());
    }
    if (_fullscreen && Platform.isWindows) unawaited(AppWindow.setFullscreen(false));
    if (Platform.isAndroid) unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
    if (_host case final host?) unawaited(host.stop());
    _controller.dispose();
    unawaited(
      _engine.dispose().whenComplete(() async {
        await _proxy?.close();
        widget.releasePlayback();
      }),
    );
    super.dispose();
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    final action = actionForKeyboard(event.logicalKey, HardwareKeyboard.instance);
    if (action == null) return KeyEventResult.ignored;
    final isRepeat = event is KeyRepeatEvent;
    switch (action) {
      case ToggleFullscreen():
        if (!isRepeat) unawaited(_setFullscreen(!_fullscreen));
      case Back():
        if (isRepeat) break;
        if (_fullscreen) {
          unawaited(_setFullscreen(false));
        } else {
          Navigator.of(context).maybePop();
        }
      default:
        if (_blocked != null) break;
        unawaited(_controller.perform(action, isRepeat: isRepeat).then(_flashOsd));
    }
    return KeyEventResult.handled;
  }

  Future<void> _setFullscreen(bool value) async {
    if (!Platform.isWindows) return;
    await AppWindow.setFullscreen(value);
    if (mounted) setState(() => _fullscreen = value);
  }

  /// Shows the position, plus [message] if given, for a moment.
  void _flashOsd(String? message) {
    if (!mounted) return;
    _osdTimer?.cancel();
    setState(() => _osd = message ?? '');
    _osdTimer = Timer(const Duration(milliseconds: 1500), () {
      if (mounted) setState(() => _osd = null);
    });
  }

  /// The system bars hide only in landscape.
  void _updateBars(BuildContext context) {
    if (!Platform.isAndroid || _inPip) return;
    final hide = MediaQuery.orientationOf(context) == Orientation.landscape;
    if (hide == _barsHidden) return;
    _barsHidden = hide;
    unawaited(SystemChrome.setEnabledSystemUIMode(hide ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge));
  }

  @override
  Widget build(BuildContext context) {
    _updateBars(context);
    return Scaffold(
      backgroundColor: Colors.black,
      body: Focus(
        autofocus: true,
        onKeyEvent: _onKey,
        child: Stack(
          fit: StackFit.expand,
          children: [
            // On desktop nothing takes pointer input, so clicks on the video
            // do nothing.
            if (_host case final host?)
              TouchPlayer(
                controller: _controller,
                settings: widget.settings,
                title: widget.file.name,
                inPictureInPicture: _inPip,
                onPictureInPicture: _pipAvailable ? _enterPip : null,
                onRotate: (rotation) => unawaited(host.rotate(rotation)),
              )
            else
              _engine.buildView(),
            if (_osd != null)
              Positioned(
                left: 16,
                top: 16,
                child: _Osd(engine: _engine, message: _osd!),
              ),
            if (_blocked != null)
              MeteredNetworkPanel(
                small: _inPip,
                onAllowOnce: () {
                  _gate.allowOnce();
                  _unblock();
                },
                onAlwaysAllow: () {
                  _gate.alwaysAllow = true;
                  unawaited(widget.settings.setAllowMetered(true));
                  _unblock();
                },
              ),
          ],
        ),
      ),
    );
  }
}

/// Covers the player until the user allows streaming on a metered network. A
/// panel and not a dialog, so it can disappear by itself when Wi-Fi returns
/// and also fits the picture-in-picture window.
class MeteredNetworkPanel extends StatelessWidget {
  const MeteredNetworkPanel({super.key, required this.small, required this.onAllowOnce, required this.onAlwaysAllow});

  final bool small;
  final VoidCallback onAllowOnce;
  final VoidCallback onAlwaysAllow;

  @override
  Widget build(BuildContext context) => Material(
    color: Colors.black87,
    child: Center(
      child: small
          ? const Text('Paused: no Wi-Fi')
          : SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text('Stream on mobile data?', style: Theme.of(context).textTheme.titleLarge),
                  const SizedBox(height: 8),
                  const Text(
                    'This video is not saved on the phone, and the network is metered.',
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 16),
                  FilledButton(onPressed: onAllowOnce, child: const Text('Stream this time')),
                  TextButton(onPressed: onAlwaysAllow, child: const Text('Always allow')),
                  TextButton(onPressed: () => Navigator.of(context).maybePop(), child: const Text('Back')),
                ],
              ),
            ),
    ),
  );
}

class _Osd extends StatelessWidget {
  const _Osd({required this.engine, required this.message});

  final PlayerEngine engine;
  final String message;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(color: Colors.black54, borderRadius: BorderRadius.circular(4)),
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      child: StreamBuilder<Duration>(
        stream: engine.positionStream,
        builder: (context, _) => Text(
          [
            if (message.isNotEmpty) message,
            '${formatDuration(engine.position)} / ${formatDuration(engine.duration)}',
          ].join('   '),
          style: const TextStyle(color: Colors.white, fontFeatures: [FontFeature.tabularFigures()]),
        ),
      ),
    ),
  );
}
