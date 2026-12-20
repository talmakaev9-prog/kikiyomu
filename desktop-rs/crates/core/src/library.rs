//! One open library folder: what the UI asks for (books, progress, audiobooks, import, bundles, backups).
//! The live database is `<library>/.bookheaven/library.db`, the file the mobile app mirrors, so an existing
//! library folder opens as it is.
use crate::backup::{self, BackupOptions};
use crate::bundle::{self, BundleFile};
use crate::db::Db;
use crate::importer::{self, Imported};
use crate::paths::{safe_name, LibraryPaths};
use crate::settings::Settings;
use crate::{err, m4b, Result};
use serde::Serialize;
use std::path::{Path, PathBuf};

pub struct Library {
    pub paths: LibraryPaths,
    pub db: Db,
    pub settings: Settings,
}

pub fn now_ms() -> i64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_millis() as i64).unwrap_or(0)
}

#[derive(Debug, Serialize)]
pub struct BookRow {
    pub id: i64,
    pub title: String,
    pub author: String,
    pub format: String,
    pub kind: String,
    pub path: String,
    pub cover: Option<String>,
    pub progress: f64,
    pub finished: bool,
    pub added_at: i64,
    pub has_audio: bool,
    /// When the reading or listening position last moved (0 if never): the book to offer under "Continue".
    pub last_at: i64,
}

#[derive(Debug, Serialize)]
pub struct AudiobookRow {
    pub id: i64,
    pub path: String,
    pub title: String,
    pub duration_ms: i64,
    pub chapters: serde_json::Value,
    pub generated: bool,
    pub timing_path: Option<String>,
    pub chapter_index: i64,
    pub position_ms: i64,
}

#[derive(Debug, Serialize, Default)]
pub struct MergeReport {
    pub matched: usize,
    pub added: usize,
    /// Books in the backup whose files are not in this library folder.
    pub missing: usize,
}

/// A bookmark, highlight or note in a book, or a bookmark in an audiobook (`kind` is `audio`).
#[derive(Debug, Serialize)]
pub struct Annotation {
    pub id: i64,
    pub uid: String,
    pub kind: String,
    /// The mobile app's locator JSON: `cfi`, `textHighlight`, `chapterTitle`, `audioMs`, ...
    pub locator: serde_json::Value,
    pub color: Option<String>,
    pub note: Option<String>,
    pub text: Option<String>,
    pub created_at: i64,
}

#[derive(Debug, Serialize)]
pub struct ImportReport {
    pub imported: usize,
    pub duplicates: usize,
    pub errors: Vec<String>,
}

fn has_audio(dir: &Path) -> bool {
    std::fs::read_dir(dir).map(|d| d.flatten().any(|e| importer::detect(&e.path()).is_some_and(|f| f.1 == "audio"))).unwrap_or(false)
}

impl Library {
    /// Opens (creating if needed) a library folder.
    pub fn open(root: impl Into<PathBuf>) -> Result<Library> {
        let paths = LibraryPaths::new(root);
        paths.ensure()?;
        let db = Db::open(paths.db_mirror())?;
        let settings = Settings::load(paths.settings_file());
        Ok(Library { paths, db, settings })
    }

