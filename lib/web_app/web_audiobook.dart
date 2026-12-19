// Audiobook generation in the browser: a working sample of the Android
// app's main feature.
//
// Same pipeline shape as the app (lib/tts/scheduler.dart), cut down:
//   text -> prepareChapters (the app's own chunker) -> Kokoro, one chunk at a
//   time in a Web Worker -> pauses between sentences, paragraphs, chapters
//   -> playback starts with the first chunk while the rest is generated.
// The app writes a chaptered M4B from the whole book in the background; here
// the result is a WAV of the first few minutes.
import 'dart:async';
import 'dart:js_interop';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:web/web.dart' as web;

import '../epub/epub.dart' show TextChapter, TextPara;
import '../tts/text_prep.dart';

// ------------------------------------------------------------------ voices

class SampleVoice {
  const SampleVoice(this.id, this.name, this.accent);
  final String id;
  final String name;
  final String accent;
}

/// Kokoro voices with the best-rated English output, the same ids the
/// Kikiyomu server uses.
const sampleVoices = [
  SampleVoice('af_heart', 'Heart', 'US · female'),
  SampleVoice('af_bella', 'Bella', 'US · female'),
  SampleVoice('bf_emma', 'Emma', 'UK · female'),
  SampleVoice('am_michael', 'Michael', 'US · male'),
  SampleVoice('am_fenrir', 'Fenrir', 'US · male'),
  SampleVoice('bm_george', 'George', 'UK · male'),
];

/// Sample lengths. About 15 spoken characters a second at 1.0×.
const sampleLengths = [(2, 1800), (5, 4500), (10, 9000)];

// ------------------------------------------------------------------ source

/// Where the text comes from. [load] returns at most about [maxChars]
/// characters, starting at the reader's current position.
class AudiobookSource {
  const AudiobookSource({required this.title, required this.startLabel, required this.load, this.author = '', this.fixedText = false});
  final String title;

  /// The built-in sample: the text is a set passage, so there is no length to pick.
  final bool fixedText;
  final String author;
  final String startLabel;
  final Future<List<TextChapter>> Function(int maxChars) load;

  /// The opening of Pride and Prejudice (1813, public domain), for visitors
  /// who arrive without a book.
  factory AudiobookSource.sample() => AudiobookSource(
        title: 'Pride and Prejudice',
        author: 'Jane Austen',
        startLabel: 'Chapter 1',
        fixedText: true,
        load: (max) async => [
              TextChapter(
                index: 0,
                title: 'Chapter 1',
                href: 'sample',
                paragraphs: [for (final p in _austen) TextPara(p)],
              ),
            ],
      );
}

/// Splits extracted text into paragraphs and keeps whole paragraphs up to
/// [maxChars]. Shared by the PDF and EPUB adapters.
List<TextPara> takeParagraphs(Iterable<String> paragraphs, int maxChars, {int used = 0}) {
  final out = <TextPara>[];
  var n = used;
  for (final raw in paragraphs) {
    final p = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (p.isEmpty) continue;
    out.add(TextPara(p));
    n += p.length;
    if (n >= maxChars) break;
  }
  return out;
}

/// PDF page text arrives as wrapped lines. Joins lines back into paragraphs:
/// a break is kept after a blank line, or after a line that ends a sentence
/// and is clearly shorter than the lines around it.
List<String> pdfParagraphs(String pageText) {
  final lines = pageText.split(RegExp(r'\r?\n'));
  final widths = lines.map((l) => l.trim().length).where((n) => n > 0).toList()..sort();
  final typical = widths.isEmpty ? 0 : widths[widths.length * 3 ~/ 4];
  final out = <String>[];
  final buf = StringBuffer();
  void flush() {
    final s = buf.toString().trim();
    if (s.isNotEmpty) out.add(s);
    buf.clear();
  }

  for (final l in lines) {
    final t = l.trim();
    if (t.isEmpty) {
      flush();
      continue;
    }
    if (buf.isNotEmpty) {
      final prev = buf.toString();
      if (prev.endsWith('-') && !prev.endsWith(' -')) {
        buf
          ..clear()
          ..write(prev.substring(0, prev.length - 1));
      } else {
        buf.write(' ');
      }
    }
    buf.write(t);
    if (RegExp(r'''[.!?…:"”’)]$''').hasMatch(t) && t.length < typical * 0.8) flush();
  }
  flush();
  return out;
}

