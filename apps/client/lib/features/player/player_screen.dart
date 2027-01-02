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
import '../../sync/sync_client.dart';
import '../../sync/watch_state.dart';
import '../downloads/downloads.dart';
import '../downloads/scope_consent.dart';
import 'auto_speed.dart';
import 'bookmarks.dart';
import 'broadcast.dart';
import 'broadcast_session.dart';
import 'chat/chat_layout.dart';
import 'connection_watch.dart';
import 'hotkeys.dart';
import 'player_controller.dart';
import 'player_settings.dart';
import 'previews.dart';
import 'stream_gate.dart';
import 'touch/touch_player.dart';
import 'tracks.dart';
import 'watch_recorder.dart';

/// Why playback is held back.
enum _Hold {
  /// The network costs money, and the user has not agreed.
  metered,

  /// The connection broke. The player goes on by itself.
  lost,

  /// The engine cannot play the file.
  failed,
}

/// Plays one file or a verified broadcast. Keyboard: see [actionFor]. Mouse and touch: see [TouchPlayer].
class PlayerScreen extends StatefulWidget {
  const PlayerScreen({
    super.key,
    required this.api,
    required this.file,
    required this.releasePlayback,
    required this.settings,
    required this.sync,
    required this.itemId,
    this.broadcast,
    this.place,
    this.start = Duration.zero,
    this.play = true,
    this.localFile,
    this.savedPreviews,
    this.previewFile,
    this.onDownloads,
    this.downloads,
    this.listing,
  });

  @visibleForTesting
  static PlayerEngine Function() createEngine = MpvEngine.new;

  final BroadcastSession? broadcast;
  final Uri? localFile;

  /// The server's answer about previews that [localFile] was saved with, and
  /// the file with their images.
  final Map<String, dynamic>? savedPreviews;
  final File? previewFile;

  /// Shows the downloads, after the player has closed.
  final VoidCallback? onDownloads;

  /// Offers to download the next videos; null where that is not offered.
  final Downloads? downloads;

  /// The folder listing that the video was opened from, if any.
  final List<Json>? listing;
  final Api api;
  final FileEntry file;
  final VoidCallback releasePlayback;
  final PlayerSettings settings;

  final SyncClient sync;

  /// What the position and the watched parts are kept for.
  final String itemId;

  /// The folder that track choices are remembered for. Without one they last
  /// only while the file is open.
  final MediaPlace? place;

  final Duration start;

  /// Whether to play at once. The app opens the last video paused.
  final bool play;

  @override
  State<PlayerScreen> createState() => _PlayerScreenState();
}

class _PlayerScreenState extends State<PlayerScreen> with WidgetsBindingObserver implements PlayerHostEvents {
  late FileEntry _file = widget.file;
  late MediaPlace? _place = widget.place;
  late Uri? _local = widget.localFile;
  late String _itemId = widget.itemId;
  BroadcastTimeline? get _timeline => widget.broadcast?.timeline;

  final PlayerEngine _engine = PlayerScreen.createEngine();
  late final PlayerController _controller = PlayerController(
    _engine,
    timeline: _timeline,
    activePart: _timeline?.parts.firstWhere((p) => p.itemId == _itemId),
    beginSwitch: _beginSwitch,
    cancelReadiness: _cancelOpening,
    switchPart: _switchPart,
    tracks: switch (_place) {
      final place? => widget.sync.store.tracks(place.rootId, place.folder, itemId: _itemId),
      null => null,
    },
    onTracksChosen: _saveTracks,
    maxSpeed: widget.settings.maxSpeed,
    auto: widget.place?.kind == 'stream' ? AutoSpeed(enabled: widget.settings.autoSpeed) : null,
  );
  late final _recorder = WatchRecorder(
    _controller,
    widget.sync,
    _itemId,
    onError: (error) {
      debugPrint('Could not save the position: $error');
      _showError('Could not save the position.');
    },
  );
  late final _bookmarks = PlayerBookmarks(widget.sync, _itemId, timeline: _timeline);
  late final _gate = StreamGate(streaming: _local == null, alwaysAllow: widget.settings.allowMetered);
  late Previews _previews = _makePreviews(widget.savedPreviews, widget.previewFile);
  Previews _makePreviews(Map<String, dynamic>? saved, File? image) => Previews(
    widget.api,
    _file.fileId,
    saved: saved,
    imageFile: image,
    part: _controller.pendingSwitch?.target.part ?? _controller.activePart,
    // Not for a broadcast of several recordings yet.
    wantsChapters: _timeline == null && _place?.kind == 'stream',
    mayLoad: () => _blocked == null && !_awaitingSource && _gate.mayLoadExtras,
  );
  MediaProxy? _proxy;
  final _subscriptions = <StreamSubscription<Object?>>[];
  bool _fullscreen = false;

  /// What the window was last asked to be. The answer can still be on its way.
  WindowMode _windowMode = WindowMode.normal;
  int _windowChanges = 0;

  PlayerHost? _host;
  bool _pipAvailable = false;
  bool _inPip = false;
  bool? _barsHidden;

  /// Counts openings, so an outdated one does not go on after its wait.
  int _opening = 0;

  /// Reason for showing a retry or consent panel.
  _Hold? _blocked;
  // A part switch already owns its destination and play intent.
  ({Duration position, bool play, String? audio, String? subtitle})? _resume;

