import 'dart:async';
import 'dart:js_interop';

import 'package:flutter/rendering.dart' show PlatformViewHitTestBehavior;
import 'package:flutter/widgets.dart';
import 'package:web/web.dart' as web;

import 'browser_engine.dart';
import 'player_engine.dart';
import 'remux.dart';

/// Browser playback of direct files and remuxed recordings. The server must accept the
/// same-origin session cookie on every range request. No script reads it.
class WebEngine implements BrowserEngine, TransportPlayback {
  final _surface = ValueNotifier<web.HTMLVideoElement?>(null);
  final _events = StreamController<_Snapshot>.broadcast();
  final _errors = StreamController<({int generation, Uri? failed, String message})>.broadcast();
  _Source? _source;
  int _generation = 0;
  bool _disposed = false;
  double _speed = 1;
  bool _muted = false;

  @override
  PlaybackFailure? get failure => _failure;
  PlaybackFailure? _failure;

  @override
  Future<void> open(
    Uri uri, {
    Map<String, String> httpHeaders = const {},
    String? fileName,
    bool play = true,
    Duration start = Duration.zero,
  }) async {
    if (_disposed) throw StateError('The player is closed.');
    if (httpHeaders.isNotEmpty || uri.userInfo.isNotEmpty || uri.hasQuery || uri.hasFragment) {
      throw ArgumentError('Use a same-origin media path without credentials, query, fragment or headers.');
    }
    // Use the browser's parser for the exact URL assigned to the element.
    final url = web.URL(uri.toString(), web.window.location.href);
    if ((url.protocol != 'https:' && url.protocol != 'http:') ||
        url.origin != web.window.location.origin ||
        url.username.isNotEmpty ||
        url.password.isNotEmpty) {
      throw ArgumentError('The media must be on the same origin as the player.');
    }

    final transport = RegExp(r'\.(ts|m2ts|mts)$', caseSensitive: false).hasMatch(fileName ?? '');
    return _load(uri, url.href, start, play, transport: transport);
  }

  Future<void> _load(
    Uri uri,
    String href,
    Duration start,
    bool play, {
    required bool transport,
    Remux? previous,
  }) async {
    _generation++;
    _failure = null;
    _source?.close();
    final source = _source = _Source(uri, start);
    final video = source.video
      ..playsInline = true
      ..preload = 'auto'
      ..crossOrigin = 'anonymous'
      ..muted = _muted
      ..defaultPlaybackRate = _speed
      ..playbackRate = _speed;
    video.style.cssText = 'width:100%;height:100%;pointer-events:none';
    source.listen((event) => _onEvent(source, event.type));
    _surface.value = video;
    source.timeout = Timer(const Duration(seconds: 30), () {
      _fail(
        source,
        PlaybackFailure.timeout,
        'Video did not load. Check the connection and session, or try the native app.',
      );
    });
    if (transport) {
      final remux = source.remux = Remux(video, uri, start, previous?.revision);
      if (previous != null) {
        remux.duration = previous.duration;
        remux.gaps.addAll(previous.gaps);
      }
      unawaited(_stream(source, remux, href));
    } else {
      video.src = href;
    }
    _emit();
    // Start inside the initiating gesture. Waiting for metadata first can
    // lose permission to play audio. A blocked play leaves the file paused.
    if (play && !transport) unawaited(this.play());
    await source.opened.future;
    if (play && transport && source == _source && source.playRequest == 0) unawaited(this.play());
  }

  Future<void> _stream(_Source source, Remux remux, String href) async {
    try {
      final transport = await remux.needsRemux();
      if (source != _source) return;
      if (!transport) {
        source.remux = null;
        remux.close();
        source.video.src = href;
        return;
      }
      await remux.run();
    } on UnsupportedError {
      _fail(source, PlaybackFailure.format, 'Unsupported recording. Try the native app.');
    } catch (_) {
      _fail(source, PlaybackFailure.transfer, 'Recording interrupted or changed. Retry to reload.');
    }
  }

  @override
  bool get remuxing => _source?.remux != null;
  @override
  bool get settled => _source?.opened.isCompleted == true && _source?.seek == null && !_source!.video.seeking;
  @override
  List<({int startMs, int endMs})> get gaps => _source?.remux?.gaps ?? const [];

