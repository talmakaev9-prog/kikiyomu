import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// One chapter of encoded audio: an ADTS AAC file and its title.
class AacChapter {
  AacChapter(this.title, this.adtsPath);
  final String title;
  final String adtsPath;
}

class _Frames {
  _Frames(this.sizes, this.offsets, this.headerLens);
  final List<int> sizes; // raw payload sizes
  final List<int> offsets; // offset of each frame (header start) in the ADTS file
  final List<int> headerLens;
  int get bytes => sizes.fold(0, (a, b) => a + b);
}

/// Number of whole ADTS frames in [b], as [M4bWriter] will mux them.
int countAdtsFrames(Uint8List b) => _scanAdts(b).sizes.length;

_Frames _scanAdts(Uint8List b) {
  final sizes = <int>[];
  final offsets = <int>[];
  final hl = <int>[];
  var pos = 0;
  while (pos + 7 <= b.length) {
    if (b[pos] != 0xFF || (b[pos + 1] & 0xF0) != 0xF0) {
      pos++; // resync
      continue;
    }
    final protectionAbsent = b[pos + 1] & 1;
    final frameLen = ((b[pos + 3] & 0x03) << 11) | (b[pos + 4] << 3) | ((b[pos + 5] & 0xE0) >> 5);
    final headerLen = protectionAbsent == 1 ? 7 : 9;
    if (frameLen < headerLen || pos + frameLen > b.length) break;
    sizes.add(frameLen - headerLen);
    offsets.add(pos);
    hl.add(headerLen);
    pos += frameLen;
  }
  return _Frames(sizes, offsets, hl);
}

const _freqs = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350];

class _B {
  final BytesBuilder b = BytesBuilder(copy: false);
  void u8(int v) => b.addByte(v & 0xFF);
  void u16(int v) {
    u8(v >> 8);
    u8(v);
  }

  void u24(int v) {
    u8(v >> 16);
    u8(v >> 8);
    u8(v);
  }

  void u32(int v) {
    final d = ByteData(4)..setUint32(0, v & 0xFFFFFFFF);
    b.add(d.buffer.asUint8List());
  }

  void u64(int v) {
    final d = ByteData(8)..setUint64(0, v);
    b.add(d.buffer.asUint8List());
  }

  void bytes(List<int> x) => b.add(x);
  void str(String s) => b.add(latin1.encode(s));
  void zeros(int n) => b.add(Uint8List(n));
  Uint8List take() => b.takeBytes();
}

Uint8List _box(String type, List<int> payload) {
  final o = _B()
    ..u32(payload.length + 8)
    ..bytes(type.codeUnits.map((c) => c & 0xFF).toList())
    ..bytes(payload);
  return o.take();
}

Uint8List _full(String type, int version, int flags, List<int> payload) {
  final o = _B()
    ..u8(version)
    ..u24(flags)
    ..bytes(payload);
  return _box(type, o.take());
}

Uint8List _cat(List<List<int>> parts) {
  final b = BytesBuilder(copy: false);
  for (final p in parts) {
    b.add(p);
  }
  return b.takeBytes();
}

const _matrix = [0x00010000, 0, 0, 0, 0x00010000, 0, 0, 0, 0x40000000];

