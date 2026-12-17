import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:pointycastle/export.dart';

/// Remuxes a downloaded local HLS directory (containing `index.m3u8` and its local `.ts`/`.bin` files, plus
/// optional `video.m3u8` / `audio.m3u8` renditions) into a single playable MP4 file at [outPath], without requiring
/// `ffmpeg`. Runs off the UI isolate.
Future<void> remuxHlsToMp4(String dirPath, String outPath) =>
    Isolate.run(() => _remuxSync(dirPath, outPath));

void _remuxSync(String dirPath, String outPath) {
  final indexFile = File(p.join(dirPath, 'index.m3u8'));
  if (!indexFile.existsSync()) {
    throw FileSystemException('Missing index.m3u8', indexFile.path);
  }
  final indexText = indexFile.readAsStringSync();
  final (videoPlaylist, audioPlaylist) = _resolvePlaylists(dirPath, indexText);

  final videoSegs = _parseMediaPlaylist(dirPath, videoPlaylist);
  final audioSegs = audioPlaylist == null
      ? const <_HlsSegment>[]
      : _parseMediaPlaylist(dirPath, audioPlaylist);

  if (videoSegs.isEmpty) {
    throw const FormatException('HLS playlist has no media segments');
  }

  // Check if the first segment is fragmented MP4 (starts with ftyp/styp/moof) rather than MPEG-TS.
  final firstBytes = _readSegment(videoSegs.first);
  if (_isFmp4(firstBytes) && audioSegs.isEmpty) {
    _concatFmp4(videoSegs, outPath);
    return;
  }

  final tempOut = File('$outPath.mux');
  final raf = tempOut.openSync(mode: FileMode.write);
  try {
    // 1. Write `ftyp` box (24 bytes).
    final ftyp = _box('ftyp', [
      ...latin1.encode('isom'),
      ..._u32(512),
      ...latin1.encode('isom'),
      ...latin1.encode('iso2'),
      ...latin1.encode('avc1'),
      ...latin1.encode('mp41'),
    ]);
    raf.writeFromSync(ftyp);

    // 2. Reserve 16-byte 64-bit `mdat` header.
    final mdatHeaderPos = raf.positionSync();
    raf.writeFromSync([
      ..._u32(1),
      ...latin1.encode('mdat'),
      ..._u64(16), // patched after all samples are written
    ]);

    final writer = _SampleWriter(raf);
    final videoDemux = _TsDemuxer(
      writer,
      acceptVideo: true,
      acceptAudio: audioSegs.isEmpty,
    );
    for (var i = 0; i < videoSegs.length; i++) {
      final bytes = i == 0 ? firstBytes : _readSegment(videoSegs[i]);
      videoDemux.push(bytes);
    }
    videoDemux.flush();

    _TsDemuxer? audioDemux;
    if (audioSegs.isNotEmpty) {
      audioDemux = _TsDemuxer(writer, acceptVideo: false, acceptAudio: true);
      for (final seg in audioSegs) {
        audioDemux.push(_readSegment(seg));
      }
      audioDemux.flush();
    }

    final videoTrack = videoDemux.video;
    final audioTrack = audioDemux?.audio ?? videoDemux.audio;
    if (videoTrack.samples.isEmpty && audioTrack.samples.isEmpty) {
      throw const FormatException('No H.264/HEVC or AAC samples found in HLS');
    }

    // 3. Patch `mdat` 64-bit size.
    final mdatEnd = raf.positionSync();
    final mdatSize = mdatEnd - mdatHeaderPos;
    raf.setPositionSync(mdatHeaderPos + 8);
    raf.writeFromSync(_u64(mdatSize));

    // 4. Write `moov` box at the end of the file.
    raf.setPositionSync(mdatEnd);
    final moov = _buildMoov(videoTrack, audioTrack);
    raf.writeFromSync(moov);
    raf.flushSync();
  } catch (_) {
    raf.closeSync();
    if (tempOut.existsSync()) tempOut.deleteSync();
    rethrow;
  }
  raf.closeSync();
  final dest = File(outPath);
  if (dest.existsSync()) dest.deleteSync();
  tempOut.renameSync(outPath);
}

// ---------------------------------------------------------------------------
// HLS playlist parsing & AES-128 decryption
// ---------------------------------------------------------------------------

class _HlsSegment {
  const _HlsSegment(this.path, {this.key, this.iv, this.initPath});
  final String path;
  final Uint8List? key;
  final Uint8List? iv;
  final String? initPath;
}

final _attrUri = RegExp(r'URI="([^"]+)"');
final _attrMethod = RegExp(r'METHOD=([A-Z0-9-]+)');
final _attrIv = RegExp(r'IV=0[xX]([0-9a-fA-F]+)');

