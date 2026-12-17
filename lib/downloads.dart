import 'dart:math';
import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:path/path.dart' as p;

import 'anilist.dart';
import 'hls_proxy.dart';
import 'hls_remux.dart';
import 'metadata.dart';
import 'own_files.dart';
import 'settings.dart';
import 'site_listing.dart';
import 'sources.dart';
import 'states.dart';
import 'stream_address.dart';
import 'subtitles.dart';
import 'platform.dart';

final _unsafeInFolder = RegExp(r'[\\/:*?"<>|\x00-\x1f]'),
    _unsafeInFile = RegExp(r'[\\/:*?"<>|]'),
    _trailingDots = RegExp(r'[. ]+$');

// Built once: a playlist has a line per segment.
final _uriAttr = RegExp(r'URI="([^"]+)"'),
    _bandwidth = RegExp(r'BANDWIDTH=(\d+)'),
    _resolution = RegExp(r'RESOLUTION=\d+x(\d+)'),
    _labelHeight = RegExp(r'\b(\d{3,4})p\b');

enum DownloadExport { private, customFolder, gallery }

DownloadExport downloadExport(bool enabled, String folder) => !enabled
    ? DownloadExport.private
    : folder.isNotEmpty
    ? DownloadExport.customFolder
    : DownloadExport.gallery;

enum DownloadStatus { queued, downloading, done, failed }

/// The [Download.source] of an episode that's a video file the user already had, not one downloaded here.
const ownFiles = 'Your files';

class Download {
  Download({
    required this.media,
    required this.source,
    required this.number,
    required this.dub,
    required this.ref,
    this.title,
    this.thumbnail,
    this.status = DownloadStatus.queued,
    this.progress = 0,
    this.bytes = 0,
    this.error,
    this.subtitles = const [],
    this.skips = const [],
    this.storageUri,
    this.storagePath,
    this.video,
    this.file,
    this.galleryUri,
  });

  final Map media;
  final String source;
  final num number;
  final bool dub;
  final Object ref;
  final String? title, thumbnail;
  DownloadStatus status;
  double progress;
  int bytes;
  String? error;
  List<Subtitle> subtitles; // file names inside the download folder
  List<SkipTime> skips;
  String? storageUri;
  String? storagePath;
  String get relativeFolder => storagePath ?? id;
  String get exportFolder {
    final title = titleOf(media)
        .replaceAll(_unsafeInFolder, '')
        .replaceAll(_trailingDots, '')
        .trim();
    return '${title.isEmpty ? "Anime" : title}/Episode ${epNumber(number)}-${dub ? "dub" : "sub"}';
  }

  /// The episode's MP4 inside its folder; null while it's still (or, made before MP4s, only) an HLS playlist.
  String? video;

  /// The user's own video, played from where it is and never deleted: its path, relative when it's inside the
  /// download folder. Null for a download, and for a file copied in.
  String? file;

  /// A file the user already had. Its audio isn't known, so it plays whether sub or dub is chosen.
  bool get ownFile => source == ownFiles;

  /// The copy saved to the gallery, deleted with the download.
  String? galleryUri;

  /// Fires on this download's progress updates ([progress], [bytes]), at most 10 times a second, for the one row
  /// showing it. Anything else about it (its status, its place in the list) changes through [Downloads] itself.
  Listenable get ticks => _ticks;
  final _ticks = _Ticks();

  /// "Title - Episode 3 (Dub)", safe as a file name.
  String get name =>
      '${titleOf(media)} - Episode ${epNumber(number)}${dub ? ' (Dub)' : ''}'
          .replaceAll(_unsafeInFile, '');

  /// What this download's own video may be called in its folder; any other there is the user's.
  Set<String> get videoNames => {?video, '$name.mp4', '$name.mkv'};

  String get id => '${media['id']}-${epNumber(number)}-${dub ? 'dub' : 'sub'}';

  Episode get episode =>
      Episode(number, title: title, thumbnail: thumbnail, ref: ref);

  Map<String, dynamic> toJson() => {
    'media': media,
    'source': source,
    'number': number,
    'dub': dub,
    'ref': ref,
    'title': title,
    'thumbnail': thumbnail,
    'status': status.name,
    'progress': progress,
    'bytes': bytes,
    'error': error,
    'storageUri': storageUri,
    'storagePath': storagePath,
    'video': video,
    'file': file,
    'galleryUri': galleryUri,
    'subtitles': [
      for (final s in subtitles) {'label': s.label, 'file': s.url},
    ],
    'skips': [
      for (final s in skips)
        {
          'type': s.type.name,
          'start': s.start.inMilliseconds,
          'end': s.end.inMilliseconds,
        },
    ],
  };

  factory Download.fromJson(Map json) => Download(
    media: json['media'],
    source: json['source'],
    number: json['number'],
    dub: json['dub'] == true,
    ref: json['ref'],
    title: json['title'],
    thumbnail: json['thumbnail'],
    status:
        DownloadStatus.values.asNameMap()[json['status']] ??
        DownloadStatus.failed,
    progress: (json['progress'] as num? ?? 0).toDouble(),
    bytes: json['bytes'] ?? 0,
    error: json['error'],
    storageUri: json['storageUri'],
    storagePath: json['storagePath'],
    video: json['video'],
    file: json['file'],
    galleryUri: json['galleryUri'],
    subtitles: [
      for (final s in json['subtitles'] as List? ?? const [])
        Subtitle(s['label'], s['file']),
    ],
    skips: [
      for (final s in json['skips'] as List? ?? const [])
        SkipTime(
          SkipType.values.byName(s['type']),
          Duration(milliseconds: s['start']),
          Duration(milliseconds: s['end']),
        ),
    ],
  );
}

class _Ticks extends ChangeNotifier {
  void fire() => notifyListeners();
}

/// The downloads in an index file; an entry that can't be read is skipped, not the whole list (the next save would
/// otherwise write the empty list over every download).
@visibleForTesting
List<Download> readIndex(String json) => [
  for (final entry in jsonDecode(json) as List) ?_tryParse(entry),
];

/// The folder a new download of [d] goes in: [Download.exportFolder], unless another show already in [items] uses
/// that show folder, in which case the show's id is added (`Title [id]/Episode 3-sub`). A show whose earlier
/// episodes already have a folder keeps using it, so its episodes never split.
@visibleForTesting
String newDownloadFolder(Download d, Iterable<Download> items) {
  final episode = p.posix.basename(d.exportFolder);
  String? showFolder(Download other) => other.storagePath?.contains('/') == true
      ? p.posix.dirname(other.storagePath!)
      : null;
  for (final other in items) {
    if (identical(other, d) || other.media['id'] != d.media['id']) continue;
    if (showFolder(other) case final show?) return '$show/$episode';
  }
  final show = p.posix.dirname(d.exportFolder);
  // Case-blind: Windows, macOS and Android's shared storage treat "Title" and "title" as one folder.
  final taken = items.any(
    (other) =>
        other.media['id'] != d.media['id'] &&
        showFolder(other)?.toLowerCase() == show.toLowerCase(),
  );
  return taken ? '$show [${d.media['id']}]/$episode' : d.exportFolder;
}

Download? _tryParse(Object? json) {
  try {
    return Download.fromJson(json as Map);
  } catch (_) {
    return null;
  }
}

