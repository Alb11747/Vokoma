import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vokoma/api/api.dart';
import 'package:vokoma/features/downloads/downloads.dart';
import 'package:vokoma/features/player/tracks.dart';
import 'package:vokoma/sync/watch_state.dart';
import 'package:vokoma/sync/watch_store.dart';

import 'fake_server.dart';

const key = '01234567890123456789012345678901234567890_-';
const series = SeriesInfo(title: 'Show', key: key, episode: 1);
const place = MediaPlace('r', 'one', kind: 'anime');
const file = FileEntry('Show.mkv', fileId: 'f', itemId: 'i', sizeBytes: 42, series: series);

TrackPreference choice(String language) => TrackPreference()
  ..audioLanguage = language
  ..subtitles['ja'] = const SubtitleChoice(SubtitleKind.full, language: 'en')
  ..subtitles['en'] = SubtitleChoice.off;

Map<String, dynamic> page(
  int cursor, {
  bool more = false,
  bool bookmarks = true,
  bool supported = true,
  String? language,
  List<Map<String, Object?>> items = const [],
}) => {
  'cursor': cursor,
  'more': more,
  'items': items,
  'trackPrefs': [],
  if (bookmarks) 'bookmarks': [],
  if (supported)
    'seriesTrackPrefs': [
      if (language != null) {'seriesKey': key, 'at': 120, 'choice': choice(language).toJson()},
    ],
};

