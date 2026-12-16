import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:aniview/torrent.dart';
import 'package:aniview/torrent_engine.dart';
import 'package:flutter_test/flutter_test.dart';

/// Builds a synthetic multi-file torrent (two episodes) with valid SHA-1 piece hashes.
({
  Uint8List ep1,
  Uint8List ep2,
  Uint8List infoBytes,
  Uint8List torrentBytes,
  Uint8List infoHash,
  String infoHashHex,
  int pieceLength,
})
_makeBatchTorrent({int pieceLength = 32768}) {
  final ep1 = Uint8List.fromList([
    for (var i = 0; i < 40000; i++) (i * 31 + 7) & 0xff,
  ]);
  final ep2 = Uint8List.fromList([
    for (var i = 0; i < 35000; i++) (i * 17 + 3) & 0xff,
  ]);
  final combined = Uint8List.fromList([...ep1, ...ep2]);
  final pieces = BytesBuilder(copy: false);
  for (var offset = 0; offset < combined.length; offset += pieceLength) {
    final end = (offset + pieceLength).clamp(0, combined.length);
    pieces.add(sha1Bytes(Uint8List.sublistView(combined, offset, end)));
  }
  final infoMap = <String, Object>{
    'name': 'Frieren Batch',
    'piece length': pieceLength,
    'pieces': pieces.takeBytes(),
    'files': [
      {
        'length': ep1.length,
        'path': ['Frieren - 01.mkv'],
      },
      {
        'length': ep2.length,
        'path': ['Frieren - 02.mkv'],
      },
    ],
  };
  final infoBytes = bencodeEncode(infoMap);
  final infoHash = sha1Bytes(infoBytes);
  final torrentBytes = bencodeEncode({
    'announce': 'http://tracker.example/announce',
    'announce-list': [
      ['http://tracker.example/announce'],
      ['udp://tracker.example:1337/announce'],
    ],
    'info': infoMap,
  });
  return (
    ep1: ep1,
    ep2: ep2,
    infoBytes: infoBytes,
    torrentBytes: torrentBytes,
    infoHash: infoHash,
    infoHashHex: bytesToHex(infoHash),
    pieceLength: pieceLength,
  );
}

