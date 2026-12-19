import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../app_state.dart';
import '../core/debug_log.dart';
import '../core/models.dart';
import '../core/native.dart';
import 'engine.dart';
import 'kokoro_catalog.dart';
import 'kokoro_remote.dart';
import 'scheduler.dart';
import 'server_auth.dart';

/// Top level, so the isolate closure captures only its argument (a closure
/// inside a method could pull in `this`, which cannot cross isolates).
Future<List<int>> _gzipJson(Object body) => Isolate.run(() => gzip.encode(utf8.encode(jsonEncode(body))));

/// What GET /api/v1/health said.
class ServerHealth {
  const ServerHealth({
    required this.ok,
    this.isBookHeaven = false,
    this.kokoroUp = false,
    this.charsPerSecond,
    this.speedMeasured = false,
    this.storageFull = false,
    this.unlimited,
    this.usedToday,
    this.maxPerDay,
    this.latencyMs = -1,
    this.error,
  });
  final bool ok;
  final bool isBookHeaven;
  final bool kokoroUp;
  final double? charsPerSecond;
  final bool speedMeasured;
  final bool storageFull;

  /// true: an owner token (`token add`), no limits. false: the app's own
  /// self-registered token, with daily limits. null: not known.
  final bool? unlimited;
  final int? usedToday;
  final int? maxPerDay;
  final int latencyMs;
  final String? error;

  /// Why "Build on: Server" is not available, or null when it is.
  String? get unavailableReason {
    if (error != null) return error;
    if (!isBookHeaven) return 'This server is a plain Kokoro server, not Kikiyomu Server.';
    if (!kokoroUp) return 'The server is up but Kokoro is not answering.';
    if (storageFull) return 'Server storage is full; finished books are freed after 48 hours.';
    return null;
  }
}

/// Default Kokoro voice per language when the phone has no Kikiyomu profile.
const kServerDefaultVoices = kKokoroDefaultVoice;

/// Whole-book builds on Kikiyomu Server (tts.sutekihost.com/api/v1).
///
/// The phone uploads the chunked book once and gets back a session id, which
/// is saved on the book's queue row (tts_jobs.server_session); the server
/// keeps the job under the same id. From then on the app only asks for
/// progress and downloads finished chapters, so it can be closed at any time:
/// the next time it runs it picks up every saved session, downloads what is
/// ready and assembles the M4B exactly as a phone build would.
class ServerBuilds {
  ServerBuilds(this.app);
  final AppServices app;

  final Dio _dio = Dio(BaseOptions(
    connectTimeout: const Duration(seconds: 15),
    receiveTimeout: const Duration(seconds: 90),
    sendTimeout: const Duration(seconds: 120),
    validateStatus: (_) => true,
  ));

  Timer? _timer;
  bool _syncing = false;
  bool _adopted = false;

  String get _api => '${app.settings.serverUrl}/api/v1';

  Future<Map<String, String>> _headers() async {
    final t = await ServerAuth.token(app.settings);
    return {if (t != null) 'Authorization': 'Bearer $t'};
  }

  // ---------------------------------------------------------------- startup

