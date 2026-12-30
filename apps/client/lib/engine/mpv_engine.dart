import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:path_provider/path_provider.dart';

import 'direct_seek.dart';
import 'mpv_client.dart';
import 'player_engine.dart';

/// [PlayerEngine] on libmpv through media_kit. The only code in the app that
/// may touch mpv or media_kit.
class MpvEngine implements DirectSeekEngine {
  MpvEngine() {
    _player = Player(
      configuration: const PlayerConfiguration(
        // media_kit turns libass off by default, which drops ASS styling and
        // embedded fonts. The anime library depends on both.
        libass: true,
      ),
    );
    _video = VideoController(
      _player,
      configuration: VideoControllerConfiguration(hwdec: defaultHwdec(Platform.operatingSystem)),
    );
    _subscriptions.addAll([
      _player.stream.playing.listen((playing) {
        _emitState();
        if (_held == null) _emit(_playingController, playing);
      }),
      _player.stream.buffering.listen((_) => _emitState()),
      _player.stream.completed.listen((_) => _emitState()),
      _player.stream.height.listen((_) => _videoSizeController.add(videoSize)),
      _player.stream.error.listen((message) => _emit(_errorController, message)),
    ]);
    _client = _connect();
  }

  Future<MpvClient> _connect() async {
    await _native.waitForPlayerInitialization;
    await _native.waitForVideoControllerInitializationIfAttached;
    final client = MpvClient(
      _native.mpv,
      _native.ctx,
      onError: (property) => _emit(_errorController, 'The player did not accept a setting ($property).'),
      onSeeking: (seeking) {
        _emit(_rawSeekingController, _seeking = seeking);
        // A seek in steps is one seek for everybody else.
        if (seeking || _held == null) _emit(_seekingController, seeking);
      },
      onFailed: _onFailed,
    );
    // media_kit's own track list lacks the forced mark and is emptied when a
    // file ends, so both lists are read from mpv, which formats them as JSON.
    client
      ..observeEvery('track-list', (value) {
        if (value.isNotEmpty) _emit(_tracksController, _tracks = parseTracks(value));
      })
      ..observeEvery('chapter-list', (value) {
        if (value.isNotEmpty) _emit(_chaptersController, _chapters = parseChapters(value));
      })
      ..observe('mute', (value) {
        if (value != null) _emit(_mutedController, _muted = value == 'yes');
      })
      // Not from media_kit: only on one handle the order with [_seeking] is
      // known, and it tells whether a seek has arrived.
      ..observe('time-pos', (value) {
        if (value != null && _held == null) _emit(_positionController, _position = _duration(value));
      });
    for (final property in _seekFacts.keys) {
      client.observe(property, (value) => _seekFacts[property] = value ?? '');
    }
    return client;
  }

  /// Loads libmpv. Call once before creating an engine.
  static void initialize() => MediaKit.ensureInitialized();

  /// How long a frame step may show no sign of work before it counts as one
  /// that moves nothing (first or last frame). A step still seeking by then
  /// is waited for to the end; see [runUntilFrameShown].
  static const stepTimeout = Duration(seconds: 3);

  /// How long a seek may show no sign before mpv is asked whether it skipped
  /// it, as it does in a stream that cannot seek. mpv holds a seek back for at
  /// most 0.3 s (`execute_queued_seek`).
  static const askAfter = Duration(milliseconds: 500);

  late final Player _player;
  late final VideoController _video;
  NativePlayer get _native => _player.platform as NativePlayer;

  /// For all properties. Never use media_kit's `setProperty`, `getProperty` or
  /// `observeProperty`: they can stop the user interface; see [MpvClient].
  late final Future<MpvClient> _client;

  Future<void> _set(String property, String value) async => (await _client).set(property, value);
  Future<String> _get(String property) async => (await _client).get(property);

  @visibleForTesting
  Future<void> setProperty(String property, String value) => _set(property, value);
  @visibleForTesting
  Future<String> getProperty(String property) => _get(property);

  /// What [_resolve] needs to know of the open file. Kept up to date, so a
  /// seek does not have to ask and wait for a busy mpv.
  final _seekFacts = {'hwdec-current': '', 'video-format': '', 'video-params/w': '', 'video-params/h': ''};

  final _subscriptions = <StreamSubscription<Object?>>[];
  final _stateController = StreamController<EngineState>.broadcast();
  final _mutedController = StreamController<bool>.broadcast();
  final _tracksController = StreamController<List<MediaTrack>>.broadcast();
  final _chaptersController = StreamController<List<Chapter>>.broadcast();
  final _videoSizeController = StreamController<Size?>.broadcast();
  final _seekingController = StreamController<bool>.broadcast();

  /// Every seek of mpv, for [_untilShown].
  final _rawSeekingController = StreamController<bool>.broadcast();
  final _playingController = StreamController<bool>.broadcast();
  final _positionController = StreamController<Duration>.broadcast();
  final _failedController = StreamController<Uri>.broadcast();
  final _errorController = StreamController<String>.broadcast();
  List<MediaTrack> _tracks = const [];
  List<Chapter> _chapters = const [];
  bool _opened = false;
  bool _disposed = false;
  bool _muted = false;
  bool _seeking = false;
  Duration _position = Duration.zero;
  String _demuxerSeekOffset = '0';
  bool _offsetOverridden = false;
  bool _isMpegTs = false;
  EngineState _state = EngineState.idle;

