import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';

import '../core/settings.dart';
import 'engine.dart';
import 'kokoro_catalog.dart';
import 'languages.dart';
import 'providers/http_provider.dart';
import 'server_auth.dart';

/// Kokoro's lang_code for a passage language ('b' for British voices).
String kokoroLangCode(String lang, String voice) => switch (lang) {
      'ja' => 'j',
      'zh' => 'z',
      'es' => 'e',
      'fr' => 'f',
      'hi' => 'h',
      'it' => 'i',
      'pt' => 'p',
      _ => voice.trim().toLowerCase().startsWith('b') ? 'b' : 'a',
    };

/// Voice ids from a Kokoro voice list: plain strings (older Kokoro-FastAPI)
/// or objects like {"id": "af_heart", "name": "af_heart", ...} (current).
List<String> kokoroVoiceIds(List<dynamic> list) => [
      for (final v in list)
        if (v is String && v.isNotEmpty)
          v
        else if (v is Map && (v['id'] ?? v['name']) != null)
          '${v['id'] ?? v['name']}',
    ];

String kokoroLangOfVoice(String voice) {
  final v = voice.trim().toLowerCase();
  if (v.isEmpty) return 'en';
  return switch (v[0]) {
    'a' || 'b' => 'en',
    'j' => 'ja',
    'z' => 'zh',
    'e' => 'es',
    'f' => 'fr',
    'h' => 'hi',
    'i' => 'it',
    'p' => 'pt',
    _ => 'en',
  };
}

String kokoroVoiceLabel(String id) {
  final m = RegExp(r'^([a-z])([fm])_(.+)$').firstMatch(id);
  if (m == null) return id;
  final region = switch (m.group(1)) {
    'a' => 'US',
    'b' => 'UK',
    'e' => 'ES',
    'j' => 'JP',
    'z' => 'CN',
    'e' => 'ES',
    'f' => 'FR',
    'h' => 'HI',
    'i' => 'IT',
    'p' => 'BR',
    _ => '',
  };
  final g = m.group(2) == 'f' ? '♀' : '♂';
  final name = m.group(3)!;
  return '${name[0].toUpperCase()}${name.substring(1)} $g $region';
}

/// Kokoro-FastAPI over HTTP. Without [config] this is Kikiyomu, the
/// default provider (tts.sutekihost.com, the app registers itself for a
/// token). With [config] it is a Kokoro server the user runs (own URL,
/// optional token).
class KokoroRemoteEngine extends TtsEngine {
  KokoroRemoteEngine(this.settings, {this.config});
  final AppSettings settings;
  final ProviderConfig? config;

  bool get isBookHeaven => config == null;

  final Dio _dio = Dio(BaseOptions(
    connectTimeout: const Duration(seconds: 15),
    receiveTimeout: const Duration(seconds: 110), // stay under Cloudflare's ~100 s cut-off with margin on the server
    sendTimeout: const Duration(seconds: 30),
    validateStatus: (_) => true,
  ));

  List<Voice>? _voices;
  DateTime? _voicesAt;

  @override
  String get id => config?.providerId ?? 'kokoro-remote';
  @override
  String get label => config?.name ?? 'Kikiyomu';
  @override
  bool get isRemote => true;
  @override
  ProviderPlace get place => isBookHeaven ? ProviderPlace.bookheaven : ProviderPlace.selfHosted;
  @override
  String? get host => Uri.tryParse(_base)?.host;
  @override
  bool get supportsWordTimings => true;
  @override
  EngineCaps get caps => EngineCaps(
        languages: kKokoroLanguages,
        sampleRate: 24000,
        maxChars: 400,
        maxParallel: isBookHeaven ? settings.get<int>('remoteParallel') : (config!.integer('parallel') ?? 1).clamp(1, 8).toInt(),
      );

  Future<Map<String, String>> _headers() async {
    final t = isBookHeaven ? await ServerAuth.token(settings) : await Secrets.providerKey(config!.row);
    return {if (t != null && t.isNotEmpty) 'Authorization': 'Bearer $t'};
  }

  String get _base => isBookHeaven ? settings.serverUrl : HttpTtsProvider.normalizeBase(config!.str('baseUrl', 'http://192.168.1.10:8880'));

  @override
  Future<String?> testConnection() async {
    final h = await health();
    if (!h.ok) return h.error ?? 'Not reachable';
    return null;
  }

  /// Online check with latency, also used for the status dot.
  Future<({bool ok, int latencyMs, String? error})> health() async {
    final sw = Stopwatch()..start();
    try {
      final r = await _dio.get<dynamic>('$_base/v1/audio/voices', options: Options(headers: await _headers()));
      sw.stop();
      if (r.statusCode == 200) return (ok: true, latencyMs: sw.elapsedMilliseconds, error: null);
      if (r.statusCode == 401 || r.statusCode == 403) {
        if (isBookHeaven) await ServerAuth.refused(r.statusCode, r.data);
        return (ok: false, latencyMs: sw.elapsedMilliseconds, error: 'Token rejected (${r.statusCode})');
      }
      return (ok: false, latencyMs: sw.elapsedMilliseconds, error: 'HTTP ${r.statusCode}');
    } on DioException catch (e) {
      return (ok: false, latencyMs: -1, error: e.message ?? e.type.name);
    }
  }

  @override
  Future<bool> isAvailable() async => (await health()).ok;

