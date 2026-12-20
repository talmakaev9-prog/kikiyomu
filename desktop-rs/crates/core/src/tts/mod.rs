//! Text-to-speech: the engine interface, text splitting, and the shared request cap.
//! Engines: `remote` (Kikiyomu server and any Kokoro-FastAPI / OpenAI-style server) and `local` (built-in Kokoro).
pub mod audio;
pub mod kokoro;
pub mod tweak;
pub mod auth;
pub mod limiter;
pub mod profiles;
pub mod providers;
pub mod local;
pub mod piper;
pub mod ja;
pub mod vulkan;
pub mod remote;
pub mod scheduler;

use crate::Result;
use std::sync::{Condvar, Mutex};

pub const SAMPLE_RATE: u32 = 24000;

#[derive(Debug, Clone, Default)]
pub struct Pcm {
    pub samples: Vec<i16>,
    pub rate: u32,
}

#[derive(Debug, Clone)]
pub struct SynthParams {
    pub lang: String,
    pub speed: f32,
}

#[derive(Debug, thiserror::Error, Clone, PartialEq)]
pub enum TtsError {
    /// Retrying will not help until the user acts (bad token, daily limit): the job pauses.
    #[error("{0}")]
    Fatal(String),
    /// Network or server trouble: retried with back-off.
    #[error("{0}")]
    Retry(String),
}

pub trait Engine: Send + Sync {
    fn name(&self) -> String;
    fn max_chars(&self) -> usize { 400 }
    /// How many requests may run at once on this engine (a pool size, or the server's parallel limit).
    fn max_parallel(&self) -> usize { 1 }
    fn synth(&self, text: &str, voice: &str, p: &SynthParams) -> std::result::Result<Pcm, TtsError>;
}

/// A counting gate: at most `n` holders at once. One gate is shared by every book being generated,
/// so the engine (or server) never sees more than its limit however many books run.
pub struct Gate {
    state: Mutex<(usize, usize)>, // (in use, limit)
    cv: Condvar,
}

pub struct Permit<'a>(&'a Gate);

impl Gate {
    pub fn new(limit: usize) -> Self { Gate { state: Mutex::new((0, limit.max(1))), cv: Condvar::new() } }
    pub fn set_limit(&self, n: usize) { self.state.lock().unwrap().1 = n.max(1); self.cv.notify_all(); }
    pub fn acquire(&self) -> Permit<'_> {
        let mut s = self.state.lock().unwrap();
        while s.0 >= s.1 { s = self.cv.wait(s).unwrap(); }
        s.0 += 1;
        Permit(self)
    }
}

impl Drop for Permit<'_> {
    fn drop(&mut self) { self.0.state.lock().unwrap().0 -= 1; self.0.cv.notify_one(); }
}

#[derive(Debug, Clone, PartialEq)]
pub struct Chunk {
    pub text: String,
    /// The chunk ends a paragraph (longer pause).
    pub para_end: bool,
}

/// Splits chapter text into sentence-sized chunks of at most `max` characters, keeping paragraph ends.
pub fn split_text(text: &str, max: usize) -> Vec<Chunk> {
    let mut out: Vec<Chunk> = vec![];
    for para in text.split('\n').map(str::trim).filter(|p| !p.is_empty()) {
        let mut cur = String::new();
        let push = |cur: &mut String, out: &mut Vec<Chunk>| { if !cur.trim().is_empty() { out.push(Chunk { text: cur.trim().to_string(), para_end: false }); } cur.clear(); };
        let chars: Vec<char> = para.chars().collect();
        for (i, &c) in chars.iter().enumerate() {
            cur.push(c);
            let end = matches!(c, '.' | '!' | '?' | '。' | '！' | '？' | '…') && chars.get(i + 1).is_none_or(|n| n.is_whitespace() || matches!(n, '"' | '”' | '’' | '」'))
                || matches!(c, '。' | '！' | '？' | '।' | '॥' | '؟' | '۔');
            let len = cur.chars().count();
            if (end && len >= 20) || len >= max {
                // never cut a word when a space is available
                if len >= max && !end {
                    if let Some(sp) = cur.rfind(' ') { let rest = cur[sp + 1..].to_string(); cur.truncate(sp); push(&mut cur, &mut out); cur = rest; continue; }
                }
                push(&mut cur, &mut out);
            }
        }
        push(&mut cur, &mut out);
        if let Some(l) = out.last_mut() { l.para_end = true; }
    }
    out
}

pub fn silence(ms: u32, rate: u32) -> Vec<i16> { vec![0; (rate as u64 * ms as u64 / 1000) as usize] }

/// Raw little-endian s16 bytes of a WAV (skips headers); other bytes pass through as PCM.
pub fn strip_wav(b: &[u8]) -> &[u8] {
    if b.len() > 44 && &b[..4] == b"RIFF" {
        let mut pos = 12;
        while pos + 8 <= b.len() {
            let size = u32::from_le_bytes(b[pos + 4..pos + 8].try_into().unwrap()) as usize;
            if &b[pos..pos + 4] == b"data" { return &b[pos + 8..(pos + 8 + size).min(b.len())]; }
            pos += 8 + size + (size & 1);
        }
        return &b[44..];
    }
    b
}

