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
  Timer? _tick;
  bool _following = true;
  bool _scrubbed = false;
  bool _failed = false;
  Completer<void>? _request;
  int _from = 0, _to = 0, _pendingEnd = 0;
  final _rows = <Map<String, dynamic>>[];
  int _visible = 0;

  final _images = <String, Future<Uint8List>>{};
  final _loading = <Completer<void>>{};

  Future<Uint8List> _image(String path) {
    final cached = _images.remove(path);
    if (cached != null) return _images[path] = cached;
    if (_images.length >= 100) _images.remove(_images.keys.first);
    final abort = Completer<void>();
    _loading.add(abort);
    return _images[path] = widget.api.chatImage(path, abort.future).whenComplete(() => _loading.remove(abort));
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
    if (_scroll.hasClients) _scroll.jumpTo(0);
    setState(() {
      _following = true;
      _failed = false;
    });
    _update(jump: true);
  }

  void _cancel() {
    _request?.complete();
    _request = null;
    _pendingEnd = _to;
  }

  void _stop() {
    _cancel();
    _tick?.cancel();
    _tick = null;
    for (final abort in _loading) {
      abort.complete();
    }
    _loading.clear();
    _images.clear();
  }

  @override
  void didUpdateWidget(ChatPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.active == widget.active) return;
    if (widget.active) {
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

  void _update({bool jump = false}) {
    if (!widget.active || !_following || _failed || widget.controller.scrubbing) return;
    final now = max(0, widget.controller.position.inMilliseconds);
    if (now < _from || now >= _pendingEnd || (jump && _from > 0 && now - _from < 30000)) {
      _cancel();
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
    if (_request == null && now + 15000 >= _to) unawaited(_load());
  }

  Future<void> _load() async {
    final request = _request = Completer<void>();
    final end = _pendingEnd = _to + 60000;
    try {
      final page = await widget.api.chatMessages(widget.fileId, _to, end, request.future);
      if (request.isCompleted) return;
      _request = null;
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
      debugPrint('Chat range failed: ${error.runtimeType}');
      _cancel();
      setState(() => _failed = true);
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
            itemBuilder: (_, i) => ChatMessage(message: _rows[_visible - 1 - i], image: _image),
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
