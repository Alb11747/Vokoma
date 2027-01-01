import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vokoma/api/api.dart';
import 'package:vokoma/features/player/tracks.dart';
import 'package:vokoma/sync/sync_client.dart';
import 'package:vokoma/sync/watch_state.dart';
import 'package:vokoma/sync/native_watch_store.dart';

import 'fake_server.dart';

const id = '00000000-0000-4000-8000-000000000001';

Map<String, dynamic> remote({
  String name = 'first',
  int at = 100,
  String device = 'a',
  bool deleted = false,
  int position = 12,
}) => {
  'bookmarkId': id,
  'itemId': 'i',
  'positionMs': position,
  'name': name,
  'subfolder': null,
  'deleted': deleted,
  'at': at,
  'deviceId': device,
};

Map<String, dynamic> page({
  int cursor = 1,
  bool more = false,
  List<Map<String, dynamic>>? bookmarks = const [],
  List<WatchItem> items = const [],
}) => {
  'cursor': cursor,
  'more': more,
  'bookmarks': ?bookmarks,
  'trackPrefs': [],
  'items': items.map(FakeServer.itemJson).toList(),
  'serverTime': 100,
};

class ScriptedApi implements Api {
  ScriptedApi(this.pages);
  final List<Map<String, dynamic>> pages;
  final requests = <Map<String, Object?>>[];

