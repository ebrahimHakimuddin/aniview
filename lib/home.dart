import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'analytics.dart';
import 'changelog.dart';
import 'anilist.dart';
import 'desktop/shell.dart';
import 'details.dart';
import 'downloads.dart';
import 'downloads_screen.dart';
import 'history.dart';
import 'home_feed.dart';
import 'latest_episodes_section.dart';
import 'library.dart';
import 'notifications.dart';
import 'pairing.dart';
import 'party_ui.dart';
import 'platform.dart';
import 'player.dart';
import 'search.dart';
import 'settings.dart';
import 'sources.dart';
import 'states.dart';
import 'tracker.dart';
import 'tv.dart';
import 'ui.dart';

/// The app's top level: Home, Schedule, Search, My list and Me (your account and stats, and the way to
/// downloads and settings). Phones get a floating navigation pill (a rail from 600dp wide), TV
/// a navigation drawer along the left edge that widens with labels while it has focus. Each page keeps its state
/// while another is shown.
class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

enum _Page {
  home(Icons.home_outlined, Icons.home_rounded, 'Home'),
  schedule(
    Icons.calendar_today_outlined,
    Icons.calendar_today_rounded,
    'Schedule',
  ),
  search(Icons.search_rounded, Icons.search_rounded, 'Search'),
  list(Icons.bookmarks_outlined, Icons.bookmarks_rounded, 'My list'),
  me(Icons.person_outline_rounded, Icons.person_rounded, 'Me');

  const _Page(this.icon, this.selected, this.label);
  final IconData icon, selected;
  final String label;

  (IconData, IconData, String) get destination => (icon, selected, label);
}

/// The same five on phones and TV: Downloads and Settings open from Me, which sits last (at the drawer's foot on TV).
const _pages = [_Page.home, _Page.schedule, _Page.search, _Page.list, _Page.me];

