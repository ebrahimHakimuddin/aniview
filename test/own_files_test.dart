import 'dart:io';

import 'package:aniview/downloads.dart';
import 'package:aniview/own_files.dart';
import 'package:aniview/platform.dart';
import 'package:aniview/settings.dart';
import 'package:aniview/sources.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

Map _show(String romaji, {int id = 1, String? english}) => {
  'id': id,
  'title': {'romaji': romaji, 'english': english},
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('which episode a file is', () {
    final frieren = _show(
      'Sousou no Frieren',
      english: "Frieren: Beyond Journey's End",
    );
    for (final (path, number) in <(String, num?)>[
      ('[SubsPlease] Sousou no Frieren - 10 (1080p) [ABCD1234].mkv', 10),
      ('Frieren Beyond Journeys End S01E10 1080p WEB-DL.mkv', 10),
      ("Frieren.Beyond.Journey's.End.S01E10.mkv", 10),
      ('Sousou no Frieren/10.mkv', 10),
      ('Sousou no Frieren/Season 1/Episode 10.mp4', 10),
      ('[SubsPlease] Sousou no Frieren - 10.srt', null),
      ('Sousou no Frieren S02E10.mkv', null),
      ('Sousou no Frieren/Season 2/Episode 10.mp4', null),
      ('Another Show - 10.mkv', null),
      ('10.mkv', null),
    ]) {
      test(path, () => expect(ownEpisode(path, frieren), number));
    }

    // Other ways to name them, and what only looks like one.
    for (final (path, media, want) in <(String, Map, num?)>[
      ('Overlord 2 - 05.mkv', _show('Overlord'), null),
      ('Overlord II - 05.mkv', _show('Overlord'), null),
      ('Overlord II - 05.mkv', _show('Overlord II'), 5),
      ('[G] Mob Psycho 100 - 05.mkv', _show('Mob Psycho 100'), 5),
      ('86 - 05.mkv', _show('86'), 5),
      ('[G] One Piece - 1071v2 (1080p).mkv', _show('One Piece'), 1071),
      ('One Piece 1071.mkv', _show('One Piece'), 1071),
      ('Frieren 05 [1080p].mkv', _show('Frieren'), 5),
      ('Frieren_05.mkv', _show('Frieren'), 5),
      ('Frieren - 05.mp4', _show('Frieren'), 5),
      ('Frieren - 05.m4v', _show('Frieren'), 5),
      ('Frieren - 05.ts', _show('Frieren'), 5),
      ('Frieren - 05.MKV', _show('Frieren'), 5),
      ('Frieren E05.mkv', _show('Frieren'), 5),
      ('Frieren Ep 05.mkv', _show('Frieren'), 5),
      ('Frieren Episode 5.mkv', _show('Frieren'), 5),
      ('Frieren 1x05.mkv', _show('Frieren'), 5),
      ('Frieren.S01E05.1080p.BluRay.x264.mkv', _show('Frieren'), 5),
      ('Frieren S01 E05.mkv', _show('Frieren'), 5),
      ('Frieren - S01E05 - A Title 3.mkv', _show('Frieren'), 5),
      ('Frieren/Frieren - 05 - The Hero.mkv', _show('Frieren'), 5),
      ('Frieren - 01-12.mkv', _show('Frieren'), null),
      ('Frieren - NCOP1.mkv', _show('Frieren'), null),
      ('Frieren/Extras/01.mkv', _show('Frieren'), null),
      ('Frieren/NC/Frieren - NCED 01.mkv', _show('Frieren'), null),
      (
        'Spy x Family S2 - 03.mkv',
        _show('SPY×FAMILY', english: 'SPY x FAMILY'),
        null,
      ),
      (
        'Spy x Family S2 - 03.mkv',
        _show('SPY×FAMILY Season 2', english: 'SPY x FAMILY Season 2'),
        3,
      ),
      ('Re.Zero - 05.mkv', _show('Re:Zero'), 5),
      ('Bleach/Season 2/Bleach - 03.mkv', _show('Bleach'), null),
      ('Steins;Gate 0 - 03.mkv', _show('Steins;Gate'), null),
      ('Steins;Gate 0 - 03.mkv', _show('Steins;Gate 0'), 3),
      ('Haikyuu!! - 05.mkv', _show('Haikyuu!!'), 5),
      ('Frieren Movie - 01.mkv', _show('Frieren'), null),
      (
        '鬼滅の刃 - 05.mkv',
        {
          'id': 1,
          'title': {'romaji': 'Kimetsu no Yaiba', 'native': '鬼滅の刃'},
        },
        5,
      ),
    ]) {
      test(
        '$path / ${media['title']['romaji']}',
        () => expect(ownEpisode(path, media), want),
      );
    }

    test('a later season matches only its own files', () {
      final second = _show('Sousou no Frieren 2nd Season');
      expect(ownEpisode('Sousou no Frieren S02E03.mkv', second), 3);
      expect(ownEpisode('Sousou no Frieren 2nd Season - 03.mkv', second), 3);
      expect(ownEpisode('Sousou no Frieren - 03.mkv', second), null);
    });

    test('seasons told by a number', () {
      for (final title in ['Overlord II', 'Overlord Season 2']) {
        for (final path in [
          'Overlord II - 05.mkv',
          'Overlord 2 - 05.mkv',
          'Overlord S02E05.mkv',
          'Overlord 2x05.mkv',
          'Overlord 2/05.mkv',
        ]) {
          if (title.endsWith('2') && path.startsWith('Overlord II')) continue;
          expect(ownEpisode(path, _show(title)), 5, reason: '$title: $path');
          expect(ownEpisode(path, _show('Overlord')), null, reason: path);
        }
        expect(ownEpisode('Overlord - 05.mkv', _show(title)), null);
      }
      expect(ownEpisode('Overlord 1 - 05.mkv', _show('Overlord')), 5);
      expect(ownEpisode('Overlord 01-13/05.mkv', _show('Overlord')), 5);
      expect(ownEpisode('Overlord 2.mkv', _show('Overlord')), null);
    });

    test("a longer title isn't the shorter one", () {
      expect(ownEpisode('Naruto Shippuden - 05.mkv', _show('Naruto')), null);
      expect(ownEpisode('Naruto - 05.mkv', _show('Naruto')), 5);
    });
  });

  group('playing them', () {
    late Directory parent, root;
    final media = _show('Sousou no Frieren');
    const episodes = [Episode(9, ref: 'r9'), Episode(10, ref: 'r10')];
    final downloads = Downloads.instance;

    setUp(() async {
      isDesktop = true;
      parent = Directory.systemTemp.createTempSync('aniview_own');
      root = Directory('${parent.path}/AniView')..createSync();
      SharedPreferences.setMockInitialValues({
        'desktop_download_folder': parent.path,
      });
      await Settings.load();
      await downloads.load();
    });
    tearDown(() {
      isDesktop = false;
      parent.deleteSync(recursive: true);
    });

    File video(String path) => File(path)
      ..createSync(recursive: true)
      ..writeAsStringSync('video');

    test('a file put in the download folder plays, in either audio', () async {
      final file = video('${root.path}/[A] Sousou no Frieren - 10.mkv');
      File('${root.path}/[A] Sousou no Frieren - 10.en.ass')
          .writeAsStringSync('');
      expect(await downloads.findOwnFiles(media, episodes), 1);
      expect(await downloads.findOwnFiles(media, episodes), 0);
      for (final dub in [false, true]) {
        final d = downloads.toPlay(media, 10, dub: dub)!;
        final stream = downloads.streamFor(d);
        expect(stream.url, file.path);
        expect(stream.isLocal, isTrue);
        expect(stream.subtitles.single.label, 'English');
      }

      await downloads.load(); // as after a restart
      final d = downloads.find(media, 10)!;

      // Told not to: the file stays, and isn't picked up again.
      await downloads.remove(d);
      expect(file.existsSync(), isTrue);
      expect(await downloads.findOwnFiles(media, episodes), 0);
      await downloads.useFile(media, episodes[1], file.path);
      expect(downloads.find(media, 10), isNotNull);
    });

    test('loading again waits for what is still being saved', () async {
      final file = video('${parent.path}/elsewhere/x.mkv');
      downloads.store = _SlowStore(root);
      await downloads.useFile(media, episodes[0], file.path);
      await downloads.load();
      expect(downloads.find(media, 9), isNotNull);
    });

    test('a file elsewhere plays from there and is never deleted', () async {
      final file = video('${parent.path}/elsewhere/x.mkv');
      await downloads.useFile(media, episodes[0], file.path);
      expect(downloads.streamFor(downloads.find(media, 9)!).url, file.path);

      // Its drive goes and comes back.
      file.renameSync('${file.path}.away');
      await downloads.load();
      expect(downloads.find(media, 9), isNull);
      File('${file.path}.away').renameSync(file.path);
      await downloads.load();
      expect(downloads.find(media, 9), isNotNull);

      final mine = video('${root.path}/Mine/home.mkv');
      await downloads.removeAll();
      expect(downloads.items, isEmpty);
      expect(file.existsSync(), isTrue);
      expect(mine.existsSync(), isTrue);
    });

    Download dl(DownloadStatus s, {String? at}) => Download(
      media: media,
      source: 'Site',
      number: 10,
      dub: false,
      ref: 'r10',
      title: null,
      thumbnail: null,
      status: s,
      storagePath: at,
    );
    test('picked from inside the failed download folder', () async {
      downloads.items.add(
        dl(DownloadStatus.failed, at: 'Sousou no Frieren/Episode 10-sub'),
      );
      final f = video('${root.path}/Sousou no Frieren/Episode 10-sub/mine.mkv');
      await downloads.useFile(media, episodes[1], f.path);
      expect(f.existsSync(), isTrue);
    });
    test('deleting a download keeps a video the user put beside it', () async {
      downloads.items.add(
        dl(DownloadStatus.failed, at: 'Sousou no Frieren/Episode 10-sub'),
      );
      final f = video('${root.path}/Sousou no Frieren/Episode 10-sub/mine.mkv');
      await downloads.remove(downloads.items.single);
      expect(f.existsSync(), isTrue);
    });
    test('removeAll keeps it too', () async {
      downloads.items.add(
        dl(DownloadStatus.failed, at: 'Sousou no Frieren/Episode 10-sub'),
      );
      final f = video('${root.path}/Sousou no Frieren/Episode 10-sub/mine.mkv');
      await downloads.removeAll();
      expect(f.existsSync(), isTrue);
    });
    test('found inside a failed download folder', () async {
      downloads.items.add(
        dl(DownloadStatus.failed, at: 'Sousou no Frieren/Episode 10-sub'),
      );
      video(
        '${root.path}/Sousou no Frieren/Episode 10-sub/Sousou no Frieren - 10.mkv',
      );
      expect(await downloads.findOwnFiles(media, episodes), 1);
    });
    test('two looks at once', () async {
      final f = video('${root.path}/Sousou no Frieren - 10.mkv');
      await Future.wait([
        downloads.findOwnFiles(media, episodes),
        downloads.findOwnFiles(media, episodes),
      ]);
      expect(downloads.items, hasLength(1));
      expect(Settings.ignoredFiles, isEmpty);
      expect(f.existsSync(), isTrue);
    });
    test('an unreadable folder beside it', () async {
      video('${root.path}/Sousou no Frieren - 10.mkv');
      final d = Directory('${root.path}/locked')..createSync();
      Process.runSync('chmod', ['000', d.path]);
      addTearDown(() => Process.runSync('chmod', ['755', d.path]));
      expect(await downloads.findOwnFiles(media, episodes), 1);
    });
    test('joining a download, or fetching it again, keeps it too', () async {
      final dir = Directory('${root.path}/x')..createSync();
      for (final name in [
        'index.m3u8',
        'seg00001.ts',
        'Show - Episode 3.mkv',
        'mine.mkv',
        'mine.en.ass',
        'sub0.vtt',
      ]) {
        video('${dir.path}/$name');
      }
      await prepareHlsFiles(dir, 'Site\nref', ours: {'Show - Episode 3.mkv'});
      expect(
        {for (final f in dir.listSync()) f.uri.pathSegments.last},
        {'origin', 'mine.mkv', 'mine.en.ass'},
      );
    });

    test('a download of ours goes, folder and all', () async {
      final d = dl(DownloadStatus.done, at: 'Show/Episode 10-sub')
        ..video = 'Other name.mp4';
      downloads.items.add(d);
      video('${root.path}/Show/Episode 10-sub/Other name.mp4');
      video('${root.path}/Show/Episode 10-sub/sub0.vtt');
      await downloads.remove(d);
      expect(
        Directory('${root.path}/Show/Episode 10-sub').existsSync(),
        isFalse,
      );
    });

    test('the picked file is gone', () async {
      await expectLater(
        downloads.useFile(media, episodes[1], '${root.path}/no.mkv'),
        throwsA(isA<FileSystemException>()),
      );
      expect(downloads.items, isEmpty);
    });
  });
}

/// A disk that takes its time.
class _SlowStore extends DownloadStore {
  _SlowStore(super.root);

  @override
  Future<void> write(String json) async {
    await Future<void>.delayed(const Duration(milliseconds: 200));
    await super.write(json);
  }
}
