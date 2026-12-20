//! Web stories from Archive of Our Own and Syosetu: download one into the library as an EPUB, follow it, and check
//! for new chapters. Pages are fetched slowly and kept on disk, so an interrupted download picks up where it stopped.
pub mod http;
pub mod sites;

use crate::convert::{write_epub, xml_escape, EpubChapter};
use crate::db::Db;
use crate::importer;
use crate::library::now_ms;
use crate::paths::{atomic_write, safe_name, LibraryPaths};
use crate::settings::Settings;
use crate::{err, text, Result};
use http::PoliteHttp;
use rusqlite::params;
use serde::Serialize;
use sha2::{Digest, Sha256};
use sites::{Chapter, Site, StoryMeta};
use std::path::Path;
use std::time::Duration;

#[derive(Clone, Copy)]
pub struct Options { pub allow_adult: bool, pub include_notes: bool }

impl Options {
    pub fn from_settings(s: &Settings, site: Site) -> Self {
        Options { allow_adult: s.bool(if site == Site::Ao3 { "ao3Adult" } else { "syosetuAdult" }), include_notes: s.bool("includeAuthorNotes") }
    }
}

/// Called with (what is happening, done, total).
pub type Progress<'a> = &'a dyn Fn(&str, usize, usize);

fn delay(site: Site) -> Duration { Duration::from_secs(site.delay_secs()) }
fn is_r18(url: &str) -> bool { url.contains("novel18.syosetu.com") }
fn site_of(url: &str) -> Result<Site> { match sites::detect(url) { Some(s) => Ok(s), None => err("This link is not from Archive of Our Own or Syosetu.") } }

fn ao3_page_url(id: &str, full: bool, adult: bool) -> String {
    let q: Vec<&str> = [full.then_some("view_full_work=true"), adult.then_some("view_adult=true")].into_iter().flatten().collect();
    if q.is_empty() { sites::ao3_work_url(id) } else { format!("{}?{}", sites::ao3_work_url(id), q.join("&")) }
}

/// The story's details and every chapter. Slow (it waits between requests), so call it without holding the database. `cached`: reuse pages kept from an earlier request.
pub fn fetch_story(http: &PoliteHttp, url: &str, o: Options, cached: bool, progress: Progress) -> Result<(StoryMeta, Vec<Chapter>)> {
    match site_of(url)? {
        Site::Ao3 => {
            let id = sites::ao3_work_id(url).ok_or_else(|| crate::Error::Msg("Not an AO3 work link.".into()))?;
            progress("Fetching the work", 0, 1);
            let raw = http.get(&ao3_page_url(&id, true, o.allow_adult), delay(Site::Ao3), cached, &[])?;
            sites::ao3_work(&raw, &id, o.allow_adult)
        }
        Site::Syosetu => {
            let code = sites::ncode(url.split_once("syosetu.com").map_or(url, |x| x.1)).ok_or_else(|| crate::Error::Msg("Not a Syosetu story link.".into()))?;
            let r18 = is_r18(url);
            if r18 && !o.allow_adult { return err("This story is in the adult section (novel18). Turn on \"Allow adult stories on Syosetu\" in Settings to download it."); }
            let api = http.get(&sites::syosetu_api_url(&code, r18), Duration::from_secs(1), false, &[])?;
            let meta = sites::syosetu_meta(&api, &code, r18)?;
            let cookie: &[(&str, &str)] = if r18 { &[("Cookie", "over18=yes")] } else { &[] };
            let n = meta.chapters.unwrap_or(0);
            let urls: Vec<String> = if meta.single { vec![meta.url.clone()] } else { (1..=n).map(|i| sites::syosetu_episode_url(&code, i, r18)).collect() };
            let mut chapters = vec![];
            for (i, u) in urls.iter().enumerate() {
                progress("Fetching chapters", i, urls.len());
                chapters.push(sites::syosetu_episode(&http.get(u, delay(Site::Syosetu), cached, cookie)?, &format!("第{}話", i + 1))?);
            }
            Ok((meta, chapters))
        }
    }
}

#[derive(Serialize)]
pub struct Preview { pub meta: Option<StoryMeta>, pub works: Vec<String>, pub existing_book: Option<i64>, pub site: String }

