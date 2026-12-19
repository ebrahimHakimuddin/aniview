import 'dart:async';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderAbstractViewport;
import 'package:flutter/services.dart';

import 'filler.dart';
import 'jellyfin.dart';
import 'jellyseerr.dart';
import 'analytics.dart';
import 'anilist.dart';
import 'cloudflare.dart';
import 'desktop.dart' show deskPageContext;
import 'desktop/motion.dart';
import 'desktop/widgets.dart';
import 'downloads.dart';
import 'episode_actions.dart';
import 'exo.dart' show PlayerBackend;
import 'history.dart';
import 'own_files.dart';
import 'playback.dart';
import 'pairing.dart';
import 'party.dart' show PartySession;
import 'party_ui.dart' show PartyJoin;
import 'platform.dart';
import 'player.dart';
import 'search.dart';
import 'selection.dart';
import 'settings.dart';
import 'season_group_section.dart';
import 'social.dart';
import 'site_listing.dart';
import 'sources.dart';
import 'states.dart';
import 'tracker.dart';
import 'tv.dart';
import 'ui.dart';

part 'desktop/details_page.dart';

/// With [party], the page plays the party's episode as a guest as soon as its site lists it (see
/// [DetailsScreen.party]).
Future<void> openDetails(
  BuildContext context,
  Map media, {
  VoidCallback? onBack,
  bool autoplay = false,
  PartyJoin? party,
}) async {
  await pushSettled(
    // The top bar sits outside the section's Navigator: pushed from there the show would cover the sidebar too. Not
    // while something (the player) covers the shell, though, or the show would open behind it.
    isDesktop && ModalRoute.of(context)?.isCurrent != false
        ? deskPageContext?.call() ?? context
        : context,
    MaterialPageRoute(
      // The desktop's window title follows the show (see DeskShell).
      settings: RouteSettings(name: 'show', arguments: titleOf(media)),
      builder: (_) => DetailsScreen(media, autoplay: autoplay, party: party),
    ),
  );
  onBack?.call();
}

bool _playerOpening = false;

/// The backend for players opened from a show page; null for the platform's own. Replaced in tests.
@visibleForTesting
PlayerBackend? Function() showPlayerBackend = () => null;

/// Every way into the player comes through here, so a second tap before the first player shows can't open
/// another one on top (two players, two soundtracks).
Future<void> _openPlayer(
  BuildContext context, {
  required Map media,
  required Source? source,
  String? sourceName,
  required List<Episode> episodes,
  required int index,
  required bool dub,
  bool stream = false,
  PartySession? party,
}) async {
  if (_playerOpening) {
    party?.leave().ignore(); // nothing will play in it
    return;
  }
  _playerOpening = true;
  try {
    // On desktop the player covers the whole window, not just the page area beside the sidebar.
    await Navigator.of(context, rootNavigator: isDesktop).push(
      // No transition: the player turns the screen sideways, which would show this page in landscape as it slides.
      PageRouteBuilder(
        transitionDuration: Duration.zero,
        reverseTransitionDuration: Duration.zero,
        pageBuilder: (_, _, _) => PlayerScreen(
          media: media,
          source: source,
          sourceName: sourceName,
          episodes: episodes,
          index: index,
          dub: dub,
          stream: stream,
          party: party,
          backend: showPlayerBackend(),
        ),
      ),
    );
  } finally {
    _playerOpening = false;
  }
}

/// Reopens the player where a [WatchHistory] record left off, from downloads when the site can't be reached.
Future<void> resumeWatching(
  BuildContext context,
  WatchRecord record, {
  List<Episode>? loaded,
}) async {
  final media = record.media;
  final number = record.episode;
  // What plays with the site out of reach (see [Downloads.toPlay]).
  final downloaded = [
    for (final d in Downloads.instance.forMedia(media)) d.episode,
  ];
  Source? source;
  var episodes = loaded ?? const <Episode>[];
  try {
    final listing = await SiteListing.of(
      record.source,
      media,
      uiChallenge(context),
    );
    source = listing?.source;
    if (loaded == null && listing != null && context.mounted) {
      episodes = await listing.episodes();
    }
  } catch (_) {
    if (!downloaded.any((e) => e.number == number)) {
      rethrow; // offline and not downloaded
    }
  }
  final (list, index) = PlaybackSession.resumeIn(
    number,
    site: episodes,
    downloaded: downloaded,
    source: record.source,
    listed: source != null,
  );
  if (!context.mounted) return;
  await _openPlayer(
    context,
    media: media,
    source: source,
    sourceName: record.source,
    episodes: list,
    index: index,
    dub: record.dub,
  );
}

/// The screen's main action, with a spinner while it gets going: a full-width button on a phone's details page,
/// an extended FAB on home, a regular button in a TV action row.
class PlayAction extends StatefulWidget {
  const PlayAction({
    super.key,
    required this.title,
    required this.subtitle,
    required this.onPressed,
    this.fab = false,
    this.autofocus = false,
  });

  final String title, subtitle;
  final Future<void> Function() onPressed;
  final bool fab, autofocus;

  @override
  State<PlayAction> createState() => _PlayActionState();
}

class _PlayActionState extends State<PlayAction> {
  bool busy = false;

  Future<void> _run() async {
    if (!isTv) HapticFeedback.lightImpact();
    setState(() => busy = true);
    try {
      await widget.onPressed();
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final icon = AnimatedSwitcher(
      duration: motionMs(context, 180),
      switchInCurve: Curves.easeOutCubic,
      transitionBuilder: (child, a) => ScaleTransition(
        scale: a,
        child: FadeTransition(opacity: a, child: child),
      ),
      child: busy
          ? const SizedBox.square(
              key: ValueKey('busy'),
              dimension: 20,
              child: CircularProgressIndicator(strokeWidth: 2.5),
            )
          : const Icon(Icons.play_arrow_rounded, size: 28),
    );
    final label = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(widget.title, maxLines: 1, overflow: TextOverflow.ellipsis),
        Text(
          widget.subtitle,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w400,
            height: 1.2,
          ),
        ),
      ],
    );
    // The same glowing pill everywhere: full width on a show's page, sized to its label on home.
    final button = FilledButton.icon(
      autofocus: widget.autofocus,
      style: FilledButton.styleFrom(
        minimumSize: Size(
          isTv || widget.fab ? 64 : double.infinity,
          buttonHeight,
        ),
        // Its two lines fit the standard height.
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 4),
      ),
      onPressed: busy ? null : _run,
      icon: icon,
      label: widget.fab
          ? ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: MediaQuery.sizeOf(context).width * .55,
              ),
              child: label,
            )
          : label,
    );
    // Marquee: the main action glows in the accent.
    return AccentAction(child: button);
  }
}

/// A show: its art and details, the main play action, your AniList entry, and its episodes on the chosen site.
class DetailsScreen extends StatefulWidget {
  const DetailsScreen(
    this.media, {
    super.key,
    this.autoplay = false,
    this.party,
  });

  final Map media;

  /// A watch party joined from Home: the page plays its episode as a guest once the chosen site lists it, or says
  /// it can't and leaves the room.
  final PartyJoin? party;

  /// Starts what the play button offers as soon as it's known ("Play on TV" from the phone).
  final bool autoplay;

  @override
  State<DetailsScreen> createState() => _DetailsScreenState();
}

class _DetailsScreenState extends State<DetailsScreen> {
  List<Source>? sources;
  Object? sitesError;
  Source? source;

  /// [media] on the chosen [source].
  SiteListing? listing;
  Future<List<Episode>>? episodes;

  /// MAL entries arrive without an AniList id, which history, downloads and sources are keyed by.
  late final Future<void> _ids = Tracker.resolveIds(widget.media);
  late Future<WatchRecord?> record = _held(
    _ids.then((_) => WatchHistory.of(widget.media)),
  );
  late final relations = _held(
    _ids.then((_) => Tracker.relations(widget.media)),
  );
  late final cachedSeason = _held(
    _ids.then((_) => Downloads.instance.season(widget.media)),
  );
  bool _dubPicked = Settings.preferDub;

  /// The synopsis shown whole. Kept here, as its box is dropped once it's scrolled away; only the box listens.
  final _aboutOpen = ValueNotifier(false);

  /// Sub or dub as picked, on sites that serve them apart. Jellyfin plays the file with all its audio, picked in the
  /// player, so there it's always the one way (downloads and history are kept under it).
  bool get dub => source is! Jellyfin && _dubPicked;

  /// "dub " or "sub " for the counts and labels, nothing on Jellyfin.
  String get _audioWord => source is Jellyfin ? '' : (dub ? 'dub ' : 'sub ');

  /// The episode order picked on this page; null follows [EpisodePlan.newestFirstFor].
  bool? newestFirstPicked;

  /// Chosen page of episodes; null follows the page holding the next unwatched one.
  int? page;
  static const _pageSize = 50;

  /// Phones: the tab under the show's details (Episodes, Discussion, Friends).
  int tab = 0;

  /// Phones: episodes picked for a bulk action, by number.
  final picked = Selection<num, Episode>((e) => e.number);
  bool _picking = false;

  /// Desktop: the page's scroll, a marker just above the episode rows, and the episode last jumped to (lit for a
  /// moment).
  final scroll = ScrollController();
  final listAnchor = GlobalKey();
  num? highlight;
  Timer? _highlightTimer;

  void _togglePick(Episode episode) {
    picked.toggle(episode);
    selectionTick();
    Settings.episodeTipSeen = true;
  }

  Map get media => widget.media;

  @override
  void initState() {
    super.initState();
    Analytics.screen('/details', title: titleOf(media));
    picked.addListener(() {
      // Only entering or leaving selection rebuilds the page; the episode rows and the bar listen for the rest.
      if (picked.active != _picking) {
        setState(() => _picking = picked.active);
      }
    });
    _loadSites();
    _held(_ids.then((_) => Tracker.refreshEntry(media))).then((changed) {
      if (mounted && changed) setState(() {});
    });
    _held(Filler.of(media)).then((kinds) {
      if (mounted && kinds.isNotEmpty) setState(() => filler = kinds);
    });
  }

  /// The show's filler and mixed episodes (Anime Filler List), once known.
  Map<num, EpisodeKind> filler = const {};

  String _fillerView = 'Show all';
  final _revealedFiller = <num>{};

