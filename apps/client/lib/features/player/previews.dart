import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../../api/api.dart';
import '../../engine/player_engine.dart' show Chapter;
import 'auto_speed.dart';
import 'broadcast.dart';

/// Preview images of a video, as the server describes them: JPEG sheets of
/// many images, one after the other in one file.
class PreviewImages {
  PreviewImages.fromJson(Map<String, dynamic> json)
    : interval = Duration(milliseconds: json['intervalMs'] as int),
      count = json['count'] as int,
      width = json['width'] as int,
      height = json['height'] as int,
      columns = json['columns'] as int,
      rows = json['rows'] as int,
      sizeBytes = json['sizeBytes'] as int,
      offsets = (json['offsets'] as List).cast<int>();

  final Duration interval;
  final int count, width, height, columns, rows, sizeBytes;
  final List<int> offsets;

  /// The sheet with the image for [position], and its place there.
  ({int sheet, ui.Rect place}) at(Duration position) {
    final n = (position.inMicroseconds ~/ interval.inMicroseconds).clamp(0, count - 1);
    final cell = n % (columns * rows);
    return (
      sheet: n ~/ (columns * rows),
      place: ui.Rect.fromLTWH(
        (cell % columns * width).toDouble(),
        (cell ~/ columns * height).toDouble(),
        width.toDouble(),
        height.toDouble(),
      ),
    );
  }

  /// The bytes of [sheet], without [end].
  ({int start, int end}) bytes(int sheet) =>
      (start: offsets[sheet], end: sheet + 1 < offsets.length ? offsets[sheet + 1] : sizeBytes);
}

/// One picture for the seek bar. [image] is null while it is being loaded.
typedef PreviewFrame = ({ui.Image? image, ui.Rect place});

/// The preview images, the loudness, the signals for auto speed and the stream
/// chapters of the open file: from [saved], the answer that a download was
/// stored with, or else from the server.
///
/// Nothing here may disturb playback. Whatever goes wrong, the seek bar just
/// has no images.
class Previews extends ChangeNotifier {
  Previews(
    this._api,
    this._fileId, {
    Map<String, dynamic>? saved,
    this.imageFile,
    this.part,
    this.wantsChapters = false,
    required this.mayLoad,
  }) {
    if (saved != null) _use(saved);
  }

  final BroadcastPart? part;
  final Api _api;
  final String _fileId;

  /// The images of a download.
  final File? imageFile;

  /// Whether to ask for [streamChapters].
  final bool wantsChapters;

  /// Whether the network may be used now.
  final bool Function() mayLoad;

  /// How often the server is asked while it makes the previews.
  static const askEvery = Duration(seconds: 20);

  /// A request on a connection that is gone may never end, and only one of each
  /// kind runs at a time, so no picture would come after it.
  static const _askTimeout = Duration(seconds: 20);
  static const _loadTimeout = Duration(seconds: 30);

  /// Decoded sheets need 6 MB each.
  static const _keep = 6;

  List<double?>? _loudness;

  /// In LUFS for each audio track, in the order of the file. Null when unknown.
  List<double?>? get loudness => _loudness;

  List<List<SpeedWindow>>? _silenceByTrack;

  /// The silence of each audio track, in the order of [loudness]. Null when
  /// unknown, also with an older server or download.
  List<List<SpeedWindow>>? get silenceByTrack => _silenceByTrack;

  List<SpeedWindow>? _chatSpikes;

  /// Bursts of chat with some time before them. The server can know them
  /// before the rest. Null when unknown.
  List<SpeedWindow>? get chatSpikes => _chatSpikes;

  /// What was streamed when. Empty until known, and when nothing is known.
  List<Chapter> get streamChapters => _streamChapters;
  List<Chapter> _streamChapters = const [];
  bool _askingChapters = false;
  bool _chaptersDone = false;
  Timer? _chaptersTimer;

  String? _id;
  PreviewImages? _images;
  bool _finished = false;
  Future<void>? _asking;
  Timer? _timer;

  /// The most recently used last.
  final _sheets = <int, ui.Image>{};
  final _failed = <int>{};
  int? _wanted;
  bool _loading = false;
  bool _disposed = false;

  /// Complete one to abort its request.
  final _requests = <Completer<void>>{};

  /// Call when [mayLoad] can have changed. Stops what may not go on.
  void networkChanged() {
    if (!mayLoad()) _abort();
  }

  void _abort() {
    for (final request in _requests) {
      if (!request.isCompleted) request.complete();
    }
  }

  Future<T> _request<T>(Duration timeout, Future<T> Function(Future<void> abort) send) async {
    final abort = Completer<void>();
    final timer = Timer(timeout, () {
      if (!abort.isCompleted) abort.complete();
    });
    _requests.add(abort);
    try {
      return await send(abort.future);
    } finally {
      timer.cancel();
      _requests.remove(abort);
    }
  }

  void _use(Map<String, dynamic> json) {
    _dropSheets();
    _id = json['previewId'] as String?;
    _loudness = (json['loudness'] as List?)?.map((e) => (e as num?)?.toDouble()).toList();
    _silenceByTrack = (json['silenceByTrack'] as List?)?.map((e) => speedWindows(e)!).toList();
    _useSpikes(json);
    if (json['streamChapters'] case final List<Object?> chapters) _useChapters(chapters);
    _images = switch (json['images']) {
      final Map<String, dynamic> images => PreviewImages.fromJson(images),
      _ => null,
    };
  }

