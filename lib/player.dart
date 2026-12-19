import 'dart:async';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:screen_brightness/screen_brightness.dart';
import 'package:window_manager/window_manager.dart';

import 'analytics.dart';
import 'anilist.dart';
import 'cloudflare.dart';
import 'downloads.dart';
import 'exo.dart';
import 'history.dart';
import 'hls_proxy.dart';
import 'filler.dart';
import 'jellyfin.dart';
import 'metadata.dart';
import 'party.dart';
import 'party_chat.dart';
import 'party_player.dart';
import 'party_transport.dart' show PartyRoom;
import 'party_ui.dart';
import 'settings.dart';
import 'site_listing.dart';
import 'sources.dart';
import 'states.dart';
import 'stream_address.dart';
import 'torrent.dart' show PeerEngine;
import 'tracker.dart';
import 'tv.dart';
import 'ui.dart';
import 'desktop.dart' show setFullscreen, setPlayerTitle;
import 'platform.dart';
import 'pip.dart';
import 'playback.dart';
import 'upscale.dart';
import 'upscaler.dart';

part 'desktop/player_view.dart';
part 'player/upscaling.dart';
part 'player/party.dart';
part 'player/chat.dart';

/// Full-screen player with Dantotsu-style gestures: double-tap seek, optional swipe seek and brightness (left) /
/// volume (right) swipes, hold for 2× or to pause, lock, episode drawer, server/subtitle/speed pickers, AniSkip with
/// intro/outro markers on the seek bar. Downloaded episodes always play from disk.
/// Caps the relay's quality for a stream and returns the heights it has: a request for its master playlist, so it
/// fails for a dead server. Replaced in tests.
@visibleForTesting
Future<List<int>> Function(String url, int maxHeight) configureQuality =
    HlsProxy.configureQuality;

class PlayerScreen extends StatefulWidget {
  const PlayerScreen({
    super.key,
    required this.media,
    required this.source,
    required this.episodes,
    required this.index,
    required this.dub,
    this.sourceName,
    this.stream = false,
    this.backend,
    this.party,
  });

  final PlayerBackend? backend;

  /// A watch party to play in step with, not yet started (or started early, see [PartyPlayer.startEarly]); its
  /// controls must be a [PartyPlayer] (see there). The player starts it, and leaves it when it closes. Without one,
  /// "Watch together" starts a party here (see player/party.dart).
  final PartySession? party;
  final Map media;
  final Source?
  source; // null when playing downloads while the site is unreachable
  final String? sourceName;
  final List<Episode> episodes;
  final int index;
  final bool dub;

  /// Streams the first episode even when it's downloaded.
  final bool stream;

  /// Whether a player is open, when the remote's search key does nothing.
  static bool showing = false;

  @override
  State<PlayerScreen> createState() => _PlayerScreenState();
}

class _PlayerScreenState extends State<PlayerScreen> {
  // ExoPlayer, as CloudStream plays: hardware decoding with fallback to another decoder, and a deep buffer.
  // Android: mpv instead while upscaling, for this player's life (see player/upscaling.dart).
  late final player = ExoPlayer(
    widget.backend ?? PlayerBackend.forSession(upscale: _upscaleOnOpen),
  );

  /// The watch party joined or started here, and its hold on the player; null outside one.
  late PartySession? _partySession = widget.party;
  late PartyPlayer? _party = widget.party?.controls as PartyPlayer?;
  StreamSubscription<void>? _partyChanges;
  bool _partyStarting = false, _partyLeaving = false;

  /// The party's chat bar (phones) or panel (desktop) is open (see player/chat.dart).
  bool _chatOpen = false;
  bool get _inParty => _party?.active ?? false;

  /// A guest follows the host's episode and the host's skips.
  bool get _guest => _inParty && !_party!.isHost;
  final _scaffold = GlobalKey<ScaffoldState>();
  // The site playing: the one the page chose, until "Try another site" moves it.
  late Source? _source = widget.source;
  late String? _siteName = widget.sourceName;
  late List<Episode> _episodes = widget.episodes;
  late PlaybackSession session = _newSession(widget.index);

  /// Filler episodes, which "next" passes over when Settings say to skip them.
  Set<num> _filler = const {};

  /// Anime4K upscaling, where mpv plays (see player/upscaling.dart).
  Upscaler? _upscaler;

  /// The episode to stream though it's downloaded: asked to, or its download wouldn't play.
  late num? _streamed = widget.stream
      ? widget.episodes[widget.index].number
      : null;

  PlaybackSession _newSession(int index) => PlaybackSession(
    _episodes,
    index,
    media: widget.media,
    dub: widget.dub,
    site: _sourceName,
    downloaded: (episode) {
      if (episode.number == _streamed) return null;
      final download = Downloads.instance.toPlay(
        widget.media,
        episode.number,
        dub: widget.dub,
      );
      return download == null ? null : Downloads.instance.streamFor(download);
    },
    downloadedDub: (episode) =>
        Downloads.instance
            .toPlay(widget.media, episode.number, dub: widget.dub)
            ?.dub ??
        widget.dub,
    allowSubFallback: Settings.fallbackToSub,
    preferOnline: Settings.preferOnline,
    maxHeight: Settings.streamQuality,
    fetch: _source != null || _siteName != null
        ? (e) => _fetchEpisode(e, dub: widget.dub)
        : null,
    fetchSub: _source != null || _siteName != null
        ? (e) => _fetchEpisode(e, dub: false)
        : null,
  )..skipped = _filler;

  /// Prefetched streams for the upcoming episode so auto-next / Next starts without waiting on the site or trackers.
  (num number, bool dub, Future<List<VideoStream>> streams)? _prefetched;

  Future<List<VideoStream>> _fetchEpisode(
    Episode episode, {
    required bool dub,
  }) async {
    if (_prefetched case (final n, final d, final streams)
        when n == episode.number && d == dub) {
      _prefetched = null;
      try {
        final found = await streams;
        if (found.isNotEmpty) return found;
      } catch (_) {}
    }
    return _fetchEpisodeUncached(episode, dub: dub, interactive: true);
  }

  Future<List<VideoStream>> _fetchEpisodeUncached(
    Episode episode, {
    required bool dub,
    required bool interactive,
  }) async {
    final source = _source ?? await Sites.named(_sourceName);
    if (source == null) {
      throw StateError('$_sourceName is unavailable. Try another site.');
    }
    if (!mounted) return [];
    final listing = SiteListing(
      source,
      widget.media,
      onChallenge: interactive ? uiChallenge(context) : null,
    );
    var target = episode;
    if (_source == null) {
      final listed = await listing.episodes();
      target =
          listed.where((item) => item.number == episode.number).firstOrNull ??
          (throw StateError(
            'Episode ${episode.number} is unavailable on ${source.name}',
          ));
    }
    return listing.streams(target, dub: dub);
  }

  void _maybePrefetchNext(Duration position, Duration duration) {
    if (_guest ||
        !session.hasNext ||
        duration <= Duration.zero ||
        (_source == null && _siteName == null)) {
      return;
    }
    if (duration - position > const Duration(seconds: 90)) return;
    final next = _episodes[session.nextIndex];
    if (Downloads.instance.toPlay(widget.media, next.number, dub: widget.dub) !=
        null) {
      return;
    }
    if (_prefetched case (final n, final d, _)
        when n == next.number && d == widget.dub) {
      return;
    }
    late final Future<List<VideoStream>> future;
    future = _fetchEpisodeUncached(next, dub: widget.dub, interactive: false)
      ..then(
        (_) {},
        onError: (_) {
          if (identical(_prefetched?.$3, future)) _prefetched = null;
        },
      );
    _prefetched = (next.number, widget.dub, future);
  }

  int? _skipsRequested;
  String subtitle = 'Auto';

  /// The audio track picked, by name; null for the stream's own pick. The next episode or server keeps it when it
  /// has one named alike.
  String? audio;
  Object? error;

  /// The pill over the video; a notifier so drags and scrubs, which update it per event, rebuild only the pill.
  final _hintNote = ValueNotifier<({String text, IconData? icon})?>(null);

  /// Side-sliding progress-sync banner (NVIDIA overlay style); separate from [_hintNote] so seeks don't clobber it.
  final _progressNote =
      ValueNotifier<({String title, String subtitle, IconData icon})?>(null);
  bool controls = true, locked = false;

  /// Whether the subtitle timing panel is up (see [_SubtitleSync]); the controls stay up with it.
  bool _syncing = false;

  /// Whether the video was playing when a hold paused it, to play it again on release.
  bool heldPlaying = false;

  /// Held for 2×: shows [_FastForward] until let go.
  bool fastHeld = false;

  /// Fit, fill (crop) or stretch.
  BoxFit fit = Settings.videoFit;

  /// The height picked in the player for this session; 0 for Auto.
  int quality = 0;
  List<int> _desktopHeights = const [];
  bool _changingQuality = false;
  int _playGeneration = 0;
  double rate = Settings.speed, brightness = .5, doubleTapX = 0;

  /// 0–1; a notifier so only the desktop's volume control rebuilds as it changes (a drag, the wheel, keys).
  final _volume = ValueNotifier<double>(1);
  double get volume => _volume.value;
  set volume(double v) => _volume.value = v;
  // Desktop: the volume before M muted it, the pointer's place over the seek bar (0–1), and always on top.
  double _beforeMute = 1;
  final _seekHover = ValueNotifier<double?>(null);
  bool _onTop = false, _overControls = false;

  // The phone's media volume as 0–1.

  /// Where a drag or held key is scrubbing to; only the timelines listen, so scrubbing doesn't rebuild the player.
  final _seekTarget = ValueNotifier<Duration?>(null);
  Duration? _startAt; // where the current server was asked to start
  Timer? _hideTimer, _hintTimer, _progressTimer, _stallTimer;
  int _stallRecoveries = 0;
  Duration? _stallReloadAt;
  Duration _lastProgressPos = Duration.zero;
  late final List<StreamSubscription> _subs;
  final _playFocus = FocusNode();
  // Out of traversal: it spans the screen, so the D-pad would otherwise land on it between buttons.
  final _keys = FocusNode(debugLabel: 'player keys', skipTraversal: true);
  final _controlsNode = FocusNode(skipTraversal: true, canRequestFocus: false);

  /// The seek bar alone, shown for a moment while seeking with the controls hidden.
  bool _timelineShown = false;
  Timer? _timelineTimer;

