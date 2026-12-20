//! Voice providers the user can add besides Kokoro: OpenAI and anything that copies its `/v1/audio/speech`
//! (AllTalk, LocalAI, openedai-speech), ElevenLabs, and a Piper server. Settings live in the `tts_providers`
//! table; API keys are kept in a file in the app's config folder so they never end up in a backup.
use super::audio::to_pipeline_pcm;
use super::limiter::{parse_retry_after, RateLimiter};
use super::{Engine, Pcm, SynthParams, TtsError};
use crate::db::Db;
use crate::Result;
use serde::Serialize;
use serde_json::{json, Map, Value};
use std::path::PathBuf;
use std::time::Duration;

#[derive(Debug, Clone, Copy, PartialEq, Serialize)]
pub struct Kind {
    pub id: &'static str,
    pub title: &'static str,
    pub blurb: &'static str,
    pub needs_key: bool,
    /// (field name, label, example)
    pub fields: &'static [(&'static str, &'static str, &'static str)],
}

pub const KINDS: &[Kind] = &[
    Kind { id: "openai", title: "OpenAI or compatible", blurb: "OpenAI, or any server with /v1/audio/speech (LocalAI, openedai-speech).", needs_key: false,
        fields: &[("baseUrl", "Server address", "https://api.openai.com"), ("model", "Model", "gpt-4o-mini-tts"), ("voices", "Voices, separated by commas", "alloy, nova")] },
    Kind { id: "alltalk", title: "AllTalk (your server)", blurb: "AllTalk through its OpenAI-style route.", needs_key: false,
        fields: &[("baseUrl", "Server address", "http://192.168.1.10:7851"), ("voices", "Voices, separated by commas", "")] },
    Kind { id: "elevenlabs", title: "ElevenLabs", blurb: "Expressive voices in any language. Paid per character.", needs_key: true,
        fields: &[("model", "Model", "eleven_multilingual_v2")] },
    Kind { id: "piper", title: "Piper (your server)", blurb: "Fast local voices from a Piper HTTP server.", needs_key: false,
        fields: &[("baseUrl", "Server address", "http://192.168.1.10:5000")] },
];

#[derive(Debug, Clone, Serialize)]
pub struct ProviderConfig {
    pub id: i64,
    pub kind: String,
    pub name: String,
    pub fields: Map<String, Value>,
}

impl ProviderConfig {
    /// The id voice profiles use for this provider, e.g. `openai#3`.
    pub fn engine_id(&self) -> String { format!("{}#{}", self.kind, self.id) }
    fn text(&self, key: &str, default: &str) -> String {
        self.fields.get(key).and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty()).unwrap_or(default).to_string()
    }
    fn number(&self, key: &str, default: usize) -> usize {
        self.fields.get(key).and_then(|v| v.as_u64().or_else(|| v.as_str().and_then(|s| s.trim().parse().ok()))).map_or(default, |n| n as usize)
    }
}

pub fn list(db: &Db) -> Result<Vec<ProviderConfig>> {
    let mut st = db.conn.prepare("SELECT id,kind,name,config FROM tts_providers ORDER BY id")?;
    let rows = st.query_map([], |r| Ok(ProviderConfig { id: r.get(0)?, kind: r.get(1)?, name: r.get(2)?, fields: serde_json::from_str(&r.get::<_, String>(3)?).unwrap_or_default() }))?.collect::<std::result::Result<Vec<_>, _>>()?;
    Ok(rows)
}

pub fn add(db: &Db, kind: &str, name: &str, fields: &Map<String, Value>) -> Result<i64> {
    if !KINDS.iter().any(|k| k.id == kind) { return crate::err(format!("Unknown provider type: {kind}")); }
    db.conn.execute("INSERT INTO tts_providers(kind,name,config,created_at) VALUES(?,?,?,?)", rusqlite::params![kind, name, Value::Object(fields.clone()).to_string(), crate::library::now_ms()])?;
    Ok(db.conn.last_insert_rowid())
}

pub fn remove(db: &Db, id: i64) -> Result<()> {
    db.conn.execute("DELETE FROM tts_providers WHERE id=?", [id])?;
    Ok(())
}

/// API keys, one JSON file: `{ "<provider id>": "key" }`.
pub struct KeyStore(pub PathBuf);

