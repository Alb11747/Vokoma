import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../api/web_api.dart';
import '../../engine/browser_engine.dart';
import '../../engine/media_details.dart';
import '../../engine/player_engine.dart';
import '../../format.dart';
import '../../platform/web_page.dart';
import '../../sync/watch_state.dart';
import '../player/hotkeys.dart';
import '../player/player_controller.dart';
import '../player/tracks.dart';
import 'web_watch.dart';

/// Why there is no picture.
enum _Failure { checking, unsupported, tooLarge, unavailable, connection, timeout, interrupted }

/// Plays a file as it is on the server, with the controls on top of the video.
/// It opens paused, because a browser refuses to start sound without a click
/// or a key press.
///
/// The web engine cannot switch tracks, knows no chapters and cannot change the
/// loudness, so there are no controls for them.
class WebPlayerScreen extends StatefulWidget {
  const WebPlayerScreen({
    super.key,
    required this.api,
    required this.page,
    required this.watch,
    required this.createEngine,
    required this.file,
    required this.place,
  });

  final WebApi api;
  final WebPage page;
  final WebWatch watch;
  final BrowserEngine Function() createEngine;
  final FileEntry file;
  final MediaPlace place;

  /// The same as in the native player.
  static const hideAfter = Duration(seconds: 4);

  /// How long to look for the reason of a failure.
  static const checkTimeout = Duration(seconds: 10);

  static const speeds = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 2.5, 3.0];

  @override
  State<WebPlayerScreen> createState() => _WebPlayerScreenState();
}

class _WebPlayerScreenState extends State<WebPlayerScreen> {
  late final BrowserEngine _engine = widget.createEngine();
  late final PlayerController _controller = PlayerController(_engine);

  // One widget for as long as the player is open. Another one could recreate
  // the video element.
  late final Widget _view = _engine.buildView(fit: BoxFit.contain);
  late final Uri _uri = widget.api.contentUri(widget.file.fileId);
  final _subscriptions = <StreamSubscription<Object?>>[];

  /// Counts the times the file was opened, to drop answers for earlier ones.
  int _attempt = 0;
  bool _opened = false;
  _Failure? _failure;

  /// Where to open the file again. The engine forgets its position when
  /// playback fails.
  Duration? _resumeAt;
  VoidCallback? _closeWatch;

  /// Ends the question to the server that comes before opening. Null once the
  /// engine has the file.
  Completer<void>? _check;

  /// Play or Pause pressed during [_check], for the engine.
  bool _playWhenReady = false;

  bool _controls = true;
  Timer? _hideTimer;

  @override
  void initState() {
    super.initState();
    _subscriptions.addAll([
      // Before opening, or a quick failure would be missed.
      _engine.failedStream.listen((uri) {
        if (uri == _uri) unawaited(_failed(_attempt));
      }),
      _engine.errorStream.listen(_report),
      _engine.playingStream.listen((_) => _wake()),
      _engine.positionStream.listen((position) {
        if (_engine case TransportPlayback(remuxing: true, settled: false)) return;
        if (_opened && _engine.state != EngineState.idle && _engine.failure == null) _resumeAt = position;
      }),
      _engine.stateStream.listen((_) {
        // A failure after opening comes only as an error and this state.
        if (_opened && _engine.state == EngineState.idle) unawaited(_failed(_attempt));
        _update();
      }),
      for (final changes in [_engine.durationStream, _engine.mutedStream, _engine.speedStream])
        changes.listen((_) => _update()),
    ]);
    unawaited(_open());
  }

  @override
  void dispose() {
    _attempt++;
    _check?.complete();
    _hideTimer?.cancel();
    for (final s in _subscriptions) {
      unawaited(s.cancel());
    }
    _closeWatch?.call();
    _controller.dispose();
    unawaited(_engine.dispose());
    unawaited(widget.page.leaveFullscreen().catchError(_logFullscreen));
    super.dispose();
  }

  void _update() {
    if (mounted) setState(() {});
  }

  /// Files that the server may have to convert, if it can.
  bool get _mayConvert =>
      widget.api.offersConversion && RegExp(r'\.(mkv|mp4|m4v)$', caseSensitive: false).hasMatch(widget.file.name);

