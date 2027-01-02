import 'dart:async';
import 'dart:js_interop';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart' show PlatformViewHitTestBehavior;
import 'package:flutter/widgets.dart';
import 'package:web/web.dart' as web;

import 'browser_engine.dart';
import 'media_details.dart';
import 'player_engine.dart';
import 'remux.dart';
import 'web_subtitles.dart';

/// Browser playback of direct files, remuxed recordings and copies of files that
/// the browser cannot open itself. The server must accept the same-origin session
/// cookie on every range request. No script reads it.
class WebEngine implements BrowserEngine, SubtitlePlayback, TransportPlayback {
  /// What holds the current element on the page.
  ({web.HTMLDivElement element, web.HTMLVideoElement video})? _host;
  final _surface = ValueNotifier<web.HTMLVideoElement?>(null);
  final _events = StreamController<_Snapshot>.broadcast();
  final _errors = StreamController<({int generation, Uri? failed, String message})>.broadcast();
  _Source? _source;
  WebSubtitles? _subtitles;
  final _subtitleState = ValueNotifier(SubtitleState.off);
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
    MediaDetails? details,
    Duration timeout = BrowserEngine.openTimeout,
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

    _dropSubtitles();
    final transport = RegExp(r'\.(ts|m2ts|mts)$', caseSensitive: false).hasMatch(fileName ?? '');
    final route = transport ? const _Transport() : _firstRoute(details);
    return _load(uri, url.href, start, play, route, timeout: timeout);
  }

  Future<void> _load(
    Uri uri,
    String href,
    Duration start,
    bool play,
    _Route route, {
    Remux? previous,
    Duration timeout = BrowserEngine.openTimeout,
  }) async {
    _generation++;
    _failure = null;
    _close();
    final opening = _Opening(play);
    opening.timeout = Timer(timeout, () {
      final source = _source;
      if (source?.opening != opening) return;
      _fail(
        source!,
        PlaybackFailure.timeout,
        'Video did not load. Check the connection and session, or try the native app.',
      );
    });
    _attach(opening, uri, href, start, route, previous: previous);
    await opening.done.future;
    // Only a file that went straight to the browser is already playing. A `.ts`
    // name can turn out to be something else later.
    final source = _source;
    if (opening.play && source?.opening == opening && source!.route is! _Direct) unawaited(this.play());
  }

  /// Makes a new element the current one. [opening] can need two, when the
  /// first one cannot play the file.
  void _attach(_Opening opening, Uri uri, String href, Duration start, _Route route, {Remux? previous}) {
    _source?.close();
    final conversion = route.details?.conversion;
    if (conversion != null && start < conversion.firstPicture) start = conversion.firstPicture;
    final source = _source = _Source(opening, uri, href, start, route);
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
    if (route is _Direct) {
      video.src = href;
    } else {
      final remux = source.remux = Remux(
        video,
        uri,
        start,
        conversion?.revision ?? previous?.revision,
        convert: route is _Copy ? route.convert : null,
      );
      if (previous != null) {
        remux.duration = previous.duration;
        remux.gaps.addAll(previous.gaps);
      }
      unawaited(_stream(source, remux, href));
    }
    _emit();
    // Start inside the initiating gesture. Waiting for metadata first can
    // lose permission to play audio. A blocked play leaves the file paused.
    if (opening.play && route is _Direct) unawaited(play());
  }

  /// Codecs that browsers play from a file. Without sound they give no error,
  /// so any other track must never be left to them.
  static bool _playsDirectly(MediaDetails details, MediaTrack track) =>
      switch (details.conversion!.audio[track.id]?.codec ?? track.codec) {
        // Firefox 152 plays these from MP4, but from MKV without sound.
        'flac' || 'mp3' when isFirefox && details.matroska => false,
        final codec? when const {'mp4a.40.2', 'opus', 'flac'}.contains(codec) => supportsMedia(
          'audio/mp4; codecs="$codec"',
        ),
        final codec? when const {'mp3', 'vorbis'}.contains(codec) =>
          web.HTMLAudioElement().canPlayType(codec == 'mp3' ? 'audio/mpeg' : 'audio/webm; codecs="vorbis"') != '',
        _ => false,
      };

  static _Route _firstRoute(MediaDetails? details) {
    final conversion = details?.conversion;
    final audio = details?.audio;
    // Copying HEVC is only proven in Firefox. No Chrome that decodes it has run
    // the gate (README.md).
    if (conversion == null ||
        audio == null ||
        !isFirefox && conversion.videoCodec.startsWith('hvc1') ||
        !supportsMedia('video/mp4; codecs="${conversion.videoCodec}"')) {
      return _Direct(details);
    }
    final tracks = [
      for (final t in details!.tracks)
        if (t.kind == TrackKind.audio) t,
    ];
    final (:codec, :copy) = conversion.audio[audio]!;
    final accepted = copy && supportsMedia('video/mp4; codecs="${conversion.videoCodec}, $codec"');
    final route = _Copy(details, convertAudio: !accepted);
    if (!tracks.every((t) => _playsDirectly(details, t))) return route;
    // With several tracks the browser would choose itself. Firefox 152 can keep
    // an old picture after a seek in an HEVC file that it opened itself.
    if (tracks.length > 1 || conversion.videoCodec.startsWith('hvc1')) return route.or(_Direct(details));
    return _Direct(details, otherwise: route);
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
    } on CopyException catch (error) {
      switch (error.failure) {
        case CopyFailure.audioGap:
          await _fillAudio(source);
        case CopyFailure.tooLarge:
          _fail(source, PlaybackFailure.tooLarge, 'This video is too large for this browser. Try the native app.');
        case CopyFailure.codec || CopyFailure.decode || CopyFailure.unsafeStart:
          _fail(source, PlaybackFailure.format, 'This browser could not play the video. Try the native app.');
      }
    } catch (_) {
      // A picture that cannot be decoded also ends the transfer.
      if (source == _source && source.route is _Copy && source.video.error != null) return _onEvent(source, 'error');
      _fail(source, PlaybackFailure.transfer, 'Recording interrupted or changed. Retry to reload.');
    }
  }

  /// Goes on at the same place with the audio converted, which fills its holes
  /// with silence. Stays that way until another file is opened.
  Future<void> _fillAudio(_Source source) async {
    if (source != _source) return;
    final route = (source.route as _Copy).filled;
    final opening = source.opening;
    if (!opening.done.isCompleted) {
      return _attach(opening, source.uri, source.href, source.start, route, previous: source.remux);
    }
    return _reopen(source, route);
  }

  /// Replaces a copy after its first picture, at the same place.
  Future<void> _reopen(_Source source, _Route route) async {
    // Reports the target of a seek that has not landed yet.
    final target = position;
    final seek = source.seek;
    source.seek = null;
    await _load(source.uri, source.href, target, playing, route.only, previous: source.remux);
    seek?.complete(settled);
  }

  @override
  bool get remuxing => _source?.remux != null;
  @override
  bool get settled => _source?.opening.done.isCompleted == true && _source?.seek == null && !_source!.video.seeking;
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
      } else if (source.start > Duration.zero || source.zero != 0) {
        video.currentTime = source.zero + _seconds(source.start);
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
      source.opening.finish();
      if (source.seeked) source.finishSeek(true);
    }
    if (source.opening.done.isCompleted) remux?.playbackChanged(video.paused);
    _emit();
  }

  void _fail(_Source source, PlaybackFailure failure, String message) {
    if (source != _source) return;
    final opened = source.opening.done.isCompleted;
    final otherwise = source.route.otherwise;
    if (!opened && otherwise != null && (failure == PlaybackFailure.format || failure == PlaybackFailure.tooLarge)) {
      return _attach(source.opening, source.uri, source.href, source.start, otherwise);
    }
    _dropSubtitles();
    _failure = failure;
    final failed = opened ? null : source.uri;
    _generation++;
    _close();
    _surface.value = null;
    _errors.add((generation: _generation, failed: failed, message: message));
    _emit();
  }

  void _close() {
    final source = _source;
    _source = null;
    source?.close();
    source?.opening.finish();
  }

  @override
  Future<void> play() async {
    final source = _source;
    if (source == null) return;
    final remux = source.remux;
    if (remux != null && source.video.ended) {
      // The attached stream may start at a later seek or have evicted its
      // beginning. Reopen from zero with the same revision and known gaps.
      return _load(source.uri, source.href, Duration.zero, true, source.route.only, previous: remux);
    }
    final request = ++source.playRequest;
    if (!source.opening.done.isCompleted) {
      source.opening.play = true;
      // [_load] plays it once there is a picture.
      if (remux != null) return source.opening.done.future;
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
    source.opening.play = false;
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
    var source = _source;
    if (source == null) return false;
    final opening = source.opening;
    await source.opening.done.future;
    // Opening can have needed another element.
    source = _source;
    if (source == null || source.opening != opening || expired?.call() == true) return false;
    final video = source.video;
    var seconds = _seconds(target);
    final remux = source.remux;
    if (remux != null) {
      if (remux.recovering || !remux.contains(seconds)) {
        final ms = (seconds * 1000).round().clamp(0, remux.duration.inMilliseconds - 1);
        final generation = _generation + 1;
        await _load(source.uri, source.href, Duration(milliseconds: ms), playing, source.route.only, previous: remux);
        return generation == _generation && settled;
      }
      seconds = remux.origin + remux.landing(seconds);
    } else {
      seconds += source.zero;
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
  ValueListenable<SubtitleState> get subtitleState => _subtitleState;

  @override
  void offerSubtitles(SubtitleSource source) {
    _dropSubtitles();
    if (_source == null) return;
    final subtitles = _subtitles = WebSubtitles(source, state: _subtitleState, offset: _fileTimeOffset);
    if (_host case (:final element, :final video) when video == _source?.video) subtitles.surface(element, video);
    _emit();
  }

  void _dropSubtitles() {
    _subtitles?.close();
    _subtitles = null;
  }

  /// Completes before the subtitles are there, see [subtitleState].
  @override
  Future<void> selectTrack(TrackKind kind, String? id) async {
    final subtitles = _subtitles;
    if (kind != TrackKind.subtitle || id != null && !(subtitles?.source.tracks.any((t) => t.id == id) ?? false)) {
      throw UnsupportedError('The browser chooses the audio track and cannot show every subtitle track.');
    }
    if (subtitles == null) return;
    unawaited(subtitles.select(id));
    _emit();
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
    if (remux == null) return _time(math.max(0, source.video.currentTime - source.zero));
    if (!source.opening.done.isCompleted) return source.start;
    return _time(remux.confirmed(remux.landing(source.video.currentTime - remux.origin)));
  }

  @override
  Duration get duration {
    final source = _source;
    // The browser may count from the file's own zero.
    final details = source?.route.details;
    if (details?.conversion != null) return details!.duration!;
    return source?.remux?.duration ?? _time(source?.video.duration);
  }

  @override
  Duration? get fileTimeOffset {
    final start = _source?.route.details?.conversion?.containerStart;
    return start == null ? null : _fileTimeOffset(start);
  }

  Duration? _fileTimeOffset(Duration containerStart) => switch (_source?.route) {
    _Copy(:final details?) => -details.conversion!.mediaOffset,
    // Proven for these browsers only. A small start is less than a picture.
    _Direct() when _knownClock => containerStart - _time(_directZero(containerStart)),
    _Direct() when containerStart.abs() <= const Duration(milliseconds: 40) => Duration.zero,
    _ => null,
  };

  static final _knownClock = isFirefox || web.window.navigator.userAgent.contains('Chrome/');

  @override
  bool get playing {
    final source = _source;
    final video = source?.video;
    // So that a second press takes the first one back.
    if (source != null && source.route is! _Direct && !source.opening.done.isCompleted) return source.opening.play;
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
  List<MediaTrack> get tracks {
    final audio = _source?.tracks ?? const <MediaTrack>[];
    final subtitles = _subtitles;
    if (subtitles == null) return audio;
    final shown = _subtitleState.value == SubtitleState.shown ? subtitles.selected : null;
    return [...audio, for (final t in subtitles.source.tracks) t.selected(t.id == shown)];
  }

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
          host.style
            ..pointerEvents = 'none'
            ..position = 'relative';
          host.appendChild(video);
          _host = (element: host, video: video);
          _subtitles?.surface(host, video);
        },
      );
    },
  );

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _generation++;
    _dropSubtitles();
    _close();
    _surface.dispose();
    _subtitleState.dispose();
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

