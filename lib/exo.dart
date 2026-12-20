import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart' as mk;
import 'package:media_kit_video/media_kit_video.dart';

import 'party.dart' show PartyOp;
import 'platform.dart';

/// A subtitle or audio track the stream or a file beside it brings; [id] picks it in [ExoPlayer.setSubtitleTrack]
/// or [ExoPlayer.setAudioTrack].
class SubtitleTrack {
  const SubtitleTrack(this.id, {this.title, this.language});

  /// Whatever the stream marks as its default (or none).
  static const auto = SubtitleTrack('auto');
  static const off = SubtitleTrack('off');

  final String id;
  final String? title, language;

  /// What the person reads for it.
  String get name => title ?? language ?? 'Track $id';

  @override
  bool operator ==(Object other) => other is SubtitleTrack && other.id == id;

  @override
  int get hashCode => id.hashCode;
}

/// A subtitle or audio file to load alongside the video: it shows up in [ExoPlayerState.subtitles] or
/// [ExoPlayerState.audios] titled [label].
typedef SubtitleFile = ({String url, String label});

class ExoPlayerState {
  Duration position = Duration.zero,
      duration = Duration.zero,
      buffer = Duration.zero;
  bool playing = false, buffering = true, completed = false;
  List<SubtitleTrack> subtitles = const [], audios = const [];

  /// The stream's video heights (1080, 720, …), tallest first.
  List<int> heights = const [];

  /// The picture's size once known.
  Size? size;

  /// The speed last set (by [ExoPlayer.setRate] or [ExoPlayer.applyRate]).
  double rate = 1;

  /// How much later (positive) or earlier the subtitles show than the picture (see [ExoPlayer.setSubtitleDelay]).
  Duration subtitleDelay = Duration.zero;
}

/// Asked before the person's own play, pause, seek or speed change takes effect; false stops it (see
/// [ExoPlayer.intent]).
typedef PlayerIntent = bool Function(
  PartyOp op, {
  Duration? position,
  double? rate,
});

/// Where [ExoPlayer]'s commands go and its events come from: Media3 ExoPlayer on the Android side (see
/// ExoPlayers.kt) over a channel, media_kit's native libraries (iOS, desktop, and Android while upscaling), or a fake
/// in tests. Commands are the channel's (`open`, `seek`, `subtitle`, …); events are maps of what changed
/// (`position`, `tracks`, …).
abstract class PlayerBackend {
  /// The backend a new player gets: the platform's (see [videoBackendFor]), where [upscale] picks mpv on Android
  /// too. Android's mpv falls back to Media3 for a video it can't open ([fallback]).
  static PlayerBackend forSession({bool upscale = false}) {
    final kind = videoBackendFor(playbackOs, upscale: upscale);
    return switch (kind) {
      VideoBackend.exoPlayer => _AndroidBackend(),
      VideoBackend.mediaKit => _MediaKitBackend(
        fallback: kind == videoBackendFor(playbackOs) ? null : forSession,
      ),
    };
  }

  /// Which player this is; fakes in tests answer as the platform's own unless they say otherwise.
  VideoBackend get kind => videoBackendFor(playbackOs);

  /// Makes the backend to play on instead when this one can't open a video (see [ExoPlayer.fallBack]); null for
  /// none.
  PlayerBackend Function()? get fallback => null;

  /// Creates the player; [on] gets every event from then on.
  Future<void> start(void Function(Map event) on);
  Future<void> call(String method, Map<String, Object?> args);

  /// The player's own volume, 0–1.
  Future<void> setVolume(double level);
  Future<void> dispose();

  /// The media_kit picture's controller; null where the backend exposes a texture directly.
  VideoController? get video => null;

  /// Whether it takes the `shaders` command (mpv's GLSL shaders, see [ExoPlayer.setShaders]). Media3 doesn't.
  bool get supportsShaders => false;

  /// The player's own [name]d property as text (mpv's `frame-drop-count`, …); null where there's none.
  Future<String?> property(String name) async => null;
}

/// Android: the player lives in ExoPlayers.kt and draws into a texture, announced as a `texture` event.
class _AndroidBackend extends PlayerBackend {
  static const _channel = MethodChannel('aniview/exo');
  int? _id;
  StreamSubscription? _events;

  @override
  VideoBackend get kind => VideoBackend.exoPlayer;

  @override
  Future<void> start(void Function(Map event) on) async {
    final ids = await _channel.invokeMapMethod<String, Object>('create');
    _id = (ids!['id']! as num).toInt();
    on({'texture': (ids['texture']! as num).toInt()});
    _events = EventChannel('aniview/exo/$_id')
        .receiveBroadcastStream()
        .listen((e) => on(e as Map));
  }

  @override
  Future<void> call(String method, Map<String, Object?> args) =>
      _channel.invokeMethod(method, {'id': _id, ...args});

  /// Moves the phone's media volume; the player has none of its own.
  @override
  Future<void> setVolume(double level) => AndroidApp.setVolume(level);

  @override
  Future<void> dispose() async {
    await call('dispose', const {});
    await _events?.cancel();
  }
}

