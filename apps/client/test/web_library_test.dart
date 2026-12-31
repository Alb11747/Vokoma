import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vokoma/api/web_api.dart';
import 'package:vokoma/features/web/web_library_rows.dart';
import 'package:vokoma/features/web/web_library_screen.dart';
import 'package:vokoma/features/web/web_watch.dart';
import 'package:vokoma/sync/watch_state.dart';

import 'web_app_test.dart' show FailingEngine, FakePage;

const stamp = '[2026-12-28T18-03-11.000Z] example_channel - ';
const longTitle = 'Coastal railway megaproject with viewers: rebuilding the harbor district from scratch, part 2';

SeriesInfo series(num? episode, {String title = 'Azure Line', int? season = 1, String? special}) =>
    SeriesInfo(title: title, season: season, episode: episode, special: special);

FileEntry file(String name, {SeriesInfo? series, String? id, String? displayTitle}) => FileEntry(
  name,
  fileId: 'f-${id ?? name}',
  itemId: id ?? name,
  sizeBytes: 1200000000,
  duration: const Duration(minutes: 24),
  series: series,
  displayTitle: displayTitle,
);

WatchItem state(
  FileEntry file, {
  required MediaPlace place,
  int? seconds = 547,
  int at = 1,
  int? durationMs = 1440000,
  bool watched = false,
  int? marked,
  bool missing = false,
}) => WatchItem(
  itemId: file.itemId!,
  name: file.name.replaceFirst(RegExp(r'\.\w+$'), ''),
  place: place,
  file: missing ? null : file,
  series: file.series,
  durationMs: durationMs,
  position: seconds == null ? null : (ms: seconds * 1000, at: at),
  watched: watched,
  markedWatchedAt: marked,
);

class LibraryWatch extends WebWatch {
  final items = ValueNotifier(<WatchItem>[]);
  final started = <String>[];
  Future<void>? first;

  @override
  Listenable get changes => items;
  @override
  Future<void> get ready async => first;
  @override
  List<WatchItem> recent() =>
      items.value.where((i) => i.position != null).toList()..sort((a, b) => b.position!.at.compareTo(a.position!.at));
  @override
  Map<String, WatchItem> folder(MediaPlace place) => {
    for (final i in items.value)
      if (i.place!.rootId == place.rootId && i.place!.folder == place.folder) i.itemId: i,
  };
  @override
  Future<Duration> startOf(FileEntry file, MediaPlace place) async {
    started.add('${place.kind} ${place.rootId}/${place.folder}/${file.name}');
    return items.value.where((i) => i.itemId == file.itemId).firstOrNull?.resumeAt ?? Duration.zero;
  }
}