void main() {
  late WatchStore store;
  late Directory directory;
  void open() {
    store = WatchStore.open(directory, server: Uri.https('media.example'), username: null)..now = () => 100;
  }

  setUp(() {
    directory = Directory.systemTemp.createTempSync('series-tracks');
    open();
    store.remember('i', file, place);
  });
  tearDown(() {
    WatchStore.closeAll();
    directory.deleteSync(recursive: true);
  });

  bool receive(Map<String, dynamic> answer, [List<int> sent = const []]) =>
      store.apply(answer, sent: sent, clockOffset: 0);
  void save(String language) => store.saveTracks('r', 'one', choice(language), itemId: 'i');
  String? read() => store.tracks('r', 'one', itemId: 'i').audioLanguage;

  test('folder fallback is read-only, shared keys cross seasons and equal titles stay separate', () {
    receive(page(1));
    store.saveTracks('r', 'one', choice('en'));
    expect(read(), 'en');
    expect(store.unsent().changes.single['type'], 'trackPref');
    save('ja');
    store.remember(
      'ii',
      const FileEntry('Two', fileId: 'ff', sizeBytes: 1, series: series),
      const MediaPlace('r', 'two'),
    );
    store.remember(
      'other',
      const FileEntry(
        'Other',
        fileId: 'g',
        sizeBytes: 1,
        series: SeriesInfo(title: 'Show', key: '11234567890123456789012345678901234567890_-'),
      ),
      place,
    );
    expect(store.tracks('r', 'two', itemId: 'ii').toJson(), choice('ja').toJson());
    expect(store.tracks('r', 'one', itemId: 'other').audioLanguage, 'en');
    expect(store.tracks('r', 'one').audioLanguage, 'en');
    expect(store.unsent().changes, hasLength(2));
    expect(store.unsent().changes.last, {
      'type': 'seriesTrackPref',
      'seriesKey': key,
      'itemId': 'i',
      'at': 100,
      'choice': choice('ja').toJson(),
    });
    expect(store.unsent(maxCount: 1).more, isTrue);
    expect(store.unsent(maxBytes: 1).more, isTrue);
  });

  test('both upgrades rewind once, rollback filters each capability independently', () {
    receive(page(8, bookmarks: false, supported: false));
    save('ja');
    store.addBookmark('i', positionMs: 2);
    store.mark('i', watched: true);
    expect(store.unsent().changes.single['type'], 'markWatched');
    expect(receive(page(9), store.unsent().ids), isTrue);
    expect(store.cursor, 0);
    expect(store.unsent().changes.map((c) => c['type']), ['bookmark', 'seriesTrackPref']);
    receive(page(3, more: true, supported: false), store.unsent().ids);
    expect(store.cursor, 3);
    expect(read(), 'ja');
    expect(store.unsent().changes, isEmpty);
    store.addBookmark('i', positionMs: 3);
    expect(store.unsent().changes.single['type'], 'bookmark');
    receive(page(4, bookmarks: false), store.unsent().ids);
    expect(store.cursor, 0);
    expect(store.unsent().changes.single['type'], 'seriesTrackPref');
    receive(page(5, bookmarks: false, language: 'ja'), store.unsent().ids);
    expect(store.cursor, 5);
    expect(store.unsent().changes, isEmpty);
    expect(store.bookmarks(), hasLength(2));
    expect(read(), 'ja');
  });

  test('a paged acknowledgement survives restart, server downgrade and backfill', () {
    receive(page(6, language: 'en'));
    save('ja');
    receive(page(7, more: true), store.unsent().ids);
    WatchStore.closeAll();
    open();
    expect(store.cursor, 7);
    expect(store.hasUnsent, isTrue);
    expect(store.unsent().changes, isEmpty);
    expect(read(), 'ja');
    receive(page(8, supported: false));
    expect(store.hasUnsent, isFalse);
    expect(read(), 'ja');
    receive(page(9));
    expect(store.cursor, 0);
    receive(page(2, more: true, language: 'en'));
    expect(store.cursor, 2);
    expect(read(), 'ja');
    receive(page(10, language: 'en'));
    expect(read(), 'en');
    expect(store.hasUnsent, isFalse);
  });

  test('a newer edit survives an in-flight answer and a malformed page rolls back', () {
    receive(page(1));
    save('en');
    final batch = store.unsent();
    save('ja');
    receive(page(2, language: 'en'), batch.ids);
    expect(read(), 'ja');
    final pending = store.unsent().ids;
    expect(pending, isNot(batch.ids));
    final bad = page(3)
      ..['seriesTrackPrefs'] = [
        {'seriesKey': key, 'at': 100, 'choice': {}},
      ];
    expect(() => receive(bad, pending), throwsA(isA<TypeError>()));
    expect(store.unsent().ids, pending);
    expect(store.cursor, 2);
    receive(page(3), pending);
    expect(read(), 'en');
  });

  test('a v2 client can keep syncing while the isolated series edit waits', () {
    receive(page(1));
    save('ja');
    expect(store.database.userVersion, 2);
    expect(store.database.select('SELECT * FROM change'), isEmpty);
    store.database.execute("UPDATE meta SET value=5 WHERE key='cursor'");
    WatchStore.closeAll();
    open();
    expect(store.unsent().changes, isEmpty);
    expect(read(), 'ja');
    receive(page(6));
    expect(store.cursor, 0);
    expect(store.unsent().changes.single['seriesKey'], key);
  });

  test('download and Continue descriptors retain series even when the current file disappears', () {
    final row = jsonDecode(jsonEncode(describeFile(file, place))) as Json;
    expect(asFile(row).series?.toJson(), series.toJson());
    row.remove('series');
    final item = FakeServer.itemJson(
      const WatchItem(itemId: 'old', name: 'Show', place: place, file: file, position: (ms: 10, at: 10)),
    )..['series'] = series.toJson();
    receive(page(1, items: [item], language: 'ja'));
    expect(store.recent().single.file!.series?.key, key);
    receive(
      page(
        2,
        items: [
          {...item, 'file': null},
        ],
      ),
    );
    expect(store.recent().single.series?.key, key);
    final downloads = Downloads(Uri.https('media.example'), store);
    addTearDown(downloads.dispose);
    final copy = downloads.playbackEntry({...row, 'itemId': 'old'});
    expect(copy.series?.key, key);
    store.remember('old', copy, place);
    expect(store.tracks('r', 'one', itemId: 'old').audioLanguage, 'ja');
  });

  test('an old download recovers the listing key immediately and for later offline playback', () {
    final downloads = Downloads(Uri.https('media.example'), store);
    addTearDown(downloads.dispose);
    const listing = FileEntry('New', fileId: 'new', sizeBytes: 99, itemId: 'episode', series: series);
    final row = <String, dynamic>{'id': 'older', 'itemId': 'episode', 'size': 5, 'original': 10, 'name': 'Old'};
    final local = downloads.playbackEntry(row, current: listing);
    expect((local.series?.key, local.fileId, local.sizeBytes), (key, 'older', 10));
    store.remember('episode', local, place);
    expect(downloads.playbackEntry(row).series?.key, key);

    const other = FileEntry('Other', fileId: 'other', sizeBytes: 99, itemId: 'another', series: series);
    store.learn(place, [other], wanted: {'other'});
    expect(downloads.playbackEntry({...row, 'id': 'other', 'itemId': null}).series?.key, key);
  });

  test('a provisional item or invalid key cannot create a series write', () {
    receive(page(1));
    const unknown = FileEntry(
      'Unknown',
      fileId: 'u',
      sizeBytes: 1,
      series: SeriesInfo(title: 'Unknown', key: 'short'),
    );
    store.remember('u', unknown, place);
    store.saveTracks('r', 'one', choice('en'), itemId: 'u');
    store.saveTracks('r', 'two', choice('ja'), itemId: WatchStore.provisionalId('x'));
    expect(store.unsent().changes.map((change) => change['type']), ['trackPref', 'trackPref']);
  });
}
