import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vokoma/api/api.dart';
import 'package:vokoma/features/bookmarks/bookmarks_screen.dart';
import 'package:vokoma/features/browser/continue_watching.dart';
import 'package:vokoma/features/web/web_library_rows.dart';
import 'package:vokoma/sync/watch_state.dart';
import 'package:vokoma/sync/native_watch_store.dart';

void main() {
  late WatchStore store;
  late List<Bookmark> opened;
  final saved = <String>{};

  setUp(() {
    store = NativeWatchStore.inMemory();
    opened = [];
    saved.clear();
  });

  void video(String id, String name, {String? kind = 'anime'}) => store.remember(
    id,
    FileEntry('$name.mkv', fileId: 'f-$id', sizeBytes: 100, itemId: id),
    kind == null ? null : MediaPlace('r-$kind', '', kind: kind),
  );

  Future<void> show(WidgetTester tester, {Size size = const Size(800, 600), double textScale = 1}) async {
    tester.view
      ..physicalSize = size
      ..devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = textScale;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpWidget(
      MaterialApp(
        home: BookmarksScreen(store: store, isSaved: (b) => saved.contains(b.itemId), onOpen: opened.add),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, String text) async {
    await tester.tap(find.text(text));
    await tester.pumpAndSettle();
  }

  /// The titles of the rows on screen, from top to bottom.
  List<String> titles(WidgetTester tester) => [
    for (final tile in tester.widgetList<ListTile>(find.byType(ListTile))) (tile.title! as Text).data!,
  ];

  for (final width in [360.0, 1200.0]) {
    testWidgets('corrected siblings keep separate labels and open targets at width $width', (tester) async {
      const title = 'Night Sky and the Lost Observatory Beyond the Northern Lights';
      const place = MediaPlace('r', 'Sky', kind: 'anime');
      for (final number in [3, 4]) {
        final id = 'ep$number';
        final file = FileEntry(
          'Sky $number.mkv',
          fileId: id,
          itemId: id,
          sizeBytes: 10,
          series: SeriesInfo(key: 'sky', title: 'Sky', episode: number),
        );
        store.remember(id, file, place);
        store.addBookmark(id, positionMs: 12000, name: 'Look up');
        store.saveProgress(id, position: const Duration(minutes: 3), duration: const Duration(minutes: 22));
      }
      void snapshot(String revision, String? correction) => store.apply(
        {
          'cursor': 0,
          'items': [],
          'trackPrefs': [],
          'bookmarks': [],
          'titleRevision': revision,
          'animeTitles': [
            if (correction != null) {'seriesKey': 'sky', 'season': null, 'title': correction},
          ],
        },
        sent: [],
        clockOffset: 0,
      );
      snapshot('saved', title);
      await show(tester, size: Size(width, 800));
      await tap(tester, 'Anime');
      expect(find.text('Look up'), findsNWidgets(2));
      expect(find.text('0:12'), findsNWidgets(2));
      expect(find.text(title), findsNWidgets(2));
      for (final number in [3, 4]) {
        await tap(tester, 'Episode $number · Sky $number');
        expect(opened.last.itemId, 'ep$number');
      }
      snapshot('clear', null);
      await tester.pumpAndSettle();
      expect(find.text(title), findsNothing);
      expect(find.text('Sky 3'), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      snapshot('saved', title);
      final items = store.recent();
      final targets = <String>[];
      void open(WatchItem item) => targets.add(item.itemId);
      for (final web in [false, true]) {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: web
                    ? ContinueCards(items: items, onOpen: open, onOpenFolder: (_) => null)
                    : ContinueRow(items: items, isSaved: (_) => false, onOpen: open),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        for (final number in [3, 4]) {
          if (web) expect(find.text('Sky $number.mkv'), findsOneWidget);
          final label = web ? '$title · Episode $number' : 'Episode $number · Sky $number';
          await tester.ensureVisible(find.text(label));
          await tap(tester, label);
          expect(targets.last, 'ep$number');
        }
      }
    });
  }

  testWidgets('without bookmarks both folders are there and say so', (tester) async {
    await show(tester);
    expect(titles(tester), ['Anime', 'Streams', 'No bookmarks yet']);
    expect(find.text('0 bookmarks'), findsNWidgets(2));
    await tap(tester, 'Streams');
    expect(find.text('There are no bookmarks here.'), findsOneWidget);
  });

  testWidgets('subfolders stay within their kind, and bookmarks go by video and time', (tester) async {
    video('b', 'Show B');
    video('a', 'Show A');
    video('s', 'Recording', kind: 'stream');
    store
      ..addBookmark('b', positionMs: 1000, name: 'first of B')
      ..addBookmark('a', positionMs: 90000, name: 'late in A')
      ..addBookmark('a', positionMs: 5000)
      ..addBookmark('a', positionMs: 7000, name: 'a fight', subfolder: 'Fights')
      ..addBookmark('s', positionMs: 3661000, name: 'a boss', subfolder: 'Fights');
    await show(tester);
    expect(find.text('4 bookmarks'), findsOneWidget);
    expect(find.text('1 bookmark'), findsOneWidget);
    expect(find.text('Unknown videos'), findsNothing);

    await tap(tester, 'Anime');
    expect(titles(tester), ['Fights', '0:05', 'late in A', 'first of B']);
    await tap(tester, 'Fights');
    expect(find.text('Anime / Fights'), findsOneWidget);
    expect(titles(tester), ['a fight']);
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.pageBack();
    await tester.pumpAndSettle();

    await tap(tester, 'Streams');
    await tap(tester, 'Fights');
    expect(titles(tester), ['a boss']);
    expect(find.text('1:01:01'), findsOneWidget);
    await tap(tester, 'a boss');
    expect((opened.single.itemId, opened.single.positionMs), ('s', 3661000));
  });

  testWidgets('a video of unknown kind is not taken for anime, and moves once it is known', (tester) async {
    video('file:x', 'Old download', kind: null);
    store
      ..addBookmark('file:x', positionMs: 1000, name: 'no kind')
      ..addBookmark('elsewhere', positionMs: 2000, name: 'no video');
    await show(tester);
    expect(find.text('0 bookmarks'), findsNWidgets(2));
    await tap(tester, 'Unknown videos');
    expect(titles(tester), ['no video', 'no kind']);
    expect(find.text('Not known on this device yet'), findsOneWidget);

    video('elsewhere', 'A stream', kind: 'stream');
    store.notifyListeners();
    await tester.pumpAndSettle();
    expect(titles(tester), ['no kind']);
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tap(tester, 'Streams');
    expect(titles(tester), ['no video']);
  });

  testWidgets('a video that is gone is marked, unless a copy is saved here', (tester) async {
    video('a', 'Gone');
    video('b', 'Saved');
    store.database.execute('UPDATE item SET file_id=NULL,file_name=NULL,file_size=NULL');
    store
      ..addBookmark('a', positionMs: 1000, name: 'in gone')
      ..addBookmark('b', positionMs: 1000, name: 'in saved');
    saved.add('b');
    await show(tester);
    await tap(tester, 'Anime');
    Finder row(String title) => find.widgetWithText(ListTile, title);
    final missing = find.text('No longer on the server');
    expect(find.descendant(of: row('in gone'), matching: missing), findsOneWidget);
    expect(find.descendant(of: row('in saved'), matching: missing), findsNothing);
    expect(find.descendant(of: row('in saved'), matching: find.byIcon(Icons.offline_pin)), findsOneWidget);
  });

  testWidgets('an open folder follows changes and its last bookmark can go', (tester) async {
    video('a', 'Show');
    final bookmark = store.addBookmark('a', positionMs: 1000, name: 'one', subfolder: 'Later');
    await show(tester);
    await tap(tester, 'Anime');
    await tap(tester, 'Later');
    store.deleteBookmark(bookmark.bookmarkId);
    await tester.pumpAndSettle();
    expect(find.text('There are no bookmarks here.'), findsOneWidget);
  });

  testWidgets('long names fit a small phone with large text and stay accessible', (tester) async {
    final semantics = tester.ensureSemantics();
    final long = 'A very long name ' * 7;
    video('a', long);
    store
      ..addBookmark('a', positionMs: 1000, name: long)
      ..addBookmark('a', positionMs: 2000, name: 'x', subfolder: long.trim());
    saved.add('a');
    await show(tester, size: const Size(320, 480), textScale: 2);
    await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
    await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
    await tap(tester, 'Anime');
    await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
    await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
    await tap(tester, long.trim());
    expect(find.text('x'), findsOneWidget);
    expect(tester.takeException(), isNull);
    semantics.dispose();
  });
}