class _HomeScreenState extends State<HomeScreen>
    with WidgetsBindingObserver, SingleTickerProviderStateMixin {
  /// A page switched to fades up into place (Material's fade through), keeping every page's state.
  late final _tabIn = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 280),
    value: 1,
  );
  late final _tabCurve = CurvedAnimation(
    parent: _tabIn,
    curve: Curves.easeOutCubic,
  );

  /// The futures the pages read, and when they go stale.
  final feed = HomeFeed();

  int tab = 0;
  final _visited = {0}; // pages are built the first time they're opened

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    Analytics.screen('/', title: 'Home');
    _syncPending();
    _scheduleNotifications();
    EpisodeNotifications.listen((id) => _land(RemoteIntent.notification, id));
    listenTv(
      resume: (id) => _land(RemoteIntent.launcher, id),
      search: _voiceSearch,
    );
    if (!isTv && !Platform.isIOS) TvRemote.check();
    partyLinkArrived.addListener(_onPartyLink);
    _onPartyLink(); // the link the app was opened with, if it came first
    if (isTv) {
      onRemoteSearch = _remoteSearch;
      onRemotePlay = (id) => _land(RemoteIntent.remotePlay, id);
      onLeftEdge = () {
        if (!_onTop) return false;
        _openDrawer();
        return true;
      };
    }
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      await checkForUpdate(context, quiet: true);
      if (!mounted) return;
      await maybeShowWhatsNew(context);
    });
  }

  /// Nothing is open over Home (the navigator's first route). Not ModalRoute.of(context)?.isCurrent: that makes Home
  /// depend on its route, so every page opened over Home, and every close, rebuilt Home and the whole feed under it.
  bool get _onTop => !Navigator.of(context).canPop();

  /// The remote's search key: voice search on the Search page, from anywhere but the player.
  void _voiceSearch() {
    if (PlayerScreen.showing) return;
    Navigator.popUntil(context, (route) => route.isFirst);
    voiceSearch.value = true;
    isTv ? _tvSelect(_searchTab) : _select(_searchTab);
  }

  /// The phone remote's search box: Search on the TV, running what's typed there. Not while something plays.
  void _remoteSearch(String? query) {
    if (PlayerScreen.showing) return;
    Navigator.popUntil(context, (route) => route.isFirst);
    if (tab != _searchTab) _tvSelect(_searchTab);
    if (query != null) remoteQuery.value = query;
  }

  @override
  void dispose() {
    onLeftEdge = null;
    onRemoteSearch = null;
    onRemotePlay = null;
    partyLinkArrived.removeListener(_onPartyLink);
    WidgetsBinding.instance.removeObserver(this);
    feed.dispose();
    _tabCurve.dispose();
    _tabIn.dispose();
    _drawerOpen.dispose();
    for (final node in [..._drawer, ..._pageFocus]) {
      node.dispose();
    }
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    _reloadLists(checkStale: true); // away a while: the lists may have moved on
    _syncPending();
    if (!isTv) TvRemote.check();
  }

  /// Pushes progress watched while offline once a tracker is reachable again.
  Future<void> _syncPending() async {
    final synced = await Tracker.syncPending();
    if (synced > 0 && mounted) {
      showSuccess(
        context,
        'Synced $synced offline ${synced == 1 ? 'update' : 'updates'}',
      );
      _reloadLists(force: true);
    }
  }

  /// After a show was opened or another tab picked; see [HomeFeed.reload] (pull to refresh always asks again).
  void _reloadLists({bool force = false, bool checkStale = false}) {
    if (!mounted) return;
    feed.reload(force: force, checkStale: checkStale);
    _scheduleNotifications();
  }

  Future<void> _refresh() async {
    final done = feed.refresh();
    _syncPending();
    _scheduleNotifications();
    await done;
  }

  /// Opens a show as [intent] asks (see [decide]). Home is the root route, so its context can do it whenever
  /// one arrives; whatever's playing gives way to it. With [party], its page plays the party's episode as a guest.
  Future<void> _land(RemoteIntent intent, int id, {PartyJoin? party}) async {
    Analytics.event(intent.event, {'media_id': id});
    try {
      final record =
          intent == RemoteIntent.notification || intent == RemoteIntent.party
          ? null
          : await WatchHistory.byId(id);
      if (!mounted) return;
      final go = decide(intent, record);
      if (go.popToRoot) Navigator.popUntil(context, (route) => route.isFirst);
      if (go.resume case final resume?) {
        await resumeWatching(context, resume);
      } else {
        final media = await AniList.media(id);
        if (!mounted) return;
        await openDetails(
          context,
          media,
          onBack: _reloadLists,
          autoplay: go.autoplay,
          party: party,
        );
      }
    } catch (e) {
      party?.link.session
          .leave()
          .ignore(); // the show didn't open: nothing will play in the room
      if (mounted) showError(context, e);
    }
    if (intent != RemoteIntent.notification) _reloadLists();
  }

  /// "Join a party", with [code] filled in when a link brought it: once the host's episode is known, its show
  /// opens and plays it as a guest.
  Future<void> _joinParty([String? code]) => joinParty(
    context,
    code: code,
    land: (link, id, episode) =>
        _land(RemoteIntent.party, id, party: (link: link, episode: episode)),
  );

  /// An `aniview://party/…` link opened the app: the join dialog, with its code.
  void _onPartyLink() {
    final room = partyLinkArrived.value;
    if (room == null || !mounted) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || partyLinkArrived.value != room) return;
      partyLinkArrived.value = null;
      _joinParty(room.display);
    });
  }

  Widget get _joinPartyButton => IconButton(
    tooltip: 'Join a party',
    iconSize: 28,
    icon: const Icon(Icons.group_add_outlined),
    onPressed: _joinParty,
  );

  /// Keeps the background new-episode check current with recently watched shows and the account's watching list.
  Future<void> _scheduleNotifications() async {
    final recent = await feed.history;
    syncWatchNext(recent);
    if (Settings.episodeNotifications &&
        (Tracker.signedIn || recent.isNotEmpty)) {
      EpisodeNotifications.requestPermission();
    }
    await EpisodeNotifications.refresh([
      for (final r in recent) r.media,
      // The job reads an AniList list itself; a MyAnimeList one is handed over.
      if (Tracker.account == Tracker.mal)
        ...await feed.lists.then(
          (l) => [...?l['CURRENT']],
          onError: (Object _) => const [],
        ),
    ]);
  }

  Future<void> _showReleases() async {
    setState(
      () => Settings.releaseSeenAt =
          DateTime.now().millisecondsSinceEpoch ~/ 1000,
    );
    var inbox = feed.released;
    await showSheet<void>(
      context,
      height: .65,
      (sheet) => StatefulBuilder(
        builder: (sheet, refreshSheet) => SafeArea(
          child: SizedBox(
            height: isTv ? 480 : null,
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(24, 4, 16, 12),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          'Recent episodes',
                          style: Theme.of(sheet).textTheme.titleLarge,
                        ),
                      ),
                      IconButton(
                        tooltip: 'Refresh',
                        onPressed: () {
                          feed.reload(force: true);
                          refreshSheet(() {
                            inbox = feed.released;
                          });
                        },
                        icon: const Icon(Icons.refresh_rounded),
                      ),
                    ],
                  ),
                ),
                Expanded(
                  child: FutureBuilder(
                    future: inbox,
                    builder: (sheet, snap) {
                      if (!snap.hasData && !snap.hasError) {
                        return const Center(child: CircularProgressIndicator());
                      }
                      if (snap.hasError) {
                        return ErrorState(
                          snap.error!,
                          onRetry: () {
                            feed.reload(force: true);
                            refreshSheet(() => inbox = feed.released);
                          },
                        );
                      }
                      final entries = snap.data ?? const <Map>[];
                      if (entries.isEmpty) {
                        return const EmptyState(
                          icon: Icons.notifications_none_rounded,
                          title: 'No new episodes this week',
                          message: 'New releases from your shows appear here.',
                        );
                      }
                      return ListView.builder(
                        itemCount: entries.length,
                        itemBuilder: (sheet, i) {
                          final entry = entries[i];
                          final media = entry['media'] as Map;
                          return ListTile(
                            title: Text(
                              titleOf(media),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                            subtitle: Text(
                              'Episode ${entry['episode']} · ${_ago(entry['airingAt'] as int)}',
                            ),
                            trailing: const Icon(Icons.chevron_right_rounded),
                            onTap: () {
                              Navigator.pop(sheet);
                              openDetails(context, media, onBack: _reloadLists);
                            },
                          );
                        },
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget get _releaseBell => _fed(
    () => FutureBuilder(
      future: feed.released,
      builder: (context, snap) {
        final unseen = (snap.data ?? const <Map>[])
            .where((e) => (e['airingAt'] as int) > Settings.releaseSeenAt)
            .length;
        return IconButton(
          tooltip: 'Recent episode releases',
          onPressed: _showReleases,
          iconSize: 28,
          // On the bell itself, not the corner of its 48dp button.
          icon: Badge(
            isLabelVisible: unseen > 0,
            label: Text('$unseen'),
            child: const Icon(Icons.notifications_none_rounded),
          ),
        );
      },
    ),
  );

  Widget get _randomButton => RandomButton(
    tooltip: 'Watch something random',
    iconSize: 28,
    pick: Tracker.random,
    from: () => Settings.randomFrom,
    onBack: _reloadLists,
  );

  /// The phone remote, while the paired TV answers.
  Widget get _remoteButton => ValueListenableBuilder(
    valueListenable: TvRemote.connected,
    builder: (context, connected, _) => !connected
        ? const SizedBox.shrink()
        : IconButton(
            tooltip: 'TV remote',
            iconSize: 28,
            icon: const Icon(Icons.settings_remote_outlined),
            onPressed: () => pushSettled(
              context,
              MaterialPageRoute<void>(
                builder: (_) => const PhoneRemoteScreen(),
              ),
            ),
          ),
  );

  Widget get _downloadsButton => IconButton(
    tooltip: 'Downloads',
    iconSize: 28,
    icon: const Icon(Icons.download_for_offline_outlined),
    onPressed: () => pushSettled(
      context,
      MaterialPageRoute<void>(
        builder: (context) =>
            DownloadsScreen(onBrowse: () => Navigator.pop(context)),
      ),
    ),
  );

  /// The white wordmark on dark themes, the dark blue one on light ones.
  Widget get _wordmark => Image.asset(
    scheme.brightness == Brightness.light
        ? 'assets/icon/aniview_wordmark_light.png'
        : 'assets/icon/aniview_wordmark.png',
    width: 132,
    height: 44,
    fit: BoxFit.contain,
    semanticLabel: 'AniView',
    cacheWidth: 440,
  );

  Future<void> _signIn() async {
    try {
      final name = await Tracker.signIn(context);
      if (name == null) return; // closed without signing in
      if (mounted) showSuccess(context, 'Signed in as $name');
    } catch (e) {
      if (mounted) showError(context, e);
    }
    if (mounted) _refresh();
  }

  int get _searchTab => _pages.indexOf(_Page.search);

  /// Settings may have changed the sign-in or the home sections by the time you leave it.
  void _select(int i) {
    if (i == tab) return;
    FocusManager.instance.primaryFocus
        ?.unfocus(); // a search box keeps its keyboard up otherwise
    if (const [_Page.home, _Page.schedule, _Page.list].contains(_pages[i])) {
      _reloadLists(checkStale: true);
    }
    setState(() {
      tab = i;
      _visited.add(i);
    });
    if (!MediaQuery.disableAnimationsOf(context)) _tabIn.forward(from: 0);
  }

  /// What reads [feed], built again on its own as the feed changes, rather than with the navigation and every page.
  Widget _fed(Widget Function() build) =>
      ListenableBuilder(listenable: feed, builder: (_, _) => build());

  Widget _page(int i) => switch (_pages[i]) {
    _Page.home => _fed(
      () => _HomeFeed(
        feed,
        actions: [_randomButton, _remoteButton, _downloadsButton, _releaseBell],
        wordmark: _wordmark,
        onRefresh: _refresh,
        onReload: _reloadLists,
        onSignIn: _signIn,
        onFind: () => _select(_searchTab),
      ),
    ),
    _Page.schedule => _fed(
      () => ScheduleScreen(
        schedule: feed.schedule,
        allSchedule: feed.allSchedule,
        onRefresh: _refresh,
        onChanged: _reloadLists,
      ),
    ),
    _Page.search => const SearchScreen(),
    _Page.list => _fed(
      () => MyListScreen(
        lists: feed.library,
        onRefresh: _refresh,
        onChanged: _reloadLists,
        onSignIn: _signIn,
      ),
    ),
    _Page.me => _fed(
      () => _MeScreen(
        feed,
        onJoinParty: _joinParty,
        onRefresh: _refresh,
        onReload: _reloadLists,
        onSignIn: _signIn,
        onHome: () => _select(0),
      ),
    ),
  };

  /// The pages, built once visited; only the shown one takes focus or runs animations.
  Widget get _stack => FadeTransition(
    opacity: _tabCurve,
    child: SlideTransition(
      position: Tween(
        begin: const Offset(0, .02),
        end: Offset.zero,
      ).animate(_tabCurve),
      child: IndexedStack(
        index: tab,
        children: [
          for (var i = 0; i < _pages.length; i++)
            ExcludeFocus(
              excluding: i != tab,
              child: Focus(
                focusNode: _pageFocus[i],
                child: TickerMode(
                  enabled: i == tab,
                  child: _visited.contains(i) ? _page(i) : const SizedBox(),
                ),
              ),
            ),
        ],
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    // The logo and action colors are created here from the shared palette.
    // Subscribe here as well as in the page's Material children.
    Theme.of(context);
    if (isTv) return _tv();
    if (isDesktop) return _desktop();
    // Back leaves another page for Home before it leaves the app.
    return PopScope(
      canPop: tab == 0,
      onPopInvokedWithResult: (didPop, _) => didPop ? null : _select(0),
      child: LayoutBuilder(
        builder: (context, box) {
          final wide = box.maxWidth >= 600;
          final clock = clockStrip(MediaQuery.paddingOf(context));
          // One tree for both, so opening or closing a fold moves the navigation and keeps the pages as they are.
          return Scaffold(
            // Pages scroll on behind the navigation pill.
            extendBody: true,
            // The scaffold tells what is in it how much the pill covers: read from out here, a page wouldn't know.
            body: Builder(
              builder: (context) => Row(
                children: [
                  if (clock == null && wide)
                    SafeArea(right: false, child: _rail()),
                  if (clock != null && clock.left) _clockRail(clock),
                  Expanded(
                    key: const ValueKey('pages'),
                    child: MediaQuery.removePadding(
                      context: context,
                      // The rail is already clear of it.
                      removeLeft: clock?.left ?? wide,
                      removeRight: clock?.left == false,
                      child: _stack,
                    ),
                  ),
                  if (clock != null && !clock.left) _clockRail(clock),
                ],
              ),
            ),
            bottomNavigationBar: wide || clock != null
                ? null
                : FloatingNav(
                    destinations: [for (final p in _pages) p.destination],
                    selected: tab,
                    onSelect: _select,
                  ),
          );
        },
      ),
    );
  }

  /// The navigation down a side of the page.
  Widget _rail({double? width}) => NavigationRail(
    selectedIndex: tab,
    onDestinationSelected: _select,
    groupAlignment: 0,
    minWidth: width,
    // An unfolded phone on its side with the keyboard up is too short for all of them.
    scrollable: true,
    destinations: [
      for (final (icon, selected, label) in [
        for (final p in _pages) p.destination,
      ])
        NavigationRailDestination(
          icon: Icon(icon),
          selectedIcon: Icon(selected),
          label: Text(label),
        ),
    ],
  );

  /// The navigation in an iPhone Duo's [clockStrip], under the clock: it stays put as the phone opens and closes.
  Widget _clockRail(({bool left, double width}) clock) => Builder(
    builder: (context) => Padding(
      padding: EdgeInsets.only(
        top: clockHeight,
        // The clock is this much nearer the page than the edge.
        left: clock.left ? 12 : 0,
        right: clock.left ? 0 : 12,
        bottom: MediaQuery.paddingOf(context).bottom,
      ),
      child: MediaQuery.removePadding(
        context: context,
        removeLeft: true,
        removeTop: true,
        removeRight: true,
        removeBottom: true,
        child: _rail(width: clock.width - 12),
      ),
    ),
  );

  /// Desktop: its own shell (lib/desktop), made for a mouse, a keyboard and a window.
  Widget _desktop() => DeskShell(
    feed: feed,
    onRefresh: _refresh,
    onReload: _reloadLists,
    onSignIn: _signIn,
    actions: [_randomButton, _joinPartyButton, _releaseBell, _remoteButton],
  );

  // ───────────────────────────── TV ─────────────────────────────

  /// Each page's subtree, to find its first focusable thing (see [_closeDrawer]).
  final _pageFocus = List.generate(
    _pages.length,
    (i) => FocusNode(
      debugLabel: 'page $i',
      canRequestFocus: false,
      skipTraversal: true,
    ),
  );

  final _drawer = List.generate(
    _pages.length,
    (i) => FocusNode(debugLabel: 'drawer $i'),
  );
  // A notifier, not state: opening or closing the drawer rebuilds only the drawer, not every visited page.
  final _drawerOpen = ValueNotifier(false);
  FocusNode? _lastInPage;

  void _openDrawer() {
    _lastInPage = FocusManager.instance.primaryFocus;
    _drawerOpen.value = true;
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => _drawer[tab].requestFocus(),
    );
  }

  /// Back into the page: where focus was, or the page's first focusable thing.
  void _closeDrawer({bool fresh = false}) {
    final back = _lastInPage;
    _drawerOpen.value = false;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!fresh && back != null && back.context?.mounted == true) {
        back.requestFocus();
      } else if (_pageFocus[tab].traversalDescendants.firstOrNull
          case final first?) {
        // A page just opened starts at its top, not at whatever lies level with the drawer item.
        first.requestFocus();
      } else {
        _drawer[tab].focusInDirection(TraversalDirection.right);
      }
    });
  }

  void _tvSelect(int i) {
    _select(i);
    _closeDrawer(fresh: true);
  }

  KeyEventResult _pageKey(FocusNode _, KeyEvent event) {
    if (event is KeyUpEvent ||
        event.logicalKey != LogicalKeyboardKey.arrowLeft) {
      return KeyEventResult.ignored;
    }
    final primary = FocusManager.instance.primaryFocus;
    // A held Left never opens the drawer: it outruns the cards still being built to its left.
    if (primary != null &&
        !primary.focusInDirection(TraversalDirection.left) &&
        event is KeyDownEvent) {
      _openDrawer();
    }
    return KeyEventResult.handled;
  }

  KeyEventResult _drawerKey(FocusNode _, KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    final i = _drawer.indexWhere((n) => n.hasPrimaryFocus);
    switch (event.logicalKey) {
      case LogicalKeyboardKey.arrowUp when i > 0:
        _drawer[i - 1].requestFocus();
      case LogicalKeyboardKey.arrowDown when i < _drawer.length - 1:
        _drawer[i + 1].requestFocus();
      case LogicalKeyboardKey.arrowRight:
        _closeDrawer();
      case LogicalKeyboardKey.arrowUp ||
          LogicalKeyboardKey.arrowDown ||
          LogicalKeyboardKey.arrowLeft:
        break; // the drawer's ends
      default:
        return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  /// Back from a page opens the drawer; from the drawer it goes Home, then leaves the app.
  Widget _tv() => PopScope(
    canPop: false,
    onPopInvokedWithResult: (didPop, _) {
      if (didPop) return;
      if (!_drawerOpen.value) return _openDrawer();
      if (tab != 0) return _tvSelect(0);
      SystemNavigator.pop();
    },
    child: Scaffold(
      body: Stack(
        children: [
          Padding(
            // Pages keep their 48dp overscan margin, so they start where that puts their content 24dp right of
            // the rail: the same gap as the rail keeps from the top and left edges.
            padding: const EdgeInsets.only(
              left: _TvDrawer.collapsed + _TvDrawer.margin - tvMargin,
            ),
            child: Focus(
              canRequestFocus: false,
              skipTraversal: true,
              onKeyEvent: _pageKey,
              child: _stack,
            ),
          ),
          // The drawer only takes focus while it's open, so Up and Down never wander into it.
          ValueListenableBuilder(
            valueListenable: _drawerOpen,
            builder: (context, open, _) => ExcludeFocus(
              excluding: !open,
              child: Focus(
                canRequestFocus: false,
                skipTraversal: true,
                onKeyEvent: _drawerKey,
                child: _fed(
                  () => FutureBuilder(
                    future: feed.viewer,
                    builder: (context, snap) => _TvDrawer(
                      open: open,
                      selected: tab,
                      focusNodes: _drawer,
                      avatar: snap.data?['avatar']?['large'] as String?,
                      onSelect: _tvSelect,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    ),
  );
}

/// The TV navigation drawer: icons along the edge, widening over the page with labels (and a scrim behind) while
/// it has focus. The focused item turns solid; the current page stays tinted. Settings sits at the bottom.
class _TvDrawer extends StatelessWidget {
  const _TvDrawer({
    required this.open,
    required this.selected,
    required this.focusNodes,
    required this.onSelect,
    this.avatar,
  });

  /// The rail floats [margin] in from the top, left and bottom, like the phone's navigation pill; [collapsed]
  /// is the page space it takes (margin included).
  static const margin = 24.0, rail = 72.0, collapsed = margin + rail;
  static const expanded = 240.0;

  final bool open;
  final int selected;
  final List<FocusNode> focusNodes;
  final ValueChanged<int> onSelect;
  final String? avatar;

  @override
  Widget build(BuildContext context) {
    final ease = motionMs(context, 220);
    Widget item(int i) {
      final (icon, selectedIcon, label) = _pages[i].destination;
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        child: ListenableBuilder(
          listenable: focusNodes[i],
          builder: (context, _) {
            final focused = focusNodes[i].hasFocus;
            final color = focused
                ? scheme.surface
                : i == selected
                ? scheme.primary
                : scheme.onSurfaceVariant;
            return InkWell(
              focusNode: focusNodes[i],
              onTap: () => onSelect(i),
              borderRadius: BorderRadius.circular(buttonRadius),
              focusColor: Colors.transparent,
              child: AnimatedContainer(
                duration: ease,
                curve: Curves.easeOutCubic,
                // A square while the rail is collapsed, 8dp in from each side of it; the full width open.
                width: open ? expanded - 16 : buttonHeight,
                height: buttonHeight,
                padding: EdgeInsets.symmetric(
                  horizontal: (buttonHeight - 24) / 2,
                ),
                decoration: BoxDecoration(
                  color: focused
                      ? scheme.onSurface
                      : i == selected
                      ? scheme.primary.withValues(alpha: .16)
                      : Colors.transparent,
                  borderRadius: BorderRadius.circular(buttonRadius),
                ),
                child: Row(
                  children: [
                    if (_pages[i] == _Page.me && avatar != null)
                      CircleAvatar(
                        radius: 12,
                        backgroundImage: NetworkImage(avatar!),
                      )
                    else
                      Icon(
                        i == selected ? selectedIcon : icon,
                        size: 24,
                        color: color,
                      ),
                    // Laid out at full width and clipped to what the item has, so the collapsed square (and every
                    // width while it opens) fits.
                    Expanded(
                      child: ClipRect(
                        child: OverflowBox(
                          alignment: Alignment.centerLeft,
                          minWidth: 0,
                          maxWidth: expanded,
                          child: AnimatedOpacity(
                            opacity: open ? 1 : 0,
                            duration: ease,
                            child: Padding(
                              padding: const EdgeInsets.only(left: 20),
                              child: Text(
                                label,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: Theme.of(context).textTheme.titleSmall
                                    ?.copyWith(color: color),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        ),
      );
    }

    return Stack(
      children: [
        // The scrim behind the open drawer.
        IgnorePointer(
          child: AnimatedOpacity(
            opacity: open ? 1 : 0,
            duration: ease,
            child: SizedBox(
              width: 560,
              height: double.infinity,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    colors: [
                      scheme.surface,
                      scheme.surface.withValues(alpha: .85),
                      scheme.surface.withValues(alpha: 0),
                    ],
                    stops: const [0, .4, 1],
                  ),
                ),
              ),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(margin, margin, 0, margin),
          child: AnimatedContainer(
            duration: ease,
            curve: Curves.easeOutCubic,
            width: open ? expanded : rail,
            // Its 48dp items sit 8dp in.
            child: Panel(
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(nested(8)),
              ),
              child: OverflowBox(
                alignment: Alignment.centerLeft,
                minWidth: expanded,
                maxWidth: expanded,
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Padding(
                        padding: const EdgeInsets.only(left: (rail - 32) / 2),
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(radiusMedium),
                          child: Image.asset(
                            'assets/icon/aniview_icon.png',
                            width: 32,
                            height: 32,
                            cacheWidth: 96,
                          ),
                        ),
                      ),
                      const Spacer(),
                      for (var i = 0; i < _pages.length - 1; i++) item(i),
                      const Spacer(),
                      item(_pages.length - 1),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

// ───────────────────────────── The home page ─────────────────────────────

/// Home's rows. On phones a featured carousel leads; on TV the focused show fills an immersive backdrop above the
/// rows (the Google TV immersive list).
class _HomeFeed extends StatelessWidget {
  const _HomeFeed(
    this.feed, {
    required this.actions,
    required this.wordmark,
    required this.onRefresh,
    required this.onReload,
    required this.onSignIn,
    required this.onFind,
  });

  final HomeFeed feed;

  /// Phones: the buttons beside the wordmark in the app bar.
  final List<Widget> actions;
  final Widget wordmark;
  final Future<void> Function() onRefresh;
  final void Function({bool force}) onReload;
  final VoidCallback onSignIn, onFind;

  @override
  Widget build(BuildContext context) => PickingScope(
    onChanged: () => onReload(force: true),
    child: _feed(context),
  );

  Widget _feed(BuildContext context) => FutureBuilder(
    future: feed.trending,
    builder: (context, snap) {
      final downloaded = snap.hasError ? _downloaded : const <Map>[];
      final offline = downloaded.isNotEmpty;
      final rows = <Widget>[
        // Offline: go straight to what can play.
        if (offline) ...[
          _OfflineBanner(onRetry: onRefresh),
          _recentlyWatched(),
          MediaRow('Downloaded', downloaded, onBack: onReload),
        ] else
          for (final (section, shown) in Settings.homeSections)
            if (shown && !(isTv && section == HomeSection.featured))
              _section(context, section, snap),
      ];
      return isTv
          ? _tv(context, snap, rows, offline: offline)
          : _phone(context, snap, rows, offline: offline);
    },
  );

  Widget _phone(
    BuildContext context,
    AsyncSnapshot<List> snap,
    List<Widget> rows, {
    required bool offline,
  }) {
    final featured =
        Settings.homeSections.contains((HomeSection.featured, true)) &&
        !offline;
    final page = context;
    return Scaffold(
      floatingActionButtonLocation: const EndFloat(),
      floatingActionButton: FutureBuilder(
        future: feed.history,
        builder: (context, snap) {
          final record = snap.data?.firstOrNull;
          if (record == null) return const SizedBox.shrink();
          return ClearOfNav(
            page: page,
            child: PlayAction(
              fab: true,
              title: 'Continue EP ${epNumber(record.episode)}',
              subtitle: record.show.title,
              onPressed: () async {
                await resumeWatching(context, record);
                onReload();
              },
            ),
          );
        },
      ),
      body: RefreshIndicator(
        onRefresh: onRefresh,
        edgeOffset: MediaQuery.paddingOf(context).top,
        child: CustomScrollView(
          physics: const AlwaysScrollableScrollPhysics(),
          slivers: [
            // Stays put while the page scrolls; over the featured art until it scrolls away.
            SliverAppBar(
              automaticallyImplyLeading: !isTv,
              pinned: true,
              titleSpacing: side,
              // Full-contrast icons: they sit over the featured art until it scrolls away.
              actionsIconTheme: IconThemeData(color: scheme.onSurface),
              title: wordmark,
              actions: [...actions, const SizedBox(width: 8)],
              expandedHeight: featured
                  ? _Featured.height(context) -
                        MediaQuery.paddingOf(context).top
                  : null,
              flexibleSpace: featured
                  ? FlexibleSpaceBar(
                      background: _Featured(
                        items: snap.data?.take(6).toList() ?? const [],
                        loading: !snap.hasData && !snap.hasError,
                        error: snap.error,
                        onRetry: onRefresh,
                      ),
                    )
                  : null,
            ),
            // Lazy, but a row stays built once it has been: rebuilt on the way back up, it started over as a skeleton
            // or nothing and jumped to its real height a frame later, so scrolling up kept shifting. (A Column of
            // every row builds and repaints every poster on each rebuild, which stalled the back animation.)
            SliverList.list(children: [for (final r in rows) _KeepAlive(r)]),
            // Clear of the continue button.
            SliverToBoxAdapter(
              child: SizedBox(
                height: 88 + MediaQuery.paddingOf(context).bottom,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _tv(
    BuildContext context,
    AsyncSnapshot<List> snap,
    List<Widget> rows, {
    required bool offline,
  }) {
    final height = MediaQuery.sizeOf(context).height;
    // The first row's card takes focus by itself, but the first row in the settings may be one with nothing in it
    // (no new episodes, signed out): then the first card there is gets it, so the remote works from the start.
    if (snap.hasData || snap.hasError) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final focused = FocusManager.instance.primaryFocus;
        // Only while Home is on top: a page just opened over it (See all) also has nothing focused yet, and taking
        // the focus back from under it left the remote moving around Home, unseen, with that page stuck.
        if (context.mounted &&
            !Navigator.of(context).canPop() &&
            (focused == null || focused is FocusScopeNode)) {
          FocusScope.of(context).nextFocus();
        }
      });
    }
    return Stack(
      children: [
        ValueListenableBuilder(
          valueListenable: focusedMedia,
          builder: (context, focused, _) {
            final media = focused ?? snap.data?.firstOrNull;
            return AnimatedSwitcher(
              duration: motionMs(context, 400),
              switchInCurve: Curves.easeOutCubic,
              child: media == null
                  ? const SizedBox.expand()
                  : _Immersive(media, key: ValueKey(media['id'])),
            );
          },
        ),
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(height: height * .44),
            Expanded(
              // Rows scrolled past are cut off here, under the header. The room after the last row lets any row
              // scroll up to this edge, so none stops short with the one above it still showing.
              child: LayoutBuilder(
                builder: (context, box) => ListView(
                  padding: EdgeInsets.only(bottom: box.maxHeight),
                  children: [
                    if (snap.hasError && !offline)
                      ErrorState(
                        snap.error!,
                        compact: true,
                        onRetry: onRefresh,
                      ),
                    ...rows,
                  ],
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }

  /// Shows with a finished download.
  List<Map> get _downloaded => {
    for (final d in Downloads.instance.items)
      if (d.status == DownloadStatus.done) d.media['id']: d.media,
  }.values.toList();

  Widget _section(
    BuildContext context,
    HomeSection section,
    AsyncSnapshot<List> trendingSnap,
  ) {
    final showAiring = Settings.homeSections.contains((
      HomeSection.airing,
      true,
    ));
    final first = isTv && firstRow(Settings.homeSections) == section;
    if (section.filters case final filters?) {
      return _row(
        context,
        section.label,
        feed.category(section),
        autofocus: first,
        seeAll: filters,
      );
    }
    return switch (section) {
      HomeSection.featured => const SizedBox.shrink(), // the carousel
      HomeSection.latestEpisodes => LatestEpisodesSection(
        key: ValueKey(('latest', feed.latestGeneration, Settings.hideNsfw)),
        autofocus: first,
        onBack: onReload,
      ),
      HomeSection.newEpisodes => FutureBuilder(
        future: feed.released,
        builder: (context, snap) {
          final aired = snap.data ?? const [];
          if (aired.isEmpty) return const SizedBox.shrink();
          return MediaRow(
            section.label,
            [for (final a in aired) a['media']],
            autofocus: first,
            onBack: onReload,
            subtitles: [
              for (final a in aired)
                'EP ${a['episode']} · ${_ago(a['airingAt'] as int)}',
            ],
          );
        },
      ),
      HomeSection.airing when Tracker.signedIn => FutureBuilder(
        future: feed.lists,
        builder: (context, snap) {
          if (!snap.hasData && !snap.hasError) {
            return RowSkeleton(title: section.label);
          }
          final airing = homeRows(
            snap.data ?? const {},
            splitAiring: showAiring,
            season: AniList.currentSeason,
          ).airing;
          return airing.isEmpty
              ? const SizedBox.shrink()
              : MediaRow(
                  section.label,
                  airing,
                  autofocus: first,
                  onBack: onReload,
                );
        },
      ),
      HomeSection.behind when Tracker.signedIn => FutureBuilder(
        future: feed.lists,
        builder: (context, snap) {
          final current = snap.data?['CURRENT'] ?? const [];
          final season = AniList.currentSeason;
          return FutureBuilder(
            future: needsReleased(current, season) ? feed.released : null,
            builder: (context, released) {
              final behind = behindOn(
                current,
                released.data ?? const [],
                season: season,
              );
              return behind.isEmpty
                  ? const SizedBox.shrink()
                  : MediaRow(
                      section.label,
                      [for (final b in behind) b.media],
                      autofocus: first,
                      onBack: onReload,
                      subtitles: [for (final b in behind) behindLabel(b)],
                    );
            },
          );
        },
      ),
      HomeSection.watching when !Tracker.signedIn => _SignInCard(
        onTap: onSignIn,
        autofocus: first,
      ),
      HomeSection.watching ||
      HomeSection.planning when Tracker.signedIn => FutureBuilder(
        future: feed.lists,
        builder: (context, snap) {
          if (!snap.hasData && !snap.hasError) {
            return RowSkeleton(title: section.label);
          }
          if (snap.hasError) {
            return section == HomeSection.planning
                ? const SizedBox.shrink() // shown once, by watching
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const SectionHeader('Your list'),
                      ErrorState(snap.error!, compact: true, onRetry: onReload),
                    ],
                  );
          }
          final rows = homeRows(
            snap.data!,
            splitAiring: showAiring,
            season: AniList.currentSeason,
          );
          if (section == HomeSection.planning) {
            return rows.planning.isEmpty
                ? const SizedBox.shrink()
                : MediaRow(
                    section.label,
                    rows.planning,
                    autofocus: first,
                    onBack: onReload,
                  );
          }
          if (rows.empty) {
            return EmptyState(
              compact: true,
              icon: Icons.video_library_outlined,
              title: 'Your list is empty',
              message: 'Shows you watch or plan to watch show up here.',
              action: FilledButton.tonalIcon(
                onPressed: onFind,
                icon: const Icon(Icons.search_rounded),
                label: const Text('Find a show'),
              ),
            );
          }
          // Airing ones have their own row when it's shown.
          return rows.watching.isEmpty
              ? const SizedBox.shrink()
              : MediaRow(
                  section.label,
                  rows.watching,
                  autofocus: first,
                  onBack: onReload,
                );
        },
      ),
      HomeSection.recent => _recentlyWatched(autofocus: first),
      // Not even a placeholder while no server is connected.
      HomeSection.jellyfin when Settings.jellyfinToken.isNotEmpty => _row(
        context,
        section.label,
        feed.server,
        autofocus: first,
      ),
      HomeSection.season => _row(
        context,
        () {
          final (name, year) = AniList.currentSeason;
          return 'This season · ${name[0]}${name.substring(1).toLowerCase()} $year';
        }(),
        feed.season,
        autofocus: first,
        seeAll: SearchFilters(
          season: AniList.currentSeason.$1,
          year: AniList.currentSeason.$2,
          sort: 'POPULARITY_DESC',
        ),
      ),
      HomeSection.trending => _row(
        context,
        section.label,
        feed.trending,
        autofocus: first,
        // The carousel (or on TV the backdrop's error) already shows it.
        showError:
            !isTv &&
            !Settings.homeSections.contains((HomeSection.featured, true)),
        seeAll: const SearchFilters(sort: 'TRENDING_DESC'),
      ),
      _ => const SizedBox.shrink(), // list rows while signed out
    };
  }

  Widget _recentlyWatched({bool autofocus = false}) => FutureBuilder(
    future: feed.history,
    builder: (context, snap) {
      final records = snap.data ?? const [];
      if (records.isEmpty) return const SizedBox.shrink();
      return MediaRow(
        'Recently watched',
        [for (final record in records) record.media],
        autofocus: autofocus,
        onBack: onReload,
        subtitles: [
          for (final r in records)
            'EP ${epNumber(r.episode)}'
                '${r.position > Duration.zero ? ' · ${formatDuration(r.position)}' : ''}',
        ],
        onLongPress: (i) => _removeFromHistory(context, records[i]),
        onSeeAll: () async {
          await pushSettled(
            context,
            MaterialPageRoute<void>(
              builder: (_) => const RecentlyWatchedScreen(),
            ),
          );
          onReload();
        },
      );
    },
  );

  Future<void> _removeFromHistory(
    BuildContext context,
    WatchRecord record,
  ) async {
    final remove = await showSheet<bool>(
      context,
      (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            sheetTitle(context, record.show.title),
            DestructiveTile(
              autofocus: isTv,
              icon: Icons.history_toggle_off_rounded,
              title: 'Remove from recently watched',
              onTap: () => Navigator.pop(context, true),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (remove != true) return;
    await WatchHistory.remove(record.media);
    onReload();
  }

  Widget _row(
    BuildContext context,
    String title,
    Future<List> future, {
    bool showError = true,
    bool autofocus = false,
    SearchFilters? seeAll,
  }) => FutureBuilder(
    future: future,
    builder: (context, snap) {
      if (!snap.hasData && !snap.hasError) {
        return RowSkeleton(title: title);
      }
      if (snap.hasError) {
        return !showError
            ? const SizedBox.shrink()
            : Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SectionHeader(title),
                  ErrorState(snap.error!, compact: true, onRetry: onRefresh),
                ],
              );
      }
      if (snap.data!.isEmpty) return const SizedBox.shrink();
      return MediaRow(
        title,
        snap.data!,
        autofocus: autofocus,
        onBack: onReload,
        onSeeAll: seeAll == null ? null : () => openSearch(context, seeAll),
      );
    },
  );
}

/// "today", "yesterday" or "3d ago" for a unix time in the past.
String _ago(int airingAt) {
  final days = DateTime.now()
      .difference(DateTime.fromMillisecondsSinceEpoch(airingAt * 1000))
      .inDays;
  return switch (days) {
    0 => 'today',
    1 => 'yesterday',
    _ => '${days}d ago',
  };
}

class _OfflineBanner extends StatelessWidget {
  const _OfflineBanner({required this.onRetry});

  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) => SafeArea(
    bottom: false,
    child: Padding(
      padding: EdgeInsets.fromLTRB(side, 16, side - 8, 0),
      child: Row(
        children: [
          Icon(Icons.cloud_off_rounded, color: scheme.onSurfaceVariant),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              "You're offline · showing your downloads",
              style: Theme.of(context).textTheme.bodyMedium,
            ),
          ),
          TextButton(onPressed: onRetry, child: const Text('Retry')),
        ],
      ),
    ),
  );
}

/// Phones: trending shows as full-bleed pages at the top of home, under the status bar.
class _Featured extends StatefulWidget {
  const _Featured({
    required this.items,
    required this.loading,
    required this.onRetry,
    this.error,
  });

  final List items;
  final bool loading;
  final VoidCallback onRetry;
  final Object? error;

  /// Marquee: the key art takes most of the first screen.
  static double height(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    // A short window (a phone in landscape) can't hold the 420 minimum; clamp would throw on it.
    final most = size.height * .72;
    return (size.width * 1.35).clamp(math.min(420.0, most), most);
  }

  @override
  State<_Featured> createState() => _FeaturedState();
}

class _FeaturedState extends State<_Featured> {
  final controller = PageController();
  int page = 0;

  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: _Featured.height(context),
      child: Stack(
        children: [
          if (widget.loading)
            const Positioned.fill(child: Skeleton(radius: 0))
          else if (widget.error != null)
            Positioned.fill(
              child: ErrorState(widget.error!, onRetry: widget.onRetry),
            )
          else if (widget.items.isEmpty)
            const Positioned.fill(
              child: EmptyState(
                icon: Icons.local_fire_department_outlined,
                title: 'Nothing trending right now',
              ),
            )
          else
            PageView.builder(
              controller: controller,
              itemCount: widget.items.length,
              onPageChanged: (i) => setState(() => page = i),
              itemBuilder: (context, i) => _FeaturedPage(
                widget.items[i],
                rank: i + 1,
                controller: controller,
              ),
            ),
          // Behind the pinned header: its logo and buttons stay readable over any art.
          const HeaderScrim(),
          if (!widget.loading && widget.items.length > 1)
            Positioned(
              left: 0,
              right: 0,
              bottom: 12,
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  for (var i = 0; i < widget.items.length; i++)
                    AnimatedContainer(
                      duration: motionMs(context, 250),
                      margin: const EdgeInsets.symmetric(horizontal: 4),
                      width: i == page ? 24 : 8,
                      height: 8,
                      decoration: BoxDecoration(
                        color: i == page
                            ? scheme.primary
                            : scheme.onSurface.withValues(alpha: .3),
                        borderRadius: BorderRadius.circular(radiusSmall),
                      ),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class _FeaturedPage extends StatelessWidget {
  const _FeaturedPage(
    this.media, {
    required this.rank,
    required this.controller,
  });

  final Map media;
  final int rank;
  final PageController controller;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final score = Show(media).score;
    return GestureDetector(
      onTap: () => openDetails(context, media),
      child: Stack(
        fit: StackFit.expand,
        children: [
          // Parallax: the art trails the swipe, so it seems to sit behind the page.
          ClipRect(
            child: AnimatedBuilder(
              animation: controller,
              builder: (context, child) {
                final position =
                    controller.hasClients && controller.position.haveDimensions
                    ? controller.page! - (rank - 1)
                    : 0.0;
                return Transform.translate(
                  offset: Offset(
                    position * MediaQuery.sizeOf(context).width * .4,
                    0,
                  ),
                  child: child,
                );
              },
              child: KeyArt(media),
            ),
          ),
          DecoratedBox(decoration: keyArtFade),
          Positioned(
            left: side,
            right: side,
            bottom: 36,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  titleOf(media),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: text.headlineMedium?.copyWith(
                    fontSize: 32,
                    height: 1.05,
                    letterSpacing: -.6,
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  [
                    if (score != null) '★ $score%',
                    mediaMeta(media, genres: 3),
                  ].join(' · '),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: text.bodyMedium?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 16),
                AccentAction(
                  child: FilledButton.icon(
                    onPressed: () => openDetails(context, media),
                    icon: const Icon(Icons.play_arrow_rounded),
                    label: const Text('Watch now'),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// TV: the focused show's 16:9 art towards the top right under a cinematic scrim, its title, details and synopsis
/// on the left, above the rows.
class _Immersive extends StatelessWidget {
  const _Immersive(this.media, {super.key});

  final Map media;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final size = MediaQuery.sizeOf(context);
    final show = Show(media);
    final description = plainText(show.description);
    final score = show.score;
    final airing = airingLabel(media);
    return Stack(
      fit: StackFit.expand,
      children: [
        Positioned(
          top: 0,
          right: 0,
          width: size.width * .7,
          height: size.width * .7 * 9 / 16,
          child: Stack(
            fit: StackFit.expand,
            children: [
              Artwork(
                show.backdrop,
                color: show.color,
                alignment: Alignment.topCenter,
                full: true,
              ),
              DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    colors: [
                      scheme.surface,
                      scheme.surface.withValues(alpha: .6),
                      scheme.surface.withValues(alpha: 0),
                    ],
                    stops: const [0, .35, .7],
                  ),
                ),
              ),
              DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      scheme.surface.withValues(alpha: 0),
                      scheme.surface,
                    ],
                    stops: const [.45, 1],
                  ),
                ),
              ),
            ],
          ),
        ),
        Positioned(
          left: tvMargin,
          top: 24,
          width: size.width * .45,
          height: size.height * .44 - 24,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              Text(
                titleOf(media),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: text.headlineMedium?.copyWith(
                  fontSize: 40,
                  height: 1.05,
                  letterSpacing: -.8,
                ),
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  if (score != null) ...[
                    Pill.score(score),
                    const SizedBox(width: 8),
                  ],
                  if (airing != null) ...[
                    Pill(airing, icon: Icons.schedule_rounded),
                    const SizedBox(width: 8),
                  ],
                  Flexible(
                    child: Text(
                      mediaMeta(media, genres: 3),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: text.bodyMedium?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                ],
              ),
              if (description.isNotEmpty) ...[
                const SizedBox(height: 8),
                Text(
                  description,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: text.bodyMedium?.copyWith(
                    color: scheme.onSurfaceVariant,
                    height: 1.4,
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

class _SignInCard extends StatelessWidget {
  const _SignInCard({required this.onTap, this.autofocus = false});

  final VoidCallback onTap;
  final bool autofocus;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return ScrollAnchor(
      child: Padding(
        padding: EdgeInsets.fromLTRB(side, 24, side, 0),
        child: Card.filled(
          margin: EdgeInsets.zero,
          color: scheme.surfaceContainerHigh,
          // The same 16dp corner as the other content cards.
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(nested(8)),
          ),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Row(
              children: [
                Icon(Icons.sync_rounded, color: scheme.primary, size: 28),
                const SizedBox(width: 16),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('Sign in to track anime', style: text.titleMedium),
                      Text(
                        'Track what you watch, and see your lists here',
                        style: text.bodyMedium?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 12),
                FilledButton(
                  autofocus: autofocus,
                  onPressed: onTap,
                  child: const Text('Sign in'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Phones and TV: your AniList account and stats, and the way to joining a party, Downloads and Settings.
class _MeScreen extends StatelessWidget {
  const _MeScreen(
    this.feed, {
    required this.onRefresh,
    required this.onReload,
    required this.onSignIn,
    required this.onHome,
    required this.onJoinParty,
  });

  final HomeFeed feed;
  final Future<void> Function() onRefresh;
  final void Function({bool force}) onReload;
  final VoidCallback onSignIn, onHome, onJoinParty;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    Future<void> open(Widget page) =>
        pushSettled(context, MaterialPageRoute<void>(builder: (_) => page));
    final downloads = DownloadsScreen(
      onBrowse: () {
        Navigator.pop(context);
        onHome();
      },
    );
    return Scaffold(
      body: SafeArea(
        bottom: false,
        child: ListView(
          padding: EdgeInsets.only(
            bottom: 24 + MediaQuery.paddingOf(context).bottom,
          ),
          children: [
            Padding(
              padding: EdgeInsets.fromLTRB(side, 12, side - 8, 8),
              child: FutureBuilder(
                future: feed.viewer,
                builder: (context, snap) {
                  final me = snap.data;
                  final avatar = me?['avatar']?['large'] as String?;
                  return Row(
                    children: [
                      CircleAvatar(
                        radius: 24,
                        backgroundColor: scheme.surfaceContainerHigh,
                        foregroundImage: avatar == null
                            ? null
                            : NetworkImage(avatar),
                        child: Icon(
                          Icons.person_rounded,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              me?['name'] as String? ?? 'Not signed in',
                              style: text.titleMedium,
                            ),
                            Text(
                              me == null
                                  ? 'Watching on this device'
                                  : Tracker.account?.name ?? '',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: text.bodySmall?.copyWith(
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                      ),
                      IconButton(
                        tooltip: 'Join a party',
                        icon: const Icon(Icons.group_add_outlined),
                        onPressed: onJoinParty,
                      ),
                      IconButton(
                        tooltip: 'Downloads',
                        icon: const Icon(Icons.download_for_offline_outlined),
                        onPressed: () => open(downloads),
                      ),
                      IconButton(
                        tooltip: 'Settings',
                        icon: const Icon(Icons.settings_outlined),
                        // Settings may have changed the sign-in or the home sections.
                        onPressed: () =>
                            open(const SettingsScreen())
                                .then((_) => onRefresh()),
                      ),
                    ],
                  );
                },
              ),
            ),
            const SizedBox(height: 16),
            // Signed out there are no stats to show: say what signing in brings, where they'd be.
            if (Tracker.signedIn)
              StatsView(feed.stats, onRetry: onRefresh)
            else
              Padding(
                padding: EdgeInsets.symmetric(horizontal: side),
                child: Card.filled(
                  margin: EdgeInsets.zero,
                  // Match the other content cards.
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(nested(8)),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(Icons.insights_rounded, color: scheme.primary),
                        const SizedBox(height: 12),
                        Text('Your stats', style: text.titleMedium),
                        const SizedBox(height: 4),
                        Text(
                          'Track what you watch with AniList or MyAnimeList, and see your time watched here.',
                          style: text.bodyMedium?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                        const SizedBox(height: 16),
                        FilledButton(
                          autofocus: isTv,
                          onPressed: onSignIn,
                          child: const Text('Sign in'),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            const SizedBox(height: 8),
            // Downloads finish in the order they were queued, so the newest are last.
            ListenableBuilder(
              listenable: Downloads.instance,
              builder: (context, _) {
                final latest = <Object?, Download>{};
                for (final d in Downloads.instance.items.reversed) {
                  if (d.status == DownloadStatus.done) {
                    latest.putIfAbsent(d.media['id'], () => d);
                  }
                }
                if (latest.isEmpty) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      const SectionHeader('Recently downloaded'),
                      EmptyState(
                        compact: true,
                        icon: Icons.download_for_offline_outlined,
                        title: 'Nothing downloaded yet',
                        message: "Long-press an episode on a show's page, or pick Download episodes from its ⋮ menu, to watch offline.",
                        action: OutlinedButton(
                          onPressed: () => open(downloads),
                          child: const Text('Open downloads'),
                        ),
                      ),
                    ],
                  );
                }
                final shown = latest.values.take(10).toList();
                return MediaRow(
                  'Recently downloaded',
                  [for (final d in shown) d.media],
                  subtitles: [
                    for (final d in shown) 'EP ${epNumber(d.number)}',
                  ],
                  onBack: onReload,
                  onSeeAll: () => open(downloads),
                );
              },
            ),
          ],
        ),
      ),
    );
  }
}

/// Keeps [child] built after it scrolls out of a lazy list.
class _KeepAlive extends StatefulWidget {
  const _KeepAlive(this.child);

  final Widget child;

  @override
  State<_KeepAlive> createState() => _KeepAliveState();
}

class _KeepAliveState extends State<_KeepAlive>
    with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return widget.child;
  }
}
