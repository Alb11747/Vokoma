import 'dart:async';
import 'dart:js_interop';

import 'package:flutter/foundation.dart';
import 'package:web/web.dart' as web;

import 'browser_engine.dart';

/// `tools/release/subtitles/player.js`, which build-web.sh adds to the page.
extension type _Module(JSObject _) implements JSObject {
  external JSPromise<_Renderer> create(
    JSString track,
    JSArray<JSUint8Array> fonts,
    int width,
    int height,
    JSFunction shown,
    JSFunction failed,
  );
}

extension type _Renderer(JSObject _) implements JSObject {
  external void attach(web.HTMLElement host, web.HTMLVideoElement video, double offset);
  external void setTrack(String track);
  external void close();
}

/// The styled subtitles of one open file. There is one renderer for all video
/// elements that show the file, so its fonts are loaded once.
class WebSubtitles {
  WebSubtitles(this.source, {required this.state, required this.offset});

  final SubtitleSource source;
  final ValueNotifier<SubtitleState> state;

  /// What to add to the time of the current element to get the file's own
  /// timestamps, for a file that starts at the given one. Null if unknown.
  final Duration? Function(Duration containerStart) offset;

  /// The chosen track, also while it loads and after it failed.
  String? selected;

  ({web.HTMLElement host, web.HTMLVideoElement video})? _surface;
  Duration? _containerStart;
  _Renderer? _renderer;

  /// Ends the requests for the last [select].
  Completer<void> _abort = Completer();
  final _tracks = <String, ({String text, Duration containerStart})>{};
  List<Uint8List>? _fonts;

  /// For the small files that every video uses. The renderer has its own limits,
  /// and the server may need long for its answers.
  static const _limit = Duration(seconds: 15);

  Future<void> select(String? id) async {
    _abort.complete();
    final abort = _abort = Completer();
    selected = id;
    if (id == null) {
      _stop();
      state.value = SubtitleState.off;
      return;
    }
    state.value = SubtitleState.loading;
    try {
      final (module, _, _) = await (_loadModule(), _loadTrack(id, abort.future), _loadFonts(abort.future)).orFirstError;
      if (abort.isCompleted) return;
      final track = _tracks[id]!;
      _containerStart = track.containerStart;
      if (offset(track.containerStart) == null) {
        _stop();
        state.value = SubtitleState.unknownClock;
        return;
      }
      if (_renderer case final renderer?) return renderer.setTrack(track.text);
      final renderer = await _Module(module)
          .create(
            track.text.toJS,
            [for (final font in _fonts!) font.toJS].toJS,
            source.codedSize?.width.toInt() ?? 0,
            source.codedSize?.height.toInt() ?? 0,
            (() {
              if (selected != null) state.value = SubtitleState.shown;
            }).toJS,
            ((JSString error) => _failed(error.toDart)).toJS,
          )
          .toDart
          .timeout(_limit);
      if (abort.isCompleted) return renderer.close();
      _renderer = renderer;
      _attach();
    } catch (error) {
      if (!abort.isCompleted) _failed('${error.runtimeType}');
    }
  }

  /// Firefox remembers that a script could not be loaded. The fragment makes the
  /// next attempt another script to it, and the server does not see it.
  static int _attempt = 0;
  static Future<JSObject> _loadModule() async {
    final script = Uri.base.resolve('subtitles/subtitles.js#$_attempt');
    try {
      return await importModule('$script'.toJS).toDart.timeout(_limit);
    } catch (_) {
      _attempt++;
      rethrow;
    }
  }

  Future<void> _loadTrack(String id, Future<void> abort) async => _tracks[id] ??= await source.track(id, abort: abort);
  Future<void> _loadFonts(Future<void> abort) async => _fonts ??= await source.fonts(abort: abort);

  void _failed(String error) {
    debugPrint('Subtitles stopped: $error');
    _stop();
    state.value = SubtitleState.failed;
  }

  /// Follows the file to another element.
  void surface(web.HTMLElement host, web.HTMLVideoElement video) {
    _surface = (host: host, video: video);
    _attach();
  }

  void _attach() {
    final surface = _surface;
    if (_renderer == null || surface == null) return;
    _renderer!.attach(surface.host, surface.video, offset(_containerStart!)!.inMicroseconds / 1e6);
  }

  void _stop() {
    _renderer?.close();
    _renderer = null;
  }

  void close() {
    _abort.complete();
    selected = null;
    _stop();
    state.value = SubtitleState.off;
  }
}

extension<A, B, C> on (Future<A>, Future<B>, Future<C>) {
  /// Unlike `wait`, does not let one that takes long hide the failure of another.
  Future<(A, B, C)> get orFirstError async {
    await Future.wait<Object?>([$1, $2, $3], eagerError: true);
    return (await $1, await $2, await $3);
  }
}