/// The start of a file on the clock of an element that opened it itself, in
/// seconds. Chrome keeps the file's timestamps. Firefox counts from the first
/// picture or sound, but not if that is below zero.
double _directZero(Duration containerStart) =>
    !isFirefox || containerStart.isNegative ? containerStart.inMicroseconds / 1e6 : 0;

/// Where the element gets the file from.
sealed class _Route {
  const _Route(this.details, this.otherwise);
  final MediaDetails? details;

  /// What to try when the browser cannot show the first picture this way.
  final _Route? otherwise;

  /// Once there was a picture, a file stays on its route.
  _Route get only => this;
}

/// The file as it is.
class _Direct extends _Route {
  const _Direct(MediaDetails? details, {_Route? otherwise}) : super(details, otherwise);
}

/// A recording in an MPEG transport stream.
class _Transport extends _Route {
  const _Transport() : super(null, null);
}

/// The server's copy of an MKV or MP4 file, with one audio track.
class _Copy extends _Route {
  const _Copy(MediaDetails details, {required this.convertAudio, _Route? otherwise}) : super(details, otherwise);
  final bool convertAudio;

  String get convert => 'copy.${details!.audio}.${convertAudio ? 'aac' : 'copy'}';
  _Copy get filled => _Copy(details!, convertAudio: true, otherwise: otherwise);
  @override
  _Copy get only => _Copy(details!, convertAudio: convertAudio);
  _Copy or(_Route otherwise) => _Copy(details!, convertAudio: convertAudio, otherwise: otherwise);
}