  /// Android's effect on the sound, in SoundEffect.kt; see [_startEffect].
  static const _effects = MethodChannel('app.vokoma/sound');

  /// The audio session with the effect, or null where there is none.
  Future<int?>? _effect;

  /// mpv's sound output, empty while none is open. Observed with [_effect].
  String _audioOutput = '';
  ({double gain, bool night}) _loudness = (gain: 0, night: false);

  /// The last call of [open]. mpv can report the failure of a file when the
  /// next one is being opened already, so each has its number in mpv: [_entry],
  /// null until it is known. Failures that come before are kept.
  int _openings = 0;
  late Uri _uri;
  int? _entry;
  final _failedEntries = <int>{};

  /// Whether far seeks in the open file go through [_seekDirectly].
  bool _direct = false;

  /// Whether to seek directly in a file with this name: only in `.ts` files
  /// from the network, and only on Windows until it was measured on a phone.
  @override
  bool seeksDirectly(String fileName) => (debugDirect ?? Platform.isWindows) && isMpegTs(fileName);

  @visibleForTesting
  static bool? debugDirect;

  /// Set while a seek takes several steps. mpv is paused then, and nobody is
  /// told about the places in between. The value is whether playback goes on
  /// afterwards; [play] and [pause] change only that.
  bool? _held;

  /// Hides the picture of the beginning until the video is at its start place.
  final _covered = ValueNotifier(false);

  /// mpv's own values of [_readAheadOptions], once known.
  Map<String, String>? _readAhead;

  /// Whether mpv may not read ahead now.
  bool _readingHeld = false;

  void _onFailed(int entry) {
    _failedEntries.add(entry);
    if (entry == _entry) _emit(_failedController, _uri);
  }

  @override
  Future<void> open(
    Uri uri, {
    Map<String, String> httpHeaders = const {},
    String? fileName,
    bool play = true,
    Duration start = Duration.zero,
  }) async {
    final opening = ++_openings;
    _uri = uri;
    _entry = null;
    _failedEntries.clear();
    final name = fileName ?? uri.path;
    _isMpegTs = isMpegTs(name);
    _demuxerSeekOffset = hrSeekDemuxerOffsetFor(name);
    _direct = seeksDirectly(name) && uri.scheme == 'http';
    final jump = _direct && start > Duration.zero;
    // Also forgets the steps of a seek in the last file.
    _held = jump ? play : null;
    _covered.value = jump;
    if (Platform.isAndroid) {
      await _useSystemFont();
      await (_effect ??= _startEffect());
    }
    await _set('hr-seek-demuxer-offset', _demuxerSeekOffset);
    if (Platform.isAndroid) {
      // media_kit turns mpv's disk cache on, and that has no size limit: mpv
      // copied a whole test file to the phone as fast as the network allowed,
      // also on mobile data. In memory it reads at most this far ahead, about
      // a minute of a 1080p60 stream.
      await _set('cache-on-disk', 'no');
      await _set('demuxer-max-bytes', '${64 * 1024 * 1024}');
    }
    // Without this mpv would already wait for data after the beginning, and a
    // seek has to wait for that, too. Allowed again in [_seekDirectly].
    if (_disposed || opening != _openings) return;
    jump ? await _holdReading(opening) : await _allowReading();
    // A replacement can finish opening while mpv applies these settings.
    if (_disposed || opening != _openings) return;
    // The lists of the previous file must not pass for those of this one.
    _emit(_tracksController, _tracks = const []);
    _emit(_chaptersController, _chapters = const []);
    _emit(_positionController, _position = Duration.zero);
    // media_kit passes httpHeaders to mpv's `http-header-fields` option.
    await _player.open(
      Media(
        uri.scheme == 'file' ? uri.toFilePath() : uri.toString(),
        httpHeaders: httpHeaders,
        start: start > Duration.zero && !jump ? start : null,
      ),
      play: play && !jump,
    );
    if (_disposed || opening != _openings) return;
    _opened = true;
    _emitState();
    if (jump) _inTurn(() => _openAt(start)).ignore();
    // Another file can have been opened meanwhile, and the entry is then its.
    if (opening != _openings) return;
    final entry = int.tryParse(await _get('playlist/0/id'));
    if (opening != _openings) return;
    _entry = entry;
    if (_failedEntries.contains(entry)) _emit(_failedController, uri);
  }

