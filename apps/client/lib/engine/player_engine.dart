import 'package:flutter/widgets.dart';

/// How a seek lands.
enum SeekMode {
  /// On the requested frame (slower: decodes from the previous keyframe).
  exact,

  /// On a nearby keyframe (fast; for scrubbing).
  keyframe,

  /// Exact where that is fast enough for touch, else [keyframe]. The engine
  /// decides from the open file and decoder.
  responsive,
}

enum EngineState { idle, buffering, paused, playing, ended }

enum TrackKind { video, audio, subtitle }

class MediaTrack {
  const MediaTrack({
    required this.id,
    required this.kind,
    this.title,
    this.language,
    this.codec,
    this.isDefault = false,
    this.isForced = false,
    this.isSelected = false,
  });

  /// Engine-specific id. Not the server's ffprobe stream index.
  final String id;
  final TrackKind kind;
  final String? title;
  final String? language;
  final String? codec;

  /// The file's own marks. Release groups set them inconsistently, so
  /// `chooseTracks` prefers languages and titles.
  final bool isDefault;
  final bool isForced;

  /// Whether the engine is playing or showing this track now.
  final bool isSelected;
}

/// A chapter stored in the file. It ends where the next one starts.
class Chapter {
  const Chapter({required this.start, this.title});

  final Duration start;
  final String? title;
}

/// Optional capability for engines that benefit from caching both ends
/// of a remote file while seeking. Other engines use ordinary streaming.
abstract interface class DirectSeekEngine implements PlayerEngine {
  bool seeksDirectly(String fileName);
}

/// The only way player code talks to a playback engine (docs/ARCHITECTURE.md,
/// section 4). Implementations: `MpvEngine` (Windows, Android) and `WebEngine`
/// (same-origin browser video, approximate frame steps).
///
/// Futures complete when the engine has accepted the command, except
/// [stepForward], [stepBackward] and [seekAndWait], which complete once the
/// new frame is shown, so callers can pace repeated steps.
abstract interface class PlayerEngine {
  /// Opens [uri], sending [httpHeaders] with every request. Browser playback
  /// requires empty headers and uses the same-origin cookie. [fileName] lets
  /// the engine apply container-specific settings (for example for `.ts`).
  /// With [play] false the file opens paused on its first frame. [start] is
  /// where playback begins.
  Future<void> open(
    Uri uri, {
    Map<String, String> httpHeaders = const {},
    String? fileName,
    bool play = true,
    Duration start = Duration.zero,
  });

  Future<void> play();
  Future<void> pause();
  Future<void> playOrPause();

  /// Seeks and completes once the frame there is shown, also during playback,
  /// so no seek is ever sent into another. Without data it stays open; opening
  /// another file ends it.
  Future<void> seekAndSettle(Duration position, {SeekMode mode = SeekMode.responsive});

  /// One frame forward; pauses playback. True once the new frame is shown,
  /// false when the engine saw no sign of the step before its timeout (for
  /// example on the last frame).
  Future<bool> stepForward();

  /// One frame back (approximate on web). Pauses and completes like [stepForward].
  Future<bool> stepBackward();

  Future<void> setSpeed(double speed);
  Future<void> setMuted(bool muted);

  /// Makes the sound louder by [gain] dB, or quieter if that is below 0. It
  /// stays the same until the next call, and a limiter keeps loud moments from
  /// clipping. [night] also makes quiet parts louder than loud ones.
  Future<void> setLoudness({required double gain, required bool night});

  /// Plays the audio or shows the subtitle track with [id] from [tracks];
  /// null turns that kind off.
  Future<void> selectTrack(TrackKind kind, String? id);

  Duration get position;
  Duration get duration;
  EngineState get state;

  /// Whether playback is wanted: true also while buffering, false once ended.
  bool get playing;
  double get speed;
  bool get muted;
  List<MediaTrack> get tracks;
  List<Chapter> get chapters;

  /// The picture size as displayed, or null before it is known.
  Size? get videoSize;

  Stream<Duration> get positionStream;
  Stream<Duration> get durationStream;
  Stream<EngineState> get stateStream;
  Stream<bool> get playingStream;

  /// True while a seek runs. [positionStream] can already report its target.
  Stream<bool> get seekingStream;
  Stream<double> get speedStream;
  Stream<bool> get mutedStream;
  Stream<List<MediaTrack>> get tracksStream;
  Stream<List<Chapter>> get chaptersStream;
  Stream<Size?> get videoSizeStream;

  /// The open file cannot be played: it could not be loaded, or nothing in it
  /// can be decoded. A connection that breaks later does not count. Gives what
  /// [open] was called with, and never reports a file that another replaced.
  Stream<Uri> get failedStream;

  /// Human-readable playback errors (failed open, network, decoder).
  Stream<String> get errorStream;

  // The members below serve the in-app engine benchmark
  // (lib/features/benchmark). Normal playback does not use them.

  /// Seeks to or, if [relative], by [time] and completes like [stepBackward]: true
  /// once the new frame is shown, false after the engine's timeout.
  Future<bool> seekAndWait(Duration time, {required bool relative, SeekMode mode = SeekMode.exact});

  /// The position the engine holds right now, read from the engine itself
  /// rather than from the last [positionStream] event, which can lag.
  Future<Duration> currentPosition();

  /// Facts about the open file and the decoder in use.
  Future<EngineDiagnostics> diagnostics();

  /// Benchmark-only override of how far before the target the demuxer is
  /// asked to seek (mpv's `hr-seek-demuxer-offset`), for the open file.
  /// `null` restores the value [open] chose.
  Future<void> overrideDemuxerSeekOffset(Duration? offset);

  /// The video surface. Receives no input of its own. [fit] is how the picture
  /// fills the space: [BoxFit.cover] crops it instead of adding black bars.
  Widget buildView({BoxFit fit = BoxFit.contain});

  Future<void> dispose();
}

/// Engine-neutral facts for the benchmark. Any field may be null when the
/// engine does not know it.
class EngineDiagnostics {
  const EngineDiagnostics({
    required this.engine,
    this.engineVersion,
    this.ffmpegVersion,
    this.hardwareDecoding,
    this.decoder,
    this.container,
    this.codec,
    this.pixelFormat,
    this.width,
    this.height,
    this.frameRate,
    this.demuxerSeekOffset,
  });

  /// For example `mpv`.
  final String engine;
  final String? engineVersion;
  final String? ffmpegVersion;

  /// The hardware decoding API in use, or `null` for software decoding.
  final String? hardwareDecoding;
  final String? decoder;
  final String? container;
  final String? codec;
  final String? pixelFormat;
  final int? width;
  final int? height;

  /// Frames per second as the container declares it.
  final double? frameRate;

  /// The demuxer seek offset in effect (see
  /// [PlayerEngine.overrideDemuxerSeekOffset]).
  final Duration? demuxerSeekOffset;

  Map<String, Object?> toJson() => {
    'engine': engine,
    'engineVersion': engineVersion,
    'ffmpegVersion': ffmpegVersion,
    'hardwareDecoding': hardwareDecoding,
    'decoder': decoder,
    'container': container,
    'codec': codec,
    'pixelFormat': pixelFormat,
    'width': width,
    'height': height,
    'frameRate': frameRate,
    'demuxerSeekOffsetSeconds': demuxerSeekOffset == null ? null : demuxerSeekOffset!.inMicroseconds / 1e6,
  };
}
