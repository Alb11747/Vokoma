import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../engine/player_engine.dart';
import '../../../format.dart';
import '../../../platform/player_host.dart';
import '../../../sync/watch_state.dart';
import '../chapters.dart';
import '../player_controller.dart';
import '../player_settings.dart';
import '../previews.dart';
import '../touch_gestures.dart';
import 'player_menu.dart';
import 'seek_bar.dart';

/// The video with the touch interface on top. The gesture rules themselves
/// are in [TouchGestures].
class TouchPlayer extends StatefulWidget {
  const TouchPlayer({
    super.key,
    required this.controller,
    required this.settings,
    required this.title,
    required this.inPictureInPicture,
    required this.onPictureInPicture,
    required this.onRotate,
    this.chatButton,
    this.heatmap = const [],
    this.watched,
    this.previews,
    this.showControls = false,
  });

  final PlayerController controller;
  final PlayerSettings settings;
  final String title;
  final Widget? chatButton;
  final List<double> heatmap;

  /// Only the picture is drawn then; Android draws the buttons.
  final bool inPictureInPicture;

  /// Null where the phone has no picture-in-picture.
  final VoidCallback? onPictureInPicture;
  final ValueChanged<ScreenRotation> onRotate;

  /// What was seen of the video, for the seek bar.
  final ValueListenable<List<WatchRange>>? watched;

  /// The images above the seek bar.
  final Previews? previews;

  /// Start with the controls on screen, for a video that opens paused.
  final bool showControls;

  static const hideAfter = Duration(seconds: 4);

  @override
  State<TouchPlayer> createState() => _TouchPlayerState();
}

class _TouchPlayerState extends State<TouchPlayer> implements TouchActions {
  late final _gestures = TouchGestures(this);
  final _subscriptions = <StreamSubscription<Object?>>[];

  late bool _controls = widget.showControls;
  bool _controlsBeforeTap = false;
  Timer? _hideTimer;

  ZoomState _zoom = ZoomState.none;
  bool _crop = false;

  // Resizing the video for chat or rotation must not recreate its surface.
  late final _contained = _engine.buildView();
  late final _covered = _engine.buildView(fit: BoxFit.cover);
  bool _rotationLocked = false;

  bool _holding = false;
  Duration? _jump;
  Timer? _jumpTimer;

  List<SkipSection> _sections = const [];
  SkipSection? _section;
  bool _sectionIsNew = false;
  Timer? _sectionTimer;

  PlayerController get _controller => widget.controller;
  PlayerEngine get _engine => _controller.engine;

  @override
  void initState() {
    super.initState();
    _subscriptions.addAll([
      _engine.playingStream.listen((_) => _scheduleHide()),
      _engine.chaptersStream.listen((_) => _findSections()),
      _engine.durationStream.listen((_) => _findSections()),
      _engine.positionStream.listen((_) => _updateSection()),
    ]);
    _findSections();
  }

  @override
  void didUpdateWidget(TouchPlayer old) {
    super.didUpdateWidget(old);
    if (widget.inPictureInPicture && !old.inPictureInPicture) {
      _controls = false;
      _zoom = ZoomState.none;
      _gestures.forgetZoom();
    }
  }

  @override
  void dispose() {
    _gestures.dispose();
    for (final s in _subscriptions) {
      unawaited(s.cancel());
    }
    _hideTimer?.cancel();
    _jumpTimer?.cancel();
    _sectionTimer?.cancel();
    super.dispose();
  }

  // Controls

  void _setControls(bool visible) {
    setState(() => _controls = visible);
    _scheduleHide();
  }

  /// Restarts the time until the controls hide. They stay while paused.
  void _scheduleHide() {
    _hideTimer?.cancel();
    if (!_controls || !_engine.playing) return;
    _hideTimer = Timer(TouchPlayer.hideAfter, () {
      if (mounted) setState(() => _controls = false);
    });
  }

  void _findSections() {
    _sections = skipSections(_engine.chapters, _engine.duration);
    _updateSection();
  }

