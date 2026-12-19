import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'analytics.dart';
import 'anilist.dart';
import 'desktop/motion.dart' show DeskPageTransitions;
import 'details.dart';
import 'image_cache.dart';
import 'platform.dart';
import 'selection.dart';
import 'settings.dart';
import 'states.dart';
import 'tv.dart';

/// The design system, from the Android design guides: Material 3 on phones (tonal surfaces, the M3 type scale,
/// 16dp margins, 48dp touch targets), and on TV the Google TV rules: 48dp side / 24dp top and bottom overscan,
/// cards that scale 1.1× with a border and glow when focused, and buttons that invert on focus.

/// Android shows navigation buttons rather than gestures, read at startup.
// ponytail: switching the navigation mode in Android's settings shows here on the next launch
bool buttonNavigation = false;

/// How pages move on Android. [PredictiveBackPageTransitionsBuilder] animates the system's way for a back *gesture*
/// (and fades forward for button presses) without the three nested opacity saveLayers of
/// [PredictiveBackFullscreenPageTransitionsBuilder] or the frame-0 snapshot hitch of [ZoomPageTransitionsBuilder].
/// Phones with navigation buttons and TVs use zoom without snapshotting. Each route is wrapped in a [RepaintBoundary]
/// so transitions composite cached layers instead of re-painting both pages on every frame.
PageTransitionsTheme get pageTransitions => PageTransitionsTheme(
  builders: {
    // Desktop pages fade rather than zoom, which is a phone's idiom.
    for (final platform in const [
      TargetPlatform.linux,
      TargetPlatform.windows,
      TargetPlatform.macOS,
    ])
      platform: const DeskPageTransitions(),
    TargetPlatform.android: _BoundedPageTransitions(
      buttonNavigation || isTv
          ? const ZoomPageTransitionsBuilder(allowSnapshotting: false)
          : const PredictiveBackPageTransitionsBuilder(),
    ),
  },
);

class _BoundedPageTransitions extends PageTransitionsBuilder {
  const _BoundedPageTransitions(this.inner);

  final PageTransitionsBuilder inner;

  @override
  Duration get transitionDuration => inner.transitionDuration;

  @override
  Duration get reverseTransitionDuration => inner.reverseTransitionDuration;

  @override
  DelegatedTransitionBuilder? get delegatedTransition =>
      inner.delegatedTransition;

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) => inner.buildTransitions(
    route,
    context,
    animation,
    secondaryAnimation,
    RepaintBoundary(child: child),
  );
}

/// The cyan of the play triangle in the app icon.
const seed = Color(0xFF01C4FA);

/// Fidelity keeps the icon's vivid cyan as the accent instead of muting it.
final _customScheme = ColorScheme.fromSeed(
  seedColor: seed,
  brightness: Brightness.dark,
  dynamicSchemeVariant: DynamicSchemeVariant.fidelity,
);

/// The phone's wallpaper accent, read once at startup by [loadSystemAccent]; null without Material You.
Color? systemAccent;

Future<void> loadSystemAccent() async {
  final argb = await AndroidApp.accent();
  if (argb != null) systemAccent = Color(argb);
}

/// Built on first use, after [loadSystemAccent]. Tonal spot, as Android derives its own palette from the wallpaper.
final _materialSchemes = {
  for (final choice in ThemeSelection.values)
    if (choice != ThemeSelection.custom)
      choice: ColorScheme.fromSeed(
        seedColor: choice.dynamic
            ? systemAccent ?? choice.seedColor
            : choice.seedColor,
        brightness: choice.brightness,
      ),
};

ColorScheme themeScheme(ThemeSelection choice) =>
    choice == ThemeSelection.custom ? _customScheme : _materialSchemes[choice]!;

/// Shared semantic colors for both Material widgets and app-specific artwork.
ColorScheme get scheme => themeScheme(Settings.activeTheme);

/// Side margin: 16dp on phones, the TV overscan margin on TV.
double get side => isTv ? tvMargin : 16;

/// Space between cards in a row or grid: 12dp on phones, the TV grid's 20dp gutter on TV.
double get gutter => isTv ? 20 : 12;

/// Poster width in rows: three and a bit across a phone, the TV layout's 5-card width on TV.
double get posterWidth => isTv ? 124 : 116;

/// Four sizes and two weights, and nothing else: 28 for a screen's headline, 18 for titles, 14 for body text
/// and labels, 12 for captions; regular for reading, semibold for anything that names or labels.
TextTheme get typeScale {
  // Tracking by size: large text reads loose, so it tightens; small text opens up a touch to stay legible.
  TextStyle style(double size, FontWeight weight, double height) => TextStyle(
    fontSize: size,
    fontWeight: weight,
    height: height,
    letterSpacing: switch (size) {
      >= 28 => -.5,
      >= 18 => -.2,
      <= 12 => .2,
      _ => 0,
    },
    color: scheme.onSurface,
  );
  const regular = FontWeight.w400, semibold = FontWeight.w600;
  final headline = style(28, semibold, 1.15);
  final title = style(18, semibold, 1.3);
  return TextTheme(
    displayLarge: headline,
    displayMedium: headline,
    displaySmall: headline,
    headlineLarge: headline,
    headlineMedium: headline,
    headlineSmall: headline,
    titleLarge: title,
    titleMedium: title,
    titleSmall: style(14, semibold, 1.3),
    bodyLarge: style(14, regular, 1.5),
    bodyMedium: style(14, regular, 1.5),
    bodySmall: style(12, regular, 1.4),
    labelLarge: style(14, semibold, 1.3),
    labelMedium: style(12, semibold, 1.3),
    labelSmall: style(12, semibold, 1.3),
  );
}

/// Holds a segmented button's segments to [buttonHeight] around a [TextTheme.labelLarge] label.
EdgeInsets get _segmentPadding {
  final label = typeScale.labelLarge!;
  return EdgeInsets.symmetric(
    horizontal: 12,
    vertical: (buttonHeight - label.fontSize! * label.height!) / 2,
  );
}