  Future<void> _open() async {
    final attempt = ++_attempt;
    // Pictures must come within one time limit, however many steps it takes.
    final waited = Stopwatch()..start();
    _check?.complete();
    final check = _check = _mayConvert ? Completer<void>() : null;
    final answer = check == null ? null : widget.api.conversion(widget.file.fileId, abort: check.future)
      ?..ignore();
    _playWhenReady = false;
    var start = _resumeAt ?? Duration.zero;
    if (_resumeAt == null) {
      try {
        start = await widget.watch.startOf(widget.file, widget.place);
      } catch (error) {
        debugPrint('Could not read where to start: ${error.runtimeType}');
      }
      if (attempt != _attempt) return;
    }
    // Shows the place while the video loads.
    _controller.opened(start);
    _update();
    try {
      if (answer == null) {
        await _engine.open(_uri, fileName: widget.file.name, play: false, start: start);
      } else {
        final json = await answer.timeout(BrowserEngine.openTimeout - waited.elapsed);
        if (attempt != _attempt) return;
        var details = json == null ? null : MediaDetails.fromJson(json);
        if (details != null) {
          final preference = widget.watch.tracks(widget.file, widget.place);
          details = details.withAudio(chooseTracks(details.tracks, preference: preference).audio?.id);
        }
        _check = null;
        await _engine.open(
          _uri,
          fileName: widget.file.name,
          play: _playWhenReady,
          start: start,
          details: details,
          timeout: BrowserEngine.openTimeout - waited.elapsed,
        );
      }
    } on SessionExpiredException {
      return; // The sign-in page is already on its way.
    } catch (error) {
      debugPrint('Could not open the video: ${error.runtimeType}');
      if (attempt != _attempt || _check == null) return _failed(attempt);
      // The server did not answer, so there is nothing more to ask it.
      _check!.complete();
      _check = null;
      setState(() => _failure = error is TimeoutException ? _Failure.timeout : _Failure.connection);
      return;
    }
    if (attempt != _attempt || _failure != null) return;
    // Opening also completes when the file failed, maybe before
    // [PlayerEngine.failedStream] says so.
    if (_engine.state == EngineState.idle) return _failed(attempt);
    _closeWatch = widget.watch.opened(_controller, widget.file, widget.place);
    setState(() => _opened = true);
  }

  Future<void> _failed(int attempt) async {
    if (attempt != _attempt || _failure != null) return;
    ScaffoldMessenger.of(context).clearSnackBars();
    _closeWatch?.call();
    _closeWatch = null;
    final reason = _engine.failure;
    setState(() {
      _opened = false;
      _failure = _Failure.checking;
    });
    _Failure failure;
    try {
      final available = await widget.api.contentAvailable(widget.file.fileId).timeout(WebPlayerScreen.checkTimeout);
      failure = !available
          ? _Failure.unavailable
          : switch (reason) {
              // Only the browser can say this. That the server has the file
              // does not show what was wrong.
              PlaybackFailure.format => _Failure.unsupported,
              PlaybackFailure.tooLarge => _Failure.tooLarge,
              PlaybackFailure.timeout => _Failure.timeout,
              PlaybackFailure.transfer || null => _Failure.interrupted,
            };
    } on SessionExpiredException {
      return; // The sign-in page is already on its way.
    } catch (error) {
      debugPrint('Could not check the video: ${error.runtimeType}');
      failure = _Failure.connection;
    }
    if (attempt == _attempt) setState(() => _failure = failure);
  }

  void _retry() {
    setState(() => _failure = null);
    unawaited(_open());
  }