// ------------------------------------------------------------------ worker

extension type _Msg(JSObject _) implements JSObject {
  external String get type;
  external int? get id;
  external double? get loaded;
  external double? get total;
  external JSFloat32Array? get pcm;
  external int? get rate;
  external int? get ms;
  external String? get stage;
  external String? get message;
}

class _Spoken {
  _Spoken(this.pcm, this.rate, this.ms);
  final Float32List pcm;
  final int rate;
  final int ms;
}

/// One worker for the whole page, so the model stays loaded between books.
class KokoroWorker {
  KokoroWorker._();
  static final instance = KokoroWorker._();

  web.Worker? _worker;
  Completer<void>? _loaded;
  var _nextId = 0;
  final _pending = <int, Completer<_Spoken>>{};

  /// Bytes of the model downloaded so far, and the total. Null when unknown.
  final download = ValueNotifier<(double, double)?>(null);
  bool get isLoaded => _loaded?.isCompleted == true && _worker != null && !_failed;
  bool _failed = false;

  web.Worker _ensureWorker() {
    final existing = _worker;
    if (existing != null) return existing;
    final w = web.Worker('tts/kokoro_worker.js'.toJS, web.WorkerOptions(type: 'module'));
    w.addEventListener('message', ((web.MessageEvent e) => _onMessage(_Msg(e.data as JSObject))).toJS);
    w.addEventListener('error', ((web.Event e) {
      _failAll('The voice engine could not start in this browser.');
    }).toJS);
    return _worker = w;
  }

  void _failAll(String message) {
    _failed = true;
    final l = _loaded;
    if (l != null && !l.isCompleted) l.completeError(message);
    for (final c in _pending.values) {
      if (!c.isCompleted) c.completeError(message);
    }
    _pending.clear();
    _worker?.terminate();
    _worker = null;
    _loaded = null;
  }

  void _onMessage(_Msg m) {
    switch (m.type) {
      case 'progress':
        final total = m.total ?? 0;
        download.value = total > 0 ? (m.loaded ?? 0, total) : null;
      case 'loaded':
        download.value = null;
        final l = _loaded;
        if (l != null && !l.isCompleted) l.complete();
      case 'audio':
        final c = _pending.remove(m.id);
        final pcm = m.pcm;
        if (c != null && pcm != null) c.complete(_Spoken(pcm.toDart, m.rate ?? 24000, m.ms ?? 0));
      case 'error':
        final text = m.message ?? 'Unknown error';
        if (m.stage == 'load') {
          _failAll(text);
        } else {
          final c = _pending.remove(m.id);
          if (c != null && !c.isCompleted) c.completeError(text);
        }
    }
  }

  /// Downloads (first time) or loads the model from the browser cache.
  Future<void> load() {
    if (_loaded != null && !_failed) return _loaded!.future;
    _failed = false;
    _loaded = Completer<void>();
    _ensureWorker().postMessage({'type': 'load'}.jsify());
    return _loaded!.future;
  }

  Future<_Spoken> speak(String text, String voice, double speed) {
    final id = ++_nextId;
    final c = Completer<_Spoken>();
    _pending[id] = c;
    _ensureWorker().postMessage({'type': 'speak', 'id': id, 'text': text, 'voice': voice, 'speed': speed}.jsify());
    return c.future;
  }
}

// ------------------------------------------------------------------ job

enum ChunkState { waiting, generating, done, failed }

class SampleChunk {
  SampleChunk(this.text, this.pauseMs, this.chapterTitle);
  final String text;
  final int pauseMs; // silence after this chunk
  final String chapterTitle;
  ChunkState state = ChunkState.waiting;
  Float32List? audio; // speech plus the pause after it
  int rate = 24000;
  double get seconds => audio == null ? 0 : audio!.length / rate;
}

enum JobPhase { setup, preparing, loadingModel, generating, done, failed }

class _Scheduled {
  _Scheduled(this.start, this.end, this.chunk, this.node);
  final double start;
  final double end;
  final int chunk;
  final web.AudioBufferSourceNode node;
}

/// One generation run plus its playback.
class BrowserAudiobook extends ChangeNotifier {
  BrowserAudiobook(this.source);
  final AudiobookSource source;

