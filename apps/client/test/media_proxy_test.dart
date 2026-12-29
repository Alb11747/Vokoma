import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:vokoma/api/api.dart';
import 'package:vokoma/api/media_proxy.dart';

import 'fake_server.dart';

void main() {
  late FakeServer server;
  late Api api;
  late MediaProxy proxy;
  late HttpClient client;

  setUp(() async {
    server = await FakeServer.start();
    api = await Api.login(
      server: server.uri,
      username: FakeServer.username,
      password: FakeServer.password,
      deviceName: 'test',
      platform: 'android',
      store: MemoryTokenStore(),
    );
    proxy = await MediaProxy.start(api);
    client = HttpClient();
  });

  tearDown(() async {
    client.close(force: true);
    await proxy.close();
    await server.close();
  });

  Future<HttpClientResponse> get(Uri uri, {Map<String, String> headers = const {}}) async {
    final request = await client.getUrl(uri);
    headers.forEach(request.headers.set);
    return request.close();
  }

  Future<List<int>> bytesOf(HttpClientResponse r) async => [for (final chunk in await r.toList()) ...chunk];

  test('the player URL holds no token and points at loopback', () {
    final uri = proxy.uriFor('f1');
    expect(uri.host, '127.0.0.1');
    expect(uri.hasQuery, isFalse);
    expect(uri.toString(), isNot(contains('access')));
  });

  test('refuses requests without the per-run secret', () async {
    expect((await get(proxy.uriFor('f1'))).statusCode, 403);
    expect((await get(proxy.uriFor('f1'), headers: {'authorization': 'Bearer wrong'})).statusCode, 403);
    expect(server.requests.where((r) => r.uri.path.contains('/content')), isEmpty);
  });

  test('only file content is reachable', () async {
    final r = await get(proxy.uriFor('f1').replace(path: '/roots'), headers: proxy.playerHeaders);
    expect(r.statusCode, 404);
  });

  test('forwards ranges with the real access token', () async {
    final r = await get(proxy.uriFor('f1'), headers: {...proxy.playerHeaders, 'range': 'bytes=1000-1999'});
    expect(r.statusCode, 206);
    expect(r.headers.value('content-range'), 'bytes 1000-1999/${server.content.length}');
    expect(r.headers.value('accept-ranges'), 'bytes');
    expect(await bytesOf(r), server.content.sublist(1000, 2000));
    final upstream = server.requests.last;
    expect(upstream.uri.path, '/api/files/f1/content');
    expect(upstream.auth, startsWith('Bearer access-'));
    // The proxy drops Content-Encoding, so it must not ask for gzip.
    expect(upstream.acceptEncoding, 'identity');
  });

  test('keeps serving after the access token expires mid-playback', () async {
    final first = await get(proxy.uriFor('f1'), headers: {...proxy.playerHeaders, 'range': 'bytes=0-99'});
    await bytesOf(first);
    server.expireAccessTokens(); // fifteen minutes later
    final seek = await get(proxy.uriFor('f1'), headers: {...proxy.playerHeaders, 'range': 'bytes=200000-200099'});
    expect(seek.statusCode, 206);
    expect(await bytesOf(seek), server.content.sublist(200000, 200100));
    expect(server.refreshCalls, 1);
  });

  test('a player hang-up stops the upstream transfer', () async {
    // A transfer that takes about ten seconds unless it is cut short.
    server.content = Uint8List(4 * 1024 * 1024);
    server.chunkDelay = const Duration(milliseconds: 10);
    final done = server.contentResponses.stream.first;
    final r = await get(proxy.uriFor('f1'), headers: proxy.playerHeaders);
    final socket = await r.detachSocket();
    await socket.first; // some bytes arrived
    socket.destroy();
    final result = await done.timeout(const Duration(seconds: 5));
    expect(result.complete, isFalse);
    expect(result.written, lessThan(server.content.length));
  });

  test('knows whether the server answers and how much it sent', () async {
    final body = await bytesOf(await get(proxy.uriFor('f1'), headers: proxy.playerHeaders));
    expect(body, isNotEmpty);
    expect((proxy.broken, proxy.received), (false, body.length));
    await server.close();
    expect((await get(proxy.uriFor('f1'), headers: proxy.playerHeaders)).statusCode, 502);
    expect((proxy.broken, proxy.received), (true, body.length));
  });

  group('with the ends of the file kept', () {
    const size = 2 * 1024 * 1024, tail = size - 256 * 1024;
    late MediaProxy keeping;

    setUp(() async {
      server
        ..content = Uint8List.fromList(List.generate(size, (i) => i * 7 % 251))
        ..etag = '"one"';
      keeping = await MediaProxy.start(api, keepEndsOf: (fileId: 'f1', size: size), startsLater: true);
    });
    tearDown(() => keeping.close());

    Future<HttpClientResponse> read(int start, [int? end]) =>
        get(keeping.uriFor('f1'), headers: {...keeping.playerHeaders, 'range': 'bytes=$start-${end ?? ''}'});
    List<String?> asked() => [
      for (final r in server.requests)
        if (r.uri.path.endsWith('/content')) r.range,
    ];

    /// Reads [count] bytes from the beginning and hangs up, like the player.
    Future<void> peek(int count) async {
      final socket = await (await read(0)).detachSocket();
      var got = 0;
      await for (final chunk in socket) {
        got += chunk.length;
        if (got >= count) break;
      }
      socket.destroy();
    }

    test('the end comes along with the beginning and is not asked for again', () async {
      await peek(100000);
      for (final start in [size - 250000, size - 940]) {
        final r = await read(start);
        expect((r.statusCode, r.contentLength), (206, size - start));
        expect(r.headers.value('content-range'), 'bytes $start-${size - 1}/$size');
        expect(await bytesOf(r), server.content.sublist(start));
      }
      expect(asked(), unorderedEquals(['bytes=0-', 'bytes=$tail-${size - 1}']));
    });

    test('the beginning is read again from memory, and more only if the player stays', () async {
      await peek(100000);
      await peek(1000);
      // The next request says that the player has gone on.
      expect(await bytesOf(await read(1500000, 1500099)), server.content.sublist(1500000, 1500100));
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(asked().where((r) => !r!.startsWith('bytes=$tail')), ['bytes=0-', 'bytes=1500000-1500099']);

      expect(await bytesOf(await read(0)), server.content);
      final upstream = asked().last!;
      expect(int.parse(RegExp(r'\d+').firstMatch(upstream)![0]!), greaterThanOrEqualTo(100000));
      expect(keeping.broken, isFalse);
    });

    test('another file with the same size and ETag never gets the bytes of this one', () async {
      final other = server.otherContent = Uint8List.fromList(List.generate(size, (i) => i * 5 % 251));
      Future<List<int>> readOther(int start, int end) async =>
          bytesOf(await get(keeping.uriFor('f2'), headers: {...keeping.playerHeaders, 'range': 'bytes=$start-$end'}));
      // Both orders: the other file must not fill what is kept either.
      expect(await readOther(0, 999), other.sublist(0, 1000));
      await peek(100000);
      await bytesOf(await read(size - 940));
      expect(await readOther(0, 999), other.sublist(0, 1000));
      expect(await readOther(size - 940, size - 1), other.sublist(size - 940));
      expect(await bytesOf(await read(0, 999)), server.content.sublist(0, 1000));
      expect(await bytesOf(await read(size - 940)), server.content.sublist(size - 940));
    });

    test('nothing is asked for before the player asks', () async {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(asked(), isEmpty);
    });

    test('another version of the file ends the use of the old one', () async {
      await peek(100000);
      await bytesOf(await read(size - 940));
      server
        ..content = Uint8List.fromList(List.generate(size, (i) => i * 3 % 251))
        ..etag = '"two"';
      // The beginning cannot be joined to the new file.
      final joined = await read(0);
      await expectLater(bytesOf(joined), throwsA(isA<HttpException>()));
      expect(await bytesOf(await read(size - 940)), server.content.sublist(size - 940));
      expect((await bytesOf(await read(0))).length, size);
    });

    test('without a strong ETag, or with another size, everything is forwarded', () async {
      for (final change in [
        () => server.etag = null,
        () => server.etag = 'W/"weak"',
        () => server
          ..etag = '"one"'
          ..content = Uint8List(size + 1),
      ]) {
        change();
        server.requests.clear();
        final proxy = await MediaProxy.start(api, keepEndsOf: (fileId: 'f1', size: size));
        Future<List<int>> read(int start) async =>
            bytesOf(await get(proxy.uriFor('f1'), headers: {...proxy.playerHeaders, 'range': 'bytes=$start-'}));
        await read(0);
        expect((await read(size - 940)).length, server.content.length - size + 940);
        expect(asked().last, 'bytes=${size - 940}-');
        await proxy.close();
      }
    });
  });
}