/// The queue's state machine, in memory: what's waiting, what's running, what failed, and what a removal during a
/// run cancels. [Downloads] drives it and does the actual fetching.
class DownloadQueue {
  /// [saved] is the list from the previous run; what was downloading when the app closed is queued again.
  DownloadQueue([Iterable<Download> saved = const []]) {
    items.addAll(saved);
    for (final d in items.where(
      (d) => d.status == DownloadStatus.downloading,
    )) {
      d.status = DownloadStatus.queued;
    }
  }

  final List<Download> items = _IndexedDownloads();

  /// The download being fetched.
  Download? active;

  /// The active download was removed: its work stops, and it isn't marked failed.
  bool get cancelled => active != null && !items.contains(active);

  /// Whether this episode (its [entry], if any) still needs queueing: never queued, or failed last time.
  static bool needsDownload(Download? d) =>
      d == null || d.status == DownloadStatus.failed;

  /// The download entry (in any state) for this episode and audio.
  Download? entry(Map media, num number, bool dub) =>
      (items as _IndexedDownloads).entry(media, number, dub);

  /// The finished download of this episode, in either audio when [dub] is null.
  Download? finished(Map media, num number, bool? dub) =>
      (items as _IndexedDownloads).finished(media, number, dub);

  /// Queues [episodes], skipping ones already queued or saved and retrying failed ones.
  void enqueue(
    Map media,
    String source,
    Iterable<Episode> episodes, {
    required bool dub,
  }) {
    for (final episode in episodes) {
      final existing = entry(media, episode.number, dub);
      if (!needsDownload(existing)) continue;
      // A retry uses the source and episode picked now, not the one that couldn't download it.
      final replacement = Download(
        media: media,
        source: source,
        number: episode.number,
        dub: dub,
        ref: episode.ref,
        title: episode.title,
        thumbnail: episode.thumbnail,
      );
      if (existing == null) {
        items.add(replacement);
      } else {
        items[items.indexOf(existing)] = replacement;
      }
    }
  }

  void retry(Download d) {
    if (!needsDownload(d)) return;
    d
      ..status = DownloadStatus.queued
      ..progress = 0
      ..bytes = 0
      ..error = null;
  }

  /// The next to fetch: the earliest queued.
  Download? get nextQueued =>
      items.where((d) => d.status == DownloadStatus.queued).firstOrNull;

  void markStarted(Download d) {
    active = d;
    d
      ..status = DownloadStatus.downloading
      ..progress = 0
      ..bytes = 0
      ..error = null;
  }

  void markDone(Download d) => d.status = DownloadStatus.done;

  void markFailed(Download d, String error) {
    if (!items.contains(d)) return; // removed while downloading
    d
      ..status = DownloadStatus.failed
      ..error = error;
  }

  /// The active download has stopped, however it ended.
  void finish() => active = null;

  /// Drops [d]; true when it was the active one, whose fetch must stop.
  bool remove(Download d) {
    items.remove(d);
    return identical(active, d);
  }

  /// Drops everything; true when a fetch was running and must stop.
  bool clear() {
    items.clear();
    return active != null;
  }
}

/// A list of downloads that also finds one by episode and audio without a scan: every episode row on screen looks
/// itself up on every change to the list. Any change to the list (the queue's, or a test's straight to [items]) drops
/// the index, rebuilt on the next lookup; progress changes no entry, so lookups between changes are O(1).
class _IndexedDownloads extends ListBase<Download> {
  final _list = <Download>[];
  Map<(Object?, num, bool), Download>? _byEpisode;

  /// Every download of an episode with its place in the list, whatever its audio or status.
  Map<(Object, num), List<(int, Download)>>? _ofEpisode;

  /// The shows indexed without both ids, and what they had: [Tracker.resolveIds] fills those in later, in the same
  /// map.
  final _unresolved = <(Map media, Object? id, Object? mal)>[];

  void _changed() {
    _byEpisode = null;
    _ofEpisode = null;
  }

  /// Drops the indexes when a show in them has been given an id since.
  void _checkIds() {
    if (_unresolved.any((s) => s.$1['id'] != s.$2 || s.$1['idMal'] != s.$3)) {
      _changed();
    }
    if (_byEpisode != null || _ofEpisode != null) return;
    _unresolved
      ..clear()
      ..addAll([
        for (final d in _list)
          if (d.media['id'] is! int || d.media['idMal'] == null)
            (d.media, d.media['id'], d.media['idMal']),
      ]);
  }

  /// The first finished download of this episode in list order, in either audio when [dub] is null. A download's
  /// status changes without the list changing, so it's read now, not indexed.
  Download? finished(Map media, num number, bool? dub) {
    _checkIds();
    if (_ofEpisode == null) {
      final all = _ofEpisode = {};
      for (final (i, d) in _list.indexed) {
        for (final id in _idsOf(d.media)) {
          (all[(id, d.number)] ??= []).add((i, d));
        }
      }
    }
    (int, Download)? first;
    for (final id in _idsOf(media)) {
      for (final (i, d)
          in _ofEpisode![(id, number)] ?? const <(int, Download)>[]) {
        if (first != null && first.$1 <= i) break;
        if (d.status == DownloadStatus.done &&
            (dub == null || d.dub == dub || d.ownFile) &&
            Show(d.media).sameAs(media)) {
          first = (i, d);
          break;
        }
      }
    }
    return first?.$2;
  }

  /// The first download of this episode and audio, as a scan in list order finds it.
  /// A show is known by its AniList id and its MyAnimeList id: one opened from a MyAnimeList list may not have the
  /// first yet.
  Download? entry(Map media, num number, bool dub) {
    _checkIds();
    final known = _byEpisode ??= {
      for (final d in _list.reversed)
        for (final audio in d.ownFile ? const [false, true] : [d.dub])
          for (final id in _idsOf(d.media)) (id, d.number, audio): d,
    };
    return _idsOf(media)
        .map((id) => known[(id, number, dub)])
        .nonNulls
        .firstOrNull;
  }

  static Iterable<Object> _idsOf(Map media) => {
    ?media['id'] as Object?,
    if (media['idMal'] case final mal?) 'mal:$mal',
  };

  @override
  int get length => _list.length;

  @override
  set length(int length) {
    _list.length = length;
    _changed();
  }

  @override
  Download operator [](int index) => _list[index];

  @override
  void operator []=(int index, Download value) {
    _list[index] = value;
    _changed();
  }

  @override
  void add(Download element) {
    _list.add(element);
    _changed();
  }

  @override
  void addAll(Iterable<Download> iterable) {
    _list.addAll(iterable);
    _changed();
  }
}

/// The index of downloads on disk (`index.json` in [root]).
class DownloadStore {
  DownloadStore(this.root);
  final Directory root;

  File get _index => File('${root.path}/index.json');

  Future<List<Download>> read() async {
    if (!await _index.exists()) return [];
    return readIndex(await _index.readAsString());
  }

  /// Written aside and swapped in, so a failed write or closing the app mid-write leaves the old index.
  Future<void> write(String json) async {
    final temp = File('${_index.path}.tmp');
    await temp.writeAsString(json, flush: true);
    await temp.rename(_index.path);
  }
}

/// Episodes saved on the device. An HLS stream is stored as a local playlist plus its segment, key and subtitle
/// files, so offline playback works exactly like streaming. Downloads run one at a time. Android's foreground
/// service keeps the queue alive; iOS can suspend it when backgrounded. Unfinished segments resume on launch.
class Downloads extends ChangeNotifier {
  Downloads._();
  static final instance = Downloads._();

