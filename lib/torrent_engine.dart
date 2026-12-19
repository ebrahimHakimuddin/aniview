import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:pointycastle/digests/sha1.dart';

import 'net.dart';

// ---------------------------------------------------------------------------
// Bencode codec
// ---------------------------------------------------------------------------

/// Decodes a bencoded byte buffer starting at [offset], returning `(value, nextOffset)`.
/// Byte strings remain [Uint8List] so binary fields (hashes, compact peers, pieces) are lossless.
(dynamic, int) bencodeDecodeAt(Uint8List data, [int offset = 0]) {
  if (offset >= data.length) {
    throw const FormatException('Unexpected end of bencode');
  }
  final byte = data[offset];
  if (byte == 0x69) {
    // 'i' -> integer
    final end = data.indexOf(0x65, offset + 1); // 'e'
    if (end == -1) throw const FormatException('Unterminated bencode int');
    final value = int.parse(ascii.decode(data.sublist(offset + 1, end)));
    return (value, end + 1);
  }
  if (byte == 0x6c) {
    // 'l' -> list
    final list = <dynamic>[];
    var i = offset + 1;
    while (i < data.length && data[i] != 0x65) {
      final (item, next) = bencodeDecodeAt(data, i);
      list.add(item);
      i = next;
    }
    if (i >= data.length) {
      throw const FormatException('Unterminated bencode list');
    }
    return (list, i + 1);
  }
  if (byte == 0x64) {
    // 'd' -> dict
    final map = <String, dynamic>{};
    var i = offset + 1;
    while (i < data.length && data[i] != 0x65) {
      final (rawKey, afterKey) = bencodeDecodeAt(data, i);
      if (rawKey is! Uint8List) {
        throw const FormatException('Bencode dict key must be bytes');
      }
      final key = utf8.decode(rawKey, allowMalformed: true);
      final (value, afterVal) = bencodeDecodeAt(data, afterKey);
      map[key] = value;
      i = afterVal;
    }
    if (i >= data.length) {
      throw const FormatException('Unterminated bencode dict');
    }
    return (map, i + 1);
  }
  if (byte >= 0x30 && byte <= 0x39) {
    // '<len>:<bytes>'
    final colon = data.indexOf(0x3a, offset); // ':'
    if (colon == -1) throw const FormatException('Missing bencode colon');
    final length = int.parse(ascii.decode(data.sublist(offset, colon)));
    final start = colon + 1;
    final end = start + length;
    if (length < 0 || end > data.length) {
      throw const FormatException('Bencode string out of bounds');
    }
    return (Uint8List.sublistView(data, start, end), end);
  }
  throw FormatException('Unexpected bencode byte 0x${byte.toRadixString(16)}');
}

dynamic bencodeDecode(Uint8List data) => bencodeDecodeAt(data).$1;

/// Encodes [value] ([int], [String], [Uint8List], [List], or [Map<String, dynamic>]) into bencode bytes.
Uint8List bencodeEncode(Object value) {
  final out = BytesBuilder(copy: false);
  void write(Object v) {
    switch (v) {
      case int n:
        out.add(ascii.encode('i${n}e'));
      case Uint8List bytes:
        out
          ..add(ascii.encode('${bytes.length}:'))
          ..add(bytes);
      case String s:
        final bytes = utf8.encode(s);
        out
          ..add(ascii.encode('${bytes.length}:'))
          ..add(bytes);
      case List list:
        out.addByte(0x6c); // 'l'
        for (final item in list) {
          write(item as Object);
        }
        out.addByte(0x65); // 'e'
      case Map map:
        out.addByte(0x64); // 'd'
        final keys = map.keys.map((k) => '$k').toList()
          ..sort((a, b) {
            final ab = utf8.encode(a), bb = utf8.encode(b);
            final len = min(ab.length, bb.length);
            for (var i = 0; i < len; i++) {
              if (ab[i] != bb[i]) return ab[i] - bb[i];
            }
            return ab.length - bb.length;
          });
        for (final k in keys) {
          write(k);
          write(map[k] as Object);
        }
        out.addByte(0x65); // 'e'
      default:
        throw ArgumentError('Unsupported bencode value: ${v.runtimeType}');
    }
  }

  write(value);
  return out.takeBytes();
}

/// Decodes a `.torrent` file and also returns the exact raw byte slice of its `info` dictionary.
({Map<String, dynamic> dict, Uint8List infoBytes}) _decodeTorrentWithInfo(
  Uint8List data,
) {
  if (data.isEmpty || data[0] != 0x64) {
    throw const FormatException('Torrent file must be a bencode dict');
  }
  final map = <String, dynamic>{};
  Uint8List? infoBytes;
  var i = 1;
  while (i < data.length && data[i] != 0x65) {
    final (rawKey, afterKey) = bencodeDecodeAt(data, i);
    if (rawKey is! Uint8List) {
      throw const FormatException('Torrent dict key must be bytes');
    }
    final key = utf8.decode(rawKey, allowMalformed: true);
    final (value, afterVal) = bencodeDecodeAt(data, afterKey);
    if (key == 'info') {
      infoBytes = Uint8List.sublistView(data, afterKey, afterVal);
    }
    map[key] = value;
    i = afterVal;
  }
  if (infoBytes == null) {
    throw const FormatException('Torrent file missing info dictionary');
  }
  return (dict: map, infoBytes: infoBytes);
}

Uint8List sha1Bytes(Uint8List data) => SHA1Digest().process(data);

String bytesToHex(Uint8List bytes) => [
  for (final b in bytes) b.toRadixString(16).padLeft(2, '0'),
].join();