  /// Android has no font lookup that libass can use, so subtitles without
  /// embedded fonts (all SRT, some ASS) would stay invisible. This gives it
  /// the system's Roboto, in a folder of its own because libass loads every
  /// font in the folder into memory. Roboto has no Japanese characters.
  Future<void> _useSystemFont() async {
    final folder = Directory('${(await getApplicationSupportDirectory()).path}/subtitle-fonts');
    final link = Link('${folder.path}/Roboto-Regular.ttf');
    if (!await link.exists()) await link.create('/system/fonts/Roboto-Regular.ttf', recursive: true);
    await _set('sub-fonts-dir', folder.path);
    await _set('sub-font', 'Roboto');
  }

  /// Leaves the end of the file. Only media_kit's own seek clears its
  /// "completed" flag. While that is set, playing would reload the file, and
  /// a seek of ours would be undone by it.
  Future<void> _seekFromEnd(Duration position) {
    _leavingEnd = true;
    return _player.seek(position < Duration.zero ? Duration.zero : position).whenComplete(() => _leavingEnd = false);
  }

  /// Whether a [_seekFromEnd] is on its way, so that the flag is about to go.
  bool _leavingEnd = false;

  /// Play at the end starts from the beginning, unless a seek is leaving the
  /// end already. It waits only until mpv has the seek, not for its data, or a
  /// stalled one would block it. The seek still takes its turn, so that the
  /// next command does not take its events for its own.
  Future<void> _restartFromEnd() async {
    if (!_player.state.completed || _leavingEnd) return;
    final sent = _seekFromEnd(Duration.zero);
    _inTurn(() => _untilShown(FrameCommand.seek, () => sent.then((_) => true))).ignore();
    await sent;
  }

  /// The end of the newest command in [_inTurn].
  Future<void> _lastTurn = Future.value();

  /// Runs seeks and frame steps one after the other, so that every event of
  /// mpv belongs to the only one that is running. Those that still wait when
  /// another file is opened end with false and are not sent.
  Future<bool> _inTurn(Future<bool> Function() run) {
    final replaced = _replaced();
    final turn = _lastTurn.then<bool>((_) => replaced() ? false : run());
    _lastTurn = turn.then((_) {}, onError: (_) {});
    return turn;
  }

  static const _readAheadOptions = ['cache-secs', 'demuxer-readahead-secs'];

  /// The two options change together, so that a file opened meanwhile never takes
  /// a held value for mpv's own.
  Future<void> _setReading(Map<String, String> values) =>
      Future.wait([for (final MapEntry(:key, :value) in values.entries) _set(key, value)]);

  Future<void> _holdReading(int opening) async {
    final own = _readAhead ??= {
      for (final option in _readAheadOptions)
        if (await _get(option) case final value when value.isNotEmpty) option: value,
    };
    if (opening != _openings) return;
    _readingHeld = true;
    await _setReading({for (final option in own.keys) option: '0'});
  }

  Future<void> _allowReading() async {
    if (!_readingHeld) return;
    _readingHeld = false;
    await _setReading(_readAhead!);
  }

  /// Goes to [start] in the file that was just opened at its beginning.
  Future<bool> _openAt(Duration start) async {
    final replaced = _replaced();
    // It is known once the file is loaded.
    final loaded = Stopwatch();
    while (await _length() == null && loaded.elapsed < const Duration(seconds: 2)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      if (replaced() || _failedEntries.contains(_entry)) return false;
      if (_tracks.isNotEmpty) loaded.start();
    }
    if (replaced()) return false;
    return _inSteps(() => _seekDirectly(start, SeekMode.exact, replaced), replaced);
  }

  Future<Duration?> _length() async {
    final value = double.tryParse(await _get('duration')) ?? 0;
    return value > 0 ? _duration('$value') : null;
  }

  /// Runs a seek of several steps as [_held] says. Only for [_inTurn].
  Future<bool> _inSteps(Future<bool> Function() run, bool Function() replaced) async {
    if (_held == null) {
      _held = _player.state.playing;
      _emitState();
      if (_player.state.playing) await _player.pause();
    }
    try {
      final shown = replaced() ? false : await run();
      final at = replaced() ? null : await currentPosition();
      if (at != null && !replaced()) _position = at;
      return shown;
    } finally {
      // Otherwise [open] has set everything for the new file.
      if (!replaced()) await _allowReading();
      if (!replaced()) {
        _covered.value = false;
        // The user can change it meanwhile. Another file clears or replaces it.
        while (!replaced() && _held != _player.state.playing) {
          await (_held! ? _player.play() : _player.pause());
        }
        if (!replaced()) {
          _held = null;
          _emit(_seekingController, _seeking);
          _emit(_positionController, _position);
          _emitState();
        }
      }
    }
  }

  /// Seeks with few requests: jumps to where the time should be in the file,
  /// corrects that if needed, and for an exact seek goes on inside mpv's cache.
  Future<bool> _seekDirectly(Duration target, SeekMode mode, bool Function() replaced) async {
    Future<bool> seek(List<String> command) => _untilShown(FrameCommand.seek, () async {
      // Before the seek, because only that makes a paused mpv read on. By now it
      // has what it needs for its first picture and has stopped, so it does not
      // begin to read here.
      await _allowReading();
      return !replaced() && await _command(command);
    }, replaced: replaced);
    return runDirectSeek(
      target: target,
      length: await _length(),
      exact: mode == SeekMode.exact,
      // In a file whose time stamps can jump, as in every `.ts`, mpv takes
      // percent as bytes, but only with the keyframe flag.
      jump: (percent) => seek(['seek', percent.toStringAsFixed(9), 'absolute-percent+keyframes']),
      position: currentPosition,
      untilCached: () => _untilCached(target, replaced),
      seekInCache: () => _seekInCache(target, replaced),
      ordinary: () => seek(seekCommand(target, relative: false, mode: mode)),
      replaced: replaced,
    );
  }

