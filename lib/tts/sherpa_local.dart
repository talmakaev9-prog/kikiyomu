import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;

import 'engine.dart';

/// Which on-device model a pool runs.
enum LocalModelKind { pocket, kokoro, piper }

/// Paths for a sherpa-onnx model package found under models/.
class LocalModelFiles {
  LocalModelFiles(this.kind, this.dir, this.files);
  final LocalModelKind kind;
  final String dir;
  final Map<String, String> files;

  static String? _find(List<File> all, bool Function(String name) test) {
    // Prefer int8 builds on phones.
    final matches = all.where((f) => test(p.basename(f.path).toLowerCase())).toList()
      ..sort((a, b) {
        final ai = p.basename(a.path).contains('int8') ? 0 : 1;
        final bi = p.basename(b.path).contains('int8') ? 0 : 1;
        return ai.compareTo(bi);
      });
    return matches.isEmpty ? null : matches.first.path;
  }

  static LocalModelFiles? detect(LocalModelKind kind, String root) {
    final d = Directory(root);
    if (!d.existsSync()) return null;
    final all = d.listSync(recursive: true).whereType<File>().toList();
    if (kind == LocalModelKind.pocket) {
      final m = <String, String?>{
        'lmFlow': _find(all, (n) => n.startsWith('lm_flow') && n.endsWith('.onnx')),
        'lmMain': _find(all, (n) => n.startsWith('lm_main') && n.endsWith('.onnx')),
        'encoder': _find(all, (n) => n.startsWith('encoder') && n.endsWith('.onnx')),
        'decoder': _find(all, (n) => n.startsWith('decoder') && n.endsWith('.onnx')),
        'textConditioner': _find(all, (n) => n.startsWith('text_conditioner') && n.endsWith('.onnx')),
        'vocabJson': _find(all, (n) => n == 'vocab.json'),
        'tokenScoresJson': _find(all, (n) => n == 'token_scores.json'),
      };
      if (m.values.any((v) => v == null)) return null;
      return LocalModelFiles(kind, root, m.map((k, v) => MapEntry(k, v!)));
    }
    if (kind == LocalModelKind.piper) {
      final model = _find(all, (n) => n.endsWith('.onnx'));
      final tokens = _find(all, (n) => n == 'tokens.txt');
      final esp = all.map((f) => p.split(f.path)).where((s) => s.contains('espeak-ng-data')).firstOrNull;
      if (model == null || tokens == null || esp == null) return null;
      final dataDir = p.joinAll(esp.sublist(0, esp.indexOf('espeak-ng-data') + 1));
      return LocalModelFiles(kind, root, {'model': model, 'tokens': tokens, 'dataDir': dataDir});
    }
    final model = _find(all, (n) => n.startsWith('model') && n.endsWith('.onnx'));
    final voices = _find(all, (n) => n == 'voices.bin');
    final tokens = _find(all, (n) => n == 'tokens.txt');
    if (model == null || voices == null || tokens == null) return null;
    final lexicons = all
        .where((f) => RegExp(r'^lexicon.*\.txt$').hasMatch(p.basename(f.path).toLowerCase()))
        .map((f) => f.path)
        .toList()
      ..sort();
    final fsts = all.where((f) => f.path.endsWith('.fst')).map((f) => f.path).toList();
    return LocalModelFiles(kind, root, {
      'model': model,
      'voices': voices,
      'tokens': tokens,
      'lexicon': lexicons.join(','),
      'ruleFsts': fsts.join(','),
    });
  }

  /// Built-in Pocket TTS voices are the reference clips shipped in the package.
  List<String> pocketVoiceWavs() {
    final all = Directory(dir).listSync(recursive: true).whereType<File>().where((f) => f.path.toLowerCase().endsWith('.wav')).toList()
      ..sort((a, b) => a.path.compareTo(b.path));
    return all.map((f) => f.path).toList();
  }
}

class _Job {
  _Job(this.id, this.text, this.sid, this.speed, this.refWav, this.completer);
  final int id;
  final String text;
  final int sid;
  final double speed;
  final String? refWav;
  final Completer<PcmAudio> completer;
}

class _Worker {
  _Worker(this.isolate, this.port);
  final Isolate isolate;
  final SendPort port;
  bool busy = false;
}

/// N isolates, each holding one sherpa-onnx OfflineTts. Generation is a
/// blocking FFI call, so it must not run on the UI isolate.
class SherpaPool {
  SherpaPool._(this.files, this.workers, this.threads);

