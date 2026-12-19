import '../app_state.dart';
import '../core/models.dart';
import 'kokoro_catalog.dart';
import 'model_manager.dart';

/// Saved voice profiles: engine + voice + speed + pause lengths.
class VoiceProfiles {
  VoiceProfiles(this.app);
  final AppServices app;

  List<VoiceProfile> list({String? lang}) {
    final rows = lang == null
        ? app.db.query('SELECT * FROM voice_profiles ORDER BY lang, name')
        : app.db.query('SELECT * FROM voice_profiles WHERE lang=? ORDER BY name', [lang]);
    return rows.map(VoiceProfile.fromRow).toList();
  }

  VoiceProfile? byId(int? id) {
    if (id == null) return null;
    final r = app.db.first('SELECT * FROM voice_profiles WHERE id=?', [id]);
    return r == null ? null : VoiceProfile.fromRow(r);
  }

  int save({
    int? id,
    required String name,
    required String engine,
    required String voice,
    required String lang,
    double speed = 1.0,
    int? sentenceMs,
    int? paragraphMs,
    int? chapterMs,
  }) {
    final v = {
      'name': name,
      'engine': engine,
      'voice': voice,
      'lang': lang,
      'speed': speed,
      'sentence_ms': sentenceMs,
      'paragraph_ms': paragraphMs,
      'chapter_ms': chapterMs,
    };
    if (id == null) return app.db.insert('voice_profiles', v);
    app.db.update('voice_profiles', v, 'id=?', [id]);
    return id;
  }

  void delete(int id) => app.db.delete('voice_profiles', 'id=?', [id]);

  void ensureDefaults() {
    if ((app.db.scalar('SELECT COUNT(*) FROM voice_profiles') as int? ?? 0) > 0) return;
    final en = save(name: 'Kokoro · Heart', engine: 'kokoro-remote', voice: 'af_heart', lang: 'en');
    final ja = save(name: 'Kokoro · Alpha', engine: 'kokoro-remote', voice: 'jf_alpha', lang: 'ja');
    final zh = save(name: 'Kokoro · Xiaobei', engine: 'kokoro-remote', voice: 'zf_xiaobei', lang: 'zh');
    save(name: 'Kokoro · Bella + Sky', engine: 'kokoro-remote', voice: 'af_bella(2)+af_sky(1)', lang: 'en');
    save(name: 'On device · Kokoro Xiaobei', engine: 'kokoro-local', voice: '45:zf_xiaobei', lang: 'zh');
    app.settings.set('voiceForLang', {'en': en, 'ja': ja, 'zh': zh});
  }

  /// Kikiyomu (Kokoro) voices for the book languages added later (Spanish,
  /// French, Italian, Portuguese, Hindi), so those books work out of the box.
  void ensureLanguageDefaults() {
    final m = Map<String, dynamic>.from(app.settings.get<Map>('voiceForLang'));
    var changed = false;
    kKokoroDefaultVoice.forEach((lang, voice) {
      if (app.db.first('SELECT id FROM voice_profiles WHERE lang=? LIMIT 1', [lang]) != null) return;
      final pr = kokoroPreset(voice);
      final id = save(name: 'Kokoro · ${pr?.name ?? voice}', engine: 'kokoro-remote', voice: voice, lang: lang);
      if (!m.containsKey(lang)) {
        m[lang] = id;
        changed = true;
      }
    });
    if (changed) app.settings.set('voiceForLang', m);
  }

  /// Adds the ready-made Kikiyomu voice profiles once (new and existing
  /// users), skipping any voice that already has a profile.
  void ensureStarterProfiles() {
    if (app.db.kvGet('starter_profiles_v2') != null) return;
    final have = {for (final p in list()) '${p.engine}|${p.voice}'};
    for (final (voice, lang) in kStarterProfiles) {
      if (have.contains('kokoro-remote|$voice')) continue;
      final pr = kokoroPreset(voice);
      save(name: 'Kokoro · ${pr?.name ?? voice}', engine: 'kokoro-remote', voice: voice, lang: lang);
    }
    app.db.kvSet('starter_profiles_v2', '1');
  }

  /// Ensures a Pocket TTS profile exists once the model is installed.
  Future<void> ensurePocketProfile() async {
    final have = app.db.first("SELECT id FROM voice_profiles WHERE engine='pocket-local'");
    if (have != null) return;
    final engine = await app.tts.localEngine('pocket-local');
    if (engine == null) return;
    final voices = await engine.listVoices();
    if (voices.isEmpty) return;
    final id = save(name: 'Pocket · ${voices.first.name}', engine: 'pocket-local', voice: voices.first.id, lang: 'en');
    if (app.settings.get<String>('engineEn') == 'pocket-local') {
      final m = Map<String, dynamic>.from(app.settings.get<Map>('voiceForLang'));
      m['en'] = id;
      app.settings.set('voiceForLang', m);
    }
  }

  /// Profile for a freshly installed Piper voice; it becomes the language's
  /// default when that language has none yet.
  void ensurePiperProfile(ModelSpec m) {
    final lang = m.lang;
    if (lang == null || app.db.first("SELECT id FROM voice_profiles WHERE engine='piper-local' AND voice=?", [m.id]) != null) return;
    final id = save(name: m.name, engine: 'piper-local', voice: m.id, lang: lang);
    final map = Map<String, dynamic>.from(app.settings.get<Map>('voiceForLang'));
    if (byId((map[lang] as num?)?.toInt()) == null) {
      map[lang] = id;
      app.settings.set('voiceForLang', map);
    }
  }

  /// Profile for a chunk language: the book's own (if it matches), else the
  /// default for that language, else the first one for the language.
  VoiceProfile? forLang(String lang, {int? bookProfileId}) {
    final bp = byId(bookProfileId);
    if (bp != null && bp.lang == lang) return bp;
    final m = app.settings.get<Map>('voiceForLang');
    final def = byId((m[lang] as num?)?.toInt());
    if (def != null) return def;
    final preferredEngine = app.settings.engineFor(lang);
    final all = list(lang: lang);
    return all.where((p) => p.engine == preferredEngine).firstOrNull ?? all.firstOrNull;
  }

  void setDefault(String lang, int id) {
    final m = Map<String, dynamic>.from(app.settings.get<Map>('voiceForLang'));
    m[lang] = id;
    app.settings.set('voiceForLang', m);
  }
}