// Owns the lifetime of delayed native track additions, independently of UI loads.
class MediaKitTrackLoader {
  int _generation = 0;
  Completer<void>? _cancel;

  void invalidate() {
    _generation++;
    _cancel?.complete();
    _cancel = null;
  }

  Future<void> open({
    required Future<void> Function() openMedia,
    required Stream<Duration> durations,
    required Duration Function() duration,
    required Future<void> Function(List<String>) command,
    required List subtitles,
    required List audios,
  }) async {
    invalidate();
    final generation = _generation;
    final cancelled = _cancel = Completer<void>();
    final ready = Completer<void>();
    // Listen before open: native duration can arrive before open completes.
    final subscription = durations.listen((value) {
      if (value > Duration.zero && !ready.isCompleted) ready.complete();
    });
    try {
      await openMedia();
      if (generation != _generation) return;
      if (subtitles.isEmpty && audios.isEmpty) return;
      if (duration() <= Duration.zero && !ready.isCompleted) {
        await Future.any([ready.future, cancelled.future])
            .timeout(const Duration(seconds: 20), onTimeout: () {});
      }
      if (generation != _generation ||
          (!ready.isCompleted && duration() <= Duration.zero)) {
        return;
      }
      for (final Map track in subtitles) {
        if (generation != _generation) return;
        try {
          await command([
            'sub-add',
            track['url'] as String,
            'auto',
            track['label'] as String,
          ]);
        } catch (_) {
          // One broken subtitle URL must not block the remaining tracks.
        }
      }
      for (final (index, Map track) in audios.indexed) {
        if (generation != _generation) return;
        try {
          await command([
            'audio-add',
            track['url'] as String,
            index == 0 ? 'select' : 'auto',
            track['label'] as String,
          ]);
        } catch (_) {}
      }
    } finally {
      await subscription.cancel();
    }
  }
}

/// Puts mpv's GLSL shaders in place through [command] (mpv's own commands) and sizes the picture through [setSize].
class MediaKitShaders {
  MediaKitShaders({required this.command, required this.setSize});

  final Future<void> Function(List<String>) command;

  /// The picture's output size; both null for the video's own.
  final Future<void> Function({int? width, int? height}) setSize;

  /// Runs the shader files at [paths] (absolute), in order, drawing into [target]; none (and the video's own size)
  /// when [paths] is empty.
  ///
  /// One `append` per file rather than one joined `set`: the list's separator is ':' or ';' depending on the OS.
  /// media_kit draws at the video's own resolution, where Anime4K's upscalers skip themselves, so the picture is
  /// sized to [target] while they run. Unsetting the size first makes the new size take even when media_kit put the
  /// video's own back for a new file without telling its controller.
  Future<void> apply(List<String> paths, {Size? target}) async {
    await command(const ['change-list', 'glsl-shaders', 'clr', '']);
    await setSize();
    if (paths.isEmpty) return;
    if (target != null && !target.isEmpty) {
      await setSize(width: target.width.round(), height: target.height.round());
    }
    for (final path in paths) {
      await command(['change-list', 'glsl-shaders', 'append', path]);
    }
  }
}

/// Which player has the app's one mpv: the newest to start. A route's dispose runs after its exit animation, by
/// which time a player opened meanwhile (a party link, "Bring the TV in", remote play) may have it.
@visibleForTesting
abstract final class MpvOwner {
  static Object? _current;

  static void claim(Object player) => _current = player;

  /// Whether [player] still had the mpv; nobody has it after.
  static bool release(Object player) {
    if (!identical(_current, player)) return false;
    _current = null;
    return true;
  }
}

/// media_kit on iOS and desktop, and on Android for a player opened with upscaling on, answering the same commands
/// and events as Media3. iOS uses media_kit_libs_ios_video's XCFrameworks and media_kit_video's iOS texture
/// renderer; Android media_kit_libs_android_video's libmpv (see [_AndroidMpv]).
class _MediaKitBackend extends PlayerBackend {
  _MediaKitBackend({this.fallback});

  // One mpv for the app's whole run, stopped between videos: a new instance after another has shut down can abort
  // inside libmpv (m_config_core.c "group_index >= 0") as it opens its first file.
  static mk.Player? _sharedMpv;
  static VideoController? _sharedVideo;

  /// The shared mpv, loading libmpv first on Android, where only an upscaling player needs it (main() loads it
  /// elsewhere; a second call does nothing).
  static mk.Player _newMpv() {
    if (Platform.isAndroid) mk.MediaKit.ensureInitialized();
    return mk.Player();
  }

  late final mk.Player _mpv = _sharedMpv ??= _newMpv();
  final _tracks = MediaKitTrackLoader();
  late final _shaders = MediaKitShaders(
    command: (args) => (_mpv.platform as mk.NativePlayer).command(args),
    setSize: ({width, height}) async => _android != null
        ? _android!.setSize(width: width, height: height)
        : video?.setSize(width: width, height: height),
  );

  /// What Android needs on top (null elsewhere).
  _AndroidMpv? _android;

  @override
  final PlayerBackend Function()? fallback;