  /// mpv's cache has an index, so the offset for `.ts` files is not needed. With
  /// it the seek could leave the cache. False unless it ended at [target], which
  /// is then [_position].
  Future<bool> _seekInCache(Duration target, bool Function() replaced) async {
    await _set('hr-seek-demuxer-offset', '0');
    if (replaced()) return false;
    try {
      final shown = await _untilShown(
        FrameCommand.seek,
        () => _command(seekCommand(target, relative: false, mode: SeekMode.exact)),
        replaced: replaced,
      );
      if (!shown || replaced()) return false;
      final at = await currentPosition();
      if (replaced() || !isExact(at, target, playing: _player.state.playing)) return false;
      _position = at;
      return true;
    } finally {
      // mpv reads the option when it carries out the seek, which is over now.
      if (!replaced()) await _set('hr-seek-demuxer-offset', _demuxerSeekOffset);
    }
  }

  /// False if the data does not come. An ordinary seek then waits for it.
  Future<bool> _untilCached(Duration target, bool Function() replaced) async {
    final clock = Stopwatch()..start();
    while (clock.elapsed < const Duration(seconds: 10)) {
      if (isCached(await _get('demuxer-cache-state'), target)) return !replaced();
      if (replaced()) return false;
      await Future<void>.delayed(const Duration(milliseconds: 30));
    }
    return false;
  }

  /// Tells from now on whether another file was opened or the engine closed.
  bool Function() _replaced() {
    final opening = _openings;
    return () => _disposed || opening != _openings;
  }

  @override
  Future<void> play() async {
    await _restartFromEnd();
    if (!_keepFor(true)) await _player.play();
  }

  @override
  Future<void> pause() async {
    if (!_keepFor(false)) await _player.pause();
  }

  /// While a seek takes several steps, notes what to do after it. False
  /// otherwise.
  bool _keepFor(bool playing) {
    if (_held == null) return false;
    if (_held != playing) {
      _held = playing;
      _emitState();
      _emit(_playingController, playing);
    }
    return true;
  }

  @override
  Future<void> playOrPause() async {
    await _restartFromEnd();
    if (!_keepFor(!playing)) await _player.playOrPause();
  }

  @override
  Future<void> seekAndSettle(Duration position, {SeekMode mode = SeekMode.responsive}) async {
    final replaced = _replaced();
    await _inTurn(() async {
      final how = _resolve(mode);
      // Not after the end: see [_seekFromEnd].
      if (_direct && !_offsetOverridden && !_player.state.completed) {
        final cached = isCached(await _get('demuxer-cache-state'), position);
        if (replaced()) return false;
        if (!cached) return _inSteps(() => _seekDirectly(position, how, replaced), replaced);
        if (how == SeekMode.exact) {
          final done = await _seekInCache(position, replaced);
          if (replaced()) return false;
          if (done) {
            _emit(_positionController, _position);
            return true;
          }
        }
      }
      final shown = await _untilShown(
        FrameCommand.seek,
        () => _player.state.completed
            ? _seekFromEnd(position).then((_) => true)
            : _command(seekCommand(position, relative: false, mode: how)),
      );
      // mpv may have told only the target so far.
      if (shown && !replaced()) {
        final landed = await currentPosition();
        if (!replaced()) _emit(_positionController, _position = landed);
      }
      return shown;
    });
  }

  SeekMode _resolve(SeekMode mode) {
    if (mode != SeekMode.responsive) return mode;
    final hwdec = _seekFacts['hwdec-current']!;
    return responsiveSeekMode(
      mpegTs: _isMpegTs,
      codec: _seekFacts['video-format']!,
      hardware: hwdec.isNotEmpty && hwdec != 'no',
      width: int.tryParse(_seekFacts['video-params/w']!) ?? 0,
      height: int.tryParse(_seekFacts['video-params/h']!) ?? 0,
    );
  }

  @override
  Future<bool> stepForward() => _inTurn(() => _step('frame-step', backward: false));

  /// Seek-based back step: mpv seeks to the previous keyframe and decodes up
  /// to the frame before. Exact in every benchmark run; reverse playback
  /// mode is deliberately not used (docs/ARCHITECTURE.md, section 3).
  @override
  Future<bool> stepBackward() => _inTurn(_stepBackwardAlsoFromEnd);

