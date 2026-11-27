import 'dart:async';
import 'dart:convert';

import 'package:aniview/anilist.dart';
import 'package:flutter/widgets.dart';
import 'package:aniview/mal.dart';
import 'package:aniview/settings.dart';
import 'package:aniview/tracker.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

Map<String, dynamic> _show(int id) => {
  'id': id,
  'idMal': id + 1000,
  'title': {'userPreferred': 'Show $id'},
  'episodes': 12,
  'mediaListEntry': {'progress': 0, 'status': 'CURRENT'},
};

class _Account implements ListProvider {
  _Account(this.name, this.log, {this.remote = 0});
  @override
  final String name;
  final List<String> log;
  @override
  bool signedIn = true;
  final int remote;

  /// While true, saves fail as if the service were down.
  bool down = false;

  /// Saves of these shows wait for their future first.
  final holds = <int, Future<void>>{};

  /// What each show's entry ends as: `status:progress`, or null once removed.
  final entries = <int, String?>{};
  @override
  bool get usable => true;
  @override
  String get pendingKey => '${name}_pending';
  @override
  int? idOf(Map media) => media['id'] as int?;
  @override
  Future<void> login(BuildContext context) async {}
  @override
  Future<void> logout() async => signedIn = false;
  @override
  Future<Map<String, dynamic>?> viewer() async => {'name': name};
  @override
  Future<Map<String, dynamic>?> stats() async => null;
  @override
  Future<Map<String, List>> lists({bool all = false}) async => {};
  @override
  Future<Map<String, dynamic>?> entryOf(int id) async =>
      remote == 0 ? null : {'status': 'CURRENT', 'progress': remote};
  @override
  Future<void> save(
    int id, {
    required String status,
    required int progress,
  }) async {
    await holds[id];
    if (down) throw Exception('down');
    log.add('$name:$progress');
    entries[id] = '$status:$progress';
  }

  @override
  Future<void> remove(int id) async {
    log.add('$name:remove');
    entries[id] = null;
  }

