import 'dart:convert';

import 'package:dio/dio.dart';

import '../audio_decode.dart';
import '../engine.dart';
import '../languages.dart';
import 'http_provider.dart';

/// Every cloud provider is asked for 24 kHz 16-bit PCM (raw or WAV) where
/// its API offers it, so nothing needs decoding; anything compressed goes
/// through decodeAudio.

/// 'en-US-Chirp3-HD-Charon' -> 'en-US'.
String _localeOfName(String name) {
  final parts = name.split('-');
  return parts.length >= 2 ? '${parts[0]}-${parts[1]}' : 'en-US';
}

String _regionOf(String locale) {
  final parts = locale.split(RegExp('[-_]'));
  return parts.length >= 2 ? parts[1].toUpperCase() : '';
}

// ================================================================ ElevenLabs

class ElevenLabsProvider extends HttpTtsProvider {
  ElevenLabsProvider(super.config) : super(defaultParallel: 2, defaultRpm: 0, where: ProviderPlace.cloud);

  @override
  String get baseUrl => HttpTtsProvider.normalizeBase(config.str('baseUrl', 'https://api.elevenlabs.io'));
  @override
  int get maxChars => 2500;
  String get model => config.str('model', 'eleven_multilingual_v2');

  /// pcm_24000 (raw, no decoding) unless the user picked an MP3 format.
  String get format => config.str('format', 'pcm_24000');

  @override
  Future<List<Voice>> fetchVoices() async {
    final r = await dio.get<dynamic>('$baseUrl/v1/voices', options: Options(headers: {'xi-api-key': await requireKey()}));
    check(r);
    return [
      for (final v in HttpTtsProvider.jsonList(r.data))
        if (v is Map)
          Voice(
            id: '${v['voice_id']}',
            name: '${v['name'] ?? v['voice_id']}',
            // Multilingual models read any language with any voice.
            lang: '*',
            gender: HttpTtsProvider.genderOf((v['labels'] as Map?)?['gender']),
            accent: (v['labels'] as Map?)?['accent']?.toString(),
            tags: [
              for (final k in const ['description', 'use_case', 'age'])
                if ((v['labels'] as Map?)?[k] != null) HttpTtsProvider.titleCase('${(v['labels'] as Map)[k]}'.replaceAll('_', ' ')),
            ],
            description: v['description']?.toString(),
          ),
    ];
  }

  @override
  Future<PcmAudio> synth(String text, String voice, SynthParams p) async {
    final r = await dio.post<List<int>>(
      '$baseUrl/v1/text-to-speech/$voice',
      queryParameters: {'output_format': format},
      data: {
        'text': text,
        'model_id': model,
        if (p.speed != 1.0) 'voice_settings': {'speed': p.speed.clamp(0.7, 1.2)},
      },
      options: Options(headers: {'xi-api-key': await requireKey(), 'Accept': 'audio/*'}, responseType: ResponseType.bytes),
    );
    check(r);
    final rate = format.startsWith('pcm_') ? int.tryParse(format.substring(4)) : null;
    return toPipelinePcm(HttpTtsProvider.bytesOf(r.data), rawRate: rate, contentType: r.headers.value('content-type'));
  }
}

// ======================================================= Google Cloud TTS

class GoogleTtsProvider extends HttpTtsProvider {
  GoogleTtsProvider(super.config) : super(defaultParallel: 3, defaultRpm: 300, where: ProviderPlace.cloud);

  @override
  String get baseUrl => HttpTtsProvider.normalizeBase(config.str('baseUrl', 'https://texttospeech.googleapis.com'));

  /// 5,000 bytes per request; CJK text takes 3 bytes a character.
  @override
  int get maxChars => 1500;

  /// Which voice families to list (comma separated); empty lists all.
  List<String> get families =>
      config.str('families', 'Chirp3-HD,Neural2,Studio').split(',').map((s) => s.trim()).where((s) => s.isNotEmpty).toList();

  @override
  Future<List<Voice>> fetchVoices() async {
    final r = await dio.get<dynamic>('$baseUrl/v1/voices', queryParameters: {'key': await requireKey()});
    check(r);
    final out = <Voice>[];
    for (final v in HttpTtsProvider.jsonList(r.data)) {
      if (v is! Map) continue;
      final name = '${v['name']}';
      final fam = families.where(name.contains).firstOrNull;
      if (families.isNotEmpty && fam == null) continue;
      final locale = ((v['languageCodes'] as List?)?.firstOrNull ?? _localeOfName(name)).toString();
      out.add(Voice(
        id: name,
        name: name.split('-').length > 2 ? name.split('-').sublist(2).join(' ') : name,
        lang: langOfLocale(locale),
        gender: HttpTtsProvider.genderOf(v['ssmlGender']),
        accent: _regionOf(locale),
        tags: [if (fam != null) fam.replaceAll('-', ' ')],
      ));
    }
    return out;
  }