  void _updateSection() {
    final section = skipAt(_sections, _controller.position);
    if (section?.start == _section?.start && section?.label == _section?.label) return;
    _sectionTimer?.cancel();
    setState(() {
      _section = section;
      _sectionIsNew = section != null;
    });
    if (section == null) return;
    _sectionTimer = Timer(skipButtonTime, () {
      if (mounted) setState(() => _sectionIsNew = false);
    });
  }

  // TouchActions

  @override
  void toggleControls() {
    _controlsBeforeTap = _controls;
    _setControls(!_controls);
  }

  @override
  void undoToggle() => _setControls(_controlsBeforeTap);

  @override
  void tapSeek({required bool forward, required bool first}) {
    final step = widget.settings.doubleTapSeek;
    final total = _controller.tapSeek(forward ? step : -step, first: first);
    _jumpTimer?.cancel();
    setState(() => _jump = total);
    _jumpTimer = Timer(TouchGestures.seriesTime, () {
      if (mounted) setState(() => _jump = null);
    });
    _scheduleHide();
  }

  @override
  void holdStart() {
    if (_engine.state == EngineState.ended) return;
    unawaited(HapticFeedback.selectionClick());
    _controller.holdStart(widget.settings.holdSpeed);
    setState(() {
      _holding = true;
      _controls = false;
    });
  }

  @override
  void holdEnd() {
    _controller.holdEnd();
    if (mounted) setState(() => _holding = false);
  }

  @override
  void zoom(ZoomState zoom) => setState(() => _zoom = zoom);

  // Buttons

  void _togglePlay() {
    unawaited(_controller.togglePlay());
    _scheduleHide();
  }

  void _toggleFullscreen(bool landscape) {
    widget.onRotate(landscape ? ScreenRotation.portrait : ScreenRotation.landscape);
    _scheduleHide();
  }

