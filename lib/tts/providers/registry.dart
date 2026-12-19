import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../../app_state.dart';
import '../../core/models.dart';
import '../../core/settings.dart';
import '../engine.dart';
import '../kokoro_remote.dart';
import 'cloud_providers.dart';
import 'http_provider.dart';
import 'os_tts_provider.dart';
import 'selfhosted_providers.dart';

/// One field in a provider's settings form.
class ProviderField {
  const ProviderField(this.key, this.label, {this.hint, this.required = false, this.options, this.help});
  final String key;
  final String label;
  final String? hint;
  final bool required;

  /// Fixed choices (shown as a dropdown).
  final List<String>? options;
  final String? help;
}

/// A kind of provider the user can add.
class ProviderKind {
  const ProviderKind({
    required this.id,
    required this.title,
    required this.place,
    required this.blurb,
    required this.build,
    this.fields = const [],
    this.keyLabel = 'API key',
    this.keyRequired = true,
    this.keyHelp,
  });

  final String id;
  final String title;
  final ProviderPlace place;
  final String blurb;
  final List<ProviderField> fields;
  final String keyLabel;
  final bool keyRequired;
  final String? keyHelp;
  final TtsEngine Function(ProviderConfig c, AppSettings s) build;
}

const _advanced = [
  ProviderField('parallel', 'Requests at once', hint: 'Default for this provider', help: 'Lower it if you see "too many requests".'),
  ProviderField('rpm', 'Requests per minute', hint: 'Default for this provider', help: '0 = no limit'),
];

