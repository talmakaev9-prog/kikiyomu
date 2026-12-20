//! Generates audiobooks: several books at once, all sharing one engine pool (the `Gate`).
//! A book's jobs never overlap, chunks of a chapter run in parallel, each chapter is encoded to AAC
//! as soon as it is spoken, and `finalize` stitches the parts into the library's M4B with `timing.json`.
use super::{silence, split_text, Engine, Gate, Pcm, SynthParams, TtsError, SAMPLE_RATE};
use crate::db::Db;
use crate::m4b::{self, AacChapter, M4bInfo};
use crate::paths::{atomic_write, safe_name, LibraryPaths};
use crate::{err, Result};
use serde_json::json;
use std::collections::{HashSet, VecDeque};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering::SeqCst};
use std::sync::{Arc, Condvar, Mutex};

#[derive(Debug, Clone)]
pub struct ChapterText {
    pub title: String,
    pub text: String,
}

#[derive(Debug, Clone)]
pub struct JobSpec {
    pub book_id: i64,
    pub title: String,
    pub author: String,
    pub chapters: Vec<ChapterText>,
    pub voice: String,
    pub lang: String,
    pub speed: f32,
}

#[derive(Debug, Clone)]
pub struct Config {
    pub books_at_once: usize,
    pub sentence_ms: u32,
    pub paragraph_ms: u32,
    pub chapter_ms: u32,
    pub bitrate: u32,
    pub attempts: u32,
    pub retry_delay_ms: u64,
}

impl Default for Config {
    fn default() -> Self { Config { books_at_once: 2, sentence_ms: 250, paragraph_ms: 600, chapter_ms: 1500, bitrate: 64000, attempts: 3, retry_delay_ms: 1500 } }
}

/// PCM in, ADTS AAC file out; returns the duration in ms.
pub trait Encoder: Send + Sync {
    fn encode(&self, pcm: &[i16], rate: u32, out: &Path, bitrate: u32) -> Result<u64>;
}

/// AAC through the ffmpeg that ships next to the program (or `KIKIYOMU_FFMPEG`, or PATH).
pub struct Ffmpeg(pub PathBuf);

impl Ffmpeg {
    pub fn locate() -> Ffmpeg {
        if let Ok(p) = std::env::var("KIKIYOMU_FFMPEG") { return Ffmpeg(p.into()); }
        let exe = if cfg!(windows) { "ffmpeg.exe" } else { "ffmpeg" };
        let beside = std::env::current_exe().ok().and_then(|e| e.parent().map(|d| d.join(exe)));
        // Next to the program, then the folder the setup screen downloads into, then PATH.
        let found = [beside, Some(crate::setup::user_bin_dir().join(exe))].into_iter().flatten().find(|p| p.exists());
        Ffmpeg(found.unwrap_or_else(|| exe.into()))
    }
}

impl Encoder for Ffmpeg {
    fn encode(&self, pcm: &[i16], rate: u32, out: &Path, bitrate: u32) -> Result<u64> {
        if let Some(d) = out.parent() { std::fs::create_dir_all(d)?; }
        let raw = out.with_extension("pcm");
        std::fs::write(&raw, pcm.iter().flat_map(|s| s.to_le_bytes()).collect::<Vec<u8>>())?;
        let r = crate::proc::command(&self.0)
            .args(["-hide_banner", "-loglevel", "error", "-y", "-f", "s16le", "-ar", &rate.to_string(), "-ac", "1", "-i"]).arg(&raw)
            .args(["-c:a", "aac", "-b:a", &bitrate.to_string(), "-f", "adts"]).arg(out).output();
        let _ = std::fs::remove_file(&raw);
        let r = r.map_err(|e| crate::Error::Msg(format!("ffmpeg was not found ({e}). Put it next to the Kikiyomu program, or on PATH.")))?;
        if !r.status.success() { return err(format!("ffmpeg failed: {}", String::from_utf8_lossy(&r.stderr))); }
        let frames = m4b::count_adts_frames(&std::fs::read(out)?);
        Ok(frames as u64 * 1024 * 1000 / rate as u64)
    }
}

