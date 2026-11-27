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

    test('a later season matches only its own files', () {
      final second = _show('Sousou no Frieren 2nd Season');
      expect(ownEpisode('Sousou no Frieren S02E03.mkv', second), 3);
      expect(ownEpisode('Sousou no Frieren 2nd Season - 03.mkv', second), 3);
      expect(ownEpisode('Sousou no Frieren - 03.mkv', second), null);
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
        final d = downloads.toPlay(media, 10, dub: dub, online: true)!;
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
  });
}
