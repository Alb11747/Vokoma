import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vokoma/api/api.dart';
import 'package:vokoma/engine/player_engine.dart';
import 'package:vokoma/features/browser/continue_watching.dart';
import 'package:vokoma/features/downloads/downloads.dart';
import 'package:vokoma/features/downloads/scope_consent.dart';
import 'package:vokoma/features/player/bookmarks.dart';
import 'package:vokoma/features/player/broadcast.dart';
import 'package:vokoma/features/player/broadcast_session.dart';
import 'package:vokoma/features/player/hotkeys.dart';
import 'package:vokoma/features/player/player_controller.dart';
import 'package:vokoma/features/player/player_screen.dart';
import 'package:vokoma/features/player/player_settings.dart';
import 'package:vokoma/features/player/touch/touch_player.dart';
import 'package:vokoma/platform/player_host.dart';
import 'package:vokoma/sync/sync_client.dart';
import 'package:vokoma/sync/watch_state.dart';
import 'package:vokoma/sync/native_watch_store.dart';

import 'fake_engine.dart';

class _Offline implements Api {
  @override
  String get deviceId => 'here';
  @override
  dynamic noSuchMethod(Invocation invocation) => throw const ApiException(404, 'unavailable', '');
}

class _Library extends _Offline {
  final requests = <String>[];
  late Future<Json?> lookup;

  @override
  Future<Json?> broadcastMetadata(String itemId) async {
    requests.add('broadcast $itemId');
    return lookup;
  }

  @override
  Future<Json> readMetadata(String fileId) async {
    requests.add('metadata $fileId');
    throw const ApiException(404, 'missing', '');
  }

  @override
  Future<Json> previews(String fileId, {required Future<void> abort}) async {
    requests.add('previews $fileId');
    throw const ApiException(404, 'missing', '');
  }
}

class _Copies extends Downloads {
  _Copies(WatchStore store) : super(Uri.https('media.example'), store);
  int snapshots = 0;

  @override
  Future<void> command(String action, [Json args = const {}]) async {
    if (action == 'snapshot') {
      snapshots++;
      snapshotAvailable = true;
    }
  }
}

class _Sync extends SyncClient {
  _Sync(WatchStore store) : super(_Offline(), store);
  final events = StreamController<SyncedPosition>.broadcast(sync: true);
  @override
  Stream<SyncedPosition> get positions => events.stream;

  @override
  void close() {
    unawaited(events.close());
    super.close();
  }

  @override
  Future<SyncResult> sync() async => SyncResult.ok;
}

