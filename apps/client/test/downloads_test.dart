import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vokoma/api/api.dart';
import 'package:vokoma/features/browser/browser_screen.dart';
import 'package:vokoma/api/token_store.dart';
import 'package:vokoma/features/downloads/downloads.dart';
import 'package:vokoma/sync/sync_client.dart';
import 'package:vokoma/sync/watch_store.dart';
import 'package:vokoma/updates/update_service.dart';

import 'fake_server.dart';

void main() {
  test('prefetch follows server order and skips existing files and unknown anchors', () {
    final folder = <Json>[
      for (final id in ['1', '2', '10', '11', '12']) {'id': id},
    ];
    expect(nextFiles(folder, null, 3, {}), folder.take(3));
    expect(nextFiles(folder, '1', 2, {'10'}), [folder[1]]);
    expect(nextFiles(folder, '1', 2, {'2', '10'}), isEmpty);
    expect(nextFiles(folder, 'gone', 2, {}), isEmpty);
    expect(nextFiles(folder, '12', 2, {}), isEmpty);
  });

  test('only completed downloads bypass the media proxy', () {
    final path = File('local video.ts').absolute.path;
    expect(playbackFile({'status': 'completed', 'path': path})?.toFilePath(), path);
    expect(playbackFile({'status': 'active', 'path': path}), isNull);
    expect(playbackFile(null), isNull);
  });

  testWidgets('playback reserves once while checking storage and releases on a missing copy', (tester) async {
    final store = MemoryTokenStore()
      ..session = StoredSession(server: Uri.https('media.example'), refreshToken: 'r', deviceId: 'd');
    final api = (await Api.restore(store))!;
    addTearDown(api.close);
    final sync = SyncClient(api, WatchStore.inMemory());
    final downloads = Downloads(api.server, sync.store);
    addTearDown(downloads.dispose);
    final pending = Completer<String>();
    final messenger = tester.binding.defaultBinaryMessenger;
    var calls = 0;
    messenger.setMockMethodCallHandler(SecureTokenStore.channel, (_) {
      calls++;
      return pending.future;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(SecureTokenStore.channel, null));
    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: Text('Play'))));
    final context = tester.element(find.text('Play'));
    Future<void> tap() => playFile(
      context,
      api,
      const FileEntry('Movie.ts', fileId: 'a', sizeBytes: 10),
      downloads,
      sync: sync,
      requireLocal: true,
    );
    final first = tap();
    expect(UpdateService.instance.playerOpen, isTrue);
    final second = tap();
    pending.complete(jsonEncode({'items': [], 'skipped': 0}));
    await Future.wait([first, second]);
    expect(calls, 1);
    expect(UpdateService.instance.playerOpen, isFalse);
    await tester.pump();
    expect(find.textContaining('Local copy unavailable'), findsOneWidget);
  });

  testWidgets('stored session opens Downloads without a server and sends queue controls', (tester) async {
    final store = MemoryTokenStore()
      ..session = StoredSession(
        server: Uri(scheme: 'https', host: 'media.example'),
        refreshToken: 'r',
        deviceId: 'd',
      );
    final pending = Completer<http.Response>();
    final api = (await Api.restore(store, client: MockClient((_) => pending.future)))!;
    addTearDown(api.close);

    final actions = <String>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SecureTokenStore.channel, (call) async {
      final args = jsonDecode(call.arguments as String) as Json;
      actions.add(args['action']);
      return jsonEncode({
        'skipped': 0,
        'items': [
          {
            'id': 'a',
            'name': 'Movie.ts',
            'size': 500,
            'bytes': 100,
            'status': actions.last == 'pause' ? 'paused' : 'active',
          },
        ],
      });
    });
    addTearDown(() => messenger.setMockMethodCallHandler(SecureTokenStore.channel, null));

    await tester.pumpWidget(
      MaterialApp(
        home: BrowserScreen(
          api: api,
          sync: SyncClient(api, WatchStore.inMemory()),
          onSignedOut: (_) => fail("unexpected logout"),
        ),
      ),
    );
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    await tester.tap(find.byTooltip('Downloads'));
    await tester.pumpAndSettle();
    expect(find.text('Unmetered Wi-Fi required'), findsOneWidget);
    expect(find.text('100 B / 500 B'), findsOneWidget);
    await tester.tap(find.byTooltip('Pause'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Resume'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Cancel download'));
    await tester.pumpAndSettle();
    expect(actions, containsAllInOrder(['start', 'snapshot', 'pause', 'resume', 'remove']));
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
