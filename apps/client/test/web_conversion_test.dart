import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vokoma/api/web_api.dart';
import 'package:vokoma/engine/browser_engine.dart';
import 'package:vokoma/engine/media_details.dart';
import 'package:vokoma/engine/player_engine.dart';
import 'package:vokoma/features/player/tracks.dart';
import 'package:vokoma/features/web/web_library_screen.dart';
import 'package:vokoma/sync/watch_state.dart';

import 'fake_engine.dart';
import 'web_app_test.dart' show FakePage;
import 'web_library_test.dart' show LibraryWatch, file, state;

class _Engine extends FakeEngine implements BrowserEngine {
  @override
  PlaybackFailure? failure;
  @override
  Duration? fileTimeOffset;
  final opened = <({String? name, bool play, Duration start, MediaDetails? details, Duration timeout})>[];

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
    opened.add((name: fileName, play: play, start: start, details: details, timeout: timeout));
    playing = play;
    return super.open(uri, fileName: fileName, play: play, start: start);
  }
}

class _Watch extends LibraryWatch {
  TrackPreference preference = TrackPreference();
  @override
  TrackPreference tracks(FileEntry file, MediaPlace place) => preference;
}

Map<String, Object?> _track(int index, String codec, String language, {String? title, bool main = false}) => {
  'index': index,
  'codec': codec,
  'language': language,
  'title': title,
  'default': main,
  'forced': false,
};

final _details = {
  'container': 'matroska,webm',
  'durationMs': 1440000,
  'audioTracks': [
    _track(1, 'aac', 'jpn', main: true),
    _track(2, 'ac3', 'eng'),
    _track(3, 'aac', 'eng', title: 'Commentary'),
  ],
  'subtitleTracks': [_track(4, 'ass', 'eng', title: 'Signs'), _track(5, 'ass', 'eng', title: 'Full')],
  'conversion': {
    'revision': 'r',
    'videoCodec': 'avc1.640028',
    'containerStartMs': -7,
    'firstPictureMs': 7.5,
    'mediaOffsetMs': 7,
    'audioTracks': [
      {'index': 1, 'codec': 'mp4a.40.2', 'startMs': 0, 'copy': true},
      {'index': 2, 'codec': null, 'startMs': 0, 'copy': false},
      {'index': 3, 'codec': 'mp4a.40.2', 'startMs': 900, 'copy': false},
    ],
  },
};

