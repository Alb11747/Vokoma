import 'dart:async';

import 'package:flutter/material.dart';

import '../../api/api.dart';
import '../player/player_controller.dart';
import 'downloads.dart';

/// Asks once per series or channel whether its next videos may be downloaded,
/// and queues them where the user agreed before.
///
/// A card over the player and not a dialog, so playback, keys and touches go
/// on. It looks nothing up before the video has really played for a moment.
class ScopeOffer extends StatefulWidget {
  const ScopeOffer({
    super.key,
    required this.api,
    required this.downloads,
    required this.itemId,
    required this.controller,
    required this.enabled,
    this.listing,
  });

  final Api api;
  final Downloads downloads;
  final String itemId;
  final PlayerController controller;

  /// False in picture-in-picture, without a connection, and while the player
  /// recovers from a lost one. Nothing is looked up or shown then.
  final bool enabled;

  /// The folder listing that the video was opened from. It can tell the sizes
  /// of smaller copies without a request.
  final List<Json>? listing;

  /// How much must have been shown before playing counts as successful.
  static const minPlayed = Duration(seconds: 1);

  @override
  State<ScopeOffer> createState() => _ScopeOfferState();
}

class _ScopeOfferState extends State<ScopeOffer> {
  /// Positions further apart than this are a jump and not playback.
  static const _maxStep = Duration(seconds: 2);

  late final StreamSubscription<Duration> _positions;
  Duration? _last;
  Duration _played = Duration.zero;
  bool _asked = false;

  /// What the card asks about.
  DownloadScope? _scope;

  /// Kept until it may be shown.
  String? _notice;

  @override
  void initState() {
    super.initState();
    _positions = widget.controller.engine.positionStream.listen(_onPosition);
  }

  @override
  void dispose() {
    unawaited(_positions.cancel());
    super.dispose();
  }

  /// Not under a menu or dialog, nor while the player closes.
  bool get _mayShow => widget.enabled && (ModalRoute.of(context)?.isCurrent ?? true);

  void _onPosition(Duration position) {
    if (_asked) return;
    final controller = widget.controller;
    if (!_mayShow ||
        !controller.engine.playing ||
        controller.holding ||
        controller.scrubbing ||
        controller.seekTarget.value != null) {
      _last = null;
      return;
    }
    final step = position - (_last ?? position);
    _last = position;
    if (step > Duration.zero && step <= _maxStep) _played += step;
    if (_played < ScopeOffer.minPlayed) return;
    _asked = true;
    unawaited(_ask());
  }

  Future<void> _ask() async {
    try {
      final scope = await widget.downloads.downloadScope(widget.api, widget.itemId);
      if (!mounted || scope == null) return;
      switch (widget.downloads.consent(scope)) {
        case true:
          await _prefetch(scope);
        case false:
          break;
        case null:
          setState(() => _scope = scope);
      }
    } catch (error) {
      // The user asked for nothing yet. The next video tries again.
      debugPrint('Could not look up the next downloads: ${error.runtimeType}');
    }
  }

  Future<void> _answer(DownloadScope scope, bool answer) async {
    setState(() => _scope = null);
    try {
      widget.downloads.setConsent(scope, answer);
      if (answer) await _prefetch(scope);
    } catch (error) {
      debugPrint('Could not queue the next downloads: ${error.runtimeType}');
      _show('Could not queue downloads of ${scope.label}. Playing one of its videos tries again.');
    }
  }

  Future<void> _prefetch(DownloadScope scope) async {
    final deferred = await widget.downloads.prefetchScope(widget.api, widget.itemId, scope, listing: widget.listing);
    if (deferred == 0) return;
    _show(
      deferred == 1
          ? '1 stream was not queued, because no smaller copy is available.'
          : '$deferred streams were not queued, because no smaller copies are available.',
    );
  }

  void _show(String notice) {
    if (mounted) setState(() => _notice = notice);
  }

  void _showNotice(Duration _) {
    final notice = _notice;
    if (!mounted || notice == null || !_mayShow) return;
    _notice = null;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(notice)));
  }

  @override
  Widget build(BuildContext context) {
    final mayShow = _mayShow;
    if (mayShow && _notice != null) WidgetsBinding.instance.addPostFrameCallback(_showNotice);
    final scope = _scope;
    if (!mayShow || scope == null) return const SizedBox.shrink();
    return SafeArea(
      child: Align(
        alignment: Alignment.topCenter,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 56, 16, 0), // Below the title.
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: Material(
              color: Colors.black87,
              borderRadius: BorderRadius.circular(12),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 8, 4),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Download the next videos of ${scope.label}?',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: Colors.white),
                    ),
                    const Text(
                      'Only on Wi-Fi and within the storage budget.',
                      style: TextStyle(color: Colors.white70, fontSize: 12),
                    ),
                    Align(
                      alignment: Alignment.centerRight,
                      child: Wrap(
                        children: [
                          TextButton(onPressed: () => _answer(scope, false), child: const Text('No')),
                          TextButton(onPressed: () => _answer(scope, true), child: const Text('Download')),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The remembered answers, in the settings.
class ScopeConsentSettings extends StatelessWidget {
  const ScopeConsentSettings({super.key, required this.downloads});

  final Downloads downloads;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: downloads,
    builder: (context, _) {
      final scopes = downloads.rememberedScopes;
      return Column(
        children: [
          ListTile(
            title: const Text('Series and channels'),
            subtitle: Text(
              scopes.isEmpty
                  ? 'The app asks the first time you play a video of one.'
                  : 'Whether their next videos are downloaded on Wi-Fi when you play one. '
                        'Folders with auto-download are separate.',
            ),
          ),
          for (final scope in scopes)
            ListTile(
              title: Text(scope.label),
              subtitle: Text(scope.kind == 'stream' ? 'Channel' : 'Series'),
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Semantics(
                    label: 'Download the next videos of ${scope.label}',
                    child: Switch(
                      value: downloads.consent(scope) ?? false,
                      onChanged: (value) => downloads.setConsent(scope, value),
                    ),
                  ),
                  IconButton(
                    tooltip: 'Forget and ask again',
                    icon: const Icon(Icons.close),
                    onPressed: () => downloads.setConsent(scope, null),
                  ),
                ],
              ),
            ),
        ],
      );
    },
  );
}
