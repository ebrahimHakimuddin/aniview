import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';

import 'analytics.dart';
import 'anilist.dart';
import 'desktop.dart';
import 'library.dart';
import 'settings.dart';
import 'states.dart';
import 'tracker.dart';
import 'tv.dart';
import 'ui.dart';

Future<void> openSearch(BuildContext context, SearchFilters filters) async {
  // The desktop has one Search place, with its own filters panel.
  if (onDesktopSearch case final open?) return open(filters);
  await Navigator.push(
    context,
    MaterialPageRoute(builder: (_) => SearchScreen(filters: filters)),
  );
}

const _any = ''; // the "Any" choice in a filter's picker

const _sorts = <String?, String>{
  null: 'Best match',
  'POPULARITY_DESC': 'Popular',
  'TRENDING_DESC': 'Trending',
  'SCORE_DESC': 'Top rated',
  'START_DATE_DESC': 'Newest',
};
const _seasons = <String?, String>{
  null: 'Any',
  'WINTER': 'Winter',
  'SPRING': 'Spring',
  'SUMMER': 'Summer',
  'FALL': 'Fall',
};
const _formats = <String?, String>{
  null: 'Any',
  'TV': 'TV',
  'MOVIE': 'Movie',
  'OVA': 'OVA',
  'ONA': 'ONA',
  'SPECIAL': 'Special',
  'TV_SHORT': 'TV short',
};
const _statuses = <String?, String>{
  null: 'Any',
  'RELEASING': 'Airing',
  'FINISHED': 'Finished',
  'NOT_YET_RELEASED': 'Upcoming',
};
const _genres = [
  'Action',
  'Adventure',
  'Comedy',
  'Drama',
  'Ecchi',
  'Fantasy',
  'Horror',
  'Mahou Shoujo',
  'Mecha',
  'Music',
  'Mystery',
  'Psychological',
  'Romance',
  'Sci-Fi',
  'Slice of Life',
  'Sports',
  'Supernatural',
  'Thriller',
];

/// The filter choices, for the desktop's filter panel.
const searchSorts = _sorts,
    searchSeasons = _seasons,
    searchFormats = _formats,
    searchStatuses = _statuses,
    searchGenres = _genres;

/// Search by title, or browse by filters alone. Before anything is typed it offers recent searches and genres.
class SearchScreen extends StatefulWidget {
  const SearchScreen({super.key, this.filters});

  /// Opens browsing these right away ("See all", a genre chip) instead of an empty search.
  final SearchFilters? filters;

  @override
  State<SearchScreen> createState() => _SearchScreenState();
}

/// A search as it's typed: it waits for a pause in typing, skips a single letter, browses by the filters alone
/// when there's no text, drops answers to searches replaced since, and loads further pages as asked (and by
/// itself after a short page, which wouldn't fill the screen enough to scroll for more). Pages come from [fetch].
class SearchSession extends ChangeNotifier {
  SearchSession({
    required this.fetch,
    this.filters = const SearchFilters(),
    this.pause = const Duration(milliseconds: 450),
    this.onSearch,
  });

  /// One page of results for a query and filters, and whether there's another.
  final Future<(List, bool)> Function(
    String query,
    SearchFilters filters,
    int page,
  )
  fetch;

  /// How long typing must stop before a search runs.
  final Duration pause;

  /// Told of each search as it runs (for usage stats).
  final void Function(String query, SearchFilters filters)? onSearch;

  String query = '';
  SearchFilters filters;
  List items = [];
  Object? error;
  bool searched = false, loading = false, hasNext = false;
  int _page = 0, _generation = 0;
  Timer? _debounce;

  /// Text typed so far: searches once typing pauses.
  void type(String text) => _search(text, pause);

  /// Text submitted (or picked, or spoken): searches now.
  void submit(String text) => _search(text, Duration.zero);

  /// New filters, searched now with [text].
  void filter(SearchFilters picked, String text) {
    filters = picked;
    submit(text);
  }

