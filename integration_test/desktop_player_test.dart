// The desktop player for real: a file the user put in the download folder, played by mpv in the app's own window,
// through picture in picture and fullscreen. Run it on a desktop, with ffmpeg on PATH:
//
//   flutter test integration_test/desktop_player_test.dart -d linux
import 'dart:io';

import 'package:aniview/desktop.dart';
import 'package:aniview/downloads.dart';
import 'package:aniview/exo.dart';
import 'package:aniview/pip.dart';
import 'package:aniview/player.dart';
import 'package:aniview/settings.dart';
import 'package:aniview/sources.dart';
import 'package:aniview/ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:media_kit/media_kit.dart' show MediaKit;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:window_manager/window_manager.dart';

import 'perf_fixtures.dart';

const _media = {
  'id': 4242,
  'title': {'romaji': 'Fixture Show'},
};
const _episodes = [Episode(1, ref: '1'), Episode(2, ref: '2')];

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized().framePolicy =
      LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  late Directory parent;

  setUpAll(() async {
    MediaKit.ensureInitialized(libmpv: Platform.isLinux ? 'libmpv.so.2' : null);
    parent = Directory.systemTemp.createTempSync('aniview_desktop');
    final root = Directory('${parent.path}/AniView')..createSync();
    final made = await Process.run('ffmpeg', [
      '-v', 'error', //
      '-f', 'lavfi', '-i', 'testsrc2=size=640x360:rate=24', //
      '-f', 'lavfi', '-i', 'sine=frequency=440', //
      '-t', '120', '-pix_fmt', 'yuv420p', '-c:v', 'libx264', //
      '-preset', 'ultrafast', '-c:a', 'aac', //
      '${root.path}/[Group] Fixture Show - 01 (360p).mkv',
    ]);
    expect(made.exitCode, 0, reason: '${made.stderr}');
    guardNetwork();
    SharedPreferences.setMockInitialValues({
      'desktop_download_folder': parent.path,
      'pip': true,
      'resume': false,
      'analytics': false,
    });
    await Settings.load();
    await Downloads.instance.load();
    await Pip.load();
    await setupWindow();
  });
  tearDownAll(() => parent.deleteSync(recursive: true));

  testWidgets('own file, picture in picture and fullscreen', (tester) async {
    Future<void> wait(
      String what,
      Future<bool> Function() done, [
      int seconds = 10,
    ]) async {
      final until = DateTime.now().add(Duration(seconds: seconds));
      while (!await done()) {
        if (DateTime.now().isAfter(until)) {
          fail(
            '$what: size ${await windowManager.getSize()}, maximized '
            '${await windowManager.isMaximized()}, fullscreen ${await windowManager.isFullScreen()}',
          );
        }
        await tester.pump(const Duration(milliseconds: 50));
      }
      debugPrint('OK $what (window ${await windowManager.getSize()})');
    }

    Future<double> width() async => (await windowManager.getSize()).width;

    expect(await Downloads.instance.findOwnFiles(_media, _episodes), 1);
    await tester.pumpWidget(
      MaterialApp(theme: buildTheme(), home: const Scaffold()),
    );
    Future<ExoPlayer> open() async {
      Navigator.of(tester.element(find.byType(Scaffold).first)).push(
        MaterialPageRoute<void>(
          builder: (_) => PlayerScreen(
            media: _media,
            source: FakeSite(),
            episodes: _episodes,
            index: 0,
            dub: true, // an own file plays in either
          ),
        ),
      );
      await wait(
        'the player opens',
        () async => find.byType(ExoVideo).evaluate().isNotEmpty,
      );
      return tester.widget<ExoVideo>(find.byType(ExoVideo)).player;
    }

    final player = await open();
    await wait(
      'the file plays',
      () async => player.state.position > const Duration(seconds: 1),
      30,
    );
    expect(player.state.duration.inSeconds, closeTo(120, 1));
    expect(player.state.size?.width, 640);
    Future<void> playsOn(String what) async {
      final at = player.state.position;
      await wait(
        '$what, and it plays on',
        () async => player.state.position > at + const Duration(seconds: 1),
      );
    }

    final video = tester.element(find.byType(ExoVideo));
    Future<void> press(LogicalKeyboardKey key) async {
      await tester.sendKeyEvent(key);
      await tester.pump();
    }

    for (final maximized in [false, true]) {
      if (await windowManager.isMaximized() != maximized) {
        maximized
            ? await windowManager.maximize()
            : await windowManager.unmaximize();
      }
      await wait(
        maximized ? 'maximized' : 'a plain window',
        () async => await windowManager.isMaximized() == maximized,
      );
      await tester.pump(const Duration(milliseconds: 500));
      final before = await width();

      await press(LogicalKeyboardKey.keyP);
      await wait('P shrinks it', () async => await width() <= 490);
      expect(find.byTooltip('Back to the full window  (P)'), findsOneWidget);
      await playsOn('small');
      await press(LogicalKeyboardKey.escape);
      await wait(
        'Esc puts it back',
        () async =>
            await windowManager.isMaximized() == maximized &&
            (await width() - before).abs() < 3,
      );
      await playsOn('back');

      // Twice at once.
      await press(LogicalKeyboardKey.keyP);
      await press(LogicalKeyboardKey.keyP);
      await tester.pump(const Duration(seconds: 2));
      await wait(
        'in and straight out',
        () async =>
            await windowManager.isMaximized() == maximized &&
            (await width() - before).abs() < 3,
      );

      await press(LogicalKeyboardKey.keyF);
      await wait('F goes fullscreen', windowManager.isFullScreen);
      await playsOn('fullscreen');

      // Small from fullscreen too.
      await press(LogicalKeyboardKey.keyP);
      await wait('P from fullscreen', () async => await width() <= 490);
      await press(LogicalKeyboardKey.keyP);
      await wait(
        'back from it',
        () async =>
            !await windowManager.isFullScreen() &&
            await windowManager.isMaximized() == maximized &&
            (await width() - before).abs() < 3,
      );
      expect(tester.element(find.byType(ExoVideo)), same(video));
    }

    final before = await width();
    await press(LogicalKeyboardKey.keyP);
    await wait('small again', () async => await width() <= 490);
    Navigator.of(tester.element(find.byType(PlayerScreen))).pop();
    await wait(
      'closing the player restores the window',
      () async =>
          find.byType(PlayerScreen).evaluate().isEmpty &&
          (await width() - before).abs() < 3,
    );
    expect(Pip.shown.value, isFalse);
  });
}
