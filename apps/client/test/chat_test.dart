import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vokoma/api/api.dart';
import 'package:vokoma/features/downloads/scope_consent.dart';
import 'package:vokoma/features/player/auto_speed.dart';
import 'package:vokoma/features/player/chat/chat_layout.dart';
import 'package:vokoma/features/player/chat/heatmap.dart';
import 'package:vokoma/features/player/chat/message.dart';
import 'package:vokoma/features/player/player_controller.dart';
import 'package:vokoma/features/player/player_settings.dart';
import 'package:vokoma/features/player/player_screen.dart';
import 'package:vokoma/features/player/stream_gate.dart';
import 'package:vokoma/features/player/touch/seek_bar.dart';
import 'package:vokoma/features/player/touch/touch_player.dart';

import 'fake_engine.dart';

typedef RowData = Map<String, dynamic>;

RowData message(int ms) {
  final i = ms ~/ 1000;
  return {
    'id': '$ms',
    'positionMs': ms,
    'displayName': ['Pine', 'Echo', 'June', 'Sky', 'Dune'][i % 5],
    'colour': ['#32d9bc', '#987aff', '#f09e45', '#66afff', '#ee76ae'][i % 5],
    'deleted': i % 13 == 4,
    'replyParent': i % 7 == 3 ? {'displayName': 'Sky', 'text': 'Did we get a new best?'} : null,
    'badges': [
      if (i % 6 == 0) {'name': 'Mod', 'image': '/api/chat/images/badge/mod'},
    ],
    'pieces': [
      {
        'text': [
          'What a finish!',
          'That was close',
          'First try?',
          'Watch the timer',
          'One more run',
          'I thought we were done there',
          'That last jump though',
          'Look at the split',
          'Just in time',
          'New record!',
          'Two seconds faster',
        ][i % 11],
      },
      if (i % 5 == 0) {'text': ' '},
      if (i % 5 == 0) {'text': 'Wave', 'image': '/api/chat/images/7tv/wave'},
    ],
  };
}

class ChatApi implements Api {
  String state = 'ready';
  int polls = 0;
  int images = 0;
  bool png = false;
  List<Map<String, int>>? spikes;
  bool stall = false;
  int cancelled = 0;
  bool failPage = false;
  final ranges = <(int, int)>[];
  Completer<List<RowData>>? pending;
  bool aborted = false;

  @override
  Future<RowData> chatStatus(String fileId, Future<void> abort) async {
    polls++;
    if (state == 'offline') throw const ApiException(503, 'offline', '');
    if (state == 'old') throw const ApiException(404, 'missing', '');
    return {
      'state': state,
      'heatmap': List.generate(240, (i) => (10 + 6 * sin(i / 10) + 4 * sin(i / 3) + i % 5).round()),
      'chatSpikes': ?spikes,
    };
  }

  @override
  Future<List<RowData>> chatMessages(String fileId, int from, int to, Future<void> abort) async {
    ranges.add((from, to));
    if (failPage) throw const ApiException(503, 'offline', '');
    if (stall) {
      return [
        for (var i = from; i < to; i += 1000)
          {
            ...message(i),
            'pieces': [
              {'text': 'Wave', 'image': '/api/chat/images/7tv/$i'},
            ],
          },
      ];
    }
    if (pending case final wait?) {
      pending = null;
      unawaited(abort.then((_) => aborted = true));
      return wait.future;
    }
    return [for (var i = from; i < to; i += 1000) message(i)];
  }

