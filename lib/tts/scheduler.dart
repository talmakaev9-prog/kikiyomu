import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../app_state.dart';
import '../core/debug_log.dart';
import '../core/models.dart';
import '../core/native.dart';
import '../core/paths.dart';
import 'background_work.dart';
import 'engine.dart';
import 'extract.dart';
import 'kokoro_remote.dart';
import 'languages.dart';
import 'model_manager.dart';
import 'mp4_writer.dart';
import 'pcm.dart';
import 'sherpa_local.dart';
import 'text_prep.dart';

const kSampleRate = 24000;

class GenerationEstimate {
  GenerationEstimate({
    required this.chapters,
    required this.chars,
    required this.audioMinutes,
    required this.workMinutes,
    required this.sizeMb,
    required this.languages,
  });
  final int chapters;
  final int chars;
  final double audioMinutes;
  final double workMinutes;
  final double sizeMb;
  final Set<String> languages;
}

class TtsJob {
  TtsJob(this.row);
  final Map<String, Object?> row;
  int get id => row['id'] as int;
  int get bookId => row['book_id'] as int;
  String get status => row['status'] as String;
  String get mode => row['mode'] as String;
  String? get title => row['title'] as String?;
  int get total => row['total_chunks'] as int? ?? 0;
  int get done => row['done_chunks'] as int? ?? 0;
  int get failed => row['failed_chunks'] as int? ?? 0;
  String? get error => row['error'] as String?;
  int get audioMs => row['audio_ms_done'] as int? ?? 0;

  /// 'phone' or 'server' (built by Kikiyomu Server).
  String get place => row['place'] as String? ?? 'phone';
  bool get onServer => place == 'server';

  /// The server's id for this build, saved when the upload finished.
  String? get serverSession => row['server_session'] as String?;

  /// Last progress the server reported (eta, queue position, note…).
  Map<String, dynamic> get serverInfo {
    try {
      return Map<String, dynamic>.from(jsonDecode(row['server_info'] as String? ?? '{}') as Map);
    } catch (_) {
      return const {};
    }
  }
}

/// Phone-built jobs only (server builds are followed by ServerBuilds).
const _phoneOnly = "COALESCE(place,'phone')='phone'";

/// Language routing: which languages can be generated at all (each also
/// needs a voice profile; Kikiyomu covers the Kokoro languages).
bool canGenerateLanguage(String lang) {
  final l = lang.split('-').first.toLowerCase();
  return l.isEmpty || kBookLanguages.contains(l);
}

/// Chunk-level generation pipeline: many TTS workers pull short chunks from one
/// queue (chapter 1 first), finished chapters are encoded to AAC while the rest
/// is still being synthesised, and a final remux writes one chaptered M4B.
/// Every chunk is saved as it finishes, so a killed app loses seconds.
class TtsScheduler {
  TtsScheduler(this.app);
  final AppServices app;

  late final KokoroRemoteEngine remote = KokoroRemoteEngine(app.settings);
  final Map<String, TtsEngine> _local = {};
  final Map<String, Future<TtsEngine?>> _localLoading = {};

  final ValueNotifier<String?> status = ValueNotifier(null);
  final ValueNotifier<int?> etaSeconds = ValueNotifier(null);

  int _lanes = 0; // run loops alive, at most booksAtOnce
  int _remoteBusy = 0; // Kikiyomu Server requests in flight, across all books
  int _serviceRefs = 0;
  final Set<String> _serviceReasons = {};
  DeviceStatus _device = const DeviceStatus(thermal: 0, battery: 100, charging: true);
  DateTime _deviceAt = DateTime.fromMillisecondsSinceEpoch(0);
  final Map<String, double> _charsPerSec = {}; // per engine group, EMA
  final Map<int, Future<void>> _encodeChains = {}; // one per book, so books transcode side by side
  final Set<String> _encoding = {};
  DateTime _lastNotify = DateTime.fromMillisecondsSinceEpoch(0);

  Listenable get changes => app.db.watch(['tts_jobs', 'tts_chapters']);

  String get _cacheDir => app.paths.ttsCache;

  // ----------------------------------------------------------- foreground svc

  Future<void> acquireService(String reason) async {
    _serviceReasons.add(reason);
    _serviceRefs++;
    if (_serviceRefs == 1) {
      try {
        await Native.startGenerationService('Kikiyomu', reason);
      } catch (e) {
        debugPrint('service start failed: $e');
      }
    }
  }

  Future<void> releaseService(String reason) async {
    _serviceReasons.remove(reason);
    _serviceRefs = (_serviceRefs - 1).clamp(0, 1 << 30).toInt();
    if (_serviceRefs == 0) {
      try {
        await Native.stopGenerationService();
      } catch (_) {}
    }
  }

  // ------------------------------------------------------------------ engines

  Future<TtsEngine?> localEngine(String id) async {
    final have = _local[id];
    if (have != null) return have;
    final loading = _localLoading[id];
    if (loading != null) return loading;
    final f = _loadLocal(id);
    _localLoading[id] = f;
    try {
      final e = await f;
      if (e != null) _local[id] = e; // a missing model is not cached, so installing it later works
      return e;
    } finally {
      _localLoading.remove(id);
    }
  }

  Future<TtsEngine?> _loadLocal(String id) async {
    try {
      if (id == 'piper-local') {
        final installed = {
          for (final s in ModelManager.piper)
            if (app.models.files(s) case final f?) s.id: (s.lang!, s.name, f),
        };
        if (installed.isEmpty) return null;
        final workers = app.settings.get<int>(workersKey);
        return PiperLocalEngine(
          installed,
          workers: workers,
          start: (f) => SherpaPool.start(f,
              workers: workers,
              threads: app.settings.get<int>(threadsKey),
              provider: _desktop && app.settings.get<String>('localDevice') == 'gpu' ? 'cuda' : 'cpu'),
        );
      }
      final spec = id == 'pocket-local' ? ModelManager.pocket : ModelManager.kokoro;
      final files = app.models.files(spec);
      if (files == null) return null;
      final pool = await SherpaPool.start(
        files,
        workers: app.settings.get<int>(workersKey),
        threads: app.settings.get<int>(threadsKey),
        provider: _desktop && app.settings.get<String>('localDevice') == 'gpu' ? 'cuda' : 'cpu',
      );
      return id == 'pocket-local'
          ? PocketLocalEngine(files, pool)
          : KokoroLocalEngine(files, pool, allowJapanese: app.settings.get<bool>('kokoroLocalJa'));
    } catch (e) {
      debugPrint('local engine $id failed: $e');
      return null;
    }
  }

  Future<void> resetLocalEngines() async {
    for (final e in _local.values) {
      await e.dispose();
    }
    _local.clear();
  }

  /// Any provider by id: Kikiyomu, the phone's engines, or one the user added.
  Future<TtsEngine?> engine(String id) => app.providers.get(id);

  // ------------------------------------------------------------------- jobs

  List<TtsJob> jobs() => app.db.query('SELECT * FROM tts_jobs ORDER BY id DESC LIMIT 100').map(TtsJob.new).toList();

  TtsJob? job(int id) {
    final r = app.db.first('SELECT * FROM tts_jobs WHERE id=?', [id]);
    return r == null ? null : TtsJob(r);
  }

  TtsJob? activeJobForBook(int bookId) {
    final r = app.db.first(
        "SELECT * FROM tts_jobs WHERE book_id=? AND status IN ('queued','running','paused','waiting','uploading') ORDER BY id DESC LIMIT 1",
        [bookId]);
    return r == null ? null : TtsJob(r);
  }

  List<Map<String, Object?>> chapterStates(int jobId) =>
      app.db.query('SELECT * FROM tts_chapters WHERE job_id=? ORDER BY chapter_index', [jobId]);

