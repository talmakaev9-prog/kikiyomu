import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../app_state.dart';
import '../audio/audiobook_pack.dart';
import '../core/cover_gen.dart';
import '../core/models.dart';
import '../core/paths.dart';
import 'metadata.dart';
import 'text_to_epub.dart';

class ImportResult {
  ImportResult({this.book, this.error, this.duplicate = false});
  final Book? book;
  final String? error;
  final bool duplicate;
}

const kImportMimeTypes = [
  'application/epub+zip',
  'application/x-mobipocket-ebook',
  'application/vnd.amazon.ebook',
  'application/x-fictionbook+xml',
  'application/vnd.comicbook+zip',
  'application/pdf',
  'text/plain',
  'text/markdown',
  'text/html',
  'audio/mp4',
  'audio/x-m4b',
  'audio/mpeg',
  'application/zip',
  'application/octet-stream',
];

/// Brings files into the library: identifies them by content hash, reads
/// metadata and covers, declines DRM and KFX with a clear message, and files
/// them under books/<Author>/<Title>/.
class Importer {
  Importer(this.app);
  final AppServices app;

  LibraryPaths get paths => app.paths;

  Future<String> hashFor(String path) => contentHash(path);

  Future<ImportResult> importFile(String srcPath, {bool inPlace = false, String? languageHint}) async {
    try {
      // An exported audiobook ZIP (would otherwise be taken for an EPUB).
      if (await AudiobookPack.isPack(srcPath)) {
        final r = await AudiobookPack(app).import(srcPath);
        if (!inPlace) await _deleteIfIncoming(srcPath); // a shared ZIP's temporary copy
        return r;
      }
      final fmt = await detectFormat(srcPath);
      switch (fmt) {
        case DetectedFormat.kfx:
          return ImportResult(
            error: '${p.basename(srcPath)} is a KFX file. KFX is Amazon\'s proprietary format and cannot be read on '
                'the phone. Convert it to AZW3 or EPUB with Calibre (with the KFX Input plugin) for DRM-free books you own.',
          );
        case DetectedFormat.topaz:
          return ImportResult(error: '${p.basename(srcPath)} is an old Topaz Kindle file, which is not supported.');
        case DetectedFormat.unknown:
          return ImportResult(error: '${p.basename(srcPath)}: unsupported file type.');
        default:
          break;
      }

      final hash = await contentHash(srcPath);
      final existing = app.db.first('SELECT * FROM books WHERE hash=?', [hash]);
      if (existing != null) {
        if (!inPlace) await _deleteIfIncoming(srcPath);
        return ImportResult(book: app.library.bookById(existing['id'] as int), duplicate: true);
      }

      final size = await File(srcPath).length();
      final baseName = p.basenameWithoutExtension(srcPath).replaceFirst(RegExp(r'^\d{10,}_'), '');
      BookMeta meta;
      var format = fmt.name;
      var kind = 'ebook';
      Uint8List? convertedEpub;

      switch (fmt) {
        case DetectedFormat.epub:
          meta = epubMeta(await File(srcPath).readAsBytes());
        case DetectedFormat.mobi:
        case DetectedFormat.azw3:
          meta = mobiMeta(await File(srcPath).readAsBytes());
        case DetectedFormat.fb2:
          meta = fb2Meta(await File(srcPath).readAsBytes());
        case DetectedFormat.fbz:
          meta = fbzMeta(await File(srcPath).readAsBytes());
        case DetectedFormat.cbz:
          meta = cbzMeta(await File(srcPath).readAsBytes(), srcPath);
        case DetectedFormat.pdf:
          meta = await pdfMeta(srcPath);
        case DetectedFormat.m4b:
          final t = await readMp4Tags(srcPath);
          meta = BookMeta()
            ..title = t.title ?? t.album ?? baseName
            ..author = t.artist ?? ''
            ..cover = t.cover;
          if (meta.cover != null && meta.cover!.length > 3 && meta.cover![0] == 0x89) meta.coverExt = 'png';
          kind = 'audio';
          format = 'm4b';
        case DetectedFormat.mp3:
          final t = await readId3(srcPath);
          meta = BookMeta()
            ..title = t.album ?? t.title ?? baseName
            ..author = t.artist ?? ''
            ..cover = t.cover;
          kind = 'audio';
          format = 'mp3';
        case DetectedFormat.txt:
        case DetectedFormat.md:
        case DetectedFormat.html:
          meta = BookMeta()
            ..title = baseName
            ..author = ''
            ..language = languageHint ?? '';
          final bytes = await File(srcPath).readAsBytes();
          if (meta.language.isEmpty) meta.language = guessLanguage(decodeText(bytes.length > 20000 ? bytes.sublist(0, 20000) : bytes));
          final cover = await generateCover(meta.title, meta.author.isEmpty ? ' ' : meta.author);
          meta.cover = cover;
          meta.coverExt = 'png';
          convertedEpub = fmt == DetectedFormat.html
              ? htmlToEpub(bytes: bytes, fallbackTitle: baseName, author: meta.author, language: meta.language, cover: cover)
              : textToEpub(
                  bytes: bytes,
                  title: meta.title,
                  author: meta.author.isEmpty ? 'Unknown' : meta.author,
                  language: meta.language,
                  markdown: fmt == DetectedFormat.md,
                  cover: cover,
                );
          format = 'epub';
        default:
          return ImportResult(error: 'Unsupported file');
      }

      if (meta.title.trim().isEmpty) meta.title = baseName;
      if (meta.author.trim().isEmpty) meta.author = 'Unknown';
      if (meta.language.isEmpty) meta.language = languageHint ?? '';

      // Place the file.
      String destPath;
      if (inPlace && convertedEpub == null) {
        destPath = srcPath;
      } else {
        final dir = p.join(paths.books, safeName(meta.author, max: 60), safeName(meta.title, max: 80));
        await Directory(dir).create(recursive: true);
        final ext = convertedEpub != null ? '.epub' : p.extension(srcPath).toLowerCase();
        destPath = await _uniquePath(p.join(dir, '${safeName(meta.title, max: 80)}$ext'));
        if (convertedEpub != null) {
          await atomicWriteBytes(destPath, convertedEpub);
          // Keep the original next to it.
          final orig = await _uniquePath(p.join(dir, 'original${p.extension(srcPath).toLowerCase()}'));
          await File(srcPath).copy(orig);
          if (!inPlace) await _deleteIfIncoming(srcPath);
        } else {
          await _moveOrCopy(srcPath, destPath);
        }
      }

      String? coverRel;
      if (meta.cover != null && meta.cover!.isNotEmpty) {
        final cp = _coverPathFor(destPath, hash, meta.coverExt);
        await atomicWriteBytes(cp, meta.cover!);
        coverRel = paths.rel(cp);
      } else if (kind == 'ebook' && fmt != DetectedFormat.pdf && fmt != DetectedFormat.cbz) {
        final gen = await generateCover(meta.title, meta.author);
        final cp = _coverPathFor(destPath, hash, 'png');
        await atomicWriteBytes(cp, gen);
        coverRel = paths.rel(cp);
      }

      final id = app.db.insert('books', {
        'hash': hash,
        'title': meta.title.trim(),
        'author': meta.author.trim(),
        'language': normalizeLang(meta.language),
        'format': format,
        'kind': kind,
        'path': paths.rel(destPath),
        'cover': coverRel,
        'series': meta.series,
        'series_index': meta.seriesIndex,
        'description': meta.description,
        'added_at': nowMs(),
        'size': size,
        'word_count': meta.wordCount,
      });

      if (kind == 'audio') {
        await app.audio.registerImportedAudiobook(id, paths.abs(paths.rel(destPath)), meta.title, coverRel);
      }
      return ImportResult(book: app.library.bookById(id));
    } on FormatException2 catch (e) {
      return ImportResult(error: e.message);
    } catch (e) {
      return ImportResult(error: '${p.basename(srcPath)}: $e');
    }
  }

