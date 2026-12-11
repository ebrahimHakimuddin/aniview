import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart' show Ticker, TickerCallback;
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

import 'platform.dart';
import 'sources.dart';
import 'tv.dart';
import 'ui.dart';

/// Turns exceptions into short messages people can act on.
String friendlyError(Object error) => switch (error) {
  CloudflareChallenge() =>
    'This site needs a quick verification before it can be reached',
  SocketException() ||
  HandshakeException() ||
  http.ClientException() => 'No connection. Check your internet and try again',
  TimeoutException() => 'The site took too long to respond',
  HttpException(:final message, :final uri)
      when message.contains('ERR_NAME_NOT_RESOLVED') =>
    'Can\'t find ${uri?.host ?? 'the site'}. Check this device\'s internet or DNS and try again',
  HttpException(:final message) => 'The site returned an error ($message)',
  // Its toString() carries the native stack trace; the message is what says what went wrong.
  PlatformException(:final message) => message ?? 'Something went wrong',
  FormatException() =>
    'The site sent something unexpected. It may have changed its layout',
  _ => '$error'.replaceFirst('Exception: ', ''),
};

/// A bottom sheet on phones; on TV and desktop a panel in the middle of the screen, since a sheet from the bottom
/// edge is a touch idiom. [height] fixes a phone sheet at that share of the screen below the status bar.
Future<T?> showSheet<T>(
  BuildContext context,
  WidgetBuilder builder, {
  bool scrollControlled = false,
  double? height,
}) => isTv || isDesktop
    ? showDialog<T>(
        context: context,
        builder: (context) => PanelDialog(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: Padding(
              padding: const EdgeInsets.only(top: 24, bottom: 8),
              child: builder(context),
            ),
          ),
        ),
      )
    : showModalBottomSheet<T>(
        context: context,
        isScrollControlled: scrollControlled || height != null,
        useSafeArea: true,
        backgroundColor: Colors.transparent,
        elevation: 0,
        showDragHandle: false, // drawn on the panel below
        builder: (context) {
          final screen = MediaQuery.sizeOf(context).height;
          final sheet = Panel(
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.vertical(
                top: Radius.circular(contentPanelRadius),
              ),
            ),
            color: scheme.surfaceContainerLow,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Center(
                  child: Container(
                    margin: const EdgeInsets.symmetric(vertical: 16),
                    width: 32,
                    height: 4,
                    decoration: BoxDecoration(
                      color: scheme.onSurfaceVariant.withValues(alpha: .4),
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
                if (height != null)
                  Expanded(child: builder(context))
                else
                  Flexible(child: builder(context)),
              ],
            ),
          );
          return height == null
              ? sheet
              : SizedBox(height: screen * height, child: sheet);
        },
      );

void showSuccess(BuildContext context, String message) => _snack(
  context,
  message,
  Icons.check_circle_rounded,
  scheme.onInverseSurface,
);

void showError(BuildContext context, Object error) => _snack(
  context,
  friendlyError(error),
  Icons.error_rounded,
  scheme.onErrorContainer,
  background: scheme.errorContainer,
);

void _snack(
  BuildContext context,
  String message,
  IconData icon,
  Color color, {
  Color? background,
}) => ScaffoldMessenger.of(context)
  ..hideCurrentSnackBar()
  ..showSnackBar(
    SnackBar(
      // A window is wide: a floating bar stays a readable size instead of spanning it.
      width: isDesktop ? 440 : null,
      backgroundColor: background,
      content: Row(
        children: [
          Icon(icon, color: color),
          const SizedBox(width: 12),
          Expanded(
            child: Text(message, style: TextStyle(color: color)),
          ),
        ],
      ),
    ),
  );

/// The one pulse every [Skeleton] on screen fades with, running only while one needs it ([hold], [release]). It ticks by
/// itself, not for any one widget, so each skeleton asks for it only while its own [TickerMode] lets it animate.
class _Pulse implements TickerProvider {
  _Pulse._();

  static final instance = _Pulse._();