  Map<String, int> chunkCounts(int jobId) {
    final out = <String, int>{};
    for (final r in app.db.query('SELECT status, COUNT(*) AS n FROM tts_chunks WHERE job_id=? GROUP BY status', [jobId])) {
      out[r['status'] as String] = r['n'] as int;
    }
    return out;
  }

  Map<String, String> _pronunciations(Book b) {
    final raw = app.db.scalar('SELECT extra FROM books WHERE id=?', [b.id]) as String?;
    if (raw == null) return const {};
    try {
      final m = jsonDecode(raw) as Map<String, dynamic>;
      return Map<String, String>.from((m['pronunciations'] as Map?) ?? const {});
    } catch (_) {
      return const {};
    }
  }

  void setPronunciations(int bookId, Map<String, String> pr) {
    final raw = app.db.scalar('SELECT extra FROM books WHERE id=?', [bookId]) as String?;
    Map<String, dynamic> m = {};
    try {
      if (raw != null) m = jsonDecode(raw) as Map<String, dynamic>;
    } catch (_) {}
    m['pronunciations'] = pr;
    app.db.update('books', {'extra': jsonEncode(m)}, 'id=?', [bookId]);
  }

  Map<String, String> pronunciations(int bookId) {
    final b = app.library.bookById(bookId);
    return b == null ? const {} : _pronunciations(b);
  }

  /// Book language as the pipeline uses it ('en' when unknown).
  String bookLang(Book b) => _bookLang(b);

  /// Extracts and chunks a book exactly as a phone build would.
  Future<List<PreparedChapter>> prepareBook(Book book, {Set<int>? only}) => _prepare(book, only: only);

  String _bookLang(Book b) {
    final l = b.language.split('-').first.toLowerCase();
    return l.isEmpty ? 'en' : l;
  }

  Future<List<PreparedChapter>> _prepare(Book book, {Set<int>? only}) async {
    final speakNotes = app.settings.get<bool>('speakAuthorNotes');
    final chapters = await extractChapters(app, book, includeNotes: speakNotes);
    return prepareChaptersInBackground(
      chapters,
      bookLang: _bookLang(book),
      targetChars: app.settings.get<int>('chunkChars'),
      speakNotes: speakNotes,
      pronunciations: _pronunciations(book),
      onlyChapters: only,
    );
  }

  /// Estimated time and size before starting.
  Future<GenerationEstimate> estimate(Book book, {Set<int>? only}) async {
    final prepared = await _prepare(book, only: only);
    var chars = 0;
    var cjkChars = 0;
    final langs = <String>{};
    for (final c in prepared) {
      for (final ch in c.chunks) {
        chars += ch.text.length;
        if (ch.lang == 'ja' || ch.lang == 'zh') cjkChars += ch.text.length;
        langs.add(ch.lang);
      }
    }
    // Speech rates: ~15 latin chars/s, ~6 CJK chars/s.
    final audioSec = (chars - cjkChars) / 15.0 + cjkChars / 6.0;
    var throughput = 0.0;
    for (final l in langs) {
      final g = app.settings.engineFor(l);
      throughput += _charsPerSec[g] ?? (g == 'kokoro-remote' ? 60 : 25);
    }
    if (throughput <= 0) throughput = 30;
    final workSec = chars / throughput;
    final kbps = app.settings.get<int>('bitrateKbps');
    return GenerationEstimate(
      chapters: prepared.length,
      chars: chars,
      audioMinutes: audioSec / 60,
      workMinutes: workSec / 60,
      sizeMb: audioSec * kbps / 8 / 1024,
      languages: langs,
    );
  }

  /// Same key as before for the built-in engines (and Kikiyomu Server);
  /// added providers also hash their model.
  String _chunkHash(String text, String engine, String voice, double speed, String lang) => sha1
      .convert(utf8.encode('${app.providers.cacheTag(engine)}|$voice|${speed.toStringAsFixed(2)}|$lang|$kSampleRate|$text'))
      .toString();

  /// Creates a job for [book]. [profileId] is used for the book's language;
  /// other languages in the book use their defaults.
  Future<int> createJob(Book book, {int? profileId, Set<int>? onlyChapters, String mode = 'full'}) async {
    if (book.isPdf) throw StateError('Audiobooks are not made from PDFs.');
    final prepared = await _prepare(book, only: onlyChapters);
    if (prepared.isEmpty) throw StateError('No text to read in this book.');
    if (profileId != null) app.library.setVoiceProfile(book.id, profileId);
    final profiles = <String, VoiceProfile>{};
    for (final c in prepared) {
      for (final ch in c.chunks) {
        if (profiles.containsKey(ch.lang) || !canGenerateLanguage(ch.lang)) continue;
        final pr = app.voices.forLang(ch.lang, bookProfileId: profileId ?? book.voiceProfileId);
        if (pr != null) profiles[ch.lang] = pr;
      }
    }
    final bookLang = _bookLang(book);
    if (!profiles.containsKey(bookLang)) {
      throw StateError('No voice profile for "$bookLang". Add one in Settings → TTS and voices.');
    }
    final jobId = app.db.transaction(() {
      app.db.exec(
        'INSERT INTO tts_jobs(book_id, status, mode, title, profiles, total_chunks, created_at, updated_at) VALUES(?,?,?,?,?,?,?,?)',
        [
          book.id,
          'queued',
          mode,
          book.title,
          jsonEncode(profiles.map((k, v) => MapEntry(k, v.toJson()))),
          0,
          nowMs(),
          nowMs(),
        ],
      );
      final id = app.db.scalar('SELECT last_insert_rowid()') as int;
      var total = 0;
      for (final c in prepared) {
        app.db.exec('INSERT OR REPLACE INTO tts_chapters(job_id, chapter_index, title, status) VALUES(?,?,?,?)',
            [id, c.index, c.title, 'pending']);
        for (final ch in c.chunks) {
          final pr = profiles[ch.lang];
          final status = pr == null ? 'skipped' : 'pending';
          final engine = pr?.engine ?? 'none';
          final voice = pr?.voice ?? '';
          final speed = pr?.speed ?? 1.0;
          app.db.exec(
            '''INSERT INTO tts_chunks(job_id, chapter_index, seq, kind, text, lang, engine, voice, speed, hash, status, para_end, locator)
               VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)''',
            [
              id,
              ch.chapterIndex,
              ch.seq,
              ch.kind,
              ch.text,
              ch.lang,
              engine,
              voice,
              speed,
              _chunkHash(ch.text, engine, voice, speed, ch.lang),
              status,
              ch.paraEnd ? 1 : 0,
              jsonEncode({'href': ch.href, 'para': ch.paraIndex}),
            ],
          );
          total++;
        }
      }
      app.db.exec('UPDATE tts_jobs SET total_chunks=? WHERE id=?', [total, id]);
      return id;
    });
    app.db.touch('tts_jobs');
    kick();
    return jobId;
  }

  /// Followed web novel got new chapters: generate only those and append.
  Future<int?> queueNewChapters(int bookId, {required int fromChapter}) async {
    final book = app.library.bookById(bookId);
    if (book == null) return null;
    final cond = app.settings.get<String>('autoGenCondition');
    final ok = await _conditionsMet(cond, book);
    final chapters = await extractChapters(app, book);
    final only = {for (final c in chapters) if (c.index >= fromChapter) c.index};
    if (only.isEmpty) return null;
    if (app.serverBuilds.lastBuildOnServer(bookId)) {
      // Built on the server before: new chapters are made there too.
      try {
        return await app.serverBuilds.startAppend(book, only);
      } catch (e) {
        DebugLog.info('tts', 'Server append for "${book.title}" failed, building on the phone: $e');
      }
    }
    final id = await createJob(book, profileId: book.voiceProfileId, onlyChapters: only, mode: 'append');
    if (!ok) app.db.update('tts_jobs', {'status': 'waiting', 'error': 'Waiting for: ${_condLabel(cond)}'}, 'id=?', [id]);
    return id;
  }

