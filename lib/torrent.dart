import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show AppLifecycleListener;
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import 'hls_proxy.dart';
import 'metadata.dart';
import 'settings.dart';
import 'sources.dart';
import 'torrent_engine.dart';

/// How SeaDex's editors rate a release: the best one for the show, or an alternative to it.
enum Curated { best, alt }

/// A torrent listed on Nyaa, or picked on SeaDex.
class Release {
  const Release(
    this.title,
    this.hash, {
    this.seeders = 0,
    this.trusted = false,
    this.curated,
    this.files,
    this.page,
    this.torrentUrl,
  });
  final String title, hash;
  final int seeders;
  final bool trusted;

  /// Its rating on SeaDex; null when it isn't there.
  final Curated? curated;

  /// The names of its files, when known before it's added (SeaDex lists them).
  final List<String>? files;

  /// Its page on Nyaa, which shows its seeders, for one found on SeaDex.
  final String? page;

  /// Direct `.torrent` file URL (e.g. Nyaa's `/download/<id>.torrent`), which avoids slow BEP-9 magnet metadata waits.
  final String? torrentUrl;

  /// The group that released it: the "[Group]" its title starts with.
  String? get group => _groupTag.firstMatch(title)?[1];

  static const defaultTrackers = [
    'http://nyaa.tracker.wf:7777/announce',
    'udp://tracker.opentrackr.org:1337/announce',
    'udp://open.stealth.si:80/announce',
    'udp://tracker.torrent.eu.org:451/announce',
    'udp://exodus.desync.com:6969/announce',
  ];

  String get magnet =>
      'magnet:?xt=urn:btih:$hash&dn=${Uri.encodeQueryComponent(title)}'
      '${[for (final tr in defaultTrackers) '&tr=${Uri.encodeQueryComponent(tr)}'].join()}';
}

final _groupTag = RegExp(r'^\[([^\]]+)\]');

String? _nyaaTorrentUrl(String? linkOrView) {
  if (linkOrView == null) return null;
  if (linkOrView.endsWith('.torrent')) return linkOrView;
  final view = RegExp(r'^https://nyaa\.si/view/(\d+)').firstMatch(linkOrView);
  return view == null ? null : 'https://nyaa.si/download/${view[1]}.torrent';
}

/// The releases in a Nyaa RSS page.
List<Release> nyaaReleases(String rss) => [
  for (final item in RegExp(r'<item>([\s\S]*?)</item>').allMatches(rss))
    if (_tag(item[1]!, 'nyaa:infoHash') case final hash?)
      Release(
        _unescape(_tag(item[1]!, 'title') ?? ''),
        hash.toLowerCase(),
        seeders: int.tryParse(_tag(item[1]!, 'nyaa:seeders') ?? '') ?? 0,
        trusted: _tag(item[1]!, 'nyaa:trusted') == 'Yes',
        torrentUrl: _nyaaTorrentUrl(_tag(item[1]!, 'link')),
      ),
];

/// The releases in SeaDex's answer for a show ([show] names them), those on Nyaa: a private tracker's hash is
/// withheld. SeaDex lists no seeders.
List<Release> seadexReleases(Map json, String show) => [
  for (final entry in json['items'] as List? ?? const [])
    for (final t in entry['expand']?['trs'] as List? ?? const [])
      if (t['tracker'] == 'Nyaa' &&
          RegExp(r'^[0-9a-fA-F]{40}$').hasMatch('${t['infoHash']}'))
        Release(
          [
            '[${t['releaseGroup']}] $show',
            if (t['dualAudio'] == true) '[Dual Audio]',
            // Its files say what the release doesn't: the resolution, which ranks it.
            if (RegExp(
                  r'\b(2160|1080|720|480)p\b',
                ).firstMatch('${(t['files'] as List?)?.firstOrNull?['name']}')
                case final m?)
              '(${m[0]})',
          ].join(' '),
          '${t['infoHash']}'.toLowerCase(),
          curated: t['isBest'] == true ? Curated.best : Curated.alt,
          files: [
            for (final f in t['files'] as List? ?? const [])
              '${f['name']}'.split('/').last,
          ],
          page: '${t['url']}',
          torrentUrl: _nyaaTorrentUrl('${t['url']}'),
        ),
];

/// The seeders and trust a Nyaa torrent page shows.
({int seeders, bool trusted}) nyaaPage(String html) => (
  seeders:
      int.tryParse(
        RegExp(r'Seeders:</div>\s*<div[^>]*>\s*<span[^>]*>(\d+)')
                .firstMatch(html)?[1] ??
            '',
      ) ??
      0,
  trusted: html.contains('panel panel-success'),
);

String? _tag(String xml, String name) =>
    RegExp('<$name>([^<]*)</$name>').firstMatch(xml)?[1]?.trim();

String _unescape(String s) => s
    .replaceAllMapped(
      RegExp(r'&#(\d+);'),
      (m) => String.fromCharCode(int.parse(m[1]!)),
    )
    .replaceAll('&quot;', '"')
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>')
    .replaceAll('&amp;', '&');

/// What a release or file name says it holds: the season it names, if any, and its first and last episode (the same
/// for one episode); no episodes when it numbers none (a season pack).
typedef Held = ({int? season, num? from, num? to});