  JobPhase phase = JobPhase.setup;
  String? error;
  String? notice; // e.g. chunks skipped for language
  List<SampleChunk> chunks = const [];
  int current = -1; // chunk being generated
  double _genSeconds = 0; // wall time spent synthesising
  double audioSeconds = 0; // audio produced, pauses included
  bool _cancelled = false;
  var _run = 0;

  int get doneCount => chunks.where((c) => c.state == ChunkState.done).length;

  /// Seconds of audio per second of work; above 1 is faster than real time.
  double? get speed => _genSeconds > 0.5 ? audioSeconds / _genSeconds : null;

  /// Estimated seconds of work left, from measured throughput per character.
  double? get secondsLeft {
    final doneChars = chunks.where((c) => c.state == ChunkState.done).fold<int>(0, (a, c) => a + c.text.length);
    if (doneChars == 0 || _genSeconds <= 0) return null;
    final left = chunks.where((c) => c.state != ChunkState.done).fold<int>(0, (a, c) => a + c.text.length);
    return left * _genSeconds / doneChars;
  }

  Future<void> start({required String voice, required double speed, required int maxChars}) async {
    _cancelled = false;
    final run = ++_run;
    bool stale() => _cancelled || run != _run;
    error = null;
    notice = null;
    // Created during the tap that started the job, so the browser allows
    // playback to begin on its own when the first chunk is ready.
    _ctx ??= web.AudioContext();
    _set(JobPhase.preparing);
    try {
      final chapters = await source.load(maxChars);
      final prepared = prepareChapters(chapters, bookLang: 'en', targetChars: 300);
      final list = <SampleChunk>[];
      var skipped = 0;
      for (var ci = 0; ci < prepared.length; ci++) {
        final ch = prepared[ci];
        for (var i = 0; i < ch.chunks.length; i++) {
          final c = ch.chunks[i];
          if (c.lang != 'en') {
            skipped++;
            continue;
          }
          final lastInChapter = i == ch.chunks.length - 1;
          // The app's default pauses: 250 ms between sentences, 600 ms
          // between paragraphs, 1.5 s between chapters.
          final pause = lastInChapter ? 1500 : (c.paraEnd ? 600 : 250);
          list.add(SampleChunk(c.text, pause, ch.title));
        }
      }
      if (list.isEmpty) {
        error = skipped > 0
            ? 'The browser sample speaks English only. The Android app also makes Japanese and Chinese '
                'audiobooks through a Kokoro server; Russian books can be read but not voiced.'
            : 'No text was found from this point. Scanned PDFs and comics have no text layer to read aloud.';
        _set(JobPhase.failed);
        return;
      }
      if (skipped > 0) notice = '$skipped non-English passages were left out: the browser voices speak English only.';
      chunks = list;
      _set(JobPhase.loadingModel);
      await KokoroWorker.instance.load();
      if (stale()) return;
      _set(JobPhase.generating);
      for (var i = 0; i < chunks.length && !stale(); i++) {
        final c = chunks[i];
        current = i;
        c.state = ChunkState.generating;
        notifyListeners();
        final t0 = DateTime.now();
        try {
          final r = await KokoroWorker.instance.speak(c.text, voice, speed);
          if (stale()) break;
          _genSeconds += DateTime.now().difference(t0).inMicroseconds / 1e6;
          final pad = (r.rate * c.pauseMs / 1000).round();
          final out = Float32List(r.pcm.length + pad)..setRange(0, r.pcm.length, r.pcm);
          c
            ..audio = out
            ..rate = r.rate
            ..state = ChunkState.done;
          audioSeconds += c.seconds;
          if (i == 0 && !_userPaused) play();
          if (playing) _scheduleReady();
        } catch (e) {
          c.state = ChunkState.failed;
          notice = 'Chunk ${i + 1} failed: $e';
        }
        notifyListeners();
      }
      current = -1;
      if (!stale()) _set(JobPhase.done);
    } catch (e) {
      if (stale()) return;
      error = '$e';
      _set(JobPhase.failed);
    }
  }

  void cancel() {
    _cancelled = true;
    current = -1;
    for (final c in chunks) {
      if (c.state == ChunkState.generating) c.state = ChunkState.waiting;
    }
    if (phase != JobPhase.setup) _set(doneCount > 0 ? JobPhase.done : JobPhase.setup);
  }