#[derive(Debug, Clone)]
pub struct Part {
    pub title: String,
    pub aac: PathBuf,
    pub duration_ms: u64,
    /// Timing entries of this chapter, times relative to the chapter start: {s,e,t,k}.
    pub timing: Vec<serde_json::Value>,
}

#[derive(Debug)]
pub enum Outcome {
    Done(Vec<Part>),
    /// Stopped for a reason the user must fix (token, daily limit) or by cancel; parts so far are kept.
    Paused(String),
    Failed(String),
}

/// What a running job reports besides chunk counts: enough to work out speed and time left.
#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct Stats {
    /// Characters of the book that are done, including chapters kept from an earlier run, and all characters in the book.
    pub chars_done: usize,
    pub total_chars: usize,
    /// Work done in this run only: the speed is measured on this, not on what was already finished.
    pub fresh_chars: usize,
    pub fresh_ms: u64,
    pub chapter: usize,
    pub chapters: usize,
}

#[derive(Debug, Clone)]
pub enum Event {
    Started { book_id: i64 },
    Chunks { book_id: i64, done: usize, total: usize, stats: Stats },
    ChapterEncoded { book_id: i64, chapter: usize },
    Finished { book_id: i64 },
}

pub struct Scheduler {
    pub engine: Arc<dyn Engine>,
    pub gate: Arc<Gate>,
    pub encoder: Arc<dyn Encoder>,
    pub cfg: Config,
    pub cancel: AtomicBool,
}

struct Queue {
    jobs: VecDeque<(usize, JobSpec)>,
    active: HashSet<i64>,
}

impl Scheduler {
    pub fn new(engine: Arc<dyn Engine>, gate: Arc<Gate>, encoder: Arc<dyn Encoder>, cfg: Config) -> Self {
        Scheduler { engine, gate, encoder, cfg, cancel: AtomicBool::new(false) }
    }

    /// Runs every job; returns outcomes in the order the jobs were given.
    pub fn run(&self, paths: &LibraryPaths, jobs: Vec<JobSpec>, on_event: &(dyn Fn(Event) + Sync)) -> Vec<(i64, Outcome)> {
        let n = jobs.len();
        let q = (Mutex::new(Queue { jobs: jobs.into_iter().enumerate().collect(), active: HashSet::new() }), Condvar::new());
        let results: Mutex<Vec<Option<(i64, Outcome)>>> = Mutex::new((0..n).map(|_| None).collect());
        std::thread::scope(|s| {
            for _ in 0..self.cfg.books_at_once.clamp(1, n.max(1)) {
                s.spawn(|| loop {
                    // Claim the first job whose book is idle, before doing anything else, so two workers never take one book.
                    let (idx, job) = {
                        let mut g = q.0.lock().unwrap();
                        loop {
                            if g.jobs.is_empty() { return; }
                            if let Some(pos) = g.jobs.iter().position(|(_, j)| !g.active.contains(&j.book_id)) {
                                let (i, j) = g.jobs.remove(pos).unwrap();
                                g.active.insert(j.book_id);
                                break (i, j);
                            }
                            g = q.1.wait(g).unwrap();
                        }
                    };
                    on_event(Event::Started { book_id: job.book_id });
                    let out = self.run_job(paths, &job, on_event);
                    on_event(Event::Finished { book_id: job.book_id });
                    results.lock().unwrap()[idx] = Some((job.book_id, out));
                    q.0.lock().unwrap().active.remove(&job.book_id);
                    q.1.notify_all();
                });
            }
        });
        results.into_inner().unwrap().into_iter().flatten().collect()
    }