// Built once: a search reads hundreds of names, and each is tried against most of these.
final _noise = RegExp(
      r'\[[0-9a-f]{8}\]|\.(mkv|mp4|avi|webm)$|\b\d{3,4}[pi]\b|\b\d{3,4}x\d{3,4}\b|\b[xh]\.?26[45]\b'
      r'|\b(?:8|10)[- ]?bits?\b|\d\.\d\b|\b(?:19|20)\d\d\b',
      caseSensitive: false,
    ),
    _seasonEpisode = RegExp(
      r'\bS(\d{1,2})[\s.]?E(\d{1,4}(?:\.5)?)(?:v\d)?(?:\s?-\s?E?(\d{1,4}))?\b',
      caseSensitive: false,
    ),
    _seasonMarker = RegExp(
      r'\bS(\d{1,2})(?:v\d)?\b|\bSeason (\d{1,2})\b|\b(\d{1,2})(?:st|nd|rd|th) Season\b',
      caseSensitive: false,
    ),
    // "(01-28)", "01 ~ 12"; never "Title - 05", which is one episode.
    _episodeRange = RegExp(
      r'(?<![\w.])(\d{1,4})(?:-|\s?~\s?| to )(\d{1,4})(?![\w.])',
    ),
    _dashed = RegExp(r'\s-\s(\d{1,4}(?:\.5)?)(?:v\d)?(?=\s|$|\[|\()'),
    _spelled = RegExp(
      r'\bEp?(?:isode)?\.?\s?(\d{1,4})(?:v\d)?\b',
      caseSensitive: false,
    ),
    _bracketed = RegExp(r'\[(\d{1,4})(?:v\d)?\]'),
    _leading = RegExp(r'^\s*(\d{1,4})(?:v\d)?(?=\s|$)');

Held episodesIn(String name) {
  final s = name.replaceAll(_noise, ' ').replaceAll('_', ' ');
  num n(String v) => num.parse(v);
  final se = _seasonEpisode.firstMatch(s);
  if (se != null) {
    return (season: int.parse(se[1]!), from: n(se[2]!), to: n(se[3] ?? se[2]!));
  }
  final marker = _seasonMarker.firstMatch(s);
  final season = marker == null
      ? null
      : int.parse(marker[1] ?? marker[2] ?? marker[3]!);
  final range = _episodeRange.firstMatch(s);
  if (range != null && n(range[1]!) < n(range[2]!)) {
    return (season: season, from: n(range[1]!), to: n(range[2]!));
  }
  final one =
      // The last " - 05": a title may have a " - " of its own.
      _dashed.allMatches(s).lastOrNull ??
      _spelled.firstMatch(s) ??
      _bracketed.firstMatch(s) ??
      _leading.firstMatch(s);
  final v = one == null ? null : n(one[1]!);
  return (season: season, from: v, to: v);
}

/// Whether [held] has episode [n] of the AniList entry, which is TVDB [season] and counts [absolute] from the
/// show's start. A name without a season counts from the start (most groups number sequels on).
// shortcut: with ani.zip down a sequel's "Show - 03" passes for its episode 3, when a release with no season is S1's
bool covers(Held held, num n, {num? absolute, int season = 1}) {
  final want = held.season == null
      ? absolute ?? n
      : held.season == season
      ? n
      : null;
  if (want == null || held.from == null) return false;
  return held.from! <= want && want <= held.to!;
}

/// A season pack that numbers no episodes ("Show - S01", "Show 2nd Season [Batch]"), whose files are looked through
/// for the one wanted. One naming no season counts only when it says it's a batch, and as the first season.
bool _wholeSeason(Held held, String title, int season) =>
    held.from == null &&
    (held.season != null
        ? held.season == season
        : season == 1 &&
              RegExp(r'batch|complete', caseSensitive: false).hasMatch(title));

const _videoExtensions = {'mkv', 'mp4', 'avi', 'webm', 'm4v'};

/// The file in a torrent that holds the episode: the one whose name numbers it, else its only video.
int? pickFile(List<String> names, bool Function(String name) wanted) {
  final videos = [
    for (final (i, name) in names.indexed)
      if (_videoExtensions.contains(name.split('.').last.toLowerCase())) i,
  ];
  return videos.where((i) => wanted(names[i])).firstOrNull ??
      (videos.length == 1 ? videos.single : null);
}

/// A debrid service: it fetches the torrent on its own servers and hands back a plain HTTPS link.
abstract class Debrid {
  /// A link to the file [wanted] picks in [release]; throws when the service can't give one at once (not cached).
  Future<String> link(Release release, bool Function(String name) wanted);

  /// Which of [hashes] the service has ready; null when it only says so once one is tried.
  Future<Set<String>>? cached(List<String> hashes) => null;

  static Debrid of(DebridService service, String key) => switch (service) {
    DebridService.torbox => TorBox(key),
    DebridService.realDebrid => RealDebrid(key),
    DebridService.premiumize => Premiumize(key),
    DebridService.allDebrid => AllDebrid(key),
    DebridService.debridLink => DebridLink(key),
  };

  static final _instances = <DebridService, (String key, Debrid instance)>{};

  /// The services the user saved a key for, in the order they're tried. Instances are reused while a key stays the
  /// same so batch file lists and links stay warm across episodes.
  static List<Debrid> get saved => [
    for (final s in DebridService.values)
      if (Settings.debridKey(s) case final key when key.isNotEmpty)
        switch (_instances[s]) {
          (final keptKey, final instance) when keptKey == key => instance,
          _ => (_instances[s] = (key, of(s, key))).$2,
        },
  ];
}

/// Bounded TTL cache for batch torrent metadata/links on a [Debrid] instance.
class _TtlCache<K, V> {
  _TtlCache(this.ttl, {this.maxEntries = 64});
  final Duration ttl;
  final int maxEntries;
  final _entries = <K, (V value, DateTime at)>{};

  V? get(K key) {
    final entry = _entries.remove(key);
    if (entry == null) return null;
    if (DateTime.now().difference(entry.$2) >= ttl) return null;
    _entries[key] = entry;
    return entry.$1;
  }

  void set(K key, V value) {
    _entries.remove(key);
    if (_entries.length >= maxEntries) _entries.remove(_entries.keys.first);
    _entries[key] = (value, DateTime.now());
  }

  void remove(K key) => _entries.remove(key);
}

/// How long to wait between asking a service again; replaced in tests.
@visibleForTesting
Duration debridWait = const Duration(seconds: 1);