  String _condLabel(String c) => switch (c) {
        'wifi_charging' => 'Wi-Fi and charging',
        'server_only' => 'server-only generation',
        _ => 'nothing',
      };

  Future<bool> _conditionsMet(String cond, Book book) async {
    if (cond == 'always') return true;
    if (cond == 'server_only') return app.settings.engineFor(_bookLang(book)) == 'kokoro-remote';
    final d = await Native.deviceStatus();
    return d.charging; // Wi-Fi is enforced by WorkManager constraints for scheduled checks.
  }

  /// Jobs the run loops are working on right now (empty when idle).
  final Set<int> _active = {};

  /// Their books: two jobs of one book share its parts folder, so they never run together.
  final Set<int> _activeBooks = {};

  /// Replaces the real work of a job in scheduler tests.
  @visibleForTesting
  Future<void> Function(TtsJob)? runJobOverride;

  // Settings travel with the library folder, so the desktop keeps its own keys: a phone that
  // opens the same library must not inherit a PC's GPU, core split or parallel books.
  static final bool _desktop = Platform.isWindows || Platform.isLinux;
  static String get workersKey => _desktop ? 'desktopWorkers' : 'localWorkers';
  static String get threadsKey => _desktop ? 'desktopThreads' : 'localThreads';

  int get _maxLanes => _desktop ? app.settings.get<int>('booksAtOnce').clamp(1, 8).toInt() : 1;

  /// True while any audiobook is being generated on this device.
  bool get busy => _active.isNotEmpty;

  /// Job the user asked to run next ("Run now"), ahead of the queue.
  int? _priorityJobId;

  /// Jobs the user started by hand: they ignore the charger / battery limits.
  final Set<int> _forced = {};

  /// Position in line of each waiting job (1 = next), for the Queue screen.
  Map<int, int> queuePositions() {
    final rows = app.db.query("SELECT id FROM tts_jobs WHERE status='queued' AND $_phoneOnly ORDER BY id");
    final ids = [for (final r in rows) r['id'] as int];
    if (_priorityJobId != null && ids.remove(_priorityJobId)) ids.insert(0, _priorityJobId!);
    return {for (var i = 0; i < ids.length; i++) ids[i]: i + 1};
  }

  /// Start this job now: it jumps the queue and ignores the charging / battery
  /// conditions. A different job that is running goes back into the queue
  /// (nothing is lost) and continues afterwards.
  void runNow(int jobId) {
    final j = job(jobId);
    if (j == null) return;
    if (j.onServer) {
      unawaited(app.serverBuilds.resume(jobId));
      return;
    }
    DebugLog.info('tts', 'Run now: job $jobId (${j.status})');
    _forced.add(jobId);
    _priorityJobId = jobId;
    if (j.status == 'failed' || j.failed > 0) {
      app.db.exec("UPDATE tts_chunks SET status='pending', attempts=0, error=NULL WHERE job_id=? AND status='failed'", [jobId]);
      app.db.update('tts_jobs', {'failed_chunks': 0}, 'id=?', [jobId]);
    }
    if (j.status != 'running') {
      if (!_active.contains(jobId)) {
        app.db.exec("UPDATE tts_chunks SET status='pending' WHERE job_id=? AND status='running'", [jobId]);
      }
      app.db.update('tts_jobs', {'status': 'queued', 'error': null, 'updated_at': nowMs()}, 'id=?', [jobId]);
    }
    // A running book yields only when every slot is taken.
    final active = _active.length >= _maxLanes ? _active.where((id) => id != jobId).firstOrNull : null;
    if (active != null) {
      // Yield: the running job's workers stop after their current part.
      app.db.update('tts_jobs', {'status': 'queued', 'updated_at': nowMs()}, 'id=?', [active]);
      status.value = 'Switching to the book you chose…';
    }
    kick();
  }

  /// Start every paused or waiting job.
  void resumeAll() {
    for (final r in app.db.query("SELECT id FROM tts_jobs WHERE status IN ('paused','waiting','paused_timeout')")) {
      resume(r['id'] as int);
    }
  }

  /// Stop all generation (used before moving the library). Returns the jobs
  /// that were running or queued, to put back in line afterwards.
  Future<List<int>> haltAll() async {
    final ids = [
      for (final r in app.db.query("SELECT id FROM tts_jobs WHERE status IN ('running','queued') AND $_phoneOnly")) r['id'] as int,
    ];
    for (final id in ids) {
      app.db.update('tts_jobs', {'status': 'paused', 'updated_at': nowMs()}, 'id=?', [id]);
    }
    for (var i = 0; i < 160 && _active.isNotEmpty; i++) {
      await Future.delayed(const Duration(milliseconds: 250));
    }
    return ids;
  }

  /// Pause: workers finish the part they are on (a few seconds) and stop.
  /// Everything made so far is kept; Resume continues from there.
  void pause(int jobId) {
    final j = job(jobId);
    if (j != null && j.onServer) {
      unawaited(app.serverBuilds.pause(jobId));
      return;
    }
    if (j == null || !const {'running', 'queued', 'waiting', 'paused_timeout'}.contains(j.status)) return;
    app.db.update('tts_jobs', {'status': 'paused', 'error': null, 'updated_at': nowMs()}, 'id=?', [jobId]);
    if (_active.contains(jobId)) status.value = 'Pausing… finishing the current part';
    DebugLog.info('tts', 'Job $jobId paused');
  }

  void resume(int jobId) {
    if (job(jobId)?.onServer ?? false) {
      unawaited(app.serverBuilds.resume(jobId));
      return;
    }
    // A part that was mid-synthesis when the job paused goes back in line.
    if (!_active.contains(jobId)) {
      app.db.exec("UPDATE tts_chunks SET status='pending' WHERE job_id=? AND status='running'", [jobId]);
    }
    app.db.update('tts_jobs', {'status': 'queued', 'error': null, 'updated_at': nowMs()}, 'id=?', [jobId]);
    kick();
  }

  void retryFailed(int jobId) {
    if (job(jobId)?.onServer ?? false) {
      unawaited(app.serverBuilds.resume(jobId));
      return;
    }
    app.db.exec("UPDATE tts_chunks SET status='pending', attempts=0, error=NULL WHERE job_id=? AND status='failed'", [jobId]);
    app.db.update('tts_jobs', {'status': 'queued', 'failed_chunks': 0, 'error': null}, 'id=?', [jobId]);
    kick();
  }

  /// Cancel: stop and throw away this job's progress. Already-finished
  /// audiobooks are not touched.
  Future<void> cancel(int jobId) async {
    if (job(jobId)?.onServer ?? false) return app.serverBuilds.cancel(jobId);
    app.db.update('tts_jobs', {'status': 'cancelled', 'updated_at': nowMs()}, 'id=?', [jobId]);
    DebugLog.info('tts', 'Job $jobId cancelled');
    if (_active.contains(jobId)) {
      status.value = 'Cancelling…';
      // Let the workers notice and stop before removing the job's data.
      for (var i = 0; i < 120 && _active.contains(jobId); i++) {
        await Future.delayed(const Duration(milliseconds: 250));
      }
    }
    await _deleteJobData(jobId);
  }

  Future<void> deleteJob(int jobId) async {
    final j = job(jobId);
    if (j != null && j.onServer) return app.serverBuilds.remove(jobId);
    if (j != null && (j.status == 'running' || _active.contains(jobId))) {
      await cancel(jobId);
      return;
    }
    await _deleteJobData(jobId);
  }

