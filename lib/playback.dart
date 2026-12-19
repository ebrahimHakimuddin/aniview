import 'downloads.dart';
import 'exo.dart' show SubtitleTrack;
import 'history.dart';
import 'metadata.dart';
import 'settings.dart';
import 'sources.dart';
import 'subtitles.dart' show languageCode;

/// The next episode offered near the end: [countdown] when it will start by itself.
typedef UpNext = ({Episode next, Duration remaining, bool countdown});

/// What OK on a TV remote does with the controls hidden.
sealed class OkAction {}

class PlayNext extends OkAction {}

class SkipTo extends OkAction {
  SkipTo(this.position);
  final Duration position;
}

class PlayPause extends OkAction {}

/// What a player error calls for: nothing (a media_kit log line once playing), reloading the same server where
/// it stopped, or the next server ([PlaybackSession.fallback]) since this one failed.
enum ErrorAction { ignore, reload, nextServer }

/// The player's decisions about an episode, apart from painting it: where it plays from and where it starts
/// ([open]), which server to fall back to, which subtitles to show, when it counts as watched, when to save the
/// spot, which skip applies, when to offer or start the next episode, and where a held left/right on a TV remote
/// lands. Fed positions and events; the player screen acts on its answers.
class PlaybackSession {
  /// The furthest the subtitles move from the picture either way: a minute.
  static const maxSubtitleDelay = Duration(minutes: 1);

  /// [delay] within [maxSubtitleDelay] either way.
  static Duration clampSubtitleDelay(Duration delay) => delay > maxSubtitleDelay
      ? maxSubtitleDelay
      : delay < -maxSubtitleDelay
      ? -maxSubtitleDelay
      : delay;

  PlaybackSession(
    this.episodes,
    this.index, {
    this.media = const {},
    this.dub = false,
    this.site = 'Downloads',
    this.fetch,
    this.fetchSub,
    this.allowSubFallback = false,
    this.preferOnline = false,
    this.maxHeight = 0,
    this.downloadedDub,
    VideoStream? Function(Episode)? downloaded,
  }) : downloaded =
           downloaded ??
           ((e) {
             final d = Downloads.instance.toPlay(media, e.number, dub: dub);
             return d == null ? null : Downloads.instance.streamFor(d);
           });

  final List<Episode> episodes;
  int index;
  final Map media;
  final bool dub;
  final bool allowSubFallback;
  final bool preferOnline;
  final int maxHeight;
  final Future<List<VideoStream>> Function(Episode)? fetchSub;
  final bool Function(Episode)? downloadedDub;
  late bool playingDub = dub;
  bool get fellBackToSub => dub && !playingDub && !fromDownload;
  int _openGeneration = 0;

  /// The site's name, for messages.
  final String site;

  /// An episode's servers on the site; null when it can't be reached, and only downloads play.
  final Future<List<VideoStream>> Function(Episode)? fetch;

  /// An episode's download, when one plays instead of the site.
  final VideoStream? Function(Episode) downloaded;

  /// Whether the episode playing comes from a download.
  bool fromDownload = false;

  /// The servers found for this episode, and the one playing.
  List<VideoStream> streams = [];
  VideoStream? current;

  /// The site's skip times, replaced by AniSkip's when it has them.
  List<SkipTime> skips = [];
  bool upNextDismissed = false;

  final _autoSkipped = <SkipTime>{};
  bool _watched = false;
  Duration _savedAt = Duration.zero;
  Duration? _scrubTo;
  bool _scrubbed = false;

  Episode get episode => episodes[index];

  /// Episode numbers "next" passes over (filler, when Settings say to skip it).
  Set<num> skipped = const {};

  /// The episode after this one: the first not [skipped], else simply the next.
  int get nextIndex {
    for (var i = index + 1; i < episodes.length; i++) {
      if (!skipped.contains(episodes[i].number)) return i;
    }
    return index + 1;
  }

  bool get hasNext => nextIndex < episodes.length;

  /// Moves to episode [i], with nothing loaded, watched or dismissed yet.
  void start(int i) {
    _openGeneration++;
    playingDub = dub;
    index = i;
    streams = [];
    current = null;
    skips = [];
    upNextDismissed = false;
    _autoSkipped.clear();
    _watched = false;
    fromDownload = false;
    _reloadedAt = null;
  }

