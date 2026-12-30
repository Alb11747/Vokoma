import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:web/web.dart' as web;

class _Expired implements Exception {}

/// Why a copy of an MKV or MP4 file cannot be played.
enum CopyFailure {
  /// The browser or the server does not support a codec.
  codec,

  /// The server could not read the file at this position.
  decode,

  /// The browser cannot start at this position.
  unsafeStart,

  /// The browser cannot hold enough of the file at once.
  tooLarge,

  /// The copied audio has a hole, where the browser would stop.
  audioGap,
}

class CopyException implements Exception {
  const CopyException(this.failure);
  final CopyFailure failure;
}

class _Interrupted implements Exception {
  const _Interrupted();
}

final isFirefox = web.window.navigator.userAgent.contains('Firefox');

bool supportsMedia(String type) => web.window.has('MediaSource') && web.MediaSource.isTypeSupported(type);

/// One MediaSource per unbuffered seek. The element, stream and
/// object URL have the same lifetime. The browser supplies its origin cookie.
class Remux {
  Remux(this.video, this.content, this.target, this.revision, {this.convert});

  /// What the server does with an MKV or MP4 file: `copy.INDEX.copy` or
  /// `copy.INDEX.aac`, with the stream index of the audio. Null for a transport stream.
  final String? convert;

  final web.HTMLVideoElement video;
  final Uri content;
  final Duration target;
  String? revision;
  final _client = http.Client();
  final _abort = Completer<void>();
  String? _url;
  double origin = 0;
  double first = 0;
  Duration duration = Duration.zero;
  final gaps = <({int startMs, int endMs})>[];

  Completer<void>? _pending;

  void close() {
    if (_pending case final pending? when !pending.isCompleted) pending.complete();
    _abort.complete();
    _cancelTransfer();
    _client.close();
    _release();
    if (_url case final url?) web.URL.revokeObjectURL(url);
  }

  double landing(double seconds) {
    if (seconds < first) seconds = first;
    for (final gap in gaps) {
      if (seconds >= gap.startMs / 1000 && seconds < gap.endMs / 1000) seconds = gap.endMs / 1000;
    }
    return seconds;
  }

  bool contains(double seconds) {
    if (seconds < first) return false;
    final ranges = video.buffered;
    for (var i = 0; i < ranges.length; i++) {
      if (ranges.start(i) <= origin + seconds && origin + seconds < ranges.end(i)) return true;
    }
    return false;
  }

  Future<http.StreamedResponse> _get(Uri uri) =>
      _client.send(http.AbortableRequest('GET', uri, abortTrigger: _abort.future)..followRedirects = false);

  // The filename only tells us when to check. A replacement may retain
  // the .ts suffix while its bytes are already browser-playable.
  Future<bool> needsRemux() async {
    if (revision != null) return true;
    // Remove only the final /content, preserving percent-encoded file ids.
    final file = content.replace(pathSegments: content.pathSegments.take(content.pathSegments.length - 1));
    final response = await http.Response.fromStream(await _get(file));
    if (response.statusCode != 200) throw const FormatException();
    final metadata = jsonDecode(response.body) as Map;
    if ((metadata['container'] as String) != 'mpegts') return false;
    if (response.headers['x-vokoma-parts'] != '1') throw UnsupportedError('Bounded remux required');
    revision = metadata['remuxRevision'] as String?;
    if (revision == null) throw UnsupportedError('Unsupported recording');
    return true;
  }

  web.MediaSource? _media;
  web.SourceBuffer? _buffer;
  String? _type;
  String? _id;
  int _part = 0;
  late int _start;
  late _Boxes _boxes;
  int _withoutProgress = 0;
  double _progress = 0;

  Uri _uri(String part) => content
      .resolve('remux')
      .replace(
        queryParameters: {
          // An older server must reject the request even after a rolling downgrade.
          'startMs': 'p$_start', 'revision': revision!, 'part': '$_id.$part', 'convert': ?convert,
        },
      );

  void _release() {
    if (_id == null) return;
    final uri = _uri('close');
    _id = null;
    unawaited(_closeLease(uri));
  }

  Future<void> _closeLease(Uri uri) async {
    // Best effort on navigation. Server expiry always owns final cleanup.
    final client = http.Client();
    try {
      await client.send(http.Request('GET', uri)..followRedirects = false).timeout(const Duration(seconds: 5));
    } on http.ClientException {
      // Offline. The lease will expire.
    } on TimeoutException {
      // The server may already have closed the lease.
    } finally {
      client.close();
    }
  }

  void _begin(int start) {
    _start = start;
    _part = 0;
    _id = web.window.crypto.randomUUID();
    _boxes = _Boxes((end) {
      _pictureEnd = math.max(_pictureEnd ?? end, end);
      if (convert != null) _groupEnds.add(end);
    });
  }

