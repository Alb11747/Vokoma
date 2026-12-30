import 'dart:convert';
import 'dart:js_interop';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqlite3/wasm.dart';
import 'package:vokoma/api/sync_api.dart';
import 'package:vokoma/api/web_api.dart';
import 'package:vokoma/engine/browser_engine.dart';
import 'package:vokoma/engine/media_details.dart';
import 'package:vokoma/features/player/player_controller.dart';
import 'package:vokoma/features/web/browser_watch.dart';
import 'package:vokoma/features/web/web_watch.dart';
import 'package:vokoma/sync/watch_state.dart';
import 'package:web/web.dart' as web;

import 'fake_engine.dart';

// sqlite3 3.9.4 explicitly commits after all IndexedDB requests have succeeded.
// Intercept that boundary only in this Chrome test realm.
@JS('IDBTransaction.prototype.commit')
external JSFunction get _commit;
@JS('IDBTransaction.prototype.commit')
external set _commit(JSFunction value);

class _Offline implements SyncApi {
  @override
  Future<Map<String, dynamic>> sync(Map<String, Object?> Function() body, {required Duration timeout}) async {
    throw StateError('Offline fixture');
  }
}

class _Video extends FakeEngine implements BrowserEngine {
  @override
  PlaybackFailure? failure;
  @override
  Duration? fileTimeOffset;

  @override
  Future<void> open(
    Uri uri, {
    Map<String, String> httpHeaders = const {},
    String? fileName,
    bool play = true,
    Duration start = Duration.zero,
    MediaDetails? details,
    Duration timeout = BrowserEngine.openTimeout,
  }) => super.open(uri, fileName: fileName, play: play, start: start);
}

