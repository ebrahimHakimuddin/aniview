import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:aniview/anilist.dart';
import 'package:aniview/desktop/my_list.dart';
import 'package:aniview/downloads.dart';
import 'package:aniview/filler.dart';
import 'package:aniview/home_feed.dart';
import 'package:aniview/metadata.dart';
import 'package:aniview/platform.dart';
import 'package:aniview/player.dart';
import 'package:aniview/season_group.dart';
import 'package:aniview/settings.dart';
import 'package:aniview/social.dart' show CommentText;
import 'package:aniview/sources.dart';
import 'package:aniview/subtitles.dart';
import 'package:aniview/torrent.dart';
import 'package:aniview/ui.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'player_controls_test.dart' show Backend, SourceFixture;

/// The app's hot paths, measured through public entry points only, so the same file runs before and after a change:
///
///     flutter test test/perf_benchmark_test.dart
///
/// It prints one Markdown table. Counts (builds, requests) are exact. Times are debug-mode JIT on the host: good for
/// comparing two runs on one machine, not for what a phone takes. So no time is asserted, only that the measured
/// code still gives the right answers.

/// Timed runs of each benchmark, after [_warmups] untimed ones.
const _samples = 9, _warmups = 3;

final _rows = <String>[];

void _row(String name, String work, String result, [String best = '–']) =>
    _rows.add('| $name | $work | $result | $best |');

String _ms(num micros) => '${(micros / 1000).toStringAsFixed(3)} ms';

void _times(String name, String work, List<int> micros) {
  micros.sort();
  _row(name, work, _ms(micros[micros.length ~/ 2]), _ms(micros.first));
}

/// Times [run] on what [setup] makes, anew (and untimed) for each sample: a cache kept on the input can't carry over
/// from one sample to the next.
Future<void> _bench<T>(
  String name,
  String work, {
  required T Function(int sample) setup,
  required Object? Function(T input) run,
}) async {
  final micros = <int>[];
  for (var i = 0; i < _warmups + _samples; i++) {
    final input = setup(i);
    final clock = Stopwatch()..start();
    final result = run(input);
    if (result is Future) await result;
    clock.stop();
    if (i >= _warmups) micros.add(clock.elapsedMicroseconds);
  }
  _times(name, work, micros);
}

/// The elements [during] builds, by widget type.
Future<Map<String, int>> _builds(Future<void> Function() during) async {
  final builds = <String, int>{};
  final previous = debugOnRebuildDirtyWidget;
  debugOnRebuildDirtyWidget = (e, _) =>
      builds.update('${e.widget.runtimeType}', (n) => n + 1, ifAbsent: () => 1);
  try {
    await during();
  } finally {
    debugOnRebuildDirtyWidget = previous;
  }
  return builds;
}

int _total(Map<String, int> builds) => builds.values.fold(0, (a, b) => a + b);

Map<String, dynamic> _show(int i, {String status = 'CURRENT'}) => {
  'id': i,
  'title': {
    'userPreferred': 'Show ${(i * 7919) % 1000} of the ${i % 13} Realms',
    'romaji': 'Bangumi $i',
    'english': 'Show ${(i * 7919) % 1000} of the ${i % 13} Realms',
  },
  'coverImage': {'extraLarge': null, 'color': '#336699'},
  'format': 'TV',
  'seasonYear': 2000 + i % 25,
  'episodes': 24,
  'averageScore': 50 + i % 50,
  'genres': ['Action', 'Drama'],
  'mediaListEntry': {'status': status, 'progress': i % 24},
};

class _Lists extends LiveHomeSource {
  const _Lists(this.saved);
  final Map<String, List> saved;
  @override
  Future<Map<String, List>> lists({bool all = false}) async => saved;
}

/// The smallest MP4 [embedSubtitles] takes: a file type box and a movie header saying how long it runs.
Uint8List _mp4(Duration length) {
  List<int> u32(int v) =>
      (ByteData(4)..setUint32(0, v)).buffer.asUint8List().toList();
  List<int> box(String type, List<int> body) => [
    ...u32(8 + body.length),
    ...latin1.encode(type),
    ...body,
  ];
  return Uint8List.fromList([
    ...box('ftyp', [...latin1.encode('isom'), ...u32(0)]),
    ...box(
      'moov',
      box('mvhd', [
        ...u32(0), ...u32(0), ...u32(0), // version, created, modified
        ...u32(1000), ...u32(length.inMilliseconds),
        ...List.filled(76, 0),
        ...u32(2), // next track id
      ]),
    ),
  ]);
}

