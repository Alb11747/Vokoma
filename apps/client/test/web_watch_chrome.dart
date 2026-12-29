import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqlite3/wasm.dart';
import 'package:vokoma/api/web_api.dart';
import 'package:vokoma/engine/browser_engine.dart';
import 'package:vokoma/features/player/player_controller.dart';
import 'package:vokoma/features/web/browser_watch.dart';
import 'package:vokoma/features/web/web_watch.dart';
import 'package:vokoma/sync/watch_state.dart';

import 'fake_engine.dart';

class _Video extends FakeEngine implements BrowserEngine {
  @override
  PlaybackFailure? failure;
}

void main() {
  const place = MediaPlace('root', 'series', kind: 'anime');
  const file = FileEntry('episode.mp4', fileId: 'file', itemId: 'item', sizeBytes: 100);
  const resume = Duration(seconds: 42);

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

    expired = false;
    final different = await open(other);
    expect(await different.startOf(file, place), Duration.zero);
    expect(devices.last, other);
    expect(requests.last['changes'], isEmpty);
    final reopened = await open(first);
    await reopened.startOf(file, place);
    expect(devices.last, first);
    expect(requests.last['since'], 2);
    expect((requests.last['changes'] as List).single['positionMs'], 0);
  });
}