  @override
  VideoBackend get kind => VideoBackend.mediaKit;

  @override
  bool get supportsShaders => true;

  @override
  Future<String?> property(String name) async {
    final value = await (_mpv.platform as mk.NativePlayer).getProperty(name);
    return value.isEmpty ? null : value;
  }

  /// A download carries its subtitles twice: styled files beside it, and plain copies inside (mov_text) for other
  /// apps. Only the files are listed.
  bool _hideEmbedded = false;

  int _maxHeight = 0;
  bool _exactHeight = false;
  String? _appliedVideoTrack;

  Future<void> _applyVideoQuality(
    mk.Player mpv,
    List<mk.VideoTrack> videoTracks,
  ) async {
    if (_maxHeight <= 0) {
      if (_appliedVideoTrack != null) {
        _appliedVideoTrack = null;
        await mpv.setVideoTrack(mk.VideoTrack.auto());
      }
      return;
    }
    final tracks = [
      for (final t in videoTracks)
        if (t.h != null && t.h! > 0) t,
    ]..sort((a, b) => b.h!.compareTo(a.h!));
    if (tracks.length < 2) return;
    final pick = _exactHeight
        ? tracks.where((t) => t.h == _maxHeight).firstOrNull
        : tracks.where((t) => t.h! <= _maxHeight).firstOrNull ?? tracks.last;
    if (pick != null && pick.id != _appliedVideoTrack) {
      _appliedVideoTrack = pick.id;
      await mpv.setVideoTrack(pick);
    }
  }

  @override
  VideoController? video;

  @override
  Future<void> start(void Function(Map event) on) async {
    MpvOwner.claim(this);
    final mpv = _mpv;
    final video = this.video = _sharedVideo ??= VideoController(
      mpv,
      configuration: Platform.isAndroid
          ? _AndroidMpv.video
          : const VideoControllerConfiguration(),
    );
    if (Platform.isAndroid) {
      await (_android = _AndroidMpv(mpv, video)).start();
    } else if (mpv.platform case final mk.NativePlayer native) {
      // Begin playback as soon as the first frames decode, keep a deep readahead buffer, and recover from Wi-Fi AP
      // handoffs (half-open sockets) instead of hanging indefinitely.
      for (final MapEntry(:key, :value) in const {
        'cache': 'yes',
        'cache-pause-initial': 'no',
        'cache-secs': '120',
        'demuxer-readahead-secs': '120',
        'network-timeout': '10',
        // Omit reconnect_streamed=1: older FFmpeg (Windows libmpv) treats normal EOF on chunked HLS responses from
        // HlsProxy as a dropped stream and re-fetches every playlist and segment in a backoff loop, stalling playback.
        'stream-lavf-o':
            'reconnect=1,reconnect_on_network_error=1,reconnect_delay_max=5',
      }.entries) {
        await native.setProperty(key, value);
      }
    }
    final s = mpv.stream;
    // Each event key is read on its own, so the position event carries what it needs.
    void position(Duration _) => on({
      'position': mpv.state.position.inMilliseconds,
      'buffer': mpv.state.buffer.inMilliseconds,
      'duration': mpv.state.duration.inMilliseconds,
    });
    _events = [
      s.position.listen(position),
      s.duration.listen(position),
      s.playing.listen((v) => on({'playing': v})),
      s.buffering.listen((v) => on({'buffering': v})),
      s.completed.listen((v) => on({'completed': v})),
      s.error.listen((e) {
        // mpv falls back to software decoding when hardware device allocation
        // fails. media_kit forwards this log as an error before duration arrives,
        // which would make PlayerScreen abandon a working stream. Keep it in
        // the native log, but let subsequent decoder/open failures report errors.
        if (e == 'Failed to allocate AVHWDeviceContext.') return;
        on({'error': e});
      }),
      s.subtitle.listen((lines) => on({'cues': lines.join('\n').trim()})),
      s.tracks.listen((t) {
        if (_maxHeight > 0) _applyVideoQuality(mpv, t.video).ignore();
        on({
          'audios': [
            for (final t in t.audio)
              if (t.id != 'auto' && t.id != 'no')
                {'id': t.id, 'title': t.title, 'language': t.language},
          ],
          'tracks': [
            for (final t in t.subtitle)
              if (t.id != 'auto' &&
                  t.id != 'no' &&
                  !(_hideEmbedded && t.codec == 'mov_text'))
                {'id': t.id, 'title': t.title, 'language': t.language},
          ],
        });
      }),
      s.width.listen((_) => _size(mpv, on)),
      s.height.listen((_) => _size(mpv, on)),
    ];
  }

  /// Empty until [start] gets that far: a backend that failed to start is still disposed.
  var _events = <StreamSubscription>[];

  void _size(mk.Player mpv, void Function(Map event) on) {
    if (mpv.state.width case final w? when w > 0) {
      if (mpv.state.height case final h? when h > 0) {
        on({'width': w, 'height': h});
      }
    }
  }