  List<List<Episode>> _visibleEpisodeRows(List<Episode> episodes) {
    if (_fillerView == 'Show all' ||
        isTv ||
        (_fillerView == 'Hide skipped filler' && !Settings.skipFiller)) {
      return [
        for (final episode in episodes) [episode],
      ];
    }
    final rows = <List<Episode>>[];
    for (final episode in episodes) {
      final collapsed =
          filler[episode.number] == EpisodeKind.filler &&
          !_revealedFiller.contains(episode.number);
      if (collapsed &&
          rows.isNotEmpty &&
          filler[rows.last.last.number] == EpisodeKind.filler &&
          !_revealedFiller.contains(rows.last.last.number) &&
          (rows.last.last.number - episode.number).abs() == 1) {
        rows.last.add(episode);
      } else {
        rows.add([episode]);
      }
    }
    return rows;
  }

  bool _collapsedFiller(List<Episode> row) =>
      !isTv &&
      _fillerView != 'Show all' &&
      (_fillerView != 'Hide skipped filler' || Settings.skipFiller) &&
      filler[row.first.number] == EpisodeKind.filler &&
      !_revealedFiller.contains(row.first.number);

  Widget _fillerRun(List<Episode> row) => Padding(
    padding: EdgeInsets.symmetric(horizontal: side, vertical: 8),
    child: ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      tileColor: scheme.tertiaryContainer.withValues(alpha: .3),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
      leading: Icon(Icons.layers_outlined, color: scheme.onSurface),
      title: Text(
        row.length == 1
            ? 'Episode ${epNumber(row.first.number)} · Filler'
            : 'Episodes ${epNumber(row.first.number)}–${epNumber(row.last.number)} · Filler',
      ),
      subtitle: Text(
        _fillerView == 'Hide skipped filler'
            ? 'Hidden while skipping · Tap to reveal'
            : '${row.length} filler ${row.length == 1 ? 'episode' : 'episodes'} · Tap to expand',
      ),
      trailing: const Icon(Icons.expand_more_rounded),
      onTap: () =>
          setState(() => _revealedFiller.addAll(row.map((e) => e.number))),
    ),
  );

  /// The episodes "next" passes over: the filler ones, when Settings say to skip them.
  Set<num> get _skipped => !Settings.skipFiller
      ? const {}
      : {
          for (final e in filler.entries)
            if (e.value == EpisodeKind.filler) e.key,
        };

  @override
  void dispose() {
    // Gone before the party's episode could play: nothing holds the room open.
    if (!_partyDone) widget.party?.link.session.leave().ignore();
    picked.dispose();
    _aboutOpen.dispose();
    scroll.dispose();
    _highlightTimer?.cancel();
    super.dispose();
  }

  /// [DetailsScreen.autoplay] has started playing.
  bool _autoplayed = false;

  ModalRoute<Object?>? _route;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _route = ModalRoute.of(context);
  }

  /// [result], held back while this page animates away (including during a predictive-back or iOS swipe-back drag):
  /// a show opened moments ago is often still loading when you go back, and rebuilding its episodes then stutters the
  /// back animation. A back gesture that's cancelled lets it through.
  Future<T> _held<T>(Future<T> result) async {
    final value = await result;
    final route = _route;
    final animation = route?.animation;
    if (animation != null &&
        (animation.status == AnimationStatus.reverse ||
            route!.popGestureInProgress)) {
      final settled = Completer<void>();
      void check() {
        if (settled.isCompleted) return;
        if (!mounted ||
            (animation.status != AnimationStatus.reverse &&
                !route!.popGestureInProgress)) {
          settled.complete();
        }
      }

      void onStatus(AnimationStatus _) => check();
      final gesture = route!.navigator?.userGestureInProgressNotifier;
      animation.addStatusListener(onStatus);
      gesture?.addListener(check);
      try {
        await settled.future.timeout(
          const Duration(seconds: 1),
          onTimeout: () {},
        );
      } finally {
        animation.removeStatusListener(onStatus);
        gesture?.removeListener(check);
      }
    }
    return value;
  }

  Future<void> _loadSites() async {
    try {
      await _ids;
      final found = await _held(Sites.all());
      if (!mounted) return;
      setState(() => sources = found);
      if (Sites.preferred(found) case final preferred?) {
        _select(preferred);
        if (widget.party != null) _playParty(episodes!);
      } else {
        _partyMissed('No site is set up to play ${titleOf(media)}');
      }
    } catch (e) {
      if (mounted) setState(() => sitesError = e);
      _partyMissed('${titleOf(media)} can\'t be played here right now');
    }
  }

  /// [DetailsScreen.party] has been handed to a player, or left.
  bool _partyDone = false;

  /// Plays the party's episode from the episodes the site [listed], as a guest.
  Future<void> _playParty(Future<List<Episode>> listed) async {
    final party = widget.party;
    if (party == null || _partyDone) return;
    final site = source?.name ?? 'this site';
    final List<Episode> list;
    try {
      list = await listed;
    } catch (_) {
      return _partyMissed('${titleOf(media)} isn\'t on $site');
    }
    if (!mounted || _partyDone) return;
    final number = party.episode;
    final episode = list.where((e) => e.number == number).firstOrNull;
    final eps = _showEpisodes(list, source);
    if (episode == null || eps.start(episode) == null) {
      return _partyMissed('Episode ${epNumber(number)} isn\'t on $site');
    }
    if (party.link.session.ended) {
      _partyDone = true;
      return showError(context, 'The party ended');
    }
    _partyDone = true;
    await _playEpisode(eps, episode, party: party.link.session);
  }

  /// The party's episode can't play here: says so and leaves the room.
  void _partyMissed(String why) {
    final party = widget.party;
    if (party == null || _partyDone) return;
    _partyDone = true;
    party.link.session.leave().ignore();
    if (mounted) {
      showError(
        context,
        '$why, so you can\'t watch along. You left the party.',
      );
    }
  }

  // Episodes load only for the chosen site, so a Cloudflare prompt appears only when that site needs one.
  void _select(Source s) => setState(() {
    source = s;
    page = null;
    listing = SiteListing(s, media, onChallenge: uiChallenge(context));
    episodes = _held(listing!.episodes()).then((list) {
      // Files of it put in the download folder play from there.
      Downloads.instance
          .findOwnFiles(media, list)
          // Keeps the offline copy current.
          .whenComplete(() => Downloads.instance.saveSeason(media, list))
          .ignore();
      return list;
    });
  });

  void _reloadRecord() {
    if (mounted) setState(() => record = _held(WatchHistory.of(media)));
  }

  /// The episodes of [list] as this page has them open from [site].
  ShowEpisodes _showEpisodes(List<Episode> list, Source? site) => ShowEpisodes(
    media,
    list,
    site: site,
    dub: dub,
    signedIn: Tracker.signedIn,
  );

  /// Plays [episode] from this page, or says why it can't.
  /// With [party], as a guest in that watch party.
  Future<void> _playEpisode(
    ShowEpisodes eps,
    Episode episode, {
    bool stream = false,
    PartySession? party,
  }) async {
    final start = eps.start(episode);
    if (start == null) {
      return showError(
        context,
        "Episode ${epNumber(episode.number)} isn't downloaded",
      );
    }
    await _openPlayer(
      context,
      media: media,
      source: eps.site,
      sourceName: start.sourceName,
      episodes: start.episodes,
      index: start.index,
      dub: dub,
      stream: stream,
      party: party,
    );
    _reloadRecord(); // progress and resume point changed
  }

  /// Does [action] (one of [ShowEpisodes.actionsFor]) for [episode].
  Future<void> _runEpisodeAction(
    EpisodeAction action,
    Episode episode,
    ShowEpisodes eps,
  ) async {
    switch (action) {
      case EpisodeAction.play:
        await _playEpisode(eps, episode);
      case EpisodeAction.stream:
        await _playEpisode(eps, episode, stream: true);
      case EpisodeAction.markWatched:
        await _markWatched(EpisodePlan.progressWatching(episode));
      case EpisodeAction.markUnwatched:
        await _markWatched(EpisodePlan.progressUnwatching(episode));
      case EpisodeAction.download || EpisodeAction.retryDownload:
        Downloads.instance.enqueue(
          media,
          eps.site!.name,
          [episode],
          dub: dub,
          season: eps.episodes,
        );
      case EpisodeAction.deleteDownload:
        final download = Downloads.instance.entry(media, episode.number, dub);
        if (download != null) await confirmDeleteDownload(context, download);
      case EpisodeAction.useFile:
        await _useFiles(eps.episodes, only: episode);
      case EpisodeAction.discuss:
        await openEpisodeDiscussion(
          context,
          media,
          episode.number,
          progress: _progress,
        );
      case EpisodeAction.select:
        _togglePick(episode);
    }
  }

  /// Asks for video files the user already has and plays their episodes from them: the one picked for [only], else
  /// each file for the episode its name numbers.
  Future<void> _useFiles(List<Episode> season, {Episode? only}) async {
    final types = [
      XTypeGroup(
        label: 'Videos',
        extensions: isDesktop ? videoExtensions.toList() : null,
        mimeTypes: const ['video/*'],
        // Matroska has no type of its own on Apple's systems, so any file there.
        uniformTypeIdentifiers: const ['public.movie', 'public.data'],
      ),
    ];
    try {
      final files = only == null
          ? await openFiles(acceptedTypeGroups: types)
          : [?await openFile(acceptedTypeGroups: types)];
      if (files.isEmpty) return;
      var used = 0;
      for (final file in files) {
        final number =
            only?.number ??
            ownEpisode(file.name, media) ??
            episodeOfFile(file.name);
        final episode = season.where((e) => e.number == number).firstOrNull;
        if (episode == null) continue;
        await Downloads.instance.useFile(
          media,
          episode,
          file.path,
          name: file.name,
        );
        used++;
      }
      if (used > 0) await Downloads.instance.saveSeason(media, season);
      if (!mounted) return;
      if (used == 0) {
        showError(
          context,
          files.length == 1
              ? "Couldn't tell which episode ${files.single.name} is. Use the episode's own menu instead."
              : "Couldn't tell which episodes those files are. Use each episode's own menu instead.",
        );
      } else {
        showSuccess(
          context,
          only != null
              ? 'Episode ${epNumber(only.number)} plays from your file'
              : used == files.length
              ? '$used ${used == 1 ? 'episode plays' : 'episodes play'} from your files'
              : '$used of ${files.length} files matched an episode',
        );
      }
    } catch (e) {
      if (mounted) showError(context, e);
    }
  }

  /// TV, holding OK on an episode: its watched state and its download.
  Future<void> _episodeSheet(
    Episode episode,
    ShowEpisodes eps, {
    required bool watched,
  }) async {
    if (!Settings.episodeTipSeen) {
      setState(() => Settings.episodeTipSeen = true);
    }
    final actions = [
      for (final a in eps.actionsFor(episode, watched: watched))
        if (a != EpisodeAction.play &&
            a != EpisodeAction.discuss &&
            a != EpisodeAction.select)
          a,
    ];
    if (actions.isEmpty) return;
    final picked = await showSheet<EpisodeAction>(
      context,
      (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            sheetTitle(
              context,
              'Episode ${epNumber(episode.number)}',
              subtitle: episode.title,
            ),
            for (final (i, a) in actions.indexed)
              if (a == EpisodeAction.deleteDownload)
                DestructiveTile(
                  icon: Icons.delete_outline_rounded,
                  title: eps.labelFor(a, episode),
                  onTap: () => Navigator.pop(context, a),
                )
              else
                ListTile(
                  autofocus: i == 0,
                  leading: Icon(switch (a) {
                    EpisodeAction.markUnwatched => Icons.remove_done_rounded,
                    EpisodeAction.markWatched => Icons.done_all_rounded,
                    EpisodeAction.stream => Icons.cloud_outlined,
                    _ => Icons.download_rounded,
                  }),
                  title: Text(eps.label(a)),
                  onTap: () => Navigator.pop(context, a),
                ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (picked != null && mounted) {
      await _runEpisodeAction(picked, episode, eps);
    }
  }

  /// Phones, while picking episodes: download them, delete their downloads, or mark them (un)watched.
  Widget _pickedActions() => ListenableBuilder(
    listenable: Listenable.merge([Downloads.instance, picked]),
    builder: (context, _) => FutureBuilder(
      future: episodes,
      builder: (context, snap) {
        final season = snap.data ?? const <Episode>[];
        final eps = picked.items;
        final site = source;
        final entries = [
          for (final e in eps)
            (e, Downloads.instance.entry(media, e.number, dub)),
        ];
        final toDownload = [
          for (final (e, d) in entries)
            if (DownloadQueue.needsDownload(d)) e,
        ];
        final downloaded = [
          for (final (_, d) in entries)
            if (d?.status == DownloadStatus.done) d!,
        ];
        final allWatched = eps.every(
          (e) => EpisodePlan.isWatched(e, _progress),
        );
        void done() => picked.clear();
        Widget bar(Widget child) => isDesktop
            ? child
            : Panel(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(4, 4, 4, 0),
                  child: child,
                ),
              );
        return bar(
          SelectionBar(
            count: eps.length,
            onDone: done,
            onAll: season.length > eps.length
                ? () => picked.selectAll(season)
                : null,
            actions: [
              if (site != null && toDownload.isNotEmpty)
                IconButton(
                  tooltip: 'Download ${toDownload.length}',
                  icon: const Icon(Icons.download_rounded),
                  onPressed: () {
                    Downloads.instance.enqueue(
                      media,
                      site.name,
                      toDownload,
                      dub: dub,
                      season: season,
                    );
                    showSuccess(
                      context,
                      'Downloading ${toDownload.length} ${_audioWord}episodes',
                    );
                    done();
                  },
                ),
              if (eps.length == 1 && toDownload.isNotEmpty && !remoteOnly)
                IconButton(
                  tooltip: 'Play a file I have',
                  icon: const Icon(Icons.folder_open_rounded),
                  onPressed: () {
                    final episode = eps.single;
                    done();
                    _useFiles(season, only: episode);
                  },
                ),
              if (site != null &&
                  eps.length == 1 &&
                  Downloads.instance.toPlay(
                        media,
                        eps.single.number,
                        dub: dub,
                      ) !=
                      null)
                IconButton(
                  tooltip: 'Stream instead',
                  icon: const Icon(Icons.cloud_outlined),
                  onPressed: () {
                    final episode = eps.single;
                    done();
                    _playEpisode(
                      _showEpisodes(season, site),
                      episode,
                      stream: true,
                    );
                  },
                ),
              if (downloaded.isNotEmpty)
                IconButton(
                  // Matches what confirmDeleteDownloads asks.
                  tooltip: downloaded.every((d) => d.file != null)
                      ? 'Stop using ${downloaded.length == 1 ? 'your file' : '${downloaded.length} of your files'}'
                      : downloaded.length == 1
                      ? 'Delete download'
                      : 'Delete ${downloaded.length} downloads',
                  color: scheme.error,
                  icon: const Icon(Icons.delete_outline_rounded),
                  onPressed: () async {
                    if (await confirmDeleteDownloads(context, downloaded) &&
                        mounted) {
                      done();
                    }
                  },
                ),
              if (Tracker.signedIn)
                IconButton(
                  tooltip: allWatched
                      ? 'Mark unwatched'
                      : 'Mark watched up to here',
                  icon: Icon(
                    allWatched
                        ? Icons.remove_done_rounded
                        : Icons.done_all_rounded,
                  ),
                  onPressed: () {
                    // Tracking is a count: unwatch from the earliest picked, or watch through the latest.
                    _markWatched(
                      EpisodePlan.progressAfter(eps, unwatch: allWatched),
                    );
                    done();
                  },
                ),
            ],
          ),
        );
      },
    ),
  );

  /// Sets tracked progress to [progress] episodes; queued for later when offline and moving forward.
  Future<void> _markWatched(int progress) async {
    if (!Tracker.signedIn) {
      return showError(
        context,
        'Sign in with AniList or MyAnimeList to track episodes',
      );
    }
    final synced = await Tracker.save(media, progress);
    if (!mounted) return;
    setState(() {});
    showSuccess(
      context,
      !synced
          ? 'Saved · syncs next time you open the app'
          : progress == 0
          ? 'Marked as unwatched'
          : 'Watched up to Episode $progress',
    );
  }

  Future<void> _downloadSeason(
    Source site,
    List<Episode> list,
    int progress,
  ) async {
    final picked = await showDialog<List<Episode>>(
      context: context,
      builder: (_) =>
          _DownloadRangeDialog(list, progress: progress, audio: _audioWord),
    );
    if (picked == null || !mounted) return;
    final count = picked
        .where(
          (e) => DownloadQueue.needsDownload(
            Downloads.instance.entry(media, e.number, dub),
          ),
        )
        .length;
    Downloads.instance.enqueue(
      media,
      site.name,
      picked,
      dub: dub,
      season: list,
    );
    Analytics.event('download_queue', {
      'media_id': media['id'],
      'episodes': count,
      'dub': dub,
    });
    showSuccess(
      context,
      count == 0
          ? 'Every episode is already downloaded or queued'
          : 'Downloading $count ${_audioWord}episodes',
    );
  }

  Future<void> _editEntry() async {
    final result =
        await showSheet<({String status, int progress, bool remove})>(
          context,
          scrollControlled: true,
          (_) => _EntrySheet(
            status: show.listStatus,
            progress: show.progress,
            total: show.episodes,
            inList: show.inList,
          ),
        );
    if (result == null || !mounted) return;
    try {
      if (result.remove) {
        await Tracker.removeFromList(media);
        if (mounted) showSuccess(context, 'Removed from your list');
      } else {
        final synced = await Tracker.save(
          media,
          result.progress,
          status: result.status,
        );
        if (mounted) {
          showSuccess(
            context,
            synced
                ? 'Saved as ${ListStatus.labels[result.status]} · ${result.progress} watched'
                : 'Saved · syncs next time you open the app',
          );
        }
      }
      if (mounted) setState(() {});
    } catch (e) {
      if (mounted) showError(context, e);
    }
  }

  Future<void> _fixMatch() async {
    final current = source;
    if (current == null) return;
    final picked = await showSheet<SearchResult>(
      context,
      scrollControlled: true,
      (_) => _MatchSheet(listing: listing!, query: titleOf(media)),
    );
    if (picked == null || !mounted) return;
    await listing!.pick(picked.id);
    if (!mounted) return;
    _select(current);
    showSuccess(context, 'Using “${picked.title}” on ${current.name}');
  }

  // ───────────────────────────── Pieces ─────────────────────────────

  Show get show => Show(media);
  int get _progress => show.progress;

  /// The main button, as [EpisodePlan.nextUp] decides: back to the saved spot, else the next unwatched episode
  /// on the chosen site.
  ///
  /// With [frame], the button comes wrapped (to size it and space it on a desktop) and nothing is left in its place
  /// when there's no button.
  Widget _playAction({Widget Function(Widget button)? frame}) => FutureBuilder(
    future: record,
    builder: (context, saved) => FutureBuilder(
      future: episodes,
      builder: (context, snap) {
        final list = snap.data;
        final action = switch (EpisodePlan.nextUp(
          saved.data,
          list,
          _progress,
          skip: _skipped,
        )) {
          ResumeSaved(:final record, :final midway) => PlayAction(
            autofocus: isTv,
            title:
                '${midway ? 'Resume' : 'Continue'} Episode ${epNumber(record.episode)}',
            subtitle:
                '${record.source}${midway ? ' · from ${formatDuration(record.position)}' : ''}',
            onPressed: () async {
              final loaded = record.source == source?.name
                  ? await episodes
                  : null;
              if (!context.mounted) return;
              await resumeWatching(context, record, loaded: loaded);
              _reloadRecord();
            },
          ),
          StartEpisode(:final episode, :final first, :final rewatch) =>
            PlayAction(
              autofocus: isTv,
              title:
                  '${rewatch ? 'Rewatch' : (first ? 'Play' : 'Continue')} Episode ${epNumber(episode.number)}',
              subtitle: source is Jellyfin
                  ? source!.name
                  : '${source!.name} · ${dub ? 'Dub' : 'Sub'}',
              onPressed: () =>
                  _playEpisode(_showEpisodes(list!, source), episode),
            ),
          // Holds the button's place while things load.
          null =>
            snap.connectionState == ConnectionState.done ||
                    sitesError != null || // nothing more is coming
                    saved.connectionState != ConnectionState.done
                ? const SizedBox.shrink()
                : SizedBox(
                    width: isTv ? 220 : double.infinity,
                    child: Skeleton(height: buttonHeight, radius: radiusMedium),
                  ),
        };
        if (widget.autoplay && !_autoplayed && action is PlayAction) {
          _autoplayed = true;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) action.onPressed();
          });
        }
        final present =
            action is PlayAction ||
            (action is SizedBox && action.child != null);
        return frame != null && present ? frame(action) : action;
      },
    ),
  );

  // Held to the button height: the control otherwise sits shorter than the buttons beside it.
  Widget get _audio => SizedBox(height: buttonHeight, child: _audioToggle);

  /// Whether to offer sub or dub: not on Jellyfin, whose files carry every audio track, chosen in the player.
  bool get _picksAudio => source is! Jellyfin;

  Widget get _audioToggle => SegmentedButton<bool>(
    segments: const [
      ButtonSegment(value: false, label: Text('Sub')),
      ButtonSegment(value: true, label: Text('Dub')),
    ],
    selected: {_dubPicked},
    showSelectedIcon: isTv,
    onSelectionChanged: (s) => setState(() => _dubPicked = s.first),
  );

  /// The site to watch on, as a menu button ("#1 Anikoto").
  Widget _sourceMenu() {
    if (sitesError != null) {
      return ErrorState(
        sitesError!,
        compact: true,
        inset: false, // always inside the header's own margin
        onRetry: () {
          setState(() => sitesError = null);
          _loadSites();
        },
      );
    }
    final all = sources;
    if (all == null) {
      return const Skeleton(width: 160, height: 48, radius: radiusMedium);
    }
    if (all.isEmpty) {
      return Text(
        "None of everythingmoe's top sites are supported yet",
        style: TextStyle(color: scheme.onSurfaceVariant),
      );
    }
    return FilledButton.tonalIcon(
      onPressed: () async {
        final picked = await pickOne(context, 'Watch on', {
          for (final (i, s) in all.indexed) s: '#${i + 1}  ${s.label}',
        }, source);
        if (picked != null && mounted) {
          Settings.preferredSource = picked.name;
          if (picked != source) _select(picked);
        }
      },
      icon: const Icon(Icons.dns_outlined, size: 18),
      label: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(
            child: Text(
              source == null
                  ? 'Pick a site'
                  : '#${all.indexOf(source!) + 1}  ${source!.label}',
            ),
          ),
          const Icon(Icons.arrow_drop_down_rounded),
        ],
      ),
    );
  }

  /// The show's page on AniList: its staff, characters, tags, reviews.
  Widget _anilistButton() => IconButton(
    tooltip: 'Open on AniList',
    icon: const Icon(Icons.open_in_new_rounded),
    onPressed: () => openLink(context, anilistPage(media)),
  );

  /// Play on the paired TV, download episodes, mark the season watched. (Fixing the site's match sits by the site
  /// picker.)
  Widget _moreMenu() => ValueListenableBuilder(
    valueListenable: TvRemote.connected,
    builder: (context, tvConnected, _) => FutureBuilder(
      future: episodes,
      builder: (context, snap) {
        final list = snap.data, site = source;
        final hasEpisodes = list != null && list.isNotEmpty;
        return MoreMenu(title: titleOf(media), [
          if (tvConnected && !isTv && show.onAniList)
            (
              icon: Icons.cast_rounded,
              label: 'Play on ${TvRemote.name ?? 'TV'}',
              onTap: _playOnTv,
              destructive: false,
            ),
          if (hasEpisodes && site != null)
            (
              icon: Icons.download_rounded,
              label: 'Download episodes…',
              onTap: () => _downloadSeason(site, list, _progress),
              destructive: false,
            ),
          // No picking files with a remote.
          if (hasEpisodes && !remoteOnly)
            (
              icon: Icons.folder_open_rounded,
              label: 'Play files I have…',
              onTap: () => _useFiles(list),
              destructive: false,
            ),
          if (hasEpisodes && Tracker.signedIn)
            (
              icon: Icons.done_all_rounded,
              label: 'Mark season watched',
              onTap: () => _markWatched(EpisodePlan.progressAfter(list)),
              destructive: false,
            ),
        ]);
      },
    ),
  );

  Future<void> _playOnTv() async {
    try {
      await TvRemote.play(media);
      if (!mounted) return;
      showSuccess(context, 'Playing on ${TvRemote.name ?? 'the TV'}');
    } catch (e) {
      if (mounted) showError(context, e);
    }
  }

  bool _newestFirst(WatchRecord? saved) => EpisodePlan.newestFirstFor(
    media,
    preferred: Settings.newestFirst,
    progress: _progress,
    watchedHere: saved != null,
    picked: newestFirstPicked,
  );

  Widget _orderButton(bool newestFirst) => TextButton.icon(
    onPressed: () => setState(() {
      Settings.newestFirst = newestFirstPicked = !newestFirst;
      page = 0; // the start of the new order, not the page holding up next
    }),
    icon: const Icon(Icons.swap_vert_rounded, size: 18),
    label: Text(newestFirst ? 'Newest first' : 'Oldest first'),
  );

  /// Phones, atop the Episodes tab: the site and audio the episodes come from (the fix for a wrong match sits with
  /// the episode order, see [_episodeControls]).
  Widget _episodeSource() => Padding(
    padding: EdgeInsets.fromLTRB(side, 16, side, 8),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: sitesError != null
                  ? const SizedBox.shrink()
                  : isDesktop
                  // One line of it all: the site, the fix for its match, and (at the end) the audio.
                  ? Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        _sourceMenu(),
                        if (source != null) _wrongShow(),
                      ],
                    )
                  : Align(
                      alignment: AlignmentDirectional.centerStart,
                      child: _sourceMenu(),
                    ),
            ),
            if (_picksAudio) ...[const SizedBox(width: 12), _audio],
          ],
        ),
        // Sites that failed to load say so across the whole width, not squeezed beside the audio.
        if (sitesError != null) ...[const SizedBox(height: 8), _sourceMenu()],
      ],
    ),
  );

  /// Next to the site picker on both layouts: the site found the wrong show, pick the right one.
  Widget _wrongShow() => TextButton.icon(
    onPressed: _fixMatch,
    icon: const Icon(Icons.swap_horiz_rounded, size: 18),
    label: const Text('Wrong show?'),
  );

  /// TV: all the genres, wrapping, where the D-pad reaches each.
  Widget _genres() => Wrap(
    spacing: 8,
    runSpacing: 8,
    children: [for (final genre in show.genres) _genre('$genre')],
  );

  Widget _genre(String genre) => ActionChip(
    label: Text(genre),
    tooltip: 'Browse $genre',
    onPressed: () => openSearch(context, SearchFilters(genres: {genre})),
  );

  Widget _about(String description) => Transform.translate(
    // Its padding, so the text starts where the rest of the page does.
    offset: const Offset(-8, 0),
    child: _AboutBox(description, open: _aboutOpen),
  );

  Widget _related() => Settings.groupSeasons
      ? SeasonGroupSection(media, key: ValueKey(media['id']))
      : FutureBuilder(
          future: relations,
          builder: (context, snap) {
            final found = snap.data ?? const <(String, Map)>[];
            if (found.isEmpty) return const SizedBox.shrink();
            return MediaRow(
              'Related',
              [for (final (_, m) in found) m],
              subtitles: [
                for (final (type, _) in found)
                  type == 'PREQUEL' ? 'Prequel' : 'Sequel',
              ],
            );
          },
        );

  /// The tabs lead the section (shows AniList knows get its social side); what the episodes come from (site,
  /// audio) sits inside the Episodes tab, as it's about them alone.
  Widget _tabBar(TextTheme text) => SliverToBoxAdapter(
    child: show.onAniList
        ? Padding(
            padding: const EdgeInsets.only(top: 16),
            child: DefaultTabController(
              length: 3,
              initialIndex: tab,
              child: TabBar(
                // Tabs sit at the start on a desktop, rather than stretched across the whole width.
                isScrollable: isDesktop,
                tabAlignment: isDesktop ? TabAlignment.start : null,
                onTap: (i) => setState(() {
                  tab = i;
                  picked.clear();
                }),
                tabs: const [
                  Tab(text: 'Episodes'),
                  Tab(text: 'Discussion'),
                  Tab(text: 'Friends'),
                ],
              ),
            ),
          )
        : Padding(
            padding: EdgeInsets.fromLTRB(side, 24, side, 0),
            child: Text('Episodes', style: text.titleLarge),
          ),
  );

  /// The new tab's content fades in.
  Widget _tabContent() => TweenAnimationBuilder<double>(
    key: ValueKey(tab),
    tween: Tween(begin: 0, end: 1),
    duration: motionMs(context, 200),
    curve: Curves.easeOut,
    builder: (context, opacity, sliver) =>
        SliverOpacity(opacity: opacity, sliver: sliver),
    child: switch (tab) {
      1 => DiscussionList(media, progress: _progress),
      2 => FriendsList(media),
      _ => SliverMainAxisGroup(
        slivers: [
          SliverToBoxAdapter(child: _episodeSource()),
          _episodeList(),
        ],
      ),
    },
  );

  @override
  Widget build(BuildContext context) =>
      isTv ? _tv() : (isDesktop ? _deskBuild() : _phone());

  /// For the desktop page, which lives in its own file and can't call [setState].
  void _set(VoidCallback change) => setState(change);

  /// A season's episodes as the layout lays them out: rows on phones, wide rows with a right click on desktop.
  Widget _episodes(List<Episode> list, Source? site) =>
      isDesktop ? _deskEpisodeSliver(list, site) : _episodeSliver(list, site);

  Widget _phone() {
    final text = Theme.of(context).textTheme;
    final total = show.episodes;
    final airing = airingLabel(media);
    final score = show.score;
    final description = plainText(show.description);
    final height = MediaQuery.sizeOf(context).height;
    return PopScope(
      canPop: !picked.active,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) picked.clear();
      },
      child: Scaffold(
        // Play sits in the thumb zone, always in reach while the episodes scroll.
        // Floats over the episodes, which fade out under it, like the navigation pill.
        extendBody: true,
        bottomNavigationBar: DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [scheme.surface.withValues(alpha: 0), scheme.surface],
              stops: const [0, .45],
            ),
          ),
          child: SafeArea(
            top: false,
            // As the navigation pill: a foldable's clock takes room up by the top, not down here.
            left: false,
            right: false,
            child: Padding(
              padding: EdgeInsets.fromLTRB(side, 28, side, 12),
              // A button, not a bar across an unfolded phone or a tablet.
              child: Center(
                heightFactor: 1,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 560),
                  child: picked.active ? _pickedActions() : _playAction(),
                ),
              ),
            ),
          ),
        ),
        body: CustomScrollView(
          slivers: [
            // Marquee: the cover as full-bleed key art, fading into the page under the title.
            SliverAppBar(
              automaticallyImplyLeading: !isTv,
              pinned: true,
              stretch: true,
              expandedHeight: height * .5,
              actions: [if (show.onAniList) _anilistButton(), _moreMenu()],
              flexibleSpace: FlexibleSpaceBar(
                stretchModes: const [StretchMode.zoomBackground],
                background: Stack(
                  fit: StackFit.expand,
                  children: [
                    KeyArt(media, alignment: const Alignment(0, -.4)),
                    DecoratedBox(decoration: keyArtFade),
                    // The back and ⋮ buttons stay readable over any art.
                    const HeaderScrim(),
                    Positioned(
                      left: side,
                      right: side,
                      bottom: 8,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            titleOf(media),
                            maxLines: 3,
                            overflow: TextOverflow.ellipsis,
                            style: text.headlineMedium?.copyWith(
                              fontSize: 32,
                              height: 1.05,
                              letterSpacing: -.6,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
            SliverPadding(
              padding: EdgeInsets.symmetric(horizontal: side),
              sliver: SliverList.list(
                children: [
                  const SizedBox(height: 8),
                  Text(
                    [
                      mediaMeta(media, genres: 0),
                      (media['status'] as String?)
                          ?.replaceAll('_', ' ')
                          .toLowerCase(),
                    ].whereType<String>().join(' · '),
                    style: text.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  if (score != null || airing != null) ...[
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      children: [
                        if (score != null) Pill.score(score),
                        if (airing != null)
                          Pill('Next $airing', icon: Icons.schedule_rounded),
                      ],
                    ),
                  ],
                  if (Tracker.signedIn) ...[
                    const SizedBox(height: 24),
                    _ListEntry(
                      progress: _progress,
                      total: total,
                      status: show.listStatus,
                      onTap: _editEntry,
                    ),
                  ],
                  if (description.isNotEmpty) ...[
                    const SizedBox(height: 16),
                    // Lines stay short enough to read where the page is wide.
                    Align(
                      alignment: Alignment.centerLeft,
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 720),
                        child: _about(description),
                      ),
                    ),
                  ],
                ],
              ),
            ),
            // One row that scrolls sideways, edge to edge, however many genres there are.
            if (show.genres.isNotEmpty)
              SliverToBoxAdapter(
                child: SizedBox(
                  height: 56,
                  child: ListView.separated(
                    scrollDirection: Axis.horizontal,
                    padding: EdgeInsets.fromLTRB(side, 12, side, 4),
                    itemCount: show.genres.length,
                    separatorBuilder: (_, _) => const SizedBox(width: 8),
                    itemBuilder: (context, i) => _genre('${show.genres[i]}'),
                  ),
                ),
              ),
            SliverToBoxAdapter(child: _related()),
            _tabBar(text),
            _tabContent(),
            // Clear of the floating play button.
            SliverToBoxAdapter(
              child: SizedBox(
                height: 112 + MediaQuery.viewPaddingOf(context).bottom,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// TV: the show's art at the top right under a cinematic scrim, its details and a row of actions (play first)
  /// on the left, then the episodes as a row of stills, related shows and genres.
  Widget _tv() {
    final text = Theme.of(context).textTheme;
    final size = MediaQuery.sizeOf(context);
    final total = show.episodes;
    final airing = airingLabel(media);
    final score = show.score;
    final description = plainText(show.description);
    return Scaffold(
      body: Stack(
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
                      stops: const [0, .4, .75],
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
                      stops: const [.4, 1],
                    ),
                  ),
                ),
              ],
            ),
          ),
          CustomScrollView(
            controller: scroll,
            clipBehavior: Clip.none,
            slivers: [
              SliverToBoxAdapter(
                // Back up to anything up here (from the episodes, say) brings the whole top back, not just the
                // button scrolled to the edge.
                child: Focus(
                  canRequestFocus: false,
                  skipTraversal: true,
                  onFocusChange: (inside) {
                    if (inside && scroll.hasClients && scroll.offset > 0) {
                      scroll.animateTo(
                        0,
                        duration: motionMs(context, 300),
                        curve: Curves.easeOutCubic,
                      );
                    }
                  },
                  child: ConstrainedBox(
                    constraints: BoxConstraints(minHeight: size.height * .62),
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(
                        tvMargin,
                        24,
                        tvMargin,
                        0,
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisAlignment: MainAxisAlignment.end,
                        children: [
                          SizedBox(
                            width: size.width * .5,
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  titleOf(media),
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: text.headlineLarge?.copyWith(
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
                                      Pill(
                                        'Next $airing',
                                        icon: Icons.schedule_rounded,
                                      ),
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
                                  const SizedBox(height: 12),
                                  _about(description),
                                ],
                              ],
                            ),
                          ),
                          const SizedBox(height: 24),
                          // Keep episode order beside Play for remote navigation.
                          TvRow(
                            child: Wrap(
                              spacing: 12,
                              runSpacing: 12,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [
                                _playAction(),
                                FutureBuilder(
                                  future: record,
                                  builder: (context, saved) =>
                                      _orderButton(_newestFirst(saved.data)),
                                ),
                                if (_picksAudio) _audio,
                                _sourceMenu(),
                                if (Tracker.signedIn)
                                  FilledButton.tonalIcon(
                                    onPressed: _editEntry,
                                    icon: Icon(
                                      !show.inList
                                          ? Icons.bookmark_add_outlined
                                          : Icons.bookmark_rounded,
                                    ),
                                    label: Text(
                                      '${ListStatus.labels[show.listStatus] ?? 'Add to list'} · $_progress/${total ?? '?'}',
                                    ),
                                  ),
                                _moreMenu(),
                              ],
                            ),
                          ),
                          const SizedBox(height: 8),
                          TvRow(
                            child: Wrap(
                              spacing: 12,
                              runSpacing: 12,
                              children: [if (source != null) _wrongShow()],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              _episodeList(),
              SliverToBoxAdapter(child: _related()),
              if (show.genres.isNotEmpty)
                SliverToBoxAdapter(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(
                      tvMargin,
                      24,
                      tvMargin,
                      24,
                    ),
                    child: _genres(),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }

  // ───────────────────────────── Episodes ─────────────────────────────

  Widget _episodeList() {
    final current = source;
    if (episodes == null || current == null) {
      return (sitesError != null ? _offlineList() : null) ??
          const SliverToBoxAdapter();
    }
    return FutureBuilder(
      future: episodes,
      builder: (context, snap) {
        if (snap.connectionState != ConnectionState.done) {
          return SliverToBoxAdapter(child: _EpisodesSkeleton());
        }
        if (snap.hasError) {
          return _offlineList() ??
              SliverToBoxAdapter(
                child: ErrorState(
                  snap.error!,
                  compact: true,
                  onRetry: () => _select(current),
                ),
              );
        }
        final list = snap.data!;
        if (list.isEmpty) {
          return SliverToBoxAdapter(
            child: EmptyState(
              compact: true,
              icon: Icons.search_off_rounded,
              title: current is Jellyfin
                  ? 'Not in your Jellyfin library'
                  : 'Not found on ${current.name}',
              message: current is Jellyfin
                  ? 'Your server may have it under another name: pick it manually${Settings.jellyseerrCookie.isEmpty ? '' : ', or request it on Jellyseerr'}.'
                  : 'The site may list it under another name. Pick it manually or try another site.',
              action: Wrap(
                spacing: 12,
                runSpacing: 12,
                alignment: WrapAlignment.center,
                children: [
                  // Not on the user's own server: it can be asked for there instead.
                  if (current is Jellyfin &&
                      Settings.jellyseerrCookie.isNotEmpty)
                    FilledButton.tonalIcon(
                      autofocus: isTv,
                      onPressed: () => requestOnJellyseerr(context, media),
                      icon: const Icon(Icons.playlist_add_rounded),
                      label: const Text('Request on Jellyseerr'),
                    ),
                  FilledButton.tonalIcon(
                    onPressed: _fixMatch,
                    icon: const Icon(Icons.manage_search_rounded),
                    label: const Text('Find it manually'),
                  ),
                ],
              ),
            ),
          );
        }
        return _episodes(list, current);
      },
    );
  }

  /// Downloaded episodes, shown when the site can't be reached.
  Widget? _offlineList() {
    final downloaded = [
      for (final d in Downloads.instance.forMedia(media)) d.episode,
    ];
    if (downloaded.isEmpty) return null;
    return SliverMainAxisGroup(
      slivers: [
        SliverToBoxAdapter(
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: side, vertical: 8),
            child: Row(
              children: [
                Icon(Icons.cloud_off_rounded, color: scheme.onSurfaceVariant),
                const SizedBox(width: 12),
                const Expanded(
                  child: Text(
                    "Can't reach the site, only downloaded episodes play",
                  ),
                ),
              ],
            ),
          ),
        ),
        FutureBuilder(
          future: cachedSeason,
          builder: (context, snap) => _episodes(snap.data ?? downloaded, null),
        ),
      ],
    );
  }

  /// [site] is null offline, when only downloaded episodes play. Shown [_pageSize] at a time; the player always
  /// gets them in order.
  Widget _episodeSliver(List<Episode> list, Source? site) {
    final eps = _showEpisodes(list, site);
    return FutureBuilder(
      future: record,
      builder: (context, saved) {
        final newestFirst = _newestFirst(saved.data);
        final plan = EpisodePlan(
          list,
          progress: _progress,
          skip: _skipped,
          record: saved.data,
          newestFirst: newestFirst,
          page: page,
          pageSize: _pageSize,
        );
        final shown = plan.shown;
        final rows = _visibleEpisodeRows(shown);
        Widget tile(BuildContext _, int i) => _collapsedFiller(rows[i])
            ? _fillerRun(rows[i])
            : _episode(rows[i].single, plan, eps);
        return SliverMainAxisGroup(
          slivers: [
            if (isTv)
              const SliverToBoxAdapter(child: SectionHeader('Episodes')),
            SliverToBoxAdapter(
              child: _episodeControls(
                list,
                plan,
                // Phones: beside the order, rather than a row of its own under the site.
                wrongShow: !isTv && !isDesktop && source != null
                    ? _wrongShow()
                    : null,
              ),
            ),
            if (isTv)
              SliverToBoxAdapter(
                child: ScrollAnchor(
                  alignment: .5,
                  child: _EpisodeRow(
                    key: ValueKey((plan.page, newestFirst, dub)),
                    count: shown.length,
                    // Once the order is switched by hand, the row starts at its first episode.
                    start: plan.upNext == null || newestFirstPicked != null
                        ? 0
                        : shown.indexOf(plan.upNext!),
                    itemBuilder: tile,
                  ),
                ),
              )
            else
              SliverList.builder(itemCount: rows.length, itemBuilder: tile),
          ],
        );
      },
    );
  }

  /// The long-press tip until it's used or dismissed, the order, and pages for long shows. With [wrongShow] beside
  /// the order, the pages get a line of their own.
  Widget _episodeControls(
    List<Episode> list,
    EpisodePlan plan, {
    Widget? extra,
    Widget? wrongShow,
  }) {
    final pages = plan.pages;
    final hasFiller = list.any((e) => filler.containsKey(e.number));
    final pageChips = SizedBox(
      height: 40,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: EdgeInsets.only(right: side),
        itemCount: pages.length,
        separatorBuilder: (_, _) => const SizedBox(width: 8),
        itemBuilder: (context, i) => ChoiceChip(
          label: Text(
            '${epNumber(pages[i].first.number)}–${epNumber(pages[i].last.number)}',
          ),
          selected: i == plan.page,
          materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
          onSelected: (_) => setState(() => page = i),
        ),
      ),
    );
    return Padding(
      padding: EdgeInsets.fromLTRB(side - 8, 0, 0, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (hasFiller)
            Padding(
              padding: EdgeInsets.only(left: 8, right: side, bottom: 8),
              child: SwitchListTile.adaptive(
                contentPadding: EdgeInsets.zero,
                title: const Text('Skip filler'),
                subtitle: const Text(
                  'Up next passes over filler. Mixed episodes stay in the story. '
                  'You can still play any episode. Labels by Anime Filler List.',
                ),
                value: Settings.skipFiller,
                onChanged: (value) =>
                    setState(() => Settings.skipFiller = value),
              ),
            ),
          if (!isTv && hasFiller)
            Padding(
              padding: const EdgeInsets.only(left: 8, bottom: 8),
              child: TextButton.icon(
                icon: const Icon(Icons.filter_list_rounded, size: 18),
                label: Text('Filler view: $_fillerView'),
                onPressed: () async {
                  final view = await pickOne(context, 'Filler view', {
                    for (final value in [
                      'Show all',
                      'Group filler',
                      'Hide skipped filler',
                    ])
                      value: value,
                  }, _fillerView);
                  if (view != null && mounted) {
                    setState(() {
                      _fillerView = view;
                      _revealedFiller.clear();
                    });
                  }
                },
              ),
            ),
          if (_revealedFiller.isNotEmpty)
            TextButton.icon(
              onPressed: () => setState(_revealedFiller.clear),
              icon: const Icon(Icons.unfold_less_rounded),
              label: const Text('Collapse filler'),
            ),
          if (!Settings.episodeTipSeen && list.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(left: 8),
              child: Row(
                children: [
                  Icon(
                    Icons.touch_app_outlined,
                    size: 18,
                    color: scheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      isTv
                          ? 'Hold OK on an episode to mark it watched or manage its download'
                          : isDesktop
                          ? 'Right-click an episode for more, or $shortcutKey+click to select several'
                          : 'Long-press episodes to select them: download, delete or mark watched',
                      style: Theme.of(context).textTheme.bodySmall
                          ?.copyWith(color: scheme.onSurfaceVariant),
                    ),
                  ),
                  // On TV a close button there is one more stop for the D-pad; it shows the once instead.
                  if (isTv)
                    Builder(
                      builder: (_) {
                        Settings.episodeTipSeen = true;
                        return const SizedBox.shrink();
                      },
                    )
                  else
                    IconButton(
                      tooltip: 'Got it',
                      icon: const Icon(Icons.close_rounded, size: 18),
                      onPressed: () =>
                          setState(() => Settings.episodeTipSeen = true),
                    ),
                ],
              ),
            ),
          if (wrongShow != null)
            Wrap(
              spacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (list.length > 1) _orderButton(plan.newestFirst),
                wrongShow,
              ],
            )
          else if (list.length > 1)
            Row(
              children: [
                // TV has it in the action row, with everything else the D-pad walks along.
                if (!isTv && list.length > 1) _orderButton(plan.newestFirst),
                ?extra,
                ?wrongShow,
                if (pages.length > 1 && wrongShow == null)
                  Expanded(child: pageChips),
              ],
            ),
          if (pages.length > 1 && wrongShow != null) pageChips,
        ],
      ),
    );
  }

  Widget _episode(Episode episode, EpisodePlan plan, ShowEpisodes eps) {
    final site = eps.site;
    final watched = plan.watched(episode);
    final saved = eps.canPlay(episode);
    // Phones pick several to act on at once; TV keeps one episode's actions sheet.
    final picking = picked.active && !isTv;
    Widget tile(bool? selected) => _EpisodeTile(
      episode,
      kind: filler[episode.number],
      watched: watched,
      upNext: episode == plan.upNext,
      resumedPart: plan.resumedPart(episode),
      selected: selected,
      onDiscuss: isTv || picking || !show.onAniList
          ? null
          : () => openEpisodeDiscussion(
              context,
              media,
              episode.number,
              progress: _progress,
            ),
      onLongPress: isTv
          ? () => _episodeSheet(episode, eps, watched: watched)
          : () => _togglePick(episode),
      trailing: picking
          ? null
          : site == null
          ? saved
                ? Padding(
                    padding: const EdgeInsets.all(12),
                    child: Icon(
                      Icons.download_done_rounded,
                      color: scheme.onSurfaceVariant,
                    ),
                  )
                : null
          : _DownloadButton(
              media: media,
              source: site,
              episode: episode,
              season: eps.episodes,
              dub: dub,
            ),
      onTap: () {
        if (picking) return _togglePick(episode);
        _playEpisode(eps, episode);
      },
    );
    return _PickedRow(
      picked: picked,
      episode: episode,
      picking: picking,
      builder: tile,
    );
  }
}

/// The synopsis, a few lines until tapped; focusable so a remote can open it too.
/// Its outline is drawn around the text as laid out, so it grows with it (an ink highlight kept the size it
/// had before the text expanded).
class _AboutBox extends StatefulWidget {
  const _AboutBox(this.description, {required this.open});

  final String description;
  final ValueNotifier<bool> open;

  @override
  State<_AboutBox> createState() => _AboutBoxState();
}

class _AboutBoxState extends State<_AboutBox> {
  bool focused = false;

  @override
  Widget build(BuildContext context) => InkWell(
    borderRadius: BorderRadius.circular(radiusLarge),
    focusColor: Colors.transparent,
    onFocusChange: (v) => setState(() => focused = v),
    onTap: () => widget.open.value = !widget.open.value,
    child: DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(radiusLarge),
        color: focused
            ? scheme.onSurface.withValues(alpha: .08)
            : Colors.transparent,
        border: Border.all(
          color: focused ? scheme.onSurface : Colors.transparent,
          width: 2,
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.all(8),
        child: ValueListenableBuilder(
          valueListenable: widget.open,
          builder: (context, open, _) => Text(
            widget.description,
            maxLines: open ? null : 3,
            overflow: open ? null : TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.bodyMedium
                ?.copyWith(color: scheme.onSurfaceVariant, height: 1.5),
          ),
        ),
      ),
    ),
  );
}

/// An episode row that hears picks itself: a pick redraws only the rows whose state it changed, not the page or the
/// other rows. The same widget whether picking or not, so entering or leaving selection updates each row in place
/// instead of tearing it down.
class _PickedRow extends StatefulWidget {
  const _PickedRow({
    required this.picked,
    required this.episode,
    required this.picking,
    required this.builder,
  });

  final Selection<num, Episode> picked;
  final Episode episode;

  /// Whether the page is picking; [builder] gets null for "picked" when it isn't.
  final bool picking;
  final Widget Function(bool? picked) builder;

  @override
  State<_PickedRow> createState() => _PickedRowState();
}

class _PickedRowState extends State<_PickedRow> {
  late bool _has = widget.picked.has(widget.episode);

  @override
  void initState() {
    super.initState();
    widget.picked.addListener(_changed);
  }

  @override
  void didUpdateWidget(_PickedRow old) {
    super.didUpdateWidget(old);
    if (old.picked != widget.picked) {
      old.picked.removeListener(_changed);
      widget.picked.addListener(_changed);
    }
    _has = widget.picked.has(widget.episode);
  }

  void _changed() {
    final has = widget.picked.has(widget.episode);
    if (has != _has) setState(() => _has = has);
  }

  @override
  void dispose() {
    widget.picked.removeListener(_changed);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      widget.builder(widget.picking ? _has : null);
}

/// Your AniList entry for the show: status and episodes watched, with a bar; tap to edit.
class _ListEntry extends StatelessWidget {
  const _ListEntry({
    required this.progress,
    required this.total,
    required this.status,
    required this.onTap,
  });

  final int progress;
  final int? total;
  final String? status;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final total = this.total;
    final text = Theme.of(context).textTheme;
    return Card.filled(
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      // The 16dp inset leaves room for a visibly rounded content-card corner.
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(contentPanelRadius),
      ),
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 12, 16),
          child: Column(
            children: [
              Row(
                children: [
                  Icon(
                    status == null
                        ? Icons.bookmark_add_outlined
                        : Icons.bookmark_rounded,
                    size: 20,
                    color: scheme.primary,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      ListStatus.labels[status] ?? 'Add to your list',
                      style: text.titleSmall,
                    ),
                  ),
                  Text('$progress / ${total ?? '?'}', style: text.titleSmall),
                  const SizedBox(width: 8),
                  Icon(
                    Icons.edit_outlined,
                    size: 18,
                    color: scheme.onSurfaceVariant,
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Container(
                height: progressBarHeight,
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(progressBarHeight / 2),
                ),
                alignment: Alignment.centerLeft,
                // Grows to the progress on open and to each new value after.
                child: TweenAnimationBuilder<double>(
                  tween: Tween(begin: 0, end: watchedShare(progress, total)),
                  duration: motionMs(context, 400),
                  curve: Curves.easeOutCubic,
                  builder: (context, value, child) =>
                      FractionallySizedBox(widthFactor: value, child: child),
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: scheme.primary,
                      borderRadius: BorderRadius.circular(
                        progressBarHeight / 2,
                      ),
                      boxShadow: accentGlow(.8, 8),
                    ),
                    child: const SizedBox(height: progressBarHeight),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Edits the list entry: status, episodes watched, or removal.
class _EntrySheet extends StatefulWidget {
  const _EntrySheet({
    required this.status,
    required this.progress,
    required this.total,
    required this.inList,
  });

  final String? status;
  final int progress;
  final int? total;
  final bool inList;

  @override
  State<_EntrySheet> createState() => _EntrySheetState();
}

class _EntrySheetState extends State<_EntrySheet> {
  late final draft = EntryDraft(
    status: widget.status,
    progress: widget.progress,
    total: widget.total,
  );

  void _done({bool remove = false}) => Navigator.pop(context, (
    status: draft.status,
    progress: draft.progress,
    remove: remove,
  ));

  @override
  Widget build(BuildContext context) {
    final total = draft.total, progress = draft.progress;
    final text = Theme.of(context).textTheme;
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(24, 0, 24, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              widget.inList ? 'Update your list' : 'Add to your list',
              style: text.titleLarge,
            ),
            const SizedBox(height: 16),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final MapEntry(:key, :value) in ListStatus.labels.entries)
                  ChoiceChip(
                    label: Text(value),
                    selected: draft.status == key,
                    onSelected: (_) => setState(() => draft.setStatus(key)),
                  ),
              ],
            ),
            const SizedBox(height: 24),
            Row(
              children: [
                Expanded(
                  child: Text('Episodes watched', style: text.titleSmall),
                ),
                IconButton.filledTonal(
                  tooltip: 'One fewer',
                  icon: const Icon(Icons.remove_rounded),
                  onPressed: progress > 0
                      ? () => setState(() => draft.setProgress(progress - 1))
                      : null,
                ),
                SizedBox(
                  width: 84,
                  child: Text(
                    '$progress${total == null ? '' : ' / $total'}',
                    textAlign: TextAlign.center,
                    style: text.titleMedium,
                  ),
                ),
                IconButton.filledTonal(
                  tooltip: 'One more',
                  icon: const Icon(Icons.add_rounded),
                  onPressed: draft.canAdvance
                      ? () => setState(() => draft.setProgress(progress + 1))
                      : null,
                ),
              ],
            ),
            const SizedBox(height: 24),
            Row(
              children: [
                if (widget.inList)
                  TextButton.icon(
                    onPressed: () => _done(remove: true),
                    icon: const Icon(Icons.delete_outline_rounded),
                    label: const Text('Remove'),
                    style: TextButton.styleFrom(
                      foregroundColor: scheme.error,
                      iconColor: scheme.error,
                    ),
                  ),
                const Spacer(),
                FilledButton(
                  autofocus: isTv,
                  onPressed: _done,
                  child: Text(widget.inList ? 'Save' : 'Add to list'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// Search the selected site and pick the right show when the automatic match is wrong or missing.
class _MatchSheet extends StatefulWidget {
  const _MatchSheet({required this.listing, required this.query});

  final SiteListing listing;
  final String query;

  @override
  State<_MatchSheet> createState() => _MatchSheetState();
}

class _MatchSheetState extends State<_MatchSheet> {
  late final controller = TextEditingController(text: widget.query);
  late Future<List<SearchResult>> results = _run();

  Future<List<SearchResult>> _run() =>
      widget.listing.search(controller.text.trim());

  void _retry() => setState(() => results = _run());

  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Padding(
    padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
    child: SizedBox(
      height: MediaQuery.sizeOf(context).height * (isTv ? .75 : .85),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          sheetTitle(
            context,
            'Pick the show on ${widget.listing.source.name}',
            subtitle: 'Your choice is remembered for this show.',
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
            child: TextField(
              controller: controller,
              textInputAction: TextInputAction.search,
              onSubmitted: (_) => _retry(),
              decoration: InputDecoration(
                hintText: 'Search ${widget.listing.source.name}',
                prefixIcon: const Icon(Icons.search_rounded),
                suffixIcon: IconButton(
                  tooltip: 'Search',
                  icon: const Icon(Icons.arrow_forward_rounded),
                  onPressed: _retry,
                ),
              ),
            ),
          ),
          Expanded(
            child: FutureBuilder(
              future: results,
              builder: (context, snap) {
                if (snap.connectionState != ConnectionState.done) {
                  return const Center(child: CircularProgressIndicator());
                }
                if (snap.hasError) {
                  return ErrorState(snap.error!, onRetry: _retry);
                }
                if (snap.data!.isEmpty) {
                  return const EmptyState(
                    compact: true,
                    icon: Icons.search_off_rounded,
                    title: 'No shows found',
                    message: 'Try a shorter or alternative title',
                  );
                }
                return ListView.builder(
                  itemCount: snap.data!.length,
                  itemBuilder: (context, i) {
                    final result = snap.data![i];
                    return ListTile(
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 24,
                        vertical: 4,
                      ),
                      leading: ClipRRect(
                        borderRadius: BorderRadius.circular(radiusMedium),
                        child: SizedBox(
                          width: 44,
                          height: 62,
                          child: Artwork(result.image),
                        ),
                      ),
                      title: Text(
                        result.title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: result.info == null || result.info!.isEmpty
                          ? null
                          : Text(result.info!),
                      onTap: () => Navigator.pop(context, result),
                    );
                  },
                );
              },
            ),
          ),
        ],
      ),
    ),
  );
}

class _EpisodesSkeleton extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    if (isTv) {
      return RepaintBoundary(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(tvMargin, 8, 0, 24),
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            physics: const NeverScrollableScrollPhysics(),
            child: Row(
              children: [
                for (var i = 0; i < 4; i++)
                  Padding(
                    padding: EdgeInsets.only(right: gutter),
                    child: const Skeleton(
                      width: _EpisodeRow.width,
                      height: _EpisodeRow.width * 9 / 16,
                    ),
                  ),
              ],
            ),
          ),
        ),
      );
    }
    return RepaintBoundary(
      child: Column(
        children: [
          for (var i = 0; i < 5; i++)
            Padding(
              padding: EdgeInsets.symmetric(horizontal: side, vertical: 8),
              child: const Row(
                children: [
                  Skeleton(width: 128, height: 72),
                  SizedBox(width: 16),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Skeleton(height: 14, width: 110, radius: radiusSmall),
                        SizedBox(height: 8),
                        Skeleton(height: 12, radius: radiusSmall),
                      ],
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

/// An episode: a still (dimmed once watched, with the resume point along its bottom edge), its number, title and
/// synopsis. A list row on phones, a card in a row of stills on TV.
class _EpisodeTile extends StatelessWidget {
  const _EpisodeTile(
    this.episode, {
    this.kind,
    required this.watched,
    required this.onTap,
    this.upNext = false,
    this.resumedPart,
    this.onLongPress,
    this.trailing,
    this.selected,
    this.onDiscuss,
  });

  /// Opens the episode's AniList discussion, from a button by its name.
  final VoidCallback? onDiscuss;

  final Episode episode;
  final bool watched, upNext;

  /// Filler or mixed, by Anime Filler List; null for canon (or not known).
  final EpisodeKind? kind;

  /// Picking several: whether this one is picked; null when not picking.
  final bool? selected;

  /// How far into this episode the saved resume point is, 0–1.
  final double? resumedPart;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final Widget? trailing;

  String? get _badge => !upNext
      ? null
      : resumedPart != null
      ? 'Resume'
      : 'Up next';

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final title = Wrap(
      spacing: 8,
      runSpacing: 2,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Text(
          'Episode ${epNumber(episode.number)}',
          style: text.titleSmall?.copyWith(
            color: watched ? scheme.onSurfaceVariant : scheme.onSurface,
          ),
        ),
        if (_badge case final badge?)
          Text(badge, style: text.labelSmall?.copyWith(color: scheme.primary)),
      ],
    );
    final name = episode.title;
    if (isTv) {
      return SizedBox(
        width: _EpisodeRow.width,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            FocusCard(
              onTap: onTap,
              onLongPress: onLongPress,
              semanticLabel: 'Episode ${epNumber(episode.number)}',
              child: AspectRatio(
                aspectRatio: 16 / 9,
                child: _still(context, Colors.transparent),
              ),
            ),
            const SizedBox(height: 8),
            title,
            if (name != null)
              Text(
                name,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
              ),
          ],
        ),
      );
    }
    final overview = episode.overview;
    final picked = selected;
    final tint = picked == true
        ? scheme.primary.withValues(alpha: .12) // the picked posters' tint
        : Colors.transparent;
    return Material(
      color: tint,
      child: InkWell(
        onTap: onTap,
        onLongPress: onLongPress == null
            ? null
            : () {
                HapticFeedback.mediumImpact();
                onLongPress!();
              },
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            side,
            8,
            trailing == null && picked == null && onDiscuss == null ? side : 4,
            8,
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                width: 128,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(radiusMedium),
                  child: AspectRatio(
                    aspectRatio: 16 / 9,
                    child: _still(context, tint),
                  ),
                ),
              ),
              const SizedBox(width: 16),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    title,
                    if (name != null)
                      Text(
                        name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: text.bodyMedium?.copyWith(
                          color: watched
                              ? scheme.onSurfaceVariant.withValues(alpha: .7)
                              : scheme.onSurfaceVariant,
                        ),
                      ),
                    if (overview != null)
                      Text(
                        overview,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: text.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant.withValues(alpha: .7),
                        ),
                      ),
                  ],
                ),
              ),
              if (picked != null)
                Padding(
                  padding: const EdgeInsets.all(12),
                  child: Icon(
                    picked
                        ? Icons.check_circle_rounded
                        : Icons.radio_button_unchecked_rounded,
                    color: picked ? scheme.primary : scheme.onSurfaceVariant,
                  ),
                )
              else
                // Its discussion beside its download, both full-size targets.
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (onDiscuss != null)
                      IconButton(
                        tooltip: 'Episode discussion',
                        onPressed: onDiscuss,
                        color: scheme.onSurfaceVariant,
                        icon: const Icon(Icons.forum_outlined),
                      ),
                    ?trailing,
                  ],
                ),
            ],
          ),
        ),
      ),
    );
  }

  /// The still on a row tinted [behind] over the page.
  Widget _still(BuildContext context, Color behind) {
    final part = resumedPart;
    return Stack(
      fit: StackFit.expand,
      children: [
        // Dimmed to 40% by the row's own colour over it: an Opacity costs a layer for each watched row on screen.
        // With nothing behind (TV, over the backdrop) there's no colour to match, so it fades for real.
        Opacity(
          opacity: watched && behind == Colors.transparent ? .4 : 1,
          child: DecoratedBox(
            position: DecorationPosition.foreground,
            decoration: BoxDecoration(
              color: watched && behind != Colors.transparent
                  ? Color.alphaBlend(
                      behind,
                      scheme.surface,
                    ).withValues(alpha: .6)
                  : null,
            ),
            child: Artwork(
              episode.thumbnail,
              placeholder: Center(
                child: Text(
                  epNumber(episode.number),
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w600,
                    color: scheme.onSurfaceVariant.withValues(alpha: .5),
                  ),
                ),
              ),
            ),
          ),
        ),
        if (kind case final kind?)
          Positioned.fill(
            child: IgnorePointer(
              child: Banner(
                message: kind.label.toUpperCase(),
                location: BannerLocation.topStart,
                color: kind == EpisodeKind.filler
                    ? scheme.tertiaryContainer
                    : scheme.secondaryContainer,
                textStyle: TextStyle(
                  fontFamily: Theme.of(context)
                      .textTheme
                      .labelSmall
                      ?.fontFamily,
                  color: kind == EpisodeKind.filler
                      ? scheme.onTertiaryContainer
                      : scheme.onSecondaryContainer,
                  fontSize: 10,
                  fontWeight: FontWeight.w700,
                  letterSpacing: .4,
                ),
                child: Semantics(
                  label: kind == EpisodeKind.filler
                      ? 'Filler episode'
                      : 'Mixed canon and filler episode',
                  child: const SizedBox.expand(),
                ),
              ),
            ),
          ),
        if (upNext)
          DecoratedBox(
            decoration: BoxDecoration(
              border: Border.all(color: scheme.primary, width: 2),
              borderRadius: BorderRadius.circular(
                isTv ? radiusLarge : radiusMedium,
              ),
            ),
          ),
        // Pops in when an episode is marked watched.
        Positioned(
          top: 8,
          right: 8,
          child: AnimatedSwitcher(
            duration: motionMs(context, 280),
            switchInCurve: Curves.easeOutCubic,
            transitionBuilder: (child, animation) =>
                ScaleTransition(scale: animation, child: child),
            child: !watched
                ? const SizedBox.shrink()
                : DecoratedBox(
                    decoration: BoxDecoration(
                      color: scheme.primary,
                      shape: BoxShape.circle,
                    ),
                    child: Padding(
                      padding: const EdgeInsets.all(2),
                      child: Icon(
                        Icons.check_rounded,
                        size: 16,
                        color: scheme.onPrimary,
                      ),
                    ),
                  ),
          ),
        ),
        if (part != null && !watched)
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: LinearProgressIndicator(
              value: part,
              minHeight: 3,
              backgroundColor: Colors.black54,
            ),
          ),
      ],
    );
  }
}