/// The JSON answer to [request], asked up to three times while the service is busy or down for a moment.
Future<dynamic> _json(http.BaseRequest request) async {
  for (var attempt = 1; ; attempt++) {
    // A request goes out once, so each try sends a copy. (A form with parts can't be copied, and gets one.)
    final response = await send(
      request is http.Request
          ? (http.Request(request.method, request.url)
              ..headers.addAll(request.headers)
              ..bodyBytes = request.bodyBytes)
          : request,
    );
    if (const {429, 502, 503, 504}.contains(response.statusCode) &&
        request is http.Request &&
        attempt < 3) {
      await Future.delayed(debridWait * attempt);
      continue;
    }
    if (response.statusCode >= 300) {
      throw HttpException('HTTP ${response.statusCode}', uri: request.url);
    }
    return response.body.isEmpty ? null : jsonDecode(response.body);
  }
}

/// [hashes] checked a hundred at a time: a long show's would make an address too long for the service to take.
Future<Set<String>> _inChunks(
  List<String> hashes,
  Future<Iterable<String>> Function(List<String> some) check,
) async => {
  for (final found in await Future.wait([
    for (var i = 0; i < hashes.length; i += 100)
      check(hashes.skip(i).take(100).toList()),
  ]))
    ...found,
};

/// The link of the file [wanted] picks among [files].
String _linkIn(
  List<({String name, String? link})> files,
  bool Function(String) wanted,
) {
  final pick = pickFile([
    for (final f in files) f.name.split('/').last, // without its folders
  ], wanted);
  if (pick == null) throw StateError('No such episode in the torrent');
  return files[pick].link ?? (throw StateError('Not cached'));
}

class TorBox extends Debrid {
  TorBox(this.key);
  final String key;

  static const _api = 'https://api.torbox.app/v1/api/torrents';
  Map<String, String> get _auth => {'Authorization': 'Bearer $key'};
  final _batchFiles = _TtlCache<String, (Object id, List<({String name, Object id})> files)>(
    const Duration(minutes: 30),
  );

  Future<dynamic> _get(String path) async {
    final body = await _json(
      http.Request('GET', Uri.parse('$_api/$path'))..headers.addAll(_auth),
    );
    if (body['success'] != true) throw StateError('${body['detail']}');
    return body['data'];
  }

  @override
  Future<Set<String>> cached(List<String> hashes) => _inChunks(
    hashes,
    (some) async => [
      for (final t
          in await _get('checkcached?hash=${some.join(',')}&format=list')
                  as List? ??
              const [])
        '${t['hash']}'.toLowerCase(),
    ],
  );

  @override
  Future<String> link(Release release, bool Function(String) wanted) async {
    if (_batchFiles.get(release.hash) case (final id, final files)) {
      final pick = pickFile([for (final f in files) f.name], wanted);
      if (pick != null) {
        try {
          return '${await _get('requestdl?token=$key&torrent_id=$id&file_id=${files[pick].id}')}';
        } catch (_) {
          _batchFiles.remove(release.hash);
        }
      }
    }
    final added = await _json(
      http.MultipartRequest('POST', Uri.parse('$_api/createtorrent'))
        ..headers.addAll(_auth)
        // Nothing is left downloading on the account for a torrent it doesn't have.
        ..fields.addAll({
          'magnet': release.magnet,
          'add_only_if_cached': 'true',
        }),
    );
    if (added['success'] != true) throw StateError('${added['detail']}');
    final id = added['data']['torrent_id'] as Object;
    final rawFiles =
        (await _get('mylist?id=$id&bypass_cache=true'))['files'] as List;
    final files = [
      for (final f in rawFiles)
        (name: '${f['short_name'] ?? f['name']}', id: f['id'] as Object),
    ];
    _batchFiles.set(release.hash, (id, files));
    final pick = pickFile([for (final f in files) f.name], wanted);
    if (pick == null) throw StateError('No such episode in the torrent');
    return '${await _get('requestdl?token=$key&torrent_id=$id&file_id=${files[pick].id}')}';
  }
}

class RealDebrid extends Debrid {
  RealDebrid(this.key);
  final String key;

  static const _api = 'https://api.real-debrid.com/rest/1.0';

  Future<dynamic> _call(
    String method,
    String path, [
    Map<String, String>? form,
  ]) => _json(
    http.Request(method, Uri.parse('$_api/$path'))
      ..headers['Authorization'] = 'Bearer $key'
      ..bodyFields = form ?? const {},
  );

  @override
  Future<String> link(Release release, bool Function(String) wanted) async {
    final id = (await _call('POST', 'torrents/addMagnet', {
      'magnet': release.magnet,
    }))['id'];
    try {
      Future<Map> info() async => await _call('GET', 'torrents/info/$id');
      var torrent = await info();
      final pollWait = debridWait ~/ 4;
      for (var i = 0; torrent['status'] == 'magnet_conversion' && i < 20; i++) {
        await Future.delayed(pollWait);
        torrent = await info();
      }
      final files = torrent['files'] as List;
      final pick = pickFile([
        for (final f in files)
          '${f['path']}'.split('/').last, // without its folders
      ], wanted);
      if (pick == null) throw StateError('No such episode in the torrent');
      await _call('POST', 'torrents/selectFiles/$id', {
        'files': '${files[pick]['id']}',
      });
      // Cached, it's downloaded at once; anything else would make the player wait for Real-Debrid to fetch it.
      for (var i = 0; i < 6; i++) {
        torrent = await info();
        if (torrent['status'] == 'downloaded') break;
        await Future.delayed(pollWait);
      }
      if (torrent['status'] != 'downloaded') throw StateError('Not cached');
      return (await _call('POST', 'unrestrict/link', {
        'link': (torrent['links'] as List).first,
      }))['download'];
    } catch (_) {
      await _call('DELETE', 'torrents/delete/$id').catchError((_) {});
      rethrow;
    }
  }
}