  var _queue = DownloadQueue();
  List<Download> get items => _queue.items;
  late Directory _root;

  /// Where the downloaded episodes are kept.
  String get folder => _root.path;
  late DownloadStore _store;
  Object? storageError;

  /// [storageError] came from a failed index write (a full disk, typically), not from storage being unavailable, so
  /// deleting downloads to free space is still allowed.
  bool _indexWriteFailed = false;
  bool _moving = false;
  Completer<void>? _activeDone;
  bool _running = false;
  Future<void> _saving = Future.value();
  int _writes = 0; // the saves [_saving] still has to finish
  static const _notifications = MethodChannel('aniview/downloads');

  var _notifiedPercent = -1;
  var _notifiedAt = DateTime(0);

  /// Documents, or the app's own folder where there isn't one (Linux without xdg-user-dirs throws, and nothing
  /// would start).
  Future<Directory> _appFolder() async {
    try {
      return await getApplicationDocumentsDirectory();
    } on MissingPlatformDirectoryException {
      return getApplicationSupportDirectory();
    }
  }

  Future<Directory> _chosenRoot([String? parent]) async {
    final chosen = parent ?? Settings.desktopDownloadFolder;
    return Platform.isIOS || chosen.isEmpty
        ? Directory(p.join((await _appFolder()).path, 'downloads'))
        : Directory(p.join(chosen, 'AniView'));
  }

  Future<void> load() async {
    // A save under way would otherwise be read over, and what it holds forgotten.
    if (_writes > 0) await _saving;
    _root = await _chosenRoot();
    _store = DownloadStore(_root);
    try {
      // Never recreate a missing external mount at startup.
      if (Settings.desktopDownloadFolder.isNotEmpty &&
          !await _root.parent.exists()) {
        throw FileSystemException('Reconnect the download folder', _root.path);
      }
      await _root.create(recursive: true);
      final saved = await _markMissing(await _store.read());
      final probe = await File(p.join(_root.path, '.write-check'))
          .open(mode: FileMode.write);
      await probe.close();
      await File(p.join(_root.path, '.write-check')).delete();
      _queue = DownloadQueue(saved);
      storageError = null;
      _indexWriteFailed = false;
      _pump();
    } catch (e) {
      storageError = e;
      _indexWriteFailed = false;
    }
    notifyListeners();
  }

  Future<void> reconnect() => load();

  /// Marks a finished download whose files are gone (deleted, with the index write after it lost) as failed, so it
  /// isn't offered for playback; retrying downloads it again. A download in a chosen Android folder isn't checked.
  Future<List<Download>> _markMissing(List<Download> saved) async {
    // All at once: one by one, a big library's checks hold the first frame back (load runs before runApp).
    await Future.wait([
      for (final d in saved)
        if (d.file != null)
          // Back when its drive is, or the file is put back.
          File(_ownPath(d)).exists().then((found) {
            d
              ..status = found ? DownloadStatus.done : DownloadStatus.failed
              ..error = found
                  ? null
                  : 'The file has moved, or its drive is disconnected';
          })
        else if (d.status == DownloadStatus.done && d.storageUri == null)
          File(p.join(_dir(d).path, d.video ?? 'index.m3u8'))
              .exists()
              .then((found) {
                if (found) return;
                d
                  ..status = DownloadStatus.failed
                  ..error = 'The downloaded files are missing';
              }),
    ]);
    return saved;
  }

  /// Replaces the index store, so tests can make its writes fail.
  @visibleForTesting
  set store(DownloadStore store) => _store = store;

  Future<void> recoverTo(String? parent) async {
    if (_running || _moving) throw StateError('Downloads are busy');
    final root = await _chosenRoot(parent ?? '');
    if (parent != null && !await root.exists()) {
      throw FileSystemException(
        'Select the parent of your existing AniView folder',
        root.path,
      );
    }
    await root.create(recursive: true);
    final store = DownloadStore(root);
    final saved = await store.read();
    await store.write(await _encodeIndex(saved));
    await Settings.setDesktopDownloadFolder(parent ?? '');
    _root = root;
    _store = store;
    _queue = DownloadQueue(await _markMissing(saved));
    storageError = null;
    _indexWriteFailed = false;
    notifyListeners();
    _pump();
  }

  /// Throws unless downloads can be changed. [freeingSpace] (a delete) is still allowed after a failed index write.
  void _requireStorage({bool freeingSpace = false}) {
    if (_moving ||
        (storageError != null && !(freeingSpace && _indexWriteFailed))) {
      throw StateError(
        'Download storage is unavailable. Reconnect it in Settings.',
      );
    }
  }

  Future<void> moveTo(String? parent) async {
    _requireStorage();
    if (_running ||
        items.any(
          (d) =>
              d.status == DownloadStatus.queued ||
              d.status == DownloadStatus.downloading,
        )) {
      throw 'Wait for the current downloads to finish, or cancel them, before moving the folder.';
    }
    _moving = true;
    try {
      await _saving;
      final before = _root;
      final after = await _chosenRoot(parent ?? '');
      if (p.equals(before.absolute.path, after.absolute.path)) return;
      if (p.isWithin(before.absolute.path, after.absolute.path) ||
          p.isWithin(after.absolute.path, before.absolute.path)) {
        throw 'Choose a folder outside the current download folder.';
      }
      if (await after.exists() && !await after.list().isEmpty) {
        throw 'The destination AniView folder is not empty. Choose another folder.';
      }
      await after.parent.create(recursive: true);
      final stage = await after.parent.createTemp('.aniview-move-');
      try {
        await for (final entity in before.list(followLinks: false)) {
          await _copy(entity, p.join(stage.path, p.basename(entity.path)));
        }
        // Commit only a complete copy. An interrupted staging copy leaves the old root intact.
        if (await after.exists()) await after.delete();
        await stage.rename(after.path);
        await Settings.setDesktopDownloadFolder(parent ?? '');
      } catch (_) {
        if (await stage.exists()) await stage.delete(recursive: true);
        rethrow;
      }
      _root = after;
      _store = DownloadStore(after);
      // A cleanup failure leaves a redundant old copy, never a partial active library.
      try {
        await before.delete(recursive: true);
      } catch (_) {}
      notifyListeners();
    } finally {
      _moving = false;
    }
  }

  Future<void> _copy(FileSystemEntity from, String to) async {
    if (from is File) {
      final copy = await from.copy(to);
      if (await copy.length() != await from.length()) {
        throw FileSystemException('Incomplete copy', to);
      }
    } else if (from is Directory) {
      await Directory(to).create(recursive: true);
      await for (final child in from.list(followLinks: false)) {
        await _copy(child, p.join(to, p.basename(child.path)));
      }
    } else {
      throw FileSystemException('Unsupported file in downloads', from.path);
    }
  }

  Directory _dir(Download d) =>
      Directory(p.joinAll([_root.path, ...p.posix.split(d.relativeFolder)]));

  /// Where the user's own file [d] plays is.
  String _ownPath(Download d) => p.join(_root.path, d.file);

  /// What the downloads take up; the user's own files were there anyway.
  int get totalBytes =>
      items.fold(0, (sum, d) => d.file == null ? sum + d.bytes : sum);

  /// A finished download of this episode; any audio when [dub] is null.
  Download? find(Map media, num number, {bool? dub}) =>
      _queue.finished(media, number, dub);