/// TV: a page of episodes as a row of 16:9 stills, opening scrolled to [start] (the one up next).
class _EpisodeRow extends StatefulWidget {
  const _EpisodeRow({
    super.key,
    required this.count,
    required this.start,
    required this.itemBuilder,
  });

  static const width = 240.0;

  final int count, start;
  final IndexedWidgetBuilder itemBuilder;

  @override
  State<_EpisodeRow> createState() => _EpisodeRowState();
}

class _EpisodeRowState extends State<_EpisodeRow> {
  late final controller = ScrollController(
    initialScrollOffset:
        widget.start.clamp(0, widget.count) * (_EpisodeRow.width + gutter),
  );

  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => TvRow(
    child: SizedBox(
      height: _EpisodeRow.width * 9 / 16 + 88,
      child: ListView.builder(
        controller: controller,
        scrollDirection: Axis.horizontal,
        // Clipped to the row, with room at the top for a focused still to grow. The last one has its gutter after
        // it, as they all do.
        padding: EdgeInsets.fromLTRB(tvMargin, 12, tvMargin - gutter, 0),
        itemCount: widget.count,
        itemExtent: _EpisodeRow.width + gutter,
        itemBuilder: (context, i) => Align(
          alignment: Alignment.topLeft,
          child: widget.itemBuilder(context, i),
        ),
      ),
    ),
  );
}

