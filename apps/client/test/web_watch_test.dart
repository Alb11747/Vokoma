import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:vokoma/api/sync_api.dart';
import 'package:vokoma/features/web/web_watch.dart';
import 'package:vokoma/sync/native_watch_store.dart';
import 'package:vokoma/sync/sync_client.dart';

class _Offline implements SyncApi {
  int requests = 0;

  @override
  Future<Map<String, dynamic>> sync(Map<String, Object?> Function() body, {required Duration timeout}) async {
    requests++;
    throw StateError('offline');
  }
}

void main() {
  for (final closing in [false, true]) {
    test('a failed flush discards queued changes and releases once (already closing: $closing)', () async {
      final store = NativeWatchStore.inMemory();
      final api = _Offline();
      final started = Completer<void>();
      final transaction = Completer<void>();
      final released = Completer<void>();
      var flushes = 0;
      final watch = SyncedWebWatch(
        SyncClient(api, store),
        flush: () {
          if (++flushes == 1) started.complete();
          return transaction.future;
        },
        release: () async {
          store.close();
          released.complete();
        },
      );
      addTearDown(watch.close);

      void save(int seconds) => store.saveProgress(
        'item',
        position: Duration(seconds: seconds),
        duration: const Duration(minutes: 10),
      );

      save(10);
      await started.future;
      save(20);
      watch.active(false);
      final logout = watch.beforeSignOut();
      if (closing) unawaited(watch.close());
      expect(flushes, 1);
      expect(released.isCompleted, isFalse);

      transaction.completeError(StateError('IndexedDB aborted the batch'));
      await logout;
      await released.future;
      await watch.close();
      watch.active(true);
      await watch.beforeSignOut();
      expect(watch.warning.value, isNotNull);
      expect(api.requests, 0);
      expect(flushes, 1);
    });
  }
}