(String videoPlaylist, String? audioPlaylist) _resolvePlaylists(
  String dirPath,
  String indexText,
) {
  if (!indexText.contains('#EXT-X-STREAM-INF')) {
    return (indexText, null);
  }
  final lines = const LineSplitter()
      .convert(indexText)
      .map((l) => l.trim())
      .toList();
  String? videoFile;
  String? audioFile;
  for (var i = 0; i < lines.length; i++) {
    final line = lines[i];
    if (line.startsWith('#EXT-X-MEDIA:') && line.contains('TYPE=AUDIO')) {
      audioFile ??= _attrUri.firstMatch(line)?[1];
    } else if (line.startsWith('#EXT-X-STREAM-INF') && i + 1 < lines.length) {
      final next = lines[i + 1];
      if (next.isNotEmpty && !next.startsWith('#')) videoFile ??= next;
    }
  }
  if (videoFile == null) {
    throw const FormatException('Master HLS playlist has no video variant');
  }
  final vText = File(p.join(dirPath, videoFile)).readAsStringSync();
  final aText = audioFile != null && File(p.join(dirPath, audioFile)).existsSync()
      ? File(p.join(dirPath, audioFile)).readAsStringSync()
      : null;
  return (vText, aText);
}

List<_HlsSegment> _parseMediaPlaylist(String dirPath, String text) {
  final segments = <_HlsSegment>[];
  var seq = 0;
  Uint8List? key;
  Uint8List? explicitIv;
  String? initPath;

  for (final raw in const LineSplitter().convert(text)) {
    final line = raw.trim();
    if (line.isEmpty) continue;
    if (line.startsWith('#EXT-X-MEDIA-SEQUENCE:')) {
      seq = int.tryParse(line.substring('#EXT-X-MEDIA-SEQUENCE:'.length)) ?? 0;
    } else if (line.startsWith('#EXT-X-MAP:')) {
      if (_attrUri.firstMatch(line)?[1] case final uri?) {
        initPath = p.join(dirPath, uri);
      }
    } else if (line.startsWith('#EXT-X-KEY:')) {
      final method = _attrMethod.firstMatch(line)?[1] ?? 'NONE';
      if (method == 'NONE') {
        key = null;
        explicitIv = null;
      } else if (method == 'AES-128') {
        final uri = _attrUri.firstMatch(line)?[1];
        if (uri != null) {
          key = File(p.join(dirPath, uri)).readAsBytesSync();
        }
        final ivHex = _attrIv.firstMatch(line)?[1];
        explicitIv = ivHex == null ? null : _parseHexIv(ivHex);
      }
    } else if (!line.startsWith('#')) {
      final iv = key == null ? null : (explicitIv ?? _seqIv(seq));
      segments.add(
        _HlsSegment(
          p.join(dirPath, line),
          key: key,
          iv: iv,
          initPath: initPath,
        ),
      );
      seq++;
    }
  }
  return segments;
}