  /// Starts episode [i]: its download or else the site's servers become [streams] (the player opens the first), and
  /// the answer is where to start: [at] when given, else the saved spot when resuming. Null when another episode
  /// was started meanwhile, and nothing changed. Throws when it can't be played.
  Future<({Duration? at})?> open(int i, {Duration? at}) async {
    start(i);
    final generation = _openGeneration;
    final target = episode;
    final resumeFuture = at != null
        ? Future<Duration?>.value(at)
        : WatchHistory.resumePoint(media, target.number);
    final download = downloaded(target);
    List<VideoStream> found;
    var loadedDub = dub;
    var usedDownload = false;
    if (download != null && (!preferOnline || fetch == null)) {
      found = [download];
      loadedDub = downloadedDub?.call(target) ?? dub;
      usedDownload = true;
    } else if (fetch case final fetch?) {
      try {
        found = await fetch(target);
        if (generation != _openGeneration) return null;
        if (found.isEmpty && dub && allowSubFallback && fetchSub != null) {
          found = await fetchSub!(target);
          loadedDub = false;
        }
      } catch (_) {
        if (download == null) rethrow;
        found = const [];
      }
      if (generation != _openGeneration) return null;
      if (found.isEmpty && download != null) {
        found = [download];
        loadedDub = downloadedDub?.call(target) ?? dub;
        usedDownload = true;
      }
    } else {
      throw Exception(
        "Episode ${epNumber(target.number)} isn't downloaded and $site can't be reached",
      );
    }
    final from = await resumeFuture;
    if (generation != _openGeneration) return null;
    if (found.isEmpty) {
      throw Exception(
        'No ${dub ? 'dub' : 'sub'} servers for this episode on $site',
      );
    }
    playingDub = loadedDub;
    streams = usedDownload ? found : orderByQuality(found, maxHeight);
    fromDownload = usedDownload;
    return (at: from);
  }

  static final _labelHeight = RegExp(r'\b(\d{3,4})p\b', caseSensitive: false);

  /// Reorders [streams] so multi-resolution servers (e.g. "SEV 1080p", "SEV 720p") start with the sharpest variant
  /// within [maxHeight] (0 = unchanged), keeping every other server available for fallback or manual switching.
  static List<VideoStream> orderByQuality(
    List<VideoStream> streams,
    int maxHeight,
  ) {
    if (maxHeight <= 0 || streams.length < 2) return streams;
    final heights = [
      for (final s in streams)
        int.tryParse(_labelHeight.firstMatch(s.label)?[1] ?? ''),
    ];
    if (heights.whereType<int>().length < 2) return streams;
    final indexed = [for (var i = 0; i < streams.length; i++) (i, heights[i])];
    indexed.sort((a, b) {
      int tier(int? h) => h == null
          ? 0
          : h <= maxHeight
          ? 2
          : 1;
      final t = tier(b.$2) - tier(a.$2);
      if (t != 0) return t;
      if (a.$2 != null && b.$2 != null) {
        // Within cap: sharpest first. Above cap: closest (smallest) first.
        final diff = a.$2! <= maxHeight ? b.$2! - a.$2! : a.$2! - b.$2!;
        if (diff != 0) return diff;
      }
      return a.$1 - b.$1;
    });
    return [for (final (i, _) in indexed) streams[i]];
  }

  /// Whether a player error means [current] failed to load (nothing to play yet: [duration] still zero), rather
  /// than a hiccup once it's playing. Then the next server ([fallback]) gets a try.
  bool stalled(Duration duration) =>
      current != null && duration == Duration.zero;

  /// Where [current] was reloaded after failing mid-episode, until it plays on past there.
  Duration? _reloadedAt;

  /// A player error at [position]: before load the next server gets a try ([stalled]). After load only Media3
  /// ([exoPlayer]) means it: its player stops, so the server is reloaded there once, and fails if it errors
  /// again before getting 10 s further. media_kit sends log lines as errors too, so those are ignored.
  ErrorAction onError(
    Duration position,
    Duration duration, {
    required bool exoPlayer,
  }) {
    if (current == null) return ErrorAction.ignore;
    if (stalled(duration)) return ErrorAction.nextServer;
    if (!exoPlayer) return ErrorAction.ignore;
    if (_reloadedAt != null) return ErrorAction.nextServer;
    _reloadedAt = position;
    return ErrorAction.reload;
  }

  /// Playing on 10 s past a reload lets a later failure reload again.
  void progressed(Duration position) {
    if (_reloadedAt case final at?
        when position >= at + const Duration(seconds: 10)) {
      _reloadedAt = null;
    }
  }