/// What a link is, before downloading: one story, or the works of an AO3 series. Slow, so call it without holding the database.
pub fn preview_remote(http: &PoliteHttp, url: &str, o: Options) -> Result<Preview> {
    let site = site_of(url)?;
    if let Some(series) = sites::ao3_series_id(url).filter(|_| site == Site::Ao3 && sites::ao3_work_id(url).is_none()) {
        let mut works = vec![];
        for page in 1..20 {
            let raw = http.get(&format!("https://archiveofourown.org/series/{series}?page={page}"), delay(site), false, &[])?;
            let (found, more) = sites::ao3_series_page(&raw);
            let before = works.len();
            for w in found { if !works.contains(&w) { works.push(w); } }
            if works.len() == before || !more { break; }
        }
        return Ok(Preview { meta: None, works, existing_book: None, site: site.id().into() });
    }
    let (meta, _) = fetch_story(http, url, o, true, &|_, _, _| {})?;
    Ok(Preview { meta: Some(meta), works: vec![], existing_book: None, site: site.id().into() })
}

/// The book already made from this story link, if any.
pub fn book_of(db: &Db, story_url: &str) -> Option<i64> { db.conn.query_row("SELECT book_id FROM web_sources WHERE url=?", [story_url], |r| r.get(0)).ok().flatten() }

fn chapter_titles_hash<'a>(titles: impl Iterator<Item = &'a str>) -> String { hex::encode(Sha256::digest(titles.collect::<Vec<_>>().join("\u{1}").as_bytes())) }

/// An EPUB of the story: an "About" page, then one file per chapter.
fn build_epub(meta: &StoryMeta, existing: Vec<EpubChapter>, new: &[Chapter], include_notes: bool) -> Result<Vec<u8>> {
    let mut all = vec![];
    let url = xml_escape(&meta.url);
    if existing.is_empty() {
        let mut about = format!("<h2>{}</h2>\n<div class=\"bh-note bh-about\"><p><strong>{}</strong></p>", xml_escape(&meta.title), xml_escape(&meta.author));
        for para in meta.summary.lines().map(str::trim).filter(|l| !l.is_empty()) { about.push_str(&format!("<p>{}</p>", xml_escape(para))); }
        if let Some(r) = &meta.rating { about.push_str(&format!("<p>Rating: {}</p>", xml_escape(r))); }
        if !meta.tags.is_empty() { about.push_str(&format!("<p><small>{}</small></p>", xml_escape(&meta.tags.iter().take(30).cloned().collect::<Vec<_>>().join(" · ")))); }
        about.push_str(&format!("<p><small>Source: {url}</small></p>"));
        if let Some(n) = meta.notes_before.as_ref().filter(|_| include_notes) { about.push_str(&format!("<div class=\"bh-note\">{n}</div>")); }
        all.push(EpubChapter { title: "About this story".into(), body: about + "</div>" });
    } else {
        all.push(EpubChapter { title: "About this story".into(), body: format!("<h2>{}</h2>\n<div class=\"bh-note bh-about\"><p><strong>{}</strong></p><p>{}</p><p><small>Source: {url}</small></p></div>", xml_escape(&meta.title), xml_escape(&meta.author), xml_escape(&meta.summary)) });
    }
    let fresh = existing.is_empty();
    all.extend(existing);
    for c in new {
        let mut body = format!("<h2>{}</h2>\n", xml_escape(&c.title));
        if let Some(n) = c.notes_before.as_ref().filter(|_| include_notes) { body.push_str(&format!("<div class=\"bh-note bh-note-before\">{n}</div>\n")); }
        body.push_str(&c.html);
        if let Some(n) = c.notes_after.as_ref().filter(|_| include_notes) { body.push_str(&format!("\n<div class=\"bh-note bh-note-after\">{n}</div>")); }
        all.push(EpubChapter { title: c.title.clone(), body });
    }
    if let Some(n) = meta.notes_after.as_ref().filter(|_| include_notes && fresh) { all.push(EpubChapter { title: "End notes".into(), body: format!("<h2>End notes</h2><div class=\"bh-note\">{n}</div>") }); }
    write_epub(&meta.title, &meta.author, if meta.language.is_empty() { "en" } else { &meta.language }, &meta.url, &all, None)
}