pub fn pcm_from_bytes(b: &[u8], rate: u32) -> Result<Pcm> {
    let b = strip_wav(b);
    if b.is_empty() { return crate::err("Server returned no audio"); }
    Ok(Pcm { samples: b.as_chunks::<2>().0.iter().map(|c| i16::from_le_bytes([c[0], c[1]])).collect(), rate })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn scripts_without_spaces_after_the_full_stop_still_split() {
        let t = |s: &str| split_text(s, 400).into_iter().map(|c| c.text).collect::<Vec<_>>();
        assert_eq!(t("吾輩は猫である。名前はまだ無い。どこで生れたかとんと見当がつかぬ。何でも薄暗いじめじめした所で泣いていた事だけは記憶している。"), ["吾輩は猫である。名前はまだ無い。どこで生れたかとんと見当がつかぬ。", "何でも薄暗いじめじめした所で泣いていた事だけは記憶している。"]);
        assert_eq!(t("यह पहला वाक्य है और काफ़ी लंबा है।यह दूसरा वाक्य भी काफ़ी लंबा है।"), ["यह पहला वाक्य है और काफ़ी लंबा है।", "यह दूसरा वाक्य भी काफ़ी लंबा है।"]);
    }

    #[test]
    fn splits_sentences_and_marks_paragraph_ends() {
        let c = split_text("First sentence is here. Second one follows now.\nNew paragraph starts and ends.", 400);
        assert_eq!(c.iter().map(|c| c.text.as_str()).collect::<Vec<_>>(), ["First sentence is here.", "Second one follows now.", "New paragraph starts and ends."]);
        assert_eq!(c.iter().map(|c| c.para_end).collect::<Vec<_>>(), [false, true, true]);
    }

    #[test]
    fn long_text_is_cut_at_words_within_the_limit() {
        let c = split_text(&"word ".repeat(100), 50);
        assert!(c.iter().all(|c| c.text.chars().count() <= 50 && !c.text.starts_with(' ')));
        assert_eq!(c.iter().map(|c| c.text.split(' ').count()).sum::<usize>(), 100);
    }

    #[test]
    fn wav_header_is_stripped() {
        let mut w = b"RIFF\0\0\0\0WAVEfmt \x10\0\0\0".to_vec();
        w.extend([1, 0, 1, 0, 0x80, 0x5d, 0, 0, 0, 0xba, 0, 0, 2, 0, 16, 0]);
        w.extend(b"data\x04\0\0\0\x01\0\xff\xff");
        assert_eq!(pcm_from_bytes(&w, 24000).unwrap().samples, [1, -1]);
    }

    #[test]
    fn gate_never_lets_more_than_the_limit_through() {
        use std::sync::atomic::{AtomicUsize, Ordering::SeqCst};
        let (g, now, peak) = (Gate::new(2), AtomicUsize::new(0), AtomicUsize::new(0));
        std::thread::scope(|s| for _ in 0..8 { s.spawn(|| { let _p = g.acquire(); let n = now.fetch_add(1, SeqCst) + 1; peak.fetch_max(n, SeqCst); std::thread::sleep(std::time::Duration::from_millis(10)); now.fetch_sub(1, SeqCst); }); });
        assert_eq!(peak.load(SeqCst), 2);
    }
}

/// A one-shot HTTP server for tests.
#[cfg(test)]
pub(crate) mod testserver {
    use std::io::{Read, Write};

    /// One-shot HTTP server answering with `status` and `body`; returns its URL and the request it saw.
    pub fn serve(status: &str, body: Vec<u8>) -> (String, std::thread::JoinHandle<String>) {
    let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let url = format!("http://{}", l.local_addr().unwrap());
    let status = status.to_string();
    (url, std::thread::spawn(move || {
        let (mut s, _) = l.accept().unwrap();
        // Read the whole request (headers, then Content-Length bytes) before answering.
        let mut buf = vec![];
        let mut chunk = [0u8; 4096];
        loop {
            let n = s.read(&mut chunk).unwrap();
            buf.extend(&chunk[..n]);
            let text = String::from_utf8_lossy(&buf).to_lowercase();
            if let Some(h) = text.find("\r\n\r\n") {
                let len = text[..h].lines().find_map(|l| l.strip_prefix("content-length:")).and_then(|v| v.trim().parse::<usize>().ok()).unwrap_or(0);
                if buf.len() >= h + 4 + len { break; }
            }
            if n == 0 { break; }
        }
        let n = buf.len();
        s.write_all(format!("HTTP/1.1 {status}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n", body.len()).as_bytes()).unwrap();
        s.write_all(&body).unwrap();
        String::from_utf8_lossy(&buf[..n]).into_owned()
    }))
    }
}