  @override
  Future<void> call(String method, Map<String, Object?> args) async {
    final mpv = _mpv;
    switch (method) {
      case 'open':
        _appliedVideoTrack = null;
        _hideEmbedded =
            (args['subtitles']! as List).isNotEmpty &&
            !(args['url']! as String).startsWith('http');
        await _tracks.open(
          openMedia: () => mpv.open(
            mk.Media(
              args['url']! as String,
              httpHeaders: (args['headers']! as Map).cast<String, String>(),
              start: Duration(milliseconds: args['start']! as int),
            ),
          ),
          durations: mpv.stream.duration,
          duration: () => mpv.state.duration,
          command: (args) => (mpv.platform as mk.NativePlayer).command(args),
          subtitles: args['subtitles']! as List,
          audios: args['audios']! as List,
        );
      case 'stop':
        _tracks.invalidate();
        await mpv.stop();
      case 'play':
        await mpv.play();
      case 'pause':
        await mpv.pause();
      case 'seek':
        await mpv.seek(Duration(milliseconds: args['ms']! as int));
      case 'rate':
        await mpv.setRate(args['rate']! as double);
      case 'volume':
        await mpv.setVolume((args['level']! as double) * 100);
      case 'subtitle':
        final track = switch (args['track']) {
          'off' => mk.SubtitleTrack.no(),
          'auto' => mk.SubtitleTrack.auto(),
          final id => mpv.state.tracks.subtitle
              .where((t) => t.id == id)
              .firstOrNull,
        };
        if (track != null) await mpv.setSubtitleTrack(track);
      case 'subtitleUrl':
        await mpv.setSubtitleTrack(
          mk.SubtitleTrack.uri(
            args['url']! as String,
            title: args['label'] as String?,
          ),
        );
      case 'subdelay':
        await (mpv.platform as mk.NativePlayer).setProperty(
          'sub-delay',
          '${(args['ms']! as int) / 1000}',
        );
      case 'audio':
        await mpv.setAudioTrack(switch (args['track']) {
          'auto' => mk.AudioTrack.auto(),
          final id => mpv.state.tracks.audio.firstWhere((t) => t.id == id),
        });
      case 'shaders':
        await _shaders.apply(
          (args['paths']! as List).cast<String>(),
          target: switch ((args['width'], args['height'])) {
            (final num w, final num h) => Size(w.toDouble(), h.toDouble()),
            _ => null,
          },
        );
      case 'quality':
        _maxHeight = (args['height'] as int?) ?? 0;
        _exactHeight = (args['exact'] as bool?) ?? false;
        _appliedVideoTrack = null;
        await _applyVideoQuality(mpv, mpv.state.tracks.video);
    }
  }

  /// mpv's own volume; on Android the phone's media volume, as Media3 moves it, so the volume keys and the swipe
  /// stay one control.
  @override
  Future<void> setVolume(double level) => Platform.isAndroid
      ? AndroidApp.setVolume(level)
      : call('volume', {'level': level});

  @override
  Future<void> dispose() async {
    _tracks.invalidate();
    for (final sub in _events) {
      sub.cancel();
    }
    // A newer player has the mpv: its video, shaders, channel and audio focus stay as they are.
    final owner = MpvOwner.release(this);
    if (owner) {
      await _mpv.stop();
      await _mpv.setVolume(100);
      // The mpv lives on for the next video: it starts with no shaders, at its own size.
      await _shaders.apply(const []);
    }
    await _android?.dispose(owner: owner);
  }
}

/// Android plays through mpv only while upscaling (see [videoBackendFor]). This gives that mpv what Media3 does on its
/// own in ExoPlayers.kt, and what media_kit leaves out there:
///
/// * Audio focus, a pause when headphones come out, the screen kept on and the network awake while it plays:
///   MpvSession.kt on `aniview/mpv`, told `playing` and `end`, calls `pause` and `play` back.
/// * A buffer like Media3's two minutes.
/// * The picture's size. media_kit sizes the surface mpv draws into to the video's own there, and has no setSize
///   (it throws); Anime4K's upscalers skip themselves at that size, so the surface is resized through media_kit's
///   own channel, and put back to the target whenever media_kit resets it for a new video.
/// * Hardware decoding that keeps frames on mpv's GPU renderer, where the shaders run ([video]).
class _AndroidMpv {
  _AndroidMpv(this.mpv, this.controller);

  final mk.Player mpv;
  final VideoController controller;

  /// media_kit_video's Android defaults are vo=gpu (gpu-context=android, opengl-es) with hwdec=auto-safe (no on an
  /// emulator). Under vo=gpu every hwdec still renders through mpv's GPU renderer, where the shaders run; only
  /// vo=mediacodec_embed, which nothing here sets, would hand frames straight to the screen. The libmpv bundled
  /// (libmpv-android-video-build 1.1.7: vo_gpu without libplacebo) has the AImageReader interop, so auto-safe would
  /// decode direct `mediacodec` into external OES textures. MediaCodec copied back to memory is pinned instead: plain
  /// textures the shaders hook the same on every GPU driver, at the cost of a copy per frame; mpv decodes in
  /// software if it fails.
  static const video = VideoControllerConfiguration(hwdec: 'mediacodec-copy');