/// The story chapters of an EPUB made here, without the About and End notes pages, so new ones can be added.
fn read_own_chapters(file: &Path) -> Result<Vec<EpubChapter>> {
    let mut z = zip::ZipArchive::new(std::fs::File::open(file)?)?;
    let opf = text::open_opf(&mut z)?;
    let mut out = vec![];
    for doc in text::spine(&opf) {
        let Ok(bytes) = text::read_zip(&mut z, &doc) else { continue };
        let x = String::from_utf8_lossy(&bytes);
        let title = x.split_once("<title>").and_then(|(_, r)| r.split_once("</title>")).map(|(t, _)| t.replace("&lt;", "<").replace("&gt;", ">").replace("&quot;", "\"").replace("&amp;", "&")).unwrap_or_default();
        let Some((_, rest)) = x.split_once("<body").and_then(|(_, r)| r.split_once('>')) else { continue };
        let body = rest.rsplit_once("</body>").map_or(rest, |b| b.0).to_string();
        if title != "About this story" && title != "End notes" && !title.is_empty() { out.push(EpubChapter { title, body }); }
    }
    Ok(out)
}

fn replace_book_file(db: &Db, paths: &LibraryPaths, book_id: i64, epub: &[u8], summary: &str) -> Result<()> {
    let rel: String = db.conn.query_row("SELECT path FROM books WHERE id=?", [book_id], |r| r.get(0))?;
    let dest = paths.abs(&rel);
    atomic_write(&dest, epub)?;
    db.conn.execute("UPDATE books SET hash=?, size=?, description=CASE WHEN ?<>'' THEN ? ELSE description END WHERE id=?",
        params![importer::content_hash(&dest)?, epub.len() as i64, summary, summary, book_id])?;
    Ok(())
}

#[derive(Debug, Serialize)]
pub struct Downloaded { pub book_id: i64, pub chapters: usize, pub title: String }

/// Puts a fetched story in the library, as a new book or, for a story downloaded before, over the book it made then
/// (reading progress and notes stay).
pub fn save_story(db: &Db, paths: &LibraryPaths, meta: &StoryMeta, chapters: &[Chapter], o: Options, follow: bool, auto_audio: bool) -> Result<Downloaded> {
    if chapters.is_empty() { return err("No chapters found."); }
    let site = Site::from_id(&meta.site).ok_or_else(|| crate::Error::Msg("Unknown site.".into()))?;
    let epub = build_epub(meta, vec![], chapters, o.include_notes)?;
    let known: Option<i64> = db.conn.query_row("SELECT book_id FROM web_sources WHERE url=?", [&meta.url], |r| r.get(0)).ok().flatten()
        .filter(|b| db.conn.query_row("SELECT 1 FROM books WHERE id=?", [b], |_| Ok(())).is_ok());
    let book_id = match known {
        Some(b) => { replace_book_file(db, paths, b, &epub, &meta.summary)?; b }
        None => {
            let tmp = paths.cache().join("web").join(format!("{}.epub", safe_name(&meta.title, 80)));
            atomic_write(&tmp, &epub)?;
            let r = importer::import_file(db, paths, &tmp, now_ms());
            let _ = std::fs::remove_file(&tmp);
            let id = r?.id;
            db.conn.execute("UPDATE books SET description=?, series=?, series_index=?, language=? WHERE id=?", params![meta.summary, meta.series, meta.series_index, meta.language, id])?;
            id
        }
    };
    let titles = chapters.iter().map(|c| c.title.as_str());
    db.conn.execute(
        "INSERT INTO web_sources(book_id,site,url,remote_id,followed,auto_audio,include_notes,last_check,last_remote_update,chapter_count,chapter_hash,status,meta) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)
         ON CONFLICT(url) DO UPDATE SET book_id=excluded.book_id, followed=excluded.followed, auto_audio=excluded.auto_audio, include_notes=excluded.include_notes, last_check=excluded.last_check,
           last_remote_update=excluded.last_remote_update, chapter_count=excluded.chapter_count, chapter_hash=excluded.chapter_hash, status=excluded.status, meta=excluded.meta",
        params![book_id, site.id(), meta.url, meta.remote_id, follow as i64, auto_audio as i64, o.include_notes as i64, now_ms(), meta.updated, chapters.len() as i64, chapter_titles_hash(titles), if meta.complete { "complete" } else { "ongoing" }, serde_json::json!({ "site": site.label() }).to_string()],
    )?;
    let source_id: i64 = db.conn.query_row("SELECT id FROM web_sources WHERE url=?", [&meta.url], |r| r.get(0))?;
    db.conn.execute("UPDATE books SET source_id=? WHERE id=?", [source_id, book_id])?;
    Ok(Downloaded { book_id, chapters: chapters.len(), title: meta.title.clone() })
}

