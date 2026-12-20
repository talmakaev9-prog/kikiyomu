//! Saved voices: an engine, a voice, a speed and optional pause lengths, for one language.
//! A book is read with the profile chosen for its language.
use crate::db::Db;
use crate::settings::Settings;
use super::kokoro;
use crate::Result;
use rusqlite::params;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct VoiceProfile {
    #[serde(default)]
    pub id: i64,
    pub name: String,
    /// `kokoro-remote`, `kokoro-local`, or a provider such as `openai#3`.
    pub engine: String,
    pub voice: String,
    pub lang: String,
    #[serde(default = "one")]
    pub speed: f64,
    pub sentence_ms: Option<i64>,
    pub paragraph_ms: Option<i64>,
    pub chapter_ms: Option<i64>,
}

fn one() -> f64 { 1.0 }

pub fn list(db: &Db) -> Result<Vec<VoiceProfile>> {
    let mut st = db.conn.prepare("SELECT id,name,engine,voice,lang,COALESCE(speed,1.0),sentence_ms,paragraph_ms,chapter_ms FROM voice_profiles ORDER BY lang,name")?;
    let rows = st.query_map([], |r| Ok(VoiceProfile { id: r.get(0)?, name: r.get(1)?, engine: r.get(2)?, voice: r.get(3)?, lang: r.get(4)?, speed: r.get(5)?, sentence_ms: r.get(6)?, paragraph_ms: r.get(7)?, chapter_ms: r.get(8)? }))?.collect::<std::result::Result<Vec<_>, _>>()?;
    Ok(rows)
}

pub fn save(db: &Db, p: &VoiceProfile) -> Result<i64> {
    if p.name.trim().is_empty() || p.engine.is_empty() { return crate::err("A voice needs a name and an engine."); }
    let v = params![p.name.trim(), p.engine, p.voice, p.lang, p.speed.clamp(0.25, 4.0), p.sentence_ms, p.paragraph_ms, p.chapter_ms];
    if p.id == 0 {
        db.conn.execute("INSERT INTO voice_profiles(name,engine,voice,lang,speed,sentence_ms,paragraph_ms,chapter_ms) VALUES(?,?,?,?,?,?,?,?)", v)?;
        Ok(db.conn.last_insert_rowid())
    } else {
        db.conn.execute(&format!("UPDATE voice_profiles SET name=?,engine=?,voice=?,lang=?,speed=?,sentence_ms=?,paragraph_ms=?,chapter_ms=? WHERE id={}", p.id), v)?;
        Ok(p.id)
    }
}

pub fn delete(db: &Db, settings: &mut Settings, id: i64) -> Result<()> {
    db.conn.execute("DELETE FROM voice_profiles WHERE id=?", [id])?;
    let mut all = settings.value("customVoices").and_then(Value::as_object).cloned().unwrap_or_default();
    if all.remove(&id.to_string()).is_some() { settings.set("customVoices", Value::Object(all)); settings.save()?; }
    Ok(())
}

/// The starter voices (see `kokoro::STARTERS`), added for any that are missing, on `engine`: the built-in one
/// (`kokoro-local`) or a server (`kokoro-remote`). Every language gets a default voice if they have none.
pub fn ensure_defaults(db: &Db, settings: &mut Settings, engine: &str) -> Result<()> {
    let have = list(db)?;
    let mut by_lang = settings.value("voiceForLang").and_then(Value::as_object).cloned().unwrap_or_default();
    let mut changed = false;
    for name in kokoro::STARTERS {
        let (lang, _, _) = kokoro::describe(name).expect("starters are valid voice names");
        let id = match have.iter().find(|p| kokoro::plain(&p.voice) == name) {
            Some(p) => p.id,
            None => {
                let voice = if engine == "kokoro-local" { kokoro::local_voice(name)? } else { name.to_string() };
                changed = true;
                save(db, &VoiceProfile { id: 0, name: kokoro::display(name), engine: engine.into(), voice, lang: lang.into(), speed: 1.0, sentence_ms: None, paragraph_ms: None, chapter_ms: None })?
            }
        };
        if !by_lang.contains_key(lang) { by_lang.insert(lang.into(), json!(id)); changed = true; }
    }
    if changed { settings.set("voiceForLang", Value::Object(by_lang)); settings.save()?; }
    Ok(())
}

