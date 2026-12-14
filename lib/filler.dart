import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'net.dart';

/// What an episode is besides canon, by Anime Filler List.
enum EpisodeKind {
  filler('Filler'),
  mixed('Mixed'); // part canon, part filler

  const EpisodeKind(this.label);
  final String label;
}

/// Filler from Anime Filler List (animefillerlist.com): its show matched by AniList's English or romaji title,
/// episodes by number (it lists a show's whole run, as AniList does long shows). Kept on the device for a week; a
/// show it doesn't list has none.
// ponytail: a later season AniList lists apart (numbered from 1) doesn't match; map seasons if people miss it
class Filler {
  static const _site = 'https://www.animefillerlist.com';
  static const _keep = Duration(days: 7);
  static final _loaded = <Object, Future<Map<num, EpisodeKind>>>{};

  /// [media]'s filler and mixed episodes by number; empty when the site doesn't list it or can't be reached.
  static Future<Map<num, EpisodeKind>> of(
    Map media, {
    Net net = const HttpNet(),
  }) {
    final key = media['id'] ?? Filler.titlesOf(media).join();
    return _loaded.putIfAbsent(
      key,
      () => _of(media, net).catchError((Object _) {
        _loaded.remove(key); // asked again next time
        return <num, EpisodeKind>{};
      }),
    );
  }

  static Future<Map<num, EpisodeKind>> _of(Map media, Net net) async {
    final prefs = await SharedPreferences.getInstance();
    final key = 'filler:${media['id']}';
    if (_fresh(prefs.getString(key)) case final Map saved) {
      return {
        for (final MapEntry(:key, :value) in (saved['kinds'] as Map).entries)
          num.parse(key): EpisodeKind.values.byName(value),
      };
    }
    final slug = showSlug(await _shows(prefs, net), media);
    final kinds = slug == null
        ? <num, EpisodeKind>{}
        : episodeKinds(await net.text('$_site/shows/$slug'));
    await prefs.setString(
      key,
      jsonEncode({
        'at': DateTime.now().millisecondsSinceEpoch,
        'kinds': {for (final e in kinds.entries) '${e.key}': e.value.name},
      }),
    );
    return kinds;
  }

  static Map? _fresh(String? saved) {
    if (saved == null) return null;
    final json = jsonDecode(saved) as Map;
    final at = DateTime.fromMillisecondsSinceEpoch(json['at'] as int? ?? 0);
    return DateTime.now().difference(at) < _keep ? json : null;
  }

  /// [_shows] as last read, and the saved text it was read from.
  static (String, List<(String, String)>)? _listed;
  static DateTime _listedUntil = DateTime(0);

  /// Every show the site lists, as (slug, name).
  static Future<List<(String, String)>> _shows(
    SharedPreferences prefs,
    Net net,
  ) async {
    final text = prefs.getString('filler_shows');
    if (_listed case (final read, final shows)
        when read == text && DateTime.now().isBefore(_listedUntil)) {
      return shows;
    }
    if (_fresh(text) case final Map saved) {
      final shows = [
        for (final [slug, name] in saved['shows'] as List)
          (slug as String, name as String),
      ];
      _listed = (text!, shows);
      _listedUntil = DateTime.fromMillisecondsSinceEpoch(
        saved['at'] as int? ?? 0,
      ).add(_keep);
      return shows;
    }
    final shows = showList(await net.text('$_site/shows'));
    final now = DateTime.now();
    final json = jsonEncode({
      'at': now.millisecondsSinceEpoch,
      'shows': [
        for (final (slug, name) in shows) [slug, name],
      ],
    });
    await prefs.setString('filler_shows', json);
    _listed = (json, shows);
    _listedUntil = now.add(_keep);
    return shows;
  }

  static Iterable<String> titlesOf(Map media) => [
    media['title']?['english'],
    media['title']?['romaji'],
  ].whereType<String>();
}

/// The shows on the site's show list page, as (slug, name).
@visibleForTesting
List<(String, String)> showList(String html) => [
  for (final m in RegExp(
    r'<a href="/shows/([^"/]+)">([^<]+)</a>',
  ).allMatches(html))
    (m[1]!, _unescape(m[2]!)),
];

String _unescape(String s) => s
    .replaceAll('&amp;', '&')
    .replaceAll('&#039;', "'")
    .replaceAll('&quot;', '"')
    .trim();

/// The slug of [media] among [shows]: a name, or the other name it gives in brackets ("Gintama (Silver Soul)"),
/// that reads like its English or romaji title.
@visibleForTesting
String? showSlug(List<(String, String)> shows, Map media) {
  final names = _Names.of(shows);
  final titles = {for (final t in Filler.titlesOf(media)) _Names.norm(t)};
  // Its own name first: "One Pace (One Piece)" is another show that only mentions it.
  for (final places in [names.own, names.other]) {
    int? first; // in the list's order, whichever title it's found by
    for (final title in titles) {
      final place = places[title];
      if (place != null && (first == null || place < first)) first = place;
    }
    if (first != null) return shows[first].$1;
  }
  return null;
}

/// A show list's names, normalized once, with the place of the first show that goes by each.
class _Names {
  _Names(List<(String, String)> shows) {
    for (final (i, (_, name)) in shows.indexed) {
      final match = _parts.firstMatch(name)!;
      if (match[1] case final n?) own.putIfAbsent(norm(n), () => i);
      if (match[2] case final n?) other.putIfAbsent(norm(n), () => i);
    }
  }

  /// Kept for as long as the list is.
  static _Names of(List<(String, String)> shows) =>
      _known[shows] ??= _Names(shows);
  static final _known = Expando<_Names>();

  static final _parts = RegExp(r'^(.*?)\s*(?:\((.*)\))?$');
  static final _punctuation = RegExp(r'[^a-z0-9]');

  /// By the name itself, and by the one it gives in brackets.
  final own = <String, int>{}, other = <String, int>{};

  // Spelling aside: "Shippuuden" is "Shippuden", "Kyou" is "Kyo", punctuation and case don't count.
  static String norm(String s) => s
      .toLowerCase()
      .replaceAll(_punctuation, '')
      .replaceAll('uu', 'u')
      .replaceAll('ou', 'o')
      .replaceAll('oo', 'o');
}

/// A show page's filler and mixed episodes by number.
@visibleForTesting
Map<num, EpisodeKind> episodeKinds(String html) => {
  for (final m in RegExp(
    r'<tr class="(filler|mixed_canon/filler)\b[^"]*" id="eps-(\d+)"',
  ).allMatches(html))
    int.parse(m[2]!): m[1] == 'filler' ? EpisodeKind.filler : EpisodeKind.mixed,
};
