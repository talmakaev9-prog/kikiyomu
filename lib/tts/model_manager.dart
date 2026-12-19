import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive_io.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../app_state.dart';
import 'sherpa_local.dart';

/// Top-level so the isolate closure captures only the two paths.
Future<void> _extract(String archive, String outDir) => Isolate.run(() => extractFileToDisk(archive, outDir));

class ModelSpec {
  const ModelSpec({
    required this.id,
    required this.name,
    required this.kind,
    required this.url,
    required this.sizeMb,
    required this.license,
    required this.attribution,
    this.lang,
  });
  final String id;
  final String name;
  final LocalModelKind kind;
  final String url;
  final int sizeMb;
  final String license;
  final String attribution;

  /// Piper voices: the language they read.
  final String? lang;
}

/// (language, sherpa-onnx package name, language in English, voice, MB). One or two
/// voices per language Kokoro does not cover (plus the common big ones).
const _piperVoices = <(String, String, String, String, int)>[
  ('de', 'de_DE-thorsten-medium', 'German', 'Thorsten', 67),
  ('de', 'de_DE-kerstin-low', 'German', 'Kerstin', 67),
  ('ru', 'ru_RU-dmitri-medium', 'Russian', 'Dmitri', 67),
  ('ru', 'ru_RU-irina-medium', 'Russian', 'Irina', 67),
  ('nl', 'nl_NL-pim-medium', 'Dutch', 'Pim', 67),
  ('nl', 'nl_NL-ronnie-medium', 'Dutch', 'Ronnie', 67),
  ('pl', 'pl_PL-gosia-medium', 'Polish', 'Gosia', 67),
  ('pl', 'pl_PL-darkman-medium', 'Polish', 'Darkman', 67),
  ('tr', 'tr_TR-dfki-medium', 'Turkish', 'Dfki', 67),
  ('tr', 'tr_TR-fettah-medium', 'Turkish', 'Fettah', 67),
  ('sv', 'sv_SE-nst-medium', 'Swedish', 'NST', 67),
  ('cs', 'cs_CZ-jirka-medium', 'Czech', 'Jirka', 67),
  ('uk', 'uk_UA-ukrainian_tts-medium', 'Ukrainian', 'Ukrainian TTS', 80),
  ('da', 'da_DK-talesyntese-medium', 'Danish', 'Talesyntese', 67),
  ('fi', 'fi_FI-harri-medium', 'Finnish', 'Harri', 67),
  ('el', 'el_GR-rapunzelina-low', 'Greek', 'Rapunzelina', 67),
  ('hu', 'hu_HU-anna-medium', 'Hungarian', 'Anna', 67),
  ('ro', 'ro_RO-mihai-medium', 'Romanian', 'Mihai', 67),
  ('no', 'no_NO-talesyntese-medium', 'Norwegian', 'Talesyntese', 67),
  ('ca', 'ca_ES-upc_ona-medium', 'Catalan', 'Ona', 67),
  ('ar', 'ar_JO-kareem-medium', 'Arabic', 'Kareem', 67),
  ('vi', 'vi_VN-25hours_single-low', 'Vietnamese', '25hours', 67),
  ('id', 'id_ID-news_tts-medium', 'Indonesian', 'News TTS', 67),
];

/// On-device models are downloaded into <Library>/models/ only when the user
/// asks. They come from the sherpa-onnx model releases on GitHub.
class ModelManager {
  ModelManager(this.app);
  final AppServices app;

  static const pocket = ModelSpec(
    id: 'pocket-tts',
    name: 'Pocket TTS (English, int8)',
    kind: LocalModelKind.pocket,
    url: 'https://github.com/k2-fsa/sherpa-onnx/releases/download/tts-models/sherpa-onnx-pocket-tts-int8-2026-01-26.tar.bz2',
    sizeMb: 130,
    license: 'CC-BY-4.0',
    attribution: 'Pocket TTS by Kyutai (kyutai-labs/pocket-tts), weights under CC BY 4.0. '
        'Converted for sherpa-onnx by the k2-fsa project (Apache-2.0).',
  );

