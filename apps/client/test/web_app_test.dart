import 'dart:async';
import 'dart:convert';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vokoma/api/web_api.dart';
import 'package:vokoma/engine/browser_engine.dart';
import 'package:vokoma/engine/media_details.dart';
import 'package:vokoma/engine/player_engine.dart';
import 'package:vokoma/features/player/player_controller.dart';
import 'package:vokoma/features/web/web_app.dart';
import 'package:vokoma/features/web/web_watch.dart';
import 'package:vokoma/platform/web_page.dart';
import 'package:vokoma/sync/watch_state.dart';

import 'fake_engine.dart';

const content = 'https://example.invalid/api/files/f%2F1/content';

class FakePage implements WebPage {
  final calls = <String>[];
  @override
  bool canFullscreen = true;
  @override
  void openSignIn() => calls.add('sign in');
  @override
  void openAppDownloads() => calls.add('downloads');
  @override
  Future<void> toggleFullscreen() async => calls.add('fullscreen');
  @override
  Future<void> leaveFullscreen() async {}
}

/// Like `WebEngine`, it has nothing open any more after a failure.
class FailingEngine extends FakeEngine implements BrowserEngine {
  bool failed = false;
  @override
  PlaybackFailure? failure;
  @override
  Duration? fileTimeOffset;
  MediaDetails? details;
  bool expectedPlay = false;
  int openAttempts = 0;

  @override
  EngineState get state => failed ? EngineState.idle : super.state;

  @override
  Future<void> open(
    Uri uri, {
    Map<String, String> httpHeaders = const {},
    String? fileName,
    bool play = true,
    Duration start = Duration.zero,
    MediaDetails? details,
    Duration timeout = BrowserEngine.openTimeout,
  }) {
    openAttempts++;
    expect(httpHeaders, isEmpty);
    expect(play, expectedPlay);
    this.details = details;
    return super.open(uri, fileName: fileName, play: play, start: start);
  }

  void stop() {
    failed = true;
    playing = false;
    position = Duration.zero;
    positions.add(position);
    states.add(state);
  }
}

class FakeWatch extends WebWatch {
  final calls = <String>[];
  FailingEngine? engine;
  Completer<Duration>? start;
  final lifecycle = <String>[];

  @override
  void active(bool value) => lifecycle.add('active $value');

  @override
  Future<void> close() async => lifecycle.add('closed');

  @override
  void listed(MediaPlace place, Iterable<FileEntry> files) =>
      calls.add('listed ${place.rootId} ${place.folder} ${files.length}');
  @override
  Future<Duration> startOf(FileEntry file, MediaPlace place) =>
      start?.future ?? Future.value(const Duration(seconds: 42));
  @override
  VoidCallback? opened(PlayerController controller, FileEntry file, MediaPlace place) {
    calls.add('opened at ${controller.position.inSeconds}');
    return () => calls.add('closed ${engine!.disposed}');
  }

  @override
  Future<void> beforeSignOut() async => calls.add('flush');
}

