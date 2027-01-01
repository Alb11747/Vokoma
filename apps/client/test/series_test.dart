import 'dart:convert';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vokoma/api/api.dart';
import 'package:vokoma/api/token_store.dart';
import 'package:vokoma/features/browser/browser_screen.dart';
import 'package:vokoma/features/player/player_screen.dart';
import 'package:vokoma/features/player/player_settings.dart';
import 'package:vokoma/sync/sync_client.dart';
import 'package:vokoma/sync/native_watch_store.dart';

import 'fake_engine.dart';
import 'fake_server.dart';

Map<String, Object?> file(String name, [Map<String, Object?>? series]) => {
  'type': 'file',
  'name': name,
  'fileId': 'f-$name',
  'itemId': 'i-$name',
  'sizeBytes': 100,
  if (series != null) 'series': {'key': 'opaque', 'title': 'Example Show', ...series},
};

void main() {
  test('details name the season, the episode and the kind of special', () {
    String? details(Map<String, Object?> series) =>
        SeriesInfo.fromJson({'key': 'k', 'title': 'Example Show', ...series}).details;
    expect(details({}), isNull);
    expect(details({'season': 2}), 'Season 2');
    expect(details({'episode': 3}), 'Episode 3');
    expect(details({'season': 2, 'episode': 3}), 'Season 2 · Episode 3');
    expect(details({'season': 1, 'episode': 3.0}), 'Season 1 · Episode 3');
    expect(details({'season': 1, 'episode': 12.5}), 'Season 1 · Episode 12.5');
    expect(details({'season': 1, 'episode': 0}), 'Season 1 · Episode 0');
    expect(details({'season': 0, 'episode': 1}), 'Special 1');
    expect(details({'season': 0, 'episode': 1, 'special': 'ova'}), 'OVA 1');
    expect(details({'season': 2, 'episode': 1, 'special': 'ova'}), 'Season 2 · OVA 1');
    expect(details({'special': 'ona'}), 'ONA');
    expect(details({'special': 'special'}), 'Special');
    expect(details({'special': 'extra'}), 'Extra');
    expect(details({'special': 'opening', 'episode': 2}), 'Opening 2');
    expect(details({'special': 'ending'}), 'Ending');
    expect(details({'special': 'from a newer server'}), 'Special');
  });

  Future<SyncClient> openFolder(
    WidgetTester tester,
    String kind,
    List<Map<String, Object?>> entries, {
    http.Response Function(http.Request)? edit,
    VoidCallback? onSync,
    String folder = '',
  }) async {
    SharedPreferences.setMockInitialValues({});
    PlayerSettings.reset();
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      SecureTokenStore.channel,
      (_) async => jsonEncode({'skipped': 0, 'items': <Object>[], 'folders': <String, Object>{}}),
    );
    addTearDown(() => messenger.setMockMethodCallHandler(SecureTokenStore.channel, null));
    final answers = <String, Object>{
      '/api/auth/refresh': {'accessToken': 'a', 'expiresInSeconds': 900, 'refreshToken': 'r', 'deviceId': 'd'},
      '/api/roots': {
        'roots': [
          {'id': 'r1', 'name': 'Media', 'kind': kind},
        ],
      },
      '/api/roots/r1/entries': {'path': folder, 'entries': entries},
    };
    final api = await Api.restore(
      MemoryTokenStore()
        ..session = StoredSession(server: Uri.https('media.example'), refreshToken: 'r', deviceId: 'd', username: null),
      client: MockClient((request) async {
        if (request.url.path == '/api/anime-title' && edit != null) return edit(request);
        if (request.url.path == '/api/sync') onSync?.call();
        final answer = answers[request.url.path];
        if (answer == null) throw http.ClientException('offline');
        return http.Response.bytes(
          utf8.encode(jsonEncode(answer)),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }),
    );
    final sync = SyncClient(api!, NativeWatchStore.inMemory());
    await tester.pumpWidget(
      MaterialApp(
        home: BrowserScreen(api: api, sync: sync, onSignedOut: (_) => fail('signed out'), unmetered: () async => true),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ListTile, 'Media'));
    await tester.pumpAndSettle();
    return sync;
  }

  Future<void> leave(WidgetTester tester, SyncClient sync) async {
    await tester.pumpWidget(const SizedBox.shrink());
    sync.close();
    await tester.pump(const Duration(seconds: 1));
  }

  /// The texts of each row, from top to bottom.
  List<List<String?>> rows(WidgetTester tester) => [
    for (final tile in find.descendant(of: find.byType(ListView), matching: find.byType(ListTile)).evaluate())
      [
        for (final text in find.descendant(of: find.byWidget(tile.widget), matching: find.byType(Text)).evaluate())
          (text.widget as Text).data,
      ],
  ];

  testWidgets('a folder shows series details above file names, in the order of the server', (tester) async {
    final sync = await openFolder(tester, 'anime', [
      {'type': 'folder', 'name': 'Extras'},
      file('b.mkv', {'season': 1, 'episode': 2}),
      file('a.mkv', {'season': 1, 'episode': 1}),
      file('ova.mkv', {'episode': 1, 'special': 'ova'}),
      file('movie.mkv', {}),
      file('unknown.mkv'),
    ]);
    expect(rows(tester), [
      ['Extras'],
      ['Example Show', 'Season 1 · Episode 2', 'b.mkv', '100 B'],
      ['Example Show', 'Season 1 · Episode 1', 'a.mkv', '100 B'],
      ['Example Show', 'OVA 1', 'ova.mkv', '100 B'],
      ['Example Show', 'movie.mkv', '100 B'],
      ['unknown.mkv', '100 B'],
    ]);
    await leave(tester, sync);
  });

  testWidgets('streams and an older server show file names as before', (tester) async {
    final sync = await openFolder(tester, 'stream', [file('recording.ts')]);
    expect(rows(tester), [
      ['recording.ts', '100 B'],
    ]);
    await leave(tester, sync);
  });

  testWidgets('a file with series details still has its menu and plays under its file name', (tester) async {
    final engines = <FakeEngine>[];
    PlayerScreen.createEngine = () {
      final engine = FakeEngine()..duration = const Duration(minutes: 24);
      engines.add(engine);
      return engine;
    };
    final sync = await openFolder(tester, 'anime', [
      file('a.mkv', {'season': 1, 'episode': 1}),
    ]);
    await tester.longPress(find.text('Season 1 · Episode 1'));
    await tester.pumpAndSettle();
    expect(find.text('Edit display title'), findsNothing);
    await tester.tap(find.text('Mark watched'));
    await tester.pumpAndSettle();
    expect(sync.store.item('i-a.mkv')!.watched, isTrue);

    await tester.tap(find.text('Season 1 · Episode 1'));
    await tester.pumpAndSettle();
    expect(tester.widget<PlayerScreen>(find.byType(PlayerScreen)).file.name, 'a.mkv');
    expect(engines, hasLength(1));
    await leave(tester, sync);
  });

  Future<void> editTitle(WidgetTester tester, String name, {bool desktop = false}) async {
    if (desktop) {
      await tester.tap(find.text(name), kind: PointerDeviceKind.mouse, buttons: kSecondaryMouseButton);
    } else {
      await tester.longPress(find.text(name));
    }
    await tester.pumpAndSettle();
    await tester.tap(find.text('Edit display title'));
    await tester.pumpAndSettle();
  }

  testWidgets('unknown seasons share the correction, with explicit scope and no optimistic update', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    const name = 'Sky [S01] - 01.mkv';
    final entries = [
      for (final season in ['S01', 'S02'])
        {
          ...file('Sky [$season] - 01.mkv', {'title': 'Sky', 'episode': 1}),
          'displayTitle': null,
        },
    ];
    var attempts = 0;
    final syncAttempts = <int>[];
    final sync = await openFolder(
      tester,
      'anime',
      entries,
      folder: 'Winter',
      onSync: () => syncAttempts.add(attempts),
      edit: (request) {
        expect(request.method, 'PUT');
        expect(request.headers['Authorization'], 'Bearer a');
        expect(request.url.hasQuery, isFalse);
        final body = jsonDecode(utf8.decode(request.bodyBytes)) as Map<String, dynamic>;
        expect(body, {
          'itemId': 'i-$name',
          'seriesKey': 'opaque',
          'season': null,
          'title': attempts == 2 ? null : '夜空',
        });
        if (attempts++ == 0) throw http.ClientException('offline');
        for (final entry in entries) {
          entry['displayTitle'] = body['title'];
        }
        return http.Response('{}', 200);
      },
    );
    await editTitle(tester, name);
    expect(find.text('Media / Winter'), findsOneWidget);
    expect(find.text('Parsed as Sky'), findsOneWidget);
    expect(find.text('Season unknown'), findsOneWidget);
    expect(find.textContaining('without a detected season'), findsOneWidget);
    expect(find.textContaining('specials and future additions'), findsOneWidget);
    await tester.enterText(find.byType(TextField), '  ');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(attempts, 0);
    await tester.enterText(find.byType(TextField), '  夜空  ');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Check your connection'), findsOneWidget);
    expect(find.byType(AlertDialog), findsOneWidget);
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(find.text('夜空'), findsNWidgets(2));
    expect(find.text(name), findsOneWidget);
    await editTitle(tester, name);
    expect(find.text('Saved title: 夜空'), findsOneWidget);
    await tester.tap(find.text('Clear'));
    await tester.pumpAndSettle();
    expect(find.text('Sky'), findsNWidgets(2));
    expect(attempts, 3);
    expect(syncAttempts, containsAllInOrder([2, 3]));
    await leave(tester, sync);
  });

  testWidgets('right-click replaces a saved season zero title and keeps episode details', (tester) async {
    const name = 'Sky S00E03.mkv';
    final entry = {
      ...file(name, {'title': 'Sky', 'season': 0, 'episode': 3}),
      'displayTitle': 'Night Sky',
    };
    final sync = await openFolder(
      tester,
      'anime',
      [entry],
      edit: (request) {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        expect(body['season'], 0);
        entry['displayTitle'] = body['title'];
        return http.Response('{}', 200);
      },
    );
    await editTitle(tester, name, desktop: true);
    expect(find.text('Season 0'), findsOneWidget);
    expect(find.text('Saved title: Night Sky'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'Sky at Dusk');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(rows(tester).single, ['Sky at Dusk', 'Special 3', name, '100 B']);
    await leave(tester, sync);
  });
}