  @override
  Future<Map<String, dynamic>> sync(Map<String, Object?> Function() body, {required Duration timeout}) async {
    requests.add(body());
    return pages.removeAt(0);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late WatchStore store;
  setUp(() {
    store = NativeWatchStore.inMemory()..now = () => 100;
    addTearDown(store.database.close);
  });

  bool receive(Map<String, dynamic> answer, [List<int> sent = const []]) =>
      store.apply(answer, sent: sent, clockOffset: 0);

  const place = MediaPlace('r', 'Sky', kind: 'anime');
  final skyKey = 's' * 43;
  FileEntry episode(String id, {int? season, String? key}) => FileEntry(
    'Sky $id.mkv',
    fileId: id,
    itemId: id,
    sizeBytes: 100,
    displayTitle: 'Stale listing',
    series: SeriesInfo(key: key ?? skyKey, title: 'Sky', season: season, episode: 1),
  );
  Map<String, dynamic> titles(String revision, String? title, {int cursor = 1}) => {
    ...page(cursor: cursor),
    'titleRevision': revision,
    'animeTitles': [
      if (title != null) ...[
        {'seriesKey': skyKey, 'season': null, 'title': title},
        {'seriesKey': skyKey, 'season': 0, 'title': 'Extras'},
      ],
    ],
  };

  test('title changes do not replay watch history, signal positions or select downloads', () async {
    receive(page(cursor: 17));
    store.remember('i', episode('i'), place);
    final watch = store.watchRevision;
    final api = ScriptedApi([
      titles('a', 'Night', cursor: 17),
      {...page(cursor: 17), 'titleRevision': 'a'},
      titles('b', 'Dawn', cursor: 17),
      page(cursor: 17),
      titles('b', 'Dawn', cursor: 17),
      titles('c', null, cursor: 17),
    ]);
    final client = SyncClient(api, store);
    addTearDown(client.close);
    final positions = <SyncedPosition>[];
    final subscription = client.positions.listen(positions.add);
    addTearDown(subscription.cancel);
    for (final expected in ['Night', 'Night', 'Dawn', null, 'Dawn', null]) {
      expect(await client.sync(), SyncResult.ok);
      expect(store.item('i')!.displayTitle, expected);
    }
    expect(api.requests.every((r) => r.containsKey('titleRevision') && r['since'] == 17), isTrue);
    expect(api.requests.map((r) => r['titleRevision']), [null, 'a', 'a', 'b', null, 'b']);
    expect(positions, isEmpty);
    expect(store.watchRevision, watch);
  });

  test('titles are scoped, atomic and offline even when the last bookmark disappears', () {
    final dir = Directory.systemTemp.createTempSync('title-test');
    addTearDown(() {
      NativeWatchStore.closeAll();
      dir.deleteSync(recursive: true);
    });
    WatchStore open() => NativeWatchStore.open(dir, server: Uri.https('media.example'), username: null);
    store = open();
    store.remember('i', episode('i'), place);
    receive(titles('a', 'Night')..['bookmarks'] = [remote()]);
    expect(store.bookmarks().single.item!.displayTitle, 'Night');
    store.deleteBookmark(id);
    receive({
      ...page(bookmarks: [remote(deleted: true, at: 200)]),
      'titleRevision': 'a',
    }, store.unsent().ids);
    expect(store.bookmarks(), isEmpty);
    store.remember('zero', episode('zero', season: 0), place);
    store.remember('two', episode('two', season: 2), place);
    store.remember('other', episode('other', key: 'other'), place);
    store.remember('stream', episode('stream'), const MediaPlace('r', '', kind: 'stream'));
    final provisional = WatchStore.provisionalId('later');
    store.remember(provisional, episode('later'), place);
    expect(store.item('zero')!.displayTitle, 'Extras');
    for (final other in ['two', 'other', 'stream']) {
      expect(store.item(other)!.displayTitle, isNull);
    }
    expect(store.item(provisional)!.displayTitle, 'Night');
    expect(store.seriesOf(provisional), isNull);
    store.learn(place, [episode('later')]);
    expect(store.item('later')!.displayTitle, 'Night');
    final bad = titles('b', null, cursor: 8)..['items'] = [{}];
    expect(() => receive(bad), throwsA(isA<TypeError>()));
    NativeWatchStore.closeAll();
    store = open();
    expect(store.database.userVersion, 2);
    expect(store.cursor, 1);
    expect(store.titleRevision, 'a');
    expect(store.item('i')!.displayTitle, 'Night');
    // The previous app consumed a watch page during a clear, leaving title metadata untouched.
    store.database.execute("UPDATE meta SET value=8 WHERE key='cursor'");
    expect(receive(titles('b', null, cursor: 8)), isFalse);
    store.remember('i', episode('i'), place);
    NativeWatchStore.closeAll();
    store = open();
    store.addBookmark('i', positionMs: 4);
    expect(store.bookmarks().single.item!.displayTitle, isNull);
    expect(store.titleRevision, 'b');
    expect(store.cursor, 8);
  });

  test('title replacement during paging preserves normal position, preference and delete acknowledgements', () {
    receive({
      ...titles('a', 'Night'),
      'bookmarks': [remote()],
      'seriesTrackPrefs': [],
    });
    store.remember('i', episode('i'), place);
    store.saveProgress('i', position: const Duration(seconds: 3), duration: const Duration(minutes: 20));
    store.saveTracks('r', 'Sky', TrackPreference()..audioLanguage = 'ja');
    store.saveTracks('r', 'Sky', TrackPreference()..audioLanguage = 'en', itemId: 'i');
    store.deleteBookmark(id);
    expect(store.recent().single.displayTitle, 'Night');
    final sent = store.unsent();
    expect(
      sent.changes.map((c) => c['type']),
      unorderedEquals(['position', 'trackPref', 'seriesTrackPref', 'bookmark']),
    );
    expect(sent.changes.singleWhere((c) => c['type'] == 'seriesTrackPref')['seriesKey'], skyKey);
    receive({...titles('b', 'Dawn', cursor: 2), 'more': true, 'seriesTrackPrefs': []}, sent.ids);
    expect(store.item('i')!.displayTitle, 'Dawn');
    expect(store.tracks('r', 'Sky', itemId: 'i').audioLanguage, 'en');
    expect(store.bookmarks(), isEmpty);
    expect(store.unsent().changes, isEmpty);
    receive({
      ...page(cursor: 3, bookmarks: [remote(deleted: true, at: 200)]),
      'titleRevision': 'b',
      'items': [
        {
          ...FakeServer.itemJson(FakeServer.newItem('i')),
          'series': episode('i').series!.toJson(),
          'position': {'positionMs': 3000, 'at': 100},
        },
      ],
      'seriesTrackPrefs': [
        {
          'seriesKey': skyKey,
          'at': 200,
          'choice': {'audioLanguage': 'fr', 'subtitles': <String, Object?>{}},
        },
      ],
      'trackPrefs': [
        {
          'rootId': 'r',
          'folder': 'Sky',
          'at': 100,
          'choice': {'audioLanguage': 'ja', 'subtitles': <String, Object?>{}},
        },
      ],
    });
    expect(store.bookmarks(), isEmpty);
    expect(store.recent().single.position!.ms, 3000);
    expect(store.recent().single.displayTitle, 'Dawn');
    expect(store.recent().single.file, isNull);
    expect(store.tracks('r', 'Sky').audioLanguage, 'ja');
    // The pending choice must give way to the newer server winner on the last page.
    expect(store.tracks('r', 'Sky', itemId: 'i').audioLanguage, 'fr');
    expect(store.hasUnsent, isFalse);
  });

  test('offline CRUD, UTF-16 bounds, wire shape and provisional file adoption', () {
    const file = FileEntry('Recording.ts', fileId: 'f', itemId: 'i', sizeBytes: 1);
    const place = MediaPlace('r', 'folder', kind: 'stream');
    final provisional = WatchStore.provisionalId('f');
    receive(page());
    store.remember(provisional, file, place);
    final b = store.addBookmark(provisional, positionMs: 0);
    expect(b.bookmarkId, matches(RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$')));
    expect(store.unsent().changes, isEmpty);
    expect(store.learn(place, [file]), isTrue);
    expect(store.item('i')!.isStream, isTrue);
    expect(store.folder('r', 'folder')['i']!.isStream, isTrue);
    expect(store.bookmarks(itemId: provisional).single.category, 'Streams');
    expect(store.bookmarks(itemId: 'other'), isEmpty);
    expect(store.unsent().changes.single, {
      'type': 'bookmark',
      'bookmarkId': b.bookmarkId,
      'itemId': 'i',
      'name': '',
      'subfolder': null,
      'positionMs': 0,
      'deleted': false,
      'at': 100,
    });
    void edit(int position, String name, String? folder) =>
        store.editBookmark(b.bookmarkId, positionMs: position, name: name, subfolder: folder);
    edit(23, '🔖' * 128, '🔖' * 64);
    expect(() => edit(-1, '', null), throwsRangeError);
    expect(() => edit(0, '🔖' * 129, null), throwsRangeError);
    expect(() => edit(0, '', '🔖' * 65), throwsRangeError);
    expect(() => edit(0, '', ''), throwsRangeError);
    expect(store.bookmarks().single.positionMs, 23);
    store.deleteBookmark(b.bookmarkId);
    edit(42, 'stale dialog', null);
    expect(store.bookmarks(), isEmpty);
    expect(store.unsent().changes.single['deleted'], isTrue);
  });

  test('invalid bookmark text never replaces a pending edit', () {
    receive(page(bookmarks: [remote()]));
    void edit(String name, String folder) => store.editBookmark(id, positionMs: 23, name: name, subfolder: folder);
    edit('🔖', 'clips');
    final before = store.unsent();
    expect(Bookmark.isValidText('🔖\ufffd'), isTrue);
    for (final invalid in ['a\u0000b', '\ud800', '\udfff', '\ud800x\udc00']) {
      expect(Bookmark.isValidText(invalid), isFalse);
      expect(() => edit(invalid, 'clips'), throwsArgumentError);
      expect(() => edit('name', invalid), throwsArgumentError);
      expect(() => store.addBookmark('i', positionMs: 0, name: invalid), throwsArgumentError);
      expect(() => store.addBookmark('i', positionMs: 0, subfolder: invalid), throwsArgumentError);
    }
    expect(store.unsent().ids, before.ids);
    expect(store.unsent().changes, before.changes);
    expect(store.bookmarks().single.name, '🔖');
  });

  test('bookmarks show pending positions, watched marks and resets for their own item', () {
    receive(page(bookmarks: [remote()], items: [FakeServer.newItem('i'), FakeServer.newItem('other')]));
    store.addBookmark('i', positionMs: 42);
    store.addBookmark('other', positionMs: 55);
    store.saveProgress('i', position: const Duration(seconds: 10), duration: const Duration(minutes: 20));
    store.mark('i', watched: true);
    final items = store.bookmarks().map((b) => b.item!).toList();
    expect(items.map((i) => i.position?.ms), [10000, 10000, null]);
    expect(items.map((i) => i.watched), [true, true, false]);
    store.now = () => 200;
    store.mark('i', watched: false);
    final reset = store.bookmarks(itemId: 'i');
    expect(reset.map((b) => b.item!.watched), [false, false]);
    expect(reset.map((b) => b.item!.markedUnwatchedAt), [200, 200]);
  });

  test('old server cannot starve watch changes or make another page necessary', () async {
    store.addBookmark('i', positionMs: 1);
    store.addBookmark('i', positionMs: 2);
    store.mark('i', watched: true);
    final batch = store.unsent(maxCount: 1, maxBytes: 1);
    expect(batch.changes.single['type'], 'markWatched');
    expect(batch.more, isFalse);
    final api = ScriptedApi([page(bookmarks: null)]);
    final client = SyncClient(api, store);
    addTearDown(client.close);
    expect(await client.sync(), SyncResult.ok);
    expect(api.requests, hasLength(1));
    expect(store.unsent().changes, isEmpty);
    expect(store.bookmarks().map((b) => b.positionMs), [1, 2]);
  });

  test('rollback in flight retains bookmarks and upgrade backfills before advancing again', () async {
    receive(page(cursor: 6));
    store.mark('i', watched: true);
    final b = store.addBookmark('i', positionMs: 42);
    final api = ScriptedApi([
      page(bookmarks: null, cursor: 7),
      page(cursor: 9),
      page(cursor: 3, more: true, bookmarks: [remote()]),
      page(
        cursor: 10,
        bookmarks: [
          {...remote(position: 42), 'bookmarkId': b.bookmarkId},
        ],
      ),
    ]);
    final client = SyncClient(api, store);
    addTearDown(client.close);
    expect(await client.sync(), SyncResult.ok);
    expect((api.requests.single['changes'] as List).length, 2);
    expect(store.unsent().changes, isEmpty);
    expect(store.bookmarks().single.bookmarkId, b.bookmarkId);
    expect(await client.sync(), SyncResult.ok);
    expect(api.requests.map((r) => r['since']), [6, 7, 0, 3]);
    expect((api.requests[1]['changes'] as List), isEmpty);
    expect((api.requests[2]['changes'] as List).single['bookmarkId'], b.bookmarkId);
    expect((api.requests.last['changes'] as List), isEmpty);
    expect(store.bookmarks().map((b) => b.positionMs), [12, 42]);
    expect(store.cursor, 10);
  });

  test('migration preserves v1 outbox and a restart resumes a paged backfill', () {
    final dir = Directory.systemTemp.createTempSync('bookmark-test');
    addTearDown(() {
      NativeWatchStore.closeAll();
      dir.deleteSync(recursive: true);
    });
    WatchStore open() => NativeWatchStore.open(dir, server: Uri.https('media.example'), username: null);
    store = open();
    receive(page(cursor: 17, bookmarks: null));
    store.mark('i', watched: true);
    // Recreate the previous layout in this generated database only.
    store.database
      ..execute('DROP TABLE bookmark; DROP INDEX change_bookmark; ALTER TABLE change DROP COLUMN bookmark_id;')
      ..execute("DELETE FROM meta WHERE key='bookmarkSupport'")
      ..userVersion = 1;
    NativeWatchStore.closeAll();
    store = open();
    expect(store.unsent().changes.single['type'], 'markWatched');
    final local = store.addBookmark('i', positionMs: 23);
    expect(receive(page(cursor: 18), store.unsent().ids), isTrue);
    NativeWatchStore.closeAll();
    store = open();
    expect(store.cursor, 0);
    expect(store.unsent().changes.single['bookmarkId'], local.bookmarkId);
    receive(page(cursor: 4, more: true, bookmarks: [remote()]), store.unsent().ids);
    NativeWatchStore.closeAll();
    store = open();
    expect(store.cursor, 4);
    expect(store.unsent().changes, isEmpty);
    expect(store.bookmarks(), hasLength(2));
    receive(
      page(
        cursor: 20,
        bookmarks: [
          {...remote(position: 23), 'bookmarkId': local.bookmarkId},
        ],
      ),
    );
    expect(store.cursor, 20);
    expect(store.bookmarks(), hasLength(2));
  });

  test('concurrent local edits survive older acknowledgements and losing edits revert', () {
    receive(page(bookmarks: [remote(at: 500)]));
    void edit(String name) => store.editBookmark(id, positionMs: 42, name: name, subfolder: null);
    edit('one');
    final first = store.unsent();
    edit('two');
    receive(page(cursor: 2), first.ids);
    expect(store.bookmarks().single.name, 'two');
    expect(store.unsent().changes.single['name'], 'two');
    receive(page(cursor: 3), store.unsent().ids);
    expect(store.bookmarks().single.name, 'first');
    store.deleteBookmark(id);
    receive(page(cursor: 4), store.unsent().ids);
    expect(store.bookmarks().single.name, 'first');
  });

  test('delete remains hidden through paging, older replays and same-clock ties', () {
    receive(page(bookmarks: [remote()]));
    store.deleteBookmark(id);
    receive(page(more: true), store.unsent().ids);
    expect(store.bookmarks(), isEmpty);
    expect(store.unsent().changes, isEmpty);
    receive(page(bookmarks: [remote(deleted: true)]));
    receive(
      page(
        bookmarks: [
          remote(name: 'z'),
          remote(at: 99, device: 'z'),
        ],
      ),
    );
    expect(store.bookmarks(), isEmpty);
    receive(
      page(
        bookmarks: [
          remote(device: 'b', position: 9),
          remote(device: 'b', position: 10),
        ],
      ),
    );
    expect(store.bookmarks().single.positionMs, 9, reason: 'JSON rank compares digit strings');
  });

  test('a concurrent tombstone hides an older pending edit without dropping it from the outbox', () {
    receive(page(bookmarks: [remote()]));
    store.editBookmark(id, positionMs: 15, name: 'offline', subfolder: null);
    receive(page(bookmarks: [remote(at: 200, deleted: true)]));
    expect(store.bookmarks(), isEmpty);
    expect(store.unsent().changes.single['name'], 'offline');
    receive(page(), store.unsent().ids);
    expect(store.bookmarks(), isEmpty);
  });

  test('malformed backfill rolls back the upgrade, cursor and acknowledgements together', () {
    receive(page(cursor: 6, bookmarks: null));
    store.addBookmark('i', positionMs: 3);
    store.mark('i', watched: true);
    final sent = store.unsent().ids;
    final bad = page(cursor: 7, bookmarks: [remote(), remote()..remove('name')]);
    expect(() => receive(bad, sent), throwsA(isA<TypeError>()));
    expect(store.cursor, 6);
    expect(store.unsent().ids, sent);
    expect(store.bookmarks().single.positionMs, 3);
    expect(receive(page(cursor: 7), sent), isTrue);
    expect(store.cursor, 0);
    expect(store.unsent().changes.single['type'], 'bookmark');
  });

  test('missing item and missing media remain listable as later pages arrive', () {
    receive(page(more: true, bookmarks: [remote()]));
    expect(store.bookmarks().single.item, isNull);
    receive(
      page(
        items: [
          const WatchItem(
            itemId: 'i',
            name: 'Recording',
            place: MediaPlace('r', '', kind: 'stream'),
          ),
        ],
      ),
    );
    final b = store.bookmarks().single;
    expect(b.item!.file, isNull);
    expect(b.category, 'Streams');
    receive(page(items: [FakeServer.newItem('i', kind: 'movie')]));
    expect(store.bookmarks().single.category, 'Anime');
  });
}
