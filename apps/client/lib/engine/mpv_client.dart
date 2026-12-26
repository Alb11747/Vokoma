import 'dart:async';
import 'dart:convert';
import 'dart:ffi';

import 'package:flutter/foundation.dart';
import 'package:media_kit/ffi/ffi.dart';
import 'package:media_kit/generated/libmpv/bindings.dart';
// ignore: implementation_imports
import 'package:media_kit/src/player/native/core/execmem_restriction.dart';

/// Access to mpv's properties that never waits for mpv.
///
/// media_kit's own `setProperty` and `getProperty` block the calling thread,
/// which is the one of the user interface, until mpv's core has done the work.
/// Its `observeProperty` does the same whenever the property changes. That can
/// take seconds, and Android then says that the app isn't responding. The known
/// case: the libmpv for Android, while paused, sets `sid` by trying again and
/// again (`reinit_sub`) until the network has brought the subtitles. mpv 0.42
/// stops that after 50 ms.
///
/// This is a second client of the same mpv, with an event queue of its own.
/// All clients share one queue of requests, so requests from here and commands
/// from media_kit run in the order in which they were sent.
class MpvClient {
  /// [player] must stay valid until [close] has completed. [onError] gets the
  /// name of every property that mpv did not take.
  MpvClient(
    this._mpv,
    Pointer<mpv_handle> player, {
    required this.onError,
    required this.onSeeking,
    required this.onFailed,
  }) : _handle = _mpv.mpv_create_client(player, nullptr) {
    if (_handle == nullptr) throw StateError('mpv has no room for another client');
    if (isExecmemRestricted) {
      // Some hardened systems do not allow the callback; media_kit has the
      // same exception.
      _timer = Timer.periodic(const Duration(milliseconds: 20), (_) => _readEvents());
    } else {
      final wakeup = _wakeup = NativeCallable<Void Function(Pointer<Void>)>.listener(
        (Pointer<Void> _) => _readEvents(),
      );
      _mpv.mpv_set_wakeup_callback(_handle, wakeup.nativeFunction, nullptr);
    }
  }

  final MPV _mpv;
  final Pointer<mpv_handle> _handle;
  final void Function(String property) onError;

  /// True from the start of a file or a seek until its first frame is shown.
  /// It comes in order with the values of [observe]: a position that a seek
  /// reports early never arrives before the true.
  final void Function(bool seeking) onSeeking;

  /// A file could not be loaded or has nothing that can be played. [entry] is
  /// its `playlist/N/id`; it need not be the file that is open now. [error] is
  /// one of `mpv_error`.
  final void Function(int entry, int error) onFailed;

  NativeCallable<Void Function(Pointer<Void>)>? _wakeup;
  Timer? _timer;
  int _lastId = 0;
  final _requests = <int, Completer<({int error, String? value})>>{};
  final _observers = <int, void Function(String? value)>{};
  bool _closing = false;
  bool _closed = false;

  /// Completes once mpv has set the property.
  Future<void> set(String property, String value) async {
    final data = value.toNativeUtf8();
    final pointer = calloc<Pointer<Utf8>>()..value = data;
    final ({int error, String? value}) reply;
    try {
      // mpv copies the value before the call returns.
      reply = await _request(
        property,
        (id, name) => _mpv.mpv_set_property_async(_handle, id, name, mpv_format.MPV_FORMAT_STRING, pointer.cast()),
      );
    } finally {
      calloc.free(pointer);
      calloc.free(data);
    }
    if (reply.error < 0) _fail(property, reply.error);
  }

  /// The value now, or '' if mpv has none.
  Future<String> get(String property) async {
    final reply = await _request(
      property,
      (id, name) => _mpv.mpv_get_property_async(_handle, id, name, mpv_format.MPV_FORMAT_STRING),
    );
    return reply.value ?? '';
  }

  /// Runs a command. False if mpv refuses it; some, like `seek`, are only
  /// queued by then.
  Future<bool> command(List<String> args) async {
    final texts = [for (final arg in args) arg.toNativeUtf8()];
    final list = calloc<Pointer<Utf8>>(texts.length + 1);
    for (final (i, text) in texts.indexed) {
      list[i] = text;
    }
    try {
      // mpv copies the arguments before the call returns.
      final reply = await _request(args.first, (id, _) => _mpv.mpv_command_async(_handle, id, list.cast()));
      if (reply.error < 0) debugPrint('mpv did not run ${args.first}: ${_describe(reply.error)}');
      return reply.error >= 0;
    } finally {
      texts.forEach(calloc.free);
      calloc.free(list);
    }
  }

