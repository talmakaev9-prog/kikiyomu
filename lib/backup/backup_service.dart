import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:cryptography/cryptography.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import '../app_state.dart';
import '../core/db.dart';
import '../core/models.dart';

class BackupOptions {
  const BackupOptions({this.books = true, this.audiobooks = false, this.dictionaries = false, this.models = false, this.password});
  final bool books;
  final bool audiobooks;
  final bool dictionaries;
  final bool models;
  final String? password;
}

class RestoreReport {
  RestoreReport({this.booksAdded = 0, this.booksMerged = 0, this.booksMissing = 0, this.needsRestart = false, this.message = ''});
  int booksAdded;
  int booksMerged;
  int booksMissing;
  bool needsRestart;
  String message;
}

const _magic = 'BHENC1';
const _segment = 1 << 20;

/// One .bhbackup file (a zip, optionally AES-256-GCM encrypted with an
/// Argon2id-derived key). Server tokens and site cookies are never included.
class BackupService {
  BackupService(this.app);
  final AppServices app;

  Future<Map<String, int>> sizes() async {
    int dir(String d) {
      final x = Directory(d);
      if (!x.existsSync()) return 0;
      return x.listSync(recursive: true).whereType<File>().fold(0, (a, f) => a + f.lengthSync());
    }

    return {
      'books': dir(app.paths.books),
      'audiobooks': dir(app.paths.audiobooks),
      'dictionaries': dir(app.paths.dictionaries),
      'models': dir(app.paths.models),
    };
  }

  Future<String> export(BackupOptions o, {void Function(String)? onStatus}) async {
    final stamp = DateTime.now().toIso8601String().replaceAll(RegExp(r'[:T]'), '-').split('.').first;
    final zipPath = p.join(app.paths.backups, 'Kikiyomu-$stamp.zip.tmp');
    final dbSnap = p.join(app.paths.cache, 'backup-library.db');
    onStatus?.call('Snapshotting database…');
    await app.db.snapshotTo(dbSnap);
    await app.settings.save();
    final settingsFile = File(p.join(app.paths.meta, 'settings.json'));

    final contents = <String>['library.db', 'settings.json'];
    final enc = ZipFileEncoder();
    enc.create(zipPath);
    await enc.addFile(File(dbSnap), 'library.db');
    if (await settingsFile.exists()) await enc.addFile(settingsFile, 'settings.json');

    Future<void> addDir(String dir, String prefix, {bool Function(String rel)? skip}) async {
      final d = Directory(dir);
      if (!await d.exists()) return;
      await for (final e in d.list(recursive: true, followLinks: false)) {
        if (e is! File) continue;
        final rel = p.relative(e.path, from: app.paths.root).replaceAll('\\', '/');
        if (skip?.call(rel) ?? false) continue;
        onStatus?.call('Adding ${p.basename(e.path)}');
        await enc.addFile(e, 'files/$rel');
      }
      contents.add(prefix);
    }

    final storyBookPaths = <String>{};
    if (!app.settings.get<bool>('backupIncludeStories')) {
      for (final r in app.db.query('SELECT path FROM books WHERE source_id IS NOT NULL')) {
        storyBookPaths.add(p.posix.dirname(r['path'] as String));
      }
    }
    if (o.books) {
      await addDir(app.paths.books, 'books', skip: (rel) => storyBookPaths.any((d) => rel.startsWith('$d/')));
    }
    if (o.audiobooks) await addDir(app.paths.audiobooks, 'audiobooks');
    if (o.dictionaries) await addDir(app.paths.dictionaries, 'dictionaries');
    if (o.models) await addDir(app.paths.models, 'models');
    await addDir(app.paths.fonts, 'fonts');
    await addDir(app.paths.recipes, 'recipes');

    final manifest = {
      'app': 'Kikiyomu',
      'appVersion': '0.1.0',
      'schemaVersion': kSchemaVersion,
      'created': DateTime.now().toIso8601String(),
      'device': Platform.localHostname,
      'contents': contents,
      'checksums': {
        'library.db': crypto.sha256.convert(await File(dbSnap).readAsBytes()).toString(),
        if (await settingsFile.exists()) 'settings.json': crypto.sha256.convert(await settingsFile.readAsBytes()).toString(),
      },
      'encrypted': o.password != null && o.password!.isNotEmpty,
    };
    final mb = utf8.encode(const JsonEncoder.withIndent('  ').convert(manifest));
    enc.addArchiveFile(ArchiveFile('manifest.json', mb.length, mb));
    await enc.close();
    await File(dbSnap).delete();

    final out = p.join(app.paths.backups, 'Kikiyomu-$stamp.bhbackup');
    if (o.password != null && o.password!.isNotEmpty) {
      onStatus?.call('Encrypting…');
      await _encrypt(zipPath, out, o.password!);
      await File(zipPath).delete();
    } else {
      await File(zipPath).rename(out);
    }
    return out;
  }

