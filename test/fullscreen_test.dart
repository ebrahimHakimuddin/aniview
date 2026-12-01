import 'package:aniview/desktop.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  const window = MethodChannel('window_manager');

  test(
    'a maximized window on Windows goes fullscreen without its title bar',
    () async {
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
            asked.add('full $full');
          case 'setTitleBarStyle':
            asked.add('bar ${call.arguments['titleBarStyle']}');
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
      expect(asked, ['bar hidden', 'full true', 'full false', 'bar normal']);

      // window_manager takes the bar off itself here.
      asked.clear();
      maximized = false;
      await setFullscreen(true);
      await setFullscreen(false);
      expect(asked, ['full true', 'full false']);
    },
  );
}