  /// Back to the settings, dropping the audio made so far.
  void reset() {
    _cancelled = true;
    _stopNodes();
    playing = false;
    _userPaused = false;
    _nextToSchedule = 0;
    chunks = const [];
    current = -1;
    audioSeconds = 0;
    _genSeconds = 0;
    notice = null;
    error = null;
    _set(JobPhase.setup);
  }

  void _set(JobPhase p) {
    phase = p;
    notifyListeners();
  }

  // ------------------------------------------------------------ playback

  web.AudioContext? _ctx;
  final _scheduled = <_Scheduled>[];
  var _nextToSchedule = 0;
  double _nextTime = 0;
  bool playing = false;
  bool _userPaused = false;
  int playingChunk = -1;
  Timer? _tick;

  bool get canPlay => chunks.any((c) => c.audio != null);

  /// Seconds played so far, pauses included.
  double get position {
    final ctx = _ctx;
    if (ctx == null || playingChunk < 0) return 0;
    var before = 0.0;
    for (var i = 0; i < playingChunk; i++) {
      before += chunks[i].seconds;
    }
    final s = _scheduled.where((x) => x.chunk == playingChunk).firstOrNull;
    return before + (s == null ? 0 : (ctx.currentTime - s.start).clamp(0, s.end - s.start));
  }

  void play() {
    final ctx = _ctx ??= web.AudioContext();
    _userPaused = false;
    final finished = _scheduled.isNotEmpty && _nextToSchedule >= chunks.length && ctx.currentTime >= _scheduled.last.end;
    if (_scheduled.isEmpty || finished) {
      _stopNodes();
      _nextToSchedule = 0;
      _nextTime = ctx.currentTime + 0.08;
    }
    playing = true;
    ctx.resume();
    _scheduleReady();
    _tick ??= Timer.periodic(const Duration(milliseconds: 150), (_) => _onTick());
    notifyListeners();
  }

  void pause() {
    _userPaused = true;
    playing = false;
    _ctx?.suspend();
    notifyListeners();
  }

  void restart() {
    _stopNodes();
    _nextToSchedule = 0;
    final ctx = _ctx;
    if (ctx != null) _nextTime = ctx.currentTime + 0.08;
    play();
  }

  void _stopNodes() {
    for (final s in _scheduled) {
      try {
        s.node.stop();
      } catch (_) {}
    }
    _scheduled.clear();
    playingChunk = -1;
  }

  void _scheduleReady() {
    final ctx = _ctx;
    if (ctx == null) return;
    while (_nextToSchedule < chunks.length) {
      final c = chunks[_nextToSchedule];
      if (c.state == ChunkState.failed) {
        _nextToSchedule++;
        continue;
      }
      final audio = c.audio;
      if (audio == null) break;
      final buf = ctx.createBuffer(1, audio.length, c.rate);
      buf.copyToChannel(audio.toJS, 0);
      final node = ctx.createBufferSource()..buffer = buf;
      node.connect(ctx.destination);
      // If playback caught up with generation, carry on from now.
      final start = math.max(_nextTime, ctx.currentTime + 0.03);
      node.start(start);
      _scheduled.add(_Scheduled(start, start + c.seconds, _nextToSchedule, node));
      _nextTime = start + c.seconds;
      _nextToSchedule++;
    }
  }

  void _onTick() {
    final ctx = _ctx;
    if (ctx == null || !playing) return;
    final now = ctx.currentTime;
    var at = -1;
    for (final s in _scheduled) {
      if (now >= s.start && now < s.end) {
        at = s.chunk;
        break;
      }
    }
    final ended = _scheduled.isNotEmpty && now >= _scheduled.last.end && phase == JobPhase.done && _nextToSchedule >= chunks.length;
    if (ended) {
      playing = false;
      at = -1;
    }
    if (at >= 0 || ended) {
      if (at != playingChunk || ended) {
        playingChunk = at;
        notifyListeners();
      } else {
        notifyListeners(); // position text
      }
    }
  }

  // ------------------------------------------------------------ export

