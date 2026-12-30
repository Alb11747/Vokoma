import 'dart:convert';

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

  Future<SyncClient> openFolder(WidgetTester tester, String kind, List<Map<String, Object?>> entries) async {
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
      '/api/roots/r1/entries': {'path': '', 'entries': entries},
    };
    final api = await Api.restore(
      MemoryTokenStore()
        ..session = StoredSession(server: Uri.https('media.example'), refreshToken: 'r', deviceId: 'd', username: null),
      client: MockClient((request) async {
        final answer = answers[request.url.path];
        if (answer == null) throw http.ClientException('offline');
        return http.Response.bytes(utf8.encode(jsonEncode(answer)), 200);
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
    await tester.tap(find.text('Mark watched'));
    await tester.pumpAndSettle();
    expect(sync.store.item('i-a.mkv')!.watched, isTrue);

    await tester.tap(find.text('Season 1 · Episode 1'));
    await tester.pumpAndSettle();
    expect(tester.widget<PlayerScreen>(find.byType(PlayerScreen)).file.name, 'a.mkv');
    expect(engines, hasLength(1));
    await leave(tester, sync);
  });
}
