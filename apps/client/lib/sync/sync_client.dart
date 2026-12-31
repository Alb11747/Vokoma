import 'dart:async';

import 'package:flutter/foundation.dart';

import '../api/response.dart';
import '../api/sync_api.dart';
import 'watch_store.dart';

typedef SyncedPosition = ({String itemId, int at, int ms, String? deviceId});

enum SyncResult {
  ok,

  /// The server is older than the sync endpoint. Changes wait.
  unsupported,

  /// No connection or an error. Changes wait.
  failed,
}

/// Exchanges the [store] with the server. Decides nothing about when, except
/// that a failed attempt with unsent changes is repeated while the app is
/// open.
class SyncClient {
  SyncClient(this._api, this.store);

  /// Long enough for a page on a slow phone connection, short enough that a
  /// dead connection does not hold up the next attempt.
  static const timeout = Duration(seconds: 30);
  static const firstRetry = Duration(seconds: 30);
  static const lastRetry = Duration(minutes: 5);

  final SyncApi _api;
  final WatchStore store;

  /// The result of the last attempt, null before the first.
  final result = ValueNotifier<SyncResult?>(null);

  // Only live players need attribution. Older servers omit the device.
  final _positions = StreamController<SyncedPosition>.broadcast(sync: true);
  Stream<SyncedPosition> get positions => _positions.stream;

  Future<SyncResult>? _running;
  bool _again = false;
  bool _closed = false;
  bool _active = true;
  Timer? _retry;
  Duration _retryAfter = firstRetry;

  /// Sends all changes and fetches everything new. A call while a request runs
  /// adds another round, because that request does not have the newest changes.
  Future<SyncResult> sync() {
    if (_closed) return Future.value(SyncResult.failed);
    if (_running case final running?) {
      _again = true;
      return running;
    }
    _retry?.cancel();
    return _running = _run().whenComplete(() => _running = null);
  }

  /// The outcome of the running attempt, or else of the last one.
  Future<SyncResult?> get settled async => _running == null ? result.value : await _running;

  /// Whether the app is in front. In the background nothing is repeated.
  set active(bool value) {
    _active = value;
    if (value) {
      _retryAfter = firstRetry;
      unawaited(sync());
    } else {
      _retry?.cancel();
    }
  }

  /// After signing out. An answer still on its way is dropped.
  void close() {
    _closed = true;
    unawaited(_positions.close());
    _retry?.cancel();
  }

  Future<SyncResult> _run() async {
    var outcome = SyncResult.ok;
    try {
      do {
        _again = false;
        await _round();
      } while (_again && !_closed);
      _retryAfter = firstRetry;
    } catch (error) {
      outcome = error is ApiException && error.statusCode == 404 ? SyncResult.unsupported : SyncResult.failed;
      debugPrint('Sync failed: ${error is ApiException ? error.code : error.runtimeType}');
      if (outcome == SyncResult.failed && _active && !_closed && store.hasUnsent) {
        _retry = Timer(_retryAfter, () => unawaited(sync()));
        _retryAfter = _retryAfter * 2 > lastRetry ? lastRetry : _retryAfter * 2;
      }
    }
    if (!_closed) result.value = outcome;
    return outcome;
  }

  Future<void> _round() async {
    while (!_closed) {
      final batch = store.unsent();
      final since = store.cursor;
      late int deviceTime;
      final answer = await _api.sync(() {
        // Read for each attempt, or old changes would look new to the server.
        deviceTime = store.now();
        return {
          'since': since,
          'titleRevision': store.titleRevision,
          'deviceTime': deviceTime,
          'changes': batch.changes,
        };
      }, timeout: timeout);
      if (_closed) return;
      final moved = store.apply(
        answer,
        sent: batch.ids,
        // From the time of sending, like the server. With the time of the
        // answer, a change made right after this could look older than one
        // that was in it.
        clockOffset: (answer['serverTime'] as num).round() - deviceTime,
      );
      if (_positions.hasListener) {
        for (final item in answer['items'] as List) {
          if (item['position'] case final Map position) {
            _positions.add((
              itemId: item['itemId'] as String,
              ms: (position['positionMs'] as num).round(),
              at: (position['at'] as num).round(),
              deviceId: position['deviceId'] as String?,
            ));
          }
        }
      }
      if (answer['more'] != true && !batch.more && !moved) return;
    }
  }
}
