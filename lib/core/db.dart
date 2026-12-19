import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqlite3/sqlite3.dart';

const kSchemaVersion = 3;

const _schema = <String>[
  'CREATE TABLE IF NOT EXISTS kv(key TEXT PRIMARY KEY, value TEXT)',
  '''CREATE TABLE IF NOT EXISTS books(
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    hash TEXT NOT NULL UNIQUE,
    title TEXT NOT NULL,
    author TEXT,
    language TEXT,
    format TEXT NOT NULL,
    kind TEXT NOT NULL DEFAULT 'ebook',
    path TEXT NOT NULL,
    cover TEXT,
    series TEXT,
    series_index REAL,
    description TEXT,
    added_at INTEGER,
    opened_at INTEGER,
    finished INTEGER DEFAULT 0,
    size INTEGER,
    source_id INTEGER,
    voice_profile_id INTEGER,
    has_new_chapters INTEGER DEFAULT 0,
    word_count INTEGER,
    extra TEXT)''',
  '''CREATE TABLE IF NOT EXISTS progress(
    book_id INTEGER PRIMARY KEY,
    locator TEXT,
    total REAL DEFAULT 0,
    updated_at INTEGER)''',
  '''CREATE TABLE IF NOT EXISTS annotations(
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    uid TEXT NOT NULL UNIQUE,
    book_id INTEGER NOT NULL,
    kind TEXT NOT NULL,
    locator TEXT NOT NULL,
    color TEXT,
    note TEXT,
    text TEXT,
    created_at INTEGER,
    updated_at INTEGER)''',
  'CREATE INDEX IF NOT EXISTS ann_book ON annotations(book_id)',
  '''CREATE TABLE IF NOT EXISTS audiobooks(
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    book_id INTEGER UNIQUE,
    path TEXT NOT NULL,
    title TEXT,
    duration_ms INTEGER,
    chapters TEXT,
    generated INTEGER DEFAULT 0,
    timing_path TEXT,
    cover TEXT,
    updated_at INTEGER)''',
  '''CREATE TABLE IF NOT EXISTS audio_progress(
    audiobook_id INTEGER PRIMARY KEY,
    chapter_index INTEGER,
    position_ms INTEGER,
    updated_at INTEGER)''',
  '''CREATE TABLE IF NOT EXISTS voice_profiles(
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    name TEXT NOT NULL,
    engine TEXT NOT NULL,
    voice TEXT NOT NULL,
    lang TEXT NOT NULL,
    speed REAL DEFAULT 1.0,
    sentence_ms INTEGER,
    paragraph_ms INTEGER,
    chapter_ms INTEGER)''',
  '''CREATE TABLE IF NOT EXISTS tts_jobs(
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    book_id INTEGER NOT NULL,
    status TEXT NOT NULL,
    mode TEXT NOT NULL DEFAULT 'full',
    title TEXT,
    profiles TEXT,
    total_chunks INTEGER DEFAULT 0,
    done_chunks INTEGER DEFAULT 0,
    failed_chunks INTEGER DEFAULT 0,
    audio_ms_done INTEGER DEFAULT 0,
    work_ms INTEGER DEFAULT 0,
    error TEXT,
    created_at INTEGER,
    updated_at INTEGER)''',
  '''CREATE TABLE IF NOT EXISTS tts_chapters(
    job_id INTEGER NOT NULL,
    chapter_index INTEGER NOT NULL,
    title TEXT,
    status TEXT NOT NULL DEFAULT 'pending',
    frames INTEGER,
    duration_ms INTEGER,
    PRIMARY KEY(job_id, chapter_index))''',
  '''CREATE TABLE IF NOT EXISTS tts_chunks(
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    job_id INTEGER NOT NULL,
    chapter_index INTEGER NOT NULL,
    seq INTEGER NOT NULL,
    kind TEXT NOT NULL DEFAULT 'text',
    text TEXT NOT NULL,
    lang TEXT,
    engine TEXT,
    voice TEXT,
    speed REAL,
    hash TEXT NOT NULL,
    status TEXT NOT NULL DEFAULT 'pending',
    error TEXT,
    attempts INTEGER DEFAULT 0,
    samples INTEGER,
    para_end INTEGER DEFAULT 0,
    locator TEXT,
    words TEXT)''',
  'CREATE INDEX IF NOT EXISTS chunk_job ON tts_chunks(job_id, status, chapter_index, seq)',
  '''CREATE TABLE IF NOT EXISTS web_sources(
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    book_id INTEGER,
    site TEXT NOT NULL,
    url TEXT NOT NULL UNIQUE,
    remote_id TEXT,
    followed INTEGER DEFAULT 0,
    last_check INTEGER,
    last_remote_update TEXT,
    chapter_hash TEXT,
    chapter_count INTEGER DEFAULT 0,
    auto_audio INTEGER DEFAULT 0,
    include_notes INTEGER DEFAULT 0,
    status TEXT,
    meta TEXT)''',
  '''CREATE TABLE IF NOT EXISTS download_jobs(
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    kind TEXT NOT NULL,
    url TEXT NOT NULL,
    site TEXT,
    title TEXT,
    status TEXT NOT NULL,
    progress INTEGER DEFAULT 0,
    total INTEGER DEFAULT 0,
    message TEXT,
    error TEXT,
    book_id INTEGER,
    source_id INTEGER,
    options TEXT,
    created_at INTEGER,
    updated_at INTEGER)''',
  '''CREATE TABLE IF NOT EXISTS dictionaries(
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    name TEXT NOT NULL,
    lang TEXT NOT NULL,
    format TEXT NOT NULL,
    path TEXT,
    license TEXT,
    entries INTEGER DEFAULT 0,
    enabled INTEGER DEFAULT 1,
    created_at INTEGER)''',
  '''CREATE TABLE IF NOT EXISTS dict_entries(
    dict_id INTEGER NOT NULL,
    term TEXT NOT NULL,
    reading TEXT,
    definition TEXT NOT NULL,
    fmt TEXT DEFAULT 'text')''',
  'CREATE INDEX IF NOT EXISTS de_term ON dict_entries(term)',
  'CREATE INDEX IF NOT EXISTS de_reading ON dict_entries(reading)',
  '''CREATE TABLE IF NOT EXISTS dict_forms(
    dict_id INTEGER NOT NULL,
    form TEXT NOT NULL,
    lemma TEXT NOT NULL)''',
  'CREATE INDEX IF NOT EXISTS df_form ON dict_forms(form)',
  '''CREATE TABLE IF NOT EXISTS vocab(
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    term TEXT NOT NULL,
    reading TEXT,
    definition TEXT,
    sentence TEXT,
    book_id INTEGER,
    locator TEXT,
    lang TEXT,
    created_at INTEGER)''',
];