  /// A folder of MP3 files becomes one audiobook, one file per chapter.
  Future<ImportResult> importMp3Folder(String folder) async {
    final files = Directory(folder)
        .listSync()
        .whereType<File>()
        .where((f) => RegExp(r'\.(mp3|m4a|aac|ogg|opus)$', caseSensitive: false).hasMatch(f.path))
        .toList();
    if (files.isEmpty) return ImportResult(error: 'No audio files in that folder.');
    files.sort((a, b) => _naturalCompare(p.basename(a.path), p.basename(b.path)));
    final first = await readId3(files.first.path);
    final title = first.album ?? p.basename(folder);
    final author = first.artist ?? 'Unknown';
    final hash = await contentHash(files.first.path);
    final existing = app.db.first('SELECT id FROM books WHERE hash=?', [hash]);
    if (existing != null) return ImportResult(book: app.library.bookById(existing['id'] as int), duplicate: true);
    String? coverRel;
    if (first.cover != null) {
      final cp = p.join(folder, 'cover.jpg');
      if (!await File(cp).exists()) await File(cp).writeAsBytes(first.cover!);
      coverRel = paths.rel(cp);
    } else {
      final img = Directory(folder)
          .listSync()
          .whereType<File>()
          .where((f) => RegExp(r'\.(jpe?g|png)$', caseSensitive: false).hasMatch(f.path))
          .firstOrNull;
      if (img != null) coverRel = paths.rel(img.path);
    }
    var total = 0;
    for (final f in files) {
      total += await f.length();
    }
    final id = app.db.insert('books', {
      'hash': hash,
      'title': title,
      'author': author,
      'language': '',
      'format': 'mp3dir',
      'kind': 'audio',
      'path': paths.rel(folder),
      'cover': coverRel,
      'added_at': nowMs(),
      'size': total,
    });
    final chapters = <AudioChapter>[];
    for (final f in files) {
      final t = await readId3(f.path);
      chapters.add(AudioChapter(
        title: t.title ?? p.basenameWithoutExtension(f.path),
        startMs: 0,
        durationMs: 0,
        file: paths.rel(f.path),
      ));
    }
    app.db.insert('audiobooks', {
      'book_id': id,
      'path': paths.rel(folder),
      'title': title,
      'duration_ms': 0,
      'chapters': jsonEncode(chapters.map((c) => c.toJson()).toList()),
      'generated': 0,
      'cover': coverRel,
      'updated_at': nowMs(),
    });
    return ImportResult(book: app.library.bookById(id));
  }