class Premiumize extends Debrid {
  Premiumize(this.key);
  final String key;
  final _batchLinks = _TtlCache<String, List<({String name, String? link})>>(
    const Duration(minutes: 30),
  );

  Future<Map> _post(String path, String body) async {
    final answer = await _json(
      http.Request('POST', Uri.parse('https://www.premiumize.me/api/$path'))
        ..headers['Authorization'] = 'Bearer $key'
        ..headers['Content-Type'] = 'application/x-www-form-urlencoded'
        ..body = body,
    );
    if (answer['status'] != 'success') throw StateError('${answer['message']}');
    return answer;
  }

  @override
  Future<Set<String>> cached(List<String> hashes) => _inChunks(hashes, (
    some,
  ) async {
    final has =
        (await _post(
              'cache/check',
              [
                for (final h in some)
                  'items[]=${Uri.encodeQueryComponent('magnet:?xt=urn:btih:$h')}',
              ].join('&'),
            ))['response']
            as List;
    return [
      for (final (i, h) in some.indexed)
        if (has[i] == true) h,
    ];
  });

  @override
  Future<String> link(Release release, bool Function(String) wanted) async {
    if (_batchLinks.get(release.hash) case final files?) {
      return _linkIn(files, wanted);
    }
    // Answers only for what's cached, and adds nothing to the account.
    final answer = await _post(
      'transfer/directdl',
      'src=${Uri.encodeQueryComponent(release.magnet)}',
    );
    final files = [
      for (final f in answer['content'] as List? ?? const [])
        (name: '${f['path']}', link: f['link'] as String?),
    ];
    if (files.isNotEmpty) _batchLinks.set(release.hash, files);
    return _linkIn(files, wanted);
  }
}

class AllDebrid extends Debrid {
  AllDebrid(this.key);
  final String key;
  final _batchFiles = _TtlCache<String, List<({String name, String? link})>>(
    const Duration(minutes: 30),
  );

  Future<Map> _post(String path, Map<String, String> form) async {
    final answer = await _json(
      http.Request('POST', Uri.parse('https://api.alldebrid.com/v4/$path'))
        ..headers['Authorization'] = 'Bearer $key'
        ..bodyFields = form,
    );
    if (answer['status'] != 'success') {
      throw StateError('${answer['error']?['message']}');
    }
    return answer['data'];
  }

  /// The files under [nodes]: a folder holds its own under `e`.
  static Iterable<({String name, String? link})> _files(List nodes) sync* {
    for (final node in nodes) {
      if (node['e'] case final List inside) {
        yield* _files(inside);
      } else {
        yield (name: '${node['n']}', link: node['l']);
      }
    }
  }

  @override
  Future<String> link(Release release, bool Function(String) wanted) async {
    if (_batchFiles.get(release.hash) case final files?) {
      try {
        final file = await _post('link/unlock', {
          'link': _linkIn(files, wanted),
        });
        if (file['link'] case final String url) return url;
      } catch (_) {
        _batchFiles.remove(release.hash);
      }
    }
    final added =
        ((await _post('magnet/upload', {
                  'magnets[]': release.magnet,
                }))['magnets']
                as List)
            .first;
    if (added['error'] case final Map error) {
      throw StateError('${error['message']}');
    }
    final id = '${added['id']}';
    try {
      if (added['ready'] != true) throw StateError('Not cached');
      final held =
          ((await _post('magnet/files', {'id[]': id}))['magnets'] as List)
              .first;
      final files = _files(held['files'] as List).toList();
      _batchFiles.set(release.hash, files);
      final file = await _post('link/unlock', {
        'link': _linkIn(files, wanted),
      });
      return file['link'] ?? (throw StateError('Not ready yet'));
    } catch (_) {
      // Nothing is left downloading on the account.
      await _post('magnet/delete', {'id': id}).catchError((_) => const {});
      rethrow;
    }
  }
}

class DebridLink extends Debrid {
  DebridLink(this.key);
  final String key;
  final _batchLinks = _TtlCache<String, List<({String name, String? link})>>(
    const Duration(minutes: 30),
  );

  Future<dynamic> _call(
    String method,
    String path, [
    Map<String, Object>? json,
  ]) async {
    final request = http.Request(
      method,
      Uri.parse('https://debrid-link.com/api/v2/$path'),
    )..headers['Authorization'] = 'Bearer $key';
    if (json != null) {
      request
        ..headers['Content-Type'] = 'application/json'
        ..body = jsonEncode(json);
    }
    final answer = await _json(request);
    if (answer['success'] != true) throw StateError('${answer['error']}');
    return answer['value'];
  }

  @override
  Future<String> link(Release release, bool Function(String) wanted) async {
    if (_batchLinks.get(release.hash) case final files?) {
      return _linkIn(files, wanted);
    }
    final torrent = await _call('POST', 'seedbox/add', {
      'url': release.magnet,
      'wait': false,
    });
    try {
      if (torrent['downloadPercent'] != 100) throw StateError('Not cached');
      final files = [
        for (final f in torrent['files'] as List)
          (name: '${f['name']}', link: f['downloadUrl'] as String?),
      ];
      _batchLinks.set(release.hash, files);
      return _linkIn(files, wanted);
    } catch (_) {
      // Nothing is left downloading on the account.
      await _call(
        'DELETE',
        'seedbox/${torrent['id']}/remove',
      ).catchError((_) => null);
      rethrow;
    }
  }
}

/// Peer-to-peer streaming engine for all platforms:
/// - Desktop (Linux, Windows, macOS): uses `rqbit` bundled beside the app when present, falling back to the
///   in-process [BuiltInTorrentEngine] if `rqbit` is unavailable.
/// - Mobile (Android, iOS): runs [BuiltInTorrentEngine] in-process over a loopback HTTP Range server.
/// One torrent at a time: switching torrents cleans up the previous one and its temporary files.
class PeerEngine {
  /// The rqbit program beside the app's own; replaced in tests.
  @visibleForTesting
  static String program =
      '${File(Platform.resolvedExecutable).parent.path}${Platform.pathSeparator}'
      '${Platform.isWindows ? 'rqbit.exe' : 'rqbit'}';