typedef DbRow = Map<String, Object?>;

/// The live database sits in app-private storage (SQLite cannot run safely on a
/// cloud-backed or picker-URI folder) and is mirrored into the library folder.
class Db {
  Db._(this._db, this.livePath);

  final Database _db;
  final String livePath;
  String? mirrorPath;
  Timer? _mirrorTimer;
  bool _dirty = false;

  final Map<String, ValueNotifier<int>> _tables = {};

  /// Listenable that fires when [table] changes.
  ValueListenable<int> table(String table) => _tables.putIfAbsent(table, () => ValueNotifier(0));

  Listenable watch(List<String> tables) => Listenable.merge(tables.map(table).toList());

  final Set<String> _pendingTouches = {};
  bool _notifyScheduled = false;

  /// Marks [t] changed. Listeners are notified in a microtask, so a write made
  /// during a build never rebuilds widgets in the middle of that build.
  void touch(String t) {
    _pendingTouches.add(t);
    _scheduleMirror();
    if (_notifyScheduled) return;
    _notifyScheduled = true;
    scheduleMicrotask(() {
      _notifyScheduled = false;
      final tables = [..._pendingTouches];
      _pendingTouches.clear();
      for (final x in tables) {
        _tables.putIfAbsent(x, () => ValueNotifier(0)).value++;
      }
    });
  }