  /// Picks up files placed into books/ by hand (or copied from another device).
  Future<int> scanLibrary() async {
    final known = <String>{for (final r in app.db.query('SELECT path FROM books')) r['path'] as String};
    var added = 0;
    final dir = Directory(paths.books);
    if (!await dir.exists()) return 0;
    await for (final e in dir.list(recursive: true, followLinks: false)) {
      if (e is! File) continue;
      final name = p.basename(e.path).toLowerCase();
      if (name.startsWith('cover.') || name.startsWith('original.') || name.endsWith('.tmp')) continue;
      if (!RegExp(r'\.(epub|mobi|azw3|azw|fb2|fbz|cbz|pdf|m4b|txt|md|html?)$').hasMatch(name)) continue;
      final rel = paths.rel(e.path);
      if (known.contains(rel)) continue;
      final r = await importFile(e.path, inPlace: true);
      if (r.book != null && !r.duplicate) added++;
    }
    return added;
  }

  /// The phone's pickers and shares hand over throwaway copies in an "incoming" folder.
  /// On the desktop a path is the user's own file, whatever its folder is called.
  bool _isIncoming(String src) =>
      !Platform.isWindows && !Platform.isLinux && src.contains('${Platform.pathSeparator}incoming${Platform.pathSeparator}');

  Future<void> _moveOrCopy(String src, String dest) async {
    final incoming = _isIncoming(src);
    if (incoming) {
      try {
        await File(src).rename(dest);
        return;
      } catch (_) {}
    }
    await File(src).copy('$dest.tmp');
    await File('$dest.tmp').rename(dest);
    if (incoming) await _deleteIfIncoming(src);
  }

  Future<void> _deleteIfIncoming(String src) async {
    if (_isIncoming(src)) {
      try {
        await File(src).delete();
      } catch (_) {}
    }
  }

  /// cover.<ext>, or cover.<hash>.<ext> when another book in that folder has it.
  String _coverPathFor(String bookPath, String hash, String ext) {
    final plain = p.join(p.dirname(bookPath), 'cover.$ext');
    if (!File(plain).existsSync()) return plain;
    final tag = hash.replaceAll(RegExp('[^0-9a-zA-Z]'), '');
    return p.join(p.dirname(bookPath), 'cover.${tag.length > 12 ? tag.substring(0, 12) : tag}.$ext');
  }

  Future<String> _uniquePath(String path) async {
    if (!await File(path).exists()) return path;
    final dir = p.dirname(path);
    final base = p.basenameWithoutExtension(path);
    final ext = p.extension(path);
    for (var i = 2;; i++) {
      final c = p.join(dir, '$base ($i)$ext');
      if (!await File(c).exists()) return c;
    }
  }
}

int _naturalCompare(String a, String b) {
  final re = RegExp(r'(\d+)|(\D+)');
  final ma = re.allMatches(a).toList();
  final mb = re.allMatches(b).toList();
  for (var i = 0; i < ma.length && i < mb.length; i++) {
    final x = ma[i].group(0)!;
    final y = mb[i].group(0)!;
    final nx = int.tryParse(x);
    final ny = int.tryParse(y);
    final c = (nx != null && ny != null) ? nx.compareTo(ny) : x.compareTo(y);
    if (c != 0) return c;
  }
  return ma.length.compareTo(mb.length);
}