  /// The download that plays episode [number], whether or not its site can be reached: one in the chosen audio, else
  /// in the other.
  Download? toPlay(Map media, num number, {required bool dub}) =>
      find(media, number, dub: dub) ?? find(media, number);

  /// The download entry (in any state) for this episode and audio.
  Download? entry(Map media, num number, bool dub) =>
      _queue.entry(media, number, dub);

  /// Finished downloads of a show, one per episode, in order.
  List<Download> forMedia(Map media) {
    final byNumber = <num, Download>{};
    for (final d in items) {
      if (Show(d.media).sameAs(media) && d.status == DownloadStatus.done) {
        byNumber.putIfAbsent(d.number, () => d);
      }
    }
    return byNumber.values.toList()
      ..sort((a, b) => a.number.compareTo(b.number));
  }

  VideoStream streamFor(Download d) {
    final DownloadLocation where = d.file != null
        ? LocalFolder(p.dirname(_ownPath(d)))
        : d.storageUri == null
        ? LocalFolder(_dir(d).path)
        : DocumentFolder(d.storageUri!, d.relativeFolder);
    return VideoStream(
      d.ownFile ? 'Your file' : 'Downloaded',
      where.urlOf(
        d.file == null ? d.video ?? 'index.m3u8' : p.basename(d.file!),
      ),
      const {},
      subtitles: [
        for (final s in d.subtitles) Subtitle(s.label, where.urlOf(s.url)),
      ],
      skips: d.skips,
    );
  }

  /// Queues [episodes] (skipping ones already queued or saved, retrying failed ones) and caches [season] so the
  /// show's full episode list is available offline.
  void enqueue(
    Map media,
    String source,
    Iterable<Episode> episodes, {
    required bool dub,
    required List<Episode> season,
  }) {
    _requireStorage();
    _queue.enqueue(media, source, episodes, dub: dub);
    _notify(save: true);
    _pump();
    saveSeason(media, season);
  }

  /// Retries [d] from the site it came from. The Downloads screens have no other site open; a show page retries
  /// through [enqueue] instead, with the site it has open now.
  void retry(Download d) {
    _requireStorage();
    if (d.ownFile) {
      // Nothing to fetch: look for the file again.
      _markMissing([d]).then((_) => _notify(save: true));
      return;
    }
    _queue.retry(d);
    _notify(save: true);
    _pump();
  }

  /// Whether files are played from where they are. A phone's picker hands over a copy, and a sandboxed Mac app loses
  /// the file when it closes, so there they're brought into the download folder.
  static bool get _filesStay => Platform.isLinux || Platform.isWindows;

  /// Plays [episode] from [path], a video the user already has, from now on. A finished download of it stays.
  /// [name] is the file's own, where the picker's copy is called something else.
  Future<void> useFile(
    Map media,
    Episode episode,
    String path, {
    String? name,
  }) => _inTurn(() => _useFile(media, episode, path, name: name));

  /// The user's files are taken in one at a time: a show opened twice in a row would add its own twice.
  Future<T> _inTurn<T>(Future<T> Function() work) {
    final result = _ownFilesTurn.then((_) => work());
    _ownFilesTurn = result.then((_) {}, onError: (_) {});
    return result;
  }

  Future<void> _ownFilesTurn = Future.value();

  Future<void> _useFile(
    Map media,
    Episode episode,
    String path, {
    String? name,
  }) async {
    _requireStorage();
    final size = await File(path).length();
    for (final old in [...items]) {
      if (Show(old.media).sameAs(media) &&
          old.number == episode.number &&
          (old.ownFile || DownloadQueue.needsDownload(old))) {
        // The copy brought in earlier, picked again.
        if (old.ownFile &&
            old.video != null &&
            p.equals(p.join(_dir(old).path, old.video), path)) {
          return;
        }
        await remove(old);
      }
    }
    final d = Download(
      media: media,
      source: ownFiles,
      number: episode.number,
      dub: false,
      ref: '',
      title: episode.title,
      thumbnail: episode.thumbnail,
      status: DownloadStatus.done,
      progress: 1,
      bytes: size,
    );
    final inside = p.isWithin(_root.absolute.path, p.absolute(path));
    if (inside || _filesStay) {
      d.file = inside
          ? p.relative(p.absolute(path), from: _root.absolute.path)
          : p.absolute(path);
      Settings.ignoredFiles = [
        for (final f in Settings.ignoredFiles)
          if (f != d.file) f,
      ];
      d.subtitles = await _subtitlesBeside(path);
    } else {
      d.storagePath = newDownloadFolder(d, items);
      final dir = await _dir(d).create(recursive: true);
      d.video = '${d.name}${p.extension(name ?? path)}';
      final to = p.join(dir.path, d.video);
      await File(path).copy(to);
      // A phone's picker made a copy of its own; a Mac's gives the original, which stays.
      if (Platform.isAndroid || Platform.isIOS) File(path).delete().ignore();
    }
    items.add(d);
    _notify(save: true);
  }

  /// Subtitle files beside the video at [path], named after it ("Show - 05.mkv", "Show - 05.en.ass").
  Future<List<Subtitle>> _subtitlesBeside(String path) async {
    final stem = p.basenameWithoutExtension(path);
    try {
      return [
        await for (final f in File(path).parent.list())
          if (f is File && p.basename(f.path).startsWith('$stem.'))
            if (subtitleExts.contains(
              p.extension(f.path).replaceFirst('.', '').toLowerCase(),
            ))
              Subtitle(
                languageName(
                      p
                          .basenameWithoutExtension(f.path)
                          .substring(stem.length)
                          .replaceFirst('.', ''),
                    ) ??
                    'Subtitles',
                p.basename(f.path),
              ),
      ];
    } on FileSystemException {
      return const [];
    }
  }

  /// Finds the videos the user put in the download folder that are episodes of [media], and plays them from there.
  /// Returns how many were new.
  // ponytail: looked for when a show's page opens, by name; watch the folder if people expect it at once
  Future<int> findOwnFiles(Map media, List<Episode> episodes) =>
      _inTurn(() => _findOwnFiles(media, episodes));

  Future<int> _findOwnFiles(Map media, List<Episode> episodes) async {
    if (!isDesktop || storageError != null || _moving) return 0;
    var found = 0;
    for (final path in await _strayVideos()) {
      final number = ownEpisode(
        p.relative(path, from: _root.absolute.path),
        media,
      );
      final episode = episodes.where((e) => e.number == number).firstOrNull;
      if (episode == null) continue;
      final old = _queue.entry(media, episode.number, false);
      if (!DownloadQueue.needsDownload(old)) continue;
      await _useFile(media, episode, path);
      found++;
    }
    return found;
  }

  /// The videos in the download folder that no download here put there.
  Future<List<String>> _strayVideos() async {
    final known = {
      for (final d in items)
        if (d.file != null) _ownPath(d),
      for (final file in Settings.ignoredFiles) p.join(_root.path, file),
    };
    final folders = {
      for (final d in items)
        if (d.file == null) _dir(d).path: d.videoNames,
    };
    final out = <String>[];
    Future<void> look(Directory dir) async {
      final ours = folders[dir.path] ?? const {};
      try {
        await for (final entity in dir.list(followLinks: false)) {
          if (entity is Directory) {
            // A forgotten download of ours, whose video may be half written.
            if (!folders.containsKey(entity.path) &&
                await File(p.join(entity.path, 'origin')).exists()) {
              continue;
            }
            await look(entity);
          } else if (_theirs(p.basename(entity.path), ours) &&
              !known.contains(entity.path)) {
            out.add(entity.path);
          }
        }
      } on FileSystemException {
        // A folder that can't be read doesn't hide the others.
      }
    }

    await look(_root);
    return out..sort();
  }