ThemeData buildTheme() {
  if (Settings.activeTheme != ThemeSelection.custom) {
    return _buildMaterialTheme();
  }
  final text = typeScale;
  // TV: a focused button turns solid (light on dark becomes dark on light), readable from across the room.
  // Unfocused states resolve to null, which falls through to each button's own defaults.
  final tvButton = !isTv
      ? null
      : ButtonStyle(
          backgroundColor: WidgetStateProperty.resolveWith(
            (s) => s.contains(WidgetState.focused) ? scheme.onSurface : null,
          ),
          foregroundColor: WidgetStateProperty.resolveWith(
            (s) => s.contains(WidgetState.focused) ? scheme.surface : null,
          ),
          iconColor: WidgetStateProperty.resolveWith(
            (s) => s.contains(WidgetState.focused) ? scheme.surface : null,
          ),
          overlayColor: WidgetStateProperty.resolveWith(
            (s) => s.contains(WidgetState.focused) ? Colors.transparent : null,
          ),
        );
  return ThemeData(
    colorScheme: scheme,
    textTheme: text,
    scaffoldBackgroundColor: scheme.surface,
    // Other focusable things (list rows, chips, switches) get a clear highlight on TV.
    focusColor: isTv ? scheme.primary.withValues(alpha: .28) : null,
    visualDensity: VisualDensity.standard,
    // A plain ripple in the text colour: Android's default sparkle flashes white and compiles a shader on first
    // use.
    splashFactory: InkRipple.splashFactory,
    splashColor: scheme.onSurface.withValues(alpha: .10),
    highlightColor: Colors.transparent,
    pageTransitionsTheme: pageTransitions,
    appBarTheme: AppBarTheme(
      // TV: no back button (every remote has Back), so the title starts at the safe-area margin with the page, and
      // the actions end there.
      titleSpacing: isTv ? side : null,
      actionsPadding: isTv ? EdgeInsets.only(right: side - 8) : null,
      backgroundColor: scheme.surface,
      surfaceTintColor: Colors.transparent,
      scrolledUnderElevation: 0,
      titleTextStyle: text.titleLarge,
      systemOverlayStyle: const SystemUiOverlayStyle(
        statusBarColor: Colors.transparent,
        systemNavigationBarColor: Colors.transparent,
        statusBarIconBrightness: Brightness.light,
        systemNavigationBarIconBrightness: Brightness.light,
      ),
    ),
    // Tabs under a page's header: the accent marks the chosen one; the label weight stays put so nothing shifts.
    // A desktop tooltip sits clear of its button (the default overlaps a 48px one), after a short rest of the pointer.
    tooltipTheme: isDesktop
        ? const TooltipThemeData(
            verticalOffset: 34,
            preferBelow: true,
            waitDuration: Duration(milliseconds: 450),
          )
        : null,
    tabBarTheme: TabBarThemeData(
      labelColor: scheme.primary,
      unselectedLabelColor: scheme.onSurfaceVariant,
      indicatorColor: scheme.primary,
      indicatorSize: TabBarIndicatorSize.label,
      dividerColor: hairline,
      labelStyle: text.labelLarge,
      unselectedLabelStyle: text.labelLarge,
    ),
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: scheme.surfaceContainer,
      indicatorColor: scheme.primaryContainer,
      labelBehavior: NavigationDestinationLabelBehavior.alwaysShow,
    ),
    navigationRailTheme: NavigationRailThemeData(
      backgroundColor: scheme.surface,
      // The phone's navigation pill, stood on end: the accent on a tint of itself.
      indicatorColor: scheme.primary.withValues(alpha: .16),
      selectedIconTheme: IconThemeData(color: scheme.primary),
      unselectedIconTheme: IconThemeData(color: scheme.onSurfaceVariant),
      selectedLabelTextStyle: text.labelMedium?.copyWith(color: scheme.primary),
      unselectedLabelTextStyle: text.labelMedium?.copyWith(
        color: scheme.onSurfaceVariant,
      ),
      labelType: NavigationRailLabelType.all,
    ),
    // Marquee chips: an outline ring, tinted with the accent while selected.
    // Chips are buttons too: the button corner.
    chipTheme: ChipThemeData(
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(buttonRadius),
      ),
      side: WidgetStateBorderSide.resolveWith(
        (s) => isTv && s.contains(WidgetState.focused)
            ? BorderSide.none
            : BorderSide(
                color: s.contains(WidgetState.selected)
                    ? scheme.primary
                    : scheme.outlineVariant,
              ),
      ),
      // On TV a focused chip turns solid, like a focused button.
      color: WidgetStateProperty.resolveWith(
        (s) => isTv && s.contains(WidgetState.focused)
            ? scheme.onSurface
            : s.contains(WidgetState.selected)
            ? scheme.primary.withValues(alpha: .14)
            : Colors.transparent,
      ),
      labelStyle: TextStyle(
        color: WidgetStateColor.resolveWith(
          (s) => isTv && s.contains(WidgetState.focused)
              ? scheme.surface
              : s.contains(WidgetState.selected)
              ? scheme.primary
              : scheme.onSurface,
        ),
      ),
    ),
    cardTheme: CardThemeData(
      color: scheme.surfaceContainer,
      surfaceTintColor: Colors.transparent,
      // Cards nest 8dp-cornered things 8dp in; ones that pad further set their own (see [nested]).
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(nested(8)),
      ),
    ),
    listTileTheme: ListTileThemeData(
      contentPadding: EdgeInsets.symmetric(horizontal: side),
      iconColor: scheme.onSurfaceVariant,
    ),
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: scheme.surfaceContainerLow,
      surfaceTintColor: Colors.transparent,
      showDragHandle: true,
    ),
    // Dialog actions sit 24dp in from the edge.
    dialogTheme: DialogThemeData(
      backgroundColor: scheme.surfaceContainerHigh,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(contentPanelRadius),
      ),
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: scheme.surfaceContainerHigh,
      surfaceTintColor: Colors.transparent,
    ),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      // Its action button sits 8dp in from the edge.
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(nested(8)),
      ),
      backgroundColor: scheme.inverseSurface,
      contentTextStyle: TextStyle(color: scheme.onInverseSurface),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: scheme.surfaceContainerHigh,
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(
          nested(4),
        ), // its icon buttons, 4dp in
        borderSide: BorderSide.none,
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(
          nested(4),
        ), // its icon buttons, 4dp in
        borderSide: BorderSide(color: scheme.primary, width: 2),
      ),
      errorBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(nested(4)),
        borderSide: BorderSide(color: scheme.error),
      ),
      focusedErrorBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(nested(4)),
        borderSide: BorderSide(color: scheme.error, width: 2),
      ),
    ),
    // Nocturne's buttons. Primary (filled and tonal): an accent outline and label on a solid fill.
    // Secondary (outlined): a hairline outline. Ghost (text): the accent label alone.
    filledButtonTheme: FilledButtonThemeData(
      style: nocturneButton(
        scheme.primary,
        border: scheme.primary,
        fill: scheme.surface,
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: nocturneButton(scheme.onSurface, border: hairline),
    ),
    textButtonTheme: TextButtonThemeData(style: nocturneButton(scheme.primary)),
    iconButtonTheme: IconButtonThemeData(
      style: ButtonStyle(
        minimumSize: WidgetStatePropertyAll(Size.square(buttonHeight)),
        shape: WidgetStatePropertyAll(
          RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(buttonRadius),
          ),
        ),
      ).merge(tvButton),
    ),
    // Nocturne's segmented control: a hairline box, the chosen option ringed and labelled in the accent.
    segmentedButtonTheme: SegmentedButtonThemeData(
      style: ButtonStyle(
        minimumSize: WidgetStatePropertyAll(Size(48, buttonHeight)),
        // Segments ignore minimumSize: each is its label's line plus this padding, so this holds them to the
        // outline. Left to the defaults they came out 40 tall (48 behind a phone's tap target), short of it on
        // desktop and TV with their labels high.
        textStyle: WidgetStatePropertyAll(typeScale.labelLarge),
        padding: WidgetStatePropertyAll(_segmentPadding),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        shape: WidgetStatePropertyAll(
          RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(buttonRadius),
          ),
        ),
        side: WidgetStateProperty.resolveWith(
          (s) => BorderSide(
            color: isTv && s.contains(WidgetState.focused)
                ? scheme.onSurface
                : s.contains(WidgetState.selected)
                ? scheme.primary
                : hairline,
          ),
        ),
        backgroundColor: WidgetStateProperty.resolveWith(
          (s) => isTv && s.contains(WidgetState.focused)
              ? scheme.onSurface
              : s.contains(WidgetState.selected)
              ? scheme.primary.withValues(alpha: .12)
              : Colors.transparent,
        ),
        foregroundColor: WidgetStateProperty.resolveWith(
          (s) => isTv && s.contains(WidgetState.focused)
              ? scheme.surface
              : s.contains(WidgetState.selected)
              ? scheme.primary
              : scheme.onSurface,
        ),
      ).merge(tvButton),
    ),
    floatingActionButtonTheme: FloatingActionButtonThemeData(
      backgroundColor: scheme.primary,
      foregroundColor: scheme.onPrimary,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(buttonRadius),
      ),
    ),
  );
}

