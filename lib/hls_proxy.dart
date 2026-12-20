import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'downloads.dart' show bestVariant;
import 'sources.dart';
import 'platform.dart';
import 'subtitles.dart';

/// Localhost relay for HLS streams: sends each stream's headers upstream (over HTTP/2 where a host refuses
/// FFmpeg's HTTP/1.1, via [fetchBytes]) and strips the fake image prefix some hosts put in front of MPEG-TS
/// segments (FFmpeg would otherwise probe them as PNG).
class HlsProxy {
  /// What each address given out is fetched with, and the resolvers of [deferred] ones. Only the latest used are
  /// kept ([_Kept]); one in use is asked for all along, so it stays.
  static final _routes = _Kept<_Route>();
  static final _deferred = _Kept<(Future<String> Function() resolve, void Function() reset)>();

  // One per download folder played through the relay, however often, so these stay small.
  static final _dirs = <String>[];
  static final _documents = <(String, String)>[];

  static final _fileName = RegExp(r'^[^./\\][^/\\]*$');
  static final _byteRange = RegExp(r'^bytes=(\d*)-(\d*)$');

  /// Leads every path, so other apps on the device can't use the relay or read downloads without an address it gave out.
  static final _token = base64Url
      .encode([for (var i = 0; i < 16; i++) Random.secure().nextInt(256)])
      .replaceAll('=', '');
  static final Future<HttpServer> _server = HttpServer.bind(
    InternetAddress.loopbackIPv4,
    0,
  ).then((server) => server..listen(_handle));

  /// Local URL for [upstream]; [ext] is `m3u8` for a stream, or the file's own extension (e.g. a `.vtt`
  /// subtitle, whose host also rejects requests without the stream's Referer).
  static Future<String> url(
    String upstream,
    Map<String, String> headers, {
    String ext = 'm3u8',
    Uint8List? key,
    String? audioLanguage,
  }) async {
    final port = (await _server).port;
    return _local(
      port,
      _routes.add(_Route(headers, key, audioLanguage)),
      upstream,
      ext,
    );
  }

  /// How long the master playlist [configureQuality] read may stand in for the player's own request for it, which
  /// follows at once. Short, as its addresses can expire.
  static const _masterFor = Duration(seconds: 15);

  /// Master playlists already fetched while resolving a stream (e.g. megaplay's 403 check, AnimeStream's key lookup),
  /// reused once so the player doesn't fetch the same playlist a second time.
  static final _primedMasters = <String, (Uint8List body, DateTime at)>{};

  static void primeMaster(String upstream, Uint8List body) {
    final now = DateTime.now();
    _primedMasters
      ..remove(upstream)
      ..removeWhere((_, v) => now.difference(v.$2) >= _masterFor);
    if (_primedMasters.length >= 16) {
      _primedMasters.remove(_primedMasters.keys.first);
    }
    _primedMasters[upstream] = (body, now);
  }

  static Uint8List? _takePrimedMaster(String upstream) {
    final entry = _primedMasters.remove(upstream);
    if (entry == null) return null;
    return DateTime.now().difference(entry.$2) < _masterFor ? entry.$1 : null;
  }

  // Read available heights before the desktop relay narrows the master playlist.
  static Future<List<int>> configureQuality(String url, int maxHeight) async {
    final uri = Uri.parse(url);
    final path = uri.pathSegments;
    if (uri.host != '127.0.0.1' ||
        path.length != 3 ||
        path.first != _token ||
        !path.last.endsWith('.m3u8')) {
      return const [];
    }
    final route = switch (int.tryParse(path[1])) {
      final id? => _routes[id],
      null => null,
    };
    if (route == null) return const [];
    route.maxHeight = maxHeight;
    final encoded = path.last.split('.').first;
    final upstream = utf8.decode(
      base64Url.decode(base64Url.normalize(encoded)),
    );
    // Asked again with another cap (the height picked isn't in this stream), it's still at hand.
    final body =
        route.master(upstream) ??
        _takePrimedMaster(upstream) ??
        await fetchBytes(upstream, headers: route.headers);
    route.keepMaster(upstream, body);
    final text = utf8.decode(body, allowMalformed: true);
    // Start fetching the selected variant playlist now so mpv's request for it hits memory.
    try {
      final narrowed = oneVariant(
        selectPlaylistAudio(text, route.audioLanguage),
        maxHeight: maxHeight,
      );
      _prefetchMasterChildren(route, Uri.parse(upstream), narrowed);
    } catch (_) {}
    return playlistHeights(text);
  }