/// One call of open or one unbuffered seek, until the first picture.
class _Opening {
  _Opening(this.play);
  final done = Completer<void>();
  Timer? timeout;

  /// Whether to play once there is a picture.
  bool play;

  void finish() {
    timeout?.cancel();
    if (!done.isCompleted) done.complete();
  }
}

/// A fresh element gives even late DOM events an unambiguous owner.
class _Source {
  _Source(this.opening, this.uri, this.href, this.start, this.route);

  final _Opening opening;
  final Uri uri;
  final String href;
  final Duration start;
  final _Route route;

  /// Every audio track in the file. The playing one is selected if that is
  /// certain. Empty without details.
  late final List<MediaTrack> tracks = switch (route) {
    _Transport() || _Route(details: null) => const [],
    _Copy(:final details?) => details.audioTracks(playing: details.audio),
    _Route(:final details?) => details.audioTracks(
      playing: details.audioTracks(playing: null).length == 1 ? details.audio : null,
    ),
  };

  /// Where position 0 is on the clock of an element that opened the file
  /// itself, in seconds.
  late final double zero = switch (route.details?.conversion) {
    final conversion? => _directZero(conversion.containerStart),
    _ => 0,
  };

  final video = web.HTMLVideoElement();
  Remux? remux;
  bool metadataLoaded = false;
  bool seeked = false;
  Completer<bool>? seek;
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
    for (final event in _events) {
      video.removeEventListener(event, _listener);
    }
    video.pause();
    video.removeAttribute('src');
    video.load();
    finishSeek(false);
  }
}
