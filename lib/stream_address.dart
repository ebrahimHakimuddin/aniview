import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'hls_proxy.dart';
import 'platform.dart';
import 'sources.dart';
import 'subtitles.dart';

/// A file's own extension, for the relay address ("bin" when the address has none: `…/audio?id=3`).
String _extOf(String url) {
  final last = Uri.parse(url).pathSegments.lastOrNull ?? '';
  final ext = last.contains('.') ? last.split('.').last.toLowerCase() : '';
  return _plainExt.hasMatch(ext) ? ext : 'bin';
}

final _plainExt = RegExp(r'^[a-z0-9]{1,5}$');

/// Where a download's files live: a folder in app storage, or a folder in an Android document tree picked in the
/// system file picker. Owns the address format a [VideoStream] and its subtitles carry: a plain path, or
/// `saf://<tree>/<id>/<file>`.
sealed class DownloadLocation {
  const DownloadLocation();

  /// The address of [file] in this folder.
  String urlOf(String file);

  /// The folder and file name an address points into; null for a remote one.
  static (DownloadLocation, String)? parse(String url) {
    if (url.startsWith('saf://')) {
      final [tree, id, file, ...] = url.substring('saf://'.length).split('/');
      return (
        DocumentFolder(Uri.decodeComponent(tree), Uri.decodeComponent(id)),
        file,
      );
    }
    if (url.startsWith('http')) return null;
    return (LocalFolder(p.dirname(url)), p.basename(url));
  }
}

class LocalFolder extends DownloadLocation {
  const LocalFolder(this.path);
  final String path;

  @override
  String urlOf(String file) => p.join(path, file);
}

/// Folder [id] inside the document tree [tree].
class DocumentFolder extends DownloadLocation {
  const DocumentFolder(this.tree, this.id);
  final String tree, id;

  @override
  String urlOf(String file) =>
      'saf://${Uri.encodeComponent(tree)}/${Uri.encodeComponent(id)}/$file';
}

/// What a player is given to open a stream.
class PlayableAddress {
  const PlayableAddress(
    this.url, {
    this.headers,
    this.hls = false,
    this.subtitles = const [],
    this.audios = const [],
  });

  final String url;

  /// Sent with the request; null when the address needs none (HLS goes through the relay, which sends them).
  final Map<String, String>? headers;
  final bool hls;
  final List<({String url, String label})> subtitles, audios;
}

/// The localhost relay [StreamAddress] routes through ([HlsProxy] in the app).
abstract interface class Relay {
  /// A remote file, fetched with [headers]; [ext] is its own extension. A playlist's segments open with [key] when
  /// given, instead of the one it names.
  Future<String> remote(
    String url,
    Map<String, String> headers,
    String ext, {
    Uint8List? key,
    String? audioLanguage,
  });

  /// [file] in the app-storage folder [dir].
  Future<String> localFile(String dir, String file);

  Future<String> documentFile(String tree, String id, String file);

  /// A whole video (an MP4 or MKV) in a picked folder, opened by players straight from the system.
  Future<String> documentVideo(String tree, String id, String file);

  /// The format of the subtitle at [url], whose address doesn't say (see [subtitleExts]).
  Future<String> subtitleFormat(String url, Map<String, String> headers);
}

class _HlsRelay implements Relay {
  const _HlsRelay();

  @override
  Future<String> remote(
    String url,
    Map<String, String> headers,
    String ext, {
    Uint8List? key,
    String? audioLanguage,
  }) => HlsProxy.url(
    url,
    headers,
    ext: ext,
    key: key,
    audioLanguage: audioLanguage,
  );

  @override
  Future<String> localFile(String dir, String file) =>
      HlsProxy.localFile(dir, file);

  @override
  Future<String> documentFile(String tree, String id, String file) =>
      HlsProxy.documentFile(tree, id, file);

  @override
  Future<String> subtitleFormat(String url, Map<String, String> headers) async {
    try {
      // Only its start says what it is, and the player fetches the file itself: the rest isn't waited for.
      final head = <int>[];
      await for (final chunk in await streamBytes(url, headers: headers)) {
        head.addAll(chunk);
        if (head.length >= sniffedBytes) break;
      }
      return sniffSubtitle(head);
    } catch (_) {
      return 'vtt'; // the player says so if it can't load it either
    }
  }

  @override
  Future<String> documentVideo(String tree, String id, String file) async =>
      await AndroidApp.downloadFileUri(tree, id, file) ??
      (throw const FileSystemException('Downloaded file is missing'));
}

/// Turns a [VideoStream] into the address a player opens: a document in a picked folder, a local file, an HLS
/// stream, or a direct file (mp4) fetched with its headers.
///
/// HLS and subtitles use the relay for headers and segment cleanup. Windows HLS
/// downloads also use it so relative segments resolve correctly; other local
/// playback reads files directly. External apps use the relay for app storage.
class StreamAddress {
  const StreamAddress([this.relay = const _HlsRelay()]);
  static const instance = StreamAddress();

  final Relay relay;

  Future<PlayableAddress> forPlayer(VideoStream stream) =>
      _address(stream, external: false);

  /// For another video app, which can't read app storage either. (MX Player takes the headers of a direct file.)
  Future<PlayableAddress> forExternalApp(VideoStream stream) =>
      _address(stream, external: true);

  Future<PlayableAddress> _address(
    VideoStream stream, {
    required bool external,
  }) async {
    final url = stream.isHls || stream.isLocal
        ? await _route(
            stream,
            stream.url,
            external,
            ext: stream.isHls ? 'm3u8' : null,
          )
        : stream.url;
    // Loaded with the video, so switching to one later needs no reload. All at once: finding a format out takes a
    // request each.
    final files = await Future.wait([
      for (final s in stream.subtitles)
        () async {
          final ext =
              subtitleExtOf(s.url) ??
              // An extension's subtitle often comes from an address with no extension; players need the format.
              (s.url.startsWith('http')
                  ? await relay.subtitleFormat(s.url, stream.headers)
                  : null);
          return (
            url: await _route(stream, s.url, external, ext: ext),
            label: s.label,
          );
        }(),
      for (final a in stream.audios)
        () async {
          return (url: await _route(stream, a.url, external), label: a.label);
        }(),
    ]);
    return PlayableAddress(
      url,
      headers: stream.isHls || stream.isLocal ? null : stream.headers,
      hls: stream.isHls,
      subtitles: files.sublist(0, stream.subtitles.length),
      audios: files.sublist(stream.subtitles.length),
    );
  }

  Future<String> _route(
    VideoStream stream,
    String url,
    bool external, {
    String? ext,
  }) => switch (DownloadLocation.parse(url)) {
    (DocumentFolder(:final tree, :final id), final file)
        // A whole file (an MP4, or a torrent's Matroska): through the relay it'd be read into memory in one piece.
        when file.endsWith('.mp4') || file.endsWith('.mkv') =>
      relay.documentVideo(tree, id, file),
    (DocumentFolder(:final tree, :final id), final file) => relay.documentFile(
      tree,
      id,
      file,
    ),
    (LocalFolder(:final path), final file) =>
      // media_kit prefixes Windows file paths with \\?\, which FFmpeg's HLS
      // resolver cannot use to locate relative segments. Serve downloaded HLS
      // and its sidecars through the existing on-device relay instead.
      external || (Platform.isWindows && stream.isHls)
          ? relay.localFile(path, file)
          : Future.value(url),
    _ => relay.remote(
      url,
      stream.headers,
      ext ?? _extOf(url),
      key: url == stream.url ? stream.key : null,
      audioLanguage: url == stream.url ? stream.audioLanguage : null,
    ),
  };
}