  static void _prefetchMasterChildren(
    _Route route,
    Uri base,
    String narrowed,
  ) {
    if (!narrowed.contains('#EXT-X-STREAM-INF')) return;
    final lines = narrowed.split('\n').map((l) => l.trim()).toList();
    for (var i = 0; i < lines.length - 1; i++) {
      if (lines[i].startsWith('#EXT-X-STREAM-INF')) {
        final next = lines[i + 1];
        if (next.isNotEmpty && !next.startsWith('#')) {
          route.prefetchPlaylist(base.resolve(next).toString());
        }
        break;
      }
    }
  }

  static void _prefetchFirstSegment(
    _Route route,
    Uri base,
    String mediaPlaylist,
  ) {
    if (mediaPlaylist.contains('#EXT-X-STREAM-INF') ||
        mediaPlaylist.contains('#EXT-X-MEDIA:')) {
      return;
    }
    for (final raw in mediaPlaylist.split('\n')) {
      final line = raw.trim();
      if (line.isEmpty || line.startsWith('#')) continue;
      route.prefetchSegment(base.resolve(line).toString());
      return;
    }
  }

  /// Serves [file] from download folder [dir] to other apps (an external player), which can't read app storage.
  /// Only registered folders are served, so other apps can't reach the rest of the app's files.
  static Future<String> localFile(String dir, String file) async {
    final port = (await _server).port;
    var id = _dirs.indexOf(dir);
    if (id == -1) {
      _dirs.add(dir);
      id = _dirs.length - 1;
    }
    return 'http://127.0.0.1:$port/$_token/local/$id/${Uri.encodeComponent(file)}';
  }

  /// Serves a file in an Android folder chosen through the system picker.
  static Future<String> documentFile(
    String tree,
    String id,
    String file,
  ) async {
    final port = (await _server).port;
    var index = _documents.indexOf((tree, id));
    if (index == -1) {
      _documents.add((tree, id));
      index = _documents.length - 1;
    }
    return 'http://127.0.0.1:$port/$_token/document/$index/${Uri.encodeComponent(file)}';
  }

  /// Local URL that, once played, redirects to the address [resolve] works out (a torrent's, which takes a while to
  /// find): only the stream the player opens is resolved. A failure is tried afresh on the next request, and so is
  /// an address over an hour old: debrid services' links run out, as while an episode sat paused.
  static Future<String> deferred(
    Future<String> Function() resolve,
    String ext,
  ) async {
    final port = (await _server).port;
    Future<String>? once;
    final age = Stopwatch();
    final id = _deferred.add((
      () {
        if (age.elapsed > const Duration(hours: 1)) once = null;
        if (once == null) {
          age
            ..reset()
            ..start();
        }
        return once ??= resolve()..then((_) {}, onError: (_) => once = null);
      },
      () => once = null,
    ));
    return 'http://127.0.0.1:$port/$_token/later/$id/stream.$ext';
  }