  /// Up to two minutes ahead, as Media3 buffers (ExoPlayers.kt), bounded for a phone's memory, with network
  /// timeout and automatic reconnect across Wi-Fi AP roams.
  static const buffer = {
    'cache': 'yes',
    'cache-pause-initial': 'no',
    'cache-secs': '120',
    'demuxer-readahead-secs': '120',
    'demuxer-max-bytes': '${100 << 20}',
    'demuxer-max-back-bytes': '${25 << 20}',
    'network-timeout': '10',
    'stream-lavf-o':
        'reconnect=1,reconnect_on_network_error=1,reconnect_delay_max=5',
  };

  static const _session = MethodChannel('aniview/mpv');
  static const _mediaKitVideo = MethodChannel(
    'com.alexmercerind/media_kit_video',
  );

  StreamSubscription? _playing;

  /// The surface size the shaders draw at; null for the video's own.
  Size? _target;

  Future<void> start() async {
    final native = mpv.platform as mk.NativePlayer;
    for (final MapEntry(:key, :value) in buffer.entries) {
      await native.setProperty(key, value);
    }
    _session.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'pause':
          await mpv.pause();
        case 'play':
          await mpv.play();
      }
    });
    _playing = mpv.stream.playing.listen(
      (playing) => _tell('playing', playing),
    );
    controller.rect.addListener(_keepSize);
  }

  /// Lets go of the picture and the mpv's events; as [owner], the session too.
  Future<void> dispose({required bool owner}) async {
    controller.rect.removeListener(_keepSize);
    _target = null;
    await _playing?.cancel();
    if (!owner) return;
    _session.setMethodCallHandler(null);
    await _tell('end');
  }

  Future<void> _tell(String method, [Object? args]) async {
    try {
      await _session.invokeMethod(method, args);
    } on PlatformException catch (e) {
      debugPrint('mpv session: $method failed: $e');
    }
  }

  /// The picture drawn at [width]×[height] (both null: the video's own).
  Future<void> setSize({int? width, int? height}) {
    _target = width == null || height == null
        ? null
        : Size(width.toDouble(), height.toDouble());
    return _resize();
  }

  /// media_kit put the video's own size back (a new video): the target goes back on.
  void _keepSize() {
    final rect = controller.rect.value;
    if (_target case final target? when rect != null && rect.size != target) {
      _resize().ignore();
    }
  }

  Future<void> _resize() async {
    final params = mpv.state.videoParams;
    final turned = params.rotate == 90 || params.rotate == 270;
    final size =
        _target ??
        switch (turned ? (params.dh, params.dw) : (params.dw, params.dh)) {
          (final int w, final int h) when w > 0 && h > 0 => Size(
            w.toDouble(),
            h.toDouble(),
          ),
          _ => null,
        };
    if (size == null) return;
    await _mediaKitVideo.invokeMethod('VideoOutputManager.SetSurfaceSize', {
      'handle': '${await mpv.handle}',
      'width': '${size.width.round()}',
      'height': '${size.height.round()}',
    });
  }
}

/// The video player: Media3 on Android, mpv there while upscaling; native media_kit on iOS and desktop (see
/// [PlayerBackend]). Reads like media_kit's player: [state] for now, [stream] for changes.
class ExoPlayer {
  /// Plays through [backend], by default the platform's own ([PlayerBackend.forSession]), kept for the player's
  /// life but for a [fallBack].
  ExoPlayer([PlayerBackend? backend])
    : _backend = backend ?? PlayerBackend.forSession() {
    _fallback = _backend.fallback;
    playingOn = ValueNotifier(_backend.kind);
    _ready = _first();
  }

  PlayerBackend _backend;
  late Future<void> _ready;
  bool _disposed = false;

  /// What plays: Media3 or mpv, whatever the platform's default (see [videoBackendFor]).
  VideoBackend get backend => _backend.kind;

  /// [backend], for the picture to follow a [fallBack].
  late final ValueNotifier<VideoBackend> playingOn;

  PlayerBackend Function()? _fallback;

  /// Whether [fallBack] has somewhere to go.
  bool get canFallBack => _fallback != null && !_disposed;

  /// Events from [backend] only once it's no longer the player's.
  Future<void> _start(PlayerBackend backend) => backend.start((e) {
    if (identical(backend, _backend) && !_disposed) _on(e);
  });

  /// Starts the backend; one that can't start (mpv's libraries failing to load, say) moves onto its fallback where
  /// there is one, as [fallBack] does.
  Future<void> _first() async {
    try {
      await _start(_backend);
    } catch (_) {
      if (_fallback == null) rethrow;
      final old = _swap();
      await _release(old);
      await _start(_backend);
    }
  }

  /// Makes the fallback the player's backend, returning the one it replaces.
  PlayerBackend _swap() {
    final old = _backend;
    _backend = _fallback!();
    _fallback = null;
    texture.value = null;
    state
      ..size = null
      ..heights = const []
      ..playing = false;
    playingOn.value = _backend.kind;
    return old;
  }

  /// Disposes [backend], which may not have started, as far as it gets.
  static Future<void> _release(PlayerBackend backend) async {
    try {
      await backend.dispose();
    } catch (e) {
      debugPrint('player: disposing the old backend failed: $e');
    }
  }