/// What a custom voice is made of. Kept in the settings under `customVoices` (by profile id) because the phone's
/// database has no place for it; the profile itself holds the blend text, so the phone can still use it.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct Recipe {
    /// Voice names and weights; the weights are made to add up to 1 when saved.
    pub parts: Vec<(String, f64)>,
    pub pitch: f64,
    pub volume: f64,
}

pub fn recipe(settings: &Settings, id: i64) -> Option<Recipe> {
    serde_json::from_value(settings.value("customVoices")?.get(id.to_string())?.clone()).ok()
}

/// The stored voice text for these parts on an engine. The built-in engine speaks one voice; a server can blend.
pub fn voice_text(engine: &str, parts: &[(String, f64)]) -> Result<String> {
    let text = kokoro::blend(parts)?;
    if engine != "kokoro-local" { return Ok(text); }
    if text.contains('+') { return crate::err("The built-in voice speaks one voice at a time. Blending needs a Kokoro server."); }
    kokoro::local_voice(&text)
}

/// Saves a custom voice: the profile (with the voice text built from the parts) and its recipe.
pub fn save_custom(db: &Db, settings: &mut Settings, p: &VoiceProfile, r: &Recipe) -> Result<i64> {
    let total: f64 = r.parts.iter().map(|x| x.1.max(0.0)).sum();
    let r = Recipe { parts: r.parts.iter().filter(|x| x.1 > 0.0).map(|x| (x.0.clone(), x.1 / total)).collect(), pitch: r.pitch.clamp(-4.0, 4.0), volume: r.volume.clamp(0.25, 2.0) };
    let id = save(db, &VoiceProfile { voice: voice_text(&p.engine, &r.parts)?, ..p.clone() })?;
    let mut all = settings.value("customVoices").and_then(Value::as_object).cloned().unwrap_or_default();
    all.insert(id.to_string(), serde_json::to_value(&r)?);
    settings.set("customVoices", Value::Object(all));
    settings.save()?;
    Ok(id)
}

/// The profile for a book language: the book's own choice if it is for that language, else the default for the language,
/// else a profile whose engine is the one chosen for the language, else any profile for it.
pub fn pick(db: &Db, settings: &Settings, lang: &str, book_profile: Option<i64>) -> Result<Option<VoiceProfile>> {
    let all = list(db)?;
    let by_id = |id: i64| all.iter().find(|p| p.id == id).cloned();
    if let Some(p) = book_profile.and_then(by_id).filter(|p| p.lang == lang) { return Ok(Some(p)); }
    if let Some(p) = settings.value("voiceForLang").and_then(|m| m.get(lang)).and_then(Value::as_i64).and_then(by_id) { return Ok(Some(p)); }
    let want = settings.str(&format!("engine{}", lang_suffix(lang)));
    let mut same_lang = all.into_iter().filter(|p| p.lang == lang).peekable();
    let first = same_lang.peek().cloned();
    Ok(same_lang.find(|p| p.engine == want).or(first))
}

fn lang_suffix(lang: &str) -> &'static str { match lang { "ja" => "Ja", "zh" => "Zh", _ => "En" } }

#[cfg(test)]
mod tests {
    use super::*;

    fn p(name: &str, engine: &str, lang: &str) -> VoiceProfile {
        VoiceProfile { id: 0, name: name.into(), engine: engine.into(), voice: "v".into(), lang: lang.into(), speed: 1.0, sentence_ms: None, paragraph_ms: None, chapter_ms: None }
    }

    fn settings() -> (tempfile::TempDir, Settings) { let d = tempfile::tempdir().unwrap(); let s = Settings::load(d.path().join("s.json")); (d, s) }