  /// Drops any cached resolution for a [deferred] URL so the next open resolves a fresh link (e.g. an IP-locked
  /// debrid URL or P2P stream after a Wi-Fi AP / network switch).
  static void invalidateDeferred(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || uri.host != '127.0.0.1') return;
    if (uri.pathSegments case [final token, 'later', final id, _]
        when token == _token) {
      if (int.tryParse(id) case final n?) _deferred[n]?.$2();
    }
  }

  /// Retries transient network errors (e.g. half-open sockets during a Wi-Fi AP roam) with short backoff,
  /// dropping stale pooled HTTP/2 connections before each retry.
  static Future<T> _retryTransient<T>(Future<T> Function() run) async {
    const delays = [
      Duration(milliseconds: 300),
      Duration(milliseconds: 900),
      Duration(milliseconds: 1800),
    ];
    for (var attempt = 0; ; attempt++) {
      try {
        return await run();
      } catch (e) {
        final transient =
            e is SocketException ||
            e is HandshakeException ||
            e is http.ClientException ||
            e is TimeoutException ||
            (e is HttpException && e.message == 'Timed out');
        if (!transient || attempt >= delays.length) rethrow;
        dropIdleConnections();
        await Future<void>.delayed(delays[attempt]);
      }
    }
  }
  static String _local(int port, int id, String upstream, String ext) =>
      'http://127.0.0.1:$port/$_token/$id/${base64Url.encode(utf8.encode(upstream)).replaceAll('=', '')}.$ext';

  static Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    try {
      final [token, ...path] = request.uri.pathSegments;
      if (token != _token) {
        response.statusCode = HttpStatus.forbidden;
        return await response.close();
      }
      if (path case [
        ('local' || 'document') && final kind,
        final id,
        final file,
      ]) {
        // Playlist entries are relative, so segments and keys resolve to this same folder.
        // Any name in the folder itself ("[Oshi no Ko] - Episode 1.mp4"), never a way out of it.
        if (!_fileName.hasMatch(file)) {
          throw const FormatException();
        }
        if (file.endsWith('.m3u8')) {
          response.headers.contentType = ContentType(
            'application',
            'vnd.apple.mpegurl',
          );
        }
        if (kind == 'local') {
          final local = File('${_dirs[int.parse(id)]}/$file');
          if (!await local.exists()) throw const FileSystemException();
          final length = await local.length();
          response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
          if (file.endsWith('.mp4')) {
            response.headers.contentType = ContentType('video', 'mp4');
          }
          var start = 0, end = length - 1;
          final range = request.headers.value(HttpHeaders.rangeHeader);
          if (range != null) {
            final match = _byteRange.firstMatch(range);
            if (match != null &&
                (match[1]!.isNotEmpty || match[2]!.isNotEmpty)) {
              if (match[1]!.isEmpty) {
                start = max(0, length - int.parse(match[2]!));
              } else {
                start = int.parse(match[1]!);
                if (match[2]!.isNotEmpty) end = min(end, int.parse(match[2]!));
              }
              if (start >= length || start > end) {
                response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
                response.headers.set(
                  HttpHeaders.contentRangeHeader,
                  'bytes */$length',
                );
                return await response.close();
              }
              response.statusCode = HttpStatus.partialContent;
              response.headers.set(
                HttpHeaders.contentRangeHeader,
                'bytes $start-$end/$length',
              );
            }
          }
          response.contentLength = end - start + 1;
          if (request.method != 'HEAD') {
            await response.addStream(local.openRead(start, end + 1));
          }
        } else {
          final (tree, folder) = _documents[int.parse(id)];
          final bytes = await AndroidApp.readDownloadFile(tree, folder, file);
          if (bytes == null) throw const FileSystemException();
          response.add(bytes);
        }
        return await response.close();
      }
      if (path case ['later', final id, _]) {
        return await response.redirect(
          Uri.parse(await _deferred[int.parse(id)]!.$1()),
        );
      }
      if (path case ['key', final id]) {
        response.add(_routes[int.parse(id)]!.key!);
        return await response.close();
      }
      final [id, file] = path;
      final encoded = file.substring(0, file.indexOf('.'));
      final upstream = Uri.parse(
        utf8.decode(base64Url.decode(base64Url.normalize(encoded))),
      );
      final route = _routes[int.parse(id)]!;
      final headers = route.headers;
      if (file.endsWith('.m3u8')) {
        final body =
            route.takeMaster('$upstream') ??
            _takePrimedMaster('$upstream') ??
            await route.takePrefetchedPlaylist('$upstream') ??
            await _retryTransient<Uint8List>(
              () => fetchBytes('$upstream', headers: headers),
            );
        response.headers.contentType = ContentType(
          'application',
          'vnd.apple.mpegurl',
        );
        final selected = switch (selectPlaylistAudio(
          utf8.decode(body, allowMalformed: true),
          route.audioLanguage,
        )) {
          final text when usesMediaKit || route.maxHeight != null =>
            oneVariant(text, maxHeight: route.maxHeight ?? 0),
          final text => text,
        };
        if (!file.endsWith('.vtt.m3u8')) {
          if (usesMediaKit || route.maxHeight != null) {
            _prefetchMasterChildren(route, upstream, selected);
          }
          _prefetchFirstSegment(route, upstream, selected);
        }
        final rewritten = utf8.encode(
          rewritePlaylist(
            selected,
            upstream,
            (url, ext) =>
                _local(request.requestedUri.port, int.parse(id), url, ext),
            segmentExt: file.endsWith('.vtt.m3u8') ? 'vtt' : 'ts',
            key: route.key == null
                ? null
                : 'http://127.0.0.1:${request.requestedUri.port}/$_token/key/$id',
          ),
        );
        response.contentLength = rewritten.length;
        response.add(rewritten);
      } else if (file.endsWith('.vtt')) {
        final body = await fetchBytes('$upstream', headers: headers);
        response.headers.contentType = ContentType(
          'text',
          'vtt',
          charset: 'utf-8',
        );
        final normalized = utf8.encode(
          normalizeWebVtt(utf8.decode(body, allowMalformed: true)),
        );
        response.contentLength = normalized.length;
        response.add(normalized);
      } else {
        // Passed on as it arrives: players give up on a large segment that takes seconds to start.
        final body =
            route.takePrefetchedSegment('$upstream') ??
            await _retryTransient<Stream<List<int>>>(
              () => streamBytes('$upstream', headers: headers),
            );
        await response.addStream(
          file.endsWith('.ts') ? stripStart(body) : body,
        );
      }
    } catch (_) {
      try {
        response.statusCode = HttpStatus.badGateway;
      } on StateError {
        // A body that broke off midway has already sent its status; closing it short is all that's left.
      }
    }
    await response.close();
  }
}