#[derive(Debug, Serialize)]
pub struct SourceRow { pub id: i64, pub book_id: Option<i64>, pub title: Option<String>, pub site: String, pub url: String, pub followed: bool, pub auto_audio: bool, pub include_notes: bool, pub last_check: Option<i64>, pub chapters: i64, pub status: Option<String> }

pub fn sources(db: &Db) -> Result<Vec<SourceRow>> {
    let mut st = db.conn.prepare("SELECT s.id,s.book_id,b.title,s.site,s.url,COALESCE(s.followed,0),COALESCE(s.auto_audio,0),COALESCE(s.include_notes,0),s.last_check,COALESCE(s.chapter_count,0),s.status FROM web_sources s LEFT JOIN books b ON b.id=s.book_id ORDER BY s.id DESC")?;
    let rows = st.query_map([], |r| Ok(SourceRow { id: r.get(0)?, book_id: r.get(1)?, title: r.get(2)?, site: r.get(3)?, url: r.get(4)?, followed: r.get::<_, i64>(5)? == 1, auto_audio: r.get::<_, i64>(6)? == 1, include_notes: r.get::<_, i64>(7)? == 1, last_check: r.get(8)?, chapters: r.get(9)?, status: r.get(10)? }))?.collect::<std::result::Result<Vec<_>, _>>()?;
    Ok(rows)
}

pub fn set_follow(db: &Db, id: i64, followed: bool, auto_audio: bool, include_notes: bool) -> Result<()> {
    db.conn.execute("UPDATE web_sources SET followed=?,auto_audio=?,include_notes=? WHERE id=?", params![followed as i64, auto_audio as i64, include_notes as i64, id])?;
    Ok(())
}

/// Followed stories not checked within `hours`, or never.
pub fn due(db: &Db, hours: i64, now: i64) -> Result<Vec<i64>> {
    let mut st = db.conn.prepare("SELECT id FROM web_sources WHERE followed=1 AND book_id IS NOT NULL AND (last_check IS NULL OR last_check<? OR status='new')")?;
    let rows = st.query_map([now - hours * 3_600_000], |r| r.get(0))?.collect::<std::result::Result<Vec<_>, _>>()?;
    Ok(rows)
}

/// Checking a followed story for new chapters takes three steps so the slow one (fetching) can run without holding the
/// database: `plan_update`, `fetch_update`, `finish_update`.
pub struct UpdatePlan { source_id: i64, book_id: i64, book_path: String, title: String, site: Site, url: String, remote_id: String, o: Options, old_count: usize, last_update: Option<String> }

pub fn plan_update(db: &Db, settings: &Settings, source_id: i64) -> Result<UpdatePlan> {
    let (book_id, site_id, url, remote_id, notes, old_count, last_update): (Option<i64>, String, String, String, bool, usize, Option<String>) =
        db.conn.query_row("SELECT book_id,site,url,COALESCE(remote_id,''),COALESCE(include_notes,0),COALESCE(chapter_count,0),last_remote_update FROM web_sources WHERE id=?", [source_id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get::<_, i64>(4)? == 1, r.get::<_, i64>(5)? as usize, r.get(6)?)))?;
    let Some(site) = Site::from_id(&site_id) else { return err("This story's site is not supported.") };
    let gone = || crate::Error::Msg("This story is no longer in the library.".into());
    let book_id = book_id.ok_or_else(gone)?;
    let (book_path, title) = db.conn.query_row("SELECT path,title FROM books WHERE id=?", [book_id], |r| Ok((r.get(0)?, r.get(1)?))).map_err(|_| gone())?;
    Ok(UpdatePlan { source_id, book_id, book_path, title, site, url, remote_id, o: Options { include_notes: notes, ..Options::from_settings(settings, site) }, old_count, last_update })
}

pub enum Found { Nothing(&'static str), New { meta: Box<StoryMeta>, existing: Vec<EpubChapter>, new: Vec<Chapter>, status: &'static str } }