void main() {
  late FakePage page;
  late FakeWatch watch;
  late List<FailingEngine> engines;
  late List<http.Request> requests;
  late Map<String, FutureOr<http.Response> Function()> answers;
  String? deviceId;
  var engineFails = false;

  http.Response json(Object body, [int status = 200]) =>
      http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json'});

  setUp(() {
    page = FakePage();
    watch = FakeWatch();
    engines = [];
    requests = [];
    deviceId = null;
    engineFails = false;
    answers = {
      'GET /api/auth/session': () => json({'deviceId': 'browser-1'}),
      'POST /api/auth/logout': () => http.Response('', 204),
      'GET /api/roots': () => json({
        'roots': [
          {'id': 'r1', 'name': 'Shows', 'kind': 'anime'},
        ],
      }),
      'GET /api/roots/r1/entries': () => json({
        'path': '',
        'entries': [
          {'type': 'folder', 'name': 'A & B'},
        ],
      }),
      'GET /api/roots/r1/entries?path=A+%26+B': () => json({
        'path': 'A & B',
        'entries': [
          {'type': 'file', 'name': 'Episode 1.mp4', 'fileId': 'f/1', 'itemId': 'i1', 'sizeBytes': 1500000},
        ],
      }),
      'HEAD /api/files/f%2F1/content': () => http.Response('', 200),
    };
  });

  Future<void> start(WidgetTester tester) async {
    final client = MockClient((request) async {
      requests.add(request);
      final uri = request.url;
      expect(uri.origin, 'https://example.invalid');
      return answers['${request.method} ${uri.path}${uri.hasQuery ? '?${uri.query}' : ''}']!();
    });
    await tester.pumpWidget(
      WebApp(
        // A page address can have more than an origin. None of it may go on.
        api: WebApi(Uri.parse('https://example.invalid/?old=1#there'), client),
        page: page,
        createEngine: () {
          final engine = watch.engine = FailingEngine()..duration = const Duration(minutes: 2);
          engine.failed = engineFails;
          if (engineFails) engine.failure = PlaybackFailure.format;
          engines.add(engine);
          return engine;
        },
        createWatch: (id) {
          deviceId = id;
          return watch;
        },
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<FailingEngine> openVideo(WidgetTester tester) async {
    await start(tester);
    for (final name in ['Shows', 'A & B', 'Episode 1']) {
      await tester.tap(find.text(name));
      if (name == 'Episode 1' && watch.start != null) {
        // The spinner runs until the test releases the resume lookup.
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
      } else {
        await tester.pumpAndSettle();
      }
    }
    return engines.single;
  }

  test('a replacement cookie cannot redirect queued writes or log out its new owner', () async {
    var id = 'first';
    var redirects = 0;
    final api = WebApi(
      Uri.parse('https://example.invalid/'),
      MockClient((request) async {
        requests.add(request);
        return json({'deviceId': id});
      }),
    )..onSignedOut = () => redirects++;
    expect(await api.session(), 'first');
    id = 'replacement';
    await expectLater(api.session(), throwsA(isA<SessionExpiredException>()));
    await expectLater(api.sync(() => {}, timeout: const Duration(seconds: 1)), throwsA(isA<SessionExpiredException>()));
    await expectLater(api.logout(), throwsA(isA<SessionExpiredException>()));
    expect(requests.map((r) => r.method), ['GET', 'GET']);
    expect(redirects, 1);
  });

  testWidgets('late storage is released without starting sync after disposal', (tester) async {
    final opening = Completer<WebWatch>();
    final api = WebApi(Uri.parse('https://example.invalid/'), MockClient((_) async => json({'deviceId': 'first'})));
    await tester.pumpWidget(
      WebApp(api: api, page: page, createEngine: FailingEngine.new, createWatch: (_) => opening.future),
    );
    await tester.pump();
    await tester.pumpWidget(const SizedBox.shrink());
    opening.complete(watch);
    await tester.pump();
    expect(watch.lifecycle, ['closed']);
  });

  testWidgets('blocked history shows a retry and still allows playback', (tester) async {
    watch.warning.value = 'History unavailable';
    await start(tester);
    expect(find.text('History unavailable'), findsOneWidget);
    await tester.tap(find.text('Retry history'));
    await tester.pumpAndSettle();
    expect(requests.where((r) => r.url.path == '/api/auth/session'), hasLength(2));
    for (final name in ['Shows', 'A & B', 'Episode 1']) {
      await tester.tap(find.text(name));
      await tester.pumpAndSettle();
    }
    expect(engines.single.uri.toString(), content);
  });

  testWidgets('without a session only the sign-in page opens', (tester) async {
    answers['GET /api/auth/session'] = () => json({
      'error': {'code': 'unauthorized', 'message': 'No session'},
    }, 401);
    final client = MockClient((request) async => answers['${request.method} ${request.url.path}']!());
    await tester.pumpWidget(
      WebApp(
        api: WebApi(Uri.parse('https://example.invalid/'), client),
        page: page,
        createEngine: FailingEngine.new,
        createWatch: (_) => watch,
      ),
    );
    // Not pumpAndSettle: the progress indicator turns until the page changes.
    await tester.pump();
    await tester.pump();
    expect(page.calls, ['sign in']);
    expect(find.text('Shows'), findsNothing);
  });

  testWidgets('a server that does not answer can be tried again', (tester) async {
    final working = answers['GET /api/auth/session']!;
    answers['GET /api/auth/session'] = () => throw http.ClientException('offline');
    await start(tester);
    expect(find.text('Cannot reach the server.'), findsOneWidget);
    expect(page.calls, isEmpty);

    answers['GET /api/auth/session'] = working;
    await tester.tap(find.text('Try again'));
    await tester.pumpAndSettle();
    expect(find.text('Shows'), findsOneWidget);
    expect(deviceId, 'browser-1');
  });

  for (final cancel in [false, true]) {
    testWidgets('Play during resume lookup reaches the engine unless toggled off (cancel=$cancel)', (tester) async {
      final start = watch.start = Completer<Duration>();
      final engine = await openVideo(tester);
      await tester.tap(find.byTooltip('Play'));
      await tester.pump();
      expect(find.byTooltip('Pause'), findsOneWidget);
      if (cancel) await tester.sendKeyEvent(LogicalKeyboardKey.space);
      expect(engine.calls, isEmpty);
      engine.expectedPlay = !cancel;
      start.complete(const Duration(seconds: 42));
      await tester.pumpAndSettle();
      expect(engine.calls, ['open Episode 1.mp4 42']);
    });
  }

  testWidgets('leaving during resume lookup discards queued Play', (tester) async {
    final start = watch.start = Completer<Duration>();
    final engine = await openVideo(tester);
    await tester.tap(find.byTooltip('Play'));
    await tester.tap(find.byTooltip('Back'));
    await tester.pump();
    start.complete(const Duration(seconds: 42));
    await tester.pump();
    expect(engine.disposed, isFalse, reason: 'the route is still animating out');
    expect(engine.openAttempts, 0);
    await tester.pumpAndSettle();
    expect(engine.disposed, isTrue);
    expect(engine.openAttempts, 0);
  });

  testWidgets('browses to a file and plays it on a click', (tester) async {
    final engine = await openVideo(tester);
    expect(engine.uri.toString(), content);
    expect(engine.calls, ['open Episode 1.mp4 42']);
    expect(engine.playing, isFalse);
    expect(find.text('0:42 / 2:00'), findsOneWidget);
    expect(watch.calls, ['listed r1  0', 'listed r1 A & B 1', 'opened at 42']);
    for (final request in requests) {
      expect(request.headers.keys.map((k) => k.toLowerCase()), isNot(contains('authorization')));
      expect(request.body, isEmpty);
    }

    await tester.tap(find.byTooltip('Play'));
    await tester.pump();
    expect(engine.playing, isTrue);
    expect(find.byTooltip('Pause'), findsOneWidget);

    // The controls hide while it plays, and a tap brings them back.
    await tester.pump(const Duration(seconds: 5));
    expect(find.byTooltip('Pause'), findsNothing);
    await tester.tapAt(const Offset(400, 300));
    await tester.pump();
    await tester.tap(find.byTooltip('Pause'));
    await tester.pumpAndSettle();
    expect(engine.playing, isFalse);

    await tester.tap(find.byTooltip('Back'));
    await tester.pumpAndSettle();
    // The watch state is closed while the engine still knows its position.
    expect(watch.calls.last, 'closed false');
    expect(engine.disposed, isTrue);
    expect(find.text('Episode 1'), findsOneWidget);
  });

  testWidgets('Escape closes Speed even when its tooltip was showing', (tester) async {
    final engine = await openVideo(tester);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    final speed = tester.getCenter(find.byTooltip('Speed'));
    await mouse.addPointer(location: speed);
    await tester.pumpAndSettle();
    expect(find.text('Speed'), findsOneWidget);

    await mouse.down(speed);
    await mouse.up();
    await tester.pump();
    expect(find.text('1.50×'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('1.50×'), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(engine.playing, isTrue);
  });

  testWidgets('keys, speed and fullscreen', (tester) async {
    final engine = await openVideo(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(engine.playing, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(engine.playing, isFalse);

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(engine.calls.last, 'settle 47 exact');
    engine
      ..position = const Duration(seconds: 47)
      ..finishSeek();
    await tester.pump();

    await tester.tap(find.byTooltip('Speed'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('1.50×'));
    await tester.pumpAndSettle();
    expect(engine.speed, 1.5);
    expect(find.text('1.50×'), findsOneWidget);

    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.tap(find.byTooltip('Fullscreen'));
    await tester.pump();
    expect(page.calls, ['fullscreen', 'fullscreen']);
  });

  testWidgets('says that the browser cannot play a file, and offers the app', (tester) async {
    final engine = await openVideo(tester);
    engine.failures.add(Uri.parse('https://example.invalid/api/files/other/content'));
    await tester.pumpAndSettle();
    expect(find.text("This browser can't play this video"), findsNothing);

    engine.failure = PlaybackFailure.format;
    engine.errors.add('No supported source');
    await tester.pump();
    engine.failures.add(engine.uri!);
    await tester.pumpAndSettle();
    expect(requests.last.method, 'HEAD');
    expect(find.text("This browser can't play this video"), findsOneWidget);
    expect(find.text('No supported source'), findsNothing);
    expect(find.byTooltip('Play'), findsNothing);
    await tester.tap(find.text('Get the Vokoma app'));
    expect(page.calls, ['downloads']);

    await tester.tap(find.text('Try again'));
    await tester.pumpAndSettle();
    expect(engine.calls, ['open Episode 1.mp4 42', 'open Episode 1.mp4 42']);
    expect(find.byTooltip('Play'), findsOneWidget);
  });

  for (final (reason, answer, title) in <(String, http.Response Function(), String)>[
    ('a missing file', () => http.Response('', 404), 'This video is not available'),
    for (final status in [429, 500, 503])
      ('a temporary refusal ($status)', () => http.Response('', status), 'No connection to the server'),
    ('no connection', () => throw http.ClientException('offline'), 'No connection to the server'),
  ]) {
    testWidgets('does not blame the format for $reason', (tester) async {
      answers['HEAD /api/files/f%2F1/content'] = answer;
      final engine = await openVideo(tester);
      engine.failures.add(engine.uri!);
      await tester.pumpAndSettle();
      expect(find.text(title), findsOneWidget);
      expect(find.text('Get the Vokoma app'), findsNothing);
      expect(page.calls, isEmpty);
    });
  }

  testWidgets('an open that fails without an error never counts as opened', (tester) async {
    engineFails = true;
    await openVideo(tester);
    expect(find.text("This browser can't play this video"), findsOneWidget);
    expect(watch.calls.where((c) => c.startsWith('opened')), isEmpty);
  });

  for (final (reason, title) in [
    (PlaybackFailure.timeout, 'The video took too long to load'),
    (PlaybackFailure.transfer, 'Loading was interrupted'),
    (null, 'Loading was interrupted'),
  ]) {
    testWidgets('a file that the server has is not called unsupported after ${reason?.name}', (tester) async {
      final engine = await openVideo(tester);
      engine
        ..failure = reason
        ..failures.add(engine.uri!);
      await tester.pumpAndSettle();
      expect(requests.last.method, 'HEAD');
      expect(find.text(title), findsOneWidget);
      expect(find.text('Get the Vokoma app'), findsNothing);

      await tester.tap(find.text('Try again'));
      await tester.pumpAndSettle();
      expect(engine.calls, ['open Episode 1.mp4 42', 'open Episode 1.mp4 42']);
    });
  }

  testWidgets('goes on from the same place after playback stopped', (tester) async {
    final engine = await openVideo(tester);
    engine
      ..position = const Duration(seconds: 70)
      ..positions.add(const Duration(seconds: 70))
      ..failure = PlaybackFailure.transfer
      ..stop();
    await tester.pumpAndSettle();
    expect(find.text('Loading was interrupted'), findsOneWidget);
    expect(find.text('Get the Vokoma app'), findsNothing);

    engine.failed = false;
    await tester.tap(find.text('Try again'));
    await tester.pumpAndSettle();
    expect(engine.calls.last, 'open Episode 1.mp4 70');
    expect(find.text('1:10 / 2:00'), findsOneWidget);
    expect(watch.calls.sublist(watch.calls.length - 3), ['opened at 42', 'closed false', 'opened at 70']);
  });

  testWidgets('a video that fails because the session ended leads to signing in', (tester) async {
    answers['HEAD /api/files/f%2F1/content'] = () => http.Response('', 401);
    final engine = await openVideo(tester);
    engine.failures.add(engine.uri!);
    await tester.pumpAndSettle();
    expect(page.calls, ['sign in']);
  });

  testWidgets('unsent history warning allows staying signed in', (tester) async {
    await start(tester);
    watch.warning.value = 'Sync failed';
    await tester.tap(find.byTooltip('Sign out'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Stay signed in'));
    await tester.pumpAndSettle();
    expect(page.calls, isEmpty);
    expect(requests.any((r) => r.url.path == '/api/auth/logout'), isFalse);
  });

  testWidgets('signing out needs the answer of the server', (tester) async {
    final working = answers['POST /api/auth/logout']!;
    answers['POST /api/auth/logout'] = () => throw http.ClientException('offline');
    await start(tester);
    await tester.tap(find.byTooltip('Sign out'));
    await tester.pumpAndSettle();
    expect(find.text('Couldn’t confirm sign-out. Try again.'), findsOneWidget);
    expect(page.calls, isEmpty);

    answers['POST /api/auth/logout'] = working;
    await tester.tap(find.byTooltip('Sign out'));
    await tester.pumpAndSettle();
    expect(requests.last.headers['X-Vokoma-Device'], 'browser-1');
    expect(watch.calls, ['flush', 'flush']);
    expect(page.calls, ['sign in']);
  });
}