  /// Back to no search: no text, filters or results.
  void clear() {
    _debounce?.cancel();
    _generation++;
    query = '';
    searched = loading = false;
    items = [];
    error = null;
    filters = const SearchFilters();
    notifyListeners();
  }

  /// The next page, unless one is loading or there's none.
  Future<void> more() => _load(fresh: false);

  /// The first page again, after an error.
  Future<void> retry() => _load(fresh: true);

  void _search(String text, Duration wait) {
    _debounce?.cancel();
    final q = text.trim();
    final browsing = filters.count > 0 || filters.sort != null;
    if (q.length == 1) return;
    if (q.isEmpty && !browsing) {
      if (searched) clear();
      return;
    }
    _debounce = Timer(wait, () {
      query = q;
      searched = true;
      onSearch?.call(q, filters);
      _load(fresh: true);
    });
  }

  Future<void> _load({required bool fresh}) async {
    if (!fresh && (loading || !hasNext)) return;
    final generation = fresh ? ++_generation : _generation;
    final next = fresh ? 1 : _page + 1;
    loading = true;
    error = null;
    if (fresh) items = [];
    notifyListeners();
    try {
      final (found, more) = await fetch(query, filters, next);
      if (generation != _generation) return; // a newer search replaced this one
      items = [...items, ...found];
      _page = next;
      hasNext = more;
      loading = false;
      notifyListeners();
      if (more && found.length < 20) _load(fresh: false);
    } catch (e) {
      if (generation != _generation) return;
      error = e;
      loading = false;
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _generation++; // answers still on their way are dropped
    super.dispose();
  }
}

class _SearchScreenState extends State<SearchScreen> {
  final controller = TextEditingController();
  final fieldFocus = FocusNode();
  bool _filtersVisible = true;

  /// The focused result on TV; only the preview listens, so a D-pad move doesn't rebuild the page.
  final _preview = ValueNotifier<Map?>(null);
  late final search = SearchSession(
    fetch: (query, filters, page) => Tracker.search(query, filters, page: page),
    filters:
        widget.filters ??
        (isTv
            ? const SearchFilters(sort: 'POPULARITY_DESC')
            : const SearchFilters()),
    // Never the text itself.
    onSearch: (query, filters) => Analytics.event('search', {
      'has_text': query.isNotEmpty,
      'filters': filters.count,
    }),
  )..addListener(() => setState(() {}));

  String get query => search.query;
  SearchFilters get filters => search.filters;

  /// What's popular, so an empty search still has somewhere to go.
  late final trending = Tracker.trending();

  /// The first trending show of each genre, which lends the genre's tile its art.
  late final _genreArt = trending.then((shows) {
    final art = <Object?, Show>{};
    for (final m in shows) {
      final show = Show(m);
      for (final genre in show.genres) {
        art.putIfAbsent(genre, () => show);
      }
    }
    return art;
  });