  void start() {
    // An upload that never finished has no session to follow.
    app.db.exec(
      "UPDATE tts_jobs SET status='failed', error=? WHERE place='server' AND status='uploading' AND server_session IS NULL",
      ['The upload was interrupted. Start the build again.'],
    );
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(seconds: 20), (_) => unawaited(sync()));
    unawaited(Future.delayed(const Duration(seconds: 3), sync));
  }

  void onAppResumed() => unawaited(sync());

  bool get hasActive =>
      (app.db.scalar("SELECT COUNT(*) FROM tts_jobs WHERE place='server' AND status IN ('queued','running','paused','failed','uploading') "
                  'AND server_session IS NOT NULL') as int? ??
              0) >
          0;

  // ----------------------------------------------------------------- server

  Future<ServerHealth> health() async {
    final sw = Stopwatch()..start();
    try {
      final r = await _dio.get<dynamic>('$_api/health',
          options: Options(headers: await _headers(), receiveTimeout: const Duration(seconds: 15)));
      sw.stop();
      if (r.statusCode == 401 || r.statusCode == 403) {
        await ServerAuth.refused(r.statusCode, r.data); // re-registers on the next check if the server itself refused
        return const ServerHealth(ok: false, error: 'The server rejected the token. Tap Check again, or enter a token in Settings → TTS and voices.');
      }
      if (r.statusCode == 404) return const ServerHealth(ok: true, isBookHeaven: false);
      if (r.statusCode != 200) return ServerHealth(ok: false, error: 'Server answered HTTP ${r.statusCode}');
      var d = r.data;
      if (d is String) d = jsonDecode(d);
      final m = Map<String, dynamic>.from(d as Map);
      return ServerHealth(
        ok: true,
        isBookHeaven: m['server'] == 'bookheaven',
        kokoroUp: (m['kokoro'] as Map?)?['up'] == true,
        charsPerSecond: (m['charsPerSecond'] as num?)?.toDouble(),
        speedMeasured: m['speedMeasured'] == true,
        storageFull: (m['storage'] as Map?)?['full'] == true,
        unlimited: m.containsKey('limits') ? m['limits'] == null : null,
        usedToday: ((m['limits'] as Map?)?['usedCharsToday'] as num?)?.toInt(),
        maxPerDay: ((m['limits'] as Map?)?['maxCharsPerDay'] as num?)?.toInt(),
        latencyMs: sw.elapsedMilliseconds,
      );
    } on DioException catch (e) {
      return ServerHealth(ok: false, error: 'Server not reachable (${e.message ?? e.type.name})');
    } catch (e) {
      return ServerHealth(ok: false, error: '$e');
    }
  }

  List<String>? _voices;

  Future<List<String>> voices() async {
    if (_voices != null) return _voices!;
    final r = await _dio.get<dynamic>('$_api/voices', options: Options(headers: await _headers()));
    if (r.statusCode != 200) throw StateError('Server voices: HTTP ${r.statusCode}');
    var d = r.data;
    if (d is String) d = jsonDecode(d);
    _voices = kokoroVoiceIds((d as Map)['voices'] as List? ?? const []);
    return _voices!;
  }

  /// The server's Kokoro voices for [lang] as catalog entries (names, accents,
  /// style tags), curated blends first.
  Future<List<Voice>> voicesFor(String lang) async =>
      kokoroCatalogVoices(await voices(), nameOf: kokoroVoiceLabel, langOf: kokoroLangOfVoice).where((v) => v.lang == lang).toList();

  // ------------------------------------------------------------------ start

  /// Uploads [book] (or only [onlyChapters]) and starts a server build.
  /// Returns the local job id.
  Future<int> startBuild(Book book, {required String voice, required double speed, Set<int>? onlyChapters, String mode = 'full'}) async {
    if (book.isPdf) throw StateError('Audiobooks are not made from PDFs.');
    final prepared = await app.tts.prepareBook(book, only: onlyChapters);
    if (prepared.isEmpty) throw StateError('No text to read in this book.');
    final bookLang = app.tts.bookLang(book);

    // Voices: the one chosen for the book's language; other languages in the
    // book use their cloud profile or Kokoro's default voice.
    final profiles = <String, Map<String, Object>>{bookLang: {'voice': voice, 'speed': speed}};
    for (final c in prepared) {
      for (final ch in c.chunks) {
        if (profiles.containsKey(ch.lang) || !kServerDefaultVoices.containsKey(ch.lang)) continue;
        final pr = app.voices.forLang(ch.lang);
        profiles[ch.lang] = pr != null && pr.engine == 'kokoro-remote'
            ? {'voice': pr.voice, 'speed': pr.speed}
            : {'voice': kServerDefaultVoices[ch.lang]!, 'speed': 1.0};
      }
    }
    final main = app.voices.forLang(bookLang, bookProfileId: book.voiceProfileId);
    final body = <String, Object?>{
      'book': {'id': book.hash, 'clientId': book.id, 'title': book.title, 'author': book.author, 'lang': bookLang},
      'mode': mode,
      'profiles': profiles,
      'pauses': {
        'sentenceMs': main?.sentencePauseMs ?? app.settings.sentencePauseMs,
        'paragraphMs': main?.paragraphPauseMs ?? app.settings.paragraphPauseMs,
        'chapterMs': main?.chapterPauseMs ?? app.settings.chapterPauseMs,
      },
      'bitrateKbps': app.settings.get<int>('bitrateKbps'),
      'timestamps': app.settings.get<bool>('readAlongWords'),
      'normalize': {
        'en': app.settings.get<bool>('normalizeEn'),
        'ja': app.settings.get<bool>('normalizeJa'),
        'zh': app.settings.get<bool>('normalizeZh'),
      },
      'chapters': [
        for (final c in prepared)
          {
            'index': c.index,
            'title': c.title,
            'chunks': [
              for (final ch in c.chunks)
                {
                  'seq': ch.seq,
                  'kind': ch.kind,
                  'text': ch.text,
                  'lang': ch.lang,
                  'paraEnd': ch.paraEnd,
                  'href': ch.href,
                  'para': ch.paraIndex,
                },
            ],
          },
      ],
    };
    var total = 0;
    for (final c in prepared) {
      total += c.chunks.length;
    }

    // The queue row exists before the upload, so the Queue shows it at once.
    final jobId = app.db.transaction(() {
      final id = app.db.insert('tts_jobs', {
        'book_id': book.id,
        'status': 'uploading',
        'mode': mode,
        'title': book.title,
        'profiles': jsonEncode(profiles),
        'total_chunks': total,
        'place': 'server',
        'created_at': nowMs(),
        'updated_at': nowMs(),
      });
      for (final c in prepared) {
        app.db.exec('INSERT OR REPLACE INTO tts_chapters(job_id, chapter_index, title, status) VALUES(?,?,?,?)',
            [id, c.index, c.title, 'pending']);
      }
      return id;
    });
    app.db.touch('tts_chapters');

    try {
      final gz = await _gzipJson(body);
      final r = await _dio.post<dynamic>(
        '$_api/jobs',
        data: Stream.fromIterable([gz]),
        options: Options(headers: {
          ...await _headers(),
          'Content-Type': 'application/json',
          'Content-Encoding': 'gzip',
          Headers.contentLengthHeader: gz.length,
        }),
      );
      var d = r.data;
      if (d is String && d.isNotEmpty) {
        try {
          d = jsonDecode(d);
        } catch (_) {}
      }
      if (r.statusCode != 200 && r.statusCode != 201) {
        final msg = d is Map ? d['error'] : null;
        throw StateError(switch (r.statusCode) {
          401 || 403 => 'The server rejected the token. Check Settings → TTS and voices.',
          404 => 'This server does not offer server builds (no Kikiyomu Server at ${ttsHost()}).',
          507 => msg?.toString() ?? 'Server storage is full.',
          429 => msg?.toString() ?? 'Server limit reached. Try again later.',
          _ => 'Upload failed (HTTP ${r.statusCode})${msg == null ? '' : ': $msg'}',
        });
      }
      final m = Map<String, dynamic>.from(d as Map);
      final session = m['sessionId'] as String? ?? m['id'] as String;
      app.db.update('tts_jobs', {'server_session': session, 'status': 'queued', 'error': null, 'updated_at': nowMs()}, 'id=?', [jobId]);
      DebugLog.info('server', 'Job $jobId uploaded: session $session (${m['existing'] == true ? 'existing' : 'new'})');
      _apply(jobId, m);
      unawaited(_uploadCover(book, session));
      return jobId;
    } catch (e) {
      app.db.transaction(() {
        app.db.exec('DELETE FROM tts_chapters WHERE job_id=?', [jobId]);
        app.db.exec('DELETE FROM tts_jobs WHERE id=?', [jobId]);
      });
      app.db.touch('tts_jobs');
      if (e is DioException) throw StateError('Could not reach the server: ${e.message ?? e.type.name}');
      rethrow;
    }
  }

  String ttsHost() => Uri.tryParse(app.settings.serverUrl)?.host ?? app.settings.serverUrl;

  Future<void> _uploadCover(Book book, String session) async {
    try {
      final cp = app.library.coverPath(book);
      if (cp == null || !await File(cp).exists()) return;
      final bytes = await File(cp).readAsBytes();
      if (bytes.length > 8 * 1024 * 1024) return;
      await _dio.put<dynamic>(
        '$_api/jobs/$session/cover',
        data: Stream.fromIterable([bytes]),
        options: Options(headers: {
          ...await _headers(),
          'Content-Type': bytes.isNotEmpty && bytes[0] == 0x89 ? 'image/png' : 'image/jpeg',
          Headers.contentLengthHeader: bytes.length,
        }),
      );
    } catch (e) {
      DebugLog.info('server', 'Cover upload failed: $e');
    }
  }

  /// The last finished build of this book was made on the server.
  bool lastBuildOnServer(int bookId) =>
      (app.db.scalar("SELECT place FROM tts_jobs WHERE book_id=? AND status='done' ORDER BY id DESC LIMIT 1", [bookId]) as String?) ==
      'server';

  /// New chapters of a followed story, built on the server with the voice of
  /// the last server build.
  Future<int> startAppend(Book book, Set<int> onlyChapters) async {
    final bookLang = app.tts.bookLang(book);
    String? voice;
    var speed = 1.0;
    final last = app.db.scalar(
        "SELECT profiles FROM tts_jobs WHERE book_id=? AND place='server' AND status='done' ORDER BY id DESC LIMIT 1", [book.id]) as String?;
    try {
      final m = jsonDecode(last ?? '{}') as Map;
      final pr = m[bookLang] as Map?;
      voice = pr?['voice'] as String?;
      speed = (pr?['speed'] as num?)?.toDouble() ?? 1.0;
    } catch (_) {}
    if (voice == null) {
      final pr = app.voices.forLang(bookLang, bookProfileId: book.voiceProfileId);
      if (pr != null && pr.engine == 'kokoro-remote') {
        voice = pr.voice;
        speed = pr.speed;
      }
    }
    return startBuild(book,
        voice: voice ?? kServerDefaultVoices[bookLang] ?? 'af_heart', speed: speed, onlyChapters: onlyChapters, mode: 'append');
  }

  // ---------------------------------------------------------------- control

  Future<Map<String, dynamic>?> _post(String session, String action) async {
    final r = await _dio.post<dynamic>('$_api/jobs/$session/$action', options: Options(headers: await _headers()));
    if (r.statusCode != 200) throw StateError('Server: HTTP ${r.statusCode}');
    var d = r.data;
    if (d is String) d = jsonDecode(d);
    return d is Map ? Map<String, dynamic>.from(d) : null;
  }

  Future<void> pause(int jobId) async {
    final j = app.tts.job(jobId);
    if (j?.serverSession == null) return;
    try {
      final m = await _post(j!.serverSession!, 'pause');
      if (m != null) _apply(jobId, m);
    } catch (e) {
      app.db.update('tts_jobs', {'error': 'Could not pause: $e'}, 'id=?', [jobId]);
    }
  }

  Future<void> resume(int jobId) async {
    final j = app.tts.job(jobId);
    if (j?.serverSession == null) return;
    try {
      final m = await _post(j!.serverSession!, 'resume');
      if (m != null) _apply(jobId, m);
    } catch (e) {
      app.db.update('tts_jobs', {'error': 'Could not resume: $e'}, 'id=?', [jobId]);
    }
  }

  /// Stops the server build and forgets it here. Chapters already downloaded
  /// into the book's parts folder stay (like a cancelled phone build's parts).
  Future<void> cancel(int jobId) async {
    final j = app.tts.job(jobId);
    final s = j?.serverSession;
    if (s != null) {
      try {
        await _post(s, 'cancel');
        await _dio.delete<dynamic>('$_api/jobs/$s', options: Options(headers: await _headers()));
      } catch (e) {
        DebugLog.info('server', 'Cancel of $s failed: $e (it expires on the server by itself)');
      }
    }
    _forget(jobId);
  }

  /// "Remove from queue": a finished job is only forgotten here; a live one
  /// is also deleted on the server.
  Future<void> remove(int jobId) async {
    final j = app.tts.job(jobId);
    if (j == null) return;
    if (j.status != 'done' && j.status != 'cancelled' && j.serverSession != null) {
      try {
        await _dio.delete<dynamic>('$_api/jobs/${j.serverSession}', options: Options(headers: await _headers()));
      } catch (_) {}
    }
    _forget(jobId);
  }

  void _forget(int jobId) {
    app.db.transaction(() {
      app.db.exec('DELETE FROM tts_chapters WHERE job_id=?', [jobId]);
      app.db.exec('DELETE FROM tts_jobs WHERE id=?', [jobId]);
    });
    app.db.touch('tts_jobs');
    app.db.touch('tts_chapters');
  }

  // ------------------------------------------------------------------ sync

  /// Asks the server about every saved session, downloads what is ready and
  /// finishes books. Runs at start-up, when the app comes back, and every
  /// 20 seconds while the app process is alive.
  Future<void> sync() async {
    if (_syncing || app.libraryMoved) return;
    _syncing = true;
    try {
      if (!_adopted) {
        _adopted = true;
        await _adoptLost();
      }
      final rows = app.db.query(
          "SELECT * FROM tts_jobs WHERE place='server' AND server_session IS NOT NULL AND status IN ('queued','running','paused','failed') ORDER BY id");
      for (final r in rows) {
        try {
          await _syncJob(TtsJob(r));
        } catch (e, st) {
          DebugLog.error('server', 'Sync of job ${r['id']} failed: $e', st);
        }
      }
    } finally {
      _syncing = false;
    }
  }

  /// Server builds this phone started but no longer has a row for (the app
  /// was reinstalled, or it died between the upload and saving the session).
  Future<void> _adoptLost() async {
    try {
      final r = await _dio.get<dynamic>('$_api/jobs', options: Options(headers: await _headers()));
      if (r.statusCode != 200) return;
      var d = r.data;
      if (d is String) d = jsonDecode(d);
      final known = {
        for (final x in app.db.query("SELECT server_session FROM tts_jobs WHERE server_session IS NOT NULL")) x['server_session'] as String,
      };
      for (final raw in ((d as Map)['jobs'] as List? ?? const [])) {
        final m = Map<String, dynamic>.from(raw as Map);
        final session = m['id'] as String;
        if (known.contains(session)) continue;
        if (!const {'queued', 'generating', 'stitching', 'paused', 'ready'}.contains(m['status'])) continue;
        final book = app.library.bookById((m['clientBookId'] as num?)?.toInt() ?? -1);
        if (book == null || book.hash != m['bookHash']) continue;
        if (app.tts.activeJobForBook(book.id) != null) continue;
        final id = app.db.insert('tts_jobs', {
          'book_id': book.id,
          'status': 'queued',
          'mode': 'full',
          'title': book.title,
          'profiles': jsonEncode(m['profiles'] ?? const {}),
          'total_chunks': m['totalChunks'] ?? 0,
          'place': 'server',
          'server_session': session,
          'created_at': nowMs(),
          'updated_at': nowMs(),
        });
        DebugLog.info('server', 'Found server build $session for "${book.title}" again (job $id)');
      }
    } catch (e) {
      DebugLog.info('server', 'Could not list server builds: $e');
    }
  }

  /// Server state → local row. Returns the server status.
  String _apply(int jobId, Map<String, dynamic> m) {
    final st = m['status'] as String? ?? 'queued';
    final local = switch (st) {
      'queued' => 'queued',
      'generating' || 'stitching' || 'ready' => 'running',
      'paused' => 'paused',
      'failed' => 'failed',
      'cancelled' => 'cancelled',
      _ => 'running',
    };
    final info = {
      'status': st,
      'eta': m['etaSeconds'],
      'position': m['queuePosition'],
      'cps': m['charsPerSecond'],
      'chaptersEncoded': m['chaptersEncoded'],
      'chaptersTotal': m['chaptersTotal'],
      'expiresAt': m['expiresAt'],
      'cached': m['cachedChunks'],
      'checkedAt': nowMs(),
    };
    app.db.update(
      'tts_jobs',
      {
        'status': local,
        'error': m['error'],
        'total_chunks': m['totalChunks'] ?? 0,
        'done_chunks': m['doneChunks'] ?? 0,
        'failed_chunks': m['failedChunks'] ?? 0,
        'audio_ms_done': m['audioMs'] ?? 0,
        'server_info': jsonEncode(info),
        'updated_at': nowMs(),
      },
      'id=?',
      [jobId],
    );
    final chapters = m['chapters'];
    if (chapters is List) {
      for (final c in chapters) {
        final cm = Map<String, dynamic>.from(c as Map);
        app.db.exec('INSERT OR IGNORE INTO tts_chapters(job_id, chapter_index, title, status) VALUES(?,?,?,?)',
            [jobId, cm['index'], cm['title'], 'pending']);
      }
    }
    return st;
  }

  void _note(int jobId, String? text) {
    final j = app.tts.job(jobId);
    final info = Map<String, dynamic>.from(j?.serverInfo ?? const {});
    info['note'] = text;
    app.db.update('tts_jobs', {'server_info': jsonEncode(info)}, 'id=?', [jobId]);
  }

  Future<void> _syncJob(TtsJob j) async {
    final book = app.library.bookById(j.bookId);
    if (book == null) {
      await cancel(j.id);
      return;
    }
    final session = j.serverSession!;
    Response<dynamic> r;
    try {
      r = await _dio.get<dynamic>('$_api/jobs/$session', options: Options(headers: await _headers()));
    } on DioException catch (e) {
      _note(j.id, 'Server offline (${e.type.name}); the build keeps going there. Checking again soon.');
      return;
    }
    if (r.statusCode == 401 || r.statusCode == 403) {
      // A self-registered token is dropped here; the new one cannot see this
      // build (it belongs to the old token), so say so.
      await ServerAuth.refused(r.statusCode, r.data);
      _note(j.id, 'The server no longer accepts this phone\'s token. If it was reset, build the book again.');
      return;
    }
    if (r.statusCode == 404) {
      // Gone on the server (expired after 48 hours, or deleted). If every
      // chapter is already here, finish the book from what we have.
      final open = app.db.scalar("SELECT COUNT(*) FROM tts_chapters WHERE job_id=? AND status!='encoded'", [j.id]) as int? ?? 1;
      if (open == 0) {
        await _finish(j, book, deleteOnServer: false);
      } else {
        app.db.update(
            'tts_jobs',
            {'status': 'failed', 'error': 'The server no longer has this build (books are kept 48 hours). Remove it and build again.'},
            'id=?',
            [j.id]);
      }
      return;
    }
    if (r.statusCode != 200) {
      _note(j.id, 'Server answered HTTP ${r.statusCode}');
      return;
    }
    var d = r.data;
    if (d is String) d = jsonDecode(d);
    final m = Map<String, dynamic>.from(d as Map);
    final st = _apply(j.id, m);
    _note(j.id, null);
    if (st == 'cancelled') return;

    // Download every chapter the server has finished (listen early).
    for (final c in (m['chapters'] as List? ?? const [])) {
      final cm = Map<String, dynamic>.from(c as Map);
      if (cm['status'] != 'encoded') continue;
      final idx = (cm['index'] as num).toInt();
      final have = app.db.scalar('SELECT status FROM tts_chapters WHERE job_id=? AND chapter_index=?', [j.id, idx]);
      if (have == 'encoded') continue;
      if (app.libraryMoved) return;
      await _downloadChapter(j, book, session, idx, cm['title'] as String? ?? 'Chapter ${idx + 1}');
    }

    if (st == 'ready') {
      final open = app.db.scalar("SELECT COUNT(*) FROM tts_chapters WHERE job_id=? AND status!='encoded'", [j.id]) as int? ?? 1;
      if (open == 0) await _finish(j, book, deleteOnServer: !app.settings.get<bool>('serverKeepCopy'));
    }
  }

  Future<void> _downloadChapter(TtsJob j, Book book, String session, int idx, String title) async {
    final dir = app.paths.partsDir(book.id);
    await Directory(dir).create(recursive: true);
    final aac = p.join(dir, 'ch_${idx.toString().padLeft(5, '0')}.aac');
    final part = File('$aac.part');
    _note(j.id, 'Downloading chapter ${idx + 1}…');

    // Resume a dropped download where it stopped.
    final have = await part.exists() ? await part.length() : 0;
    final r = await _dio.get<ResponseBody>(
      '$_api/jobs/$session/chapters/$idx.aac',
      options: Options(
        responseType: ResponseType.stream,
        receiveTimeout: const Duration(minutes: 10),
        headers: {...await _headers(), if (have > 0) 'Range': 'bytes=$have-', if (have > 0) 'If-Range': '"$session-$idx"'},
      ),
    );
    if (r.statusCode != 200 && r.statusCode != 206) {
      await r.data?.stream.drain<void>();
      throw StateError('Chapter $idx: HTTP ${r.statusCode}');
    }
    final sink = part.openWrite(mode: r.statusCode == 206 ? FileMode.append : FileMode.write);
    try {
      await sink.addStream(r.data!.stream);
    } finally {
      await sink.close();
    }
    final meta = await _dio.get<dynamic>('$_api/jobs/$session/chapters/$idx.json', options: Options(headers: await _headers()));
    if (meta.statusCode != 200) throw StateError('Chapter $idx timing: HTTP ${meta.statusCode}');
    var md = meta.data;
    if (md is String) md = jsonDecode(md);
    final mm = Map<String, dynamic>.from(md as Map);
    final dest = File(aac);
    if (await dest.exists()) await dest.delete();
    await part.rename(aac);
    final durationMs = (mm['durationMs'] as num?)?.toInt() ?? 0;
    await app.tts.recordPart(book.id, idx, mm['title'] as String? ?? title, durationMs, p.basename(aac), (mm['timing'] as List?) ?? const []);
    app.db.exec('UPDATE tts_chapters SET status=?, duration_ms=? WHERE job_id=? AND chapter_index=?', ['encoded', durationMs, j.id, idx]);
    app.db.touch('tts_chapters');
  }

  Future<void> _finish(TtsJob j, Book book, {required bool deleteOnServer}) async {
    _note(j.id, 'Assembling the audiobook…');
    final fresh = app.tts.job(j.id) ?? j;
    await app.tts.finalizeParts(fresh, book);
    app.db.update('tts_jobs', {'status': 'done', 'error': null, 'updated_at': nowMs()}, 'id=?', [j.id]);
    _note(j.id, null);
    DebugLog.info('server', 'Job ${j.id} finished from the server build');
    unawaited(Native.notify(book.title, j.mode == 'append' ? 'New chapters added to the audiobook' : 'Audiobook ready'));
    if (deleteOnServer && j.serverSession != null) {
      try {
        await _dio.delete<dynamic>('$_api/jobs/${j.serverSession}', options: Options(headers: await _headers()));
      } catch (e) {
        debugPrint('server delete failed: $e');
      }
    }
  }

  void dispose() => _timer?.cancel();
}