    fn run_job(&self, paths: &LibraryPaths, job: &JobSpec, on_event: &(dyn Fn(Event) + Sync)) -> Outcome {
        let parts_dir = paths.parts_dir(job.book_id);
        if let Err(e) = std::fs::create_dir_all(&parts_dir) { return Outcome::Failed(e.to_string()); }
        let all: Vec<Vec<super::Chunk>> = job.chapters.iter().map(|c| {
            let mut v = split_text(&c.text, self.engine.max_chars());
            if v.is_empty() { v.push(super::Chunk { text: c.title.clone(), para_end: true }); }
            v
        }).collect();
        let total: usize = all.iter().map(Vec::len).sum();
        let total_chars: usize = all.iter().flatten().map(|c| c.text.chars().count()).sum();
        let (done, chars_done, fresh_chars, fresh_ms) = (AtomicUsize::new(0), AtomicUsize::new(0), AtomicUsize::new(0), AtomicU64::new(0));
        let stats = |chapter: usize| Stats { chars_done: chars_done.load(SeqCst), total_chars, fresh_chars: fresh_chars.load(SeqCst), fresh_ms: fresh_ms.load(SeqCst), chapter, chapters: all.len() };
        let mut parts = vec![];
        for (ci, chunks) in all.iter().enumerate() {
            let aac = parts_dir.join(format!("ch_{ci:05}.aac"));
            // A chapter encoded by an earlier run is kept (resume after a pause).
            if let Some(p) = read_part(&parts_dir, ci) { if aac.exists() { done.fetch_add(chunks.len(), SeqCst); chars_done.fetch_add(chunks.iter().map(|c| c.text.chars().count()).sum(), SeqCst); on_event(Event::Chunks { book_id: job.book_id, done: done.load(SeqCst), total, stats: stats(ci) }); parts.push(p); continue; } }
            let results: Mutex<Vec<Option<Pcm>>> = Mutex::new(vec![None; chunks.len()]);
            let stop: Mutex<Option<Outcome>> = Mutex::new(None);
            let next = AtomicUsize::new(0);
            let workers = self.engine.max_parallel().min(chunks.len()).max(1);
            std::thread::scope(|s| for _ in 0..workers {
                s.spawn(|| loop {
                    let i = next.fetch_add(1, SeqCst);
                    if i >= chunks.len() || stop.lock().unwrap().is_some() { return; }
                    if self.cancel.load(SeqCst) { *stop.lock().unwrap() = Some(Outcome::Paused("Stopped".into())); return; }
                    match self.synth_with_retry(&chunks[i].text, job) {
                        Ok(p) => {
                            let n = chunks[i].text.chars().count();
                            chars_done.fetch_add(n, SeqCst); fresh_chars.fetch_add(n, SeqCst); fresh_ms.fetch_add(p.samples.len() as u64 * 1000 / SAMPLE_RATE as u64, SeqCst);
                            results.lock().unwrap()[i] = Some(p);
                            on_event(Event::Chunks { book_id: job.book_id, done: done.fetch_add(1, SeqCst) + 1, total, stats: stats(ci) });
                        }
                        Err(TtsError::Fatal(m)) => { *stop.lock().unwrap() = Some(Outcome::Paused(m)); return; }
                        Err(TtsError::Retry(m)) => { *stop.lock().unwrap() = Some(Outcome::Failed(m)); return; }
                    }
                });
            });
            if let Some(o) = stop.into_inner().unwrap() { return o; }
            let mut pcm: Vec<i16> = vec![];
            let mut timing = vec![];
            let rate = SAMPLE_RATE;
            for (chunk, res) in chunks.iter().zip(results.into_inner().unwrap()) {
                let p = res.expect("every chunk finished");
                let start = pcm.len() as u64 * 1000 / rate as u64;
                pcm.extend(&p.samples);
                let end = pcm.len() as u64 * 1000 / rate as u64;
                timing.push(json!({ "s": start, "e": end, "t": chunk.text, "k": "text" }));
                pcm.extend(silence(if chunk.para_end { self.cfg.paragraph_ms } else { self.cfg.sentence_ms }, rate));
            }
            pcm.extend(silence(self.cfg.chapter_ms, rate));
            let duration_ms = match self.encoder.encode(&pcm, rate, &aac, self.cfg.bitrate) { Ok(d) => d, Err(e) => return Outcome::Failed(e.to_string()) };
            let part = Part { title: job.chapters[ci].title.clone(), aac, duration_ms, timing };
            if let Err(e) = write_part(&parts_dir, ci, &part) { return Outcome::Failed(e.to_string()); }
            on_event(Event::ChapterEncoded { book_id: job.book_id, chapter: ci });
            parts.push(part);
        }
        Outcome::Done(parts)
    }