/// What a relay address is fetched with: the stream's [headers], the [key] its segments open with when the playlist
/// doesn't name the right one, and the audio it plays in.
class _Route {
  _Route(this.headers, this.key, this.audioLanguage);
  final Map<String, String> headers;
  final Uint8List? key;
  final String? audioLanguage;

  /// The cap [HlsProxy.configureQuality] set; null when it wasn't asked.
  int? maxHeight;

  (String upstream, Uint8List body, DateTime at)? _master;

  void keepMaster(String upstream, Uint8List body) =>
      _master = (upstream, body, DateTime.now());

  /// The playlist at [upstream] as just read, if it was.
  Uint8List? master(String upstream) => switch (_master) {
    (final from, final body, final at)
        when from == upstream &&
            DateTime.now().difference(at) < HlsProxy._masterFor =>
      body,
    _ => null,
  };

  /// [master], once: a player asking again (a reload) gets it afresh.
  Uint8List? takeMaster(String upstream) {
    final body = master(upstream);
    if (body != null) _master = null;
    return body;
  }

  /// Speculatively prefetched variant playlist, consumed once.
  (String url, Future<Uint8List?> body, DateTime at)? _prefetchedPlaylist;

  void prefetchPlaylist(String url) {
    if (_prefetchedPlaylist case (final existing, _, final at)
        when existing == url &&
            DateTime.now().difference(at) < HlsProxy._masterFor) {
      return;
    }
    final future = fetchBytes(
      url,
      headers: headers,
    ).then<Uint8List?>((b) => b, onError: (_) => null);
    _prefetchedPlaylist = (url, future, DateTime.now());
  }

  Future<Uint8List?> takePrefetchedPlaylist(String url) async {
    final entry = _prefetchedPlaylist;
    if (entry == null || entry.$1 != url) return null;
    _prefetchedPlaylist = null;
    if (DateTime.now().difference(entry.$3) >= HlsProxy._masterFor) return null;
    return entry.$2;
  }

  /// Speculatively prefetched first segment, cancelled if another segment is requested or it goes unused.
  _PrefetchedSegment? _prefetchedSegment;

  void prefetchSegment(String url) {
    if (_prefetchedSegment?.url == url) return;
    _prefetchedSegment?.cancel();
    _prefetchedSegment = _PrefetchedSegment(url, headers);
  }

  Stream<List<int>>? takePrefetchedSegment(String url) {
    final seg = _prefetchedSegment;
    if (seg == null) return null;
    _prefetchedSegment = null;
    if (seg.url == url) return seg.take();
    // Player requested a different segment (e.g. resuming mid-episode): drop the unused first segment immediately.
    seg.cancel();
    return null;
  }
}

