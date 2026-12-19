import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:xml/xml.dart';

import '../core/xml_util.dart';
import '../epub/epub.dart';

/// Fast content hash: SHA-256 over size + first 1 MB + last 1 MB, so the same
/// book matches on two devices whatever its path.
Future<String> contentHash(String path) async {
  final f = File(path);
  final size = await f.length();
  final raf = await f.open();
  try {
    const mb = 1024 * 1024;
    final head = await raf.read(size < mb ? size : mb);
    Uint8List tail = Uint8List(0);
    if (size > mb) {
      await raf.setPosition(size > 2 * mb ? size - mb : mb);
      tail = await raf.read(mb);
    }
    final sizeBytes = ByteData(8)..setUint64(0, size);
    final digest = sha256.convert([...sizeBytes.buffer.asUint8List(), ...head, ...tail]);
    return digest.toString();
  } finally {
    await raf.close();
  }
}

class BookMeta {
  String title = '';
  String author = '';
  String language = '';
  String? description;
  String? series;
  double? seriesIndex;
  Uint8List? cover;
  String coverExt = 'jpg';
  int? wordCount;
  String? source;
}

enum DetectedFormat { epub, mobi, azw3, fb2, fbz, cbz, pdf, txt, md, html, m4b, mp3, kfx, topaz, unknown }

class FormatException2 implements Exception {
  FormatException2(this.message);
  final String message;
  @override
  String toString() => message;
}

Future<DetectedFormat> detectFormat(String path) async {
  final ext = p.extension(path).toLowerCase();
  final raf = await File(path).open();
  Uint8List head;
  try {
    head = await raf.read(128);
  } finally {
    await raf.close();
  }
  bool startsWith(String s) {
    final b = ascii.encode(s);
    if (head.length < b.length) return false;
    for (var i = 0; i < b.length; i++) {
      if (head[i] != b[i]) return false;
    }
    return true;
  }

  if (startsWith('CONT') || ext == '.kfx' || ext == '.kfx-zip') return DetectedFormat.kfx;
  if (startsWith('TPZ') || ext == '.tpz') return DetectedFormat.topaz;
  if (startsWith('%PDF')) return DetectedFormat.pdf;
  final isZip = head.length > 4 && head[0] == 0x50 && head[1] == 0x4B && head[2] == 0x03 && head[3] == 0x04;
  if (isZip) {
    if (ext == '.cbz') return DetectedFormat.cbz;
    if (ext == '.fbz' || path.toLowerCase().endsWith('.fb2.zip')) return DetectedFormat.fbz;
    return DetectedFormat.epub;
  }
  // PDB header: type/creator at offset 60.
  if (head.length >= 68) {
    final tc = ascii.decode(head.sublist(60, 68), allowInvalid: true);
    if (tc == 'BOOKMOBI') return ext == '.azw3' ? DetectedFormat.azw3 : DetectedFormat.mobi;
    if (tc == 'TEXtREAd') return DetectedFormat.mobi;
  }
  if (head.length > 8 && head[4] == 0x66 && head[5] == 0x74 && head[6] == 0x79 && head[7] == 0x70) {
    return DetectedFormat.m4b; // ISO BMFF (m4a/m4b/mp4)
  }
  if (startsWith('ID3') || ext == '.mp3') return DetectedFormat.mp3;
  if (ext == '.fb2') return DetectedFormat.fb2;
  if (ext == '.md' || ext == '.markdown') return DetectedFormat.md;
  if (ext == '.html' || ext == '.htm' || ext == '.xhtml') return DetectedFormat.html;
  if (ext == '.txt') return DetectedFormat.txt;
  final s = utf8.decode(head, allowMalformed: true);
  if (s.contains('<FictionBook')) return DetectedFormat.fb2;
  if (s.toLowerCase().contains('<html')) return DetectedFormat.html;
  return DetectedFormat.unknown;
}

// ------------------------------------------------------------------- EPUB