void main() {
  final metadata = <String, dynamic>{
    'revision': 'first',
    'durationMs': 90000,
    'watched': false,
    'parts': [
      for (var i = 0; i < 3; i++) {'itemId': 'i$i', 'fileId': 'f$i', 'durationMs': 30000, 'offsetMs': i * 30000},
    ],
  };
  final timeline = BroadcastTimeline.fromJson('i0', metadata);
  const place = MediaPlace('r', 'folder', kind: 'stream');
  final files = {
    for (final p in timeline.parts)
      p.itemId: (FileEntry('${p.fileId}.ts', fileId: p.fileId, itemId: p.itemId, sizeBytes: 1), place),
  };
  PartSource source(BroadcastPart part) => (
    file: files[part.itemId]!.$1,
    place: place,
    local: Uri.file('/generated/${part.fileId}.ts'),
    previews: null,
    image: null,
  );

  late FakeEngine engine;
  late WatchStore store;
  late _Sync sync;
  late PlayerController controller;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    PlayerSettings.reset();
    engine = FakeEngine()..duration = const Duration(seconds: 30);
    store = NativeWatchStore.inMemory();
    for (final entry in files.entries) {
      store.remember(entry.key, entry.value.$1, place);
    }
    sync = _Sync(store);
    final previous = PlayerScreen.createEngine;
    PlayerScreen.createEngine = () => engine;
    addTearDown(() {
      PlayerScreen.createEngine = previous;
      sync.close();
      store.dispose();
    });
  });

  Future<void> open(
    WidgetTester tester, {
    bool play = false,
    Downloads? downloads,
    Future<PartSource?> Function(BroadcastPart)? resolve,
  }) async {
    final first = source(timeline.parts.first);
    const start = Duration(seconds: 20);
    final session = BroadcastSession(timeline, files, first, start, resolve ?? (part) async => source(part));
    final settings = await PlayerSettings.load();
    await tester.pumpWidget(
      MaterialApp(
        home: PlayerScreen(
          api: _Offline(),
          file: first.file,
          itemId: 'i0',
          place: place,
          localFile: first.local,
          start: start,
          play: play,
          settings: settings,
          broadcast: session,
          downloads: downloads,
          sync: sync,
          releasePlayback: () {},
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    controller = tester.widget<TouchPlayer>(find.byType(TouchPlayer)).controller;
  }

  List<String> recordPlayback() {
    final played = <String>[];
    final subscription = engine.playingStream.listen((playing) {
      if (playing) played.add(engine.uri!.pathSegments.last);
    });
    addTearDown(subscription.cancel);
    return played;
  }

  void ready() {
    engine.tracks = const [MediaTrack(id: '1', kind: TrackKind.video)];
    engine.tracksOpened.add(engine.tracks);
  }

  Future<(_Library, _Copies)> playSaved(
    WidgetTester tester, {
    bool requireLocal = false,
    bool play = true,
    Future<Json?>? lookup,
    Duration? start,
  }) async {
    const file = FileEntry('[2026-01-01T00-00-00.000Z] sample - test.ts', fileId: 'f0', itemId: 'i0', sizeBytes: 1);
    final api = _Library()..lookup = lookup ?? Future.value(metadata);
    final copies = _Copies(store)
      ..state = {
        'items': [
          {...describeFile(file, place), 'status': 'completed', 'path': '/generated/f0.ts'},
        ],
      };
    addTearDown(copies.dispose);
    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: Text('Open'))));
    final context = tester.element(find.text('Open'));
    unawaited(
      playFile(
        context,
        api,
        file,
        copies,
        sync: sync,
        place: place,
        requireLocal: requireLocal,
        play: play,
        start: start,
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    return (api, copies);
  }

  test('Continue and lastHere use the newest group position before filtering individual files', () {
    WatchItem saved(String id, int ms, int at) => WatchItem(
      itemId: id,
      name: id,
      file: files[id]!.$1,
      place: place,
      durationMs: 30000,
      position: (ms: ms, at: at),
    );
    List<WatchItem> project(BroadcastTimeline group, WatchItem latest) =>
        projectRecent([latest, saved('i0', 500, 1)], {for (final part in group.parts) part.itemId: group});
    WatchItem? startup(List<WatchItem> items) => itemToOpen(
      items,
      onStart: OnStart.lastHere,
      lastHere: 'i0',
      isSaved: (_) => true,
      unmetered: false,
      serverReachable: true,
    );
    final boundary = project(timeline, saved('i1', 30000, 2));
    expect(itemsToContinue(boundary).single.position!.ms, 60000);
    expect(startup(boundary)!.position!.ms, 60000);
    expect(timeline.locate(60000).part.itemId, 'i2');
    final watched = BroadcastTimeline.fromJson('i0', {...metadata, 'watched': true});
    for (final items in [project(timeline, saved('i2', 30000, 2)), project(watched, saved('i1', 10, 2))]) {
      expect(itemsToContinue(items), isEmpty);
      expect(startup(items), isNull);
    }
  });

  testWidgets('manual replay of a completed broadcast starts at the beginning', (tester) async {
    store.saveProgress('i2', position: const Duration(seconds: 30), duration: const Duration(seconds: 30));
    await playSaved(tester);
    expect(tester.widget<PlayerScreen>(find.byType(PlayerScreen)).broadcast, isNotNull);
    expect(engine.calls.first, 'open f0.ts 0');
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('an explicit target in a watched broadcast wins over replay', (tester) async {
    await playSaved(tester, lookup: Future.value({...metadata, 'watched': true}), start: const Duration(seconds: 9));
    expect(engine.calls.first, 'open f0.ts 9');
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('offers and local speed windows follow only the committed part', (tester) async {
    final copies = _Copies(store);
    addTearDown(copies.dispose);
    await open(
      tester,
      downloads: copies,
      resolve: (part) async {
        final copy = source(part);
        return (
          file: copy.file,
          place: copy.place,
          local: copy.local,
          image: null,
          previews: <String, dynamic>{
            'silenceByTrack': [
              [
                {'startMs': 0, 'endMs': 10000},
              ],
            ],
          },
        );
      },
    );
    ScopeOffer? offer() => tester.widget<TouchPlayer>(find.byType(TouchPlayer)).offer as ScopeOffer?;
    expect(offer()!.itemId, 'i0');
    controller.autoSpeed = true;
    engine.opens = false;
    controller.touchSeek(const Duration(seconds: 31));
    await tester.pump();
    expect(offer(), isNull);
    engine.positions.add(const Duration(seconds: 1));
    engine.positions.add(const Duration(seconds: 3));
    expect(engine.speed, 1);
    engine.tracks = const [
      MediaTrack(id: 'v', kind: TrackKind.video),
      MediaTrack(id: 'a', kind: TrackKind.audio, language: 'eng'),
    ];
    engine.tracksOpened.add(engine.tracks);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(offer()!.itemId, 'i1');
    engine.positions.add(const Duration(seconds: 1));
    engine.positions.add(const Duration(seconds: 3));
    expect(engine.speed, 2);
    await controller.perform(numpadAction(6, const KeySteps(speed: 0.25))!);
    expect(controller.autoSpeed, isFalse);
    engine.positions.add(const Duration(seconds: 12));
    expect(engine.speed, 2.25);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a stalled local seek cannot block replacement or settle against the next owner', (tester) async {
    await open(tester, play: true);
    final played = recordPlayback();
    var misses = 0;
    controller.onSeekMissed = () => misses++;
    controller.touchSeek(const Duration(seconds: 5));
    expect(engine.pendingSeeks, hasLength(1));
    controller.touchSeek(const Duration(seconds: 66));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(engine.pendingSeeks, hasLength(1));
    expect(played, ['f2.ts']);
    expect(controller.activePart!.itemId, 'i2');
    expect(controller.position, const Duration(seconds: 66));
    expect(store.item('i2')!.position!.ms, 6000);

    // The old completion arrives while the new owner has its own seek.
    controller.touchSeek(const Duration(seconds: 62));
    expect(engine.pendingSeeks, hasLength(2));
    final saved = store.item('i2')!.position;
    engine.finishSeek();
    await tester.pump();
    expect(misses, 0);
    expect(controller.seekTarget.value, const Duration(seconds: 62));
    expect(store.item('i2')!.position, saved);
    expect(store.item('i1')!.position, isNull);
    engine.position = const Duration(seconds: 2);
    engine.finishSeek();
    await tester.pump();
    expect(controller.seekTarget.value, isNull);
    expect(played, ['f2.ts']);
    for (final part in timeline.parts) {
      expect(store.item(part.itemId)!.ranges, isEmpty);
    }
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('failed cross-part scrub saves played time at the pre-gesture position before close', (tester) async {
    await open(tester, play: true, resolve: (_) async => null);
    void sample(int ms) {
      engine.position = Duration(milliseconds: ms);
      engine.positions.add(engine.position);
    }

    // Smaller than the tracker slack, independent of the wall clock.
    sample(20000);
    sample(20400);
    sample(20800);
    expect(store.item('i0')!.position, isNull);
    controller.scrubStart();
    controller.scrubTo(const Duration(seconds: 27));
    sample(27000);
    sample(27200);
    engine.finishSeek();
    await tester.pump();
    controller.scrubEnd(const Duration(seconds: 31));
    await tester.pump();
    await tester.pump();
    expect(find.byType(CannotPlayPanel), findsOneWidget);
    expect(controller.actualPosition, const Duration(milliseconds: 20800));
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    final original = store.item('i0')!;
    expect(original.position!.ms, 20800);
    final played = original.ranges.single;
    expect((played.startMs, played.endMs, played.kind), (20000, 20800, RangeKind.played));
    expect(store.item('i1')!.position, isNull);
    expect(store.item('i1')!.ranges, isEmpty);
  });

  testWidgets('a delayed switch superseded by a seek back earns no credit', (tester) async {
    final pending = Completer<PartSource?>();
    await open(tester, resolve: (part) async => part.itemId == 'i1' ? await pending.future : source(part));
    controller.touchSeek(const Duration(seconds: 31));
    await tester.pump();
    controller.touchSeek(const Duration(seconds: 20));
    pending.complete(source(timeline.parts[1]));
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    expect(engine.calls.where((c) => c.startsWith('open ')), ['open f0.ts 20', 'open f0.ts 20']);
    expect(store.item('i0')!.ranges, isEmpty);
    expect(store.item('i1')!.ranges, isEmpty);
    expect(store.item('i1')!.position, isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a playing switch superseded during track readiness never commits the stale part', (tester) async {
    await open(tester, play: true);
    final played = recordPlayback();
    engine.opens = false;
    controller.touchSeek(const Duration(seconds: 31));
    await tester.pump();
    expect(engine.uri!.pathSegments.last, 'f1.ts');
    expect(controller.activePart!.itemId, 'i0');
    expect(engine.playing, isFalse);

    // A late track callback must not start the abandoned file. Returning
    // to the original owner still requires replacing the paused engine file.
    engine.opens = true;
    controller.touchSeek(const Duration(seconds: 20));
    engine.tracksOpened.add(const [MediaTrack(id: 'old', kind: TrackKind.video)]);
    await tester.pump();
    await tester.pump(const Duration(seconds: 6));
    expect(played, ['f0.ts']);
    expect(engine.position, const Duration(seconds: 20));
    expect(controller.seekTarget.value, isNull);
    expect(store.item('i0')!.position!.ms, 20000);
    expect(store.item('i0')!.ranges, isEmpty);
    expect(store.item('i1')!.position, isNull);
    expect(store.item('i1')!.ranges, isEmpty);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('pause after returning to A wins while its replacement tracks load', (tester) async {
    await open(tester, play: true);
    final played = recordPlayback();
    engine.opens = false;
    controller.touchSeek(const Duration(seconds: 31));
    await tester.pump();
    final abandoned = engine.uri!;
    controller.touchSeek(const Duration(seconds: 20));
    await tester.pump();
    expect(engine.uri!.pathSegments.last, 'f0.ts');
    final host = tester.state(find.byType(PlayerScreen)) as PlayerHostEvents;
    host.onPauseRequested();
    engine.failures.add(abandoned);
    ready();
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(controller.switching, isFalse);
    expect(controller.position, const Duration(seconds: 20));
    expect(played, isEmpty);
    expect(store.item('i1')!.position, isNull);
    expect(store.item('i0')!.ranges, isEmpty);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('missing C after delayed B stays stopped until retry resolves C', (tester) async {
    var missing = true;
    final resolved = <String>[];
    await open(
      tester,
      play: true,
      resolve: (part) async {
        resolved.add(part.itemId);
        return missing && part.itemId == 'i2' ? null : source(part);
      },
    );
    final played = recordPlayback();
    engine.opens = false;
    controller.touchSeek(const Duration(seconds: 31));
    await tester.pump();
    expect(engine.uri!.pathSegments.last, 'f1.ts');
    controller.touchSeek(const Duration(seconds: 66));
    await tester.pump();
    await tester.pump();
    expect(find.byType(CannotPlayPanel), findsOneWidget);
    ready();
    engine.positions.add(const Duration(seconds: 12));
    engine.states.add(EngineState.ended);
    engine.failures.add(engine.uri!);
    await tester.pump(const Duration(seconds: 6));
    expect(controller.actualPosition, const Duration(seconds: 20));
    expect(controller.position, const Duration(seconds: 66));
    expect(controller.activePart!.itemId, 'i0');
    expect(store.item('i0')!.position!.ms, 20000);
    expect(store.item('i1')!.position, isNull);
    expect(store.item('i2')!.position, isNull);
    expect(played, isEmpty);
    missing = false;
    engine.opens = true;
    await tester.tap(find.text('Try again'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(resolved, ['i1', 'i2', 'i2']);
    expect(played, ['f2.ts']);
    expect(controller.activePart!.itemId, 'i2');
    expect(store.item('i2')!.position!.ms, 6000);
    for (final part in timeline.parts) {
      expect(store.item(part.itemId)!.ranges, isEmpty);
    }
    await tester.pumpWidget(const SizedBox());
  });

  Future<PlayerHostEvents> retryDelayed(WidgetTester tester, {required bool metered, required bool play}) async {
    var attempts = 0;
    await open(
      tester,
      play: play,
      resolve: (part) async {
        final copy = source(part);
        // A copy becomes available between the hold and consent. No real
        // transport is needed to exercise the second download check.
        if (part.itemId != 'i1' || ++attempts > 1) return copy;
        if (!metered) return null;
        return (file: copy.file, place: copy.place, local: null, previews: null, image: null);
      },
    );
    final host = tester.state(find.byType(PlayerScreen)) as PlayerHostEvents;
    if (metered) host.onNetwork(false);
    engine.opens = false;
    controller.touchSeek(const Duration(seconds: 31));
    await tester.pump();
    await tester.pump();
    await tester.tap(find.text(metered ? 'Stream this time' : 'Try again'));
    await tester.pump();
    expect(attempts, 2);
    expect(engine.uri!.pathSegments.last, 'f1.ts');
    expect(controller.activePart!.itemId, 'i0');
    expect(engine.playing, isFalse);
    return host;
  }

  for (final metered in [true, false]) {
    for (final intent in ['playing', 'paused', 'pause during retry']) {
      testWidgets('supersede delayed ${metered ? "consent" : "retry"} while $intent', (tester) async {
        final host = await retryDelayed(tester, metered: metered, play: intent != 'paused');
        final played = recordPlayback();
        if (intent == 'pause during retry') host.onPauseRequested();
        controller.touchSeek(const Duration(seconds: 66));
        await tester.pump();
        expect(engine.uri!.pathSegments.last, 'f2.ts');
        expect(controller.actualPosition, const Duration(seconds: 20));
        ready();
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        expect(played, intent == 'playing' ? ['f2.ts'] : isEmpty);
        expect(controller.activePart!.itemId, 'i2');
        expect(store.item('i1')!.position, isNull);
        expect(store.item('i2')!.position!.ms, 6000);
        // 20 to 66 is too far for a skim. Using B as the origin would credit 35 seconds.
        for (final part in timeline.parts) {
          expect(store.item(part.itemId)!.ranges, isEmpty);
        }
        await tester.pumpWidget(const SizedBox());
      });
    }
  }

  testWidgets('a PiP toggle and a scrub supersede retry without playing or skimming', (tester) async {
    final host = await retryDelayed(tester, metered: false, play: true);
    final played = recordPlayback();
    host.onPictureInPicture(true);
    host.onToggleRequested();
    controller.scrubStart();
    controller.scrubEnd(const Duration(seconds: 61));
    await tester.pump();
    ready();
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    expect(played, isEmpty);
    expect(store.item('i2')!.position!.ms, 1000);
    for (final part in timeline.parts) {
      expect(store.item(part.itemId)!.ranges, isEmpty);
    }
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a second failure retains the target and a lifecycle pause survives retry', (tester) async {
    await retryDelayed(tester, metered: false, play: true);
    final played = recordPlayback();
    engine.failures.add(engine.uri!);
    await tester.pump();
    expect(find.byType(CannotPlayPanel), findsOneWidget);
    final observer = tester.state(find.byType(PlayerScreen)) as WidgetsBindingObserver;
    observer.didChangeAppLifecycleState(AppLifecycleState.hidden);
    observer.didChangeAppLifecycleState(AppLifecycleState.resumed);
    ready();
    await tester.pump();
    expect(controller.activePart!.itemId, 'i0');
    expect(store.item('i1')!.position, isNull);
    engine.opens = true;
    await tester.tap(find.text('Try again'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(played, isEmpty);
    expect(controller.activePart!.itemId, 'i1');
    expect(store.item('i1')!.position!.ms, 1000);
    expect(store.item('i0')!.ranges.single.startMs, 20000);
    expect(store.item('i1')!.ranges.single.endMs, 1000);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('closing during retry readiness discards the staged source', (tester) async {
    await retryDelayed(tester, metered: false, play: true);
    final played = recordPlayback();
    await tester.pumpWidget(const SizedBox());
    ready();
    await tester.pump();
    expect(played, isEmpty);
    expect(store.item('i1')!.position, isNull);
    expect(store.item('i0')!.position!.ms, 20000);
    expect(store.item('i0')!.ranges, isEmpty);
  });

  testWidgets('remote offers use the latest timestamp across the frozen group', (tester) async {
    await open(tester);
    void send(String id, int at) {
      store.now = () => at;
      store.saveProgress(id, position: const Duration(seconds: 5), duration: const Duration(seconds: 30));
      sync.events.add((itemId: id, at: at, ms: 5000, deviceId: 'remote'));
    }

    send('i2', 100);
    await tester.pump();
    expect(tester.widget<ContinueOffer>(find.byType(ContinueOffer)).target, const Duration(seconds: 65));
    send('i1', 90);
    await tester.pump();
    expect(tester.widget<ContinueOffer>(find.byType(ContinueOffer)).target, const Duration(seconds: 65));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('playing false before EOF still advances and retry resolves the next file again', (tester) async {
    var calls = 0;
    await open(tester, play: true, resolve: (part) async => ++calls == 1 ? null : source(part));
    engine.position = engine.duration;
    engine.positions.add(engine.duration);
    await engine.pause();
    engine.ended = true;
    engine.states.add(EngineState.ended);
    await tester.pump();
    await tester.pump();
    expect(find.byType(CannotPlayPanel), findsOneWidget);
    await tester.tap(find.text('Try again'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(engine.calls.where((c) => c.startsWith('open ')), ['open f0.ts 20', 'open f1.ts 0']);
    expect(engine.playing, isTrue);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('explicit Downloads playback skips lookup and stays local', (tester) async {
    final (api, _) = await playSaved(tester, requireLocal: true);
    expect(api.requests, isEmpty);
    expect(tester.widget<PlayerScreen>(find.byType(PlayerScreen)).broadcast, isNull);
    expect(engine.uri?.scheme, 'file');
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('an unanswered lookup cannot hold a saved recording indefinitely', (tester) async {
    final lookup = Completer<Json?>();
    await playSaved(tester, lookup: lookup.future);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(engine.uri?.scheme, 'file');
    lookup.complete(metadata);
    await tester.pump();
    expect(tester.widget<PlayerScreen>(find.byType(PlayerScreen)).broadcast, isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('an incomplete group falls back to the selected recording', (tester) async {
    await playSaved(tester, lookup: Future.value({...metadata, 'durationMs': 91000}));
    expect(tester.widget<PlayerScreen>(find.byType(PlayerScreen)).broadcast, isNull);
    expect(engine.uri?.pathSegments.last, 'f0.ts');
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('automatic startup never replaces a saved file with an unsaved resume', (tester) async {
    store.saveProgress('i2', position: const Duration(seconds: 3), duration: const Duration(seconds: 30));
    final (api, _) = await playSaved(tester, play: false);
    expect(api.requests, ['broadcast i0']);
    expect(engine.uri?.pathSegments.last, 'f0.ts');
    expect(engine.playing, isFalse);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('a saved-to-stream switch checks downloads and waits for metered consent', (tester) async {
    final (api, copies) = await playSaved(tester);
    final host = tester.state(find.byType(PlayerScreen)) as PlayerHostEvents;
    host.onNetwork(false);
    controller = tester.widget<TouchPlayer>(find.byType(TouchPlayer)).controller;
    controller.touchSeek(const Duration(seconds: 31));
    await tester.pump();
    await tester.pump();
    expect(copies.snapshots, 2);
    expect(find.byType(MeteredNetworkPanel), findsOneWidget);
    expect(api.requests, ['broadcast i0']);
    expect(engine.calls.where((c) => c.startsWith('open ')), ['open f0.ts 0']);
    expect(store.item('i1')!.position, isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('paused cross-part seek stores local position and splits a global skim', (tester) async {
    await open(tester);
    controller.touchSeek(const Duration(seconds: 65));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(engine.calls, contains('open f2.ts 5'));
    expect(engine.playing, isFalse);
    expect(controller.position, const Duration(seconds: 65));
    expect(controller.duration, const Duration(seconds: 90));
    expect(store.item('i2')!.position!.ms, 5000);
    expect(store.item('i1')!.position, isNull);
    expect(store.item('i0')!.ranges.single.startMs, 20000);
    expect(store.item('i1')!.ranges.single.endMs, 30000);
    expect(store.item('i2')!.ranges.single.kind, RangeKind.skimmed);
    engine.chapters = const [Chapter(start: Duration(seconds: 2))];
    expect(controller.chapters.single.start, const Duration(seconds: 62));
    controller.touchSeek(const Duration(seconds: 69));
    expect(engine.calls.last, 'settle 9 responsive');
    engine.finishSeek();
    await tester.pump();
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a long jump and a cross-part scrub do not earn watch credit', (tester) async {
    await open(tester);
    controller.touchSeek(const Duration(seconds: 66));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(store.item('i2')!.position!.ms, 6000);
    controller.scrubStart();
    controller.scrubEnd(const Duration(seconds: 29));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(engine.playing, isFalse);
    expect(store.item('i0')!.position!.ms, 29000);
    for (final part in timeline.parts) {
      expect(store.item(part.itemId)!.ranges, isEmpty);
    }
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('replay at final EOF starts the whole broadcast at zero', (tester) async {
    await open(tester, play: true);
    controller.touchSeek(const Duration(seconds: 66));
    await tester.pump();
    expect(controller.activePart, timeline.parts.last);
    engine
      ..position = engine.duration
      ..positions.add(engine.duration)
      ..playing = false
      ..ended = true
      ..states.add(EngineState.ended);
    await tester.pump();
    expect(controller.position, controller.duration);
    final played = recordPlayback();
    await controller.togglePlay();
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(controller.activePart, timeline.parts.first);
    expect(controller.position, Duration.zero);
    expect(played, ['f0.ts']);
    expect(engine.playing, isTrue);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('only a genuine intermediate EOF advances and a stale EOF cannot skip another file', (tester) async {
    await open(tester, play: true);
    engine
      ..position = engine.duration
      ..positions.add(engine.duration)
      ..ended = true
      ..states.add(EngineState.ended);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(engine.calls, contains('open f1.ts 0'));
    expect(engine.playing, isTrue);
    engine.states.add(EngineState.ended);
    await tester.pump();
    expect(engine.calls.where((c) => c.startsWith('open ')), hasLength(2));
    expect(controller.position, const Duration(seconds: 30));
    engine
      ..position = const Duration(seconds: 4)
      ..ended = true
      ..states.add(EngineState.ended);
    await tester.pump();
    expect(find.byType(CannotPlayPanel), findsOneWidget);
    expect(engine.calls.where((c) => c.startsWith('open ')), hasLength(2));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('missing local part cannot become a stream or earn a skim', (tester) async {
    await open(tester, resolve: (_) async => null);
    controller.touchSeek(const Duration(seconds: 31));
    await tester.pump();
    expect(engine.calls.where((c) => c.startsWith('open ')), hasLength(1));
    expect(store.item('i1')!.position, isNull);
    expect(store.item('i0')!.ranges, isEmpty);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a download snapshot arriving after close cannot reopen playback', (tester) async {
    final pending = Completer<PartSource?>();
    await open(tester, resolve: (_) => pending.future);
    controller.touchSeek(const Duration(seconds: 32));
    await tester.pump();
    await tester.pumpWidget(const SizedBox());
    pending.complete(source(timeline.parts[1]));
    await tester.pump();
    expect(engine.calls.where((c) => c.startsWith('open ')), hasLength(1));
  });

  test('bookmark edits keep the original owner even at an internal endpoint', () async {
    final marks = PlayerBookmarks(sync, 'i0', timeline: timeline);
    addTearDown(marks.dispose);
    store.addBookmark('i0', positionMs: 30000);
    marks.add(const Duration(seconds: 30), name: 'next', subfolder: null);
    await Future<void>.delayed(Duration.zero);
    final old = marks.value.singleWhere((b) => b.itemId == 'i0');
    marks.edit(old, const Duration(seconds: 30), name: 'previous', subfolder: null);
    await Future<void>.delayed(Duration.zero);
    expect(marks.value.map(marks.timeMs), [30000, 30000]);
    expect(store.bookmarks(itemId: 'i0').single.positionMs, 30000);
    expect(store.bookmarks(itemId: 'i1').single.positionMs, 0);
  });
}