  /// Moves onto the backend this one falls back to (Media3, when an Android upscaling session's mpv can't open the
  /// video) for the rest of the player's life; the old one is disposed, and nothing plays until the next [open].
  /// False when there's none to go to.
  Future<bool> fallBack() async {
    if (_fallback == null || _disposed) return false;
    _loads++; // a load still settling on the old backend stops
    final settled = _ready, old = _swap(), next = _backend;
    _ready = () async {
      try {
        await settled;
      } catch (_) {}
      await _release(old);
      await _start(next);
    }();
    await _ready;
    return true;
  }

  /// Counts [load]s, so one overtaken by the next stops settling.
  int _loads = 0;

  /// The media_kit picture's controller; null where Media3 plays, which draws [texture].
  VideoController? get video => _backend.video;

  /// The texture the picture draws into, once the player exists.
  final texture = ValueNotifier<int?>(null);

  /// The subtitle text showing now, empty for none.
  final cues = ValueNotifier<String>('');

  final state = ExoPlayerState();
  final stream = ExoPlayerStreams._();

  /// The buffering listeners last heard of; null since [open], which sets [state]'s without telling them, so the
  /// first report after it always reaches them.
  bool? _toldBuffering;

  void _on(Map e) {
    if (e['texture'] case final int id) texture.value = id;
    Duration ms(Object? v) => Duration(milliseconds: (v as num).toInt());
    if (e['position'] != null) {
      state.position = ms(e['position']);
      state.buffer = ms(e['buffer']);
      stream._position.add(state.position);
      final duration = ms(e['duration']);
      if (duration != state.duration) {
        state.duration = duration;
        stream._duration.add(duration);
      }
    }
    if (e['playing'] case final bool playing when playing != state.playing) {
      state.playing = playing;
      stream._playing.add(playing);
    }
    if (e['buffering'] case final bool buffering
        when buffering != state.buffering || buffering != _toldBuffering) {
      state.buffering = _toldBuffering = buffering;
      stream._buffering.add(buffering);
    }
    if (e['completed'] case final bool completed
        when completed != state.completed) {
      state.completed = completed;
      stream._completed.add(completed);
    }
    if (e['width'] case final num width) {
      state.size = Size(width.toDouble(), (e['height'] as num).toDouble());
      stream._size.add(state.size!);
    }
    if (e['heights'] case final List heights) {
      state.heights = heights.cast<int>();
    }
    // Before the tracks: their event tells the player to look at both.
    if (e['audios'] case final List audios) state.audios = _tracks(audios);
    if (e['tracks'] case final List tracks) {
      state.subtitles = _tracks(tracks);
      stream._tracks.add(state.subtitles);
    }
    if (e['cues'] case final String text) cues.value = text;
    if (e['error'] case final String error) stream._error.add(error);
  }

  static List<SubtitleTrack> _tracks(List tracks) => [
    for (final t in tracks.cast<Map>())
      SubtitleTrack(
        t['id'] as String,
        title: t['title'] as String?,
        language: t['language'] as String?,
      ),
  ];

  Future<void> _call(
    String method, [
    Map<String, Object?> args = const {},
  ]) async {
    await _ready;
    if (_disposed) return;
    await _backend.call(method, args);
  }

  /// Sidecar subtitle URLs from the latest [open], by label, so [showSubtitleFile] can load one on demand on mpv
  /// if it wasn't attached during initial open.
  Map<String, String> _subtitleUrls = const {};

  /// Plays [url] from [start]: a local file path, or a URL fetched with [headers]. [hls] says it's a playlist
  /// when the URL doesn't. [subtitles] and [audios] (audio that comes as files of its own) load alongside, offered
  /// as tracks.
  Future<void> open(
    String url, {
    Map<String, String>? headers,
    bool hls = false,
    Duration? start,
    List<SubtitleFile> subtitles = const [],
    List<SubtitleFile> audios = const [],
  }) {
    _toldBuffering = null;
    _subtitleUrls = {for (final s in subtitles) s.label: s.url};
    state
      ..position = start ?? Duration.zero
      ..duration = Duration.zero
      ..completed = false
      ..buffering = true
      ..subtitles = const []
      ..audios = const [];
    cues.value = '';
    final opened = _call('open', {
      'url': url,
      'headers': headers ?? const {},
      'hls': hls,
      'start': start?.inMilliseconds ?? 0,
      'subtitles': [
        for (final s in subtitles) {'url': s.url, 'label': s.label},
      ],
      'audios': [
        for (final a in audios) {'url': a.url, 'label': a.label},
      ],
    });
    // The shift stays across episodes, and onto a fallen-back backend that hasn't had it.
    return state.subtitleDelay == Duration.zero
        ? opened
        : opened.then((_) => setSubtitleDelay(state.subtitleDelay));
  }