  File _seasonFile(Map media) =>
      File('${_root.path}/seasons/${media['id']}.json');

  /// Caches a show's episode list, only for shows with downloads.
  Future<void> saveSeason(Map media, List<Episode> season) async {
    if (!items.any((d) => Show(d.media).sameAs(media))) return;
    try {
      final file = _seasonFile(media);
      await file.parent.create(recursive: true);
      await file.writeAsString(await encodeSeason(season));
      // The cache is optional; offline falls back to the downloaded episodes.
    } catch (_) {}
  }

  /// The cached episode list of a downloaded show, if any.
  Future<List<Episode>?> season(Map media) async {
    try {
      return [
        for (final json
            in jsonDecode(await _seasonFile(media).readAsString()) as List)
          Episode.fromJson(json),
      ];
    } catch (_) {
      return null;
    }
  }

  /// Deletes [d]'s files, then writes the index without it, so a failed write (a full disk) can't leave an index
  /// whose files are gone behind a delete that freed space.
  Future<void> remove(Download d) async {
    _requireStorage(freeingSpace: true);
    final activeDone = _queue.remove(d) ? _activeDone?.future : null;
    _notify();
    await activeDone;
    await _deleteGalleryCopy(d);
    try {
      if (d.file != null) {
        // The user's own: only forgotten here, and not picked up again by [findOwnFiles].
        Settings.ignoredFiles = {...Settings.ignoredFiles, d.file!}.toList();
      } else if (d.storageUri case final tree?) {
        await AndroidApp.deleteDownloadFolder(tree, d.relativeFolder);
      } else {
        await _deleteFolder(d);
      }
    } catch (_) {} // nothing on disk yet
    if (!items.any((i) => i.media['id'] == d.media['id'])) {
      _seasonFile(d.media).delete().ignore();
    }
    await _saveAfterDelete();
  }

  /// Deletes [d]'s folder, unless the user put videos of their own in it, which stay.
  Future<void> _deleteFolder(Download d) async {
    final dir = _dir(d);
    if (await clearFolder(dir, d.videoNames)) await dir.delete();
  }

  Future<void> _deleteGalleryCopy(Download d) async {
    if (d.galleryUri case final uri?) {
      try {
        await AndroidApp.deleteFromGallery(uri);
      } catch (_) {} // gone already, or no longer ours (a reinstall)
    }
  }

  Future<void> removeAll() async {
    _requireStorage(freeingSpace: true);
    final removed = [...items];
    final activeDone = _queue.clear() ? _activeDone?.future : null;
    _notify();
    await activeDone;
    for (final d in removed) {
      await _deleteGalleryCopy(d);
      if (d.storageUri case final tree?) {
        try {
          await AndroidApp.deleteDownloadFolder(tree, d.relativeFolder);
        } catch (_) {}
      }
    }
    for (final d in removed) {
      if (d.file != null || d.storageUri != null) continue;
      await _deleteFolder(d).catchError((_) {});
    }
    // What's left over goes too, but never a folder the user put videos of their own in.
    for (final entity in await _root.list(followLinks: false).toList()) {
      if (entity is! Directory) continue;
      try {
        if (await clearFolder(entity, const {})) await entity.delete();
      } on FileSystemException {
        // Not one AniView may read or delete: not its own.
      }
    }
    await _saveAfterDelete();
  }

  /// Writes the index after a delete, trying once more if the first write fails (the delete may just have freed the
  /// space it needed). A write that works clears an earlier index-write error; one that fails twice sets it.
  Future<void> _saveAfterDelete() async {
    Object? error;
    for (var attempt = 0; attempt < 2; attempt++) {
      final json = _encodeIndex(items);
      final write = _saving.then((_) async => _store.write(await json));
      _writes++;
      _saving = write.catchError((Object _) {}).whenComplete(() => _writes--);
      try {
        await write;
        if (_indexWriteFailed) {
          storageError = null;
          _indexWriteFailed = false;
          notifyListeners();
          _pump();
        }
        return;
      } catch (e) {
        error = e;
      }
    }
    if (storageError == null || _indexWriteFailed) {
      storageError = error;
      _indexWriteFailed = true;
    }
    notifyListeners();
  }

  /// System notification for the running download, throttled because Android drops rapid updates.
  void _notifyProgress() {
    final d = _queue.active;
    if (d == null) return;
    final percent = (d.progress * 100).floor();
    final now = DateTime.now();
    if (percent == _notifiedPercent ||
        (percent > 0 &&
            now.difference(_notifiedAt) < const Duration(milliseconds: 700))) {
      return;
    }
    _notifiedPercent = percent;
    _notifiedAt = now;
    _post('progress', d, {'percent': percent});
  }

  void _post(
    String state,
    Download d, [
    Map<String, Object?> extra = const {},
  ]) => _notifications
      .invokeMethod(state, {
        'title': '${titleOf(d.media)} · Episode ${epNumber(d.number)}',
        ...extra,
      })
      .catchError((Object _) => null); // no notifications off Android

  /// Fires on every download's progress updates, for what adds them up (the bytes on this device, a show's size).
  /// A row showing one download listens to its [Download.ticks] instead, and this notifier's own listeners hear
  /// only changes to the list (an entry added, removed, started, finished), so a tick redraws one progress bar and
  /// the totals rather than every row.
  Listenable get ticks => _ticks;
  final _ticks = _Ticks();

  /// [d]'s progress for the screens, at most 10 times a second (and its end): a chunk (a few KB) or a small
  /// segment arrives far more often.
  void _tick(Download d) {
    final now = DateTime.now();
    if (d.progress < 1 && now.difference(_tickedAt) < _tickEvery) return;
    _tickedAt = now;
    _progressed(d);
  }

  void _progressed(Download d) {
    d._ticks.fire();
    _ticks.fire();
    _notifyProgress();
  }

  /// What a running download does on each progress update, after the test has changed [d]'s progress or bytes.
  @visibleForTesting
  void debugProgressed(Download d) => _progressed(d);

  /// What a change to the list sends, after the test has changed [items] or an entry's status.
  @visibleForTesting
  void debugChanged() => notifyListeners();

  var _tickedAt = DateTime(0);
  static const _tickEvery = Duration(milliseconds: 100);

  void _notify({bool save = false}) {
    notifyListeners();
    _notifyProgress();
    if (!save || storageError != null || _moving) return;
    final json = _encodeIndex(items);
    _writes++;
    _saving = _saving.then((_) async {
      try {
        await _store.write(await json);
      } catch (e) {
        // Storage found unavailable meanwhile stays the error shown.
        if (storageError == null || _indexWriteFailed) {
          storageError = e;
          _indexWriteFailed = true;
        }
        notifyListeners();
      } finally {
        _writes--;
      }
    });
  }

  Future<void> _pump() async {
    if (_running || storageError != null || _moving) return;
    _running = true;
    try {
      while (storageError == null) {
        final next = _queue.nextQueued;
        if (next == null) break;
        await _download(next);
      }
    } finally {
      _running = false;
      // Lets the app be backgrounded normally again (see DownloadService.kt).
      _notifications.invokeMethod('idle').catchError((Object _) => null);
    }
  }

