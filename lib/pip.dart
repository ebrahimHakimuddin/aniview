import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'desktop.dart';
import 'platform.dart';
import 'settings.dart';

/// Picture-in-picture: the player in a small window over everything else. On Android the system's own
/// (PictureInPicture.kt), which also takes over when you leave the app while something plays; on desktop the app's
/// window, shrunk into a corner and kept on top.
// ponytail: not on iOS, whose picture-in-picture takes video only from Apple's own player layers, not mpv's texture
class Pip {
  static const _channel = MethodChannel('aniview/pip');

  /// Whether this device can; asked once at startup.
  static bool available = false;

  /// Whether the player offers it.
  static bool get on => available && Settings.pip;

  /// Whether the small window is what's shown now.
  static final shown = ValueNotifier(false);

  /// The open player's: its window's play/pause button, and the window being closed.
  static VoidCallback? onToggle, onClosed;

  static Future<void> load() async {
    if (isDesktop) {
      available = true;
      return;
    }
    _channel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'toggle':
          onToggle?.call();
        case 'changed':
          shown.value = call.arguments['shown'];
          if (call.arguments['closed'] == true) onClosed?.call();
      }
    });
    try {
      available = await _channel.invokeMethod<bool>('supported') ?? false;
    } on MissingPluginException {
      available = false; // iOS
    }
  }

  static (bool, bool, double)? _told;

  /// Keeps Android told what plays, for leaving the app to shrink it: [wanted] while a player is open, the
  /// [picture]'s size for the window's shape.
  static void update({
    required bool wanted,
    bool playing = false,
    Size? picture,
  }) {
    if (isDesktop || !available) return;
    final now = (wanted, playing, _ratio(picture));
    if (_told == now || (_told == null && !wanted)) return;
    _told = wanted ? now : null;
    _channel.invokeMethod('update', {
      'wanted': now.$1,
      'playing': now.$2,
      'ratio': now.$3,
    }).ignore();
  }

  static double _ratio(Size? picture) => picture == null || picture.isEmpty
      ? 16 / 9
      : picture.width / picture.height;

  /// Shrinks the player; false when the system refused.
  static Future<bool> enter(Size? picture) async {
    if (!isDesktop) return await _channel.invokeMethod<bool>('enter') ?? false;
    shown.value = true;
    await shrinkWindow(_ratio(picture));
    return true;
  }

  /// Desktop: the window as it was. (Android's has its own way back.)
  static Future<void> leave() async {
    if (!isDesktop || !shown.value) return;
    shown.value = false;
    await restoreWindow();
  }
}