  Future<bool> _stepBackwardAlsoFromEnd() async {
    final ended = _player.state.completed;
    final shown = await _stepBackward();
    if (ended && shown) {
      // See [_seekFromEnd]. A seek could change the frame that is shown, so
      // the flag is cleared the way media_kit's own seek does it.
      _native.state = _native.state.copyWith(completed: false);
      _emitState();
    }
    return shown;
  }

  Future<bool> _stepBackward() {
    Future<bool> step() => _step('frame-back-step', backward: true);
    // On the phone offset 0 was usually faster and more exact than the 3 s
    // that Windows needs, but it can get stuck on a keyframe.
    if (!Platform.isAndroid || !_isMpegTs || _offsetOverridden) return step();
    // A file that is opened meanwhile brings its own offset.
    final replaced = _replaced();
    return stepBackWithRetry(
      step: () async => !replaced() && await step(),
      position: currentPosition,
      setOffset: (offset) async => replaced() ? null : _set('hr-seek-demuxer-offset', offset),
      normalOffset: _demuxerSeekOffset,
    );
  }

  Future<bool> _step(String command, {required bool backward}) =>
      _untilShown(backward ? FrameCommand.backward : FrameCommand.forward, () async {
        await _command([command]);
        return true;
      });

  Future<bool> _command(List<String> args) async => (await _client).command(args);

  /// Benchmark only; expects the engine paused (see [runUntilFrameShown]).
  @override
  Future<bool> seekAndWait(Duration time, {required bool relative, SeekMode mode = SeekMode.exact}) async => _inTurn(
    () => _untilShown(FrameCommand.seek, () => _command(seekCommand(time, relative: relative, mode: _resolve(mode)))),
  );

  /// Only for [_inTurn].
  Future<bool> _untilShown(FrameCommand kind, Future<bool> Function() send, {bool Function()? replaced}) =>
      runUntilFrameShown(
        kind: kind,
        send: send,
        replaced: replaced ?? _replaced(),
        askSeeking: () async => await _get('seeking') == 'yes',
        askAfter: askAfter,
        positions: positionStream,
        position: () => _position,
        seeking: _rawSeekingController.stream,
        isSeeking: () => _seeking,
        timeout: stepTimeout,
      );

  @override
  Future<Duration> currentPosition() async {
    final value = await _get('time-pos');
    return value.isEmpty ? _position : _duration(value);
  }

  @override
  Future<EngineDiagnostics> diagnostics() async {
    // getProperty returns '' for a property mpv does not have right now.
    Future<String?> get(String name) async {
      final value = await _get(name);
      return value.isEmpty ? null : value;
    }

    final hwdec = await get('hwdec-current');
    final offset = double.tryParse(await get('hr-seek-demuxer-offset') ?? '');
    return EngineDiagnostics(
      engine: 'mpv',
      engineVersion: await get('mpv-version'),
      ffmpegVersion: await get('ffmpeg-version'),
      hardwareDecoding: hwdec == 'no' ? null : hwdec,
      decoder: await get('video-codec'),
      container: await get('file-format'),
      codec: await get('video-format'),
      pixelFormat: await get('video-params/pixelformat'),
      width: int.tryParse(await get('video-params/w') ?? ''),
      height: int.tryParse(await get('video-params/h') ?? ''),
      frameRate: double.tryParse(await get('container-fps') ?? ''),
      demuxerSeekOffset: offset == null ? null : Duration(microseconds: (offset * 1e6).round()),
    );
  }

  /// mpv reads the option at every seek, so the override applies from the
  /// next seek or back step on.
  @override
  Future<void> overrideDemuxerSeekOffset(Duration? offset) {
    _offsetOverridden = offset != null;
    return _set('hr-seek-demuxer-offset', offset == null ? _demuxerSeekOffset : _seconds(offset));
  }

  @override
  Future<void> setSpeed(double speed) => _player.setRate(speed);

  @override
  Future<void> setMuted(bool muted) => _set('mute', muted ? 'yes' : 'no');

  /// media_kit's libmpv for Android has no limiter or compressor filter; its
  /// variant with all filters is GPL. Android has both as an effect that is
  /// attached to an audio session. Only mpv's `audiotrack` output, not the
  /// `opensles` that media_kit chooses, can use a given session. Playback
  /// goes on without the effect if anything here fails.
  Future<int?> _startEffect() async {
    int? session;
    try {
      session = await _effects.invokeMethod<int>('start');
      if (session != null) {
        await _set('audiotrack-session-id', '$session');
        await _set('ao', 'audiotrack,opensles');
        // Once the output is open, or when it changes, it can be another one.
        (await _client).observe('current-ao', (value) {
          _audioOutput = value ?? '';
          if (value != null) unawaited(_applyLoudness());
        });
      }
      return session;
    } catch (error) {
      // For example when the player is closed while a file is being opened.
      debugPrint('No sound effect: $error');
      if (session != null) await _effects.invokeMethod<void>('stop', {'session': session});
      return null;
    }
  }

  @override
  Future<void> setLoudness({required double gain, required bool night}) {
    _loudness = (gain: gain, night: night);
    return _applyLoudness();
  }