    pub fn books(&self) -> Result<Vec<BookRow>> {
        let mut st = self.db.conn.prepare(
            "SELECT b.id,b.title,COALESCE(b.author,''),b.format,b.kind,b.path,b.cover,COALESCE(p.total,0),COALESCE(b.finished,0),COALESCE(b.added_at,0),
                    EXISTS(SELECT 1 FROM audiobooks a WHERE a.book_id=b.id),COALESCE(p.updated_at,0) FROM books b LEFT JOIN progress p ON p.book_id=b.id ORDER BY b.added_at DESC, b.id DESC")?;
        let rows = st.query_map([], |r| Ok(BookRow {
            id: r.get(0)?, title: r.get(1)?, author: r.get(2)?, format: r.get(3)?, kind: r.get(4)?, path: r.get(5)?, cover: r.get(6)?,
            progress: r.get(7)?, finished: r.get::<_, i64>(8)? != 0, added_at: r.get(9)?, has_audio: r.get::<_, i64>(10)? != 0, last_at: r.get(11)?,
        }))?.collect::<std::result::Result<Vec<_>, _>>()?;
        Ok(rows)
    }

    pub fn book(&self, id: i64) -> Result<BookRow> {
        self.books()?.into_iter().find(|b| b.id == id).ok_or_else(|| crate::Error::Msg("No such book".into()))
    }

    pub fn progress(&self, id: i64) -> Result<(Option<String>, f64)> {
        Ok(self.db.conn.query_row("SELECT locator,COALESCE(total,0) FROM progress WHERE book_id=?", [id], |r| Ok((r.get(0)?, r.get(1)?)))
            .or_else(|e| if matches!(e, rusqlite::Error::QueryReturnedNoRows) { Ok((None, 0.0)) } else { Err(e) })?)
    }

    pub fn set_progress(&self, id: i64, locator: &str, total: f64) -> Result<()> {
        self.db.conn.execute("INSERT OR REPLACE INTO progress(book_id,locator,total,updated_at) VALUES(?,?,?,?)", rusqlite::params![id, locator, total, now_ms()])?;
        self.db.conn.execute("UPDATE books SET opened_at=?, finished=? WHERE id=?", rusqlite::params![now_ms(), (total >= 0.98) as i64, id])?;
        Ok(())
    }

    pub fn audiobook(&self, book_id: i64) -> Result<Option<AudiobookRow>> {
        let r = self.db.conn.query_row(
            "SELECT a.id,a.path,COALESCE(a.title,''),COALESCE(a.duration_ms,0),COALESCE(a.chapters,'[]'),COALESCE(a.generated,0),a.timing_path,
                    COALESCE(p.chapter_index,0),COALESCE(p.position_ms,0) FROM audiobooks a LEFT JOIN audio_progress p ON p.audiobook_id=a.id WHERE a.book_id=?",
            [book_id], |r| Ok(AudiobookRow {
                id: r.get(0)?, path: r.get(1)?, title: r.get(2)?, duration_ms: r.get(3)?, chapters: serde_json::from_str(&r.get::<_, String>(4)?).unwrap_or_default(),
                generated: r.get::<_, i64>(5)? != 0, timing_path: r.get(6)?, chapter_index: r.get(7)?, position_ms: r.get(8)?,
            }));
        match r { Ok(a) => Ok(Some(a)), Err(rusqlite::Error::QueryReturnedNoRows) => Ok(None), Err(e) => Err(e.into()) }
    }

    /// Chapters already spoken for a book that is still being made (or was paused), in order from the first.
    /// Each one is its own AAC file, so they can be played before the audiobook is finished.
    pub fn ready_parts(&self, book_id: i64) -> Vec<serde_json::Value> {
        let dir = self.paths.parts_dir(book_id);
        let Some(m) = std::fs::read(dir.join("manifest.json")).ok().and_then(|b| serde_json::from_slice::<serde_json::Value>(&b).ok()) else { return vec![] };
        let (mut out, mut start) = (vec![], 0u64);
        for i in 0.. {
            let Some(p) = m.get(i.to_string()) else { break };
            let (ms, file) = (p["durationMs"].as_u64().unwrap_or(0), dir.join(p["file"].as_str().unwrap_or("")));
            if !file.exists() { break; }
            out.push(serde_json::json!({ "title": p["title"], "startMs": start, "durationMs": ms, "file": self.paths.rel(&file) }));
            start += ms;
        }
        out
    }

    pub fn set_audio_progress(&self, audiobook_id: i64, chapter: i64, position_ms: i64) -> Result<()> {
        self.db.conn.execute("INSERT OR REPLACE INTO audio_progress(audiobook_id,chapter_index,position_ms,updated_at) VALUES(?,?,?,?)", rusqlite::params![audiobook_id, chapter, position_ms, now_ms()])?;
        Ok(())
    }

    pub fn annotations(&self, book_id: i64) -> Result<Vec<Annotation>> {
        let mut st = self.db.conn.prepare("SELECT id,uid,kind,locator,color,note,text,COALESCE(created_at,0) FROM annotations WHERE book_id=? ORDER BY created_at, id")?;
        let rows = st.query_map([book_id], |r| Ok(Annotation {
            id: r.get(0)?, uid: r.get(1)?, kind: r.get(2)?, locator: serde_json::from_str(&r.get::<_, String>(3)?).unwrap_or_default(),
            color: r.get(4)?, note: r.get(5)?, text: r.get(6)?, created_at: r.get(7)?,
        }))?.collect::<std::result::Result<Vec<_>, _>>()?;
        Ok(rows)
    }

    pub fn add_annotation(&self, book_id: i64, kind: &str, locator: &serde_json::Value, color: Option<&str>, note: Option<&str>, text: Option<&str>) -> Result<i64> {
        use rand::RngCore;
        let mut uid = [0u8; 8];
        rand::thread_rng().fill_bytes(&mut uid);
        self.db.conn.execute(
            "INSERT INTO annotations(uid,book_id,kind,locator,color,note,text,created_at,updated_at) VALUES(?,?,?,?,?,?,?,?,?)",
            rusqlite::params![hex::encode(uid), book_id, kind, locator.to_string(), color, note, text, now_ms(), now_ms()])?;
        Ok(self.db.conn.last_insert_rowid())
    }

    pub fn set_annotation_note(&self, id: i64, note: &str) -> Result<()> {
        self.db.conn.execute("UPDATE annotations SET note=?, updated_at=? WHERE id=?", rusqlite::params![note, now_ms(), id])?;
        Ok(())
    }

    pub fn delete_annotation(&self, id: i64) -> Result<()> {
        self.db.conn.execute("DELETE FROM annotations WHERE id=?", [id])?;
        Ok(())
    }

    /// Removes the book, its progress and generated audio from the database and disk. Files outside the library are untouched.
    pub fn delete_book(&self, id: i64, delete_files: bool) -> Result<()> {
        let b = self.book(id)?;
        if delete_files {
            let abs = self.paths.abs(&b.path);
            let inside = abs != self.paths.root && abs.starts_with(&self.paths.root) && !abs.components().any(|c| c == std::path::Component::ParentDir);
            if inside { if abs.is_dir() { let _ = std::fs::remove_dir_all(&abs); } else { let _ = std::fs::remove_file(&abs); } }
            let _ = std::fs::remove_dir_all(self.paths.audiobook_dir(id));
        }
        for t in ["progress", "annotations", "audiobooks", "tts_jobs"] {
            self.db.conn.execute(&format!("DELETE FROM {t} WHERE book_id=?"), [id])?;
        }
        self.db.conn.execute("DELETE FROM books WHERE id=?", [id])?;
        Ok(())
    }

    /// Anything the user drops or picks: books, audio, a folder of audio, an audiobook ZIP, or a backup (reported, not applied).
    pub fn import_paths(&self, items: &[PathBuf]) -> ImportReport {
        let mut rep = ImportReport { imported: 0, duplicates: 0, errors: vec![] };
        let mut add = |r: Result<Imported>, name: &Path| match r {
            Ok(i) if i.duplicate => rep.duplicates += 1,
            Ok(_) => rep.imported += 1,
            Err(e) => rep.errors.push(format!("{}: {e}", name.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default())),
        };
        for p in items {
            if p.is_dir() {
                if has_audio(p) { add(importer::import_audio_folder(&self.db, &self.paths, p, now_ms()), p); continue; }
                let mut files: Vec<PathBuf> = std::fs::read_dir(p).map(|d| d.flatten().map(|e| e.path()).filter(|f| f.is_file()).collect()).unwrap_or_default();
                files.sort();
                for f in files { if importer::detect(&f).is_some() { add(importer::import_file(&self.db, &self.paths, &f, now_ms()), &f); } }
            } else if bundle::is_pack(p) {
                add(self.import_bundle(p), p);
            } else {
                add(importer::import_file(&self.db, &self.paths, p, now_ms()), p);
            }
        }
        rep
    }

    /// Adds the audiobooks in the folders the user watches: the folder itself if it holds audio files, and each
    /// folder inside it that does. Audio stays where it is. Already known audiobooks count as duplicates.
    pub fn scan_audio_folders(&self, folders: &[PathBuf]) -> ImportReport {
        let mut found = vec![];
        for f in folders {
            if has_audio(f) { found.push(f.clone()); continue; }
            found.extend(std::fs::read_dir(f).into_iter().flatten().flatten().map(|e| e.path()).filter(|p| p.is_dir() && has_audio(p)));
        }
        self.import_paths(&found)
    }

    /// An audiobook ZIP ("bookheaven-bundle"): the book, its audio and read-along timing.
    pub fn import_bundle(&self, zip: &Path) -> Result<Imported> {
        let staging = self.paths.cache().join(format!("import-{}", now_ms()));
        let result = (|| {
            let st = bundle::stage(zip, &staging)?;
            let Some(book_file) = st.files.get("book") else { return err("This audiobook ZIP has no book or audio file in it.") };
            let imp = importer::import_file(&self.db, &self.paths, book_file, now_ms())?;
            let b = self.book(imp.id)?;
            let Some(track) = st.files.get("audio-track") else { return Ok(imp) };
            if b.kind == "audio" || self.audiobook(imp.id)?.is_some() { return Ok(Imported { id: imp.id, duplicate: true }); }
            let dir = self.paths.audiobook_dir(imp.id);
            std::fs::create_dir_all(&dir)?;
            let ext = track.extension().and_then(|e| e.to_str()).unwrap_or("m4b").to_ascii_lowercase();
            let out = dir.join(format!("{}.{ext}", safe_name(&b.title, 80)));
            std::fs::copy(track, &out)?;
            let timing = match st.files.get("timing") { Some(t) => { let d = dir.join("timing.json"); std::fs::copy(t, &d)?; Some(self.paths.rel(&d)) } None => None };
            let (dur, ch) = if ext == "m4b" { m4b::read_chapters(&out).unwrap_or((0, vec![])) } else { (importer::read_tags(&out).duration_ms, vec![]) };
            let chapters: Vec<_> = if ch.is_empty() { vec![serde_json::json!({"title": b.title, "startMs": 0, "durationMs": dur})] } else {
                ch.iter().enumerate().map(|(i, (t, s))| serde_json::json!({"title": t, "startMs": s, "durationMs": ch.get(i + 1).map_or(dur, |n| n.1).saturating_sub(*s)})).collect() };
            self.db.conn.execute(
                "INSERT OR REPLACE INTO audiobooks(book_id,path,title,duration_ms,chapters,generated,timing_path,cover,updated_at) VALUES(?,?,?,?,?,1,?,?,?)",
                rusqlite::params![imp.id, self.paths.rel(&out), b.title, dur as i64, serde_json::Value::Array(chapters).to_string(), timing, b.cover, now_ms()])?;
            Ok(imp)
        })();
        let _ = std::fs::remove_dir_all(&staging);
        result
    }

    /// Writes `<title> - audiobook.zip` into the cache folder and returns it.
    pub fn export_bundle(&self, book_id: i64) -> Result<PathBuf> {
        let b = self.book(book_id)?;
        let Some(ab) = self.audiobook(book_id)? else { return err("This book has no audiobook yet.") };
        let name = safe_name(&b.title, 80);
        let audio = self.paths.abs(&ab.path);
        if !audio.exists() { return err("The audiobook file is missing."); }
        let ext = audio.extension().and_then(|e| e.to_str()).unwrap_or("m4b").to_ascii_lowercase();
        let book_abs = self.paths.abs(&b.path);
        let is_audio = b.kind == "audio";
        let mut files = vec![];
        let track_path = if is_audio { format!("book/{name}.{ext}") } else { format!("audio/{name}.{ext}") };
        if is_audio { files.push(BundleFile { path: track_path.clone(), src: &audio, role: "book" }); }
        else {
            if book_abs.is_file() { files.push(BundleFile { path: format!("book/{name}.{}", book_abs.extension().and_then(|e| e.to_str()).unwrap_or("epub").to_ascii_lowercase()), src: &book_abs, role: "book" }); }
            files.push(BundleFile { path: track_path.clone(), src: &audio, role: "audio-track" });
        }
        let timing_abs = ab.timing_path.as_ref().map(|t| self.paths.abs(t)).filter(|t| t.exists());
        if let Some(t) = &timing_abs { files.push(BundleFile { path: "audio/timing.json".into(), src: t, role: "timing" }); }
        let hash: String = self.db.conn.query_row("SELECT hash FROM books WHERE id=?", [book_id], |r| r.get(0))?;
        let (language,): (Option<String>,) = self.db.conn.query_row("SELECT language FROM books WHERE id=?", [book_id], |r| Ok((r.get(0)?,)))?;
        let book_file = files.iter().find(|f| f.role == "book").map(|f| f.path.clone());
        let mut book = serde_json::json!({ "title": b.title, "author": b.author, "language": language.unwrap_or_default(), "format": b.format, "kind": b.kind, "contentHash": hash });
        if let Some(f) = book_file { book["file"] = f.into(); }
        let chapters: Vec<_> = ab.chapters.as_array().cloned().unwrap_or_default().into_iter().enumerate()
            .map(|(i, c)| serde_json::json!({ "index": i, "title": c["title"], "track": 0, "startMs": c["startMs"], "durationMs": c["durationMs"] })).collect();
        let mut audio_m = serde_json::json!({ "status": "complete", "layout": if is_audio { "book" } else { "m4b" }, "generated": ab.generated as i64, "title": ab.title, "durationMs": ab.duration_ms,
            "tracks": [{ "path": track_path, "format": ext, "durationMs": ab.duration_ms }], "chapters": chapters });
        if timing_abs.is_some() { audio_m["timing"] = "audio/timing.json".into(); }
        let readme = format!("{} by {}\n\nThe audiobook: {track_path}\n\nMade with Kikiyomu. To get it back into Kikiyomu with read-along, import this ZIP as it is.\n", b.title, b.author);
        let out = self.paths.cache().join(format!("{name} - audiobook.zip"));
        bundle::export(&out, book, audio_m, &files, &readme)?;
        Ok(out)
    }

    pub fn export_backup(&self, o: &BackupOptions) -> Result<PathBuf> {
        self.settings.save()?;
        backup::export(&self.paths, &self.db, o)
    }

    /// `INSERT INTO t(cols) SELECT cols FROM other.t WHERE id=?`, with some columns replaced by fixed values. Returns the new id.
    fn copy_row(&self, table: &str, other_id: i64, set: &[(&str, rusqlite::types::Value)]) -> Result<i64> {
        let cols: Vec<String> = self.db.conn.prepare(&format!("PRAGMA table_info({table})"))?.query_map([], |r| r.get::<_, String>(1))?.collect::<std::result::Result<_, _>>()?;
        let cols: Vec<&String> = cols.iter().filter(|c| *c != "id").collect();
        let select: Vec<String> = cols.iter().map(|c| if set.iter().any(|(k, _)| k == c) { "?".into() } else { (*c).clone() }).collect();
        let mut params: Vec<rusqlite::types::Value> = cols.iter().filter_map(|c| set.iter().find(|(k, _)| k == *c).map(|(_, v)| v.clone())).collect();
        params.push(other_id.into());
        self.db.conn.execute(&format!("INSERT INTO {table}({}) SELECT {} FROM other.{table} WHERE id=?", cols.iter().map(|c| c.as_str()).collect::<Vec<_>>().join(","), select.join(",")), rusqlite::params_from_iter(params))?;
        Ok(self.db.conn.last_insert_rowid())
    }

    /// Adds what a backup holds to this library, matching books by content hash. Reading and listening positions keep the
    /// furthest one, annotations keep the newest edit, and books that are not here yet are added when their files came along.
    pub fn merge_backup(&self, file: &Path, password: Option<&str>) -> Result<MergeReport> {
        use rusqlite::types::Value;
        let r = backup::restore(&self.paths, file, password, false)?;
        self.db.conn.execute("ATTACH DATABASE ? AS other", [r.db_path.to_string_lossy().as_ref()])?;
        let result = (|| -> Result<MergeReport> {
            let c = &self.db.conn;
            let mut rep = MergeReport::default();
            let exists = |rel: &str| self.paths.abs(rel).exists();
            let mut books = std::collections::HashMap::new();
            let others: Vec<(i64, String, String)> = c.prepare("SELECT id,hash,path FROM other.books")?.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?.collect::<std::result::Result<_, _>>()?;
            for (oid, hash, path) in others {
                let mine: Option<i64> = c.query_row("SELECT id FROM books WHERE hash=?", [&hash], |r| r.get(0)).ok();
                match mine {
                    Some(id) => { books.insert(oid, id); rep.matched += 1 }
                    None if !exists(&path) => rep.missing += 1,
                    None => { books.insert(oid, self.copy_row("books", oid, &[("source_id", Value::Null)])?); rep.added += 1 }
                }
            }
            let progress: Vec<(i64, Option<String>, f64, Option<i64>)> = c.prepare("SELECT book_id,locator,COALESCE(total,0),updated_at FROM other.progress")?.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)))?.collect::<std::result::Result<_, _>>()?;
            for (ob, loc, total, at) in progress {
                let Some(&id) = books.get(&ob) else { continue };
                let mine: f64 = c.query_row("SELECT COALESCE(total,0) FROM progress WHERE book_id=?", [id], |r| r.get(0)).unwrap_or(-1.0);
                if mine >= total { continue; }
                // The locator names the book by id, which differs here.
                let loc = loc.map(|l| serde_json::from_str::<serde_json::Value>(&l).map(|mut v| { v["bookId"] = id.into(); v.to_string() }).unwrap_or(l));
                c.execute("INSERT OR REPLACE INTO progress(book_id,locator,total,updated_at) VALUES(?,?,?,?)", rusqlite::params![id, loc, total, at])?;
            }
            let notes: Vec<(i64, String, i64, i64)> = c.prepare("SELECT id,uid,book_id,COALESCE(updated_at,0) FROM other.annotations")?.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)))?.collect::<std::result::Result<_, _>>()?;
            for (oid, uid, ob, at) in notes {
                let Some(&book) = books.get(&ob) else { continue };
                match c.query_row("SELECT id,COALESCE(updated_at,0) FROM annotations WHERE uid=?", [&uid], |r| Ok((r.get::<_, i64>(0)?, r.get::<_, i64>(1)?))) {
                    Err(_) => { self.copy_row("annotations", oid, &[("book_id", book.into())])?; }
                    Ok((mine, mine_at)) if mine_at < at => { c.execute("DELETE FROM annotations WHERE id=?", [mine])?; self.copy_row("annotations", oid, &[("book_id", book.into())])?; }
                    Ok(_) => {}
                }
            }
            let mut audio = std::collections::HashMap::new();
            let abs: Vec<(i64, i64, String)> = c.prepare("SELECT id,book_id,path FROM other.audiobooks WHERE book_id IS NOT NULL")?.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?.collect::<std::result::Result<_, _>>()?;
            for (oid, ob, path) in abs {
                let Some(&book) = books.get(&ob) else { continue };
                match c.query_row("SELECT id FROM audiobooks WHERE book_id=?", [book], |r| r.get::<_, i64>(0)) {
                    Ok(id) => { audio.insert(oid, id); }
                    Err(_) if exists(&path) => { audio.insert(oid, self.copy_row("audiobooks", oid, &[("book_id", book.into())])?); }
                    Err(_) => {}
                }
            }
            let pos: Vec<(i64, i64, i64)> = c.prepare("SELECT audiobook_id,COALESCE(chapter_index,0),COALESCE(position_ms,0) FROM other.audio_progress")?.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?.collect::<std::result::Result<_, _>>()?;
            for (oa, ch, ms) in pos {
                let Some(&id) = audio.get(&oa) else { continue };
                let mine: Option<(i64, i64)> = c.query_row("SELECT COALESCE(chapter_index,0),COALESCE(position_ms,0) FROM audio_progress WHERE audiobook_id=?", [id], |r| Ok((r.get(0)?, r.get(1)?))).ok();
                if mine.is_none_or(|m| (ch, ms) > m) { self.set_audio_progress(id, ch, ms)?; }
            }
            // Saved words and voices are added when not already there; followed web stories come with their book.
            let words: Vec<(i64, String, Option<String>, Option<i64>)> = c.prepare("SELECT id,term,sentence,book_id FROM other.vocab")?.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)))?.collect::<std::result::Result<_, _>>()?;
            for (oid, term, sentence, ob) in words {
                let dup = c.query_row("SELECT 1 FROM vocab WHERE term=? AND COALESCE(sentence,'')=COALESCE(?,'')", rusqlite::params![term, sentence], |_| Ok(())).is_ok();
                if !dup { self.copy_row("vocab", oid, &[("book_id", ob.and_then(|b| books.get(&b).copied()).map_or(Value::Null, Value::from))])?; }
            }
            let voices: Vec<(i64, String, String, String)> = c.prepare("SELECT id,name,engine,voice FROM other.voice_profiles")?.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)))?.collect::<std::result::Result<_, _>>()?;
            for (oid, name, engine, voice) in voices {
                if c.query_row("SELECT 1 FROM voice_profiles WHERE name=? AND engine=? AND voice=?", rusqlite::params![name, engine, voice], |_| Ok(())).is_err() { self.copy_row("voice_profiles", oid, &[])?; }
            }
            let sources: Vec<(i64, String, i64)> = c.prepare("SELECT id,url,book_id FROM other.web_sources WHERE book_id IS NOT NULL")?.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?.collect::<std::result::Result<_, _>>()?;
            for (oid, url, ob) in sources {
                let Some(&book) = books.get(&ob) else { continue };
                if c.query_row("SELECT 1 FROM web_sources WHERE url=?", [&url], |_| Ok(())).is_ok() { continue; }
                let sid = self.copy_row("web_sources", oid, &[("book_id", book.into())])?;
                c.execute("UPDATE books SET source_id=? WHERE id=?", [sid, book])?;
            }
            Ok(rep)
        })();
        self.db.conn.execute("DETACH DATABASE other", [])?;
        let _ = std::fs::remove_file(&r.db_path);
        result
    }

    /// Restores a backup over this library: its files are unpacked and its database replaces the live one.
    pub fn restore_backup(self, file: &Path, password: Option<&str>) -> Result<Library> {
        let r = backup::restore(&self.paths, file, password, true)?;
        let root = self.paths.root.clone();
        drop(self);
        for ext in ["", "-wal", "-shm"] { let _ = std::fs::remove_file(format!("{}{}", root.join(".bookheaven").join("library.db").display(), ext)); }
        std::fs::copy(&r.db_path, root.join(".bookheaven").join("library.db"))?;
        let _ = std::fs::remove_file(&r.db_path);
        let mut lib = Library::open(root)?;
        if let Some(s) = r.settings.as_ref().and_then(|v| v.as_object()) { for (k, v) in s { lib.settings.set(k, v.clone()); } lib.settings.save()?; }
        Ok(lib)
    }
}

