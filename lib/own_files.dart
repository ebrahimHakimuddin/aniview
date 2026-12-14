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
  final held = episodesIn(p.basenameWithoutExtension(name));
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

/// The season a title that only counts up names: "Overlord II" is "Overlord"'s second.
final _numeral = RegExp(r'\s(II|III|IV)$');
const _numerals = {'II': 2, 'III': 3, 'IV': 4};

/// What may follow a show's name in a file or folder name: its season, episode or nothing, never more of a title
/// ("Naruto Shippuden" isn't "Naruto").
final _afterTitle = RegExp(
  r'^$|^ (?:s\d|season\b|e\d|ep\b|ep\d|episode\b|\d+(?:st|nd|rd|th) season\b|\d+(?:v\d)?(?: |$)|\d{1,2}x\d)',
);

/// "05", "1071v2" right after the name; a lone digit is more likely a season ("Overlord 2").
final _number = RegExp(r'^ (\d{2,4})(?:v\d)?(?: |$)');

/// "1x05".
final _cross = RegExp(r'^ (\d{1,2})x(\d{1,4})(?:v\d)?(?: |$)');

/// The season in "Overlord 2" (a folder), or "Overlord 2 - 05" (a file).
final _bareSeason = RegExp(r'^ (\d)(?: (\d+)(?:v\d)?(?: |$)|$)');

/// Folders whose videos aren't a show's episodes, whatever they number.
final _extras = RegExp(
  r'^(?:extras?|specials?|ovas?|oads?|movies?|nc|ncops?|nceds?|sps?|bonus|creditless|menus?|trailers?|samples?)$',
);

/// The episode of [media] that the file at [path] (relative to the folder looked through) holds, when the file or
/// one of its folders is named after the show and its season; null otherwise.
num? ownEpisode(String path, Map media) {
  if (!isVideoName(path)) return null;
  final parts = p.split(path);
  final file = p.basenameWithoutExtension(parts.last);
  final folders = parts.take(parts.length - 1).toList();
  if (folders.any((f) => _extras.hasMatch(_plain(f)))) return null;
  final inName = episodesIn(file);
  final number = episodeOfFile(parts.last);
  final titles = titlesOf(media).toList();
  final season =
      titles.map(_markedSeason).nonNulls.firstOrNull ??
      titles
          .map((t) => _numerals[_numeral.firstMatch(t)?[1]])
          .nonNulls
          .firstOrNull ??
      1;
  final named =
      inName.season ??
      folders.reversed
          .map((f) => _markedSeason(f) ?? episodesIn(f).season)
          .nonNulls
          .firstOrNull;

  /// The episode, going by what follows the show's name in [rest]; [bare] is the name without its season.
  num? held(String rest, {required bool inFile, required bool bare}) {
    if (!_afterTitle.hasMatch(rest)) return null;
    var of = named;
    var episode = number;
    if (inFile) {
      if (_cross.firstMatch(rest) case final m?) {
        of ??= int.parse(m[1]!);
        episode = int.parse(m[2]!);
      } else if (_number.firstMatch(rest) case final m?
          when inName.from == null) {
        episode = int.parse(m[1]!);
      }
    }
    if (_bareSeason.firstMatch(rest) case final m?
        when !inFile || (m[2] != null && num.parse(m[2]!) == episode)) {
      of ??= int.parse(m[1]!);
    }
    return (of ?? (bare ? 1 : season)) == season ? episode : null;
  }

  for (final title in titles) {
    final full = _plain(title);
    final bare = _plain(
      title.replaceAll(_seasonMark, ' ').replaceFirst(_numeral, ''),
    );
    for (final (i, place) in [file, ...folders.reversed].indexed) {
      final name = _plain(place);
      for (final t in {full, bare}) {
        if (t.isEmpty || !name.startsWith(t)) continue;
        final episode = held(
          name.substring(t.length),
          inFile: i == 0,
          bare: t != full,
        );
        if (episode != null) return episode;
      }
    }
  }
  return null;
}