Uint8List _parseHexIv(String hex) {
  final padded = hex.padLeft(32, '0');
  final out = Uint8List(16);
  for (var i = 0; i < 16; i++) {
    out[i] = int.parse(padded.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

Uint8List _seqIv(int seq) {
  final out = Uint8List(16);
  ByteData.sublistView(out).setUint64(8, seq);
  return out;
}

Uint8List _readSegment(_HlsSegment seg) {
  final raw = File(seg.path).readAsBytesSync();
  if (seg.key == null || seg.iv == null) return raw;
  final cipher = PaddedBlockCipherImpl(
    PKCS7Padding(),
    CBCBlockCipher(AESEngine()),
  )..init(
    false,
    PaddedBlockCipherParameters(
      ParametersWithIV(KeyParameter(seg.key!), seg.iv!),
      null,
    ),
  );
  return cipher.process(raw);
}

bool _isFmp4(Uint8List bytes) {
  if (bytes.length < 8) return false;
  final tag = latin1.decode(bytes.sublist(4, 8), allowInvalid: true);
  return tag == 'ftyp' || tag == 'styp' || tag == 'moof';
}

void _concatFmp4(List<_HlsSegment> segs, String outPath) {
  final temp = File('$outPath.mux');
  final raf = temp.openSync(mode: FileMode.write);
  try {
    String? writtenInit;
    for (final seg in segs) {
      if (seg.initPath != null && seg.initPath != writtenInit) {
        raf.writeFromSync(File(seg.initPath!).readAsBytesSync());
        writtenInit = seg.initPath;
      }
      raf.writeFromSync(_readSegment(seg));
    }
    raf.flushSync();
  } catch (_) {
    raf.closeSync();
    if (temp.existsSync()) temp.deleteSync();
    rethrow;
  }
  raf.closeSync();
  final dest = File(outPath);
  if (dest.existsSync()) dest.deleteSync();
  temp.renameSync(outPath);
}

// ---------------------------------------------------------------------------
// MPEG-TS demuxer + H.264 / HEVC / AAC elementary stream parsers
// ---------------------------------------------------------------------------

class _SampleWriter {
  _SampleWriter(this._raf);
  final RandomAccessFile _raf;

  int write(Uint8List bytes) {
    final pos = _raf.positionSync();
    _raf.writeFromSync(bytes);
    return pos;
  }
}

class _VideoSample {
  const _VideoSample({
    required this.offset,
    required this.size,
    required this.dts,
    required this.pts,
    required this.isKey,
  });
  final int offset;
  final int size;
  final int dts;
  final int pts;
  final bool isKey;
}

class _AudioSample {
  const _AudioSample({
    required this.offset,
    required this.size,
    required this.pts,
  });
  final int offset;
  final int size;
  final int pts;
}

class _VideoTrack {
  bool isHevc = false;
  Uint8List? vps;
  Uint8List? sps;
  Uint8List? pps;
  int width = 1920;
  int height = 1080;
  final samples = <_VideoSample>[];
}

class _AudioTrack {
  int sampleRate = 48000;
  int channels = 2;
  Uint8List? audioSpecificConfig;
  final samples = <_AudioSample>[];
}

const _aacSampleRates = [
  96000,
  88200,
  64000,
  48000,
  44100,
  32000,
  24000,
  22050,
  16000,
  12000,
  11025,
  8000,
  7350,
];

class _TsDemuxer {
  _TsDemuxer(
    this._writer, {
    required this.acceptVideo,
    required this.acceptAudio,
  });

  final _SampleWriter _writer;
  final bool acceptVideo;
  final bool acceptAudio;

  final video = _VideoTrack();
  final audio = _AudioTrack();

  int? _pmtPid;
  int? _videoPid;
  int? _audioPid;
  bool _videoHevc = false;

  final _videoPes = BytesBuilder(copy: false);
  final _audioPes = BytesBuilder(copy: false);
  final _adtsCarry = BytesBuilder(copy: false);

  int? _lastVideoDts;
  int? _lastVideoPts;
  int? _lastAudioPts;

  void push(Uint8List data) {
    var i = 0;
    // Align to first 0x47 sync byte.
    while (i + 188 <= data.length && data[i] != 0x47) {
      i++;
    }
    for (; i + 188 <= data.length; i += 188) {
      if (data[i] != 0x47) {
        // Re-sync if a packet boundary shifted.
        while (i + 188 <= data.length && data[i] != 0x47) {
          i++;
        }
        if (i + 188 > data.length) break;
      }
      _packet(data, i);
    }
  }

  void flush() {
    _flushVideoPes();
    _flushAudioPes();
  }

  void _packet(Uint8List data, int off) {
    final pusi = (data[off + 1] & 0x40) != 0;
    final pid = ((data[off + 1] & 0x1F) << 8) | data[off + 2];
    final afc = (data[off + 3] >> 4) & 0x03;
    if ((afc & 1) == 0) return; // no payload

    var pos = off + 4;
    if ((afc & 2) != 0) {
      pos += 1 + data[pos];
    }
    final end = off + 188;
    if (pos >= end) return;

    if (pid == 0) {
      _parsePat(data, pos, end, pusi);
    } else if (_pmtPid != null && pid == _pmtPid) {
      _parsePmt(data, pos, end, pusi);
    } else if (acceptVideo && _videoPid != null && pid == _videoPid) {
      if (pusi) _flushVideoPes();
      _videoPes.add(Uint8List.sublistView(data, pos, end));
    } else if (acceptAudio && _audioPid != null && pid == _audioPid) {
      if (pusi) _flushAudioPes();
      _audioPes.add(Uint8List.sublistView(data, pos, end));
    }
  }

  void _parsePat(Uint8List data, int pos, int end, bool pusi) {
    if (!pusi || pos >= end) return;
    pos += 1 + data[pos]; // pointer field
    if (pos + 12 > end || data[pos] != 0x00) return;
    final secLen = ((data[pos + 1] & 0x0F) << 8) | data[pos + 2];
    final secEnd = min(end, pos + 3 + secLen - 4);
    for (var p = pos + 8; p + 4 <= secEnd; p += 4) {
      final progNum = (data[p] << 8) | data[p + 1];
      if (progNum != 0) {
        _pmtPid = ((data[p + 2] & 0x1F) << 8) | data[p + 3];
        return;
      }
    }
  }

  void _parsePmt(Uint8List data, int pos, int end, bool pusi) {
    if (!pusi || pos >= end) return;
    pos += 1 + data[pos]; // pointer field
    if (pos + 12 > end || data[pos] != 0x02) return;
    final secLen = ((data[pos + 1] & 0x0F) << 8) | data[pos + 2];
    final secEnd = min(end, pos + 3 + secLen - 4);
    final progInfoLen = ((data[pos + 10] & 0x0F) << 8) | data[pos + 11];
    var p = pos + 12 + progInfoLen;
    while (p + 5 <= secEnd) {
      final streamType = data[p];
      final esPid = ((data[p + 1] & 0x1F) << 8) | data[p + 2];
      final esInfoLen = ((data[p + 3] & 0x0F) << 8) | data[p + 4];
      if (streamType == 0x1B && _videoPid == null) {
        _videoPid = esPid;
        _videoHevc = false;
        video.isHevc = false;
      } else if (streamType == 0x24 && _videoPid == null) {
        _videoPid = esPid;
        _videoHevc = true;
        video.isHevc = true;
      } else if (streamType == 0x0F && _audioPid == null) {
        _audioPid = esPid;
      }
      p += 5 + esInfoLen;
    }
  }

  static int _readTs33(Uint8List b, int o) {
    final p32_30 = (b[o] >> 1) & 0x07;
    final p29_22 = b[o + 1];
    final p21_15 = (b[o + 2] >> 1) & 0x7F;
    final p14_7 = b[o + 3];
    final p6_0 = (b[o + 4] >> 1) & 0x7F;
    return (p32_30 << 30) |
        (p29_22 << 22) |
        (p21_15 << 15) |
        (p14_7 << 7) |
        p6_0;
  }

  static int _unwrap33(int raw, int? prev) {
    if (prev == null) return raw;
    const period = 1 << 33;
    final base = (prev ~/ period) * period;
    var candidate = base + raw;
    if (candidate - prev < -(period >> 1)) {
      candidate += period;
    } else if (candidate - prev > (period >> 1)) {
      candidate -= period;
    }
    return candidate;
  }

  ({Uint8List payload, int? pts, int? dts})? _parsePes(Uint8List pes) {
    if (pes.length < 9 || pes[0] != 0 || pes[1] != 0 || pes[2] != 1) {
      return null;
    }
    final flags = pes[7];
    final headerLen = pes[8];
    final dataStart = 9 + headerLen;
    if (dataStart >= pes.length) return null;
    int? pts;
    int? dts;
    if ((flags & 0x80) != 0 && pes.length >= 14) {
      pts = _readTs33(pes, 9);
      if ((flags & 0x40) != 0 && pes.length >= 19) {
        dts = _readTs33(pes, 14);
      } else {
        dts = pts;
      }
    }
    return (
      payload: Uint8List.sublistView(pes, dataStart),
      pts: pts,
      dts: dts,
    );
  }

  void _flushVideoPes() {
    if (_videoPes.isEmpty) return;
    final parsed = _parsePes(_videoPes.takeBytes());
    if (parsed == null) return;
    final dts = parsed.dts != null
        ? (_lastVideoDts = _unwrap33(parsed.dts!, _lastVideoDts))
        : (_lastVideoDts ?? 0);
    final pts = parsed.pts != null
        ? (_lastVideoPts = _unwrap33(parsed.pts!, _lastVideoPts))
        : dts;

    final nals = _splitAnnexB(parsed.payload);
    final out = BytesBuilder(copy: false);
    var isKey = false;

    for (final nal in nals) {
      if (nal.isEmpty) continue;
      if (_videoHevc) {
        final type = (nal[0] >> 1) & 0x3F;
        if (type == 32) {
          video.vps ??= Uint8List.fromList(nal);
          continue;
        }
        if (type == 33) {
          video.sps ??= Uint8List.fromList(nal);
          continue;
        }
        if (type == 34) {
          video.pps ??= Uint8List.fromList(nal);
          continue;
        }
        if (type == 35) continue; // AUD
        if (type >= 19 && type <= 21) isKey = true;
      } else {
        final type = nal[0] & 0x1F;
        if (type == 7) {
          if (video.sps == null) {
            video.sps = Uint8List.fromList(nal);
            final (w, h) = _parseH264SpsSize(video.sps!);
            video.width = w;
            video.height = h;
          }
          continue;
        }
        if (type == 8) {
          video.pps ??= Uint8List.fromList(nal);
          continue;
        }
        if (type == 9) continue; // AUD
        if (type == 5) isKey = true;
      }
      out
        ..add(_u32(nal.length))
        ..add(nal);
    }

    final sampleBytes = out.takeBytes();
    if (sampleBytes.isEmpty) return;
    final offset = _writer.write(sampleBytes);
    video.samples.add(
      _VideoSample(
        offset: offset,
        size: sampleBytes.length,
        dts: dts,
        pts: pts,
        isKey: isKey,
      ),
    );
  }

  void _flushAudioPes() {
    if (_audioPes.isEmpty) return;
    final parsed = _parsePes(_audioPes.takeBytes());
    if (parsed == null) return;
    var pts = parsed.pts != null
        ? (_lastAudioPts = _unwrap33(parsed.pts!, _lastAudioPts))
        : (_lastAudioPts ?? 0);

    _adtsCarry.add(parsed.payload);
    final buf = _adtsCarry.takeBytes();
    var i = 0;
    while (i + 7 <= buf.length) {
      // Find ADTS syncword 0xFFF
      if (buf[i] != 0xFF || (buf[i + 1] & 0xF0) != 0xF0) {
        i++;
        continue;
      }
      final protectionAbsent = (buf[i + 1] & 0x01) != 0;
      final headerSize = protectionAbsent ? 7 : 9;
      final frameLen =
          ((buf[i + 3] & 0x03) << 11) |
          (buf[i + 4] << 3) |
          ((buf[i + 5] & 0xE0) >> 5);
      if (frameLen < headerSize) {
        i++;
        continue;
      }
      if (i + frameLen > buf.length) {
        // Incomplete frame at end of PES: carry over to next PES.
        _adtsCarry.add(Uint8List.sublistView(buf, i));
        return;
      }
      if (audio.audioSpecificConfig == null) {
        final profile = ((buf[i + 2] >> 6) & 0x03) + 1; // 1=Main, 2=LC
        final freqIdx = (buf[i + 2] >> 2) & 0x0F;
        final channels =
            ((buf[i + 2] & 0x01) << 2) | ((buf[i + 3] >> 6) & 0x03);
        audio.sampleRate =
            freqIdx < _aacSampleRates.length ? _aacSampleRates[freqIdx] : 48000;
        audio.channels = channels > 0 ? channels : 2;
        final asc = (profile << 11) | (freqIdx << 7) | (audio.channels << 3);
        audio.audioSpecificConfig = Uint8List.fromList([
          (asc >> 8) & 0xFF,
          asc & 0xFF,
        ]);
      }
      final rawFrame = Uint8List.sublistView(buf, i + headerSize, i + frameLen);
      final offset = _writer.write(rawFrame);
      audio.samples.add(
        _AudioSample(offset: offset, size: rawFrame.length, pts: pts),
      );
      pts += (1024 * 90000) ~/ audio.sampleRate;
      i += frameLen;
    }
    if (i < buf.length) {
      _adtsCarry.add(Uint8List.sublistView(buf, i));
    }
  }
}

/// Splits an Annex-B byte stream (`00 00 01` or `00 00 00 01` start codes) into individual NAL units.
List<Uint8List> _splitAnnexB(Uint8List data) {
  final nals = <Uint8List>[];
  var start = -1;
  var i = 0;
  while (i < data.length - 2) {
    var scLen = 0;
    if (data[i] == 0 && data[i + 1] == 0) {
      if (data[i + 2] == 1) {
        scLen = 3;
      } else if (i + 3 < data.length && data[i + 2] == 0 && data[i + 3] == 1) {
        scLen = 4;
      }
    }
    if (scLen > 0) {
      if (start >= 0 && i > start) {
        nals.add(Uint8List.sublistView(data, start, i));
      }
      start = i + scLen;
      i = start;
    } else {
      i++;
    }
  }
  if (start >= 0 && start < data.length) {
    nals.add(Uint8List.sublistView(data, start));
  }
  return nals;
}

/// Parses `(width, height)` from an H.264 SPS NAL unit; falls back to `(1920, 1080)` if parsing fails.
(int, int) _parseH264SpsSize(Uint8List sps) {
  try {
    // Strip emulation prevention bytes (00 00 03 -> 00 00) after the 1-byte NAL header.
    final rbsp = BytesBuilder(copy: false);
    for (var i = 1; i < sps.length; i++) {
      if (i >= 3 && sps[i] == 0x03 && sps[i - 1] == 0x00 && sps[i - 2] == 0x00) {
        continue;
      }
      rbsp.addByte(sps[i]);
    }
    final br = _BitReader(rbsp.takeBytes());
    final profileIdc = br.bits(8);
    br.bits(8); // constraint flags
    br.bits(8); // level_idc
    br.ue(); // seq_parameter_set_id
    var chromaFormatIdc = 1;
    if (const {100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135}
        .contains(profileIdc)) {
      chromaFormatIdc = br.ue();
      if (chromaFormatIdc == 3) br.bits(1); // separate_colour_plane_flag
      br.ue(); // bit_depth_luma_minus8
      br.ue(); // bit_depth_chroma_minus8
      br.bits(1); // qpprime_y_zero_transform_bypass_flag
      if (br.bits(1) == 1) {
        // seq_scaling_matrix_present_flag
        final count = chromaFormatIdc != 3 ? 8 : 12;
        for (var i = 0; i < count; i++) {
          if (br.bits(1) == 1) {
            final size = i < 6 ? 16 : 64;
            var last = 8, next = 8;
            for (var j = 0; j < size; j++) {
              if (next != 0) next = (last + br.se() + 256) % 256;
              last = next == 0 ? last : next;
            }
          }
        }
      }
    }
    br.ue(); // log2_max_frame_num_minus4
    final pocType = br.ue();
    if (pocType == 0) {
      br.ue(); // log2_max_pic_order_cnt_lsb_minus4
    } else if (pocType == 1) {
      br.bits(1);
      br.se();
      br.se();
      final n = br.ue();
      for (var i = 0; i < n; i++) {
        br.se();
      }
    }
    br.ue(); // max_num_ref_frames
    br.bits(1); // gaps_in_frame_num_value_allowed_flag
    final picWidthInMbs = br.ue() + 1;
    final picHeightInMapUnits = br.ue() + 1;
    final frameMbsOnly = br.bits(1);
    if (frameMbsOnly == 0) br.bits(1); // mb_adaptive_frame_field_flag
    br.bits(1); // direct_8x8_inference_flag
    var cropL = 0, cropR = 0, cropT = 0, cropB = 0;
    if (br.bits(1) == 1) {
      cropL = br.ue();
      cropR = br.ue();
      cropT = br.ue();
      cropB = br.ue();
    }
    final subW = (chromaFormatIdc == 1 || chromaFormatIdc == 2) ? 2 : 1;
    final subH = chromaFormatIdc == 1 ? 2 : 1;
    final w = picWidthInMbs * 16 - (cropL + cropR) * subW;
    final h =
        (2 - frameMbsOnly) * picHeightInMapUnits * 16 -
        (cropT + cropB) * subH * (2 - frameMbsOnly);
    if (w > 0 && h > 0 && w <= 7680 && h <= 4320) return (w, h);
  } catch (_) {}
  return (1920, 1080);
}

class _BitReader {
  _BitReader(this._data);
  final Uint8List _data;
  var _bit = 0;

  int bits(int n) {
    var v = 0;
    for (var i = 0; i < n; i++) {
      final byteIdx = _bit >> 3;
      final shift = 7 - (_bit & 7);
      v = (v << 1) | ((_data[byteIdx] >> shift) & 1);
      _bit++;
    }
    return v;
  }

  int ue() {
    var zeros = 0;
    while (bits(1) == 0 && zeros < 32) {
      zeros++;
    }
    return zeros == 0 ? 0 : ((1 << zeros) - 1) + bits(zeros);
  }

  int se() {
    final code = ue();
    return (code & 1) == 1 ? (code + 1) >> 1 : -(code >> 1);
  }
}

// ---------------------------------------------------------------------------
// ISO BMFF / MP4 `moov` builder
// ---------------------------------------------------------------------------

const _tsTimescale = 90000;

Uint8List _buildMoov(_VideoTrack video, _AudioTrack audio) {
  final hasVideo = video.samples.isNotEmpty;
  final hasAudio = audio.samples.isNotEmpty;

  // Video duration in 90 kHz ticks.
  var videoDuration = 0;
  final videoDeltas = <int>[];
  if (hasVideo) {
    for (var i = 0; i < video.samples.length - 1; i++) {
      final delta = video.samples[i + 1].dts - video.samples[i].dts;
      videoDeltas.add(delta > 0 ? delta : 3750);
    }
    final lastDelta = videoDeltas.isNotEmpty ? videoDeltas.last : 3750;
    videoDeltas.add(lastDelta);
    for (final d in videoDeltas) {
      videoDuration += d;
    }
  }

  // Audio duration in audio sampleRate ticks, and converted to 90 kHz for mvhd/tkhd.
  final audioSamplesTotal = audio.samples.length * 1024;
  final audioDuration90k = hasAudio
      ? (audioSamplesTotal * _tsTimescale) ~/ audio.sampleRate
      : 0;
  final movieDuration = max(videoDuration, audioDuration90k);

  var nextTrackId = 1;
  final traks = <int>[];
  if (hasVideo) {
    traks.addAll(
      _buildVideoTrak(nextTrackId++, video, videoDeltas, videoDuration),
    );
  }
  if (hasAudio) {
    traks.addAll(
      _buildAudioTrak(nextTrackId++, audio, audioSamplesTotal, audioDuration90k),
    );
  }

  final mvhd = _fullBox('mvhd', 1, 0, [
    ..._u64(0), // creation_time
    ..._u64(0), // modification_time
    ..._u32(_tsTimescale),
    ..._u64(movieDuration),
    ..._u32(0x00010000), // rate = 1.0
    ..._u16(0x0100), // volume = 1.0
    ...List<int>.filled(10, 0),
    ..._identityMatrix,
    ...List<int>.filled(24, 0),
    ..._u32(nextTrackId),
  ]);

  return _box('moov', [...mvhd, ...traks]);
}

Uint8List _buildVideoTrak(
  int trackId,
  _VideoTrack video,
  List<int> deltas,
  int duration,
) {
  final tkhd = _fullBox('tkhd', 1, 3, [
    ..._u64(0), // creation
    ..._u64(0), // modification
    ..._u32(trackId),
    ..._u32(0),
    ..._u64(duration),
    ...List<int>.filled(8, 0),
    ..._u16(0), // layer
    ..._u16(0), // alternate_group
    ..._u16(0), // volume
    ..._u16(0),
    ..._identityMatrix,
    ..._u32(video.width << 16),
    ..._u32(video.height << 16),
  ]);

  final mdhd = _fullBox('mdhd', 1, 0, [
    ..._u64(0),
    ..._u64(0),
    ..._u32(_tsTimescale),
    ..._u64(duration),
    ..._u16(0x55C4), // 'und'
    ..._u16(0),
  ]);

  final hdlr = _fullBox('hdlr', 0, 0, [
    ..._u32(0),
    ...latin1.encode('vide'),
    ...List<int>.filled(12, 0),
    ...latin1.encode('VideoHandler'),
    0,
  ]);

  final sampleEntry = video.isHevc
      ? _buildHvc1Entry(video)
      : _buildAvc1Entry(video);

  final stsd = _fullBox('stsd', 0, 0, [..._u32(1), ...sampleEntry]);
  final stts = _buildStts(deltas);

  // ctts (only if any frame has pts != dts, i.e. B-frames)
  final hasCtts = video.samples.any((s) => s.pts != s.dts);
  final ctts = hasCtts
      ? _buildCtts([for (final s in video.samples) s.pts - s.dts])
      : const <int>[];

  // stss (keyframes, 1-indexed)
  final keys = [
    for (var i = 0; i < video.samples.length; i++)
      if (video.samples[i].isKey) i + 1,
  ];
  final stss = keys.isEmpty
      ? const <int>[]
      : _fullBox('stss', 0, 0, [
          ..._u32(keys.length),
          for (final k in keys) ..._u32(k),
        ]);

  final stsc = _fullBox('stsc', 0, 0, [
    ..._u32(1),
    ..._u32(1), // first_chunk
    ..._u32(1), // samples_per_chunk
    ..._u32(1), // sample_description_index
  ]);
  final stsz = _fullBox('stsz', 0, 0, [
    ..._u32(0),
    ..._u32(video.samples.length),
    for (final s in video.samples) ..._u32(s.size),
  ]);
  final co64 = _fullBox('co64', 0, 0, [
    ..._u32(video.samples.length),
    for (final s in video.samples) ..._u64(s.offset),
  ]);

  final stbl = _box('stbl', [
    ...stsd,
    ...stts,
    ...ctts,
    ...stss,
    ...stsc,
    ...stsz,
    ...co64,
  ]);
  final vmhd = _fullBox('vmhd', 0, 1, List<int>.filled(8, 0));
  final dinf = _dinfBox();
  final minf = _box('minf', [...vmhd, ...dinf, ...stbl]);
  final mdia = _box('mdia', [...mdhd, ...hdlr, ...minf]);
  return _box('trak', [...tkhd, ...mdia]);
}

Uint8List _buildAvc1Entry(_VideoTrack video) {
  final sps = video.sps ?? Uint8List.fromList([0x67, 0x64, 0x00, 0x28]);
  final pps = video.pps ?? Uint8List.fromList([0x68, 0xEE, 0x3C, 0x80]);
  final avcc = _box('avcC', [
    1, // configurationVersion
    sps.length > 1 ? sps[1] : 0x64, // AVCProfileIndication
    sps.length > 2 ? sps[2] : 0x00, // profile_compatibility
    sps.length > 3 ? sps[3] : 0x28, // AVCLevelIndication
    0xFF, // lengthSizeMinusOne = 3 (4-byte NAL length)
    0xE1, // numOfSequenceParameterSets = 1
    ..._u16(sps.length),
    ...sps,
    1, // numOfPictureParameterSets = 1
    ..._u16(pps.length),
    ...pps,
  ]);
  return _box('avc1', [
    ...List<int>.filled(6, 0),
    ..._u16(1), // data_reference_index
    ...List<int>.filled(16, 0),
    ..._u16(video.width),
    ..._u16(video.height),
    ..._u32(0x00480000), // horizresolution 72 dpi
    ..._u32(0x00480000), // vertresolution 72 dpi
    ..._u32(0),
    ..._u16(1), // frame_count
    ...List<int>.filled(32, 0), // compressorname
    ..._u16(0x0018), // depth = 24
    ..._u16(0xFFFF), // pre_defined = -1
    ...avcc,
  ]);
}

Uint8List _buildHvc1Entry(_VideoTrack video) {
  final arrays = <(int, Uint8List)>[
    if (video.vps case final v?) (32, v),
    if (video.sps case final s?) (33, s),
    if (video.pps case final p?) (34, p),
  ];
  final hvcc = _box('hvcC', [
    1, // configurationVersion
    0x01, // general_profile_idc = Main
    0x60, 0x00, 0x00, 0x00, // general_profile_compatibility_flags
    0x90, 0x00, 0x00, 0x00, 0x00, 0x00, // general_constraint_indicator_flags
    120, // general_level_idc (4.0)
    0xF0, 0x00, // min_spatial_segmentation_idc
    0xFC, // parallelismType
    0xFD, // chromaFormat = 4:2:0
    0xF8, // bitDepthLumaMinus8
    0xF8, // bitDepthChromaMinus8
    0x00, 0x00, // avgFrameRate
    0x0F, // lengthSizeMinusOne = 3 (4-byte NAL length)
    arrays.length,
    for (final (type, nal) in arrays) ...[
      0x80 | type,
      ..._u16(1),
      ..._u16(nal.length),
      ...nal,
    ],
  ]);
  return _box('hvc1', [
    ...List<int>.filled(6, 0),
    ..._u16(1),
    ...List<int>.filled(16, 0),
    ..._u16(video.width),
    ..._u16(video.height),
    ..._u32(0x00480000),
    ..._u32(0x00480000),
    ..._u32(0),
    ..._u16(1),
    ...List<int>.filled(32, 0),
    ..._u16(0x0018),
    ..._u16(0xFFFF),
    ...hvcc,
  ]);
}

Uint8List _buildAudioTrak(
  int trackId,
  _AudioTrack audio,
  int totalSamples,
  int duration90k,
) {
  final tkhd = _fullBox('tkhd', 1, 3, [
    ..._u64(0),
    ..._u64(0),
    ..._u32(trackId),
    ..._u32(0),
    ..._u64(duration90k),
    ...List<int>.filled(8, 0),
    ..._u16(0),
    ..._u16(1), // alternate_group
    ..._u16(0x0100), // volume = 1.0
    ..._u16(0),
    ..._identityMatrix,
    ..._u32(0),
    ..._u32(0),
  ]);

  final mdhd = _fullBox('mdhd', 1, 0, [
    ..._u64(0),
    ..._u64(0),
    ..._u32(audio.sampleRate),
    ..._u64(totalSamples),
    ..._u16(0x55C4), // 'und'
    ..._u16(0),
  ]);

  final hdlr = _fullBox('hdlr', 0, 0, [
    ..._u32(0),
    ...latin1.encode('soun'),
    ...List<int>.filled(12, 0),
    ...latin1.encode('SoundHandler'),
    0,
  ]);

  final asc = audio.audioSpecificConfig ?? Uint8List.fromList([0x11, 0x90]);
  final decSpecific = [0x05, asc.length, ...asc];
  final decConfig = [
    0x04,
    13 + decSpecific.length,
    0x40, // MPEG-4 Audio
    0x15, // streamType = audio
    0x00, 0x00, 0x00, // bufferSizeDB
    ..._u32(192000), // maxBitrate
    ..._u32(128000), // avgBitrate
    ...decSpecific,
  ];
  final slConfig = [0x06, 0x01, 0x02];
  final esds = _fullBox('esds', 0, 0, [
    0x03,
    3 + decConfig.length + slConfig.length,
    ..._u16(trackId),
    0x00, // flags
    ...decConfig,
    ...slConfig,
  ]);

  final mp4a = _box('mp4a', [
    ...List<int>.filled(6, 0),
    ..._u16(1), // data_reference_index
    ...List<int>.filled(8, 0),
    ..._u16(audio.channels),
    ..._u16(16), // sampleSize
    ..._u16(0),
    ..._u16(0),
    ..._u32(audio.sampleRate << 16),
    ...esds,
  ]);

  final stsd = _fullBox('stsd', 0, 0, [..._u32(1), ...mp4a]);
  final stts = _fullBox('stts', 0, 0, [
    ..._u32(1),
    ..._u32(audio.samples.length),
    ..._u32(1024),
  ]);
  final stsc = _fullBox('stsc', 0, 0, [
    ..._u32(1),
    ..._u32(1),
    ..._u32(1),
    ..._u32(1),
  ]);
  final stsz = _fullBox('stsz', 0, 0, [
    ..._u32(0),
    ..._u32(audio.samples.length),
    for (final s in audio.samples) ..._u32(s.size),
  ]);
  final co64 = _fullBox('co64', 0, 0, [
    ..._u32(audio.samples.length),
    for (final s in audio.samples) ..._u64(s.offset),
  ]);

  final stbl = _box('stbl', [
    ...stsd,
    ...stts,
    ...stsc,
    ...stsz,
    ...co64,
  ]);
  final smhd = _fullBox('smhd', 0, 0, List<int>.filled(4, 0));
  final dinf = _dinfBox();
  final minf = _box('minf', [...smhd, ...dinf, ...stbl]);
  final mdia = _box('mdia', [...mdhd, ...hdlr, ...minf]);
  return _box('trak', [...tkhd, ...mdia]);
}

Uint8List _buildStts(List<int> deltas) {
  final runs = <(int count, int delta)>[];
  for (final d in deltas) {
    if (runs.isNotEmpty && runs.last.$2 == d) {
      runs[runs.length - 1] = (runs.last.$1 + 1, d);
    } else {
      runs.add((1, d));
    }
  }
  return _fullBox('stts', 0, 0, [
    ..._u32(runs.length),
    for (final (count, delta) in runs) ...[..._u32(count), ..._u32(delta)],
  ]);
}

Uint8List _buildCtts(List<int> offsets) {
  final runs = <(int count, int offset)>[];
  for (final o in offsets) {
    if (runs.isNotEmpty && runs.last.$2 == o) {
      runs[runs.length - 1] = (runs.last.$1 + 1, o);
    } else {
      runs.add((1, o));
    }
  }
  // Version 1 uses signed 32-bit composition offsets.
  return _fullBox('ctts', 1, 0, [
    ..._u32(runs.length),
    for (final (count, offset) in runs) ...[..._u32(count), ..._i32(offset)],
  ]);
}

Uint8List _dinfBox() => _box('dinf', [
  ..._fullBox('dref', 0, 0, [
    ..._u32(1),
    ..._fullBox('url ', 0, 1, const []),
  ]),
]);

const _identityMatrix = [
  0x00, 0x01, 0x00, 0x00, 0, 0, 0, 0, 0, 0, 0, 0,
  0, 0, 0, 0, 0x00, 0x01, 0x00, 0x00, 0, 0, 0, 0,
  0, 0, 0, 0, 0, 0, 0, 0, 0x40, 0x00, 0x00, 0x00,
];

Uint8List _box(String type, List<int> body) => Uint8List.fromList([
  ..._u32(8 + body.length),
  ...latin1.encode(type),
  ...body,
]);

Uint8List _fullBox(String type, int version, int flags, List<int> body) =>
    _box(type, [
      version,
      (flags >> 16) & 0xFF,
      (flags >> 8) & 0xFF,
      flags & 0xFF,
      ...body,
    ]);

List<int> _u16(int v) => [(v >> 8) & 0xFF, v & 0xFF];

List<int> _u32(int v) => [
  (v >> 24) & 0xFF,
  (v >> 16) & 0xFF,
  (v >> 8) & 0xFF,
  v & 0xFF,
];

List<int> _i32(int v) => (ByteData(4)..setInt32(0, v)).buffer.asUint8List();

List<int> _u64(int v) => (ByteData(8)..setUint64(0, v)).buffer.asUint8List();