    #[test]
    fn defaults_are_made_once_and_pick_follows_the_documented_order() {
        let db = Db::open(":memory:").unwrap();
        let (_d, mut s) = settings();
        ensure_defaults(&db, &mut s, "kokoro-remote").unwrap();
        ensure_defaults(&db, &mut s, "kokoro-remote").unwrap();
        assert_eq!(list(&db).unwrap().len(), kokoro::STARTERS.len());
        assert_eq!(pick(&db, &s, "ja", None).unwrap().unwrap().voice, "jf_alpha");
        assert_eq!(pick(&db, &s, "en", None).unwrap().unwrap().voice, "af_heart");

        let other = save(&db, &p("Mine", "openai#1", "ja")).unwrap();
        let en = save(&db, &p("English", "openai#1", "en")).unwrap();
        // The book's own profile wins only for its own language.
        assert_eq!(pick(&db, &s, "ja", Some(other)).unwrap().unwrap().name, "Mine");
        assert_eq!(pick(&db, &s, "ja", Some(en)).unwrap().unwrap().voice, "jf_alpha");
        // No default for German: nothing to pick, until a profile exists.
        assert!(pick(&db, &s, "de", None).unwrap().is_none());
        save(&db, &p("Deutsch", "kokoro-remote", "de")).unwrap();
        assert_eq!(pick(&db, &s, "de", None).unwrap().unwrap().name, "Deutsch");
    }

    #[test]
    fn starters_use_the_built_in_speaker_numbers_and_an_old_profile_is_not_doubled() {
        let db = Db::open(":memory:").unwrap();
        let (_d, mut s) = settings();
        save(&db, &VoiceProfile { voice: "af_heart".into(), ..p("Kokoro · Heart", "kokoro-remote", "en") }).unwrap();
        ensure_defaults(&db, &mut s, "kokoro-local").unwrap();
        let all = list(&db).unwrap();
        assert_eq!(all.len(), kokoro::STARTERS.len());
        assert!(all.iter().any(|p| p.voice == "45:zf_xiaobei" && p.engine == "kokoro-local"));
        assert_eq!(all.iter().filter(|p| kokoro::plain(&p.voice) == "af_heart").count(), 1);
    }

    #[test]
    fn custom_voices_keep_a_recipe_store_a_phone_readable_blend_and_forget_it_on_delete() {
        let db = Db::open(":memory:").unwrap();
        let (_d, mut s) = settings();
        let r = Recipe { parts: vec![("af_heart".into(), 2.0), ("af_bella".into(), 1.0)], pitch: 1.5, volume: 1.2 };
        let id = save_custom(&db, &mut s, &p("Warm", "kokoro-remote", "en"), &r).unwrap();
        assert_eq!(list(&db).unwrap()[0].voice, "af_heart(0.67)+af_bella(0.33)");
        let got = recipe(&s, id).unwrap();
        assert!((got.parts[0].1 - 2.0 / 3.0).abs() < 1e-9 && got.pitch == 1.5);
        // The built-in engine cannot blend, and says so; one voice is fine.
        assert!(save_custom(&db, &mut s, &p("Local", "kokoro-local", "en"), &r).unwrap_err().to_string().contains("one voice"));
        let one = Recipe { parts: vec![("af_bella".into(), 1.0)], ..r };
        let l = save_custom(&db, &mut s, &p("Local", "kokoro-local", "en"), &one).unwrap();
        assert_eq!(list(&db).unwrap().iter().find(|p| p.id == l).unwrap().voice, "2:af_bella");
        delete(&db, &mut s, id).unwrap();
        assert!(recipe(&s, id).is_none() && recipe(&s, l).is_some());
    }

    #[test]
    fn profiles_can_be_edited_deleted_and_must_be_named() {
        let db = Db::open(":memory:").unwrap();
        let (_d, mut s) = settings();
        let id = save(&db, &p("A", "kokoro-remote", "en")).unwrap();
        save(&db, &VoiceProfile { id, speed: 9.0, ..p("B", "kokoro-remote", "en") }).unwrap();
        let got = list(&db).unwrap();
        assert_eq!((got.len(), got[0].name.as_str(), got[0].speed), (1, "B", 4.0));
        assert!(save(&db, &p(" ", "kokoro-remote", "en")).is_err());
        delete(&db, &mut s, id).unwrap();
        assert!(list(&db).unwrap().is_empty());
    }
}