  Future<void> _applyLoudness() async {
    if (_disposed) return;
    final (:gain, :night) = _loudness;
    if (!Platform.isAndroid) return _set('af', loudnessFilter(gain: gain, night: night));
    final session = await _effect;
    if (_disposed) return;
    // mpv falls back to `opensles` by itself, which the effect cannot reach.
    var effective = session != null && ['', 'audiotrack'].contains(_audioOutput);
    if (effective) {
      effective = (await _effects.invokeMethod<bool>('set', {'session': session, 'gain': gain, 'night': night}))!;
    }
    // Louder than the file would clip without a limiter.
    await _set('volume', effective ? '100' : volumeFor(gain));
  }

  @override
  Future<void> selectTrack(TrackKind kind, String? id) => _set(switch (kind) {
    TrackKind.video => 'vid',
    TrackKind.audio => 'aid',
    TrackKind.subtitle => 'sid',
  }, id ?? 'no');

  @override
  Duration get position => _position;
  @override
  Duration get duration => _player.state.duration;
  @override
  EngineState get state => _state;
  @override
  bool get playing => _held ?? _player.state.playing;
  @override
  double get speed => _player.state.rate;
  @override
  bool get muted => _muted;
  @override
  List<MediaTrack> get tracks => _tracks;
  @override
  List<Chapter> get chapters => _chapters;
  @override
  Size? get videoSize {
    final PlayerState(:width, :height) = _player.state;
    if (width == null || height == null || width <= 0 || height <= 0) return null;
    return Size(width.toDouble(), height.toDouble());
  }

  @override
  Stream<Duration> get positionStream => _positionController.stream;
  @override
  Stream<Duration> get durationStream => _player.stream.duration;
  @override
  Stream<EngineState> get stateStream => _stateController.stream;
  @override
  Stream<bool> get playingStream => _playingController.stream;
  @override
  Stream<bool> get seekingStream => _seekingController.stream;
  @override
  Stream<double> get speedStream => _player.stream.rate;
  @override
  Stream<bool> get mutedStream => _mutedController.stream;
  @override
  Stream<List<MediaTrack>> get tracksStream => _tracksController.stream;
  @override
  Stream<List<Chapter>> get chaptersStream => _chaptersController.stream;
  @override
  Stream<Size?> get videoSizeStream => _videoSizeController.stream;
  @override
  Stream<Uri> get failedStream => _failedController.stream;
  @override
  Stream<String> get errorStream => _errorController.stream;

  @override
  Widget buildView({BoxFit fit = BoxFit.contain}) =>
      // Video also keeps the screen on while playing, and pauses when Android
      // stops the activity (left without picture-in-picture, screen off, or
      // picture-in-picture closed). Both are its defaults.
      ValueListenableBuilder(
        valueListenable: _covered,
        builder: (context, covered, video) => Stack(
          fit: StackFit.passthrough,
          children: [
            video!,
            if (covered) const Positioned.fill(child: ColoredBox(color: Colors.black)),
          ],
        ),
        child: Video(controller: _video, controls: NoVideoControls, fill: Colors.black, fit: fit),
      );

  @override
  Future<void> dispose() async {
    _disposed = true;
    for (final s in _subscriptions) {
      await s.cancel();
    }
    await _player.dispose();
    // After media_kit's last command, and before it ends mpv 5 s later, which
    // would wait for this client.
    await (await _client).close();
    if (await _effect case final session?) await _effects.invokeMethod<void>('stop', {'session': session});
    await _stateController.close();
    await _mutedController.close();
    await _tracksController.close();
    await _chaptersController.close();
    await _videoSizeController.close();
    await _seekingController.close();
    await _rawSeekingController.close();
    await _playingController.close();
    await _errorController.close();
    await _positionController.close();
    await _failedController.close();
  }

  /// mpv can still report a property while the engine is being disposed.
  static void _emit<T>(StreamController<T> controller, T value) {
    if (!controller.isClosed) controller.add(value);
  }

  void _emitState() {
    final s = _player.state;
    final next = engineStateOf(
      opened: _opened,
      playing: playing,
      buffering: s.buffering || _held != null,
      completed: s.completed,
    );
    if (next == _state) return;
    _state = next;
    _emit(_stateController, next);
  }
}

/// mpv's `track-list` property. Unknown kinds and cover art are left out.
@visibleForTesting
List<MediaTrack> parseTracks(String json) => [
  for (final t in (jsonDecode(json) as List).cast<Map<String, dynamic>>())
    if (_trackKinds[t['type']] case final TrackKind kind when t['albumart'] != true)
      MediaTrack(
        id: '${t['id']}',
        kind: kind,
        title: t['title'] as String?,
        language: t['lang'] as String?,
        codec: t['codec'] as String?,
        isDefault: t['default'] == true,
        isForced: t['forced'] == true,
        isSelected: t['selected'] == true,
      ),
];

const _trackKinds = {'video': TrackKind.video, 'audio': TrackKind.audio, 'sub': TrackKind.subtitle};

