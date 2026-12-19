import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../app_state.dart';
import '../core/debug_log.dart';
import '../core/settings.dart';

/// What the library folder holds that is Kikiyomu's. The folder is one the user
/// picked and may be a shared one (Download, Documents), so a move must never
/// copy or delete anything else in it. [mp3Folders]: library-relative folders
/// of imported MP3 audiobooks.
bool belongsToLibrary(String rel, Iterable<String> mp3Folders) {
  const owned = {'.bookheaven', 'books', 'audiobooks', 'dictionaries', 'models', 'fonts', 'backups', 'cache'};
  final r = p.posix.normalize(rel.replaceAll('\\', '/'));
  return owned.contains(r.split('/').first) || mp3Folders.any((d) => d != '.' && p.posix.isWithin(d, r));
}

/// Progress of a library move, shown in the move dialog.
class MoveProgress {
  const MoveProgress(this.phase, {this.done = 0, this.total = 0, this.file});
  final String phase;
  final int done; // bytes
  final int total; // bytes
  final String? file;
  double? get fraction => total == 0 ? null : (done / total).clamp(0.0, 1.0);
}

/// Moves the whole library folder (books, audiobooks, dictionaries, models,
/// fonts, backups, settings, database mirror) to another folder.
///
/// Everything in the database is stored relative to the library folder, so
/// the files only need copying. The few absolute paths (if any) are rewritten.
/// Order of work, so a failure never loses anything:
///   1. stop generation and playback, save settings and the database
///   2. copy every file to the new folder and check sizes
///   3. point the database and the app at the new folder
///   4. only then delete the old folder (if asked)
class LibraryMover {
  LibraryMover(this.app);
  final AppServices app;

  final ValueNotifier<MoveProgress> progress = ValueNotifier(const MoveProgress('Preparing…'));

  void _log(String m) => DebugLog.info('move', m);

  /// The folder the library will end up in for a picked folder: the picked
  /// folder itself when it is empty, otherwise a "Kikiyomu" folder inside it.
  static String targetFor(String picked) {
    final d = Directory(picked);
    if (!d.existsSync()) return picked;
    final empty = d.listSync().where((e) => !p.basename(e.path).startsWith('.')).isEmpty;
    return empty ? picked : p.join(picked, 'Kikiyomu');
  }

  /// Why a move to [target] cannot happen, or null if it can.
  String? problem(String target) {
    final from = p.normalize(app.paths.root);
    final to = p.normalize(target);
    if (from == to) return 'That is already the library folder.';
    if (p.isWithin(from, to)) return 'The new folder cannot be inside the current library folder.';
    if (p.isWithin(to, from)) return 'The new folder cannot contain the current library folder.';
    if (Directory(to).existsSync() && Directory(p.join(to, '.bookheaven')).existsSync()) {
      return 'That folder already holds a Kikiyomu library. Use "Switch to another library" instead.';
    }
    final running = app.downloader.jobs().where((j) => j.status == 'running').length;
    if (running > 0) return 'A story download is running. Wait for it to finish, then move.';
    return null;
  }

