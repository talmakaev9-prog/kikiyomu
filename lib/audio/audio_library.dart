import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;

import '../app_state.dart';
import '../core/models.dart';
import '../import/metadata.dart';
import 'mp4_chapters.dart';

class TimingEntry {
  TimingEntry(this.startMs, this.endMs, this.text, this.href, this.para, this.chapter, this.kind, this.words);
  final int startMs;
  final int endMs;
  final String text;
  final String? href;
  final int? para;
  final int chapter;
  final String kind;
  final List<(String, int, int)> words;
}

/// Audiobooks (imported and generated) and their listening progress.
class AudioLibrary {
  AudioLibrary(this.app);
  final AppServices app;

  final Map<int, Audiobook?> _byBook = {};
  final Map<int, List<TimingEntry>> _timing = {};

  void invalidate(int bookId) {
    _byBook.remove(bookId);
    _timing.removeWhere((k, v) => true);
  }

  Future<void> registerImportedAudiobook(int bookId, String absPath, String title, String? coverRel) async {
    final tags = await readMp4Tags(absPath).catchError((_) => Mp4Tags());
    var chapters = <AudioChapter>[];
    if (absPath.toLowerCase().endsWith('.mp3')) {
      chapters = [AudioChapter(title: title, startMs: 0, durationMs: 0, file: app.paths.rel(absPath))];
    } else {
      try {
        chapters = await readMp4Chapters(absPath, totalMs: tags.durationMs);
      } catch (_) {}
      if (chapters.isEmpty) chapters = [AudioChapter(title: title, startMs: 0, durationMs: tags.durationMs)];
    }
    app.db.insert(
      'audiobooks',
      {
        'book_id': bookId,
        'path': app.paths.rel(absPath),
        'title': title,
        'duration_ms': tags.durationMs,
        'chapters': jsonEncode(chapters.map((c) => c.toJson()).toList()),
        'generated': 0,
        'cover': coverRel,
        'updated_at': nowMs(),
      },
      replace: true,
    );
    _byBook.remove(bookId);
  }

  Audiobook? audiobookForBook(int bookId) {
    if (_byBook.containsKey(bookId)) return _byBook[bookId];
    final r = app.db.first('SELECT * FROM audiobooks WHERE book_id=?', [bookId]);
    final ab = r == null ? null : Audiobook.fromRow(r);
    _byBook[bookId] = ab;
    return ab;
  }

  /// Delete a book's audiobook: its files, listening progress and finished
  /// generation records. The book itself stays. For an imported audiobook
  /// (where the audio file IS the book) delete the book instead.
  Future<void> deleteAudiobook(int bookId) async {
    final ab = audiobookForBook(bookId);
    if (ab == null) return;
    final np = app.player.nowPlaying.value;
    if (np != null && (np.bookId == bookId || np.audiobook.id == ab.id)) await app.player.stop();
    // Generation jobs for this book (finished, failed, paused…).
    for (final r in app.db.query('SELECT id FROM tts_jobs WHERE book_id=?', [bookId])) {
      await app.tts.deleteJob(r['id'] as int);
    }
    if (ab.generated) {
      final dir = Directory(app.paths.audiobookDir(bookId));
      if (await dir.exists()) await dir.delete(recursive: true);
    } else {
      final f = File(app.paths.abs(ab.path));
      // Only files inside the audiobooks folder; never the user's book file.
      if (p.isWithin(app.paths.audiobooks, f.path) && await f.exists()) await f.delete();
    }
    if (ab.timingPath != null) {
      final t = File(app.paths.abs(ab.timingPath!));
      if (await t.exists()) await t.delete();
    }
    app.db.transaction(() {
      app.db.exec('DELETE FROM audio_progress WHERE audiobook_id=?', [ab.id]);
      app.db.exec('DELETE FROM audiobooks WHERE id=?', [ab.id]);
    });
    invalidate(bookId);
    app.db.touch('audiobooks');
    app.db.touch('books');
  }

  Audiobook? byId(int id) {
    final r = app.db.first('SELECT * FROM audiobooks WHERE id=?', [id]);
    return r == null ? null : Audiobook.fromRow(r);
  }