  void _report(String message) {
    // The panel says it better.
    if (!mounted || _failure != null) return;
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  static void _logFullscreen(Object error) => debugPrint('Could not change fullscreen: ${error.runtimeType}');

  // Controls

  /// Shows the controls. They hide again unless the video is paused.
  void _wake() {
    if (!mounted) return;
    setState(() => _controls = true);
    _hideTimer?.cancel();
    if (!_engine.playing) return;
    _hideTimer = Timer(WebPlayerScreen.hideAfter, () {
      if (mounted && _engine.playing) setState(() => _controls = false);
    });
  }

  /// Must reach the engine without waiting first: the browser only accepts
  /// playing as a direct result of the click or key press.
  Future<void> _perform(PlayerAction action, {bool isRepeat = false}) async {
    // Playing is allowed earlier: a phone may load nothing before that.
    if (_failure != null || !_opened && action is! TogglePlay) return;
    _wake();
    if (_check != null) {
      if (action is TogglePlay && !isRepeat) setState(() => _playWhenReady = !_playWhenReady);
      return;
    }
    try {
      await _controller.perform(action, isRepeat: isRepeat);
    } catch (error) {
      // For example when the browser refuses to play.
      _report('$error');
    }
  }

  void _toggleFullscreen() {
    if (widget.page.canFullscreen) unawaited(widget.page.toggleFullscreen().catchError(_logFullscreen));
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent || ModalRoute.of(context)?.isCurrent == false) return KeyEventResult.ignored;
    final action = actionForKeyboard(event.logicalKey, HardwareKeyboard.instance);
    if (action == null) return KeyEventResult.ignored;
    final isRepeat = event is KeyRepeatEvent;
    switch (action) {
      // Nothing to choose or save here. The browser keeps these keys.
      case ToggleAudioLanguage() || CycleAudio() || AddBookmark():
        return KeyEventResult.ignored;
      case ToggleFullscreen():
        if (!isRepeat) _toggleFullscreen();
      case Back():
        // In fullscreen the browser takes this key itself.
        if (!isRepeat) unawaited(Navigator.of(context).maybePop());
      default:
        unawaited(_perform(action, isRepeat: isRepeat));
    }
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: Colors.black,
    body: Focus(
      autofocus: true,
      onKeyEvent: _onKey,
      child: Stack(
        fit: StackFit.expand,
        children: [
          _view,
          MouseRegion(
            cursor: _controls ? MouseCursor.defer : SystemMouseCursors.none,
            onHover: (_) => _wake(),
            child: Semantics(
              label: 'Show controls',
              button: true,
              child: GestureDetector(behavior: HitTestBehavior.opaque, onTap: _wake),
            ),
          ),
          if (_failure case final failure?)
            _FailurePanel(failure: failure, onRetry: _retry, onGetApp: widget.page.openAppDownloads)
          else ...[
            if (!_opened || _engine.state == EngineState.buffering)
              const IgnorePointer(
                child: Center(child: CircularProgressIndicator(color: Colors.white)),
              ),
            // Keeps its state while hidden, or a choice in an open speed menu
            // would be lost.
            Visibility(visible: _controls, maintainState: true, child: _overlay()),
          ],
        ],
      ),
    ),
  );