// ───────────────────────────── Downloads ─────────────────────────────

class _DownloadButton extends StatelessWidget {
  const _DownloadButton({
    required this.media,
    required this.source,
    required this.episode,
    required this.season,
    required this.dub,
  });

  final Map media;
  final Source source;
  final Episode episode;
  final List<Episode> season;
  final bool dub;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Downloads.instance,
    builder: (context, _) {
      final d = Downloads.instance.entry(media, episode.number, dub);
      return switch (d?.status) {
        null => IconButton(
          tooltip: 'Download',
          icon: Icon(Icons.download_rounded, color: scheme.onSurfaceVariant),
          onPressed: () => Downloads.instance.enqueue(
            media,
            source.name,
            [episode],
            dub: dub,
            season: season,
          ),
        ),
        DownloadStatus.queued => IconButton(
          tooltip: 'Queued · tap to cancel',
          icon: Icon(Icons.schedule_rounded, color: scheme.onSurfaceVariant),
          onPressed: () => Downloads.instance.remove(d!),
        ),
        // A progress tick redraws this episode's button, not every episode's.
        DownloadStatus.downloading => ListenableBuilder(
          listenable: d!.ticks,
          builder: (context, _) => IconButton(
            tooltip: '${(d.progress * 100).round()}% · tap to cancel',
            onPressed: () => Downloads.instance.remove(d),
            icon: SizedBox.square(
              dimension: 24,
              child: Stack(
                alignment: Alignment.center,
                children: [
                  CircularProgressIndicator(
                    value: d.progress == 0 ? null : d.progress,
                    strokeWidth: 2.5,
                  ),
                  const Icon(Icons.stop_rounded, size: 14),
                ],
              ),
            ),
          ),
        ),
        DownloadStatus.done => IconButton(
          // Only files left where they are (desktop) are kept; copied-in ones are deleted.
          tooltip: d!.file != null
              ? 'Plays from your file · tap to stop'
              : 'Downloaded · tap to delete',
          icon: Icon(Icons.download_done_rounded, color: scheme.primary),
          onPressed: () => confirmDeleteDownload(context, d),
        ),
        DownloadStatus.failed => IconButton(
          tooltip: d!.error ?? 'Download failed',
          icon: Icon(Icons.error_outline_rounded, color: scheme.error),
          onPressed: () {
            Downloads.instance.enqueue(
              media,
              source.name,
              [episode],
              dub: dub,
              season: season,
            );
          },
        ),
      };
    },
  );
}