  Future<void> _openMenu() => showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    constraints: const BoxConstraints(maxWidth: 480),
    builder: (_) => PlayerMenu(
      controller: _controller,
      crop: _crop,
      onCrop: (crop) => setState(() {
        _crop = crop;
        _gestures.resetZoom();
      }),
      rotationLocked: _rotationLocked,
      onLockRotation: (lock) {
        _rotationLocked = lock;
        widget.onRotate(lock ? ScreenRotation.lock : ScreenRotation.follow);
      },
      onNight: (night) {
        unawaited(_controller.setNight(night));
        unawaited(widget.settings.setNightMode(night));
      },
    ),
  );

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final size = constraints.biggest;
      if (size != _gestures.size) {
        // A zoomed place means nothing after the screen has turned.
        _zoom = ZoomState.none;
        _gestures
          ..size = size
          ..forgetZoom();
      }
      final bare = widget.inPictureInPicture;
      final section = _section;
      return Stack(
        fit: StackFit.expand,
        children: [
          ClipRect(
            child: Transform(
              alignment: Alignment.center,
              transform: Matrix4.translationValues(_zoom.offset.dx, _zoom.offset.dy, 0)
                ..scaleByDouble(_zoom.scale, _zoom.scale, 1, 1),
              child: _crop && !bare ? _covered : _contained,
            ),
          ),
          if (!bare) ...[
            Semantics(
              label: _controls ? 'Hide controls' : 'Show controls',
              button: true,
              onTap: toggleControls,
              child: Listener(
                behavior: HitTestBehavior.opaque,
                onPointerDown: (e) => _gestures.down(e.pointer, e.localPosition),
                onPointerMove: (e) => _gestures.move(e.pointer, e.localPosition),
                onPointerUp: (e) => _gestures.up(e.pointer),
                onPointerCancel: (e) => _gestures.cancel(e.pointer),
              ),
            ),
            if (!_controls) Center(child: _Spinner(engine: _engine)),
            AnimatedSwitcher(
              duration: const Duration(milliseconds: 120),
              layoutBuilder: (current, previous) => Stack(
                fit: StackFit.expand,
                children: [
                  for (final p in previous) IgnorePointer(child: p),
                  ?current,
                ],
              ),
              child: _controls ? _overlay(context) : const SizedBox.shrink(),
            ),
            if (_jump case final jump?) _JumpLabel(jump: jump),
            if (_holding)
              Align(
                alignment: Alignment.topCenter,
                child: SafeArea(
                  minimum: const EdgeInsets.only(top: 24),
                  child: _Pill(text: '${widget.settings.holdSpeed}× ▸▸'),
                ),
              ),
            if (section != null && (_controls || _sectionIsNew) && !_holding)
              Align(
                alignment: Alignment.bottomRight,
                child: SafeArea(
                  minimum: const EdgeInsets.all(16),
                  child: Padding(
                    // Above the seek bar and the buttons, also while they are hidden,
                    // so the button does not move under the finger.
                    padding: const EdgeInsets.only(bottom: 100),
                    child: FilledButton.tonal(
                      onPressed: () {
                        _controller.touchSeek(section.end, mode: SeekMode.exact);
                        _updateSection();
                      },
                      child: Text(section.label),
                    ),
                  ),
                ),
              ),
          ],
        ],
      );
    },
  );

  Widget _overlay(BuildContext context) {
    final landscape = MediaQuery.orientationOf(context) == Orientation.landscape;
    return IconTheme(
      data: const IconThemeData(color: Colors.white),
      child: DefaultTextStyle.merge(
        style: const TextStyle(color: Colors.white),
        child: Stack(
          fit: StackFit.expand,
          children: [
            const IgnorePointer(child: ColoredBox(color: Colors.black45)),
            SafeArea(
              minimum: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
              child: Column(children: [_topRow(), const Spacer(), _bottom(landscape)]),
            ),
            Center(child: _playButton()),
          ],
        ),
      ),
    );
  }

  Widget _topRow() => Row(
    children: [
      IconButton(
        icon: const Icon(Icons.arrow_back, color: Colors.white),
        tooltip: 'Back',
        onPressed: () => Navigator.of(context).maybePop(),
      ),
      Expanded(
        // Taps on the title belong to the video underneath.
        child: IgnorePointer(child: Text(widget.title, maxLines: 1, overflow: TextOverflow.ellipsis)),
      ),
      ?widget.chatButton,
      if (widget.onPictureInPicture case final enter?)
        IconButton(
          icon: const Icon(Icons.picture_in_picture_alt, color: Colors.white),
          tooltip: 'Picture-in-picture',
          onPressed: enter,
        ),
      IconButton(
        icon: const Icon(Icons.more_vert, color: Colors.white),
        tooltip: 'More',
        onPressed: _openMenu,
      ),
    ],
  );

  // The icon depends on both: seeking back from the end changes only the
  // state, and pausing while buffering changes only [PlayerEngine.playing].
  Widget _playButton() => StreamBuilder<EngineState>(
    stream: _engine.stateStream,
    builder: (context, _) => StreamBuilder<bool>(
      stream: _engine.playingStream,
      builder: (context, _) => Stack(
        alignment: Alignment.center,
        children: [
          _Spinner(engine: _engine),
          IconButton(
            iconSize: 56,
            icon: Icon(
              _engine.state == EngineState.ended
                  ? Icons.replay
                  : _engine.playing
                  ? Icons.pause
                  : Icons.play_arrow,
              color: Colors.white,
            ),
            tooltip: _engine.playing ? 'Pause' : 'Play',
            onPressed: _togglePlay,
          ),
        ],
      ),
    ),
  );

  Widget _bottom(bool landscape) => ListenableBuilder(
    listenable: Listenable.merge([_controller.seekTarget, widget.watched]),
    builder: (context, _) => StreamBuilder<Duration>(
      stream: _engine.positionStream,
      builder: (context, _) {
        final position = _controller.position;
        final chapter = chapterAt(_engine.chapters, position)?.title ?? '';
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SeekBar(
              position: position,
              duration: _engine.duration,
              chapters: _engine.chapters,
              watched: widget.watched?.value ?? const [],
              heatmap: widget.heatmap,
              previews: widget.previews,
              shape: _engine.videoSize?.aspectRatio,
              onStart: () {
                widget.previews?.retry();
                _controller.scrubStart();
                _hideTimer?.cancel();
              },
              onMove: _controller.scrubTo,
              onEnd: (position) {
                _controller.scrubEnd(position);
                _scheduleHide();
              },
              onSeek: (position) {
                _controller.touchSeek(position);
                _scheduleHide();
              },
            ),
            Row(
              children: [
                Expanded(
                  child: IgnorePointer(
                    child: Text(
                      [
                        '${formatDuration(position)} / ${formatDuration(_engine.duration)}',
                        if (chapter.isNotEmpty) chapter,
                      ].join('  ·  '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontFeatures: [FontFeature.tabularFigures()]),
                    ),
                  ),
                ),
                StreamBuilder<bool>(
                  stream: _engine.playingStream,
                  builder: (context, _) => Row(
                    children: [
                      if (!_engine.playing) ...[
                        IconButton(
                          icon: const Icon(Icons.chevron_left, color: Colors.white),
                          tooltip: 'Previous frame',
                          onPressed: () => _controller.step(forward: false),
                        ),
                        IconButton(
                          icon: const Icon(Icons.chevron_right, color: Colors.white),
                          tooltip: 'Next frame',
                          onPressed: () => _controller.step(forward: true),
                        ),
                      ],
                    ],
                  ),
                ),
                IconButton(
                  icon: Icon(landscape ? Icons.fullscreen_exit : Icons.fullscreen, color: Colors.white),
                  tooltip: landscape ? 'Leave fullscreen' : 'Fullscreen',
                  onPressed: () => _toggleFullscreen(landscape),
                ),
              ],
            ),
          ],
        );
      },
    ),
  );
}

