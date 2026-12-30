import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:web/web.dart' as web;

/// One request and MediaSource per unbuffered seek. The element, stream and
/// object URL have the same lifetime. The browser supplies its origin cookie.
class Remux {
  Remux(this.video, this.content, this.target, this.revision);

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
    _client.close();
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
    revision = metadata['remuxRevision'] as String?;
    if (revision == null) throw UnsupportedError('Unsupported recording');
    return true;
  }

  Future<void> run() async {
    final response = await _get(
      content
          .resolve('remux')
          .replace(queryParameters: {'startMs': target.inMilliseconds.toString(), 'revision': revision!}),
    );
    // A retry starts a fresh open, probing metadata again even after a 409.
    if (response.statusCode == 422) throw UnsupportedError('Unsafe seek');
    final headers = response.headers;
    if (response.statusCode != 200 || headers['x-vokoma-revision'] != revision) throw const FormatException();
    final type = 'video/mp4; codecs="${headers['x-vokoma-codecs']}"';
    if (!web.window.has('MediaSource') || !web.MediaSource.isTypeSupported(type)) throw UnsupportedError(type);
    origin = double.parse(headers['x-vokoma-origin-ms']!) / 1000;
    if (!origin.isFinite || origin < 0) throw const FormatException();
    first = int.parse(headers['x-vokoma-first-ms']!) / 1000;
    duration = Duration(milliseconds: int.parse(headers['x-vokoma-duration-ms']!));
    if (_abort.isCompleted) return;
    final media = web.MediaSource();
    _url = web.URL.createObjectURL(media);
    await _event(media, 'sourceopen', () => video.src = _url!);
    if (_abort.isCompleted) return;
    final buffer = media.addSourceBuffer(type);
    media.duration = origin + duration.inMilliseconds / 1000;
    final boxes = _Boxes();
    await for (final chunk in response.stream.timeout(const Duration(seconds: 30))) {
      for (final bytes in boxes.split(chunk, gaps)) {
        // Pause fetch while ahead. Never wait on the element's initial clock
        // (zero) while still loading a distant resume position.
        while (!_abort.isCompleted) {
          final ranges = buffer.buffered;
          if (ranges.length == 0) break;
          final clock = video.readyState == 0 ? origin + target.inMilliseconds / 1000 : video.currentTime;
          if (ranges.start(0) < clock - 30 && ranges.end(ranges.length - 1) > clock) {
            await _event(buffer, 'updateend', () => buffer.remove(0, clock - 15));
          }
          if (ranges.end(ranges.length - 1) < clock + 25) break;
          await Future<void>.delayed(const Duration(milliseconds: 250));
        }
        if (_abort.isCompleted) return;
        await _event(buffer, 'updateend', () => buffer.appendBuffer(bytes.toJS));
      }
    }
    if (_abort.isCompleted) return;
    if (!boxes.complete) throw const FormatException();
    media.endOfStream();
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
  final _header = Uint8List(8);
  int _used = 0;
  int _left = 0;
  BytesBuilder? _free;
  bool get complete => _used == 0 && _left == 0;

  Iterable<Uint8List> split(List<int> input, List<({int startMs, int endMs})> gaps) sync* {
    final bytes = input is Uint8List ? input : Uint8List.fromList(input);
    var i = 0;
    while (i < bytes.length) {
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
          if (payload.length < 4 || String.fromCharCodes(payload, 0, 4) != 'VOK1') continue;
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