  /// Where rqbit's API answers once started; set in tests to stand in for it.
  @visibleForTesting
  static Future<String>? api;

  /// Whether the in-process [BuiltInTorrentEngine] is enabled (true on all platforms; tests can turn it off to
  /// exercise debrid-only paths).
  @visibleForTesting
  static bool builtInEnabled = true;

  static String? _current;
  static Object? _currentId;
  static List<String>? _currentFiles;
  static int? _pid;
  static AppLifecycleListener? _exit;

  /// Whether the bundled `rqbit` desktop helper is present.
  static bool get hasRqbit =>
      (Platform.isLinux || Platform.isWindows || Platform.isMacOS) &&
      File(program).existsSync();

  /// Peer-to-peer streaming is available on all platforms (via `rqbit` on desktop or [BuiltInTorrentEngine]).
  static bool get available => hasRqbit || builtInEnabled;

  /// Starts rqbit in the background on desktop so it is already listening and DHT-bootstrapped before a torrent plays.
  static void warmUp() {
    if (hasRqbit && api == null) _running().then((_) {}, onError: (_) {});
  }

  /// Stops any active P2P stream and frees its temporary files while keeping desktop `rqbit` warm for the next play.
  static Future<void> stopStream() async {
    await BuiltInTorrentEngine.instance.stop();
    final id = _currentId;
    final running = api;
    _current = null;
    _currentId = null;
    _currentFiles = null;
    if (id != null && running != null) {
      try {
        final base = await running;
        await apiClient
            .post(Uri.parse('$base/torrents/$id/delete'))
            .timeout(const Duration(seconds: 3));
      } catch (_) {}
    }
  }

  /// Stops any active P2P torrent and shuts down the desktop `rqbit` process if running.
  static Future<void> stop() async {
    await BuiltInTorrentEngine.instance.stop();
    if (_pid case final pid?) {
      Process.killPid(pid);
      _pid = null;
    }
    api = null;
    _current = null;
    _currentId = null;
    _currentFiles = null;
  }

  /// Where the peer engine streams the file [wanted] picks in [release].
  static Future<String> stream(
    Release release,
    bool Function(String) wanted,
  ) async {
    if (hasRqbit || api != null) {
      try {
        return await _streamWithRqbit(release, wanted);
      } catch (_) {
        if (!builtInEnabled) rethrow;
        // Desktop rqbit failed to start or crashed: fall back to the built-in Dart BitTorrent engine.
      }
    }
    if (!builtInEnabled) {
      throw StateError('No peer-to-peer torrent engine is available');
    }
    return _streamWithBuiltIn(release, wanted);
  }

  static Future<String> _streamWithRqbit(
    Release release,
    bool Function(String) wanted,
  ) async {
    try {
      return await _stream(await _running(), release, wanted);
    } on SocketException {
      api = null; // it stopped, or was ended: started again
    } on http.ClientException {
      api = null;
    }
    _current = null;
    _currentId = null;
    _currentFiles = null;
    return _stream(await _running(), release, wanted);
  }

  static Future<Uint8List?> _fetchTorrentBytes(String? url) async {
    if (url == null || url.isEmpty) return null;
    try {
      final response = await apiClient
          .get(Uri.parse(url), headers: const {'User-Agent': userAgent})
          .timeout(const Duration(seconds: 6));
      if (response.statusCode == 200 && response.bodyBytes.isNotEmpty) {
        return response.bodyBytes;
      }
    } catch (_) {}
    return null;
  }

  static Future<String> _streamWithBuiltIn(
    Release release,
    bool Function(String) wanted,
  ) async {
    TorrentMeta? meta;
    if (await _fetchTorrentBytes(release.torrentUrl) case final bytes?) {
      try {
        final parsed = TorrentMeta.fromTorrentBytes(bytes);
        if (parsed.infoHashHex == release.hash.toLowerCase()) {
          meta = parsed;
        }
      } catch (_) {}
    }
    final trackers = {
      ...?meta?.trackers,
      ...Release.defaultTrackers,
    }.toList();
    return BuiltInTorrentEngine.instance.stream(
      infoHashHex: release.hash,
      trackers: trackers,
      initialMeta: meta,
      pickFileIndex: (names) => pickFile(names, wanted),
    );
  }

  /// Where rqbit answers, started unless it is already; a failed start is tried afresh next time.
  static Future<String> _running() => api ??= _start().catchError((Object e) {
    api = null;
    throw e;
  });