Uint8List hexToBytes(String hex) {
  final clean = hex.trim();
  if (clean.length != 40) {
    throw FormatException('Expected 40-char SHA-1 hex, got ${clean.length}');
  }
  final out = Uint8List(20);
  for (var i = 0; i < 20; i++) {
    out[i] = int.parse(clean.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

bool _bytesEqual(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

// ---------------------------------------------------------------------------
// Torrent metadata model
// ---------------------------------------------------------------------------

class TorrentFileEntry {
  const TorrentFileEntry({
    required this.index,
    required this.name,
    required this.path,
    required this.offset,
    required this.length,
  });

  final int index;

  /// Base file name (e.g. `Show - 01.mkv`).
  final String name;

  /// Relative path inside the torrent (e.g. `Batch/Show - 01.mkv`).
  final String path;

  /// Byte offset in the concatenated torrent byte space.
  final int offset;
  final int length;
}

class TorrentMeta {
  TorrentMeta({
    required this.infoHash,
    required this.name,
    required this.pieceLength,
    required this.pieces,
    required this.files,
    required this.totalLength,
    this.trackers = const [],
  });

  final Uint8List infoHash;
  final String name;
  final int pieceLength;

  /// Concatenated 20-byte SHA-1 hashes, one per piece.
  final Uint8List pieces;
  final List<TorrentFileEntry> files;
  final int totalLength;
  final List<String> trackers;

  String get infoHashHex => bytesToHex(infoHash);
  int get pieceCount => pieces.length ~/ 20;

  int lengthOfPiece(int index) {
    final remaining = totalLength - index * pieceLength;
    return remaining < pieceLength ? remaining : pieceLength;
  }

  Uint8List hashOfPiece(int index) =>
      Uint8List.sublistView(pieces, index * 20, (index + 1) * 20);

  /// Parses a complete `.torrent` file.
  factory TorrentMeta.fromTorrentBytes(Uint8List data) {
    final (:dict, :infoBytes) = _decodeTorrentWithInfo(data);
    final trackers = <String>{};
    if (dict['announce'] case Uint8List raw) {
      final url = utf8.decode(raw, allowMalformed: true).trim();
      if (url.isNotEmpty) trackers.add(url);
    }
    if (dict['announce-list'] case List tiers) {
      for (final tier in tiers) {
        if (tier is List) {
          for (final entry in tier) {
            if (entry is Uint8List) {
              final url = utf8.decode(entry, allowMalformed: true).trim();
              if (url.isNotEmpty) trackers.add(url);
            }
          }
        }
      }
    }
    return TorrentMeta.fromInfoBytes(
      infoBytes,
      expectedHash: sha1Bytes(infoBytes),
      trackers: trackers.toList(),
    );
  }

  /// Parses a raw bencoded `info` dictionary (from a `.torrent` file or BEP-9 `ut_metadata`).
  factory TorrentMeta.fromInfoBytes(
    Uint8List infoBytes, {
    Uint8List? expectedHash,
    List<String> trackers = const [],
  }) {
    final actualHash = sha1Bytes(infoBytes);
    if (expectedHash != null && !_bytesEqual(actualHash, expectedHash)) {
      throw const FormatException('Torrent info hash mismatch');
    }
    final info = bencodeDecode(infoBytes);
    if (info is! Map<String, dynamic>) {
      throw const FormatException('Torrent info must be a dict');
    }
    final name = info['name'] is Uint8List
        ? utf8.decode(info['name'] as Uint8List, allowMalformed: true)
        : 'torrent';
    final pieceLength = info['piece length'] as int;
    final pieces = info['pieces'] as Uint8List;
    if (pieceLength <= 0 || pieces.length % 20 != 0) {
      throw const FormatException('Invalid piece metadata');
    }

    final files = <TorrentFileEntry>[];
    var offset = 0;
    if (info['files'] case List rawFiles) {
      for (final (i, entry) in rawFiles.indexed) {
        final map = entry as Map<String, dynamic>;
        final length = map['length'] as int;
        final parts = [
          for (final seg in map['path'] as List)
            utf8.decode(seg as Uint8List, allowMalformed: true),
        ];
        files.add(
          TorrentFileEntry(
            index: i,
            name: parts.isEmpty ? 'file_$i' : parts.last,
            path: parts.join('/'),
            offset: offset,
            length: length,
          ),
        );
        offset += length;
      }
    } else {
      final length = info['length'] as int;
      files.add(
        TorrentFileEntry(
          index: 0,
          name: name,
          path: name,
          offset: 0,
          length: length,
        ),
      );
      offset = length;
    }

    return TorrentMeta(
      infoHash: actualHash,
      name: name,
      pieceLength: pieceLength,
      pieces: pieces,
      files: files,
      totalLength: offset,
      trackers: trackers,
    );
  }
}

// ---------------------------------------------------------------------------
// Peer discovery (HTTP trackers, UDP trackers, DHT get_peers, compact parsers)
// ---------------------------------------------------------------------------

class PeerEndpoint {
  const PeerEndpoint(this.host, this.port);
  final String host;
  final int port;

  @override
  bool operator ==(Object other) =>
      other is PeerEndpoint && other.host == host && other.port == port;

  @override
  int get hashCode => Object.hash(host, port);

  @override
  String toString() => '$host:$port';
}

/// Parses BEP-23 compact IPv4 peers (6 bytes each: 4-byte IP + 2-byte big-endian port).
List<PeerEndpoint> parseCompactPeersV4(Uint8List bytes) {
  final out = <PeerEndpoint>[];
  for (var i = 0; i + 6 <= bytes.length; i += 6) {
    final port = (bytes[i + 4] << 8) | bytes[i + 5];
    if (port == 0) continue;
    final ip = '${bytes[i]}.${bytes[i + 1]}.${bytes[i + 2]}.${bytes[i + 3]}';
    if (bytes[i] == 0) continue;
    out.add(PeerEndpoint(ip, port));
  }
  return out;
}

/// Parses BEP-7 compact IPv6 peers (18 bytes each: 16-byte IPv6 + 2-byte big-endian port).
List<PeerEndpoint> parseCompactPeersV6(Uint8List bytes) {
  final out = <PeerEndpoint>[];
  for (var i = 0; i + 18 <= bytes.length; i += 18) {
    final port = (bytes[i + 16] << 8) | bytes[i + 17];
    if (port == 0) continue;
    final addr = InternetAddress.fromRawAddress(
      Uint8List.sublistView(bytes, i, i + 16),
      type: InternetAddressType.IPv6,
    );
    out.add(PeerEndpoint(addr.address, port));
  }
  return out;
}

String _percentEncodeBytes(Uint8List bytes) {
  final sb = StringBuffer();
  for (final b in bytes) {
    sb
      ..write('%')
      ..write(b.toRadixString(16).padLeft(2, '0').toUpperCase());
  }
  return sb.toString();
}

/// Announces to an HTTP/HTTPS tracker (BEP-3).
Future<List<PeerEndpoint>> announceHttpTracker(
  String trackerUrl,
  Uint8List infoHash,
  Uint8List peerId, {
  int left = 1 << 30,
  Duration timeout = const Duration(seconds: 6),
}) async {
  final sep = trackerUrl.contains('?') ? '&' : '?';
  final url =
      '$trackerUrl${sep}info_hash=${_percentEncodeBytes(infoHash)}'
      '&peer_id=${_percentEncodeBytes(peerId)}'
      '&port=6881&uploaded=0&downloaded=0&left=$left&compact=1&numwant=80&event=started';
  final response = await apiClient
      .get(Uri.parse(url), headers: const {'User-Agent': 'AniView/1.0'})
      .timeout(timeout);
  if (response.statusCode != 200 || response.bodyBytes.isEmpty) {
    return const [];
  }
  final decoded = bencodeDecode(response.bodyBytes);
  if (decoded is! Map<String, dynamic>) return const [];
  final peers = <PeerEndpoint>[];
  switch (decoded['peers']) {
    case Uint8List compact:
      peers.addAll(parseCompactPeersV4(compact));
    case List list:
      for (final item in list) {
        if (item is Map<String, dynamic>) {
          final ipRaw = item['ip'];
          final port = item['port'];
          if (ipRaw is Uint8List && port is int && port > 0) {
            peers.add(
              PeerEndpoint(utf8.decode(ipRaw, allowMalformed: true), port),
            );
          }
        }
      }
  }
  if (decoded['peers6'] case Uint8List compact6) {
    peers.addAll(parseCompactPeersV6(compact6));
  }
  return peers;
}

/// Announces to a UDP tracker (BEP-15).
Future<List<PeerEndpoint>> announceUdpTracker(
  String trackerUrl,
  Uint8List infoHash,
  Uint8List peerId, {
  int left = 1 << 30,
  Duration timeout = const Duration(seconds: 5),
}) async {
  final uri = Uri.parse(trackerUrl);
  final port = uri.hasPort ? uri.port : 80;
  final addresses = await InternetAddress.lookup(
    uri.host,
    type: InternetAddressType.IPv4,
  ).timeout(timeout);
  if (addresses.isEmpty) return const [];
  final target = addresses.first;

  final socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
  Completer<Uint8List?>? pending;
  final sub = socket.listen((event) {
    if (event == RawSocketEvent.read) {
      final d = socket.receive();
      if (d != null && pending != null && !pending!.isCompleted) {
        pending!.complete(d.data);
      }
    }
  });
  try {
    final rng = Random.secure();
    final connectTx = rng.nextInt(0x7fffffff);
    final connectReq = ByteData(16)
      ..setUint32(0, 0x00000417)
      ..setUint32(4, 0x27101980)
      ..setUint32(8, 0) // connect
      ..setUint32(12, connectTx);

    Future<Uint8List?> sendAndWait(Uint8List packet) {
      final completer = pending = Completer<Uint8List?>();
      socket.send(packet, target, port);
      return completer.future.timeout(timeout, onTimeout: () => null);
    }

    final connResp = await sendAndWait(connectReq.buffer.asUint8List());
    if (connResp == null || connResp.length < 16) return const [];
    final connView = ByteData.sublistView(connResp);
    if (connView.getUint32(0) != 0 || connView.getUint32(4) != connectTx) {
      return const [];
    }
    final connHi = connView.getUint32(8);
    final connLo = connView.getUint32(12);

    final annTx = rng.nextInt(0x7fffffff);
    final annReq = ByteData(98)
      ..setUint32(0, connHi)
      ..setUint32(4, connLo)
      ..setUint32(8, 1) // announce
      ..setUint32(12, annTx)
      ..setUint64(56, 0) // downloaded
      ..setUint64(64, left) // left
      ..setUint64(72, 0) // uploaded
      ..setUint32(80, 2) // started
      ..setUint32(84, 0) // ip
      ..setUint32(88, rng.nextInt(0x7fffffff)) // key
      ..setInt32(92, 80) // num_want
      ..setUint16(96, 6881);
    final annBytes = annReq.buffer.asUint8List()
      ..setRange(16, 36, infoHash)
      ..setRange(36, 56, peerId);

    final annResp = await sendAndWait(annBytes);
    if (annResp == null || annResp.length < 20) return const [];
    final annView = ByteData.sublistView(annResp);
    if (annView.getUint32(0) != 1 || annView.getUint32(4) != annTx) {
      return const [];
    }
    return parseCompactPeersV4(Uint8List.sublistView(annResp, 20));
  } finally {
    await sub.cancel();
    socket.close();
  }
}

/// Lightweight BEP-5 DHT `get_peers` discovery against public bootstrap routers.
Future<void> discoverDhtPeers(
  Uint8List infoHash, {
  required void Function(PeerEndpoint peer) onPeer,
  required bool Function() isCancelled,
  Duration duration = const Duration(seconds: 4),
}) async {
  const routers = [
    ('router.bittorrent.com', 6881),
    ('dht.transmissionbt.com', 6881),
    ('router.utorrent.com', 6881),
  ];
  RawDatagramSocket? socket;
  try {
    socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    final rng = Random.secure();
    final nodeId = Uint8List.fromList([
      for (var i = 0; i < 20; i++) rng.nextInt(256),
    ]);
    final queried = <String>{};
    var txSeq = 0;

    void queryNode(InternetAddress addr, int port) {
      if (isCancelled() || queried.length > 64) return;
      final key = '${addr.address}:$port';
      if (!queried.add(key)) return;
      final tx = Uint8List.fromList([(txSeq >> 8) & 0xff, txSeq & 0xff]);
      txSeq++;
      final packet = bencodeEncode({
        't': tx,
        'y': 'q',
        'q': 'get_peers',
        'a': {'id': nodeId, 'info_hash': infoHash},
      });
      try {
        socket?.send(packet, addr, port);
      } catch (_) {}
    }

    final sub = socket.listen((event) {
      if (event != RawSocketEvent.read || isCancelled()) return;
      final d = socket?.receive();
      if (d == null) return;
      try {
        final msg = bencodeDecode(d.data);
        if (msg is! Map<String, dynamic>) return;
        final r = msg['r'];
        if (r is! Map<String, dynamic>) return;
        if (r['values'] case List values) {
          for (final v in values) {
            if (v is Uint8List) {
              for (final p in parseCompactPeersV4(v)) {
                onPeer(p);
              }
            }
          }
        }
        if (r['nodes'] case Uint8List nodes) {
          for (var i = 0; i + 26 <= nodes.length; i += 26) {
            final port = (nodes[i + 24] << 8) | nodes[i + 25];
            if (port == 0 || nodes[i + 20] == 0) continue;
            final ip = InternetAddress.fromRawAddress(
              Uint8List.sublistView(nodes, i + 20, i + 24),
              type: InternetAddressType.IPv4,
            );
            queryNode(ip, port);
          }
        }
      } catch (_) {}
    });

    try {
      await Future.wait([
        for (final (host, port) in routers)
          InternetAddress.lookup(host, type: InternetAddressType.IPv4)
              .timeout(const Duration(seconds: 2))
              .then((addrs) {
                if (addrs.isNotEmpty) queryNode(addrs.first, port);
              })
              .catchError((_) {}),
      ]);
      final deadline = DateTime.now().add(duration);
      while (!isCancelled() && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 150));
      }
    } finally {
      await sub.cancel();
    }
  } catch (_) {
  } finally {
    socket?.close();
  }
}

// ---------------------------------------------------------------------------
// BitTorrent wire protocol & streaming swarm
// ---------------------------------------------------------------------------

const _btBlockSize = 16384; // 16 KiB standard BitTorrent block
const _maxPipeline = 16;
const _maxPeers = 24;
const _extUtMetadata = 1;
const _extUtPex = 2;

class _BlockKey {
  const _BlockKey(this.piece, this.offset, this.length);
  final int piece;
  final int offset;
  final int length;

  @override
  bool operator ==(Object other) =>
      other is _BlockKey &&
      other.piece == piece &&
      other.offset == offset &&
      other.length == length;

  @override
  int get hashCode => Object.hash(piece, offset, length);
}

class _InFlightPiece {
  _InFlightPiece(this.index, this.length)
    : buffer = Uint8List(length),
      blockCount = (length + _btBlockSize - 1) ~/ _btBlockSize {
    received = List<bool>.filled(blockCount, false);
    requested = List<int>.filled(blockCount, 0);
  }

  final int index;
  final int length;
  final Uint8List buffer;
  final int blockCount;
  late final List<bool> received;
  late final List<int> requested;
  int receivedCount = 0;

  bool get isComplete => receivedCount == blockCount;

  int blockLength(int blockIndex) {
    final start = blockIndex * _btBlockSize;
    final rem = length - start;
    return rem < _btBlockSize ? rem : _btBlockSize;
  }
}

class _PeerConn {
  _PeerConn(this.endpoint, this._swarm);

  final PeerEndpoint endpoint;
  final _TorrentSwarm _swarm;
  Socket? _socket;
  StreamSubscription<Uint8List>? _sub;
  Timer? _keepAlive;

  bool _closed = false;
  bool _handshakeDone = false;
  bool peerChoking = true;
  bool amInterested = false;
  bool supportsExt = false;
  int? peerUtMetadataId;
  int? peerUtPexId;
  int? peerMetadataSize;

  Uint8List? _bitfield;
  final _have = <int>{};
  final inFlight = <_BlockKey>{};
  final _rx = BytesBuilder(copy: false);
  int _rxNeed = 68;
  DateTime lastActivity = DateTime.now();

  bool get isClosed => _closed;

  bool hasPiece(int index) {
    if (_have.contains(index)) return true;
    final bf = _bitfield;
    if (bf == null) return false;
    final byteIdx = index >> 3;
    if (byteIdx >= bf.length) return false;
    return (bf[byteIdx] & (0x80 >> (index & 7))) != 0;
  }

  Future<void> connect() async {
    try {
      final socket = await Socket.connect(
        endpoint.host,
        endpoint.port,
        timeout: const Duration(seconds: 4),
      );
      if (_closed || _swarm.isDisposed) {
        socket.destroy();
        return;
      }
      socket.setOption(SocketOption.tcpNoDelay, true);
      // Absorb async write-side reset errors on `socket.done` so peer drops never escape to the zone.
      socket.done.catchError((_) {});
      _socket = socket;

      // Send BEP-3 handshake with BEP-10 extension bit set.
      final hs = Uint8List(68);
      hs[0] = 19;
      hs.setRange(1, 20, ascii.encode('BitTorrent protocol'));
      hs[25] = 0x10; // BEP-10 extended messaging
      hs.setRange(28, 48, _swarm.infoHash);
      hs.setRange(48, 68, _swarm.peerId);
      socket.add(hs);

      _keepAlive = Timer.periodic(const Duration(seconds: 75), (_) {
        if (!_closed) _sendRaw(Uint8List(4));
      });

      _sub = socket.listen(_onData, onError: (_) => close(), onDone: close);
    } catch (_) {
      close();
    }
  }

  void _sendRaw(Uint8List bytes) {
    if (_closed || _socket == null) return;
    try {
      _socket!.add(bytes);
    } catch (_) {
      close();
    }
  }

  void _sendMessage(int id, [Uint8List? payload]) {
    final len = 1 + (payload?.length ?? 0);
    final msg = Uint8List(4 + len);
    ByteData.sublistView(msg).setUint32(0, len);
    msg[4] = id;
    if (payload != null) msg.setRange(5, 5 + payload.length, payload);
    _sendRaw(msg);
  }

  void sendInterested() {
    if (amInterested || _closed) return;
    amInterested = true;
    _sendMessage(2);
  }

  void sendRequest(_BlockKey block) {
    if (_closed || peerChoking) return;
    if (inFlight.isEmpty) lastActivity = DateTime.now();
    inFlight.add(block);
    final payload = ByteData(12)
      ..setUint32(0, block.piece)
      ..setUint32(4, block.offset)
      ..setUint32(8, block.length);
    _sendMessage(6, payload.buffer.asUint8List());
  }

  void sendCancel(_BlockKey block) {
    if (!inFlight.remove(block) || _closed) return;
    final payload = ByteData(12)
      ..setUint32(0, block.piece)
      ..setUint32(4, block.offset)
      ..setUint32(8, block.length);
    _sendMessage(8, payload.buffer.asUint8List());
  }

  void _sendExtendedHandshake() {
    final body = bencodeEncode({
      'm': {'ut_metadata': _extUtMetadata, 'ut_pex': _extUtPex},
      'reqq': 64,
      'v': 'AniView 1.0',
    });
    final payload = Uint8List(1 + body.length)
      ..[0] = 0
      ..setRange(1, 1 + body.length, body);
    _sendMessage(20, payload);
  }

  void requestMetadataPiece(int piece) {
    final id = peerUtMetadataId;
    if (id == null || _closed) return;
    final body = bencodeEncode({'msg_type': 0, 'piece': piece});
    final payload = Uint8List(1 + body.length)
      ..[0] = id
      ..setRange(1, 1 + body.length, body);
    _sendMessage(20, payload);
  }

  void _onData(Uint8List chunk) {
    if (_closed) return;
    lastActivity = DateTime.now();
    _rx.add(chunk);
    // Avoid copying/reallocating the receive buffer on every 1.4 KB TCP packet until a full frame is buffered.
    if (_rx.length < _rxNeed) return;
    final data = _rx.takeBytes();
    var offset = 0;

    if (!_handshakeDone) {
      if (data.length < 68) {
        _rx.add(data);
        _rxNeed = 68;
        return;
      }
      if (data[0] != 19 ||
          !_bytesEqual(
            Uint8List.sublistView(data, 28, 48),
            _swarm.infoHash,
          )) {
        close();
        return;
      }
      supportsExt = (data[25] & 0x10) != 0;
      _handshakeDone = true;
      offset = 68;
      if (supportsExt) _sendExtendedHandshake();
      sendInterested();
    }

    var nextNeed = 4;
    while (offset + 4 <= data.length) {
      final len = ByteData.sublistView(data, offset, offset + 4).getUint32(0);
      if (len > 4 * 1024 * 1024) {
        close();
        return;
      }
      if (offset + 4 + len > data.length) {
        nextNeed = 4 + len;
        break;
      }
      if (len > 0) {
        final msgId = data[offset + 4];
        final payload = Uint8List.sublistView(
          data,
          offset + 5,
          offset + 4 + len,
        );
        _handleMessage(msgId, payload);
      }
      offset += 4 + len;
    }
    if (offset < data.length) {
      _rx.add(Uint8List.sublistView(data, offset));
      _rxNeed = (data.length - offset) < 4 ? 4 : nextNeed;
    } else {
      _rxNeed = 4;
    }
  }

  void _handleMessage(int id, Uint8List payload) {
    switch (id) {
      case 0: // choke
        peerChoking = true;
        _swarm.onPeerChoked(this);
      case 1: // unchoke
        peerChoking = false;
        _swarm.scheduleRequests(this);
      case 4: // have
        if (payload.length >= 4) {
          _have.add(ByteData.sublistView(payload).getUint32(0));
          if (!peerChoking) _swarm.scheduleRequests(this);
        }
      case 5: // bitfield
        _bitfield = Uint8List.fromList(payload);
        if (!peerChoking) _swarm.scheduleRequests(this);
      case 7: // piece
        if (payload.length > 8) {
          final view = ByteData.sublistView(payload);
          final index = view.getUint32(0);
          final begin = view.getUint32(4);
          final blockData = Uint8List.sublistView(payload, 8);
          final key = _BlockKey(index, begin, blockData.length);
          inFlight.remove(key);
          _swarm.onBlockReceived(this, index, begin, blockData);
        }
      case 20: // extended (BEP-10)
        if (payload.isEmpty) return;
        final extId = payload[0];
        final body = Uint8List.sublistView(payload, 1);
        _handleExtended(extId, body);
    }
  }

  void _handleExtended(int extId, Uint8List body) {
    try {
      if (extId == 0) {
        final dict = bencodeDecode(body);
        if (dict is! Map<String, dynamic>) return;
        if (dict['m'] case Map<String, dynamic> m) {
          if (m['ut_metadata'] case int id) peerUtMetadataId = id;
          if (m['ut_pex'] case int id) peerUtPexId = id;
        }
        if (dict['metadata_size'] case int size when size > 0) {
          peerMetadataSize = size;
          _swarm.onPeerMetadataReady(this, size);
        }
      } else if (extId == _extUtMetadata) {
        final (header, dataOffset) = bencodeDecodeAt(body);
        if (header is! Map<String, dynamic>) return;
        if (header['msg_type'] == 1 && header['piece'] is int) {
          _swarm.onMetadataPiece(
            header['piece'] as int,
            Uint8List.sublistView(body, dataOffset),
          );
        }
      } else if (extId == _extUtPex) {
        final dict = bencodeDecode(body);
        if (dict is! Map<String, dynamic>) return;
        if (dict['added'] case Uint8List added) {
          for (final peer in parseCompactPeersV4(added)) {
            _swarm.addPeer(peer);
          }
        }
      }
    } catch (_) {}
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _keepAlive?.cancel();
    _sub?.cancel();
    _socket?.destroy();
    _socket = null;
    _swarm.onPeerClosed(this);
  }
}

/// Manages peer connections, metadata exchange, piece scheduling, SHA-1 verification, and disk storage for one torrent.
class _TorrentSwarm {
  _TorrentSwarm({
    required this.infoHash,
    required this.trackers,
    required this.storageDir,
    TorrentMeta? initialMeta,
    List<PeerEndpoint> seedPeers = const [],
  }) : peerId = _randomPeerId(),
       _meta = initialMeta {
    if (initialMeta != null) {
      _initMeta(initialMeta);
      _metaReady.complete(initialMeta);
    }
    for (final peer in seedPeers) {
      addPeer(peer);
    }
  }

  final Uint8List infoHash;
  final List<String> trackers;
  final Directory storageDir;
  final Uint8List peerId;

  TorrentMeta? _meta;
  final _metaReady = Completer<TorrentMeta>();

  // BEP-9 metadata assembly
  int? _metaSize;
  List<Uint8List?>? _metaPieces;
  final _metaRequested = <int>{};

  // Piece state
  late List<bool> _completed;
  final _inFlight = <int, _InFlightPiece>{};
  final _waiters = <int, List<Completer<void>>>{};
  // Hot RAM cache for the most recently verified pieces so sequential playback avoids immediate write-then-read disk stalls.
  static const _maxCachedPieces = 3;
  final _pieceCache = <int, Uint8List>{};

  // Disk-backed sparse file for verified pieces (serialized: dart:io RandomAccessFile forbids concurrent ops)
  RandomAccessFile? _store;
  File? _storeFile;
  Future<void> _storeQueue = Future<void>.value();

  // Streaming priority window
  int _activeFileFirstPiece = 0;
  int _activeFileLastPiece = 0;
  int _urgentPiece = 0;

  // Peers
  final _knownPeers = <PeerEndpoint>{};
  final _triedPeers = <PeerEndpoint>{};
  final _peers = <_PeerConn>{};
  Timer? _maintenance;
  bool _disposed = false;

  bool get isDisposed => _disposed;
  TorrentMeta? get meta => _meta;

  static Uint8List _randomPeerId() {
    final rng = Random.secure();
    const chars = '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ';
    final prefix = ascii.encode('-AV0100-');
    return Uint8List.fromList([
      ...prefix,
      for (var i = 0; i < 12; i++) chars.codeUnitAt(rng.nextInt(chars.length)),
    ]);
  }

  void _initMeta(TorrentMeta meta) {
    _meta = meta;
    _completed = List<bool>.filled(meta.pieceCount, false);
    if (meta.files.isNotEmpty) {
      focusFile(meta.files.first);
    }
  }

  Future<void> _ensureStore() async {
    if (_store != null) return;
    await storageDir.create(recursive: true);
    _storeFile = File('${storageDir.path}/${bytesToHex(infoHash)}.bin');
    _store = await _storeFile!.open(mode: FileMode.write);
  }

  int _emptyTicks = 0;

  void _announceTrackers() {
    for (final tracker in trackers) {
      Future<List<PeerEndpoint>> req;
      if (tracker.startsWith('udp://')) {
        req = announceUdpTracker(tracker, infoHash, peerId);
      } else if (tracker.startsWith('http://') ||
          tracker.startsWith('https://')) {
        req = announceHttpTracker(tracker, infoHash, peerId);
      } else {
        continue;
      }
      req
          .then((peers) {
            for (final p in peers) {
              addPeer(p);
            }
          })
          .catchError((_) {});
    }
  }

  void startDiscovery() {
    if (_disposed) return;
    _announceTrackers();
    // Also run lightweight DHT get_peers in the background.
    discoverDhtPeers(
      infoHash,
      onPeer: addPeer,
      isCancelled: () => _disposed || _peers.length >= _maxPeers,
    ).ignore();

    _maintenance = Timer.periodic(const Duration(seconds: 2), (_) {
      if (_disposed) return;
      final now = DateTime.now();
      // Evict half-open/zombie peers (e.g. after a Wi-Fi AP roam) that stopped responding to in-flight requests.
      for (final peer in _peers.toList()) {
        if (peer.inFlight.isNotEmpty &&
            now.difference(peer.lastActivity) > const Duration(seconds: 8)) {
          peer.close();
        }
      }
      // After a Wi-Fi AP roam drops every peer socket, clear tried peers and re-announce so the swarm recovers.
      if (_peers.isEmpty) {
        _emptyTicks++;
        if (_emptyTicks % 3 == 0) {
          _triedPeers.clear();
          _announceTrackers();
          discoverDhtPeers(
            infoHash,
            onPeer: addPeer,
            isCancelled: () => _disposed || _peers.length >= _maxPeers,
          ).ignore();
        }
      } else {
        _emptyTicks = 0;
      }
      _fillPeerSlots();
      for (final peer in _peers.toList()) {
        if (!peer.peerChoking) scheduleRequests(peer);
      }
    });
  }

  Future<TorrentMeta> waitForMetadata({
    Duration timeout = const Duration(seconds: 25),
  }) => _metaReady.future.timeout(
    timeout,
    onTimeout: () => throw TimeoutException('Timed out waiting for metadata'),
  );

  void focusFile(TorrentFileEntry file) {
    final meta = _meta;
    if (meta == null || file.length <= 0) return;
    _activeFileFirstPiece = file.offset ~/ meta.pieceLength;
    _activeFileLastPiece = (file.offset + file.length - 1) ~/ meta.pieceLength;
    _urgentPiece = _activeFileFirstPiece;
    for (final peer in _peers) {
      if (!peer.peerChoking) scheduleRequests(peer);
    }
  }

  void setUrgentPiece(int piece) {
    if (piece == _urgentPiece) return;
    _urgentPiece = piece;
    for (final peer in _peers) {
      if (!peer.peerChoking) scheduleRequests(peer);
    }
  }

  Future<void> waitForPiece(int piece) {
    if (_disposed) return Future.error(StateError('Torrent closed'));
    if (_completed[piece]) return Future.value();
    setUrgentPiece(piece);
    final c = Completer<void>();
    (_waiters[piece] ??= []).add(c);
    return c.future;
  }

  Future<T> _withStore<T>(Future<T> Function(RandomAccessFile store) action) {
    final prev = _storeQueue;
    final completer = Completer<T>();
    _storeQueue = prev.then((_) async {
      try {
        if (_disposed) throw StateError('Torrent disposed');
        await _ensureStore();
        if (_disposed) throw StateError('Torrent disposed');
        completer.complete(await action(_store!));
      } catch (e, s) {
        completer.completeError(e, s);
      }
    });
    return completer.future;
  }

  Future<Uint8List> readRange(int globalOffset, int length) {
    final meta = _meta;
    if (meta != null && length > 0) {
      final pieceIdx = globalOffset ~/ meta.pieceLength;
      final endPieceIdx = (globalOffset + length - 1) ~/ meta.pieceLength;
      if (pieceIdx == endPieceIdx) {
        final cached = _pieceCache[pieceIdx];
        if (cached != null) {
          final start = globalOffset - pieceIdx * meta.pieceLength;
          return Future.value(
            Uint8List.sublistView(cached, start, start + length),
          );
        }
      }
    }
    return _withStore((store) async {
      await store.setPosition(globalOffset);
      return store.read(length);
    });
  }

  void addPeer(PeerEndpoint peer) {
    if (_disposed || _knownPeers.length >= 256) return;
    if (_knownPeers.add(peer)) {
      _fillPeerSlots();
    }
  }

  void _fillPeerSlots() {
    if (_disposed) return;
    for (final endpoint in _knownPeers) {
      if (_peers.length >= _maxPeers) break;
      if (_triedPeers.contains(endpoint)) continue;
      _triedPeers.add(endpoint);
      final conn = _PeerConn(endpoint, this);
      _peers.add(conn);
      conn.connect();
    }
  }

  void onPeerMetadataReady(_PeerConn peer, int size) {
    if (_meta != null || _disposed || size > 10 * 1024 * 1024) return;
    if (_metaSize == null) {
      _metaSize = size;
      final count = (size + _btBlockSize - 1) ~/ _btBlockSize;
      _metaPieces = List<Uint8List?>.filled(count, null);
    }
    final pieces = _metaPieces!;
    for (var i = 0; i < pieces.length; i++) {
      if (pieces[i] == null && _metaRequested.add(i)) {
        peer.requestMetadataPiece(i);
      }
    }
  }

  void onMetadataPiece(int index, Uint8List data) {
    if (_meta != null || _disposed) return;
    final pieces = _metaPieces;
    if (pieces == null || index < 0 || index >= pieces.length) return;
    pieces[index] = data;
    if (pieces.any((p) => p == null)) return;

    final builder = BytesBuilder(copy: false);
    for (final p in pieces) {
      builder.add(p!);
    }
    final full = builder.takeBytes();
    try {
      final meta = TorrentMeta.fromInfoBytes(
        full,
        expectedHash: infoHash,
        trackers: trackers,
      );
      _initMeta(meta);
      if (!_metaReady.isCompleted) _metaReady.complete(meta);
      for (final peer in _peers) {
        if (!peer.peerChoking) scheduleRequests(peer);
      }
    } catch (_) {
      // Corrupt metadata: reset and retry from other peers.
      _metaSize = null;
      _metaPieces = null;
      _metaRequested.clear();
    }
  }

  /// Priority list of pieces to download for smooth video streaming:
  /// 1. Urgent read cursor (+ next 2 pieces)
  /// 2. First 2 & last 2 pieces of the video file (MKV SeekHead/Cues, MP4 moov)
  /// 3. Sequential readahead window (~32 MB ahead of urgent cursor)
  Iterable<int> _priorityPieces() sync* {
    final meta = _meta;
    if (meta == null) return;
    final yielded = <int>{};
    bool ok(int p) =>
        p >= _activeFileFirstPiece &&
        p <= _activeFileLastPiece &&
        !_completed[p] &&
        yielded.add(p);

    // 1. Urgent cursor + immediate next 2 pieces
    for (var p = _urgentPiece; p <= _urgentPiece + 2; p++) {
      if (ok(p)) yield p;
    }
    // 2. File header & footer (essential for container probing & seeking)
    for (final p in [
      _activeFileFirstPiece,
      _activeFileFirstPiece + 1,
      _activeFileLastPiece,
      _activeFileLastPiece - 1,
    ]) {
      if (ok(p)) yield p;
    }
    // 3. Sequential readahead (up to ~32 MiB ahead)
    final aheadCount = max(4, (32 * 1024 * 1024) ~/ meta.pieceLength);
    for (var p = _urgentPiece + 3; p <= _urgentPiece + aheadCount; p++) {
      if (ok(p)) yield p;
    }
  }

  void scheduleRequests(_PeerConn peer) {
    final meta = _meta;
    if (_disposed || meta == null || peer.peerChoking || peer.isClosed) return;

    for (final pieceIdx in _priorityPieces()) {
      if (peer.inFlight.length >= _maxPipeline) return;
      if (!peer.hasPiece(pieceIdx)) continue;

      final piece = _inFlight.putIfAbsent(
        pieceIdx,
        () => _InFlightPiece(pieceIdx, meta.lengthOfPiece(pieceIdx)),
      );
      final isUrgent =
          pieceIdx == _urgentPiece ||
          pieceIdx == _activeFileFirstPiece ||
          pieceIdx == _activeFileLastPiece;

      for (var b = 0; b < piece.blockCount; b++) {
        if (peer.inFlight.length >= _maxPipeline) return;
        if (piece.received[b]) continue;
        // Normal mode: 1 request per block. Endgame/urgent mode: up to 2 peers per block.
        final maxDup = isUrgent ? 2 : 1;
        if (piece.requested[b] >= maxDup) continue;
        final key = _BlockKey(pieceIdx, b * _btBlockSize, piece.blockLength(b));
        if (peer.inFlight.contains(key)) continue;
        piece.requested[b]++;
        peer.sendRequest(key);
      }
    }
  }

  void onBlockReceived(
    _PeerConn sender,
    int pieceIdx,
    int begin,
    Uint8List data,
  ) {
    final meta = _meta;
    if (_disposed || meta == null || _completed[pieceIdx]) return;
    final piece = _inFlight[pieceIdx];
    if (piece == null) return;
    final blockIdx = begin ~/ _btBlockSize;
    if (blockIdx < 0 ||
        blockIdx >= piece.blockCount ||
        begin + data.length > piece.length) {
      return;
    }
    if (!piece.received[blockIdx]) {
      piece.buffer.setRange(begin, begin + data.length, data);
      piece.received[blockIdx] = true;
      piece.receivedCount++;
      // Cancel duplicate endgame requests on other peers.
      final key = _BlockKey(pieceIdx, begin, data.length);
      for (final peer in _peers) {
        if (peer != sender && peer.inFlight.contains(key)) {
          peer.sendCancel(key);
        }
      }
    }

    if (piece.isComplete) {
      _inFlight.remove(pieceIdx);
      final actualHash = sha1Bytes(piece.buffer);
      if (_bytesEqual(actualHash, meta.hashOfPiece(pieceIdx))) {
        _commitPiece(pieceIdx, piece.buffer);
      }
      // If hash failed, the piece was removed from _inFlight and will be re-requested cleanly.
    }
    scheduleRequests(sender);
  }

  void _commitPiece(int pieceIdx, Uint8List data) {
    final meta = _meta;
    if (_disposed || meta == null) return;
    // Serve from RAM immediately while persisting asynchronously to the sparse file for seeking.
    _pieceCache.remove(pieceIdx);
    _pieceCache[pieceIdx] = data;
    while (_pieceCache.length > _maxCachedPieces) {
      _pieceCache.remove(_pieceCache.keys.first);
    }
    _completed[pieceIdx] = true;
    final waiting = _waiters.remove(pieceIdx);
    if (waiting != null) {
      for (final c in waiting) {
        if (!c.isCompleted) c.complete();
      }
    }
    _withStore((store) async {
      await store.setPosition(pieceIdx * meta.pieceLength);
      await store.writeFrom(data);
    }).catchError((_) {});
  }

  void onPeerChoked(_PeerConn peer) {
    _releaseInFlight(peer);
  }

  void onPeerClosed(_PeerConn peer) {
    _peers.remove(peer);
    _releaseInFlight(peer);
    if (!_disposed) _fillPeerSlots();
  }

  void _releaseInFlight(_PeerConn peer) {
    for (final block in peer.inFlight.toList()) {
      final piece = _inFlight[block.piece];
      if (piece != null) {
        final b = block.offset ~/ _btBlockSize;
        if (b >= 0 && b < piece.blockCount && piece.requested[b] > 0) {
          piece.requested[b]--;
        }
      }
    }
    peer.inFlight.clear();
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _maintenance?.cancel();
    if (!_metaReady.isCompleted) {
      _metaReady.completeError(StateError('Torrent disposed'));
    }
    for (final list in _waiters.values) {
      for (final c in list) {
        if (!c.isCompleted) c.completeError(StateError('Torrent disposed'));
      }
    }
    _waiters.clear();
    for (final peer in _peers.toList()) {
      peer.close();
    }
    _peers.clear();
    _pieceCache.clear();
    await _storeQueue.catchError((_) {});
    await _store?.close();
    _store = null;
    try {
      if (_storeFile != null && await _storeFile!.exists()) {
        await _storeFile!.delete();
      }
    } catch (_) {}
  }
}

// ---------------------------------------------------------------------------
// Loopback HTTP Range streaming server (runs on a dedicated background Isolate)
// ---------------------------------------------------------------------------

void _torrentIsolateMain(SendPort initReply) {
  final commands = ReceivePort();
  final worker = _BuiltInTorrentWorker();
  var queue = Future<void>.value();
  initReply.send(commands.sendPort);

  commands.listen((msg) {
    if (msg is! List || msg.length != 4) return;
    final id = msg[0] as int;
    final op = msg[1] as String;
    final args = msg[2] as Map<String, Object?>;
    final reply = msg[3] as SendPort;

    queue = queue.then((_) async {
      try {
        Object? result;
        switch (op) {
          case 'prepare':
            result = await worker.prepare(
              infoHashHex: args['infoHashHex']! as String,
              trackers: (args['trackers']! as List).cast<String>(),
              storageDirPath: args['storageDir']! as String,
              initialMeta: args['initialMeta'] as TorrentMeta?,
              seedPeers: (args['seedPeers']! as List).cast<PeerEndpoint>(),
            );
          case 'focus':
            result = worker.focus(
              sessionId: args['sessionId']! as int,
              fileIndex: args['fileIndex']! as int,
            );
          case 'stop':
            await worker.stop();
          case 'reset':
            await worker.reset();
          default:
            throw StateError('Unknown torrent worker op: $op');
        }
        reply.send(<Object?>[id, true, result]);
      } catch (e) {
        reply.send(<Object?>[id, false, e.runtimeType.toString(), '$e']);
      }
    });
  });
}

class _BuiltInTorrentWorker {
  static final _byteRange = RegExp(r'^bytes=(\d*)-(\d*)$');
  static const _httpChunkSize = 128 * 1024;
  static final _token = base64Url
      .encode([for (var i = 0; i < 16; i++) Random.secure().nextInt(256)])
      .replaceAll('=', '');

  HttpServer? _server;
  _TorrentSwarm? _active;
  String? _activeHash;
  int _sessionId = 0;

  Future<HttpServer> _ensureServer() async {
    if (_server case final s?) return s;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen(_handle);
    return _server = server;
  }

  Future<Map<String, Object?>> prepare({
    required String infoHashHex,
    required List<String> trackers,
    required String storageDirPath,
    TorrentMeta? initialMeta,
    List<PeerEndpoint> seedPeers = const [],
  }) async {
    await _ensureServer();
    final hash = infoHashHex.toLowerCase();

    _TorrentSwarm swarm;
    if (_activeHash == hash && _active != null && !_active!.isDisposed) {
      swarm = _active!;
    } else {
      await _active?.dispose();
      _active = null;
      _activeHash = null;
      _sessionId++;
      swarm = _TorrentSwarm(
        infoHash: hexToBytes(hash),
        trackers: trackers,
        storageDir: Directory(storageDirPath),
        initialMeta: initialMeta,
        seedPeers: seedPeers,
      );
      _active = swarm;
      _activeHash = hash;
      swarm.startDiscovery();
    }

    final meta = swarm.meta ?? await swarm.waitForMetadata();
    return {
      'sessionId': _sessionId,
      'fileNames': [for (final f in meta.files) f.name],
    };
  }

  String focus({required int sessionId, required int fileIndex}) {
    final server = _server;
    final swarm = _active;
    final meta = swarm?.meta;
    if (server == null ||
        swarm == null ||
        meta == null ||
        sessionId != _sessionId ||
        fileIndex < 0 ||
        fileIndex >= meta.files.length) {
      throw StateError('No such episode in the torrent');
    }
    final file = meta.files[fileIndex];
    swarm.focusFile(file);
    final ext = file.name.contains('.')
        ? file.name.split('.').last.toLowerCase()
        : 'mkv';
    return 'http://127.0.0.1:${server.port}/$_token/$_sessionId/$fileIndex/stream.$ext';
  }

  Future<void> stop() async {
    await _active?.dispose();
    _active = null;
    _activeHash = null;
  }

  Future<void> reset() async {
    await stop();
    await _server?.close(force: true);
    _server = null;
  }

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    try {
      final segments = request.uri.pathSegments;
      if (segments.length != 4 || segments[0] != _token) {
        response.statusCode = HttpStatus.forbidden;
        return await response.close();
      }
      final sid = int.tryParse(segments[1]);
      final fileIdx = int.tryParse(segments[2]);
      final swarm = _active;
      final meta = swarm?.meta;
      if (swarm == null ||
          meta == null ||
          sid != _sessionId ||
          fileIdx == null ||
          fileIdx < 0 ||
          fileIdx >= meta.files.length) {
        response.statusCode = HttpStatus.notFound;
        return await response.close();
      }
      final file = meta.files[fileIdx];
      final length = file.length;
      response.headers
        ..set(HttpHeaders.acceptRangesHeader, 'bytes')
        ..contentType = _contentTypeFor(file.name);

      var start = 0;
      var end = length - 1;
      final range = request.headers.value(HttpHeaders.rangeHeader);
      if (range != null) {
        final match = _byteRange.firstMatch(range);
        if (match != null && (match[1]!.isNotEmpty || match[2]!.isNotEmpty)) {
          if (match[1]!.isEmpty) {
            start = max(0, length - int.parse(match[2]!));
          } else {
            start = int.parse(match[1]!);
            if (match[2]!.isNotEmpty) end = min(end, int.parse(match[2]!));
          }
          if (start >= length || start > end) {
            response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
            response.headers.set(
              HttpHeaders.contentRangeHeader,
              'bytes */$length',
            );
            return await response.close();
          }
          response.statusCode = HttpStatus.partialContent;
          response.headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes $start-$end/$length',
          );
        }
      }
      response.contentLength = end - start + 1;
      if (request.method == 'HEAD') {
        return await response.close();
      }

      // Stream in bounded chunks as soon as each piece is SHA-1 verified, keeping loopback memory flat.
      var cursor = file.offset + start;
      final globalEnd = file.offset + end;
      while (cursor <= globalEnd && !swarm.isDisposed) {
        final pieceIdx = cursor ~/ meta.pieceLength;
        await swarm.waitForPiece(pieceIdx);
        if (swarm.isDisposed) break;
        final pieceEnd = min(
          (pieceIdx + 1) * meta.pieceLength - 1,
          globalEnd,
        );
        while (cursor <= pieceEnd && !swarm.isDisposed) {
          final chunkLen = min(_httpChunkSize, pieceEnd - cursor + 1);
          final chunk = await swarm.readRange(cursor, chunkLen);
          response.add(chunk);
          await response.flush();
          cursor += chunkLen;
        }
      }
    } catch (_) {
      try {
        response.statusCode = HttpStatus.badGateway;
      } on StateError {
        // Headers/body already sent (e.g. player disconnected during seek).
      }
    }
    try {
      await response.close();
    } catch (_) {}
  }

  static ContentType _contentTypeFor(String name) =>
      switch (name.split('.').last.toLowerCase()) {
        'mp4' || 'm4v' => ContentType('video', 'mp4'),
        'webm' => ContentType('video', 'webm'),
        'avi' => ContentType('video', 'x-msvideo'),
        _ => ContentType('video', 'x-matroska'),
      };
}

