import 'dart:async';
import 'dart:io';

import 'package:app_links/app_links.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';

import 'desktop.dart';
import 'downloads.dart';
import 'pairing.dart';
import 'pip.dart';
import 'party_ui.dart' show listenForPartyLinks;
import 'platform.dart';
import 'home.dart';
import 'image_cache.dart';
import 'settings.dart';
import 'tracker.dart';
import 'sources.dart';
import 'tv.dart';
import 'ui.dart';
import 'upscale.dart';
import 'welcome.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Start receiving iOS URL-scheme callbacks before asynchronous startup work.
  if (Platform.isIOS) AppLinks();
  // Watch party invites (aniview://party/<code>) open the join dialog; Android, iOS and desktop.
  listenForPartyLinks();
  // iOS and desktop bundle their own libmpv. Android plays through ExoPlayer and loads its libmpv only when an
  // upscaling player first needs it (exo.dart), so it isn't initialized here. On Linux,
  // name the soname the video plugin links: plain 'libmpv.so' can load the host's copy beside an AppImage's own, and
  // two libmpvs abort on the first video.
  if (videoBackendFor(Platform.operatingSystem) == VideoBackend.mediaKit) {
    MediaKit.ensureInitialized(libmpv: Platform.isLinux ? 'libmpv.so.2' : null);
  }
  // Anime4K's licence on the licences page; its shaders are bundled on every platform.
  registerShaderLicense();
  // Build the top sites on app load; screens await it later.
  Sites.all().ignore();
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  // Downloads read where to keep their files from the settings.
  await Settings.load();
  // A big library, or one on a drive that has to spin up, takes a while: the greeting plays meanwhile.
  _downloadsLoaded.value = false;
  unawaited(
    Downloads.instance.load().whenComplete(() => _downloadsLoaded.value = true),
  );
  await Future.wait([
    Tracker.load(),
    loadSystemAccent(),
    openPosterCache(),
    AndroidApp.buttonNavigation().then((v) => buttonNavigation = v),
    Pip.load(),
    // Nothing above reads the layout while loading, so its platform call needn't wait its turn.
    detectTv(layout: Settings.layout),
    if (isDesktop) setupWindow(),
  ]);
  // Phones find it to pair as a remote and sign it in.
  if (deviceIsTv) TvLink.start().ignore();
  runApp(const App());
}

/// Whether the saved downloads have been read. Home waits for it: an episode opened before then (a notification, the
/// launcher) would stream instead of playing its file, and one queued would be lost to the list still being read.
final _downloadsLoaded = ValueNotifier(true);

/// Bumped to rebuild the app from the top, as when the layout changes in settings.
final appGeneration = ValueNotifier(0);

/// Rebuilds MaterialApp's theme while keeping the current navigation route.
final themeGeneration = ValueNotifier(0);

class App extends StatefulWidget {
  const App({super.key});

  @override
  State<App> createState() => _AppState();
}

class _AppState extends State<App> with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  /// A fold opened or closed: what may turn depends on how big the screen is.
  @override
  void didChangeMetrics() => windowChanged();

  /// The phone switched between light and dark: re-theme when following it.
  @override
  void didChangePlatformBrightness() {
    if (Settings.followSystemTheme) themeGeneration.value++;
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([appGeneration, themeGeneration]),
    builder: (context, _) => _app(ValueKey(appGeneration.value)),
  );

  Widget _app(Key key) => MaterialApp(
    key: key,
    title: 'AniView',
    navigatorKey: isDesktop ? navigatorKey : null,
    scrollBehavior: isDesktop ? const DesktopScroll() : null,
    debugShowCheckedModeBanner: false,
    showPerformanceOverlay: Settings.perfOverlay,
    theme: buildTheme(),
    // App-specific widgets read [scheme] directly, so every color must switch in the same frame.
    themeAnimationDuration: Duration.zero,
    builder: isTv
        ? (context, child) => TvInput(child: child!)
        : buttonNavigation
        ? (context, child) => _SolidNavigationBar(child: child!)
        : isDesktop
        ? (context, child) => DesktopKeys(child: child!)
        : null,
    home: const Welcome(child: _Home()),
  );
}

/// The home screen, once [_downloadsLoaded].
class _Home extends StatelessWidget {
  const _Home();

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: _downloadsLoaded,
    builder: (context, loaded, home) => loaded ? home! : const _HomeSkeleton(),
    child: const HomeScreen(),
  );
}

/// Home's rows, loading, for when no greeting covers the wait.
class _HomeSkeleton extends StatelessWidget {
  const _HomeSkeleton();

  @override
  Widget build(BuildContext context) => Scaffold(
    body: SafeArea(
      child: ListView(
        physics: const NeverScrollableScrollPhysics(),
        children: const [RowSkeleton(), RowSkeleton(), RowSkeleton()],
      ),
    ),
  );
}

/// Phones with navigation buttons: the page's surface behind them, as solid as the rest of the bars. Android 15
/// ignores an app's navigation bar colour, so it's drawn here.
///
/// The buttons' look (icon shade, no contrast scrim) is set once, here, and not as an AnnotatedRegion: Flutter
/// re-sends the whole system bar style every time any part of it changes, and a status bar style flipping while a page
/// slides would then re-apply the navigation bar's too, a stall on every other back.
class _SolidNavigationBar extends StatefulWidget {
  const _SolidNavigationBar({required this.child});

  final Widget child;

  @override
  State<_SolidNavigationBar> createState() => _SolidNavigationBarState();
}

class _SolidNavigationBarState extends State<_SolidNavigationBar> {
  @override
  void initState() {
    super.initState();
    _apply();
  }

  /// A new theme arrives as a rebuilt widget.
  @override
  void didUpdateWidget(_SolidNavigationBar old) {
    super.didUpdateWidget(old);
    _apply();
  }

  void _apply() => SystemChrome.setSystemUIOverlayStyle(
    SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: scheme.brightness == Brightness.light
          ? Brightness.dark
          : Brightness.light,
      systemNavigationBarColor: scheme.surface,
      systemNavigationBarDividerColor: Colors.transparent,
      systemNavigationBarContrastEnforced: false,
      systemNavigationBarIconBrightness: scheme.brightness == Brightness.light
          ? Brightness.dark
          : Brightness.light,
    ),
  );

  @override
  Widget build(BuildContext context) => Stack(
    children: [
      widget.child,
      Positioned(
        left: 0,
        right: 0,
        bottom: 0,
        // Nothing while the player hides the system bars.
        height: MediaQuery.viewPaddingOf(context).bottom,
        child: IgnorePointer(child: ColoredBox(color: scheme.surface)),
      ),
    ],
  );
}
