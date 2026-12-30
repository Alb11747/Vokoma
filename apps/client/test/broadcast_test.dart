import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vokoma/api/api.dart';
import 'package:vokoma/api/token_store.dart';
import 'package:vokoma/features/player/broadcast.dart';
import 'package:vokoma/features/player/broadcast_api.dart';
import 'package:vokoma/features/player/watch_tracker.dart';
import 'package:vokoma/sync/watch_state.dart';

import 'fake_server.dart';

Map<String, dynamic> fixture() => {
  'revision': 'r1',
  'durationMs': 90000,
  'watched': false,
  'parts': [
    for (var i = 0; i < 3; i++) {'itemId': 'i$i', 'fileId': 'f$i', 'durationMs': 30000, 'offsetMs': i * 30000},
  ],
};

void main() {
  final timeline = BroadcastTimeline.fromJson('i1', fixture());

  test('rejects incomplete, repeated, unordered or inconsistent parts', () {
    void reject(void Function(Map<String, dynamic> json) change) {
      final json = fixture();
      change(json);
      expect(() => BroadcastTimeline.fromJson('i1', json), throwsFormatException);
    }

    for (final field in fixture().keys) {
      reject((json) => json.remove(field));
    }
    reject((json) => json['revision'] = ' ');
    reject((json) => json['watched'] = 1);
    reject((json) => json['durationMs'] = 90001);
    reject((json) => json['durationMs'] = 89999);
    reject((json) => json['parts'].removeLast());
    reject((json) {
      json['parts'] = [json['parts'].first];
      json['durationMs'] = 30000;
      json['parts'].first['itemId'] = 'i1';
    });
    reject((json) => json['parts'][1].remove('fileId'));
    reject((json) => json['parts'][1]['fileId'] = 'f0');
    reject((json) => json['parts'][2]['itemId'] = 'i0');
    reject((json) => json['parts'][1]['itemId'] = 'other');
    reject((json) => json['parts'][0]['itemId'] = '');
    reject((json) => json['parts'][0]['fileId'] = '../f0');
    reject((json) => json['parts'][0]['durationMs'] = 0);
    reject((json) => json['parts'][1]['durationMs'] = -1);
    reject((json) => json['parts'][1]['durationMs'] = 30000.5);
    reject((json) => json['parts'][1]['offsetMs'] = 0);
    reject((json) => json['parts'][1]['offsetMs'] = 30001);
    reject((json) => json['parts'][2]['offsetMs'] = 59999);
  });

  test('new metadata cannot alter the active revision or its file mapping', () {
    final json = fixture();
    final active = BroadcastTimeline.fromJson('i0', json);
    json['revision'] = 'r2';
    json['parts'][0]['fileId'] = 'replacement';
    final next = BroadcastTimeline.fromJson('i0', json);
    expect(next.revision, 'r2');
    expect(next.parts.first.fileId, 'replacement');
    expect(active.revision, 'r1');
    expect(active.parts.first.fileId, 'f0');
    expect(() => active.parts.clear(), throwsUnsupportedError);
  });

  test('seeks use half-open parts and retain the final endpoint', () {
    for (final (ms, index, local) in [(0, 0, 0), (29999, 0, 29999), (30000, 1, 0), (60000, 2, 0), (90000, 2, 30000)]) {
      final target = timeline.locate(ms);
      expect(target.part.fileId, 'f$index');
      expect(target.positionMs, local);
      expect(timeline.globalMs(target.part.itemId, local), ms);
    }
    expect(() => timeline.locate(-1), throwsRangeError);
    expect(() => timeline.locate(90001), throwsRangeError);
    expect(() => timeline.globalMs('other', 0), throwsArgumentError);
    expect(() => timeline.globalMs('i0', 30001), throwsRangeError);
  });

  test('two bookmarks at one boundary retain their separate owners', () {
    expect(timeline.globalMs('i0', 30000), 30000);
    expect(timeline.globalMs('i1', 0), 30000);
    expect(timeline.bookmarkLocalMs('i0', 30000), 30000);
    expect(timeline.bookmarkLocalMs('i1', 30000), 0);
    expect(() => timeline.bookmarkLocalMs('i0', 30001), throwsRangeError);
  });

  test('latest member position wins even after rewinding or finishing a part', () {
    WatchItem saved(String id, int ms, int at) => WatchItem(itemId: id, name: id, position: (ms: ms, at: at));
    final older = saved('i2', 5000, 1);
    final latest = saved('i0', 30000, 2);
    expect(timeline.latestResumeMs([saved('other', 0, 3), latest, older]), 30000);
    expect(timeline.latestResumeMs([latest, saved('i1', 23, 2)]), 30023);
    expect(timeline.latestResumeMs([saved('i1', 31000, 4)]), 60000);
    expect(timeline.latestResumeMs([const WatchItem(itemId: 'i0', name: 'empty')]), isNull);
  });

  test('played time splits without losing the kind or creating zero-length pieces', () {
    final split = timeline.split([(startMs: 10000, endMs: 60000, kind: RangeKind.played)]);
    expect(split, {
      'i0': [(startMs: 10000, endMs: 30000, kind: RangeKind.played)],
      'i1': [(startMs: 0, endMs: 30000, kind: RangeKind.played)],
    });
    expect(
      timeline.globalRange('i1', const WatchRange(0, 30000, RangeKind.played, 7)),
      const WatchRange(30000, 60000, RangeKind.played, 7),
    );
  });

  test('historical ranges intersect only their owner and keep their kind and timestamp', () {
    WatchRange? project(int start, int end) => timeline.globalRange('i1', WatchRange(start, end, RangeKind.skimmed, 8));

    expect(project(-500, 200), const WatchRange(30000, 30200, RangeKind.skimmed, 8));
    expect(project(29900, 32000), const WatchRange(59900, 60000, RangeKind.skimmed, 8));
    expect(project(-500, 32000), const WatchRange(30000, 60000, RangeKind.skimmed, 8));
    expect(project(-500, 0), isNull);
    expect(project(30000, 31000), isNull);
    expect(project(31000, 32000), isNull);
    expect(project(100, 100), isNull);
    expect(project(200, 100), isNull);
  });

  test('negative and overshooting playback samples cannot credit adjacent parts', () {
    var now = Duration.zero;
    final tracker = WatchTracker(clock: () => now);
    void sample(int ms) {
      final position = timeline.enginePosition('i1', Duration(milliseconds: ms));
      tracker.position(position, playing: true, speed: 1);
    }

    sample(-200);
    now = const Duration(seconds: 30);
    sample(30200);
    expect(timeline.split(tracker.take()), {
      'i1': [(startMs: 0, endMs: 30000, kind: RangeKind.played)],
    });
    expect(() => timeline.globalMs('i1', -200), throwsRangeError);
    expect(() => timeline.globalMs('i1', 30200), throwsRangeError);
  });

  test('a keyframe landing extends a skim only to the active file end', () {
    final tracker = WatchTracker(clock: () => Duration.zero);
    final from = timeline.enginePosition('i0', const Duration(seconds: 25));
    tracker.position(from, playing: true, speed: 1);
    tracker.jump(from, const Duration(seconds: 59));
    tracker.seeking = true;
    tracker.seeking = false;
    final landing = timeline.enginePosition('i1', const Duration(seconds: 32));
    tracker.position(landing, playing: true, speed: 1);
    expect(timeline.split(tracker.take()), {
      'i0': [(startMs: 25000, endMs: 30000, kind: RangeKind.skimmed)],
      'i1': [
        (startMs: 0, endMs: 29000, kind: RangeKind.skimmed),
        (startMs: 29000, endMs: 30000, kind: RangeKind.skimmed),
      ],
    });
  });

  test('scrubbing across a boundary gives no credit for the seek or its landing', () {
    final tracker = WatchTracker(clock: () => Duration.zero);
    final from = timeline.enginePosition('i0', const Duration(seconds: 29));
    tracker.position(from, playing: true, speed: 1);
    tracker.scrub();
    final landing = timeline.enginePosition('i1', const Duration(seconds: 3));
    tracker.position(landing, playing: true, speed: 1);
    expect(timeline.split(tracker.take()), isEmpty);
  });

  test('classify jumps globally before splitting even when all pieces are short', () {
    Map<String, List<SeenRange>> jump(int seconds) {
      final tracker = WatchTracker()..jump(const Duration(seconds: 20), Duration(seconds: 20 + seconds));
      return timeline.split(tracker.take());
    }

    expect(jump(45), {
      'i0': [(startMs: 20000, endMs: 30000, kind: RangeKind.skimmed)],
      'i1': [(startMs: 0, endMs: 30000, kind: RangeKind.skimmed)],
      'i2': [(startMs: 0, endMs: 5000, kind: RangeKind.skimmed)],
    });
    expect(jump(46), isEmpty);
    expect(jump(-1), isEmpty);
  });

  test('authenticated GET under the base path, only a broadcast 404 means standalone', () async {
    final store = MemoryTokenStore()
      ..session = StoredSession(server: Uri.https('media.example', '/base'), refreshToken: 'r', deviceId: 'd');
    var status = 200;
    final client = MockClient((request) async {
      if (request.url.path == '/base/api/auth/refresh') {
        return http.Response(
          jsonEncode({'accessToken': 'a', 'expiresInSeconds': 900, 'refreshToken': 'r', 'deviceId': 'd'}),
          200,
        );
      }
      expect(request.method, 'GET');
      expect(request.url, Uri.https('media.example', '/base/api/items/i1/broadcast'));
      expect(request.headers['Authorization'], 'Bearer a');
      return http.Response(status == 404 ? '' : jsonEncode(fixture()), status);
    });
    final api = (await Api.restore(store, client: client))!;
    addTearDown(api.close);
    final result = (await api.broadcast('i1'))!;
    expect(result.durationMs, 90000);
    expect(result.watched, isFalse);
    status = 404;
    expect(await api.broadcast('i1'), isNull);
    for (final code in [206, 403, 500]) {
      status = code;
      await expectLater(api.broadcast('i1'), throwsA(isA<ApiException>()));
    }
  });
}