/// Pure-Dart BitTorrent streaming engine: runs in a dedicated background [Isolate] on Android, iOS, macOS, Windows,
/// and Linux so peer socket I/O, SHA-1 piece hashing, disk writes, and loopback HTTP Range streaming never contend
/// with Flutter's UI/video frame loop.
class BuiltInTorrentEngine {
  BuiltInTorrentEngine._();
  static final instance = BuiltInTorrentEngine._();

  Isolate? _isolate;
  SendPort? _workerPort;
  ReceivePort? _responses;
  Future<SendPort>? _starting;
  int _nextId = 1;
  final _pending = <int, Completer<Object?>>{};
  Directory? _tempRoot;

  Future<SendPort> _ensureWorker() {
    if (_workerPort case final p?) return Future.value(p);
    return _starting ??= _spawnWorker();
  }

  Future<SendPort> _spawnWorker() async {
    final initPort = ReceivePort();
    final responses = ReceivePort();
    final isolate = await Isolate.spawn(
      _torrentIsolateMain,
      initPort.sendPort,
      debugName: 'aniview-p2p',
    );
    final workerPort = await initPort.first as SendPort;
    initPort.close();
    responses.listen((msg) {
      if (msg is! List || msg.length < 3) return;
      final id = msg[0] as int;
      final ok = msg[1] as bool;
      final completer = _pending.remove(id);
      if (completer == null || completer.isCompleted) return;
      if (ok) {
        completer.complete(msg[2]);
      } else {
        final type = msg[2] as String;
        final text = msg.length > 3 ? msg[3] as String : 'Torrent error';
        completer.completeError(
          type == 'TimeoutException'
              ? TimeoutException(text)
              : StateError(text),
        );
      }
    });
    _isolate = isolate;
    _workerPort = workerPort;
    _responses = responses;
    _starting = null;
    return workerPort;
  }