/// Minimal local BitTorrent seeder peer speaking BEP-3 + BEP-10 + BEP-9 (`ut_metadata`).
Future<({ServerSocket server, int port})> _startFakeSeeder({
  required Uint8List infoHash,
  required Uint8List infoBytes,
  required Uint8List payload,
  required int pieceLength,
}) async {
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final pieceCount = (payload.length + pieceLength - 1) ~/ pieceLength;
  final bitfield = Uint8List((pieceCount + 7) ~/ 8);
  for (var i = 0; i < pieceCount; i++) {
    bitfield[i >> 3] |= 0x80 >> (i & 7);
  }

  server.listen((socket) {
    final rx = BytesBuilder(copy: false);
    var hsDone = false;
    int? clientUtMetadataId;

    void sendMsg(int id, [Uint8List? body]) {
      final len = 1 + (body?.length ?? 0);
      final msg = Uint8List(4 + len);
      ByteData.sublistView(msg).setUint32(0, len);
      msg[4] = id;
      if (body != null) msg.setRange(5, 5 + body.length, body);
      socket.add(msg);
    }

    socket.listen(
      (chunk) {
        rx.add(chunk);
        final data = rx.takeBytes();
        var off = 0;
        if (!hsDone) {
          if (data.length < 68) {
            rx.add(data);
            return;
          }
          hsDone = true;
          off = 68;
          // Reply with BEP-3 + BEP-10 handshake
          final reply = Uint8List(68);
          reply[0] = 19;
          reply.setRange(1, 20, ascii.encode('BitTorrent protocol'));
          reply[25] = 0x10;
          reply.setRange(28, 48, infoHash);
          reply.setRange(48, 68, ascii.encode('-SE0001-123456789012'));
          socket.add(reply);

          // Send BEP-10 extended handshake advertising ut_metadata + metadata_size
          final extBody = bencodeEncode({
            'm': {'ut_metadata': 3},
            'metadata_size': infoBytes.length,
          });
          sendMsg(
            20,
            Uint8List(1 + extBody.length)
              ..[0] = 0
              ..setRange(1, 1 + extBody.length, extBody),
          );
          // Send BITFIELD and UNCHOKE
          sendMsg(5, bitfield);
          sendMsg(1);
        }

        while (off + 4 <= data.length) {
          final len = ByteData.sublistView(data, off, off + 4).getUint32(0);
          if (off + 4 + len > data.length) break;
          if (len > 0) {
            final msgId = data[off + 4];
            final body = Uint8List.sublistView(data, off + 5, off + 4 + len);
            if (msgId == 6 && body.length == 12) {
              // REQUEST
              final view = ByteData.sublistView(body);
              final index = view.getUint32(0);
              final begin = view.getUint32(4);
              final length = view.getUint32(8);
              final globalStart = index * pieceLength + begin;
              final block = Uint8List.sublistView(
                payload,
                globalStart,
                globalStart + length,
              );
              final resp = Uint8List(8 + length);
              ByteData.sublistView(resp)
                ..setUint32(0, index)
                ..setUint32(4, begin);
              resp.setRange(8, 8 + length, block);
              sendMsg(7, resp);
            } else if (msgId == 20 && body.isNotEmpty) {
              final extId = body[0];
              final extPayload = Uint8List.sublistView(body, 1);
              if (extId == 0) {
                final dict = bencodeDecode(extPayload) as Map<String, dynamic>;
                clientUtMetadataId =
                    (dict['m'] as Map<String, dynamic>?)?['ut_metadata']
                        as int?;
              } else if (extId == 3 && clientUtMetadataId != null) {
                final req = bencodeDecode(extPayload) as Map<String, dynamic>;
                if (req['msg_type'] == 0) {
                  final piece = req['piece'] as int;
                  final start = piece * 16384;
                  final end = (start + 16384).clamp(0, infoBytes.length);
                  final header = bencodeEncode({
                    'msg_type': 1,
                    'piece': piece,
                    'total_size': infoBytes.length,
                  });
                  final slice = Uint8List.sublistView(infoBytes, start, end);
                  final resp = Uint8List(1 + header.length + slice.length)
                    ..[0] = clientUtMetadataId!
                    ..setRange(1, 1 + header.length, header)
                    ..setRange(
                      1 + header.length,
                      1 + header.length + slice.length,
                      slice,
                    );
                  sendMsg(20, resp);
                }
              }
            }
          }
          off += 4 + len;
        }
        if (off < data.length) {
          rx.add(Uint8List.sublistView(data, off));
        }
      },
      onError: (_) {},
      onDone: () => socket.destroy(),
    );
  });

  return (server: server, port: server.port);
}