/// mpv's `chapter-list` property, in time order.
@visibleForTesting
List<Chapter> parseChapters(String json) => [
  for (final c in (jsonDecode(json) as List).cast<Map<String, dynamic>>())
    Chapter(
      start: Duration(microseconds: ((c['time'] as num) * 1e6).round()),
      title: c['title'] as String?,
    ),
]..sort((a, b) => a.start.compareTo(b.start));

/// mpv's `af` for a gain in dB. The numbers for [night] are the same as in
/// SoundEffect.kt.
@visibleForTesting
String loudnessFilter({required double gain, required bool night}) {
  if (gain == 0 && !night) return '';
  final filters = [
    // 16-bit sound would clip before it gets to the limiter.
    'aformat=sample_fmts=dbl',
    'volume=${gain.toStringAsFixed(1)}dB:precision=double',
    if (night) 'acompressor=threshold=-30dB:ratio=3:attack=20:release=250:makeup=10dB',
    // Without `level=0` it would raise everything to its limit.
    'alimiter=limit=-1.5dB:attack=5:release=60:level=0',
  ];
  return 'lavfi=[${filters.join(',')}]';
}

/// mpv's `volume` for a gain in dB, never above the file's own volume. mpv
/// uses the third power of it.
@visibleForTesting
String volumeFor(double gain) => (100 * pow(10, min(gain, 0) / 60)).toStringAsFixed(1);

/// mpv's hardware decoding choice per platform.
///
/// `auto-safe` uses only decoders mpv considers reliable and falls back to
/// software decoding when the hardware decoder fails or lacks the codec (for
/// example AV1 on a phone without an AV1 decoder, or H.264 High 10, which no
/// GPU decodes). On Windows media_kit would otherwise use `auto`. On Android
/// media_kit already picks `auto-safe`, or software decoding on emulators.
@visibleForTesting
String? defaultHwdec(String operatingSystem) => operatingSystem == 'windows' ? 'auto-safe' : null;

/// mpv's `hr-seek-demuxer-offset` for a file.
///
/// FFmpeg's MPEG-TS demuxer seeks to the first keyframe *after* the
/// requested time, so without an offset exact seeks land up to one keyframe
/// interval late and back steps across a keyframe get stuck on it. Twitch
/// recordings have a keyframe every 2 s; asking the demuxer for a point 3 s
/// earlier makes it land before the target, and mpv then decodes forward to
/// the exact frame. Measured with mpv 0.42 on a generated 60 fps `.ts` with
/// 2 s keyframes: 0 s lands up to 2011 ms late; 1 s up to 811 ms late; 2 s
/// makes seeks exact but some back steps still stick; 3 s makes all seeks
/// and back steps exact, for about 65 ms more per seek. Other containers
/// have an index and keep 0, which avoids decoding the extra seconds.
@visibleForTesting
String hrSeekDemuxerOffsetFor(String? fileName) {
  return isMpegTs(fileName ?? '') ? '3' : '0';
}

@visibleForTesting
bool isMpegTs(String fileName) => fileName.toLowerCase().endsWith('.ts');

/// What [SeekMode.responsive] means for a file. On the phone an exact seek
/// took 1.5 to 7 s in `.ts` files and in AV1 decoded in software at 1080p, a
/// keyframe seek 0.3 to 0.8 s (docs/ARCHITECTURE.md, section 3). Everything
/// else is exact: keyframes in anime can be 10 s apart, so a keyframe seek
/// could miss a 10 s jump completely.
@visibleForTesting
SeekMode responsiveSeekMode({
  required bool mpegTs,
  required String codec,
  required bool hardware,
  required int width,
  required int height,
}) {
  // Either side counts, so cropped 1920x800 and vertical video are included.
  final slowAv1 = codec == 'av1' && !hardware && (width >= 1920 || height >= 1080);
  return mpegTs || slowAv1 ? SeekMode.keyframe : SeekMode.exact;
}

/// One back step with `hr-seek-demuxer-offset` 0, repeated with
/// [normalOffset] if the picture did not move back. The engine's position
/// decides, because a stuck step also ends its seek like a good one.
@visibleForTesting
Future<bool> stepBackWithRetry({
  required Future<bool> Function() step,
  required Future<Duration> Function() position,
  required Future<void> Function(String offset) setOffset,
  required String normalOffset,
}) async {
  final before = await position();
  try {
    await setOffset('0');
    final shown = await step();
    if (await position() < before) return shown;
  } finally {
    await setOffset(normalOffset);
  }
  return step();
}

/// mpv's seconds.
Duration _duration(String seconds) => Duration(microseconds: (double.parse(seconds) * 1e6).round());

String _seconds(Duration time) => (time.inMicroseconds / Duration.microsecondsPerSecond).toStringAsFixed(6);

@visibleForTesting
List<String> seekCommand(Duration time, {required bool relative, required SeekMode mode}) {
  assert(mode != SeekMode.responsive, 'resolve it first');
  final seconds = _seconds(time);
  final flags = '${relative ? 'relative' : 'absolute'}+${mode == SeekMode.exact ? 'exact' : 'keyframes'}';
  return ['seek', seconds, flags];
}