// ------------------------------------------------------------------ audiobook generation

use crate::tts::scheduler::{self, ChapterText, JobSpec, Outcome};

impl Library {
    /// Reads the book's text and makes the job the scheduler runs.
    pub fn build_job(&self, book_id: i64, voice: &str, speed: f32) -> Result<JobSpec> {
        let b = self.book(book_id)?;
        if b.kind != "ebook" { return err("Only books with text can be turned into audio."); }
        let (lang,): (Option<String>,) = self.db.conn.query_row("SELECT language FROM books WHERE id=?", [book_id], |r| Ok((r.get(0)?,)))?;
        let chapters = crate::text::extract(&self.paths.abs(&b.path))?;
        Ok(JobSpec {
            book_id, title: b.title, author: b.author, voice: voice.into(), speed,
            lang: crate::lang::resolve(&lang.unwrap_or_default(), &chapters.iter().map(|c| c.text.as_str()).collect::<Vec<_>>().join(" ").chars().take(4000).collect::<String>()),
            chapters: chapters.into_iter().map(|c| ChapterText { title: c.title, text: c.text }).collect(),
        })
    }

    /// Records a job in the queue table (same columns the mobile app uses); returns its id.
    pub fn queue_job(&self, job: &JobSpec) -> Result<i64> {
        let total: usize = job.chapters.iter().map(|c| crate::tts::split_text(&c.text, 400).len()).sum();
        // Starting a book again replaces its old paused, failed or waiting entry instead of adding a second one.
        self.db.conn.execute("DELETE FROM tts_jobs WHERE book_id=? AND status IN ('paused','failed','queued')", [job.book_id])?;
        self.db.conn.execute("INSERT INTO tts_jobs(book_id,status,mode,title,profiles,total_chunks,created_at,updated_at) VALUES(?,?,?,?,?,?,?,?)",
            rusqlite::params![job.book_id, "queued", "full", job.title, serde_json::json!({"voice": job.voice, "speed": job.speed}).to_string(), total as i64, now_ms(), now_ms()])?;
        Ok(self.db.conn.last_insert_rowid())
    }