  /// The generated audio as a 16-bit mono WAV.
  Uint8List wav() {
    final parts = chunks.where((c) => c.audio != null).toList();
    final rate = parts.isEmpty ? 24000 : parts.first.rate;
    final n = parts.fold<int>(0, (a, c) => a + c.audio!.length);
    final bytes = ByteData(44 + n * 2);
    void ascii(int at, String s) {
      for (var i = 0; i < s.length; i++) {
        bytes.setUint8(at + i, s.codeUnitAt(i));
      }
    }

    ascii(0, 'RIFF');
    bytes.setUint32(4, 36 + n * 2, Endian.little);
    ascii(8, 'WAVE');
    ascii(12, 'fmt ');
    bytes
      ..setUint32(16, 16, Endian.little)
      ..setUint16(20, 1, Endian.little) // PCM
      ..setUint16(22, 1, Endian.little) // mono
      ..setUint32(24, rate, Endian.little)
      ..setUint32(28, rate * 2, Endian.little)
      ..setUint16(32, 2, Endian.little)
      ..setUint16(34, 16, Endian.little);
    ascii(36, 'data');
    bytes.setUint32(40, n * 2, Endian.little);
    var o = 44;
    for (final c in parts) {
      for (final v in c.audio!) {
        bytes.setInt16(o, (v.clamp(-1.0, 1.0) * 32767).round(), Endian.little);
        o += 2;
      }
    }
    return bytes.buffer.asUint8List();
  }

  void downloadWav() {
    final blob = web.Blob(<JSAny>[wav().toJS].toJS, web.BlobPropertyBag(type: 'audio/wav'));
    final url = web.URL.createObjectURL(blob);
    final safe = source.title.replaceAll(RegExp(r'[^\p{L}\p{N} _.-]', unicode: true), '').trim();
    final a = web.HTMLAnchorElement()
      ..href = url
      ..download = '${safe.isEmpty ? 'Kikiyomu' : safe} - sample.wav';
    web.document.body?.appendChild(a);
    a.click();
    a.remove();
    Timer(const Duration(seconds: 30), () => web.URL.revokeObjectURL(url));
  }

  @override
  void dispose() {
    _cancelled = true;
    _tick?.cancel();
    _stopNodes();
    _ctx?.close();
    super.dispose();
  }
}

// ------------------------------------------------------------------ screen

Route<void> audiobookRoute(AudiobookSource source) => MaterialPageRoute(builder: (_) => AudiobookScreen(source: source));

class AudiobookScreen extends StatefulWidget {
  const AudiobookScreen({super.key, required this.source});
  final AudiobookSource source;

  @override
  State<AudiobookScreen> createState() => _AudiobookScreenState();
}

class _AudiobookScreenState extends State<AudiobookScreen> {
  late final _job = BrowserAudiobook(widget.source);
  var _voice = sampleVoices.first.id;
  var _speed = 1.0;
  var _length = sampleLengths.first.$2;
  final _scroll = ScrollController();
  final _keys = <int, GlobalKey>{};
  var _followed = -1;

  @override
  void initState() {
    super.initState();
    _job.addListener(_follow);
  }

  @override
  void dispose() {
    _job.removeListener(_follow);
    _job.dispose();
    _scroll.dispose();
    super.dispose();
  }

