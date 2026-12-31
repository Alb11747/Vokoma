import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vokoma/api/sync_api.dart';
import 'package:vokoma/api/web_api.dart';
import 'package:vokoma/engine/browser_engine.dart';
import 'package:vokoma/engine/media_details.dart';
import 'package:vokoma/engine/player_engine.dart';
import 'package:vokoma/features/player/tracks.dart';
import 'package:vokoma/features/web/web_library_screen.dart';
import 'package:vokoma/features/web/web_subtitle_choice.dart';
import 'package:vokoma/features/web/web_watch.dart';
import 'package:vokoma/sync/native_watch_store.dart';
import 'package:vokoma/sync/sync_client.dart';
import 'package:vokoma/sync/watch_state.dart';

import 'fake_engine.dart';
import 'web_app_test.dart' show FakePage;
import 'web_library_test.dart' show LibraryWatch, file, state;

/// Loads what it should show, but draws nothing.
class _Engine extends FakeEngine implements BrowserEngine, SubtitlePlayback {
  @override
  PlaybackFailure? failure;
  @override
  Duration? fileTimeOffset;
  @override
  final ValueNotifier<SubtitleState> subtitleState = ValueNotifier(SubtitleState.off);
  MediaDetails? details;
  SubtitleSource? source;

  /// Whether the browser's own choice of the audio is known.
  static bool pinned = true;
  String? shown;
  List<Uint8List>? fonts;
  String? text;
  var _abort = Completer<void>();

  @override
  Future<void> open(
    Uri uri, {
    Map<String, String> httpHeaders = const {},
    String? fileName,
    bool play = true,
    Duration start = Duration.zero,
    MediaDetails? details,
    Duration timeout = BrowserEngine.openTimeout,
  }) async {
    this.details = details;
    failed = false;
    await super.open(uri, fileName: fileName, play: play, start: start);
    tracks = [...?details?.audioTracks(playing: pinned ? details.audio : null)];
  }

  @override
  void offerSubtitles(SubtitleSource source) {
    if (failed) return;
    this.source = source;
    tracks = [
      for (final t in tracks)
        if (t.kind != TrackKind.subtitle) t,
      ...source.tracks,
    ];
  }

  bool failed = false;
  @override
  EngineState get state => failed ? EngineState.idle : super.state;

  /// The video breaks off after it was open.
  void fail() {
    failed = true;
    source = null;
    tracks = const [];
    states.add(EngineState.idle);
  }

  @override
  Future<void> selectTrack(TrackKind kind, String? id) async {
    expect(kind, TrackKind.subtitle);
    if (id != null && source == null) throw UnsupportedError('No subtitles');
    calls.add('subtitle $id');
    _abort.complete();
    _abort = Completer();
    shown = null;
    if (id == null) {
      subtitleState.value = SubtitleState.off;
      return;
    }
    subtitleState.value = SubtitleState.loading;
    unawaited(_load(id, _abort));
  }

  Future<void> _load(String id, Completer<void> abort) async {
    try {
      text = (await source!.track(id, abort: abort.future)).text;
      fonts = await source!.fonts(abort: abort.future);
      if (abort.isCompleted) return;
      shown = id;
      subtitleState.value = SubtitleState.shown;
    } catch (_) {
      if (!abort.isCompleted) subtitleState.value = SubtitleState.failed;
    }
  }

  @override
  Future<void> dispose() {
    if (!_abort.isCompleted) _abort.complete();
    return super.dispose();
  }
}

class _Watch extends LibraryWatch {
  TrackPreference preference = TrackPreference();
  int edits = 0;
  @override
  TrackPreference tracks(FileEntry file, MediaPlace place) => preference;
  @override
  void editTracks(FileEntry file, MediaPlace place, void Function(TrackPreference) edit) {
    edits++;
    edit(preference);
  }
}

class _Offline implements SyncApi {
  @override
  Future<Map<String, dynamic>> sync(Map<String, Object?> Function() body, {required Duration timeout}) async =>
      throw StateError('offline');
}

