import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';

import '../../../api/api.dart';
import '../auto_speed.dart';
import '../player_controller.dart';
import '../player_settings.dart';
import 'chat_panel.dart';
import 'heatmap.dart';

/// Keep the picture in the same slot even when chat disappears or moves.
class ChatLayout extends StatefulWidget {
  const ChatLayout({
    super.key,
    required this.api,
    required this.fileId,
    required this.controller,
    required this.settings,
    required this.enabled,
    required this.pip,
    required this.video,
    this.desktop = false,
    this.overlay,
    this.onSpikes,
  });

  final Widget? overlay;

  /// Gets the bursts of chat once the chat is ready. An older server does not
  /// send them.
  final ValueChanged<List<SpeedWindow>>? onSpikes;
  final Api api;
  final String fileId;
  final PlayerController controller;
  final PlayerSettings settings;
  final bool enabled;
  final bool pip;
  final bool desktop;
  final Widget Function(Widget? button, List<double> heatmap) video;

  @override
  State<ChatLayout> createState() => _ChatLayoutState();
}

class _ChatLayoutState extends State<ChatLayout> {
  String _state = 'none';
  List<double> _heatmap = const [];
  Timer? _poll;
  Completer<void>? _request;
  int _delay = 2;

  @override
  void initState() {
    super.initState();
    if (widget.enabled) unawaited(_ask());
  }

  @override
  void didUpdateWidget(ChatLayout oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.enabled != oldWidget.enabled || widget.fileId != oldWidget.fileId) {
      _stop();
      _state = 'none';
      _heatmap = const [];
      _delay = 2;
      if (widget.enabled) unawaited(_ask());
    }
  }

  void _stop() {
    _poll?.cancel();
    _request?.complete();
    _request = null;
  }

  @override
  void dispose() {
    _stop();
    super.dispose();
  }

  Future<void> _ask() async {
    _stop();
    final request = _request = Completer<void>();
    var retry = false;
    try {
      final status = await widget.api.chatStatus(widget.fileId, request.future);
      if (request.isCompleted) return;
      final counts = (status['heatmap'] as List).cast<int>();
      setState(() {
        _state = status['state'] as String;
        _heatmap = activity(counts);
      });
      if (_state == 'ready') {
        if (speedWindows(status['chatSpikes']) case final spikes?) widget.onSpikes?.call(spikes);
      }
    } catch (error) {
      if (request.isCompleted) return;
      debugPrint('Chat unavailable: ${error.runtimeType}');
      // Old servers lack this route. Any other failure may pass.
      if (error is ApiException && error.statusCode == 404) {
        setState(() => _state = 'none');
      } else {
        retry = true;
      }
    }
    if (_state == 'failed') {
      _poll = Timer(const Duration(minutes: 1), _ask);
    } else if (_state == 'preparing' || retry) {
      _poll = Timer(Duration(seconds: _delay), _ask);
      _delay = min(30, _delay * 2);
    }
  }

  @override
  Widget build(BuildContext context) {
    final orientation = MediaQuery.orientationOf(context);
    final portrait = orientation == Orientation.portrait;
    final available = !widget.pip && _state != 'none';
    final shown = available && widget.settings.showChat(orientation, desktop: widget.desktop);
    final button = available
        ? IconButton(
            tooltip: shown ? 'Hide chat' : 'Show chat',
            icon: Icon(shown ? Icons.chat_bubble : Icons.chat_bubble_outline, color: Colors.white),
            onPressed: () => setState(() {
              unawaited(widget.settings.setChat(orientation, !shown));
            }),
          )
        : null;
    return LayoutBuilder(
      builder: (context, constraints) {
        final size = constraints.biggest;
        final top = MediaQuery.paddingOf(context).top;
        final height = min(size.height * .65, max(210.0, size.width * 9 / 16) + top);
        // A third is right for a phone, and too much for a wide window.
        final width = max(size.width * 2 / 3, size.width - 400);
        return Stack(
          fit: StackFit.expand,
          children: [
            Positioned.fill(
              bottom: shown && portrait ? size.height - height : 0,
              right: shown && !portrait ? size.width - width : 0,
              child: MediaQuery.removePadding(
                context: context,
                removeBottom: shown && portrait,
                removeRight: shown && !portrait,
                child: Stack(
                  fit: StackFit.expand,
                  children: [widget.video(button, available ? _heatmap : const []), ?widget.overlay],
                ),
              ),
            ),
            if (_state != 'none')
              Positioned.fill(
                top: portrait ? height : 0,
                left: portrait ? 0 : width,
                child: Offstage(
                  offstage: !shown,
                  child: ColoredBox(
                    color: const Color(0xff16161c),
                    child: SafeArea(
                      top: !portrait,
                      left: portrait,
                      child: switch (_state) {
                        'ready' => ChatPanel(
                          key: ValueKey(widget.fileId),
                          api: widget.api,
                          fileId: widget.fileId,
                          controller: widget.controller,
                          active: shown,
                        ),
                        'preparing' => const Center(
                          child: Text('Preparing chat…', style: TextStyle(color: Colors.white70)),
                        ),
                        _ => const Center(
                          child: Text('Chat isn’t available yet.', style: TextStyle(color: Colors.white70)),
                        ),
                      },
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}