  /// Where groups of pictures end and the next ones start.
  final _groupEnds = <double>[];

  double? _pictureEnd;
  Completer<void>? _transfer;
  bool recovering = false;

  void _cancelTransfer() {
    if (_transfer case final request? when !request.isCompleted) request.complete();
  }

  // A last frame can have a very long duration. Until we receive the next
  // VOK1, neither recovery nor the recorder may count that as new footage.
  double confirmed(double seconds) => math.min(seconds, _pictureEnd ?? seconds);

  double get _clock =>
      video.readyState == 0 || video.currentTime < origin ? target.inMilliseconds / 1000 : video.currentTime - origin;

  double get _ahead {
    final ranges = video.buffered;
    final at = origin + _clock;
    for (var i = 0; i < ranges.length; i++) {
      if (ranges.start(i) <= at && at < ranges.end(i)) {
        return confirmed(ranges.end(i) - origin) - _clock;
      }
    }
    return 0;
  }

  // Fast refusals should leave time for the upstream to come back. The
  // first retries fit inside a short buffer and the last lands at 25.75s.
  static const _backoffMs = [250, 500, 1000, 2000, 4000, 8000, 10000];
  static const _limit = Duration(seconds: 30);
  final _budget = Stopwatch();
  final _idle = Stopwatch();
  bool _paused = false;
  bool _active = false;

  // Only the engine knows when a picture has opened. A new element also
  // starts paused, and must still time out if it never decodes a frame.
  void playbackChanged(bool paused) {
    _paused = paused;
    _updateClocks();
  }

  void _updateClocks() {
    if (_active && !_paused) {
      _idle.start();
      if (recovering) _budget.start();
    } else {
      _idle.stop();
      _budget.stop();
    }
  }

  int _attempts = 0;
  double? _failedEnd;

  double get _frontier {
    final ranges = video.buffered;
    return ranges.length == 0 ? 0 : confirmed(ranges.end(ranges.length - 1) - origin);
  }

  // A discontinuity or repeated overlap is not new playable material.
  double _newCoverage(double edge) {
    final ranges = video.buffered;
    var total = 0.0;
    for (var i = 0; i < ranges.length; i++) {
      final start = math.max(edge, ranges.start(i) - origin);
      final end = confirmed(ranges.end(i) - origin);
      if (end <= start) continue;
      total += end - start;
      for (final gap in gaps) {
        final overlap = math.min(end, gap.endMs / 1000) - math.max(start, gap.startMs / 1000);
        if (overlap > 0) total -= overlap;
      }
    }
    return total;
  }

  Future<void> run() async {
    _begin(target.inMilliseconds);
    while (!_abort.isCompleted) {
      try {
        if (await _receive()) {
          _release();
          return;
        }
        _part++;
        continue;
      } on _Expired {
        // A lost producer consumes the same active retry budget as a
        // broken response. Only new coverage can replenish it.
        if (_part == 0) throw const FormatException();
        _id = null;
      } on http.ClientException {
        // Browser fetch rejected or its body broke off.
      } on _Interrupted {
        // Transient status, timeout or a truncated response.
      } finally {
        _active = false;
        _updateClocks();
        _cancelTransfer();
      }
      if (_abort.isCompleted) return;
      recovering = true;
      _failedEnd ??= math.max(_frontier, math.max(confirmed(_clock), target.inMilliseconds / 1000));
      // Let the existing element play down its buffer. A paused frame can
      // wait indefinitely without burning retries or losing play permission.
      // EOF can arrive while the initial seek is decoding an already
      // buffered target. Check the timeline even before the first frame.
      while (!_abort.isCompleted && (_ahead > 5 || _paused)) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      if (_abort.isCompleted) return;
      if (_attempts >= _backoffMs.length || _budget.elapsed >= _limit) throw const _Interrupted();
      _active = true;
      _updateClocks();
      final delay = Duration(milliseconds: _backoffMs[_attempts++]);
      final remaining = _limit - _budget.elapsed;
      await Future.any([_abort.future, Future<void>.delayed(delay < remaining ? delay : remaining)]);
      while (!_abort.isCompleted && _paused) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      if (_abort.isCompleted) return;
      if (_budget.elapsed >= _limit) throw const _Interrupted();
      if (_id == null) {
        _buffer?.abort();
        _begin(math.max(0, (confirmed(_clock) * 1000).floor() - 2000));
      }
    }
  }