  static Future<String> _stream(
    String base,
    Release release,
    bool Function(String) wanted,
  ) async {
    Future<dynamic> post(String path, [Object body = '']) {
      final req = http.Request('POST', Uri.parse('$base$path'));
      if (body is Uint8List) {
        req
          ..bodyBytes = body
          ..headers['content-type'] = 'application/octet-stream';
      } else if (body is String) {
        req
          ..body = body
          ..headers['content-type'] = 'text/plain';
      } else {
        req
          ..body = jsonEncode(body)
          ..headers['content-type'] =
              'application/json'; // rqbit refuses JSON sent as anything else
      }
      return _json(req);
    }

    // Another episode of the same batch already loaded in rqbit: switch the active file without re-resolving metadata.
    if (_current == release.hash &&
        _currentId != null &&
        _currentFiles != null) {
      final pick = pickFile(_currentFiles!, wanted);
      if (pick == null) throw StateError('No such episode in the torrent');
      try {
        await post('/torrents/$_currentId/update_only_files', {
          'only_files': [pick],
        });
        return '$base/torrents/$_currentId/stream/$pick';
      } on HttpException {
        // Torrent was removed from rqbit: fall through and re-add it.
        _current = null;
        _currentId = null;
        _currentFiles = null;
      }
    }

    // Fast path: download `.torrent` over HTTPS (~100ms), pick the file locally, and skip `/torrents?list_only=true`
    // and BEP-9 magnet metadata exchange completely.
    Uint8List? torrentBytes;
    List<String>? names;
    if (await _fetchTorrentBytes(release.torrentUrl) case final bytes?) {
      try {
        final meta = TorrentMeta.fromTorrentBytes(bytes);
        if (meta.infoHashHex == release.hash.toLowerCase()) {
          torrentBytes = bytes;
          names = [for (final f in meta.files) f.name];
        }
      } catch (_) {}
    }

    if (names == null) {
      final files =
          (await post(
                '/torrents?list_only=true',
                release.magnet,
              ))['details']['files']
              as List;
      names = [
        for (final f in files)
          '${(f['components'] as List?)?.last ?? f['name']}',
      ];
    }
    final pick = pickFile(names, wanted);
    if (pick == null) throw StateError('No such episode in the torrent');
    if (_current case final old? when old != release.hash) {
      await post('/torrents/$old/delete').catchError((_) {});
    }
    final added = await post(
      '/torrents?overwrite=true&only_files=$pick',
      torrentBytes ?? release.magnet,
    );
    final id = added['id'] as Object;
    // Already added for another episode of the same batch: it fetches this one's file instead. (A torrent just
    // added has it already, and can't be changed while it starts.)
    if (added['details']['files'][pick]['included'] != true) {
      await post('/torrents/$id/update_only_files', {
        'only_files': [pick],
      });
    }
    _current = release.hash;
    _currentId = id;
    _currentFiles = names;
    return '$base/torrents/$id/stream/$pick';
  }

  static Future<String> _start() async {
    final temp = (await getTemporaryDirectory()).path;
    final pidFile = File('$temp/aniview-rqbit.pid');
    await _stopStale(pidFile);
    final dir = Directory('$temp/aniview-torrents');
    // What an earlier session streamed: nothing keeps it.
    if (await dir.exists()) await dir.delete(recursive: true);
    final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = socket.port;
    await socket.close();
    // Detached: on Windows a console program started otherwise opens a console window.
    final process = await Process.start(program, [
      '-v', 'warn',
      '--http-api-listen-addr', '127.0.0.1:$port',
      // Connects out only: no listening port to forward, nor a firewall prompt.
      '--disable-tcp-listen', '--disable-upnp-port-forward',
      '--disable-dht-persistence',
      'server', 'start', '--disable-persistence', dir.path,
    ], mode: ProcessStartMode.detachedWithStdio);
    _pid = process.pid;
    final log = <String>[];
    process.stderr
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) => (log..add(line)).length > 5 ? log.removeAt(0) : null);
    process.stdout.drain<void>().ignore();
    try {
      await pidFile.writeAsString('${process.pid}');
      _exit ??= AppLifecycleListener(
        onExitRequested: () async {
          await stop();
          return AppExitResponse.exit;
        },
      );
      final base = 'http://127.0.0.1:$port';
      for (var i = 0; i < 200; i++) {
        try {
          await _json(http.Request('GET', Uri.parse('$base/')));
          return base;
        } catch (_) {
          await Future.delayed(const Duration(milliseconds: 50));
        }
      }
      throw StateError('The torrent engine didn\'t start: ${log.join(' ')}');
    } catch (_) {
      Process.killPid(process.pid);
      rethrow;
    }
  }

  /// Ends the rqbit an earlier session left running (it closed without asking, or crashed), which would go on
  /// sharing its torrent. Only when that process is still rqbit: its number may have passed to another.
  static Future<void> _stopStale(File pidFile) async {
    try {
      final pid = int.parse(await pidFile.readAsString());
      final listing = Platform.isWindows
          ? await Process.run('tasklist', ['/FI', 'PID eq $pid', '/NH'])
          : await Process.run('ps', ['-p', '$pid', '-o', 'comm=']);
      if ('${listing.stdout}'.contains('rqbit')) Process.killPid(pid);
    } catch (_) {} // none recorded, or nothing to end
  }
}

/// Shows found on Nyaa, played through the user's debrid services when they have the torrent cached, else peer to
/// peer where [PeerEngine] runs.
/// A match is the entry's episode count: torrents aren't listed by show, so every episode it has is offered, and
/// each one's releases are looked up when it plays.
class TorrentSource extends Source {
  TorrentSource({this.net = const HttpNet()})
    : super('Torrents', 'https://nyaa.si');

  final Net net;
  final _seadexCache = _TtlCache<int, List<Release>>(
    const Duration(minutes: 10),
  );
  final _nyaaShowCache = _TtlCache<String, List<Release>>(
    const Duration(minutes: 10),
  );
  final _seededCache = _TtlCache<String, ({int seeders, bool trusted})>(
    const Duration(minutes: 10),
  );

  // shortcut: no manual matching; the search titles come from AniList. Search Nyaa here if titles prove unreliable.
  @override
  Future<List<SearchResult>> search(String query) async => const [];

  @override
  Future<String?> match(Map media) async {
    final count =
        media['episodes'] as int? ??
        switch (media['nextAiringEpisode']?['episode']) {
          final int next => next - 1,
          _ => null,
        } ??
        await mappingsOf(media)
            .then((z) => z['episodeCount'] as int?, onError: (_) => null);
    return count == null || count < 1 ? null : '$count';
  }

  @override
  Future<List<Episode>> episodesOf(String id) async => [
    for (var n = 1; n <= int.parse(id); n++) Episode(n, ref: n),
  ];