BookMeta epubMeta(Uint8List bytes) {
  final e = EpubFile.open(bytes);
  if (e.encrypted) {
    throw FormatException2('This EPUB is DRM-protected (Adobe or similar). Kikiyomu does not remove DRM.');
  }
  final m = BookMeta()
    ..title = e.meta.title
    ..author = e.meta.authors.join(', ')
    ..language = e.meta.language
    ..description = e.meta.description
    ..series = e.meta.series
    ..seriesIndex = e.meta.seriesIndex
    ..cover = e.meta.coverBytes
    ..coverExt = e.meta.coverMime == 'image/png' ? 'png' : 'jpg'
    ..source = e.meta.source;
  try {
    m.wordCount = e.wordCount();
  } catch (_) {}
  return m;
}

// ------------------------------------------------------------------- MOBI

/// Reads title/author/language/cover from PDB + MOBI header + EXTH.
BookMeta mobiMeta(Uint8List b) {
  final bd = ByteData.sublistView(b);
  final m = BookMeta();
  m.title = latin1.decode(b.sublist(0, 32)).replaceAll('\x00', '').replaceAll('_', ' ').trim();
  final numRecords = bd.getUint16(76);
  if (numRecords == 0) return m;
  int recOffset(int i) => bd.getUint32(78 + i * 8);
  final r0 = recOffset(0);
  final compression = bd.getUint16(r0);
  final encryption = bd.getUint16(r0 + 12);
  if (encryption != 0) {
    throw FormatException2('This Kindle book is DRM-protected. Kikiyomu does not remove DRM; '
        'only DRM-free MOBI/AZW3 files can be read.');
  }
  if (compression == 17480) {
    // HUFF/CDIC: still readable by foliate-js.
  }
  final mobiMagic = ascii.decode(b.sublist(r0 + 16, r0 + 20), allowInvalid: true);
  if (mobiMagic != 'MOBI') return m;
  final headerLen = bd.getUint32(r0 + 20);
  final textEncoding = bd.getUint32(r0 + 28);
  final fullNameOffset = bd.getUint32(r0 + 84);
  final fullNameLen = bd.getUint32(r0 + 88);
  final locale = bd.getUint32(r0 + 92);
  final firstImage = bd.getUint32(r0 + 108);
  final exthFlags = bd.getUint32(r0 + 128);
  final dec = textEncoding == 65001 ? (List<int> x) => utf8.decode(x, allowMalformed: true) : (List<int> x) => latin1.decode(x);
  if (fullNameLen > 0 && r0 + fullNameOffset + fullNameLen <= b.length) {
    m.title = dec(b.sublist(r0 + fullNameOffset, r0 + fullNameOffset + fullNameLen)).trim();
  }
  m.language = _mobiLang(locale & 0xFF);
  int? coverOffset;
  if ((exthFlags & 0x40) != 0) {
    final ex = r0 + 16 + headerLen;
    if (ascii.decode(b.sublist(ex, ex + 4), allowInvalid: true) == 'EXTH') {
      final count = bd.getUint32(ex + 8);
      var pos = ex + 12;
      final authors = <String>[];
      for (var i = 0; i < count && pos + 8 <= b.length; i++) {
        final type = bd.getUint32(pos);
        final len = bd.getUint32(pos + 4);
        if (len < 8 || pos + len > b.length) break;
        final data = b.sublist(pos + 8, pos + len);
        switch (type) {
          case 100:
            authors.add(dec(data).trim());
          case 103:
            m.description = dec(data).replaceAll(RegExp(r'<[^>]+>'), '').trim();
          case 201:
            if (data.length >= 4) coverOffset = ByteData.sublistView(data).getUint32(0);
          case 503:
            m.title = dec(data).trim();
          case 524:
            m.language = dec(data).trim();
        }
        pos += len;
      }
      if (authors.isNotEmpty) m.author = authors.join(', ');
    }
  }
  if (coverOffset != null && firstImage != 0xFFFFFFFF) {
    final idx = firstImage + coverOffset!;
    if (idx < numRecords) {
      final start = recOffset(idx);
      final end = idx + 1 < numRecords ? recOffset(idx + 1) : b.length;
      if (end > start && end <= b.length) {
        m.cover = Uint8List.fromList(b.sublist(start, end));
        m.coverExt = (m.cover!.length > 3 && m.cover![0] == 0x89) ? 'png' : 'jpg';
      }
    }
  }
  return m;
}