  Future<bool> _receive() async {
    final request = _transfer = Completer<void>();
    final uri = _uri('$_part');
    // The open timer still bounds the first picture. Once recovering, even
    // a trickle of bytes must make progress within the shared retry budget.
    _idle.reset();
    _active = true;
    _updateClocks();
    final deadline = Timer.periodic(const Duration(milliseconds: 250), (_) {
      if (_active && !_paused && (_idle.elapsed >= _limit || _budget.elapsed >= _limit)) _cancelTransfer();
    });
    try {
      final response = await _client.send(
        http.AbortableRequest('GET', uri, abortTrigger: request.future)..followRedirects = false,
      );
      if (_abort.isCompleted) return true;
      if (response.statusCode == 410) throw _Expired();
      if (const {408, 429, 502, 503, 504}.contains(response.statusCode)) throw const _Interrupted();
      if (response.statusCode == 422) {
        if (convert == null) throw UnsupportedError('Unsafe seek');
        throw CopyException(switch (_errorCode(await response.stream.bytesToString())) {
          'audio_gap' => CopyFailure.audioGap,
          'unsafe_start' => CopyFailure.unsafeStart,
          'unsupported_remux' => CopyFailure.codec,
          _ => CopyFailure.decode,
        });
      }
      final headers = response.headers;
      if (response.statusCode != 200 || headers['x-vokoma-revision'] != revision) throw const FormatException();
      final type = 'video/mp4; codecs="${headers['x-vokoma-codecs']}"';
      final clock = double.parse(headers['x-vokoma-origin-ms']!) / 1000;
      final length = Duration(milliseconds: int.parse(headers['x-vokoma-duration-ms']!));
      final firstMs = int.parse(headers['x-vokoma-first-ms']!);
      final label = headers['x-vokoma-part'];
      final last = label == '$_part/end';
      if ((!last && label != '$_part/more') || headers['x-vokoma-completion'] != 'VOKE') throw const FormatException();
      if (!clock.isFinite || clock < 0 || length <= Duration.zero || firstMs > _start + 40) {
        throw const FormatException();
      }
      if (_media == null) {
        if (!supportsMedia(type)) {
          throw convert == null ? UnsupportedError(type) : const CopyException(CopyFailure.codec);
        }
        origin = clock;
        duration = length;
        first = firstMs / 1000;
        _type = type;

        final media = _media = web.MediaSource();
        _url = web.URL.createObjectURL(media);
        await _event(media, 'sourceopen', () => video.src = _url!);
        if (_abort.isCompleted) return true;
        _buffer = media.addSourceBuffer(type);
        media.duration = origin + duration.inMilliseconds / 1000;
      } else if (clock != origin ||
          length != duration ||
          type != _type ||
          firstMs != (first * 1000).round() && _part != 0) {
        throw const FormatException();
      }
      if (_part == 0) first = firstMs / 1000;
      // Commit only complete parts to the parser. Retrying a partial body
      // replays the same bytes without touching MSE or resetting the parser.
      final lengthBytes = response.contentLength;
      if (lengthBytes == null || lengthBytes > 2 * 1024 * 1024 || lengthBytes < 0 || (!last && lengthBytes == 0)) {
        throw const FormatException();
      }
      final bytes = Uint8List(lengthBytes);
      var offset = 0;
      await for (final chunk in response.stream) {
        _idle.reset();
        bytes.setAll(offset, chunk);
        offset += chunk.length;
      }
      if (_abort.isCompleted) return true;
      if (offset != lengthBytes) throw const _Interrupted();
      await _append(bytes);
      if (_abort.isCompleted) return true;
      // Count all wire bytes, including stripped markers. Empty ranges,
      // repeated overlap, and data beyond a hole cannot unlock more reads.
      final edge = _clock + _ahead;
      if (_ahead > 0 && edge >= _progress + 1) {
        _progress = edge;
        _withoutProgress = 0;
      } else if ((_withoutProgress += lengthBytes) >= 64 * 1024 * 1024) {
        if (convert != null) throw const CopyException(CopyFailure.tooLarge);
        throw UnsupportedError('No playable progress');
      }
      if (!last) return false;
      if (!_boxes.complete || !_boxes.finished) throw const FormatException();
      // At any speed but 1, Firefox 152 stops for good where the sound ends,
      // also in the file itself. Converted sound lasts as long as the picture.
      if (isFirefox && (convert?.endsWith('.copy') ?? false) && _groupEnds.last - _frontier > 0.1) {
        throw const CopyException(CopyFailure.audioGap);
      }
      _pictureEnd = null;
      recovering = false;
      _media!.endOfStream();
      return true;
    } finally {
      deadline.cancel();
    }
  }