  static Future<String> defaultLivePath() async {
    final dir = await getApplicationSupportDirectory();
    return p.join(dir.path, 'bookheaven.db');
  }

  static Future<Db> open({String? path}) async {
    final live = path ?? await defaultLivePath();
    final db = sqlite3.open(live);
    _configure(db);
    return Db._(db, live);
  }

  static void _configure(Database db) {
    db.execute('PRAGMA journal_mode=WAL');
    db.execute('PRAGMA synchronous=NORMAL');
    db.execute('PRAGMA busy_timeout=5000');
    db.execute('PRAGMA foreign_keys=OFF');
    migrate(db);
  }

  static void migrate(Database db) {
    final v = db.select('PRAGMA user_version').first.values.first as int;
    if (v < 1) {
      for (final s in _schema) {
        db.execute(s);
      }
    }
    if (v < 2) {
      // Server builds: where a job runs, and the session id Kikiyomu Server
      // gave it, so a closed app can pick the build up again.
      final cols = {for (final r in db.select('PRAGMA table_info(tts_jobs)')) r['name'] as String};
      if (!cols.contains('place')) db.execute("ALTER TABLE tts_jobs ADD COLUMN place TEXT NOT NULL DEFAULT 'phone'");
      if (!cols.contains('server_session')) db.execute('ALTER TABLE tts_jobs ADD COLUMN server_session TEXT');
      if (!cols.contains('server_info')) db.execute('ALTER TABLE tts_jobs ADD COLUMN server_info TEXT');
    }
    if (v < 3) {
      // TTS providers the user adds (their API keys are in secure storage).
      db.execute('''CREATE TABLE IF NOT EXISTS tts_providers(
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        kind TEXT NOT NULL,
        name TEXT NOT NULL,
        config TEXT NOT NULL DEFAULT '{}',
        created_at INTEGER)''');
    }
    // Future migrations: if (v < 4) {...}
    db.execute('PRAGMA user_version = $kSchemaVersion');
  }

  // ----------------------------------------------------------------- queries

  List<DbRow> query(String sql, [List<Object?> args = const []]) {
    final rs = _db.select(sql, args);
    return [for (final r in rs) Map<String, Object?>.from(r)];
  }

  DbRow? first(String sql, [List<Object?> args = const []]) {
    final r = query(sql, args);
    return r.isEmpty ? null : r.first;
  }

  Object? scalar(String sql, [List<Object?> args = const []]) {
    final rs = _db.select(sql, args);
    if (rs.isEmpty) return null;
    return rs.first.values.first;
  }

  void exec(String sql, [List<Object?> args = const []]) => _db.execute(sql, args);

  int insert(String table, Map<String, Object?> values, {bool replace = false}) {
    final cols = values.keys.toList();
    final q = List.filled(cols.length, '?').join(',');
    _db.execute(
      '${replace ? 'INSERT OR REPLACE' : 'INSERT'} INTO $table(${cols.join(',')}) VALUES($q)',
      values.values.toList(),
    );
    final id = _db.lastInsertRowId;
    touch(table);
    return id;
  }

  void update(String table, Map<String, Object?> values, String where, [List<Object?> args = const []]) {
    final sets = values.keys.map((k) => '$k=?').join(',');
    _db.execute('UPDATE $table SET $sets WHERE $where', [...values.values, ...args]);
    touch(table);
  }

  void delete(String table, String where, [List<Object?> args = const []]) {
    _db.execute('DELETE FROM $table WHERE $where', args);
    touch(table);
  }