  Future<void> _deleteJobData(int jobId) async {
    final dir = Directory(p.join(_cacheDir, 'job_$jobId'));
    if (await dir.exists()) await dir.delete(recursive: true);
    app.db.transaction(() {
      app.db.exec('DELETE FROM tts_chunks WHERE job_id=?', [jobId]);
      app.db.exec('DELETE FROM tts_chapters WHERE job_id=?', [jobId]);
      app.db.exec('DELETE FROM tts_jobs WHERE id=?', [jobId]);
    });
    app.db.touch('tts_jobs');
  }

  // ------------------------------------------------------------------ run loop

  Future<void> start() async {
    // Anything that was mid-flight when the app died goes back to pending.
    app.db.exec("UPDATE tts_chunks SET status='pending' WHERE status='running'");
    app.db.exec("UPDATE tts_jobs SET status='queued' WHERE status='running' AND $_phoneOnly");
    // Let the first screens draw (and the reader open) before a resumed job
    // starts competing for the main isolate.
    await Future.delayed(const Duration(seconds: 4));
    Native.generationTimeouts.listen((_) {
      // Android's 6-hour limit: checkpoint (everything is already saved) and stop.
      app.db.exec("UPDATE tts_jobs SET status='paused_timeout', error=? WHERE status IN ('running','queued') AND $_phoneOnly",
          ['Paused by Android\'s 6-hour background limit; resumes when you open the app.']);
      app.db.touch('tts_jobs');
    });
    kick();
  }

  void onAppResumed() {
    final n = app.db.scalar("SELECT COUNT(*) FROM tts_jobs WHERE status='paused_timeout'") as int? ?? 0;
    if (n > 0) {
      app.db.exec("UPDATE tts_jobs SET status='queued', error=NULL WHERE status='paused_timeout'");
      app.db.touch('tts_jobs');
    }
    // Waiting auto-generation jobs: re-check their conditions.
    for (final r in app.db.query("SELECT * FROM tts_jobs WHERE status='waiting'")) {
      final b = app.library.bookById(r['book_id'] as int);
      if (b == null) continue;
      _conditionsMet(app.settings.get<String>('autoGenCondition'), b).then((ok) {
        if (ok) resume(r['id'] as int);
      });
    }
    kick();
  }

  void kick() {
    if (app.libraryMoved) return;
    // One run loop per book generating at once; a loop with nothing to claim ends at once.
    while (_lanes < _maxLanes) {
      _lanes++;
      unawaited(_run().whenComplete(() => _lanes--));
    }
  }

  Future<void> _run() async {
    var acquired = false;
    try {
      while (true) {
        // booksAtOnce was lowered: this loop ends once the others fill the slots.
        if (_active.length >= _maxLanes) break;
        Map<String, Object?>? r;
        if (_priorityJobId != null && !_active.contains(_priorityJobId)) {
          r = app.db.first("SELECT * FROM tts_jobs WHERE id=? AND status IN ('queued','running') AND $_phoneOnly", [_priorityJobId]);
          if (r == null) _priorityJobId = null;
          if (r != null && _activeBooks.contains(r['book_id'])) r = null; // its book is busy: it goes first once free
        }
        final skip = _activeBooks.isEmpty ? '' : 'AND book_id NOT IN (${_activeBooks.join(',')})';
        r ??= app.db.first("SELECT * FROM tts_jobs WHERE status IN ('queued','running') AND $_phoneOnly $skip ORDER BY id LIMIT 1");
        if (r == null) break;
        // Claim it before the first await, so another run loop cannot take it too.
        final j = TtsJob(r);
        _active.add(j.id);
        _activeBooks.add(j.bookId);
        if (!acquired) {
          acquired = true;
          await acquireService('Generating audiobook');
        }
        app.db.update('tts_jobs', {'status': 'running', 'updated_at': nowMs()}, 'id=?', [j.id]);
        try {
          await (runJobOverride ?? _runJob)(j);
        } catch (e, st) {
          DebugLog.error('tts', 'Job ${j.id} failed: $e', st);
          // Do not turn a pause or cancel into "failed".
          if (_jobActive(j.id)) app.db.update('tts_jobs', {'status': 'failed', 'error': e.toString()}, 'id=?', [j.id]);
        } finally {
          _active.remove(j.id);
          _activeBooks.remove(j.bookId);
          if (!_jobActive(j.id)) status.value = null;
        }
      }
    } finally {
      if (_active.isEmpty) {
        status.value = null;
        etaSeconds.value = null;
      }
      if (acquired) await releaseService('Generating audiobook');
    }
  }

  bool _jobActive(int jobId) => (app.db.scalar('SELECT status FROM tts_jobs WHERE id=?', [jobId]) as String?) == 'running';

  Future<void> _refreshDevice() async {
    if (DateTime.now().difference(_deviceAt) < const Duration(seconds: 30)) return;
    _device = await Native.deviceStatus();
    _deviceAt = DateTime.now();
  }

  /// Local work is held back when the phone is hot, the battery is low, or the
  /// user only allows it while charging.
  String? _localBlockedReason() {
    if (app.settings.get<bool>('onlyWhileCharging') && !_device.charging) return 'Waiting for the charger';
    if (!_device.charging && _device.battery < app.settings.get<int>('batteryMinPercent')) {
      return 'Battery low (${_device.battery}%)';
    }
    if (app.settings.get<bool>('thermalThrottle') && _device.thermal >= 4) return 'Phone is too hot; cooling down';
    return null;
  }

  int _localConcurrency(int configured) {
    if (app.settings.get<bool>('thermalThrottle') && _device.thermal >= 3) return 1;
    return configured;
  }

  Future<void> _runJob(TtsJob j) async {
    final book = app.library.bookById(j.bookId);
    if (book == null) throw StateError('Book was removed');
    if (book.isPdf) throw StateError('Audiobooks are not made from PDFs.');
    await Directory(p.join(_cacheDir, 'job_${j.id}')).create(recursive: true);
    await Directory(app.paths.partsDir(book.id)).create(recursive: true);

    // Already-cached chunks (resume, or identical text in another job) are free.
    await _markCachedDone(j.id);
    // Chapters whose chunks are all done but not encoded yet.
    _scheduleReadyChapters(j.id, book);

    final engines = app.db
        .query("SELECT DISTINCT engine FROM tts_chunks WHERE job_id=? AND status='pending'", [j.id])
        .map((r) => r['engine'] as String)
        .toList();
    final workers = <Future<void>>[];
    final startedAt = DateTime.now();
    for (final e in engines) {
      final eng = await engine(e);
      if (eng == null) {
        // Model missing: fall back where possible.
        _fallbackChunks(j.id, e, 'Engine $e is not installed');
        continue;
      }
      final n = eng.id == 'kokoro-remote'
          ? app.settings.get<int>('remoteParallel').clamp(1, 4).toInt()
          : eng.caps.maxParallel.clamp(1, 8).toInt();
      for (var k = 0; k < n; k++) {
        workers.add(_worker(j, book, eng, k));
      }
    }
    final progressTimer = Timer.periodic(const Duration(seconds: 3), (_) => _updateProgress(j.id, book, startedAt));
    try {
      await Future.wait(workers);
      // A fallback may have created chunks for another engine; run again.
      final more = app.db.scalar("SELECT COUNT(*) FROM tts_chunks WHERE job_id=? AND status='pending'", [j.id]) as int? ?? 0;
      if (more > 0 && _jobActive(j.id)) {
        final again = TtsJob(app.db.first('SELECT * FROM tts_jobs WHERE id=?', [j.id])!);
        progressTimer.cancel();
        return _runJob(again);
      }
      await _encodeChains[book.id];
    } finally {
      progressTimer.cancel();
    }
    if (!_jobActive(j.id)) return; // paused / cancelled
    _updateCounts(j.id);
    final failed = app.db.scalar("SELECT COUNT(*) FROM tts_chunks WHERE job_id=? AND status='failed'", [j.id]) as int? ?? 0;
    if (failed > 0) {
      app.db.update('tts_jobs', {'status': 'failed', 'error': '$failed chunks failed. Tap "Retry failed".'}, 'id=?', [j.id]);
      return;
    }
    final pendingCh = app.db.scalar("SELECT COUNT(*) FROM tts_chapters WHERE job_id=? AND status!='encoded'", [j.id]) as int? ?? 0;
    if (pendingCh > 0) {
      _scheduleReadyChapters(j.id, book);
      await _encodeChains[book.id];
    }
    status.value = 'Writing audiobook';
    await _finalize(j, book);
    app.db.update('tts_jobs', {'status': 'done', 'updated_at': nowMs(), 'error': null}, 'id=?', [j.id]);
    unawaited(HapticFeedback.mediumImpact());
    unawaited(Native.notify(book.title, j.mode == 'append' ? 'New chapters added to the audiobook' : 'Audiobook ready'));
    if (app.settings.get<bool>('deleteChunkCache')) unawaited(_cleanupJobCache(j.id));
  }