  Future<T> _rpc<T>(String op, Map<String, Object?> args) async {
    final port = await _ensureWorker();
    final id = _nextId++;
    final completer = Completer<Object?>();
    _pending[id] = completer;
    port.send(<Object?>[id, op, args, _responses!.sendPort]);
    return await completer.future as T;
  }

  Future<Directory> _storageDir() async {
    if (_tempRoot case final dir?) return dir;
    final temp = await getTemporaryDirectory();
    final dir = Directory('${temp.path}/aniview-p2p');
    if (await dir.exists()) {
      await dir.delete(recursive: true).catchError((_) => dir);
    }
    await dir.create(recursive: true);
    return _tempRoot = dir;
  }

  /// Starts or switches to [infoHashHex] and returns a loopback HTTP Range URL for the file selected by [pickFileIndex].
  /// When [initialMeta] is provided (e.g. from a `.torrent` download), metadata is available immediately without BEP-9.
  /// [seedPeers] is optional (used in tests or direct peer hints).
  Future<String> stream({
    required String infoHashHex,
    required List<String> trackers,
    required int? Function(List<String> fileNames) pickFileIndex,
    TorrentMeta? initialMeta,
    List<PeerEndpoint> seedPeers = const [],
    Directory? storageDirOverride,
  }) async {
    final dir = storageDirOverride ?? await _storageDir();
    final prepared = await _rpc<Map<String, Object?>>('prepare', {
      'infoHashHex': infoHashHex,
      'trackers': trackers,
      'storageDir': dir.path,
      'initialMeta': initialMeta,
      'seedPeers': seedPeers,
    });
    final sessionId = prepared['sessionId']! as int;
    final fileNames = (prepared['fileNames']! as List).cast<String>();
    final pick = pickFileIndex(fileNames);
    if (pick == null || pick < 0 || pick >= fileNames.length) {
      throw StateError('No such episode in the torrent');
    }
    return _rpc<String>('focus', {'sessionId': sessionId, 'fileIndex': pick});
  }

  /// Stops the active torrent and deletes its temporary files.
  Future<void> stop() async {
    if (_workerPort == null && _starting == null) return;
    await _rpc<void>('stop', const {});
  }

  @visibleForTesting
  Future<void> reset() async {
    if (_workerPort != null || _starting != null) {
      await _rpc<void>('reset', const {}).catchError((_) {});
    }
    _responses?.close();
    _responses = null;
    _isolate?.kill(priority: Isolate.immediate);
    _isolate = null;
    _workerPort = null;
    _starting = null;
    for (final c in _pending.values) {
      if (!c.isCompleted) c.completeError(StateError('Torrent engine reset'));
    }
    _pending.clear();
    _tempRoot = null;
  }
}