pub fn fetch_update(http: &PoliteHttp, paths: &LibraryPaths, p: &UpdatePlan, progress: Progress) -> Result<Found> {
    progress("Checking for new chapters", 0, 1);
    let (site, o) = (p.site, p.o);
    let (remote_count, updated, complete) = match site {
        Site::Ao3 => sites::ao3_check(&http.get(&ao3_page_url(&p.remote_id, false, o.allow_adult), delay(site), false, &[])?, o.allow_adult)?,
        Site::Syosetu => sites::syosetu_check(&http.get(&sites::syosetu_api_url(&p.remote_id, is_r18(&p.url)), Duration::from_secs(1), false, &[])?)?,
    };
    let status = if complete { "complete" } else { "ongoing" };
    if remote_count <= p.old_count && updated == p.last_update { return Ok(Found::Nothing(status)); }
    let (meta, new, existing) = match site {
        // AO3 gives the whole work in one request, so every chapter is rebuilt and author edits come along.
        Site::Ao3 => { http.forget(&[ao3_page_url(&p.remote_id, true, o.allow_adult)]); let (m, c) = fetch_story(http, &p.url, o, false, progress)?; (m, c, vec![]) }
        Site::Syosetu => {
            let existing = read_own_chapters(&paths.abs(&p.book_path))?;
            let (code, r18) = (p.remote_id.as_str(), is_r18(&p.url));
            let meta = sites::syosetu_meta(&http.get(&sites::syosetu_api_url(code, r18), Duration::from_secs(1), false, &[])?, code, r18)?;
            let cookie: &[(&str, &str)] = if r18 { &[("Cookie", "over18=yes")] } else { &[] };
            let mut fresh = vec![];
            for n in existing.len() + 1..=remote_count {
                progress("New chapter", n, remote_count);
                fresh.push(sites::syosetu_episode(&http.get(&sites::syosetu_episode_url(code, n, r18), delay(site), true, cookie)?, &format!("第{n}話"))?);
            }
            (meta, fresh, existing)
        }
    };
    if new.is_empty() { return Ok(Found::Nothing(status)); }
    Ok(Found::New { meta: Box::new(meta), existing, new, status })
}

/// Records the check, and rewrites the book when there is something new. Returns a sentence for the user.
pub fn finish_update(db: &Db, paths: &LibraryPaths, p: UpdatePlan, found: Found) -> Result<String> {
    match found {
        Found::Nothing(status) => {
            db.conn.execute("UPDATE web_sources SET last_check=?, status=? WHERE id=?", params![now_ms(), status, p.source_id])?;
            Ok("No new chapters.".into())
        }
        Found::New { meta, existing, new, status } => apply_update(db, paths, p.source_id, p.book_id, &p.title, &meta, existing, &new, p.o.include_notes, p.old_count, status),
    }
}