  T transaction<T>(T Function() body) {
    _db.execute('BEGIN');
    try {
      final r = body();
      _db.execute('COMMIT');
      return r;
    } catch (e) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  String? kvGet(String key) => scalar('SELECT value FROM kv WHERE key=?', [key]) as String?;
  void kvSet(String key, String? value) {
    if (value == null) {
      _db.execute('DELETE FROM kv WHERE key=?', [key]);
    } else {
      _db.execute('INSERT OR REPLACE INTO kv(key, value) VALUES(?, ?)', [key, value]);
    }
    _scheduleMirror();
  }

  // ------------------------------------------------------------------ mirror

  void _scheduleMirror() {
    _dirty = true;
    if (mirrorPath == null) return;
    // The snapshot runs on a background isolate, but it still copies the whole
    // database (dictionaries included) to the library folder, so not too often.
    _mirrorTimer ??= Timer(const Duration(minutes: 2), () {
      _mirrorTimer = null;
      mirrorNow();
    });
  }

  /// Copies the live DB into <Library>/.bookheaven/library.db (consistent
  /// snapshot through VACUUM INTO).
  /// Set after the library moved: no more mirror copies into the old folder.
  bool mirrorDisabled = false;

  Future<void> mirrorNow() async {
    if (mirrorDisabled) return;
    final target = mirrorPath;
    if (target == null || !_dirty) return;
    _dirty = false;
    try {
      await snapshotTo(target);
    } catch (e) {
      debugPrint('mirror failed: $e');
      _dirty = true;
    }
  }

  Future<void>? _snapshotting;

  /// VACUUM INTO on a second connection in a background isolate. Running it on
  /// the main isolate froze the whole app (reader included) for seconds every
  /// time the mirror fired, which is every 30 s while an audiobook is being made.
  Future<void> snapshotTo(String target) async {
    final running = _snapshotting;
    if (running != null) await running;
    final live = livePath;
    final f = _snapshotInBackground(live, target);
    _snapshotting = f;
    try {
      await f;
    } finally {
      if (identical(_snapshotting, f)) _snapshotting = null;
    }
  }

  // Static, so the closure sent to the isolate cannot capture this Db (its
  // native handle cannot cross isolates).
  static Future<void> _snapshotInBackground(String live, String target) =>
      Isolate.run(() => _snapshotInIsolate(live, target));

  static void _snapshotInIsolate(String live, String target) {
    final tmp = '$target.tmp';
    final f = File(tmp);
    if (f.existsSync()) f.deleteSync();
    f.parent.createSync(recursive: true);
    final d = sqlite3.open(live);
    try {
      d.execute('PRAGMA busy_timeout=10000');
      d.execute('VACUUM INTO ?', [tmp]);
    } finally {
      d.dispose();
    }
    final dest = File(target);
    if (dest.existsSync()) dest.deleteSync();
    File(tmp).renameSync(target);
  }

  void close() {
    _mirrorTimer?.cancel();
    _db.dispose();
  }

  /// Replace the live database by a copy of [source] (restore / library switch).
  static Future<Db> replaceWith(Db current, String source) async {
    final live = current.livePath;
    current.close();
    for (final suffix in ['', '-wal', '-shm']) {
      final f = File('$live$suffix');
      if (await f.exists()) await f.delete();
    }
    await File(source).copy(live);
    return open(path: live);
  }

  static Future<Db> resetFresh(Db current) async {
    final live = current.livePath;
    current.close();
    for (final suffix in ['', '-wal', '-shm']) {
      final f = File('$live$suffix');
      if (await f.exists()) await f.delete();
    }
    return open(path: live);
  }

  /// Opens a separate connection (used from isolates for heavy imports).
  static Database openRaw(String path) {
    final db = sqlite3.open(path);
    db.execute('PRAGMA busy_timeout=10000');
    return db;
  }
}