  /// One file check per chunk used to run on the main isolate (thousands of
  /// existsSync calls on shared storage for a long book, every resume).
  Future<void> _markCachedDone(int jobId) async {
    final rows = app.db.query("SELECT id, hash FROM tts_chunks WHERE job_id=? AND status='pending'", [jobId]);
    if (rows.isEmpty) return;
    final found = await cachedChunkSamples(_cacheDir, [for (final r in rows) r['hash'] as String]);
    if (found.isNotEmpty) {
      app.db.transaction(() {
        for (final r in rows) {
          final n = found[r['hash'] as String];
          if (n != null) app.db.exec("UPDATE tts_chunks SET status='done', samples=? WHERE id=?", [n, r['id']]);
        }
      });
    }
    _updateCounts(jobId);
  }

  void _fallbackChunks(int jobId, String fromEngine, String reason) {
    // Kokoro on the phone covers Chinese (and Japanese if enabled) when the
    // server or a model is unavailable.
    if (!app.settings.get<bool>('offlineFallback')) {
      app.db.exec("UPDATE tts_chunks SET status='failed', error=? WHERE job_id=? AND engine=? AND status='pending'",
          [reason, jobId, fromEngine]);
      return;
    }
    final rows = app.db.query("SELECT id, lang, text FROM tts_chunks WHERE job_id=? AND engine=? AND status='pending'", [jobId, fromEngine]);
    for (final r in rows) {
      final lang = r['lang'] as String;
      String? to;
      String? voice;
      if (fromEngine == 'kokoro-remote' && (lang == 'zh' || (lang == 'ja' && (app.settings.get<bool>('kokoroLocalJa'))))) {
        to = 'kokoro-local';
        final pr = app.voices.list(lang: lang).where((x) => x.engine == 'kokoro-local').firstOrNull;
        voice = pr?.voice ?? (lang == 'zh' ? '45:zf_xiaobei' : '37:jf_alpha');
      } else if (fromEngine == 'pocket-local' && lang == 'en') {
        to = 'kokoro-remote';
        final pr = app.voices.list(lang: 'en').where((x) => x.engine == 'kokoro-remote').firstOrNull;
        voice = pr?.voice ?? 'af_heart';
      }
      // Last resort: the phone's own voice for that language (offline).
      if (to == null && fromEngine != 'os-tts') {
        to = 'os-tts';
        voice = '';
      }
      if (to == null || to == fromEngine) {
        app.db.exec("UPDATE tts_chunks SET status='failed', error=? WHERE id=?", [reason, r['id']]);
      } else {
        app.db.exec('UPDATE tts_chunks SET engine=?, voice=?, hash=? WHERE id=?',
            [to, voice, _chunkHash(r['text'] as String, to, voice!, 1.0, lang), r['id']]);
      }
    }
  }

  Map<String, Object?>? _claim(int jobId, String engine) {
    final r = app.db.first(
      "SELECT * FROM tts_chunks WHERE job_id=? AND engine=? AND status='pending' ORDER BY chapter_index, seq LIMIT 1",
      [jobId, engine],
    );
    if (r == null) return null;
    app.db.exec("UPDATE tts_chunks SET status='running' WHERE id=?", [r['id']]);
    return r;
  }