  /// [open]s [url] and settles it once it has loaded: lands on [start] when the stream ignored it, shows the
  /// subtitles (none when [subtitlesOff], else the file labelled [subtitleFile] when its track shows up, else the
  /// stream's own), picks the audio track [named] [audio] when there is one, and plays at [rate]. Completes with the
  /// subtitles' label ('Off', the file's, or 'Auto'), or null when a later [load] or [dispose] overtook it.
  Future<String?> load(
    String url, {
    Map<String, String>? headers,
    bool hls = false,
    Duration? start,
    List<SubtitleFile> subtitles = const [],
    List<SubtitleFile> audios = const [],
    bool subtitlesOff = false,
    String? subtitleFile,
    String? audio,
    double rate = 1,
  }) async {
    final ticket = ++_loads;
    bool overtaken() => _disposed || ticket != _loads;
    final resume = start != null && start > Duration.zero ? start : null;
    await open(
      url,
      headers: headers,
      hls: hls,
      start: resume,
      subtitles: subtitles,
      audios: audios,
    );
    // open() returns before the stream has loaded, and picking a track before that is dropped.
    if (state.duration == Duration.zero) {
      await stream.duration
          .firstWhere((d) => d > Duration.zero)
          .timeout(const Duration(seconds: 20), onTimeout: () => Duration.zero);
    }
    if (overtaken()) return null;
    // Some streams ignore the start position; land there anyway.
    if (resume != null &&
        state.position < resume - const Duration(seconds: 3)) {
      await applySeek(resume);
    }
    final String shown;
    if (subtitlesOff) {
      await setSubtitleTrack(SubtitleTrack.off);
      shown = 'Off';
    } else if (subtitleFile != null && await showSubtitleFile(subtitleFile)) {
      shown = subtitleFile;
    } else {
      await setSubtitleTrack(SubtitleTrack.auto); // embedded or burned-in subs
      shown = 'Auto';
    }
    if (overtaken()) return null;
    if (state.audios.where((t) => t.name == audio).firstOrNull
        case final track?) {
      await setAudioTrack(track);
    }
    await applyRate(rate);
    return overtaken() ? null : shown;
  }

  /// Shows the subtitle file loaded with the stream (see [open]) as [label], once its track shows up; false when
  /// it doesn't. On media_kit, loads the sidecar URL directly on demand if it wasn't attached during open.
  Future<bool> showSubtitleFile(String label) async {
    bool isIt(SubtitleTrack t) => t.title == label || t.name == label;
    final direct = state.subtitles.where(isIt).firstOrNull;
    if (direct != null) {
      await setSubtitleTrack(direct);
      return true;
    }
    final fallbackUrl =
        _backend.kind == VideoBackend.mediaKit ? _subtitleUrls[label] : null;
    final waitFor = fallbackUrl != null
        ? const Duration(seconds: 3)
        : const Duration(seconds: 15);
    final track = await stream.tracks
        .map((tracks) => tracks.where(isIt).firstOrNull)
        .firstWhere((t) => t != null)
        .timeout(waitFor, onTimeout: () => null);
    if (_disposed) return false;
    if (track != null) {
      await setSubtitleTrack(track);
      return true;
    }
    if (fallbackUrl != null) {
      try {
        await _call('subtitleUrl', {'url': fallbackUrl, 'label': label});
        return !_disposed;
      } catch (_) {}
    }
    return false;
  }

  /// Stops and unloads the video, so nothing more is reported until the next [open].
  Future<void> stop() {
    state
      ..position = Duration.zero
      ..duration = Duration.zero
      ..playing = false;
    cues.value = '';
    return _call('stop');
  }

  /// Asked before [play], [pause], [seek] and [setRate] act, which do nothing when it says no: a watch party's
  /// say over the person's presses. The `apply*` methods never ask it, so what the party itself does can't come
  /// back as a press.
  PlayerIntent? intent;

  Future<void> play() async {
    if (intent?.call(PartyOp.play) ?? true) await applyPlay();
  }

  Future<void> pause() async {
    if (intent?.call(PartyOp.pause) ?? true) await applyPause();
  }

  Future<void> playOrPause() => state.playing ? pause() : play();

  Future<void> seek(Duration to) async {
    if (intent?.call(PartyOp.seek, position: to) ?? true) await applySeek(to);
  }

  Future<void> setRate(double rate) async {
    if (intent?.call(PartyOp.rate, rate: rate) ?? true) await applyRate(rate);
  }

  Future<void> applyPlay() => _call('play');
  Future<void> applyPause() => _call('pause');

  Future<void> applySeek(Duration to) {
    state.position = to;
    return _call('seek', {'ms': to.inMilliseconds});
  }

  Future<void> applyRate(double rate) {
    state.rate = rate;
    return _call('rate', {'rate': rate});
  }

  /// Caps the picture at [height] lines (0: no cap); [exact] keeps it there on a slow connection.
  Future<void> setQuality(int height, {bool exact = false}) =>
      _call('quality', {'height': height, 'exact': exact});

  Future<void> setSubtitleTrack(SubtitleTrack track) {
    if (track == SubtitleTrack.off) cues.value = '';
    return _call('subtitle', {'track': track.id});
  }