  @override
  Future<Uint8List> chatImage(String path, Future<void> abort) async {
    images++;
    if (stall) {
      await abort;
      cancelled++;
    }
    if (png) {
      return base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
      );
    }
    throw const FormatException('unavailable');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late ChatApi api;
  late FakeEngine engine;
  late PlayerController controller;
  late PlayerSettings settings;
  const tall = Size(390, 844), wide = Size(844, 390);
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    PlayerSettings.reset();
    settings = await PlayerSettings.load();
    api = ChatApi();
    engine = FakeEngine()
      ..duration = const Duration(minutes: 20)
      ..position = const Duration(seconds: 350);
    controller = PlayerController(engine);
  });
  tearDown(() => controller.dispose());

  final spikes = <List<SpeedWindow>>[];
  setUp(spikes.clear);

  Future<void> show(
    WidgetTester t, {
    bool enabled = true,
    bool pip = false,
    bool desktop = false,
    Widget? overlay,
    Widget? offer,
    bool showControls = true,
  }) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = tall;
    addTearDown(t.view.reset);
    await t.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(),
        home: Scaffold(
          backgroundColor: Colors.black,
          body: ChatLayout(
            api: api,
            fileId: 'file',
            controller: controller,
            settings: settings,
            enabled: enabled,
            pip: pip,
            desktop: desktop,
            overlay: overlay,
            onSpikes: spikes.add,
            video: (button, map) => TouchPlayer(
              controller: controller,
              settings: settings,
              title: 'The final run',
              inPictureInPicture: pip,
              onPictureInPicture: () {},
              onRotate: (_) {},
              showControls: showControls,
              offer: offer,
              chatButton: button,
              heatmap: map,
            ),
          ),
        ),
      ),
    );
    await t.pump();
    await t.pump();
  }

  void move(int seconds) {
    engine.position = Duration(seconds: seconds);
    engine.positions.add(engine.position);
  }

  int newest(WidgetTester t) => t.widgetList<ChatMessage>(find.byType(ChatMessage)).first.message['positionMs'];

  test('a lone peak leaves quieter activity visible and dark names stay readable', () {
    expect(activity([0, 0]), isEmpty);
    expect(activity([4, 4, 4, 5000, 4]).first, greaterThan(.5));
    expect(nameColor('#000000').computeLuminance(), greaterThan(.2));
  });

  testWidgets('reports the bursts of a chat that is ready, if the server sends them', (t) async {
    await show(t);
    expect(spikes, isEmpty, reason: 'an older server');
    await show(t, enabled: false);
    api.spikes = [
      {'startMs': 0, 'endMs': 20000},
    ];
    await show(t);
    expect(spikes, [
      [(startMs: 0, endMs: 20000)],
    ]);
  });

  testWidgets('same video through rotation, independent toggles, no chat in PiP', (t) async {
    await show(t);
    final video = find.text('video contain');
    final picture = t.widget(video);
    final element = t.element(video);
    expect(t.getSize(find.byType(TouchPlayer)).height, lessThan(300));
    expect(t.widget<SeekBar>(find.byType(SeekBar)).heatmap, isNotEmpty);
    t.view.physicalSize = wide;
    await t.pump();
    expect(find.byType(ChatMessage), findsNothing);
    await t.tap(find.byTooltip('Show chat'));
    await t.pumpAndSettle();
    expect(t.getSize(find.byType(TouchPlayer)).width, closeTo(563, 1));
    expect(t.widget(video), same(picture));
    expect(t.element(video), same(element));
    t.view.physicalSize = tall;
    await t.pump();
    await t.tap(find.byTooltip('Hide chat'));
    await t.pumpAndSettle();
    expect(settings.showChat(Orientation.portrait), isFalse);
    expect(settings.showChat(Orientation.landscape), isTrue);
    t.view.physicalSize = wide;
    await t.pump();
    expect(newest(t), 350000);
    await settings.setChat(Orientation.portrait, true);
    await show(t, pip: true);
    expect(find.byType(ChatMessage), findsNothing);
    expect(find.byTooltip('Hide chat'), findsNothing);
    expect(t.element(video), same(element));
  });

  testWidgets('a wide window shows chat at once, 400 wide, until it is hidden', (t) async {
    await show(t, desktop: true);
    t.view.physicalSize = const Size(1600, 900);
    await t.pump();
    await t.pump();
    expect(find.byType(ChatMessage), findsWidgets);
    expect(t.getSize(find.byType(TouchPlayer)), const Size(1200, 900));
    await t.tap(find.byTooltip('Hide chat'));
    await t.pump();
    expect(find.byType(ChatMessage), findsNothing);
    expect(t.getSize(find.byType(TouchPlayer)), const Size(1600, 900));
  });

  testWidgets('batched positions, pause, image fallback, seek and stale reply', (t) async {
    await show(t);
    expect(api.ranges, [(320000, 380000)]);
    expect(newest(t), 350000);
    expect(find.text('Wave'), findsWidgets);
    await t.pump(const Duration(seconds: 10));
    expect(newest(t), 350000);
    move(351);
    move(352);
    await t.pump(const Duration(milliseconds: 200));
    expect(newest(t), 350000);
    await t.pump(const Duration(milliseconds: 50));
    expect(newest(t), 352000);
    final old = api.pending = Completer<List<RowData>>();
    move(370);
    await t.pump(const Duration(milliseconds: 250));
    controller.touchSeek(const Duration(seconds: 600));
    await t.pump();
    expect(api.aborted, isTrue);
    expect(newest(t), 600000);
    old.complete([message(379000)]);
    await t.pump();
    expect(newest(t), 600000);
    expect(api.ranges.last, (570000, 630000));
  });

  testWidgets('prefetch adjacent pages, evict the oldest and refill on backward seek', (t) async {
    await show(t);
    for (final second in [370, 430]) {
      move(second);
      await t.pump(const Duration(milliseconds: 250));
      await t.pump();
      expect(newest(t), second * 1000);
    }
    expect(api.ranges, [(320000, 380000), (380000, 440000), (440000, 500000)]);
    controller.touchSeek(const Duration(seconds: 350));
    await t.pumpAndSettle();
    expect(api.ranges.last, (320000, 380000));
    expect(newest(t), 350000);
  });

  testWidgets('the drag does not load intermediate pages and release resumes following', (t) async {
    await show(t);
    await t.drag(find.byType(ListView), const Offset(0, 180));
    await t.pumpAndSettle();
    controller.scrubStart();
    controller.scrubTo(const Duration(seconds: 550));
    controller.scrubTo(const Duration(seconds: 700));
    await t.pump(const Duration(seconds: 1));
    expect(api.ranges, hasLength(1));
    controller.scrubEnd(const Duration(seconds: 700));
    engine.finishSeek();
    await t.pump();
    move(700);
    engine.finishSeek();
    await t.pumpAndSettle();
    expect(newest(t), 700000);
    expect(find.text('Back to now'), findsNothing);
    expect(api.ranges, [(320000, 380000), (670000, 730000)]);
  });

  testWidgets('scrolling freezes history until Back to now, including across rotation', (t) async {
    await show(t);
    await t.drag(find.byType(ListView), const Offset(0, 180));
    await t.pumpAndSettle();
    expect(find.text('Back to now'), findsOneWidget);
    final before = t.state<ScrollableState>(find.byType(Scrollable)).position.pixels;
    move(670);
    await t.pump(const Duration(seconds: 1));
    expect(api.ranges, hasLength(1));
    t.view.physicalSize = wide;
    await t.pump();
    t.view.physicalSize = tall;
    await t.pumpAndSettle();
    expect(t.state<ScrollableState>(find.byType(Scrollable)).position.pixels, closeTo(before, 1));
    await t.tap(find.text('Back to now'));
    await t.pumpAndSettle();
    expect(newest(t), 670000);
  });

  for (final state in ['none', 'old']) {
    testWidgets('no chat on $state', (t) async {
      api.state = state;
      await show(t);
      expect(t.getSize(find.byType(TouchPlayer)), tall);
      expect(find.byTooltip('Hide chat'), findsNothing);
      expect(find.byTooltip('Show chat'), findsNothing);
      expect(api.ranges, isEmpty);
    });
  }

  testWidgets('a saved video on mobile data needs Always allow, and losing access stops chat', (t) async {
    final gate = StreamGate(streaming: false, alwaysAllow: false, unmetered: false)..allowOnce();
    await show(t, enabled: gate.mayLoadExtras);
    expect(api.polls, 0);
    gate.alwaysAllow = true;
    await show(t, enabled: gate.mayLoadExtras);
    expect(api.images, greaterThan(0));
    final old = api.pending = Completer<List<RowData>>();
    move(375);
    await t.pump(const Duration(milliseconds: 250));
    await show(t, enabled: false);
    expect(api.aborted, isTrue);
    old.complete([message(375000)]);
    await t.pump();
    expect(find.byType(ChatMessage), findsNothing);
  });

  testWidgets('chat appears once a server that failed the first request answers', (t) async {
    api.state = 'offline';
    await show(t);
    expect(find.byTooltip('Hide chat'), findsNothing);
    api.state = 'ready';
    await t.pump(const Duration(seconds: 2));
    await t.pumpAndSettle();
    expect(find.byTooltip('Hide chat'), findsOneWidget);
    expect(api.polls, 2);
  });

  testWidgets('preparing survives a network error and failed preparation is polled slowly', (t) async {
    api.state = 'preparing';
    await show(t);
    api.state = 'offline';
    await t.pump(const Duration(seconds: 2));
    await t.pump(const Duration(seconds: 3));
    expect(find.text('Preparing chat…'), findsOneWidget);
    expect(api.polls, 2);
    api.state = 'failed';
    await t.pump(const Duration(seconds: 1));
    expect(find.textContaining('available yet'), findsOneWidget);
    expect(find.textContaining('Try again'), findsNothing);
    api.state = 'ready';
    await t.pump(const Duration(seconds: 59));
    expect(api.polls, 3);
    await t.pump(const Duration(seconds: 1));
    await t.pumpAndSettle();
    expect(newest(t), 350000);
  });

  testWidgets('large text scales inline images and their fallback only once', (t) async {
    t.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    await show(t);
    expect(t.widget<Text>(find.text('Wave').first).textScaler, TextScaler.noScaling);
    api.png = true;
    await show(t, enabled: false);
    await show(t);
    await t.pump();
    expect(t.widget<Image>(find.byType(Image).first).height, 20);
  });

  testWidgets('an existing emote stays decoded on the first frame of a new batch', (t) async {
    api.png = true;
    await show(t);
    final row = find.byWidgetPredicate((w) => w is ChatMessage && w.message['positionMs'] == 350000);
    final image = find.descendant(of: row, matching: find.byType(Image));
    await t.pump();
    await t.runAsync(() async {
      final provider = t.widget<Image>(image).image;
      await precacheImage(provider, t.element(image));
    });
    await t.pumpAndSettle();
    final element = t.element(image);
    expect(find.descendant(of: row, matching: find.text('Wave')), findsNothing);
    move(351);
    await t.pump(const Duration(milliseconds: 250));
    expect(newest(t), 351000);
    expect(t.element(image), same(element));
    expect(find.descendant(of: row, matching: find.text('Wave')), findsNothing);
  });

  testWidgets('seeking cancels old images, limits concurrency and permits a return', (t) async {
    api.stall = true;
    await show(t);
    expect(api.images, 4);
    for (final second in [600, 350]) {
      controller.touchSeek(Duration(seconds: second));
      await t.pumpAndSettle();
      expect(api.images - api.cancelled, 4);
    }
    expect(api.cancelled, 8);
  });

  testWidgets('a short backward seek keeps the loaded page', (t) async {
    await show(t);
    controller.touchSeek(const Duration(seconds: 340));
    await t.pump();
    expect(newest(t), 340000);
    expect(api.ranges, hasLength(1));
  });

  testWidgets('stalled page and automatic retry abort and ignore late responses', (t) async {
    final first = api.pending = Completer<List<RowData>>();
    await show(t);
    await t.pump(const Duration(seconds: 15));
    await t.pump();
    expect(api.aborted, isTrue);
    expect(find.text('Try again'), findsOneWidget);

    api.aborted = false;
    final retry = api.pending = Completer<List<RowData>>();
    await t.pump(const Duration(seconds: 10));
    expect(api.ranges, hasLength(2));
    first.complete([message(300000)]);
    await t.pump();
    expect(find.text('Try again'), findsOneWidget);
    await t.pump(const Duration(seconds: 15));
    expect(api.aborted, isTrue);

    await t.pump(const Duration(seconds: 10));
    await t.pumpAndSettle();
    expect(newest(t), 350000);
    retry.complete([message(310000)]);
    await t.pump();
    expect(newest(t), 350000);
    expect(api.ranges, hasLength(3));
  });

  testWidgets('first page and far seek recover without a tap at the current position', (t) async {
    api.failPage = true;
    await show(t);
    expect(find.text('Try again'), findsOneWidget);
    move(365);
    api.failPage = false;
    await t.pump(const Duration(seconds: 10));
    await t.pumpAndSettle();
    expect(newest(t), 365000);
    api.failPage = true;
    controller.touchSeek(const Duration(seconds: 700));
    await t.pumpAndSettle();
    expect(find.text('Try again'), findsOneWidget);
    api.failPage = false;
    await t.pump(const Duration(seconds: 10));
    await t.pumpAndSettle();
    expect(newest(t), 700000);
  });

  testWidgets('page retries stop after three attempts and manual retry still works', (t) async {
    api.failPage = true;
    await show(t);
    for (var i = 0; i < 5; i++) {
      await t.pump(const Duration(seconds: 10));
    }
    expect(api.ranges, hasLength(4));
    api.failPage = false;
    await t.tap(find.text('Try again'));
    await t.pumpAndSettle();
    expect(newest(t), 350000);
  });

  testWidgets('a seek replaces the retry and hiding cancels it until shown', (t) async {
    api.failPage = true;
    await show(t);
    await t.pump(const Duration(seconds: 5));
    controller.touchSeek(const Duration(seconds: 700));
    await t.pumpAndSettle();
    await t.pump(const Duration(seconds: 6));
    expect(api.ranges, [(320000, 380000), (670000, 730000)]);
    await show(t, pip: true);
    await t.pump(const Duration(seconds: 15));
    expect(api.ranges, hasLength(2));
    api.failPage = false;
    await show(t);
    await t.pumpAndSettle();
    expect(newest(t), 700000);
  });

  testWidgets('prefetch retries without removing chat, first page failure offers retry', (t) async {
    api.failPage = true;
    await show(t);
    api.failPage = false;
    await t.tap(find.text('Try again'));
    await t.pumpAndSettle();
    api.failPage = true;
    move(370);
    await t.pump(const Duration(milliseconds: 250));
    await t.pump();
    expect(newest(t), 370000);
    expect(find.text('Try again'), findsNothing);
    api.failPage = false;
    await t.pump(const Duration(seconds: 10));
    expect(api.ranges.last, (380000, 440000));
    expect(api.ranges, hasLength(4));
    move(381);
    await t.pump(const Duration(milliseconds: 250));
    expect(newest(t), 381000);
  });

  testWidgets('portrait continue offer sits inside the video above chat', (t) async {
    await show(
      t,
      overlay: ContinueOffer(target: const Duration(minutes: 12), onContinue: () {}, onDismiss: () {}),
    );
    final offer = t.getRect(find.byType(TextButton));
    expect(find.text('Continue at 12:00'), findsOneWidget);
    expect(offer.bottom, lessThan(t.getTopLeft(find.byType(ListView)).dy));
    expect(t.getRect(find.byType(TouchPlayer)).contains(offer.center), isTrue);
  });

  testWidgets('portrait download question sits inside the video above chat and leaves room for controls', (t) async {
    final question = ScopeQuestion(label: 'A channel with quite a long name for one line', onAnswer: (_) {});
    await show(t, offer: question, showControls: false);
    final card = t.getRect(find.descendant(of: find.byType(ScopeQuestion), matching: find.byType(Material)).first);
    expect(card.bottom, lessThan(t.getTopLeft(find.byType(ListView)).dy));
    expect(t.getRect(find.byType(TouchPlayer)).expandToInclude(card), t.getRect(find.byType(TouchPlayer)));
    expect(find.byTooltip('Back'), findsNothing);
    await t.tapAt(card.bottomCenter + const Offset(0, 16));
    await t.pump(const Duration(milliseconds: 400));
    expect(find.byTooltip('Back'), findsOneWidget);
    expect(find.byType(ScopeQuestion), findsNothing);
  });
}