impl KeyStore {
    fn read(&self) -> Map<String, Value> { std::fs::read(&self.0).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or_default() }
    pub fn get(&self, provider: i64) -> Option<String> { self.read().get(&provider.to_string()).and_then(Value::as_str).map(String::from).filter(|k| !k.is_empty()) }
    pub fn set(&self, provider: i64, key: &str) -> Result<()> {
        let mut m = self.read();
        if key.trim().is_empty() { m.remove(&provider.to_string()); } else { m.insert(provider.to_string(), key.trim().into()); }
        if let Some(d) = self.0.parent() { std::fs::create_dir_all(d)?; }
        std::fs::write(&self.0, Value::Object(m).to_string())?;
        Ok(())
    }
}

pub struct HttpEngine {
    cfg: ProviderConfig,
    key: Option<String>,
    agent: ureq::Agent,
    limiter: RateLimiter,
}

impl HttpEngine {
    pub fn new(cfg: ProviderConfig, key: Option<String>) -> Self {
        let rpm = cfg.number("rpm", 0);
        let agent = ureq::AgentBuilder::new().timeout_connect(Duration::from_secs(15)).timeout(Duration::from_secs(110)).build();
        HttpEngine { cfg, key, agent, limiter: RateLimiter::per_minute(rpm) }
    }

    fn base(&self) -> String {
        let default = match self.cfg.kind.as_str() { "elevenlabs" => "https://api.elevenlabs.io", "piper" => "http://127.0.0.1:5000", "alltalk" => "http://127.0.0.1:7851", _ => "https://api.openai.com" };
        let b = self.cfg.text("baseUrl", default);
        let b = b.trim_end_matches('/');
        b.strip_suffix("/v1").unwrap_or(b).to_string()
    }

    fn is_openai(&self) -> bool { self.cfg.kind == "openai" && self.base().contains("api.openai.com") }

    /// Voice ids for the voice picker.
    pub fn voices(&self) -> std::result::Result<Vec<String>, String> {
        let typed: Vec<String> = self.cfg.text("voices", "").split(',').map(|s| s.trim().to_string()).filter(|s| !s.is_empty()).collect();
        if !typed.is_empty() { return Ok(typed); }
        let get = |path: &str, key: bool| -> std::result::Result<Value, String> {
            let mut r = self.agent.get(&format!("{}{path}", self.base()));
            if let (true, Some(k)) = (key, &self.key) { r = if self.cfg.kind == "elevenlabs" { r.set("xi-api-key", k) } else { r.set("Authorization", &format!("Bearer {k}")) }; }
            r.call().map_err(|e| e.to_string())?.into_json().map_err(|e| e.to_string())
        };
        let ids = |v: &Value| -> Vec<String> {
            v.get("voices").unwrap_or(v).as_array().map(|a| a.iter().filter_map(|x| x.as_str().map(String::from).or_else(|| ["voice_id", "id", "key", "name"].iter().find_map(|k| x.get(*k).and_then(Value::as_str).map(String::from)))).collect()).unwrap_or_default()
        };
        match self.cfg.kind.as_str() {
            "elevenlabs" => Ok(ids(&get("/v1/voices", true)?)),
            "piper" => Ok(ids(&get("/voices", false).unwrap_or(Value::Null))).map(|v| if v.is_empty() { vec![String::new()] } else { v }),
            _ if self.is_openai() => Ok(["alloy", "ash", "ballad", "coral", "echo", "fable", "nova", "onyx", "sage", "shimmer", "verse"].map(String::from).to_vec()),
            _ => ["/v1/audio/voices", "/v1/voices", "/api/voices"].iter().find_map(|p| get(p, true).ok().map(|v| ids(&v)).filter(|v| !v.is_empty())).ok_or_else(|| "The server did not list its voices. Type them in the provider settings.".into()),
        }
    }

