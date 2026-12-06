import 'dart:async';

import 'package:aniview/desktop.dart';
import 'package:aniview/pip.dart';
import 'package:aniview/platform.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  const window = MethodChannel('window_manager');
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

  test('a maximized window on Windows is restored before it goes fullscreen, and maximized after', () async {
    final asked = <String>[];
    var full = false, maximized = true;
    messenger.setMockMethodCallHandler(window, (call) async {
      switch (call.method) {
        case 'isFullScreen':
          return full;
        case 'isMaximized':
          return maximized;
        case 'setFullScreen':
          full = call.arguments['isFullScreen'];
          asked.add('full $full${maximized ? ' while maximized' : ''}');
        case 'unmaximize' || 'maximize':
          asked.add(call.method);
          // Windows gets to it later.
          Timer(
            const Duration(milliseconds: 30),
            () => maximized = call.method == 'maximize',
          );
      }
      return null;
    });
    onWindows = true;
    addTearDown(() {
      onWindows = false;
      messenger.setMockMethodCallHandler(window, null);
    });

    await setFullscreen(true);
    await setFullscreen(false);
    await setFullscreen(false); // the player closing, already out of it
    expect(asked, ['unmaximize', 'full true', 'full false', 'maximize']);
    expect(maximized, true);

    // A window that wasn't maximized stays so.
    asked.clear();
    maximized = false;
    await setFullscreen(true);
    await setFullscreen(false);
    expect(asked, ['full true', 'full false']);
  });

  test('desktop: out again before it is in, and in before it is out', () async {
    var max = true, width = 1600.0, onTop = false;
    messenger.setMockMethodCallHandler(window, (call) async {
      await Future<void>.delayed(const Duration(milliseconds: 2));
      switch (call.method) {
        case 'isFullScreen':
          return false;
        case 'isMaximized':
          return max;
        case 'isAlwaysOnTop':
          return onTop;
        case 'unmaximize':
          max = false;
        case 'maximize':
          max = true;
        case 'setAlwaysOnTop':
          onTop = call.arguments['isAlwaysOnTop'];
        case 'getBounds':
          return {'x': 1.0, 'y': 2.0, 'width': width, 'height': 900.0};
        case 'setBounds':
          width = call.arguments['width'] ?? width;
      }
      return null;
    });
    isDesktop = true;
    addTearDown(() {
      isDesktop = false;
      messenger.setMockMethodCallHandler(window, null);
    });
    Pip.enter(null).ignore();
    await Future<void>.delayed(const Duration(milliseconds: 3));
    await Pip.leave();
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect((Pip.shown.value, max, width, onTop), (false, true, 1600.0, false));
    // and in again before it is out
    await Pip.enter(null);
    Pip.leave().ignore();
    await Future<void>.delayed(const Duration(milliseconds: 1));
    await Pip.enter(null);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect((Pip.shown.value, width, onTop), (true, 480.0, true));
    await Pip.leave();
  });
}