  /// Saved position: (chapter index, ms). For a single file the ms is absolute.
  (int, int)? progress(int audiobookId) {
    final r = app.db.first('SELECT * FROM audio_progress WHERE audiobook_id=?', [audiobookId]);
    if (r == null) return null;
    return (r['chapter_index'] as int? ?? 0, r['position_ms'] as int? ?? 0);
  }

  void saveProgress(int audiobookId, int chapterIndex, int positionMs) {
    if (audiobookId <= 0) return;
    app.db.insert(
      'audio_progress',
      {'audiobook_id': audiobookId, 'chapter_index': chapterIndex, 'position_ms': positionMs, 'updated_at': nowMs()},
      replace: true,
    );
  }

  /// Read-along timings if already loaded, else null (see [loadTiming]).
  List<TimingEntry>? cachedTiming(Audiobook ab) => _timing[ab.id];

  /// Reads and parses the timing file on a background isolate: for a long
  /// book it is megabytes of JSON and used to stall the player's first frame.
  Future<List<TimingEntry>> loadTiming(Audiobook ab) async {
    final cached = _timing[ab.id];
    if (cached != null) return cached;
    final path = ab.timingPath == null ? null : app.paths.abs(ab.timingPath!);
    final out = path == null ? <TimingEntry>[] : await _parseInBackground(path);
    return _timing[ab.id] = out;
  }

  // Static, so the closure sent to the isolate cannot capture this service.
  static Future<List<TimingEntry>> _parseInBackground(String path) => Isolate.run(() => _parseTiming(path));

  static List<TimingEntry> _parseTiming(String path) {
    final out = <TimingEntry>[];
    final f = File(path);
    if (!f.existsSync()) return out;
    try {
      final j = jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
      for (final e in (j['entries'] as List)) {
        final m = Map<String, dynamic>.from(e as Map);
        final words = <(String, int, int)>[];
        for (final w in (m['w'] as List? ?? const [])) {
          final wm = Map<String, dynamic>.from(w as Map);
          words.add((wm['w'] as String? ?? '', (wm['s'] as num).toInt(), (wm['e'] as num).toInt()));
        }
        out.add(TimingEntry(
          (m['s'] as num).toInt(),
          (m['e'] as num).toInt(),
          m['t'] as String? ?? '',
          m['h'] as String?,
          (m['p'] as num?)?.toInt(),
          (m['c'] as num?)?.toInt() ?? 0,
          m['k'] as String? ?? 'text',
          words,
        ));
      }
    } catch (_) {}
    return out;
  }

  /// Index of the timing entry being spoken at [ms], or -1 without timings.
  int indexAt(Audiobook ab, int ms) {
    final t = cachedTiming(ab) ?? const <TimingEntry>[];
    if (t.isEmpty) return -1;
    var lo = 0, hi = t.length - 1;
    while (lo < hi) {
      final mid = (lo + hi + 1) >> 1;
      if (t[mid].startMs <= ms) {
        lo = mid;
      } else {
        hi = mid - 1;
      }
    }
    return lo;
  }

  static String _norm(String s) => s.replaceAll(RegExp(r'[\s\p{P}]', unicode: true), '').toLowerCase();

  /// Reading spot -> audio position, for "listen from here".
  Future<int?> audioPositionForText(Audiobook ab, String? sectionHref, String pageText) async {
    final t = await loadTiming(ab);
    if (t.isEmpty) return null;
    final base = sectionHref == null ? null : p.posix.basename(sectionHref.split('#').first);
    final inSection = base == null ? t : t.where((e) => e.href != null && p.posix.basename(e.href!) == base).toList();
    if (inSection.isEmpty) return null;
    final needle = _norm(pageText);
    if (needle.length >= 8) {
      final probe = needle.substring(0, needle.length < 24 ? needle.length : 24);
      for (final e in inSection) {
        final n = _norm(e.text);
        if (n.contains(probe) || (probe.length > 12 && probe.contains(n.length > 12 ? n.substring(0, 12) : n))) return e.startMs;
      }
    }
    return inSection.first.startMs;
  }
}