  @override
  Future<PcmAudio> synth(String text, String voice, SynthParams p) async {
    final chirp = voice.contains('Chirp3');
    final r = await dio.post<dynamic>(
      '$baseUrl/v1/text:synthesize',
      queryParameters: {'key': await requireKey()},
      data: {
        'input': {'text': text},
        'voice': {'languageCode': _localeOfName(voice), 'name': voice},
        'audioConfig': {
          'audioEncoding': 'LINEAR16',
          'sampleRateHertz': 24000,
          if (p.speed != 1.0 && !chirp) 'speakingRate': p.speed,
        },
      },
    );
    check(r);
    final audio = base64.decode(HttpTtsProvider.jsonMap(r.data)['audioContent'] as String);
    return toPipelinePcm(audio, rawRate: 24000);
  }
}

// ======================================================= Azure AI Speech

class AzureTtsProvider extends HttpTtsProvider {
  // The free tier allows about 20 requests a minute; raise it in the
  // provider's settings on a paid key.
  AzureTtsProvider(super.config) : super(defaultParallel: 1, defaultRpm: 20, where: ProviderPlace.cloud);

  String get region => config.str('region', 'eastus');
  @override
  String get baseUrl => HttpTtsProvider.normalizeBase(config.str('baseUrl', 'https://$region.tts.speech.microsoft.com'));
  @override
  int get maxChars => 2000;

  @override
  Future<List<Voice>> fetchVoices() async {
    final r = await dio.get<dynamic>('$baseUrl/cognitiveservices/voices/list',
        options: Options(headers: {'Ocp-Apim-Subscription-Key': await requireKey()}));
    check(r);
    return [
      for (final v in HttpTtsProvider.jsonList(r.data))
        if (v is Map)
          Voice(
            id: '${v['ShortName']}',
            name: '${v['DisplayName'] ?? v['LocalName'] ?? v['ShortName']}${'${v['ShortName']}'.contains('Multilingual') ? ' (multilingual)' : ''}',
            lang: langOfLocale('${v['Locale'] ?? 'en-US'}'),
            gender: HttpTtsProvider.genderOf(v['Gender']),
            accent: _regionOf('${v['Locale'] ?? ''}'),
            tags: [
              if (v['VoiceType'] != null) '${v['VoiceType']}',
              for (final s in ((v['StyleList'] as List?) ?? const []).take(3)) HttpTtsProvider.titleCase('$s'),
            ],
          ),
    ];
  }

  static String _xml(String s) =>
      s.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;').replaceAll('"', '&quot;').replaceAll("'", '&apos;');

  @override
  Future<PcmAudio> synth(String text, String voice, SynthParams p) async {
    final locale = _localeOfName(voice);
    final pct = ((p.speed - 1.0) * 100).round();
    final ssml = "<speak version='1.0' xmlns='http://www.w3.org/2001/10/synthesis' xml:lang='$locale'>"
        "<voice name='${_xml(voice)}'><prosody rate='${pct >= 0 ? '+' : ''}$pct%'>${_xml(text)}</prosody></voice></speak>";
    final r = await dio.post<List<int>>(
      '$baseUrl/cognitiveservices/v1',
      data: ssml,
      options: Options(
        headers: {
          'Ocp-Apim-Subscription-Key': await requireKey(),
          'Content-Type': 'application/ssml+xml',
          'X-Microsoft-OutputFormat': 'raw-24khz-16bit-mono-pcm',
          'User-Agent': 'Kikiyomu',
        },
        responseType: ResponseType.bytes,
      ),
    );
    check(r);
    return toPipelinePcm(HttpTtsProvider.bytesOf(r.data), rawRate: 24000);
  }
}

// ======================================================= Cartesia Sonic

class CartesiaProvider extends HttpTtsProvider {
  CartesiaProvider(super.config) : super(defaultParallel: 2, defaultRpm: 0, where: ProviderPlace.cloud);

  @override
  String get baseUrl => HttpTtsProvider.normalizeBase(config.str('baseUrl', 'https://api.cartesia.ai'));
  @override
  int get maxChars => 1500;
  String get model => config.str('model', 'sonic-3.6');
  String get apiVersion => config.str('apiVersion', '2026-08-14');