    fn send(&self, req: ureq::Request, body: Option<Value>, text_body: Option<&str>) -> std::result::Result<(Vec<u8>, Option<String>), TtsError> {
        self.limiter.acquire();
        let res = match (body, text_body) {
            (Some(j), _) => req.send_json(j),
            (None, Some(t)) => req.set("Content-Type", "text/plain; charset=utf-8").send_string(t),
            (None, None) => req.call(),
        };
        match res {
            Ok(r) => {
                let ct = r.header("content-type").map(String::from);
                let mut b = vec![];
                std::io::Read::read_to_end(&mut r.into_reader(), &mut b).map_err(|e| TtsError::Retry(e.to_string()))?;
                Ok((b, ct))
            }
            Err(ureq::Error::Status(code, r)) => {
                let retry = parse_retry_after(r.header("retry-after"));
                let text = r.into_string().unwrap_or_default();
                Err(self.classify(code, &text, retry))
            }
            Err(e) => Err(TtsError::Retry(format!("{} is not reachable ({e})", self.cfg.name))),
        }
    }

    /// Out of credit, a refused key or a bad request stop the job; "too many requests" waits and retries.
    fn classify(&self, code: u16, body: &str, retry: Option<Duration>) -> TtsError {
        let (who, low) = (&self.cfg.name, body.to_lowercase());
        let short: String = body.chars().take(160).collect();
        let quota = ["quota", "credit", "insufficient", "billing", "payment", "exceeded your"].iter().any(|w| low.contains(w)) && !low.contains("concurrent");
        match code {
            402 => TtsError::Fatal(format!("{who}: out of credit or quota ({short})")),
            401 | 403 | 429 if quota => TtsError::Fatal(format!("{who}: out of credit or quota ({short})")),
            401 | 403 => TtsError::Fatal(format!("{who} rejected the API key. Check it in the Voices tab.")),
            429 => { let wait = retry.unwrap_or(Duration::from_secs(20)); self.limiter.backoff(wait); TtsError::Retry(format!("{who}: too many requests; waiting {} s", wait.as_secs())) }
            400 | 404 | 413 | 415 | 422 => TtsError::Fatal(format!("{who} refused the request (HTTP {code}): {short}")),
            _ => TtsError::Retry(format!("{who}: HTTP {code}")),
        }
    }
}

impl Engine for HttpEngine {
    fn name(&self) -> String { self.cfg.name.clone() }
    fn max_parallel(&self) -> usize { self.cfg.number("parallel", 2).clamp(1, 16) }
    fn max_chars(&self) -> usize { match self.cfg.kind.as_str() { "elevenlabs" => 2500, "piper" => 2000, _ => 3000 } }