  final LocalModelFiles files;
  final int workers;
  final int threads;
  String _provider = 'cpu';
  final List<_Worker> _workers = [];
  final List<_Job> _queue = [];
  final Map<int, _Job> _inFlight = {};
  final Map<int, _Worker> _jobWorker = {};
  late final ReceivePort _rx;
  var _nextId = 0;
  bool _disposed = false;

  /// [provider] is 'cpu' or 'cuda' (needs the CUDA build of the sherpa-onnx libraries).
  static Future<SherpaPool> start(LocalModelFiles files, {int workers = 1, int threads = 4, String provider = 'cpu'}) async {
    final pool = SherpaPool._(files, workers.clamp(1, 8).toInt(), threads.clamp(1, 8).toInt());
    pool._provider = provider;
    await pool._init();
    return pool;
  }

  Future<void> _init() async {
    _rx = ReceivePort();
    final ready = <Completer<SendPort>>[];
    final errors = <String>[];
    _rx.listen((msg) {
      if (msg is List && msg.isNotEmpty) {
        switch (msg[0]) {
          case 'ready':
            final idx = msg[1] as int;
            ready[idx].complete(msg[2] as SendPort);
          case 'initError':
            final idx = msg[1] as int;
            errors.add(msg[2] as String);
            if (!ready[idx].isCompleted) ready[idx].completeError(EngineUnavailable(msg[2] as String));
          case 'done':
            final id = msg[1] as int;
            final job = _inFlight.remove(id);
            final w = _jobWorker.remove(id);
            if (w != null) w.busy = false;
            if (job != null) {
              // Converted to int16 in the worker isolate, not here on the UI isolate.
              final data = (msg[2] as TransferableTypedData).materialize().asInt16List();
              job.completer.complete(PcmAudio(data, msg[3] as int));
            }
            _dispatch();
          case 'error':
            final id = msg[1] as int;
            final job = _inFlight.remove(id);
            final w = _jobWorker.remove(id);
            if (w != null) w.busy = false;
            job?.completer.completeError(StateError(msg[2] as String));
            _dispatch();
        }
      }
    });
    final cfg = <String, String>{...files.files, 'kind': files.kind.name, 'threads': '$threads', 'provider': _provider};
    for (var i = 0; i < workers; i++) {
      ready.add(Completer<SendPort>());
      final iso = await Isolate.spawn(_entry, [_rx.sendPort, i, cfg], debugName: 'tts-$i');
      final port = await ready[i].future.timeout(const Duration(minutes: 2));
      _workers.add(_Worker(iso, port));
    }
  }

  Future<PcmAudio> synth(String text, {int sid = 0, double speed = 1.0, String? refWav}) {
    if (_disposed) throw EngineUnavailable('Engine closed');
    final c = Completer<PcmAudio>();
    _queue.add(_Job(_nextId++, text, sid, speed, refWav, c));
    _dispatch();
    return c.future;
  }

  void _dispatch() {
    for (final w in _workers) {
      if (_queue.isEmpty) return;
      if (w.busy) continue;
      final job = _queue.removeAt(0);
      w.busy = true;
      _inFlight[job.id] = job;
      _jobWorker[job.id] = w;
      w.port.send(['synth', job.id, job.text, job.sid, job.speed, job.refWav]);
    }
  }

  int get busyWorkers => _workers.where((w) => w.busy).length;

  Future<void> dispose() async {
    _disposed = true;
    for (final w in _workers) {
      w.port.send(['quit']);
      w.isolate.kill(priority: Isolate.beforeNextEvent);
    }
    _workers.clear();
    for (final j in [..._queue, ..._inFlight.values]) {
      if (!j.completer.isCompleted) j.completer.completeError(EngineUnavailable('Engine closed'));
    }
    _queue.clear();
    _inFlight.clear();
    _rx.close();
  }

  // ---------------------------------------------------------------- isolate