  Future<void> _download(Download d) async {
    final done = _activeDone = Completer<void>();
    String? note; // shown in the finished notification
    _notifiedPercent = -1;
    _queue.markStarted(d);
    _notify(save: true);
    try {
      // No handler: a download runs with nothing on screen to show a check on.
      final listing =
          await SiteListing.of(d.source, d.media) ??
          (throw Exception('${d.source} is no longer one of the top sites'));
      final streams = await listing.streams(d.episode, dub: d.dub);
      if (streams.isEmpty) {
        throw Exception('No ${d.dub ? 'dub' : 'sub'} servers for this episode');
      }
      // HLS first (sites), else a single file (often an extension's, or Jellyfin's). Audio served as a file of its own isn't saved,
      // so those servers are passed over rather than saved silent.
      final stream =
          // Jellyfin's file as it is, rather than the server transcoding all of it.
          streams
              .where((s) => d.source == 'Jellyfin' && !s.isHls)
              .firstOrNull ??
          withinQuality(
            streams.where((s) => s.isHls && s.audios.isEmpty),
            Settings.downloadQuality,
          ) ??
          streams.where((s) => s.audios.isEmpty).firstOrNull ??
          (throw Exception('No downloadable servers for this episode'));
      if (d.storagePath == null && !await _dir(d).exists()) {
        d.storagePath = newDownloadFolder(d, items);
      }
      final dir = await _dir(d).create(recursive: true);
      var length = Duration.zero; // AniSkip takes any length for a single file
      // An extension's playlist may sit at an address without .m3u8: the file it sends says so.
      final whole = !stream.isHls && await _saveFile(d, stream, dir);
      if (!whole) {
        length = await _saveHls(
          d,
          stream.isHls ? stream : stream.asPlaylist,
          dir,
        );
      }
      d.subtitles = await _saveSubtitles(stream, dir);
      if (!whole) note = await _toMp4(d, dir);
      note ??= await _embedSubtitles(d, dir);
      final community = await aniSkip(d.media['idMal'], d.number, length);
      d
        ..skips = community.isNotEmpty ? community : stream.skips
        ..progress = 1;
      final folder = Settings.downloadFolder;
      final export = Platform.isAndroid
          ? downloadExport(Settings.saveToGallery, folder)
          : DownloadExport.private;
      if (export == DownloadExport.customFolder) {
        await AndroidApp.exportDownloadFolder(
          folder,
          d.relativeFolder,
          dir.path,
        );
        d.storageUri = folder;
      } else if (export == DownloadExport.gallery && d.video != null) {
        note = await _saveToGallery(d, dir);
      }
      _queue.markDone(d);
      if (d.storageUri != null) {
        // Persist the external location before removing its private staging copy.
        _notify(save: true);
        await _saving;
        if (storageError == null) {
          try {
            await dir.delete(recursive: true);
          } catch (_) {}
        }
      }
    } catch (e) {
      _queue.markFailed(
        d,
        e is CloudflareChallenge
            ? '${d.source} needs a quick verification: play any episode from it once, then retry'
            : friendlyError(e),
      );
    } finally {
      final cancelled = _queue.cancelled;
      _post(cancelled ? 'cancel' : d.status.name, d, {'text': d.error ?? note});
      _queue.finish();
      _activeDone = null;
      if (!cancelled) _notify(save: true);
      done.complete();
    }
  }

  /// Joins the saved segments into one MP4 (no re-encoding) and drops them; returns why it couldn't, or null.
  /// Uses Android's MediaMuxer on Android, `ffmpeg` on desktop when installed, and the built-in pure-Dart
  /// [remuxHlsToMp4] on iOS and as an automatic fallback whenever `ffmpeg` or native remuxing isn't available.
  Future<String?> _toMp4(Download d, Directory dir) async {
    final video = '${d.name}.mp4';
    final out = '${dir.path}/$video';
    try {
      if (Platform.isAndroid) {
        try {
          await AndroidApp.toMp4(dir.path, out);
        } catch (_) {
          await remuxHlsToMp4(dir.path, out);
        }
      } else if (Platform.isIOS) {
        await remuxHlsToMp4(dir.path, out);
      } else {
        var remuxed = false;
        try {
          final run = await Process.run('ffmpeg', [
            '-y', '-v', 'error', '-allowed_extensions', 'ALL', //
            '-i', 'index.m3u8', '-map', '0:v?', '-map', '0:a?', //
            '-c', 'copy', '-movflags', '+faststart', './$video',
          ], workingDirectory: dir.path);
          remuxed = run.exitCode == 0 && await File(out).exists();
        } on ProcessException {
          // ffmpeg not installed: fall through to the built-in pure-Dart remuxer.
        }
        if (!remuxed) {
          if (await File(out).exists()) await File(out).delete();
          await remuxHlsToMp4(dir.path, out);
        }
      }
    } catch (e) {
      if (await File(out).exists()) await File(out).delete();
      return 'Downloaded · not saved as MP4: ${e is PlatformException ? e.message : e}';
    }
    final keep = {video, for (final s in d.subtitles) s.url};
    await clearFolder(dir, d.videoNames, keep: keep);
    d
      ..video = video
      ..bytes = await File(out).length();
    return null;
  }

  /// Copies a finished episode's MP4 to the gallery; returns why it couldn't, or null.
  Future<String?> _saveToGallery(Download d, Directory dir) async {
    try {
      d.galleryUri = await AndroidApp.saveToGallery(
        '${dir.path}/${d.video}',
        d.name,
      );
      return 'Downloaded · saved to gallery';
    } on PlatformException catch (e) {
      return 'Downloaded · not saved to gallery: ${e.message}';
    } on MissingPluginException {
      return null; // not on Android
    }
  }

  /// Saves a server that's one whole file (an MP4) as the episode's video, resuming a part saved before. False,
  /// with nothing saved, when what it sends is an HLS playlist after all.
  Future<bool> _saveFile(Download d, VideoStream stream, Directory dir) async {
    // A part saved from another source is other video.
    await prepareHlsFiles(dir, '${d.source}\n${d.ref}', ours: d.videoNames);
    final video = '${d.name}.mp4';
    final part = File('${dir.path}/$video.part');
    var have = await part.exists() ? await part.length() : 0;
    final response = await openGet(
      stream.url,
      headers: {...stream.headers, if (have > 0) 'Range': 'bytes=$have-'},
    );
    if (response.statusCode == 200) {
      have = 0; // the host ignored the range: start over
    } else if (response.statusCode != 206) {
      await response.stream.drain<void>();
      throw HttpException(
        'HTTP ${response.statusCode}',
        uri: Uri.parse(stream.url),
      );
    }
    final total = response.contentLength == null
        ? null
        : have + response.contentLength!;
    final sink = part.openWrite(
      mode: have > 0 ? FileMode.append : FileMode.write,
    );
    try {
      await for (final chunk in response.stream) {
        if (_queue.cancelled) throw _Cancelled();
        if (have == 0 && isPlaylist(chunk)) {
          await sink.close();
          await part.delete();
          return false;
        }
        sink.add(chunk);
        have += chunk.length;
        d.bytes = have;
        // ponytail: no total (chunked replies) leaves the bar at 0 until done
        if (total != null && total > 0) d.progress = have / total;
        _tick(d);
      }
    } finally {
      await sink.close();
    }
    if (total != null && have < total) {
      throw const HttpException('The download was cut short');
    }
    final head = await _head(part);
    if (!isVideoFile(head)) {
      await part.delete();
      throw Exception("This server didn't send a video");
    }
    // A torrent's episode is mostly Matroska: named as what it is, not passed off as an MP4.
    final saved = isMatroska(head) ? '${d.name}.mkv' : video;
    await part.rename('${dir.path}/$saved');
    d.video = saved;
    return true;
  }

