import 'package:aniview/exo.dart';
import 'package:aniview/pip.dart';
import 'package:aniview/platform.dart';
import 'package:aniview/player.dart';
import 'package:aniview/settings.dart';
import 'package:aniview/sources.dart';
import 'package:aniview/ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'player_controls_test.dart' show Backend, SourceFixture;

void main() {
  const pip = MethodChannel('aniview/pip');
  const window = MethodChannel('window_manager');
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;

  const screens = MethodChannel('dev.leanflutter.plugins/screen_retriever');

  setUp(() {
    const display = {
      'id': '1',
      'size': {'width': 1920.0, 'height': 1080.0},
      'scaleFactor': 1.0,
      'visiblePosition': {'dx': 0.0, 'dy': 0.0},
      'visibleSize': {'width': 1920.0, 'height': 1080.0},
    };
    messenger.setMockMethodCallHandler(
      screens,
      (call) async => switch (call.method) {
        'getPrimaryDisplay' => display,
        'getAllDisplays' => {
          'displays': [display],
        },
        _ => {'dx': 5.0, 'dy': 5.0},
      },
    );
  });

  Future<void> open(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(),
        home: PlayerScreen(
          media: const {
            'id': 4242,
            'title': {'romaji': 'Fixture'},
          },
          source: SourceFixture(),
          episodes: const [Episode(1, ref: '1')],
          index: 0,
          dub: false,
          backend: Backend(),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
  }

  tearDown(() {
    Pip.available = false;
    Pip.shown.value = false;
    messenger.setMockMethodCallHandler(pip, null);
    messenger.setMockMethodCallHandler(window, null);
  });

  testWidgets('it is off until switched on', (tester) async {
    tester.view.physicalSize = const Size(2000, 900);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({'resume': false});
    await Settings.load();
    Pip.available = true;
    await open(tester);
    expect(find.byTooltip('Picture in picture'), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets(
    'Android is told what plays, and the small window is only video',
    (tester) async {
      tester.view.physicalSize = const Size(2000, 900);
      tester.view.devicePixelRatio = 2;
      addTearDown(tester.view.reset);
      SharedPreferences.setMockInitialValues({'resume': false, 'pip': true});
      await Settings.load();
      final told = <Map>[];
      messenger.setMockMethodCallHandler(pip, (call) async {
        if (call.method == 'update') told.add(call.arguments);
        return true;
      });
      await Pip.load();
      await open(tester);
      expect(told.last, containsPair('wanted', true));
      expect(told.last, containsPair('playing', true));
      expect(find.byTooltip('Picture in picture'), findsOneWidget);

      final video = tester.element(find.byType(ExoVideo));
      Future<void> changed(bool shown) async {
        await messenger.handlePlatformMessage(
          'aniview/pip',
          const StandardMethodCodec().encodeMethodCall(
            MethodCall('changed', {'shown': shown, 'closed': false}),
          ),
          (_) {},
        );
        await tester.pump();
      }

      await changed(true);
      expect(find.byType(IconButton), findsNothing);
      expect(tester.element(find.byType(ExoVideo)), same(video));
      await changed(false);
      expect(find.byTooltip('Picture in picture'), findsOneWidget);
      expect(tester.element(find.byType(ExoVideo)), same(video));

      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      expect(told.last, containsPair('wanted', false));
    },
  );

  testWidgets('desktop: P shrinks the window, and Esc puts it back', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({'resume': false, 'pip': true});
    await Settings.load();
    isDesktop = true;
    addTearDown(() => isDesktop = false);
    final asked = <String>[];
    messenger.setMockMethodCallHandler(window, (call) async {
      switch (call.method) {
        case 'isFullScreen' || 'isMaximized' || 'isAlwaysOnTop':
          return false;
        case 'getBounds':
          return {'x': 10.0, 'y': 20.0, 'width': 1400.0, 'height': 900.0};
        case 'setAlwaysOnTop':
          asked.add('top ${call.arguments['isAlwaysOnTop']}');
        case 'setBounds':
          asked.add('size ${call.arguments['width']}');
        case 'setTitleBarStyle':
          asked.add('bar ${call.arguments['titleBarStyle']}');
      }
      return null;
    });
    await Pip.load();
    await open(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 50));
    expect(Pip.shown.value, isTrue);
    expect(find.byTooltip('Back to the full window  (P)'), findsOneWidget);
    expect(find.byTooltip('Next episode  (N)'), findsNothing);
    expect(asked, containsAllInOrder(['bar hidden', 'top true', 'size 480.0']));
    asked.clear();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 50));
    expect(Pip.shown.value, isFalse);
    expect(
      asked,
      containsAllInOrder(['top false', 'bar normal', 'size 1400.0']),
    );
    expect(find.byType(PlayerScreen), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });
}
