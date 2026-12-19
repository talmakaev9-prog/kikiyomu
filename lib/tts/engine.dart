import 'dart:typed_data';

/// One voice a provider offers.
class Voice {
  const Voice({
    required this.id,
    required this.name,
    required this.lang,
    this.gender,
    this.accent,
    this.tags = const [],
    this.description,
    this.blend = false,
  });

  /// What is sent to the provider (a voice id, a Kokoro mix like
  /// "af_heart(2)+af_bella(1)", "en-US|Samantha" for the phone's voices…).
  final String id;
  final String name;
  final String lang; // en, ja, zh, es, …
  final String? gender; // f | m
  final String? accent; // "US", "UK", "Brazil"…
  final List<String> tags; // Warm, Dramatic, Non-Fiction, Deep, Crisp…
  final String? description;

  /// A curated mix of several voices (Kokoro).
  final bool blend;
}

class EngineCaps {
  const EngineCaps({required this.languages, required this.sampleRate, required this.maxChars, required this.maxParallel});
  final Set<String> languages;
  final int sampleRate;

  /// Longest text one request takes; longer chunks are split before sending.
  final int maxChars;
  final int maxParallel;
}

class SynthParams {
  const SynthParams({this.speed = 1.0, this.lang = 'en', this.normalize = true, this.wantWords = false});
  final double speed;
  final String lang;
  final bool normalize;
  final bool wantWords;
}

class WordTiming {
  WordTiming(this.word, this.startMs, this.endMs);
  final String word;
  final int startMs;
  final int endMs;
  Map<String, dynamic> toJson() => {'w': word, 's': startMs, 'e': endMs};
}

/// Mono 16-bit PCM.
class PcmAudio {
  PcmAudio(this.samples, this.sampleRate, {this.words});
  final Int16List samples;
  final int sampleRate;
  final List<WordTiming>? words;
  int get durationMs => samples.length * 1000 ~/ sampleRate;
}

/// The provider cannot be reached (network, server down). The scheduler
/// waits and retries, or falls back to another engine.
class EngineUnavailable implements Exception {
  EngineUnavailable(this.message);
  final String message;
  @override
  String toString() => message;
}

enum ProviderErrorKind {
  /// Key missing or rejected (401/403): stop and ask the user.
  auth,

  /// Too many requests (429): wait (Retry-After) and try again; not a failure.
  rateLimited,

  /// Out of credit or quota: stop and tell the user.
  quota,

  /// Server error or timeout: retry with back-off.
  transient,

  /// The provider refused this text (400): this chunk fails, the rest goes on.
  badRequest,

  /// Not reachable at all: wait, or use the offline fallback.
  unavailable,
}

/// Typed error every provider throws, so the scheduler reacts the same way
/// whatever the provider.
class ProviderError implements Exception {
  ProviderError(this.kind, this.message, {this.retryAfter});
  final ProviderErrorKind kind;
  final String message;
  final Duration? retryAfter;
  @override
  String toString() => message;
}

/// Where a provider runs. Shown on every voice badge, so it is always clear
/// where the book text goes.
enum ProviderPlace { bookheaven, selfHosted, cloud, device }

/// A text-to-speech provider. Every provider (Kikiyomu, the phone's own
/// engines, cloud accounts, self-hosted servers) implements this, and the
/// scheduler gives them all the same chunking, retries, cache and encoding.
abstract class TtsEngine {
  /// Stable id, saved in voice profiles and in the chunk cache key:
  /// 'kokoro-remote' (Kikiyomu), 'pocket-local', 'kokoro-local', 'os-tts',
  /// or '<kind>#<n>' for a provider the user added.
  String get id;
  String get label;
  EngineCaps get caps;
  bool get isRemote;
  Future<bool> isAvailable();
  Future<List<Voice>> listVoices();
  Future<PcmAudio> synthesize(String text, String voice, SynthParams p);
  Future<void> dispose() async {}

  ProviderPlace get place => isRemote ? ProviderPlace.cloud : ProviderPlace.device;

  /// Host the text is sent to (null when it stays on the phone).
  String? get host => null;

  /// Word timings for read-along.
  bool get supportsWordTimings => false;

  /// Requests per minute (0: no limit).
  int get requestsPerMinute => 0;

  /// Part of the chunk cache key: anything that changes the audio besides
  /// voice, speed, language and text (e.g. the model).
  String get cacheTag => id;

  /// Null when the provider works, otherwise what is wrong.
  Future<String?> testConnection() async {
    try {
      final v = await listVoices();
      return v.isEmpty ? 'Connected, but it lists no voices.' : null;
    } catch (e) {
      return '$e';
    }
  }
}

/// The name used in new code.
typedef TtsProvider = TtsEngine;

/// Float [-1, 1] -> int16.
Int16List floatToInt16(Float32List f) {
  final out = Int16List(f.length);
  for (var i = 0; i < f.length; i++) {
    var v = f[i];
    if (v > 1) v = 1;
    if (v < -1) v = -1;
    out[i] = (v * 32767).round();
  }
  return out;
}