  /// What the engine was told to open for [_opening], null before that. Each
  /// time a stream has another address, so a failure of the last one is known.
  Uri? _uri;

  /// Set until an opened file has its tracks and plays.
  ({Duration position, bool play})? _pending;

  // A failed open has its own panel. Show decoder warnings only if it succeeds.
  String? _openingError;

  /// The phone has no network. Elsewhere this is not known.
  bool _offline = false;

  /// Whether the video could be opened at least once.
  bool _opened = false;

  /// Whether playback was wanted before the engine reported the end.
  bool _wasPlaying = false;

  /// Set when a held back video goes on by itself, until the user pauses it.
  /// What plays then was not started on purpose.
  bool _recovering = false;

  final _watch = ConnectionWatch();
  Timer? _watchTimer;

  static const _retryEvery = Duration(seconds: 5);
  Timer? _retryTimer;
  Completer<void>? _probe;

  /// Where a stuck video was last opened again by itself. If it gets stuck at
  /// that place again, that does not help, and the user decides.
  Duration? _reopenedAt;

  bool get _broken => _local == null && (_offline || (_proxy?.broken ?? false));

  String? _osd;
  Timer? _osdTimer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.settings.addListener(_onSettings);
    _latestPositionAt = _latestStoredAt;
    _subscriptions.add(widget.sync.positions.listen(_onPosition));
    _controller.seekTarget.addListener(_dismissContinue);
    _subscriptions.addAll([_engine.errorStream.listen(_onEngineError), _engine.stateStream.listen(_onState)]);
    _subscriptions.add(
      _engine.playingStream.listen((playing) {
        if (_controller.switching || playing != _engine.playing) return;
        if (playing) _dismissContinue();
        _heard |= playing;
        if (playing) _controller.pauseRequested = false;
        // Some engines publish playing=false immediately before ended.
        // Keep the last play intent at EOF unless the user requested pause.
        final part = _controller.activePart;
        final nearEnd = part != null && _engine.position.inMilliseconds >= part.durationMs - 500;
        if (playing || (!nearEnd && _engine.state != EngineState.ended)) _wasPlaying = playing;
        if (!playing && _recovering && _blocked == null && _pending == null && !_controller.scrubbing) {
          setState(() => _recovering = false);
        }
      }),
    );
    _subscriptions.add(
      _engine.failedStream.listen((uri) {
        // A stream that has played before is not damaged.
        if (uri == _uri) _block(_broken || _opened && _local == null ? _Hold.lost : _Hold.failed);
      }),
    );
    // While the finger moves, [_checkConnection] waits, too.
    _controller.onSeekMissed = () {
      if (_broken && _blocked == null && !_controller.scrubbing) _block(_Hold.lost);
    };
    if (_local == null || _timeline != null) {
      _watchTimer = Timer.periodic(ConnectionWatch.interval, (_) => _checkConnection());
      _retryTimer = Timer.periodic(_retryEvery, (_) => _reopenWhenBack());
    }
    if (AppWindow.supported) {
      _subscriptions.add(AppWindow.pipExits.listen(_onPipExited));
      _subscriptions.add(AppWindow.numpad.listen(_onNumpad));
      FocusManager.instance.addListener(_syncNumpad);
    }
    _previews.addListener(_onPreviews);
    _controller.loudness = _previews.loudness;
    _controller.streamChapters = _previews.streamChapters;
    _updateSpeedSignals();
    unawaited(_start());
  }

  // Keep activations distinct even when a queued message outlives this screen.
  static int _nextActivation = 0;
  int _activation = 0;
  ModalRoute<Object?>? _route;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (AppWindow.supported) {
      _route = ModalRoute.of(context);
      _syncNumpad();
    }
  }

  bool get _canUseNumpad {
    if (_controller.switching || !_opened || _pending != null || _blocked != null) return false;
    if (_route?.isCurrent != true) return false;
    final focus = FocusManager.instance.primaryFocus?.context;
    if (focus == null) return true;
    return focus.widget is! EditableText && focus.findAncestorWidgetOfExactType<EditableText>() == null;
  }

  void _syncNumpad() {
    if (!AppWindow.supported || _canUseNumpad == (_activation > 0)) return;
    _setNumpad(_activation == 0 ? ++_nextActivation : 0);
  }

  void _setNumpad(int activation) {
    _activation = activation;
    unawaited(
      AppWindow.setNumpad(activation).catchError((Object error) {
        if (mounted && activation == _activation && activation >= 0) {
          _showError('Windows global numpad shortcuts are unavailable.');
        } else {
          debugPrint('Could not change numpad shortcuts: ${error.runtimeType}');
        }
      }),
    );
  }

  void _onNumpad(({int activation, int digit}) event) {
    if (!mounted || _activation <= 0 || event.activation != _activation || !_canUseNumpad) return;
    final action = numpadAction(event.digit, widget.settings.keySteps);
    if (action != null) unawaited(_controller.perform(action).then(_flashOsd));
  }

  void _onSettings() => _controller.maxSpeed = widget.settings.maxSpeed;

  int _latestPositionAt = -1;
  Duration? _continueAt;
  SyncedPosition? _deferredPosition;

  int get _latestStoredAt {
    final store = widget.sync.store;
    final group = _timeline;
    if (group == null) return store.item(_itemId)?.position?.at ?? -1;
    return group.latestPosition(group.parts.map((p) => store.item(p.itemId)).whereType<WatchItem>())?.at ?? -1;
  }

  void _onPosition(SyncedPosition position) {
    final member =
        _timeline?.parts.any((p) => p.itemId == position.itemId) ??
        (position.itemId == widget.sync.store.resolve(_itemId));
    if (!member || position.at <= _latestPositionAt) return;
    _latestPositionAt = position.at;
    // Wait for the actual resume position before comparing distances. A
    // subsequent sync replaces this candidate, even if it is our own write.
    if (!_opened || _pending != null) {
      _deferredPosition = position;
      return;
    }
    _considerPosition(position);
  }

  void _considerPosition(SyncedPosition position) {
    final store = widget.sync.store;
    final local = Duration(milliseconds: position.ms);
    final target = _timeline?.enginePosition(position.itemId, local) ?? local;
    // A newer unsent seek on this device still wins over the sync page.
    final offer =
        position.deviceId != null &&
        position.deviceId != widget.api.deviceId &&
        !_engine.playing &&
        _blocked == null &&
        _controller.seekTarget.value == null &&
        (target - _controller.position).abs() >= const Duration(seconds: 10) &&
        store.item(position.itemId)?.position?.at == position.at &&
        position.at >= _latestStoredAt;
    setState(() => _continueAt = offer ? target : null);
  }

  void _dismissContinue() {
    _deferredPosition = null;
    if (_continueAt != null) setState(() => _continueAt = null);
  }

  /// From the chat itself, which can be ready long after the previews.
  List<SpeedWindow>? _chatSpikes;

  /// A broadcast has to forget [_chatSpikes] and call this when [_previews]
  /// becomes that of another part, before `PlayerController.opened`.
  void _updateSpeedSignals() => _controller.setSpeedSignals(
    silenceByTrack: _previews.silenceByTrack,
    chatSpikes: _chatSpikes ?? _previews.chatSpikes,
  );

  bool _heard = false;

  /// The loudness can arrive minutes after a video was opened for the first
  /// time. Once anything was played, it is not even kept: choosing another
  /// track or opening the file again after a lost connection would apply it.
  void _onPreviews() {
    _updateSpeedSignals();
    if (_controller.streamChapters != _previews.streamChapters) {
      setState(() => _controller.streamChapters = _previews.streamChapters);
    }
    if (_heard || _controller.loudness != null || _previews.loudness == null) return;
    _controller.loudness = _previews.loudness;
    final audio = selected(_engine.tracks, TrackKind.audio)?.id;
    if (!_controller.switching && _pending == null && audio != null) unawaited(_controller.selectAudio(audio));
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
      _offline = info.unmetered == null;
      setState(() => _pipAvailable = info.pip);
    }
    if (_gate.allowed && !_broken) return _open(widget.start, play: widget.play);
    final why = _broken ? _Hold.lost : _Hold.metered;
    _controller.opened(widget.start);
    _resume = (position: widget.start, play: widget.play, audio: null, subtitle: null);
    setState(() => _blocked = why);
  }

  void _saveTracks(void Function(TrackPreference) edit) {
    final place = _place;
    if (place == null) return;
    widget.sync.store.editTracks(place, _itemId, edit);
    unawaited(widget.sync.sync());
  }

  /// What was in the bookmark editor when [_block] closed it.
  BookmarkDraft? _interruptedDraft;

  void _resumeDraft() {
    final draft = _interruptedDraft;
    // The small window has no room for it.
    if (draft == null || _controller.switching || _blocked != null || _inPip) return;
    if (!(ModalRoute.of(context)?.isActive ?? false)) return;
    _interruptedDraft = null;
    unawaited(showBookmarkEditor(context, _bookmarks, _controller, draft: draft));
  }

  Future<void> _showBookmarks() => showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    constraints: const BoxConstraints(maxWidth: 480),
    builder: (_) => BookmarkPanel(bookmarks: _bookmarks, controller: _controller),
  );

  /// The engine reports a broken connection as the end of the file. Playing
  /// on would then start at the beginning and lose the place.
  void _onState(EngineState state) {
    if (state != EngineState.ended || _pending != null || _blocked != null) return;
    final part = _controller.activePart;
    if (part != null) {
      if (_controller.switching || _controller.seekTarget.value != null || _engine.state != state) return;
      final remaining = Duration(milliseconds: part.durationMs) - _engine.position;
      // A truncated transfer also emits ended. Require a real final sample
      // from this part, allowing the same slack as WatchTracker.
      if (_broken || _engine.position <= Duration.zero || remaining > const Duration(milliseconds: 500)) {
        _block(_local == null ? _Hold.lost : _Hold.failed);
      } else if (_wasPlaying && !_controller.pauseRequested && !_controller.scrubbing) {
        _controller.advance();
      }
      return;
    }
    if (_local != null) return;
    if (_engine.duration - _controller.position > const Duration(seconds: 10)) _block(_Hold.lost);
  }

  /// The engine can also just stop, without an error or the end of the file,
  /// for example when a seek needs data and the network is gone.
  void _checkConnection() {
    if (_local != null || _awaitingSource) return;
    final waiting =
        _blocked == null &&
        !_controller.scrubbing &&
        (_pending != null ||
            _controller.seekTarget.value != null ||
            (_engine.playing && _engine.state != EngineState.ended));
    final stuck = _watch.stuck(
      waiting: waiting,
      received: _proxy?.received ?? 0,
      position: _engine.position,
      broken: _broken,
    );
    if (stuck) _block(_Hold.lost);
  }

  /// After a lost connection, goes on by itself once the server answers.
  /// [onNetwork] does the same when Android reports a network.
  Future<void> _reopenWhenBack() async {
    final opening = _opening;
    bool mayReopen() =>
        mounted && opening == _opening && _blocked == _Hold.lost && !_offline && _gate.allowed && _visible;
    if (_probe != null || !mayReopen()) return;
    final position = _controller.pendingSwitch?.position ?? _resume!.position;
    final last = _reopenedAt;
    if (last != null && (position - last).abs() < const Duration(seconds: 10)) return;
    final probe = _probe = Completer<void>();
    try {
      final ready = await widget.api.contentAvailable(_file.fileId, probe.future).timeout(const Duration(seconds: 10));
      if (!ready || probe.isCompleted) return;
    } catch (_) {
      return;
    } finally {
      if (!probe.isCompleted) probe.complete();
      _probe = null;
    }
    if (!mayReopen()) return;
    _reopenedAt = position;
    _unblock();
  }

  // Before resolution the file and gate may still describe an abandoned
  // source. Network changes update policy, but cannot hold that source.
  bool get _awaitingSource => _controller.switching && _blocked == null && _cancelOpen == null;
  Completer<void>? _cancelOpen;

  void _closeSource() {
    _uri = null;
    final proxy = _proxy;
    _proxy = null;
    if (proxy != null) unawaited(proxy.close());
  }

  void _cancelOpening() {
    _opening++;
    if (_cancelOpen?.isCompleted == false) _cancelOpen!.complete();
    _cancelOpen = null;
    _pending = null;
    _closeSource();
    _previews.networkChanged();
  }

  bool _beginSwitch() {
    // In particular, wait for the host's first network policy and the
    // initial resume position before accepting a cross-file seek.
    if (!_opened || _pending != null || _blocked != null) return false;
    _recorder.stop();
    _dismissContinue();
    setState(() => _opened = _heard = _wasPlaying = false);
    _syncNumpad();
    _reopenedAt = null;
    return true;
  }

  /// The engine may still contain any abandoned destination. Even returning
  /// to the original owner goes through resolution and a fresh paused open.
  Future<void> _switchPart(PartSwitch request) async {
    final generation = ++_opening;
    bool current() => mounted && generation == _opening && request == _controller.pendingSwitch;
    try {
      _cancelProbe();
      _blocked = null;
      _resume = null;
      _gate.streaming = false;
      await _engine.pause();
      if (!current()) return;
      final source = await widget.broadcast!.resolve(request.target.part);
      if (!current()) return;
      if (source == null) {
        _block(_Hold.failed);
        return;
      }
      _watch.reset();
      _previews.dispose();
      setState(() {
        _file = source.file;
        _place = source.place;
        _local = source.local;
        _gate.streaming = _local == null;
        _chatSpikes = null;
        _previews = _makePreviews(source.previews, source.image)..addListener(_onPreviews);
        _updateSpeedSignals();
        _controller.loudness = _previews.loudness;
      });
      if (!_gate.allowed || _broken) {
        _block(!_gate.allowed ? _Hold.metered : _Hold.lost);
        return;
      }
      await _open(request.position, request: request);
    } catch (error) {
      if (current()) {
        debugPrint('Part switch failed: ${error.runtimeType}');
        _block(_Hold.failed);
      }
    }
  }

  /// Opens the file paused, chooses its tracks, then plays, so nothing is
  /// heard from the wrong track.
  Future<void> _open(
    Duration position, {
    bool play = false,
    String? audio,
    String? subtitle,
    PartSwitch? request,
  }) async {
    final opening = ++_opening;
    final cancel = _cancelOpen = Completer<void>();
    bool outdated() => !mounted || opening != _opening || request != _controller.pendingSwitch;
    _openingError = null;
    if (request == null) _pending = (position: position, play: play);
    _syncNumpad();
    _uri = null;
    final previews = _previews.ask();
    try {
      if (_local == null) {
        // Cached by the server; see "Durations" in the README.
        unawaited(
          widget.api
              .readMetadata(_file.fileId)
              .then<void>((_) {})
              .catchError((Object error) => debugPrint('Could not read the metadata: ${error.runtimeType}')),
        );
      }
      final stage = request?.target.part;
      final offset = stage == null ? _controller.offset : Duration(milliseconds: stage.offsetMs);
      final localStart = position - offset;
      var uri = _local;
      var headers = const <String, String>{};
      if (uri == null) {
        final proxy = await MediaProxy.start(
          widget.api,
          keepEndsOf: _engine is DirectSeekEngine && _engine.seeksDirectly(_file.name)
              ? (fileId: _file.fileId, size: _file.sizeBytes)
              : null,
          startsLater: localStart > Duration.zero,
        );
        if (outdated()) return unawaited(proxy.close());
        _proxy = proxy;
        uri = proxy.uriFor(_file.fileId);
        headers = proxy.playerHeaders;
      }
      // How the engine seeks depends on the format, and a saved copy can have
      // another one than its original.
      final name = _local?.pathSegments.last ?? _file.name;
      _uri = uri;
      await _engine.open(uri, httpHeaders: headers, fileName: name, play: false, start: localStart);
      if (outdated()) return;
      if (stage == null) _controller.opened(position);
      // Goes on with the next file, or ends with the engine, if this one
      // cannot be opened; then `failedStream` or [_checkConnection] says it.
      if (_engine.tracks.isEmpty) {
        final ready = Completer<void>();
        final tracks = _engine.tracksStream.listen(
          (tracks) {
            if (!ready.isCompleted && tracks.isNotEmpty && _engine.tracks.isNotEmpty) ready.complete();
          },
          onError: (Object error, StackTrace stack) {
            if (!ready.isCompleted) ready.completeError(error, stack);
          },
          onDone: () {
            if (!ready.isCompleted) ready.complete();
          },
        );
        try {
          await Future.any<void>([cancel.future, ready.future]);
        } finally {
          // Cancellation stops delivery synchronously. A new source does
          // not depend on cleanup of this broadcast subscription.
          unawaited(tracks.cancel());
        }
      }
      if (outdated()) return;
      // Only request chat once the controller knows the resume position and
      // the host has reported whether this network is metered.
      if (!_opened && stage == null) setState(() => _opened = true);
      // The gain must be there before the first sound. Usually the answer came
      // while the file was opened; a slow one is left for the next time.
      if (_controller.loudness == null) {
        await Future.any([previews, Future<void>.delayed(const Duration(milliseconds: 500))]);
        if (outdated()) return;
      }
      await _controller.setNight(widget.settings.nightMode);
      if (outdated()) return;
      if (audio == null) {
        await _controller.applyTracks();
      } else {
        await _controller.selectAudio(audio);
        await _engine.selectTrack(TrackKind.subtitle, subtitle);
      }
      if (outdated()) return;
      // One commit point after every asynchronous readiness operation.
      // Nothing from a superseded file participates in tracking or playback.
      final bool resume;
      if (request != null) {
        _itemId = request.target.part.itemId;
        setState(() => _opened = true);
        resume = _controller.commitSwitch(request, _recorder.start);
        _resumeDraft();
      } else {
        resume = _pending!.play;
        _pending = null;
        _recorder.start();
        if (_openingError case final message?) _showError(message);
      }
      _syncNumpad();
      final positionFromSync = _deferredPosition;
      _deferredPosition = null;
      if ((!resume || !_visible) && _recovering) setState(() => _recovering = false);
      if (resume && _visible) {
        await _engine.play();
      } else if (positionFromSync != null) {
        _considerPosition(positionFromSync);
      }
    } catch (error) {
      if (!mounted || opening != _opening) return;
      debugPrint('Could not open the file: ${error.runtimeType}');
      if (_timeline != null) {
        _block(_Hold.failed);
      } else if (_pending != null) {
        // Keep the requested start and play intent until Retry, even offline.
        _block(_broken ? _Hold.lost : _Hold.failed);
      } else {
        _showError('Could not open this video.');
      }
    } finally {
      if (_cancelOpen == cancel) _cancelOpen = null;
    }
  }

  /// False once Android has stopped the app: nothing may start playing then.
  bool get _visible =>
      !Platform.isAndroid ||
      switch (WidgetsBinding.instance.lifecycleState) {
        AppLifecycleState.paused || AppLifecycleState.hidden || AppLifecycleState.detached => false,
        _ => true,
      };

  /// Stops playback until [_unblock]. Closing the proxy is what stops
  /// the reading: a paused engine would keep filling its buffer. The file is
  /// opened again afterwards, because the engine treats the lost connection as
  /// the end of the file.
  void _block(_Hold why) {
    if (_blocked != null) return;
    _dismissContinue();
    if (_controller.switching) {
      _controller.holdSwitch();
    } else {
      final pending = _pending;
      final position = pending?.position ?? (_timeline == null ? _controller.position : _controller.actualPosition);
      _recorder
        ..saveAndSend()
        ..stop();
      final cutOff = why == _Hold.lost && _engine.state == EngineState.ended;
      final playing = _controller.suspend(at: position, playing: pending?.play ?? (cutOff ? _wasPlaying : null));
      _resume = (
        position: position,
        play: playing,
        audio: _opened ? selected(_engine.tracks, TrackKind.audio)?.id : null,
        subtitle: _opened ? selected(_engine.tracks, TrackKind.subtitle)?.id : null,
      );
    }
    _cancelOpening();
    _interruptedDraft = _bookmarks.draft ?? _interruptedDraft;
    // An open menu would hide the question.
    final route = ModalRoute.of(context);
    if (route != null && route.isActive) Navigator.of(context).popUntil((r) => r == route);
    setState(() => _blocked = why);
    _syncNumpad();
    if (why == _Hold.lost) unawaited(_reopenWhenBack());
  }

  void _cancelProbe() {
    final probe = _probe;
    if (probe != null && !probe.isCompleted) probe.complete();
  }

  void _unblock({bool play = true}) {
    if (_blocked == null || !_gate.allowed) return;
    _cancelProbe();
    setState(() {
      _blocked = null;
      _recovering = true;
    });
    _watch.reset();
    if (_controller.switching) {
      _controller.retrySwitch(play: play);
      return;
    }
    final from = _resume!;
    _resume = null;
    unawaited(_open(from.position, play: from.play && play, audio: from.audio, subtitle: from.subtitle));
    _resumeDraft();
  }

  Future<void> _reportPlayback() async {
    final granted = await _host!.setPlayback(playing: _engine.playing, video: _engine.videoSize);
    if (!granted && mounted) {
      onPauseRequested();
      _showError('Another app is using the sound, for example a call.');
    }
  }

  // PlayerHostEvents

  @override
  void onPauseRequested() {
    if (_pending case final p?) _pending = (position: p.position, play: false);
    if (_resume case final b?) {
      _resume = (position: b.position, play: false, audio: b.audio, subtitle: b.subtitle);
    }
    unawaited(_controller.pause());
  }

  @override
  void onToggleRequested() {
    if (_blocked == null) unawaited(_controller.togglePlay());
  }

  @override
  void onSeekRequested({required bool forward}) {
    if (_blocked != null) return;
    const step = Duration(seconds: 10);
    _controller.touchSeek(_controller.position + (forward ? step : -step));
  }

  @override
  void onPictureInPicture(bool inside) {
    if (!mounted) return;
    setState(() => _inPip = inside);
    _resumeDraft();
  }

  @override
  void onNetwork(bool? unmetered) {
    if (!mounted) return;
    // Android reports every change of the same network, too.
    final back = unmetered == true ? _gate.unmetered != true : _offline && unmetered != null;
    _offline = unmetered == null;
    setState(() => _gate.network(unmetered)); // It decides which panel is shown.
    _previews.networkChanged();
    if (_awaitingSource) return;
    if (_offline || !_gate.allowed) _cancelProbe();
    if (_offline && _controller.switching && _local == null) {
      _block(_Hold.lost);
    } else if (!_gate.allowed) {
      _block(_Hold.metered);
    } else if (back && _visible && _blocked != _Hold.failed) {
      _unblock();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Android can end the app at any time from here on.
    final leaving = state == AppLifecycleState.hidden || state == AppLifecycleState.detached;
    if (_controller.switching && (leaving || state == AppLifecycleState.paused)) onPauseRequested();
    if (leaving) _recorder.saveAndSend();
    // Wi-Fi may have come back while the app was away. It was left on
    // purpose, so the video waits for the user.
    if (state == AppLifecycleState.resumed && _gate.unmetered == true && _blocked != _Hold.failed) {
      _unblock(play: false);
    }
  }

  final _scopeFeedback = ScopeFeedback();

  /// Whether the next downloads may be looked up and offered now. Also with a
  /// saved copy that uses the network, so the gate decides.
  bool _mayOffer() =>
      !_controller.switching &&
      _opened &&
      _blocked == null &&
      _pending == null &&
      !_recovering &&
      !_offline &&
      !_inPip &&
      _continueAt == null &&
      _gate.mayLoadExtras;

  /// From a message, which can still be there when the player has closed. Then
  /// there is no [widget] any more, and the routes on screen are not ours.
  void _openDownloads(VoidCallback show) {
    if (mounted) {
      final route = ModalRoute.of(context);
      if (route != null && route.isActive) {
        Navigator.of(context)
          ..popUntil((r) => r == route)
          ..pop();
      }
    }
    show();
  }

  Future<void> _enterPip() async {
    if (!await _host!.enterPictureInPicture()) {
      _showError('Picture-in-picture is turned off for Vokoma in the Android settings.');
    }
  }

  /// The engine's messages can contain the address of the media proxy, the id
  /// of the file or a path.
  void _onEngineError(String message) {
    debugPrint('Player: $message');
    // [_checkConnection] shows it in plain words, unless it was only short.
    if (_broken || _controller.switching && _uri == null) return;
    final internal = message.contains(_file.fileId) || message.contains(RegExp(r'://|127\.0\.0\.1|[/\\]\w'));
    final warning = internal ? 'This video could not be loaded.' : message;
    if (_pending != null && _timeline == null) {
      _openingError = warning;
    } else {
      _showError(warning);
    }
  }

  void _showError(String message) {
    // Without a connection the engine reports errors that the user expects.
    if (!mounted || _blocked != null) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  void dispose() {
    _opening++;
    if (_cancelOpen?.isCompleted == false) _cancelOpen!.complete();
    if (AppWindow.supported) {
      FocusManager.instance.removeListener(_syncNumpad);
      _setNumpad(-1);
    }
    WidgetsBinding.instance.removeObserver(this);
    _osdTimer?.cancel();
    _watchTimer?.cancel();
    _retryTimer?.cancel();
    _cancelProbe();
    for (final s in _subscriptions) {
      unawaited(s.cancel());
    }
    // Also when the window is still changing: the runner takes one after the
    // other, and the change back to normal can still fail.
    if (AppWindow.supported && (_windowMode != WindowMode.normal || _fullscreen || _inPip)) {
      unawaited(
        AppWindow.setMode(WindowMode.normal)
            .catchError((Object error) => debugPrint('Could not restore the window: $error')),
      );
    }
    if (Platform.isAndroid) unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
    if (_host case final host?) unawaited(host.stop());
    widget.settings.removeListener(_onSettings);
    _scopeFeedback.dispose();
    _previews.dispose();
    _recorder.dispose();
    _bookmarks.dispose();
    _controller.dispose();
    // The engine can wait for data that never comes, for example after a change
    // of the subtitles. Without the proxy that wait ends.
    if (_proxy case final proxy?) unawaited(proxy.close());
    unawaited(_engine.dispose().whenComplete(widget.releasePlayback));
    super.dispose();
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    // A dialog can already be open before focus moves to its text field.
    if (event is KeyUpEvent || ModalRoute.of(context)?.isCurrent == false) return KeyEventResult.ignored;
    // With NumLock off a passed-through Alt code can look like Alt+arrow.
    if (AppWindow.supported &&
        const [
          PhysicalKeyboardKey.numpad1,
          PhysicalKeyboardKey.numpad2,
          PhysicalKeyboardKey.numpad3,
          PhysicalKeyboardKey.numpad4,
          PhysicalKeyboardKey.numpad5,
          PhysicalKeyboardKey.numpad6,
        ].contains(event.physicalKey)) {
      return KeyEventResult.ignored;
    }
    final action = actionForKeyboard(event.logicalKey, HardwareKeyboard.instance, steps: widget.settings.keySteps);
    if (action == null) return KeyEventResult.ignored;
    final isRepeat = event is KeyRepeatEvent;
    switch (action) {
      case ToggleFullscreen():
        if (!isRepeat) _toggleFullscreen();
      case Back():
        if (isRepeat) break;
        if (_windowMode != WindowMode.normal) {
          unawaited(_setWindowMode(WindowMode.normal));
        } else {
          Navigator.of(context).maybePop();
        }
      case SeekSection() || ToggleAudioLanguage() || CycleAudio():
        // Recovery clears the block before the engine restores the tracks.
        if (!_opened || _pending != null || _blocked != null || isRepeat) break;
        final bookmarks = _bookmarks.value.map((b) => Duration(milliseconds: _bookmarks.timeMs(b)));
        unawaited(_controller.perform(action, bookmarks: bookmarks).then(_flashOsd));
      case AddBookmark():
        // The place is not known before the video is open.
        if (!isRepeat && _blocked == null && _opened) {
          unawaited(showBookmarkEditor(context, _bookmarks, _controller));
        }
      default:
        if (_blocked != null || _controller.switching && action is! SeekBy && action is! TogglePlay) break;
        unawaited(_controller.perform(action, isRepeat: isRepeat).then(_flashOsd));
    }
    return KeyEventResult.handled;
  }

  void _toggleFullscreen() =>
      unawaited(_setWindowMode(_windowMode == WindowMode.fullscreen ? WindowMode.normal : WindowMode.fullscreen));

  Future<void> _setWindowMode(WindowMode mode) async {
    if (!AppWindow.supported) return;
    final change = ++_windowChanges;
    _windowMode = mode;
    var result = mode;
    var failed = false;
    try {
      await AppWindow.setMode(mode, opacity: widget.settings.pipOpacity);
    } catch (error) {
      debugPrint('Could not change the window: $error');
      failed = true;
      result = AppWindow.modeAfter(error);
    }
    // A newer change decides.
    if (!mounted || change != _windowChanges) return;
    _showWindowMode(result);
    if (failed) _showError('The window could not be changed.');
  }

  void _showWindowMode(WindowMode mode) => setState(() {
    _windowMode = mode;
    _fullscreen = mode == WindowMode.fullscreen;
    _inPip = mode == WindowMode.pip;
  });

  void _onPipExited(({bool left, String? error}) exit) {
    // Already asked for something else, whose answer is still to come.
    if (_windowMode != WindowMode.pip) return;
    if (exit.left) {
      _windowChanges++;
      _showWindowMode(WindowMode.normal);
    }
    if (exit.error == null) return;
    debugPrint('Picture-in-picture: ${exit.error}');
    _showError(exit.left ? 'Picture-in-picture had to be closed.' : 'The window could not be restored. Try again.');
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
    final owner = _itemId;
    final fileId = _file.fileId;
    final target = _continueAt;
    final offer = target == null || _inPip
        ? null
        : ContinueOffer(
            target: target,
            onContinue: () {
              if (_continueAt == target) _controller.touchSeek(target, mode: SeekMode.exact);
            },
            onDismiss: _dismissContinue,
          );
    return Scaffold(
      backgroundColor: Colors.black,
      body: Focus(
        autofocus: true,
        onKeyEvent: _onKey,
        child: Stack(
          fit: StackFit.expand,
          children: [
            ChatLayout(
              api: widget.api,
              fileId: _file.fileId,
              controller: _controller,
              settings: widget.settings,
              enabled: _place?.kind == 'stream' && _opened && !_offline && _blocked == null && _gate.mayLoadExtras,
              pip: _inPip,
              desktop: !PlayerHost.supported,
              overlay: offer,
              onSpikes: (spikes) {
                if (_controller.switching || fileId != _file.fileId) return;
                _chatSpikes = spikes;
                _updateSpeedSignals();
              },
              video: (button, heatmap) => TouchPlayer(
                chatButton: button,
                heatmap: heatmap,
                controller: _controller,
                settings: widget.settings,
                title: _file.name,
                inPictureInPicture: _inPip,
                onPictureInPicture: AppWindow.supported
                    ? () => unawaited(_setWindowMode(WindowMode.pip))
                    : _pipAvailable
                    ? _enterPip
                    : null,
                onRotate: switch (_host) {
                  final host? => (rotation) => unawaited(host.rotate(rotation)),
                  null => null,
                },
                onFullscreen: PlayerHost.supported ? null : _toggleFullscreen,
                fullscreen: _fullscreen,
                bookmarks: _bookmarks,
                onBookmarks: _opened ? _showBookmarks : null,
                watched: _recorder.ranges,
                previews: _previews,
                // On a computer nothing else would tell that there are controls.
                showControls: !widget.play || !PlayerHost.supported,
                offer: switch (widget.downloads) {
                  final downloads? when !_controller.switching => ScopeOffer(
                    key: ValueKey(owner),
                    feedback: _scopeFeedback,
                    api: widget.api,
                    downloads: downloads,
                    itemId: owner,
                    controller: _controller,
                    listing: widget.listing,
                    eligible: () => owner == _itemId && _mayOffer(),
                    onDownloads: switch (widget.onDownloads) {
                      final show? => () => _openDownloads(show),
                      null => null,
                    },
                  ),
                  _ => null,
                },
              ),
            ),
            if (_osd != null)
              Positioned(
                left: 16,
                top: 56, // Below the title.
                child: _Osd(controller: _controller, message: _osd!),
              ),
            if (_blocked != null && !_gate.allowed)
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
              )
            else if (_blocked == _Hold.failed)
              CannotPlayPanel(small: _inPip, onRetry: _unblock)
            else if (_blocked != null)
              ConnectionLostPanel(
                small: _inPip,
                opened: _opened,
                offline: _offline,
                onRetry: _unblock,
                onDownloads: switch (widget.onDownloads) {
                  final show? when !_opened => () {
                    Navigator.of(context).pop();
                    show();
                  },
                  _ => null,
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
  Widget build(BuildContext context) => _Panel(
    small: small ? 'Paused: no Wi-Fi' : null,
    title: 'Stream on mobile data?',
    text: 'This video is not saved on the phone, and the network is metered.',
    buttons: [
      FilledButton(onPressed: onAllowOnce, child: const Text('Stream this time')),
      TextButton(onPressed: onAlwaysAllow, child: const Text('Always allow')),
    ],
  );
}

/// Covers the player while a stream has no connection.
class ConnectionLostPanel extends StatelessWidget {
  const ConnectionLostPanel({
    super.key,
    required this.small,
    required this.opened,
    required this.offline,
    required this.onRetry,
    this.onDownloads,
  });

  final bool small;

  /// Whether the video was open before.
  final bool opened;

  /// Whether the phone has no network at all.
  final bool offline;
  final VoidCallback onRetry;
  final VoidCallback? onDownloads;

  @override
  Widget build(BuildContext context) {
    final (title, text) = opened
        ? ('No connection', 'Your place is saved. The video goes on when the connection is back.')
        : offline
        ? ("This video isn't downloaded", 'Connect to the internet to watch it.')
        : ('No connection to the server', "This video isn't downloaded, and the server does not answer.");
    return _Panel(
      small: small ? 'No connection' : null,
      title: title,
      text: text,
      buttons: [
        FilledButton(onPressed: onRetry, child: const Text('Try again')),
        if (onDownloads != null) TextButton(onPressed: onDownloads, child: const Text('Downloads')),
      ],
    );
  }
}

/// Covers the player when the engine cannot play the file.
class CannotPlayPanel extends StatelessWidget {
  const CannotPlayPanel({super.key, required this.small, required this.onRetry});

  final bool small;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) => _Panel(
    small: small ? "Can't be played" : null,
    title: "This video can't be played",
    text: "The file is damaged, no longer there, or in a format that this device can't play.",
    buttons: [FilledButton(onPressed: onRetry, child: const Text('Try again'))],
  );
}

/// [small] is the text for the picture-in-picture window.
class _Panel extends StatelessWidget {
  const _Panel({required this.small, required this.title, required this.text, required this.buttons});

  final String? small;
  final String title;
  final String text;
  final List<Widget> buttons;

  @override
  Widget build(BuildContext context) => Material(
    color: Colors.black87,
    child: Center(
      child: switch (small) {
        final text? => Text(text),
        null => SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(title, style: Theme.of(context).textTheme.titleLarge, textAlign: TextAlign.center),
              const SizedBox(height: 8),
              Text(text, textAlign: TextAlign.center),
              const SizedBox(height: 16),
              ...buttons,
              TextButton(onPressed: () => Navigator.of(context).maybePop(), child: const Text('Back')),
            ],
          ),
        ),
      },
    ),
  );
}

class _Osd extends StatelessWidget {
  const _Osd({required this.controller, required this.message});

  final PlayerController controller;
  final String message;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(color: Colors.black54, borderRadius: BorderRadius.circular(4)),
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      child: StreamBuilder<Duration>(
        stream: controller.engine.positionStream,
        builder: (context, _) => Text(
          [
            if (message.isNotEmpty) message,
            '${formatDuration(controller.position)} / ${formatDuration(controller.duration)}',
          ].join('   '),
          style: const TextStyle(color: Colors.white, fontFeatures: [FontFeature.tabularFigures()]),
        ),
      ),
    ),
  );
}

class ContinueOffer extends StatelessWidget {
  const ContinueOffer({super.key, required this.target, required this.onContinue, required this.onDismiss});
  final Duration target;
  final VoidCallback onContinue;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) => SafeArea(
    child: Align(
      alignment: const Alignment(0, 0.48),
      child: Material(
        color: Colors.black87,
        borderRadius: BorderRadius.circular(24),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextButton(
              onPressed: onContinue,
              child: Text('Continue at ${formatDuration(target)}', style: const TextStyle(color: Colors.white)),
            ),
            IconButton(
              tooltip: 'Dismiss',
              onPressed: onDismiss,
              icon: const Icon(Icons.close, color: Colors.white),
            ),
          ],
        ),
      ),
    ),
  );
}
