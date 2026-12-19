import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../core/native.dart';
import 'engine.dart';
import 'pcm.dart';

/// Every provider's audio ends up as the pipeline's format: 16-bit mono PCM
/// at [target] Hz. Providers ask for raw PCM or WAV wherever the API allows,
/// so decoding is rare; compressed audio (MP3, Opus, AAC…) goes through
/// Android's own MediaCodec decoder.

class DecodedAudio {
  DecodedAudio(this.samples, this.sampleRate);
  final Int16List samples; // mono
  final int sampleRate;
}

bool isWav(Uint8List b) =>
    b.length >= 12 && b[0] == 0x52 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x46 && b[8] == 0x57 && b[9] == 0x41;

/// Raw little-endian 16-bit PCM bytes, mono or interleaved.
Int16List int16FromBytes(Uint8List b, {int channels = 1}) {
  final n = b.length ~/ 2;
  final bd = ByteData.sublistView(b);
  final s = Int16List(n);
  for (var i = 0; i < n; i++) {
    s[i] = bd.getInt16(i * 2, Endian.little);
  }
  return channels > 1 ? downmix(s, channels) : s;
}

Int16List downmix(Int16List s, int channels) {
  if (channels <= 1) return s;
  final frames = s.length ~/ channels;
  final out = Int16List(frames);
  for (var f = 0; f < frames; f++) {
    var sum = 0;
    for (var c = 0; c < channels; c++) {
      sum += s[f * channels + c];
    }
    out[f] = (sum / channels).round().clamp(-32768, 32767).toInt();
  }
  return out;
}

/// WAV of any common kind: PCM 8/16/24/32-bit, float 32/64-bit,
/// WAVE_FORMAT_EXTENSIBLE, any rate and channel count. Also copes with
/// streaming servers that write 0 or 0xFFFFFFFF as the data size.
DecodedAudio parseWav(Uint8List b) {
  if (!isWav(b)) throw const FormatException('Not a WAV file');
  final bd = ByteData.sublistView(b);
  var pos = 12;
  int? format, channels, rate, bits;
  while (pos + 8 <= b.length) {
    final id = String.fromCharCodes(b.sublist(pos, pos + 4));
    var size = bd.getUint32(pos + 4, Endian.little);
    final body = pos + 8;
    if (id == 'fmt ') {
      format = bd.getUint16(body, Endian.little);
      channels = bd.getUint16(body + 2, Endian.little);
      rate = bd.getUint32(body + 4, Endian.little);
      bits = bd.getUint16(body + 14, Endian.little);
      if (format == 0xFFFE && size >= 26) format = bd.getUint16(body + 24, Endian.little); // extensible: sub-format
    } else if (id == 'data') {
      if (format == null || channels == null || rate == null || bits == null) throw const FormatException('WAV data before fmt');
      if (size == 0 || size == 0xFFFFFFFF || body + size > b.length) size = b.length - body;
      final data = Uint8List.sublistView(b, body, body + size);
      return DecodedAudio(_toInt16(data, format, bits, channels), rate);
    }
    pos = body + size + (size & 1);
  }
  throw const FormatException('WAV has no data chunk');
}

Int16List _toInt16(Uint8List data, int format, int bits, int channels) {
  final bd = ByteData.sublistView(data);
  final bytes = bits ~/ 8;
  final n = data.length ~/ bytes;
  final out = Int16List(n);
  for (var i = 0; i < n; i++) {
    final o = i * bytes;
    double v;
    if (format == 3) {
      v = bits == 64 ? bd.getFloat64(o, Endian.little) : bd.getFloat32(o, Endian.little);
    } else {
      switch (bits) {
        case 8:
          v = (data[o] - 128) / 128.0;
        case 16:
          out[i] = bd.getInt16(o, Endian.little);
          continue;
        case 24:
          var x = data[o] | (data[o + 1] << 8) | (data[o + 2] << 16);
          if (x & 0x800000 != 0) x -= 0x1000000;
          v = x / 8388608.0;
        case 32:
          v = bd.getInt32(o, Endian.little) / 2147483648.0;
        default:
          throw FormatException('Unsupported WAV bit depth $bits');
      }
    }
    out[i] = (v.clamp(-1.0, 1.0) * 32767).round();
  }
  return downmix(out, channels);
}