  static const kokoro = ModelSpec(
    id: 'kokoro-multi-lang',
    name: 'Kokoro multi-lang v1.0 (Chinese + English)',
    kind: LocalModelKind.kokoro,
    url: 'https://github.com/k2-fsa/sherpa-onnx/releases/download/tts-models/kokoro-int8-multi-lang-v1_0.tar.bz2',
    sizeMb: 140,
    license: 'Apache-2.0',
    attribution: 'Kokoro-82M by hexgrad (Apache-2.0). Converted for sherpa-onnx by the k2-fsa project.',
  );

  static const all = [pocket, kokoro];

  /// Piper voices (rhasspy/piper) as packaged by sherpa-onnx; each is its own download.
  static final piper = [
    for (final (lang, id, language, voice, mb) in _piperVoices)
      ModelSpec(
        id: 'piper-$id',
        name: 'Piper · $language · $voice',
        kind: LocalModelKind.piper,
        url: 'https://github.com/k2-fsa/sherpa-onnx/releases/download/tts-models/vits-piper-$id.tar.bz2',
        sizeMb: mb,
        license: 'MIT (Piper), voice licence varies',
        attribution: 'Piper (rhasspy/piper, MIT) voice "$voice" ($id); the voice has its own licence, see its model card '
            'at huggingface.co/rhasspy/piper-voices. Converted for sherpa-onnx by the k2-fsa project (Apache-2.0).',
        lang: lang,
      ),
  ];

  final ValueNotifier<Map<String, double>> progress = ValueNotifier({});
  final Map<String, CancelToken> _cancel = {};

  String dirFor(ModelSpec m) => p.join(app.paths.models, m.id);

  LocalModelFiles? files(ModelSpec m) => LocalModelFiles.detect(m.kind, dirFor(m));

  bool installed(ModelSpec m) => files(m) != null;

  Future<String?> download(ModelSpec m, {String? overrideUrl}) async {
    final dir = dirFor(m);
    final tmp = p.join(app.paths.models, '${m.id}.download.tar.bz2');
    final token = CancelToken();
    _cancel[m.id] = token;
    void setP(double v) => progress.value = {...progress.value, m.id: v};
    try {
      setP(0);
      await Dio().download(
        overrideUrl ?? m.url,
        tmp,
        cancelToken: token,
        onReceiveProgress: (r, t) => setP(t > 0 ? r / t * 0.8 : 0),
      );
      setP(0.82);
      if (await Directory(dir).exists()) await Directory(dir).delete(recursive: true);
      await Directory(dir).create(recursive: true);
      await _extract(tmp, dir);
      await File(tmp).delete();
      setP(1);
      if (files(m) == null) return 'Downloaded, but the model files were not recognised.';
      await app.tts.resetLocalEngines();
      if (m.kind == LocalModelKind.pocket) await app.voices.ensurePocketProfile();
      if (m.kind == LocalModelKind.piper) app.voices.ensurePiperProfile(m);
      return null;
    } on DioException catch (e) {
      if (CancelToken.isCancel(e)) return 'Cancelled';
      return 'Download failed: ${e.message}';
    } catch (e) {
      return 'Install failed: $e';
    } finally {
      _cancel.remove(m.id);
      final pr = {...progress.value}..remove(m.id);
      progress.value = pr;
      try {
        if (await File(tmp).exists()) await File(tmp).delete();
      } catch (_) {}
    }
  }

  void cancel(ModelSpec m) => _cancel[m.id]?.cancel();

  Future<void> remove(ModelSpec m) async {
    await app.tts.resetLocalEngines();
    final d = Directory(dirFor(m));
    if (await d.exists()) await d.delete(recursive: true);
  }
}