  @override
  String get shareKey => name;
  @override
  Object? shareable;
  @override
  Future<void> useShared(Object shared) async {
    shareable = shared;
    signedIn = true;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized(); // every HTTP call fails, like being offline

  test(
    'queues saves AniList can\'t take and keeps them until they go through',
    () async {
      SharedPreferences.setMockInitialValues({});
      AniList.token = 'signed in';

      for (var id = 1; id <= 6; id++) {
        expect(await Tracker.save(_show(id), 3), isFalse);
      }
      await Tracker.save(
        _show(4),
        5,
      ); // a newer save replaces the show's older one

      final prefs = await SharedPreferences.getInstance();
      Map queued() => jsonDecode(prefs.getString('anilist_pending')!);
      expect(queued().keys, ['1', '2', '3', '4', '5', '6']);
      expect(queued()['4']['progress'], 5);
      expect(queued()['4']['status'], 'CURRENT');

      expect(await Tracker.syncPending(), 0); // still offline: everything stays
      expect(queued().length, 6);
    },
  );

  test(
    'a show opened from browsing gets its entry from the account\'s list',
    () async {
      SharedPreferences.setMockInitialValues({});
      final account = _Account('mal', [], remote: 4);
      final accounts = Tracker.accounts;
      Tracker.accounts = [account];
      addTearDown(() => Tracker.accounts = accounts);

      final show = _show(9)..['idMal'] = 90;
      expect(await Tracker.refreshEntry(show), isTrue);
      expect(Show(show).listStatus, 'CURRENT');
      expect(Show(show).progress, 4);
      expect(await Tracker.refreshEntry(show), isFalse); // nothing new

      // A save made while it was asking is newer than the answer.
      final asking = Tracker.refreshEntry(show);
      show['mediaListEntry'] = {'status': 'DROPPED', 'progress': 2};
      expect(await asking, isFalse);
      expect(Show(show).listStatus, 'DROPPED');

      // So is one still waiting to be sent.
      account.down = true;
      expect(await Tracker.save(show, 6), isFalse);
      expect(await Tracker.refreshEntry(show), isFalse);
      expect(Show(show).progress, 6);
    },
  );

  test('a MyAnimeList status reads as AniList names it', () {
    expect(MAL.entry(null), isNull);
    expect(MAL.entry({'status': 'on_hold', 'num_episodes_watched': 3}), {
      'status': 'PAUSED',
      'progress': 3,
    });
    expect(
      MAL.entry({'status': 'completed', 'is_rewatching': true})!['status'],
      'REPEATING',
    );
  });

  test(
    'syncs a watched episode only forward, signed in, with sync on',
    () async {
      SharedPreferences.setMockInitialValues({});
      await Settings.load();
      final show = _show(7)..['mediaListEntry'] = {'progress': 4};

      AniList.token = null;
      expect(await Tracker.watched(show, 5), SyncResult.skipped);

      AniList.token = 'signed in';
      expect(await Tracker.watched(show, 3), SyncResult.skipped); // a rewatch
      Settings.syncAniList = false;
      expect(await Tracker.watched(show, 5), SyncResult.skipped);
      Settings.syncAniList = true;
      expect(await Tracker.watched(show, 5), SyncResult.queued); // offline
    },
  );

  group('with AniList answering', () {
    final sent = <Map>[];
    late Map<String, dynamic> remote;

    Future<Map<String, dynamic>> answer(
      String query,
      Map<String, dynamic> v,
    ) async {
      if (query.contains('mutation(\$m')) {
        sent.add(v);
        return {'SaveMediaListEntry': <String, dynamic>{}};
      }
      return {
        'Media': {'mediaListEntry': remote},
      };
    }

    setUp(() {
      sent.clear();
      remote = {'progress': 0};
      AniList.token = 'signed in';
      AniList.transport = answer;
    });
    tearDown(() {
      AniList.transport = null;
      AniList.token = null;
    });

    test('saves, and completing counts every episode', () async {
      SharedPreferences.setMockInitialValues({});
      final show = _show(1);
      expect(await Tracker.save(show, 3), isTrue);
      expect(sent.single, {'m': 1, 's': 'CURRENT', 'p': 3});

      sent.clear();
      expect(await Tracker.save(show, 3, status: 'COMPLETED'), isTrue);
      expect(sent.single, {'m': 1, 's': 'COMPLETED', 'p': 12});
      expect(show['mediaListEntry'], {'progress': 12, 'status': 'COMPLETED'});
    });

    test('a forward-only save never lowers AniList\'s progress', () async {
      SharedPreferences.setMockInitialValues({});
      remote = {'progress': 8};
      final show = _show(2)..['mediaListEntry'] = null;
      expect(await Tracker.save(show, 5, forwardOnly: true), isTrue);
      expect(sent, isEmpty);
    });

    test('queued saves go out once AniList answers', () async {
      SharedPreferences.setMockInitialValues({});
      AniList.transport = (_, _) async => throw Exception('down');
      expect(await Tracker.save(_show(3), 4), isFalse);

      AniList.transport = answer;
      expect(await Tracker.syncPending(), 1);
      expect(sent.single, {'m': 3, 's': 'CURRENT', 'p': 4});
    });

    test(
      'queued saves wait while signed out, and sign-out drops them',
      () async {
        SharedPreferences.setMockInitialValues({});
        AniList.transport = (_, _) async => throw Exception('down');
        await Tracker.save(_show(4), 2);

        AniList.token = null; // e.g. the token expired
        expect(await Tracker.syncPending(), 0);
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getString('anilist_pending'), contains('"4"'));

        await Tracker.signOut(Tracker.anilist);
        expect(prefs.getString('anilist_pending'), isNull);
      },
    );

    test('removing a show clears its list entry', () async {
      SharedPreferences.setMockInitialValues({});
      final show = _show(5);
      await Tracker.removeFromList(show);
      expect(show['mediaListEntry'], isNull);
    });
  });

  group('one account at a time', () {
    tearDown(() => Tracker.accounts = const [Tracker.anilist, Tracker.mal]);

    test('saves go only to the account signed in to', () async {
      SharedPreferences.setMockInitialValues({});
      final log = <String>[];
      Tracker.accounts = [
        _Account('a', log)..signedIn = false,
        _Account('b', log),
      ];
      expect(await Tracker.save(_show(1), 3), isTrue);
      expect(log, ['b:3']);
    });

    test('a forward-only save never lowers the account\'s progress', () async {
      SharedPreferences.setMockInitialValues({});
      final log = <String>[];
      Tracker.accounts = [_Account('a', log, remote: 9)];
      expect(await Tracker.save(_show(4), 4, forwardOnly: true), isTrue);
      expect(log, isEmpty);
    });

    test(
      'signed in to both from before, the first one signed in to stays',
      () async {
        SharedPreferences.setMockInitialValues({
          'tracker_order': ['b', 'a'],
        });
        final a = _Account('a', []), b = _Account('b', []);
        Tracker.accounts = [a, b];
        await Tracker.load();
        expect(Tracker.account, b);
        expect(a.signedIn, isFalse);
      },
    );

    test('a paired TV signs in to the account the phone shared', () async {
      final phoneA = _Account('a', [])..signedIn = false;
      final phoneB = _Account('b', [])..shareable = 'secret';
      Tracker.accounts = [phoneA, phoneB];
      final sent = Tracker.shareable;
      expect(sent, {'b': 'secret'});

      final tvA = _Account('a', [])..signedIn = false;
      final tvB = _Account('b', [])..signedIn = false;
      Tracker.accounts = [tvA, tvB];
      expect(await Tracker.useShared(sent), isTrue);
      expect((tvA.signedIn, tvB.shareable), (false, 'secret'));
      expect(await Tracker.useShared({}), isFalse);
    });
  });

