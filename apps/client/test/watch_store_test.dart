import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:vokoma/api/api.dart';
import 'package:vokoma/features/player/tracks.dart';
import 'package:vokoma/sync/watch_state.dart';
import 'package:vokoma/sync/native_watch_store.dart';

import 'fake_server.dart';

const place = MediaPlace('r1', 'Season 1', kind: 'anime');
const file = FileEntry('Episode 1.mkv', fileId: 'f1', sizeBytes: 10, itemId: 'i1');

Map<String, dynamic> answer({
  List<WatchItem> items = const [],
  List<Map<String, Object?>> prefs = const [],
  int cursor = 1,
}) => {'cursor': cursor, 'items': items.map(FakeServer.itemJson).toList(), 'trackPrefs': prefs};

void main() {
  late WatchStore store;
  var now = 1000;
  setUp(() {
    now = 1000;
    store = NativeWatchStore.inMemory()..now = () => now;
  });

  void progress(String id, int positionMs, {List<(int, int)> seen = const []}) => store.saveProgress(
    id,
    position: Duration(milliseconds: positionMs),
    duration: const Duration(minutes: 24),
    seen: [for (final (start, end) in seen) (startMs: start, endMs: end, kind: RangeKind.played)],
  );

  test('a video that was never synced can be shown and continued', () {
    store.remember('i1', file, place);
    progress('i1', 5000, seen: [(0, 5000)]);
    final item = store.recent().single;
    expect((item.name, item.position!.ms, item.durationMs, item.file!.fileId), ('Episode 1', 5000, 1440000, 'f1'));
    expect(store.item('i1')!.ranges, const [WatchRange(0, 5000, RangeKind.played, 1000)]);
    expect(store.folder('r1', 'Season 1').keys, ['i1']);
    expect(store.lastItemHere, 'i1');
  });

  test('split ranges resolve each owner but only the active part gets a resume point', () {
    const streams = MediaPlace('r2', '', kind: 'stream');
    const parts = [
      FileEntry('Part 1.ts', fileId: 'p1', sizeBytes: 10, itemId: 'first'),
      FileEntry('Part 2.ts', fileId: 'p2', sizeBytes: 10, itemId: 'second'),
    ];
    store.learn(streams, parts, wanted: {'p1', 'p2'});
    for (final part in parts) {
      store.remember(part.itemId!, part, streams);
    }
    store.saveBroadcastProgress(
      WatchStore.provisionalId('p2'),
      position: const Duration(seconds: 2),
      duration: const Duration(seconds: 60),
      seenByItem: {
        WatchStore.provisionalId('p1'): [(startMs: 58000, endMs: 60000, kind: RangeKind.played)],
        'second': [(startMs: 0, endMs: 2000, kind: RangeKind.skimmed)],
      },
    );

    final first = store.item('first')!;
    expect(first.position, isNull);
    expect(first.durationMs, isNull);
    expect(first.ranges, const [WatchRange(58000, 60000, RangeKind.played, 1000)]);
    expect(store.item('second')!.ranges, const [WatchRange(0, 2000, RangeKind.skimmed, 1000)]);
    expect(store.lastItemHere, 'second');
    final changes = store.unsent().changes;
    expect(changes, hasLength(3));
    final resume = changes.singleWhere((c) => c['type'] == 'position');
    expect((resume['itemId'], resume['positionMs'], resume['durationMs']), ('second', 2000, 60000));
  });

  test('a late sync preserves a reset and new ranges on a previously active part', () {
    store.remember('i1', file, place);
    progress('i1', 5000, seen: [(0, 5000)]);
    final sent = store.unsent();
    now += 10;
    store.mark('i1', watched: false);
    now += 10;
    store.saveBroadcastProgress(
      'i2',
      position: Duration.zero,
      duration: const Duration(minutes: 1),
      seenByItem: const {
        'i1': [(startMs: 5000, endMs: 9000, kind: RangeKind.played)],
      },
    );
    store.apply(
      answer(
        items: [
          const WatchItem(
            itemId: 'i1',
            name: 'Part 1',
            place: place,
            position: (ms: 5000, at: 1000),
            ranges: [WatchRange(0, 5000, RangeKind.played, 1000)],
          ),
        ],
      ),
      sent: sent.ids,
      clockOffset: 0,
    );
    final first = store.item('i1')!;
    expect(first.position, (ms: 5000, at: 1000));
    expect(first.ranges, const [WatchRange(5000, 9000, RangeKind.played, 1020)]);
    expect(store.lastItemHere, 'i2');
    expect(store.unsent().changes.singleWhere((c) => c['type'] == 'position')['itemId'], 'i2');
  });

  test('a failed broadcast save rolls back all parts and the resume point', () {
    progress('i2', 1000);
    progress('i1', 5000, seen: [(0, 5000)]);
    final before = store.unsent();
    store.database.execute('''
CREATE TRIGGER fail_save AFTER INSERT ON meta WHEN NEW.key='lastItem'
BEGIN SELECT RAISE(ABORT, 'failed save'); END''');
    expect(
      () => store.saveBroadcastProgress(
        'i2',
        position: const Duration(seconds: 2),
        duration: const Duration(minutes: 1),
        seenByItem: const {
          'i1': [(startMs: 5000, endMs: 9000, kind: RangeKind.played)],
          'i2': [(startMs: 1000, endMs: 2000, kind: RangeKind.played)],
        },
      ),
      throwsA(isA<SqliteException>()),
    );
    expect(store.lastItemHere, 'i1');
    expect(store.unsent().ids, before.ids);
    expect(store.unsent().changes, before.changes);
  });

  test('only the newest position waits, and neighbouring ranges are one', () {
    for (var i = 0; i < 100; i++) {
      now += 5000;
      progress('i1', (i + 1) * 5000, seen: [(i * 5000, (i + 1) * 5000)]);
    }
    final changes = store.unsent().changes;
    expect(changes.where((c) => c['type'] == 'position').map((c) => c['positionMs']), [500000]);
    // 500 s in parts of at most 5 minutes.
    expect(changes.where((c) => c['type'] == 'range').map((c) => (c['startMs'], c['endMs'])), [
      (0, 300000),
      (300000, 500000),
    ]);
  });

  test('changes made while a request runs stay when its answer arrives', () {
    store.remember('i1', file, place);
    progress('i1', 5000, seen: [(0, 5000)]);
    final sent = store.unsent();
    now += 5000;
    progress('i1', 10000, seen: [(5000, 10000)]);
    store.mark('i1', watched: true);
    store.apply(
      answer(
        items: [
          WatchItem(
            itemId: 'i1',
            name: 'Episode 1',
            place: place,
            position: (ms: 5000, at: 1000),
            ranges: const [WatchRange(0, 5000, RangeKind.played, 1000)],
          ),
        ],
      ),
      sent: sent.ids,
      clockOffset: 0,
    );
    final item = store.item('i1')!;
    expect((item.position!.ms, item.watched), (10000, true));
    expect(item.ranges.single.endMs, 10000);
    expect(store.unsent().changes.map((c) => c['type']), ['position', 'range', 'markWatched']);
  });

  test('a range does not take one from before "mark unwatched" along', () {
    store.remember('i1', file, place);
    progress('i1', 5000, seen: [(0, 5000)]);
    now += 10;
    store.mark('i1', watched: false);
    now += 10;
    progress('i1', 9000, seen: [(5000, 9000)]);
    expect(store.item('i1')!.ranges, const [WatchRange(5000, 9000, RangeKind.played, 1020)]);
  });

  test('a duration that must be wrong is not passed on', () {
    int? sent(int positionMs, int durationMs) {
      store.saveProgress(
        'i1',
        position: Duration(milliseconds: positionMs),
        duration: Duration(milliseconds: durationMs),
      );
      return store.unsent().changes.single['durationMs'] as int?;
    }

    store.remember('i1', file, place);
    expect(sent(1000, 0), isNull);
    expect(sent(30000, 21000), isNull);
    expect(sent(1000, 21000), 21000);
    expect(sent(1440042, 1440000), 1440000, reason: 'watched to the end');
    store.apply(
      answer(
        items: [const WatchItem(itemId: 'i1', name: 'Episode 1', place: place, durationMs: 4200000)],
      ),
      sent: const [],
      clockOffset: 0,
    );
    expect(sent(1000, 21000), 4200000);
    expect(sent(1000, 4200500), 4200500);
  });

  test('times below 0 are saved as 0', () {
    progress('i1', -20, seen: [(-20, 400), (-30, -10)]);
    final changes = store.unsent().changes;
    expect(changes.map((c) => c['positionMs'] ?? c['startMs']), [0, 0]);
  });

  test('a damaged database is reported each time', () {
    final folder = Directory.systemTemp.createTempSync('vokoma-store');
    addTearDown(() {
      NativeWatchStore.closeAll();
      folder.deleteSync(recursive: true);
    });
    WatchStore open() => NativeWatchStore.open(folder, server: Uri.https('damaged.example'), username: null);
    // Finds out the name of the file.
    open();
    final name = folder.listSync().singleWhere((f) => f.path.endsWith('.sqlite')).uri.pathSegments.last;
    final other = Directory('${folder.path}/other')..createSync();
    File('${other.path}/$name').writeAsStringSync('not a database' * 100);
    WatchStore openOther() => NativeWatchStore.open(other, server: Uri.https('damaged.example'), username: null);
    expect(openOther, throwsA(isA<SqliteException>()));
    expect(openOther, throwsA(isA<SqliteException>()));
  });

  test('requests stay within the limits', () {
    for (var i = 0; i < 25; i++) {
      store.mark('i$i', watched: true);
    }
    final first = store.unsent(maxCount: 10);
    expect((first.ids.length, first.more), (10, true));
    store.apply(answer(), sent: first.ids, clockOffset: 0);
    final second = store.unsent(maxCount: 15);
    expect((second.ids.length, second.more), (15, false));
    expect(store.unsent(maxBytes: 200).ids.length, lessThan(5));
    expect(store.unsent(maxBytes: 1).ids.length, 1, reason: 'never none, or it would not end');
  });

  test('state of a file with an unknown item moves to the item once it is known', () {
    final id = WatchStore.provisionalId('f1');
    store.remember(id, const FileEntry('Episode 1.mkv', fileId: 'f1', sizeBytes: 10), null);
    progress(id, 5000, seen: [(0, 5000)]);
    expect(store.unsent().changes, isEmpty, reason: 'the server does not know this id');
    expect(store.hasLocalEdits, isTrue);
    expect(store.item(id)!.position!.ms, 5000);

    expect(store.learn(place, [file]), isTrue);
    expect(store.learn(place, [file]), isFalse);
    expect(store.item('i1')!.position!.ms, 5000);
    expect(store.unsent().changes.map((c) => c['itemId']).toSet(), {'i1'});
    // A player that is still open goes on with the old id.
    progress(id, 9000);
    expect(store.item('i1')!.position!.ms, 9000);
    expect(store.item(id)!.position!.ms, 9000);
    expect(store.lastItemHere, 'i1');
    expect(store.recent(), hasLength(1));
  });

  test('state of an unknown item also moves when the server sends the item', () {
    final id = WatchStore.provisionalId('f1');
    store.remember(id, file, null);
    progress(id, 5000);
    store.apply(
      answer(
        items: [const WatchItem(itemId: 'i1', name: 'Episode 1', place: place, file: file)],
      ),
      sent: const [],
      clockOffset: 0,
    );
    expect(store.item('i1')!.position!.ms, 5000);
    expect(store.recent(), hasLength(1));
    expect(store.hasUnsent, isTrue);
  });

  test('the item of a wanted file is kept after the server replaced the file', () {
    store.learn(place, [file], wanted: {'f1'});
    store.apply(
      answer(
        items: [
          const WatchItem(
            itemId: 'i1',
            name: 'Episode 1',
            place: place,
            file: FileEntry('Episode 1.mkv', fileId: 'new', sizeBytes: 5),
          ),
        ],
      ),
      sent: const [],
      clockOffset: 0,
    );
    expect(store.itemOfFile('f1')!.itemId, 'i1');
    expect(store.itemOfFile('new')!.itemId, 'i1');
    expect(store.itemOfFile('other'), isNull);
  });

  test('track choices: the newest whole choice wins', () {
    expect(store.tracks('r1', 'Season 1').audioLanguage, isNull);
    final choice = TrackPreference()
      ..audioLanguage = 'ja'
      ..subtitles['ja'] = const SubtitleChoice(SubtitleKind.full, language: 'en')
      ..subtitles['en'] = SubtitleChoice.off;
    store.saveTracks('r1', 'Season 1', choice);
    final read = store.tracks('r1', 'Season 1');
    expect(read.audioLanguage, 'ja');
    expect(read.subtitles, choice.subtitles);
    expect(store.tracks('r1', 'Season 2').subtitles, isEmpty);

    Map<String, Object?> pref(int at) => {
      'rootId': 'r1',
      'folder': 'Season 1',
      'at': at,
      'choice': {'audioLanguage': 'en', 'subtitles': <String, Object?>{}},
    };
    store.apply(answer(prefs: [pref(900)]), sent: const [], clockOffset: 0);
    expect(store.tracks('r1', 'Season 1').audioLanguage, 'ja');
    store.apply(answer(prefs: [pref(1100)]), sent: const [], clockOffset: 0);
    expect(store.tracks('r1', 'Season 1').audioLanguage, 'en');
    // Changing it again replaces the unsent choice.
    store.saveTracks('r1', 'Season 1', choice);
    expect(store.unsent().changes, hasLength(1));
  });

  test('every user of every server has a database of their own, which survives a restart', () {
    final folder = Directory.systemTemp.createTempSync('vokoma-store');
    addTearDown(() {
      NativeWatchStore.closeAll();
      folder.deleteSync(recursive: true);
    });
    WatchStore open(String host, String? user) =>
        NativeWatchStore.open(folder, server: Uri.https(host), username: user);
    open('a.example', 'one').mark('i1', watched: true);
    expect(open('a.example', 'two').hasUnsent, isFalse);
    expect(open('b.example', 'one').hasUnsent, isFalse);
    expect(open('a.example', null).hasUnsent, isFalse);
    expect(open('a.example', 'one').hasUnsent, isTrue);
    expect(folder.listSync().whereType<File>().where((f) => f.path.endsWith('.sqlite')), hasLength(4));
  });
}
