//! A polite web client: a clear User-Agent, a minimum delay between requests to one site, `Retry-After` honoured with
//! growing back-off, and pages kept on disk so a dropped connection resumes where it stopped.
use crate::{err, Result};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::io::Read;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Mutex;
use std::time::{Duration, Instant};

const USER_AGENT: &str = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) Kikiyomu/0.1 (personal offline reader; one story at a time)";
const CHALLENGE: &[&str] = &["cf-chl", "challenge-platform", "Just a moment...", "cf_chl_opt"];

pub struct PoliteHttp {
    agent: ureq::Agent,
    cache: PathBuf,
    last: Mutex<HashMap<String, Instant>>,
    strikes: Mutex<HashMap<String, u32>>,
    pub cancelled: AtomicBool,
    /// Called with a message while waiting for a site, and with "" when the wait is over.
    pub on_wait: Box<dyn Fn(&str) + Send + Sync>,
}

/// How long to wait after a "too many requests" answer: the site's own number (or 30 s), times the number of
/// times in a row it has said so, never more than 15 minutes.
pub fn backoff(retry_after: Option<u64>, strikes: u32) -> Duration {
    Duration::from_secs(retry_after.unwrap_or(30).saturating_mul(strikes as u64).min(900))
}

impl PoliteHttp {
    pub fn new(cache: impl Into<PathBuf>) -> Self {
        let agent = ureq::AgentBuilder::new().user_agent(USER_AGENT).timeout_connect(Duration::from_secs(20)).timeout(Duration::from_secs(60)).redirects(6).build();
        PoliteHttp { agent, cache: cache.into(), last: Mutex::new(HashMap::new()), strikes: Mutex::new(HashMap::new()), cancelled: AtomicBool::new(false), on_wait: Box::new(|_| {}) }
    }

    fn cache_file(&self, url: &str) -> PathBuf { self.cache.join(format!("{}.html", hex::encode(&Sha256::digest(url.as_bytes())[..12]))) }

    pub fn forget(&self, urls: &[String]) { for u in urls { let _ = std::fs::remove_file(self.cache_file(u)); } }

    fn sleep(&self, d: Duration) -> Result<()> {
        let end = Instant::now() + d;
        while Instant::now() < end {
            if self.cancelled.load(Ordering::SeqCst) { return err("Cancelled."); }
            std::thread::sleep(Duration::from_millis(200).min(end - Instant::now()));
        }
        Ok(())
    }

    /// GET a page as text. `cached`: reuse a copy kept from an earlier request (for downloads, not for update checks).
    pub fn get(&self, url: &str, min_delay: Duration, cached: bool, headers: &[(&str, &str)]) -> Result<String> {
        let file = self.cache_file(url);
        if cached { if let Ok(t) = std::fs::read_to_string(&file) { return Ok(t); } }
        let host = url.split('/').nth(2).unwrap_or("").to_string();
        for attempt in 1..=5u32 {
            if self.cancelled.load(Ordering::SeqCst) { return err("Cancelled."); }
            let wait = self.last.lock().unwrap().get(&host).map(|t| min_delay.saturating_sub(t.elapsed())).unwrap_or_default();
            self.sleep(wait)?;
            let mut req = self.agent.get(url).set("Accept-Language", "en,ja;q=0.8,zh;q=0.6,ru;q=0.5");
            for (k, v) in headers { req = req.set(k, v); }
            let res = req.call();
            self.last.lock().unwrap().insert(host.clone(), Instant::now());
            let (code, retry_after, body) = match res {
                Ok(r) => (r.status(), None, read_text(r)),
                Err(ureq::Error::Status(c, r)) => { let ra = r.header("retry-after").and_then(|v| v.trim().parse().ok()); (c, ra, read_text(r)) }
                Err(e) => {
                    if attempt == 5 { return err(format!("Network error: {e}")); }
                    self.sleep(Duration::from_secs(5 * attempt as u64))?;
                    continue;
                }
            };
            let challenge = CHALLENGE.iter().any(|c| body.contains(c));
            if challenge && matches!(code, 403 | 429 | 503) { return err("This site wants a browser check that this app cannot pass. Open the link in your browser once, then try again later."); }
            if matches!(code, 429 | 503) {
                let strikes = { let mut s = self.strikes.lock().unwrap(); *s.entry(host.clone()).or_insert(0) += 1; s[&host] };
                if attempt == 5 { return err("The site is limiting requests. Try again later."); }
                let wait = backoff(retry_after, strikes);
                (self.on_wait)(&format!("Waiting for {host} ({} s)", wait.as_secs()));
                let slept = self.sleep(wait);
                (self.on_wait)("");
                slept?;
                continue;
            }
            if code >= 500 {
                if attempt == 5 { return err(format!("Server error {code} from {host}")); }
                self.sleep(Duration::from_secs(10 * attempt as u64))?;
                continue;
            }
            if code == 404 { return err(format!("Not found (404): {url}")); }
            if code >= 400 { return err(format!("HTTP {code} from {host}")); }
            self.strikes.lock().unwrap().remove(&host);
            if cached { let _ = std::fs::create_dir_all(&self.cache); let _ = std::fs::write(&file, &body); }
            return Ok(body);
        }
        err("The site did not answer.")
    }
}

fn read_text(r: ureq::Response) -> String {
    let latin = r.header("content-type").map(str::to_lowercase).is_some_and(|c| c.contains("iso-8859-1") || c.contains("latin1") || c.contains("windows-1252"));
    let mut b = vec![];
    let _ = std::io::Read::read_to_end(&mut r.into_reader().take(40 << 20), &mut b);
    if latin { b.iter().map(|&c| c as char).collect() } else { String::from_utf8_lossy(&b).into_owned() }
}


#[cfg(test)]
mod tests {
    use super::*;
    use crate::tts::testserver::serve;

    #[test]
    fn waits_grow_with_repeats_and_stop_at_fifteen_minutes() {
        assert_eq!(backoff(None, 1), Duration::from_secs(30));
        assert_eq!(backoff(Some(10), 3), Duration::from_secs(30));
        assert_eq!(backoff(Some(600), 5), Duration::from_secs(900));
    }

    #[test]
    fn pages_are_fetched_kept_on_disk_and_errors_are_plain() {
        let d = tempfile::tempdir().unwrap();
        let h = PoliteHttp::new(d.path());
        let (url, seen) = serve("200 OK", "<p>héllo</p>".as_bytes().to_vec());
        assert_eq!(h.get(&format!("{url}/a"), Duration::ZERO, true, &[("Cookie", "over18=yes")]).unwrap(), "<p>héllo</p>");
        let req = seen.join().unwrap().to_lowercase();
        assert!(req.contains("kikiyomu") && req.contains("cookie: over18=yes"), "{req}");
        // The second time no server is needed.
        assert_eq!(h.get(&format!("{url}/a"), Duration::ZERO, true, &[]).unwrap(), "<p>héllo</p>");
        h.forget(&[format!("{url}/a")]);
        let (url2, _) = serve("404 Not Found", vec![]);
        assert!(h.get(&format!("{url2}/x"), Duration::ZERO, false, &[]).unwrap_err().to_string().contains("404"));
        let (url3, _) = serve("403 Forbidden", b"Just a moment...".to_vec());
        assert!(h.get(&format!("{url3}/x"), Duration::ZERO, false, &[]).unwrap_err().to_string().contains("browser check"));
    }
}