  void _showTimeline() {
    _timelineTimer?.cancel();
    if (!_timelineShown) setState(() => _timelineShown = true);
    _timelineTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _timelineShown = false);
    });
  }

  /// Into the controls: play/pause, or while a video loads (no play button yet) the first control there is.
  void _focusControls() {
    if (_playFocus.context != null) return _playFocus.requestFocus();
    _controlsNode.traversalDescendants.firstOrNull?.requestFocus();
  }

  /// The second playing, for what shows it (see [_OnTick]): only that rebuilds as it changes, not the player.
  final _positionSecond = ValueNotifier(const Duration(seconds: -1));
  late final _clock = Listenable.merge([_positionSecond, _seekTarget]);

  /// What else the screen shows of the player that changes without an event of its own.
  Object? _shownState;

  // Home on a TV or switching apps may be the last chance: the app can be closed from there.
  late final _lifecycle = AppLifecycleListener(
    onHide: () {
      _saveHistory();
      // iOS may suspend the app immediately. Keep playback foreground-only and resume explicitly. Not a press, so a
      // watch party isn't asked (nor paused).
      if (Platform.isIOS) player.applyPause().ignore();
    },
  );

  int get index => session.index;
  List<VideoStream> get streams => session.streams;
  VideoStream? get current => session.current;
  List<SkipTime> get skips => session.skips;
  Episode get episode => session.episode;
  bool get hasNext => session.hasNext;
  String get _sourceName => _siteName ?? _source?.name ?? 'Downloads';

  @override
  void initState() {
    super.initState();
    if (Settings.skipFiller) {
      Filler.of(widget.media).then((kinds) {
        _filler = {
          for (final e in kinds.entries)
            if (e.value == EpisodeKind.filler) e.key,
        };
        if (mounted) setState(() => session.skipped = _filler);
      });
    }
    holdSideways();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    PlayerScreen.showing = true;
    onRemoteSeek = (to) =>
        player.seek(PlaybackSession.clamp(to, player.state.duration));
    _lifecycle;
    player.playingOn.addListener(_movedOffMpv);
    Pip.shown.addListener(_pipChanged);
    Pip.onToggle = player.playOrPause;
    // Closing the small window isn't a press: a guest's doesn't pause the room.
    Pip.onClosed = () {
      _saveHistory();
      player.applyPause().ignore();
    };
    player.setQuality(Settings.streamQuality).ignore();
    ScreenBrightness().application.then((v) => brightness = v).ignore();
    Analytics.screen('/player', title: 'Player');
    _subs = [
      player.stream.position.listen(_onPosition),
      player.stream.duration.listen(_onDuration),
      player.stream.playing.listen((_) {
        _refresh();
        _publish();
        _updatePip();
        _armStallWatchdog();
      }),
      player.stream.buffering.listen((_) {
        _refresh();
        _armStallWatchdog();
      }),
      player.stream.tracks.listen((_) {
        _refresh();
        _updatePip(); // the picture's shape is known by now
      }),
      // A stream that never loads would otherwise spin on "Loading video…" forever, and Media3 stops on an
      // error mid-episode, leaving the picture frozen.
      player.stream.error.listen((e) {
        if (!mounted) return;
        final position = player.state.position;
        switch (session.onError(
          position,
          player.state.duration,
          exoPlayer: !_onMpv,
        )) {
          case ErrorAction.ignore:
            return;
          case ErrorAction.reload:
            _saveHistory();
            _hint('Playback failed · reloading', icon: Icons.refresh_rounded);
            _play(current!, at: position);
          case ErrorAction.nextServer:
            if (!_upscalingFellBack()) _serverFailed(Exception(e));
        }
      }),
      player.stream.completed.listen((done) {
        if (!done) return;
        // Unexpected EOF well before the end of a remote stream (e.g. Wi-Fi AP roam dropped the socket):
        // reconnect at the current spot instead of stopping or skipping to the next episode.
        final pos = player.state.position;
        final dur = player.state.duration;
        if (!session.fromDownload &&
            current != null &&
            dur > const Duration(seconds: 30) &&
            pos > Duration.zero &&
            pos < dur - const Duration(seconds: 15) &&
            _stallRecoveries < 3) {
          _recoverStall(pos, 'Connection lost · reconnecting');
          return;
        }
        if (session.advancesOnFinish && !_guest) {
          _load(session.nextIndex);
        }
      }),
    ];
    _joinParty();
    _load(index);
    _scheduleHide();
  }

  void _joinParty() {
    final party = _partySession;
    if (party == null) return;
    _partyChanges = party.changes.listen((_) => _refresh());
    _party!.attach(
      party,
      player,
      episode: _partyEpisode,
      open: _openPartyEpisode,
      refused: () {
        _refusals++;
        _hint(
          'Only the host can control playback',
          icon: Icons.lock_outline_rounded,
        );
      },
      rate: rate,
      roomRateChanged: (r) {
        if (mounted) setState(() => rate = r);
      },
      ended: _partyEnded,
    );
  }

  /// Presses the party refused (a guest's, under host-only control).
  int _refusals = 0;

  /// Runs [press], a play, pause, seek or speed change of the person's; null when the party refused it, so the
  /// press's own hint doesn't cover the refusal.
  Future<void>? _press(Future<void> Function() press) {
    final before = _refusals;
    final done = press();
    return _refusals == before ? done : null;
  }

  /// Episode [number] of this show as a party names it; null for a show with neither id.
  PartyEpisode? _partyKey(num number) {
    int? id(Object? v) => v is int && v > 0 ? v : null;
    final anilist = id(Show(widget.media).anilistId),
        mal = id(widget.media['idMal']);
    if (anilist == null && mal == null) return null;
    return PartyEpisode(anilist: anilist, mal: mal, number: number);
  }

  /// What's open, as a party names it; null while nothing is.
  PartyEpisode? _partyEpisode() =>
      current == null ? null : _partyKey(episode.number);

  /// The host moved to [target]: open it at [at] when it's an episode of this show.
  void _openPartyEpisode(PartyEpisode target, Duration at) {
    if (!mounted || _partyKey(target.number)?.sameAs(target) != true) {
      return; // another show
    }
    final i = _episodes.indexWhere((e) => e.number == target.number);
    if (i < 0) {
      _hint(
        'Episode ${epNumber(target.number)} isn\'t on $_sourceName',
        icon: Icons.error_outline,
      );
      return;
    }
    _load(i, at: at, follow: true);
  }

  /// TV remote: with the controls hidden, left/right seek, OK plays/pauses and up/down bring the controls
  /// up; with them showing, the D-pad moves between buttons. Media keys work either way.
  bool _onKey(KeyEvent event) {
    if (_typing) return false; // the party's chat field has the keyboard
    if (isDesktop && !isTv) return _onDesktopKey(event);
    if (!isTv || !mounted) return false;
    // Releasing a held left/right lands the scrub with one seek.
    if (event is KeyUpEvent) {
      if (session.release() case final to?) {
        player.seek(to);
        _seekTarget.value = null;
        _showTimeline();
      }
      return false;
    }
    // Leave keys alone while a menu, dialog or the episode list is open, or for the error's buttons.
    if (error != null ||
        ModalRoute.of(context)?.isCurrent != true ||
        _scaffold.currentState?.isEndDrawerOpen == true) {
      return false;
    }
    final key = event.logicalKey;
    final seek = Settings.seekSeconds;
    if (key == LogicalKeyboardKey.mediaPlayPause ||
        key == LogicalKeyboardKey.mediaPlay ||
        key == LogicalKeyboardKey.mediaPause) {
      player.playOrPause();
    } else if (key == LogicalKeyboardKey.mediaFastForward) {
      _seekBy(seek);
    } else if (key == LogicalKeyboardKey.mediaRewind) {
      _seekBy(-seek);
    } else if (key == LogicalKeyboardKey.mediaTrackNext && hasNext) {
      _load(session.nextIndex);
    } else if (controls && !locked) {
      _scheduleHide(); // browsing the controls keeps them up
      // Nothing inside has focus yet (just opened): start on play/pause.
      if (!_keys.hasPrimaryFocus) return false;
      _focusControls();
    } else if (key == LogicalKeyboardKey.arrowLeft ||
        key == LogicalKeyboardKey.arrowRight) {
      _scrub(event);
    } else if (event is KeyDownEvent &&
        (key == LogicalKeyboardKey.select ||
            key == LogicalKeyboardKey.enter ||
            key == LogicalKeyboardKey.arrowUp ||
            key == LogicalKeyboardKey.arrowDown)) {
      if (key == LogicalKeyboardKey.select || key == LogicalKeyboardKey.enter) {
        switch (error == null
            ? session.ok(player.state.position, player.state.duration)
            : PlayPause()) {
          case PlayNext():
            _load(session.nextIndex);
            return true;
          case SkipTo(:final position):
            player.seek(position);
            return true;
          case PlayPause():
            player.playOrPause();
        }
      }
      setState(() {
        controls = true;
        locked = false;
      });
      _scheduleHide();
      WidgetsBinding.instance.addPostFrameCallback((_) => _focusControls());
    } else {
      return false;
    }
    return true;
  }

  void _setVolume(double v) {
    volume = v.clamp(0.0, 1.0);
    player.setVolume(volume).ignore();
    _hint(
      '${(volume * 100).round()}%',
      icon: volume == 0 ? Icons.volume_off_rounded : Icons.volume_up_rounded,
    );
  }

  void _nudgeVolume(double delta) => _setVolume(volume + delta);

  /// How far the desktop's bottom controls reach up the video: the floating skip and up next sit above them.
  static const _deskBarHeight = 150.0;

  static const _speeds = [.5, .75, 1.0, 1.25, 1.5, 1.75, 2.0];

  void _stepSpeed(int direction) {
    final i = _speeds.indexOf(rate);
    final next =
        _speeds[(i < 0 ? _speeds.indexOf(1.0) : i + direction).clamp(
          0,
          _speeds.length - 1,
        )];
    if (_press(() => player.setRate(next)) == null) return;
    setState(() => rate = next);
    _hint('$next×', icon: Icons.speed_rounded);
  }

  void _toggleFullscreen() => Pip.shown.value
      ? Pip.leave()
      : windowManager.isFullScreen().then((full) => setFullscreen(!full));

  /// The play button: plays or pauses and keeps the controls up. A click on the video only shows or hides them.
  void _click() {
    player.playOrPause();
    _showControls();
  }

  void _showControls() {
    if (!controls) setState(() => controls = true);
    _scheduleHide();
  }

  /// The pointer over the video: moving it brings the controls up and the wheel changes the volume. Still, the
  /// controls and the cursor go away while it plays.
  Widget _pointer(Widget child) => !isDesktop
      ? child
      // The party's chat panel, when open, beside it (see player/chat.dart).
      : _besideChat(
          Listener(
            onPointerSignal: (e) {
              if (e is PointerScrollEvent) {
                _nudgeVolume(e.scrollDelta.dy < 0 ? .05 : -.05);
              }
            },
            child: MouseRegion(
              cursor: controls || !player.state.playing
                  ? MouseCursor.defer
                  : SystemMouseCursors.none,
              onHover: (_) => _showControls(),
              child: child,
            ),
          ),
        );

  /// Desktop keyboard: space or K plays/pauses, left/right seek, up/down and the wheel change the volume, M mutes, [ and ]
  /// change the speed, N plays the next episode, T keeps the window on top, P shrinks it, F or F11 toggles fullscreen and Esc leaves it.
  bool _onDesktopKey(KeyEvent event) {
    if (event is KeyUpEvent || !mounted) return false;
    // Ctrl, Cmd and Alt combinations are the app's shortcuts (Alt+Left goes back, Cmd+[ too), not M or [ for the player.
    final keys = HardwareKeyboard.instance;
    if (keys.isMetaPressed || keys.isControlPressed || keys.isAltPressed) {
      return false;
    }
    if (error != null ||
        ModalRoute.of(context)?.isCurrent != true ||
        _scaffold.currentState?.isEndDrawerOpen == true) {
      return false;
    }
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.space || key == LogicalKeyboardKey.keyK) {
      if (event is KeyDownEvent) player.playOrPause();
    } else if (key == LogicalKeyboardKey.arrowLeft) {
      _seekBy(-Settings.seekSeconds);
    } else if (key == LogicalKeyboardKey.arrowRight) {
      _seekBy(Settings.seekSeconds);
    } else if (key == LogicalKeyboardKey.arrowUp ||
        key == LogicalKeyboardKey.arrowDown) {
      _nudgeVolume(key == LogicalKeyboardKey.arrowUp ? .05 : -.05);
    } else if (key == LogicalKeyboardKey.keyM) {
      if (event is KeyDownEvent) {
        if (volume > 0) _beforeMute = volume;
        _setVolume(volume > 0 ? 0 : _beforeMute);
      }
    } else if (key == LogicalKeyboardKey.bracketLeft ||
        key == LogicalKeyboardKey.bracketRight) {
      if (event is KeyDownEvent) {
        _stepSpeed(key == LogicalKeyboardKey.bracketRight ? 1 : -1);
      }
    } else if (key == LogicalKeyboardKey.keyZ ||
        key == LogicalKeyboardKey.keyX) {
      // As in mpv: Z shows the subtitles sooner, X later.
      _shiftSubtitles(
        Duration(milliseconds: key == LogicalKeyboardKey.keyX ? 100 : -100),
      );
    } else if (key == LogicalKeyboardKey.keyT) {
      if (event is KeyDownEvent) {
        _onTop = !_onTop;
        windowManager.setAlwaysOnTop(_onTop).ignore();
        _hint(
          _onTop ? 'Always on top' : 'Not on top',
          icon: Icons.picture_in_picture_alt_rounded,
        );
      }
    } else if (key == LogicalKeyboardKey.keyP && Pip.on) {
      if (event is! KeyDownEvent) return true;
      Pip.shown.value ? Pip.leave() : _enterPip();
    } else if (key == LogicalKeyboardKey.keyN && hasNext) {
      if (event is KeyDownEvent) _load(session.nextIndex);
    } else if (key == LogicalKeyboardKey.keyF ||
        key == LogicalKeyboardKey.f11) {
      if (event is KeyDownEvent) _toggleFullscreen();
    } else if (key == LogicalKeyboardKey.escape) {
      if (event is! KeyDownEvent) return false;
      if (Pip.shown.value) {
        Pip.leave();
        return true;
      }
      // Esc leaves fullscreen first; out of it, Esc is just Back.
      windowManager.isFullScreen().then((full) {
        if (full) {
          setFullscreen(false);
        } else if (mounted) {
          Navigator.maybePop(context);
        }
      });
    } else {
      return false;
    }
    return true;
  }

  /// Left/right: a step per press, or a scrub while held that lands on release (see [_onKey]).
  void _scrub(KeyEvent event) {
    final seek = Settings.seekSeconds;
    final step = event.logicalKey == LogicalKeyboardKey.arrowLeft
        ? -seek
        : seek;
    final held = event is KeyRepeatEvent
        ? session.hold(player.state.duration, step)
        : null;
    if (held != null) {
      _seekTarget.value = held;
      _showTimeline();
      _hint(formatDuration(held), icon: step > 0 ? _forwardIcon : _replayIcon);
    } else {
      _seekBy(step);
    }
  }

  @override
  void dispose() {
    _playFocus.dispose();
    _tvLabel.dispose();
    _keys.dispose();
    _controlsNode.dispose();
    _lifecycle.dispose();
    PlayerScreen.showing = false;
    nowPlaying.value = null;
    onRemoteSeek = null;
    _saveHistory();
    for (final sub in _subs) {
      sub.cancel();
    }
    _hideTimer?.cancel();
    _hintTimer?.cancel();
    _progressTimer?.cancel();
    _timelineTimer?.cancel();
    _stallTimer?.cancel();
    _seekHover.dispose();
    Pip.shown.removeListener(_pipChanged);
    Pip.onToggle = Pip.onClosed = null;
    Pip.update(wanted: false);
    Pip.leave().ignore();
    _hintNote.dispose();
    _progressNote.dispose();
    _volume.dispose();
    _seekTarget.dispose();
    _positionSecond.dispose();
    _upscaler?.dispose();
    _partyChanges?.cancel();
    _party?.detach();
    _partySession?.leave().ignore();
    player.dispose();
    PeerEngine.stopStream().ignore();
    if (Platform.isAndroid || Platform.isIOS) {
      ScreenBrightness().resetApplicationScreenBrightness();
    }
    if (isDesktop) {
      setPlayerTitle(null);
      setFullscreen(false).ignore();
      if (_onTop) windowManager.setAlwaysOnTop(false).ignore();
    }
    restoreOrientation();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    super.dispose();
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  /// [follow]: the party's host moved there; a guest's own move to another episode is refused.
  Future<void> _load(int i, {Duration? at, bool follow = false}) async {
    if (_guest && !follow && i != index) {
      return _hint(
        'The host picks the episode',
        icon: Icons.lock_outline_rounded,
      );
    }
    _saveHistory(); // where the outgoing episode stopped, before index moves on
    _stallTimer?.cancel();
    _stallRecoveries = 0;
    _stallReloadAt = null;
    setState(() {
      session.start(i);
      error = null;
      _skipsRequested = null;
    });
    if (isDesktop) {
      setPlayerTitle(
        '${titleOf(widget.media)} · Episode ${epNumber(session.episode.number)}',
      );
    }
    // The previous episode keeps emitting its (near-end) position while servers load, which would count the new one as watched.
    await player.stop();
    if (!mounted) return;
    try {
      final opened = await session.open(i, at: at);
      if (!mounted || opened == null) return;
      if (session.fellBackToSub) {
        _hint('Dub unavailable · playing Sub', icon: Icons.audiotrack_outlined);
      }
      Analytics.event('episode_play', {
        'media_id': widget.media['id'],
        'episode': episode.number,
        'source': _sourceName,
        'dub': session.playingDub,
        'downloaded': session.fromDownload,
      });
      if (supportsExternalPlayer && Settings.externalPlayer) {
        final stopped = await _playExternal(streams.first, at: opened.at);
        if (!mounted) return;
        if (stopped == null) {
          throw Exception('No video player app is installed');
        }
        return Navigator.pop(context);
      }
      await _play(streams.first, at: opened.at);
    } catch (e) {
      if (mounted && index == i) setState(() => error = e);
    }
  }

  /// When the site has nothing for this episode: pick another site, find the show and the same episode there, and
  /// play it from there.
  Future<void> _switchSite() async {
    final here = _sourceName;
    final sites = [
      for (final s in await Sites.all())
        if (s.name != here) s,
    ];
    if (!mounted) return;
    final picked = await pickOne<Source?>(context, 'Try another site', {
      for (final s in sites) s: s.name,
    }, null);
    if (picked == null || !mounted) return;
    final number = episode.number;
    setState(() => error = null);
    try {
      final episodes = await SiteListing(
        picked,
        widget.media,
        onChallenge: uiChallenge(context),
      ).episodes();
      final at = episodes.indexWhere((e) => e.number == number);
      if (at < 0) throw Exception('${picked.name} has no Episode $number');
      if (!mounted) return;
      _source = picked;
      _prefetched = null;
      _streamed = number; // a download of it didn't do
      _siteName = picked.name;
      _episodes = episodes;
      session = _newSession(at);
      await _load(at);
    } catch (e) {
      if (mounted) setState(() => error = e);
    }
  }

  /// The server playing failed before it got going. Aggregated sources often list dead servers, so move on to the
  /// next one before giving up with [e].
  void _serverFailed(Object e) {
    if (session.fallback() case final next?) {
      _hint(
        '${current!.label} failed · trying ${next.label}',
        icon: Icons.dns_rounded,
      );
      _play(next, at: _startAt);
    } else if (session.fromDownload && session.fetch != null) {
      _streamed = episode.number;
      _hint(
        "The download wouldn't play · streaming it",
        icon: Icons.cloud_outlined,
      );
      _load(index, at: _startAt);
    } else {
      setState(() => error = e);
    }
  }

  /// Never completes with an error: a server that fails before it loads falls back through [_serverFailed]
  /// (media_kit only), anything else shows the error. A call overtaken by a newer one drops its error.
  Future<void> _play(VideoStream stream, {Duration? at}) async {
    final generation = ++_playGeneration;
    _startAt = at;
    bool stale() =>
        !mounted || generation != _playGeneration || current != stream;
    setState(() => session.playing(stream));
    _party?.tick(); // the episode is open: a host tells the room
    var loaded = false;
    try {
      final address = await StreamAddress.instance.forPlayer(stream);
      if (stale()) return;
      if (_onMpv) {
        final heights = await configureQuality(
          address.url,
          quality == 0 ? Settings.streamQuality : quality,
        );
        if (stale()) return;
        // Only moves the cap: the playlist just read is still at hand (see [HlsProxy.configureQuality]).
        if (quality != 0 && !heights.contains(quality)) {
          quality = 0;
          await configureQuality(address.url, Settings.streamQuality);
          if (stale()) return;
        }
        setState(() => _desktopHeights = heights);
      }
      final pick = session.subtitleFor(stream);
      final shown = await player.load(
        address.url,
        headers: address.headers,
        hls: address.hls,
        start: at,
        subtitles: address.subtitles,
        audios: address.audios,
        subtitlesOff: pick.off,
        subtitleFile: pick.track?.label,
        audio: audio, // the one picked before, when this stream has one named alike
        rate: rate,
      );
      loaded = true;
      if (shown == null || stale()) return;
      // No subtitle file: the stream's own tracks, picked by the subtitle language rather than whatever the file marks.
      final own = shown == 'Auto'
          ? PlaybackSession.embeddedSubtitle(
              player.state.subtitles,
              Settings.subtitleLanguage,
              dub: session.dubbed,
            )
          : null;
      if (own != null) return await _setSubtitle(own, own.name);
      setState(() => subtitle = shown);
    } catch (e) {
      if (stale()) return;
      // A Cloudflare check is the site's, not a dead server: the error view offers to verify it.
      if (loaded || !_onMpv || e is CloudflareChallenge) {
        setState(() => error = e);
      } else {
        _serverFailed(e);
      }
    }
  }

  /// Hands [stream] to another video app and records where it stopped like our own player would. Returns that
  /// position (zero when the app doesn't report it), or null when no app can play it.
  Future<Duration?> _playExternal(VideoStream stream, {Duration? at}) async {
    if (!supportsExternalPlayer) return null;
    setState(() => session.current = stream);
    try {
      final address = await StreamAddress.instance.forExternalApp(stream);
      final result = await AndroidApp.playExternal(
        url: address.url,
        headers: address.headers, // MX Player only
        title: '${titleOf(widget.media)} · Episode ${epNumber(episode.number)}',
        position: at ?? Duration.zero,
        subtitles: [
          for (final s in address.subtitles) {'label': s.label, 'url': s.url},
        ],
      );
      final (:position, :duration) = PlaybackSession.externalStop(result);
      _checkWatched(position, duration);
      _saveHistory(position, duration);
      return position;
    } catch (e) {
      _hint(
        e is PlatformException
            ? e.message ?? 'No video player app'
            : 'Could not open video app',
        icon: Icons.error_outline,
      );
      return null;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _layoutUpscaler(); // the window resized or went fullscreen
  }

  bool get _hasAudios => player.state.audios.length > 1;

  /// Subtitles: off, the stream's own files, then the player's tracks.
  _Choice<Object> get _subtitleChoice {
    final options = PlaybackSession.subtitleOptions(
      current?.subtitles ?? const [],
      player.state.subtitles,
    );
    final delay = player.state.subtitleDelay;
    return _Choice(
      'Subtitles',
      {
        ...options,
        // Not a track: opens the timing panel, for subtitles out of step with the video.
        if (subtitle != 'Off')
          _syncOption: delay == Duration.zero
              ? 'Adjust timing…'
              : 'Adjust timing (${subtitleDelayLabel(delay)})…',
      },
      options.entries.where((e) => e.value == subtitle).firstOrNull?.key ??
          (subtitle == 'Off' ? 'off' : null),
      (picked) async {
        switch (picked) {
          case _syncOption:
            _openSync();
          case Subtitle s:
            if (await player.showSubtitleFile(s.label)) {
              if (mounted) setState(() => subtitle = s.label);
            } else if (mounted) {
              _hint(
                'Could not load ${s.label} subtitles',
                icon: Icons.subtitles_off_outlined,
              );
            }
          case SubtitleTrack t:
            await _setSubtitle(t, t.name);
          case 'off':
            await _setSubtitle(SubtitleTrack.off, 'Off');
        }
      },
    );
  }

  _Choice<SubtitleTrack> get _audioChoice {
    final tracks = player.state.audios;
    return _Choice(
      'Audio',
      {for (final t in tracks) t: t.name},
      tracks.where((t) => t.name == audio).firstOrNull ?? tracks.first,
      (t) async {
        await player.setAudioTrack(t);
        if (mounted) setState(() => audio = t.name);
      },
    );
  }

  /// The servers, switchable in place (keeps the position).
  _Choice<VideoStream> get _serverChoice => _Choice(
    'Server',
    {for (final s in streams) s: s.label},
    current!,
    (s) async {
      if (s != current && mounted) await _play(s, at: player.state.position);
    },
  );

  _Choice<int> get _qualityChoice => _Choice(
    'Quality',
    {0: 'Auto', for (final h in _qualities) h: '${h}p'},
    quality,
    (q) async {
      if (!mounted || _changingQuality || q == quality) return;
      setState(() => quality = q);
      if (_onMpv && current != null) {
        _changingQuality = true;
        final stream = current!;
        final generation = _playGeneration + 1;
        final wasPlaying = player.state.playing;
        final selectedSubtitle = subtitle;
        try {
          await _play(stream, at: player.state.position);
          if (!mounted || current != stream || generation != _playGeneration) {
            return;
          }
          if (selectedSubtitle == 'Off') {
            await _setSubtitle(SubtitleTrack.off, 'Off');
          } else if ((current?.subtitles.any(
                    (s) => s.label == selectedSubtitle,
                  ) ??
                  false) &&
              await player.showSubtitleFile(selectedSubtitle)) {
            if (mounted) setState(() => subtitle = selectedSubtitle);
          } else {
            final track = player.state.subtitles
                .where((t) => t.name == selectedSubtitle)
                .firstOrNull;
            if (track != null) await _setSubtitle(track, selectedSubtitle);
          }
          if (!wasPlaying && mounted && generation == _playGeneration) {
            await player.applyPause(); // as it was, not a press
          }
        } catch (e) {
          if (mounted && generation == _playGeneration) {
            setState(() => error = e);
          }
        } finally {
          _changingQuality = false;
        }
        return;
      }
      await player.setQuality(
        q == 0 ? Settings.streamQuality : q,
        exact: q != 0,
      );
    },
  );

  _Choice<double> get _speedChoice =>
      _Choice('Speed', {for (final r in _speeds) r: '$r×'}, rate, (r) async {
        if (!mounted) return;
        final asked = _press(() => player.setRate(r));
        if (asked == null) return;
        setState(() => rate = r);
        await asked;
      });

  /// [choice] as a sheet (a panel on TV).
  Future<void> _open<T>(_Choice<T> choice) async {
    final picked = await _pick(choice.title, choice.options, choice.selected);
    if (picked != null && mounted) await choice.pick(picked);
  }

  Future<void> _openSubtitles() => _open(_subtitleChoice);
  Future<void> _openAudio() => _open(_audioChoice);
  Future<void> _pickServer() => _open(_serverChoice);
  Future<void> _pickQuality() => _open(_qualityChoice);
  Future<void> _pickSpeed() => _open(_speedChoice);

  Future<void> _setSubtitle(SubtitleTrack track, String label) async {
    await player.setSubtitleTrack(track);
    if (mounted) setState(() => subtitle = label);
  }

  static const _syncOption = 'sync';

  /// Opens the subtitle timing panel over the playing video, with the controls up under it.
  void _openSync() {
    _hideTimer?.cancel();
    setState(() {
      _syncing = true;
      controls = true;
    });
  }

  void _closeSync() {
    setState(() => _syncing = false);
    _scheduleHide();
  }

  /// Moves the subtitles [step] later (earlier when negative), or back in step with [reset].
  void _shiftSubtitles(Duration step, {bool reset = false}) {
    final delay = reset
        ? Duration.zero
        : PlaybackSession.clampSubtitleDelay(player.state.subtitleDelay + step);
    player.setSubtitleDelay(delay);
    setState(() {});
    if (!_syncing) {
      _hint(
        'Subtitles ${subtitleDelayLabel(delay)}',
        icon: Icons.subtitles_outlined,
      );
    }
  }

  void _armStallWatchdog() {
    _stallTimer?.cancel();
    if (!mounted ||
        error != null ||
        current == null ||
        session.fromDownload ||
        !player.state.buffering ||
        !player.state.playing ||
        player.state.duration <= Duration.zero ||
        _stallRecoveries >= 3) {
      return;
    }
    final stuckAt = player.state.position;
    _stallTimer = Timer(const Duration(seconds: 15), () {
      if (!mounted ||
          error != null ||
          current == null ||
          !player.state.buffering ||
          !player.state.playing ||
          player.state.position != stuckAt) {
        return;
      }
      _recoverStall(stuckAt, 'Connection stalled · reconnecting');
    });
  }

  void _recoverStall(Duration at, String message) {
    _stallTimer?.cancel();
    _stallRecoveries++;
    _stallReloadAt = at;
    dropIdleConnections();
    if (current case final s?) HlsProxy.invalidateDeferred(s.url);
    _saveHistory();
    _hint(message, icon: Icons.refresh_rounded);
    _play(current!, at: at);
  }

  void _onPosition(Duration position) {
    if (position != _lastProgressPos) {
      _lastProgressPos = position;
      _stallTimer?.cancel();
      if (_stallReloadAt case final at?
          when position >= at + const Duration(seconds: 10)) {
        _stallRecoveries = 0;
        _stallReloadAt = null;
      }
    }
    session.progressed(position);
    _checkWatched(position, player.state.duration);
    _maybePrefetchNext(position, player.state.duration);
    // Off for a guest, whose host's skip arrives as a seek; the host's goes out to the room like a press.
    if ((_guest ? null : session.autoSkip(position)) case final skip?) {
      player.seek(skip.end);
      _hint('Skipped ${_skipName(skip.type)}');
    }
    if (session.dueForSave(position)) _saveHistory();
    if (position.inSeconds != _positionSecond.value.inSeconds) {
      _positionSecond.value = Duration(seconds: position.inSeconds);
      final state = (
        player.state.duration,
        player.state.heights,
        _upscaler?.tier,
        _onMpv,
      );
      if (state != _shownState) {
        _shownState = state;
        _refresh();
      } else if (mounted && _keysAstray) {
        _takeKeys();
      }
      _publish();
    }
  }

  /// What's playing, for the phone remote.
  void _publish() {
    if (current == null) return;
    final title = episode.title;
    nowPlaying.value = (
      title: titleOf(widget.media),
      episode:
          'Episode ${epNumber(episode.number)}${title == null ? '' : ' · $title'}',
      paused: !player.state.playing,
      position: player.state.position,
      duration: player.state.duration,
    );
  }

  void _checkWatched(Duration position, Duration duration) {
    if (session.reachedWatched(position, duration)) {
      Analytics.event('episode_watched', {
        'media_id': widget.media['id'],
        'episode': episode.number,
      });
      _syncProgress();
    }
  }

  /// Once the length is known, ask AniSkip; its community times replace the site's own when found.
  void _onDuration(Duration duration) {
    if (duration <= Duration.zero ||
        _skipsRequested == index ||
        Settings.skipMode == SkipMode.off) {
      return;
    }
    final requested = _skipsRequested = index;
    aniSkip(widget.media['idMal'], episode.number, duration).then((found) {
      if (mounted && index == requested && found.isNotEmpty) {
        setState(() => session.skips = found);
      }
    });
  }

  void _saveHistory([Duration? position, Duration? duration]) {
    position ??= player.state.position;
    duration ??= player.state.duration;
    if (current == null) return;
    WatchHistory.played(
      widget.media,
      source: _sourceName,
      episodes: _episodes,
      index: index,
      position: position,
      duration: duration,
      dub: session.playingDub,
      next: session.nextIndex,
    );
    // A download from the server reports too; offline, the next save sends the latest spot.
    if (_sourceName == 'Jellyfin' && episode.ref is String) {
      Jellyfin.saved()
          ?.report(episode.ref as String, position, duration)
          .catchError((Object _) {});
    }
  }

  Future<void> _syncProgress() async {
    final number = episode.number.toInt();
    switch (await Tracker.watched(widget.media, number)) {
      case SyncResult.skipped:
        break;
      case SyncResult.saved:
        _showProgressNotice(
          title: 'Progress updated',
          subtitle: 'Episode $number',
          icon: Icons.check_circle_rounded,
        );
      case SyncResult.queued:
        _showProgressNotice(
          title: 'Saved',
          subtitle: 'Syncs next time you open the app',
          icon: Icons.cloud_off_rounded,
        );
    }
  }

  void _showProgressNotice({
    required String title,
    required String subtitle,
    required IconData icon,
  }) {
    _progressTimer?.cancel();
    if (!mounted) return;
    _progressNote.value = (title: title, subtitle: subtitle, icon: icon);
    _progressTimer = Timer(const Duration(seconds: 3), () {
      if (mounted) _progressNote.value = null;
    });
  }

  void _scheduleHide() {
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(seconds: 3), () {
      if (mounted && player.state.playing && !_overControls && !_syncing) {
        setState(() => controls = false);
      }
    });
  }

  void _toggleControls() {
    setState(() => controls = !controls);
    if (controls) _scheduleHide();
  }

  void _hint(String text, {IconData? icon, bool sticky = false}) {
    _hintTimer?.cancel();
    if (!mounted) return;
    _hintNote.value = (text: text, icon: icon);
    if (!sticky) {
      _hintTimer = Timer(const Duration(milliseconds: 1500), () {
        if (mounted) _hintNote.value = null;
      });
    }
  }

  Duration _clamp(Duration t) =>
      PlaybackSession.clamp(t, player.state.duration);

  void _seekBy(int seconds) {
    HapticFeedback.selectionClick();
    final (:to, :total) = session.step(
      player.state.position,
      player.state.duration,
      seconds,
    );
    if (_press(() => player.seek(to)) == null) return;
    if (!controls) _showTimeline();
    _hint(
      total > 0 ? '+${total}s' : '${total}s',
      icon: total > 0 ? _forwardIcon : _replayIcon,
    );
  }

  void _verticalDrag(DragUpdateDetails d, Size size) {
    final delta = -d.delta.dy / (size.height * .8);
    if (d.localPosition.dx < size.width / 2) {
      if (!Platform.isAndroid && !Platform.isIOS) return;
      brightness = (brightness + delta).clamp(0.0, 1.0);
      ScreenBrightness().setApplicationScreenBrightness(brightness);
      _hint(
        '${(brightness * 100).round()}%',
        icon: Icons.brightness_6_rounded,
        sticky: true,
      );
    } else {
      volume = (volume + delta).clamp(0.0, 1.0);
      player.setVolume(volume).ignore();
      _hint(
        '${(volume * 100).round()}%',
        icon: volume == 0 ? Icons.volume_off_rounded : Icons.volume_up_rounded,
        sticky: true,
      );
    }
  }

  /// Lets a held (sticky) hint fade as usual; with none showing, shows nothing rather than an empty box.
  void _clearHint([Object? _]) {
    final note = _hintNote.value;
    if (note != null) _hint(note.text, icon: note.icon);
  }

  IconData get _replayIcon => switch (Settings.seekSeconds) {
    5 => Icons.replay_5_rounded,
    10 => Icons.replay_10_rounded,
    30 => Icons.replay_30_rounded,
    _ => Icons.replay_rounded,
  };

  IconData get _forwardIcon => switch (Settings.seekSeconds) {
    5 => Icons.forward_5_rounded,
    10 => Icons.forward_10_rounded,
    30 => Icons.forward_30_rounded,
    _ => Icons.forward_rounded,
  };

  /// The video, rebuilt only when the picture fit or the subtitles' height changes, however often the rest of the
  /// screen refreshes.
  Widget? _video;
  BoxFit? _videoFit;
  double? _videoSubtitleBottom, _videoSubtitleScale;

  Widget get _videoView {
    final setting = Settings.subtitleAppearance.bottom;
    // Over the controls while they show: roughly their bottom bar's height (TV, desktop, phone).
    final small = _small;
    final bottom = small
        ? 8.0
        : controls && !locked
        ? setting.clamp(
            isTv ? 190.0 : (isDesktop ? _deskBarHeight : 120.0),
            double.infinity,
          )
        : setting;
    final height = MediaQuery.sizeOf(context).height;
    // In the small window the subtitles shrink with the picture.
    final scale = small
        ? (height / (isDesktop ? 600 : 360)).clamp(.3, 1.0)
        : null;
    if (_video == null ||
        _videoFit != fit ||
        _videoSubtitleBottom != bottom ||
        _videoSubtitleScale != scale) {
      _videoFit = fit;
      _videoSubtitleBottom = bottom;
      _videoSubtitleScale = scale;
      _video = ExoVideo(
        player,
        fit: fit,
        subtitleBottom: bottom,
        subtitleStyle: Settings.subtitleAppearance.style(
          scale: scale ?? (isDesktop ? (height / 720).clamp(.8, 2.2) : 1),
        ),
      );
    }
    return _video!;
  }

  /// With the controls hidden, the remote's keys go to the player itself (see [_onKey]); whether something else has
  /// them.
  bool get _keysAstray =>
      (isTv || isDesktop) &&
      !controls &&
      !_syncing &&
      !_keys.hasPrimaryFocus &&
      !_typing;

  void _takeKeys() {
    if (mounted &&
        !controls &&
        ModalRoute.of(context)?.isCurrent == true &&
        _scaffold.currentState?.isEndDrawerOpen != true) {
      _keys.requestFocus();
    }
  }

  /// The app's theme with the controls' own buttons, made once per theme.
  ThemeData _themed(ThemeData app) {
    if (!identical(app, _appTheme)) {
      _appTheme = app;
      _controlsTheme = app.copyWith(
        iconButtonTheme: IconButtonThemeData(
          style: _onVideo(
            IconButton.styleFrom(
              foregroundColor: Colors.white,
              disabledForegroundColor: Colors.white30,
            ),
          ),
        ),
      );
    }
    return _controlsTheme;
  }

  ThemeData? _appTheme;
  late ThemeData _controlsTheme;

  @override
  Widget build(BuildContext context) {
    if (_keysAstray) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _takeKeys());
    }
    return Focus(
      focusNode: _keys,
      autofocus: isTv || isDesktop,
      onKeyEvent: (_, event) =>
          _onKey(event) ? KeyEventResult.handled : KeyEventResult.ignored,
      child: Theme(
        // Controls sit on video, so they're white whatever the theme's accents.
        data: _themed(Theme.of(context)),
        child: _player(context),
      ),
    );
  }

  Widget _player(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final position = player.state.position;
    final loading =
        error == null && (current == null || player.state.buffering);
    // A mouse clicks, wheels and hovers instead (see [_pointer]).
    final swipes = !isDesktop && !locked && Settings.swipeGestures;
    final hold = locked || isDesktop
        ? 'off'
        : _inParty && Settings.holdGesture != 'pause'
        ? 'off' // 2× would pull everyone along, or a guest out of step
        : Settings.holdGesture;

    // On TV, Back first hides the controls, like Netflix.
    return PopScope(
      // A host's way out ends the room for everyone: asked first (see player/party.dart).
      canPop: !(isTv && controls && !locked) && !_hosting && !_chatTakesBack,
      // Saved on the way out, not in dispose: the page underneath reloads history as soon as this pops.
      // Paused too, or it plays on through the exit animation over whatever comes next.
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _chatTakesBack) return _toggleChat();
        if (!didPop && _hosting && !(isTv && controls && !locked)) {
          _leaveHosting().ignore();
          return;
        }
        if (!didPop) return setState(() => controls = false);
        _saveHistory();
        player.applyPause(); // leaving isn't a press: a guest's doesn't pause the room
        // Rotate back now rather than after the route is gone, so the page underneath isn't shown sideways.
        restoreOrientation();
        SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
      },
      child: Scaffold(
        key: _scaffold,
        backgroundColor: Colors.black,
        // The party's chat bar sits over the keyboard; the video stays as it is behind them.
        resizeToAvoidBottomInset: false,
        endDrawerEnableOpenDragGesture: false, // horizontal swipes seek
        // Paused while the episodes are open, except on desktop, where you browse them as it plays.
        onEndDrawerChanged: isDesktop ? null : _onDialog,
        endDrawer: Drawer(
          width: 400,
          backgroundColor: Colors.transparent,
          elevation: 0,
          // A solid panel over the video, like every other.
          child: Panel(
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.horizontal(
                left: Radius.circular(nested(24)),
              ),
            ),
            color: scheme.surfaceContainerLow,
            child: _EpisodeList(
              episodes: _episodes,
              current: index,
              media: widget.media,
              dub: widget.dub,
              onSelect: (i) {
                _scaffold.currentState?.closeEndDrawer();
                if (i != index) _load(i);
              },
            ),
          ),
        ),
        body: _pointer(
          Stack(
            fit: StackFit.expand,
            children: _inWindow([
              _videoView,
              IgnorePointer(
                child: AnimatedOpacity(
                  opacity: controls && !locked ? 1 : 0,
                  duration: motionMs(context, 200),
                  child: const DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [
                          Color(0xB3000000),
                          Color(0x1A000000),
                          Color(0x1A000000),
                          Color(0xE6000000),
                        ],
                        stops: [0, .28, .6, 1],
                      ),
                    ),
                  ),
                ),
              ),
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: _toggleControls,
                onDoubleTapDown: locked
                    ? null
                    : (d) => doubleTapX = d.localPosition.dx,
                onDoubleTap: locked
                    ? null
                    : isDesktop
                    ? _toggleFullscreen
                    : () => _seekBy(
                        doubleTapX < size.width / 2
                            ? -Settings.seekSeconds
                            : Settings.seekSeconds,
                      ),
                onLongPressStart: hold == 'off'
                    ? null
                    : (_) {
                        HapticFeedback.mediumImpact();
                        if (hold == 'pause') {
                          heldPlaying = player.state.playing;
                          if (_press(player.pause) == null) {
                            heldPlaying = false;
                            return;
                          }
                          _hint(
                            'Paused · release to play',
                            icon: Icons.pause_rounded,
                            sticky: true,
                          );
                          return;
                        }
                        player.setRate(2);
                        setState(() => fastHeld = true);
                      },
                onLongPressEnd: hold == 'off'
                    ? null
                    : (_) {
                        if (hold == 'pause') {
                          if (heldPlaying) player.play();
                        } else {
                          player.setRate(rate);
                          setState(() => fastHeld = false);
                        }
                        _clearHint();
                      },
                onVerticalDragStart: !swipes || !Platform.isAndroid
                    ? null
                    // may have changed with the volume keys
                    : (_) => AndroidApp.volume()
                          .then((v) => volume = v ?? volume)
                          .ignore(),
                onVerticalDragUpdate: !swipes
                    ? null
                    : (d) => _verticalDrag(d, size),
                onVerticalDragEnd: !swipes ? null : _clearHint,
                onHorizontalDragStart: !swipes
                    ? null
                    : (_) => _seekTarget.value = player.state.position,
                onHorizontalDragUpdate: !swipes
                    ? null
                    : (d) {
                        final target = _seekTarget.value = _clamp(
                          _seekTarget.value! +
                              Duration(
                                milliseconds: (d.delta.dx * 250).round(),
                              ),
                        );
                        final diff = (target - player.state.position).inSeconds;
                        _hint(
                          '${formatDuration(target)}  (${diff >= 0 ? '+' : ''}${diff}s)',
                          sticky: true,
                        );
                      },
                onHorizontalDragEnd: !swipes
                    ? null
                    : (_) {
                        player.seek(_seekTarget.value!);
                        _seekTarget.value = null;
                        _clearHint();
                      },
              ),
              // Keyed: unkeyed, the spinner or the 2× badge coming and going would remount the controls after them.
              if (loading)
                const IgnorePointer(
                  key: ValueKey('loading'),
                  child: Center(
                    child: CircularProgressIndicator(color: Colors.white),
                  ),
                ),
              if (fastHeld)
                const IgnorePointer(
                  key: ValueKey('fast'),
                  child: Align(
                    alignment: Alignment(0, -.85),
                    child: _FastForward(),
                  ),
                ),
              IgnorePointer(
                child: ValueListenableBuilder(
                  valueListenable: _hintNote,
                  builder: (context, note, _) => note == null
                      ? const SizedBox.shrink()
                      : Align(
                          alignment: const Alignment(0, -.6),
                          child: DecoratedBox(
                            // Dark in every theme: it sits on the video, and its text is white.
                            decoration: BoxDecoration(
                              color: Colors.black.withValues(alpha: .7),
                              borderRadius: BorderRadius.circular(radiusLarge),
                            ),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 20,
                                vertical: 12,
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  if (note.icon != null) ...[
                                    Icon(
                                      note.icon,
                                      size: 20,
                                      color: Colors.white,
                                    ),
                                    const SizedBox(width: 8),
                                  ],
                                  Text(
                                    note.text,
                                    style: const TextStyle(
                                      fontSize: 14,
                                      fontWeight: FontWeight.w600,
                                      color: Colors.white,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                ),
              ),
              IgnorePointer(
                key: const ValueKey('progress-notice'),
                child: _ProgressOverlay(
                  note: _progressNote,
                  controls: controls,
                ),
              ),
              // Keyed too (see there): the party's indicator comes and goes with the controls, and its chat with the party.
              if (_inParty && (!controls || locked)) _partyIndicator(),
              ?_chatOverlay(size),
              IgnorePointer(
                // Keyed itself as well, so nothing coming and going ahead of it can remount it.
                key: const ValueKey('controls'),
                ignoring: !controls,
                // Hidden controls can't hold D-pad focus.
                child: ExcludeFocus(
                  excluding: !controls,
                  child: AnimatedOpacity(
                    opacity: controls ? 1 : 0,
                    duration: motionMs(context, 200),
                    // The seek bar and times repaint every second, the subtitles at each line: neither repaints the other.
                    child: RepaintBoundary(
                      child: Focus(
                        focusNode: _controlsNode,
                        child: _Shown(
                          controls,
                          child: locked
                              ? _lockedOverlay()
                              : isTv
                              ? _tvOverlay(position, loading)
                              : isDesktop
                              ? _deskOverlay(position, loading)
                              : _overlay(position, loading),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              if (_timelineShown && !controls && !locked && error == null)
                Positioned(
                  left: isTv ? tvMargin : 16,
                  right: isTv ? tvMargin : 16,
                  bottom: isTv ? 24 : 16,
                  child: IgnorePointer(
                    child: SafeArea(top: false, child: _timeline(position)),
                  ),
                ),
              _OnTick(_positionSecond, _offer),
              ?_tvReactions(),
              ..._chatBar(),
              if (_syncing && error == null)
                Align(
                  key: const ValueKey('sync'),
                  alignment: const Alignment(0, .3),
                  child: _SubtitleSync(
                    delay: player.state.subtitleDelay,
                    onStep: _shiftSubtitles,
                    onReset: () => _shiftSubtitles(Duration.zero, reset: true),
                    onClose: _closeSync,
                  ),
                ),
              if (error != null) _errorView(),
            ]),
          ),
        ),
      ),
    );
  }

  /// The next episode's card, else the skip for the range playing, over the video.
  Widget _offer(BuildContext context) {
    // On desktop they stay with the controls up, lifted over the bar: reaching for them with the pointer brings the
    // controls up. Elsewhere the controls have their own.
    if (locked || !isDesktop && controls) return const SizedBox.shrink();
    final position = player.state.position;
    if (_upNext(position) case final upNext?) {
      return AnimatedPositioned(
        duration: motionMs(context, 200),
        right: isTv ? tvMargin : 24,
        bottom: isTv ? 32 : (controls ? _deskBarHeight : 24),
        // OK takes the offer on TV (see _onKey), so it never holds focus.
        child: ExcludeFocus(excluding: isTv, child: upNext),
      );
    }
    final skip = session.skipButton(position);
    if (skip == null) return const SizedBox.shrink();
    return AnimatedPositioned(
      duration: motionMs(context, 200),
      right: isTv ? tvMargin : 24,
      bottom: isTv ? 48 : (controls ? _deskBarHeight : 32),
      child: ExcludeFocus(
        excluding: isTv,
        // The theme's accent, as the app's other main actions.
        child: FilledButton.icon(
          onPressed: () => player.seek(skip.end),
          icon: const Icon(Icons.fast_forward_rounded),
          label: Text('Skip ${_skipName(skip.type)}${isTv ? ' · OK' : ''}'),
        ),
      ),
    );
  }

  /// What's over the video, or in the small window only the video and what that has of its own. The video stays first
  /// either way, so it plays on.
  List<Widget> _inWindow(List<Widget> all) =>
      !_small ? all : [all.first, if (isDesktop) _deskPipOverlay()];

  /// Whether the window is the small one, which on desktop it still is for a moment after it was told to grow: the
  /// whole player's controls wouldn't fit yet.
  bool get _small =>
      Pip.shown.value || isDesktop && MediaQuery.sizeOf(context).width < 600;

  void _pipChanged() {
    if (!mounted) return;
    // A menu or the episodes left open would fill the window.
    if (Pip.shown.value) {
      _scaffold.currentState?.closeEndDrawer();
      final here = ModalRoute.of(context);
      if (here != null) Navigator.of(context).popUntil((r) => r == here);
    }
    setState(() {});
    if (Pip.shown.value) return;
    _showControls();
    // Android brings its bars back with the full app.
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
  }

  void _updatePip() => Pip.update(
    wanted: Pip.on,
    playing: player.state.playing,
    picture: player.state.size,
  );

  Future<void> _enterPip() async {
    try {
      if (await Pip.enter(player.state.size) || !mounted) return;
      showError(
        context,
        "Picture in picture is off for AniView in your phone's settings",
      );
    } catch (e) {
      if (mounted) showError(context, e);
    }
  }

  Widget _pipButton() => IconButton(
    tooltip: 'Picture in picture${isDesktop ? '  (P)' : ''}',
    icon: const Icon(Icons.picture_in_picture_alt_rounded),
    onPressed: current == null ? null : _enterPip,
  );

  /// Offers the next episode during the outro or the last 20 seconds; cancelling also stops auto-play.
  Widget? _upNext(Duration position) {
    if (error != null) return null;
    final offer = session.upNext(position, player.state.duration);
    if (offer == null) return null;
    final (:next, :remaining, :countdown) = offer;
    return SizedBox(
      width: 340,
      child: Material(
        color: const Color(0xE6141218),
        borderRadius: BorderRadius.circular(nested(8)),
        clipBehavior: Clip.antiAlias,
        child: Row(
          children: [
            SizedBox(
              width: 120,
              child: AspectRatio(
                aspectRatio: 16 / 9,
                child: Artwork(
                  next.thumbnail,
                  placeholder: Center(
                    child: Text(
                      epNumber(next.number),
                      style: const TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w600,
                        color: Colors.white54,
                      ),
                    ),
                  ),
                ),
              ),
            ),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 8, 8, 4),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      countdown
                          ? 'Next in ${remaining.inSeconds}s'
                          : 'Up next${isTv ? ' · press OK' : ''}',
                      style: TextStyle(
                        fontSize: 12,
                        color: Theme.of(context).colorScheme.primary,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    Text(
                      'Episode ${epNumber(next.number)}${next.title == null ? '' : ' · ${next.title}'}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    if (!isTv)
                      SizedBox(
                        width: double.infinity,
                        child: Wrap(
                          alignment: WrapAlignment.end,
                          children: [
                            TextButton(
                              onPressed: () => setState(
                                () => session.upNextDismissed = true,
                              ),
                              child: const Text('Cancel'),
                            ),
                            TextButton(
                              onPressed: () => _load(session.nextIndex),
                              child: const Text('Play now'),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _lockedOverlay() => SafeArea(
    child: Align(
      alignment: Alignment.centerLeft,
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: IconButton.filledTonal(
          tooltip: 'Unlock',
          iconSize: 28,
          icon: const Icon(Icons.lock_rounded),
          onPressed: () {
            setState(() => locked = false);
            _scheduleHide();
          },
        ),
      ),
    ),
  );

  void _openEpisodes() {
    if (!isTv) return _scaffold.currentState?.openEndDrawer();
    _paused(
      () => showDialog(
        context: context,
        builder: (context) => PanelDialog(
          child: SizedBox(
            width: 600,
            height: MediaQuery.sizeOf(context).height * .8,
            child: _EpisodeList(
              episodes: _episodes,
              current: index,
              media: widget.media,
              dub: widget.dub,
              onSelect: (i) {
                Navigator.pop(context);
                if (i != index) _load(i);
              },
            ),
          ),
        ),
      ),
    );
  }

  /// A choice from a sheet (a panel on TV), with the controls kept up meanwhile.
  Future<T?> _pick<T>(String title, Map<T, String> options, T current) async {
    _hideTimer?.cancel();
    final picked = await _paused(
      () => pickOne(context, title, options, current),
    );
    _scheduleHide();
    return picked;
  }

  /// Whether the video was playing when a dialog or the episode drawer paused it.
  bool _openedPlaying = false;

  /// Pauses while [open]'s dialog or sheet is up, and plays on afterwards if it was playing.
  Future<T> _paused<T>(Future<T> Function() open) async {
    _onDialog(true);
    try {
      return await open();
    } finally {
      _onDialog(false);
    }
  }

  void _onDialog(bool open) {
    if (_inParty) return; // a menu mustn't pause the whole room
    if (open) {
      _openedPlaying = player.state.playing;
      if (_openedPlaying) player.pause();
    } else if (_openedPlaying && mounted) {
      _openedPlaying = false;
      player.play();
    }
  }

  /// The server playing, switchable in place (keeps the position).
  Widget? _serverButton() {
    if (!_canSwitchServer) return null;
    return TextButton.icon(
      style: _onVideo(TextButton.styleFrom(foregroundColor: Colors.white)),
      onPressed: _pickServer,
      icon: const Icon(Icons.dns_outlined),
      label: Text(current!.label),
    );
  }

  bool get _canSwitchServer => streams.length > 1 && streams.contains(current);

  List<int> get _qualities => _onMpv
      ? _desktopHeights
      : player.state.heights.where((h) => h >= 480).toList();

  String get _qualityLabel => quality == 0 ? 'Auto' : '${quality}p';

  Widget? _qualityButton() => _qualities.length < 2
      ? null
      : TextButton.icon(
          style: _onVideo(TextButton.styleFrom(foregroundColor: Colors.white)),
          onPressed: _pickQuality,
          icon: const Icon(Icons.high_quality_rounded),
          label: Text(_qualityLabel),
        );

  Widget _speedButton() => TextButton.icon(
    style: _onVideo(TextButton.styleFrom(foregroundColor: Colors.white)),
    onPressed: _pickSpeed,
    icon: const Icon(Icons.speed_rounded),
    label: Text('$rate×'),
  );

  IconData get _fitIcon => switch (fit) {
    BoxFit.cover => Icons.crop_free_rounded,
    BoxFit.fill => Icons.open_in_full_rounded,
    _ => Icons.fit_screen_rounded,
  };

  /// Fit, fill (crop) or stretch, a tap each.
  void _cycleFit() {
    final next = switch (fit) {
      BoxFit.contain => BoxFit.cover,
      BoxFit.cover => BoxFit.fill,
      _ => BoxFit.contain,
    };
    setState(() => fit = next);
    _hint(pictureFits[next]!, icon: Icons.aspect_ratio_rounded);
  }

  Widget _fitButton() => IconButton(
    tooltip: 'Picture · ${pictureFits[fit]}',
    icon: Icon(_fitIcon),
    onPressed: _cycleFit,
  );

  Future<void> _openExternal() async {
    if (!supportsExternalPlayer || current == null) return;
    final generation = _playGeneration;
    final wasPlaying = player.state.playing;
    await player.pause();
    final at = await _playExternal(current!, at: player.state.position);
    if (!mounted || generation != _playGeneration) return;
    if (at != null && at > Duration.zero) await player.seek(at);
    if (at == null && wasPlaying) await player.play();
  }

  bool get _hasSubtitles =>
      (current?.subtitles.isNotEmpty ?? false) ||
      player.state.subtitles.isNotEmpty;

  /// Episodes, subtitles and handing off to another app.
  List<Widget> _menus() {
    return [
      if (_episodes.length > 1)
        IconButton(
          tooltip: 'Episodes',
          icon: const Icon(Icons.video_library_outlined),
          onPressed: _openEpisodes,
        ),
      if (_hasSubtitles)
        IconButton(
          tooltip: 'Subtitles · $subtitle',
          icon: Icon(
            subtitle == 'Off'
                ? Icons.subtitles_off_outlined
                : Icons.subtitles_outlined,
          ),
          onPressed: _openSubtitles,
        ),
      if (_hasAudios)
        IconButton(
          tooltip: 'Audio · ${audio ?? 'Auto'}',
          icon: const Icon(Icons.audiotrack_outlined),
          onPressed: _openAudio,
        ),
      if (supportsExternalPlayer)
        IconButton(
          tooltip: 'Open in another app',
          icon: const Icon(Icons.open_in_new_rounded),
          onPressed: current == null ? null : _openExternal,
        ),
    ];
  }

  Widget _titles({required bool tv}) {
    final title = episode.title;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          titleOf(widget.media),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: tv ? 14 : 12, color: Colors.white70),
        ),
        Text(
          'Episode ${epNumber(episode.number)}${title == null ? '' : ' · $title'}',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: tv ? 28 : 18,
            fontWeight: FontWeight.w600,
            color: Colors.white,
          ),
        ),
        if (tv)
          Text(
            '$_sourceName${current == null ? '' : ' · ${current!.label}'}',
            style: const TextStyle(fontSize: 12, color: Colors.white54),
          ),
      ],
    );
  }

  /// The skip for the range being played, else a fixed jump forward. On desktop the floating skip stays up over
  /// the controls, so this one only jumps then.
  Widget _skipButton(Duration _) => _OnTick(_positionSecond, (context) {
    final position = player.state.position;
    final skip =
        Settings.skipMode == SkipMode.off ||
            (isDesktop && session.skipButton(position) != null)
        ? null
        : session.activeSkip(position);
    return TextButton.icon(
      style: _onVideo(TextButton.styleFrom(foregroundColor: Colors.white)),
      onPressed: skip == null
          ? () => _seekBy(Settings.skipSeconds)
          : () => player.seek(skip.end),
      icon: const Icon(Icons.double_arrow_rounded),
      label: Text(
        skip == null
            ? '+${Settings.skipSeconds}s'
            : 'Skip ${_skipName(skip.type)}',
      ),
    );
  });

  /// The position, the seek bar and the length. Rebuilt alone as it plays and while scrubbing (see [_scrubbed]).
  Widget _timeline(Duration _) {
    const tabular = TextStyle(
      color: Colors.white,
      fontFeatures: [FontFeature.tabularFigures()],
    );
    return _scrubbed((shown) {
      final duration = player.state.duration;
      return Row(
        children: [
          Text(formatDuration(shown), style: tabular),
          Expanded(child: ExcludeFocus(child: _seekBar(shown, duration))),
          Text(formatDuration(duration), style: tabular),
        ],
      );
    });
  }

  /// [build] with the time to show: the scrub target, else where it plays. Read live, not the build's position:
  /// letting go of a scrub rebuilds only this, and [ExoPlayer.seek] has already moved the position there.
  Widget _scrubbed(Widget Function(Duration shown) build) =>
      _OnTick(_clock, (_) => build(_seekTarget.value ?? player.state.position));

  /// Names the focused TV control, between the times under the seek bar.
  final _tvLabel = ValueNotifier<String>('');

  /// TV: the show and episode on a card at the top left; along the bottom a thin seek bar (it takes focus:
  /// left/right on it scrub), the time played and left either side of the focused control's name, and one centred
  /// row of controls, play the largest. No lock or gestures, which are for touch.
  Widget _tvOverlay(Duration position, bool loading) {
    final title = episode.title;
    const tabular = TextStyle(
      color: Colors.white,
      fontSize: 16,
      fontFeatures: [FontFeature.tabularFigures()],
    );
    Widget control(
      IconData icon,
      String label,
      VoidCallback? onPressed, {
      bool big = false,
      FocusNode? focusNode,
    }) => _TvControl(
      icon: icon,
      label: label,
      onPressed: onPressed == null
          ? null
          : () {
              onPressed();
              _scheduleHide();
            },
      big: big,
      focusNode: focusNode,
      labels: _tvLabel,
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(tvMargin, 24, tvMargin, 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Align(
            alignment: Alignment.topLeft,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: scheme.surfaceContainerHigh,
                borderRadius: BorderRadius.circular(radiusLarge),
              ),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(20, 14, 24, 14),
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    maxWidth: MediaQuery.sizeOf(context).width * .45,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        titleOf(widget.media),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 24,
                          fontWeight: FontWeight.w600,
                          color: Colors.white,
                        ),
                      ),
                      Text(
                        'Episode ${epNumber(episode.number)}${title == null ? '' : ': $title'}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 16,
                          color: Colors.white70,
                        ),
                      ),
                      Text(
                        '$_sourceName${current == null ? '' : ' · ${current!.label}'}',
                        style: const TextStyle(
                          fontSize: 12,
                          color: Colors.white54,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          const Spacer(),
          // The skip for the range playing, where the eye already is.
          _OnTick(_positionSecond, (_) {
            final skip = Settings.skipMode == SkipMode.off
                ? null
                : session.activeSkip(player.state.position);
            if (skip == null) return const SizedBox.shrink();
            return Align(
              alignment: Alignment.centerRight,
              child: Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: control(
                  Icons.double_arrow_rounded,
                  'Skip ${_skipName(skip.type)}',
                  () => player.seek(skip.end),
                ),
              ),
            );
          }),
          Focus(
            onFocusChange: (v) {
              if (v) _tvLabel.value = 'Seek · Left or right';
            },
            onKeyEvent: (_, event) {
              final key = event.logicalKey;
              if (event is KeyUpEvent ||
                  (key != LogicalKeyboardKey.arrowLeft &&
                      key != LogicalKeyboardKey.arrowRight)) {
                return KeyEventResult
                    .ignored; // releases land the scrub in _onKey
              }
              _scheduleHide();
              _scrub(event);
              return KeyEventResult.handled;
            },
            child: Builder(
              builder: (context) {
                final focused = Focus.of(context).hasPrimaryFocus;
                // Thin until it's the thing being moved.
                return AnimatedScale(
                  scale: focused ? 1 : .98,
                  duration: motionMs(context, 150),
                  child: AnimatedOpacity(
                    opacity: focused ? 1 : .85,
                    duration: motionMs(context, 150),
                    child: ExcludeFocus(
                      child: _scrubbed(
                        (shown) => _seekBar(shown, player.state.duration),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Row(
              children: [
                _scrubbed(
                  (shown) => Text(formatDuration(shown), style: tabular),
                ),
                Expanded(
                  child: ValueListenableBuilder(
                    valueListenable: _tvLabel,
                    builder: (context, label, _) => AnimatedSwitcher(
                      duration: motionMs(context, 150),
                      child: Text(
                        label,
                        key: ValueKey(label),
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 16,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                  ),
                ),
                _scrubbed((shown) {
                  final duration = player.state.duration;
                  return Text(
                    duration > Duration.zero
                        ? '-${formatDuration(duration - shown)}'
                        : '',
                    style: tabular,
                  );
                }),
              ],
            ),
          ),
          const SizedBox(height: 16),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              control(
                Icons.skip_previous_rounded,
                'Previous episode',
                index > 0 ? () => _load(index - 1) : null,
              ),
              control(
                Icons.fast_rewind_rounded,
                'Back ${Settings.seekSeconds}s',
                () => _seekBy(-Settings.seekSeconds),
              ),
              if (loading)
                const SizedBox(width: _TvControl.bigSize + 16)
              else
                control(
                  player.state.playing
                      ? Icons.pause_rounded
                      : Icons.play_arrow_rounded,
                  player.state.playing ? 'Pause' : 'Play',
                  player.playOrPause,
                  big: true,
                  focusNode: _playFocus,
                ),
              control(
                Icons.fast_forward_rounded,
                'Forward ${Settings.skipSeconds}s',
                () => _seekBy(Settings.skipSeconds),
              ),
              control(
                Icons.skip_next_rounded,
                'Next episode',
                hasNext ? () => _load(session.nextIndex) : null,
              ),
              const SizedBox(width: 24),
              if (_partyKey(episode.number) != null)
                control(Icons.groups_outlined, _partyLabel, _watchTogether),
              if (_episodes.length > 1)
                control(
                  Icons.video_library_outlined,
                  'Episodes',
                  _openEpisodes,
                ),
              if (_hasSubtitles)
                control(
                  subtitle == 'Off'
                      ? Icons.subtitles_off_outlined
                      : Icons.subtitles_outlined,
                  'Subtitles · $subtitle',
                  _openSubtitles,
                ),
              if (_hasAudios)
                control(
                  Icons.audiotrack_outlined,
                  'Audio · ${audio ?? 'Auto'}',
                  _openAudio,
                ),
              if (_canSwitchServer)
                control(
                  Icons.dns_outlined,
                  'Server · ${current!.label}',
                  _pickServer,
                ),
              if (_qualities.length > 1)
                control(
                  Icons.high_quality_rounded,
                  'Quality · $_qualityLabel',
                  _pickQuality,
                ),
              control(Icons.speed_rounded, 'Speed · $rate×', _pickSpeed),
              if (_offersUpscaling)
                control(
                  Icons.auto_awesome_outlined,
                  'Upscaling · $_upscaleLabel',
                  () => _open(_upscaleChoice),
                ),
              control(_fitIcon, 'Picture · ${pictureFits[fit]}', _cycleFit),
              if (supportsExternalPlayer)
                control(
                  Icons.open_in_new_rounded,
                  'Open in another app',
                  current == null ? null : _openExternal,
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _overlay(Duration position, bool loading) => SafeArea(
    child: Padding(
      padding: const EdgeInsets.fromLTRB(8, 4, 8, 4),
      child: Column(
        children: [
          Row(
            children: [
              IconButton(
                tooltip: 'Back',
                icon: const Icon(Icons.arrow_back_rounded),
                onPressed: () => Navigator.maybePop(context),
              ),
              const SizedBox(width: 4),
              Expanded(child: _titles(tv: false)),
              _partyButton(),
              if (_inParty) _chatButton(),
              if (Pip.on) _pipButton(),
              ..._menus(),
            ],
          ),
          const Spacer(),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              _RoundButton(
                Icons.skip_previous_rounded,
                index > 0 ? () => _load(index - 1) : null,
                tooltip: 'Previous episode',
              ),
              const SizedBox(width: 32),
              _RoundButton(
                _replayIcon,
                () => _seekBy(-Settings.seekSeconds),
                tooltip: 'Back ${Settings.seekSeconds}s',
              ),
              const SizedBox(width: 32),
              loading
                  ? const SizedBox(width: 80, height: 80)
                  : _RoundButton(
                      player.state.playing
                          ? Icons.pause_rounded
                          : Icons.play_arrow_rounded,
                      () {
                        player.playOrPause();
                        _scheduleHide();
                      },
                      tooltip: player.state.playing ? 'Pause' : 'Play',
                      big: true,
                      focusNode: _playFocus,
                    ),
              const SizedBox(width: 32),
              _RoundButton(
                _forwardIcon,
                () => _seekBy(Settings.seekSeconds),
                tooltip: 'Forward ${Settings.seekSeconds}s',
              ),
              const SizedBox(width: 32),
              _RoundButton(
                Icons.skip_next_rounded,
                hasNext ? () => _load(session.nextIndex) : null,
                tooltip: 'Next episode',
              ),
            ],
          ),
          const Spacer(),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: _timeline(position),
          ),
          Row(
            children: [
              IconButton(
                tooltip: 'Lock controls',
                icon: const Icon(Icons.lock_open_rounded),
                onPressed: () => setState(() => locked = true),
              ),
              _skipButton(position),
              const Spacer(),
              ?_serverButton(),
              ?_qualityButton(),
              _speedButton(),
              ?_upscaleButton(),
              _fitButton(),
            ],
          ),
        ],
      ),
    ),
  );

  /// A slider with the intro (amber) and outro (sky) ranges drawn over its track.
  Widget _seekBar(Duration shown, Duration duration) => LayoutBuilder(
    builder: (context, constraints) {
      final max = duration.inMilliseconds.toDouble().clamp(
        1.0,
        double.infinity,
      );
      const inset = 16.0; // the slider insets its track by the overlay radius
      final track = constraints.maxWidth - inset * 2;
      double fraction(Duration d) =>
          (d.inMilliseconds / duration.inMilliseconds)
              .clamp(0.0, 1.0)
              .toDouble();
      return MouseRegion(
        onHover: isDesktop
            ? (e) => _seekHover.value = ((e.localPosition.dx - inset) / track)
                  .clamp(0.0, 1.0)
            : null,
        onExit: isDesktop ? (_) => _seekHover.value = null : null,
        child: Stack(
          alignment: Alignment.centerLeft,
          clipBehavior: Clip.none,
          children: [
            SliderTheme(
              data: SliderTheme.of(context).copyWith(
                trackHeight: 4,
                activeTrackColor: Theme.of(context).colorScheme.primary,
                thumbColor: Colors.white,
                thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
                overlayShape: const RoundSliderOverlayShape(
                  overlayRadius: inset,
                ),
                secondaryActiveTrackColor: Colors.white38,
                inactiveTrackColor: Colors.white24,
              ),
              child: Slider(
                max: max,
                value: shown.inMilliseconds.toDouble().clamp(0, max),
                secondaryTrackValue: player.state.buffer.inMilliseconds
                    .toDouble()
                    .clamp(0, max),
                onChangeStart: (_) => _hideTimer?.cancel(),
                onChanged: (v) =>
                    _seekTarget.value = Duration(milliseconds: v.round()),
                onChangeEnd: (v) {
                  player.seek(Duration(milliseconds: v.round()));
                  _seekTarget.value = null;
                  _scheduleHide();
                },
              ),
            ),
            if (duration > Duration.zero)
              for (final s in skips.where((s) => s.type != SkipType.recap))
                Positioned(
                  left: inset + track * fraction(s.start),
                  width: track * (fraction(s.end) - fraction(s.start)),
                  child: IgnorePointer(
                    child: Container(
                      height: 4,
                      decoration: BoxDecoration(
                        color:
                            (s.type == SkipType.intro
                                    ? const Color(0xFFFFC857)
                                    : const Color(0xFF7DD3FC))
                                .withValues(alpha: .9),
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                ),
            // Desktop: the time under the pointer.
            if (isDesktop && duration > Duration.zero)
              ValueListenableBuilder(
                valueListenable: _seekHover,
                builder: (context, at, _) => at == null
                    ? const SizedBox()
                    : Positioned(
                        left: inset + track * at - 28,
                        bottom: 36,
                        width: 56,
                        child: IgnorePointer(
                          child: Text(
                            formatDuration(duration * at),
                            textAlign: TextAlign.center,
                            style: const TextStyle(
                              color: Colors.white,
                              fontWeight: FontWeight.w600,
                              shadows: [Shadow(blurRadius: 6)],
                            ),
                          ),
                        ),
                      ),
              ),
          ],
        ),
      );
    },
  );

  Widget _errorView() {
    final challenge = error is CloudflareChallenge;
    return ColoredBox(
      color: Colors.black87,
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.error_outline_rounded,
                size: 48,
                color: Theme.of(context).colorScheme.error,
              ),
              const SizedBox(height: 16),
              const Text(
                "Couldn't play this episode",
                style: TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w600,
                  color: Colors.white,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                friendlyError(error!),
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white70),
              ),
              const SizedBox(height: 24),
              Wrap(
                spacing: 12,
                runSpacing: 12,
                alignment: WrapAlignment.center,
                children: [
                  OutlinedButton(
                    onPressed: () => Navigator.pop(context),
                    child: const Text('Back'),
                  ),
                  FilledButton(
                    autofocus: isTv,
                    onPressed: () => _load(index),
                    child: Text(challenge ? 'Verify' : 'Try again'),
                  ),
                  if (_source != null && !challenge)
                    FilledButton.tonal(
                      onPressed: _switchSite,
                      child: const Text('Try another site'),
                    ),
                  if (hasNext)
                    FilledButton.tonal(
                      onPressed: () => _load(session.nextIndex),
                      child: const Text('Next episode'),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// The episodes in the order chosen on the details page (a shared setting), with a jump-to-number field for long
/// shows. Opens on the one playing.
class _EpisodeList extends StatefulWidget {
  const _EpisodeList({
    required this.episodes,
    required this.current,
    required this.media,
    required this.dub,
    required this.onSelect,
  });

  final List<Episode> episodes;
  final int current;
  final Map media;

  /// The audio chosen.
  final bool dub;
  final ValueChanged<int> onSelect;

  @override
  State<_EpisodeList> createState() => _EpisodeListState();
}

class _EpisodeListState extends State<_EpisodeList> {
  static const _extent = 88.0;
  static const _jumpAt = 50; // shorter lists are quick to scroll
  bool newestFirst = Settings.newestFirst;
  late final scroll = ScrollController(
    initialScrollOffset: _offsetOf(widget.current),
  );

  /// Row of episode [i] in the current order.
  int _row(int i) => EpisodePlan.rowFor(i, widget.episodes.length, newestFirst);

  double _offsetOf(int i) =>
      EpisodePlan.offsetFor(i, widget.episodes.length, newestFirst, _extent);

  void _jump(String text) {
    final i = EpisodePlan.indexOfNumber(widget.episodes, text);
    if (i == null) return;
    scroll.animateTo(
      _offsetOf(i),
      duration: motionMs(context, 300),
      curve: Curves.easeOutCubic,
    );
  }

  @override
  void dispose() {
    scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final episodes = widget.episodes;
    final colors = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final progress = Show(widget.media).progress;
    return SafeArea(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 16, 12, 8),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    'Episodes · ${episodes.length}',
                    style: text.titleLarge,
                  ),
                ),
                if (episodes.length > _jumpAt)
                  SizedBox(
                    width: 112,
                    child: TextField(
                      keyboardType: TextInputType.number,
                      textInputAction: TextInputAction.go,
                      onSubmitted: _jump,
                      decoration: const InputDecoration(
                        hintText: 'Go to EP',
                        isDense: true,
                        contentPadding: EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 10,
                        ),
                      ),
                    ),
                  ),
                IconButton(
                  tooltip: newestFirst ? 'Newest first' : 'Oldest first',
                  icon: const Icon(Icons.swap_vert_rounded),
                  onPressed: () {
                    setState(
                      () => Settings.newestFirst = newestFirst = !newestFirst,
                    );
                    scroll.jumpTo(_offsetOf(widget.current));
                  },
                ),
              ],
            ),
          ),
          Expanded(
            child: ListView.builder(
              controller: scroll,
              padding: const EdgeInsets.only(bottom: 16),
              itemCount: episodes.length,
              itemExtent: _extent,
              itemBuilder: (context, row) {
                final i = _row(row);
                final e = episodes[i];
                final playing = i == widget.current;
                return ScrollIntoViewOnFocus(
                  child: ListTile(
                    autofocus: isTv && playing,
                    selected: playing,
                    // Quieter than the focus highlight, so the row the remote is on always stands out.
                    selectedTileColor: colors.primary.withValues(alpha: .08),
                    contentPadding: const EdgeInsets.symmetric(horizontal: 16),
                    onTap: () => widget.onSelect(i),
                    leading: ClipRRect(
                      borderRadius: BorderRadius.circular(radiusMedium),
                      child: SizedBox(
                        width: 112,
                        child: AspectRatio(
                          aspectRatio: 16 / 9,
                          child: Stack(
                            fit: StackFit.expand,
                            children: [
                              Artwork(
                                e.thumbnail,
                                placeholder: Center(
                                  child: Text(
                                    epNumber(e.number),
                                    style: TextStyle(
                                      fontWeight: FontWeight.w600,
                                      color: colors.onSurfaceVariant,
                                    ),
                                  ),
                                ),
                              ),
                              if (playing)
                                const ColoredBox(
                                  color: Color(0x88000000),
                                  child: Icon(
                                    Icons.graphic_eq_rounded,
                                    color: Colors.white,
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
                    ),
                    title: Text('Episode ${epNumber(e.number)}'),
                    subtitle: e.title == null
                        ? null
                        : Text(
                            e.title!,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (Downloads.instance.toPlay(
                              widget.media,
                              e.number,
                              dub: widget.dub,
                            ) !=
                            null)
                          const Icon(Icons.download_done_rounded, size: 18),
                        if (EpisodePlan.isWatched(e, progress))
                          const Padding(
                            padding: EdgeInsets.only(left: 8),
                            child: Icon(Icons.check_circle_rounded, size: 18),
                          ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

String _skipName(SkipType type) => switch (type) {
  SkipType.intro => 'intro',
  SkipType.outro => 'outro',
  SkipType.recap => 'recap',
};

/// A TV player control: an icon in a circle, ringed in the accent and a touch larger while focused, naming
/// itself in [labels] (shown between the times) so the row needs no text of its own.
/// Holding for 2×: "2×" and three chevrons lighting up in turn, left to right, for as long as the finger stays down.
class _FastForward extends StatefulWidget {
  const _FastForward();

  @override
  State<_FastForward> createState() => _FastForwardState();
}

class _FastForwardState extends State<_FastForward>
    with SingleTickerProviderStateMixin {
  late final wave = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 900),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.disableAnimationsOf(context)) {
      wave.value = 0;
    } else if (!wave.isAnimating) {
      wave.repeat();
    }
  }

  @override
  void dispose() {
    wave.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(
      color: Colors.black.withValues(alpha: .6),
      borderRadius: BorderRadius.circular(999),
    ),
    child: Padding(
      padding: const EdgeInsets.fromLTRB(16, 6, 10, 6),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Text(
            '2×',
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w700,
              color: Colors.white,
            ),
          ),
          const SizedBox(width: 4),
          AnimatedBuilder(
            animation: wave,
            builder: (context, _) => Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var i = 0; i < 3; i++)
                  Icon(
                    Icons.play_arrow_rounded,
                    size: 20,
                    // Each chevron brightens as the wave reaches it, then fades. In the colour, not an Opacity: that
                    // would be a layer per chevron every frame.
                    color: Colors.white.withValues(
                      alpha: switch ((wave.value * 3 - i) % 3) {
                        final phase when phase < 1 => 1 - phase * .7,
                        _ => .3,
                      },
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    ),
  );
}

class _TvControl extends StatefulWidget {
  const _TvControl({
    required this.icon,
    required this.label,
    required this.onPressed,
    required this.labels,
    this.big = false,
    this.focusNode,
  });

  static const size = 52.0, bigSize = 72.0;

  final IconData icon;
  final String label;
  final VoidCallback? onPressed;
  final ValueNotifier<String> labels;
  final bool big;
  final FocusNode? focusNode;

  @override
  State<_TvControl> createState() => _TvControlState();
}

class _TvControlState extends State<_TvControl> {
  bool focused = false;

  @override
  void didUpdateWidget(_TvControl old) {
    super.didUpdateWidget(old);
    // Play turning into Pause while focused renames it.
    if (focused && old.label != widget.label) {
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => widget.labels.value = widget.label,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final size = widget.big ? _TvControl.bigSize : _TvControl.size;
    final enabled = widget.onPressed != null;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8),
      child: Semantics(
        button: true,
        label: widget.label,
        child: InkWell(
          focusNode: widget.focusNode,
          customBorder: const CircleBorder(),
          focusColor: Colors.transparent,
          onTap: widget.onPressed,
          onFocusChange: (v) {
            setState(() => focused = v);
            if (v) widget.labels.value = widget.label;
          },
          child: AnimatedScale(
            scale: focused ? 1.1 : 1,
            duration: motionMs(context, 150),
            curve: Curves.easeOutCubic,
            child: AnimatedContainer(
              duration: motionMs(context, 150),
              width: size,
              height: size,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                // Solid when focused, and always behind play; the rest are icons alone.
                color: focused || widget.big
                    ? scheme.surfaceContainerHigh
                    : Colors.transparent,
                border: Border.all(
                  color: focused ? scheme.primary : Colors.transparent,
                  width: 3,
                ),
                boxShadow: focused ? accentGlow(.35, 16) : const [],
              ),
              child: Icon(
                widget.icon,
                size: widget.big ? 40 : 28,
                color: enabled ? Colors.white : Colors.white30,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Whether what's inside is on screen: hidden, an [_OnTick] in it stops until it's back.
class _Shown extends InheritedWidget {
  const _Shown(this.shown, {required super.child});
  final bool shown;

  static bool of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_Shown>()?.shown ?? true;

  @override
  bool updateShouldNotify(_Shown old) => shown != old.shown;
}

/// What shows the time: [builder] again at each change of [tick], and at once on coming back into sight ([_Shown]).
/// It reads the player as it is then, never a time from when the screen was built.
class _OnTick extends StatefulWidget {
  const _OnTick(this.tick, this.builder);
  final Listenable tick;
  final WidgetBuilder builder;

  @override
  State<_OnTick> createState() => _OnTickState();
}

class _OnTickState extends State<_OnTick> {
  Listenable? _heard;

  void _listen(Listenable? tick) {
    if (identical(tick, _heard)) return;
    _heard?.removeListener(_rebuild);
    _heard = tick?..addListener(_rebuild);
  }

  void _rebuild() => setState(() {});

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _listen(_Shown.of(context) ? widget.tick : null);
  }

  @override
  void didUpdateWidget(_OnTick old) {
    super.didUpdateWidget(old);
    if (_heard != null) _listen(widget.tick);
  }

  @override
  void dispose() {
    _listen(null);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context);
}

/// A round transport control: translucent on video, solid when focused on TV (from the theme).
class _RoundButton extends StatelessWidget {
  const _RoundButton(
    this.icon,
    this.onPressed, {
    required this.tooltip,
    this.big = false,
    this.focusNode,
  });

  final IconData icon;
  final VoidCallback? onPressed;
  final String tooltip;
  final bool big;
  final FocusNode? focusNode;

  @override
  Widget build(BuildContext context) => IconButton(
    tooltip: tooltip,
    onPressed: onPressed,
    focusNode: focusNode,
    iconSize: big ? 48 : 30,
    padding: EdgeInsets.all(big ? 16 : 8),
    style: _onVideo(
      IconButton.styleFrom(
        backgroundColor: big ? scheme.surfaceContainerHigh : Colors.transparent,
        foregroundColor: Colors.white,
        disabledForegroundColor: Colors.white24,
      ),
    ),
    icon: Icon(icon),
  );
}

/// [base] for controls over video; on TV it still turns solid white with dark content when focused.
ButtonStyle _onVideo(ButtonStyle base) {
  if (!isTv) return base;
  bool focused(Set<WidgetState> s) => s.contains(WidgetState.focused);
  return base.copyWith(
    backgroundColor: WidgetStateProperty.resolveWith(
      (s) => focused(s) ? Colors.white : base.backgroundColor?.resolve(s),
    ),
    foregroundColor: WidgetStateProperty.resolveWith(
      (s) => focused(s) ? Colors.black : base.foregroundColor?.resolve(s),
    ),
    iconColor: WidgetStateProperty.resolveWith(
      (s) => focused(s) ? Colors.black : base.iconColor?.resolve(s),
    ),
    overlayColor: WidgetStateProperty.resolveWith(
      (s) => focused(s) ? Colors.transparent : base.overlayColor?.resolve(s),
    ),
  );
}

String formatDuration(Duration d) {
  final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
  final m = d.inMinutes.remainder(60);
  return d.inHours > 0
      ? '${d.inHours}:${m.toString().padLeft(2, '0')}:$s'
      : '$m:$s';
}

/// One of the player's choices: a sheet on phones and TV, a menu on desktop.
class _Choice<T> {
  const _Choice(this.title, this.options, this.selected, this.pick);
  final String title;
  final Map<T, String> options;
  final T? selected;
  final Future<void> Function(T) pick;
}

/// [delay] as the timing panel and hints show it: "+0.3 s", "−1.2 s", "In sync".
String subtitleDelayLabel(Duration delay) {
  if (delay == Duration.zero) return 'in sync';
  final seconds = (delay.inMilliseconds.abs() / 1000).toStringAsFixed(1);
  return '${delay.isNegative ? '−' : '+'}$seconds s';
}

/// Moves the subtitles into step with the picture while it plays: later when they come too early, earlier when
/// they come late, a tenth or half a second at a time.
class _SubtitleSync extends StatelessWidget {
  const _SubtitleSync({
    required this.delay,
    required this.onStep,
    required this.onReset,
    required this.onClose,
  });

  final Duration delay;
  final void Function(Duration step) onStep;
  final VoidCallback onReset, onClose;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    Widget step(int ms, String label, {bool autofocus = false}) => TextButton(
      autofocus: autofocus,
      style: TextButton.styleFrom(
        foregroundColor: Colors.white,
        minimumSize: const Size(56, 44),
      ),
      onPressed: () => onStep(Duration(milliseconds: ms)),
      child: Text(label),
    );
    return FocusScope(
      child: Material(
        // Dark in every theme: it sits on the video, and its text is white.
        color: Colors.black.withValues(alpha: .8),
        borderRadius: BorderRadius.circular(radiusLarge),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    'Subtitle timing · ${subtitleDelayLabel(delay)}',
                    style: text.titleSmall?.copyWith(color: Colors.white),
                  ),
                  const SizedBox(width: 16),
                  if (delay != Duration.zero)
                    TextButton(
                      style: TextButton.styleFrom(
                        foregroundColor: Colors.white,
                      ),
                      onPressed: onReset,
                      child: const Text('Reset'),
                    ),
                  IconButton(
                    tooltip: 'Done',
                    color: Colors.white,
                    onPressed: onClose,
                    icon: const Icon(Icons.close_rounded),
                  ),
                ],
              ),
              Text(
                isDesktop
                    ? 'Subtitles too early: + (X). Too late: − (Z).'
                    : 'Subtitles too early: +. Too late: −.',
                style: text.bodySmall?.copyWith(color: Colors.white70),
              ),
              const SizedBox(height: 4),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  step(-500, '−0.5 s'),
                  step(-100, '−0.1 s'),
                  const SizedBox(width: 8),
                  step(100, '+0.1 s', autofocus: true),
                  step(500, '+0.5 s'),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

typedef _ProgressNoticeData = ({String title, String subtitle, IconData icon});

/// Edge-hugging side banner that slides in from the right edge when watch progress syncs.
class _ProgressOverlay extends StatefulWidget {
  const _ProgressOverlay({required this.note, required this.controls});

  final ValueNotifier<_ProgressNoticeData?> note;

  /// While the controls show, it sits below their top bar instead of over its buttons.
  final bool controls;

  @override
  State<_ProgressOverlay> createState() => _ProgressOverlayState();
}

class _ProgressOverlayState extends State<_ProgressOverlay>
    with SingleTickerProviderStateMixin {
  late final AnimationController _anim;
  late final CurvedAnimation _curved;
  late final Animation<Offset> _slide;
  _ProgressNoticeData? _last;

  @override
  void initState() {
    super.initState();
    _anim = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 260),
      reverseDuration: const Duration(milliseconds: 200),
    )..addStatusListener(_onStatus);
    _curved = CurvedAnimation(
      parent: _anim,
      curve: Curves.easeOutCubic,
      reverseCurve: Curves.easeInCubic,
    );
    _slide = Tween(
      begin: const Offset(1, 0),
      end: Offset.zero,
    ).animate(_curved);
    _last = widget.note.value;
    if (_last != null) _anim.forward();
    widget.note.addListener(_onChanged);
  }

  @override
  void didUpdateWidget(covariant _ProgressOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.note != widget.note) {
      oldWidget.note.removeListener(_onChanged);
      widget.note.addListener(_onChanged);
      _onChanged();
    }
  }

  void _onStatus(AnimationStatus status) {
    if (status == AnimationStatus.dismissed && widget.note.value == null) {
      setState(() => _last = null);
    }
  }

  void _onChanged() {
    final next = widget.note.value;
    if (next != null) {
      setState(() => _last = next);
      _anim.duration = motionMs(context, 260);
      _anim.forward(from: _anim.isDismissed ? 0 : null);
    } else if (!_anim.isDismissed) {
      _anim.reverseDuration = motionMs(context, 200);
      _anim.reverse();
    }
  }

  @override
  void dispose() {
    widget.note.removeListener(_onChanged);
    _curved.dispose();
    _anim.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final data = widget.note.value ?? _last;
    if (data == null) return const SizedBox.shrink();
    final scheme = Theme.of(context).colorScheme;
    // Hug the physical right edge on every platform while keeping text clear of phone notches / TV overscan.
    final rightInset = isTv ? tvMargin : MediaQuery.paddingOf(context).right;

    return SafeArea(
      right: false,
      child: Align(
        alignment: Alignment.topRight,
        child: AnimatedPadding(
          padding: EdgeInsets.only(
            top: (isTv ? 24 : 16) + (widget.controls ? 64 : 0),
          ),
          duration: motionMs(context, 200),
          curve: Curves.easeOutCubic,
          child: RepaintBoundary(
            child: ClipRect(
              child: SlideTransition(
                position: _slide,
                child: FadeTransition(
                  opacity: _curved,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: scheme.surfaceContainerHigh,
                      borderRadius: const BorderRadius.horizontal(
                        left: Radius.circular(radiusLarge),
                      ),
                    ),
                    child: Padding(
                      padding: EdgeInsets.fromLTRB(16, 10, 20 + rightInset, 10),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            data.icon,
                            size: 20,
                            color: data.icon == Icons.check_circle_rounded
                                ? scheme.primary
                                : scheme.onSurfaceVariant,
                          ),
                          const SizedBox(width: 10),
                          Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                data.title,
                                style: TextStyle(
                                  fontSize: 14,
                                  fontWeight: FontWeight.w600,
                                  color: scheme.onSurface,
                                  height: 1.2,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                data.subtitle,
                                style: TextStyle(
                                  fontSize: 12,
                                  color: scheme.onSurfaceVariant,
                                  height: 1.2,
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