ThemeData _buildMaterialTheme() {
  final colors = scheme;
  final controlShape = RoundedRectangleBorder(
    borderRadius: BorderRadius.circular(buttonRadius),
  );
  final fieldShape = OutlineInputBorder(
    borderRadius: BorderRadius.circular(radiusLarge),
  );
  return ThemeData(
    useMaterial3: true,
    colorScheme: colors,
    visualDensity: VisualDensity.standard,
    materialTapTargetSize: MaterialTapTargetSize.padded,
    scaffoldBackgroundColor: colors.surface,
    focusColor: isTv ? colors.primary.withValues(alpha: .24) : null,
    pageTransitionsTheme: pageTransitions,
    appBarTheme: AppBarTheme(
      titleSpacing: isTv ? side : null,
      actionsPadding: isTv ? EdgeInsets.only(right: side - 8) : null,
      backgroundColor: colors.surface,
      systemOverlayStyle: SystemUiOverlayStyle(
        statusBarColor: Colors.transparent,
        systemNavigationBarColor: Colors.transparent,
        statusBarIconBrightness: colors.brightness == Brightness.light
            ? Brightness.dark
            : Brightness.light,
        systemNavigationBarIconBrightness: colors.brightness == Brightness.light
            ? Brightness.dark
            : Brightness.light,
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        minimumSize: Size(64, buttonHeight),
        shape: controlShape,
        // The original theme's label style, so switching themes can blend between them.
        textStyle: typeScale.labelLarge?.copyWith(fontWeight: FontWeight.w500),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        minimumSize: Size(64, buttonHeight),
        shape: controlShape,
        // The original theme's label style, so switching themes can blend between them.
        textStyle: typeScale.labelLarge?.copyWith(fontWeight: FontWeight.w500),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        minimumSize: Size(64, buttonHeight),
        shape: controlShape,
        // The original theme's label style, so switching themes can blend between them.
        textStyle: typeScale.labelLarge?.copyWith(fontWeight: FontWeight.w500),
      ),
    ),
    segmentedButtonTheme: SegmentedButtonThemeData(
      style: ButtonStyle(
        minimumSize: WidgetStatePropertyAll(Size(48, buttonHeight)),
        // Segments ignore minimumSize: each is its label's line plus this padding, so this holds them to the
        // outline. Left to the defaults they came out 40 tall (48 behind a phone's tap target), short of it on
        // desktop and TV with their labels high.
        textStyle: WidgetStatePropertyAll(typeScale.labelLarge),
        padding: WidgetStatePropertyAll(_segmentPadding),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        shape: WidgetStatePropertyAll(controlShape),
        backgroundColor: isTv
            ? WidgetStateProperty.resolveWith(
                (s) =>
                    s.contains(WidgetState.focused) ? colors.onSurface : null,
              )
            : null,
        foregroundColor: isTv
            ? WidgetStateProperty.resolveWith(
                (s) => s.contains(WidgetState.focused) ? colors.surface : null,
              )
            : null,
        iconColor: isTv
            ? WidgetStateProperty.resolveWith(
                (s) => s.contains(WidgetState.focused) ? colors.surface : null,
              )
            : null,
      ),
    ),
    cardTheme: CardThemeData(
      color: colors.surfaceContainer,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(nested(8)),
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: colors.surfaceContainerHigh,
      border: fieldShape,
      enabledBorder: fieldShape.copyWith(
        borderSide: BorderSide(color: colors.outline),
      ),
      focusedBorder: fieldShape.copyWith(
        borderSide: BorderSide(color: colors.primary, width: 2),
      ),
      errorBorder: fieldShape.copyWith(
        borderSide: BorderSide(color: colors.error),
      ),
      focusedErrorBorder: fieldShape.copyWith(
        borderSide: BorderSide(color: colors.error, width: 2),
      ),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: colors.surfaceContainerHigh,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(contentPanelRadius),
      ),
    ),
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: colors.surfaceContainerLow,
      showDragHandle: true,
    ),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      backgroundColor: colors.inverseSurface,
      contentTextStyle: TextStyle(color: colors.onInverseSurface),
    ),
  );
}

/// The page's surface behind a pinned header that sits on key art (Home's featured show, a show's page), so its
/// title and buttons read over any art: held through the toolbar, then fading out below it. Goes at the top of
/// the art's Stack.
class HeaderScrim extends StatelessWidget {
  const HeaderScrim({super.key});

  @override
  Widget build(BuildContext context) {
    // This widget is usually const. Reading the inherited theme is what makes its
    // background update when the system changes brightness, even while the art stays put.
    final colors = Theme.of(context).colorScheme;
    final toolbar = MediaQuery.paddingOf(context).top + kToolbarHeight;
    return Positioned(
      top: 0,
      left: 0,
      right: 0,
      height: toolbar + 56,
      child: IgnorePointer(
        child: DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              stops: [0, toolbar / (toolbar + 56), 1],
              colors: [
                colors.surface,
                colors.surface,
                colors.surface.withValues(alpha: 0),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// A show's key art across the top of a phone's page: its portrait cover, or its banner where the space is much wider
/// than tall (an unfolded or turned phone, a tablet), which a cover would fill with a blown-up strip of itself.
class KeyArt extends StatelessWidget {
  const KeyArt(this.media, {super.key, this.alignment = Alignment.topCenter});

  final Map media;

  /// Which part of the cover stays in view.
  final Alignment alignment;

  @override
  Widget build(BuildContext context) => Padding(
    // Starting under the pinned header, whose solid band would hide the top of the art (often a face).
    padding: EdgeInsets.only(
      top: MediaQuery.paddingOf(context).top + kToolbarHeight,
    ),
    child: LayoutBuilder(
      builder: (context, box) {
        final show = Show(media);
        final wide =
            show.hasBanner &&
            box.maxWidth >= 600 &&
            box.maxWidth > box.maxHeight * 1.4;
        return Artwork(
          wide ? show.backdrop : show.cover,
          color: show.color,
          alignment: wide ? Alignment.center : alignment,
          full: wide,
        );
      },
    ),
  );
}

/// Marquee's key art: full-bleed, darkened a little under the status bar and fading into the page at its foot.
BoxDecoration get keyArtFade {
  final colors = scheme;
  final light = colors.brightness == Brightness.light;
  return BoxDecoration(
    gradient: LinearGradient(
      begin: Alignment.topCenter,
      end: Alignment.bottomCenter,
      // Light themes need a denser surface behind dark text over arbitrary art.
      colors: [
        colors.surface.withValues(alpha: .45),
        colors.surface.withValues(alpha: 0),
        colors.surface.withValues(alpha: 0),
        colors.surface.withValues(alpha: light ? .95 : .75),
        colors.surface,
      ],
      stops: light ? const [0, .25, .4, .65, .9] : const [0, .25, .4, .7, 1],
    ),
  );
}

/// The accent's soft glow, behind the main action.
List<BoxShadow> accentGlow([double alpha = .35, double blur = 24]) => [
  BoxShadow(
    color: scheme.primary.withValues(alpha: alpha),
    blurRadius: blur,
  ),
];

/// Fades and lifts its child in the first time it's built, [index] steps (of 40ms, up to 8) after the first, so
/// a row or grid arrives in a quick cascade. Still when animations are off, and when built while a list around it
/// scrolls: that's a tile scrolling (back) into view, not the row arriving.
class FadeIn extends StatelessWidget {
  const FadeIn({super.key, required this.child, this.index = 0});

  final Widget child;
  final int index;

  /// Whether any list around [context] is being dragged, flung or animated.
  static bool _scrolling(BuildContext context) {
    for (
      var list = Scrollable.maybeOf(context);
      list != null;
      list = Scrollable.maybeOf(list.context)
    ) {
      if (list.position.isScrollingNotifier.value) return true;
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    if (MediaQuery.disableAnimationsOf(context)) return child;
    final delay = index.clamp(0, 8) * 40;
    final total = 320 + delay;
    return TweenAnimationBuilder<double>(
      // Only the first build's begin counts, so a tile built mid-scroll stays shown once the scroll stops.
      tween: Tween(begin: _scrolling(context) ? 1 : 0, end: 1),
      duration: Duration(milliseconds: total),
      curve: Interval(delay / total, 1, curve: Curves.easeOutCubic),
      child: child,
      // The translate outside the opacity: the opacity is a repaint boundary, so moving it reuses the child's
      // recorded layer instead of repainting the whole card each frame (a transform inside it dirtied the card).
      builder: (context, t, child) => Transform.translate(
        offset: Offset(0, (1 - t) * 16),
        child: Opacity(opacity: t, child: child),
      ),
    );
  }
}

/// Rebuilds only when what [value] reads off [listenable] changes, not each time [listenable] says something did: one
/// pick redraws its own card and not every card that could be picked. [T] is compared by `==`.
class Watch<T> extends StatefulWidget {
  const Watch({
    super.key,
    required this.listenable,
    required this.value,
    required this.builder,
  });

  final Listenable listenable;
  final T Function() value;
  final Widget Function(BuildContext context, T value) builder;

  @override
  State<Watch<T>> createState() => _WatchState<T>();
}

class _WatchState<T> extends State<Watch<T>> {
  late T _built;

  @override
  void initState() {
    super.initState();
    widget.listenable.addListener(_changed);
  }

  @override
  void didUpdateWidget(Watch<T> old) {
    super.didUpdateWidget(old);
    if (old.listenable != widget.listenable) {
      old.listenable.removeListener(_changed);
      widget.listenable.addListener(_changed);
    }
  }

  @override
  void dispose() {
    widget.listenable.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (widget.value() != _built) setState(() {});
  }

  @override
  Widget build(BuildContext context) =>
      widget.builder(context, _built = widget.value());
}

/// Picking several things (shows, episodes): how many, Done, All, and what to do with them, with a progress line
/// while the change saves. The same bar wherever things can be picked.
class SelectionBar extends StatelessWidget {
  const SelectionBar({
    super.key,
    required this.count,
    required this.onDone,
    this.onAll,
    this.actions = const [],
    this.busy = false,
  });

  final int count;
  final VoidCallback onDone;

  /// Picks everything there is; null hides the button.
  final VoidCallback? onAll;

  /// Icon buttons for what to do with the picked things, disabled by their owner while [busy].
  final List<Widget> actions;
  final bool busy;

  @override
  Widget build(BuildContext context) => isDesktop
      ? _floating(context)
      : Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                IconButton(
                  tooltip: 'Done',
                  onPressed: busy ? null : onDone,
                  icon: const Icon(Icons.close_rounded),
                ),
                const SizedBox(width: 4),
                Expanded(
                  child: Text(
                    '$count selected',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                ),
                if (onAll != null)
                  TextButton(
                    onPressed: busy ? null : onAll,
                    child: const Text('All'),
                  ),
                ...actions,
              ],
            ),
            SizedBox(
              height: progressBarHeight,
              child: busy ? const LinearProgressIndicator() : null,
            ),
          ],
        );

  /// Desktop: a pill that floats over the foot of the page (place it as the page's floating button or in a Stack),
  /// the same wherever things are picked.
  Widget _floating(BuildContext context) => Material(
    elevation: 8,
    color: scheme.surfaceContainerHigh,
    borderRadius: BorderRadius.circular(nested(8)),
    clipBehavior: Clip.antiAlias,
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(8, 4, 8, 4),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              IconButton(
                tooltip: 'Done',
                onPressed: busy ? null : onDone,
                icon: const Icon(Icons.close_rounded),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: Text(
                  '$count selected',
                  style: Theme.of(context).textTheme.titleSmall,
                ),
              ),
              if (onAll != null)
                TextButton(
                  onPressed: busy ? null : onAll,
                  child: const Text('Select all'),
                ),
              ...actions,
            ],
          ),
        ),
        SizedBox(
          height: progressBarHeight,
          child: busy ? const LinearProgressIndicator() : null,
        ),
      ],
    ),
  );
}