/// Turns while the engine waits for data. Every seek passes through that
/// state, so it appears only after a moment.
class _Spinner extends StatefulWidget {
  const _Spinner({required this.engine});

  final PlayerEngine engine;

  @override
  State<_Spinner> createState() => _SpinnerState();
}

class _SpinnerState extends State<_Spinner> {
  late final StreamSubscription<EngineState> _states;
  Timer? _delay;
  bool _visible = false;

  @override
  void initState() {
    super.initState();
    _states = widget.engine.stateStream.listen((_) => _update());
    _update();
  }

  void _update() {
    if (widget.engine.state != EngineState.buffering) {
      _delay?.cancel();
      _delay = null;
      if (_visible) setState(() => _visible = false);
    } else {
      _delay ??= Timer(const Duration(milliseconds: 400), () {
        if (mounted) setState(() => _visible = true);
      });
    }
  }

  @override
  void dispose() {
    _delay?.cancel();
    unawaited(_states.cancel());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => IgnorePointer(
    child: SizedBox.square(
      dimension: 80,
      child: _visible ? const CircularProgressIndicator(color: Colors.white, strokeWidth: 3) : null,
    ),
  );
}

class _JumpLabel extends StatelessWidget {
  const _JumpLabel({required this.jump});

  final Duration jump;

  @override
  Widget build(BuildContext context) {
    final forward = jump > Duration.zero;
    return IgnorePointer(
      child: Align(
        alignment: Alignment(forward ? 0.7 : -0.7, 0),
        child: _Pill(text: '${forward ? '+' : '−'}${jump.inSeconds.abs()} s'),
      ),
    );
  }
}

class _Pill extends StatelessWidget {
  const _Pill({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) => IgnorePointer(
    child: DecoratedBox(
      decoration: BoxDecoration(color: Colors.black54, borderRadius: BorderRadius.circular(24)),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: Text(text, style: const TextStyle(color: Colors.white, fontSize: 18)),
      ),
    ),
  );
}