  static void _entry(List args) {
    final main = args[0] as SendPort;
    final idx = args[1] as int;
    final cfg = Map<String, String>.from(args[2] as Map);
    final inbox = ReceivePort();
    sherpa.OfflineTts? tts;
    try {
      sherpa.initBindings();
      final threads = int.tryParse(cfg['threads'] ?? '') ?? 2;
      final sherpa.OfflineTtsModelConfig model;
      if (cfg['kind'] == 'pocket') {
        model = sherpa.OfflineTtsModelConfig(
          pocket: sherpa.OfflineTtsPocketModelConfig(
            lmFlow: cfg['lmFlow']!,
            lmMain: cfg['lmMain']!,
            encoder: cfg['encoder']!,
            decoder: cfg['decoder']!,
            textConditioner: cfg['textConditioner']!,
            vocabJson: cfg['vocabJson']!,
            tokenScoresJson: cfg['tokenScoresJson']!,
          ),
          numThreads: threads,
          provider: cfg['provider'] ?? 'cpu',
          debug: false,
        );
      } else if (cfg['kind'] == 'piper') {
        model = sherpa.OfflineTtsModelConfig(
          vits: sherpa.OfflineTtsVitsModelConfig(model: cfg['model']!, tokens: cfg['tokens']!, dataDir: cfg['dataDir']!),
          numThreads: threads,
          provider: cfg['provider'] ?? 'cpu',
          debug: false,
        );
      } else {
        model = sherpa.OfflineTtsModelConfig(
          kokoro: sherpa.OfflineTtsKokoroModelConfig(
            model: cfg['model']!,
            voices: cfg['voices']!,
            tokens: cfg['tokens']!,
            lexicon: cfg['lexicon'] ?? '',
          ),
          numThreads: threads,
          provider: cfg['provider'] ?? 'cpu',
          debug: false,
        );
      }
      tts = sherpa.OfflineTts(sherpa.OfflineTtsConfig(model: model, ruleFsts: cfg['ruleFsts'] ?? '', maxNumSentences: 1));
    } catch (e) {
      main.send(['initError', idx, 'Could not load the on-device model: $e']);
      return;
    }
    main.send(['ready', idx, inbox.sendPort]);
    final refCache = <String, sherpa.WaveData>{};
    inbox.listen((msg) {
      final m = msg as List;
      if (m[0] == 'quit') {
        tts?.free();
        inbox.close();
        return;
      }
      final id = m[1] as int;
      try {
        final text = m[2] as String;
        final sid = m[3] as int;
        final speed = (m[4] as num).toDouble();
        final ref = m[5] as String?;
        sherpa.GeneratedAudio audio;
        if (cfg['kind'] == 'pocket') {
          if (ref == null) throw StateError('Pocket TTS needs a voice clip');
          final wave = refCache.putIfAbsent(ref, () => sherpa.readWave(ref));
          audio = tts!.generateWithConfig(
            text: text,
            config: sherpa.OfflineTtsGenerationConfig(
              sid: 0,
              speed: speed,
              referenceAudio: wave.samples,
              referenceSampleRate: wave.sampleRate,
              extra: const {'max_reference_audio_len': 12},
            ),
          );
        } else {
          audio = tts!.generate(text: text, sid: sid, speed: speed);
        }
        main.send(['done', id, TransferableTypedData.fromList([floatToInt16(audio.samples)]), audio.sampleRate]);
      } catch (e) {
        main.send(['error', id, e.toString()]);
      }
    });
  }
}

/// Pocket TTS on the phone (English).
class PocketLocalEngine extends TtsEngine {
  PocketLocalEngine(this.files, this.pool);
  final LocalModelFiles files;
  final SherpaPool pool;

  @override
  String get id => 'pocket-local';
  @override
  String get label => 'Pocket TTS (local, on your phone)';
  @override
  bool get isRemote => false;
  @override
  EngineCaps get caps => EngineCaps(languages: const {'en'}, sampleRate: 24000, maxChars: 400, maxParallel: pool.workers);
  @override
  Future<bool> isAvailable() async => true;

  @override
  Future<List<Voice>> listVoices() async => [
        for (final w in files.pocketVoiceWavs())
          Voice(id: p.relative(w, from: files.dir), name: p.basenameWithoutExtension(w), lang: 'en'),
      ];

  @override
  Future<PcmAudio> synthesize(String text, String voice, SynthParams params) {
    final wav = p.isAbsolute(voice) ? voice : p.join(files.dir, voice);
    return pool.synth(text, speed: params.speed, refWav: wav);
  }

  @override
  Future<void> dispose() => pool.dispose();
}

