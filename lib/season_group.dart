import 'dart:collection';
import 'dart:math';

import 'package:flutter/foundation.dart';

/// Walks prequel/sequel links without combining the entries' tracking identities.
class SeasonGroup extends ChangeNotifier {
  SeasonGroup(Map media, {required this.relations}) {
    _add(media);
  }

  final Future<List<(String, Map)>> Function(Map) relations;
  final _media = <Object, Map>{};
  final _pending = <Object>[];
  final _edges = <Object, Set<Object>>{};
  bool loading = false;
  Object? error;
  bool _disposed = false;

  bool get hasMore => _pending.isNotEmpty;

  void _add(Map media) {
    final id = media['id'];
    if (id == null || _media.containsKey(id)) return;
    _media[id] = media;
    _pending.add(id);
    _items = null;
  }

  void _link(Object id, List<(String, Map)> links) {
    for (final (kind, media) in links) {
      if (kind != 'PREQUEL' && kind != 'SEQUEL') continue;
      final other = media['id'];
      if (other == null || other == id) continue;
      _add(media);
      final from = kind == 'PREQUEL' ? other : id;
      final to = kind == 'PREQUEL' ? id : other;
      if ((_edges[from] ??= {}).add(to)) _items = null;
    }
  }

  /// How many shows' links are asked for at a time.
  static const _atOnce = 3;

  Future<void> loadMore() async {
    if (loading || !hasMore || _disposed) return;
    loading = true;
    error = null;
    notifyListeners();
    try {
      // Bound each visit's network work. The user can continue a long franchise.
      for (var visits = 12; visits > 0 && _pending.isNotEmpty;) {
        final ids = _pending.take(min(visits, _atOnce)).toList();
        visits -= ids.length;
        // Taken in turn, as if asked one by one: one that fails leaves itself and those after it to be retried.
        final answers = [
          for (final id in ids)
            Future.sync(() => relations(_media[id]!))..ignore(),
        ];
        for (final (i, id) in ids.indexed) {
          final links = await answers[i];
          if (_disposed) return;
          _pending.removeAt(0);
          _link(id, links);
        }
      }
    } catch (e) {
      if (!_disposed) {
        error = e; // Keep both the partial results and retry position.
      }
    } finally {
      loading = false;
      if (!_disposed) notifyListeners();
    }
  }

  List<Map>? _items; // null once a show or link is added

  /// Every show found, earlier ones first: by the links between them, then by year.
  List<Map> get items => _items ??= List.unmodifiable(_sorted());

  List<Map> _sorted() {
    int compare(Object a, Object b) {
      final year = (_media[a]!['seasonYear'] as int? ?? 9999).compareTo(
        _media[b]!['seasonYear'] as int? ?? 9999,
      );
      return year != 0 ? year : '$a'.compareTo('$b');
    }

    final ids = _media.keys.toList()..sort(compare);
    final place = {for (final (i, id) in ids.indexed) id: i};
    // How many of the shows still left come before each.
    final before = List.filled(ids.length, 0);
    for (final later in _edges.values) {
      for (final id in later) {
        before[place[id]!]++;
      }
    }
    final ready = SplayTreeSet<int>.of([
      for (var i = 0; i < ids.length; i++)
        if (before[i] == 0) i,
    ]);
    final left = List.filled(ids.length, true);
    final result = <Map>[];
    var earliest = 0;
    while (result.length < ids.length) {
      final int next;
      if (ready.isNotEmpty) {
        next = ready.first;
        ready.remove(next);
      } else {
        // Bad metadata can form a cycle. Still expose each entry exactly once.
        while (!left[earliest]) {
          earliest++;
        }
        next = earliest;
      }
      left[next] = false;
      result.add(_media[ids[next]]!);
      for (final id in _edges[ids[next]] ?? const <Object>{}) {
        final i = place[id]!;
        if (--before[i] == 0 && left[i]) ready.add(i);
      }
    }
    return result;
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