  late final _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 900),
  );
  late final opacity = Tween(begin: .45, end: 1.0).animate(_controller);
  int _holders = 0;

  @override
  Ticker createTicker(TickerCallback onTick) => Ticker(onTick);

  void hold() {
    if (_holders++ == 0) _controller.repeat(reverse: true);
  }

  void release() {
    if (--_holders == 0) _controller.stop();
  }
}

/// A placeholder block that pulses gently while content loads.
class Skeleton extends StatefulWidget {
  const Skeleton({
    super.key,
    this.width,
    this.height,
    this.radius = radiusLarge,
  });

  final double? width, height;
  final double radius;

  @override
  State<Skeleton> createState() => _SkeletonState();
}

class _SkeletonState extends State<Skeleton> {
  bool _pulsing = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _pulse(
      TickerMode.valuesOf(context).enabled &&
          !MediaQuery.disableAnimationsOf(context),
    );
  }

  void _pulse(bool on) {
    if (on == _pulsing) return;
    _pulsing = on;
    on ? _Pulse.instance.hold() : _Pulse.instance.release();
  }

  @override
  void dispose() {
    _pulse(false);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FadeTransition(
    // Still, with animations turned off in the system settings.
    opacity: MediaQuery.disableAnimationsOf(context)
        ? const AlwaysStoppedAnimation(.7)
        : _Pulse.instance.opacity,
    child: Container(
      width: widget.width,
      height: widget.height,
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(widget.radius),
      ),
    ),
  );
}

class ErrorState extends StatelessWidget {
  const ErrorState(
    this.error, {
    super.key,
    this.onRetry,
    this.compact = false,
    this.inset = true,
  });

  final Object error;
  final VoidCallback? onRetry;
  final bool compact;

  /// Compact: whether it keeps the page's side margin itself; off where its parent already has it.
  final bool inset;

  String get _retryLabel =>
      error is CloudflareChallenge ? 'Verify' : 'Try again';

  @override
  Widget build(BuildContext context) {
    final message = friendlyError(error);
    if (compact) {
      return Padding(
        padding: EdgeInsets.symmetric(
          horizontal: inset ? side : 0,
          vertical: 8,
        ),
        child: Material(
          color: scheme.errorContainer.withValues(alpha: .35),
          borderRadius: BorderRadius.circular(nested(8)), // its button's inset
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
            child: Row(
              children: [
                Icon(Icons.error_outline_rounded, color: scheme.error),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    message,
                    style: Theme.of(context).textTheme.bodyMedium,
                  ),
                ),
                if (onRetry != null)
                  TextButton(onPressed: onRetry, child: Text(_retryLabel)),
              ],
            ),
          ),
        ),
      );
    }
    return EmptyState(
      icon: Icons.cloud_off_rounded,
      title: 'Something went wrong',
      message: message,
      error: true,
      action: onRetry == null
          ? null
          : FilledButton.tonalIcon(
              autofocus: isTv,
              onPressed: onRetry,
              icon: const Icon(Icons.refresh_rounded),
              label: Text(_retryLabel),
            ),
    );
  }
}

class EmptyState extends StatelessWidget {
  const EmptyState({
    super.key,
    required this.icon,
    required this.title,
    this.message,
    this.action,
    this.compact = false,
    this.error = false,
  });

  final IconData icon;
  final String title;
  final String? message;
  final Widget? action;
  final bool compact, error;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final body = ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 420),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            icon,
            size: 48,
            color: error ? scheme.error : scheme.onSurfaceVariant,
          ),
          const SizedBox(height: 16),
          Text(title, textAlign: TextAlign.center, style: text.titleMedium),
          if (message != null) ...[
            const SizedBox(height: 8),
            Text(
              message!,
              textAlign: TextAlign.center,
              style: text.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ],
          if (action != null) ...[const SizedBox(height: 24), action!],
        ],
      ),
    );
    return Padding(
      padding: EdgeInsets.symmetric(
        horizontal: side * 2,
        vertical: compact ? 24 : 32,
      ),
      child: Center(child: body),
    );
  }
}