  group('a newer save replaces a queued one', () {
    late _Account a;
    late SharedPreferences prefs;
    Map queued() => jsonDecode(prefs.getString('a_pending') ?? '{}');

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      prefs = await SharedPreferences.getInstance();
      a = _Account('a', []);
      Tracker.accounts = [a];
    });
    tearDown(() => Tracker.accounts = const [Tracker.anilist, Tracker.mal]);

    test('progress: the account keeps the newer one', () async {
      a.down = true;
      expect(await Tracker.save(_show(1), 5), isFalse);
      a.down = false;
      expect(await Tracker.save(_show(1), 6), isTrue);
      await Tracker.syncPending();
      expect(a.entries[1], 'CURRENT:6');
      expect(queued(), isEmpty);
    });

    test('status: completed is not undone by a queued watching', () async {
      a.down = true;
      await Tracker.save(_show(1), 5, status: 'CURRENT');
      a.down = false;
      await Tracker.save(_show(1), 5, status: 'COMPLETED');
      await Tracker.syncPending();
      expect(a.entries[1], 'COMPLETED:12');
      expect(queued(), isEmpty);
    });

    test('another show\'s queued save still goes out', () async {
      a.down = true;
      await Tracker.save(_show(1), 5);
      a.down = false;
      await Tracker.save(_show(2), 3);
      await Tracker.syncPending();
      expect(a.entries, {1: 'CURRENT:5', 2: 'CURRENT:3'});
      expect(queued(), isEmpty);
    });

    test('a retry already running skips a save replaced meanwhile', () async {
      a.down = true;
      await Tracker.save(_show(2), 3);
      await Tracker.save(_show(1), 5);
      a.down = false;
      final release = Completer<void>();
      a.holds[2] = release.future;
      final retry = Tracker.syncPending(); // stuck on show 2, show 1 next
      await Tracker.save(_show(1), 6);
      release.complete();
      expect(await retry, 1);
      expect(a.entries, {1: 'CURRENT:6', 2: 'CURRENT:3'});
      expect(queued(), isEmpty);
    });