class _PrefetchedSegment {
  _PrefetchedSegment(this.url, Map<String, String> headers) {
    _controller = StreamController<List<int>>(
      onCancel: () {
        _sub?.cancel();
        _expiry?.cancel();
      },
    );
    _expiry = Timer(const Duration(seconds: 10), cancel);
    streamBytes(url, headers: headers).then(
      (stream) {
        if (_cancelled) {
          stream.listen(null).cancel().ignore();
          return;
        }
        _sub = stream.listen(
          _controller.add,
          onError: (Object e, StackTrace s) {
            if (!_controller.isClosed) _controller.addError(e, s);
          },
          onDone: () {
            if (!_controller.isClosed) _controller.close();
          },
        );
      },
      onError: (Object e, StackTrace s) {
        if (_cancelled) return;
        if (_taken && !_controller.isClosed) {
          _controller
            ..addError(e, s)
            ..close();
        } else {
          _cancelled = true;
          _expiry?.cancel();
          if (!_controller.isClosed) _controller.close();
        }
      },
    );
  }

  final String url;
  late final StreamController<List<int>> _controller;
  StreamSubscription<List<int>>? _sub;
  Timer? _expiry;
  bool _taken = false;
  bool _cancelled = false;

  Stream<List<int>>? take() {
    if (_cancelled) return null;
    _taken = true;
    _expiry?.cancel();
    return _controller.stream;
  }

  void cancel() {
    if (_taken || _cancelled) return;
    _cancelled = true;
    _expiry?.cancel();
    _sub?.cancel();
    if (!_controller.isClosed) _controller.close();
  }
}

/// Values by the number each was given as it was added: the [_most] latest used of them. Far more than one video
/// and the downloads running hold (a stream, its subtitles and audios), so only finished ones are let go.
class _Kept<T> {
  static const _most = 1024;
  final _values = <int, T>{}; // least recently used first
  int _next = 0;

  int add(T value) {
    _values[_next] = value;
    if (_values.length > _most) _values.remove(_values.keys.first);
    return _next++;
  }

  T? operator [](int id) {
    final value = _values.remove(id);
    if (value != null) _values[id] = value;
    return value;
  }
}

// Built once: the relay runs on the UI isolate, and a media playlist has a line per segment.
final _uriAttr = RegExp(r'URI="[^"]+"'), _uriValue = RegExp(r'URI="([^"]+)"');
final _groupId = RegExp(r'GROUP-ID="([^"]+)"'),
    _audioGroup = RegExp(r'AUDIO="([^"]+)"'),
    _resolution = RegExp(r'RESOLUTION=\d+x(\d+)');

/// Keeps the requested audio language in every HLS rendition group.
/// Refuses an unavailable language instead of silently playing the wrong dub.
String selectPlaylistAudio(String playlist, String? language) {
  if (language == null || !playlist.contains('#EXT-X-STREAM-INF')) {
    return playlist;
  }
  final lines = playlist.split('\n');
  bool isAudio(String line) =>
      line.startsWith('#EXT-X-MEDIA:') && line.contains('TYPE=AUDIO');
  final audio = lines.where(isAudio).toList();
  if (audio.isEmpty) return playlist;
  bool matches(String line) => line.contains('LANGUAGE="$language"');
  final groups = audio.map((line) => _groupId.firstMatch(line)?[1]).toSet();
  for (final group in groups) {
    if (!audio.any(
      (line) => line.contains('GROUP-ID="$group"') && matches(line),
    )) {
      throw FormatException('Audio language $language is unavailable');
    }
  }
  return [
    for (final line in lines)
      if (!isAudio(line) || matches(line)) line,
  ].join('\n');
}

/// [master] cut to its best variant and that variant's default audio rendition; subtitles stay. A media playlist
/// comes back as it is.
String oneVariant(String master, {int maxHeight = 0}) {
  if (!master.contains('#EXT-X-STREAM-INF')) return master;
  final lines = master.split('\n').map((l) => l.trim()).toList();
  final uri = lines.indexOf(bestVariant(master, maxHeight: maxHeight));
  final inf = lines.lastIndexWhere(
    (l) => l.startsWith('#EXT-X-STREAM-INF'),
    uri,
  );
  final group = _audioGroup.firstMatch(lines[inf])?[1];
  bool isAudio(String l) =>
      l.startsWith('#EXT-X-MEDIA:') && l.contains('TYPE=AUDIO');
  final audio = lines.where(
    (l) => isAudio(l) && l.contains('GROUP-ID="$group"'),
  );
  // A site may list each language once per encode; the one whose address is most like the variant's is its own.
  int shared(String l) {
    final a = _uriValue.firstMatch(l)?[1] ?? '';
    final v = lines[uri];
    var n = 0;
    while (n < a.length && n < v.length && a[n] == v[n]) {
      n++;
    }
    return n;
  }

  final defaults = audio.where((l) => l.contains('DEFAULT=YES')).toList();
  final pick = (defaults.isNotEmpty ? defaults : audio.toList()).fold<String?>(
    null,
    (best, l) => best == null || shared(l) > shared(best) ? l : best,
  );
  return [
    for (final (i, l) in lines.indexed)
      if (i == inf ||
          i == uri ||
          l.isEmpty ||
          (l.startsWith('#') &&
              !l.startsWith('#EXT-X-STREAM-INF') &&
              !l.startsWith('#EXT-X-I-FRAME-STREAM-INF') &&
              (!isAudio(l) || l == pick)))
        l,
  ].join('\n');
}