  @override
  Future<List<VideoStream>> streams(
    Map media,
    Episode episode, {
    required bool dub,
  }) async {
    Map zip;
    try {
      zip = await mappingsOf(media);
    } catch (_) {
      zip = const {};
    }
    final episodes = zip['episodes'] as Map? ?? const {};
    final n = episode.number;
    final absolute =
        episodes[epNumber(n)]?['absoluteEpisodeNumber'] as num? ?? n;
    final season = episodes['1']?['seasonNumber'] as int? ?? 1;
    final show = '${media['id'] ?? 'mal:${media['idMal']}'}';
    final (listed, picks) = await (
      this.releases(media, n, absolute, zip: zip, season: season),
      curatedReleases(media, zip),
    ).wait;
    // A pick found on Nyaa too keeps Nyaa's title and seeders.
    final byHash = {for (final r in listed) r.hash: r};
    final releases = [
      for (final r in picks)
        if (byHash.remove(r.hash) case final on?)
          Release(
            on.title,
            r.hash,
            seeders: on.seeders,
            trusted: on.trusted,
            curated: r.curated,
            files: r.files,
            torrentUrl: on.torrentUrl ?? r.torrentUrl,
          )
        else
          r,
      ...byHash.values,
    ];

    bool wanted(String file) {
      final held = episodesIn(file);
      return held.from == held.to &&
          covers(held, n, absolute: absolute, season: season);
    }

    bool holds(Release r) {
      if (r.files case final files?) return pickFile(files, wanted) != null;
      final held = episodesIn(r.title);
      return covers(held, n, absolute: absolute, season: season) ||
          _wholeSeason(held, r.title, season);
    }

    final candidates = [
      for (final r in releases)
        if (holds(r) &&
            (!dub ||
                RegExp(
                  r'dual[- ]?audio|\bdub',
                  caseSensitive: false,
                ).hasMatch(r.title)))
          r,
    ];
    final debrids = Debrid.saved;
    final hashes = [for (final r in candidates) r.hash];
    // Run Nyaa page seeder lookups and debrid cache checks in parallel instead of serially.
    final (found, ready) = await (
      Future.wait([
        for (final r in candidates)
          r.page == null ? Future.value(r) : _seeded(r),
      ]),
      hashes.isEmpty
          ? Future.value(const <Set<String>?>[])
          : Future.wait([
              for (final debrid in debrids)
                switch (debrid.cached(hashes)) {
                  final check? => check.then<Set<String>?>(
                    (has) => has,
                    onError: (_) => null,
                  ),
                  null => Future<Set<String>?>.value(),
                },
            ]),
    ).wait;
    final cached = {for (final has in ready) ...?has};
    // With every service's word on what it can play, the rest is left out.
    final onlyCached =
        ready.isNotEmpty && !ready.contains(null) && !PeerEngine.available;
    final ranked = rankReleases(
      found,
      cached,
      group: Settings.torrentGroup(show),
      maxHeight: Settings.streamQuality,
    ).where((r) => !onlyCached || cached.contains(r.hash)).take(6).toList();
    // Pre-warm rqbit on desktop when the top release isn't already debrid-cached.
    if (PeerEngine.available &&
        ranked.isNotEmpty &&
        !cached.contains(ranked.first.hash)) {
      PeerEngine.warmUp();
    }
    return [
      for (final r in ranked)
        VideoStream(
          _label(r, cached.contains(r.hash)),
          await HlsProxy.deferred(() async {
            // Skip debrid services that already reported they do not have this hash cached.
            final eligible = [
              for (var i = 0; i < debrids.length; i++)
                if (i >= ready.length ||
                    ready[i] == null ||
                    ready[i]!.contains(r.hash))
                  debrids[i],
            ];
            final url = await play(r, wanted, debrids: eligible);
            // The next episodes rank this group first, so a show doesn't change hands halfway.
            if (r.group case final group?) {
              Settings.rememberTorrentGroup(show, group);
            }
            return url;
          }, 'mkv'),
          const {},
        ),
    ];
  }

  /// SeaDex's (releases.moe) picks for the show, found by its AniList id: none for a show AniList doesn't know, or
  /// while SeaDex is down.
  Future<List<Release>> curatedReleases(Map media, Map zip) async {
    final id = media['id'] ?? zip['mappings']?['anilist_id'];
    if (id is! int) return const [];
    if (_seadexCache.get(id) case final cached?) return cached;
    try {
      final json = jsonDecode(
        await net.text(
          'https://seadex.moe/api/collections/entries/records'
          '?filter=${Uri.encodeQueryComponent('alID=$id')}&expand=trs&skipTotal=1',
        ),
      );
      final title = media['title'] as Map?;
      final picks = seadexReleases(
        json,
        '${title?['english'] ?? title?['romaji'] ?? ''}'.trim(),
      );
      _seadexCache.set(id, picks);
      return picks;
    } catch (_) {
      return const [];
    }
  }

  /// [r] with the seeders its Nyaa page shows, which SeaDex doesn't list; as it was when the page can't be read.
  Future<Release> _seeded(Release r) async {
    final url = r.page!;
    if (!url.startsWith('https://nyaa.si/view/')) return r;
    if (_seededCache.get(url) case final page?) {
      return Release(
        r.title,
        r.hash,
        seeders: page.seeders,
        trusted: page.trusted,
        curated: r.curated,
        files: r.files,
        torrentUrl: r.torrentUrl,
      );
    }
    try {
      final page = nyaaPage(await net.text(url));
      _seededCache.set(url, page);
      return Release(
        r.title,
        r.hash,
        seeders: page.seeders,
        trusted: page.trusted,
        curated: r.curated,
        files: r.files,
        torrentUrl: r.torrentUrl,
      );
    } catch (_) {
      return r;
    }
  }

