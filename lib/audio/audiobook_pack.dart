// Audiobook export and import: a plain ZIP that anyone can unzip and play,
// and that another BookHeaven imports with read-along intact.
//
// Layout (a subset of the .bhpack format, see the project's bundle-format doc):
//   README.txt              what is inside, for people without BookHeaven
//   audio/<Title>.m4b       the whole audiobook, chapters inside
//   audio/timing.json       read-along timings (generated audiobooks)
//   book/<Title>.<ext>      the book it reads (or the audiobook itself, for
//                           an imported M4B/MP3 that is the book)
//   manifest.json           written last
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../app_state.dart';
import '../core/models.dart';
import '../core/paths.dart';
import '../import/importer.dart';
import '../import/metadata.dart';
import 'mp4_chapters.dart';

const _kFormat = 'bookheaven-bundle';
const _kSchema = 1;

Future<String> _sha256(String path) =>
    Isolate.run(() async => (await sha256.bind(File(path).openRead()).first).toString());

/// The path rules of the bundle format: relative, forward slashes, no empty,
/// "." or ".." segment, no drive or control characters, under book/ or audio/.
bool safeBundlePath(String s) {
  if (s.isEmpty || s.length > 240 || s.contains('\\') || s.contains(':') || s.startsWith('/')) return false;
  if (RegExp(r'[\x00-\x1f]').hasMatch(s)) return false;
  if (!s.startsWith('book/') && !s.startsWith('audio/')) return false;
  return s.split('/').every((seg) => seg.isNotEmpty && seg != '.' && seg != '..');
}

class AudiobookPack {
  AudiobookPack(this.app);
  final AppServices app;

  /// The single audio file an export can carry, or null (folder audiobooks
  /// and unfinished generations cannot be exported this way).
  File? audioFile(Book b) {
    final ab = app.audio.audiobookForBook(b.id);
    if (ab == null) return null;
    final f = File(app.paths.abs(b.isAudio ? b.path : ab.path));
    final ext = p.extension(f.path).toLowerCase();
    if ((ext != '.m4b' && ext != '.mp3') || !f.existsSync()) return null;
    return f;
  }