    /// Jobs still marked queued or running belong to a run that is gone (the app was closed or crashed): nothing is
    /// working on them. They become paused, with their finished chapters kept, and nothing restarts by itself.
    /// Returns the books they were for.
    pub fn pause_stale_jobs(&self) -> Result<Vec<i64>> {
        let ids = self.db.conn.prepare("SELECT DISTINCT book_id FROM tts_jobs WHERE status IN ('queued','running')")?.query_map([], |r| r.get(0))?.collect::<std::result::Result<Vec<i64>, _>>()?;
        self.db.conn.execute("UPDATE tts_jobs SET status='paused', error='Stopped when the app closed', updated_at=? WHERE status IN ('queued','running')", [now_ms()])?;
        Ok(ids)
    }

    pub fn set_job_status(&self, id: i64, status: &str, error: Option<&str>, done: Option<usize>) -> Result<()> {
        self.db.conn.execute("UPDATE tts_jobs SET status=?, error=?, done_chunks=COALESCE(?,done_chunks), updated_at=? WHERE id=?",
            rusqlite::params![status, error, done.map(|d| d as i64), now_ms(), id])?;
        Ok(())
    }

    /// Takes a finished, paused or failed job off the queue list. A running one is left alone.
    pub fn remove_job(&self, id: i64) -> Result<()> {
        self.db.conn.execute("DELETE FROM tts_jobs WHERE id=? AND status<>'running'", [id])?;
        Ok(())
    }

