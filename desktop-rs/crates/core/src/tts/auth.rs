//! The device token for the Kikiyomu server. A token typed in Settings is used as it is. Otherwise the app asks the
//! server for its own token the first time it needs one (`POST /api/v1/register`) and keeps it in a file.
use std::path::PathBuf;
use std::sync::Mutex;
use std::time::{Duration, Instant};

pub struct ServerAuth {
    dir: PathBuf,
    failed_at: Mutex<Option<Instant>>,
}

impl ServerAuth {
    pub fn new(dir: impl Into<PathBuf>) -> Self { ServerAuth { dir: dir.into(), failed_at: Mutex::new(None) } }

    fn token_file(&self) -> PathBuf { self.dir.join("server-token") }
    fn auto_file(&self) -> PathBuf { self.dir.join("server-token-auto") }

    pub fn stored(&self) -> Option<String> {
        std::fs::read_to_string(self.token_file()).ok().map(|t| t.trim().to_string()).filter(|t| !t.is_empty())
    }

    /// True when the token in use was made by the app itself (the server limits those).
    pub fn is_auto(&self) -> bool { self.auto_file().exists() }

    /// A token the user typed. It is theirs, and `refused` still drops it if the server says it is unknown.
    pub fn set_manual(&self, token: &str) {
        let _ = std::fs::create_dir_all(&self.dir);
        let _ = std::fs::write(self.token_file(), token.trim());
        let _ = std::fs::remove_file(self.auto_file());
        *self.failed_at.lock().unwrap() = None;
    }

    /// Forget any token; the next request registers a new one.
    pub fn clear(&self) {
        let _ = std::fs::remove_file(self.token_file());
        let _ = std::fs::remove_file(self.auto_file());
        *self.failed_at.lock().unwrap() = None;
    }

    /// The token to send, registering first when there is none. A plain Kokoro server (or no network)
    /// is not asked again for five minutes.
    pub fn token(&self, server_url: &str) -> Option<String> {
        if let Some(t) = self.stored() { return Some(t); }
        if self.failed_at.lock().unwrap().is_some_and(|f| f.elapsed() < Duration::from_secs(300)) { return None; }
        let got = self.register(server_url.trim_end_matches('/'));
        *self.failed_at.lock().unwrap() = got.is_none().then(Instant::now);
        got
    }

    fn register(&self, base: &str) -> Option<String> {
        let agent = ureq::AgentBuilder::new().timeout_connect(Duration::from_secs(15)).timeout(Duration::from_secs(20)).build();
        let r = agent.post(&format!("{base}/api/v1/register")).send_json(serde_json::json!({ "name": format!("Kikiyomu {}", std::env::consts::OS), "app": "bookheaven" })).ok()?;
        let tok = r.into_json::<serde_json::Value>().ok()?["token"].as_str().map(String::from).filter(|t| !t.is_empty())?;
        let _ = std::fs::create_dir_all(&self.dir);
        std::fs::write(self.token_file(), &tok).ok()?;
        std::fs::write(self.auto_file(), "1").ok()?;
        Some(tok)
    }

    /// The server answered 401 or 403. The token is dropped only when Kikiyomu Server itself says it does not know it:
    /// a login page or proxy on a new network also answers 401, and that must not cost the token.
    /// Returns true when the token was dropped (the next request registers a new one).
    pub fn refused(&self, code: u16, body: &str) -> bool {
        let ours = code == 401 && body.contains("Missing or unknown device token");
        if ours { self.clear(); }
        ours
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::tts::testserver::serve;

    #[test]
    fn registers_once_keeps_the_token_and_marks_it_as_automatic() {
        let d = tempfile::tempdir().unwrap();
        let a = ServerAuth::new(d.path());
        let (url, seen) = serve("201 Created", br#"{"token":"abc123"}"#.to_vec());
        assert_eq!(a.token(&url).as_deref(), Some("abc123"));
        assert!(a.is_auto() && seen.join().unwrap().starts_with("POST /api/v1/register"));
        // Second call needs no server at all.
        assert_eq!(a.token("http://127.0.0.1:1").as_deref(), Some("abc123"));
    }

    #[test]
    fn a_plain_server_is_not_asked_again_for_a_while() {
        let d = tempfile::tempdir().unwrap();
        let a = ServerAuth::new(d.path());
        let (url, _) = serve("404 Not Found", vec![]);
        assert_eq!(a.token(&url), None);
        assert_eq!(a.token(&url), None); // the one-shot server is gone: this would hang or fail if it asked again
        assert!(a.stored().is_none());
    }

    #[test]
    fn only_the_servers_own_verdict_drops_the_token() {
        let d = tempfile::tempdir().unwrap();
        let a = ServerAuth::new(d.path());
        a.set_manual("typed");
        assert!(!a.is_auto());
        assert!(!a.refused(401, "<html>Please sign in to the hotel wifi</html>"));
        assert!(!a.refused(403, "Missing or unknown device token"));
        assert_eq!(a.stored().as_deref(), Some("typed"));
        assert!(a.refused(401, r#"{"error":"Missing or unknown device token"}"#));
        assert_eq!(a.stored(), None);
    }
}