final List<ProviderKind> kProviderKinds = [
  ProviderKind(
    id: 'kokoro',
    title: 'Kokoro-FastAPI (your server)',
    place: ProviderPlace.selfHosted,
    blurb: 'Your own Kokoro instance. All Kokoro voices, blends and word-level read-along.',
    keyLabel: 'Access token (optional)',
    keyRequired: false,
    fields: const [
      ProviderField('baseUrl', 'Server URL', hint: 'http://192.168.1.10:8880', required: true),
      ..._advanced,
    ],
    build: (c, s) => KokoroRemoteEngine(s, config: c),
  ),
  ProviderKind(
    id: 'elevenlabs',
    title: 'ElevenLabs',
    place: ProviderPlace.cloud,
    blurb: 'Premium expressive voices, any language with the multilingual models. Paid per character.',
    keyHelp: 'elevenlabs.io → Profile → API keys',
    fields: const [
      ProviderField('model', 'Model', options: ['eleven_multilingual_v2', 'eleven_turbo_v2_5', 'eleven_flash_v2_5', 'eleven_v3']),
      ProviderField('format', 'Audio format',
          options: ['pcm_24000', 'mp3_44100_128'], help: 'PCM needs no decoding; use MP3 if your plan does not offer PCM.'),
      ..._advanced,
    ],
    build: (c, s) => ElevenLabsProvider(c),
  ),
  ProviderKind(
    id: 'google',
    title: 'Google Cloud TTS',
    place: ProviderPlace.cloud,
    blurb: 'Chirp 3 HD and Neural2 voices in many languages.',
    keyHelp: 'Google Cloud console → APIs & Services → Credentials → API key (Text-to-Speech API enabled)',
    fields: const [
      ProviderField('families', 'Voice families', hint: 'Chirp3-HD,Neural2,Studio', help: 'Comma separated; empty lists every voice.'),
      ..._advanced,
    ],
    build: (c, s) => GoogleTtsProvider(c),
  ),
  ProviderKind(
    id: 'azure',
    title: 'Azure AI Speech',
    place: ProviderPlace.cloud,
    blurb: 'Hundreds of neural voices, including multilingual ones.',
    keyLabel: 'Speech resource key',
    keyHelp: 'Azure portal → your Speech resource → Keys and Endpoint',
    fields: const [
      ProviderField('region', 'Region', hint: 'eastus', required: true),
      ..._advanced,
    ],
    build: (c, s) => AzureTtsProvider(c),
  ),
  ProviderKind(
    id: 'cartesia',
    title: 'Cartesia Sonic',
    place: ProviderPlace.cloud,
    blurb: 'Fast, natural Sonic voices.',
    keyHelp: 'play.cartesia.ai → API keys (starts with sk_car_)',
    fields: const [
      ProviderField('model', 'Model', options: ['sonic-3.6', 'sonic-3.5', 'sonic-3', 'sonic-latest']),
      ..._advanced,
    ],
    build: (c, s) => CartesiaProvider(c),
  ),
  ProviderKind(
    id: 'deepgram',
    title: 'Deepgram Aura-2',
    place: ProviderPlace.cloud,
    blurb: 'Clear Aura-2 voices in English, Spanish, German, French, Italian, Dutch and Japanese.',
    keyHelp: 'console.deepgram.com → API keys',
    fields: const [..._advanced],
    build: (c, s) => DeepgramProvider(c),
  ),
  ProviderKind(
    id: 'inworld',
    title: 'Inworld TTS',
    place: ProviderPlace.cloud,
    blurb: 'Expressive Inworld voices.',
    keyLabel: 'API key (Base64, as shown in the portal)',
    keyHelp: 'Inworld portal → API keys → copy the Base64 credentials',
    fields: const [
      ProviderField('model', 'Model', hint: 'inworld-tts-2'),
      ..._advanced,
    ],
    build: (c, s) => InworldProvider(c),
  ),
  ProviderKind(
    id: 'openai',
    title: 'OpenAI-compatible',
    place: ProviderPlace.cloud,
    blurb: 'OpenAI, or any server with /v1/audio/speech (LocalAI, openedai-speech, …).',
    keyLabel: 'API key (OpenAI; optional for other servers)',
    keyRequired: false,
    fields: const [
      ProviderField('baseUrl', 'Base URL', hint: 'https://api.openai.com'),
      ProviderField('model', 'Model', hint: 'gpt-4o-mini-tts / tts-1'),
      ProviderField('format', 'Response format', options: ['pcm', 'wav', 'mp3'], help: 'pcm only for OpenAI itself; wav for other servers.'),
      ProviderField('voices', 'Voices', hint: 'alloy, nova, …', help: 'Optional: comma-separated list if the server cannot list its voices.'),
      ..._advanced,
    ],
    build: (c, s) => OpenAiCompatibleProvider(c),
  ),
  ProviderKind(
    id: 'piper',
    title: 'Piper (your server)',
    place: ProviderPlace.selfHosted,
    blurb: 'Fast local neural voices from a Piper HTTP server.',
    keyRequired: false,
    keyLabel: 'No key needed',
    fields: const [
      ProviderField('baseUrl', 'Server URL', hint: 'http://192.168.1.10:5000', required: true),
      ProviderField('lang', 'Language', hint: 'en', help: 'Only for the older Piper server, which cannot list its voice.'),
      ..._advanced,
    ],
    build: (c, s) => PiperProvider(c),
  ),
  ProviderKind(
    id: 'alltalk',
    title: 'AllTalk (your server)',
    place: ProviderPlace.selfHosted,
    blurb: 'AllTalk TTS through its OpenAI-compatible endpoint.',
    keyRequired: false,
    keyLabel: 'No key needed',
    fields: const [
      ProviderField('baseUrl', 'Server URL', hint: 'http://192.168.1.10:7851', required: true),
      ProviderField('voices', 'Voices', hint: 'Optional, comma separated'),
      ..._advanced,
    ],
    build: (c, s) => OpenAiCompatibleProvider(c, allTalk: true),
  ),
];

ProviderKind? providerKind(String id) => kProviderKinds.where((k) => k.id == id).firstOrNull;

/// Built-in providers that are always there.
const kBuiltInProviders = ['kokoro-remote', 'pocket-local', 'kokoro-local', 'piper-local', 'os-tts'];

/// All providers: Kikiyomu (default), the phone's engines, and the ones the
/// user added. The scheduler, the voice picker and the badges ask here.
class ProviderRegistry {
  ProviderRegistry(this.app);
  final AppServices app;

  final Map<int, TtsEngine> _built = {};
  late final OsTtsProvider os = OsTtsProvider();

  Listenable get changes => app.db.table('tts_providers');

  List<ProviderConfig> configs() =>
      app.db.query('SELECT * FROM tts_providers ORDER BY id').map(ProviderConfig.fromRow).toList();