  // -------------------------------------------------------------- crypto

  Future<SecretKey> _key(String password, List<int> salt) => Argon2id(
        parallelism: 1,
        memory: 19456,
        iterations: 2,
        hashLength: 32,
      ).deriveKeyFromPassword(password: password, nonce: salt);

  Future<void> _encrypt(String inPath, String outPath, String password) async {
    final rnd = Random.secure();
    final salt = List<int>.generate(16, (_) => rnd.nextInt(256));
    final prefix = List<int>.generate(8, (_) => rnd.nextInt(256));
    final key = await _key(password, salt);
    final aes = AesGcm.with256bits();
    final raf = await File(inPath).open();
    final sink = File(outPath).openWrite();
    sink.add(ascii.encode(_magic));
    sink.add(salt);
    sink.add(prefix);
    var counter = 0;
    try {
      while (true) {
        final chunk = await raf.read(_segment);
        if (chunk.isEmpty) break;
        final nonce = [...prefix, ...(ByteData(4)..setUint32(0, counter++)).buffer.asUint8List()];
        final box = await aes.encrypt(chunk, secretKey: key, nonce: nonce);
        sink.add((ByteData(4)..setUint32(0, box.cipherText.length)).buffer.asUint8List());
        sink.add(box.cipherText);
        sink.add(box.mac.bytes);
      }
    } finally {
      await raf.close();
      await sink.close();
    }
  }

  Future<bool> isEncrypted(String path) async {
    final raf = await File(path).open();
    try {
      final h = await raf.read(_magic.length);
      return ascii.decode(h, allowInvalid: true) == _magic;
    } finally {
      await raf.close();
    }
  }

  Future<String> _decrypt(String inPath, String password) async {
    final out = p.join(app.paths.cache, 'restore.zip');
    final raf = await File(inPath).open();
    final sink = File(out).openWrite();
    try {
      await raf.read(_magic.length);
      final salt = await raf.read(16);
      final prefix = await raf.read(8);
      final key = await _key(password, salt);
      final aes = AesGcm.with256bits();
      var counter = 0;
      while (true) {
        final lenB = await raf.read(4);
        if (lenB.length < 4) break;
        final len = ByteData.sublistView(lenB).getUint32(0);
        final ct = await raf.read(len);
        final mac = await raf.read(16);
        final nonce = [...prefix, ...(ByteData(4)..setUint32(0, counter++)).buffer.asUint8List()];
        try {
          final clear = await aes.decrypt(SecretBox(ct, nonce: nonce, mac: Mac(mac)), secretKey: key);
          sink.add(clear);
        } on SecretBoxAuthenticationError {
          throw StateError('Wrong password, or the backup is damaged.');
        }
      }
    } finally {
      await raf.close();
      await sink.close();
    }
    return out;
  }

  // ------------------------------------------------------------- restore

  Future<Map<String, dynamic>> readManifest(String path, {String? password}) async {
    var zip = path;
    if (await isEncrypted(path)) {
      if (password == null) throw StateError('This backup is encrypted. Enter its password.');
      zip = await _decrypt(path, password);
    }
    // Closed here: Windows cannot delete the decrypted copy while it is open.
    final input = InputFileStream(zip);
    try {
      final mf = ZipDecoder().decodeStream(input).findFile('manifest.json');
      if (mf == null) throw StateError('Not a Kikiyomu backup (no manifest).');
      final m = jsonDecode(utf8.decode(mf.content as List<int>)) as Map<String, dynamic>;
      m['_zip'] = zip;
      return m;
    } finally {
      await input.close();
    }
  }