/// Piper voices on the phone (one sherpa-onnx model per voice, installed one
/// by one from Settings): the offline option for languages Kokoro lacks.
/// [models] maps a voice id (the ModelSpec id) to its language and files;
/// each voice's pool is started the first time it is used.
class PiperLocalEngine extends TtsEngine {
  PiperLocalEngine(this.models, {required this.workers, required this.start});
  final Map<String, (String lang, String name, LocalModelFiles files)> models;
  final int workers;
  final Future<SherpaPool> Function(LocalModelFiles files) start;
  final Map<String, Future<SherpaPool>> _pools = {};

  @override
  String get id => 'piper-local';
  @override
  String get label => 'Piper (local, on your phone)';
  @override
  bool get isRemote => false;
  @override
  EngineCaps get caps => EngineCaps(languages: {for (final m in models.values) m.$1}, sampleRate: 22050, maxChars: 300, maxParallel: workers);
  @override
  Future<bool> isAvailable() async => models.isNotEmpty;

  @override
  Future<List<Voice>> listVoices() async => [for (final e in models.entries) Voice(id: e.key, name: e.value.$2, lang: e.value.$1)];

  @override
  Future<PcmAudio> synthesize(String text, String voice, SynthParams params) async {
    final m = models[voice];
    if (m == null) throw EngineUnavailable('Piper voice not installed: $voice');
    final pool = await _pools.putIfAbsent(voice, () => start(m.$3));
    return pool.synth(text, speed: params.speed);
  }

  @override
  Future<void> dispose() async {
    for (final f in _pools.values) {
      await (await f).dispose();
    }
    _pools.clear();
  }
}

/// Kokoro multi-lang on the phone: offline fallback for Chinese (and Japanese
/// if it proves good enough).
class KokoroLocalEngine extends TtsEngine {
  KokoroLocalEngine(this.files, this.pool, {this.allowJapanese = false});
  final LocalModelFiles files;
  final SherpaPool pool;
  final bool allowJapanese;

  @override
  String get id => 'kokoro-local';
  @override
  String get label => 'Kokoro (local, on your phone)';
  @override
  bool get isRemote => false;
  @override
  EngineCaps get caps => EngineCaps(
        languages: {'zh', 'en', if (allowJapanese) 'ja'},
        sampleRate: 24000,
        maxChars: 300,
        maxParallel: pool.workers,
      );
  @override
  Future<bool> isAvailable() async => true;

  @override
  Future<List<Voice>> listVoices() async => kokoroLocalVoices;

  @override
  Future<PcmAudio> synthesize(String text, String voice, SynthParams params) {
    final sid = int.tryParse(voice.split(':').first) ?? 0;
    return pool.synth(text, sid: sid, speed: params.speed);
  }

  @override
  Future<void> dispose() => pool.dispose();
}

/// Speaker ids of kokoro-multi-lang-v1_0 (order of the Kokoro v1.0 voice pack).
/// Use the preview button to confirm a voice; ids may differ in other packages.
const _kokoroV1Names = [
  'af_alloy', 'af_aoede', 'af_bella', 'af_heart', 'af_jessica', 'af_kore', 'af_nicole', 'af_nova', 'af_river', 'af_sarah',
  'af_sky', 'am_adam', 'am_echo', 'am_eric', 'am_fenrir', 'am_liam', 'am_michael', 'am_onyx', 'am_puck', 'am_santa',
  'bf_alice', 'bf_emma', 'bf_isabella', 'bf_lily', 'bm_daniel', 'bm_fable', 'bm_george', 'bm_lewis', 'ef_dora', 'em_alex',
  'ff_siwis', 'hf_alpha', 'hf_beta', 'hm_omega', 'hm_psi', 'if_sara', 'im_nicola', 'jf_alpha', 'jf_gongitsune', 'jf_nezumi',
  'jf_tebukuro', 'jm_kumo', 'pf_dora', 'pm_alex', 'pm_santa', 'zf_xiaobei', 'zf_xiaoni', 'zf_xiaoxiao', 'zf_xiaoyi',
  'zm_yunjian', 'zm_yunxi', 'zm_yunxia', 'zm_yunyang',
];

final kokoroLocalVoices = [
  for (var i = 0; i < _kokoroV1Names.length; i++)
    Voice(
      id: '$i:${_kokoroV1Names[i]}',
      name: '#$i ${_kokoroV1Names[i]}',
      lang: switch (_kokoroV1Names[i][0]) {
        'z' => 'zh',
        'j' => 'ja',
        _ => 'en',
      },
    ),
];