  ProviderConfig? config(int row) {
    final r = app.db.first('SELECT * FROM tts_providers WHERE id=?', [row]);
    return r == null ? null : ProviderConfig.fromRow(r);
  }

  /// Every provider id, built-ins first.
  List<String> allIds() => [...kBuiltInProviders, for (final c in configs()) c.providerId];

  Future<TtsEngine?> get(String id) async {
    switch (id) {
      case 'kokoro-remote':
        return app.tts.remote;
      case 'pocket-local' || 'kokoro-local' || 'piper-local':
        return app.tts.localEngine(id);
      case 'os-tts':
        return os;
    }
    final row = ProviderConfig.rowOf(id);
    if (row == null) return null;
    final have = _built[row];
    if (have != null) return have;
    final c = config(row);
    if (c == null) return null;
    final kind = providerKind(c.kind);
    if (kind == null) return null;
    return _built[row] = kind.build(c, app.settings);
  }

  /// A provider from an unsaved form, for "Test connection".
  TtsEngine buildDraft(String kind, String name, Map<String, dynamic> fields, {int row = 0}) =>
      providerKind(kind)!.build(ProviderConfig(row: row, kind: kind, name: name, fields: fields), app.settings);

  // ------------------------------------------------------ sync descriptions

  String nameOf(String id) => switch (id) {
        'kokoro-remote' => 'Kikiyomu',
        'pocket-local' => 'Pocket TTS',
        'kokoro-local' => 'Kokoro on this phone',
        'piper-local' => 'Piper on this phone',
        'os-tts' => "Phone's voices",
        _ => config(ProviderConfig.rowOf(id) ?? -1)?.name ?? 'Missing provider',
      };

  ProviderPlace placeOf(String id) {
    switch (id) {
      case 'kokoro-remote':
        return ProviderPlace.bookheaven;
      case 'pocket-local' || 'kokoro-local' || 'piper-local' || 'os-tts':
        return ProviderPlace.device;
    }
    final c = config(ProviderConfig.rowOf(id) ?? -1);
    if (c == null) return ProviderPlace.cloud;
    if (c.kind == 'openai') {
      return HttpTtsProvider.normalizeBase(c.str('baseUrl', 'https://api.openai.com')).contains('api.openai.com')
          ? ProviderPlace.cloud
          : ProviderPlace.selfHosted;
    }
    return providerKind(c.kind)?.place ?? ProviderPlace.cloud;
  }

  /// Host the text goes to (for the privacy line), null on the phone.
  String? hostOf(String id) {
    if (placeOf(id) == ProviderPlace.device) return null;
    if (id == 'kokoro-remote') return Uri.tryParse(app.settings.serverUrl)?.host;
    final b = _built[ProviderConfig.rowOf(id) ?? -1];
    if (b != null) return b.host;
    final c = config(ProviderConfig.rowOf(id) ?? -1);
    final base = c?.str('baseUrl');
    if (base != null && base.isNotEmpty) return Uri.tryParse(base)?.host;
    return providerKind(c?.kind ?? '')?.title;
  }

  /// Chunk cache key part (built-ins: the id, unchanged from before).
  String cacheTag(String id) {
    final row = ProviderConfig.rowOf(id);
    if (row == null) return id;
    return '$id|${config(row)?.str('model') ?? ''}';
  }

  bool isKokoro(String id) => id == 'kokoro-remote' || id == 'kokoro-local' || ProviderConfig.kindOf(id) == 'kokoro';

  // ------------------------------------------------------------- editing

  int add(String kind, String name, Map<String, dynamic> fields) {
    final row = app.db.insert('tts_providers', {'kind': kind, 'name': name, 'config': jsonEncode(fields), 'created_at': nowMs()});
    return row;
  }

  Future<void> update(int row, String name, Map<String, dynamic> fields) async {
    app.db.update('tts_providers', {'name': name, 'config': jsonEncode(fields)}, 'id=?', [row]);
    final old = _built.remove(row);
    await old?.dispose();
  }

  Future<void> remove(int row) async {
    app.db.delete('tts_providers', 'id=?', [row]);
    final old = _built.remove(row);
    await old?.dispose();
    await Secrets.setProviderKey(row, null);
  }
}
