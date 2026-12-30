import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vokoma/api/library.dart';
import 'package:vokoma/api/sync_api.dart';
import 'package:vokoma/features/web/web_watch.dart';
import 'package:vokoma/sync/native_watch_store.dart';
import 'package:vokoma/sync/sync_client.dart';
import 'package:vokoma/sync/watch_state.dart';

class _Offline implements SyncApi {
  int requests = 0;

  @override
  Future<Map<String, dynamic>> sync(Map<String, Object?> Function() body, {required Duration timeout}) async {
    requests++;
    throw StateError('offline');
  }
}

class _Hanging implements SyncApi {
  @override
  Future<Map<String, dynamic>> sync(Map<String, Object?> Function() body, {required Duration timeout}) =>
      Completer<Map<String, dynamic>>().future;
}

void main() {
  test('a failed final sync warns even when the sendable batch is empty', () async {
    final store = NativeWatchStore.inMemory();
    final watch = SyncedWebWatch(SyncClient(_Offline(), store), flush: () async {}, release: () async => store.close());
    addTearDown(watch.close);
    expect(watch.mayHaveUnsentChanges, isFalse);
    await watch.beforeSignOut();
    expect(store.hasLocalEdits, isFalse);
    expect(watch.mayHaveUnsentChanges, isTrue);
  });

  test('provisional edits survive failed sync and warn before changing sessions', () async {
    final store = NativeWatchStore.inMemory();
    final marks = <String?>[];
    final watch = SyncedWebWatch(
      SyncClient(_Offline(), store),
      flush: () async {},
      release: () async => store.close(),
      markHistory: marks.add,
    );
    store.saveProgress('file:unresolved', position: const Duration(seconds: 30), duration: const Duration(minutes: 5));
    expect(store.unsent().ids, isEmpty);
    await watch.beforeSignOut();
    expect(watch.mayHaveUnsentChanges, isTrue);
    await watch.close();
    expect(marks.last, 'pending');
  });

  test('the library reads history without changing or sending it', () async {
    final store = NativeWatchStore.inMemory();
    final api = _Offline();
    final marks = <String?>[];
    final watch = SyncedWebWatch(
      SyncClient(api, store),
      flush: () async {},
      release: () async => store.close(),
      markHistory: marks.add,
    );
    const place = MediaPlace('r', 'Show', kind: 'anime');
    store
      ..remember('item', const FileEntry('Episode 4.mkv', fileId: 'f', itemId: 'item', sizeBytes: 1), place)
      ..saveProgress('item', position: const Duration(seconds: 547), duration: const Duration(minutes: 24));
    await pumpEventQueue();
    marks.clear();
    await watch.ready;
    expect(watch.recent().single.resumeAt, const Duration(seconds: 547));
    expect(watch.folder(place).keys, ['item']);
    expect(watch.folder(const MediaPlace('r', 'Other')), isEmpty);
    await pumpEventQueue();
    expect(marks, isEmpty);
    expect(api.requests, 0);

    // The library can still be on screen while the database closes.
    await watch.close();
    expect(watch.recent(), isEmpty);
    expect(watch.folder(place), isEmpty);
    expect(watch.warning.value, isNull);
  });

  test('a first sync that never ends holds the library up for two seconds', () {
    fakeAsync((async) {
      final store = NativeWatchStore.inMemory();
      final watch = SyncedWebWatch(
        SyncClient(_Hanging(), store),
        flush: () async {},
        release: () async => store.close(),
      );
      watch.active(true);
      var ready = false;
      unawaited(watch.ready.then((_) => ready = true));
      async.elapse(const Duration(milliseconds: 1900));
      expect(ready, isFalse);
      async.elapse(const Duration(milliseconds: 200));
      expect(ready, isTrue);
      unawaited(watch.close());
      async.flushMicrotasks();
    });
  });

  for (final closing in [false, true]) {
    test('a failed flush discards queued changes and releases once (already closing: $closing)', () async {
      final store = NativeWatchStore.inMemory();
      final api = _Offline();
      final started = Completer<void>();
      final transaction = Completer<void>();
      final released = Completer<void>();
      var flushes = 0;
      final marks = <String?>[];
      final watch = SyncedWebWatch(
        SyncClient(api, store),
        markHistory: marks.add,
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
      expect(marks.last, 'unknown');
      expect(api.requests, 0);
      expect(flushes, 1);
    });
  }
}