  /// Builds the ZIP in the cache folder and returns its path.
  Future<String> export(Book b, {void Function(String)? onStatus}) async {
    final ab = app.audio.audiobookForBook(b.id)!;
    final audio = audioFile(b)!;
    final name = safeName(b.title, max: 80);
    final files = <Map<String, Object?>>[];
    final out = p.join(app.paths.cache, '$name - audiobook.zip');
    final enc = ZipFileEncoder()..create(out);
    try {
      Future<String> add(File f, String path, String role) async {
        if (!safeBundlePath(path)) throw StateError('Bad name in export: $path');
        onStatus?.call('Adding ${p.basename(path)}…');
        // shortcut: audio is deflated too (archive's default); a stored entry would export faster.
        await enc.addFile(f, path);
        files.add({'path': path, 'bytes': await f.length(), 'sha256': await _sha256(f.path), 'role': role});
        return path;
      }

      final ext = p.extension(audio.path).toLowerCase();
      String? bookPath;
      String trackPath;
      if (b.isAudio) {
        bookPath = trackPath = await add(audio, 'book/$name$ext', 'book');
      } else {
        final bookFile = File(app.paths.abs(b.path));
        if (await bookFile.exists()) bookPath = await add(bookFile, 'book/$name${p.extension(b.path).toLowerCase()}', 'book');
        trackPath = await add(audio, 'audio/$name$ext', 'audio-track');
      }
      String? timingPath;
      if (ab.timingPath != null && await File(app.paths.abs(ab.timingPath!)).exists()) {
        timingPath = await add(File(app.paths.abs(ab.timingPath!)), 'audio/timing.json', 'timing');
      }

      final readme = '${b.title}${b.author.isEmpty ? '' : ' by ${b.author}'}\n\n'
          'The audiobook: $trackPath\n'
          '${ext == '.m4b' ? 'One file with the whole book and its chapters. It plays in VLC, Apple Books, '
              'Smart AudioBook Player, foobar2000 and most audiobook apps. If your computer does not open '
              '.m4b, rename it to .m4a.\n' : ''}'
          '${bookPath != null && bookPath != trackPath ? 'The book it reads: $bookPath\n' : ''}'
          '\nMade with BookHeaven. To get it back into BookHeaven with read-along, import this ZIP as it is.\n';
      final rb = utf8.encode(readme);
      enc.addArchiveFile(ArchiveFile('README.txt', rb.length, rb));

      final manifest = {
        'format': _kFormat,
        'schemaVersion': _kSchema,
        'exportedAt': DateTime.now().toUtc().toIso8601String(),
        'app': {'name': 'BookHeaven', 'version': '0.1.0', 'platform': Platform.operatingSystem},
        'book': {
          'title': b.title,
          'author': b.author,
          'language': b.language,
          'format': b.format,
          'kind': b.kind,
          'contentHash': b.hash,
          if (bookPath != null) 'file': bookPath,
        },
        'audio': {
          'status': 'complete',
          'layout': b.isAudio ? 'book' : 'm4b',
          'generated': ab.generated,
          'title': ab.title,
          'durationMs': ab.durationMs,
          'tracks': [
            {'path': trackPath, 'format': ext.substring(1), 'durationMs': ab.durationMs},
          ],
          'chapters': [
            for (var i = 0; i < ab.chapters.length; i++)
              {'index': i, 'title': ab.chapters[i].title, 'track': 0, 'startMs': ab.chapters[i].startMs, 'durationMs': ab.chapters[i].durationMs},
          ],
          if (timingPath != null) 'timing': timingPath,
        },
        'files': files,
      };
      final mb = utf8.encode(const JsonEncoder.withIndent('  ').convert(manifest));
      enc.addArchiveFile(ArchiveFile('manifest.json', mb.length, mb));
      await enc.close();
      return out;
    } catch (_) {
      try {
        await enc.close();
      } catch (_) {}
      try {
        await File(out).delete();
      } catch (_) {}
      rethrow;
    }
  }

  /// True when [path] is a ZIP made by [export] (or any bundle with a manifest).
  static Future<bool> isPack(String path) async {
    if (p.extension(path).toLowerCase() != '.zip') return false;
    try {
      final input = InputFileStream(path);
      try {
        final mf = ZipDecoder().decodeStream(input).findFile('manifest.json');
        if (mf == null || mf.size > 32 * 1024 * 1024) return false;
        final m = jsonDecode(utf8.decode(mf.content as List<int>));
        return m is Map && m['format'] == _kFormat;
      } finally {
        await input.close();
      }
    } catch (_) {
      return false;
    }
  }

  Future<ImportResult> import(String zipPath) async {
    final staging = Directory(p.join(app.paths.cache, 'pack-${DateTime.now().microsecondsSinceEpoch}'));
    final input = InputFileStream(zipPath);
    try {
      final zip = ZipDecoder().decodeStream(input);
      for (final f in zip.files) {
        final n = f.name;
        if (n.startsWith('/') || n.contains('\\') || n.contains(':') || n.split('/').contains('..')) {
          return ImportResult(error: 'This ZIP has an unsafe file name ($n), so it was not imported.');
        }
      }
      final mf = zip.findFile('manifest.json');
      if (mf == null || mf.size > 32 * 1024 * 1024) return ImportResult(error: 'Not a BookHeaven audiobook (no manifest).');
      final m = jsonDecode(utf8.decode(mf.content as List<int>)) as Map<String, dynamic>;
      final schema = (m['schemaVersion'] as num?)?.toInt() ?? 0;
      if (m['format'] != _kFormat || schema < 1) return ImportResult(error: 'Not a BookHeaven audiobook.');
      if (schema > _kSchema) return ImportResult(error: 'This audiobook was exported by a newer BookHeaven. Update the app first.');

      // Extract only the listed files we use, and check each one.
      final staged = <String, String>{}; // role -> staged path
      final seen = <String>{};
      for (final e in (m['files'] as List? ?? const [])) {
        final f = Map<String, dynamic>.from(e as Map);
        final path = f['path']?.toString() ?? '';
        final role = f['role']?.toString() ?? '';
        final bytes = (f['bytes'] as num?)?.toInt() ?? -1;
        if (!safeBundlePath(path) || !seen.add(path)) return ImportResult(error: 'Bad file list in this audiobook ($path).');
        if (role != 'book' && role != 'audio-track' && role != 'timing') continue;
        final entry = zip.findFile(path);
        if (entry == null || entry.size != bytes || bytes < 0 || bytes > 8 * 1024 * 1024 * 1024) {
          return ImportResult(error: 'The audiobook ZIP is damaged ($path is missing or the wrong size).');
        }
        final dest = p.normalize(p.join(staging.path, path));
        if (!p.isWithin(staging.path, dest)) return ImportResult(error: 'Bad file list in this audiobook ($path).');
        await Directory(p.dirname(dest)).create(recursive: true);
        // shortcut: no zip-bomb guard while unpacking (sizes and SHA-256 are checked right after);
        // add a size-capped writer if packs from strangers become common.
        final o = OutputFileStream(dest);
        entry.writeContent(o);
        await o.close();
        if (await File(dest).length() != bytes || await _sha256(dest) != f['sha256']) {
          return ImportResult(error: 'The audiobook ZIP is damaged ($path does not match its checksum).');
        }
        staged[role] = dest;
      }

      final bookFile = staged['book'];
      if (bookFile == null) return ImportResult(error: 'This audiobook ZIP has no book or audio file in it.');
      final res = await app.importer.importFile(bookFile);
      final book = res.book;
      if (book == null || book.isAudio) return res; // error, or the book file is the audiobook itself
      final track = staged['audio-track'];
      if (track == null) return res;
      if (app.audio.audiobookForBook(book.id) != null) return ImportResult(book: book, duplicate: true);

      // Attach the audio to the book the same way a finished generation does.
      final dir = app.paths.audiobookDir(book.id);
      await Directory(dir).create(recursive: true);
      final out = p.join(dir, '${safeName(book.title, max: 80)}${p.extension(track).toLowerCase()}');
      await File(track).copy(out);
      String? timingRel;
      if (staged['timing'] != null) {
        final t = p.join(dir, 'timing.json');
        await File(staged['timing']!).copy(t);
        timingRel = app.paths.rel(t);
      }
      final tags = await readMp4Tags(out).catchError((_) => Mp4Tags());
      var chapters = <AudioChapter>[];
      if (out.endsWith('.m4b')) {
        try {
          chapters = await readMp4Chapters(out, totalMs: tags.durationMs);
        } catch (_) {}
      }
      if (chapters.isEmpty) chapters = [AudioChapter(title: book.title, startMs: 0, durationMs: tags.durationMs)];
      app.db.insert(
        'audiobooks',
        {
          'book_id': book.id,
          'path': app.paths.rel(out),
          'title': book.title,
          'duration_ms': tags.durationMs,
          'chapters': jsonEncode(chapters.map((c) => c.toJson()).toList()),
          'generated': 1, // files live in the audiobook folder, so "Delete audiobook" removes them
          'timing_path': timingRel,
          'cover': book.cover,
          'updated_at': nowMs(),
        },
        replace: true,
      );
      app.audio.invalidate(book.id);
      app.db.touch('audiobooks');
      app.db.touch('books');
      return ImportResult(book: app.library.bookById(book.id));
    } on FormatException {
      return ImportResult(error: 'This audiobook ZIP is damaged (bad manifest).');
    } finally {
      await input.close();
      if (await staging.exists()) await staging.delete(recursive: true);
    }
  }
}