String _mobiLang(int code) => switch (code) {
      9 => 'en',
      25 => 'ru',
      17 => 'ja',
      4 => 'zh',
      7 => 'de',
      12 => 'fr',
      10 => 'es',
      16 => 'it',
      _ => '',
    };

// -------------------------------------------------------------------- FB2

BookMeta fb2Meta(Uint8List bytes) {
  final text = utf8.decode(bytes, allowMalformed: true);
  final m = BookMeta();
  final doc = XmlDocument.parse(text);
  final ti = firstDescendant(doc, 'title-info');
  if (ti != null) {
    m.title = textOf(firstChild(ti, 'book-title'));
    final authors = <String>[];
    for (final a in childrenNamed(ti, 'author')) {
      final parts = [textOf(firstChild(a, 'first-name')), textOf(firstChild(a, 'middle-name')), textOf(firstChild(a, 'last-name'))]
          .where((s) => s.isNotEmpty)
          .join(' ');
      final nick = textOf(firstChild(a, 'nickname'));
      authors.add(parts.isNotEmpty ? parts : nick);
    }
    m.author = authors.where((s) => s.isNotEmpty).join(', ');
    m.language = textOf(firstChild(ti, 'lang'));
    final ann = firstChild(ti, 'annotation');
    if (ann != null) m.description = ann.innerText.replaceAll(RegExp(r'\s+'), ' ').trim();
    final seq = firstChild(ti, 'sequence');
    if (seq != null) {
      m.series = attr(seq, 'name');
      m.seriesIndex = double.tryParse(attr(seq, 'number') ?? '');
    }
    final cp = firstChild(ti, 'coverpage');
    final img = cp == null ? null : firstDescendant(cp, 'image');
    final href = img == null ? null : attr(img, 'href');
    if (href != null) {
      final id = href.replaceFirst('#', '');
      for (final bin in descendantsNamed(doc, 'binary')) {
        if (attr(bin, 'id') == id) {
          try {
            m.cover = base64.decode(bin.innerText.replaceAll(RegExp(r'\s'), ''));
            m.coverExt = (attr(bin, 'content-type') ?? '').contains('png') ? 'png' : 'jpg';
          } catch (_) {}
        }
      }
    }
  }
  return m;
}

BookMeta fbzMeta(Uint8List bytes) {
  final a = ZipDecoder().decodeBytes(bytes);
  for (final f in a.files) {
    if (f.isFile && f.name.toLowerCase().endsWith('.fb2')) {
      return fb2Meta(Uint8List.fromList(f.content as List<int>));
    }
  }
  return BookMeta();
}

// -------------------------------------------------------------------- CBZ

BookMeta cbzMeta(Uint8List bytes, String fileName) {
  final m = BookMeta()..title = p.basenameWithoutExtension(fileName);
  final a = ZipDecoder().decodeBytes(bytes);
  final images = a.files
      .where((f) => f.isFile && RegExp(r'\.(jpe?g|png|webp)$', caseSensitive: false).hasMatch(f.name))
      .toList()
    ..sort((x, y) => x.name.compareTo(y.name));
  if (images.isNotEmpty) {
    m.cover = Uint8List.fromList(images.first.content as List<int>);
    m.coverExt = images.first.name.toLowerCase().endsWith('.png') ? 'png' : 'jpg';
  }
  return m;
}

// -------------------------------------------------------------------- PDF