MediaTrack _audio(int id, String? language, [String? title]) =>
    MediaTrack(id: '$id', kind: TrackKind.audio, language: language, title: title, codec: 'aac');
MediaTrack _subtitle(int id, String title, {String language = 'eng', String codec = 'ass'}) =>
    MediaTrack(id: '$id', kind: TrackKind.subtitle, language: language, title: title, codec: codec);

Map<String, Object?> _json(MediaTrack t) => {
  'index': int.parse(t.id),
  'codec': t.codec,
  'language': t.language,
  'title': t.title,
  'default': false,
  'forced': false,
};

void main() {
  final full = _subtitle(4, 'Full');
  final signs = _subtitle(5, 'Signs & Songs');
  final japanese = _audio(1, 'jpn');
  final english = _audio(2, 'eng');

  group('the choice', () {
    test('is the native one if it is known which track plays', () {
      final remembered = TrackPreference()..subtitles['ja'] = const SubtitleChoice(SubtitleKind.full, language: 'en');
      for (final (inventory, audio, preference) in [
        ([japanese, english, full, signs], english, TrackPreference()),
        ([japanese, english, full, signs], japanese, TrackPreference()),
        ([japanese, english, full, signs], japanese, remembered),
        ([japanese, full, signs], japanese, TrackPreference()),
      ]) {
        expect(
          chooseWebSubtitle(inventory, audio, preference),
          chooseSubtitle(inventory, audio, preference: preference),
        );
      }
      expect(chooseWebSubtitle([japanese, english, full, signs], japanese, TrackPreference()), signs);
      expect(chooseWebSubtitle([japanese, english, full, signs], japanese, remembered), full);
      expect(chooseWebSubtitle([japanese, full, signs], japanese, TrackPreference()), full);
    });

    test('with unknown audio follows a shared language, else it is full English', () {
      final commentary = _audio(3, 'eng', 'Commentary');
      final off = TrackPreference()..subtitles['en'] = SubtitleChoice.off;
      expect(chooseWebSubtitle([japanese, english, full, signs], null, TrackPreference()), full);
      expect(chooseWebSubtitle([japanese, english, full, signs], null, off), full);
      expect(chooseWebSubtitle([english, commentary, full, signs], null, TrackPreference()), signs);
      expect(chooseWebSubtitle([english, commentary, full, signs], null, off), isNull);
      // Two tracks without a language do not share a known one.
      expect(chooseWebSubtitle([_audio(1, null), _audio(2, null), full, signs], null, off), full);
    });

    test('knows the only audio track, but does not guess among several', () {
      expect(knownAudio(const [], [japanese, full]), japanese);
      expect(knownAudio(const [], [japanese, english, full]), isNull);
      expect(knownAudio([english.selected(true)], [japanese, english]), english);
      expect(knownAudio([japanese, english], [japanese, english]), isNull);
      expect(knownAudio(const [], [full]), isNull);
    });

    test('is replaced only by a track of the same kind and language', () {
      final bitmap = _subtitle(6, 'Full', codec: 'hdmv_pgs_subtitle');
      expect(drawableFor(bitmap, [japanese, bitmap, signs], {'5'}), isNull);
      expect(drawableFor(bitmap, [japanese, bitmap, full, signs], {'4', '5'}), full);
      expect(drawableFor(bitmap, [japanese, bitmap, _subtitle(4, 'Full', language: 'ger')], {'4'}), isNull);
      expect(drawableFor(signs, [japanese, signs], {'5'}), signs);
    });
  });

  test('a choice is stored for the series like in the other apps', () async {
    final store = NativeWatchStore.inMemory();
    final watch = SyncedWebWatch(SyncClient(_Offline(), store), flush: () async {}, release: () async => store.close());
    addTearDown(watch.close);
    const place = MediaPlace('r', 'Show', kind: 'anime');
    final first = file('Show - 01.mkv', id: 'a');
    watch.editTracks(first, place, (p) => p.subtitles['en'] = SubtitleChoice.off);
    expect(watch.tracks(file('Show - 02.mkv', id: 'b'), place).subtitles, {'en': SubtitleChoice.off});
    expect(store.hasLocalEdits, isTrue);
    await watch.close();
    watch.editTracks(first, place, (_) => fail('closed'));
  });

  group('in the player', () {
    const place = MediaPlace('anime', '', kind: 'anime');
    final episode = file('Azure Line - 04.mkv', id: 'e4');
    late _Watch watch;
    late List<_Engine> engines;
    late List<String> requests;
    late List<MediaTrack> inventory;
    late List<int> drawable;
    late bool converts;
    late bool subtitles;
    late http.Response? Function(String part) answer;
    late int omitted;

    setUp(() {
      watch = _Watch()..items.value = [state(episode, place: place)];
      engines = [];
      requests = [];
      inventory = [japanese, english, full, signs];
      drawable = [4, 5];
      converts = subtitles = true;
      answer = (_) => null;
      omitted = 0;
      _Engine.pinned = true;
    });

    http.Response reply(Uri url) {
      final part = url.queryParameters['part'];
      if (part != null) {
        expect(url.queryParameters['revision'], 'r');
        return answer(part) ??
            (part == 'fonts'
                ? http.Response.bytes(
                    [0, 0, 0, 2, 7, 8, 0, 0, 0, 1, 9],
                    200,
                    headers: {'x-vokoma-omitted-fonts': '$omitted'},
                  )
                : http.Response.bytes(utf8.encode('日本 $part'), 200, headers: {'x-vokoma-container-start-ms': '-7.5'}));
      }
      return http.Response(
        jsonEncode({
          'container': 'matroska,webm',
          'durationMs': 1440000,
          'video': {'width': 720, 'height': 480},
          'audioTracks': [
            for (final t in inventory)
              if (t.kind == TrackKind.audio) _json(t),
          ],
          'subtitleTracks': [
            for (final t in inventory)
              if (t.kind == TrackKind.subtitle) _json(t),
          ],
          if (url.queryParameters['subtitles'] == '1' && drawable.isNotEmpty)
            'subtitles': {'revision': 'r', 'tracks': drawable},
        }),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    }

    Future<void> start(WidgetTester tester, {bool folder = false}) async {
      final client = MockClient.streaming((request, _) async {
        final url = request.url;
        requests.add('${url.pathSegments.last}${url.hasQuery ? '?${url.query}' : ''}');
        final response = switch (url.pathSegments) {
          ['api', 'roots'] => http.Response(
            jsonEncode({
              'roots': [
                {'id': 'anime', 'name': 'Anime', 'kind': 'anime'},
              ],
              if (converts) 'conversion': true,
              if (subtitles) 'subtitles': true,
            }),
            200,
          ),
          ['api', 'roots', _, 'entries'] => http.Response(
            jsonEncode({
              'path': '',
              'entries': [
                for (final f in [episode, file('Clip.mp4', id: 'c')])
                  {'type': 'file', 'name': f.name, 'fileId': f.fileId, 'itemId': f.itemId, 'sizeBytes': 1},
              ],
            }),
            200,
          ),
          _ => reply(url),
        };
        return http.StreamedResponse(Stream.value(response.bodyBytes), response.statusCode, headers: response.headers);
      });
      await tester.pumpWidget(
        MaterialApp(
          home: WebLibraryScreen(
            api: WebApi(Uri.parse('https://example.invalid/'), client),
            page: FakePage(),
            watch: watch,
            retryWatch: () {},
            createEngine: () {
              engines.add(_Engine()..duration = const Duration(minutes: 24));
              return engines.last;
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      if (folder) {
        await tester.tap(find.text('Anime').last);
        await tester.pumpAndSettle();
      }
      requests.clear();
      await tester.tap(find.textContaining('Azure Line - 04').last);
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 200));
      }
    }

    Future<void> menu(WidgetTester tester) async {
      await tester.tap(find.byTooltip('Subtitles'));
      for (var i = 0; i < 3; i++) {
        await tester.pump(const Duration(milliseconds: 200));
      }
    }

    Future<void> pick(WidgetTester tester, String label) async {
      await menu(tester);
      await tester.tap(find.text(label));
      for (var i = 0; i < 3; i++) {
        await tester.pump(const Duration(milliseconds: 200));
      }
    }

    for (final (conversion, flag) in [(true, true), (true, false), (false, true), (false, false)]) {
      testWidgets('Continue and folders ask alike with conversion $conversion and subtitles $flag', (tester) async {
        converts = conversion;
        subtitles = flag;
        for (final folder in [false, true]) {
          await start(tester, folder: folder);
          expect(requests, [
            if (conversion && flag) 'f-e4?conversion=1&subtitles=1',
            if (conversion && !flag) 'f-e4?conversion=1',
            if (!conversion && flag) 'f-e4?subtitles=1',
            if (flag) ...[
              // With conversion the English track plays. Without it nobody knows.
              'subtitles?revision=r&part=${conversion ? 5 : 4}',
              'subtitles?revision=r&part=fonts',
            ],
          ]);
          expect(find.byTooltip('Subtitles'), flag ? findsOneWidget : findsNothing);
          expect(engines.last.shown, flag ? (conversion ? '5' : '4') : null);
          await tester.pumpWidget(const SizedBox.shrink());
        }
      });
    }

    testWidgets('the files arrive whole', (tester) async {
      await start(tester);
      expect(engines.single.text, '日本 5');
      expect(engines.single.fonts, [
        [7, 8],
        [9],
      ]);
      expect(engines.single.source!.codedSize, const Size(720, 480));
      expect(await engines.single.source!.track('4', abort: Completer<void>().future), (
        text: '日本 4',
        containerStart: const Duration(microseconds: -7500),
      ));
    });

    testWidgets('a choice is shown, remembered and ticked', (tester) async {
      await start(tester);
      await pick(tester, 'English · Full');
      expect(engines.single.shown, '4');
      expect(watch.preference.subtitles, {'en': const SubtitleChoice(SubtitleKind.full, language: 'en')});
      await menu(tester);
      final ticked = find.ancestor(of: find.byIcon(Icons.check), matching: find.byType(ListTile));
      expect(find.descendant(of: ticked, matching: find.text('English · Full')), findsOneWidget);
      await tester.tap(find.text('Off'));
      await tester.pumpAndSettle();
      expect(engines.single.shown, isNull);
      expect(watch.preference.subtitles, {'en': SubtitleChoice.off});
    });

    testWidgets('with unknown audio nothing is remembered', (tester) async {
      _Engine.pinned = false;
      for (final audio in [
        [japanese, english],
        [english, _audio(3, 'eng', 'Commentary')],
      ]) {
        inventory = [...audio, full, signs];
        await start(tester);
        expect(engines.last.shown, audio.contains(japanese) ? '4' : '5');
        await pick(tester, 'Off');
        expect(engines.last.shown, isNull);
        expect(watch.edits, 0);
        await tester.pumpWidget(const SizedBox.shrink());
      }
    });

    testWidgets('a single track without a language is known', (tester) async {
      _Engine.pinned = false;
      inventory = [_audio(1, null), full, signs];
      await start(tester);
      expect(engines.single.shown, '4');
      await pick(tester, 'Off');
      expect(watch.preference.subtitles, {'': SubtitleChoice.off});
    });

    testWidgets('what the browser cannot draw is listed, but never replaced by something else', (tester) async {
      inventory = [japanese, _subtitle(4, 'Full', codec: 'hdmv_pgs_subtitle'), signs];
      drawable = [5];
      await start(tester);
      expect(engines.single.shown, isNull);
      expect(find.textContaining('only available in the app'), findsOneWidget);
      expect(requests, ['f-e4?conversion=1&subtitles=1']);
      await menu(tester);
      expect(find.text('Only in the app'), findsOneWidget);
      await tester.tap(find.text('English · Full'));
      await tester.pumpAndSettle();
      expect(watch.edits, 0);
      await tester.tap(find.text('English · Signs & Songs'));
      await tester.pumpAndSettle();
      expect(engines.single.shown, '5');
    });

    testWidgets('a busy server is asked again after a pause', (tester) async {
      var busy = 1;
      answer = (part) => part == '5' && busy-- > 0 ? http.Response('', 503) : null;
      await start(tester);
      expect(engines.single.subtitleState.value, SubtitleState.loading);
      await menu(tester);
      expect(find.text('Loading subtitles…'), findsOneWidget);
      await tester.pump(const Duration(seconds: 12));
      expect(requests.where((r) => r.endsWith('part=5')), hasLength(1));
      await tester.pump(const Duration(seconds: 3));
      await tester.pump();
      await tester.pump();
      expect(requests.where((r) => r.endsWith('part=5')), hasLength(2));
      expect(engines.single.shown, '5');
      expect(find.text('Loading subtitles…'), findsNothing);
    });

    testWidgets('leaving ends the pause for a busy server', (tester) async {
      answer = (_) => http.Response('', 503);
      await start(tester);
      await tester.pumpWidget(const SizedBox.shrink());
      requests.clear();
      await tester.pump(const Duration(minutes: 2));
      expect(requests, isEmpty);
    });

    testWidgets('a server that stays busy is a failure in the end', (tester) async {
      answer = (_) => http.Response('', 503);
      await start(tester);
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(seconds: 15));
      }
      expect(engines.single.subtitleState.value, SubtitleState.failed);
      expect(requests.where((r) => r.endsWith('part=5')), hasLength(5));
    });

    testWidgets('a file that cannot be read is asked for again only by hand', (tester) async {
      var broken = true;
      answer = (_) => broken ? http.Response('{"error":{"code":"subtitles_failed","message":""}}', 422) : null;
      await start(tester);
      expect(find.textContaining('Subtitles could not be loaded'), findsOneWidget);
      await tester.pump(const Duration(minutes: 5));
      expect(requests.where((r) => r.endsWith('part=5')), hasLength(1));
      broken = false;
      await pick(tester, 'Try again');
      // The file may have changed, so the question comes first.
      expect(requests.skip(requests.length - 3), [
        'f-e4?subtitles=1',
        'subtitles?revision=r&part=5',
        'subtitles?revision=r&part=fonts',
      ]);
      expect(engines.single.shown, '5');
    });

    testWidgets('a menu that outlives the video does no harm', (tester) async {
      answer = (_) => http.Response('', 404);
      await start(tester);
      await menu(tester);
      engines.single.fail();
      await tester.pump(const Duration(milliseconds: 200));
      answer = (_) => null;
      await tester.tap(find.descendant(of: find.byType(ListTile), matching: find.text('Try again')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(engines.single.shown, isNull);
      // The panel over the failed video.
      await tester.tap(find.text('Try again'));
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 200));
      }
      expect(engines.single.shown, '5');
    });

    testWidgets('fonts that were left out are mentioned once', (tester) async {
      omitted = 2;
      await start(tester);
      expect(find.textContaining('Some fonts in this video'), findsOneWidget);
      await tester.pumpAndSettle(const Duration(seconds: 5));
      await pick(tester, 'English · Full');
      expect(find.textContaining('Some fonts in this video'), findsNothing);
    });

    testWidgets('a message leaves the controls free and goes with the player', (tester) async {
      answer = (_) => http.Response('', 404);
      await start(tester);
      expect(find.byType(SnackBar), findsOneWidget);
      expect(find.byTooltip('Play').hitTestable(), findsOneWidget);
      expect(find.byTooltip('Subtitles').hitTestable(), findsOneWidget);
      await tester.tap(find.byTooltip('Back'));
      await tester.pumpAndSettle();
      expect(find.byType(SnackBar), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });
}
