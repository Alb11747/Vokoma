import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vokoma/api/api.dart';
import 'package:vokoma/api/token_store.dart';
import 'package:vokoma/features/player/player_screen.dart';
import 'package:vokoma/features/player/player_settings.dart';
import 'package:vokoma/platform/window.dart';
import 'package:vokoma/sync/sync_client.dart';
import 'package:vokoma/sync/native_watch_store.dart';

import 'fake_engine.dart';
import 'fake_server.dart';

void main() {
  const channel = MethodChannel('vokoma/window');

  /// What the runner was asked for, in order.
  final asked = <(String, double)>[];

  /// Answers of the runner; at once when null.
  Completer<void>? answer;
  late PlayerSettings settings;
  late FakeEngine engine;
  late SyncClient sync;
  final activations = <int>[];
  var failHook = false;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    PlayerSettings.reset();
    settings = await PlayerSettings.load();
    asked.clear();
    answer = null;
    AppWindow.debugSupported = true;
    engine = FakeEngine()..duration = const Duration(minutes: 24);
    PlayerScreen.createEngine = () => engine;
    activations.clear();
    failHook = false;
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'setNumpad') {
        final activation = call.arguments as int;
        activations.add(activation);
        if (failHook && activation > 0) throw PlatformException(code: 'hook_failed');
        return null;
      }
      expect(call.method, 'setMode');
      final args = call.arguments as Map<Object?, Object?>;
      asked.add((args['mode']! as String, args['opacity']! as double));
      await answer?.future;
      return null;
    });
    addTearDown(() {
      AppWindow.debugSupported = null;
      messenger.setMockMethodCallHandler(channel, null);
    });
  });

  Future<void> show(WidgetTester tester) async {
    final api = await Api.restore(
      MemoryTokenStore()
        ..session = StoredSession(server: Uri.https('media.example'), refreshToken: 'r', deviceId: 'd', username: 'u'),
      client: MockClient((_) async => throw http.ClientException('offline')),
    );
    sync = SyncClient(api!, NativeWatchStore.inMemory());
    await tester.pumpWidget(
      MaterialApp(
        home: PlayerScreen(
          api: api,
          file: const FileEntry('Episode 1.mkv', fileId: 'f1', sizeBytes: 100, itemId: 'i1'),
          releasePlayback: () {},
          settings: settings,
          sync: sync,
          itemId: 'i1',
          play: false,
          localFile: Uri.file('/videos/Episode 1.mkv'),
        ),
      ),
    );
    await tester.pump(const Duration(seconds: 1));
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    // Cancel offline retries before Flutter checks for pending timers.
    sync.close();
    await tester.pump(const Duration(seconds: 1));
  }

  /// The runner left picture-in-picture by itself.
  Future<void> exited(WidgetTester tester, [String? error, String method = 'pipExited']) async {
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      channel.name,
      channel.codec.encodeMethodCall(MethodCall(method, error)),
      (_) {},
    );
    await tester.pump();
  }

  Future<void> key(WidgetTester tester, LogicalKeyboardKey key) async {
    await tester.sendKeyEvent(key);
    await tester.pump();
  }

  Future<void> enterPip(WidgetTester tester) async {
    await tester.tap(find.byTooltip('Picture-in-picture'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
  }

  final controls = find.byTooltip('Back');
  List<String> modes() => [for (final (mode, _) in asked) mode];

  Future<void> numpad(WidgetTester tester, int activation, int digit) async {
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      channel.name,
      channel.codec.encodeMethodCall(MethodCall('numpad', [activation, digit])),
      (_) {},
    );
    await tester.pump();
  }

  testWidgets('global numpad follows settings in PiP and detaches on close', (tester) async {
    await show(tester);
    final session = activations.single;
    expect(session, greaterThan(0));
    await settings.setSpeedStep(0.25);
    await enterPip(tester);
    await numpad(tester, session, 6);
    expect(engine.speed, 1.25);
    await numpad(tester, session, 2);
    expect(engine.playing, isTrue);
    await close(tester);
    expect(activations, [session, -1]);
  });

  testWidgets('a dialog suspends interception and invalidates queued actions', (tester) async {
    await show(tester);
    final first = activations.single;
    await tester.tap(find.byTooltip('More'));
    await tester.pumpAndSettle();
    expect(activations, [first, 0]);
    await numpad(tester, first, 2);
    expect(engine.playing, isFalse);
    Navigator.of(tester.element(find.byType(Slider))).pop();
    await tester.pumpAndSettle();
    expect(activations.last, greaterThan(first));
    await numpad(tester, first, 2);
    expect(engine.playing, isFalse);
    await numpad(tester, activations.last, 2);
    expect(engine.playing, isTrue);
    await close(tester);
  });

  testWidgets('editing suspends interception even on the current route', (tester) async {
    await show(tester);
    final first = activations.single;
    final editor = OverlayEntry(builder: (_) => const Material(child: TextField()));
    Overlay.of(tester.element(find.byType(PlayerScreen))).insert(editor);
    await tester.pump();
    await tester.showKeyboard(find.byType(TextField));
    await tester.pump();
    expect(activations, [first, 0]);
    editor.remove();
    editor.dispose();
    await tester.pump();
    await tester.pump();
    expect(activations.last, greaterThan(first));
    await close(tester);
  });

  testWidgets('recovery waits for tracks and explicitly reactivates when pending clears', (tester) async {
    await show(tester);
    final first = activations.single;
    final tracks = engine.tracks;
    engine.failures.add(engine.uri!);
    await tester.pump();
    expect(activations, [first, 0]);
    engine.opens = false;
    await tester.tap(find.text('Try again'));
    await tester.pump();
    expect(activations, [first, 0]);
    await numpad(tester, first, 6);
    expect(engine.speed, 1);
    engine.tracks = tracks;
    engine.tracksOpened.add(tracks);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(activations.last, greaterThan(first));
    await close(tester);
  });

  testWidgets('hook installation failure is visible', (tester) async {
    failHook = true;
    await show(tester);
    await tester.pump();
    expect(find.text('Windows global numpad shortcuts are unavailable.'), findsOneWidget);
    await close(tester);
  });

  testWidgets('the button enters with the chosen opacity and hides the controls, Esc leaves', (tester) async {
    await settings.setPipOpacity(0.5);
    await show(tester);
    expect(controls, findsOneWidget);
    await enterPip(tester);
    expect(asked, [('pip', 0.5)]);
    expect(controls, findsNothing);
    await key(tester, LogicalKeyboardKey.escape);
    expect(modes(), ['pip', 'normal']);
    expect(find.byType(PlayerScreen), findsOneWidget, reason: 'the first Esc only leaves the mode');
    // The small window took the controls away; a tap brings them back.
    await tester.tapAt(const Offset(700, 300));
    await tester.pump(const Duration(milliseconds: 400));
    expect(controls, findsOneWidget);
    await close(tester);
    expect(modes(), ['pip', 'normal']);
  });

  testWidgets('fullscreen and picture-in-picture replace each other', (tester) async {
    await show(tester);
    await key(tester, LogicalKeyboardKey.keyF);
    expect(find.byTooltip('Leave fullscreen'), findsOneWidget);
    await enterPip(tester);
    expect(controls, findsNothing);
    await key(tester, LogicalKeyboardKey.keyF);
    await tester.tapAt(const Offset(700, 300));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byTooltip('Leave fullscreen'), findsOneWidget);
    await key(tester, LogicalKeyboardKey.keyF);
    expect(find.byTooltip('Fullscreen'), findsOneWidget);
    expect(modes(), ['fullscreen', 'pip', 'fullscreen', 'normal']);
    await close(tester);
    expect(asked, hasLength(4));
  });

  for (final error in [null, 'Could not change the window']) {
    testWidgets('the runner can leave picture-in-picture itself, error: $error', (tester) async {
      await show(tester);
      await enterPip(tester);
      await exited(tester, error);
      expect(find.text('Picture-in-picture had to be closed.'), error == null ? findsNothing : findsOneWidget);
      // Normal again: the player asks for nothing when it closes.
      await key(tester, LogicalKeyboardKey.keyF);
      expect(modes(), ['pip', 'fullscreen']);
      // Too late, the window is already something else.
      await exited(tester);
      await key(tester, LogicalKeyboardKey.escape);
      expect(modes(), ['pip', 'fullscreen', 'normal']);
      await close(tester);
      expect(asked, hasLength(3));
    });
  }

  testWidgets('a failed change is shown and keeps the controls', (tester) async {
    await show(tester);
    await enterPip(tester);
    await exited(tester);
    await tester.tapAt(const Offset(700, 300));
    await tester.pump(const Duration(milliseconds: 400));
    answer = Completer()..future.ignore();
    await enterPip(tester);
    expect(controls, findsOneWidget, reason: 'the window has not changed yet');
    answer!.completeError(PlatformException(code: 'window_failed'));
    await tester.pump();
    await tester.pump();
    expect(find.text('The window could not be changed.'), findsOneWidget);
    expect(controls, findsOneWidget);
    await close(tester);
    expect(modes(), ['pip', 'pip'], reason: 'the runner has already restored the window');
  });

  testWidgets('failed entry reports the error even when rollback leaves the window in PiP', (tester) async {
    await show(tester);
    answer = Completer()..future.ignore();
    await enterPip(tester);
    answer!.completeError(PlatformException(code: 'window_failed', details: 'pip'));
    await tester.pump();
    await tester.pump();
    expect(find.text('The window could not be changed.'), findsOneWidget);
    expect(controls, findsNothing);
    answer = null;
    await close(tester);
    expect(modes(), ['pip', 'normal']);
  });

  testWidgets('if the window cannot be restored, the player stays in the mode and tries again', (tester) async {
    await show(tester);
    await enterPip(tester);
    await exited(tester, 'failed', 'pipExitFailed');
    expect(find.text('The window could not be restored. Try again.'), findsOneWidget);
    expect(controls, findsNothing);
    // Fullscreen goes through the normal window, so it fails, too.
    for (final next in [LogicalKeyboardKey.escape, LogicalKeyboardKey.keyF]) {
      answer = Completer()..future.ignore();
      await key(tester, next);
      answer!.completeError(PlatformException(code: 'window_failed', details: 'pip'));
      await tester.pump();
      await tester.tapAt(const Offset(700, 300));
      await tester.pump(const Duration(milliseconds: 400));
      expect(controls, findsNothing, reason: 'still picture-in-picture');
    }
    answer = null;
    await key(tester, LogicalKeyboardKey.escape);
    expect(modes(), ['pip', 'normal', 'fullscreen', 'normal']);
    await tester.tapAt(const Offset(700, 300));
    await tester.pump(const Duration(milliseconds: 400));
    expect(controls, findsOneWidget);
    await close(tester);
    expect(asked, hasLength(4));
  });

  testWidgets('closing the player before the window is back asks again', (tester) async {
    await show(tester);
    await enterPip(tester);
    answer = Completer();
    await key(tester, LogicalKeyboardKey.escape);
    await close(tester);
    expect(modes(), ['pip', 'normal', 'normal']);
    answer!.complete();
    await tester.pump();
  });

  testWidgets('of two quick changes the last one counts', (tester) async {
    await show(tester);
    final first = answer = Completer();
    await enterPip(tester);
    answer = null;
    await key(tester, LogicalKeyboardKey.keyF);
    expect(find.byTooltip('Leave fullscreen'), findsOneWidget);
    first.complete();
    await tester.pump();
    expect(find.byTooltip('Leave fullscreen'), findsOneWidget);
    await close(tester);
    expect(modes(), ['pip', 'fullscreen', 'normal']);
  });

  for (final pending in [false, true]) {
    testWidgets('closing the player restores the window, change still pending: $pending', (tester) async {
      await show(tester);
      if (pending) answer = Completer();
      await enterPip(tester);
      await close(tester);
      expect(modes(), ['pip', 'normal']);
      answer?.complete();
      await tester.pump();
      // Nobody listens any more, and nothing breaks.
      await exited(tester);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('a failure to restore after closing is not thrown', (tester) async {
    await show(tester);
    await enterPip(tester);
    answer = Completer()..future.ignore();
    await close(tester);
    answer!.completeError(PlatformException(code: 'window_failed'));
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('the menu changes the opacity', (tester) async {
    await show(tester);
    await tester.tap(find.byTooltip('More'));
    await tester.pumpAndSettle();
    expect(tester.widget<Slider>(find.byType(Slider)).value, 0.8);
    await tester.drag(find.byType(Slider), const Offset(-600, 0));
    await tester.pumpAndSettle();
    expect(settings.pipOpacity, PlayerSettings.minPipOpacity);
    Navigator.of(tester.element(find.byType(Slider))).pop();
    await tester.pumpAndSettle();
    await enterPip(tester);
    expect(asked, [('pip', PlayerSettings.minPipOpacity)]);
    await close(tester);
  });

  testWidgets('without support there is no button and nothing is asked', (tester) async {
    AppWindow.debugSupported = false;
    await show(tester);
    expect(find.byTooltip('Picture-in-picture'), findsNothing);
    await key(tester, LogicalKeyboardKey.keyF);
    await close(tester);
    expect(asked, isEmpty);
    expect(activations, isEmpty);
  });
}