  /// Keeps the chunk being read on screen (read-along).
  void _follow() {
    final i = _job.playingChunk;
    if (i < 0 || i == _followed) return;
    _followed = i;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final ctx = _keys[i]?.currentContext;
      if (ctx == null || !mounted) return;
      Scrollable.ensureVisible(
        ctx,
        alignment: 0.35,
        duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : const Duration(milliseconds: 250),
        curve: Curves.easeOutCubic,
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    return ListenableBuilder(
      listenable: _job,
      builder: (context, _) {
        final running = _job.phase != JobPhase.setup && _job.phase != JobPhase.failed;
        return Scaffold(
          appBar: AppBar(
            title: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Text('Make an audiobook'),
              Text(widget.source.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: t.textTheme.bodySmall),
            ]),
          ),
          bottomNavigationBar: running && _job.chunks.isNotEmpty ? _TransportBar(job: _job) : null,
          body: CustomScrollView(
            controller: _scroll,
            slivers: [
              SliverToBoxAdapter(
                child: _Column(
                  child: switch (_job.phase) {
                    JobPhase.setup || JobPhase.failed => _setup(t),
                    _ => _status(t),
                  },
                ),
              ),
              if (_job.chunks.isNotEmpty)
                SliverPadding(
                  padding: const EdgeInsets.only(bottom: 32),
                  sliver: SliverList.builder(
                    itemCount: _job.chunks.length,
                    itemBuilder: (context, i) => _Column(
                      child: _ChunkRow(
                        key: _keys.putIfAbsent(i, GlobalKey.new),
                        chunk: _job.chunks[i],
                        index: i,
                        playing: i == _job.playingChunk,
                        chapterStart: i == 0 || _job.chunks[i - 1].chapterTitle != _job.chunks[i].chapterTitle,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  Widget _setup(ThemeData t) {
    final s = t.colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(0, 16, 0, 24),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(
          'Kikiyomu turns books into audiobooks. Try it on ${widget.source.title}, '
          'from ${widget.source.startLabel.toLowerCase()}.',
          style: t.textTheme.titleMedium?.copyWith(height: 1.4),
        ),
        const SizedBox(height: 8),
        Text(
          'The Kokoro voice model runs in this browser. The first time, it downloads about 90 MB; '
          'after that it loads from the browser\'s cache. The book text stays on this device.',
          style: t.textTheme.bodyMedium?.copyWith(color: s.onSurfaceVariant, height: 1.5),
        ),
        if (_job.error != null) ...[
          const SizedBox(height: 16),
          _Notice(icon: Icons.error_outline, text: _job.error!, error: true),
        ],
        const SizedBox(height: 24),
        Text('Voice', style: t.textTheme.titleSmall),
        const SizedBox(height: 8),
        Wrap(spacing: 8, runSpacing: 8, children: [
          for (final v in sampleVoices)
            ChoiceChip(
              label: Text('${v.name}  ·  ${v.accent}'),
              selected: v.id == _voice,
              onSelected: (_) => setState(() => _voice = v.id),
            ),
        ]),
        if (!widget.source.fixedText) ...[
          const SizedBox(height: 20),
          Text('Length', style: t.textTheme.titleSmall),
          const SizedBox(height: 8),
          SegmentedButton<int>(
            segments: [for (final (min, chars) in sampleLengths) ButtonSegment(value: chars, label: Text('About $min min'))],
            selected: {_length},
            onSelectionChanged: (v) => setState(() => _length = v.first),
          ),
        ],
        const SizedBox(height: 20),
        Text('Speed  ${_speed.toStringAsFixed(2)}×', style: t.textTheme.titleSmall),
        Slider(
          value: _speed,
          min: 0.8,
          max: 1.3,
          divisions: 10,
          label: '${_speed.toStringAsFixed(2)}×',
          semanticFormatterCallback: (v) => '${v.toStringAsFixed(2)} times',
          onChanged: (v) => setState(() => _speed = v),
        ),
        const SizedBox(height: 16),
        FilledButton.icon(
          onPressed: () => _job.start(voice: _voice, speed: _speed, maxChars: _length),
          icon: const Icon(Icons.graphic_eq),
          label: const Text('Generate'),
        ),
      ]),
    );
  }

  Widget _status(ThemeData t) {
    final s = t.colorScheme;
    final job = _job;
    final dl = KokoroWorker.instance.download;
    String mins(double sec) {
      final m = sec ~/ 60, r = (sec % 60).round();
      return '$m:${r.toString().padLeft(2, '0')}';
    }

    final tabular = t.textTheme.bodyMedium?.copyWith(color: s.onSurfaceVariant, fontFeatures: const [FontFeature.tabularFigures()]);
    final Widget head = switch (job.phase) {
      JobPhase.preparing => Text('Reading the text…', style: t.textTheme.titleMedium),
      JobPhase.loadingModel => ValueListenableBuilder<(double, double)?>(
          valueListenable: dl,
          builder: (context, v, _) => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(v == null ? 'Loading the voice model…' : 'Downloading the voice model (first time only)', style: t.textTheme.titleMedium),
            const SizedBox(height: 12),
            LinearProgressIndicator(value: v == null ? null : (v.$1 / v.$2).clamp(0.0, 1.0)),
            if (v != null) ...[
              const SizedBox(height: 8),
              Text('${(v.$1 / 1048576).toStringAsFixed(0)} of ${(v.$2 / 1048576).toStringAsFixed(0)} MB', style: tabular),
            ],
          ]),
        ),
      JobPhase.generating => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('Generating chunk ${job.current + 1} of ${job.chunks.length}', style: t.textTheme.titleMedium),
          const SizedBox(height: 12),
          LinearProgressIndicator(value: job.doneCount / job.chunks.length),
          const SizedBox(height: 8),
          Text(
            [
              '${mins(job.audioSeconds)} of audio ready',
              if (job.speed != null) '${job.speed!.toStringAsFixed(1)}× real time',
              if (job.secondsLeft != null) 'about ${mins(job.secondsLeft!)} left',
            ].join('  ·  '),
            style: tabular,
          ),
          const SizedBox(height: 8),
          Text(
            job.doneCount == 0
                ? 'Playback starts as soon as the first chunk is done.'
                : 'You are listening while the rest is generated, the same way the app plays chapter 1 before the book is finished.',
            style: t.textTheme.bodySmall?.copyWith(color: s.onSurfaceVariant),
          ),
        ]),
      _ => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('${mins(job.audioSeconds)} of audio generated', style: t.textTheme.titleMedium),
          if (job.speed != null) ...[
            const SizedBox(height: 4),
            Text('${job.speed!.toStringAsFixed(1)}× real time in this browser', style: tabular),
          ],
          const SizedBox(height: 16),
          Wrap(spacing: 8, runSpacing: 8, children: [
            FilledButton.tonalIcon(onPressed: job.downloadWav, icon: const Icon(Icons.download), label: const Text('Download .wav')),
            OutlinedButton(
              onPressed: job.reset,
              child: const Text('Try another voice'),
            ),
          ]),
          const SizedBox(height: 16),
          _Notice(
            icon: Icons.phone_android,
            text: 'On Android, Kikiyomu does this for the whole book: one M4B file with chapter marks, '
                'generated in the background and resumed if the phone restarts.',
          ),
        ]),
    };
    return Padding(
      padding: const EdgeInsets.fromLTRB(0, 16, 0, 16),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        head,
        if (job.notice != null) ...[
          const SizedBox(height: 12),
          _Notice(icon: Icons.info_outline, text: job.notice!),
        ],
        const SizedBox(height: 16),
        Divider(height: 1, color: s.outlineVariant),
      ]),
    );
  }
}