/// Points every URI in [playlist] back through [proxy]: entries of a master playlist stay `.m3u8`,
/// entries of a media playlist (segments, keys, init maps) become `.ts`. [key], when given, is where every
/// #EXT-X-KEY points instead.
String rewritePlaylist(
  String playlist,
  Uri base,
  String Function(String url, String ext) proxy, {
  String? key,
  String segmentExt = 'ts',
}) {
  final ext =
      playlist.contains('#EXT-X-STREAM-INF') ||
          playlist.contains('#EXT-X-MEDIA:')
      ? 'm3u8'
      : segmentExt;
  return playlist
      .split('\n')
      .map((line) {
        final trimmed = line.trim();
        if (trimmed.isEmpty) return line;
        if (key != null && trimmed.startsWith('#EXT-X-KEY')) {
          return trimmed.replaceFirst(_uriAttr, 'URI="$key"');
        }
        if (trimmed.startsWith('#')) {
          final uriExt =
              trimmed.startsWith('#EXT-X-MEDIA:') &&
                  trimmed.contains('TYPE=SUBTITLES')
              ? 'vtt.m3u8'
              : ext;
          return trimmed.replaceAllMapped(
            _uriValue,
            (m) => 'URI="${proxy(base.resolve(m[1]!).toString(), uriExt)}"',
          );
        }
        return proxy(base.resolve(trimmed).toString(), ext);
      })
      .join('\n');
}

/// [body] with [stripToTs] applied to the start, the only part it looks at.
/// Normal MPEG-TS (starting with 0x47) passes through with zero buffering; fake image prefixes flush as soon as
/// the TS sync pattern appears instead of waiting for the full 64 KB lookahead.
Stream<List<int>> stripStart(Stream<List<int>> body) async* {
  const looked = 65536 + 188 * 3;
  final head = BytesBuilder(copy: false);
  var passing = false;
  await for (final chunk in body) {
    if (passing) {
      yield chunk;
      continue;
    }
    if (chunk.isEmpty) continue;
    if (head.isEmpty && chunk[0] == 0x47) {
      passing = true;
      yield chunk;
      continue;
    }
    head.add(chunk);
    if (head.length >= looked) {
      passing = true;
      yield stripToTs(head.takeBytes());
    } else if (head.length > 188 * 3) {
      final bytes = head.toBytes();
      final stripped = stripToTs(bytes);
      if (!identical(stripped, bytes)) {
        head.clear();
        passing = true;
        yield stripped;
      }
    }
  }
  if (!passing && head.isNotEmpty) yield stripToTs(head.takeBytes());
}

/// Drops any bytes before the first run of MPEG-TS sync bytes (0x47 every 188 bytes).
/// Anything that isn't TS (keys, fMP4, plain AAC) passes through untouched.
Uint8List stripToTs(Uint8List data) {
  if (data.isEmpty || data[0] == 0x47) return data;
  final limit = data.length - 188 * 3;
  for (var i = 0; i < limit && i < 65536; i++) {
    if (data[i] == 0x47 &&
        data[i + 188] == 0x47 &&
        data[i + 376] == 0x47 &&
        data[i + 564] == 0x47) {
      return Uint8List.sublistView(data, i);
    }
  }
  return data;
}

List<int> playlistHeights(String master) {
  final heights = <int>{};
  for (final line in const LineSplitter().convert(master)) {
    if (!line.trimLeft().startsWith('#EXT-X-STREAM-INF:')) continue;
    final height = int.tryParse(_resolution.firstMatch(line)?[1] ?? '');
    if (height != null && height > 0) heights.add(height);
  }
  return heights.toList()..sort((a, b) => b.compareTo(a));
}
