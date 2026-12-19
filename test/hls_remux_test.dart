import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:aniview/hls_remux.dart';
import 'package:aniview/subtitles.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pointycastle/export.dart';

bool _hasFfmpeg() {
  try {
    return Process.runSync('ffmpeg', ['-version']).exitCode == 0 &&
        Process.runSync('ffprobe', ['-version']).exitCode == 0;
  } catch (_) {
    return false;
  }
}

Uint8List _aesEncrypt(Uint8List plain, Uint8List key, Uint8List iv) {
  final cipher = PaddedBlockCipherImpl(
    PKCS7Padding(),
    CBCBlockCipher(AESEngine()),
  )..init(
    true,
    PaddedBlockCipherParameters(
      ParametersWithIV(KeyParameter(key), iv),
      null,
    ),
  );
  return cipher.process(plain);
}

void main() {
  final hasFfmpeg = _hasFfmpeg();

  test(
    'remuxes real H.264 + AAC MPEG-TS HLS into a valid single MP4 and supports embedSubtitles',
    () async {
      final dir = await Directory.systemTemp.createTemp('aniview_remux_test');
      addTearDown(() => dir.delete(recursive: true));

      // Generate a real 2-second 320x240 H.264 (with B-frames) + 48kHz stereo AAC HLS stream.
      final gen = await Process.run('ffmpeg', [
        '-y',
        '-v', 'error',
        '-f', 'lavfi', '-i', 'testsrc=duration=2:size=320x240:rate=24',
        '-f', 'lavfi', '-i', 'sine=frequency=440:sample_rate=48000:duration=2',
        '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-bf', '2',
        '-c:a', 'aac', '-ac', '2', '-ar', '48000',
        '-f', 'hls',
        '-hls_time', '1',
        '-hls_list_size', '0',
        '-hls_segment_filename', '${dir.path}/seg%05d.ts',
        '${dir.path}/index.m3u8',
      ]);
      expect(gen.exitCode, 0, reason: '${gen.stderr}');

      final outPath = '${dir.path}/episode.mp4';
      await remuxHlsToMp4(dir.path, outPath);
      expect(File(outPath).existsSync(), isTrue);

      // Verify stream metadata with ffprobe.
      final probe = await Process.run('ffprobe', [
        '-v', 'error',
        '-print_format', 'json',
        '-show_streams',
        '-show_format',
        outPath,
      ]);
      expect(probe.exitCode, 0, reason: '${probe.stderr}');
      final info = jsonDecode('${probe.stdout}') as Map<String, dynamic>;
      final streams = (info['streams'] as List).cast<Map<String, dynamic>>();
      final video = streams.firstWhere((s) => s['codec_type'] == 'video');
      final audio = streams.firstWhere((s) => s['codec_type'] == 'audio');
      expect(video['codec_name'], 'h264');
      expect(video['width'], 320);
      expect(video['height'], 240);
      expect(audio['codec_name'], 'aac');
      expect(audio['sample_rate'], '48000');

      // Verify full decode with zero errors.
      final decode = await Process.run('ffmpeg', [
        '-v', 'error',
        '-i', outPath,
        '-f', 'null',
        '-',
      ]);
      expect(decode.exitCode, 0, reason: '${decode.stderr}');
      expect('${decode.stderr}'.trim(), isEmpty);

      // Verify embedSubtitles works cleanly on the pure-Dart remuxed MP4.
      await embedSubtitles(outPath, [
        (
          'English',
          [
            (
              start: const Duration(milliseconds: 200),
              end: const Duration(milliseconds: 1200),
              text: 'Hello world',
            ),
          ],
        ),
      ]);
      final probeWithSub = await Process.run('ffprobe', [
        '-v', 'error',
        '-print_format', 'json',
        '-show_streams',
        outPath,
      ]);
      final subStreams =
          (jsonDecode('${probeWithSub.stdout}')['streams'] as List)
              .cast<Map<String, dynamic>>();
      expect(subStreams.any((s) => s['codec_type'] == 'subtitle'), isTrue);
    },
    skip: !hasFfmpeg,
  );

  test(
    'remuxes AES-128 encrypted HLS with separate audio rendition into a single MP4',
    () async {
      final dir = await Directory.systemTemp.createTemp('aniview_remux_enc');
      addTearDown(() => dir.delete(recursive: true));

      // Generate video-only TS and audio-only TS.
      final genV = await Process.run('ffmpeg', [
        '-y', '-v', 'error',
        '-f', 'lavfi', '-i', 'testsrc=duration=1:size=320x180:rate=24',
        '-c:v', 'libx264', '-pix_fmt', 'yuv420p',
        '-f', 'mpegts', '${dir.path}/v0.ts',
      ]);
      expect(genV.exitCode, 0, reason: '${genV.stderr}');
      final genA = await Process.run('ffmpeg', [
        '-y', '-v', 'error',
        '-f', 'lavfi', '-i', 'sine=frequency=440:sample_rate=44100:duration=1',
        '-c:a', 'aac', '-ac', '2', '-ar', '44100',
        '-f', 'mpegts', '${dir.path}/a0.ts',
      ]);
      expect(genA.exitCode, 0, reason: '${genA.stderr}');

      // Encrypt video segment with AES-128-CBC (default media-sequence IV = 0).
      final key = Uint8List.fromList(List.generate(16, (i) => i + 1));
      final iv = Uint8List(16); // seq 0
      await File('${dir.path}/key0.bin').writeAsBytes(key);
      final rawV = await File('${dir.path}/v0.ts').readAsBytes();
      await File('${dir.path}/seg00000.ts').writeAsBytes(
        _aesEncrypt(rawV, key, iv),
      );
      await File('${dir.path}/v0.ts').delete();

      await File('${dir.path}/video.m3u8').writeAsString(
        '#EXTM3U\n'
        '#EXT-X-MEDIA-SEQUENCE:0\n'
        '#EXT-X-KEY:METHOD=AES-128,URI="key0.bin"\n'
        '#EXTINF:1.0,\n'
        'seg00000.ts\n'
        '#EXT-X-ENDLIST\n',
      );
      await File('${dir.path}/audio.m3u8').writeAsString(
        '#EXTM3U\n'
        '#EXTINF:1.0,\n'
        'a0.ts\n'
        '#EXT-X-ENDLIST\n',
      );
      await File('${dir.path}/index.m3u8').writeAsString(
        '#EXTM3U\n'
        '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",DEFAULT=YES,URI="audio.m3u8"\n'
        '#EXT-X-STREAM-INF:BANDWIDTH=1000000,AUDIO="a"\n'
        'video.m3u8\n',
      );

      final outPath = '${dir.path}/encrypted.mp4';
      await remuxHlsToMp4(dir.path, outPath);

      final decode = await Process.run('ffmpeg', [
        '-v', 'error',
        '-i', outPath,
        '-f', 'null',
        '-',
      ]);
      expect(decode.exitCode, 0, reason: '${decode.stderr}');
      expect('${decode.stderr}'.trim(), isEmpty);

      final probe = await Process.run('ffprobe', [
        '-v', 'error',
        '-print_format', 'json',
        '-show_streams',
        outPath,
      ]);
      final streams = (jsonDecode('${probe.stdout}')['streams'] as List)
          .cast<Map<String, dynamic>>();
      expect(streams.where((s) => s['codec_type'] == 'video'), hasLength(1));
      expect(streams.where((s) => s['codec_type'] == 'audio'), hasLength(1));
    },
    skip: !hasFfmpeg,
  );
}