void main() {
  group('labels', () {
    String text(MediaLabel label) => [label.title, ?label.detail].join(' | ');
    String episode(String name, SeriesInfo s) => text(labelOf(name, series: s, withSeries: false));

    test('an episode leads with its number and keeps only the new part of its name', () {
      for (final (name, info, expected) in [
        ('Azure Line - 04 - Summer Freight.mkv', series(4), 'Season 1 · Episode 4 | Summer Freight'),
        (
          '[Group] Azure Line - S01E04v2 - Summer Freight (BD 1080p) [A1B2C3D4].mkv',
          series(4),
          'Season 1 · Episode 4 | Summer Freight (BD 1080p) [A1B2C3D4]',
        ),
        ('[Group] Azure Line - 04 [1080p].mkv', series(4, season: null), 'Episode 4 | [1080p]'),
        ('azure.line.s01e04.mkv', series(4), 'Season 1 · Episode 4'),
        ('86 - 03.mkv', series(3, title: '86', season: null), 'Episode 3'),
        ('Azure Line - 12.5 - Recap.mkv', series(12.5), 'Season 1 · Episode 12.5 | Recap'),
        ('Azure Line - 4 Days.mkv', series(4), 'Season 1 · Episode 4 | 4 Days'),
        ('Azure Line - OVA 1.mkv', series(1, special: 'ova'), 'Season 1 · OVA 1 | OVA 1'),
        ('04 - Summer Freight.mkv', series(4), 'Season 1 · Episode 4 | 04 - Summer Freight'),
        ('星の海 - 第04話.mkv', series(4, title: '星の海', season: null), 'Episode 4 | 第04話'),
        ('Azure Lines - 04.mkv', series(4), 'Season 1 · Episode 4 | Azure Lines - 04'),
        ('A Film (2019).mkv', series(null, title: 'A Film', season: null), 'A Film | (2019)'),
      ]) {
        expect(episode(name, info), expected);
      }
    });

    test('a recording leads with its title', () {
      final local = DateTime.utc(2026, 12, 28, 18, 3, 11).toLocal().toIso8601String().replaceFirst('T', ' ');
      expect(text(labelOf('$stamp$longTitle.ts')), '$longTitle | ${local.substring(0, 16)} · example_channel');
      expect(
        text(labelOf('$stamp$longTitle.ts', full: true)),
        '$longTitle | ${local.substring(0, 19)} · example_channel · .ts',
      );
      for (final name in ['[2026-02-30T18-03-11.000Z] a - b', '[2026-12-28] a - b', '${stamp.trimRight()} ']) {
        expect(text(labelOf('$name.ts')), name);
      }
      // A synced name has no extension, so this is not one.
      expect(text(labelOf('Part 2.5')), 'Part 2.5');
    });

    test('different parsed series with the same corrected episode label keep full filenames', () {
      final files = [
        file('[North] Azure Line - 04.mkv', series: series(4), displayTitle: 'The Tidewater Express'),
        file(
          '[South] Blue Rail - 04.mp4',
          series: series(4, title: 'Blue Rail'),
          displayTitle: 'The Tidewater Express',
        ),
      ];
      expect(folderLabels(files, isRoot: false).map(text), [
        for (final f in files) 'The Tidewater Express · Season 1 · Episode 4 | ${f.name}',
      ]);
    });

    test('files of one folder never look the same', () {
      List<String> labels(List<FileEntry> files, {bool isRoot = false}) =>
          folderLabels(files, isRoot: isRoot).map(text).toList();
      expect(
        labels([
          file('[One] Azure Line - 04 [1080p].mkv', series: series(4)),
          file('[Two] Azure Line - 04 [720p].mkv', series: series(4)),
          file('[One] Azure Line - 05.mkv', series: series(5)),
        ]),
        [
          'Season 1 · Episode 4 | [One] Azure Line - 04 [1080p].mkv',
          'Season 1 · Episode 4 | [Two] Azure Line - 04 [720p].mkv',
          'Season 1 · Episode 5',
        ],
      );
      expect(labels([file('Clip.mkv'), file('Clip.mp4'), file('Other.mp4')]), ['Clip.mkv', 'Clip.mp4', 'Other']);
      expect(labels([file('${stamp}Talk.ts'), file('${stamp.replaceFirst('11.', '45.')}Talk.ts')]).toSet().length, 2);
      final mixed = [
        file('Azure Line - 04.mkv', series: series(4)),
        file('River - 04.mkv', series: series(4, title: 'River')),
      ];
      expect(labels(mixed), ['Azure Line · Season 1 · Episode 4', 'River · Season 1 · Episode 4']);
      expect(labels([mixed.first], isRoot: true), ['Azure Line · Season 1 · Episode 4']);
    });
  });

  const anime = MediaPlace('anime', 'Azure Line/Season 1', kind: 'anime');
  const streams = MediaPlace('streams', '', kind: 'stream');
  const release = '[Example-Group] Azure Line - 04 - Summer Freight (BD 1080p HEVC 10bit FLAC) [A1B2C3D4].mkv';
  final episodes = [
    for (var i = 1; i <= 6; i++)
      file(i == 4 ? release : 'Azure Line - 0$i - Part $i.mkv', id: 'e$i', series: series(i)),
  ];
  final recording = file('$stamp$longTitle.ts', id: 's1');

  late LibraryWatch watch;
  late List<FailingEngine> engines;
  setUp(() {
    watch = LibraryWatch();
    engines = [];
  });

  String? savedTitle;
  Map<String, Object?> entry(FileEntry f) => {
    'type': 'file',
    'name': f.name,
    'fileId': f.fileId,
    'itemId': f.itemId,
    'sizeBytes': f.sizeBytes,
    'durationMs': f.duration!.inMilliseconds,
    if (f.series != null) 'series': f.series,
    'displayTitle': ?savedTitle,
  };

  Future<void> start(
    WidgetTester tester, {
    Size size = const Size(390, 844),
    double textScale = 1,
    bool settle = true,
  }) async {
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = size;
    tester.platformDispatcher.textScaleFactorTestValue = textScale;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final api = WebApi(
      Uri.parse('https://example.invalid/'),
      MockClient((request) async {
        if (request.url.path == '/api/roots') {
          return http.Response(
            jsonEncode({
              'roots': [
                {'id': 'anime', 'name': 'Anime', 'kind': 'anime'},
                {'id': 'streams', 'name': 'Stream recordings', 'kind': 'stream'},
              ],
            }),
            200,
          );
        }
        final path = request.url.queryParameters['path'] ?? '';
        final entries = switch ((request.url.pathSegments[2], path)) {
          ('streams', '') => [entry(recording)],
          ('anime', '') => [
            {'type': 'folder', 'name': 'Azure Line'},
          ],
          ('anime', 'Azure Line') => [
            {'type': 'folder', 'name': 'Season 1'},
          ],
          _ => [for (final f in episodes) entry(f)],
        };
        return http.Response.bytes(utf8.encode(jsonEncode({'path': path, 'entries': entries})), 200);
      }),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: WebLibraryScreen(
          api: api,
          page: FakePage(),
          watch: watch,
          retryWatch: () {},
          createEngine: () {
            final engine = FailingEngine()..duration = const Duration(minutes: 24);
            engines.add(engine);
            return engine;
          },
        ),
      ),
    );
    // A spinner never settles.
    await (settle ? tester.pumpAndSettle() : tester.pump(const Duration(seconds: 1)));
  }

  Future<void> openEpisodes(WidgetTester tester) async {
    for (final name in ['Anime', 'Azure Line', 'Season 1']) {
      await tester.tap(find.text(name));
      await tester.pumpAndSettle();
    }
  }

  testWidgets('reload shows a correction even in a single-series folder and strips the parsed prefix', (tester) async {
    await start(tester);
    await openEpisodes(tester);
    expect(find.text('Season 1 · Episode 4'), findsOneWidget);
    savedTitle = 'The Tidewater Express';
    addTearDown(() => savedTitle = null);
    await tester.tap(find.byTooltip('Reload'));
    await tester.pumpAndSettle();
    expect(find.text('The Tidewater Express · Season 1 · Episode 4'), findsOneWidget);
    expect(find.text('Summer Freight (BD 1080p HEVC 10bit FLAC) [A1B2C3D4]'), findsOneWidget);
  });

  testWidgets('continues the right version in the right folder', (tester) async {
    watch.items.value = [
      state(episodes[3], place: anime, at: 2),
      state(recording, place: streams, seconds: 5530, durationMs: 17825000),
    ];
    await start(tester);
    // Alone on the start screen, the whole name says which version it is.
    expect(find.text('Azure Line · Season 1 · Episode 4'), findsOneWidget);
    expect(find.text(release), findsOneWidget);
    expect(find.text('Resume at 9:07 of 24:00'), findsOneWidget);
    expect(find.text(longTitle), findsOneWidget);
    expect(find.textContaining('example_channel · .ts'), findsOneWidget);
    expect(find.text('Resume at 1:32:10 of 4:57:05'), findsOneWidget);

    await tester.tap(find.text(release));
    await tester.pumpAndSettle();
    expect(watch.started, ['anime anime/Azure Line/Season 1/$release']);
    expect(engines.single.calls, ['open $release 547']);
    expect(find.text('9:07 / 24:00'), findsOneWidget);
    await tester.tap(find.byTooltip('Back'));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('Open folder').first);
    await tester.pumpAndSettle();
    expect(find.text('Azure Line / Season 1'), findsOneWidget);
    expect(find.text('Season 1 · Episode 5'), findsOneWidget);
    await tester.tap(find.byTooltip('Up'));
    await tester.pumpAndSettle();
    expect(find.text('Season 1'), findsOneWidget);
    await tester.tap(find.byTooltip('Up'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Up'));
    await tester.pumpAndSettle();
    expect(find.text('Continue'), findsOneWidget);
  });

  testWidgets('rows show where each file opens, also after a mark by hand', (tester) async {
    watch.items.value = [
      state(episodes[0], place: anime, seconds: null, watched: true),
      state(episodes[1], place: anime, seconds: 1439, watched: true),
      // Marked after it was left: nothing to continue, but it opens there.
      state(episodes[2], place: anime, seconds: 300, at: 1, watched: true, marked: 2),
      state(episodes[3], place: anime, at: 3),
      state(episodes[4], place: anime, seconds: 60, durationMs: null),
    ];
    await start(tester);
    await openEpisodes(tester);
    String row(int i) => tester
        .widgetList<Text>(find.descendant(of: find.byType(FileRow).at(i), matching: find.byType(Text)))
        .map((t) => t.data ?? t.textSpan!.toPlainText())
        .join('|');
    expect(row(0), 'Season 1 · Episode 1|Part 1|Watched · 24:00 · 1.2 GB');
    expect(row(1), 'Season 1 · Episode 2|Part 2|Watched · 24:00 · 1.2 GB');
    expect(row(2), 'Season 1 · Episode 3|Part 3|Watched · Resume at 5:00 of 24:00 · 1.2 GB');
    expect(row(3), contains('Resume at 9:07 of 24:00 · 1.2 GB'));
    expect(row(4), 'Season 1 · Episode 5|Part 5|Resume at 1:00 · 1.2 GB');
    expect(row(5), 'Season 1 · Episode 6|Part 6|24:00 · 1.2 GB');
    expect(find.byType(LinearProgressIndicator), findsNWidgets(2));

    await tester.tap(find.text('Season 1 · Episode 3'));
    await tester.pumpAndSettle();
    expect(engines.single.calls, ['open ${episodes[2].name} 300']);
    await tester.tap(find.byTooltip('Back'));
    await tester.pumpAndSettle();

    watch.items.value = [state(episodes[5], place: anime, seconds: 600)];
    await tester.pumpAndSettle();
    expect(find.textContaining('Resume at', findRichText: true), findsOneWidget);
    expect(row(5), contains('Resume at 10:00 of 24:00'));
  });

  testWidgets('waits for the first sync before the start screen', (tester) async {
    final first = Completer<void>();
    watch.first = first.future;
    await start(tester, settle: false);
    expect(find.text('Library'), findsNothing);
    first.complete();
    await tester.pumpAndSettle();
    expect(find.text('Library'), findsOneWidget);
    // No history, no empty heading.
    expect(find.text('Continue'), findsNothing);
  });

  testWidgets('a deleted file is not offered', (tester) async {
    watch.items.value = [state(episodes[3], place: anime, missing: true)];
    await start(tester);
    expect(find.text('No longer on the server'), findsOneWidget);
    await tester.tap(find.text('Azure Line · Season 1 · Episode 4'));
    await tester.pumpAndSettle();
    expect(engines, isEmpty);
  });

  for (final (size, scale) in [
    (const Size(320, 640), 1.0),
    (const Size(390, 844), 1.0),
    (const Size(390, 844), 2.0),
    (const Size(1440, 900), 1.0),
  ]) {
    testWidgets('fits ${size.width.toInt()} at text size $scale', (tester) async {
      watch.items.value = [
        state(episodes[3], place: anime, at: 2),
        state(recording, place: streams, seconds: 5530, durationMs: 17825000),
      ];
      // An overflow fails the test by itself.
      await start(tester, size: size, textScale: scale);
      await tester.tap(find.byTooltip('Open folder').first);
      await tester.pumpAndSettle();
      expect(find.byType(FileRow), findsWidgets);
    });
  }
}
