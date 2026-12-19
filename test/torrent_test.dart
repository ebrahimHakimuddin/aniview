import 'dart:convert';
import 'dart:io';

import 'package:aniview/settings.dart';
import 'package:aniview/sources.dart';
import 'package:aniview/torrent.dart';
import 'package:aniview/torrent_engine.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fakes.dart';

String rss(List<(String, String, int)> items) =>
    '<rss><channel>${[for (final (title, hash, seeders) in items) '''
<item>
  <title>${title.replaceAll('&', '&amp;')}</title>
  <nyaa:seeders>$seeders</nyaa:seeders>
  <nyaa:infoHash>$hash</nyaa:infoHash>
  <nyaa:trusted>No</nyaa:trusted>
</item>'''].join()}</channel></rss>';

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Settings.load();
    debridWait = Duration.zero;
    PeerEngine.builtInEnabled = false;
  });

  test('release and file names say which episodes they hold', () {
    for (final (name, held) in [
      (
        '[SubsPlease] Sousou no Frieren - 05 (1080p) [ABCD1234].mkv',
        (season: null, from: 5, to: 5),
      ),
      (
        '[SubsPlease] Sousou no Frieren S2 - 03 (1080p) [ABCD1234].mkv',
        (season: 2, from: 3, to: 3),
      ),
      (
        '[SubsPlease] Sousou no Frieren (01-28) (1080p) [Batch]',
        (season: null, from: 1, to: 28),
      ),
      (
        "Frieren Beyond Journey's End - S01E01 (BD Remux 1080p AVC FLAC AAC) [Dual Audio] [PMR].mkv",
        (season: 1, from: 1, to: 1),
      ),
      (
        '[Erai-raws] Kaiju No. 8 - 05 [1080p][HEVC]',
        (season: null, from: 5, to: 5),
      ),
      ('Oshi no Ko 2nd Season - 03v2 (720p)', (season: 2, from: 3, to: 3)),
      (
        '[Judas] Mob Psycho 100 S3 [1080p][HEVC x265 10bit][Batch]',
        (season: 3, from: null, to: null),
      ),
      (
        '[AUTISM] Sousou no Frieren - S01v2 (BD Remux 1080p AVC FLAC/TrueHD/AAC 2.0/5.1) [Dual-Audio]',
        (season: 1, from: null, to: null),
      ),
      ('07 - The Title.mkv', (season: null, from: 7, to: 7)),
    ]) {
      expect(episodesIn(name), held, reason: name);
    }
  });

  test('a sequel matches its own numbering or the count from the start', () {
    bool ep3(String name) =>
        covers(episodesIn(name), 3, absolute: 31, season: 2);
    expect(ep3('[SubsPlease] Sousou no Frieren S2 - 03 (1080p)'), isTrue);
    expect(ep3('[SubsPlease] Sousou no Frieren - 31 (1080p)'), isTrue);
    expect(ep3('[SubsPlease] Sousou no Frieren - 03 (1080p)'), isFalse);
    expect(ep3('[SubsPlease] Sousou no Frieren (01-28) [Batch]'), isFalse);
    expect(ep3('Frieren S01E03.mkv'), isFalse);
  });

  test('the episode is picked out of a batch, or a torrent\'s only video', () {
    bool five(String name) {
      final held = episodesIn(name);
      return held.from == held.to && covers(held, 5);
    }

    expect(
      pickFile([
        'Frieren - 04 [1080p].mkv',
        'Frieren - 05 [1080p].mkv',
        'Frieren - 05 [1080p].ass',
      ], five),
      1,
    );
    expect(pickFile(['episode.mkv', 'info.nfo'], five), 0);
    expect(pickFile(['a.mkv', 'b.mkv'], five), isNull);
  });

  test('cached and trusted releases come first, dead ones are left out', () {
    const dead = Release('[A] Show - 01 (1080p)', 'dead');
    const seeded = Release('[B] Show - 01 (1080p)', 'seeded', seeders: 50);
    const small = Release('[C] Show - 01 (720p)', 'small', seeders: 500);
    const cached = Release('[D] Show - 01 (480p)', 'cached');
    expect(
      rankReleases(
        [dead, small, seeded, cached],
        {'cached'},
      ).map((r) => r.hash),
      ['cached', 'seeded', 'small'],
    );
  });

  test(
    'streams offer the releases holding the episode, resolved only when played',
    () async {
      Settings.setDebridKey(DebridService.realDebrid, 'key');
      final added = <String>[];
      httpClient = MockClient((request) async {
        final path = request.url.path;
        if (path.endsWith('addMagnet')) {
          added.add(
            request.bodyFields['magnet']!.split('btih:')[1].split('&')[0],
          );
          return http.Response('{"id":"T"}', 201);
        }
        if (path.contains('torrents/info')) {
          return http.Response(
            jsonEncode({
              'status': 'downloaded',
              'files': [
                {'id': 1, 'path': '/Sousou no Frieren - 06.mkv'},
                {'id': 2, 'path': '/Sousou no Frieren - 05.mkv'},
              ],
              'links': ['https://real-debrid.com/d/X'],
            }),
            200,
          );
        }
        if (path.endsWith('selectFiles/T')) {
          expect(request.bodyFields['files'], '2');
          return http.Response('', 204);
        }
        if (path.endsWith('unrestrict/link')) {
          return http.Response('{"download":"https://dl.rd/x.mkv"}', 200);
        }
        return http.Response('{}', 404); // ani.zip unaware
      });
      final source = TorrentSource(
        net: FakeNet({
          'Frieren+05': rss([
            (
              '[SubsPlease] Sousou no Frieren - 05 (1080p) [AAAAAAAA].mkv',
              'aaa',
              90,
            ),
            (
              '[SubsPlease] Sousou no Frieren - 06 (1080p) [BBBBBBBB].mkv',
              'bbb',
              90,
            ),
          ]),
          'seeders': rss([
            (
              '[SubsPlease] Sousou no Frieren (01-28) (1080p) [Batch]',
              'ccc',
              40,
            ),
          ]),
        }),
      );
      final media = {
        'id': 1,
        'episodes': 28,
        'title': {'romaji': 'Sousou no Frieren'},
      };
      expect(await source.match(media), '28');
      final streams = await source.streams(
        media,
        const Episode(5, ref: 5),
        dub: false,
      );
      expect(streams.map((s) => s.label), [
        'SubsPlease · 1080p · 90 seeds',
        'SubsPlease · 1080p · batch · 40 seeds',
      ]);
      expect(added, isEmpty);
      final client = HttpClient();
      addTearDown(client.close);
      final request = await client.getUrl(Uri.parse(streams.first.url))
        ..followRedirects = false;
      final response = await request.close();
      await response.drain<void>();
      expect(response.statusCode, HttpStatus.found);
      expect(response.headers.value('location'), 'https://dl.rd/x.mkv');
      expect(added, ['aaa']);
      expect(Settings.torrentGroup('1'), 'SubsPlease');
    },
  );

  test(
    'with TorBox alone, only the releases it has cached are offered',
    () async {
      Settings.setDebridKey(DebridService.torbox, 'key');
      httpClient = MockClient((request) async {
        if (request.url.path.endsWith('checkcached')) {
          expect(request.url.queryParameters['hash'], 'aaa,bbb');
          return http.Response(
            jsonEncode({
              'success': true,
              'data': [
                {'hash': 'BBB'},
              ],
            }),
            200,
          );
        }
        return http.Response('{}', 404);
      });
      final streams =
          await TorrentSource(
            net: FakeNet({
              'q=Show': rss([
                ('[A] Show - 01 (1080p)', 'aaa', 900),
                ('[B] Show - 01 (720p)', 'bbb', 0),
              ]),
            }),
          ).streams(
            {
              'title': {'romaji': 'Show'},
            },
            const Episode(1, ref: 1),
            dub: false,
          );
      expect(streams.map((s) => s.label), ['B · 720p · cached']);
    },
  );

  test('TorBox plays a cached torrent\'s episode file', () async {
    final asked = <String>[];
    httpClient = MockClient((request) async {
      asked.add('${request.method} ${request.url.path}');
      expect(request.headers['Authorization'], 'Bearer key');
      final data = switch (request.url.path) {
        final p when p.endsWith('createtorrent') => {'torrent_id': 7},
        final p when p.endsWith('mylist') => {
          'files': [
            {'id': 0, 'short_name': 'Show - 01 (1080p).mkv'},
            {'id': 1, 'short_name': 'Show - 02 (1080p).mkv'},
          ],
        },
        final p when p.endsWith('requestdl') =>
          'https://cdn.torbox/${request.url.queryParameters['file_id']}',
        _ => null,
      };
      return http.Response(jsonEncode({'success': true, 'data': data}), 200);
    });
    final link = await TorBox('key').link(
      const Release('[G] Show (01-02) [Batch]', 'abc'),
      (name) => episodesIn(name).from == 2,
    );
    expect(link, 'https://cdn.torbox/1');
    expect(asked.first, 'POST /v1/api/torrents/createtorrent');
  });

  test(
    'a torrent Real-Debrid hasn\'t cached is removed, and isn\'t played',
    () async {
      Settings.setDebridKey(DebridService.realDebrid, 'key');
      final asked = <String>[];
      httpClient = MockClient((request) async {
        asked.add('${request.method} ${request.url.path.split('/1.0/').last}');
        return switch (request.url.path) {
          final p when p.endsWith('addMagnet') => http.Response(
            '{"id":"T"}',
            201,
          ),
          final p when p.contains('info') => http.Response(
            jsonEncode({
              'status': 'downloading',
              'files': [
                {'id': 1, 'path': '/Show - 01.mkv'},
              ],
            }),
            200,
          ),
          _ => http.Response('', 204),
        };
      });
      await expectLater(
        TorrentSource.play(const Release('[G] Show - 01', 'abc'), (_) => true),
        throwsStateError,
      );
      expect(asked, contains('POST torrents/selectFiles/T'));
      expect(asked.last, 'DELETE torrents/delete/T');
    },
  );

  test('Premiumize says what it has and plays it', () async {
    httpClient = MockClient((request) async {
      expect(request.headers['Authorization'], 'Bearer key');
      return http.Response(
        jsonEncode(
          request.url.path.endsWith('cache/check')
              ? {
                  'status': 'success',
                  'response': [
                    for (final item in Uri(
                      query: request.body,
                    ).queryParametersAll['items[]']!)
                      item.endsWith('bbb'),
                  ],
                }
              : request.body.contains('bbb')
              ? {
                  'status': 'success',
                  'content': [
                    {'path': 'Show/Show - 01.mkv', 'link': 'https://pm/1'},
                    {'path': 'Show/Show - 02.mkv', 'link': 'https://pm/2'},
                  ],
                }
              : {'status': 'error', 'message': 'Not cached here'},
        ),
        200,
      );
    });
    final premiumize = Premiumize('key');
    expect(await premiumize.cached(['aaa', 'bbb']), {'bbb'});
    expect(
      await premiumize.link(
        const Release('[G] Show (01-02)', 'bbb'),
        (name) => episodesIn(name).from == 2,
      ),
      'https://pm/2',
    );
    await expectLater(
      premiumize.link(const Release('[G] Show - 01', 'aaa'), (_) => true),
      throwsStateError,
    );
  });

  test(
    'AllDebrid unlocks a file in a folder, and keeps nothing it has to fetch',
    () async {
      var ready = true;
      final asked = <String>[];
      httpClient = MockClient((request) async {
        final path = request.url.path.split('/v4/').last;
        asked.add(path);
        return http.Response(
          jsonEncode({
            'status': 'success',
            'data': switch (path) {
              'magnet/upload' => {
                'magnets': [
                  {'id': 7, 'ready': ready},
                ],
              },
              'magnet/files' => {
                'magnets': [
                  {
                    'id': '7',
                    'files': [
                      {
                        'n': 'Show',
                        'e': [
                          {'n': 'Show - 01.mkv', 's': 1, 'l': 'https://ad/f/1'},
                          {'n': 'Show - 02.mkv', 's': 1, 'l': 'https://ad/f/2'},
                        ],
                      },
                    ],
                  },
                ],
              },
              'link/unlock' => {'link': '${request.bodyFields['link']}/open'},
              _ => {'message': 'deleted'},
            },
          }),
          200,
        );
      });
      Future<String> play() => AllDebrid('key').link(
        const Release('[G] Show (01-02)', 'abc'),
        (name) => episodesIn(name).from == 2,
      );
      expect(await play(), 'https://ad/f/2/open');
      ready = false;
      await expectLater(play(), throwsStateError);
      expect(asked.last, 'magnet/delete');
    },
  );

  test('Debrid-Link plays what it has, through a busy moment', () async {
    var percent = 100, busy = 1;
    final asked = <String>[];
    httpClient = MockClient((request) async {
      asked.add('${request.method} ${request.url.path.split('/v2/').last}');
      if (busy-- > 0) return http.Response('', 503);
      return http.Response(
        jsonEncode({
          'success': true,
          'value': {
            'id': 'T',
            'downloadPercent': percent,
            'files': [
              {'name': 'Show - 01.mkv', 'downloadUrl': 'https://dl/1'},
            ],
          },
        }),
        200,
      );
    });
    Future<String> play() =>
        DebridLink('key')
            .link(const Release('[G] Show - 01', 'abc'), (_) => true);
    expect(await play(), 'https://dl/1');
    expect(asked, ['POST seedbox/add', 'POST seedbox/add']);
    percent = 0;
    await expectLater(play(), throwsStateError);
    expect(asked.last, 'DELETE seedbox/T/remove');
  });

  test('a service that can\'t say what it has hides nothing', () async {
    Settings.setDebridKey(DebridService.torbox, 'key');
    httpClient = MockClient((_) async => http.Response('', 500));
    final streams =
        await TorrentSource(
          net: FakeNet({
            'q=Show': rss([('[A] Show - 01 (1080p)', 'aaa', 900)]),
          }),
        ).streams(
          {
            'title': {'romaji': 'Show'},
          },
          const Episode(1, ref: 1),
          dub: false,
        );
    expect(streams, hasLength(1));
  });

  test('Real-Debrid plays a cached torrent', () async {
    httpClient = MockClient((request) async {
      final path = request.url.path;
      if (path.endsWith('addMagnet')) return http.Response('{"id":"T"}', 201);
      if (path.contains('info')) {
        return http.Response(
          jsonEncode({
            'status': 'downloaded',
            'files': [
              {'id': 1, 'path': '/Show - 01.mkv'},
            ],
            'links': ['https://real-debrid.com/d/X'],
          }),
          200,
        );
      }
      if (path.endsWith('unrestrict/link')) {
        expect(request.bodyFields['link'], 'https://real-debrid.com/d/X');
        return http.Response('{"download":"https://dl.rd/x.mkv"}', 200);
      }
      return http.Response('', 204);
    });
    expect(
      await RealDebrid('key')
          .link(const Release('[G] Show - 01', 'abc'), (_) => true),
      'https://dl.rd/x.mkv',
    );
  });

  test('without a debrid service, a release streams from rqbit, one torrent at a time', () async {
    final program = File(
      '${(await Directory.systemTemp.createTemp()).path}/rqbit',
    )..createSync();
    addTearDown(() => program.parent.delete(recursive: true));
    PeerEngine.program = program.path;
    PeerEngine.api = Future.value('http://rqbit.test');
    final asked = <String>[];
    // Like rqbit: a torrent added again keeps the files it had, and only one already running can change them.
    final chosen = <String, List<int>>{};
    httpClient = MockClient((request) async {
      final url = request.url;
      asked.add(url.hasQuery ? '${url.path}?${url.query}' : url.path);
      if (url.path == '/torrents') {
        final hash = request.body.split('btih:')[1].split('&')[0];
        final only = url.queryParameters['only_files'];
        final files = url.queryParameters['list_only'] == 'true'
            ? [0, 1]
            : chosen.putIfAbsent(hash, () => [int.parse(only!)]);
        return http.Response(
          jsonEncode({
            'id': hash == 'bbb' ? 2 : 1,
            'details': {
              'files': [
                for (final (i, n) in ['01', '02'].indexed)
                  {
                    'name': 'Batch/Show - $n.mkv',
                    'components': ['Batch', 'Show - $n.mkv'],
                    'included': files.contains(i),
                  },
              ],
            },
          }),
          200,
        );
      }
      if (url.path.endsWith('update_only_files')) {
        expect(request.headers['content-type'], startsWith('application/json'));
        chosen['bbb'] = [
          ...(jsonDecode(request.body)['only_files'] as List).cast<int>(),
        ];
      }
      return http.Response('{}', 200);
    });
    bool episode(String name, num n) => episodesIn(name).from == n;
    expect(
      await TorrentSource.play(
        const Release('[G] Show (01-02)', 'aaa'),
        (f) => episode(f, 2),
      ),
      'http://rqbit.test/torrents/1/stream/1',
    );
    expect(asked, [
      '/torrents?list_only=true',
      '/torrents?overwrite=true&only_files=1',
    ]);
    asked.clear();
    expect(
      await TorrentSource.play(
        const Release('[H] Show (01-02)', 'bbb'),
        (f) => episode(f, 2),
      ),
      'http://rqbit.test/torrents/2/stream/1',
    );
    expect(asked[1], '/torrents/aaa/delete');
    asked.clear();
    // The next episode, out of the batch already playing: switches file directly without re-resolving metadata.
    expect(
      await TorrentSource.play(
        const Release('[H] Show (01-02)', 'bbb'),
        (f) => episode(f, 1),
      ),
      'http://rqbit.test/torrents/2/stream/0',
    );
    expect(asked, ['/torrents/2/update_only_files']);
    expect(chosen['bbb'], [0]);
  });

  test('an engine that stopped is started again, once', () async {
    final dir = await Directory.systemTemp.createTemp('aniview_engine');
    final program = File('${dir.path}/rqbit')
      ..writeAsStringSync('#!/bin/sh\necho started >> "${dir.path}/starts"\n');
    await Process.run('chmod', ['+x', program.path]);
    const paths = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger
          ..setMockMethodCallHandler(paths, (_) async => dir.path);
    addTearDown(() {
      messenger.setMockMethodCallHandler(paths, null);
      PeerEngine.api = null;
      return dir.delete(recursive: true);
    });
    PeerEngine.program = program.path;
    PeerEngine.api = Future.value('http://127.0.0.1:1'); // where it was
    httpClient = MockClient((request) async {
      if (request.url.port == 1) throw http.ClientException('refused');
      if (request.url.path != '/torrents') return http.Response('{}', 200);
      return http.Response(
        jsonEncode({
          'id': 1,
          'details': {
            'files': [
              {'name': 'Show - 01.mkv', 'included': true},
            ],
          },
        }),
        200,
      );
    });
    for (var i = 0; i < 2; i++) {
      final url = await TorrentSource.play(
        const Release('[G] Show - 01', 'ccc'),
        (_) => true,
      );
      expect(url, endsWith('/torrents/1/stream/0'));
      expect(Uri.parse(url).port, isNot(1));
    }
    expect(File('${dir.path}/starts').readAsLinesSync(), ['started']);
  }, skip: Platform.isWindows);

  test(
    'SeaDex picks on Nyaa are read with their files; private ones are not',
    () {
      final picks = seadexReleases({
        'items': [
          {
            'expand': {
              'trs': [
                {
                  'tracker': 'Nyaa',
                  'infoHash': '143ED15E5E3DF072AE91ADAEB149973A887590DD',
                  'releaseGroup': 'PMR',
                  'dualAudio': true,
                  'isBest': true,
                  'url': 'https://nyaa.si/view/1961373',
                  'files': [
                    {'name': 'Frieren - S01E01 (BD Remux 1080p) [PMR].mkv'},
                    {'name': 'Extras/NCOP.mkv'},
                  ],
                },
                {
                  'tracker': 'AB',
                  'infoHash': '<redacted>',
                  'releaseGroup': 'LostYears',
                  'isBest': false,
                  'files': [],
                },
              ],
            },
          },
        ],
      }, 'Frieren');
      expect(picks, hasLength(1));
      final pick = picks.single;
      expect(pick.title, '[PMR] Frieren [Dual Audio] (1080p)');
      expect(pick.hash, '143ed15e5e3df072ae91adaeb149973a887590dd');
      expect(pick.curated, Curated.best);
      expect(pick.files, [
        'Frieren - S01E01 (BD Remux 1080p) [PMR].mkv',
        'NCOP.mkv',
      ]);
      expect(
        nyaaPage(
          '<div class="panel panel-success"><div class="col-md-1">Seeders:</div>\n'
          '<div class="col-md-5"><span style="color: green;">26</span></div>',
        ),
        (seeders: 26, trusted: true),
      );
    },
  );

  test(
    'Nyaa is searched by AniList and ani.zip titles, also without punctuation',
    () {
      expect(
        searchTitles(
          {
            'title': {
              'romaji': 'Sousou no Frieren 2nd Season',
              'english': "Frieren: Beyond Journey's End Season 2",
            },
          },
          {
            'titles': {
              'x-jat': 'Sousou no Frieren',
              'en': 'Frieren: Beyond Journey`s End',
              'ja': '葬送のフリーレン',
            },
          },
        ),
        [
          'Sousou no Frieren',
          "Frieren: Beyond Journey's End",
          'Frieren Beyond Journeys End',
        ],
      );
    },
  );

  test('the group last played and SeaDex picks rank above the rest', () {
    const popular = Release('[A] Show - 01 (1080p)', 'a', seeders: 900);
    const best = Release(
      '[B] Show (1080p)',
      'b',
      seeders: 5,
      curated: Curated.best,
    );
    const alt = Release(
      '[C] Show (1080p)',
      'c',
      seeders: 50,
      curated: Curated.alt,
    );
    const usual = Release('[D] Show - 01 (720p)', 'd', seeders: 2);
    final all = [popular, alt, usual, best];
    expect(rankReleases(all, {}).map((r) => r.hash), ['b', 'c', 'a', 'd']);
    expect(rankReleases(all, {}, group: 'D').map((r) => r.hash), [
      'd',
      'b',
      'c',
      'a',
    ]);
    Settings.rememberTorrentGroup('7', 'D');
    Settings.rememberTorrentGroup('7', 'B');
    expect(Settings.torrentGroup('7'), 'B');
    expect(Settings.torrentGroup('8'), isNull);
  });

  test(
    'SeaDex picks join Nyaa\'s releases, seeded from their Nyaa page',
    () async {
      Map pick(String hash, String group, bool best, String url) => {
        'tracker': 'Nyaa',
        'infoHash': hash,
        'releaseGroup': group,
        'isBest': best,
        'url': url,
        'files': [
          {'name': 'Show - 01 (1080p).mkv'},
          {'name': 'Show - 02 (1080p).mkv'},
        ],
      };
      final net = FakeNet({
        'seadex.moe': jsonEncode({
          'items': [
            {
              'expand': {
                'trs': [
                  pick('a' * 40, 'Best', true, 'https://nyaa.si/view/1'),
                  pick('b' * 40, 'Alt', false, 'https://nyaa.si/view/2'),
                ],
              },
            },
          ],
        }),
        'nyaa.si/view/1':
            '<div class="col-md-1">Seeders:</div><div><span>12</span></div>',
        'seeders': rss([
          ('[Alt] Show (01-02) (1080p) [Batch]', 'b' * 40, 40),
          ('[Other] Show - 01 (1080p)', 'c' * 40, 300),
        ]),
      });
      httpClient = MockClient((_) async => http.Response('{}', 404));
      Settings.setDebridKey(
        DebridService.realDebrid,
        'key',
      ); // no TorBox: nothing is held back as uncached
      final streams = await TorrentSource(net: net).streams(
        {
          'id': 3,
          'title': {'romaji': 'Show'},
        },
        const Episode(1, ref: 1),
        dub: false,
      );
      expect(streams.map((s) => s.label), [
        'Best · 1080p · batch · SeaDex best · 12 seeds',
        'Alt · 1080p · batch · SeaDex alt · 40 seeds',
        'Other · 1080p · 300 seeds',
      ]);
      // Only the pick Nyaa's search didn't list is looked up.
      expect(net.requests.where((u) => u.contains('/view/')), [
        'https://nyaa.si/view/1',
      ]);
    },
  );

  test(
    'TorrentSource caches SeaDex, show-wide Nyaa, and seeder pages across episodes',
    () async {
      final net = FakeNet({
        'seadex.moe': jsonEncode({
          'items': [
            {
              'expand': {
                'trs': [
                  {
                    'tracker': 'Nyaa',
                    'infoHash': 'a' * 40,
                    'releaseGroup': 'Best',
                    'isBest': true,
                    'url': 'https://nyaa.si/view/99',
                    'files': [
                      {'name': 'Show - 01 (1080p).mkv'},
                      {'name': 'Show - 02 (1080p).mkv'},
                    ],
                  },
                ],
              },
            },
          ],
        }),
        'nyaa.si/view/99':
            '<div class="col-md-1">Seeders:</div><div><span>15</span></div>',
        'seeders': rss([('[Batch] Show (01-12) (1080p)', 'b' * 40, 50)]),
      });
      httpClient = MockClient((_) async => http.Response('{}', 404));
      Settings.setDebridKey(DebridService.realDebrid, 'key');
      final source = TorrentSource(net: net);
      final media = {
        'id': 42,
        'title': {'romaji': 'Show'},
      };
      await source.streams(media, const Episode(1, ref: 1), dub: false);
      await source.streams(media, const Episode(2, ref: 2), dub: false);
      expect(net.requests.where((u) => u.contains('seadex.moe')), hasLength(1));
      expect(net.requests.where((u) => u.contains('seeders')), hasLength(1));
      expect(net.requests.where((u) => u.contains('/view/99')), hasLength(1));
    },
  );

  test(
    'debrid services known not to have a hash cached are skipped on play',
    () async {
      Settings.setDebridKey(DebridService.torbox, 'tb-key');
      Settings.setDebridKey(DebridService.realDebrid, 'rd-key');
      final hosts = <String>[];
      httpClient = MockClient((request) async {
        hosts.add('${request.url.host}${request.url.path}');
        if (request.url.path.endsWith('checkcached')) {
          return http.Response(jsonEncode({'success': true, 'data': []}), 200);
        }
        if (request.url.path.endsWith('addMagnet')) {
          return http.Response('{"id":"T"}', 201);
        }
        if (request.url.path.contains('torrents/info')) {
          return http.Response(
            jsonEncode({
              'status': 'downloaded',
              'files': [
                {'id': 1, 'path': '/Show - 01.mkv'},
              ],
              'links': ['https://real-debrid.com/d/X'],
            }),
            200,
          );
        }
        if (request.url.path.endsWith('unrestrict/link')) {
          return http.Response('{"download":"https://dl.rd/x.mkv"}', 200);
        }
        return http.Response('', 204);
      });
      final streams = await TorrentSource(
        net: FakeNet({
          'q=Show': rss([('[A] Show - 01 (1080p)', 'aaa', 50)]),
        }),
      ).streams(
        {
          'title': {'romaji': 'Show'},
        },
        const Episode(1, ref: 1),
        dub: false,
      );
      hosts.clear();
      final location = await HttpOverrides.runWithHttpOverrides(() async {
        final client = HttpClient();
        try {
          final req = await client.getUrl(Uri.parse(streams.first.url))
            ..followRedirects = false;
          final res = await req.close();
          await res.drain<void>();
          return res.headers.value('location');
        } finally {
          client.close();
        }
      }, _DirectHttpOverrides());
      expect(location, 'https://dl.rd/x.mkv');
      expect(hosts.where((h) => h.contains('torbox')), isEmpty);
    },
  );

  test('TorBox and Premiumize reuse cached batch file lists across episodes', () async {
    final torboxPaths = <String>[];
    httpClient = MockClient((request) async {
      torboxPaths.add(request.url.path);
      final data = switch (request.url.path) {
        final p when p.endsWith('createtorrent') => {'torrent_id': 7},
        final p when p.endsWith('mylist') => {
          'files': [
            {'id': 0, 'short_name': 'Show - 01.mkv'},
            {'id': 1, 'short_name': 'Show - 02.mkv'},
          ],
        },
        final p when p.endsWith('requestdl') =>
          'https://cdn.torbox/${request.url.queryParameters['file_id']}',
        _ => null,
      };
      return http.Response(jsonEncode({'success': true, 'data': data}), 200);
    });
    final tb = TorBox('key');
    const batch = Release('[G] Show (01-02) [Batch]', 'batchhash');
    expect(await tb.link(batch, (n) => episodesIn(n).from == 1), 'https://cdn.torbox/0');
    torboxPaths.clear();
    expect(await tb.link(batch, (n) => episodesIn(n).from == 2), 'https://cdn.torbox/1');
    expect(torboxPaths, ['/v1/api/torrents/requestdl']);

    var pmCalls = 0;
    httpClient = MockClient((request) async {
      pmCalls++;
      return http.Response(
        jsonEncode({
          'status': 'success',
          'content': [
            {'path': 'Show/Show - 01.mkv', 'link': 'https://pm/1'},
            {'path': 'Show/Show - 02.mkv', 'link': 'https://pm/2'},
          ],
        }),
        200,
      );
    });
    final pm = Premiumize('key');
    expect(await pm.link(batch, (n) => episodesIn(n).from == 1), 'https://pm/1');
    expect(await pm.link(batch, (n) => episodesIn(n).from == 2), 'https://pm/2');
    expect(pmCalls, 1);
  });

  test('rqbit uses .torrent fast path to skip list_only metadata fetch', () async {
    final program = File(
      '${(await Directory.systemTemp.createTemp()).path}/rqbit',
    )..createSync();
    addTearDown(() async {
      PeerEngine.api = null;
      await program.parent.delete(recursive: true);
    });
    PeerEngine.program = program.path;
    PeerEngine.api = Future.value('http://rqbit.test');
    final infoBytes = bencodeEncode({
      'name': 'Batch',
      'piece length': 16384,
      'pieces': Uint8List(20),
      'files': [
        {
          'length': 100,
          'path': ['Show - 01.mkv'],
        },
        {
          'length': 100,
          'path': ['Show - 02.mkv'],
        },
      ],
    });
    final hash = bytesToHex(sha1Bytes(infoBytes));
    final torrentBytes = bencodeEncode({
      'announce': 'http://tracker.test/announce',
      'info': bencodeDecode(infoBytes) as Object,
    });

    final rqbitPaths = <String>[];
    String? postContentType;
    httpClient = MockClient((request) async {
      if (request.url.toString() == 'https://nyaa.si/download/123.torrent') {
        return http.Response.bytes(torrentBytes, 200);
      }
      rqbitPaths.add(
        request.url.hasQuery
            ? '${request.url.path}?${request.url.query}'
            : request.url.path,
      );
      if (request.url.path == '/torrents') {
        postContentType = request.headers['content-type'];
        return http.Response(
          jsonEncode({
            'id': 9,
            'details': {
              'files': [
                {'name': 'Show - 01.mkv', 'included': false},
                {'name': 'Show - 02.mkv', 'included': true},
              ],
            },
          }),
          200,
        );
      }
      return http.Response('{}', 200);
    });

    final url = await PeerEngine.stream(
      Release(
        '[G] Show (01-02)',
        hash,
        torrentUrl: 'https://nyaa.si/download/123.torrent',
      ),
      (name) => episodesIn(name).from == 2,
    );
    expect(url, 'http://rqbit.test/torrents/9/stream/1');
    expect(rqbitPaths, isNot(contains('/torrents?list_only=true')));
    expect(rqbitPaths, contains('/torrents?overwrite=true&only_files=1'));
    expect(postContentType, startsWith('application/octet-stream'));
  });

  test('rankReleases respects maxHeight quality cap when set', () {
    final releases = [
      const Release('[SubsPlease] Show - 01 (1080p)', 'a', seeders: 200, trusted: true),
      const Release('[SubsPlease] Show - 01 (720p)', 'b', seeders: 40, trusted: true),
      const Release('[SubsPlease] Show - 01 (480p)', 'c', seeders: 10, trusted: true),
    ];
    expect(
      rankReleases(releases, const {}, maxHeight: 720).map((r) => r.hash),
      ['b', 'c', 'a'],
    );
    expect(
      rankReleases(releases, const {}, maxHeight: 0).map((r) => r.hash),
      ['a', 'b', 'c'],
    );
  });
}

class _DirectHttpOverrides extends HttpOverrides {}