class _Column extends StatelessWidget {
  const _Column({required this.child});
  final Widget child;
  @override
  Widget build(BuildContext context) => Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 720),
          child: Padding(padding: const EdgeInsets.symmetric(horizontal: 20), child: child),
        ),
      );
}

class _Notice extends StatelessWidget {
  const _Notice({required this.icon, required this.text, this.error = false});
  final IconData icon;
  final String text;
  final bool error;
  @override
  Widget build(BuildContext context) {
    final s = Theme.of(context).colorScheme;
    final fg = error ? s.error : s.onSurfaceVariant;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(border: Border.all(color: error ? s.error : s.outlineVariant), borderRadius: BorderRadius.circular(8)),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Icon(icon, size: 20, color: fg),
        const SizedBox(width: 12),
        Expanded(child: Text(text, style: TextStyle(color: error ? s.error : s.onSurface, height: 1.45))),
      ]),
    );
  }
}

class _ChunkRow extends StatelessWidget {
  const _ChunkRow({super.key, required this.chunk, required this.index, required this.playing, required this.chapterStart});
  final SampleChunk chunk;
  final int index;
  final bool playing;
  final bool chapterStart;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final s = t.colorScheme;
    final (icon, label) = switch (chunk.state) {
      ChunkState.waiting => (Icon(Icons.circle_outlined, size: 16, color: s.outline), 'waiting'),
      ChunkState.generating => (const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2)), 'generating'),
      ChunkState.done => (Icon(playing ? Icons.volume_up : Icons.check, size: 16, color: playing ? s.primary : s.onSurfaceVariant), playing ? 'playing' : 'ready'),
      ChunkState.failed => (Icon(Icons.error_outline, size: 16, color: s.error), 'failed'),
    };
    return Semantics(
      label: 'Chunk ${index + 1}, $label',
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        if (chapterStart)
          Padding(
            padding: const EdgeInsets.only(top: 16, bottom: 4),
            child: Text(chunk.chapterTitle, style: t.textTheme.labelLarge?.copyWith(color: s.onSurfaceVariant)),
          ),
        Container(
          margin: const EdgeInsets.symmetric(vertical: 2),
          padding: const EdgeInsets.fromLTRB(8, 10, 12, 10),
          decoration: BoxDecoration(
            color: playing ? s.primaryContainer.withValues(alpha: 0.55) : null,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Padding(padding: const EdgeInsets.only(top: 3, right: 12), child: ExcludeSemantics(child: icon)),
            Expanded(
              child: Text(
                chunk.text,
                style: t.textTheme.bodyLarge?.copyWith(
                  height: 1.55,
                  color: chunk.state == ChunkState.waiting ? s.onSurfaceVariant : (playing ? s.onPrimaryContainer : s.onSurface),
                ),
              ),
            ),
          ]),
        ),
      ]),
    );
  }
}