/// "en-US" -> "en", "jpn" -> "ja", etc.
String normalizeLang(String? l) {
  if (l == null) return '';
  final s = l.trim().toLowerCase();
  if (s.isEmpty) return '';
  final base = s.split(RegExp(r'[-_]')).first;
  return switch (base) {
    'eng' => 'en',
    'rus' => 'ru',
    'jpn' || 'jp' => 'ja',
    'zho' || 'chi' || 'cmn' => 'zh',
    'deu' || 'ger' => 'de',
    'fra' || 'fre' => 'fr',
    'spa' => 'es',
    'ita' => 'it',
    'por' => 'pt',
    'nld' || 'dut' => 'nl',
    'pol' => 'pl',
    'tur' => 'tr',
    'kor' => 'ko',
    'hin' => 'hi',
    'swe' => 'sv',
    'ces' || 'cze' => 'cs',
    'ukr' => 'uk',
    'dan' => 'da',
    'fin' => 'fi',
    'ell' || 'gre' => 'el',
    'hun' => 'hu',
    'ron' || 'rum' => 'ro',
    'nor' || 'nob' || 'nno' || 'nb' || 'nn' => 'no',
    'cat' => 'ca',
    'ara' => 'ar',
    'vie' => 'vi',
    'ind' => 'id',
    _ => base.length > 3 ? '' : base,
  };
}

/// Script-based guess when a book carries no language metadata.
String guessLanguage(String sample) {
  var kana = 0, han = 0, cyr = 0, latin = 0, hangul = 0, deva = 0, greek = 0, arab = 0;
  for (final r in sample.runes.take(20000)) {
    if (r >= 0xAC00 && r <= 0xD7AF) {
      hangul++;
    } else if (r >= 0x0900 && r <= 0x097F) {
      deva++;
    } else if (r >= 0x0370 && r <= 0x03FF) {
      greek++;
    } else if (r >= 0x0600 && r <= 0x06FF) {
      arab++;
    } else if ((r >= 0x3040 && r <= 0x30FF)) {
      kana++;
    } else if (r >= 0x4E00 && r <= 0x9FFF) {
      han++;
    } else if (r >= 0x0400 && r <= 0x04FF) {
      cyr++;
    } else if ((r >= 0x41 && r <= 0x5A) || (r >= 0x61 && r <= 0x7A)) {
      latin++;
    }
  }
  if (kana > 20 && kana * 10 > han) return 'ja';
  if (han > 50) return kana > 5 ? 'ja' : 'zh';
  if (hangul > 20) return 'ko';
  if (deva > latin && deva > 20) return 'hi';
  if (greek > latin && greek > 20) return 'el';
  if (arab > latin && arab > 20) return 'ar';
  if (cyr > latin) return RegExp('[іїєґІЇЄҐ]').hasMatch(sample) ? 'uk' : 'ru';
  if (latin > 0) return _latinLanguage(sample);
  return '';
}

/// Common words that tell the Latin-script languages apart.
const _stopWords = <String, String>{
  'en': 'the and was that with his her for you had not but they she were',
  'de': 'der die und das nicht ist ein ich sie mit auch den von zu war',
  'fr': 'les des est une que pas dans pour qui sur elle vous nous avec il',
  'es': 'los las que una por con para como más pero sus del está era',
  'it': 'che non per una sono della gli con più come anche era suo',
  'pt': 'uma que não para com como mais foi ele ela dos das mas seu',
  'nl': 'het een van niet dat zijn ook maar voor met hij zij naar',
  'pl': 'nie się jest że to jak ale tak już czy był przez dla',
  'tr': 'bir ve bu için ile ama gibi çok daha olarak değil kadar',
  'sv': 'och det är att som inte jag på med för han hon var den',
  'cs': 'se na je že to byl ale jak když byla jsem jsou který',
  'da': 'ikke jeg af noget mig havde blev hun var med som den',
  'no': 'ikke jeg av noe meg hadde ble hun var med som den',
  'fi': 'ja ei että on oli hän se kun mutta mitä niin kuin olen',
  'hu': 'az és hogy nem egy van volt de meg már még csak',
  'ro': 'și să nu că este în cu pe care din mai fost era',
  'ca': 'els amb per és una les del però molt seva també',
  'id': 'dan yang di itu dengan untuk tidak ini dari pada akan',
  'vi': 'và là của một không có được trong cho những với người',
};
final _stopSets = {for (final e in _stopWords.entries) e.key: e.value.split(' ').toSet()};

// shortcut: stop-word vote on the first words, not a real detector; swap for one if mixed or very short samples matter.
String _latinLanguage(String sample) {
  final hits = {for (final k in _stopSets.keys) k: 0};
  for (final m in RegExp(r'\p{L}+', unicode: true).allMatches(sample.toLowerCase()).take(3000)) {
    for (final e in _stopSets.entries) {
      if (e.value.contains(m[0])) hits[e.key] = hits[e.key]! + 1;
    }
  }
  final best = hits.entries.reduce((a, b) => b.value > a.value ? b : a);
  return best.value >= 5 ? best.key : 'en';
}