/// An FNV-1a hash, to tell that an output hasn't changed.
String _hash(List<int> bytes) => bytes
    .fold(0x811c9dc5, (h, b) => ((h ^ b) * 0x01000193) & 0xFFFFFFFF)
    .toRadixString(16);

void main() {
  final folder = Directory.systemTemp.createTempSync('aniview_perf');

  setUp(() async {
    SharedPreferences.setMockInitialValues({'resume': false});
    await Settings.load();
  });

  tearDownAll(() {
    folder.deleteSync(recursive: true);
    // ignore: avoid_print
    print(
      [
        '',
        '| Benchmark | Work | Result (median) | Best |',
        '|---|---|---:|---:|',
        ..._rows,
        '',
      ].join('\n'),
    );
  });

  void desktop(WidgetTester tester) {
    final old = isDesktop;
    isDesktop = true;
    addTearDown(() => isDesktop = old);
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
  }

  group('widgets', () {
    testWidgets('PlayerScreen, a tick a second with the controls hidden', (
      tester,
    ) async {
      desktop(tester);
      final previous = configureQuality;
      configureQuality = (_, _) async => const [];
      addTearDown(() => configureQuality = previous);
      final backend = Backend();
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(),
          home: PlayerScreen(
            media: const {
              'id': 7107001,
              'title': {'romaji': 'Fixture'},
            },
            source: SourceFixture(),
            episodes: const [
              Episode(1, ref: '1'),
              Episode(2, ref: '2'),
            ],
            index: 0,
            dub: false,
            backend: backend,
          ),
        ),
      );
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      // Playing on its own, the controls hide; let their fade finish.
      await tester.pump(const Duration(seconds: 4));
      await tester.pump(const Duration(seconds: 1));
      final controls = find.byKey(const ValueKey('controls'));
      expect(tester.widget<IgnorePointer>(controls).ignoring, isTrue);

      var second = 0;
      final micros = <int>[];
      Future<void> ticks(int count) async {
        for (var i = 0; i < count; i++) {
          second++;
          final clock = Stopwatch()..start();
          backend.emit({
            'position': second * 1000,
            'buffer': 100000,
            'duration': 100000,
            'playing': true,
            'buffering': false,
          });
          await tester.pump(const Duration(seconds: 1));
          micros.add(clock.elapsedMicroseconds);
        }
      }

      final builds = await _builds(() => ticks(10));
      expect(tester.widget<IgnorePointer>(controls).ignoring, isTrue);
      const work = '10 ticks, controls hidden';
      _row('PlayerScreen: all element builds', work, '${_total(builds)}');
      for (final type in [
        'PlayerScreen',
        'Theme',
        'IconButton',
        'Slider',
        'Text',
      ]) {
        _row('PlayerScreen: $type builds', work, '${builds[type] ?? 0}');
      }
      // Timed apart: counting slows the builds down.
      await ticks(10);
      micros.clear();
      await ticks(20);
      _times('PlayerScreen: frame', '1 tick, controls hidden', micros);

      // However little a hidden tick builds, the controls come back at the right time.
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(700, 400));
      await mouse.moveTo(const Offset(720, 420));
      await tester.pump();
      expect(tester.widget<IgnorePointer>(controls).ignoring, isFalse);
      expect(
        find.textContaining(formatDuration(Duration(seconds: second))),
        findsWidgets,
      );
      await mouse.removePointer();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 5));
    });

    for (final table in [false, true]) {
      final view = table ? 'table' : 'grid';
      testWidgets('DeskMyList, 500 shows as a $view', (tester) async {
        desktop(tester);
        AniList.token = 'test';
        addTearDown(() => AniList.token = null);
        final feed = HomeFeed(
          source: _Lists({
            'CURRENT': [for (var i = 1; i <= 500; i++) _show(i)],
          }),
        );
        addTearDown(feed.dispose);
        await tester.pumpWidget(
          MaterialApp(
            theme: buildTheme(),
            home: Scaffold(
              body: DeskMyList(
                feed,
                onReload: ({force = false}) {},
                onSignIn: () {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        if (table) {
          await tester.tap(find.byTooltip('Show table'));
          await tester.pumpAndSettle();
        }

        /// The one frame that shows what [act] changed: its builds, and its time over the same thing done again.
        Future<void> measure(
          String name,
          Future<void> Function(int i) act,
        ) async {
          final micros = <int>[];
          for (var i = 0; i < _warmups + _samples; i++) {
            await act(i);
            final clock = Stopwatch()..start();
            await tester.pump();
            if (i >= _warmups) micros.add(clock.elapsedMicroseconds);
            await tester.pumpAndSettle();
          }
          await act(_warmups + _samples);
          final builds = await _builds(tester.pump);
          await tester.pumpAndSettle();
          _row(
            'DeskMyList $view: $name, element builds',
            '500 shows, 1 frame',
            '${_total(builds)}',
          );
          _times(
            'DeskMyList $view: $name, frame',
            '500 shows, 1 frame',
            micros,
          );
        }

        // Title order, so a rebuild that sorts again shows up.
        await tester.tap(find.byTooltip('Sort'));
        await tester.pumpAndSettle();
        // The label ignores the pointer; the menu item behind it takes the tap.
        await tester.tap(find.text('Title').last, warnIfMissed: false);
        await tester.pumpAndSettle();
        // Sorted: the list's own first show is far down now.
        expect(find.text(Show(_show(1)).title), findsNothing);
        await tester.tap(find.byTooltip('Select several'));
        await tester.pumpAndSettle();

        final first = find
            .text(
              ([
                for (var i = 1; i <= 500; i++) Show(_show(i)).title,
              ]..sort()).first,
            )
            .first;
        await measure('toggle selection', (_) => tester.tap(first));
        // 13 toggles: picked.
        expect(find.text('1 selected'), findsOneWidget);

        final field = tester.widget<TextField>(find.byType(TextField));
        Future<void> type(String text) async {
          field.controller!.text = text;
          tester.widget<TextField>(find.byType(TextField)).onChanged!(text);
        }

        await measure(
          'type in the filter',
          (i) => type(i.isEven ? 'realm' : 'realms'),
        );
        await type('no such show');
        await tester.pumpAndSettle();
        expect(find.text('Nothing matches "no such show"'), findsOneWidget);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 5));
      });
    }

    String comment(int i) =>
        '__Episode ${i}__ was **great**!<br><br/>I <i>loved</i> the '
        '[soundtrack](https://example.com/ost/$i) &amp; the art.\n\n\n\n'
        'img220(https://example.com/$i.png)\n~~~"Best of the season" &quot;so far&quot;~~~ '
        'youtube(https://youtu.be/$i)\n${'Plain words about the story so far. ' * 6}'
        '~!They **win** in the end!~ See you next week &lt;3';

    testWidgets('CommentText', (tester) async {
      const count = 2000;
      Widget page(Iterable<Widget> children) => MaterialApp(
        home: Material(child: Column(children: children.toList())),
      );
      final micros = <int>[];
      for (var s = 0; s < _warmups + _samples; s++) {
        final comments = page([
          for (var i = 0; i < count; i++) CommentText(comment(s * count + i)),
        ]);
        final clock = Stopwatch()..start();
        // Built, not laid out: cleaning happens in build, and text layout would drown it.
        await tester.pumpWidget(comments, phase: EnginePhase.build);
        if (s >= _warmups) micros.add(clock.elapsedMicroseconds);
        await tester.pumpWidget(const SizedBox(), phase: EnginePhase.build);
      }
      _times('CommentText: first build', '$count distinct comments', micros);

      await tester.pumpWidget(page([CommentText(comment(1))]));
      expect(
        tester.widget<RichText>(find.byType(RichText)).text.toPlainText(),
        allOf(
          startsWith(
            'Episode 1 was great!\n\nI loved the soundtrack & the art.',
          ),
          contains('[image]\n"Best of the season" "so far" [video]'),
          contains('Spoiler · tap to show'),
        ),
      );
      final state = tester.state(find.byType(CommentText));
      await _bench(
        'CommentText: rebuild',
        '$count builds of one comment',
        setup: (_) => state,
        run: (state) {
          for (var i = 0; i < count; i++) {
            // ignore: invalid_use_of_protected_member
            state.build(state.context);
          }
          return null;
        },
      );
    });

    test('plainText', () async {
      const count = 2000;
      expect(plainText('<i>A</i> b<br>'), 'A b');
      await _bench(
        'plainText',
        '$count distinct descriptions',
        setup: (s) => [
          for (var i = 0; i < count; i++)
            '<p>No. ${s * count + i}</p>${'<b>Long</b> ago, in a <i>distant</i> land.<br><br>' * 8}',
        ],
        run: (texts) => [for (final t in texts) plainText(t)],
      );
    });
  });

  group('data', () {
    test('SeasonGroup.items', () async {
      const count = 40;
      final media = [
        for (var i = 0; i < count; i++)
          {
            'id': i,
            'seasonYear': 1990 + i ~/ 3,
            'title': {'romaji': 'Part $i'},
          },
      ];
      // A long line of sequels, with a side story off every fourth that leads back in.
      Future<List<(String, Map)>> relations(Map of) async {
        final i = of['id'] as int;
        return [
          if (i > 0) ('PREQUEL', media[i - 1]),
          if (i + 1 < count) ('SEQUEL', media[i + 1]),
          if (i % 4 == 0 && i + 3 < count) ('SEQUEL', media[i + 3]),
        ];
      }

      Future<SeasonGroup> loaded() async {
        final group = SeasonGroup(media.first, relations: relations);
        while (group.hasMore) {
          await group.loadMore();
        }
        return group;
      }

      final groups = [
        for (var i = 0; i < (_warmups + _samples) * 2; i++) await loaded(),
      ];
      expect(groups.first.items.map((m) => m['id']), [
        for (var i = 0; i < count; i++) i,
      ]);
      await _bench(
        'SeasonGroup.items: first read',
        '$count shows, 1 read',
        setup: (s) => groups[s + 1],
        run: (group) => group.items,
      );
      await _bench(
        'SeasonGroup.items: repeated',
        '$count shows, 100 reads',
        setup: (s) => groups[s + _warmups + _samples],
        run: (group) {
          var n = 0;
          for (var i = 0; i < 100; i++) {
            n += group.items.length;
          }
          return n;
        },
      );
      for (final group in groups) {
        group.dispose();
      }
    });

    /// 200 releases as Nyaa titles them, different in every [batch].
    List<Release> releases(int batch) => [
      for (var i = 0; i < 200; i++)
        Release(
          switch (i % 6) {
            0 =>
              '[SubsPlease] Sousou no Frieren $batch - ${i % 28 + 1} (1080p) [${(batch * 200 + i).toRadixString(16).padLeft(8, '0')}].mkv',
            1 =>
              '[Erai-raws] Sousou no Frieren $batch - ${i % 28 + 1} [720p][Multiple Subtitle].mkv',
            2 =>
              '[Judas] Sousou no Frieren $batch (Season 1) [1080p][HEVC x265 10bit][Dual-Audio] (Batch)',
            3 =>
              'Sousou no Frieren $batch S01E${'${i % 28 + 1}'.padLeft(2, '0')} 2160p WEB-DL AAC2.0 H.264-VARYG',
            4 => '[Group$i] Sousou no Frieren $batch (01-28) [1080p] [BD]',
            _ =>
              '[ASW] Sousou no Frieren $batch - ${i % 28 + 1} [1080p HEVC x265 10Bit][AAC]',
          },
          'hash$batch-$i',
          seeders: (i * 37) % 211,
          trusted: i % 5 == 0,
          curated: i % 50 == 0 ? Curated.best : null,
        ),
    ];

    test('rankReleases and episodesIn', () async {
      final all = releases(0);
      final ranked = rankReleases(all, {'hash0-7'}, group: 'ASW');
      // Cached first, then the group last played; a dead torrent is left out.
      expect(ranked.first.hash, 'hash0-7');
      expect(ranked[1].group, 'ASW');
      expect(ranked, hasLength(all.where((r) => r.seeders > 0).length));
      expect(episodesIn(all[3].title), (season: 1, from: 4, to: 4));

      List<List<Release>> batches(int s) => [
        for (var i = 0; i < 20; i++) releases(s * 20 + i),
      ];
      await _bench(
        'rankReleases',
        '200 releases × 20 lists',
        setup: batches,
        run: (lists) => [
          for (final list in lists) rankReleases(list, const {}, group: 'ASW'),
        ],
      );
      await _bench(
        'episodesIn',
        '200 titles × 20 lists',
        // Titles no benchmark has read yet.
        setup: (s) => batches(s + 1000),
        run: (lists) => [
          for (final list in lists)
            for (final r in list) episodesIn(r.title),
        ],
      );
    });

    test('embedSubtitles', () async {
      const gap = 950; // ms between lines, over 24 minutes
      final cues = <Cue>[
        for (var i = 0; i < 1500; i++)
          (
            start: Duration(milliseconds: i * gap),
            // Every tenth is a sign that stays up under the next lines.
            end: Duration(milliseconds: i * gap + (i % 10 == 0 ? 3000 : 800)),
            text: 'Line $i: 「こんにちは」, they said.',
          ),
      ];
      final video = _mp4(const Duration(minutes: 24));
      File copy(int s) =>
          File('${folder.path}/$s.mp4')..writeAsBytesSync(video);
      final made = copy(1000);
      await embedSubtitles(made.path, [('English', cues)]);
      // Pinned byte for byte: overlapping lines shown together, the gaps between them, and the track's header.
      final out = made.readAsBytesSync();
      expect((out.length, _hash(out)), (146936, '4d795b3'));
      await _bench(
        'embedSubtitles',
        '1,500 cues, 1 track, with file I/O',
        setup: copy,
        run: (file) => embedSubtitles(file.path, [('English', cues)]),
      );
    });

    test('Downloads.find and toPlay', () async {
      SharedPreferences.setMockInitialValues({
        'desktop_download_folder': folder.path,
      });
      await Settings.load();
      isDesktop = true;
      addTearDown(() => isDesktop = false);
      final downloads = Downloads.instance;
      await downloads.load();
      expect(downloads.storageError, isNull);
      addTearDown(downloads.items.clear);
      Map show(int i) => {'id': 1000 + i, 'idMal': 5000 + i};
      List<Download> saved() => [
        for (var s = 0; s < 25; s++)
          for (var e = 1; e <= 20; e++)
            Download(
              media: show(s),
              source: 'Fixture',
              number: e,
              dub: false,
              ref: '$e',
              status: DownloadStatus.done,
            ),
      ];
      // Two in three saved, spread over the whole list; the rest of shows with none.
      final asked = [
        for (var i = 0; i < 1000; i++)
          (show(i % 3 == 2 ? 100 + i : (i * 7) % 25), i % 20 + 1),
      ];
      Object fill(int _) {
        downloads.items
          ..clear()
          ..addAll(saved());
        return downloads;
      }

      fill(0);
      expect(
        asked.where((a) => downloads.find(a.$1, a.$2) != null),
        hasLength(667),
      );
      expect(downloads.find(show(3), 4)!.id, '1003-4-sub');
      expect(downloads.find(show(3), 4, dub: true), isNull);
      expect(downloads.toPlay(show(3), 4, dub: true)!.id, '1003-4-sub');
      await _bench(
        'Downloads.find',
        '500 downloads, 1,000 lookups',
        setup: fill,
        run: (_) => [for (final (m, n) in asked) downloads.find(m, n)],
      );
      await _bench(
        'Downloads.toPlay',
        '500 downloads, 1,000 lookups (dub asked, sub saved)',
        setup: fill,
        run: (_) => [
          for (final (m, n) in asked) downloads.toPlay(m, n, dub: true),
        ],
      );
    });

    test('Settings getters', () async {
      const reads = 2000;
      Settings.subtitleAppearance = Settings.subtitleAppearance.copyWith(
        size: 30,
      );
      Settings.tvRemotes = {
        for (var i = 0; i < 3; i++)
          'tv-$i': {
            'key': 'k' * 44,
            'name': 'TV $i',
            'address': '192.168.1.$i:4000',
          },
      };
      expect(Settings.subtitleSize, 30);
      expect(Settings.tvRemotes['tv-2']['name'], 'TV 2');
      for (final (name, read) in <(String, Object? Function())>[
        ('subtitleAppearance', () => Settings.subtitleAppearance),
        ('subtitleSize', () => Settings.subtitleSize),
        ('tvRemotes', () => Settings.tvRemotes),
      ]) {
        await _bench(
          'Settings.$name',
          '2,000 reads',
          setup: (_) => null,
          run: (_) {
            Object? last;
            for (var i = 0; i < reads; i++) {
              last = read();
            }
            return last;
          },
        );
      }
      // A write is read back at once.
      Settings.subtitleSize = 26;
      expect(Settings.subtitleAppearance.size, 26);
    });

    test('showSlug', () async {
      List<(String, String)> catalog() => [
        for (var i = 0; i < 500; i++)
          (
            'show-$i',
            i % 4 == 0 ? 'Shouwa Story $i (Other Name $i)' : 'Shouwa Story $i',
          ),
      ];
      // By name, by the name in brackets, and not listed.
      final asked = [
        for (var i = 0; i < 100; i++)
          {
            'title': {
              'english': switch (i % 3) {
                0 => 'Showa Story ${i * 5}',
                1 => 'Other Name ${i * 4}',
                _ => 'Unlisted $i',
              },
              'romaji': 'Bangumi $i',
            },
          },
      ];
      expect(
        [for (final m in asked.take(3)) showSlug(catalog(), m)],
        ['show-0', 'show-4', null],
      );
      await _bench(
        'Filler.showSlug: one list',
        '500 shows, 100 lookups',
        setup: (_) => catalog(),
        run: (shows) => [for (final m in asked) showSlug(shows, m)],
      );
      // As Filler.of calls it, which reads the list from storage anew for each show.
      await _bench(
        'Filler.showSlug: list read anew',
        '500 shows, 100 lookups',
        setup: (_) => [for (final _ in asked) catalog()],
        run: (lists) => [
          for (final (i, m) in asked.indexed) showSlug(lists[i], m),
        ],
      );
    });

    test('behindOn', () async {
      // MyAnimeList's entries, which don't say what airs next, so each is looked up among the released.
      final current = [
        for (var i = 0; i < 100; i++)
          {
            'id': 'mal:$i',
            'idMal': i,
            'status': 'RELEASING',
            'mediaListEntry': {'status': 'CURRENT', 'progress': 3},
          },
      ];
      final released = [
        for (var i = 199; i >= 0; i--)
          {
            'episode': 3 + i % 4,
            'media': {'id': 10000 + i, 'idMal': i},
          },
      ];
      const season = ('FALL', 2026);
      final behind = behindOn(current, released, season: season);
      expect(behind, hasLength(75));
      expect(behind.first.media['idMal'], 1);
      expect(behind.first.episodes, 1);
      await _bench(
        'behindOn',
        '100 watching × 200 released, 100 calls',
        setup: (_) => null,
        run: (_) {
          var n = 0;
          for (var i = 0; i < 100; i++) {
            n += behindOn(current, released, season: season).length;
          }
          return n;
        },
      );
    });
  });

  test('mappingsOf requests', () async {
    final original = httpClient;
    addTearDown(() => httpClient = original);
    var requests = 0;
    final body = jsonEncode({
      'mappings': {'anilist_id': 1, 'mal_id': 2},
      'episodes': {
        for (var i = 1; i <= 24; i++)
          '$i': {
            'title': {'en': 'Episode $i'},
            'overview': 'What happens. ' * 10,
          },
      },
    });
    httpClient = MockClient((_) async {
      requests++;
      return http.Response(body, 200);
    });
    Future<int> count(Future<void> Function() calls) async {
      requests = 0;
      await calls();
      return requests;
    }

    // Shows no other test asks for, as a cache may outlive the test.
    final inTurn = await count(() async {
      for (var i = 0; i < 10; i++) {
        final json = await mappingsOf({'id': 7107101});
        expect((json['mappings'] as Map)['mal_id'], 2);
      }
    });
    final atOnce = await count(
      () => Future.wait([
        for (var i = 0; i < 10; i++) mappingsOf({'id': 7107102}),
      ]),
    );
    final page = await count(() async {
      const media = {'id': 7107103, 'idMal': 2};
      expect(await idsOf(media), (1, 2));
      expect(await episodeInfo(media), hasLength(24));
    });
    final distinct = await count(() async {
      for (var i = 0; i < 10; i++) {
        await mappingsOf({'id': 7107110 + i});
      }
    });
    expect(inTurn, inInclusiveRange(1, 10));
    expect(atOnce, inInclusiveRange(1, 10));
    expect(distinct, 10);
    _row('mappingsOf: in turn', '10 calls, one show', '$inTurn requests');
    _row('mappingsOf: at once', '10 calls, one show', '$atOnce requests');
    _row('idsOf + episodeInfo', '1 each, one show', '$page requests');
    _row('mappingsOf: control', '10 calls, ten shows', '$distinct requests');
  });
}