/// Shows picked on a page of posters for one change to all of them (see library.dart's PickingScope): every
/// [PosterCard] under the scope picks on hold, and on tap while picking.
class Picking extends Selection<Object?, Map> {
  Picking() : super((media) => media['id']);

  /// The picking around [context], if any; the caller rebuilds as picks change.
  static Picking? of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<PickingProvider>()?.notifier;

  /// As [of], for a caller that listens itself for the picks it shows.
  static Picking? read(BuildContext context) =>
      context.getInheritedWidgetOfExactType<PickingProvider>()?.notifier;

  /// [media]'s part in this: whether it's picked, or null when not picking.
  bool? stateOf(Map media) => active ? has(media) : null;

  /// How a card for [media] joins the picking around [context] (a tick on each pick): hold picks it, and a tap
  /// picks it while picking, else [open]s it.
  static CardPicking join(
    BuildContext context,
    Map media, {
    required VoidCallback open,
  }) {
    final picking = of(context);
    final now = picking?.active == true ? picking : null;
    void toggle() {
      if (picking!.toggle(media)) selectionTick();
    }

    return (
      selected: now?.has(media),
      onTap: now != null ? toggle : open,
      onLongPress: picking == null ? null : toggle,
    );
  }
}

/// What [Picking.join] hands a card: whether it's picked (null when not picking), and what a tap and a hold do.
typedef CardPicking = ({
  bool? selected,
  VoidCallback onTap,
  VoidCallback? onLongPress,
});

class PickingProvider extends InheritedNotifier<Picking> {
  const PickingProvider({
    super.key,
    required Picking super.notifier,
    required super.child,
  });
}

/// What marks a card while picking several: a tint (and a ring once picked) with a check at the top right, or over the
/// leading still with [leading]. Goes last in the card's Stack. [radius] is the card's own corner.
List<Widget> pickOverlay(
  bool picked, {
  double radius = radiusLarge,
  bool leading = false,
}) => [
  AnimatedContainer(
    duration: const Duration(milliseconds: 180),
    curve: Curves.easeOutCubic,
    decoration: BoxDecoration(
      color: picked
          ? scheme.primary.withValues(alpha: .22)
          : Colors.black.withValues(alpha: .15),
      border: picked ? Border.all(color: scheme.primary, width: 3) : null,
      borderRadius: BorderRadius.circular(radius),
    ),
  ),
  Positioned(
    top: leading ? 12 : 8,
    left: leading ? 12 : null,
    right: leading ? null : 8,
    child: AnimatedSwitcher(
      duration: const Duration(milliseconds: 180),
      switchInCurve: Curves.easeOutCubic,
      transitionBuilder: (child, a) => ScaleTransition(scale: a, child: child),
      child: Icon(
        picked
            ? Icons.check_circle_rounded
            : Icons.radio_button_unchecked_rounded,
        key: ValueKey(picked),
        color: picked ? scheme.primary : Colors.white,
        shadows: const [Shadow(blurRadius: 6)],
      ),
    ),
  ),
];

/// A light tick under the finger for a choice made (a tab, a chip); nothing on TV.
void selectionTick() {
  if (!isTv) HapticFeedback.selectionClick();
}

/// Phones: the navigation as a pill floating over the bottom of the page. The current page's item widens into a
/// tinted pill with its label; the others are icons with their label as a tooltip.
class FloatingNav extends StatelessWidget {
  const FloatingNav({
    super.key,
    required this.destinations,
    required this.selected,
    required this.onSelect,
  });

  final List<(IconData icon, IconData selected, String label)> destinations;
  final int selected;
  final ValueChanged<int> onSelect;