  Future<void> _worker(TtsJob j, Book book, TtsEngine eng, int slot) async {
    var serverDownSince = 0;
    while (_jobActive(j.id)) {
      final pendingLeft = app.db.scalar(
              "SELECT COUNT(*) FROM tts_chunks WHERE job_id=? AND engine=? AND status='pending'", [j.id, eng.id]) as int? ??
          0;
      if (pendingLeft == 0) return;
      if (!eng.isRemote) {
        await _refreshDevice();
        final blocked = _localBlockedReason();
        final limited = blocked != null && !_forced.contains(j.id);
        if (limited || slot >= _localConcurrency(eng.caps.maxParallel)) {
          if (limited) status.value = '$blocked · tap "Run now" to ignore';
          await Future.delayed(const Duration(seconds: 20));
          continue;
        }
      }
      // The server gets at most remoteParallel requests from this install, however many books run.
      if (eng.id == 'kokoro-remote' && _remoteBusy >= app.settings.get<int>('remoteParallel').clamp(1, 4)) {
        await Future.delayed(const Duration(milliseconds: 500));
        continue;
      }
      final c = _claim(j.id, eng.id);
      if (c == null) return;
      final id = c['id'] as int;
      final text = c['text'] as String;
      final lang = c['lang'] as String? ?? 'en';
      final normalize = switch (lang) {
        'ja' => app.settings.get<bool>('normalizeJa'),
        'zh' => app.settings.get<bool>('normalizeZh'),
        _ => app.settings.get<bool>('normalizeEn'),
      };
      // Pocket TTS and on-phone Kokoro need numbers spelled out; other engines do it themselves.
      final speakText = ((eng.id == 'pocket-local' || eng.id == 'kokoro-local') && lang == 'en') ? normalizeEnglish(text) : text;
      final sw = Stopwatch()..start();
      try {
        final ours = eng.id == 'kokoro-remote';
        if (ours) _remoteBusy++;
        final pcm = await synthesizeFitting(
          eng,
          speakText,
          c['voice'] as String,
          SynthParams(
            speed: (c['speed'] as num?)?.toDouble() ?? 1.0,
            lang: lang,
            normalize: normalize,
            wantWords: eng.supportsWordTimings && app.settings.get<bool>('readAlongWords'),
          ),
        ).whenComplete(() {
          if (ours) _remoteBusy--;
        });
        sw.stop();
        final path = p.join(_cacheDir, '${c['hash']}.pcm');
        final sampleCount = await processAndSaveChunk(pcm.samples, pcm.sampleRate, kSampleRate, path);
        app.db.exec("UPDATE tts_chunks SET status='done', samples=?, words=?, error=NULL WHERE id=?", [
          sampleCount,
          pcm.words == null ? null : jsonEncode(pcm.words!.map((w) => w.toJson()).toList()),
          id,
        ]);
        final cps = text.length / (sw.elapsedMilliseconds / 1000.0).clamp(0.05, 1e9);
        final prev = _charsPerSec[eng.id];
        _charsPerSec[eng.id] = prev == null ? cps : prev * 0.85 + cps * 0.15;
        serverDownSince = 0;
        _updateCounts(j.id);
        _chapterMaybeReady(j.id, book, c['chapter_index'] as int);
      } on ProviderError catch (e) {
        switch (e.kind) {
          case ProviderErrorKind.rateLimited:
            // Not a failure: wait as long as the provider asked, then go on.
            app.db.exec("UPDATE tts_chunks SET status='pending' WHERE id=?", [id]);
            final wait = e.retryAfter ?? const Duration(seconds: 20);
            status.value = '${e.message} · resumes by itself';
            await Future.delayed(wait < const Duration(seconds: 1) ? const Duration(seconds: 1) : wait);
          case ProviderErrorKind.auth || ProviderErrorKind.quota:
            // Needs the user: pause the whole job with the provider's reason.
            app.db.exec("UPDATE tts_chunks SET status='pending' WHERE id=?", [id]);
            if (_jobActive(j.id)) {
              app.db.update('tts_jobs', {'status': 'paused', 'error': e.message, 'updated_at': nowMs()}, 'id=?', [j.id]);
              DebugLog.info('tts', 'Job ${j.id} paused: ${e.message}');
            }
            return;
          case ProviderErrorKind.badRequest:
            // This text was refused; the rest of the book goes on.
            app.db.exec("UPDATE tts_chunks SET status='failed', attempts=5, error=? WHERE id=?", [e.message, id]);
            _updateCounts(j.id);
          case ProviderErrorKind.unavailable:
            app.db.exec("UPDATE tts_chunks SET status='pending', error=? WHERE id=?", [e.message, id]);
            if (serverDownSince == 0) serverDownSince = nowMs();
            if (app.settings.get<bool>('offlineFallback') && nowMs() - serverDownSince > 60000) {
              _fallbackChunks(j.id, eng.id, e.message);
              return;
            }
            status.value = e.message;
            await Future.delayed(const Duration(seconds: 30));
          case ProviderErrorKind.transient:
            final attempts = (c['attempts'] as int? ?? 0) + 1;
            app.db.exec("UPDATE tts_chunks SET status=?, attempts=?, error=? WHERE id=?",
                [attempts >= 5 ? 'failed' : 'pending', attempts, e.message, id]);
            if (attempts >= 5) {
              _updateCounts(j.id);
            } else {
              await Future.delayed(Duration(seconds: 2 << attempts));
            }
        }
      } on EngineUnavailable catch (e) {
        app.db.exec("UPDATE tts_chunks SET status='pending', error=? WHERE id=?", [e.message, id]);
        if (eng.isRemote) {
          // Server unreachable or token rejected: offline fallback, else wait and retry.
          if (serverDownSince == 0) serverDownSince = nowMs();
          if (app.settings.get<bool>('offlineFallback') && nowMs() - serverDownSince > 60000) {
            _fallbackChunks(j.id, eng.id, e.message);
            return;
          }
          status.value = 'Server unavailable: ${e.message}';
          await Future.delayed(const Duration(seconds: 30));
        } else {
          _fallbackChunks(j.id, eng.id, e.message);
          return;
        }
      } catch (e) {
        final attempts = (c['attempts'] as int? ?? 0) + 1;
        if (attempts >= 5) {
          app.db.exec("UPDATE tts_chunks SET status='failed', attempts=?, error=? WHERE id=?", [attempts, e.toString(), id]);
          _updateCounts(j.id);
        } else {
          app.db.exec("UPDATE tts_chunks SET status='pending', attempts=?, error=? WHERE id=?", [attempts, e.toString(), id]);
          // Exponential back-off, mostly for the server.
          await Future.delayed(Duration(seconds: 2 << attempts));
        }
      }
    }
  }

  void _updateCounts(int jobId) {
    final counts = chunkCounts(jobId);
    final done = (counts['done'] ?? 0) + (counts['skipped'] ?? 0);
    final audio = app.db.scalar("SELECT COALESCE(SUM(samples),0) FROM tts_chunks WHERE job_id=? AND status='done'", [jobId]) as int? ?? 0;
    app.db.update(
      'tts_jobs',
      {'done_chunks': done, 'failed_chunks': counts['failed'] ?? 0, 'audio_ms_done': audio * 1000 ~/ kSampleRate, 'updated_at': nowMs()},
      'id=?',
      [jobId],
    );
  }

  void _updateProgress(int jobId, Book book, DateTime startedAt) {
    final r = app.db.first(
        "SELECT COALESCE(SUM(LENGTH(text)),0) AS chars FROM tts_chunks WHERE job_id=? AND status IN ('pending','running')", [jobId]);
    final remaining = (r?['chars'] as int?) ?? 0;
    final engines = app.db
        .query("SELECT DISTINCT engine FROM tts_chunks WHERE job_id=? AND status IN ('pending','running')", [jobId])
        .map((e) => e['engine'] as String);
    var tp = 0.0;
    for (final e in engines) {
      tp += (_charsPerSec[e] ?? 0) * (e == 'kokoro-remote' ? app.settings.get<int>('remoteParallel') : 1);
    }
    etaSeconds.value = tp > 0 ? (remaining / tp).round() : null;
    final j = job(jobId);
    if (j == null) return;
    final chapters = chapterStates(jobId);
    final enc = chapters.where((c) => c['status'] == 'encoded').length;
    final eta = etaSeconds.value;
    final etaText = eta == null ? '' : ' · ${_fmtDuration(eta)} left';
    status.value = '${j.done}/${j.total} parts · $enc/${chapters.length} chapters$etaText';
    if (DateTime.now().difference(_lastNotify) > const Duration(seconds: 5)) {
      _lastNotify = DateTime.now();
      unawaited(Native.updateGenerationService(book.title, status.value!, j.done, j.total));
    }
  }

  static String _fmtDuration(int s) {
    if (s < 90) return '${s}s';
    if (s < 5400) return '${(s / 60).round()} min';
    return '${(s / 3600).toStringAsFixed(1)} h';
  }

  // --------------------------------------------------------------- chapters

  void _scheduleReadyChapters(int jobId, Book book) {
    for (final c in chapterStates(jobId)) {
      if (c['status'] != 'encoded') _chapterMaybeReady(jobId, book, c['chapter_index'] as int);
    }
  }

  void _chapterMaybeReady(int jobId, Book book, int chapter) {
    final open = app.db.scalar(
      "SELECT COUNT(*) FROM tts_chunks WHERE job_id=? AND chapter_index=? AND status NOT IN ('done','skipped')",
      [jobId, chapter],
    ) as int?;
    if ((open ?? 1) > 0) return;
    final st = app.db.scalar('SELECT status FROM tts_chapters WHERE job_id=? AND chapter_index=?', [jobId, chapter]);
    if (st == 'encoded') return;
    final key = '$jobId:$chapter';
    if (!_encoding.add(key)) return;
    // Encoding runs in parallel with synthesis, one chapter at a time per book.
    _encodeChains[book.id] = (_encodeChains[book.id] ?? Future.value()).then((_) => _encodeChapter(jobId, book, chapter)).catchError((e) {
      debugPrint('encode failed: $e');
    }).whenComplete(() => _encoding.remove(key));
  }