  Future<RestoreReport> restore(String path, {String? password, required bool replace, void Function(String)? onStatus}) async {
    final manifest = await readManifest(path, password: password);
    final zip = manifest['_zip'] as String;
    final schema = (manifest['schemaVersion'] as num?)?.toInt() ?? 1;
    if (schema > kSchemaVersion) throw StateError('This backup is from a newer Kikiyomu. Update the app first.');
    final input = InputFileStream(zip);
    final a = ZipDecoder().decodeStream(input);
    final dbEntry = a.findFile('library.db');
    if (dbEntry == null) throw StateError('Backup has no database.');
    final dbBytes = dbEntry.content as List<int>;
    final expected = (manifest['checksums'] as Map?)?['library.db'];
    if (expected != null && crypto.sha256.convert(dbBytes).toString() != expected) {
      throw StateError('Checksum mismatch: the backup is damaged.');
    }
    final tmpDb = p.join(app.paths.cache, 'restore-library.db');
    await File(tmpDb).writeAsBytes(dbBytes);
    // Migrate the backup's schema if it is older.
    final raw = sqlite3.open(tmpDb);
    Db.migrate(raw);
    raw.dispose();

    final report = RestoreReport();
    onStatus?.call('Restoring files…');
    for (final f in a.files) {
      if (!f.isFile || !f.name.startsWith('files/')) continue;
      // A name like "files//data/..." is absolute, and p.join would drop the
      // root: keep every entry inside the library.
      final target = p.normalize(p.join(app.paths.root, f.name.substring(6)));
      if (!p.isWithin(app.paths.root, target)) continue;
      final dest = File(target);
      if (!replace && await dest.exists()) continue;
      await dest.parent.create(recursive: true);
      final out = OutputFileStream(dest.path);
      f.writeContent(out);
      await out.close();
    }

    if (replace) {
      final settings = a.findFile('settings.json');
      if (settings != null) {
        await app.settings.replaceAll(jsonDecode(utf8.decode(settings.content as List<int>)) as Map<String, dynamic>);
      }
      app.db = await Db.replaceWith(app.db, tmpDb);
      app.db.kvSet('library_root', app.paths.root);
      app.db.mirrorPath = app.paths.dbMirror;
      await app.db.mirrorNow();
      report.needsRestart = true;
      report.message = 'Library replaced from the backup.';
    } else {
      onStatus?.call('Merging…');
      await app.importer.scanLibrary();
      _merge(tmpDb, report);
      report.message = 'Merged: ${report.booksMerged} matched, ${report.booksAdded} added'
          '${report.booksMissing > 0 ? ', ${report.booksMissing} not found (files missing)' : ''}.';
    }
    await a.clear();
    await input.close();
    try {
      await File(tmpDb).delete();
      if (zip != path) await File(zip).delete();
    } catch (_) {}
    return report;
  }