  /// Shows the subtitles [delay] later than the picture (earlier when negative), whichever track is on: for
  /// subtitles out of step with the video. The person's own, never sent to a party.
  Future<void> setSubtitleDelay(Duration delay) {
    state.subtitleDelay = delay;
    return _call('subdelay', {'ms': delay.inMilliseconds});
  }

  Future<void> setAudioTrack(SubtitleTrack track) =>
      _call('audio', {'track': track.id});

  /// Whether [setShaders] does anything here: mpv runs shaders, Media3 doesn't.
  bool get supportsShaders => _backend.supportsShaders;

  /// Runs the GLSL shader files at [paths] (absolute, in order) over the picture, drawn at [target] (physical
  /// pixels) rather than the video's own size; none when [paths] is empty. Nothing where [supportsShaders] is false.
  Future<void> setShaders(List<String> paths, {Size? target}) async {
    if (!supportsShaders) return;
    await _call('shaders', {
      'paths': paths,
      'width': target?.width.round(),
      'height': target?.height.round(),
    });
  }

  /// The backend's own [name]d property (mpv's `frame-drop-count`, …), or null.
  Future<String?> property(String name) async {
    await _ready;
    return _disposed ? null : _backend.property(name);
  }

  /// The player's own volume, 0–1 (Android moves the phone's media volume instead).
  Future<void> setVolume(double level) async {
    await _ready;
    if (!_disposed) await _backend.setVolume(level);
  }

  Future<void> dispose() async {
    // A backend that never started with nothing to fall back to (iOS, desktop) must still let the player close.
    try {
      await _ready;
    } catch (_) {}
    _disposed = true;
    await _release(_backend);
    stream._close();
    texture.dispose();
    cues.dispose();
    playingOn.dispose();
  }
}

class ExoPlayerStreams {
  ExoPlayerStreams._();

  final _position = StreamController<Duration>.broadcast(),
      _duration = StreamController<Duration>.broadcast();
  final _playing = StreamController<bool>.broadcast(),
      _buffering = StreamController<bool>.broadcast(),
      _completed = StreamController<bool>.broadcast();
  final _tracks = StreamController<List<SubtitleTrack>>.broadcast();
  final _error = StreamController<String>.broadcast();
  final _size = StreamController<Size>.broadcast();

  Stream<Duration> get position => _position.stream;
  Stream<Duration> get duration => _duration.stream;
  Stream<bool> get playing => _playing.stream;
  Stream<bool> get buffering => _buffering.stream;
  Stream<bool> get completed => _completed.stream;
  Stream<List<SubtitleTrack>> get tracks => _tracks.stream;
  Stream<String> get error => _error.stream;
  Stream<Size> get size => _size.stream;

  void _close() {
    for (final c in [
      _position,
      _duration,
      _playing,
      _buffering,
      _completed,
      _tracks,
      _error,
      _size,
    ]) {
      c.close();
    }
  }
}

/// The picture, fitted to the space by [fit], with the subtitles drawn over it in [subtitleStyle].
class ExoVideo extends StatelessWidget {
  const ExoVideo(
    this.player, {
    super.key,
    this.fit = BoxFit.contain,
    required this.subtitleStyle,
    this.subtitleBottom = 32,
  });

  final ExoPlayer player;
  final BoxFit fit;
  final TextStyle subtitleStyle;
  final double subtitleBottom;

  @override
  Widget build(BuildContext context) => ColoredBox(
    color: Colors.black,
    child: ValueListenableBuilder(
      // A fallBack from mpv to Media3 swaps the picture.
      valueListenable: player.playingOn,
      builder: (context, _, _) => _picture(),
    ),
  );

  Widget _picture() => Stack(
    fit: StackFit.expand,
    children: [
      if (player.video case final video?)
        Video(
          controller: video,
          fit: fit,
          controls: NoVideoControls,
          fill: Colors.black,
          // As Media3 does there: screen off or Home leaves it playing (MpvSession.kt pauses for the audio's sake).
          pauseUponEnteringBackgroundMode: !Platform.isAndroid,
          subtitleViewConfiguration: const SubtitleViewConfiguration(
            visible: false,
          ),
        )
      else
        ValueListenableBuilder(
          valueListenable: player.texture,
          builder: (context, texture, _) => texture == null
              ? const SizedBox.expand()
              : StreamBuilder(
                  stream: player.stream.size,
                  initialData: player.state.size,
                  builder: (context, snap) {
                    final size = snap.data;
                    if (size == null) return const SizedBox.expand();
                    return ClipRect(
                      child: FittedBox(
                        fit: fit,
                        child: SizedBox(
                          width: size.width,
                          height: size.height,
                          child: Texture(
                            textureId: texture,
                            filterQuality: FilterQuality.low,
                          ),
                        ),
                      ),
                    );
                  },
                ),
        ),
      AnimatedPositioned(
        duration: const Duration(milliseconds: 200),
        left: 24,
        right: 24,
        bottom: subtitleBottom,
        child: ValueListenableBuilder(
          valueListenable: player.cues,
          builder: (context, text, _) =>
              Text(text, textAlign: TextAlign.center, style: subtitleStyle),
        ),
      ),
    ],
  );
}
