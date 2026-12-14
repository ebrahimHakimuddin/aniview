import 'dart:io';

import 'package:aniview/downloads.dart';
import 'package:aniview/episode_actions.dart';
import 'package:aniview/platform.dart';
import 'package:aniview/player.dart';
import 'package:aniview/settings.dart';
import 'package:aniview/sources.dart';
import 'package:aniview/ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'player_controls_test.dart' show Backend, SourceFixture;

/// Plays like the app's, but can't open [broken].
class _Backend extends Backend {
  _Backend([this.broken]);
  final String? broken;

  @override
  Future<void> call(String method, Map<String, Object?> args) async {
    if (method == 'open' && broken != null && '${args['url']}' == broken) {
      opened.add(broken!);
      return emit({'error': 'broken file'});
    }
    return super.call(method, args);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const media = {
    'id': 4242,
    'idMal': 77,
    'title': {'romaji': 'Fixture'},
  };
  final downloads = Downloads.instance;
  tearDown(() => downloads.items.clear());

  Download download({bool dub = false, Map of = media}) => Download(
    media: of,
    source: 'Fixture',
    number: 1,
    dub: dub,
    ref: '1',
    status: DownloadStatus.done,
  )..video = dub ? 'dub.mp4' : 'sub.mp4';

  Future<(SourceFixture, List<String>)> play(
    WidgetTester tester, {
    required bool dub,
    bool stream = false,
    String? broken,
  }) async {
    SharedPreferences.setMockInitialValues({'resume': false});
    await Settings.load();
    final source = SourceFixture();
    final backend = _Backend(broken);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(),
        home: PlayerScreen(
          media: media,
          source: source,
          episodes: const [Episode(1, ref: '1')],
          index: 0,
          dub: dub,
          stream: stream,
          backend: backend,
        ),
      ),
    );
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
    return (source, backend.opened);
  }

  late Directory folder;
  setUpAll(() async {
    folder = Directory.systemTemp.createTempSync('aniview_first');
    SharedPreferences.setMockInitialValues({
      'desktop_download_folder': folder.path,
    });
    await Settings.load();
    isDesktop = true;
    await downloads.load();
    isDesktop = false;
  });
  tearDownAll(() => folder.deleteSync(recursive: true));

  for (final dub in [false, true]) {
    testWidgets(
      'online, a sub download plays with ${dub ? 'dub' : 'sub'} chosen',
      (tester) async {
        downloads.items.add(download());
        final (site, opened) = await play(tester, dub: dub);
        expect(opened.single, endsWith('sub.mp4'));
        expect(site.requested, isEmpty);
      },
    );
  }

  testWidgets('asked to stream, the site plays', (tester) async {
    downloads.items.add(download());
    final (site, opened) = await play(tester, dub: true, stream: true);
    expect(opened, ['/tmp/fixture.mp4']);
    expect(site.requested, [1]);
  });

  testWidgets("a download that won't play gives way to the site", (
    tester,
  ) async {
    final d = download();
    downloads.items.add(d);
    final file = downloads.streamFor(d).url;
    final (_, opened) = await play(tester, dub: false, broken: file);
    expect(opened, [file, '/tmp/fixture.mp4']);
  });

  test('the chosen audio comes first when both are downloaded', () {
    downloads.items.addAll([download(), download(dub: true)]);
    for (final dub in [false, true]) {
      expect(downloads.toPlay(media, 1, dub: dub)!.dub, dub);
    }
  });

  test('a show is the same one whichever list it was opened from', () {
    const mal = {'id': 'mal:77', 'idMal': 77};
    downloads.items.add(download());
    expect(downloads.toPlay(mal, 1, dub: false), isNotNull);
    expect(downloads.entry(mal, 1, false), isNotNull);
    expect(downloads.forMedia(mal), hasLength(1));
    downloads.items.clear();
    downloads.items.add(download(of: mal));
    expect(downloads.toPlay(media, 1, dub: false), isNotNull);
    expect(downloads.entry(media, 1, false), isNotNull);
    const other = {'id': 5, 'idMal': 6};
    expect(downloads.toPlay(other, 1, dub: false), isNull);
    expect(downloads.entry(other, 1, false), isNull);
  });

  test('streaming it is offered only where both are possible', () {
    List<EpisodeAction> of(Source? site) => ShowEpisodes(
      media,
      const [Episode(1, ref: '1')],
      site: site,
      dub: true,
      signedIn: false,
    ).actionsFor(const Episode(1, ref: '1'), watched: false);
    expect(of(SourceFixture()), isNot(contains(EpisodeAction.stream)));
    downloads.items.add(download());
    expect(of(SourceFixture()), contains(EpisodeAction.stream));
    expect(of(null), isNot(contains(EpisodeAction.stream)));
  });
}