void main() {
  test('bencode round-trips ints, bytes, lists, and sorted dicts', () {
    final original = {
      'z': 42,
      'a': Uint8List.fromList([0, 1, 255]),
      'list': [1, -7, 'hello'],
    };
    final encoded = bencodeEncode(original);
    final decoded = bencodeDecode(encoded) as Map<String, dynamic>;
    expect(decoded['z'], 42);
    expect(decoded['a'], Uint8List.fromList([0, 1, 255]));
    expect((decoded['list'] as List)[0], 1);
    expect((decoded['list'] as List)[1], -7);
    expect(utf8.decode((decoded['list'] as List)[2] as Uint8List), 'hello');
  });

  test('TorrentMeta parses multi-file .torrent and validates infoHash', () {
    final batch = _makeBatchTorrent();
    final meta = TorrentMeta.fromTorrentBytes(batch.torrentBytes);
    expect(meta.infoHashHex, batch.infoHashHex);
    expect(meta.files.map((f) => f.name), [
      'Frieren - 01.mkv',
      'Frieren - 02.mkv',
    ]);
    expect(meta.files[0].offset, 0);
    expect(meta.files[0].length, batch.ep1.length);
    expect(meta.files[1].offset, batch.ep1.length);
    expect(meta.files[1].length, batch.ep2.length);
    expect(meta.trackers, contains('http://tracker.example/announce'));
    expect(meta.trackers, contains('udp://tracker.example:1337/announce'));

    expect(
      () => TorrentMeta.fromInfoBytes(
        batch.infoBytes,
        expectedHash: Uint8List(20),
      ),
      throwsFormatException,
    );
  });

  test('parseCompactPeersV4 and V6 decode endpoints and skip zero ports', () {
    final v4 = Uint8List.fromList([
      127, 0, 0, 1, 0x1a, 0xe1, // 127.0.0.1:6881
      10, 0, 0, 2, 0x00, 0x00, // port 0 -> skipped
    ]);
    expect(parseCompactPeersV4(v4), [const PeerEndpoint('127.0.0.1', 6881)]);

    final v6 = Uint8List(18)
      ..[15] = 1
      ..[16] = 0x1a
      ..[17] = 0xe1;
    expect(parseCompactPeersV6(v6), [const PeerEndpoint('::1', 6881)]);
  });

  test(
    'BuiltInTorrentEngine fetches BEP-9 metadata, verifies SHA-1 pieces, serves HTTP Range, and switches batch episodes',
    () async {
      final batch = _makeBatchTorrent();
      final combined = Uint8List.fromList([...batch.ep1, ...batch.ep2]);
      final seeder = await _startFakeSeeder(
        infoHash: batch.infoHash,
        infoBytes: batch.infoBytes,
        payload: combined,
        pieceLength: batch.pieceLength,
      );
      final tempDir = await Directory.systemTemp.createTemp('aniview_p2p_test');
      addTearDown(() async {
        await BuiltInTorrentEngine.instance.reset();
        await seeder.server.close();
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });

      // Stream episode 1 via magnet-only (no initialMeta -> exercises BEP-10/BEP-9 ut_metadata!)
      final url1 = await BuiltInTorrentEngine.instance.stream(
        infoHashHex: batch.infoHashHex,
        trackers: const [],
        seedPeers: [PeerEndpoint('127.0.0.1', seeder.port)],
        storageDirOverride: tempDir,
        pickFileIndex: (names) =>
            pickFile(names, (n) => episodesIn(n).from == 1),
      );

      final client = HttpClient();
      addTearDown(client.close);

      // 1. HEAD request reports full length and Accept-Ranges
      final headReq = await client.headUrl(Uri.parse(url1));
      final headRes = await headReq.close();
      await headRes.drain<void>();
      expect(headRes.statusCode, HttpStatus.ok);
      expect(headRes.headers.value(HttpHeaders.acceptRangesHeader), 'bytes');
      expect(headRes.contentLength, batch.ep1.length);

      // 2. Range request for the tail (simulating MKV Cues / MP4 moov probe)
      final tailStart = batch.ep1.length - 256;
      final tailReq = await client.getUrl(Uri.parse(url1))
        ..headers.set(HttpHeaders.rangeHeader, 'bytes=$tailStart-');
      final tailRes = await tailReq.close();
      final tailBytes = await tailRes.fold<List<int>>(
        <int>[],
        (a, b) => a..addAll(b),
      );
      expect(tailRes.statusCode, HttpStatus.partialContent);
      expect(tailBytes, batch.ep1.sublist(tailStart));

      // 3. Full GET of episode 1 verifies SHA-1 piece reassembly
      final fullReq = await client.getUrl(Uri.parse(url1));
      final fullRes = await fullReq.close();
      final fullBytes = await fullRes.fold<List<int>>(
        <int>[],
        (a, b) => a..addAll(b),
      );
      expect(fullRes.statusCode, HttpStatus.ok);
      expect(fullBytes, batch.ep1);

      // 4. Switch to episode 2 in the same batch: reuses warm swarm without re-fetching metadata
      final url2 = await BuiltInTorrentEngine.instance.stream(
        infoHashHex: batch.infoHashHex,
        trackers: const [],
        storageDirOverride: tempDir,
        pickFileIndex: (names) =>
            pickFile(names, (n) => episodesIn(n).from == 2),
      );
      final ep2Req = await client.getUrl(Uri.parse(url2));
      final ep2Res = await ep2Req.close();
      final ep2Bytes = await ep2Res.fold<List<int>>(
        <int>[],
        (a, b) => a..addAll(b),
      );
      expect(ep2Res.statusCode, HttpStatus.ok);
      expect(ep2Bytes, batch.ep2);
    },
  );

  test('PeerEngine is available on all platforms when builtInEnabled is true', () {
    final prev = PeerEngine.builtInEnabled;
    addTearDown(() => PeerEngine.builtInEnabled = prev);
    PeerEngine.builtInEnabled = true;
    expect(PeerEngine.available, isTrue);
  });
}
