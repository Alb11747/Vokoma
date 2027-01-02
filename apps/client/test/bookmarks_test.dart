import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vokoma/api/api.dart';
import 'package:vokoma/engine/player_engine.dart';
import 'package:vokoma/features/player/bookmarks.dart';
import 'package:vokoma/features/player/player_screen.dart';
import 'package:vokoma/features/player/player_settings.dart';
import 'package:vokoma/features/player/touch/seek_bar.dart';
import 'package:vokoma/platform/player_host.dart';
import 'package:vokoma/sync/sync_client.dart';
import 'package:vokoma/sync/watch_state.dart';
import 'package:vokoma/sync/native_watch_store.dart';

import 'fake_engine.dart';

/// No server: every request fails.
class _Offline implements Api {
  @override
  String get deviceId => 'here';
  @override
  Future<Map<String, dynamic>> readMetadata(String fileId) async => throw const ApiException(503, 'offline', '');
  @override
  dynamic noSuchMethod(Invocation invocation) => throw const ApiException(503, 'offline', '');
}

class _Sync extends SyncClient {
  _Sync(WatchStore store) : super(_Offline(), store);
  int calls = 0;
  @override
  Future<SyncResult> sync() async {
    calls++;
    return SyncResult.ok;
  }
}

void main() {
  late FakeEngine engine;
  late WatchStore store;
  late _Sync sync;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    PlayerSettings.reset();
    store = NativeWatchStore.inMemory();
    sync = _Sync(store);
    engine = FakeEngine()..duration = const Duration(minutes: 20);
    final create = PlayerScreen.createEngine;
    PlayerScreen.createEngine = () => engine;
    addTearDown(() => PlayerScreen.createEngine = create);
  });

  Future<void> open(
    WidgetTester tester, {
    Size size = const Size(800, 600),
    bool stream = false,
    bool play = false,
    MediaPlace? place,
  }) async {
    tester.view
      ..physicalSize = size
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final settings = await PlayerSettings.load();
    await tester.pumpWidget(
      MaterialApp(
        home: PlayerScreen(
          api: _Offline(),
          file: const FileEntry('Episode 1.mkv', fileId: 'f1', sizeBytes: 100, itemId: 'i1'),
          localFile: stream ? null : Uri.file('/videos/Episode 1.mkv'),
          releasePlayback: () {},
          settings: settings,
          sync: sync,
          itemId: 'i1',
          place: place,
          start: const Duration(minutes: 5),
          play: play,
        ),
      ),
    );
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    // Leaves no timers behind.
    addTearDown(sync.close);
  }

  for (final play in [true, false]) {
    testWidgets('offline open failure offers Back and retries at the requested position with play=$play', (
      tester,
    ) async {
      engine.throwOnOpen = true;
      await open(tester, play: play);
      expect(find.byType(CannotPlayPanel), findsOneWidget);
      expect(find.text('Back'), findsOneWidget);
      expect(find.byType(SnackBar), findsNothing);
      engine.throwOnOpen = false;
      await tester.tap(find.text('Try again'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(find.byType(CannotPlayPanel), findsNothing);
      expect(engine.calls.where((c) => c == 'open Episode 1.mkv 300'), hasLength(2));
      expect(engine.playing, play);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  Future<void> openPanel(WidgetTester tester) async {
    await tester.tap(find.byTooltip('Bookmarks'));
    await tester.pumpAndSettle();
  }

  final name = find.widgetWithText(TextFormField, 'Name (optional)');
  final subfolder = find.widgetWithText(TextFormField, 'Subfolder (optional)');

  testWidgets('section keys read current item bookmarks and ignore the editor', (tester) async {
    await open(tester);
    store
      ..addBookmark('i2', positionMs: 301000)
      ..addBookmark('i1', positionMs: 320000);
    engine.chapters = const [Chapter(start: Duration(seconds: 340))];
    engine.tracks = const [
      MediaTrack(id: '1', kind: TrackKind.audio, language: 'eng', isSelected: true),
      MediaTrack(id: '2', kind: TrackKind.audio, language: 'jpn'),
    ];
    Future<void> next() async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.pageDown);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    }

    engine.calls.clear();
    await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
    await next();
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
    await next();
    expect(engine.calls, isEmpty);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
    await tester.pump();
    await next();
    expect(engine.calls, ['audio 2', 'settle 320 exact']);
    engine.finishSeek();
  });

  testWidgets('B stores the place of the key press only after Save', (tester) async {
    await open(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
    // Also a second press before the dialog has the focus.
    await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
    await tester.pumpAndSettle();
    expect(find.text('Add bookmark'), findsOneWidget);
    expect(store.bookmarks(), isEmpty);
    engine
      ..position = const Duration(minutes: 6)
      ..positions.add(const Duration(minutes: 6));
    await tester.enterText(name, '  Best part ');
    await tester.enterText(subfolder, ' Funny ');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    final saved = store.bookmarks(itemId: 'i1').single;
    expect((saved.positionMs, saved.name, saved.subfolder), (5 * 60000, 'Best part', 'Funny'));
    expect(sync.calls, 1);
    expect(tester.widget<SeekBar>(find.byType(SeekBar)).bookmarks.single.name, 'Best part');

    await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
    await tester.pumpAndSettle();
    expect(find.text('Add bookmark'), findsOneWidget, reason: 'the player has the focus again');
  });

  testWidgets('Escape and Cancel store nothing, and typing does not control the player', (tester) async {
    await open(tester);
    engine.calls.clear();
    await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.sendKeyEvent(LogicalKeyboardKey.bracketRight);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('Add bookmark'), findsNothing);
    expect(find.byType(PlayerScreen), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
    await tester.pumpAndSettle();
    await tester.enterText(name, 'x');
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(engine.calls, isEmpty);
    expect(store.bookmarks(), isEmpty);
    expect(sync.calls, 0);
  });

  testWidgets('a held key and a modified key do not open the editor', (tester) async {
    await open(tester);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyB);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.keyB);
    await tester.pumpAndSettle();
    expect(find.text('Add bookmark'), findsNothing);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyB);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(find.text('Add bookmark'), findsNothing);
  });

  testWidgets('names are limited in UTF-16 units, and an empty subfolder is none', (tester) async {
    await open(tester);
    await openPanel(tester);
    expect(find.text('No bookmarks in this video yet.'), findsOneWidget);
    await tester.tap(find.text('Add'));
    await tester.pumpAndSettle();
    await tester.enterText(name, '😀' * 129);
    await tester.enterText(subfolder, 'x' * 129);
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(find.text('Use at most 256 characters.'), findsOneWidget);
    expect(find.text('Use at most 128 characters.'), findsOneWidget);
    expect(store.bookmarks(), isEmpty);
    await tester.enterText(name, '😀' * 128);
    await tester.enterText(subfolder, '  ');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(store.bookmarks().single.name, '😀' * 128);
    expect(store.bookmarks().single.subfolder, isNull);
  });

  testWidgets('text that cannot be stored is refused and stays in the editor', (tester) async {
    store.addBookmark('i1', positionMs: 1000, name: 'Old');
    await open(tester);
    await openPanel(tester);
    await tester.tap(find.byTooltip('Edit Old'));
    await tester.pumpAndSettle();
    final fields = [name, subfolder].map((f) => tester.widget<TextFormField>(f).controller!).toList();
    fields[0].text = 'My long name\u0000';
    fields[1].text = 'Folder\u0000';
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(find.text('This has a character that cannot be saved.'), findsNWidgets(2));
    expect(fields[0].text, 'My long name\u0000');
    expect(store.bookmarks().single.name, 'Old');
    fields[0].text = 'My long name 😀';
    fields[1].text = '';
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(store.bookmarks().single.name, 'My long name 😀');
    expect(sync.calls, 1);
  });

  testWidgets('the panel lists this video by time and jumps', (tester) async {
    store
      ..addBookmark('i1', positionMs: 600000, name: 'Later', subfolder: 'Funny')
      ..addBookmark('i1', positionMs: 60000)
      ..addBookmark('i2', positionMs: 1000, name: 'Other video');
    await open(tester);
    await openPanel(tester);
    expect(find.text('Other video'), findsNothing);
    expect(find.text('10:00  ·  Funny'), findsOneWidget);
    expect(tester.getTopLeft(find.text('1:00')).dy, lessThan(tester.getTopLeft(find.text('Later')).dy));
    await tester.tap(find.text('Later'));
    await tester.pumpAndSettle();
    expect(engine.calls.last, 'settle 600 exact');
    expect(find.byType(BookmarkPanel), findsNothing);
    expect(sync.calls, 0);
    engine.finishSeek();
  });

  testWidgets('editing keeps the place unless asked, and offers subfolders', (tester) async {
    store
      ..addBookmark('i1', positionMs: 60500, name: 'Old')
      ..addBookmark('i2', positionMs: 1000, subfolder: 'Funny');
    await open(tester);
    await openPanel(tester);
    await tester.tap(find.byTooltip('Edit Old'));
    await tester.pumpAndSettle();
    await tester.enterText(name, 'New');
    await tester.tap(find.widgetWithText(ActionChip, 'Funny'));
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    var saved = store.bookmarks(itemId: 'i1').single;
    expect((saved.positionMs, saved.name, saved.subfolder), (60500, 'New', 'Funny'));
    expect(find.text('New'), findsOneWidget, reason: 'the open panel follows the store');

    await tester.tap(find.byTooltip('Edit New'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Use current position'));
    await tester.enterText(subfolder, '');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    saved = store.bookmarks(itemId: 'i1').single;
    expect((saved.positionMs, saved.subfolder), (300000, null));
    expect(sync.calls, 2);
  });

  testWidgets('an edit of a bookmark deleted meanwhile says so', (tester) async {
    final bookmark = store.addBookmark('i1', positionMs: 1000, name: 'Gone');
    await open(tester);
    await openPanel(tester);
    await tester.tap(find.byTooltip('Edit Gone'));
    await tester.pumpAndSettle();
    store.deleteBookmark(bookmark.bookmarkId);
    await tester.pump();
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(find.text('This bookmark was deleted on another device.'), findsOneWidget);
    expect(store.bookmarks(), isEmpty);
  });

  testWidgets('deleting asks first', (tester) async {
    store.addBookmark('i1', positionMs: 1000, name: 'Mine');
    await open(tester);
    await openPanel(tester);
    await tester.tap(find.byTooltip('Delete Mine'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(store.bookmarks(), hasLength(1));
    await tester.tap(find.byTooltip('Delete Mine'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
    await tester.pumpAndSettle();
    expect(store.bookmarks(), isEmpty);
    expect(sync.calls, 1);
    expect(find.text('No bookmarks in this video yet.'), findsOneWidget);
    expect(tester.widget<SeekBar>(find.byType(SeekBar)).bookmarks, isEmpty);
  });

  testWidgets('the seek bar marks bookmarks and names the one under the mouse', (tester) async {
    store
      ..addBookmark('i1', positionMs: 600000, name: 'Middle')
      ..addBookmark('i1', positionMs: 9000000, name: 'Past the end');
    await open(tester);
    final bar = tester.getRect(find.byType(SeekBar));
    Finder paint() => find.descendant(of: find.byType(SeekBar), matching: find.byType(CustomPaint));
    expect(paint(), paints..path(color: Theme.of(tester.element(find.byType(SeekBar))).colorScheme.tertiary));
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    await mouse.moveTo(bar.center);
    await tester.pump();
    expect(find.textContaining('Middle'), findsOneWidget);
    await mouse.moveTo(bar.center + const Offset(40, 0));
    await tester.pump();
    expect(find.textContaining('Middle'), findsNothing);
  });

  group('while streaming,', () {
    // The media proxy opens a real socket.
    Future<void> io(WidgetTester tester) async {
      for (var i = 0; i < 5; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    Future<void> leave(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox.shrink());
      await io(tester);
    }

    int opened() => engine.calls.where((c) => c.startsWith('open')).length;
    String text(WidgetTester tester, Finder field) => tester.widget<TextFormField>(field).controller!.text;
    final editor = find.byType(TextFormField);

    testWidgets('audio and section keys wait for the reopened stream to be ready', (tester) async {
      const place = MediaPlace('r1', 'Season 1', kind: 'anime');
      await open(tester, stream: true, place: place);
      await io(tester);
      store.addBookmark('i1', positionMs: 320000);
      final phone = tester.state(find.byType(PlayerScreen)) as PlayerHostEvents;
      phone.onNetwork(false);
      await tester.pumpAndSettle();
      engine.opens = false;
      await tester.tap(find.text('Stream this time'));
      await io(tester);
      expect(opened(), 2);

      // The engine can expose tracks before it signals that opening is complete.
      engine.tracks = const [
        MediaTrack(id: '1', kind: TrackKind.audio, language: 'eng', isSelected: true),
        MediaTrack(id: '2', kind: TrackKind.audio, language: 'jpn'),
      ];
      Future<void> shifted(LogicalKeyboardKey key) async {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyEvent(key);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      }

      engine.calls.clear();
      await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
      await shifted(LogicalKeyboardKey.keyA);
      await shifted(LogicalKeyboardKey.pageDown);
      await shifted(LogicalKeyboardKey.pageUp);
      await tester.pump();
      expect(engine.calls, isEmpty);
      expect(store.tracks(place.rootId, place.folder).audioLanguage, isNull);

      engine.tracksOpened.add(engine.tracks);
      await tester.pumpAndSettle();
      engine.calls.clear();
      await shifted(LogicalKeyboardKey.keyA);
      await shifted(LogicalKeyboardKey.pageDown);
      await tester.pump();
      expect(store.tracks(place.rootId, place.folder).audioLanguage, 'ja');
      expect(engine.calls, ['audio 2', 'settle 320 exact']);
      engine.finishSeek();
      await leave(tester);
    });

    testWidgets('a new bookmark outlasts the question about mobile data', (tester) async {
      await open(tester, stream: true);
      await io(tester);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
      await tester.pumpAndSettle();
      await tester.enterText(name, 'Best part');
      await tester.enterText(subfolder, 'Funny');
      engine
        ..position = const Duration(minutes: 6)
        ..positions.add(const Duration(minutes: 6));
      final phone = tester.state(find.byType(PlayerScreen)) as PlayerHostEvents;
      // Twice: the draft also survives when the editor was opened again.
      for (var i = 0; i < 2; i++) {
        phone.onNetwork(false);
        await tester.pumpAndSettle();
        expect(editor, findsNothing);
        expect(find.text('Stream this time').hitTestable(), findsOneWidget);
        expect((opened(), store.bookmarks().length), (i + 1, 0), reason: 'waits for the answer');
        await tester.tap(find.text('Stream this time'));
        await io(tester);
        expect(opened(), i + 2);
        expect((text(tester, name), text(tester, subfolder)), ('Best part', 'Funny'));
        expect(find.text('At 5:00'), findsOneWidget);
        phone.onNetwork(true);
        await tester.pumpAndSettle();
      }
      expect(store.bookmarks(), isEmpty);
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      final saved = store.bookmarks().single;
      expect((saved.positionMs, saved.name, saved.subfolder), (300000, 'Best part', 'Funny'));
      await leave(tester);
    });

    testWidgets('an edit outlasts a lost connection, and Cancel still drops it', (tester) async {
      store.addBookmark('i1', positionMs: 1000, name: 'Old', subfolder: 'Funny');
      await open(tester, stream: true);
      await io(tester);
      Future<void> lose() async {
        engine
          ..ended = true
          ..states.add(EngineState.ended);
        await tester.pumpAndSettle();
        expect(editor, findsNothing);
        expect(find.text('No connection'), findsOneWidget);
      }

      Future<void> retry() async {
        await tester.tap(find.text('Try again'));
        await io(tester);
      }

      await openPanel(tester);
      await tester.tap(find.byTooltip('Edit Old'));
      await tester.pumpAndSettle();
      await tester.enterText(name, 'New');
      await tester.enterText(subfolder, '');
      await tester.tap(find.text('Use current position'));
      await lose();
      expect(store.bookmarks().single.name, 'Old');
      await retry();
      expect(find.text('Edit bookmark'), findsOneWidget);
      expect((text(tester, name), text(tester, subfolder)), ('New', ''));
      expect(find.text('At 5:00'), findsOneWidget);

      // Lost while the cancelled editor is still fading out.
      await tester.tap(find.text('Cancel'));
      await tester.pump(const Duration(milliseconds: 20));
      await lose();
      await retry();
      expect(editor, findsNothing);
      expect(store.bookmarks().single.name, 'Old');
      expect(sync.calls, 0);
      await leave(tester);
    });
  });

  testWidgets('touch targets are large enough and labelled on a narrow phone', (tester) async {
    final semantics = tester.ensureSemantics();
    store.addBookmark('i1', positionMs: 1000, name: 'A long name ' * 10, subfolder: 'Folder ' * 10);
    await open(tester, size: const Size(360, 640));
    await openPanel(tester);
    await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
    await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
    await tester.tap(find.text('Add'));
    await tester.pumpAndSettle();
    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('Save').hitTestable(), findsOneWidget);
    semantics.dispose();
  });
}