  Future<void> move(String target, {required bool deleteOld}) async {
    final from = p.normalize(app.paths.root);
    final to = p.normalize(target);
    _log('Moving library from $from to $to (delete old: $deleteOld)');

    // 1. Quiet everything that writes into the library.
    progress.value = const MoveProgress('Stopping audiobook generation and playback…');
    final halted = await app.tts.haltAll();
    await app.player.stop();
    await app.settings.save();
    await app.db.mirrorNow();

    // 2. Copy.
    progress.value = const MoveProgress('Counting files…');
    final files = <File>[];
    final mp3Folders = [for (final r in app.db.query("SELECT path FROM books WHERE format='mp3dir'")) r['path'] as String];
    var total = 0;
    await for (final e in Directory(from).list(recursive: true, followLinks: false)) {
      if (e is! File) continue;
      // Downloaded web pages are a cache; not worth moving.
      if (p.isWithin(app.paths.webCache, e.path)) continue;
      if (!belongsToLibrary(p.relative(e.path, from: from), mp3Folders)) continue;
      files.add(e);
      total += await e.length();
    }
    _log('${files.length} files, $total bytes');
    await Directory(to).create(recursive: true);
    var done = 0;
    try {
      for (final f in files) {
        final rel = p.relative(f.path, from: from);
        final dest = File(p.join(to, rel));
        progress.value = MoveProgress('Copying', done: done, total: total, file: rel);
        await dest.parent.create(recursive: true);
        final size = await f.length();
        await f.copy(dest.path);
        if (await dest.length() != size) {
          throw FileSystemException('Copy was incomplete (is the storage full?)', dest.path);
        }
        done += size;
      }
    } catch (_) {
      for (final id in halted) {
        app.db.update('tts_jobs', {'status': 'queued'}, 'id=?', [id]);
      }
      app.tts.kick();
      rethrow;
    }

    // 3. Point everything at the new folder. From here this running app must
    // not write into the old folder (it closes right after).
    app.libraryMoved = true;
    app.db.mirrorDisabled = true;
    try {
      progress.value = MoveProgress('Updating the library…', done: total, total: total);
      _rewriteAbsolutePaths(from, to);
      for (final id in halted) {
        app.db.update('tts_jobs', {'status': 'queued'}, 'id=?', [id]);
      }
      app.db.kvSet('library_root', to);
      await app.db.snapshotTo(p.join(to, '.bookheaven', 'library.db'));
      await _rewriteSettingsFile(p.join(to, '.bookheaven', 'settings.json'), from, to);
      await LibraryPointer.write(to);
    } catch (_) {
      // Stay on the old folder: undo the switch in this running app.
      _rewriteAbsolutePaths(to, from);
      app.db.kvSet('library_root', from);
      app.libraryMoved = false;
      app.db.mirrorDisabled = false;
      for (final id in halted) {
        app.db.update('tts_jobs', {'status': 'queued'}, 'id=?', [id]);
      }
      app.tts.kick();
      rethrow;
    }
    _log('Library now at $to');

    // 4. Remove the old copy.
    if (deleteOld) {
      progress.value = const MoveProgress('Removing the old folder…');
      try {
        // Only what was copied (plus the web cache), then folders left empty.
        for (final f in files) {
          await f.delete();
        }
        final web = Directory(app.paths.webCache);
        if (await web.exists()) await web.delete(recursive: true);
        final dirs = await Directory(from).list(recursive: true, followLinks: false).where((e) => e is Directory).toList();
        dirs.sort((a, b) => b.path.length.compareTo(a.path.length));
        for (final d in [...dirs, Directory(from)]) {
          final rel = p.relative(d.path, from: from);
          if (rel != '.' && !belongsToLibrary(rel, mp3Folders)) continue;
          if (await (d as Directory).list().isEmpty) await d.delete();
        }
      } catch (e) {
        _log('Could not delete everything in $from: $e');
      }
    }
    progress.value = const MoveProgress('Done');
  }

  /// File-path columns that could hold an absolute path inside the library
  /// (normally they are library-relative and this changes nothing). The large
  /// dictionary tables hold no paths and are left alone.
  static const _pathColumns = {
    'books': ['path', 'cover'],
    'audiobooks': ['path', 'timing_path', 'cover'],
    'dictionaries': ['path'],
    'kv': ['value'],
  };

  void _rewriteAbsolutePaths(String from, String to) {
    var n = 0;
    for (final e in _pathColumns.entries) {
      final existing = {for (final c in app.db.query('PRAGMA table_info("${e.key}")')) c['name'] as String};
      for (final col in e.value) {
        if (!existing.contains(col)) continue;
        app.db.exec(
          'UPDATE "${e.key}" SET "$col" = replace("$col", ?, ?) WHERE typeof("$col")=\'text\' AND instr("$col", ?) > 0',
          [from, to, from],
        );
        n++;
      }
    }
    _log('Rewrote old absolute paths in $n columns');
  }

  Future<void> _rewriteSettingsFile(String path, String from, String to) async {
    final f = File(path);
    if (!await f.exists()) return;
    final s = await f.readAsString();
    if (s.contains(from)) await f.writeAsString(s.replaceAll(from, to));
  }
}
