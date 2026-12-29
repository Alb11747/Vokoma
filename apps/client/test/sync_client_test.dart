import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vokoma/api/api.dart';
import 'package:vokoma/api/token_store.dart';
import 'package:vokoma/sync/sync_client.dart';
import 'package:vokoma/sync/watch_state.dart';
import 'package:vokoma/sync/native_watch_store.dart';

import 'fake_server.dart';

void main() {
  late FakeServer server;
  final clients = <SyncClient>[];

  setUp(() async => server = await FakeServer.start());
  tearDown(() async {
    for (final c in clients) {
      c.close();
    }
    clients.clear();
    await server.close();
  });

  Future<SyncClient> device() async {
    final api = await Api.login(
      server: server.uri,
      username: FakeServer.username,
      password: FakeServer.password,
      deviceName: 'test',
      platform: 'test',
      store: MemoryTokenStore(),
    );
    final client = SyncClient(api, NativeWatchStore.inMemory());
    clients.add(client);
    return client;
  }

  void progress(SyncClient device, String id, int seconds) => device.store
    ..remember(id, FileEntry('$id.mkv', fileId: 'f-$id', sizeBytes: 1), null)
    ..saveProgress(
      id,
      position: Duration(seconds: seconds),
      duration: const Duration(minutes: 24),
      seen: [(startMs: 0, endMs: seconds * 1000, kind: RangeKind.played)],
    );
  int? position(SyncClient device, String id) => device.store.item(id)?.position?.ms;

  test('a position made on one device arrives on another', () async {
    final a = await device(), b = await device();
    progress(a, 'i1', 60);
    expect(await a.sync(), SyncResult.ok);
    expect(a.store.hasUnsent, isFalse);
    expect(await b.sync(), SyncResult.ok);
    expect(position(b, 'i1'), 60000);
    progress(b, 'i1', 90);
    await b.sync();
    await a.sync();
    expect(position(a, 'i1'), 90000);
  });

  test('an older offline change does not undo newer watching elsewhere', () async {
    final a = await device(), b = await device();
    var now = DateTime.now().millisecondsSinceEpoch;
    server.clock = () => now;
    a.store.now = () => now;
    // A clock that is an hour fast must not matter.
    b.store.now = () => now + 3600000;
    progress(b, 'i1', 30);
    now += 60000;
    progress(a, 'i1', 600);
    await a.sync();
    now += 60000;
    await b.sync();
    expect(position(b, 'i1'), 600000);
    expect(server.items['i1']!.item.position!.ms, 600000);
  });

  test('all pages are fetched', () async {
    for (var i = 0; i < 7; i++) {
      server.put(
        WatchItem(
          itemId: 'i$i',
          name: '$i',
          place: const MediaPlace('r1', '', kind: 'anime'),
          position: (ms: i, at: i + 1),
        ),
      );
    }
    server.syncPageSize = 3;
    final a = await device();
    await a.sync();
    expect(server.syncRequests.map((r) => r['since']), [0, 3, 6]);
    expect(a.store.recent(), hasLength(7));
    await a.sync();
    expect(server.syncRequests.last['since'], 7);
  });

  test('a change made during a request is kept and sent next', () async {
    final a = await device();
    progress(a, 'i1', 60);
    server.beforeSyncAnswer = () async {
      server.beforeSyncAnswer = null;
      progress(a, 'i1', 65);
      unawaited(a.sync());
    };
    await a.sync();
    expect(server.syncRequests, hasLength(2));
    expect(position(a, 'i1'), 65000);
    expect(server.items['i1']!.item.position!.ms, 65000);
    expect(a.store.hasUnsent, isFalse);
  });

  test('a failed request is repeated with the time of the new attempt', () async {
    final a = await device();
    var now = DateTime.now().millisecondsSinceEpoch;
    a.store.now = () => now;
    progress(a, 'i1', 60);
    final made = now;
    server.syncError = 500;
    expect(await a.sync(), SyncResult.failed);
    expect(a.store.hasUnsent, isTrue);
    now += 90000;
    server.syncError = null;
    server.clock = () => now;
    expect(await a.sync(), SyncResult.ok);
    expect(server.syncRequests.map((r) => r['deviceTime']), [made, made + 90000]);
    expect(server.syncRequests.last['changes'][0]['at'], made);
    expect(server.items['i1']!.item.position!.at, made);
  });

  test('a rejected token gives the repeated request a new time as well', () async {
    final a = await device();
    server.expireAccessTokens();
    var now = 1000;
    a.store.now = () => now++;
    // The first attempt gets 401 before its body is read.
    expect(await a.sync(), SyncResult.ok);
    expect(server.syncRequests.single['deviceTime'], 1001);
  });

  test('ignored changes are not sent again', () async {
    final a = await device();
    progress(a, 'unknown', 60);
    progress(a, 'i1', 60);
    expect(await a.sync(), SyncResult.ok);
    expect(a.store.hasUnsent, isFalse);
    await a.sync();
    expect(server.syncRequests.last['changes'], isEmpty);
  });

  test('with a server that cannot sync, changes wait', () async {
    final a = await device();
    server.syncError = 404;
    progress(a, 'i1', 60);
    expect(await a.sync(), SyncResult.unsupported);
    expect(position(a, 'i1'), 60000);
    server.syncError = null;
    await a.sync();
    expect(server.items['i1']!.item.position!.ms, 60000);
  });

  test('an answer after signing out is dropped', () async {
    final a = await device();
    progress(a, 'i1', 60);
    server.beforeSyncAnswer = () async => a.close();
    await a.sync();
    expect((a.store.cursor, a.store.hasUnsent), (0, true));
    expect(await a.sync(), SyncResult.failed);
    expect(server.syncRequests, hasLength(1));
  });

  test('without a connection it tries again while the app is open and something waits', () {
    fakeAsync((async) {
      var calls = 0;
      late Api api;
      final session = MemoryTokenStore()
        ..session = StoredSession(server: Uri.https('media.example'), refreshToken: 'r', deviceId: 'd');
      unawaited(
        Api.restore(
          session,
          client: MockClient((_) async {
            calls++;
            throw http.ClientException('offline');
          }),
        ).then((a) => api = a!),
      );
      async.flushMicrotasks();
      final client = SyncClient(api, NativeWatchStore.inMemory());
      unawaited(client.sync());
      async.elapse(const Duration(minutes: 10));
      expect(calls, 1, reason: 'nothing to send');
      client.store.mark('i1', watched: true);
      unawaited(client.sync());
      async.elapse(const Duration(seconds: 100));
      expect(calls, 4, reason: 'after 30 and 60 s');
      client.active = false;
      async.elapse(const Duration(hours: 1));
      expect(calls, 4);
      client.active = true;
      async.flushMicrotasks();
      expect(calls, 5);
      client.close();
      async.elapse(const Duration(hours: 1));
      expect(calls, 5);
    });
  });
}