    fn synth(&self, text: &str, voice: &str, p: &SynthParams) -> std::result::Result<Pcm, TtsError> {
        let base = self.base();
        let key_header = |r: ureq::Request| match &self.key { Some(k) if self.cfg.kind == "elevenlabs" => r.set("xi-api-key", k), Some(k) => r.set("Authorization", &format!("Bearer {k}")), None => r };
        let need_key = self.cfg.kind == "elevenlabs" || self.is_openai();
        if need_key && self.key.is_none() { return Err(TtsError::Fatal(format!("No API key for {}. Add it in the Voices tab.", self.cfg.name))); }
        let (bytes, raw_rate) = match self.cfg.kind.as_str() {
            "elevenlabs" => {
                let r = key_header(self.agent.post(&format!("{base}/v1/text-to-speech/{voice}")).query("output_format", "pcm_24000").set("Accept", "audio/*"));
                let mut body = json!({ "text": text, "model_id": self.cfg.text("model", "eleven_multilingual_v2") });
                if p.speed != 1.0 { body["voice_settings"] = json!({ "speed": p.speed.clamp(0.7, 1.2) }); }
                (self.send(r, Some(body), None)?.0, Some(24000))
            }
            "piper" => {
                let r = self.agent.post(&format!("{base}/"));
                let mut body = json!({ "text": text });
                if !voice.is_empty() { body["voice"] = voice.into(); }
                if p.speed != 1.0 { body["length_scale"] = (1.0 / p.speed.clamp(0.5, 2.0)).into(); }
                (self.send(r, Some(body), None)?.0, None)
            }
            _ => {
                // OpenAI's "pcm" is raw 24 kHz; other servers use their own rate for it, so they send WAV.
                let format = if self.is_openai() { "pcm" } else { "wav" };
                let r = key_header(self.agent.post(&format!("{base}/v1/audio/speech")));
                let mut body = json!({ "model": self.cfg.text("model", if self.is_openai() { "gpt-4o-mini-tts" } else { "tts-1" }), "input": text, "voice": voice, "response_format": format });
                if p.speed != 1.0 { body["speed"] = p.speed.clamp(0.25, 4.0).into(); }
                (self.send(r, Some(body), None)?.0, (format == "pcm").then_some(24000))
            }
        };
        to_pipeline_pcm(&bytes, raw_rate).map_err(|e| TtsError::Retry(e.to_string()))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::tts::testserver::serve;

    fn cfg(kind: &str, url: &str) -> ProviderConfig {
        ProviderConfig { id: 1, kind: kind.into(), name: "P".into(), fields: serde_json::from_value(json!({ "baseUrl": url, "voices": "a, b" })).unwrap() }
    }
    const SP: SynthParams = SynthParams { lang: String::new(), speed: 1.0 };

    #[test]
    fn provider_settings_are_stored_and_keys_stay_out_of_the_database() {
        let d = tempfile::tempdir().unwrap();
        let db = Db::open(":memory:").unwrap();
        let id = add(&db, "openai", "My server", &serde_json::from_value(json!({ "baseUrl": "http://x" })).unwrap()).unwrap();
        assert!(add(&db, "nope", "x", &Map::new()).is_err());
        let got = list(&db).unwrap();
        assert_eq!((got[0].engine_id(), got[0].name.as_str()), (format!("openai#{id}"), "My server"));
        let keys = KeyStore(d.path().join("keys.json"));
        keys.set(id, " secret ").unwrap();
        assert_eq!(keys.get(id).as_deref(), Some("secret"));
        assert!(!db.conn.query_row("SELECT config FROM tts_providers", [], |r| r.get::<_, String>(0)).unwrap().contains("secret"));
        keys.set(id, "").unwrap();
        assert_eq!(keys.get(id), None);
        remove(&db, id).unwrap();
        assert!(list(&db).unwrap().is_empty());
    }

    #[test]
    fn openai_style_server_sends_wav_at_its_own_rate() {
        let wav = crate::tts::audio::tests::wav(12000, 1, &[7; 6000]);
        let (url, seen) = serve("200 OK", wav);
        let e = HttpEngine::new(cfg("openai", &format!("{url}/v1")), None);
        let pcm = e.synth("Hello", "a", &SP).unwrap();
        assert_eq!(pcm.samples.len(), 12000); // half a second at 12 kHz is a second at 24 kHz
        let req = seen.join().unwrap();
        assert!(req.starts_with("POST /v1/audio/speech") && req.contains("\"response_format\":\"wav\""), "{req}");
        assert_eq!(e.voices().unwrap(), ["a", "b"]);
    }

    #[test]
    fn elevenlabs_needs_a_key_and_asks_for_24k_pcm() {
        assert!(matches!(HttpEngine::new(cfg("elevenlabs", "http://127.0.0.1:1"), None).synth("x", "v", &SP), Err(TtsError::Fatal(m)) if m.contains("No API key")));
        let (url, seen) = serve("200 OK", vec![1, 0, 2, 0]);
        let pcm = HttpEngine::new(cfg("elevenlabs", &url), Some("k".into())).synth("x", "voice1", &SP).unwrap();
        assert_eq!(pcm.samples, [1, 2]);
        let req = seen.join().unwrap().to_lowercase();
        assert!(req.contains("post /v1/text-to-speech/voice1?output_format=pcm_24000") && req.contains("xi-api-key: k"), "{req}");
    }

    #[test]
    fn errors_are_sorted_into_stop_and_retry() {
        let e = HttpEngine::new(cfg("openai", "http://x"), None);
        assert!(matches!(e.classify(402, "", None), TtsError::Fatal(_)));
        assert!(matches!(e.classify(429, "You exceeded your quota", None), TtsError::Fatal(m) if m.contains("credit")));
        assert!(matches!(e.classify(401, "bad key", None), TtsError::Fatal(m) if m.contains("API key")));
        assert!(matches!(e.classify(429, "slow down", Some(Duration::from_millis(1))), TtsError::Retry(_)));
        assert!(matches!(e.classify(503, "", None), TtsError::Retry(_)));
    }
}