    pub fn jobs(&self) -> Result<Vec<serde_json::Value>> {
        let mut st = self.db.conn.prepare("SELECT id,book_id,status,title,total_chunks,done_chunks,error FROM tts_jobs ORDER BY id DESC LIMIT 200")?;
        let v = st.query_map([], |r| Ok(serde_json::json!({ "id": r.get::<_, i64>(0)?, "book_id": r.get::<_, i64>(1)?, "status": r.get::<_, String>(2)?, "title": r.get::<_, Option<String>>(3)?,
            "total": r.get::<_, i64>(4)?, "done": r.get::<_, i64>(5)?, "error": r.get::<_, Option<String>>(6)? })))?.collect::<std::result::Result<Vec<_>, _>>()?;
        Ok(v)
    }

    /// Stores what the scheduler produced: a finished book becomes its audiobook, a paused one keeps its parts.
    pub fn finish_job(&self, job_id: i64, spec: &JobSpec, outcome: &Outcome) -> Result<()> {
        match outcome {
            Outcome::Done(parts) => {
                let cover = self.book(spec.book_id)?.cover.and_then(|c| std::fs::read(self.paths.abs(&c)).ok());
                scheduler::finalize(&self.db, &self.paths, spec, cover.as_deref(), parts, now_ms())?;
                self.set_job_status(job_id, "done", None, None)
            }
            Outcome::Paused(m) => self.set_job_status(job_id, "paused", Some(m), None),
            Outcome::Failed(m) => self.set_job_status(job_id, "failed", Some(m), None),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn lib() -> (tempfile::TempDir, Library) {
        let d = tempfile::tempdir().unwrap();
        let l = Library::open(d.path().join("lib")).unwrap();
        (d, l)
    }

    #[test]
    fn imports_lists_tracks_progress_and_deletes() {
        let (d, l) = lib();
        let f = d.path().join("t.epub");
        std::fs::write(&f, crate::importer::tests::tiny_epub()).unwrap();
        let rep = l.import_paths(&[f.clone(), f]);
        assert_eq!((rep.imported, rep.duplicates, rep.errors.len()), (1, 1, 0));
        let b = &l.books().unwrap()[0];
        assert_eq!((b.title.as_str(), b.progress, b.has_audio), ("Tiny Book", 0.0, false));
        l.set_progress(b.id, "epubcfi(/6/2)", 0.99).unwrap();
        let (loc, total) = l.progress(b.id).unwrap();
        assert_eq!((loc.as_deref(), total), (Some("epubcfi(/6/2)"), 0.99));
        assert!(l.books().unwrap()[0].finished);
        let path = l.paths.abs(&b.path);
        l.delete_book(b.id, true).unwrap();
        assert!(l.books().unwrap().is_empty() && !path.exists());
    }

    #[test]
    fn deleting_a_book_never_reaches_outside_its_own_files() {
        let (d, l) = lib();
        let outside = d.path().join("keep.txt");
        std::fs::write(&outside, "x").unwrap();
        for stored in ["", ".", "../keep.txt"] {
            l.db.conn.execute("INSERT INTO books (title, author, format, kind, path, added_at, hash) VALUES ('B', '', 'epub', 'book', ?1, 0, ?1)", [stored]).unwrap();
            let id = l.db.conn.last_insert_rowid();
            l.delete_book(id, true).unwrap();
        }
        assert!(outside.exists() && l.paths.root.exists());
    }

    #[test]
    fn jobs_left_running_by_a_closed_app_become_paused_and_are_not_doubled() {
        let (_d, l) = lib();
        let spec = |id| JobSpec { book_id: id, title: "T".into(), author: String::new(), chapters: vec![], voice: "v".into(), lang: "en".into(), speed: 1.0 };
        let (a, b) = (l.queue_job(&spec(1)).unwrap(), l.queue_job(&spec(2)).unwrap());
        l.set_job_status(a, "running", None, None).unwrap();
        l.set_job_status(b, "done", None, None).unwrap();
        assert_eq!(l.pause_stale_jobs().unwrap(), [1]);
        let jobs = l.jobs().unwrap();
        assert_eq!((jobs[1]["status"].as_str(), jobs[0]["status"].as_str()), (Some("paused"), Some("done")));
        assert!(l.pause_stale_jobs().unwrap().is_empty());
        // Resuming book 1 replaces its paused entry.
        l.queue_job(&spec(1)).unwrap();
        assert_eq!(l.jobs().unwrap().iter().filter(|j| j["book_id"] == 1).count(), 1);
    }

    #[test]
    fn watched_folders_add_each_audiobook_once_and_leave_the_files() {
        let (_d, l) = lib();
        let root = tempfile::tempdir().unwrap();
        for (dir, n) in [("Book A", 1u8), ("Book B", 2), ("empty", 0)] {
            std::fs::create_dir_all(root.path().join(dir)).unwrap();
            if n > 0 { std::fs::write(root.path().join(dir).join("01.mp3"), vec![n; 2000]).unwrap(); }
        }
        let rep = l.scan_audio_folders(&[root.path().to_path_buf(), root.path().join("missing")]);
        assert_eq!((rep.imported, rep.errors.len()), (2, 0), "{:?}", rep.errors);
        assert_eq!(l.scan_audio_folders(&[root.path().to_path_buf()]).duplicates, 2);
        assert_eq!(l.books().unwrap().len(), 2);
        assert!(root.path().join("Book A/01.mp3").exists());
    }

    #[test]
    fn finished_chapters_can_be_played_before_the_book_is_done() {
        let (_d, l) = lib();
        let dir = l.paths.parts_dir(3);
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("ch_00000.aac"), b"x").unwrap();
        std::fs::write(dir.join("ch_00001.aac"), b"x").unwrap();
        std::fs::write(dir.join("manifest.json"), br#"{"0":{"title":"A","durationMs":1000,"file":"ch_00000.aac","timing":[]},"1":{"title":"B","durationMs":500,"file":"ch_00001.aac","timing":[]},"3":{"title":"D","durationMs":9,"file":"ch_00003.aac","timing":[]}}"#).unwrap();
        let parts = l.ready_parts(3);
        // Chapter 2 is missing, so chapter 3 is not offered.
        assert_eq!(parts.iter().map(|p| (p["title"].as_str().unwrap(), p["startMs"].as_u64().unwrap())).collect::<Vec<_>>(), [("A", 0), ("B", 1000)]);
        assert!(l.ready_parts(4).is_empty());
    }

    #[test]
    fn annotations_are_added_edited_listed_and_removed() {
        let (_d, l) = lib();
        l.db.conn.execute("INSERT INTO books(id,hash,title,format,path) VALUES(1,'h','B','epub','x')", []).unwrap();
        let loc = serde_json::json!({ "cfi": "epubcfi(/6/2)", "textHighlight": "some words" });
        let id = l.add_annotation(1, "highlight", &loc, Some("yellow"), None, Some("some words")).unwrap();
        l.add_annotation(1, "bookmark", &serde_json::json!({ "cfi": "epubcfi(/6/4)" }), None, None, None).unwrap();
        l.set_annotation_note(id, "check this").unwrap();
        let all = l.annotations(1).unwrap();
        assert_eq!((all.len(), all[0].note.as_deref(), all[0].locator["cfi"].as_str()), (2, Some("check this"), Some("epubcfi(/6/2)")));
        assert_ne!(all[0].uid, all[1].uid);
        l.delete_annotation(id).unwrap();
        assert_eq!(l.annotations(1).unwrap().len(), 1);
        l.delete_book(1, false).unwrap();
        assert!(l.annotations(1).unwrap().is_empty());
    }

    #[test]
    fn audiobook_zip_round_trips_between_two_libraries() {
        let (d, a) = lib();
        let f = d.path().join("t.epub");
        std::fs::write(&f, crate::importer::tests::tiny_epub()).unwrap();
        a.import_paths(&[f]);
        let id = a.books().unwrap()[0].id;
        let dir = a.paths.audiobook_dir(id);
        std::fs::create_dir_all(&dir).unwrap();
        let m = dir.join("Tiny Book.m4b");
        std::fs::copy(std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/dart.m4b"), &m).unwrap();
        std::fs::write(dir.join("timing.json"), br#"{"version":1,"entries":[]}"#).unwrap();
        a.db.conn.execute("INSERT INTO audiobooks(book_id,path,title,duration_ms,chapters,generated,timing_path) VALUES(?,?,?,?,?,1,?)",
            rusqlite::params![id, a.paths.rel(&m), "Tiny Book", 1000, "[]", a.paths.rel(&dir.join("timing.json"))]).unwrap();
        let zip = a.export_bundle(id).unwrap();
        let b = Library::open(d.path().join("other")).unwrap();
        let rep = b.import_paths(&[zip]);
        assert_eq!((rep.imported, rep.errors.len()), (1, 0), "{:?}", rep.errors);
        let ab = b.audiobook(b.books().unwrap()[0].id).unwrap().unwrap();
        assert!(ab.generated && ab.timing_path.is_some());
        assert_eq!(ab.chapters.as_array().unwrap().len(), 2); // chapters read back from the M4B
        assert_eq!(ab.chapters[0]["title"], "Chapter One");
    }

    #[test]
    fn a_book_becomes_an_audiobook_through_the_queue() {
        use crate::tts::{scheduler::*, *};
        use std::sync::Arc;
        struct Beep;
        impl Engine for Beep {
            fn name(&self) -> String { "beep".into() }
            fn synth(&self, t: &str, _: &str, _: &SynthParams) -> std::result::Result<Pcm, TtsError> { Ok(Pcm { samples: vec![5; 120 * t.len()], rate: SAMPLE_RATE }) }
        }
        struct Enc;
        impl Encoder for Enc {
            fn encode(&self, pcm: &[i16], rate: u32, out: &Path, _: u32) -> Result<u64> {
                let n = pcm.len() / 1024 + 1;
                let mut b = vec![];
                for i in 0..n { b.extend([0xFF, 0xF1, 6 << 2, 1 << 6, 2, 0x1F | (4 << 5), 0xFC]); b.extend([i as u8; 13]); }
                std::fs::write(out, b)?;
                Ok(n as u64 * 1024 * 1000 / rate as u64)
            }
        }
        let (d, l) = lib();
        let f = d.path().join("t.epub");
        std::fs::write(&f, crate::importer::tests::tiny_epub()).unwrap();
        l.import_paths(&[f]);
        let id = l.books().unwrap()[0].id;
        let spec = l.build_job(id, "af_heart", 1.0).unwrap();
        assert_eq!(spec.chapters.len(), 2);
        let job = l.queue_job(&spec).unwrap();
        let s = Scheduler::new(Arc::new(Beep), Arc::new(Gate::new(1)), Arc::new(Enc), Config::default());
        let out = s.run(&l.paths, vec![spec.clone()], &|_| {}).remove(0).1;
        l.finish_job(job, &spec, &out).unwrap();
        assert_eq!(l.jobs().unwrap()[0]["status"], "done");
        let ab = l.audiobook(id).unwrap().unwrap();
        assert_eq!(ab.chapters.as_array().unwrap().len(), 2);
        assert!(l.paths.abs(&ab.path).exists() && l.books().unwrap()[0].has_audio);
    }

    #[test]
    fn merging_a_backup_keeps_the_furthest_position_and_adds_missing_books() {
        let (d, a) = lib();
        let f = d.path().join("t.epub");
        std::fs::write(&f, crate::importer::tests::tiny_epub()).unwrap();
        a.import_paths(&[f]);
        let id = a.books().unwrap()[0].id;
        a.set_progress(id, r#"{"bookId":1,"cfi":"x"}"#, 0.6).unwrap();
        a.add_annotation(id, "bookmark", &serde_json::json!({"cfi": "y"}), None, None, None).unwrap();
        crate::dict::save_word(&a.db, &crate::dict::Word { id: 0, term: "hello".into(), reading: None, definition: None, sentence: None, book_id: Some(id), book: None, locator: None, lang: None }).unwrap();
        crate::tts::profiles::save(&a.db, &crate::tts::profiles::VoiceProfile { id: 0, name: "Mine".into(), engine: "kokoro-remote".into(), voice: "v".into(), lang: "en".into(), speed: 1.0, sentence_ms: None, paragraph_ms: None, chapter_ms: None }).unwrap();
        a.db.conn.execute("INSERT INTO web_sources(book_id,site,url) VALUES(?,?,?)", rusqlite::params![id, "ao3", "https://archiveofourown.org/works/1"]).unwrap();
        let bk = a.export_backup(&BackupOptions { books: true, ..Default::default() }).unwrap();

        let b = Library::open(d.path().join("other")).unwrap();
        let rep = b.merge_backup(&bk, None).unwrap();
        assert_eq!((rep.added, rep.matched, rep.missing), (1, 0, 0));
        let bid = b.books().unwrap()[0].id;
        assert_eq!(b.progress(bid).unwrap().1, 0.6);
        assert_eq!(b.annotations(bid).unwrap().len(), 1);
        assert_eq!(crate::dict::vocabulary(&b.db, "").unwrap()[0].book_id, Some(bid));
        assert_eq!(crate::tts::profiles::list(&b.db).unwrap().len(), 1);
        assert_eq!(crate::web::sources(&b.db).unwrap()[0].book_id, Some(bid));

        b.set_progress(bid, "mine", 0.9).unwrap();
        let rep = b.merge_backup(&bk, None).unwrap();
        assert_eq!((rep.added, rep.matched), (0, 1));
        assert_eq!(b.progress(bid).unwrap().1, 0.9, "a nearer-the-end position is not overwritten");
        assert_eq!(b.annotations(bid).unwrap().len(), 1, "the same annotation is not added twice");
        assert_eq!((crate::dict::vocabulary(&b.db, "").unwrap().len(), crate::tts::profiles::list(&b.db).unwrap().len(), crate::web::sources(&b.db).unwrap().len()), (1, 1, 1));
    }

    #[test]
    fn backup_restore_brings_back_books_and_settings() {
        let (d, mut a) = lib();
        let f = d.path().join("t.epub");
        std::fs::write(&f, crate::importer::tests::tiny_epub()).unwrap();
        a.import_paths(&[f]);
        a.settings.set("speed", 1.25);
        let bk = a.export_backup(&BackupOptions { books: true, password: Some("pw".into()), ..Default::default() }).unwrap();
        let root = a.paths.root.clone();
        let id = a.books().unwrap()[0].id;
        a.delete_book(id, true).unwrap();
        assert!(a.books().unwrap().is_empty());
        let a = a.restore_backup(&bk, Some("pw")).unwrap();
        assert_eq!(a.books().unwrap().len(), 1);
        assert!(a.paths.abs(&a.books().unwrap()[0].path).exists());
        assert_eq!(a.settings.value("speed").and_then(|v| v.as_f64()), Some(1.25));
        let _ = root;
    }
}