  /// Nyaa's releases for the show: by title (whole seasons, the most seeded first), and by title and episode.
  Future<List<Release>> releases(
    Map media,
    num n,
    num absolute, {
    Map zip = const {},
    int season = 1,
  }) async {
    String q(String query, [String sort = '']) =>
        '$base/?page=rss&c=1_2&f=0&q=${Uri.encodeQueryComponent(query)}$sort';
    Object? failure;
    var answered = false;
    final showUrls = <String>{
      for (final t in searchTitles(media, zip)) q(t, '&s=seeders&o=desc'),
    };
    final urls = <String>{
      ...showUrls,
      for (final t in searchTitles(media, zip)) ...[
        q('$t ${epNumber(absolute).padLeft(2, '0')}'),
        if (absolute != n) q('$t ${epNumber(n).padLeft(2, '0')}'),
        // A sequel's episode named by its season: "Show S2 - 05".
        if (season > 1) q('$t S$season ${epNumber(n).padLeft(2, '0')}'),
      ],
    };
    final pages = await Future.wait([
      for (final url in urls)
        if (showUrls.contains(url) && _nyaaShowCache.get(url) != null)
          () async {
            answered = true;
            return _nyaaShowCache.get(url)!;
          }()
        else
          net
              .text(url)
              .then(
                (page) {
                  answered = true;
                  final found = nyaaReleases(page);
                  if (showUrls.contains(url)) _nyaaShowCache.set(url, found);
                  return found;
                },
                onError: (Object e) {
                  failure = e;
                  return <Release>[];
                },
              ),
    ]);
    // Nyaa is down, rather than without the show.
    if (!answered && failure != null) throw failure!;
    final seen = <String>{};
    return [
      for (final page in pages)
        for (final r in page)
          if (seen.add(r.hash)) r,
    ];
  }

  /// The address the release plays from: the first debrid service with it cached, else rqbit's. Throws when neither
  /// can play it, and the player moves on to the next release.
  @visibleForTesting
  static Future<String> play(
    Release r,
    bool Function(String) wanted, {
    List<Debrid>? debrids,
  }) async {
    Object error = StateError('No debrid service has it cached');
    for (final debrid in debrids ?? Debrid.saved) {
      try {
        return await debrid.link(r, wanted);
      } catch (e) {
        error = e; // not cached there: the next service
      }
    }
    if (!PeerEngine.available) throw error;
    return PeerEngine.stream(r, wanted);
  }
}

/// What Nyaa is searched for, at most [max]: the show's romaji and English titles, then ani.zip's and AniList's
/// synonyms, without the season or year AniList adds; then the same without punctuation, which groups often drop.
List<String> searchTitles(Map media, Map zip, {int max = 4}) {
  final suffix = RegExp(
    r'[\s:]*(\(\d{4}\)|\d+(st|nd|rd|th) Season|Season \d+|Part \d+|Cour \d+)$',
    caseSensitive: false,
  );
  final bases = [
    for (final t in [
      media['title']?['romaji'],
      media['title']?['english'],
      zip['titles']?['x-jat'],
      zip['titles']?['en'],
      ...?(media['synonyms'] as List?),
    ])
      // Nyaa's English-translated releases are named in Latin letters.
      if (t is String && !RegExp(r'[^\u0000-\u024F]').hasMatch(t))
        t.replaceAll('`', "'").replaceFirst(suffix, '').trim(),
  ];
  String plain(String t) => t
      .replaceAll(RegExp(r'''['’"]'''), '')
      .replaceAll(RegExp(r'[:!?,.\-–]+'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  final seen = <String>{};
  return [
    for (final t in [...bases, ...bases.map(plain)])
      if (t.length >= 3 && seen.add(t.toLowerCase())) t,
  ].take(max).toList();
}

final _releaseHeight = RegExp(
  r'\b(2160|1080|720|540|480|360)p\b',
  caseSensitive: false,
);

/// [releases] best first: cached on the debrid service, from the [group] last played for the show, SeaDex's best
/// then its alternatives, from a trusted uploader, 1080p (or sharpest within [maxHeight] when set), one episode
/// rather than a whole season, then the most seeded. A dead torrent is left out unless cached.
List<Release> rankReleases(
  List<Release> releases,
  Set<String> cached, {
  String? group,
  int maxHeight = 0,
}) {
  int flag(bool b) => b ? 1 : 0;
  // What each is ranked by, the most telling first; read once each, as the sort compares a release many times.
  List<int> rank(Release r) {
    final held = episodesIn(r.title);
    final h = int.tryParse(_releaseHeight.firstMatch(r.title)?[1] ?? '');
    return [
      if (maxHeight > 0) ...[
        h == null
            ? 1
            : h <= maxHeight
            ? 2
            : 0,
        if (h == null) 0 else h <= maxHeight ? h : -h,
      ],
      flag(cached.contains(r.hash)),
      flag(group != null && r.group == group),
      switch (r.curated) {
        Curated.best => 2,
        Curated.alt => 1,
        null => 0,
      },
      flag(r.trusted),
      r.title.contains('1080')
          ? 3
          : r.title.contains('720')
          ? 2
          : r.title.contains('2160')
          ? 1
          : 0,
      flag(held.from != null && held.from == held.to), // a single episode
      r.seeders,
    ];
  }

  final ranked =
      [
        for (final r in releases)
          if (r.seeders > 0 || cached.contains(r.hash)) (r, rank(r)),
      ]..sort((a, b) {
        for (var i = 0; i < a.$2.length; i++) {
          final order = b.$2[i] - a.$2[i];
          if (order != 0) return order;
        }
        return 0;
      });
  return [for (final (r, _) in ranked) r];
}

String _label(Release r, bool cached) => [
  r.group ?? 'Torrent',
  ?RegExp(r'\b(2160|1080|720|480)p\b').firstMatch(r.title)?[0],
  if (episodesIn(r.title) case (from: final a, to: final b, season: _)
      when a == null || a != b)
    'batch',
  ?switch (r.curated) {
    Curated.best => 'SeaDex best',
    Curated.alt => 'SeaDex alt',
    null => null,
  },
  cached ? 'cached' : '${r.seeders} seeds',
].join(' · ');