@visibleForTesting
EngineState engineStateOf({
  required bool opened,
  required bool playing,
  required bool buffering,
  required bool completed,
}) {
  if (!opened) return EngineState.idle;
  if (completed) return EngineState.ended;
  if (buffering) return EngineState.buffering;
  return playing ? EngineState.playing : EngineState.paused;
}

/// What a command waited on by [runUntilFrameShown] does.
enum FrameCommand { forward, backward, seek }

/// Long enough for mpv to go on with its loop, so that it does not answer both
/// questions of [runUntilFrameShown] in the same pass.
const _betweenQuestions = Duration(milliseconds: 100);

/// Sends a frame step or seek with [send] and completes once its frame is
/// shown: true when mpv signalled it, false when [timeout] released it.
///
/// Completion belongs to this command. [positions] and [seeking] must come in
/// the order in which they happened, except that a position can come after the
/// false of its seek. A lone false can belong to an earlier seek, and a step
/// can show its frame without a seek, so:
/// - A seek that is still running first is waited for (up to [timeout]);
///   its end would otherwise look like ours, and mpv drops a back step sent
///   into it.
/// - A back step or seek is done on a `seeking` true-to-false transition
///   whose true arrived after [send] was called.
///   Closing the file also ends a seek, and [replaced] anything.
/// - A step is also done when the position, re-read on every position event
///   and whenever `seeking` clears, has moved outside a seek: for a back step
///   it must be earlier than the start, so playback still ticking forward
///   cannot complete it. That says nothing about a [FrameCommand.seek]: the
///   move can be the late one of the seek before it.
/// - After [timeout] a step without completion counts as having moved nothing
///   (first or last frame, or a stuck step) and completes false, unless mpv is
///   still seeking; then the end of that seek decides, so the next command is
///   not sent into it.
/// - A seek that shows no sign for [askAfter] may have been skipped, or mpv is
///   busy and has not come to it. [askSeeking] tells, because mpv answers from
///   the loop that also starts seeks. One answer is not enough: mpv answers all
///   questions that came during a long command before it looks at the seek. A
///   second question, [_betweenQuestions] after the first answer, comes after that. While
///   another seek runs, mpv may hold this one back; it asks again after that.
/// [send] completes false if the command was refused.
@visibleForTesting
Future<bool> runUntilFrameShown({
  required FrameCommand kind,
  required Future<bool> Function() send,
  required bool Function() replaced,
  required Future<bool> Function() askSeeking,
  required Duration askAfter,
  required Stream<Duration> positions,
  required Duration Function() position,
  required Stream<bool> seeking,
  required bool Function() isSeeking,
  required Duration timeout,
}) async {
  if (isSeeking()) {
    await Future.any([seeking.firstWhere((s) => !s, orElse: () => false), Future<void>.delayed(timeout)]);
  }
  if (replaced()) return false;
  final from = position();
  final done = Completer<bool>();
  var sawSeek = false;
  var timedOut = false;
  Duration? latest;
  bool moved() {
    final p = latest;
    return p != null &&
        switch (kind) {
          FrameCommand.backward => p < from,
          FrameCommand.forward => p != from,
          FrameCommand.seek => false,
        };
  }

  void finish(bool signalled) {
    if (!done.isCompleted) done.complete(signalled);
  }

  var asking = false;
  var askAgain = false;
  Future<void> ask() async {
    askAgain = true;
    if (asking) return;
    asking = true;
    try {
      while (askAgain && !sawSeek && !done.isCompleted) {
        askAgain = false;
        if (await askSeeking()) continue;
        await Future<void>.delayed(_betweenQuestions);
        if (await askSeeking()) continue;
        // Events that came before the answer are still being delivered.
        await Future<void>.delayed(Duration.zero);
        if (!sawSeek) finish(false);
      }
    } on StateError {
      finish(false); // The engine was closed.
    } finally {
      asking = false;
    }
  }

  final subscriptions = [
    seeking.listen((s) {
      if (replaced()) {
        finish(false);
      } else if (s) {
        sawSeek = true;
      } else if ((sawSeek && kind != FrameCommand.forward) || moved()) {
        finish(true);
      } else if (timedOut) {
        kind == FrameCommand.seek ? unawaited(ask()) : finish(false);
      }
      // The engine was disposed: no frame will come.
    }, onDone: () => finish(false)),
    positions.listen((p) {
      latest = p;
      if (!isSeeking() && moved()) finish(true);
    }),
  ];
  Timer? timer;
  void cleanUp() {
    timer?.cancel();
    for (final s in subscriptions) {
      s.cancel();
    }
  }

  try {
    if (!await send()) finish(false);
  } catch (_) {
    cleanUp();
    rethrow;
  }
  // From here on: a busy mpv takes the command late.
  timer = Timer(kind == FrameCommand.seek ? askAfter : timeout, () {
    timedOut = true;
    if (kind == FrameCommand.seek) {
      unawaited(ask());
    } else if (!isSeeking()) {
      finish(false);
    }
  });
  return done.future.whenComplete(cleanUp);
}