  @override
  Widget build(BuildContext context) => SafeArea(
    top: false,
    // What takes room at a side (a camera, a foldable's clock) is up by the top, not down here.
    left: false,
    right: false,
    child: Padding(
      // The same 16dp from the sides and the bottom (the TV rail floats 16dp in too).
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
      // A solid pill over the page scrolling behind it: no shadow, no border.
      // Its 48dp buttons sit 8dp in.
      child: Panel(
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(nested(8)),
        ),
        child: Material(
          type: MaterialType.transparency,
          // 8dp from every edge of the pill: above and below the 48dp items, and before the first and after the last.
          child: Container(
            height: 64,
            padding: const EdgeInsets.all(8),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                for (final (i, (icon, selectedIcon, label))
                    in destinations.indexed)
                  Tooltip(
                    message: label,
                    child: Semantics(
                      selected: i == selected,
                      button: true,
                      label: label,
                      excludeSemantics: true,
                      // No ripple or press shade: the tab's own tint is the feedback.
                      child: InkWell(
                        customBorder: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(buttonRadius),
                        ),
                        splashFactory: NoSplash.splashFactory,
                        overlayColor: const WidgetStatePropertyAll(
                          Colors.transparent,
                        ),
                        onTap: () {
                          if (i != selected) selectionTick();
                          onSelect(i);
                        },
                        child: AnimatedContainer(
                          duration: motionMs(context, 220),
                          curve: Curves.easeOutCubic,
                          height: 48,
                          // 48dp squares, the selected one widening for its label.
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                          decoration: ShapeDecoration(
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(buttonRadius),
                            ),
                            color: i == selected
                                ? scheme.primary.withValues(alpha: .16)
                                : Colors.transparent,
                          ),
                          // The label slides out of the icon; the icon fills in with a small pop.
                          child: AnimatedSize(
                            duration: motionMs(context, 220),
                            curve: Curves.easeOutCubic,
                            child: Row(
                              children: [
                                AnimatedSwitcher(
                                  duration: motionMs(context, 220),
                                  switchInCurve: Curves.easeOutCubic,
                                  // drive, not a CurvedAnimation: that subscribes to the switcher's controller and
                                  // was never disposed, and this runs again on every rebuild of the nav.
                                  transitionBuilder: (child, a) =>
                                      ScaleTransition(
                                        scale: a.drive(
                                          Tween(begin: .6, end: 1.0).chain(
                                            CurveTween(
                                              curve: Curves.easeOutCubic,
                                            ),
                                          ),
                                        ),
                                        child: FadeTransition(
                                          opacity: a,
                                          child: child,
                                        ),
                                      ),
                                  child: Icon(
                                    i == selected ? selectedIcon : icon,
                                    key: ValueKey(i == selected),
                                    color: i == selected
                                        ? scheme.primary
                                        : scheme.onSurfaceVariant,
                                  ),
                                ),
                                if (i == selected) ...[
                                  const SizedBox(width: 8),
                                  Text(
                                    label,
                                    style: Theme.of(context)
                                        .textTheme
                                        .labelMedium
                                        ?.copyWith(color: scheme.primary),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}

/// The strip down one side that an iPhone Duo keeps for its clock, battery and camera (84pt, closed or open on its
/// side); null anywhere else. The system puts an app's own controls under them, and so does the navigation. A
/// notch on a phone held sideways takes less, or takes it on both sides.
({bool left, double width})? clockStrip(EdgeInsets padding) =>
    switch ((padding.left, padding.right)) {
      (< 24, >= 72 && final width) => (left: false, width: width),
      (>= 72 && final width, < 24) => (left: true, width: width),
      _ => null,
    };

/// How far down [clockStrip] the clock and the battery reach, closed (open, they end sooner).
const clockHeight = 164.0;

/// [ms] as a [Duration], or none with animations turned off in the system settings.
Duration motionMs(BuildContext context, int ms) =>
    MediaQuery.disableAnimationsOf(context)
    ? Duration.zero
    : Duration(milliseconds: ms);

/// Pushes [route] and completes once it has finished animating away, so whatever the caller reloads on return
/// (lists, a refresh) doesn't rebuild the page underneath while the back animation is still running.
Future<T?> pushSettled<T>(BuildContext context, Route<T> route) async {
  final result = await Navigator.push(context, route);
  final animation = route is ModalRoute<T> ? route.animation : null;
  if (animation != null && !animation.isDismissed) {
    final gone = Completer<void>();
    void onStatus(AnimationStatus s) {
      if (s.isDismissed && !gone.isCompleted) gone.complete();
    }

    animation.addStatusListener(onStatus);
    try {
      await gone.future.timeout(const Duration(seconds: 1), onTimeout: () {});
    } finally {
      animation.removeStatusListener(onStatus);
    }
  }
  return result;
}

/// A solid surface clipped to [shape]: the one look for everything that floats over content (the navigation,
/// sheets, dialogs, menus).
class Panel extends StatelessWidget {
  const Panel({
    super.key,
    required this.child,
    this.shape = const RoundedRectangleBorder(
      borderRadius: BorderRadius.all(Radius.circular(radiusLarge)),
    ),
    this.color,
  });

  final Widget child;
  final ShapeBorder shape;

  /// Defaults to the raised surface.
  final Color? color;

  // A Material, not just a coloured box: rows inside draw their focus highlight and ripples on it (on a box
  // they'd be painted underneath and never show). Clipped, so nothing (a highlight wider than the rail) spills out.
  @override
  Widget build(BuildContext context) => Material(
    color: color ?? scheme.surfaceContainerHigh,
    surfaceTintColor: Colors.transparent,
    shape: shape,
    clipBehavior: Clip.antiAlias,
    child: child,
  );
}

/// The main action on a screen (play, continue, watch): the accent's glow around the button.
class AccentAction extends StatelessWidget {
  const AccentAction({super.key, required this.child});

  final Widget child;

  static final _shape = RoundedRectangleBorder(
    borderRadius: BorderRadius.circular(buttonRadius),
  );

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: ShapeDecoration(shape: _shape, shadows: accentGlow(.25)),
    child: child,
  );
}

/// Lifts a floating button on a page under [FloatingNav] clear of it: its scaffold only keeps it off the system
/// bar, while the pill floats higher. The scaffold hides the padding from its button, so [page] is a context
/// from outside it (the page's own).
class ClearOfNav extends StatelessWidget {
  ClearOfNav({super.key, required BuildContext page, required this.child})
    : lift = _lift(MediaQuery.of(page));

  final double lift;
  final Widget child;

  /// The page's bottom padding is the pill's height, system bar included; the scaffold already adds the bar.
  static double _lift(MediaQueryData media) {
    final lift = media.padding.bottom - media.viewPadding.bottom;
    return lift > 0 ? lift : 0;
  }

  @override
  Widget build(BuildContext context) => Padding(
    padding: EdgeInsets.only(bottom: lift),
    child: child,
  );
}

/// A page's floating button, as far from the right edge as the navigation pill. [FloatingActionButtonLocation.endFloat]
/// also keeps out of the whole height of whatever takes room at that side, which is only up by the top (a foldable's
/// clock), so the button hung over the middle of the page.
class EndFloat extends FloatingActionButtonLocation {
  const EndFloat();

  @override
  Offset getOffset(ScaffoldPrelayoutGeometry geometry) =>
      FloatingActionButtonLocation.endFloat
          .getOffset(geometry)
          .translate(geometry.minInsets.right, 0);
}

/// Every dialog: a solid panel like the sheets and the navigation, 24dp corners. Give
/// it a [title], [content] and [actions] like an AlertDialog, or a [child] to fill it.
class PanelDialog extends StatelessWidget {
  const PanelDialog({
    super.key,
    this.title,
    this.content,
    this.actions = const [],
    this.child,
  });

  final Widget? title, content, child;
  final List<Widget> actions;

  static final shape = RoundedRectangleBorder(
    borderRadius: BorderRadius.circular(contentPanelRadius),
  );

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return Dialog(
      backgroundColor: Colors.transparent,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      shape: shape,
      child: Panel(
        shape: shape,
        color: scheme.surfaceContainerHigh,
        child:
            child ??
            Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (title != null)
                    DefaultTextStyle.merge(
                      style: text.titleLarge,
                      child: title!,
                    ),
                  if (content != null) ...[
                    const SizedBox(height: 16),
                    Flexible(
                      child: SingleChildScrollView(
                        child: DefaultTextStyle.merge(
                          style: text.bodyMedium?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                          child: content!,
                        ),
                      ),
                    ),
                  ],
                  if (actions.isNotEmpty) ...[
                    const SizedBox(height: 24),
                    Wrap(
                      alignment: WrapAlignment.end,
                      spacing: 8,
                      runSpacing: 8,
                      children: actions,
                    ),
                  ],
                ],
              ),
            ),
      ),
    );
  }
}

/// One choice in a [MoreMenu].
typedef MenuAction = ({
  IconData icon,
  String label,
  VoidCallback onTap,
  bool destructive,
});

/// ⋮ that opens its [actions] as a sheet (a panel on TV), like every other list of choices. Nothing
/// when there are none.
class MoreMenu extends StatelessWidget {
  const MoreMenu(this.actions, {super.key, this.title});

  final List<MenuAction> actions;

  /// What they act on, heading the sheet.
  final String? title;

  @override
  Widget build(BuildContext context) {
    if (actions.isEmpty) return const SizedBox.shrink();
    return IconButton(
      tooltip: 'More',
      icon: const Icon(Icons.more_vert_rounded),
      onPressed: () async {
        final picked = await showSheet<VoidCallback>(
          context,
          (context) => SafeArea(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (title != null) sheetTitle(context, title!),
                for (final (i, a) in actions.indexed)
                  a.destructive
                      ? DestructiveTile(
                          autofocus: isTv && i == 0,
                          icon: a.icon,
                          title: a.label,
                          onTap: () => Navigator.pop(context, a.onTap),
                        )
                      : ListTile(
                          autofocus: isTv && i == 0,
                          leading: Icon(a.icon),
                          title: Text(a.label),
                          onTap: () => Navigator.pop(context, a.onTap),
                        ),
                const SizedBox(height: 8),
              ],
            ),
          ),
        );
        picked?.call();
      },
    );
  }
}

/// Anything that deletes or removes: the error colour, in the primary button's form.
ButtonStyle get destructiveButton => nocturneButton(
  scheme.error,
  border: scheme.error,
  fill: scheme.error.withValues(alpha: .12),
);

/// Asks before deleting or removing something; true when confirmed. The action is red, and on TV focus starts
/// on Cancel so a stray OK press can't delete.
Future<bool> confirmDestructive(
  BuildContext context, {
  required String title,
  required String message,
  required String action,
}) async =>
    await showDialog<bool>(
      context: context,
      builder: (context) => PanelDialog(
        title: Text(title),
        content: Text(message),
        actions: [
          TextButton(
            autofocus: isTv,
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: destructiveButton,
            onPressed: () => Navigator.pop(context, true),
            child: Text(action),
          ),
        ],
      ),
    ) ??
    false;

/// A row that deletes or removes: its icon and title in the error colour.
class DestructiveTile extends StatelessWidget {
  const DestructiveTile({
    super.key,
    required this.icon,
    required this.title,
    this.subtitle,
    this.onTap,
    this.autofocus = false,
  });

  final IconData icon;
  final String title;
  final Widget? subtitle;
  final VoidCallback? onTap;
  final bool autofocus;

  @override
  Widget build(BuildContext context) => ListTile(
    autofocus: autofocus,
    iconColor: scheme.error,
    textColor: scheme.error,
    leading: Icon(icon),
    title: Text(title),
    subtitle: subtitle == null
        ? null
        : DefaultTextStyle.merge(
            style: TextStyle(color: scheme.onSurfaceVariant),
            child: subtitle!,
          ),
    onTap: onTap,
  );
}

/// Corner radii nest: an outer corner is the inner one plus the space between them, so the curves run parallel.
/// Buttons have [buttonRadius]; a container holding one [padding] in from its edge gets [nested].
const buttonRadius = radiusMedium;

/// Shared outer corner for dialogs, sheets, and cards with deeply inset content.
const contentPanelRadius = buttonRadius + 16;

/// Track and fill thickness for episode progress throughout the app.
const progressBarHeight = 4.0;

/// Every button is this tall: text, icon, segmented and the main play action alike (and the navigation items).
/// TV's are taller, so a two-line play button sits level with the rest of its row.
double get buttonHeight => isTv ? 56 : 48;

/// The corner scale. Small: badges and placeholders. Medium: buttons, chips and small thumbnails. Large:
/// posters and stills. Content cards, floating navigation and snackbars use [nested] with 8dp padding (16dp
/// corners); dialogs and sheets use a larger nested corner.
const radiusSmall = 4.0, radiusMedium = 8.0, radiusLarge = 12.0;
double nested(double padding, [double inner = buttonRadius]) => inner + padding;

/// Nocturne's divider: the text colour at 16%.
Color get hairline => scheme.onSurface.withValues(alpha: .16);

/// A Nocturne button: 8dp corners, a 1dp outline in [border] (none when null), a [fill] behind, and pressing
/// tints it with its own colour. Disabled, it fades to 45%. On TV a focused button turns solid (light on dark
/// becomes dark on light), readable from across the room.
ButtonStyle nocturneButton(Color color, {Color? border, Color? fill}) {
  bool tvFocused(Set<WidgetState> s) => isTv && s.contains(WidgetState.focused);
  Color faded(Set<WidgetState> s, Color c) =>
      s.contains(WidgetState.disabled) ? c.withValues(alpha: c.a * .45) : c;
  return ButtonStyle(
    minimumSize: WidgetStatePropertyAll(Size(64, buttonHeight)),
    shape: WidgetStatePropertyAll(
      RoundedRectangleBorder(borderRadius: BorderRadius.circular(buttonRadius)),
    ),
    textStyle: WidgetStatePropertyAll(
      typeScale.labelLarge?.copyWith(fontWeight: FontWeight.w500),
    ),
    foregroundColor: WidgetStateProperty.resolveWith(
      (s) => tvFocused(s) ? scheme.surface : faded(s, color),
    ),
    iconColor: WidgetStateProperty.resolveWith(
      (s) => tvFocused(s) ? scheme.surface : faded(s, color),
    ),
    backgroundColor: WidgetStateProperty.resolveWith(
      (s) => tvFocused(s) ? scheme.onSurface : fill ?? Colors.transparent,
    ),
    side: WidgetStateProperty.resolveWith(
      (s) => border == null || tvFocused(s)
          ? BorderSide.none
          : BorderSide(color: faded(s, border)),
    ),
    overlayColor: WidgetStateProperty.resolveWith(
      (s) => tvFocused(s)
          ? Colors.transparent
          : s.contains(WidgetState.pressed)
          ? color.withValues(alpha: .22)
          : s.contains(WidgetState.hovered) || s.contains(WidgetState.focused)
          ? color.withValues(alpha: .12)
          : null,
    ),
  );
}

Color? hexColor(String? hex) => hex == null || hex.length != 7
    ? null
    : Color(int.parse('FF${hex.substring(1)}', radix: 16));

/// A network image, kept on disk between launches ([posterCache]), that fades in over its show's colour, decoded at
/// the size it's shown (a 1080p still decoded whole is ~8 MB, and a row of them thrashes the image cache). [full]
/// decodes as-is, for backdrops cropped to fill a wide box.
class Artwork extends StatelessWidget {
  const Artwork(
    this.url, {
    super.key,
    this.color,
    this.alignment = Alignment.center,
    this.full = false,
    this.placeholder,
  });

  final String? url;
  final String? color;
  final Alignment alignment;
  final bool full;

  /// Shown behind the image, and alone when there is none.
  final Widget? placeholder;

  @override
  Widget build(BuildContext context) {
    final url = this.url;
    return DecoratedBox(
      decoration: BoxDecoration(
        color:
            hexColor(color)?.withValues(alpha: .25) ??
            scheme.surfaceContainerHigh,
      ),
      child: Stack(
        fit: StackFit.expand,
        children: [
          ?placeholder,
          if (url != null)
            LayoutBuilder(
              builder: (context, box) => Image(
                image: ResizeImage.resizeIfNeeded(
                  full || !box.maxWidth.isFinite
                      ? null
                      : decodeWidth(
                          box.maxWidth * MediaQuery.devicePixelRatioOf(context),
                        ),
                  null,
                  switch (posterCache) {
                    final cache? => CachedPoster(url, cache),
                    null => NetworkImage(url),
                  },
                ),
                fit: BoxFit.cover,
                alignment: alignment,
                frameBuilder: (context, child, frame, sync) => sync
                    ? child
                    : AnimatedOpacity(
                        opacity: frame == null ? 0 : 1,
                        duration: motionMs(context, 250),
                        child: child,
                      ),
                errorBuilder: (_, _, _) => const SizedBox(),
              ),
            ),
        ],
      ),
    );
  }
}

/// [pixels] rounded up to a step of 64, so a box that resizes every frame (the desktop sidebar animating, a window
/// being dragged) keeps one cache key and decode instead of a new one per pixel for every image on screen.
@visibleForTesting
int decodeWidth(double pixels) => (pixels / 64).ceil() * 64;

/// A tappable, focusable picture. On TV it scales 1.1× with a white border and a glow in the show's colour while
/// focused (the Google TV card focus state); on phones it dips slightly while pressed.
class FocusCard extends StatefulWidget {
  const FocusCard({
    super.key,
    required this.child,
    this.onTap,
    this.onLongPress,
    this.onFocus,
    this.glow,
    this.radius = radiusLarge,
    this.autofocus = false,
    this.focusNode,
    this.semanticLabel,
  });

  final Widget child;
  final VoidCallback? onTap, onLongPress, onFocus;
  final Color? glow;
  final double radius;
  final bool autofocus;
  final FocusNode? focusNode;
  final String? semanticLabel;

  @override
  State<FocusCard> createState() => _FocusCardState();
}

class _FocusCardState extends State<FocusCard> {
  bool focused = false, pressed = false;

  @override
  Widget build(BuildContext context) {
    final radius = BorderRadius.circular(widget.radius);
    final still = MediaQuery.disableAnimationsOf(context);
    return Semantics(
      button: true,
      label: widget.semanticLabel,
      excludeSemantics: widget.semanticLabel != null,
      child: AnimatedScale(
        scale: still
            ? 1
            : focused
            ? 1.1
            : pressed
            ? .96
            : 1,
        duration: Duration(milliseconds: pressed ? 90 : 180),
        curve: Curves.easeOutCubic,
        child: AnimatedContainer(
          duration: motionMs(context, 180),
          decoration: BoxDecoration(
            borderRadius: radius,
            boxShadow: focused
                ? [
                    BoxShadow(
                      color: (widget.glow ?? scheme.primary).withValues(
                        alpha: .55,
                      ),
                      blurRadius: 24,
                      spreadRadius: 1,
                    ),
                  ]
                : const [],
          ),
          foregroundDecoration: BoxDecoration(
            borderRadius: radius,
            border: focused
                ? Border.all(color: scheme.onSurface, width: 3)
                : null,
          ),
          child: ClipRRect(
            borderRadius: radius,
            child: Stack(
              fit: StackFit.passthrough,
              children: [
                widget.child,
                Positioned.fill(
                  child: Material(
                    type: MaterialType.transparency,
                    child: InkWell(
                      focusNode: widget.focusNode,
                      autofocus: widget.autofocus,
                      focusColor: Colors.transparent,
                      onTap: widget.onTap,
                      onLongPress: widget.onLongPress == null
                          ? null
                          : () {
                              HapticFeedback.mediumImpact();
                              widget.onLongPress!();
                            },
                      onHighlightChanged: (v) => setState(() => pressed = v),
                      onFocusChange: (v) {
                        setState(() => focused = v);
                        if (v) widget.onFocus?.call();
                      },
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// "EP 12 · 2d" until the next episode of a releasing show airs; null when AniList gave no time or it has aired.
String? airingLabel(Map media) {
  final next = media['nextAiringEpisode'] as Map?;
  final at = next?['airingAt'] as int?;
  if (at == null) return null;
  final left = DateTime.fromMillisecondsSinceEpoch(at * 1000)
      .difference(DateTime.now());
  if (left.isNegative) return null;
  final when = left.inDays > 0
      ? '${left.inDays}d'
      : left.inHours > 0
      ? '${left.inHours}h'
      : '${left.inMinutes}m';
  return 'EP ${next!['episode']} · $when';
}

/// A small label over artwork: the score, or when the next episode airs.
class Pill extends StatelessWidget {
  const Pill(this.label, {super.key, this.icon, this.iconColor});

  const Pill.score(int score, {super.key})
    : label = '$score%',
      icon = Icons.star_rounded,
      iconColor = const Color(0xFFFFC857);

  final String label;
  final IconData? icon;
  final Color? iconColor;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(
      color: scheme.surfaceContainerHighest, // solid, over any art
      borderRadius: BorderRadius.circular(
        radiusSmall,
      ), // 8dp inside large posters
    ),
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 12, color: iconColor ?? scheme.primary),
            const SizedBox(width: 4),
          ],
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: scheme.onSurface,
              ),
            ),
          ),
        ],
      ),
    ),
  );
}

/// Format, year, episode count and genres, joined for a line of metadata.
String mediaMeta(Map media, {int genres = 2}) => [
  media['format']?.toString().replaceAll('_', ' '),
  media['seasonYear'],
  if (Show(media).episodes case final n?) '$n eps',
  ...Show(media).genres.take(genres),
].whereType<Object>().join(' · ');

final _htmlTag = RegExp(r'<[^>]*>');

/// A description without AniList's HTML.
String plainText(String? html) => (html ?? '').replaceAll(_htmlTag, '').trim();

Timer? _backdropDelay;

/// A show's poster (2:3) with its title under it on phones. On TV the title shows in the immersive backdrop
/// above the rows instead, so rows stay compact, and focus rests a moment before the backdrop changes.
class PosterCard extends StatelessWidget {
  const PosterCard(
    this.media, {
    super.key,
    this.subtitle,
    this.onTap,
    this.onLongPress,
    this.onBack,
    this.autofocus = false,
    this.selected,
    this.onFocused,
  });

  final Map media;
  final String? subtitle;

  /// Instead of opening the show (while picking several, say).
  final VoidCallback? onTap;
  final VoidCallback? onLongPress, onBack;
  final bool autofocus;

  /// Picking several: whether this one is picked (a check on the card); null when not picking.
  final bool? selected;
  final ValueChanged<Map>? onFocused;

  @override
  Widget build(BuildContext context) {
    void open() => openDetails(context, media, onBack: onBack);
    // Joins the page's picking, unless whoever placed the card handles picks or holds itself.
    final picking = selected != null || onLongPress != null
        ? null
        : Picking.read(context);
    if (picking == null) {
      return _card(context, selected, onTap ?? open, onLongPress);
    }
    void toggle() {
      if (picking.toggle(media)) selectionTick();
    }

    return Watch(
      listenable: picking,
      value: () => picking.stateOf(media),
      builder: (context, selected) => _card(
        context,
        selected,
        onTap ?? (selected == null ? open : toggle),
        toggle,
      ),
    );
  }

  Widget _card(
    BuildContext context,
    bool? selected,
    VoidCallback onTap,
    VoidCallback? onLongPress,
  ) {
    final text = Theme.of(context).textTheme;
    final show = Show(media);
    final progress = show.inList ? show.progress : null;
    final total = show.aired;
    final airing = airingLabel(media);
    final line =
        subtitle ??
        (progress == null
            ? null
            : 'EP $progress${total == null ? '' : ' / $total'}');
    final score = show.score;
    final card = FocusCard(
      autofocus: autofocus,
      glow: hexColor(show.color),
      semanticLabel: [titleOf(media), ?line].join(', '),
      onTap: onTap,
      onLongPress: onLongPress,
      onFocus: () {
        onFocused?.call(media);
        _backdropDelay?.cancel();
        _backdropDelay = Timer(
          const Duration(milliseconds: 200),
          () => focusedMedia.value = media,
        );
      },
      child: AspectRatio(
        aspectRatio: 2 / 3,
        child: Stack(
          fit: StackFit.expand,
          children: [
            Artwork(show.cover, color: show.color),
            if (score != null && selected == null)
              Positioned(top: 8, right: 8, child: Pill.score(score)),
            // TV: a row's label sits under the title (below), so it never covers the art or the score.
            if ((airing != null && !(isTv && subtitle != null)) ||
                (!isTv && line != null))
              Positioned(
                left: 8,
                right: 8,
                bottom: 8,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (airing != null && !(isTv && subtitle != null))
                      Pill(airing, icon: Icons.schedule_rounded),
                    if (airing != null && !isTv && line != null)
                      const SizedBox(height: 4),
                    if (!isTv && line != null) Pill(line),
                  ],
                ),
              ),
            if (progress != null && (progress > 0 || (total ?? 0) > 0))
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: Container(
                  height: progressBarHeight,
                  color: Colors.black54,
                  alignment: Alignment.centerLeft,
                  child: FractionallySizedBox(
                    widthFactor: watchedShare(progress, total),
                    child: ColoredBox(
                      color: scheme.primary,
                      child: const SizedBox(height: progressBarHeight),
                    ),
                  ),
                ),
              ),
            if (selected case final picked?) ...pickOverlay(picked),
          ],
        ),
      ),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        card,
        const SizedBox(height: 8),
        Text(
          titleOf(media),
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: text.bodyMedium?.copyWith(height: 1.25),
        ),
        if (isTv && subtitle != null)
          Text(
            subtitle!,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
          ),
      ],
    );
  }
}

/// How far through a show [progress] episodes are, for its bar. With no episode count yet (a "?"), any watched
/// fills it 90%: well along, but not finished.
double watchedShare(int progress, int? total) => total == null || total == 0
    ? (progress > 0 ? .9 : 0)
    : (progress / total).clamp(0.0, 1.0).toDouble();

/// A section title, with an optional action ("See all") at its end on phones.
class SectionHeader extends StatelessWidget {
  const SectionHeader(this.title, {super.key, this.action});

  final String title;
  final Widget? action;

  @override
  Widget build(BuildContext context) => Padding(
    padding: EdgeInsets.fromLTRB(side, isTv ? 20 : 24, side - 8, 8),
    child: Row(
      children: [
        Expanded(
          child: Text(
            title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: isTv
                ? Theme.of(context).textTheme.titleMedium
                : Theme.of(context).textTheme.titleLarge,
          ),
        ),
        ?action,
      ],
    ),
  );
}

/// A titled row of posters. On TV, "See all" is the row's last card, where the D-pad can reach it.
class MediaRow extends StatelessWidget {
  const MediaRow(
    this.title,
    this.items, {
    super.key,
    this.subtitles,
    this.onLongPress,
    this.onSeeAll,
    this.onBack,
    this.autofocus = false,
  });

  final String title;
  final List items;
  final List<String>? subtitles;
  final ValueChanged<int>? onLongPress;
  final VoidCallback? onSeeAll, onBack;

  /// TV: the first card takes focus when the page opens.
  final bool autofocus;

  /// Poster height plus title lines, with extra room for the focus scale on TV.
  static double get height => posterWidth * 3 / 2 + (isTv ? 68 : 58);

  @override
  Widget build(BuildContext context) {
    final count = items.length + (isTv && onSeeAll != null ? 1 : 0);
    return ScrollAnchor(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SectionHeader(
            title,
            action: onSeeAll == null || isTv
                ? null
                : TextButton(onPressed: onSeeAll, child: const Text('See all')),
          ),
          SizedBox(
            // TV: room for the label line under each title.
            height: height + (isTv && subtitles != null ? 20 : 0),
            child: TvRow(
              child: ListView.builder(
                scrollDirection: Axis.horizontal,
                // Clipped to the row, which leaves room around each card for it to grow when focused. The last card
                // has its gutter after it, as they all do.
                padding: EdgeInsets.fromLTRB(
                  side,
                  isTv ? posterWidth * .075 : 0,
                  side - gutter,
                  isTv ? posterWidth * .075 : 0,
                ),
                itemCount: count,
                itemExtent: posterWidth + gutter,
                itemBuilder: (context, i) => Padding(
                  padding: EdgeInsets.only(right: gutter),
                  child: FadeIn(
                    index: i,
                    child: i == items.length
                        ? _SeeAllCard(onSeeAll!)
                        : PosterCard(
                            items[i],
                            autofocus: autofocus && i == 0,
                            onBack: onBack,
                            subtitle: subtitles?[i],
                            onLongPress: onLongPress == null
                                ? null
                                : () => onLongPress!(i),
                          ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _SeeAllCard extends StatelessWidget {
  const _SeeAllCard(this.onTap);

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => FocusCard(
    onTap: onTap,
    semanticLabel: 'See all',
    child: AspectRatio(
      aspectRatio: 2 / 3,
      child: ColoredBox(
        color: scheme.surfaceContainerHigh,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.arrow_forward_rounded, color: scheme.primary),
            const SizedBox(height: 8),
            Text('See all', style: Theme.of(context).textTheme.labelLarge),
          ],
        ),
      ),
    ),
  );
}

/// A row's placeholder while it loads.
class RowSkeleton extends StatelessWidget {
  const RowSkeleton({super.key, this.title});

  final String? title;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      title == null
          ? Padding(
              padding: EdgeInsets.fromLTRB(side, 24, side, 12),
              child: const Skeleton(
                width: 150,
                height: 18,
                radius: radiusSmall,
              ),
            )
          : SectionHeader(title!),
      SizedBox(
        height: MediaRow.height,
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          physics: const NeverScrollableScrollPhysics(),
          padding: EdgeInsets.symmetric(horizontal: side),
          itemCount: 6,
          separatorBuilder: (_, _) => SizedBox(width: gutter),
          itemBuilder: (_, _) => SizedBox(
            width: posterWidth,
            child: const Align(
              alignment: Alignment.topCenter,
              child: AspectRatio(aspectRatio: 2 / 3, child: Skeleton()),
            ),
          ),
        ),
      ),
    ],
  );
}

/// Every grid of posters (search, My list): two large ones across a phone (Marquee), the 5-card width on TV.
/// Tiles of other things in a grid (genres) take [gridTileExtent] so their columns line up with these.
SliverGridDelegate get posterGrid => SliverGridDelegateWithMaxCrossAxisExtent(
  maxCrossAxisExtent: gridTileExtent,
  childAspectRatio: isTv ? .48 : .52,
  crossAxisSpacing: gutter,
  mainAxisSpacing: isTv ? gutter : 16,
);

double get gridTileExtent => isTv ? posterWidth + 16 : 200;

/// A sheet on phones, a centred panel on TV; see [showSheet].
Widget sheetTitle(BuildContext context, String title, {String? subtitle}) =>
    Padding(
      padding: EdgeInsets.fromLTRB(24, isTv ? 0 : 4, 24, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: Theme.of(context).textTheme.titleLarge),
          if (subtitle != null) ...[
            const SizedBox(height: 4),
            Text(
              subtitle,
              style: Theme.of(context).textTheme.bodyMedium
                  ?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ],
        ],
      ),
    );

/// Picks one of [options] from a short list (a bottom sheet on phones, a panel on TV, where Back closes it and
/// focus starts on the current choice); null when dismissed.
Future<T?> pickOne<T>(
  BuildContext context,
  String title,
  Map<T, String> options,
  T current,
) => showSheet<T>(
  context,
  height: .5,
  (context) => SafeArea(
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        sheetTitle(context, title),
        Flexible(
          // Plain rows, not a radio group: a radio group takes the arrow keys as picking the next option, so
          // on TV the D-pad changed the choice. Here it only moves the focus, and OK chooses.
          child: SingleChildScrollView(
            child: Column(
              children: [
                for (final MapEntry(:key, :value) in options.entries)
                  ScrollIntoViewOnFocus(
                    child: ListTile(
                      autofocus: key == current,
                      selected: key == current,
                      leading: Icon(
                        key == current
                            ? Icons.radio_button_checked_rounded
                            : Icons.radio_button_unchecked_rounded,
                      ),
                      title: Text(value),
                      onTap: () => Navigator.pop(context, key),
                    ),
                  ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 8),
      ],
    ),
  ),
);

/// Scrolls its child to the middle of the list whenever it (or something in it) takes focus, so the row a remote
/// is on is always in view, including the one focused when a list opens.
class ScrollIntoViewOnFocus extends StatelessWidget {
  const ScrollIntoViewOnFocus({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => Focus(
    canRequestFocus: false,
    skipTraversal: true,
    onFocusChange: (focused) {
      if (focused) {
        Scrollable.ensureVisible(
          context,
          alignment: .5,
          duration: motionMs(context, 200),
          curve: Curves.easeOutCubic,
        );
      }
    },
    child: child,
  );
}

/// Picks any of [options]; the new selection when Done is pressed, null when dismissed.
Future<Set<String>?> pickMany(
  BuildContext context,
  String title,
  List<String> options,
  Set<String> selected,
) => showSheet<Set<String>>(context, height: .5, (context) {
  final picked = {...selected};
  return StatefulBuilder(
    builder: (context, setState) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          sheetTitle(context, title),
          Flexible(
            child: SingleChildScrollView(
              child: Column(
                children: [
                  for (final (i, option) in options.indexed)
                    ScrollIntoViewOnFocus(
                      child: CheckboxListTile(
                        autofocus: i == 0,
                        value: picked.contains(option),
                        title: Text(option),
                        onChanged: (on) => setState(
                          () => on == true
                              ? picked.add(option)
                              : picked.remove(option),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 8, 24, 8),
            child: Row(
              children: [
                TextButton(
                  onPressed: () => setState(picked.clear),
                  child: const Text('Clear'),
                ),
                const Spacer(),
                FilledButton(
                  onPressed: () => Navigator.pop(context, picked),
                  child: const Text('Done'),
                ),
              ],
            ),
          ),
        ],
      ),
    ),
  );
});

/// The shuffle button: [pick]s a show (null when there's none to pick from) and opens it, spinning meanwhile.
/// [from] says where the pick came from, for analytics.
class RandomButton extends StatefulWidget {
  const RandomButton({
    super.key,
    required this.tooltip,
    required this.pick,
    required this.from,
    this.iconSize,
    this.onBack,
  });

  final String tooltip;
  final Future<Map?> Function() pick;
  final String Function() from;
  final double? iconSize;

  /// Back from the show's page.
  final VoidCallback? onBack;

  @override
  State<RandomButton> createState() => _RandomButtonState();
}

class _RandomButtonState extends State<RandomButton> {
  bool _picking = false;

  Future<void> _run() async {
    setState(() => _picking = true);
    try {
      final show = await widget.pick();
      if (!mounted) return;
      setState(() => _picking = false);
      if (show == null) return showError(context, 'Nothing to pick from');
      Analytics.event('watch_random', {'from': widget.from()});
      await openDetails(context, show, onBack: widget.onBack);
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted && _picking) setState(() => _picking = false);
    }
  }

  @override
  Widget build(BuildContext context) => IconButton(
    tooltip: widget.tooltip,
    iconSize: widget.iconSize,
    icon: _picking
        ? const SizedBox.square(
            dimension: 24,
            child: CircularProgressIndicator(strokeWidth: 2.5),
          )
        : const Icon(Icons.shuffle_rounded),
    onPressed: _picking ? null : _run,
  );
}