  Future<void> _encodeChapter(int jobId, Book book, int chapter) async {
    final job = this.job(jobId);
    if (job == null) return;
    final profiles = (jsonDecode(job.row['profiles'] as String? ?? '{}') as Map).map(
      (k, v) => MapEntry(k as String, VoiceProfile.fromJson(Map<String, dynamic>.from(v as Map))),
    );
    final main = profiles[_bookLang(book)] ?? (profiles.isEmpty ? null : profiles.values.first);
    final sentenceMs = main?.sentencePauseMs ?? app.settings.sentencePauseMs;
    final paragraphMs = main?.paragraphPauseMs ?? app.settings.paragraphPauseMs;
    final chapterMs = main?.chapterPauseMs ?? app.settings.chapterPauseMs;

    final chunks = app.db.query(
      'SELECT * FROM tts_chunks WHERE job_id=? AND chapter_index=? ORDER BY seq',
      [jobId, chapter],
    );
    final pcmPath = p.join(_cacheDir, 'job_$jobId', 'ch_$chapter.pcm');
    final sink = File(pcmPath).openWrite();
    var samplesWritten = 0;
    final timing = <Map<String, dynamic>>[];
    for (final c in chunks) {
      if (c['status'] != 'done') continue;
      final f = File(p.join(_cacheDir, '${c['hash']}.pcm'));
      if (!await f.exists()) continue;
      final bytes = await f.readAsBytes();
      final startMs = samplesWritten * 1000 ~/ kSampleRate;
      sink.add(bytes);
      samplesWritten += bytes.length ~/ 2;
      final endMs = samplesWritten * 1000 ~/ kSampleRate;
      final loc = jsonDecode(c['locator'] as String? ?? '{}') as Map;
      timing.add({
        's': startMs,
        'e': endMs,
        't': c['text'],
        'k': c['kind'],
        'h': loc['href'],
        'p': loc['para'],
        if (c['words'] != null) 'w': jsonDecode(c['words'] as String),
      });
      final pauseMs = c['kind'] == 'title' ? paragraphMs + 200 : ((c['para_end'] as int? ?? 0) == 1 ? paragraphMs : sentenceMs);
      final silence = silenceBytes(pauseMs, kSampleRate);
      sink.add(silence);
      samplesWritten += silence.length ~/ 2;
    }
    final tail = silenceBytes(chapterMs, kSampleRate);
    sink.add(tail);
    samplesWritten += tail.length ~/ 2;
    await sink.close();

    final title = app.db.scalar('SELECT title FROM tts_chapters WHERE job_id=? AND chapter_index=?', [jobId, chapter]) as String? ??
        'Chapter ${chapter + 1}';
    final partsDir = app.paths.partsDir(book.id);
    final aac = p.join(partsDir, 'ch_${chapter.toString().padLeft(5, '0')}.aac');
    final r = await Native.encodeAac(
      pcmPath: pcmPath,
      outPath: aac,
      sampleRate: kSampleRate,
      bitrate: app.settings.get<int>('bitrateKbps') * 1000,
    );
    await File(pcmPath).delete();
    await recordPart(book.id, chapter, title, r.durationMs, p.basename(aac), timing);
    app.db.exec('UPDATE tts_chapters SET status=?, frames=?, duration_ms=? WHERE job_id=? AND chapter_index=?',
        ['encoded', r.frames, r.durationMs, jobId, chapter]);
    app.db.touch('tts_chapters');
  }

  /// Adds one encoded chapter to the book's parts manifest, so appends and
  /// play-while-generating know titles and timing. Server builds use it too.
  Future<void> recordPart(int bookId, int chapter, String title, int durationMs, String file, List<dynamic> timing) async {
    final manifestFile = File(p.join(app.paths.partsDir(bookId), 'manifest.json'));
    Map<String, dynamic> manifest = {};
    if (await manifestFile.exists()) {
      try {
        manifest = jsonDecode(await manifestFile.readAsString()) as Map<String, dynamic>;
      } catch (_) {}
    }
    manifest['$chapter'] = {'title': title, 'durationMs': durationMs, 'file': file, 'timing': timing};
    await atomicWriteString(manifestFile.path, jsonEncode(manifest));
  }

  /// Stitches the book's parts into the library's M4B (same as a phone build).
  Future<void> finalizeParts(TtsJob j, Book book) => _finalize(j, book);

  /// Parts already encoded for a book (play while generating).
  List<AudioChapter> encodedParts(int bookId) {
    final dir = app.paths.partsDir(bookId);
    final f = File(p.join(dir, 'manifest.json'));
    if (!f.existsSync()) return const [];
    try {
      final m = jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
      final keys = m.keys.map(int.parse).toList()..sort();
      return [
        for (final k in keys)
          if (File(p.join(dir, (m['$k'] as Map)['file'] as String)).existsSync())
            AudioChapter(
              title: (m['$k'] as Map)['title'] as String,
              startMs: 0,
              durationMs: ((m['$k'] as Map)['durationMs'] as num).toInt(),
              file: app.paths.rel(p.join(dir, (m['$k'] as Map)['file'] as String)),
            ),
      ];
    } catch (_) {
      return const [];
    }
  }

  Future<void> _finalize(TtsJob j, Book book) async {
    final dir = app.paths.partsDir(book.id);
    final manifest = jsonDecode(await File(p.join(dir, 'manifest.json')).readAsString()) as Map<String, dynamic>;
    final keys = manifest.keys.map(int.parse).toList()..sort();
    final chapters = <AacChapter>[];
    for (final k in keys) {
      final m = manifest['$k'] as Map;
      final path = p.join(dir, m['file'] as String);
      if (await File(path).exists()) chapters.add(AacChapter(m['title'] as String, path));
    }
    Uint8List? cover;
    final cp = app.library.coverPath(book);
    if (cp != null && await File(cp).exists()) cover = await File(cp).readAsBytes();
    final out = p.join(app.paths.audiobookDir(book.id), '${safeName(book.title, max: 80)}.m4b');
    final res = await writeM4bInBackground(
      outPath: out,
      chapters: chapters,
      sampleRate: kSampleRate,
      bitrate: app.settings.get<int>('bitrateKbps') * 1000,
      title: book.title,
      artist: book.author,
      album: book.title,
      cover: cover,
    );
    // timing.json: every chunk with its absolute start time and text locator.
    final timing = <Map<String, dynamic>>[];
    for (var i = 0; i < keys.length && i < res.chapterStartMs.length; i++) {
      final m = manifest['${keys[i]}'] as Map;
      final base = res.chapterStartMs[i];
      for (final t in (m['timing'] as List? ?? const [])) {
        final e = Map<String, dynamic>.from(t as Map);
        e['s'] = (e['s'] as num).toInt() + base;
        e['e'] = (e['e'] as num).toInt() + base;
        e['c'] = i;
        timing.add(e);
      }
    }
    final timingPath = p.join(app.paths.audiobookDir(book.id), 'timing.json');
    await atomicWriteString(timingPath, jsonEncode({'version': 1, 'entries': timing}));
    if (cover != null) await atomicWriteBytes(p.join(app.paths.audiobookDir(book.id), cover[0] == 0x89 ? 'cover.png' : 'cover.jpg'), cover);
    final abChapters = <AudioChapter>[];
    for (var i = 0; i < chapters.length; i++) {
      final s = res.chapterStartMs[i];
      final e = i + 1 < chapters.length ? res.chapterStartMs[i + 1] : res.durationMs;
      abChapters.add(AudioChapter(title: chapters[i].title, startMs: s, durationMs: e - s));
    }
    // Delete an older .m4b with a different name (book renamed).
    for (final f in Directory(app.paths.audiobookDir(book.id)).listSync().whereType<File>()) {
      if (f.path.endsWith('.m4b') && f.path != out) await f.delete();
    }
    app.db.insert(
      'audiobooks',
      {
        'book_id': book.id,
        'path': app.paths.rel(out),
        'title': book.title,
        'duration_ms': res.durationMs,
        'chapters': jsonEncode(abChapters.map((c) => c.toJson()).toList()),
        'generated': 1,
        'timing_path': app.paths.rel(timingPath),
        'cover': book.cover,
        'updated_at': nowMs(),
      },
      replace: true,
    );
    app.audio.invalidate(book.id);
  }

