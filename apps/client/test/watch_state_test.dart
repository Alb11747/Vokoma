import 'package:flutter_test/flutter_test.dart';
import 'package:vokoma/api/library.dart';
import 'package:vokoma/features/browser/continue_watching.dart';
import 'package:vokoma/features/player/player_settings.dart';
import 'package:vokoma/sync/watch_state.dart';

const played = RangeKind.played, skimmed = RangeKind.skimmed;

WatchItem item({
  String id = 'i',
  String kind = 'anime',
  ({int ms, int at})? position,
  int? duration = 1440000,
  bool watched = false,
  int? marked,
  int? reset,
  bool onServer = true,
  List<WatchRange> ranges = const [],
}) => WatchItem(
  itemId: id,
  name: id,
  place: MediaPlace('r', '', kind: kind),
  file: onServer ? FileEntry('$id.mkv', fileId: 'f-$id', sizeBytes: 1) : null,
  durationMs: duration,
  position: position,
  watched: watched,
  markedWatchedAt: marked,
  markedUnwatchedAt: reset,
  ranges: ranges,
);

void main() {
  group('unsent changes on top of a synced item', () {
    test('the newest position wins, whichever side it is on', () {
      final synced = item(position: (ms: 5000, at: 1000));
      expect(applyChanges(synced, const [PositionChange(1001, 9000, null)]).position, (ms: 9000, at: 1001));
      expect(applyChanges(synced, const [PositionChange(999, 9000, null)]).position, (ms: 5000, at: 1000));
    });

    test('times are compared on the server clock', () {
      final synced = item(position: (ms: 5000, at: 1000));
      // This device is 500 ms behind, so its 600 is 1100 there.
      expect(applyChanges(synced, const [PositionChange(600, 9000, null)], clockOffset: 500).position!.ms, 9000);
      expect(applyChanges(synced, const [PositionChange(1200, 9000, null)], clockOffset: -500).position!.ms, 5000);
    });

    test('marking unwatched drops older ranges and marks but not the position', () {
      final synced = item(
        position: (ms: 5000, at: 90),
        watched: true,
        marked: 100,
        ranges: const [WatchRange(0, 1000, played, 100), WatchRange(2000, 3000, played, 300)],
      );
      final result = applyChanges(synced, const [
        RangeChange(150, played, 5000, 6000),
        MarkChange(200, watched: false),
        RangeChange(250, played, 7000, 8000),
      ]);
      expect(result.watched, isFalse);
      expect(result.markedWatchedAt, isNull);
      expect(result.position!.ms, 5000);
      expect(result.ranges, const [WatchRange(2000, 3000, played, 300), WatchRange(7000, 8000, played, 250)]);
    });

    test('a mark by hand shows at once, a mark after a reset too', () {
      expect(applyChanges(item(), const [MarkChange(5, watched: true)]).watched, isTrue);
      expect(applyChanges(item(), const [MarkChange(5, watched: false), MarkChange(6, watched: true)]).watched, isTrue);
      expect(
        applyChanges(item(), const [MarkChange(5, watched: true), MarkChange(6, watched: false)]).watched,
        isFalse,
      );
    });

    test('an old reset does not undo what the server knows to be newer', () {
      final synced = item(watched: true, marked: 300, reset: 250);
      expect(applyChanges(synced, const [MarkChange(200, watched: false)]).watched, isTrue);
    });

    test('ranges are joined and played wins', () {
      final synced = item(ranges: const [WatchRange(0, 1000, played, 1), WatchRange(5000, 9000, skimmed, 1)]);
      final result = applyChanges(synced, const [
        RangeChange(2, played, 1000, 2000),
        RangeChange(3, played, 6000, 7000),
        RangeChange(4, skimmed, 1500, 3000),
      ]);
      expect(result.ranges, const [
        WatchRange(0, 2000, played, 2),
        WatchRange(2000, 3000, skimmed, 4),
        WatchRange(5000, 6000, skimmed, 1),
        WatchRange(6000, 7000, played, 3),
        WatchRange(7000, 9000, skimmed, 1),
      ]);
    });
  });

  test('a video left at its very end starts over', () {
    Duration resume(int duration, int position) => item(duration: duration, position: (ms: position, at: 1)).resumeAt;
    const minute = 60000;
    // 24 minutes: 2% is about 29 s.
    expect(resume(24 * minute, 24 * minute - 28000), Duration.zero);
    expect(resume(24 * minute, 24 * minute - 30000), const Duration(minutes: 23, seconds: 30));
    // 6 hours: a minute, not seven.
    expect(resume(360 * minute, 359 * minute), Duration.zero);
    expect(resume(360 * minute, 358 * minute), const Duration(minutes: 358));
    // A clip of 20 s keeps all but its last moment.
    expect(resume(20000, 19000), const Duration(seconds: 19));
    expect(resume(20000, 19980), Duration.zero);
    // The duration must be wrong.
    expect(resume(21000, 30 * minute), const Duration(minutes: 30));
    expect(item(duration: null, position: (ms: 7000, at: 1)).resumeAt, const Duration(seconds: 7));
  });

  test('Continue shows the last unfinished stream and anime, the newest first', () {
    final recent = [
      item(id: 'finished', position: (ms: 1439000, at: 9)),
      item(id: 'marked', position: (ms: 1000, at: 8), watched: true, marked: 9),
      item(id: 'stream', kind: 'stream', position: (ms: 1000, at: 7)),
      item(id: 'old stream', kind: 'stream', position: (ms: 1000, at: 6)),
      // Watched, but started again after that.
      item(id: 'again', position: (ms: 1000, at: 5), watched: true, marked: 4),
      item(id: 'old', kind: 'movie', position: (ms: 1000, at: 3)),
    ];
    expect(itemsToContinue(recent).map((i) => i.itemId), ['stream', 'again']);
  });

  group('opening the app', () {
    final here = item(id: 'here', position: (ms: 1000, at: 1));
    final elsewhere = item(id: 'elsewhere', position: (ms: 1000, at: 2));
    String? open({
      List<WatchItem>? recent,
      OnStart onStart = OnStart.lastAnywhere,
      bool saved = false,
      bool? unmetered = true,
      bool reachable = true,
    }) => itemToOpen(
      recent ?? [elsewhere, here],
      onStart: onStart,
      lastHere: 'here',
      isSaved: (_) => saved,
      unmetered: unmetered,
      serverReachable: reachable,
    )?.itemId;

    test('follows the setting', () {
      expect(open(), 'elsewhere');
      expect(open(onStart: OnStart.lastHere), 'here');
      expect(open(onStart: OnStart.startScreen), isNull);
    });

    test('never streams on a metered network or without a connection', () {
      expect(open(unmetered: false), isNull);
      expect(open(unmetered: null), isNull);
      expect(open(reachable: false), isNull);
      expect(open(unmetered: false, saved: true), 'elsewhere');
      expect(open(unmetered: null, saved: true, reachable: false), 'elsewhere');
    });

    test('does not go back to an older video when the last one is finished or gone', () {
      expect(
        open(
          recent: [
            item(position: (ms: 1439000, at: 3)),
            here,
          ],
        ),
        isNull,
      );
      expect(
        open(
          recent: [
            item(position: (ms: 1000, at: 3), onServer: false),
            here,
          ],
        ),
        isNull,
      );
      expect(
        open(
          recent: [
            item(position: (ms: 1000, at: 3), onServer: false),
            here,
          ],
          saved: true,
        ),
        'i',
      );
      expect(open(recent: []), isNull);
    });
  });
}