void main() {
  const place = MediaPlace('anime', '', kind: 'anime');
  final episode = file('Azure Line - 04.mkv', id: 'e4');
  final others = [file('Clip.webm', id: 'c'), file('Talk.ts', id: 't')];

  late _Watch watch;
  late List<_Engine> engines;
  late List<String> requests;
  late bool offers;
  late FutureOr<http.Response> Function(http.BaseRequest request) answer;
  late FakePage page;

  setUp(() {
    watch = _Watch()..items.value = [state(episode, place: place)];
    engines = [];
    requests = [];
    offers = true;
    page = FakePage();
    answer = (_) => http.Response(jsonEncode(_details), 200);
  });

  Future<void> start(WidgetTester tester) async {
    final api = WebApi(
      Uri.parse('https://example.invalid/'),
      MockClient.streaming((request, _) async {
        requests.add('${request.method} ${request.url.path}${request.url.hasQuery ? '?${request.url.query}' : ''}');
        final response = switch (request.url.pathSegments) {
          ['api', 'roots'] => http.Response(
            jsonEncode({
              'roots': [
                {'id': 'anime', 'name': 'Anime', 'kind': 'anime'},
              ],
              if (offers) 'conversion': true,
            }),
            200,
          ),
          ['api', 'roots', _, 'entries'] => http.Response(
            jsonEncode({
              'path': '',
              'entries': [
                for (final f in [episode, ...others])
                  {'type': 'file', 'name': f.name, 'fileId': f.fileId, 'itemId': f.itemId, 'sizeBytes': 1},
              ],
            }),
            200,
          ),
          _ => await answer(request),
        };
        return http.StreamedResponse(Stream.value(response.bodyBytes), response.statusCode);
      }),
    )..onSignedOut = page.openSignIn;
    await tester.pumpWidget(
      MaterialApp(
        home: WebLibraryScreen(
          api: api,
          page: page,
          watch: watch,
          retryWatch: () {},
          createEngine: () {
            final engine = _Engine()..duration = const Duration(minutes: 24);
            engines.add(engine);
            return engine;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, String text) async {
    await tester.tap(find.textContaining(text).last);
    // An open question keeps the spinner turning.
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
  }

  for (final flag in [true, false]) {
    testWidgets('Continue and folders open a file alike with the flag $flag', (tester) async {
      offers = flag;
      final seen = <Object?>[];
      for (final fromFolder in [false, true]) {
        await start(tester);
        if (fromFolder) await tap(tester, 'Anime');
        requests.clear();
        await tap(tester, 'Azure Line - 04');
        final (:name, :play, start: from, :details, timeout: _) = engines.last.opened.single;
        seen.add((name, play, from, details?.audio, details?.tracks.length, [...requests].join(' ')));
        await tester.pumpWidget(const SizedBox.shrink());
      }
      expect(seen.first, seen.last);
      expect(seen.first, (
        episode.name,
        false,
        const Duration(seconds: 547),
        // English, not the default, and never the commentary.
        flag ? '2' : null,
        flag ? 5 : null,
        flag ? 'GET /api/files/f-e4?conversion=1' : '',
      ));
    });
  }

  testWidgets('other names are opened without a question', (tester) async {
    await start(tester);
    await tap(tester, 'Anime');
    requests.clear();
    for (final name in ['Clip', 'Talk']) {
      await tap(tester, name);
      expect(engines.last.opened.single.details, isNull);
      await tester.tap(find.byTooltip('Back'));
      await tester.pumpAndSettle();
    }
    expect(requests, isEmpty);
  });

  testWidgets('the choice for the series decides, and the details arrive whole', (tester) async {
    watch.preference.audioLanguage = 'ja';
    await start(tester);
    await tap(tester, 'Azure Line - 04');
    final (name: _, play: _, start: _, :details, :timeout) = engines.single.opened.single;
    expect(details!.audio, '1');
    expect(timeout, lessThanOrEqualTo(BrowserEngine.openTimeout));
    expect(details.tracks.where((t) => t.kind == TrackKind.subtitle).map((t) => t.id), ['4', '5']);
    final playing = details.audioTracks(playing: details.audio);
    expect(playing.map((t) => (t.id, t.isSelected)), [('1', true), ('2', false), ('3', false)]);
    final conversion = details.conversion!;
    expect(conversion.containerStart, const Duration(milliseconds: -7));
    expect(conversion.firstPicture, const Duration(microseconds: 7500));
    expect(conversion.mediaOffset, const Duration(milliseconds: 7));
    expect(conversion.audio['3'], (codec: 'mp4a.40.2', copy: false));
    // As the native player would choose with these tracks and this sound.
    expect(chooseSubtitle(details.tracks, playing.first)!.id, '4');
  });

  for (final status in [404, 422]) {
    testWidgets('a file the server cannot help with opens as it is ($status)', (tester) async {
      answer = (_) => http.Response('{"error":{"code":"x","message":""}}', status);
      await start(tester);
      await tap(tester, 'Azure Line - 04');
      expect(engines.single.opened.single.details, isNull);
    });
  }

  testWidgets('Play during a slow question starts it once it is ready', (tester) async {
    for (final presses in [1, 2]) {
      final slow = Completer<http.Response>();
      answer = (_) => slow.future;
      await start(tester);
      await tap(tester, 'Azure Line - 04');
      expect(engines.last.opened, isEmpty);
      for (var i = 0; i < presses; i++) {
        await tester.tap(find.byTooltip(i.isEven ? 'Play' : 'Pause'));
        await tester.pump();
      }
      slow.complete(http.Response(jsonEncode(_details), 200));
      await tester.pump();
      await tester.pump();
      expect(engines.last.opened.single.play, presses.isOdd);
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });

  testWidgets('leaving ends the question', (tester) async {
    var aborted = false;
    final slow = Completer<http.Response>();
    answer = (request) {
      unawaited((request as http.Abortable).abortTrigger!.then((_) => aborted = true));
      return slow.future;
    };
    await start(tester);
    await tap(tester, 'Azure Line - 04');
    await tester.tap(find.byTooltip('Back'));
    await tester.pumpAndSettle();
    expect(aborted, isTrue);
    slow.complete(http.Response(jsonEncode(_details), 200));
    await tester.pumpAndSettle();
    expect(engines.single.opened, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a question that fails is reported as what it is', (tester) async {
    answer = (_) => http.Response('', 502);
    await start(tester);
    await tap(tester, 'Azure Line - 04');
    expect(find.text('No connection to the server'), findsOneWidget);
    expect(engines.single.opened, isEmpty);

    final never = Completer<http.Response>();
    answer = (_) => never.future;
    await tap(tester, 'Try again');
    await tester.pump(const Duration(seconds: 30));
    expect(find.text('The video took too long to load'), findsOneWidget);

    answer = (_) => http.Response(jsonEncode(_details), 200);
    await tap(tester, 'Try again');
    expect(engines.single.opened.single.details!.audio, '2');
  });

  testWidgets('an ended session leads to the sign-in page', (tester) async {
    answer = (_) => http.Response('', 401);
    await start(tester);
    await tap(tester, 'Azure Line - 04');
    expect(page.calls, ['sign in']);
    expect(engines.single.opened, isEmpty);
  });
}
