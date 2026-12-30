import 'dart:async';

import 'package:flutter/material.dart';

import '../../api/api.dart';
import '../player/player_controller.dart';
import 'downloads.dart';

typedef _Notice = ({String text, bool failed});

/// Owned by the player. An Android command can finish between two offers,
/// when neither part has a mounted listener. Only confirmed feedback travels
/// with the player. Automatic notices belong to the part that requested them.
class ScopeFeedback extends ChangeNotifier {
  final _pending = <_Notice>[];
  bool _closed = false;

  @override
  void dispose() {
    _closed = true;
    _pending.clear();
    super.dispose();
  }

  void _add(_Notice notice) {
    if (_closed) return;
    _pending.add(notice);
    notifyListeners();
  }
}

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
    required this.feedback,
    required this.eligible,
    this.listing,
    this.onDownloads,
  });

  final Api api;
  final Downloads downloads;
  final String itemId;
  final PlayerController controller;
  final ScopeFeedback feedback;

  /// False in picture-in-picture, where the network may not be used, and while
  /// the player recovers from a lost connection. Nothing is looked up or shown
  /// then. Asked again after every wait, because a rebuild can come later.
  final bool Function() eligible;

  /// Shows the downloads, to fix what kept them from being queued. A message
  /// can call it after the player and this widget are gone.
  final VoidCallback? onDownloads;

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

  /// Whether the user has just agreed and must hear what went wrong. Otherwise
  /// a full budget would be reported with every video.
  bool _confirmed = false;

  /// Kept until it may be shown.
  _Notice? _notice;
  late final ScopeFeedback _feedback;

  void _feedbackChanged() => setState(() {});

  @override
  void initState() {
    super.initState();
    _feedback = widget.feedback..addListener(_feedbackChanged);
    _positions = widget.controller.engine.positionStream.listen(_onPosition);
  }

  @override
  void dispose() {
    _feedback.removeListener(_feedbackChanged);
    unawaited(_positions.cancel());
    super.dispose();
  }

  /// Not under a menu or dialog, nor while the player closes.
  bool get _eligible => mounted && widget.eligible() && (ModalRoute.of(context)?.isCurrent ?? true);

  /// Looks up again after more playback, once that is allowed again.
  void _retryLater() {
    _asked = false;
    _last = null;
    _played = Duration.zero;
  }

  void _onPosition(Duration position) {
    if (_asked) return;
    final controller = widget.controller;
    if (!_eligible ||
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
      if (!_eligible) return _retryLater();
      switch (widget.downloads.consent(scope)) {
        case true:
          await _prefetch(scope);
        case false:
          break;
        case null:
          setState(() => _scope = scope);
      }
    } catch (error) {
      _failed(error);
    }
  }

  Future<void> _answer(DownloadScope scope, bool answer) async {
    if (!_eligible) return;
    setState(() => _scope = null);
    _confirmed = answer;
    try {
      widget.downloads.setConsent(scope, answer);
      if (answer) await _prefetch(scope);
    } catch (error) {
      _failed(error);
    }
  }

  /// Not worth a message unless the user has just asked for the downloads.
  void _failed(Object error) {
    debugPrint('Could not queue the next downloads: ${error.runtimeType}');
    if (_confirmed) {
      _feedback._add((text: 'Could not queue the next videos. The next one you play tries again.', failed: true));
    }
    _confirmed = false;
  }

  Future<void> _prefetch(DownloadScope scope) async {
    final confirmed = _confirmed;
    final feedback = _feedback;
    final result = await widget.downloads.prefetchScope(
      widget.api,
      widget.itemId,
      scope,
      listing: widget.listing,
      eligible: () => _eligible,
    );
    if (result == null) {
      if (mounted) _retryLater();
      return;
    }
    // After dispatch the answer belongs to this command. A new part may
    // already own the controls, so never read widget or context here.
    final (:deferred, :error) = result;
    final failed = confirmed && error != null;
    if (mounted) _confirmed = false;
    final text = [
      if (failed) error,
      if (deferred == 1)
        '1 stream was not queued, because no smaller copy is available.'
      else if (deferred > 1)
        '$deferred streams were not queued, because no smaller copies are available.',
    ].join('\n');
    if (text.isEmpty) return;
    final notice = (text: text, failed: failed);
    if (confirmed) {
      feedback._add(notice);
    } else if (mounted) {
      setState(() => _notice = notice);
    }
  }

  void _showNotice(Duration _) {
    if (!_eligible) return;
    final confirmed = _feedback._pending.isNotEmpty;
    final notice = confirmed ? _feedback._pending.removeAt(0) : _notice;
    if (notice == null) return;
    if (!confirmed) _notice = null;
    if (_feedback._pending.isNotEmpty || _notice != null) setState(() {});
    final show = widget.onDownloads;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(notice.text),
        // With an action it would otherwise stay until it is used.
        persist: false,
        action: notice.failed && show != null ? SnackBarAction(label: 'Downloads', onPressed: show) : null,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final mayShow = _eligible;
    if (mayShow && (_notice != null || _feedback._pending.isNotEmpty)) {
      WidgetsBinding.instance.addPostFrameCallback(_showNotice);
    }
    final scope = _scope;
    if (!mayShow || scope == null) return const SizedBox.shrink();
    return ScopeQuestion(label: scope.label, onAnswer: (answer) => _answer(scope, answer));
  }
}

class ScopeQuestion extends StatelessWidget {
  const ScopeQuestion({super.key, required this.label, required this.onAnswer});

  final String label;
  final ValueChanged<bool> onAnswer;

  @override
  Widget build(BuildContext context) => SafeArea(
    child: Align(
      alignment: Alignment.topCenter,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Material(
            color: Colors.black87,
            borderRadius: BorderRadius.circular(12),
            // Large text can need more room than the video has beside the chat.
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(16, 12, 8, 4),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Download the next videos of $label?',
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
                        TextButton(onPressed: () => onAnswer(false), child: const Text('No')),
                        TextButton(onPressed: () => onAnswer(true), child: const Text('Download')),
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