/// Picks which episodes to download, so a long show isn't queued whole. Starts at the first unwatched one.
class _DownloadRangeDialog extends StatefulWidget {
  const _DownloadRangeDialog(
    this.episodes, {
    required this.progress,
    required this.audio,
  });

  final List<Episode> episodes;
  final int progress;

  /// "dub " or "sub ", or nothing where the audio is picked in the player.
  final String audio;

  @override
  State<_DownloadRangeDialog> createState() => _DownloadRangeDialogState();
}

class _DownloadRangeDialogState extends State<_DownloadRangeDialog> {
  late final sorted = [...widget.episodes]
    ..sort((a, b) => a.number.compareTo(b.number));
  late final from = TextEditingController(
    text: epNumber(EpisodePlan.rangeStart(sorted, widget.progress).number),
  );
  late final to = TextEditingController(text: epNumber(sorted.last.number));

  List<Episode> get picked => EpisodePlan.rangeOf(sorted, from.text, to.text);

  @override
  void dispose() {
    from.dispose();
    to.dispose();
    super.dispose();
  }

  Widget _field(TextEditingController controller, String label) => Expanded(
    child: TextField(
      controller: controller,
      keyboardType: const TextInputType.numberWithOptions(decimal: true),
      decoration: InputDecoration(
        labelText: label,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(nested(4)),
          borderSide: BorderSide(color: hairline),
        ),
        filled: false,
      ),
      onChanged: (_) => setState(() {}),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final count = picked.length;
    return PanelDialog(
      title: const Text('Download episodes'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              _field(from, 'From'),
              const SizedBox(width: 16),
              _field(to, 'To'),
            ],
          ),
          const SizedBox(height: 16),
          Text(
            '$count ${widget.audio}${count == 1 ? 'episode' : 'episodes'} · '
            '${epNumber(sorted.first.number)}–${epNumber(sorted.last.number)} available',
            style: TextStyle(color: scheme.onSurfaceVariant),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: count == 0 ? null : () => Navigator.pop(context, picked),
          child: const Text('Download'),
        ),
      ],
    );
  }
}