  @override
  void initState() {
    super.initState();
    Analytics.screen('/search', title: 'Search');
    if (widget.filters != null || isTv) search.submit('');
    // The remote's search key (see [voiceSearch]), whether it opened this page or found it open.
    if (widget.filters == null) {
      voiceSearch.addListener(_voiceRequested);
      remoteQuery.addListener(_remoteTyped);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _voiceRequested();
        _remoteTyped();
      });
    }
  }

  /// Typed on the phone remote (see [remoteQuery]): searched as it's typed here.
  void _remoteTyped() {
    final query = remoteQuery.value;
    if (query == null || !mounted) return;
    remoteQuery.value = null;
    controller.text = query;
    search.type(query);
  }

  void _voiceRequested() {
    if (!voiceSearch.value || !mounted) return;
    voiceSearch.value = false;
    _listen();
  }

  @override
  void dispose() {
    voiceSearch.removeListener(_voiceRequested);
    remoteQuery.removeListener(_remoteTyped);
    search.dispose();
    _preview.dispose();
    controller.dispose();
    fieldFocus.dispose();
    super.dispose();
  }

  Future<void> _listen() async {
    try {
      final spoken = await recognizeSpeech();
      if (spoken == null || spoken.isEmpty || !mounted) return;
      controller.text = spoken;
      search.submit(spoken);
    } catch (e) {
      if (mounted) showError(context, e);
    }
  }

  /// Keeps a query that led somewhere (a show was opened from its results).
  void _remember() {
    if (query.isEmpty) return;
    Settings.recentSearches = [
      query,
      ...Settings.recentSearches.where(
        (q) => q.toLowerCase() != query.toLowerCase(),
      ),
    ];
  }

  void _setFilters(SearchFilters picked) {
    Analytics.event('search_filter', {
      'filters': picked.count,
      'sort': picked.sort,
    });
    search.filter(picked, controller.text);
  }

  /// Filters as a row of chips, each opening a short list of its own choices, instead of one long sheet.
  Widget _filterBar() {
    final f = filters;
    Future<void> one(
      String title,
      Map<String, String> options,
      String current,
      SearchFilters Function(String picked) apply,
    ) async {
      final picked = await pickOne(context, title, options, current);
      if (picked != null && mounted) _setFilters(apply(picked));
    }

    final chips = [
      _chip(
        f.sort == null ? 'Sort' : _sorts[f.sort]!,
        f.sort != null,
        () => one(
          'Sort by',
          _choices(_sorts),
          f.sort ?? _any,
          (v) => f.copyWith(sort: () => v == _any ? null : v),
        ),
      ),
      _chip(
        switch (f.genres.length) {
          0 => 'Genres',
          1 => f.genres.first,
          final n => '$n genres',
        },
        f.genres.isNotEmpty,
        () async {
          final picked = await pickMany(context, 'Genres', _genres, f.genres);
          if (picked != null && mounted) {
            _setFilters(f.copyWith(genres: picked));
          }
        },
      ),
      _chip(
        f.season == null ? 'Season' : _seasons[f.season]!,
        f.season != null,
        () => one(
          'Season',
          _choices(_seasons),
          f.season ?? _any,
          (v) => f.copyWith(season: () => v == _any ? null : v),
        ),
      ),
      _chip(
        f.year == null ? 'Year' : '${f.year}',
        f.year != null,
        () => one(
          'Year',
          {
            _any: 'Any',
            for (var y = DateTime.now().year + 1; y >= 1970; y--) '$y': '$y',
          },
          f.year == null ? _any : '${f.year}',
          (v) => f.copyWith(year: () => v == _any ? null : int.parse(v)),
        ),
      ),
      _chip(
        f.format == null ? 'Format' : _formats[f.format]!,
        f.format != null,
        () => one(
          'Format',
          _choices(_formats),
          f.format ?? _any,
          (v) => f.copyWith(format: () => v == _any ? null : v),
        ),
      ),
      _chip(
        f.status == null ? 'Status' : _statuses[f.status]!,
        f.status != null,
        () => one(
          'Status',
          _choices(_statuses),
          f.status ?? _any,
          (v) => f.copyWith(status: () => v == _any ? null : v),
        ),
      ),
    ];
    // Two rows of three, all in view: no scrolling sideways to find one.
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: side),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (var row = 0; row < 2; row++)
            Padding(
              padding: EdgeInsets.only(top: row == 0 ? 0 : 8),
              child: TvRow(
                child: Row(
                  children: [
                    for (var i = row * 3; i < row * 3 + 3; i++) ...[
                      if (i % 3 > 0) const SizedBox(width: 8),
                      Expanded(child: chips[i]),
                    ],
                  ],
                ),
              ),
            ),
          // An on/off choice, so a switch rather than another dropdown chip.
          if (Tracker.signedIn)
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Hide watching & completed'),
              value: f.unwatched,
              onChanged: (v) => _setFilters(f.copyWith(unwatched: v)),
            ),
        ],
      ),
    );
  }

  /// [options] with "Any" (null) under a key the picker can return.
  Map<String, String> _choices(Map<String?, String> options) => {
    for (final MapEntry(:key, :value) in options.entries) key ?? _any: value,
  };

  /// A filter as a dropdown-like chip filling its column: the choice (or the filter's name) and an arrow.
  Widget _chip(String label, bool active, VoidCallback onTap) => FilterChip(
    selected: active,
    showCheckmark: false,
    label: Row(
      children: [
        Expanded(
          child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
        ),
        // The label's colour, which inverts with it when focused on TV.
        Builder(
          builder: (context) => Icon(
            Icons.arrow_drop_down_rounded,
            size: 18,
            color: DefaultTextStyle.of(context).style.color,
          ),
        ),
      ],
    ),
    onSelected: (_) => onTap(),
  );

  /// A show at random from the current search and filters: from a random one of the first ten pages, or the first
  /// when the results end sooner.
  Future<Map?> _randomShow() async {
    final pick = Random();
    var (shows, _) = await Tracker.search(
      query,
      filters,
      page: pick.nextInt(10) + 1,
    );
    if (shows.isEmpty) (shows, _) = await Tracker.search(query, filters);
    return shows.isEmpty ? null : shows[pick.nextInt(shows.length)];
  }

  /// Opened over another page ("See all", a genre), not the Search tab: only that one has a way back.
  bool get _pushed => widget.filters != null;

  @override
  Widget build(BuildContext context) {
    return PickingScope(child: _page());
  }

  Widget _page() {
    return Scaffold(
      body: SafeArea(
        bottom: false,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (!_pushed)
              Padding(
                padding: EdgeInsets.fromLTRB(side, isTv ? 24 : 12, side, 4),
                child: Text(
                  'Discover',
                  style: Theme.of(context).textTheme.headlineMedium,
                ),
              ),
            Focus(
              canRequestFocus: false,
              skipTraversal: true,
              onFocusChange: (focused) {
                if (isTv && focused && !_filtersVisible) {
                  setState(() => _filtersVisible = true);
                }
              },
              child: Padding(
                padding: EdgeInsets.fromLTRB(
                  _pushed ? 4 : side,
                  isTv && _pushed ? 24 : 8,
                  side - 4,
                  8,
                ),
                child: Row(
                  children: [
                    if (_pushed) const BackButton(),
                    Expanded(child: _field()),
                    RandomButton(
                      tooltip: 'Watch something random from this search',
                      pick: _randomShow,
                      from: () => 'search',
                    ),
                    if (isTv)
                      TextButton(
                        onPressed: () =>
                            setState(() => _filtersVisible = !_filtersVisible),
                        child: const Text('Filters'),
                      ),
                    if (filters.count > 0 || filters.sort != null)
                      TextButton(
                        onPressed: () => _setFilters(const SearchFilters()),
                        child: const Text('Clear filters'),
                      ),
                  ],
                ),
              ),
            ),
            if (!isTv || _filtersVisible) _filterBar(),
            const SizedBox(height: 8),
            Expanded(
              child: Focus(
                canRequestFocus: false,
                skipTraversal: true,
                onFocusChange: (focused) {
                  if (isTv && focused && _filtersVisible) {
                    setState(() => _filtersVisible = false);
                  }
                },
                child: isTv && search.items.isNotEmpty
                    ? Row(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Expanded(child: _results()),
                          SizedBox(
                            width: MediaQuery.sizeOf(context).width * .32,
                            child: ValueListenableBuilder(
                              valueListenable: _preview,
                              builder: (context, preview, _) => _TvPreview(
                                search.items.contains(preview)
                                    ? preview!
                                    : search.items.first,
                              ),
                            ),
                          ),
                          SizedBox(width: side),
                        ],
                      )
                    : _results(),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// A rounded search field (the M3 search bar). On TV the mic leads: focusing the field opens the on-screen
  /// keyboard over everything, and speaking is quicker than typing with a remote.
  Widget _field() => TextField(
    controller: controller,
    focusNode: fieldFocus,
    // Never on its own: opening Search may be for the filters or genres, not typing.
    autofocus: false,
    textInputAction: TextInputAction.search,
    onChanged: search.type,
    onSubmitted: search.submit,
    decoration: InputDecoration(
      hintText: 'Search anime',
      contentPadding: const EdgeInsets.symmetric(vertical: 16),
      prefixIcon: isTv
          ? IconButton(
              tooltip: 'Search by voice',
              autofocus: widget.filters == null,
              onPressed: _listen,
              icon: const Icon(Icons.mic_rounded),
            )
          : const Icon(Icons.search_rounded),
      suffixIcon: ValueListenableBuilder(
        valueListenable: controller,
        builder: (context, value, _) => value.text.isEmpty
            ? const SizedBox.shrink()
            : IconButton(
                tooltip: 'Clear search',
                onPressed: () {
                  controller.clear();
                  search.submit('');
                  fieldFocus.requestFocus();
                },
                icon: const Icon(Icons.close_rounded),
              ),
      ),
    ),
  );

  Widget _results() {
    final text = Theme.of(context).textTheme;
    if (!search.searched) {
      final recent = Settings.recentSearches;
      return CustomScrollView(
        slivers: [
          SliverList.list(
            children: [
              if (recent.isNotEmpty) ...[
                SectionHeader(
                  'Recent searches',
                  action: TextButton(
                    onPressed: () =>
                        setState(() => Settings.recentSearches = const []),
                    child: const Text('Clear'),
                  ),
                ),
                Padding(
                  padding: EdgeInsets.symmetric(horizontal: side),
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final q in recent)
                        ActionChip(
                          avatar: const Icon(Icons.history_rounded, size: 18),
                          label: Text(q),
                          onPressed: () {
                            controller.text = q;
                            search.submit(q);
                          },
                        ),
                    ],
                  ),
                ),
              ],
              FutureBuilder(
                future: trending,
                builder: (context, snap) => (snap.data ?? const []).isEmpty
                    ? const SizedBox.shrink()
                    : MediaRow('Trending now', snap.data!),
              ),
              const SectionHeader('Browse by genre'),
            ],
          ),
          SliverPadding(
            padding: EdgeInsets.symmetric(horizontal: side),
            sliver: FutureBuilder(
              future: _genreArt,
              builder: (context, snap) => SliverGrid.builder(
                gridDelegate: SliverGridDelegateWithMaxCrossAxisExtent(
                  maxCrossAxisExtent:
                      gridTileExtent, // columns line up with the poster grids
                  mainAxisExtent: isTv ? 120 : 96,
                  crossAxisSpacing: gutter,
                  mainAxisSpacing: isTv ? gutter : 16,
                ),
                itemCount: _genres.length,
                itemBuilder: (context, i) => FadeIn(
                  index: i,
                  child: _GenreTile(
                    _genres[i],
                    art: snap.data?[_genres[i]],
                    onTap: () =>
                        _setFilters(SearchFilters(genres: {_genres[i]})),
                  ),
                ),
              ),
            ),
          ),
          if (recent.isEmpty)
            SliverToBoxAdapter(
              child: Padding(
                padding: EdgeInsets.fromLTRB(side, 24, side, 0),
                child: Text(
                  'Search by English or Japanese title, or narrow things down with filters.',
                  style: text.bodyMedium?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
            ),
          SliverToBoxAdapter(
            child: SizedBox(height: 24 + MediaQuery.paddingOf(context).bottom),
          ),
        ],
      );
    }
    if (search.items.isEmpty && search.loading) {
      return GridView.builder(
        padding: EdgeInsets.fromLTRB(side, 8, side, 24),
        physics: const NeverScrollableScrollPhysics(),
        gridDelegate: posterGrid,
        itemCount: 12,
        itemBuilder: (_, _) => const Align(
          alignment: Alignment.topCenter,
          child: AspectRatio(aspectRatio: 2 / 3, child: Skeleton()),
        ),
      );
    }
    if (search.items.isEmpty && search.error != null) {
      return ErrorState(search.error!, onRetry: search.retry);
    }
    if (search.items.isEmpty) {
      return EmptyState(
        icon: Icons.search_off_rounded,
        title: query.isEmpty
            ? 'No shows match these filters'
            : 'No results for “$query”',
        message: filters.count > 0
            ? 'Try removing a filter'
            : 'Check the spelling or try the other title',
        action: filters.count == 0
            ? null
            : FilledButton.tonal(
                autofocus: isTv,
                onPressed: () => _setFilters(const SearchFilters()),
                child: const Text('Clear filters'),
              ),
      );
    }
    return NotificationListener<ScrollNotification>(
      onNotification: (n) {
        if (n.metrics.extentAfter < 800 && search.error == null) search.more();
        return false;
      },
      child: CustomScrollView(
        slivers: [
          SliverPadding(
            padding: EdgeInsets.fromLTRB(side, 8, side, 0),
            sliver: SliverGrid.builder(
              gridDelegate: posterGrid,
              itemCount: search.items.length,
              // Rows arrive left to right as they scroll in.
              itemBuilder: (context, i) => FadeIn(
                index: i % 3,
                child: PosterCard(
                  search.items[i],
                  // TV, "See all": straight into the shows, ready to scroll; the filters are a press up.
                  autofocus: isTv && _pushed && i == 0,
                  onBack: _remember,
                  onFocused: (media) {
                    if (mounted) _preview.value = media;
                  },
                ),
              ),
            ),
          ),
          SliverToBoxAdapter(
            child: Padding(
              padding: EdgeInsets.only(
                top: 8,
                bottom: 32 + MediaQuery.paddingOf(context).bottom,
              ),
              child: search.error != null
                  ? ErrorState(
                      search.error!,
                      compact: true,
                      onRetry: search.more,
                    )
                  : search.loading
                  ? const Center(child: CircularProgressIndicator())
                  : null,
            ),
          ),
        ],
      ),
    );
  }
}

/// The focused result's facts stay beside the grid, so discovery doesn't require
/// opening each nearly identical poster just to find out what it is.
class _TvPreview extends StatelessWidget {
  const _TvPreview(this.media);
  final Map media;

  @override
  Widget build(BuildContext context) {
    final show = Show(media), text = Theme.of(context).textTheme;
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 8),
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(radiusLarge),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            show.title,
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            style: text.titleLarge,
          ),
          const SizedBox(height: 12),
          if (show.score case final score?) ...[
            Pill.score(score),
            const SizedBox(height: 12),
          ],
          Text(
            mediaMeta(media, genres: 0),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: text.bodyMedium,
          ),
          const SizedBox(height: 8),
          Text(
            show.genres.take(4).join(' · '),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: text.bodyMedium?.copyWith(color: scheme.primary),
          ),
          const SizedBox(height: 12),
          Flexible(
            child: Text(
              plainText(show.description),
              maxLines: 8,
              overflow: TextOverflow.ellipsis,
              style: text.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ),
        ],
      ),
    );
  }
}

/// A genre to browse, over the art of a show in it, fading into the page (Marquee).
class _GenreTile extends StatelessWidget {
  const _GenreTile(this.genre, {required this.art, required this.onTap});

  final String genre;
  final Show? art;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => FocusCard(
    onTap: onTap,
    radius: radiusLarge, // a tile, like the posters
    glow: hexColor(art?.color),
    semanticLabel: 'Browse $genre',
    child: Stack(
      fit: StackFit.expand,
      children: [
        Artwork(
          art?.cover,
          color: art?.color,
          alignment: const Alignment(0, -.4),
        ),
        DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.bottomCenter,
              end: Alignment.topCenter,
              colors: [scheme.surface, scheme.surface.withValues(alpha: 0)],
              stops: const [0, .85],
            ),
          ),
        ),
        Positioned(
          left: 10,
          right: 10,
          bottom: 8,
          child: Text(
            genre,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.titleSmall,
          ),
        ),
      ],
    ),
  );
}