  /// Merge by content hash, keeping the furthest reading and listening
  /// position and the newest edit of each annotation.
  void _merge(String otherPath, RestoreReport report) {
    final other = sqlite3.open(otherPath);
    final db = app.db;
    try {
      final idMap = <int, int>{};
      for (final b in other.select('SELECT * FROM books')) {
        final hash = b['hash'] as String;
        final mine = db.first('SELECT id FROM books WHERE hash=?', [hash]);
        if (mine != null) {
          idMap[b['id'] as int] = mine['id'] as int;
          report.booksMerged++;
          continue;
        }
        final path = b['path'] as String;
        if (!File(app.paths.abs(path)).existsSync() && !Directory(app.paths.abs(path)).existsSync()) {
          report.booksMissing++;
          continue;
        }
        final values = Map<String, Object?>.from(b)..remove('id');
        values['source_id'] = null;
        idMap[b['id'] as int] = db.insert('books', values);
        report.booksAdded++;
      }
      for (final pr in other.select('SELECT * FROM progress')) {
        final id = idMap[pr['book_id'] as int];
        if (id == null) continue;
        final mine = db.first('SELECT total FROM progress WHERE book_id=?', [id]);
        final theirs = (pr['total'] as num?)?.toDouble() ?? 0;
        if (mine == null || ((mine['total'] as num?)?.toDouble() ?? 0) < theirs) {
          final loc = Locator.decode(pr['locator']);
          db.insert(
            'progress',
            {
              'book_id': id,
              'locator': loc == null ? pr['locator'] : jsonEncode({...loc.toJson(), 'bookId': id}),
              'total': theirs,
              'updated_at': pr['updated_at'],
            },
            replace: true,
          );
        }
      }
      for (final an in other.select('SELECT * FROM annotations')) {
        final id = idMap[an['book_id'] as int];
        if (id == null) continue;
        final mine = db.first('SELECT id, updated_at FROM annotations WHERE uid=?', [an['uid']]);
        final values = Map<String, Object?>.from(an)
          ..remove('id')
          ..['book_id'] = id;
        if (mine == null) {
          db.insert('annotations', values);
        } else if ((mine['updated_at'] as int? ?? 0) < (an['updated_at'] as int? ?? 0)) {
          db.update('annotations', values, 'id=?', [mine['id']]);
        }
      }
      // Audiobooks and listening position.
      final abMap = <int, int>{};
      for (final ab in other.select('SELECT * FROM audiobooks')) {
        final bookId = ab['book_id'] == null ? null : idMap[ab['book_id'] as int];
        if (bookId == null) continue;
        final mine = db.first('SELECT id FROM audiobooks WHERE book_id=?', [bookId]);
        if (mine != null) {
          abMap[ab['id'] as int] = mine['id'] as int;
        } else if (File(app.paths.abs(ab['path'] as String)).existsSync() || Directory(app.paths.abs(ab['path'] as String)).existsSync()) {
          final values = Map<String, Object?>.from(ab)
            ..remove('id')
            ..['book_id'] = bookId;
          abMap[ab['id'] as int] = db.insert('audiobooks', values);
        }
      }
      for (final ap in other.select('SELECT * FROM audio_progress')) {
        final id = abMap[ap['audiobook_id'] as int];
        if (id == null) continue;
        final mine = db.first('SELECT * FROM audio_progress WHERE audiobook_id=?', [id]);
        final tc = ap['chapter_index'] as int? ?? 0, tp = ap['position_ms'] as int? ?? 0;
        final further = mine == null ||
            tc > (mine['chapter_index'] as int? ?? 0) ||
            (tc == (mine['chapter_index'] as int? ?? 0) && tp > (mine['position_ms'] as int? ?? 0));
        if (further) app.audio.saveProgress(id, tc, tp);
      }
      for (final v in other.select('SELECT * FROM vocab')) {
        final dup = db.first('SELECT id FROM vocab WHERE term=? AND COALESCE(sentence,\'\')=COALESCE(?,\'\')', [v['term'], v['sentence']]);
        if (dup != null) continue;
        final values = Map<String, Object?>.from(v)..remove('id');
        values['book_id'] = v['book_id'] == null ? null : idMap[v['book_id'] as int];
        db.insert('vocab', values);
      }
      for (final vp in other.select('SELECT * FROM voice_profiles')) {
        final dup = db.first('SELECT id FROM voice_profiles WHERE name=? AND engine=? AND voice=?', [vp['name'], vp['engine'], vp['voice']]);
        if (dup != null) continue;
        db.insert('voice_profiles', Map<String, Object?>.from(vp)..remove('id'));
      }
      for (final ws in other.select('SELECT * FROM web_sources')) {
        final bookId = ws['book_id'] == null ? null : idMap[ws['book_id'] as int];
        if (bookId == null) continue;
        final mine = db.first('SELECT id FROM web_sources WHERE url=?', [ws['url']]);
        if (mine != null) continue;
        final values = Map<String, Object?>.from(ws)
          ..remove('id')
          ..['book_id'] = bookId;
        final sid = db.insert('web_sources', values);
        db.update('books', {'source_id': sid}, 'id=?', [bookId]);
      }
    } finally {
      other.dispose();
    }
  }
}