    test('a removed show is not added back by its queued save', () async {
      a.down = true;
      await Tracker.save(_show(1), 5);
      a.down = false;
      await Tracker.removeFromList(_show(1));
      expect(queued(), isEmpty);
      expect(await Tracker.syncPending(), 0);
      expect(a.entries, {1: null});
    });
  });

  test('an entry draft completes at the last episode and counts them all', () {
    final draft = EntryDraft(status: 'PLANNING', total: 12);
    draft.setProgress(5);
    expect((draft.status, draft.progress), ('PLANNING', 5));
    draft.setProgress(99); // clamped to the total, which completes it
    expect((draft.status, draft.progress), ('COMPLETED', 12));
    expect(draft.canAdvance, isFalse);
    draft.setProgress(-3);
    expect(draft.progress, 0);

    draft.setStatus('COMPLETED');
    expect(draft.progress, 12);
    draft.setStatus('DROPPED'); // keeps the count
    expect((draft.status, draft.progress), ('DROPPED', 12));
  });

  test('an entry draft without a known total never completes by counting', () {
    final draft = EntryDraft();
    expect(draft.status, 'CURRENT');
    draft.setProgress(500);
    expect((draft.status, draft.progress), ('CURRENT', 500));
    expect(draft.canAdvance, isTrue);
    draft.setProgress(20000);
    expect(draft.progress, 9999);
    draft.setStatus('COMPLETED'); // nothing to count to
    expect(draft.progress, 9999);
  });

  test('the popular schedule drops ecchi shows while NSFW is hidden', () async {
    final at = DateTime.now().add(const Duration(hours: 2));
    Map media(int id, List genres) => {
      'id': id,
      'genres': genres,
      'airingSchedule': {
        'nodes': [
          {'episode': 1, 'airingAt': at.millisecondsSinceEpoch ~/ 1000},
        ],
      },
    };
    AniList.transport = (_, _) async => {
      'Page': {
        'pageInfo': {'hasNextPage': false},
        'media': [
          media(1, ['Action']),
          media(2, ['Ecchi']),
        ],
      },
    };
    addTearDown(() => AniList.transport = null);

    SharedPreferences.setMockInitialValues({'hide_nsfw': true});
    await Settings.load();
    expect(
      [for (final s in await Tracker.airingPopular()) s['media']['id']],
      [1],
    );

    SharedPreferences.setMockInitialValues({});
    await Settings.load();
    expect((await Tracker.airingPopular()).length, 2);
  });

  test('list statuses label AniList values; rewatching is not a move', () {
    expect(ListStatus.labels['REPEATING'], 'Rewatching');
    expect(ListStatus.labels.length, 6);
    expect(ListStatus.movable.keys, [
      'CURRENT',
      'PLANNING',
      'COMPLETED',
      'PAUSED',
      'DROPPED',
    ]);
    expect(ListStatus.movable['CURRENT'], 'Watching');
  });

  test(
    'counts statuses from the list when AniList\'s breakdown is empty',
    () async {
      AniList.token = 'signed in';
      addTearDown(() {
        AniList.transport = null;
        AniList.token = null;
      });
      AniList.transport = (query, variables) async {
        if (query.contains('MediaListCollection')) {
          expect(variables['u'], 7);
          return {
            'MediaListCollection': {
              'lists': [
                {
                  'status': 'COMPLETED',
                  'isCustomList': false,
                  'entries': [
                    {'id': 1},
                    {'id': 2},
                  ],
                },
                {
                  'status': null,
                  'isCustomList': true,
                  'entries': [
                    {'id': 1},
                  ],
                },
              ],
            },
          };
        }
        return {
          'Viewer': {
            'id': 7,
            'statistics': {
              'anime': {'count': 2, 'statuses': []},
            },
          },
        };
      };
      final stats = (await AniList.stats())!;
      expect(stats['statistics']['anime']['statuses'], [
        {'status': 'COMPLETED', 'count': 2},
      ]);
    },
  );

  group('browsing', () {
    setUp(() async {
      SharedPreferences.setMockInitialValues({'hide_nsfw': true});
      await Settings.load();
    });
    tearDown(() {
      Tracker.primary = const AniListCatalog();
      Tracker.fallback = const MalCatalog();
    });

    test(
      'falls back when the primary fails, and reports the primary when both do',
      () async {
        Tracker.primary = _Catalog(error: 'AniList is down');
        Tracker.fallback = _Catalog(shows: [_genre('Action'), _genre('Ecchi')]);
        expect(await Tracker.trending(), [
          _genre('Action'),
        ]); // from the fallback, ecchi hidden

        Tracker.fallback = _Catalog(error: 'MAL is down too');
        await expectLater(
          Tracker.trending(),
          throwsA(predicate((e) => '$e'.contains('AniList is down'))),
        );

        Tracker.primary = _Catalog(usable: false);
        Tracker.fallback = _Catalog(shows: [_genre('Drama')]);
        expect(await Tracker.season(), [
          _genre('Drama'),
        ]); // straight to the fallback
      },
    );

    test('searching for ecchi by genre shows it anyway', () async {
      Tracker.primary = _Catalog(shows: [_genre('Ecchi')]);
      const ecchi = SearchFilters(genres: {'Ecchi'});
      expect((await Tracker.search('', ecchi)).$1, hasLength(1));
      expect((await Tracker.search('x', const SearchFilters())).$1, isEmpty);
    });
  });
}

Map _genre(String genre) => {
  'genres': [genre],
};

class _Catalog implements Catalog {
  _Catalog({this.shows = const [], this.error, this.usable = true});
  final List shows;
  final String? error;
  @override
  final bool usable;

  Future<T> _answer<T>(T value) async =>
      error == null ? value : throw Exception(error);

  @override
  Future<List> trending() => _answer(shows);
  @override
  Future<List> season() => _answer(shows);
  @override
  Future<(List, bool)> search(String text, SearchFilters filters, int page) =>
      _answer((shows, false));
  @override
  Future<List<(String, Map)>> relations(Map media) => _answer(const []);
}