  @override
  Set<String> get languages => const {'en', 'fr', 'de', 'es', 'pt', 'zh', 'ja', 'hi', 'it', 'ko', 'nl', 'pl', 'ru', 'tr'};

  Future<Map<String, String>> _headers() async =>
      {'Authorization': 'Bearer ${await requireKey()}', 'Cartesia-Version': apiVersion};

  @override
  Future<List<Voice>> fetchVoices() async {
    final r = await dio.get<dynamic>('$baseUrl/voices', queryParameters: {'limit': 100}, options: Options(headers: await _headers()));
    check(r);
    return [
      for (final v in HttpTtsProvider.jsonList(r.data))
        if (v is Map)
          Voice(
            id: '${v['id']}',
            name: '${v['name'] ?? v['id']}',
            lang: langOfLocale('${v['language'] ?? 'en'}'),
            gender: HttpTtsProvider.genderOf(v['gender']),
            description: v['description']?.toString(),
          ),
    ];
  }

  @override
  Future<PcmAudio> synth(String text, String voice, SynthParams p) async {
    final r = await dio.post<List<int>>(
      '$baseUrl/tts/bytes',
      data: {
        'model_id': model,
        'transcript': text,
        'voice': {'id': voice},
        if (languages.contains(p.lang)) 'language': p.lang,
        'output_format': {'container': 'raw', 'encoding': 'pcm_s16le', 'sample_rate': 24000},
        if (p.speed != 1.0) 'generation_config': {'speed': p.speed.clamp(0.6, 1.5)},
      },
      options: Options(headers: await _headers(), responseType: ResponseType.bytes),
    );
    check(r);
    return toPipelinePcm(HttpTtsProvider.bytesOf(r.data), rawRate: 24000);
  }
}

// ======================================================= Deepgram Aura-2