  /// Calls [listener] with the value now and after every change; null means
  /// that mpv has none.
  void observe(String property, void Function(String? value) listener) =>
      _observe(property, mpv_format.MPV_FORMAT_STRING, listener);

  /// Like [observe], but also when the value was replaced by an equal one: mpv
  /// compares values, so [observe] can miss that a file was opened again.
  void observeEvery(String property, void Function(String value) listener) =>
      _observe(property, mpv_format.MPV_FORMAT_NONE, (_) async {
        if (!_closing) listener(await get(property));
      });

  void _observe(String property, int format, void Function(String? value) listener) {
    _checkOpen();
    final id = ++_lastId;
    _observers[id] = listener;
    final error = _named(property, (name) => _mpv.mpv_observe_property(_handle, id, name, format));
    if (error < 0) _fail(property, error);
  }

  /// Waits for the answers that are still missing, because mpv would do that
  /// while blocking.
  Future<void> close() async {
    if (_closing) return;
    _closing = true;
    await Future.wait([for (final r in _requests.values) r.future]);
    _closed = true;
    _timer?.cancel();
    _mpv
      ..mpv_set_wakeup_callback(_handle, nullptr, nullptr)
      ..mpv_destroy(_handle);
    _wakeup?.close();
  }

  Future<({int error, String? value})> _request(String property, int Function(int id, Pointer<Int8> name) send) {
    _checkOpen();
    final id = ++_lastId;
    final request = _requests[id] = Completer();
    final error = _named(property, (name) => send(id, name));
    if (error < 0) _requests.remove(id)!.complete((error: error, value: null));
    return request.future;
  }

  int _named(String property, int Function(Pointer<Int8> name) call) {
    final name = property.toNativeUtf8();
    try {
      return call(name.cast());
    } finally {
      calloc.free(name);
    }
  }

  void _checkOpen() {
    if (_closing) throw StateError('The player is closed');
  }

  String _describe(int error) => _mpv.mpv_error_string(error).cast<Utf8>().toDartString();

  void _fail(String property, int error) {
    debugPrint('mpv did not take $property: ${_describe(error)}');
    onError(property);
  }

  void _readEvents() {
    while (!_closed) {
      final event = _mpv.mpv_wait_event(_handle, 0).ref;
      final id = event.reply_userdata;
      switch (event.event_id) {
        case mpv_event_id.MPV_EVENT_NONE:
          return;
        case mpv_event_id.MPV_EVENT_START_FILE || mpv_event_id.MPV_EVENT_SEEK:
          scheduleMicrotask(() => onSeeking(true));
        case mpv_event_id.MPV_EVENT_PLAYBACK_RESTART:
          scheduleMicrotask(() => onSeeking(false));
        case mpv_event_id.MPV_EVENT_END_FILE:
          final mpv_event_end_file(:reason, :error, playlist_entry_id: entry) = event.data
              .cast<mpv_event_end_file>()
              .ref;
          scheduleMicrotask(() {
            onSeeking(false);
            if (reason == mpv_end_file_reason.MPV_END_FILE_REASON_ERROR) onFailed(entry, error);
          });
        case mpv_event_id.MPV_EVENT_SET_PROPERTY_REPLY || mpv_event_id.MPV_EVENT_COMMAND_REPLY:
          _requests.remove(id)?.complete((error: event.error, value: null));
        case mpv_event_id.MPV_EVENT_GET_PROPERTY_REPLY:
          final value = event.error < 0 ? null : _string(event.data.cast<mpv_event_property>().ref);
          _requests.remove(id)?.complete((error: event.error, value: value));
        case mpv_event_id.MPV_EVENT_PROPERTY_CHANGE:
          final value = _string(event.data.cast<mpv_event_property>().ref);
          final listener = _observers[id];
          // An error in one listener must not lose the events after it.
          if (listener != null) scheduleMicrotask(() => listener(value));
      }
    }
  }

  static String? _string(mpv_event_property property) {
    if (property.format != mpv_format.MPV_FORMAT_STRING) return null;
    final text = property.data.cast<Pointer<Utf8>>().value;
    // Titles come from the file and need not be valid.
    return utf8.decode(text.cast<Uint8>().asTypedList(text.length), allowMalformed: true);
  }
}