/// Title/author from the PDF Info dictionary when stored as plain strings.
Future<BookMeta> pdfMeta(String path) async {
  final m = BookMeta()..title = p.basenameWithoutExtension(path);
  final f = File(path);
  final size = await f.length();
  final raf = await f.open();
  try {
    final chunks = <Uint8List>[];
    chunks.add(await raf.read(size < 65536 ? size : 65536));
    if (size > 65536) {
      await raf.setPosition(size - 65536);
      chunks.add(await raf.read(65536));
    }
    for (final c in chunks) {
      final s = latin1.decode(c);
      final t = RegExp(r'/Title\s*\(((?:\\.|[^\\)])*)\)').firstMatch(s);
      final a = RegExp(r'/Author\s*\(((?:\\.|[^\\)])*)\)').firstMatch(s);
      String clean(String x) => x.replaceAll(RegExp(r'\\(.)'), r'$1').trim();
      if (t != null && !t.group(1)!.startsWith('þÿ')) {
        final v = clean(t.group(1)!);
        if (v.isNotEmpty) m.title = v;
      }
      if (a != null && !a.group(1)!.startsWith('þÿ')) m.author = clean(a.group(1)!);
    }
  } catch (_) {
  } finally {
    await raf.close();
  }
  return m;
}

// ----------------------------------------------------------------- MP4/M4B

class Mp4Tags {
  String? title;
  String? artist;
  String? album;
  Uint8List? cover;
  int durationMs = 0;
}

/// Reads ilst tags and duration from an MP4/M4B (only the moov atom is read).
Future<Mp4Tags> readMp4Tags(String path) async {
  final tags = Mp4Tags();
  final raf = await File(path).open();
  try {
    final len = await raf.length();
    var pos = 0;
    while (pos + 8 <= len) {
      await raf.setPosition(pos);
      final h = await raf.read(16);
      if (h.length < 8) break;
      final hd = ByteData.sublistView(h);
      var size = hd.getUint32(0);
      final type = ascii.decode(h.sublist(4, 8), allowInvalid: true);
      var headerLen = 8;
      if (size == 1 && h.length >= 16) {
        size = hd.getUint64(8);
        headerLen = 16;
      } else if (size == 0) {
        size = len - pos;
      }
      if (size < headerLen) break;
      if (type == 'moov') {
        await raf.setPosition(pos + headerLen);
        final moov = await raf.read(size - headerLen);
        _parseMoovTags(moov, tags);
        break;
      }
      pos += size;
    }
  } finally {
    await raf.close();
  }
  return tags;
}

void _parseMoovTags(Uint8List moov, Mp4Tags tags) {
  final bd = ByteData.sublistView(moov);
  void walk(int start, int end, List<String> pathTypes) {
    var pos = start;
    while (pos + 8 <= end) {
      final size = bd.getUint32(pos);
      final type = latin1.decode(moov.sublist(pos + 4, pos + 8));
      if (size < 8 || pos + size > end) break;
      final body = pos + 8;
      switch (type) {
        case 'mvhd':
          final version = moov[body];
          if (version == 1) {
            final ts = bd.getUint32(body + 20);
            final dur = bd.getUint64(body + 24);
            if (ts > 0) tags.durationMs = dur * 1000 ~/ ts;
          } else {
            final ts = bd.getUint32(body + 12);
            final dur = bd.getUint32(body + 16);
            if (ts > 0) tags.durationMs = dur * 1000 ~/ ts;
          }
        case 'udta':
        case 'ilst':
          walk(body, pos + size, [...pathTypes, type]);
        case 'meta':
          walk(body + 4, pos + size, [...pathTypes, type]);
        default:
          if (pathTypes.isNotEmpty && pathTypes.last == 'ilst') {
            // item atom containing a 'data' atom
            var q = body;
            while (q + 16 <= pos + size) {
              final dsize = bd.getUint32(q);
              final dtype = latin1.decode(moov.sublist(q + 4, q + 8));
              if (dsize < 16 || q + dsize > pos + size) break;
              if (dtype == 'data') {
                final payload = moov.sublist(q + 16, q + dsize);
                switch (type) {
                  case '©nam':
                    tags.title = utf8.decode(payload, allowMalformed: true);
                  case '©ART':
                  case 'aART':
                    tags.artist ??= utf8.decode(payload, allowMalformed: true);
                  case '©alb':
                    tags.album = utf8.decode(payload, allowMalformed: true);
                  case 'covr':
                    tags.cover ??= Uint8List.fromList(payload);
                }
              }
              q += dsize;
            }
          }
      }
      pos += size;
    }
  }

  walk(0, moov.length, const []);
}

