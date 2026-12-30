import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../../api/api.dart';
import '../player_controller.dart';
import 'message.dart';

class ChatPanel extends StatefulWidget {
  const ChatPanel({super.key, required this.api, required this.fileId, required this.controller, required this.active});

  final Api api;
  final String fileId;
  final PlayerController controller;
  final bool active;

  @override
  State<ChatPanel> createState() => _ChatPanelState();
}

class _ChatPanelState extends State<ChatPanel> {
  final _scroll = ScrollController();
  final _scrollKey = PageStorageKey(Object());
  late final StreamSubscription<Duration> _positions;
  Timer? _tick, _retry;
  bool _following = true;
  bool _scrubbed = false;
  bool _failed = false;
  int _pageRetries = 0;
  Completer<void>? _request;
  int _from = 0, _to = 0, _pendingEnd = 0;
  final _rows = <Map<String, dynamic>>[];
  int _visible = 0;

  final _images = <String, Future<Uint8List>>{};
  final _queued = <String, Completer<Uint8List>>{};
  final _loading = <String, Completer<void>>{};

  Future<Uint8List> _image(String path) {
    final cached = _images.remove(path);
    if (cached != null) return _images[path] = cached;
    final result = Completer<Uint8List>();
    _images[path] = result.future;
    _queued[path] = result;
    _pumpImages();
    return result.future;
  }

  void _pumpImages() {
    while (_loading.length < 4 && _queued.isNotEmpty) {
      final path = _queued.keys.first;
      final result = _queued.remove(path)!;
      final abort = _loading[path] = Completer<void>();
      result.complete(
        widget.api.chatImage(path, abort.future).whenComplete(() {
          if (abort.isCompleted) return;
          _loading.remove(path);
          if (_images.length - _loading.length - _queued.length > 100) {
            final oldest = _images.keys.where((key) => !_loading.containsKey(key) && !_queued.containsKey(key)).first;
            _images.remove(oldest);
          }
          _pumpImages();
        }),
      );
    }
  }

  void _cancelImages() {
    for (final entry in _loading.entries) {
      _images.remove(entry.key);
      entry.value.complete();
    }
    _loading.clear();
    for (final entry in _queued.entries) {
      _images.remove(entry.key);
      entry.value.completeError(StateError('Chat moved'));
    }
    _queued.clear();
  }

  @override
  void initState() {
    super.initState();
    _positions = widget.controller.engine.positionStream.listen((_) {
      if (widget.active && _following && !_failed) {
        _tick ??= Timer(const Duration(milliseconds: 250), () {
          _tick = null;
          _update();
        });
      }
    });
    widget.controller.seekTarget.addListener(_seek);
    _update();
  }

  void _seek() {
    if (!widget.active) return;
    if (widget.controller.scrubbing) {
      if (!_scrubbed) _cancel();
      _scrubbed = true;
      return;
    }
    // The final drag point may equal the release point. In that case the
    // notifier next fires only when the engine clears the target.
    if (_scrubbed || widget.controller.seekTarget.value != null) {
      _scrubbed = false;
      _resume();
    } else {
      _update();
    }
  }

  void _resume() {
    if (_retry != null || _failed) _cancel();
    _pageRetries = 0;
    if (_scroll.hasClients) _scroll.jumpTo(0);
    setState(() {
      _following = true;
      _failed = false;
    });
    _update();
  }

  void _cancel() {
    _retry?.cancel();
    _retry = null;
    _request?.complete();
    _request = null;
    _pendingEnd = _to;
  }

  void _stop() {
    _cancel();
    _tick?.cancel();
    _tick = null;
    _cancelImages();
    _images.clear();
  }