  /// The subtitles to show for [stream], by the language in Settings: that language, else English, else the
  /// first. [off] when Settings turns them off; a null [track] leaves the stream's own (embedded or burned in).
  /// On a dub: [Settings.dubSubtitles] 'off' turns them off, else captions for the dub ([isDubtitle]) in that
  /// language come first.
  ({bool off, Subtitle? track}) subtitleFor(VideoStream stream) {
    final language = Settings.subtitleLanguage;
    if (language == 'Off') return (off: true, track: null);
    if (dubbed && Settings.dubSubtitles == 'off') {
      return (off: true, track: null);
    }
    Subtitle? byLanguage(String l) =>
        stream.subtitles.where((s) => s.label.startsWith(l)).firstOrNull;
    return (
      off: false,
      track:
          (dubbed
              ? stream.subtitles
                    .where(
                      (s) =>
                          s.label.startsWith(language) && isDubtitle(s.label),
                    )
                    .firstOrNull
              : null) ??
          byLanguage(language) ??
          byLanguage('English') ??
          stream.subtitles.firstOrNull,
    );
  }

  /// Whether the dub's subtitle rules apply: a dub plays, and not from Jellyfin, whose file carries every audio.
  bool get dubbed => playingDub && site != 'Jellyfin';

  /// Whether a subtitle's [label] marks closed captions for a dub: "CC", "SDH", "Dubtitle(s)", "Closed caption(s)".
  static bool isDubtitle(String label) => RegExp(
    r'\b(cc|sdh|dubtitles?|closed captions?)\b',
    caseSensitive: false,
  ).hasMatch(label);

  /// The stream's own subtitle track to show when it brings no subtitle files (a whole MKV, say): in [language], else
  /// English, passing over signs-and-songs and forced tracks while a full one is there. Null leaves the player's pick.
  /// On a [dub], captions for it ([isDubtitle]) in [language] come first.
  static SubtitleTrack? embeddedSubtitle(
    List<SubtitleTrack> tracks,
    String language, {
    bool dub = false,
  }) {
    if (language == 'Off') return null;
    final signs = RegExp(r'sign|song|forced', caseSensitive: false);
    bool partial(SubtitleTrack t) => signs.hasMatch(t.title ?? '');
    bool inLanguage(SubtitleTrack t, String code) =>
        languageCode(t.language ?? '') == code ||
        languageCode(t.title ?? '') == code;
    final real = [
      for (final t in tracks)
        if (!const {'auto', 'no', 'off'}.contains(t.id)) t,
    ];
    for (final code in {languageCode(language), 'eng'}) {
      final matching = real.where((t) => inLanguage(t, code));
      if ((dub && code == languageCode(language)
                  ? matching.where((t) => isDubtitle(t.title ?? '')).firstOrNull
                  : null) ??
              matching.where((t) => !partial(t)).firstOrNull ??
              matching.firstOrNull
          case final track?) {
        return track;
      }
    }
    return null;
  }

  /// The subtitles on offer, by what each reads: off, the stream's [files], then the player's own [tracks] that
  /// aren't one of those files.
  static Map<Object, String> subtitleOptions(
    List<Subtitle> files,
    List<SubtitleTrack> tracks,
  ) => {
    'off': 'Off',
    for (final s in files) s: s.label,
    for (final t in tracks)
      if (t.id != 'auto' &&
          t.id != 'no' &&
          !files.any((s) => s.label == t.title))
        t: t.name,
  };

  /// Where another video app left the episode, from what it reported back: the end when it played through.
  static ({Duration position, Duration duration}) externalStop(Map? result) {
    final duration = Duration(milliseconds: result?['duration'] as int? ?? 0);
    return (
      position: result?['completed'] == true
          ? duration
          : Duration(milliseconds: result?['position'] as int? ?? 0),
      duration: duration,
    );
  }

  /// Plays [stream]; its own skip times apply until AniSkip's arrive.
  void playing(VideoStream stream) {
    if (stream != current) _reloadedAt = null;
    current = stream;
    if (skips.isEmpty) skips = stream.skips;
  }

  /// The server to try after the current one failed to load; null when none are left.
  VideoStream? fallback() {
    final next = current == null ? -1 : streams.indexOf(current!) + 1;
    return next > 0 && next < streams.length ? streams[next] : null;
  }

  /// True once per episode: the moment it counts as watched.
  bool reachedWatched(Duration position, Duration duration) {
    if (_watched || current == null) return false;
    return _watched = WatchHistory.finished(position, duration);
  }