/// Rewrites a story's book with its new chapters and records what the site said.
#[allow(clippy::too_many_arguments)]
fn apply_update(db: &Db, paths: &LibraryPaths, source_id: i64, book_id: i64, title: &str, meta: &StoryMeta, existing: Vec<EpubChapter>, new: &[Chapter], notes: bool, old_count: usize, status: &str) -> Result<String> {
    let total = existing.len() + new.len();
    let added = total as i64 - old_count as i64;
    let titles: Vec<String> = existing.iter().map(|c| c.title.clone()).chain(new.iter().map(|c| c.title.clone())).collect();
    replace_book_file(db, paths, book_id, &build_epub(meta, existing, new, notes)?, &meta.summary)?;
    db.conn.execute("UPDATE web_sources SET last_check=?,last_remote_update=?,chapter_count=?,chapter_hash=?,status=? WHERE id=?",
        params![now_ms(), meta.updated, total as i64, chapter_titles_hash(titles.iter().map(String::as_str)), status, source_id])?;
    if added > 0 { db.conn.execute("UPDATE books SET has_new_chapters=1, finished=0 WHERE id=?", [book_id])?; }
    Ok(match added { 0 => format!("{title} was updated."), 1 => format!("{title}: 1 new chapter."), n => format!("{title}: {n} new chapters.") })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn story(n: usize) -> (StoryMeta, Vec<Chapter>) {
        let meta = StoryMeta { site: "syosetu".into(), remote_id: "n1234ab".into(), url: "https://ncode.syosetu.com/n1234ab/".into(), title: "月の話".into(), author: "作者".into(), summary: "あらすじ".into(), language: "ja".into(), updated: Some("2026-01-01".into()), ..Default::default() };
        (meta, (1..=n).map(|i| Chapter { title: format!("第{i}話"), html: format!("<p>本文{i}</p>"), notes_before: Some("<p>前書き</p>".into()), notes_after: None }).collect())
    }

    fn setup() -> (tempfile::TempDir, Db, LibraryPaths) {
        let d = tempfile::tempdir().unwrap();
        let p = LibraryPaths::new(d.path());
        p.ensure().unwrap();
        (d, Db::open(":memory:").unwrap(), p)
    }

    const OPT: Options = Options { allow_adult: false, include_notes: false };

    #[test]
    fn a_story_becomes_a_readable_book_and_the_same_story_again_replaces_it_in_place() {
        let (_d, db, p) = setup();
        let (meta, ch) = story(2);
        let first = save_story(&db, &p, &meta, &ch, OPT, true, false).unwrap();
        let book = |id: i64| db.conn.query_row("SELECT title,language,format,has_new_chapters FROM books WHERE id=?", [id], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?, r.get::<_, String>(2)?, r.get::<_, i64>(3)?))).unwrap();
        assert_eq!(book(first.book_id), ("月の話".into(), "ja".into(), "epub".into(), 0));
        // The text extractor (which audio uses) sees the chapters but not the "About" page text as a chapter of the story.
        let rel: String = db.conn.query_row("SELECT path FROM books WHERE id=?", [first.book_id], |r| r.get(0)).unwrap();
        let chapters = text::extract(&p.abs(&rel)).unwrap();
        assert!(chapters.iter().any(|c| c.text.contains("本文2")) && !chapters.iter().any(|c| c.text.contains("前書き")));

        let (meta3, ch3) = story(3);
        let again = save_story(&db, &p, &meta3, &ch3, Options { include_notes: true, ..OPT }, true, false).unwrap();
        assert_eq!(again.book_id, first.book_id);
        assert_eq!(db.conn.query_row("SELECT COUNT(*) FROM books", [], |r| r.get::<_, i64>(0)).unwrap(), 1);
        let s = sources(&db).unwrap();
        assert_eq!((s.len(), s[0].chapters, s[0].followed, s[0].title.as_deref()), (1, 3, true, Some("月の話")));
        assert!(save_story(&db, &p, &meta, &[], OPT, false, false).is_err());
    }

    #[test]
    fn new_chapters_are_added_after_the_old_ones_without_fetching_them_again() {
        let (_d, db, p) = setup();
        let (meta, ch) = story(2);
        let d = save_story(&db, &p, &meta, &ch, OPT, true, false).unwrap();
        let sid: i64 = db.conn.query_row("SELECT id FROM web_sources", [], |r| r.get(0)).unwrap();
        let rel: String = db.conn.query_row("SELECT path FROM books WHERE id=?", [d.book_id], |r| r.get(0)).unwrap();
        db.conn.execute("UPDATE books SET finished=1", []).unwrap();

        let existing = read_own_chapters(&p.abs(&rel)).unwrap();
        assert_eq!(existing.iter().map(|c| c.title.as_str()).collect::<Vec<_>>(), ["第1話", "第2話"]);
        let (m3, c3) = story(3);
        let msg = apply_update(&db, &p, sid, d.book_id, "月の話", &m3, existing, &c3[2..], false, 2, "ongoing").unwrap();
        assert_eq!(msg, "月の話: 1 new chapter.");
        let titles: Vec<String> = read_own_chapters(&p.abs(&rel)).unwrap().into_iter().map(|c| c.title).collect();
        assert_eq!(titles, ["第1話", "第2話", "第3話"]);
        let (flag, fin): (i64, i64) = db.conn.query_row("SELECT has_new_chapters,finished FROM books WHERE id=?", [d.book_id], |r| Ok((r.get(0)?, r.get(1)?))).unwrap();
        assert_eq!((flag, fin), (1, 0));
        let chapters = text::extract(&p.abs(&rel)).unwrap();
        assert!(chapters.iter().any(|c| c.text.contains("本文3")) && chapters.iter().any(|c| c.text.contains("本文1")));
    }

    #[test]
    fn followed_stories_are_due_after_the_interval_only() {
        let (_d, db, p) = setup();
        let (meta, ch) = story(1);
        save_story(&db, &p, &meta, &ch, OPT, false, false).unwrap();
        let id = sources(&db).unwrap()[0].id;
        assert!(due(&db, 24, now_ms()).unwrap().is_empty(), "not followed");
        set_follow(&db, id, true, false, false).unwrap();
        assert!(due(&db, 24, now_ms()).unwrap().is_empty(), "just checked");
        assert_eq!(due(&db, 24, now_ms() + 25 * 3_600_000).unwrap(), [id]);
    }
}