/// Aura-2 voices (Deepgram has no voice-list endpoint for TTS).
/// (name, language, gender, accent, style tags)
const _aura2 = <(String, String, String, String, List<String>)>[
  ('thalia', 'en', 'f', 'US', ['Crisp', 'Bright']),
  ('andromeda', 'en', 'f', 'US', ['Warm']),
  ('helena', 'en', 'f', 'US', ['Warm']),
  ('athena', 'en', 'f', 'US', ['Calm', 'Narrator']),
  ('asteria', 'en', 'f', 'US', ['Crisp', 'Non-Fiction']),
  ('aurora', 'en', 'f', 'US', ['Bright', 'Dramatic']),
  ('callista', 'en', 'f', 'US', ['Crisp']),
  ('cora', 'en', 'f', 'US', ['Warm', 'Calm']),
  ('cordelia', 'en', 'f', 'US', ['Warm', 'Youthful']),
  ('delia', 'en', 'f', 'US', ['Bright', 'Youthful']),
  ('electra', 'en', 'f', 'US', ['Non-Fiction']),
  ('harmonia', 'en', 'f', 'US', ['Calm']),
  ('hera', 'en', 'f', 'US', ['Warm', 'Narrator']),
  ('iris', 'en', 'f', 'US', ['Bright', 'Youthful']),
  ('janus', 'en', 'f', 'US', ['Warm']),
  ('juno', 'en', 'f', 'US', ['Warm']),
  ('luna', 'en', 'f', 'US', ['Youthful']),
  ('minerva', 'en', 'f', 'US', ['Bright']),
  ('ophelia', 'en', 'f', 'US', ['Dramatic', 'Bright']),
  ('phoebe', 'en', 'f', 'US', ['Warm']),
  ('selene', 'en', 'f', 'US', ['Dramatic']),
  ('vesta', 'en', 'f', 'US', ['Calm', 'Narrator']),
  ('amalthea', 'en', 'f', 'Philippines', ['Bright']),
  ('pandora', 'en', 'f', 'UK', ['Calm']),
  ('theia', 'en', 'f', 'Australia', ['Dramatic']),
  ('apollo', 'en', 'm', 'US', ['Warm']),
  ('arcas', 'en', 'm', 'US', ['Crisp', 'Calm']),
  ('aries', 'en', 'm', 'US', ['Warm']),
  ('atlas', 'en', 'm', 'US', ['Bright']),
  ('hermes', 'en', 'm', 'US', ['Dramatic']),
  ('jupiter', 'en', 'm', 'US', ['Deep', 'Narrator']),
  ('mars', 'en', 'm', 'US', ['Deep', 'Calm']),
  ('neptune', 'en', 'm', 'US', ['Non-Fiction']),
  ('odysseus', 'en', 'm', 'US', ['Calm', 'Narrator']),
  ('orion', 'en', 'm', 'US', ['Calm']),
  ('orpheus', 'en', 'm', 'US', ['Crisp', 'Non-Fiction']),
  ('pluto', 'en', 'm', 'US', ['Deep', 'Calm']),
  ('saturn', 'en', 'm', 'US', ['Deep', 'Non-Fiction']),
  ('zeus', 'en', 'm', 'US', ['Deep']),
  ('draco', 'en', 'm', 'UK', ['Warm', 'Deep']),
  ('hyperion', 'en', 'm', 'Australia', ['Warm']),
  ('celeste', 'es', 'f', 'Colombia', ['Bright']),
  ('estrella', 'es', 'f', 'Mexico', ['Calm']),
  ('carina', 'es', 'f', 'Spain', ['Dramatic']),
  ('diana', 'es', 'f', 'Spain', ['Crisp']),
  ('agustina', 'es', 'f', 'Spain', ['Calm']),
  ('silvia', 'es', 'f', 'Spain', ['Warm']),
  ('selena', 'es', 'f', 'Latin America', ['Calm']),
  ('antonia', 'es', 'f', 'Argentina', ['Bright']),
  ('gloria', 'es', 'f', 'Colombia', ['Crisp']),
  ('olivia', 'es', 'f', 'Mexico', ['Warm']),
  ('sirio', 'es', 'm', 'Mexico', ['Deep', 'Calm']),
  ('nestor', 'es', 'm', 'Spain', ['Calm', 'Crisp']),
  ('alvaro', 'es', 'm', 'Spain', ['Non-Fiction']),
  ('aquila', 'es', 'm', 'Latin America', ['Dramatic']),
  ('javier', 'es', 'm', 'Mexico', ['Calm']),
  ('luciano', 'es', 'm', 'Mexico', ['Dramatic']),
  ('valerio', 'es', 'm', 'Mexico', ['Deep']),
  ('agathe', 'fr', 'f', 'France', ['Bright']),
  ('hector', 'fr', 'm', 'France', ['Dramatic']),
  ('elara', 'de', 'f', 'Germany', ['Calm']),
  ('aurelia', 'de', 'f', 'Germany', ['Youthful']),
  ('lara', 'de', 'f', 'Germany', ['Warm']),
  ('kara', 'de', 'f', 'Germany', ['Warm']),
  ('viktoria', 'de', 'f', 'Germany', ['Bright']),
  ('julius', 'de', 'm', 'Germany', ['Bright']),
  ('fabian', 'de', 'm', 'Germany', ['Non-Fiction']),
  ('melia', 'it', 'f', 'Italy', ['Crisp']),
  ('maia', 'it', 'f', 'Italy', ['Warm']),
  ('cinzia', 'it', 'f', 'Italy', ['Warm']),
  ('livia', 'it', 'f', 'Italy', ['Bright']),
  ('demetra', 'it', 'f', 'Italy', ['Calm']),
  ('elio', 'it', 'm', 'Italy', ['Calm']),
  ('flavio', 'it', 'm', 'Italy', ['Deep']),
  ('cesare', 'it', 'm', 'Italy', ['Crisp']),
  ('dionisio', 'it', 'm', 'Italy', ['Warm']),
  ('beatrix', 'nl', 'f', 'Netherlands', ['Bright']),
  ('daphne', 'nl', 'f', 'Netherlands', ['Crisp']),
  ('cornelia', 'nl', 'f', 'Netherlands', ['Warm']),
  ('hestia', 'nl', 'f', 'Netherlands', ['Warm']),
  ('rhea', 'nl', 'f', 'Netherlands', ['Warm']),
  ('leda', 'nl', 'f', 'Netherlands', ['Calm']),
  ('sander', 'nl', 'm', 'Netherlands', ['Deep']),
  ('lars', 'nl', 'm', 'Netherlands', ['Calm']),
  ('roman', 'nl', 'm', 'Netherlands', ['Deep']),
  ('uzume', 'ja', 'f', 'Japan', ['Crisp']),
  ('izanami', 'ja', 'f', 'Japan', ['Narrator']),
  ('ama', 'ja', 'f', 'Japan', ['Warm']),
  ('ebisu', 'ja', 'm', 'Japan', ['Deep', 'Calm']),
  ('fujin', 'ja', 'm', 'Japan', ['Calm']),
];