Future<void> confirmDeleteDownload(BuildContext context, Download d) =>
    confirmDeleteDownloads(context, [d]);

/// Asks, then deletes [downloads] (one episode, a pick, or a show named by [show]); true when they were deleted.
Future<bool> confirmDeleteDownloads(
  BuildContext context,
  List<Download> downloads, {
  String? show,
}) async {
  final one = downloads.length == 1;
  // The user's own files aren't deleted, only no longer played here.
  final kept = downloads.where((d) => d.file != null).length;
  final freed = formatBytes(
    downloads.fold(0, (n, d) => d.file == null ? n + d.bytes : n),
  );
  final onlyKept = kept == downloads.length;
  final ok = await confirmDestructive(
    context,
    title: onlyKept
        ? one
              ? 'Stop using your file for Episode ${epNumber(downloads.single.number)}?'
              : 'Stop using $kept of your files?'
        : one
        ? 'Delete Episode ${epNumber(downloads.single.number)}?'
        : 'Delete ${downloads.length} downloads?',
    message:
        '${show == null ? '' : '$show · '}'
        '${onlyKept ? 'Nothing is deleted.' : '$freed will be freed on this device.'
                  '${kept == 0 ? '' : ' Your own files stay where they are.'}'}',
    action: onlyKept ? 'Stop using' : 'Delete',
  );
  if (!ok) return false;
  for (final d in downloads) {
    await Downloads.instance.remove(d);
  }
  if (context.mounted) {
    showSuccess(
      context,
      onlyKept
          ? 'No longer playing from your ${one ? 'file' : 'files'}'
          : one
          ? 'Download deleted'
          : 'Downloads deleted',
    );
  }
  return true;
}

/// Plays the finished downloads of [download]'s show and audio, from [download].
Future<void> playDownload(
  BuildContext context,
  Download download,
  List<Download> group,
) {
  final playable = [
    for (final d in group)
      if (d.status == DownloadStatus.done &&
          (d.dub == download.dub || d.ownFile || download.ownFile))
        d,
  ]..sort((a, b) => a.number.compareTo(b.number));
  return _openPlayer(
    context,
    media: download.media,
    source: null,
    sourceName: download.source,
    episodes: [for (final d in playable) d.episode],
    index: playable.indexOf(download),
    dub: download.dub,
  );
}