    fn synth_with_retry(&self, text: &str, job: &JobSpec) -> std::result::Result<Pcm, TtsError> {
        let p = SynthParams { lang: job.lang.clone(), speed: job.speed };
        let mut last = TtsError::Retry("no attempt".into());
        for attempt in 0..self.cfg.attempts.max(1) {
            if attempt > 0 { std::thread::sleep(std::time::Duration::from_millis(self.cfg.retry_delay_ms * attempt as u64)); }
            let permit = self.gate.acquire();
            let r = self.engine.synth(text, &job.voice, &p);
            drop(permit);
            match r { Ok(v) => return Ok(v), Err(e @ TtsError::Fatal(_)) => return Err(e), Err(e) => last = e }
        }
        Err(last)
    }
}

/// `.parts/manifest.json` keeps finished chapters, so a paused job continues where it stopped and
/// play-while-generating can list them (same file the mobile app writes).
fn write_part(dir: &Path, ci: usize, p: &Part) -> Result<()> {
    let f = dir.join("manifest.json");
    let mut m: serde_json::Map<String, serde_json::Value> = std::fs::read(&f).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or_default();
    m.insert(ci.to_string(), json!({ "title": p.title, "durationMs": p.duration_ms, "file": p.aac.file_name().unwrap().to_string_lossy(), "timing": p.timing }));
    atomic_write(&f, serde_json::to_string(&m)?.as_bytes())?;
    Ok(())
}

fn read_part(dir: &Path, ci: usize) -> Option<Part> {
    let m: serde_json::Value = serde_json::from_slice(&std::fs::read(dir.join("manifest.json")).ok()?).ok()?;
    let e = m.get(ci.to_string())?;
    Some(Part { title: e["title"].as_str()?.into(), aac: dir.join(e["file"].as_str()?), duration_ms: e["durationMs"].as_u64()?, timing: e["timing"].as_array()?.clone() })
}