  void _useSpikes(Map<String, dynamic> json) => _chatSpikes = speedWindows(json['chatSpikes']) ?? _chatSpikes;

  void _useChapters(List<Object?> json) {
    _streamChapters = [
      for (final c in json.cast<Map<String, dynamic>>())
        Chapter(
          start: Duration(milliseconds: c['startMs'] as int),
          title: c['title'] as String,
        ),
    ];
    _chaptersDone = true;
  }

  /// On its own, because the first answer can take much longer than the
  /// loudness, which playback waits for. A failure says nothing about the
  /// recording, so it is asked again.
  Future<void> _askChapters() async {
    if (!wantsChapters || _askingChapters || _chaptersDone || _disposed) return;
    _chaptersTimer?.cancel();
    if (mayLoad()) {
      _askingChapters = true;
      try {
        final json = await _request(_loadTimeout, (abort) => _api.streamChapters(_fileId, abort: abort));
        if (_disposed) return;
        _useChapters(json);
        notifyListeners();
      } on ApiException catch (error) {
        // An older server, or a file that it does not have any more.
        _chaptersDone = error.statusCode < 500;
      } catch (error) {
        debugPrint('Could not ask for the chapters: ${error.runtimeType}');
      } finally {
        _askingChapters = false;
      }
    }
    if (!_chaptersDone && !_disposed) _chaptersTimer = Timer(askEvery, _askChapters);
  }

  void _dropSheets() {
    for (final image in _sheets.values) {
      image.dispose();
    }
    _sheets.clear();
    _failed.clear();
  }

  /// Whether what is known comes from a complete download.
  bool get _complete => imageFile != null && _images != null;

  /// Asks the server and, while it is still busy with the file, asks again
  /// until [dispose]. Completes after the first answer.
  Future<void> ask() {
    unawaited(_askChapters());
    return _asking ??= _ask().whenComplete(() => _asking = null);
  }

  Future<void> _ask() async {
    if (_disposed || _finished || _complete) return;
    if (mayLoad()) {
      try {
        final json = await _request(_askTimeout, (abort) => _api.previews(_fileId, abort: abort));
        if (_disposed) return;
        final state = json['state'];
        if (state == 'ready') {
          _use(json);
        } else {
          _useSpikes(json);
        }
        _finished = state == 'ready' || state == 'failed';
        notifyListeners();
      } on ApiException catch (error) {
        // An older server, or a file that it does not have any more. Behind a
        // proxy, a restarting server also answers, with 502.
        _finished = error.statusCode < 500;
      } catch (error) {
        debugPrint('Could not ask for previews: ${error.runtimeType}');
      }
    }
    if (_finished || _disposed) return;
    _timer?.cancel();
    _timer = Timer(askEvery, ask);
  }

  /// The picture for [position], or null if there is none. Loads it if it is
  /// missing, and then tells the listeners.
  PreviewFrame? frame(Duration position) {
    final images = _images;
    if (images == null || images.count < 1) return null;
    if (part case final active?) {
      position -= Duration(milliseconds: active.offsetMs);
      if (position.isNegative || position.inMilliseconds >= active.durationMs) return null;
    }
    final (:sheet, :place) = images.at(position);
    final image = _sheets.remove(sheet);
    if (image != null) {
      _sheets[sheet] = image;
      _wanted = null;
      return (image: image, place: place);
    }
    if (_failed.contains(sheet) || (imageFile == null && !mayLoad())) return null;
    _wanted = sheet;
    if (!_loading) unawaited(_load());
    return (image: null, place: place);
  }

  /// Call when a scrub starts. Tries again what could not be loaded, and does
  /// not wait for the next [askEvery]: the server may be ready by now.
  void retry() {
    _failed.clear();
    if (_images == null) unawaited(ask());
  }

  /// One sheet at a time, and always the one under the finger, so a sweep over
  /// hours of video does not load everything it passes.
  Future<void> _load() async {
    _loading = true;
    // The network can have changed since the sheet was wanted.
    while (!_disposed && _wanted != null && (imageFile != null || mayLoad())) {
      final sheet = _wanted!;
      _wanted = null;
      final images = _images!;
      try {
        final (:start, :end) = images.bytes(sheet);
        final data = await _read(start, end);
        final codec = await ui.instantiateImageCodec(data);
        final ui.Image image;
        try {
          image = (await codec.getNextFrame()).image;
        } finally {
          codec.dispose();
        }
        if (_disposed || !identical(images, _images)) {
          image.dispose();
          continue;
        }
        _sheets[sheet] = image;
        if (_sheets.length > _keep) _sheets.remove(_sheets.keys.first)!.dispose();
      } catch (error) {
        debugPrint('Could not load a preview: ${error.runtimeType}');
        if (_disposed) break;
        if (imageFile == null && error is ApiException && error.statusCode == 404) {
          // The server made room and makes them again.
          _images = null;
          _finished = false;
          unawaited(ask());
          break;
        }
        _failed.add(sheet);
      }
      if (!_disposed) notifyListeners();
    }
    _loading = false;
  }

  Future<Uint8List> _read(int start, int end) async {
    final file = imageFile;
    if (file == null) return _request(_loadTimeout, (abort) => _api.previewBytes(_id!, start, end, abort: abort));
    final reader = await file.open();
    try {
      await reader.setPosition(start);
      return await reader.read(end - start);
    } finally {
      await reader.close();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _abort();
    _timer?.cancel();
    _chaptersTimer?.cancel();
    _dropSheets();
    super.dispose();
  }
}