  Widget _overlay() => Stack(
    fit: StackFit.expand,
    children: [
      const IgnorePointer(
        child: DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [Colors.black54, Colors.transparent, Colors.transparent, Colors.black87],
              stops: [0, 0.2, 0.7, 1],
            ),
          ),
        ),
      ),
      SafeArea(
        minimum: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        child: DefaultTextStyle.merge(
          style: const TextStyle(color: Colors.white),
          child: Column(
            children: [
              Row(
                children: [
                  _button(Icons.arrow_back, 'Back', () => unawaited(Navigator.of(context).maybePop())),
                  Expanded(
                    child: IgnorePointer(child: Text(widget.file.name, maxLines: 1, overflow: TextOverflow.ellipsis)),
                  ),
                ],
              ),
              const Spacer(),
              MouseRegion(
                onHover: (_) => _wake(),
                child: ListenableBuilder(
                  listenable: _controller.seekTarget,
                  builder: (context, _) => StreamBuilder<Duration>(
                    stream: _engine.positionStream,
                    builder: (context, _) => Column(mainAxisSize: MainAxisSize.min, children: [_seekBar(), _buttons()]),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    ],
  );

  Widget _seekBar() {
    final end = _engine.duration.inMilliseconds.toDouble();
    final enabled = _opened && end > 0;
    // The arrow keys belong to the player, also after a click on the bar.
    return ExcludeFocus(
      child: Slider(
        max: enabled ? end : 1,
        value: enabled ? _controller.position.inMilliseconds.toDouble().clamp(0.0, end) : 0,
        semanticFormatterCallback: (ms) => formatDuration(Duration(milliseconds: ms.round())),
        onChangeStart: (_) => _controller.scrubStart(),
        onChanged: enabled ? (ms) => _controller.scrubTo(Duration(milliseconds: ms.round())) : null,
        onChangeEnd: (ms) {
          _controller.scrubEnd(Duration(milliseconds: ms.round()));
          _wake();
        },
      ),
    );
  }

  Widget _buttons() {
    final playing = _engine.playing || _check != null && _playWhenReady;
    final (icon, label) = switch (_engine.state) {
      EngineState.ended => (Icons.replay, 'Play again'),
      _ when playing => (Icons.pause, 'Pause'),
      _ => (Icons.play_arrow, 'Play'),
    };
    // On a phone the time needs the room.
    final frames = _opened && !playing && MediaQuery.sizeOf(context).width >= 480;
    return Row(
      children: [
        _button(icon, label, () => unawaited(_perform(const TogglePlay())), size: 32),
        _button(
          _engine.muted ? Icons.volume_off : Icons.volume_up,
          _engine.muted ? 'Unmute' : 'Mute',
          _opened ? () => unawaited(_perform(const ToggleMute())) : null,
        ),
        const SizedBox(width: 8),
        Expanded(
          child: IgnorePointer(
            child: Text(
              '${formatDuration(_controller.position)} / ${formatDuration(_engine.duration)}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontFeatures: [FontFeature.tabularFigures()]),
            ),
          ),
        ),
        if (frames) ...[
          _button(Icons.chevron_left, 'Previous frame', () => unawaited(_perform(const StepFrame(forward: false)))),
          _button(Icons.chevron_right, 'Next frame', () => unawaited(_perform(const StepFrame(forward: true)))),
        ],
        PopupMenuButton<double>(
          tooltip: 'Speed',
          enabled: _opened,
          initialValue: _engine.speed,
          onSelected: (speed) => unawaited(_setSpeed(speed)),
          itemBuilder: (_) => [
            for (final speed in WebPlayerScreen.speeds)
              PopupMenuItem(value: speed, child: Text(PlayerController.speedLabel(speed))),
          ],
          child: Padding(padding: const EdgeInsets.all(12), child: Text(PlayerController.speedLabel(_engine.speed))),
        ),
        if (widget.page.canFullscreen) _button(Icons.fullscreen, 'Fullscreen', _toggleFullscreen),
      ],
    );
  }

  Future<void> _setSpeed(double speed) async {
    try {
      await _controller.setSpeed(speed);
    } catch (error) {
      _report('$error');
    }
  }

  Widget _button(IconData icon, String tooltip, VoidCallback? onPressed, {double size = 24}) => IconButton(
    iconSize: size,
    icon: Icon(icon),
    color: Colors.white,
    disabledColor: Colors.white38,
    tooltip: tooltip,
    onPressed: onPressed,
  );
}

/// Covers the player when the file did not open or cannot go on.
class _FailurePanel extends StatelessWidget {
  const _FailurePanel({required this.failure, required this.onRetry, required this.onGetApp});

  final _Failure failure;
  final VoidCallback onRetry;
  final VoidCallback onGetApp;

  @override
  Widget build(BuildContext context) {
    final (title, text) = switch (failure) {
      _Failure.checking => ("This video can't be played", 'Looking for the reason…'),
      _Failure.unsupported => (
        "This browser can't play this video",
        'The server has the file, but it is damaged or in a format that this browser does not support. '
            'Open the same video in the Vokoma app for Windows or Android, which plays many more formats.',
      ),
      _Failure.tooLarge => (
        'This video is too large for this browser',
        'The browser cannot hold enough of it at once. '
            'Open the same video in the Vokoma app for Windows or Android.',
      ),
      _Failure.unavailable => (
        'This video is not available',
        'It is no longer on the server, or its disk is not available right now.',
      ),
      _Failure.timeout => (
        'The video took too long to load',
        'The connection or the server may be slow. Try again, and press Play while it loads.',
      ),
      _Failure.interrupted => ('Loading was interrupted', 'The video did not arrive completely. Try again.'),
      _Failure.connection => ('No connection to the server', 'Check the connection, then try again.'),
    };
    return Material(
      color: Colors.black,
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 480),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(title, style: Theme.of(context).textTheme.titleLarge, textAlign: TextAlign.center),
                const SizedBox(height: 8),
                Text(text, textAlign: TextAlign.center),
                const SizedBox(height: 16),
                if (failure == _Failure.unsupported || failure == _Failure.tooLarge)
                  FilledButton(onPressed: onGetApp, child: const Text('Get the Vokoma app')),
                if (failure != _Failure.checking) TextButton(onPressed: onRetry, child: const Text('Try again')),
                TextButton(onPressed: () => Navigator.of(context).maybePop(), child: const Text('Back')),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
