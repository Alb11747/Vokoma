import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vokoma/api/api.dart';
import 'package:vokoma/api/token_store.dart';
import 'package:vokoma/features/player/previews.dart';
import 'package:vokoma/features/player/touch/seek_bar.dart';

import 'fake_server.dart';

/// Ends an aborted request with an error, as the real clients do.
class AbortingClient extends MockClient {
  AbortingClient(super.fn);

  static int aborted = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) => Future.any([
    super.send(request),
    if (request case http.Abortable(:final abortTrigger?))
      abortTrigger.then((_) {
        aborted++;
        throw http.RequestAbortedException(request.url);
      }),
  ]);
}

/// Sheets of 2 x 2 images of 8 x 4, each in one colour.
Future<List<Uint8List>> _sheets(int count) async => [
  for (var i = 0; i < count; i++)
    await () async {
      final recorder = ui.PictureRecorder();
      Canvas(recorder).drawColor(Color.fromARGB(255, i * 50, 0, 0), BlendMode.src);
      final image = await recorder.endRecording().toImage(16, 8);
      return (await image.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
    }(),
];

void main() {
  late List<Uint8List> sheets;
  late Uint8List content;
  late Api api;

  /// What the server answers; null is a lost connection.
  http.Response? Function(http.Request request)? answer;
  final requests = <String>[];
  var hang = false;

  /// The end of a path whose requests never get an answer.
  String? hangAt;

  Map<String, Object?> ready({String id = 'p1'}) => {
    'previewId': id,
    'state': 'ready',
    'loudness': [-20.5, null],
    'images': {
      'intervalMs': 10000,
      'count': 10,
      'width': 8,
      'height': 4,
      'columns': 2,
      'rows': 2,
      'sizeBytes': content.length,
      'offsets': [0, sheets[0].length, sheets[0].length + sheets[1].length],
    },
  };
  http.Response json(Object body, [int status = 200]) => http.Response(jsonEncode(body), status);
  http.Response part(http.Request request) {
    final range = RegExp(r'bytes=(\d+)-(\d+)').firstMatch(request.headers['Range']!)!;
    return http.Response.bytes(content.sublist(int.parse(range[1]!), int.parse(range[2]!) + 1), 206);
  }

  /// A server that has everything.
  http.Response normal(http.Request request) => request.method == 'POST' ? json(ready()) : part(request);

  setUp(() async {
    requests.clear();
    hang = false;
    hangAt = null;
    AbortingClient.aborted = 0;
    final session = MemoryTokenStore()
      ..session = StoredSession(server: Uri.https('media.example'), refreshToken: 'r', deviceId: 'd');
    api = (await Api.restore(
      session,
      client: AbortingClient((request) async {
        final path = request.url.path;
        if (path == '/api/auth/refresh') {
          return json({'accessToken': 'a', 'expiresInSeconds': 900, 'refreshToken': 'r', 'deviceId': 'd'});
        }
        expectSync(request.headers['Authorization'], 'Bearer a');
        requests.add('${request.method} $path ${request.headers['Range'] ?? ''}'.trim());
        if (hang || hangAt != null && path.endsWith(hangAt!)) return Completer<http.Response>().future;
        return answer!(request) ?? (throw http.ClientException('offline'));
      }),
    ))!;
  });

  Future<void> make(WidgetTester tester) => tester.runAsync(() async {
    sheets = await _sheets(3);
    content = Uint8List.fromList(sheets.expand((s) => s).toList());
  });

  /// Decoding and files need real time, the rest the test's own.
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 15; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }
  }

  Future<void> later(WidgetTester tester) async {
    await tester.pump(Previews.askEvery);
    await tester.pump();
  }

  Duration at(int seconds) => Duration(seconds: seconds);

  testWidgets('chat bursts count before the previews are ready, silence with them', (tester) async {
    await make(tester);
    final chat = [
      {'startMs': 5000, 'endMs': 25000},
    ];
    answer = (_) => json({'previewId': 'p', 'state': 'queued', 'images': null, 'loudness': null, 'chatSpikes': chat});
    final previews = Previews(api, 'f1', mayLoad: () => true);
    addTearDown(previews.dispose);
    await tester.runAsync(previews.ask);
    expect(previews.chatSpikes, [(startMs: 5000, endMs: 25000)]);
    expect(previews.silenceByTrack, isNull);
    answer = (_) => json({
      ...ready(),
      'silenceByTrack': [
        [
          {'startMs': 1000, 'endMs': 9000},
        ],
        <Object>[],
      ],
    });
    await tester.runAsync(previews.ask);
    expect(previews.silenceByTrack, [
      [(startMs: 1000, endMs: 9000)],
      isEmpty,
    ]);
    expect(previews.chatSpikes, hasLength(1), reason: 'the later answer did not have them');
    expect(requests, hasLength(2), reason: 'only the usual questions');
  });

  testWidgets('finds the image of a time', (tester) async {
    await make(tester);
    final images = PreviewImages.fromJson((jsonDecode(jsonEncode(ready())) as Map<String, dynamic>)['images']);
    expect(images.at(at(0)), (sheet: 0, place: const Rect.fromLTWH(0, 0, 8, 4)));
    expect(images.at(at(39)), (sheet: 0, place: const Rect.fromLTWH(8, 4, 8, 4)));
    expect(images.at(at(40)).sheet, 1);
    expect(images.at(at(9999)), (sheet: 2, place: const Rect.fromLTWH(8, 0, 8, 4)), reason: 'the last one');
    expect(images.bytes(2), (start: sheets[0].length + sheets[1].length, end: content.length));
  });

  testWidgets('loads the sheet under the finger only, one at a time', (tester) async {
    await make(tester);
    answer = normal;
    final previews = Previews(api, 'f', mayLoad: () => true);
    await tester.runAsync(previews.ask);
    expect(previews.loudness, [-20.5, null]);
    expect(previews.frame(at(5))!.image, isNull, reason: 'on its way');
    previews
      ..frame(at(45))
      ..frame(at(95));
    await settle(tester);
    expect(previews.frame(at(95))!.image, isNotNull);
    expect(previews.frame(at(5))!.image, isNotNull);
    expect(requests, [
      'POST /api/files/f/previews',
      'GET /api/previews/p1/content bytes=0-${sheets[0].length - 1}',
      'GET /api/previews/p1/content bytes=${sheets[0].length + sheets[1].length}-${content.length - 1}',
    ]);
    previews.dispose();
  });

  testWidgets('asks again while the server works, and never an older one', (tester) async {
    await make(tester);
    answer = (_) => json({'previewId': 'p', 'state': 'queued', 'images': null, 'loudness': null});
    final previews = Previews(api, 'f', mayLoad: () => true);
    await previews.ask();
    expect(previews.frame(at(0)), isNull);
    answer = (_) => null;
    await later(tester);
    answer = normal;
    await later(tester);
    expect(previews.loudness, isNotNull);
    await later(tester);
    await later(tester);
    expect(requests.length, 3);
    previews.dispose();

    for (final last in [
      () => json({
        'error': {'code': 'not_found', 'message': ''},
      }, 404),
      () => json({'previewId': 'p', 'state': 'failed', 'images': null, 'loudness': null}),
    ]) {
      requests.clear();
      answer = (_) => last();
      final none = Previews(api, 'f', mayLoad: () => true);
      await none.ask();
      await later(tester);
      await later(tester);
      expect(requests.length, 1);
      expect(none.frame(at(0)), isNull);
      none.dispose();
    }
  });

  group('stream chapters', () {
    const path = 'GET /api/files/f/chapters';
    final chapters = [
      {'startMs': 0, 'endMs': 60000, 'title': 'Sky Garden'},
      {'startMs': 60000, 'endMs': 90000, 'title': 'Ending'},
    ];
    int asked() => requests.where((r) => r == path).length;
    http.Response? reply(http.Request request, http.Response? Function() ofChapters) =>
        request.method == 'POST' ? json({...ready(), 'images': null}) : ofChapters();

    testWidgets('are asked for until the server has answered once', (tester) async {
      await make(tester);
      answer = (request) => reply(request, () => null);
      final previews = Previews(api, 'f', wantsChapters: true, mayLoad: () => true);
      await previews.ask();
      await tester.pump();
      expect(previews.loudness, isNotNull);
      expect(previews.streamChapters, isEmpty);
      answer = (request) => reply(request, () => json({'error': <String, Object>{}}, 503));
      await later(tester);
      expect(asked(), 2);
      answer = (request) => reply(request, () => json({'chapters': chapters}));
      await later(tester);
      expect(previews.streamChapters.map((c) => (c.start.inSeconds, c.title)), [(0, 'Sky Garden'), (60, 'Ending')]);
      await later(tester);
      await previews.ask();
      expect(asked(), 3);
      previews.dispose();
    });

    testWidgets('do not hold back the loudness', (tester) async {
      await make(tester);
      hangAt = '/chapters';
      answer = (request) => reply(request, () => null);
      final previews = Previews(api, 'f', wantsChapters: true, mayLoad: () => true);
      unawaited(previews.ask());
      // Not awaited: a regression must fail here, not stop the whole run.
      await tester.pump();
      expect(asked(), 1);
      expect(previews.loudness, isNotNull);
      previews.dispose();
      await tester.pump();
      expect(AbortingClient.aborted, 1);
    });

    for (final (what, last) in [
      ('there are none', () => json({'chapters': <Object>[]})),
      (
        'the server is older',
        () => json({
          'error': {'code': 'not_found', 'message': ''},
        }, 404),
      ),
    ]) {
      testWidgets('are not asked for again when $what', (tester) async {
        await make(tester);
        answer = (request) => reply(request, last);
        final previews = Previews(api, 'f', wantsChapters: true, mayLoad: () => true);
        await previews.ask();
        await later(tester);
        await later(tester);
        expect(asked(), 1);
        expect(previews.streamChapters, isEmpty);
        previews.dispose();
      });
    }

    testWidgets('come with a download, or from the server if it has none', (tester) async {
      await make(tester);
      answer = (request) => reply(request, () => json({'chapters': chapters}));
      final saved = Previews(
        api,
        'f',
        wantsChapters: true,
        saved: {...ready(), 'streamChapters': chapters},
        mayLoad: () => true,
      );
      expect(saved.streamChapters, hasLength(2));
      await saved.ask();
      expect(asked(), 0);
      saved.dispose();
      final older = Previews(api, 'f', wantsChapters: true, saved: ready(), mayLoad: () => true);
      await older.ask();
      await tester.pump();
      expect(older.streamChapters, hasLength(2));
      older.dispose();
    });
  });

  testWidgets('uses no network when it may not', (tester) async {
    await make(tester);
    answer = normal;
    var allowed = false;
    final previews = Previews(api, 'f', mayLoad: () => allowed);
    await previews.ask();
    expect(requests, isEmpty);
    allowed = true;
    await later(tester);
    expect(requests.length, 1);
    allowed = false;
    expect(previews.frame(at(0)), isNull);
    expect(requests.length, 1);
    previews.dispose();
  });

  testWidgets('a download needs no server', (tester) async {
    await make(tester);
    answer = (_) => fail('asked the server');
    final folder = Directory.systemTemp.createTempSync('vokoma-previews');
    addTearDown(() => folder.deleteSync(recursive: true));
    final file = File('${folder.path}/video.ts.jpgs')..writeAsBytesSync(content);
    final previews = Previews(
      api,
      'f',
      saved: jsonDecode(jsonEncode(ready())) as Map<String, dynamic>,
      imageFile: file,
      mayLoad: () => false,
    );
    await previews.ask();
    expect(previews.loudness, [-20.5, null]);
    expect(previews.frame(at(50)), isNotNull);
    await settle(tester);
    expect(previews.frame(at(50))!.image, isNotNull);
    previews.dispose();
  });

  testWidgets('asks again when the server has removed the images', (tester) async {
    await make(tester);
    var id = 'old';
    answer = (request) => request.method == 'POST'
        ? json(ready(id: id))
        : request.url.path.contains('old')
        ? json({
            'error': {'code': 'not_found', 'message': ''},
          }, 404)
        : part(request);
    final previews = Previews(api, 'f', mayLoad: () => true);
    await tester.runAsync(previews.ask);
    id = 'new';
    previews.frame(at(0));
    await settle(tester);
    previews.frame(at(0));
    await settle(tester);
    expect(previews.frame(at(0))!.image, isNotNull);
    previews.dispose();
  });

  testWidgets('the seek bar shows an image only where there is one', (tester) async {
    await make(tester);
    answer = normal;
    final previews = Previews(api, 'f', mayLoad: () => true);
    await tester.pumpWidget(
      MaterialApp(
        home: Center(
          child: SeekBar(
            position: Duration.zero,
            duration: at(100),
            chapters: const [],
            previews: previews,
            shape: 4 / 3,
            onStart: () {},
            onMove: (_) {},
            onEnd: (_) {},
            onSeek: (_) {},
          ),
        ),
      ),
    );
    final bar = tester.getRect(find.byType(SeekBar));
    final finger = await tester.startGesture(bar.centerLeft);
    await finger.moveTo(bar.center);
    await tester.pump();
    final picture = find.byWidgetPredicate((w) => w is CustomPaint && w.size == const Size(144, 108));
    expect(find.text('0:50'), findsOneWidget);
    expect(picture, findsNothing);
    await tester.runAsync(previews.ask);
    await tester.pump();
    expect(picture, findsOneWidget);
    // The picture stays when the next one cannot be loaded.
    await settle(tester);
    answer = (_) => null;
    await finger.moveTo(bar.centerLeft);
    await tester.pump();
    await settle(tester);
    await tester.pump();
    expect(picture, findsOneWidget);
    await finger.up();
    await tester.pumpWidget(const SizedBox.shrink());
    previews.dispose();
  });

  testWidgets('the last picture stays, dimmed, until the right one is there', (tester) async {
    await make(tester);
    answer = normal;
    final previews = Previews(api, 'f', mayLoad: () => true);
    await tester.runAsync(previews.ask);
    final key = GlobalKey();
    await tester.pumpWidget(
      MaterialApp(
        home: RepaintBoundary(
          key: key,
          child: ColoredBox(
            color: Colors.black,
            child: Center(
              child: SeekBar(
                position: Duration.zero,
                duration: at(100),
                chapters: const [],
                previews: previews,
                shape: 4 / 3,
                onStart: () {},
                onMove: (_) {},
                onEnd: (_) {},
                onSeek: (_) {},
              ),
            ),
          ),
        ),
      ),
    );
    final picture = find.byWidgetPredicate((w) => w is CustomPaint && w.size == const Size(144, 108));

    /// The colour in the middle of the picture.
    Future<(int, int)> shown() async {
      final spot = tester.getCenter(picture);
      return (await tester.runAsync(() async {
        final image = await (key.currentContext!.findRenderObject()! as RenderRepaintBoundary).toImage();
        final data = (await image.toByteData())!;
        final offset = (spot.dy.round() * image.width + spot.dx.round()) * 4;
        image.dispose();
        return (data.getUint8(offset), data.getUint8(offset + 1));
      }))!;
    }

    final bar = tester.getRect(find.byType(SeekBar));
    final finger = await tester.startGesture(bar.centerLeft);
    await finger.moveTo(bar.centerLeft + const Offset(30, 0));
    await finger.moveTo(bar.centerLeft + Offset(bar.width * 0.95, 0));
    await tester.pump();
    final (red, green) = await shown();
    expect((red > 30, red == green), (true, true), reason: 'a box that can be seen on black');
    await settle(tester);
    // Every sheet has one colour: the third one 100 red, the second one 50.
    expect(await shown(), (100, 0));

    await finger.moveTo(bar.center);
    await tester.pump();
    final (dimmed, _) = await shown();
    expect(dimmed, inExclusiveRange(50, 80));
    await settle(tester);
    expect(await shown(), (50, 0));
    await finger.up();
    await tester.pumpWidget(const SizedBox.shrink());
    previews.dispose();
  });

  testWidgets('a scrub asks at once instead of waiting for the next round', (tester) async {
    await make(tester);
    answer = (_) => json({'previewId': 'p', 'state': 'queued', 'images': null, 'loudness': null});
    final previews = Previews(api, 'f', mayLoad: () => true);
    await previews.ask();
    answer = normal;
    previews.retry();
    await tester.pump();
    expect(previews.frame(at(0)), isNotNull);
    expect(requests.where((r) => r.startsWith('POST')), hasLength(2));
    await settle(tester);
    previews.dispose();
  });

  testWidgets('a request that never ends does not stop all later ones', (tester) async {
    await make(tester);
    hang = true;
    answer = normal;
    final previews = Previews(api, 'f', mayLoad: () => true);
    unawaited(previews.ask());
    await tester.pump();
    hang = false;
    await tester.pump(const Duration(seconds: 21));
    await later(tester);
    expect(previews.loudness, isNotNull);
    hang = true;
    expect(previews.frame(at(0))!.image, isNull);
    await tester.pump(const Duration(seconds: 31));
    hang = false;
    previews
      ..retry()
      ..frame(at(0));
    await settle(tester);
    expect(previews.frame(at(0))!.image, isNotNull);
    previews.dispose();
  });

  testWidgets('a network that may not be used stops what is running and what waits', (tester) async {
    await make(tester);
    answer = normal;
    var allowed = true;
    final previews = Previews(api, 'f', mayLoad: () => allowed);
    await tester.runAsync(previews.ask);
    hang = true;
    previews
      ..frame(at(0))
      ..frame(at(50));
    await tester.pump();
    expect((requests.length, AbortingClient.aborted), (2, 0), reason: 'one sheet runs, one waits');
    hang = false;
    allowed = false;
    previews.networkChanged();
    await settle(tester);
    expect((requests.length, AbortingClient.aborted), (2, 1));
    allowed = true;
    previews
      ..retry()
      ..frame(at(50));
    await settle(tester);
    expect(previews.frame(at(50))!.image, isNotNull);
    previews.dispose();
  });

  testWidgets('a late or unwanted request is aborted, not only forgotten', (tester) async {
    await make(tester);
    hang = true;
    final previews = Previews(api, 'f', mayLoad: () => true);
    unawaited(previews.ask());
    await tester.pump(const Duration(seconds: 21));
    expect(AbortingClient.aborted, 1);
    await later(tester);
    previews.dispose();
    await tester.pump();
    expect(AbortingClient.aborted, 2);
  });
}