// -------------------------------------------------------------------- ID3

class Id3Tags {
  String? title;
  String? artist;
  String? album;
  Uint8List? cover;
  int? track;
}

Future<Id3Tags> readId3(String path) async {
  final t = Id3Tags();
  final raf = await File(path).open();
  try {
    final h = await raf.read(10);
    if (h.length < 10 || ascii.decode(h.sublist(0, 3), allowInvalid: true) != 'ID3') return t;
    final ver = h[3];
    final size = ((h[6] & 0x7F) << 21) | ((h[7] & 0x7F) << 14) | ((h[8] & 0x7F) << 7) | (h[9] & 0x7F);
    final body = await raf.read(size);
    var pos = 0;
    while (pos + 10 <= body.length) {
      final id = latin1.decode(body.sublist(pos, pos + 4));
      if (id.codeUnitAt(0) == 0) break;
      final bd = ByteData.sublistView(body);
      final fsize = ver == 4
          ? ((body[pos + 4] & 0x7F) << 21) | ((body[pos + 5] & 0x7F) << 14) | ((body[pos + 6] & 0x7F) << 7) | (body[pos + 7] & 0x7F)
          : bd.getUint32(pos + 4);
      if (fsize <= 0 || pos + 10 + fsize > body.length) break;
      final data = body.sublist(pos + 10, pos + 10 + fsize);
      String txt() => _id3Text(data);
      switch (id) {
        case 'TIT2':
          t.title = txt();
        case 'TPE1':
          t.artist = txt();
        case 'TALB':
          t.album = txt();
        case 'TRCK':
          t.track = int.tryParse(txt().split('/').first.trim());
        case 'APIC':
          t.cover ??= _apic(data);
      }
      pos += 10 + fsize;
    }
  } catch (_) {
  } finally {
    await raf.close();
  }
  return t;
}

String _id3Text(Uint8List d) {
  if (d.isEmpty) return '';
  final enc = d[0];
  final b = d.sublist(1);
  String s;
  switch (enc) {
    case 1:
    case 2:
      final units = <int>[];
      var i = 0;
      var be = enc == 2;
      if (b.length >= 2 && b[0] == 0xFF && b[1] == 0xFE) {
        be = false;
        i = 2;
      } else if (b.length >= 2 && b[0] == 0xFE && b[1] == 0xFF) {
        be = true;
        i = 2;
      }
      for (; i + 1 < b.length; i += 2) {
        units.add(be ? (b[i] << 8) | b[i + 1] : (b[i + 1] << 8) | b[i]);
      }
      s = String.fromCharCodes(units);
    case 3:
      s = utf8.decode(b, allowMalformed: true);
    default:
      s = latin1.decode(b);
  }
  return s.replaceAll('\x00', '').trim();
}

Uint8List? _apic(Uint8List d) {
  try {
    final enc = d[0];
    var i = 1;
    while (i < d.length && d[i] != 0) {
      i++; // mime
    }
    i++; // null
    i++; // picture type
    if (enc == 1 || enc == 2) {
      while (i + 1 < d.length && !(d[i] == 0 && d[i + 1] == 0)) {
        i += 2;
      }
      i += 2;
    } else {
      while (i < d.length && d[i] != 0) {
        i++;
      }
      i++;
    }
    return Uint8List.fromList(d.sublist(i));
  } catch (_) {
    return null;
  }
}
