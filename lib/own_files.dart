import 'package:path/path.dart' as p;

import 'anilist.dart';
import 'torrent.dart' show episodesIn;

/// Which episode a video file the user already has holds, told from its name.

const videoExtensions = {
  'mkv',
  'mp4',
  'm4v',
  'webm',
  'avi',
  'mov',
  'ts',
  'm2ts',
};

bool isVideoName(String name) => videoExtensions.contains(
  p.extension(name).replaceFirst('.', '').toLowerCase(),
);

/// The episode a file name numbers ("Show - 05.mkv", "Show.S01E05.mkv", "05.mkv"); null when it names none, or a range.
num? episodeOfFile(String name) {
  final held = episodesIn(p.basename(name));
  return held.from == held.to ? held.from : null;
}

final _seasonMark = RegExp(
  r'\bseason (\d{1,2})\b|\b(\d{1,2})(?:st|nd|rd|th) season\b',
  caseSensitive: false,
);

int? _markedSeason(String s) {
  final m = _seasonMark.firstMatch(s);
  return m == null ? null : int.parse(m[1] ?? m[2]!);
}

/// [s] in lower case without release tags ("[Group]", "(1080p)"), punctuation or an extension.
String _plain(String s) => s
    .replaceAll(RegExp(r'\[[^\]]*\]|\([^)]*\)'), ' ')
    .toLowerCase()
    .replaceAll(RegExp(r"['’`]"), '')
    .replaceAll(RegExp(r'[^\p{L}\p{N}]+', unicode: true), ' ')
    .trim();

/// What may follow a show's name in a file or folder name: its season, episode or nothing, never more of a title
/// ("Naruto Shippuden" isn't "Naruto").
final _afterTitle = RegExp(
  r'^$|^ (?:s\d|season\b|e\d|ep\b|ep\d|episode\b|\d+(?:st|nd|rd|th) season\b|\d+(?:v\d)?(?: |$))',
);

/// The episode of [media] that the file at [path] (relative to the folder looked through) holds, when the file or
/// one of its folders is named after the show and its season; null otherwise.
num? ownEpisode(String path, Map media) {
  if (!isVideoName(path)) return null;
  final parts = p.split(path);
  final file = p.basenameWithoutExtension(parts.last);
  final number = episodeOfFile(parts.last);
  if (number == null) return null;
  final folders = parts.take(parts.length - 1).toList();
  final titles = titlesOf(media).toList();
  final season = titles.map(_markedSeason).nonNulls.firstOrNull ?? 1;
  final named =
      episodesIn(parts.last).season ??
      folders.reversed
          .map((f) => _markedSeason(f) ?? episodesIn(f).season)
          .nonNulls
          .firstOrNull;
  for (final title in titles) {
    final full = _plain(title);
    final bare = _plain(title.replaceAll(_seasonMark, ' '));
    for (final place in [file, ...folders.reversed]) {
      final name = _plain(place);
      bool after(String t) =>
          t.isNotEmpty &&
          name.startsWith(t) &&
          _afterTitle.hasMatch(name.substring(t.length));
      if (after(full) && (named == null || named == season)) return number;
      if (after(bare) && (named ?? 1) == season) return number;
    }
  }
  return null;
}