  Future<void> _cleanupJobCache(int jobId) async {
    for (final r in app.db.query('SELECT hash FROM tts_chunks WHERE job_id=?', [jobId])) {
      final f = File(p.join(_cacheDir, '${r['hash']}.pcm'));
      if (await f.exists()) await f.delete();
    }
    final d = Directory(p.join(_cacheDir, 'job_$jobId'));
    if (await d.exists()) await d.delete(recursive: true);
  }

  // ---------------------------------------------------------------- preview

  /// Synthesises a short text with a profile (or the language default) and
  /// plays it.
  Future<void> speakPreview(String text, String lang, {VoiceProfile? profile}) async {
    final pr = profile ?? app.voices.forLang(lang);
    if (pr == null) throw StateError('No voice for "$lang"');
    await previewVoice(pr.engine, pr.voice, lang, speed: pr.speed, text: text);
  }

  /// Plays a short sample of [voice]. Samples are kept, so a second tap is
  /// instant and does not cost API credit.
  Future<void> previewVoice(String engineId, String voice, String lang, {double speed = 1.0, String? text}) async {
    final sample = text ?? previewTextFor(lang);
    final key = sha1.convert(utf8.encode('${app.providers.cacheTag(engineId)}|$voice|${speed.toStringAsFixed(2)}|$lang|$sample')).toString();
    final dir = Directory(p.join(app.paths.cache, 'previews'));
    await dir.create(recursive: true);
    final path = p.join(dir.path, '$key.wav');
    if (!await File(path).exists()) {
      final eng = await engine(engineId);
      if (eng == null) throw StateError('${app.providers.nameOf(engineId)} is not available');
      final speak = ((eng.id == 'pocket-local' || eng.id == 'kokoro-local') && lang == 'en') ? normalizeEnglish(sample) : sample;
      final pcm = await synthesizeFitting(eng, speak, voice, SynthParams(speed: speed, lang: lang));
      await File('$path.tmp').writeAsBytes(_wav(pcm.samples, pcm.sampleRate));
      await File('$path.tmp').rename(path);
    }
    await app.player.playPreview(path);
  }

  /// [text] in one request, or split at sentences when it is longer than the
  /// provider takes, with the pieces joined (word timings shifted to match).
  static Future<PcmAudio> synthesizeFitting(TtsEngine eng, String text, String voice, SynthParams params) async {
    final max = eng.caps.maxChars;
    if (max <= 0 || text.length <= max) return eng.synthesize(text, voice, params);
    final parts = splitToLimit(text, params.lang, max);
    final pieces = <PcmAudio>[];
    for (final t in parts) {
      pieces.add(await eng.synthesize(t, voice, params));
    }
    final rate = pieces.first.sampleRate;
    final gap = rate * 120 ~/ 1000; // a short breath between the pieces
    final total = pieces.fold<int>(0, (a, b) => a + resample(b.samples, b.sampleRate, rate).length) + gap * (pieces.length - 1);
    final out = Int16List(total);
    final words = <WordTiming>[];
    var pos = 0;
    for (var i = 0; i < pieces.length; i++) {
      final s = resample(pieces[i].samples, pieces[i].sampleRate, rate);
      final offsetMs = pos * 1000 ~/ rate;
      for (final w in pieces[i].words ?? const <WordTiming>[]) {
        words.add(WordTiming(w.word, w.startMs + offsetMs, w.endMs + offsetMs));
      }
      out.setRange(pos, pos + s.length, s);
      pos += s.length + (i < pieces.length - 1 ? gap : 0);
    }
    return PcmAudio(out, rate, words: words.isEmpty ? null : words);
  }

  /// First paragraph of a book, for the Generate sheet's preview button.
  Future<String> previewText(Book book) async {
    final chapters = await extractChapters(app, book);
    for (final c in chapters) {
      for (final pgh in c.paragraphs) {
        if (!pgh.isHeading && pgh.text.length > 40) {
          final t = cleanForSpeech(pgh.text);
          return t.length > 300 ? '${t.substring(0, 300)}…' : t;
        }
      }
    }
    return book.title;
  }

  static Uint8List _wav(Int16List s, int rate) {
    final data = int16ToBytes(s);
    final b = BytesBuilder();
    final h = ByteData(44);
    void str(int o, String v) {
      for (var i = 0; i < 4; i++) {
        h.setUint8(o + i, v.codeUnitAt(i));
      }
    }

    str(0, 'RIFF');
    h.setUint32(4, 36 + data.length, Endian.little);
    str(8, 'WAVE');
    str(12, 'fmt ');
    h.setUint32(16, 16, Endian.little);
    h.setUint16(20, 1, Endian.little);
    h.setUint16(22, 1, Endian.little);
    h.setUint32(24, rate, Endian.little);
    h.setUint32(28, rate * 2, Endian.little);
    h.setUint16(32, 2, Endian.little);
    h.setUint16(34, 16, Endian.little);
    str(36, 'data');
    h.setUint32(40, data.length, Endian.little);
    b.add(h.buffer.asUint8List());
    b.add(data);
    return b.takeBytes();
  }

  // ------------------------------------------------------------- benchmark

  /// Tries each split of [cores] (1×4, 2×2 and 4×1 for the default 4) and keeps the fastest.
  Future<String> benchmarkLocal(String engineId, {int cores = 4}) async {
    const sample = 'The quick brown fox jumps over the lazy dog. It was a bright cold day in April, and the clocks were striking thirteen.';
    final results = <String, double>{};
    final spec = engineId == 'pocket-local' ? ModelManager.pocket : ModelManager.kokoro;
    final files = app.models.files(spec);
    if (files == null) return 'Model not installed.';
    await resetLocalEngines();
    String? voice;
    if (engineId == 'pocket-local') {
      final wavs = files.pocketVoiceWavs();
      if (wavs.isEmpty) return 'No Pocket TTS voices found in the model folder.';
      voice = wavs.first;
    }
    for (final cfg in coreSplits(cores)) {
      final pool = await SherpaPool.start(files, workers: cfg.$1, threads: cfg.$2);
      try {
        final sw = Stopwatch()..start();
        var audioMs = 0;
        final futures = [
          for (var i = 0; i < cfg.$1 * 2; i++) pool.synth(sample, refWav: voice, sid: 0),
        ];
        for (final a in await Future.wait(futures)) {
          audioMs += a.durationMs;
        }
        sw.stop();
        results['${cfg.$1}×${cfg.$2}'] = audioMs / sw.elapsedMilliseconds;
      } finally {
        await pool.dispose();
      }
    }
    final best = results.entries.reduce((a, b) => a.value >= b.value ? a : b);
    final parts = best.key.split('×');
    app.settings.set(workersKey, int.parse(parts[0]));
    app.settings.set(threadsKey, int.parse(parts[1]));
    app.settings.set('localBenchmark', {for (final e in results.entries) e.key: double.parse(e.value.toStringAsFixed(2))});
    return results.entries.map((e) => '${e.key}: ${e.value.toStringAsFixed(2)}× real time').join('\n') + '\nUsing ${best.key}.';
  }
}

/// Ways to split [cores] into workers × threads for the local engine: 1, 2, 4… workers,
/// at most 8 of each (SherpaPool's limits), never more than [cores] in all.
List<(int, int)> coreSplits(int cores) {
  final c = cores.clamp(1, 64).toInt();
  return [for (var w = 1; w <= c && w <= 8; w *= 2) (w, (c ~/ w).clamp(1, 8).toInt())];
}

/// The split used before a benchmark: about 4 threads per worker, all [cores] used where they divide.
(int, int) defaultSplit(int cores) {
  final c = cores.clamp(1, 64).toInt();
  final w = ((c + 3) ~/ 4).clamp(1, 8).toInt();
  return (w, (c ~/ w).clamp(1, 8).toInt());
}