  /// Whether the spot has moved enough (10 s) since it was last saved.
  bool dueForSave(Duration position) {
    if ((position - _savedAt).abs() < const Duration(seconds: 10)) return false;
    _savedAt = position;
    return true;
  }

  SkipTime? activeSkip(Duration position) =>
      skips.where((s) => s.contains(position)).firstOrNull;

  /// The skip for the on-screen button at [position].
  SkipTime? skipButton(Duration position) =>
      Settings.skipMode == SkipMode.button ? activeSkip(position) : null;

  /// The skip to take by itself at [position], each one once (seeking back into it plays it).
  SkipTime? autoSkip(Duration position) {
    if (Settings.skipMode != SkipMode.auto) return null;
    final skip = activeSkip(position);
    return skip != null && _autoSkipped.add(skip) ? skip : null;
  }

  /// The next episode is offered during the outro or the last 20 s, counting down when auto-next is on.
  UpNext? upNext(Duration position, Duration duration) {
    if (!hasNext || upNextDismissed || duration <= Duration.zero) return null;
    final remaining = duration - position;
    const end = Duration(seconds: 20);
    final inOutro = skips.any(
      (s) => s.type == SkipType.outro && s.contains(position),
    );
    if (!inOutro && remaining > end) return null;
    return (
      next: episodes[nextIndex],
      remaining: remaining,
      countdown: Settings.autoNext && remaining <= end,
    );
  }

  /// Whether finishing the episode starts the next one.
  bool get advancesOnFinish => hasNext && Settings.autoNext && !upNextDismissed;

  /// OK takes the up-next offer, else the on-screen skip, else plays or pauses.
  OkAction ok(Duration position, Duration duration) {
    if (upNext(position, duration) != null) return PlayNext();
    if (skipButton(position) case final skip?) return SkipTo(skip.end);
    return PlayPause();
  }

  int _streak = 0;
  Duration? _streakTo;
  DateTime _streakAt = DateTime(0);

  /// A seek button (or double tap) for [seconds]: where to land, and the running total to show. Presses the same
  /// way within 1.2 s add up (+10s, +20s, +30s), each from where the last one landed, since mpv reports the new
  /// position late.
  ({Duration to, int total}) step(
    Duration position,
    Duration duration,
    int seconds, {
    DateTime? now,
  }) {
    now ??= DateTime.now();
    final adding =
        _streakTo != null &&
        _streak.sign == seconds.sign &&
        now.difference(_streakAt) < const Duration(milliseconds: 1200);
    _streak = adding ? _streak + seconds : seconds;
    _streakAt = now;
    final to = _streakTo = press(
      adding ? _streakTo! : position,
      duration,
      seconds,
    );
    return (to: to, total: _streak);
  }

  /// Left/right pressed: where to seek right away, [seconds] from [position].
  Duration press(Duration position, Duration duration, int seconds) =>
      _scrubTo = clamp(position + Duration(seconds: seconds), duration);

  /// Left/right still held: moves the target without seeking (seeking ~20 times a second makes mpv stutter).
  /// Null when there was no press to follow.
  Duration? hold(Duration duration, int seconds) {
    final to = _scrubTo;
    if (to == null) return null;
    _scrubbed = true;
    return _scrubTo = clamp(to + Duration(seconds: seconds), duration);
  }

  /// Left/right released: where to seek when it was held, else null (the press already seeked).
  Duration? release() {
    final to = _scrubbed ? _scrubTo : null;
    _scrubTo = null;
    _scrubbed = false;
    return to;
  }

  /// Where resuming episode [number] of a [WatchRecord] from [source] opens: that site's episode list when it has
  /// the episode, else the downloads. Throws, saying why, when neither has it; [listed] is whether [source] is still
  /// one of the top sites.
  static (List<Episode>, int) resumeIn(
    num number, {
    required List<Episode> site,
    required List<Episode> downloaded,
    required String source,
    required bool listed,
  }) {
    final episodes = site.any((e) => e.number == number) ? site : downloaded;
    final index = episodes.indexWhere((e) => e.number == number);
    if (index == -1) {
      throw Exception(
        listed
            ? 'Episode ${epNumber(number)} is not on $source yet'
            : '$source is no longer one of the top sites',
      );
    }
    return (episodes, index);
  }

  /// [t] kept within the episode.
  static Duration clamp(Duration t, Duration duration) {
    if (t < Duration.zero) return Duration.zero;
    return duration > Duration.zero && t > duration ? duration : t;
  }
}