  /// Saves the best variant as index.m3u8 plus local files (4 at a time); returns the episode length.
  Future<Duration> _saveHls(
    Download d,
    VideoStream stream,
    Directory dir,
  ) async {
    var url = Uri.parse(stream.url);
    var playlist = await fetch('$url', headers: stream.headers);
    // The local master and the playlists it names, when the audio is a rendition of its own.
    String? master, videoLocal, audioLocal;
    var (local, files, length) = localizePlaylist(playlist, url);
    if (playlist.contains('#EXT-X-STREAM-INF')) {
      // The variant for the quality setting, and its audio in the stream's language (refused when it has none,
      // rather than saved in the wrong one).
      final one = oneVariant(
        selectPlaylistAudio(playlist, stream.audioLanguage),
        maxHeight: Settings.downloadQuality,
      ).split('\n');
      final inf = one.firstWhere((l) => l.startsWith('#EXT-X-STREAM-INF'));
      final variant = url.resolve(
        one.firstWhere((l) => l.isNotEmpty && !l.startsWith('#')),
      );
      final audio = one
          .where(
            (l) => l.startsWith('#EXT-X-MEDIA:') && l.contains('TYPE=AUDIO'),
          )
          .map((l) => (l, _uriAttr.firstMatch(l)?[1]))
          .where((a) => a.$2 != null)
          .firstOrNull;
      playlist = await fetch('$variant', headers: stream.headers);
      (local, files, length) = localizePlaylist(playlist, variant);
      if (audio case (final line, final uri?)) {
        final audioUrl = url.resolve(uri);
        final (audioPlaylist, audioFiles, _) = localizePlaylist(
          await fetch('$audioUrl', headers: stream.headers),
          audioUrl,
          prefix: 'aud',
        );
        files = {...files, ...audioFiles};
        (videoLocal, audioLocal) = (local, audioPlaylist);
        master = [
          '#EXTM3U',
          line.replaceFirst(_uriAttr, 'URI="audio.m3u8"'),
          inf,
          'video.m3u8',
        ].join('\n');
      }
    }
    await prepareHlsFiles(dir, '${d.source}\n${d.ref}', ours: d.videoNames);
    final queue = files.entries.toList().iterator;
    var done = 0;
    var stop = false;

    Future<void> worker() async {
      try {
        while (!stop && queue.moveNext()) {
          final MapEntry(key: name, value: remote) = queue.current;
          if (_queue.cancelled) throw _Cancelled();
          final file = File('${dir.path}/$name');
          // Not flushed, which would cost a disk sync per segment: one a power cut left empty is fetched again.
          if (!await file.exists() || await file.length() == 0) {
            // A key the site's player works out itself (AnimeStream's wrapped key.bin) is saved as it unwraps.
            final bytes = name.endsWith('.bin') && stream.key != null
                ? stream.key!
                : await _fetchWithRetry('$remote', stream.headers);
            final part = File('${file.path}.part');
            await part.writeAsBytes(
              name.endsWith('.ts') ? stripToTs(bytes) : bytes,
            );
            await part.rename(
              file.path,
            ); // only complete files count when resuming
          }
          d.bytes += await file.length();
          d.progress = ++done / files.length;
          _tick(d);
        }
      } catch (_) {
        stop = true;
        rethrow;
      }
    }

    await Future.wait([for (var i = 0; i < 4; i++) worker()]);
    if (master != null) {
      await File('${dir.path}/video.m3u8').writeAsString(videoLocal!);
      await File('${dir.path}/audio.m3u8').writeAsString(audioLocal!);
    }
    await File('${dir.path}/index.m3u8').writeAsString(master ?? local);
    return length;
  }

  Future<List<Subtitle>> _saveSubtitles(
    VideoStream stream,
    Directory dir,
  ) async {
    // The language picked in Settings and English, however a site or extension names them ("en-US", "eng").
    final wanted = {languageCode(Settings.subtitleLanguage), 'eng'}
      ..remove('und');
    final saved = <Subtitle>[];
    for (final subtitle in stream.subtitles.where(
      (s) =>
          wanted.contains(languageCode(s.label)) ||
          s.label.startsWith(Settings.subtitleLanguage),
    )) {
      try {
        final bytes = await _fetchWithRetry(subtitle.url, stream.headers);
        // Saved as what it is (an extension's .ass stays .ass), so players read it as such.
        final name =
            'sub${saved.length}.${subtitleExtOf(subtitle.url) ?? sniffSubtitle(bytes)}';
        await File('${dir.path}/$name').writeAsBytes(bytes);
        saved.add(Subtitle(subtitle.label, name));
      } catch (_) {} // subtitles are optional for offline playback
    }
    return saved;
  }

  /// Puts the saved subtitles inside the episode's MP4 too, as plain text, so it carries them to any player; the
  /// files stay beside it for ours, with their styling. Returns why it couldn't, or null.
  Future<String?> _embedSubtitles(Download d, Directory dir) async {
    if (d.video == null || d.subtitles.isEmpty) return null;
    try {
      await embedSubtitles('${dir.path}/${d.video}', [
        for (final s in d.subtitles)
          (
            s.label,
            await cuesOf(
              await File('${dir.path}/${s.url}').readAsString(),
              s.url.split('.').last,
            ),
          ),
      ]);
      d.bytes = await File('${dir.path}/${d.video}').length();
      return null;
    } catch (e) {
      return 'Downloaded · subtitles not added to the MP4: $e';
    }
  }
}

/// The index of [items] as they are now; a big library's encoded off the UI isolate, as every entry carries its
/// show's details. (Shows' maps are shared by their episodes, so handing them over is much less than encoding them.)
FutureOr<String> _encodeIndex(List<Download> items) {
  final json = [for (final d in items) d.toJson()];
  if (json.length <= 100) return jsonEncode(json);
  // Waited for only once the write before it is done: its failure isn't unhandled meanwhile.
  return Isolate.run(() => jsonEncode(json))..ignore();
}

/// [season] as JSON; a long show's (a thousand episodes with their overviews runs to hundreds of KB) encoded off
/// the UI isolate. Plain maps go over, as JSON is all they hold.
@visibleForTesting
Future<String> encodeSeason(List<Episode> season) async {
  if (season.length <= 300) return jsonEncode(season);
  final json = [for (final e in season) e.toJson()];
  return Isolate.run(() => jsonEncode(json));
}

/// [parseCues], off the UI isolate for a big file (a styled ASS track runs to megabytes); a small one here, where
/// spawning an isolate would cost more than parsing it.
@visibleForTesting
Future<List<Cue>> cuesOf(String text, String format) async =>
    text.length > 32 * 1024
    ? await Isolate.run(() => parseCues(text, format))
    : parseCues(text, format);

