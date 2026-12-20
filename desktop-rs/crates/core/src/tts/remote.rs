//! Kokoro-FastAPI over HTTP: the Kikiyomu server, or any server of the same shape that the user runs.
use super::auth::ServerAuth;
use super::{pcm_from_bytes, Engine, Pcm, SynthParams, TtsError};
use std::sync::Arc;
use std::time::Duration;

pub struct RemoteEngine {
    pub label: String,
    pub base_url: String,
    /// Where the token comes from. `None`: send no token (a plain Kokoro server).
    pub auth: Option<Arc<ServerAuth>>,
    pub parallel: usize,
    agent: ureq::Agent,
}

/// Kokoro's lang_code for a passage language ('b' for British voices).
pub fn lang_code(lang: &str, voice: &str) -> &'static str {
    match lang { "ja" => "j", "zh" => "z", "es" => "e", "fr" => "f", "hi" => "h", "it" => "i", "pt" => "p",
        _ => if voice.trim().to_lowercase().starts_with('b') { "b" } else { "a" } }
}

impl RemoteEngine {
    pub fn new(label: &str, base_url: &str, auth: Option<Arc<ServerAuth>>, parallel: usize) -> Self {
        let agent = ureq::AgentBuilder::new().timeout_connect(Duration::from_secs(15)).timeout(Duration::from_secs(110)).build();
        let base = base_url.trim().trim_end_matches('/');
        let base = base.strip_suffix("/v1").unwrap_or(base);
        Self { label: label.into(), base_url: base.into(), auth, parallel: parallel.clamp(1, 16), agent }
    }

    fn req(&self, method: &str, path: &str) -> ureq::Request {
        let r = self.agent.request(method, &format!("{}{}", self.base_url, path));
        match self.auth.as_ref().and_then(|a| a.token(&self.base_url)) { Some(t) => r.set("Authorization", &format!("Bearer {t}")), None => r }
    }

    /// (ok, latency in ms, error) for the status dot.
    pub fn health(&self) -> (bool, u128, Option<String>) {
        let t = std::time::Instant::now();
        match self.req("GET", "/v1/audio/voices").call() {
            Ok(_) => (true, t.elapsed().as_millis(), None),
            Err(ureq::Error::Status(c @ (401 | 403), _)) => (false, t.elapsed().as_millis(), Some(format!("Token rejected ({c})"))),
            Err(ureq::Error::Status(c, _)) => (false, t.elapsed().as_millis(), Some(format!("HTTP {c}"))),
            Err(e) => (false, 0, Some(e.to_string())),
        }
    }

    pub fn voices(&self) -> Result<Vec<String>, String> {
        let v: serde_json::Value = self.req("GET", "/v1/audio/voices").call().map_err(|e| e.to_string())?.into_json().map_err(|e| e.to_string())?;
        let list = v.get("voices").unwrap_or(&v).as_array().cloned().unwrap_or_default();
        Ok(list.iter().filter_map(|x| x.as_str().map(String::from).or_else(|| x.get("id").or(x.get("name")).and_then(|i| i.as_str()).map(String::from))).collect())
    }
}

impl Engine for RemoteEngine {
    fn name(&self) -> String { self.label.clone() }
    fn max_parallel(&self) -> usize { self.parallel }
    fn synth(&self, text: &str, voice: &str, p: &SynthParams) -> Result<Pcm, TtsError> {
        let body = serde_json::json!({ "model": "kokoro", "input": text, "voice": voice, "speed": p.speed, "stream": false,
            "lang_code": lang_code(&p.lang, voice), "response_format": "pcm" });
        let first = self.req("POST", "/v1/audio/speech").send_json(body.clone());
        // The server forgot our token: it was dropped, so the retry registers a new one.
        let result = match first {
            Err(ureq::Error::Status(c @ (401 | 403), r)) => {
                let text = r.into_string().unwrap_or_default();
                if self.auth.as_ref().is_some_and(|a| a.refused(c, &text)) { self.req("POST", "/v1/audio/speech").send_json(body) } else { return Err(TtsError::Fatal(format!("{} rejected the token (HTTP {c}). Check Settings.", self.label))) }
            }
            other => other,
        };
        match result {
            Ok(r) => {
                let mut b = vec![];
                std::io::Read::read_to_end(&mut r.into_reader(), &mut b).map_err(|e| TtsError::Retry(e.to_string()))?;
                pcm_from_bytes(&b, super::SAMPLE_RATE).map_err(|e| TtsError::Retry(e.to_string()))
            }
            Err(ureq::Error::Status(429, r)) => {
                let msg = r.into_json::<serde_json::Value>().ok().and_then(|v| v["error"].as_str().map(String::from)).unwrap_or_else(|| "Daily limit reached on the server.".into());
                Err(TtsError::Fatal(msg))
            }
            Err(ureq::Error::Status(c @ (401 | 403), _)) => Err(TtsError::Fatal(format!("{} rejected the token (HTTP {c}). Check Settings.", self.label))),
            Err(ureq::Error::Status(404, _)) => Err(TtsError::Fatal("The server does not offer this route (HTTP 404).".into())),
            Err(ureq::Error::Status(c, _)) => Err(TtsError::Retry(format!("Server error {c}"))),
            Err(e) => Err(TtsError::Retry(format!("{} is not reachable ({e})", self.label))),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::tts::testserver::serve;

    #[test]
    fn posts_to_the_speech_route_and_reads_pcm() {
        let (url, seen) = serve("200 OK", vec![1, 0, 2, 0, 3, 0]);
        let e = RemoteEngine::new("t", &format!("{url}/v1"), Some(Arc::new({ let a = ServerAuth::new(tempfile::tempdir().unwrap().keep()); a.set_manual("tok"); a })), 2);
        let pcm = e.synth("Hello there.", "af_heart", &SynthParams { lang: "en".into(), speed: 1.0 }).unwrap();
        assert_eq!(pcm.samples, [1, 2, 3]);
        let req = seen.join().unwrap();
        assert!(req.starts_with("POST /v1/audio/speech"), "{req}");
        assert!(req.to_lowercase().contains("authorization: bearer tok") && req.contains("\"voice\":\"af_heart\""));
    }

    #[test]
    fn daily_limit_and_bad_token_stop_the_job_but_a_server_error_retries() {
        let sp = SynthParams { lang: "en".into(), speed: 1.0 };
        let (u, _) = serve("429 Too Many Requests", br#"{"error":"Daily limit"}"#.to_vec());
        assert_eq!(RemoteEngine::new("t", &u, None, 1).synth("x", "v", &sp).unwrap_err(), TtsError::Fatal("Daily limit".into()));
        let (u, _) = serve("401 Unauthorized", vec![]);
        assert!(matches!(RemoteEngine::new("t", &u, None, 1).synth("x", "v", &sp), Err(TtsError::Fatal(_))));
        let (u, _) = serve("500 Internal Server Error", vec![]);
        assert!(matches!(RemoteEngine::new("t", &u, None, 1).synth("x", "v", &sp), Err(TtsError::Retry(_))));
    }

    #[test]
    fn language_codes() {
        assert_eq!((lang_code("ja", "jf_alpha"), lang_code("en", "bf_emma"), lang_code("en", "af_heart")), ("j", "b", "a"));
    }
}