/// Stitches the parts into `audiobooks/<id>/<title>.m4b`, writes timing.json and the `audiobooks` row.
pub fn finalize(db: &Db, paths: &LibraryPaths, job: &JobSpec, cover: Option<&[u8]>, parts: &[Part], now_ms: i64) -> Result<PathBuf> {
    let (book_id, title, author) = (job.book_id, job.title.as_str(), job.author.as_str());
    if parts.is_empty() { return err("Nothing to combine"); }
    let dir = paths.audiobook_dir(book_id);
    std::fs::create_dir_all(&dir)?;
    let out = dir.join(format!("{}.m4b", safe_name(title, 80)));
    let chapters: Vec<AacChapter> = parts.iter().map(|p| AacChapter { title: p.title.clone(), adts_path: p.aac.clone() }).collect();
    let res = m4b::write(&out, &chapters, &M4bInfo { sample_rate: SAMPLE_RATE, channels: 1, bitrate: 64000, title, artist: author, album: title, cover })?;
    let mut timing = vec![];
    for (i, p) in parts.iter().enumerate() {
        for t in &p.timing {
            let mut e = t.clone();
            e["s"] = json!(t["s"].as_u64().unwrap_or(0) + res.chapter_start_ms[i]);
            e["e"] = json!(t["e"].as_u64().unwrap_or(0) + res.chapter_start_ms[i]);
            e["c"] = json!(i);
            timing.push(e);
        }
    }
    let timing_path = dir.join("timing.json");
    atomic_write(&timing_path, json!({ "version": 1, "entries": timing }).to_string().as_bytes())?;
    let abch: Vec<_> = parts.iter().enumerate().map(|(i, p)| {
        let s = res.chapter_start_ms[i];
        let e = res.chapter_start_ms.get(i + 1).copied().unwrap_or(res.duration_ms);
        json!({ "title": p.title, "startMs": s, "durationMs": e - s })
    }).collect();
    for f in std::fs::read_dir(&dir)?.flatten() { // an older file under another name (book renamed)
        if f.path().extension().is_some_and(|e| e == "m4b") && f.path() != out { let _ = std::fs::remove_file(f.path()); }
    }
    let cover_rel: Option<String> = db.conn.query_row("SELECT cover FROM books WHERE id=?", [book_id], |r| r.get(0)).ok().flatten();
    db.conn.execute(
        "INSERT OR REPLACE INTO audiobooks(book_id,path,title,duration_ms,chapters,generated,timing_path,cover,updated_at) VALUES(?,?,?,?,?,1,?,?,?)",
        rusqlite::params![book_id, paths.rel(&out), title, res.duration_ms as i64, serde_json::Value::Array(abch).to_string(), paths.rel(&timing_path), cover_rel, now_ms],
    )?;
    let _ = std::fs::remove_dir_all(paths.parts_dir(book_id));
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::AtomicUsize;

    /// Engine that "speaks" 100 ms per character and records how many requests overlap.
    struct Fake { now: AtomicUsize, peak: AtomicUsize, calls: AtomicUsize, fatal_on: Option<&'static str>, parallel: usize }
    impl Fake { fn new(parallel: usize) -> Self { Fake { now: 0.into(), peak: 0.into(), calls: 0.into(), fatal_on: None, parallel } } }
    impl Engine for Fake {
        fn name(&self) -> String { "fake".into() }
        fn max_parallel(&self) -> usize { self.parallel }
        fn synth(&self, text: &str, _v: &str, _p: &SynthParams) -> std::result::Result<Pcm, TtsError> {
            self.calls.fetch_add(1, SeqCst);
            let n = self.now.fetch_add(1, SeqCst) + 1;
            self.peak.fetch_max(n, SeqCst);
            std::thread::sleep(std::time::Duration::from_millis(15));
            self.now.fetch_sub(1, SeqCst);
            if self.fatal_on.is_some_and(|f| text.contains(f)) { return Err(TtsError::Fatal("Daily limit".into())); }
            Ok(Pcm { samples: vec![1; 240 * text.chars().count()], rate: SAMPLE_RATE })
        }
    }

    /// Writes valid ADTS frames (one per 1024 samples) so finalize can mux them.
    struct FakeEnc;
    impl Encoder for FakeEnc {
        fn encode(&self, pcm: &[i16], rate: u32, out: &Path, _b: u32) -> Result<u64> {
            let frames = pcm.len() / 1024 + 1;
            let mut b = vec![];
            for i in 0..frames {
                let len = 20usize;
                b.extend([0xFF, 0xF1, (1 << 6) | (6 << 2), (1 << 6) | ((len >> 11) & 3) as u8, (len >> 3) as u8, (((len & 7) << 5) | 0x1F) as u8, 0xFC]);
                b.extend(std::iter::repeat_n(i as u8, len - 7));
            }
            std::fs::write(out, b)?;
            Ok(frames as u64 * 1024 * 1000 / rate as u64)
        }
    }

    fn spec(id: i64, n: usize) -> JobSpec {
        JobSpec { book_id: id, title: format!("Book {id}"), author: "A".into(), voice: "v".into(), lang: "en".into(), speed: 1.0,
            chapters: (0..n).map(|i| ChapterText { title: format!("Ch {i}"), text: "One sentence is here. Another sentence follows.\nA new paragraph begins now.".into() }).collect() }
    }

    fn lib() -> (tempfile::TempDir, LibraryPaths, Db) {
        let d = tempfile::tempdir().unwrap();
        let p = LibraryPaths::new(d.path());
        p.ensure().unwrap();
        let db = Db::open(p.meta().join("bookheaven.db")).unwrap();
        (d, p, db)
    }

    fn sched(e: Arc<Fake>, cap: usize, books: usize) -> Scheduler {
        Scheduler::new(e, Arc::new(Gate::new(cap)), Arc::new(FakeEnc), Config { books_at_once: books, retry_delay_ms: 1, ..Config::default() })
    }

    #[test]
    fn several_books_share_one_engine_pool_and_never_exceed_it() {
        let (_d, paths, _db) = lib();
        let e = Arc::new(Fake::new(4));
        let s = sched(e.clone(), 3, 3);
        let out = s.run(&paths, vec![spec(1, 2), spec(2, 2), spec(3, 2)], &|_| {});
        assert_eq!(out.len(), 3);
        assert!(out.iter().all(|(_, o)| matches!(o, Outcome::Done(p) if p.len() == 2)));
        assert!(e.peak.load(SeqCst) <= 3 && e.peak.load(SeqCst) >= 2, "peak {}", e.peak.load(SeqCst));
    }

    #[test]
    fn two_jobs_of_one_book_run_one_after_the_other() {
        let (_d, paths, _db) = lib();
        let e = Arc::new(Fake::new(1));
        let s = sched(e, 1, 2);
        let live = AtomicUsize::new(0);
        let overlap = AtomicBool::new(false);
        s.run(&paths, vec![spec(7, 1), spec(7, 1)], &|ev| match ev {
            Event::Started { .. } => { if live.fetch_add(1, SeqCst) > 0 { overlap.store(true, SeqCst); } }
            Event::Finished { .. } => { live.fetch_sub(1, SeqCst); }
            _ => {}
        });
        assert!(!overlap.load(SeqCst));
    }

    #[test]
    fn daily_limit_pauses_and_keeps_finished_chapters_for_resume() {
        let (_d, paths, _db) = lib();
        let mut f = Fake::new(1);
        f.fatal_on = Some("BOOM");
        let e = Arc::new(f);
        let s = sched(e.clone(), 1, 1);
        let mut job = spec(1, 2);
        job.chapters[1].text = "BOOM goes the limit here.".into();
        let out = s.run(&paths, vec![job.clone()], &|_| {});
        assert!(matches!(&out[0].1, Outcome::Paused(m) if m == "Daily limit"));
        assert!(paths.parts_dir(1).join("ch_00000.aac").exists() && !paths.parts_dir(1).join("ch_00001.aac").exists());
        // Next run: chapter 0 is not spoken again.
        let before = e.calls.load(SeqCst);
        job.chapters[1].text = "Fine now, no problem.".into();
        let out = s.run(&paths, vec![job], &|_| {});
        assert!(matches!(&out[0].1, Outcome::Done(p) if p.len() == 2));
        assert_eq!(e.calls.load(SeqCst) - before, 1);
    }

    #[test]
    fn real_ffmpeg_encodes_pcm_to_adts() {
        let ff = Ffmpeg::locate();
        if crate::proc::command(&ff.0).arg("-version").output().is_err() { eprintln!("skipped: no ffmpeg"); return; }
        let d = tempfile::tempdir().unwrap();
        let ms = ff.encode(&vec![0i16; 24000], 24000, &d.path().join("a.aac"), 64000).unwrap();
        assert!((900..1200).contains(&ms), "{ms}");
    }

    #[test]
    fn finalize_writes_m4b_timing_and_the_audiobook_row() {
        let (_d, paths, db) = lib();
        db.conn.execute("INSERT INTO books(id,hash,title,format,path) VALUES(1,'h','Book 1','epub','x')", []).unwrap();
        let s = sched(Arc::new(Fake::new(2)), 2, 1);
        let Outcome::Done(parts) = s.run(&paths, vec![spec(1, 3)], &|_| {}).remove(0).1 else { panic!() };
        let out = finalize(&db, &paths, &spec(1, 3), None, &parts, 5).unwrap();
        assert!(out.exists() && !paths.parts_dir(1).exists());
        let (ch, gen, tp): (String, i64, String) = db.conn.query_row("SELECT chapters,generated,timing_path FROM audiobooks WHERE book_id=1", [], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?))).unwrap();
        let ch: serde_json::Value = serde_json::from_str(&ch).unwrap();
        assert_eq!((ch.as_array().unwrap().len(), gen), (3, 1));
        assert_eq!(ch[1]["startMs"].as_u64().unwrap(), parts[0].duration_ms);
        let t: serde_json::Value = serde_json::from_slice(&std::fs::read(paths.abs(&tp)).unwrap()).unwrap();
        let e = t["entries"].as_array().unwrap();
        assert!(e.iter().any(|x| x["c"] == 2) && e.iter().filter(|x| x["c"] == 1).all(|x| x["s"].as_u64().unwrap() >= parts[0].duration_ms));
    }
}