  void _onEvent(_Source source, String event) {
    if (source != _source) return;
    final video = source.video;
    if (event == 'error') {
      final (failure, message) = switch (video.error?.code) {
        3 => (PlaybackFailure.format, 'This browser could not decode the video. Try the native app.'),
        // Browsers also use this when the first request fails. The player asks
        // the server for the file before it blames the format.
        4 => (
          PlaybackFailure.format,
          'Video unavailable or unsupported in this browser. Check your session or try the native app.',
        ),
        _ => (PlaybackFailure.transfer, 'Video transfer failed. Check the connection and sign in again if necessary.'),
      };
      _fail(source, failure, message);
      return;
    }
    final remux = source.remux;
    if (event == 'loadedmetadata') {
      source.metadataLoaded = true;
      if (remux != null) {
        video.currentTime = remux.origin + remux.landing(_seconds(source.start));
      } else if (source.start > Duration.zero) {
        video.currentTime = _seconds(source.start);
      }
    }
    if (remux != null && source.metadataLoaded) {
      final now = video.currentTime - remux.origin;
      final next = remux.landing(now);
      if (next > now + 0.000001) {
        if (settled && playing) {
          for (final gap in gaps) {
            if (gap.startMs <= now * 1000 && gap.endMs > now * 1000) {
              _emit(boundary: Duration(milliseconds: gap.startMs));
              break;
            }
          }
        }
        video.currentTime = remux.origin + next;
      }
    }
    // The browser may already be buffering again when it delivers seeked.
    // Remember that event until data is available, even if it arrives later.
    if (event == 'seeked' && !video.seeking) source.seeked = true;
    if (source.metadataLoaded && !video.seeking && video.readyState >= web.HTMLMediaElement.HAVE_CURRENT_DATA) {
      if (video.videoWidth == 0 || video.videoHeight == 0) {
        _fail(source, PlaybackFailure.format, 'No playable video track in this browser. Try the native app.');
        return;
      }
      if (!source.opened.isCompleted) {
        source.timeout?.cancel();
        source.opened.complete();
      }
      if (source.seeked) source.finishSeek(true);
    }
    if (source.opened.isCompleted) remux?.playbackChanged(video.paused);
    _emit();
  }

  void _fail(_Source source, PlaybackFailure failure, String message) {
    if (source != _source) return;
    _failure = failure;
    final failed = source.opened.isCompleted ? null : source.uri;
    _generation++;
    _source = null;
    source.close();
    _surface.value = null;
    _errors.add((generation: _generation, failed: failed, message: message));
    _emit();
  }

  @override
  Future<void> play() async {
    final source = _source;
    if (source == null) return;
    final remux = source.remux;
    if (remux != null && source.video.ended) {
      // The attached stream may start at a later seek or have evicted its
      // beginning. Reopen from zero with the same revision and known gaps.
      return _load(source.uri, '', Duration.zero, true, transport: true, previous: remux);
    }
    final request = ++source.playRequest;
    if (source.remux != null && !source.opened.isCompleted) {
      await source.opened.future;
      if (source != _source || request != source.playRequest) return;
    }
    try {
      await source.video.play().toDart;
    } catch (_) {
      if (source != _source || request != source.playRequest) return;
      if (source.video.error != null) {
        _onEvent(source, 'error');
        return;
      }
      _errors.add((generation: _generation, failed: null, message: 'Playback blocked. Press Play to try again.'));
      _emit();
    }
  }

  @override
  Future<void> pause() async {
    final source = _source;
    if (source == null) return;
    source.playRequest++;
    source.video.pause();
    _emit();
  }

  @override
  Future<void> playOrPause() => playing ? pause() : play();

  double _seconds(Duration target) {
    final end = duration;
    if (end > Duration.zero && target > end) target = end;
    return target.isNegative ? 0 : target.inMicroseconds / 1e6;
  }