/// Pure-Dart MP4 writer: copies AAC frames into one .m4b with chapter markers
/// (Nero chpl plus a QuickTime chapter text track), cover art and tags. No
/// re-encoding, so it takes seconds; appending chapters is the same operation.
class M4bWriter {
  static Future<({int durationMs, List<int> chapterStartMs})> write({
    required String outPath,
    required List<AacChapter> chapters,
    required int sampleRate,
    int channels = 1,
    int bitrate = 64000,
    String title = '',
    String artist = '',
    String album = '',
    Uint8List? cover,
  }) async {
    final freqIdx = _freqs.indexOf(sampleRate);
    if (freqIdx < 0) throw ArgumentError('Unsupported sample rate $sampleRate');

    // Pass 1: frame sizes per chapter.
    final frames = <_Frames>[];
    for (final c in chapters) {
      frames.add(_scanAdts(await File(c.adtsPath).readAsBytes()));
    }
    final totalFrames = frames.fold<int>(0, (a, f) => a + f.sizes.length);
    if (totalFrames == 0) throw StateError('No audio frames');
    final audioDur = totalFrames * 1024; // in sampleRate units
    final durationMs = audioDur * 1000 ~/ sampleRate;
    final chapterStarts = <int>[]; // in samples
    var acc = 0;
    for (final f in frames) {
      chapterStarts.add(acc);
      acc += f.sizes.length * 1024;
    }
    final chapterStartMs = chapterStarts.map((s) => s * 1000 ~/ sampleRate).toList();

    // Text samples for the chapter track.
    final textSamples = <Uint8List>[];
    for (final c in chapters) {
      final t = utf8.encode(c.title);
      final t2 = t.length > 1000 ? t.sublist(0, 1000) : t;
      final o = _B()
        ..u16(t2.length)
        ..bytes(t2)
        ..u32(12)
        ..str('encd')
        ..u32(0x00000100);
      textSamples.add(o.take());
    }
    final textBytes = textSamples.fold<int>(0, (a, s) => a + s.length);

    final ftyp = _box('ftyp', _cat([latin1.encode('M4B '), [0, 0, 2, 0], latin1.encode('M4B M4A mp42isom')]));

    Uint8List buildMoov(int mdatDataStart) {
      // Audio chunk offsets: one chunk per chapter, contiguous in mdat.
      final audioOffsets = <int>[];
      var off = mdatDataStart;
      for (final f in frames) {
        audioOffsets.add(off);
        off += f.bytes;
      }
      final textOffset = off;

      Uint8List mvhd() {
        final o = _B()
          ..u32(0)
          ..u32(0)
          ..u32(1000)
          ..u32(durationMs)
          ..u32(0x00010000)
          ..u16(0x0100)
          ..zeros(10);
        for (final m in _matrix) {
          o.u32(m);
        }
        o
          ..zeros(24)
          ..u32(3);
        return _full('mvhd', 0, 0, o.take());
      }

      Uint8List tkhd(int trackId, int flags, bool audio) {
        final o = _B()
          ..u32(0)
          ..u32(0)
          ..u32(trackId)
          ..u32(0)
          ..u32(durationMs)
          ..zeros(8)
          ..u16(0)
          ..u16(0)
          ..u16(audio ? 0x0100 : 0)
          ..u16(0);
        for (final m in _matrix) {
          o.u32(m);
        }
        o
          ..u32(0)
          ..u32(0);
        return _full('tkhd', 0, flags, o.take());
      }

      Uint8List mdhd(int timescale, int duration) {
        final big = duration > 0xFFFFFFFF;
        final o = _B();
        if (big) {
          o
            ..u64(0)
            ..u64(0)
            ..u32(timescale)
            ..u64(duration);
        } else {
          o
            ..u32(0)
            ..u32(0)
            ..u32(timescale)
            ..u32(duration);
        }
        o
          ..u16(0x55C4) // 'und'
          ..u16(0);
        return _full('mdhd', big ? 1 : 0, 0, o.take());
      }

      Uint8List hdlr(String type, String name) {
        final o = _B()
          ..u32(0)
          ..str(type)
          ..zeros(12)
          ..bytes(utf8.encode(name))
          ..u8(0);
        return _full('hdlr', 0, 0, o.take());
      }

      Uint8List dinf() => _box('dinf', _full('dref', 0, 0, _cat([[0, 0, 0, 1], _full('url ', 0, 1, const [])])));

      Uint8List co64(List<int> offsets) {
        final o = _B()..u32(offsets.length);
        for (final x in offsets) {
          o.u64(x);
        }
        return _full('co64', 0, 0, o.take());
      }

      // ---- audio track
      final asc = [(2 << 3) | (freqIdx >> 1), ((freqIdx & 1) << 7) | (channels << 3)];
      final dsi = [0x05, asc.length, ...asc];
      final dcd = _B()
        ..u8(0x40)
        ..u8(0x15)
        ..u24(6144)
        ..u32(bitrate)
        ..u32(bitrate)
        ..bytes(dsi);
      final dcdBytes = dcd.take();
      final esBody = _B()
        ..u16(1)
        ..u8(0)
        ..u8(0x04)
        ..u8(dcdBytes.length)
        ..bytes(dcdBytes)
        ..bytes(const [0x06, 0x01, 0x02]);
      final esBytes = esBody.take();
      final esds = _full('esds', 0, 0, _cat([
        [0x03, esBytes.length],
        esBytes,
      ]));
      final mp4a = _B()
        ..zeros(6)
        ..u16(1)
        ..zeros(8)
        ..u16(channels)
        ..u16(16)
        ..u16(0)
        ..u16(0)
        ..u32(sampleRate << 16)
        ..bytes(esds);
      final stsdA = _full('stsd', 0, 0, _cat([
        [0, 0, 0, 1],
        _box('mp4a', mp4a.take()),
      ]));
      final sttsA = _full('stts', 0, 0, (_B()
            ..u32(1)
            ..u32(totalFrames)
            ..u32(1024))
          .take());
      final stscA = _B()..u32(frames.length);
      for (var i = 0; i < frames.length; i++) {
        stscA
          ..u32(i + 1)
          ..u32(frames[i].sizes.length)
          ..u32(1);
      }
      final stszA = _B()
        ..u32(0)
        ..u32(totalFrames);
      for (final f in frames) {
        for (final s in f.sizes) {
          stszA.u32(s);
        }
      }
      final stblA = _box('stbl', _cat([
        stsdA,
        sttsA,
        _full('stsc', 0, 0, stscA.take()),
        _full('stsz', 0, 0, stszA.take()),
        co64(audioOffsets),
      ]));
      final minfA = _box('minf', _cat([_full('smhd', 0, 0, const [0, 0, 0, 0]), dinf(), stblA]));
      final mdiaA = _box('mdia', _cat([mdhd(sampleRate, audioDur), hdlr('soun', 'SoundHandler'), minfA]));
      final tref = _box('tref', _box('chap', [0, 0, 0, 2]));
      final trakA = _box('trak', _cat([tkhd(1, 3, true), tref, mdiaA]));

      // ---- chapter text track
      final textEntry = _B()
        ..zeros(6)
        ..u16(1)
        ..u32(0) // display flags
        ..u32(1) // justification
        ..zeros(6) // background colour
        ..zeros(8) // default text box
        ..zeros(8) // reserved
        ..u16(0) // font number
        ..u16(0) // font face
        ..u8(0)
        ..u16(0)
        ..zeros(6) // foreground colour
        ..u8(0); // empty font name
      final stsdT = _full('stsd', 0, 0, _cat([
        [0, 0, 0, 1],
        _box('text', textEntry.take()),
      ]));
      final sttsT = _B()..u32(chapters.length);
      for (var i = 0; i < frames.length; i++) {
        sttsT
          ..u32(1)
          ..u32(frames[i].sizes.length * 1024);
      }
      final stszT = _B()
        ..u32(0)
        ..u32(textSamples.length);
      for (final s in textSamples) {
        stszT.u32(s.length);
      }
      final stblT = _box('stbl', _cat([
        stsdT,
        _full('stts', 0, 0, sttsT.take()),
        _full('stsc', 0, 0, (_B()
              ..u32(1)
              ..u32(1)
              ..u32(textSamples.length)
              ..u32(1))
            .take()),
        _full('stsz', 0, 0, stszT.take()),
        co64([textOffset]),
      ]));
      final gmin = _full('gmin', 0, 0, (_B()
            ..u16(0x40)
            ..u16(0x8000)
            ..u16(0x8000)
            ..u16(0x8000)
            ..u16(0)
            ..u16(0))
          .take());
      final textAtom = (_B()
            ..u32(0x2C)
            ..str('text')
            ..u16(0x01)
            ..u32(0)
            ..u32(0)
            ..u32(0)
            ..u32(0x01)
            ..u32(0)
            ..u32(0)
            ..u32(0)
            ..u32(0x00004000)
            ..u16(0))
          .take();
      final gmhd = _box('gmhd', _cat([gmin, textAtom]));
      final minfT = _box('minf', _cat([gmhd, dinf(), stblT]));
      final mdiaT = _box('mdia', _cat([mdhd(sampleRate, audioDur), hdlr('text', 'ChapterHandler'), minfT]));
      final trakT = _box('trak', _cat([tkhd(2, 2, false), mdiaT]));

      // ---- udta: Nero chapters + iTunes tags
      final chpl = _B()
        ..u8(1)
        ..u24(0)
        ..u32(0)
        ..u8(chapters.length > 255 ? 255 : chapters.length);
      for (var i = 0; i < chapters.length && i < 255; i++) {
        final t = utf8.encode(chapters[i].title);
        final t2 = t.length > 255 ? t.sublist(0, 255) : t;
        chpl
          ..u64(chapterStarts[i] * 10000000 ~/ sampleRate)
          ..u8(t2.length)
          ..bytes(t2);
      }
      Uint8List item(List<int> name, int type, List<int> data) {
        final d = _B()
          ..u32(type)
          ..u32(0)
          ..bytes(data);
        final o = _B()
          ..u32(8 + 8 + d.b.length)
          ..bytes(name);
        final dd = d.take();
        o
          ..u32(dd.length + 8)
          ..str('data')
          ..bytes(dd);
        return o.take();
      }

      final ilst = _cat([
        if (title.isNotEmpty) item([0xA9, 0x6E, 0x61, 0x6D], 1, utf8.encode(title)),
        if (artist.isNotEmpty) item([0xA9, 0x41, 0x52, 0x54], 1, utf8.encode(artist)),
        if (album.isNotEmpty) item([0xA9, 0x61, 0x6C, 0x62], 1, utf8.encode(album)),
        item([0xA9, 0x67, 0x65, 0x6E], 1, utf8.encode('Audiobook')),
        item(latin1.encode('stik'), 21, const [2]),
        if (cover != null) item(latin1.encode('covr'), cover[0] == 0x89 ? 14 : 13, cover),
      ]);
      final metaHdlr = _full('hdlr', 0, 0, _cat([
        [0, 0, 0, 0],
        latin1.encode('mdir'),
        latin1.encode('appl'),
        Uint8List(8),
        [0],
      ]));
      final meta = _full('meta', 0, 0, _cat([metaHdlr, _box('ilst', ilst)]));
      final udta = _box('udta', _cat([_box('chpl', chpl.take()), meta]));

      return _box('moov', _cat([mvhd(), trakA, trakT, udta]));
    }

    final moovSize = buildMoov(0).length;
    final mdatHeader = 16;
    final dataStart = ftyp.length + moovSize + mdatHeader;
    final moov = buildMoov(dataStart);
    assert(moov.length == moovSize);
    final audioBytes = frames.fold<int>(0, (a, f) => a + f.bytes);
    final mdatSize = mdatHeader + audioBytes + textBytes;

    final tmp = File('$outPath.part');
    await tmp.parent.create(recursive: true);
    final sink = tmp.openWrite();
    sink.add(ftyp);
    sink.add(moov);
    sink.add((_B()
          ..u32(1)
          ..str('mdat')
          ..u64(mdatSize))
        .take());
    for (var c = 0; c < chapters.length; c++) {
      final data = await File(chapters[c].adtsPath).readAsBytes();
      final f = frames[c];
      for (var i = 0; i < f.sizes.length; i++) {
        final start = f.offsets[i] + f.headerLens[i];
        sink.add(Uint8List.sublistView(data, start, start + f.sizes[i]));
      }
      await sink.flush();
    }
    for (final s in textSamples) {
      sink.add(s);
    }
    await sink.flush();
    await sink.close();
    final out = File(outPath);
    if (await out.exists()) await out.delete();
    await tmp.rename(outPath);
    return (durationMs: durationMs, chapterStartMs: chapterStartMs);
  }
}
