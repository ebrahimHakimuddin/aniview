import 'package:flutter/material.dart';

/// The desktop's motion, from Emil Kowalski's rules: a strong ease-out for what enters, appears or responds (it
/// starts fast, so the move is felt at once), a strong ease-in-out for what travels across the screen, and nothing
/// slower than about 300ms. Nothing here runs when the system asks for less motion.
const deskEaseOut = Cubic(0.23, 1, 0.32, 1);
const deskEaseInOut = Cubic(0.77, 0, 0.175, 1);

/// Fades [child] up into place when a page first fills in; the first few of a group (an [index] under a handful)
/// follow each other 35ms apart, the rest come in together. Anything built while a list is being scrolled, or scrolled
/// away from its start, just appears: scrolling back must not replay it.
class Reveal extends StatefulWidget {
  const Reveal({super.key, required this.child, this.index = 0});

  final Widget child;
  final int index;

  @override
  State<Reveal> createState() => _RevealState();
}

class _RevealState extends State<Reveal> {
  late final bool _play = _atRest();

  /// No list around this is moving or away from its start.
  bool _atRest() {
    ScrollableState? scrollable = Scrollable.maybeOf(context);
    while (scrollable != null) {
      final position = scrollable.position;
      if (position.isScrollingNotifier.value ||
          (position.hasPixels && position.pixels > 1)) {
        return false;
      }
      scrollable = scrollable.context
          .findAncestorStateOfType<ScrollableState>();
    }
    return true;
  }

  @override
  Widget build(BuildContext context) {
    if (!_play || MediaQuery.disableAnimationsOf(context)) return widget.child;
    final delay = widget.index.clamp(0, 8) * 35;
    final total = 260 + delay;
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: Duration(milliseconds: total),
      curve: Interval(delay / total, 1, curve: deskEaseOut),
      child: widget.child,
      // The translate outside the opacity, which is a repaint boundary: moving it reuses the child's recorded layer.
      builder: (context, t, child) => Transform.translate(
        offset: Offset(0, (1 - t) * 8),
        child: Opacity(opacity: t, child: child),
      ),
    );
  }
}

/// Crossfades between what's loading and what loaded, so content doesn't pop in where a placeholder was.
class Swap extends StatelessWidget {
  const Swap({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => AnimatedSwitcher(
    duration: MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 200),
    switchInCurve: deskEaseOut,
    child: child,
  );
}

/// Pages inside the desktop shell: a short fade with the page settling 10px up, quicker leaving than arriving.
class DeskPageTransitions extends PageTransitionsBuilder {
  const DeskPageTransitions();

  @override
  Duration get transitionDuration => const Duration(milliseconds: 220);

  @override
  Duration get reverseTransitionDuration => const Duration(milliseconds: 160);

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    if (MediaQuery.disableAnimationsOf(context)) return child;
    return _DeskTransition(animation, child: child);
  }
}

/// Owns the page's eased animation: made in [DeskPageTransitions.buildTransitions], each of the page's rebuilds left
/// another one listening to the route.
class _DeskTransition extends StatefulWidget {
  const _DeskTransition(this.animation, {required this.child});

  final Animation<double> animation;
  final Widget child;

  @override
  State<_DeskTransition> createState() => _DeskTransitionState();
}

class _DeskTransitionState extends State<_DeskTransition> {
  late CurvedAnimation _eased = _ease();

  // Not a CurveTween, which has no reverse curve: pages would start leaving slowly.
  CurvedAnimation _ease() => CurvedAnimation(
    parent: widget.animation,
    curve: deskEaseOut,
    reverseCurve: deskEaseOut.flipped,
  );

  @override
  void didUpdateWidget(_DeskTransition old) {
    super.didUpdateWidget(old);
    if (old.animation != widget.animation) {
      _eased.dispose();
      _eased = _ease();
    }
  }

  @override
  void dispose() {
    _eased.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FadeTransition(
    opacity: _eased,
    child: SlideTransition(
      position: _eased.drive(
        Tween(begin: const Offset(0, .014), end: Offset.zero),
      ),
      child: RepaintBoundary(child: widget.child),
    ),
  );
}

/// A [FutureBuilder] whose placeholder crossfades into what loaded, instead of the content popping in.
class SwapFuture<T> extends StatelessWidget {
  const SwapFuture({super.key, required this.future, required this.builder});

  final Future<T>? future;
  final Widget Function(BuildContext context, AsyncSnapshot<T> snapshot)
  builder;

  @override
  Widget build(BuildContext context) => FutureBuilder<T>(
    future: future,
    builder: (context, snap) => Swap(
      child: KeyedSubtree(
        key: ValueKey(snap.hasData || snap.hasError),
        child: builder(context, snap),
      ),
    ),
  );
}