/// Whether the start of a download is an HLS playlist rather than video.
@visibleForTesting
bool isPlaylist(List<int> head) => utf8
    .decode(head.take(64).toList(), allowMalformed: true)
    .replaceFirst('\uFEFF', '')
    .trimLeft()
    .startsWith('#EXTM3U');

/// Whether a file starts like a video players open: MP4/MOV, Matroska/WebM, MPEG-TS, AVI or FLV.
@visibleForTesting
bool isMatroska(List<int> head) =>
    head.length >= 4 &&
    head[0] == 0x1A &&
    head[1] == 0x45 &&
    head[2] == 0xDF &&
    head[3] == 0xA3;

@visibleForTesting
bool isVideoFile(List<int> head) {
  bool at(int i, List<int> bytes) =>
      head.length >= i + bytes.length &&
      [for (var j = 0; j < bytes.length; j++) head[i + j]].join() ==
          bytes.join();
  return at(4, 'ftyp'.codeUnits) ||
      at(0, [0x1A, 0x45, 0xDF, 0xA3]) ||
      at(0, [0x47]) ||
      at(0, 'RIFF'.codeUnits) ||
      at(0, 'FLV'.codeUnits);
}

Future<List<int>> _head(File file) async {
  final raf = await file.open();
  try {
    return await raf.read(16);
  } finally {
    await raf.close();
  }
}

/// Partial segments are reused only when they came from the same source's episode: another source names its files
/// the same but they hold different video. (Not the segment addresses: those often carry a token that expires.)
@visibleForTesting
Future<void> prepareHlsFiles(
  Directory dir,
  String origin, {
  Set<String> ours = const {},
}) async {
  final mark = File('${dir.path}/origin');
  if (await mark.exists() && await mark.readAsString() == origin) return;
  await clearFolder(dir, ours);
  await mark.writeAsString(origin, flush: true);
}

final _segment = RegExp(r'^(?:seg|aud)\d{5}\.ts$');

/// Whether [name], in a download's folder, is a video the user put there: not a segment, nor one of [ours].
bool _theirs(String name, Set<String> ours) =>
    isVideoName(name) && !_segment.hasMatch(name) && !ours.contains(name);

/// Empties a download's folder of everything but [keep] and the videos the user put there, with the files named
/// after them (subtitles). [ours] are the names the download's own video may have. True when nothing is left.
Future<bool> clearFolder(
  Directory dir,
  Set<String> ours, {
  Set<String> keep = const {},
}) async {
  final inside = await dir.list(followLinks: false).toList();
  final stems = [
    for (final f in inside)
      if (f is! Directory && _theirs(p.basename(f.path), ours))
        '${p.basenameWithoutExtension(f.path)}.',
  ];
  var empty = true;
  for (final f in inside) {
    final name = p.basename(f.path);
    if (keep.contains(name) || stems.any(name.startsWith)) {
      empty = false;
    } else if (f is Directory) {
      if (await clearFolder(f, const {})) {
        await f.delete();
      } else {
        empty = false;
      }
    } else {
      await f.delete();
    }
  }
  return empty;
}

class _Cancelled implements Exception {}

/// A rate-limited segment's wait unit (seconds in the app); replaced in tests.
@visibleForTesting
Duration segmentRetryWait = const Duration(seconds: 1);

Future<Uint8List> _fetchWithRetry(
  String url,
  Map<String, String> headers,
) async {
  for (var attempt = 1; ; attempt++) {
    try {
      return await fetchBytes(url, headers: headers);
    } catch (e) {
      // A CDN's rate limit (KickAssAnime's turns away a fast download partway) needs longer: 5, 10, 20, 40, 60s.
      final limited = e is HttpException && e.message == 'HTTP 429';
      if (attempt == (limited ? 6 : 3)) rethrow;
      await Future.delayed(
        limited
            ? segmentRetryWait * min(5 << (attempt - 1), 60)
            : Duration(seconds: attempt),
      );
    }
  }
}

/// URI of the highest-bandwidth variant in a master playlist no taller than [maxHeight] (0 = any). When every
/// variant is taller, the smallest one.
String bestVariant(String master, {int maxHeight = 0}) {
  final lines = master.split('\n').map((l) => l.trim()).toList();
  final variants = <(int bandwidth, int height, String uri)>[];
  for (var i = 0; i < lines.length; i++) {
    if (!lines[i].startsWith('#EXT-X-STREAM-INF')) continue;
    int attribute(RegExp pattern) =>
        int.tryParse(pattern.firstMatch(lines[i])?[1] ?? '') ?? 0;
    final uri = lines
        .skip(i + 1)
        .firstWhere(
          (l) => l.isNotEmpty && !l.startsWith('#'),
          orElse: () => '',
        );
    if (uri.isNotEmpty) {
      variants.add((attribute(_bandwidth), attribute(_resolution), uri));
    }
  }
  if (variants.isEmpty) {
    throw const FormatException('The stream has no playable variant');
  }
  variants.sort((a, b) => b.$1.compareTo(a.$1)); // best first
  return (variants
              .where((v) => maxHeight == 0 || v.$2 <= maxHeight)
              .firstOrNull ??
          variants.last)
      .$3;
}

/// Rewrites a media playlist to local file names. Returns the playlist, the files to fetch (by local name)
/// and the total length from #EXTINF.
(String, Map<String, Uri>, Duration) localizePlaylist(
  String playlist,
  Uri base, {
  String prefix = 'seg',
}) {
  final out = StringBuffer();
  final files = <String, Uri>{};
  var seconds = 0.0;
  var segments = 0, keys = 0;
  for (final raw in playlist.split('\n')) {
    final line = raw.trim();
    if (line.isEmpty) continue;
    if (!line.startsWith('#')) {
      final name = '$prefix${(segments++).toString().padLeft(5, '0')}.ts';
      files[name] = base.resolve(line);
      out.writeln(name);
      continue;
    }
    if (line.startsWith('#EXTINF:')) {
      seconds += double.tryParse(line.substring(8).split(',').first) ?? 0;
    }
    out.writeln(
      line.replaceAllMapped(_uriAttr, (m) {
        // The video's keys keep the names saved before audio renditions were.
        final name = '${prefix == 'seg' ? '' : prefix}key${keys++}.bin';
        files[name] = base.resolve(m[1]!);
        return 'URI="$name"';
      }),
    );
  }
  return ('$out', files, Duration(milliseconds: (seconds * 1000).round()));
}

String formatBytes(int bytes) => bytes < 1 << 20
    ? '${(bytes / 1024).toStringAsFixed(0)} KB'
    : bytes < 1 << 30
    ? '${(bytes / (1 << 20)).toStringAsFixed(1)} MB'
    : '${(bytes / (1 << 30)).toStringAsFixed(2)} GB';

/// Of [streams], the first, unless they're one per resolution (animepahe's "SEV 1080p", "SEV 720p"): then the
/// sharpest no taller than [maxHeight] (0 for any), else the smallest.
@visibleForTesting
VideoStream? withinQuality(Iterable<VideoStream> streams, int maxHeight) {
  int? height(VideoStream s) =>
      int.tryParse(_labelHeight.firstMatch(s.label)?[1] ?? '');
  final sized = [
    for (final s in streams)
      if (height(s) != null) s,
  ]..sort((a, b) => height(b)!.compareTo(height(a)!));
  if (maxHeight == 0 || sized.length < 2) return streams.firstOrNull;
  return sized.where((s) => height(s)! <= maxHeight).firstOrNull ?? sized.last;
}