/// Any audio a provider returned, to mono PCM at its own rate.
///
/// [rawRate]: the bytes are headerless s16le at this rate (what we ask for
/// whenever an API offers it).
Future<DecodedAudio> decodeAudio(Uint8List bytes, {int? rawRate, int rawChannels = 1, String? contentType}) async {
  if (bytes.isEmpty) throw ProviderError(ProviderErrorKind.transient, 'The provider returned no audio');
  if (isWav(bytes)) return parseWav(bytes);
  if (rawRate != null && !_looksCompressed(bytes)) return DecodedAudio(int16FromBytes(bytes, channels: rawChannels), rawRate);
  // Compressed: Android's MediaCodec, iOS's AVAudioFile, or ffmpeg in the desktop app (NativeBridge).
  // Not available elsewhere, where providers are set to PCM/WAV output.
  if (!Platform.isAndroid && !Platform.isIOS && !Platform.isWindows && !Platform.isLinux) {
    throw ProviderError(ProviderErrorKind.badRequest,
        'This provider sent compressed audio (${contentType ?? 'unknown type'}), which this platform cannot decode. Choose WAV or PCM output.');
  }
  final dir = await Directory(p.join(Directory.systemTemp.path, 'bh_decode')).create(recursive: true);
  final stamp = DateTime.now().microsecondsSinceEpoch;
  final inFile = File(p.join(dir.path, 'in_$stamp${_ext(bytes, contentType)}'));
  final outFile = File(p.join(dir.path, 'out_$stamp.pcm'));
  try {
    await inFile.writeAsBytes(bytes, flush: true);
    final r = await Native.decodeAudio(inFile.path, outFile.path);
    final pcm = await outFile.readAsBytes();
    return DecodedAudio(int16FromBytes(pcm, channels: r.channels), r.sampleRate);
  } catch (e) {
    if (e is ProviderError) rethrow;
    throw ProviderError(ProviderErrorKind.badRequest, 'Could not decode the provider\'s audio: $e');
  } finally {
    for (final f in [inFile, outFile]) {
      try {
        if (await f.exists()) await f.delete();
      } catch (_) {}
    }
  }
}

/// Decoded audio at [target] Hz, ready for the pipeline.
Future<PcmAudio> toPipelinePcm(Uint8List bytes, {int? rawRate, String? contentType, int target = 24000, List<WordTiming>? words}) async {
  final d = await decodeAudio(bytes, rawRate: rawRate, contentType: contentType);
  final s = d.sampleRate == target ? d.samples : resample(d.samples, d.sampleRate, target);
  return PcmAudio(s, target, words: words);
}

bool _looksCompressed(Uint8List b) {
  if (b.length < 4) return false;
  if (b[0] == 0x49 && b[1] == 0x44 && b[2] == 0x33) return true; // ID3 (MP3)
  if (b[0] == 0xFF && (b[1] & 0xE0) == 0xE0) return true; // MPEG / ADTS frame sync
  if (b[0] == 0x4F && b[1] == 0x67 && b[2] == 0x67 && b[3] == 0x53) return true; // OggS
  if (b[0] == 0x66 && b[1] == 0x4C && b[2] == 0x61 && b[3] == 0x43) return true; // fLaC
  if (b.length > 8 && b[4] == 0x66 && b[5] == 0x74 && b[6] == 0x79 && b[7] == 0x70) return true; // ftyp (MP4)
  return false;
}

String _ext(Uint8List b, String? ct) {
  final t = (ct ?? '').toLowerCase();
  if (t.contains('mpeg') || t.contains('mp3') || (b[0] == 0x49 && b[1] == 0x44)) return '.mp3';
  if (t.contains('ogg') || t.contains('opus') || b[0] == 0x4F) return '.ogg';
  if (t.contains('flac') || b[0] == 0x66) return '.flac';
  if (t.contains('aac') || t.contains('mp4')) return '.m4a';
  return '.bin';
}