class DeepgramProvider extends HttpTtsProvider {
  DeepgramProvider(super.config) : super(defaultParallel: 2, defaultRpm: 0, where: ProviderPlace.cloud);

  @override
  String get baseUrl => HttpTtsProvider.normalizeBase(config.str('baseUrl', 'https://api.deepgram.com'));
  @override
  int get maxChars => 1800;
  @override
  Set<String> get languages => {for (final v in _aura2) v.$2};

  @override
  Future<List<Voice>> fetchVoices() async => [
        for (final v in _aura2)
          Voice(
            id: 'aura-2-${v.$1}-${v.$2}',
            name: HttpTtsProvider.titleCase(v.$1),
            lang: v.$2,
            gender: v.$3,
            accent: v.$4,
            tags: v.$5,
          ),
      ];

  @override
  Future<String?> testConnection() async {
    // No voice list to fetch: make a tiny sample instead.
    try {
      await synthesize('Hello.', 'aura-2-thalia-en', const SynthParams());
      return null;
    } catch (e) {
      return '$e';
    }
  }

  @override
  Future<PcmAudio> synth(String text, String voice, SynthParams p) async {
    final r = await dio.post<List<int>>(
      '$baseUrl/v1/speak',
      queryParameters: {'model': voice, 'encoding': 'linear16', 'sample_rate': 24000, 'container': 'none'},
      data: {'text': text},
      options: Options(headers: {'Authorization': 'Token ${await requireKey()}'}, responseType: ResponseType.bytes),
    );
    check(r);
    return toPipelinePcm(HttpTtsProvider.bytesOf(r.data), rawRate: 24000);
  }
}

// ======================================================= Inworld TTS

class InworldProvider extends HttpTtsProvider {
  InworldProvider(super.config) : super(defaultParallel: 2, defaultRpm: 0, where: ProviderPlace.cloud);

  @override
  String get baseUrl => HttpTtsProvider.normalizeBase(config.str('baseUrl', 'https://api.inworld.ai'));

  /// 2,000 characters per request.
  @override
  int get maxChars => 1900;
  String get model => config.str('model', 'inworld-tts-2');

  /// The portal gives the key already Base64-encoded for Basic auth.
  Future<Map<String, String>> _headers() async => {'Authorization': 'Basic ${await requireKey()}'};

  static const _fallbackVoices = ['Ashley', 'Dennis', 'Alex', 'Craig', 'Deborah', 'Edward', 'Elizabeth', 'Julia', 'Mark', 'Olivia', 'Priya', 'Ronald', 'Sarah', 'Theodore', 'Timothy', 'Wendy'];

  @override
  Future<List<Voice>> fetchVoices() async {
    final r = await dio.get<dynamic>('$baseUrl/tts/v1/voices', options: Options(headers: await _headers()));
    if (r.statusCode == 404) {
      return [for (final v in _fallbackVoices) Voice(id: v, name: v, lang: 'en')];
    }
    check(r);
    return [
      for (final v in HttpTtsProvider.jsonList(r.data))
        if (v is Map)
          Voice(
            id: '${v['voiceId'] ?? v['voice_id'] ?? v['name']}',
            name: '${v['displayName'] ?? v['display_name'] ?? v['voiceId'] ?? v['name']}',
            lang: langOfLocale('${((v['languages'] as List?)?.firstOrNull) ?? v['language'] ?? 'en'}'),
            gender: HttpTtsProvider.genderOf(v['gender']),
            description: v['description']?.toString(),
            tags: [for (final t in ((v['tags'] as List?) ?? const []).take(3)) HttpTtsProvider.titleCase('$t')],
          ),
    ];
  }

  @override
  Future<PcmAudio> synth(String text, String voice, SynthParams p) async {
    final r = await dio.post<dynamic>(
      '$baseUrl/tts/v1/voice',
      data: {
        'text': text,
        'voiceId': voice,
        'modelId': model,
        'audioConfig': {
          'audioEncoding': 'PCM', // headerless 16-bit
          'sampleRateHertz': 24000,
          if (p.speed != 1.0) 'speakingRate': p.speed.clamp(0.5, 1.5),
        },
      },
      options: Options(headers: await _headers()),
    );
    check(r);
    final audio = base64.decode(HttpTtsProvider.jsonMap(r.data)['audioContent'] as String);
    return toPipelinePcm(audio, rawRate: 24000);
  }
}