void main() {
  const place = MediaPlace('root', 'series', kind: 'anime');
  const file = FileEntry('episode.mp4', fileId: 'file', itemId: 'item', sizeBytes: 100);
  const resume = Duration(seconds: 42);

  test('an IndexedDB abort preserves the last commit despite a concurrent edit and shutdown', () async {
    final id = 'abort-fixture-${DateTime.now().microsecondsSinceEpoch}';
    final name = 'vokoma-watch-$id';
    final video = _Video()..duration = const Duration(minutes: 5);
    final controller = PlayerController(video);
    final watch = await openBrowserWatch(_Offline(), id);
    addTearDown(() async {
      await watch.close();
      controller.dispose();
      await video.dispose();
      await IndexedDbFileSystem.deleteDatabase(name);
    });
    expect(watch, isA<SyncedWebWatch>());
    expect(await watch.startOf(file, place), Duration.zero);
    expect(watch.opened(controller, file, place), isNotNull);

    void seek(Duration target) {
      controller.touchSeek(target);
      video.position = target;
      video.finishSeek();
    }

    seek(resume);
    await controller.seeksIdle;
    await watch.beforeSignOut(); // Drain all writes, leaving the offline outbox on disk.

    final original = _commit;
    var aborted = false;
    void onAbort(web.Event event) {
      aborted = true;
    }

    void intercept(web.IDBTransaction tx) {
      if (tx.db.name != name || tx.mode != 'readwrite') {
        original.callAsFunction(tx);
        return;
      }
      _commit = original;
      // The second edit must never enter the VFS's automatic queue drain.
      // Leave shutdown and any later transactions free to commit normally.
      tx.addEventListener('abort', onAbort.toJS);
      seek(const Duration(seconds: 104));
      tx.abort();
    }

    addTearDown(() {
      _commit = original;
    });
    try {
      _commit = intercept.toJSCaptureThis;
      seek(const Duration(seconds: 73));
      await controller.seeksIdle;
      await watch.beforeSignOut();
      await watch.close();
    } finally {
      _commit = original;
    }
    expect(aborted, isTrue);
    expect(video.position, const Duration(seconds: 104));
    expect(watch.warning.value, contains('stopped saving'));

    // No server answer can restore the position. Only the committed SQLite
    // image can supply it, and the original lock must have been released.
    final reopened = await openBrowserWatch(_Offline(), id);
    addTearDown(reopened.close);
    expect(reopened, isA<SyncedWebWatch>());
    expect(await reopened.startOf(file, place), resume);
  });

  test('one tab owns a device, pages resume data and keeps expired edits on that device', () async {
    final prefix = 'fixture-${DateTime.now().microsecondsSinceEpoch}';
    final first = '$prefix-a';
    final other = '$prefix-b';
    final requests = <Map<String, dynamic>>[];
    final devices = <String?>[];
    final watches = <WebWatch>[];
    final video = _Video()..duration = const Duration(minutes: 5);
    final controller = PlayerController(video);
    var expired = false;
    var signedOut = 0;

    addTearDown(() async {
      for (final watch in watches) {
        await watch.close();
      }
      controller.dispose();
      await video.dispose();
      for (final id in [first, other]) {
        web.window.localStorage.removeItem('vokoma-history-$id');
        await IndexedDbFileSystem.deleteDatabase('vokoma-watch-$id');
      }
    });

    Future<WebWatch> open(String id) async {
      final api = WebApi(
        Uri.base,
        MockClient((request) async {
          if (request.url.path == '/api/auth/session') return http.Response(jsonEncode({'deviceId': id}), 200);
          devices.add(request.headers['X-Vokoma-Device']);
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          requests.add(body);
          if (expired) return http.Response('', 401);
          final since = body['since'] as int;
          return http.Response(
            jsonEncode({
              'serverTime': body['deviceTime'],
              'cursor': since == 0 ? 1 : 2,
              'more': since == 0,
              'trackPrefs': [],
              'items': [
                if (since == 1 && id == first)
                  {
                    'itemId': 'item',
                    'name': 'episode',
                    'rootId': 'root',
                    'folder': 'series',
                    'kind': 'anime',
                    'durationMs': 300000,
                    'position': {'at': 1, 'positionMs': 42000},
                    'watched': false,
                    'ranges': [],
                  },
              ],
            }),
            200,
          );
        }),
      )..onSignedOut = () => signedOut++;
      final watch = await openBrowserWatch(api, await api.session());
      watches.add(watch);
      watch.active(true);
      return watch;
    }

    final owner = await open(first);
    expect(owner, isA<SyncedWebWatch>());
    owner.listed(place, [file]);
    expect(await owner.startOf(file, place), resume);
    expect(requests.map((r) => r['since']), [0, 1]);
    expect(devices, [first, first]);
    final blocked = await open(first);
    expect(blocked.warning.value, contains('another tab'));
    expect(requests, hasLength(2));

    // A source failure can zero the element even before the screen closes.
    video.position = resume;
    final stop = owner.opened(controller, file, place)!;
    await video.play();
    video.failure = PlaybackFailure.transfer;
    video.position = Duration.zero;
    video.positions.add(Duration.zero);
    await video.pause();
    stop();
    await owner.beforeSignOut();
    expect(requests.every((r) => (r['changes'] as List).isEmpty), isTrue);
    expect(await owner.startOf(file, place), resume);

    // Retry with a fresh recorder and deliberately seek all the way back.
    video.failure = null;
    video.position = resume;
    final close = owner.opened(controller, file, place)!;
    controller.touchSeek(Duration.zero);
    video.position = Duration.zero;
    video.finishSeek();
    await controller.seeksIdle;
    expired = true;
    owner.active(false);
    await owner.beforeSignOut();
    close();
    expect(signedOut, 1);
    expect(requests.last['changes'], contains(isA<Map>().having((m) => m['positionMs'], 'positionMs', 0)));
    await owner.close();

    final storage = web.window.localStorage;
    expect(storage.getItem('vokoma-history-$first'), 'pending');
    expired = false;
    final different = await open(other);
    expect(await different.startOf(file, place), Duration.zero);
    expect(devices.last, other);
    expect(requests.last['changes'], isEmpty);
    expect(storage.getItem('vokoma-history-$first'), 'pending');
    expect(storage.getItem('vokoma-history-$other'), isNull);
    final reopened = await open(first);
    await reopened.startOf(file, place);
    expect(devices.last, first);
    expect(requests.last['since'], 2);
    expect((requests.last['changes'] as List).single['positionMs'], 0);
    await reopened.close();
    expect(storage.getItem('vokoma-history-$first'), isNull);
  });
}