  Future<bool> _seek(Duration target, {bool Function()? expired}) async {
    final source = _source;
    if (source == null) return false;
    await source.opened.future;
    if (source != _source || expired?.call() == true) return false;
    final video = source.video;
    var seconds = _seconds(target);
    final remux = source.remux;
    if (remux != null) {
      if (remux.recovering || !remux.contains(seconds)) {
        final ms = (seconds * 1000).round().clamp(0, remux.duration.inMilliseconds - 1);
        final generation = _generation + 1;
        await _load(source.uri, '', Duration(milliseconds: ms), playing, transport: true, previous: remux);
        return generation == _generation && settled;
      }
      seconds = remux.origin + remux.landing(seconds);
    }
    source.finishSeek(false);
    if (!video.seeking && video.currentTime == seconds) return false;
    final done = source.seek = Completer<bool>();
    video.currentTime = seconds;
    _emit();
    return done.future;
  }

  @override
  Future<void> seekAndSettle(Duration position, {SeekMode mode = SeekMode.responsive}) async {
    await _seek(position);
  }

  @override
  Future<bool> seekAndWait(Duration time, {required bool relative, SeekMode mode = SeekMode.exact}) {
    // Future.timeout leaves the original operation alive. Invalidate only
    // this request, before it can cancel a newer seek or move the video.
    var expired = false;
    final seek = _seek(relative ? position + time : time, expired: () => expired);
    return seek.timeout(
      const Duration(seconds: 5),
      onTimeout: () {
        expired = true;
        return false;
      },
    );
  }

  // HTML media exposes time, not frame indices or the nominal frame rate.
  Future<bool> _step(int direction) async {
    final source = _source;
    await pause();
    if (source != _source) return false;
    return seekAndWait(Duration(microseconds: (direction * 1e6 / 30).round()), relative: true);
  }

  @override
  Future<bool> stepForward() => _step(1);
  @override
  Future<bool> stepBackward() => _step(-1);

  @override
  Future<void> setSpeed(double speed) async {
    if (!speed.isFinite || speed < 0.25 || speed > 4) throw RangeError.value(speed, 'speed');
    _source?.video.playbackRate = speed;
    _speed = speed;
    _emit();
  }

  @override
  Future<void> setMuted(bool muted) async {
    _source?.video.muted = muted;
    _muted = muted;
    _emit();
  }

  @override
  Future<void> setLoudness({required double gain, required bool night}) async {
    if (gain != 0 || night) throw UnsupportedError('Browser playback has no loudness filters.');
  }

  @override
  Future<void> selectTrack(TrackKind kind, String? id) async {
    if (kind == TrackKind.subtitle && id == null) return;
    throw UnsupportedError('The browser chooses the media tracks.');
  }

  @override
  Future<void> overrideDemuxerSeekOffset(Duration? offset) async {
    throw UnsupportedError('Browser playback has no demuxer offset control.');
  }

  @override
  Future<EngineDiagnostics> diagnostics() async =>
      EngineDiagnostics(engine: 'HTMLVideoElement', width: videoSize?.width.toInt(), height: videoSize?.height.toInt());

  static Duration _time(double? seconds) =>
      seconds == null || !seconds.isFinite ? Duration.zero : Duration(microseconds: (seconds * 1e6).round());

  @override
  Future<Duration> currentPosition() async => position;
  @override
  Duration get position {
    final source = _source;
    if (source == null) return Duration.zero;
    final remux = source.remux;
    if (remux == null) return _time(source.video.currentTime);
    if (!source.opened.isCompleted) return source.start;
    return _time(remux.confirmed(remux.landing(source.video.currentTime - remux.origin)));
  }

  @override
  Duration get duration => _source?.remux?.duration ?? _time(_source?.video.duration);
  @override
  bool get playing {
    final video = _source?.video;
    return video != null && !video.paused && !video.ended;
  }

  @override
  EngineState get state {
    final video = _source?.video;
    if (video == null) return EngineState.idle;
    if (video.ended) return EngineState.ended;
    if (video.seeking || video.readyState < web.HTMLMediaElement.HAVE_CURRENT_DATA) return EngineState.buffering;
    if (video.paused) return EngineState.paused;
    return video.readyState < web.HTMLMediaElement.HAVE_FUTURE_DATA ? EngineState.buffering : EngineState.playing;
  }

  @override
  double get speed => _speed;
  @override
  bool get muted => _muted;
  @override
  List<MediaTrack> get tracks => const [];
  @override
  List<Chapter> get chapters => const [];
  @override
  Size? get videoSize {
    final video = _source?.video;
    if (video == null || video.videoWidth == 0 || video.videoHeight == 0) return null;
    return Size(video.videoWidth.toDouble(), video.videoHeight.toDouble());
  }