class _TransportBar extends StatelessWidget {
  const _TransportBar({required this.job});
  final BrowserAudiobook job;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final s = t.colorScheme;
    String mins(double sec) {
      final m = sec ~/ 60, r = (sec % 60).floor();
      return '$m:${r.toString().padLeft(2, '0')}';
    }

    final total = job.audioSeconds;
    final pos = job.position.clamp(0.0, total > 0 ? total : 0.0);
    return Material(
      color: s.surface,
      shape: Border(top: BorderSide(color: s.outlineVariant)),
      child: SafeArea(
        top: false,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 720),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 20, 8),
              child: Row(children: [
                IconButton.filled(
                  tooltip: job.playing ? 'Pause' : 'Play',
                  iconSize: 28,
                  onPressed: job.canPlay ? (job.playing ? job.pause : job.play) : null,
                  icon: Icon(job.playing ? Icons.pause : Icons.play_arrow),
                ),
                const SizedBox(width: 4),
                IconButton(tooltip: 'Play from the start', onPressed: job.canPlay ? job.restart : null, icon: const Icon(Icons.replay)),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                    LinearProgressIndicator(value: total > 0 ? pos / total : 0, minHeight: 4, borderRadius: BorderRadius.circular(2)),
                    const SizedBox(height: 6),
                    Text(
                      '${mins(pos)} / ${mins(total)}${job.phase == JobPhase.generating ? '  ·  still generating' : ''}',
                      style: t.textTheme.bodySmall?.copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                    ),
                  ]),
                ),
                if (job.phase == JobPhase.generating || job.phase == JobPhase.loadingModel) ...[
                  const SizedBox(width: 12),
                  TextButton(onPressed: job.cancel, child: const Text('Stop')),
                ],
              ]),
            ),
          ),
        ),
      ),
    );
  }
}

// ------------------------------------------------------------------ sample text

// Jane Austen, Pride and Prejudice (1813), chapter 1, opening. Public domain.
const _austen = [
  'It is a truth universally acknowledged, that a single man in possession of a good fortune, must be in want of a wife.',
  'However little known the feelings or views of such a man may be on his first entering a neighbourhood, this truth is so well fixed in the minds of the surrounding families, that he is considered the rightful property of some one or other of their daughters.',
  '“My dear Mr. Bennet,” said his lady to him one day, “have you heard that Netherfield Park is let at last?”',
  'Mr. Bennet replied that he had not.',
  '“But it is,” returned she; “for Mrs. Long has just been here, and she told me all about it.”',
  'Mr. Bennet made no answer.',
  '“Do you not want to know who has taken it?” cried his wife impatiently.',
  '“You want to tell me, and I have no objection to hearing it.”',
  'This was invitation enough.',
  '“Why, my dear, you must know, Mrs. Long says that Netherfield is taken by a young man of large fortune from the north of England; that he came down on Monday in a chaise and four to see the place, and was so much delighted with it, that he agreed with Mr. Morris immediately; that he is to take possession before Michaelmas, and some of his servants are to be in the house by the end of next week.”',
  '“What is his name?”',
  '“Bingley.”',
  '“Is he married or single?”',
  '“Oh! Single, my dear, to be sure! A single man of large fortune; four or five thousand a year. What a fine thing for our girls!”',
  '“How so? How can it affect them?”',
  '“My dear Mr. Bennet,” replied his wife, “how can you be so tiresome! You must know that I am thinking of his marrying one of them.”',
  '“Is that his design in settling here?”',
  '“Design! Nonsense, how can you talk so! But it is very likely that he may fall in love with one of them, and therefore you must visit him as soon as he comes.”',
];