  @override
  Future<List<Voice>> listVoices() async {
    if (_voices != null && _voicesAt != null && DateTime.now().difference(_voicesAt!) < const Duration(minutes: 10)) {
      return _voices!;
    }
    final r = await _dio.get<dynamic>('$_base/v1/audio/voices', options: Options(headers: await _headers()));
    if (r.statusCode != 200) throw EngineUnavailable('Server voices: HTTP ${r.statusCode}');
    var data = r.data;
    if (data is String) data = jsonDecode(data);
    final list = (data is Map ? data['voices'] : data) as List? ?? const [];
    // The catalog (names, accents, style tags, blends) for what this server has.
    _voices = kokoroCatalogVoices(
      kokoroVoiceIds(list),
      nameOf: kokoroVoiceLabel,
      langOf: kokoroLangOfVoice,
    );
    _voicesAt = DateTime.now();
    return _voices!;
  }

  @override
  Future<PcmAudio> synthesize(String text, String voice, SynthParams p) async {
    try {
      try {
        return await _synth(text, voice, p);
      } on EngineUnavailable {
        // Token refused: _check dropped it, so one retry registers a fresh one.
        if (!isBookHeaven || !_tokenRefused) rethrow;
        _tokenRefused = false;
        return await _synth(text, voice, p);
      }
    } on DioException catch (e) {
      if (const {DioExceptionType.connectionError, DioExceptionType.connectionTimeout, DioExceptionType.unknown}.contains(e.type)) {
        throw EngineUnavailable('$label is not reachable (${e.message ?? e.type.name})');
      }
      rethrow;
    }
  }

  bool _tokenRefused = false;

  Future<PcmAudio> _synth(String text, String voice, SynthParams p) async {
    final body = <String, dynamic>{
      'model': 'kokoro',
      'input': text,
      'voice': voice,
      'speed': p.speed,
      'stream': false,
      'lang_code': kokoroLangCode(p.lang, voice),
      if (!p.normalize) 'normalization_options': {'normalize': false},
    };
    final headers = await _headers();
    if (p.wantWords) {
      final r = await _dio.post<dynamic>(
        '$_base/dev/captioned_speech',
        data: {...body, 'response_format': 'pcm', 'return_timestamps': true},
        options: Options(headers: headers, responseType: ResponseType.json),
      );
      await _check(r.statusCode, r.data);
      var data = r.data;
      if (data is String) data = jsonDecode(data);
      final m = Map<String, dynamic>.from(data as Map);
      var audio = base64.decode(m['audio'] as String);
      audio = _stripWav(audio);
      final words = <WordTiming>[];
      for (final t in (m['timestamps'] as List? ?? const [])) {
        final w = Map<String, dynamic>.from(t as Map);
        words.add(WordTiming(
          w['word']?.toString() ?? '',
          (((w['start_time'] as num?) ?? 0) * 1000).round(),
          (((w['end_time'] as num?) ?? 0) * 1000).round(),
        ));
      }
      return PcmAudio(_toInt16(audio), 24000, words: words);
    }
    final r = await _dio.post<List<int>>(
      '$_base/v1/audio/speech',
      data: {...body, 'response_format': 'pcm'},
      options: Options(headers: headers, responseType: ResponseType.bytes),
    );
    await _check(r.statusCode, r.data);
    final bytes = _stripWav(Uint8List.fromList(r.data ?? const []));
    if (bytes.isEmpty) throw StateError('Server returned no audio');
    return PcmAudio(_toInt16(bytes), 24000);
  }

  Future<void> _check(int? code, dynamic data) async {
    if (code == 200) return;
    if (code == 429) {
      var msg = 'Daily limit reached on the server.';
      try {
        final m = data is List<int> ? jsonDecode(utf8.decode(data)) : data;
        if (m is Map && m['error'] is String) msg = m['error'] as String;
      } catch (_) {}
      // Kikiyomu's daily allowance: pause the job with the reason instead of retrying all day.
      throw ProviderError(ProviderErrorKind.quota, msg);
    }
    if ((code == 401 || code == 403) && isBookHeaven) {
      // dropped only if the server itself refused; the next request registers again
      _tokenRefused = await ServerAuth.refused(code, data);
    }
    if (code == 401 || code == 403) {
      if (!isBookHeaven) throw ProviderError(ProviderErrorKind.auth, '$label rejected the token (HTTP $code). Check Settings → TTS providers.');
      throw EngineUnavailable('The server rejected the token (HTTP $code). Check Settings → TTS.');
    }
    if (code == 404) throw EngineUnavailable('The server does not offer this route (HTTP 404). Check the proxy rules.');
    var msg = '';
    try {
      msg = data is List<int> ? utf8.decode(data, allowMalformed: true) : data.toString();
    } catch (_) {}
    throw StateError('Server error $code ${msg.length > 200 ? msg.substring(0, 200) : msg}');
  }

  static Uint8List _stripWav(Uint8List b) {
    if (b.length > 44 && b[0] == 0x52 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x46) {
      // Find the "data" chunk.
      var pos = 12;
      final bd = ByteData.sublistView(b);
      while (pos + 8 <= b.length) {
        final id = String.fromCharCodes(b.sublist(pos, pos + 4));
        final size = bd.getUint32(pos + 4, Endian.little);
        if (id == 'data') return Uint8List.sublistView(b, pos + 8, (pos + 8 + size).clamp(0, b.length).toInt());
        pos += 8 + size + (size & 1);
      }
      return Uint8List.sublistView(b, 44);
    }
    return b;
  }

  static Int16List _toInt16(Uint8List b) {
    final n = b.length ~/ 2;
    final out = Int16List(n);
    final bd = ByteData.sublistView(b);
    for (var i = 0; i < n; i++) {
      out[i] = bd.getInt16(i * 2, Endian.little);
    }
    return out;
  }
}
