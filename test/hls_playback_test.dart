import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:aniview/hls_proxy.dart';
import 'package:aniview/platform.dart';
import 'package:aniview/sources.dart';
import 'package:aniview/subtitles.dart';
import 'package:flutter_test/flutter_test.dart';

const master =
    '#EXTM3U\n'
    '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",DEFAULT=YES,URI="audio"\n'
    '#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="s",URI="subtitles"\n'
    '#EXT-X-STREAM-INF:BANDWIDTH=9000000,RESOLUTION=1920x1080,AUDIO="a",SUBTITLES="s"\nhigh\n'
    '#EXT-X-STREAM-INF:BANDWIDTH=3000000,RESOLUTION=1280x720,AUDIO="a",SUBTITLES="s"\nlow\n';

void main() {
  test(
    'desktop relay applies quality and preserves subtitle routing end to end',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final desktop = isDesktop;
      isDesktop = true;
      addTearDown(() async {
        isDesktop = desktop;
        await server.close(force: true);
      });
      server.listen((request) async {
        request.response.write(switch (request.uri.path) {
          '/master' => master,
          '/subtitles' => '#EXTM3U\n#EXTINF:20,\ncue\n',
          '/cue' => 'WEBVTT\n\n  \n\n00:00:01.000 --> 00:00:02.000\nHello.\n',
          _ => '',
        });
        await request.response.close();
      });
      final root = await HlsProxy.url(
        'http://127.0.0.1:${server.port}/master',
        {},
      );
      expect(await HlsProxy.configureQuality(root, 720), [1080, 720]);
      final capped = await fetch(root);
      expect(playlistHeights(capped), [720]);
      expect(capped, contains('TYPE=AUDIO'));
      final subLine = capped
          .split('\n')
          .firstWhere((l) => l.contains('TYPE=SUBTITLES'));
      final subUrl = RegExp(r'URI="([^"]+)"').firstMatch(subLine)![1]!;
      final subPlaylist = await fetch(subUrl);
      final cueUrl = subPlaylist
          .split('\n')
          .firstWhere((l) => l.startsWith('http'));
      expect(Uri.parse(cueUrl).path, endsWith('.vtt'));
      expect(await fetch(cueUrl), isNot(contains('\n  \n')));
      await HlsProxy.configureQuality(root, 0);
      expect(playlistHeights(await fetch(root)), [1080]);
      expect(await HlsProxy.configureQuality('/local/video.mp4', 720), isEmpty);
    },
  );
  test('normalizes padded WebVTT separators without changing cues', () {
    const input =
        'WEBVTT\n\nNOTE SegmentIndex\nNOTE metadata\n\n   \n\n1\n00:00:14.514 --> 00:00:15.932\nHello.\n';
    final normalized = normalizeWebVtt(input);
    expect(normalized, isNot(contains('\n   \n')));
    expect(parseCues(normalized, 'vtt'), parseCues(input, 'vtt'));
    expect(
      normalizeWebVtt('WEBVTT\r\n \t\r\nHello world'),
      'WEBVTT\r\n\nHello world',
    );
  });
  test(
    'reports every selectable height and preserves audio at a quality cap',
    () {
      expect(playlistHeights(master), [1080, 720]);
      final capped = oneVariant(master, maxHeight: 720);
      expect(capped, contains('\nlow\n'));
      expect(capped, isNot(contains('\nhigh\n')));
      expect(capped, contains('TYPE=AUDIO'));
      expect(capped, contains('TYPE=SUBTITLES'));
      expect(oneVariant(master), contains('\nhigh\n'));
      expect(oneVariant(master, maxHeight: 480), contains('\nlow\n'));
      expect(playlistHeights('#EXTM3U\n#EXTINF:5,\nsegment.ts'), isEmpty);
    },
  );
  test('subtitle media segments retain vtt extension', () {
    expect(
      rewritePlaylist(
        '#EXTM3U\n#EXTINF:5,\nopaque-id\n',
        Uri.parse('https://cdn.test/subs'),
        (url, ext) => '$url.$ext',
        segmentExt: 'vtt',
      ),
      contains('https://cdn.test/opaque-id.vtt'),
    );
  });
  test(
    'subtitle renditions keep WebVTT segment extensions through the relay',
    () {
      final rewritten = rewritePlaylist(
        master,
        Uri.parse('https://cdn.test/master'),
        (url, ext) => '$url.$ext',
      );
      expect(rewritten, contains('URI="https://cdn.test/subtitles.vtt.m3u8"'));
    },
  );

  test(
    'primed master playlist and prefetched variant/segment avoid extra upstream fetches',
    () async {
      final hits = <String, int>{};
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final desktop = isDesktop;
      isDesktop = true;
      addTearDown(() async {
        isDesktop = desktop;
        await server.close(force: true);
      });
      final segBytes = Uint8List.fromList([0x47, 1, 2, 3, 4]);
      server.listen((request) async {
        hits[request.uri.path] = (hits[request.uri.path] ?? 0) + 1;
        switch (request.uri.path) {
          case '/high':
            request.response.write('#EXTM3U\n#EXTINF:6,\nseg0.ts\n');
          case '/seg0.ts':
            request.response.add(segBytes);
          default:
            request.response.statusCode = HttpStatus.notFound;
        }
        await request.response.close();
      });
      final upstream = 'http://127.0.0.1:${server.port}/master';
      HlsProxy.primeMaster(upstream, Uint8List.fromList(utf8.encode(master)));
      final root = await HlsProxy.url(upstream, {});
      expect(await HlsProxy.configureQuality(root, 0), [1080, 720]);
      // Master was served from primed cache: zero upstream hits for /master.
      expect(hits['/master'], isNull);
      final masterBody = await fetch(root);
      final variantUrl = masterBody
          .split('\n')
          .firstWhere((l) => l.startsWith('http'));
      final variantBody = await fetch(variantUrl);
      // Variant was prefetched during configureQuality and served once.
      expect(hits['/high'], 1);
      final segUrl = variantBody
          .split('\n')
          .firstWhere((l) => l.startsWith('http'));
      expect(await fetchBytes(segUrl), segBytes);
      expect(hits['/seg0.ts'], 1);
    },
  );

  test('stripStart yields standard MPEG-TS immediately without 64 KB buffering', () async {
    final controller = StreamController<List<int>>();
    final firstChunk = Completer<List<int>>();
    final sub = stripStart(controller.stream).listen((chunk) {
      if (!firstChunk.isCompleted) firstChunk.complete(chunk);
    });
    addTearDown(() async {
      await controller.close();
      await sub.cancel();
    });
    // Send just 4 bytes starting with MPEG-TS sync byte 0x47 (well under 64 KB).
    controller.add([0x47, 0x40, 0x00, 0x10]);
    expect(
      await firstChunk.future.timeout(const Duration(seconds: 1)),
      [0x47, 0x40, 0x00, 0x10],
    );
  });

  test('HlsProxy retries transient connection drops during a Wi-Fi roam', () async {
    var attempts = 0;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      attempts++;
      if (attempts == 1) {
        // Simulate a dropped connection mid-roam before headers are sent.
        await request.response
            .detachSocket(writeHeaders: false)
            .then((s) => s.destroy());
        return;
      }
      request.response.add([0x47, 1, 2, 3]);
      await request.response.close();
    });
    final proxyUrl = await HlsProxy.url(
      'http://127.0.0.1:${server.port}/seg0.ts',
      {},
      ext: 'ts',
    );
    expect(await fetchBytes(proxyUrl), [0x47, 1, 2, 3]);
    expect(attempts, 2);
  });

  test('HlsProxy sends explicit Content-Length for playlists and subtitles', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      if (request.uri.path == '/index.m3u8') {
        request.response.write(
          '#EXTM3U\n#EXT-X-VERSION:3\n#EXTINF:2.0,\nseg0.ts\n#EXT-X-ENDLIST\n',
        );
      } else if (request.uri.path == '/en.vtt') {
        request.response.write('WEBVTT\n\n00:00:00.000 --> 00:00:02.000\nHello\n');
      }
      await request.response.close();
    });
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    for (final (path, ext) in [('/index.m3u8', 'm3u8'), ('/en.vtt', 'vtt')]) {
      final proxyUrl = await HlsProxy.url(
        'http://127.0.0.1:${server.port}$path',
        {},
        ext: ext,
      );
      final req = await client.getUrl(Uri.parse(proxyUrl));
      final res = await req.close();
      final bytes = await res.fold<List<int>>([], (a, b) => a..addAll(b));
      expect(res.statusCode, HttpStatus.ok);
      expect(res.headers.contentLength, bytes.length);
      expect(res.headers.chunkedTransferEncoding, isFalse);
    }
  });
}