  void _emit({Duration? boundary}) {
    if (_disposed) return;
    _events.add((
      generation: _generation,
      position: boundary ?? position,
      duration: duration,
      state: state,
      playing: playing,
      seeking: remuxing ? !settled : _source?.video.seeking ?? false,
      speed: speed,
      muted: muted,
      size: videoSize,
    ));
  }

  // Filter at delivery too. A queued event can outlive its element.
  Stream<_Snapshot> get _current => _events.stream.where((event) => event.generation == _generation);

  @override
  Stream<Duration> get positionStream =>
      _current.where((s) => !remuxing || !s.seeking).map((s) => s.position).distinct();
  @override
  Stream<Duration> get durationStream => _current.map((s) => s.duration).distinct();
  @override
  Stream<EngineState> get stateStream => _current.map((s) => s.state).distinct();
  @override
  Stream<bool> get playingStream => _current.map((s) => s.playing).distinct();
  @override
  Stream<bool> get seekingStream => _current.map((s) => s.seeking).distinct();
  @override
  Stream<double> get speedStream => _current.map((s) => s.speed).distinct();
  @override
  Stream<bool> get mutedStream => _current.map((s) => s.muted).distinct();
  @override
  Stream<List<MediaTrack>> get tracksStream => _current.map((s) => tracks).distinct();
  @override
  Stream<List<Chapter>> get chaptersStream => _current.map((s) => chapters).distinct();
  @override
  Stream<Size?> get videoSizeStream => _current.map((s) => s.size).distinct();
  @override
  Stream<Uri> get failedStream =>
      _errors.stream.where((e) => e.generation == _generation && e.failed != null).map((e) => e.failed!);
  @override
  Stream<String> get errorStream => _errors.stream.where((e) => e.generation == _generation).map((e) => e.message);

  @override
  Widget buildView({BoxFit fit = BoxFit.contain}) => ValueListenableBuilder(
    valueListenable: _surface,
    builder: (context, video, child) {
      if (video == null) return const SizedBox.expand();
      video.style.objectFit = fit == BoxFit.cover ? 'cover' : 'contain';
      return HtmlElementView.fromTagName(
        key: ObjectKey(video),
        tagName: 'div',
        hitTestBehavior: PlatformViewHitTestBehavior.transparent,
        onElementCreated: (element) {
          if (_disposed || video != _surface.value) return;
          final host = element as web.HTMLDivElement;
          host.style.pointerEvents = 'none';
          host.appendChild(video);
        },
      );
    },
  );

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _generation++;
    _source?.close();
    _source = null;
    _surface.dispose();
    await Future.wait([_events.close(), _errors.close()]);
  }
}

typedef _Snapshot = ({
  int generation,
  Duration position,
  Duration duration,
  EngineState state,
  bool playing,
  bool seeking,
  double speed,
  bool muted,
  Size? size,
});

/// A fresh element per open gives even late DOM events an unambiguous owner.
class _Source {
  _Source(this.uri, this.start);

  final Uri uri;
  final Duration start;
  final video = web.HTMLVideoElement();
  final opened = Completer<void>();
  Remux? remux;
  bool metadataLoaded = false;
  bool seeked = false;
  Completer<bool>? seek;
  Timer? timeout;
  int playRequest = 0;
  late final JSFunction _listener;

  static const _events = [
    'loadedmetadata',
    'loadeddata',
    'durationchange',
    'resize',
    'timeupdate',
    'play',
    'playing',
    'pause',
    'waiting',
    'canplay',
    'seeking',
    'seeked',
    'ended',
    'error',
  ];

  void listen(void Function(web.Event) callback) {
    _listener = callback.toJS;
    for (final event in _events) {
      video.addEventListener(event, _listener);
    }
  }

  void finishSeek(bool moved) {
    seeked = false;
    seek?.complete(moved);
    seek = null;
  }

  void close() {
    remux?.close();
    timeout?.cancel();
    for (final event in _events) {
      video.removeEventListener(event, _listener);
    }
    video.pause();
    video.removeAttribute('src');
    video.load();
    if (!opened.isCompleted) opened.complete();
    finishSeek(false);
  }
}