  @override
  void didUpdateWidget(ChatPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.active == widget.active) return;
    if (widget.active) {
      _failed = false;
      _pageRetries = 0;
      _update();
    } else {
      _stop();
    }
  }

  @override
  void dispose() {
    _stop();
    widget.controller.seekTarget.removeListener(_seek);
    unawaited(_positions.cancel());
    _scroll.dispose();
    super.dispose();
  }

  void _update({bool retry = false}) {
    if (!widget.active || !_following || (_failed && !retry) || widget.controller.scrubbing) return;
    final local = widget.controller.localPosition;
    final part = widget.controller.activePart;
    if (part != null && (local.isNegative || local.inMilliseconds >= part.durationMs)) return;
    final now = max(0, local.inMilliseconds);
    if (now < _from || now >= _pendingEnd) {
      _cancel();
      _cancelImages();
      _from = _to = max(0, now - 30000);
      _rows.clear();
      if (_visible != 0) setState(() => _visible = 0);
    }
    // Binary search also handles backward jumps inside the retained pages.
    var low = 0, high = _rows.length;
    while (low < high) {
      final mid = (low + high) ~/ 2;
      if ((_rows[mid]['positionMs'] as int) <= now) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    if (low != _visible) setState(() => _visible = low);
    if (_request == null && _retry == null && now + 15000 >= _to) unawaited(_load());
  }

  Future<void> _load() async {
    final request = _request = Completer<void>();
    final end = _pendingEnd = _to + 60000;
    try {
      // Stop the deadline on cancellation even if the transport ignores abort.
      final page = await Future.any<List<Map<String, dynamic>>?>([
        widget.api.chatMessages(widget.fileId, _to, end, request.future),
        request.future.then((_) => null),
      ]).timeout(const Duration(seconds: 15));
      if (page == null || request.isCompleted) return;
      _request = null;
      _pageRetries = 0;
      if (_failed) setState(() => _failed = false);
      _to = end;
      // Two pages leave at least 45 seconds behind playback at prefetch time.
      if (_to - _from > 120000) {
        _from += 60000;
        _rows.removeWhere((m) => (m['positionMs'] as int) < _from);
        setState(() => _visible = 0);
      }
      _rows.addAll(page);
      _update();
    } catch (error) {
      if (request.isCompleted) return;
      if (error is TimeoutException) request.complete();
      debugPrint('Chat range failed: ${error.runtimeType}');
      _request = null;
      if (_visible == 0) {
        setState(() => _failed = true);
        // Keep manual retry available even during an automatic attempt.
        if (_pageRetries >= 3) return;
        _pageRetries++;
      }
      // Keep showing the previous page when prefetch fails. Retry at the
      // current playback position, which may have moved beyond the gap.
      _retry = Timer(const Duration(seconds: 10), () {
        _retry = null;
        _update(retry: true);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.active) return const SizedBox.shrink();
    if (_failed) {
      return Center(
        child: TextButton(onPressed: _resume, child: const Text('Try again')),
      );
    }
    return Stack(
      fit: StackFit.expand,
      children: [
        NotificationListener<ScrollUpdateNotification>(
          onNotification: (event) {
            if (_following && event.metrics.pixels > 0) {
              _cancel();
              setState(() => _following = false);
            }
            return false;
          },
          child: ListView.builder(
            key: _scrollKey,
            controller: _scroll,
            reverse: true,
            padding: const EdgeInsets.symmetric(vertical: 10),
            itemCount: _visible,
            // Reverse indices shift every time a batch arrives. Move existing
            // image widgets with their messages so decoded frames stay visible.
            findChildIndexCallback: (key) {
              final i = _rows.lastIndexOf((key as ObjectKey).value as Map<String, dynamic>, _visible - 1);
              return i < 0 ? null : _visible - 1 - i;
            },
            itemBuilder: (_, i) {
              final message = _rows[_visible - 1 - i];
              return ChatMessage(key: ObjectKey(message), message: message, image: _image);
            },
          ),
        ),
        if (!_following)
          Align(
            alignment: Alignment.bottomCenter,
            child: Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: FilledButton.icon(
                onPressed: _resume,
                icon: const Icon(Icons.arrow_downward),
                label: const Text('Back to now'),
              ),
            ),
          ),
      ],
    );
  }
}