  Future<void> _append(Uint8List chunk) async {
    final buffer = _buffer!;
    for (final bytes in _boxes.split(chunk, gaps)) {
      while (!_abort.isCompleted) {
        final ranges = buffer.buffered;
        if (ranges.length == 0) break;
        final clock = origin + _clock;
        if (ranges.start(0) < clock - 30 && ranges.end(ranges.length - 1) > clock) {
          if (convert != null) {
            await _trim(behind: 15);
          } else {
            await _event(buffer, 'updateend', () => buffer.remove(0, clock - 15));
          }
        }
        if (confirmed(ranges.end(ranges.length - 1) - origin) < _clock + 25) break;
        _active = false;
        _updateClocks();
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
      if (_abort.isCompleted) return;
      _active = true;
      _updateClocks();
      while (!_abort.isCompleted) {
        try {
          await _event(buffer, 'updateend', () => buffer.appendBuffer(bytes.toJS));
          break;
        } catch (error) {
          // The browser added nothing.
          if (convert == null || !'$error'.contains('QuotaExceededError')) rethrow;
          await _makeRoom();
        }
      }
      if (_abort.isCompleted) return;
      if (_failedEnd case final end? when _newCoverage(end) >= 10) {
        _failedEnd = null;
        recovering = false;
        _attempts = 0;
        _budget
          ..stop()
          ..reset();
      }
    }
  }

  /// Removes groups of pictures that ended [behind] seconds ago. A browser
  /// extends a removal up to the next keyframe, which must not be the one
  /// after the group being played.
  Future<bool> _trim({required double behind}) async {
    final buffer = _buffer!;
    final end = _groupEnds.where((end) => end <= _clock - behind).fold(0.0, math.max);
    final ranges = buffer.buffered;
    final until = origin + end - 1;
    if (ranges.length == 0 || until <= ranges.start(0)) return false;
    await _event(buffer, 'updateend', () => buffer.remove(0, until));
    _groupEnds.removeWhere((e) => e < end);
    return true;
  }

  Future<void> _makeRoom() async {
    if (await _trim(behind: 15) || _abort.isCompleted || await _trim(behind: 2) || _abort.isCompleted) return;
    // Playing on makes room. A paused picture can wait as long as it likes.
    if (_ahead <= 0.1) throw const CopyException(CopyFailure.tooLarge);
    _active = false;
    _updateClocks();
    await Future<void>.delayed(const Duration(milliseconds: 250));
    _active = true;
    _updateClocks();
  }

  static String? _errorCode(String body) {
    try {
      return ((jsonDecode(body) as Map)['error'] as Map)['code'] as String?;
    } catch (_) {
      return null; // Not from our server.
    }
  }

  Future<void> _event(web.EventTarget sender, String name, void Function() start) async {
    final done = _pending = Completer<void>();
    final listener = ((web.Event e) {
      if (!done.isCompleted) done.complete();
    }).toJS;
    sender.addEventListener(name, listener);
    try {
      start();
      await done.future.timeout(const Duration(seconds: 15));
    } finally {
      _pending = null;
      sender.removeEventListener(name, listener);
    }
  }
}

/// Headers can straddle reads. Only retain the small free box, never a whole
/// mdat. The server's muxer uses 32-bit big-endian sizes.
class _Boxes {
  _Boxes(this.pictureEnd);
  final void Function(double) pictureEnd;
  bool finished = false;
  final _header = Uint8List(8);
  int _used = 0;
  int _left = 0;
  BytesBuilder? _free;
  bool get complete => _used == 0 && _left == 0;

  Iterable<Uint8List> split(List<int> input, List<({int startMs, int endMs})> gaps) sync* {
    final bytes = input is Uint8List ? input : Uint8List.fromList(input);
    var i = 0;
    while (i < bytes.length) {
      if (finished) throw const FormatException();
      if (_left == 0) {
        while (i < bytes.length && _used < 8) {
          _header[_used++] = bytes[i++];
        }
        if (_used < 8) return;
        _used = 0;
        _left = ByteData.sublistView(_header).getUint32(0) - 8;
        if (_left < 0) throw const FormatException();
        if (String.fromCharCodes(_header, 4) == 'free') {
          if (_left > 1024 * 1024) throw const FormatException();
          _free = BytesBuilder();
        } else {
          yield _header;
        }
      }
      final end = (i + _left).clamp(i, bytes.length);
      final part = Uint8List.sublistView(bytes, i, end);
      _left -= end - i;
      i = end;
      if (_free case final free?) {
        free.add(part);
        if (_left == 0) {
          _free = null;
          final payload = free.takeBytes();
          if (payload.length < 4) continue;
          final tag = String.fromCharCodes(payload, 0, 4);
          if (tag == 'VOKE' && payload.length == 4) finished = true;
          if (tag == 'VOK2') pictureEnd(int.parse(ascii.decode(payload.sublist(4))) / 1000);
          if (tag != 'VOK1') continue;
          for (final gap in jsonDecode(utf8.decode(payload.sublist(4))) as List) {
            final interval = (startMs: gap['startMs'] as int, endMs: gap['endMs'] as int);
            if (!gaps.contains(interval)) gaps.add(interval);
          }
        }
      } else if (part.isNotEmpty) {
        yield part;
      }
    }
  }
}
