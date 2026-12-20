//! Adds books to the library: detects the format, reads title/author/cover, de-duplicates by content hash,
//! copies the file into `books/<author>/<title>/` and inserts the row (same layout as the mobile app).
use crate::db::Db;
use crate::paths::{atomic_write, safe_name, LibraryPaths};
use crate::{err, Result};
use lofty::prelude::*;
use quick_xml::events::Event;
use quick_xml::Reader;
use sha2::{Digest, Sha256};
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};

#[derive(Debug, Default, Clone)]
pub struct Meta {
    pub title: String,
    pub author: String,
    pub language: String,
    pub description: Option<String>,
    pub series: Option<String>,
    pub cover: Option<Vec<u8>>,
}

#[derive(Debug)]
pub struct Imported {
    pub id: i64,
    pub duplicate: bool,
}

/// Same value the mobile app stores: sha256(size as u64 BE + first ≤1 MiB + last ≤1 MiB).
pub fn content_hash(path: &Path) -> Result<String> {
    const CHUNK: u64 = 1 << 20;
    let mut f = std::fs::File::open(path)?;
    let size = f.metadata()?.len();
    let mut h = Sha256::new();
    h.update(size.to_be_bytes());
    let mut buf = vec![0u8; CHUNK.min(size) as usize];
    f.read_exact(&mut buf)?;
    h.update(&buf);
    if size > CHUNK {
        let tail = (size - CHUNK).min(CHUNK) as usize;
        let mut b = vec![0u8; tail];
        f.seek(SeekFrom::End(-(tail as i64)))?;
        f.read_exact(&mut b)?;
        h.update(&b);
    }
    Ok(hex::encode(h.finalize()))
}

fn ext(p: &Path) -> String {
    p.extension().and_then(|e| e.to_str()).unwrap_or("").to_ascii_lowercase()
}

/// (format name stored in the database, kind)
pub fn detect(p: &Path) -> Option<(&'static str, &'static str)> {
    Some(match ext(p).as_str() {
        "epub" => ("epub", "ebook"), "pdf" => ("pdf", "ebook"), "fb2" => ("fb2", "ebook"), "fbz" => ("fbz", "ebook"),
        "mobi" | "prc" => ("mobi", "ebook"), "azw3" | "azw" => ("azw3", "ebook"), "cbz" => ("cbz", "ebook"),
        "txt" => ("txt", "ebook"), "md" => ("md", "ebook"), "html" | "htm" => ("html", "ebook"),
        "m4b" | "m4a" => ("m4b", "audio"), "mp3" => ("mp3", "audio"),
        _ => return None,
    })
}

fn xml_text_of(xml: &str, local: &[u8]) -> Option<String> {
    let mut r = Reader::from_str(xml);
    let mut inside = false;
    let mut s = String::new();
    loop {
        match r.read_event() {
            Ok(Event::Start(e)) if e.local_name().as_ref() == local => { inside = true; s.clear(); }
            Ok(Event::Text(t)) if inside => s.push_str(&t.unescape().unwrap_or_default()),
            Ok(Event::End(e)) if e.local_name().as_ref() == local && inside => { let t = s.trim().to_string(); return if t.is_empty() { None } else { Some(t) }; }
            Ok(Event::Eof) | Err(_) => return None,
            _ => {}
        }
    }
}

fn epub_meta(p: &Path) -> Result<Meta> {
    let mut z = zip::ZipArchive::new(std::fs::File::open(p)?)?;
    let opf = crate::text::open_opf(&mut z)?;
    let mut m = Meta {
        title: xml_text_of(&opf.xml, b"title").unwrap_or_default(),
        author: xml_text_of(&opf.xml, b"creator").unwrap_or_default(),
        language: xml_text_of(&opf.xml, b"language").unwrap_or_default(),
        description: xml_text_of(&opf.xml, b"description"),
        ..Default::default()
    };
    // Cover: <item properties="cover-image"> or <meta name="cover" content="id">.
    let mut r = Reader::from_str(&opf.xml);
    let (mut items, mut cover_id) = (vec![], None::<String>);
    loop {
        match r.read_event() {
            Ok(Event::Empty(e)) | Ok(Event::Start(e)) => {
                let a = |k: &str| e.attributes().flatten().find(|x| x.key.as_ref() == k.as_bytes()).map(|x| String::from_utf8_lossy(&x.value).into_owned());
                match e.local_name().as_ref() {
                    b"item" => items.push((a("id").unwrap_or_default(), a("href").unwrap_or_default(), a("properties").unwrap_or_default())),
                    b"meta" => {
                        if a("name").as_deref() == Some("cover") { cover_id = a("content"); }
                        if a("name").as_deref() == Some("calibre:series") { m.series = a("content"); }
                    }
                    _ => {}
                }
            }
            Ok(Event::Eof) | Err(_) => break,
            _ => {}
        }
    }
    let href = items.iter().find(|i| i.2.split(' ').any(|p| p == "cover-image")).or_else(|| items.iter().find(|i| Some(&i.0) == cover_id.as_ref())).map(|i| i.1.clone());
    if let Some(h) = href {
        let name = crate::text::join_href(&opf.path, &h);
        if let Ok(mut f) = z.by_name(&name) { let mut v = vec![]; f.read_to_end(&mut v)?; m.cover = Some(v); }
    }
    Ok(m)
}

fn fb2_meta(bytes: &[u8]) -> Meta {
    let s = String::from_utf8_lossy(bytes);
    let head = s.split("</description>").next().unwrap_or("");
    let first = xml_text_of(head, b"first-name").unwrap_or_default();
    let last = xml_text_of(head, b"last-name").unwrap_or_default();
    Meta { title: xml_text_of(head, b"book-title").unwrap_or_default(), author: format!("{first} {last}").trim().to_string(), language: xml_text_of(head, b"lang").unwrap_or_default(), ..Default::default() }
}

fn pdf_meta(p: &Path) -> Meta {
    let mut m = Meta::default();
    if let Ok(d) = lopdf::Document::load(p) {
        if let Ok(lopdf::Object::Reference(id)) = d.trailer.get(b"Info") {
            if let Ok(info) = d.get_dictionary(*id) {
                let get = |k: &[u8]| info.get(k).ok().and_then(|o| o.as_str().ok()).map(|b| if b.starts_with(&[0xFE, 0xFF]) { String::from_utf16_lossy(&b[2..].chunks(2).map(|c| u16::from_be_bytes([c[0], *c.get(1).unwrap_or(&0)])).collect::<Vec<_>>()) } else { String::from_utf8_lossy(b).into_owned() }).unwrap_or_default();
                m.title = get(b"Title");
                m.author = get(b"Author");
            }
        }
    }
    m
}

fn mobi_meta(p: &Path) -> Result<Meta> {
    let m = mobi::Mobi::from_path(p).map_err(|e| crate::Error::Msg(format!("MOBI: {e}")))?;
    Ok(Meta { title: m.title(), author: m.author().unwrap_or_default(), language: format!("{:?}", m.language()).to_ascii_lowercase().chars().take(2).collect(), description: m.description(), cover: m.image_records().first().map(|r| r.content.to_vec()), ..Default::default() })
}

fn cbz_meta(p: &Path) -> Result<Meta> {
    let mut z = zip::ZipArchive::new(std::fs::File::open(p)?)?;
    let mut names: Vec<String> = (0..z.len()).filter_map(|i| z.by_index(i).ok().map(|f| f.name().to_string())).filter(|n| matches!(ext(Path::new(n)).as_str(), "jpg" | "jpeg" | "png" | "webp")).collect();
    names.sort_by(|a, b| natural(a, b));
    let cover = match names.first() { Some(n) => { let mut v = vec![]; z.by_name(n)?.read_to_end(&mut v)?; Some(v) } None => None };
    Ok(Meta { cover, ..Default::default() })
}

pub struct Tags { pub title: Option<String>, pub album: Option<String>, pub artist: Option<String>, pub cover: Option<Vec<u8>>, pub duration_ms: u64 }

pub fn read_tags(p: &Path) -> Tags {
    use lofty::file::TaggedFileExt;
    let Ok(f) = lofty::read_from_path(p) else { return Tags { title: None, album: None, artist: None, cover: None, duration_ms: 0 } };
    let tag = f.primary_tag().or_else(|| f.first_tag());
    Tags {
        title: tag.and_then(|t| t.title().map(|s| s.to_string())),
        album: tag.and_then(|t| t.album().map(|s| s.to_string())),
        artist: tag.and_then(|t| t.artist().map(|s| s.to_string())),
        cover: tag.and_then(|t| t.pictures().first().map(|p| p.data().to_vec())),
        duration_ms: f.properties().duration().as_millis() as u64,
    }
}

/// "ch2" sorts before "ch10".
pub fn natural(a: &str, b: &str) -> std::cmp::Ordering {
    fn chunks(s: &str) -> Vec<(bool, String)> {
        let mut v: Vec<(bool, String)> = vec![];
        for c in s.to_lowercase().chars() {
            let d = c.is_ascii_digit();
            match v.last_mut() { Some((k, t)) if *k == d => t.push(c), _ => v.push((d, c.to_string())) }
        }
        v
    }
    let (x, y) = (chunks(a), chunks(b));
    for (p, q) in x.iter().zip(&y) {
        let o = if p.0 && q.0 { p.1.trim_start_matches('0').len().cmp(&q.1.trim_start_matches('0').len()).then(p.1.trim_start_matches('0').cmp(q.1.trim_start_matches('0'))) } else { p.1.cmp(&q.1) };
        if o != std::cmp::Ordering::Equal { return o; }
    }
    x.len().cmp(&y.len())
}

fn image_ext(b: &[u8]) -> &'static str {
    if b.starts_with(&[0x89, b'P']) { "png" } else if b.starts_with(b"RIFF") { "webp" } else { "jpg" }
}

fn unique(p: PathBuf) -> PathBuf {
    if !p.exists() { return p; }
    let (stem, e) = (p.file_stem().unwrap().to_string_lossy().into_owned(), p.extension().map(|e| format!(".{}", e.to_string_lossy())).unwrap_or_default());
    (2..).map(|n| p.with_file_name(format!("{stem} ({n}){e}"))).find(|c| !c.exists()).unwrap()
}

fn existing(db: &Db, hash: &str) -> Result<Option<i64>> {
    Ok(db.conn.query_row("SELECT id FROM books WHERE hash=?", [hash], |r| r.get(0)).map(Some).or_else(|e| if matches!(e, rusqlite::Error::QueryReturnedNoRows) { Ok(None) } else { Err(e) })?)
}

fn store_cover(paths: &LibraryPaths, hash: &str, bytes: &[u8]) -> Result<String> {
    let p = paths.cache().join("covers").join(format!("{}.{}", &hash[..16], image_ext(bytes)));
    atomic_write(&p, bytes)?;
    Ok(paths.rel(&p))
}

/// Imports one file. A file already in the library (same content hash) is reported as a duplicate.
pub fn import_file(db: &Db, paths: &LibraryPaths, src: &Path, now_ms: i64) -> Result<Imported> {
    let name = src.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    let Some((mut format, kind)) = detect(src) else { return err(format!("{name}: unsupported file type.")) };
    if matches!(ext(src).as_str(), "azw" | "azw3" | "mobi") {
        let mut head = [0u8; 68];
        let n = std::fs::File::open(src)?.read(&mut head)?;
        if n >= 68 && &head[60..68] == b"KFX " { return err(format!("{name} is a KFX file, which can't be read. Convert it to EPUB with Calibre.")); }
    }
    let hash = content_hash(src)?;
    if let Some(id) = existing(db, &hash)? { return Ok(Imported { id, duplicate: true }); }
    let base = src.file_stem().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    let mut converted: Option<Vec<u8>> = None;
    let mut m = match ext(src).as_str() {
        "txt" | "md" => {
            let bytes = std::fs::read(src)?;
            converted = Some(crate::convert::text_to_epub(&bytes, &base, "Unknown", "", ext(src) == "md")?);
            Meta { title: base.clone(), ..Default::default() }
        }
        "html" | "htm" => {
            let (title, epub) = crate::convert::html_to_epub(&std::fs::read(src)?, &base, "Unknown", "")?;
            converted = Some(epub);
            Meta { title, ..Default::default() }
        }
        "epub" => epub_meta(src)?,
        "mobi" | "azw" | "azw3" | "prc" => mobi_meta(src)?,
        "fb2" => fb2_meta(&std::fs::read(src)?),
        "pdf" => pdf_meta(src),
        "cbz" => cbz_meta(src)?,
        "m4b" | "m4a" | "mp3" => { let t = read_tags(src); Meta { title: t.album.or(t.title).unwrap_or_default(), author: t.artist.unwrap_or_default(), cover: t.cover, ..Default::default() } }
        _ => Meta::default(),
    };
    if m.title.trim().is_empty() { m.title = base; }
    if m.author.trim().is_empty() { m.author = "Unknown".into(); }
    let dir = paths.books().join(safe_name(&m.author, 60)).join(safe_name(&m.title, 80));
    std::fs::create_dir_all(&dir)?;
    let dest = match &converted {
        // A converted file is stored as an EPUB, and the original is kept beside it.
        Some(epub) => {
            format = "epub";
            let dest = unique(dir.join(format!("{}.epub", safe_name(&m.title, 80))));
            atomic_write(&dest, epub)?;
            std::fs::copy(src, unique(dir.join(format!("original.{}", ext(src)))))?;
            dest
        }
        None => {
            let dest = unique(dir.join(format!("{}.{}", safe_name(&m.title, 80), ext(src))));
            std::fs::copy(src, &dest)?;
            dest
        }
    };
    let cover = m.cover.as_deref().filter(|c| !c.is_empty()).map(|c| store_cover(paths, &hash, c)).transpose()?;
    let size = std::fs::metadata(&dest)?.len() as i64;
    db.conn.execute(
        "INSERT INTO books(hash,title,author,language,format,kind,path,cover,series,description,added_at,size) VALUES(?,?,?,?,?,?,?,?,?,?,?,?)",
        rusqlite::params![hash, m.title.trim(), m.author.trim(), m.language.split('-').next().unwrap_or("").to_lowercase(), format, kind, paths.rel(&dest), cover, m.series, m.description, now_ms, size],
    )?;
    let id = db.conn.last_insert_rowid();
    if kind == "audio" { register_audiobook(db, paths, id, &dest, &m.title, cover.as_deref(), now_ms)?; }
    Ok(Imported { id, duplicate: false })
}

fn register_audiobook(db: &Db, paths: &LibraryPaths, book_id: i64, file: &Path, title: &str, cover: Option<&str>, now: i64) -> Result<()> {
    let dur = read_tags(file).duration_ms as i64;
    let chapters = serde_json::json!([{ "title": title, "startMs": 0, "durationMs": dur, "file": paths.rel(file) }]);
    db.conn.execute(
        "INSERT INTO audiobooks(book_id,path,title,duration_ms,chapters,generated,cover,updated_at) VALUES(?,?,?,?,?,0,?,?)",
        rusqlite::params![book_id, paths.rel(file), title, dur, chapters.to_string(), cover, now],
    )?;
    Ok(())
}

/// A folder of audio files becomes one audiobook, one chapter per file in natural order.
pub fn import_audio_folder(db: &Db, paths: &LibraryPaths, folder: &Path, now_ms: i64) -> Result<Imported> {
    let mut files: Vec<PathBuf> = std::fs::read_dir(folder)?.flatten().map(|e| e.path()).filter(|p| p.is_file() && matches!(ext(p).as_str(), "mp3" | "m4a" | "aac" | "ogg" | "opus")).collect();
    if files.is_empty() { return err("No audio files in that folder."); }
    files.sort_by(|a, b| natural(&a.file_name().unwrap().to_string_lossy(), &b.file_name().unwrap().to_string_lossy()));
    let first = read_tags(&files[0]);
    let title = first.album.clone().unwrap_or_else(|| folder.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default());
    let hash = content_hash(&files[0])?;
    if let Some(id) = existing(db, &hash)? { return Ok(Imported { id, duplicate: true }); }
    let cover = match first.cover.as_deref() {
        Some(c) => Some(store_cover(paths, &hash, c)?),
        None => std::fs::read_dir(folder)?.flatten().map(|e| e.path()).find(|p| matches!(ext(p).as_str(), "jpg" | "jpeg" | "png")).map(|p| paths.rel(&p)),
    };
    let size: u64 = files.iter().filter_map(|f| std::fs::metadata(f).ok()).map(|m| m.len()).sum();
    db.conn.execute(
        "INSERT INTO books(hash,title,author,language,format,kind,path,cover,added_at,size) VALUES(?,?,?,?,?,?,?,?,?,?)",
        rusqlite::params![hash, title, first.artist.unwrap_or_else(|| "Unknown".into()), "", "mp3dir", "audio", paths.rel(folder), cover, now_ms, size as i64],
    )?;
    let id = db.conn.last_insert_rowid();
    let (mut chapters, mut start) = (vec![], 0u64);
    for f in &files {
        let t = read_tags(f);
        chapters.push(serde_json::json!({ "title": t.title.unwrap_or_else(|| f.file_stem().unwrap().to_string_lossy().into_owned()), "startMs": start, "durationMs": t.duration_ms, "file": paths.rel(f) }));
        start += t.duration_ms;
    }
    db.conn.execute(
        "INSERT INTO audiobooks(book_id,path,title,duration_ms,chapters,generated,cover,updated_at) VALUES(?,?,?,?,?,0,?,?)",
        rusqlite::params![id, paths.rel(folder), title, start as i64, serde_json::Value::Array(chapters).to_string(), cover, now_ms],
    )?;
    Ok(Imported { id, duplicate: false })
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use std::io::Write;

    fn zip_of(files: &[(&str, &[u8])]) -> Vec<u8> {
        let mut z = zip::ZipWriter::new(std::io::Cursor::new(vec![]));
        for (n, b) in files { z.start_file(*n, zip::write::SimpleFileOptions::default()).unwrap(); z.write_all(b).unwrap(); }
        z.finish().unwrap().into_inner()
    }

    pub(crate) fn tiny_epub() -> Vec<u8> {
        zip_of(&[
            ("mimetype", b"application/epub+zip"),
            ("META-INF/container.xml", br#"<container><rootfiles><rootfile full-path="OEBPS/content.opf"/></rootfiles></container>"#),
            ("OEBPS/content.opf", br#"<package xmlns:dc="http://purl.org/dc/elements/1.1/"><metadata><dc:title>Tiny Book</dc:title><dc:creator>Ann Author</dc:creator><dc:language>en-GB</dc:language><meta name="cover" content="c"/></metadata>
              <manifest><item id="c" href="cover.png" media-type="image/png"/><item id="a" href="a.xhtml" media-type="application/xhtml+xml"/><item id="b" href="b.xhtml" media-type="application/xhtml+xml"/></manifest>
              <spine><itemref idref="b"/><itemref idref="a"/></spine></package>"#),
            ("OEBPS/cover.png", &[0x89, b'P', b'N', b'G']),
            ("OEBPS/a.xhtml", b"<html><body><h1>Second</h1><p>World.</p></body></html>"),
            ("OEBPS/b.xhtml", b"<html><body><h1>First</h1><p>Hello.</p></body></html>"),
        ])
    }

    #[test]
    fn epub_import_dedupes_and_extracts_in_spine_order() {
        let d = tempfile::tempdir().unwrap();
        let paths = LibraryPaths::new(d.path().join("lib"));
        paths.ensure().unwrap();
        let db = Db::open(paths.meta().join("bookheaven.db")).unwrap();
        let src = d.path().join("tiny.epub");
        std::fs::write(&src, tiny_epub()).unwrap();
        let a = import_file(&db, &paths, &src, 1).unwrap();
        assert!(!a.duplicate);
        assert!(import_file(&db, &paths, &src, 2).unwrap().duplicate);
        let (title, author, lang, path, cover): (String, String, String, String, Option<String>) = db.conn.query_row("SELECT title,author,language,path,cover FROM books", [], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?))).unwrap();
        assert_eq!((title.as_str(), author.as_str(), lang.as_str()), ("Tiny Book", "Ann Author", "en"));
        assert!(paths.abs(&path).exists() && paths.abs(&cover.unwrap()).exists());
        let ch = crate::text::extract(&paths.abs(&path)).unwrap();
        assert_eq!(ch.iter().map(|c| (c.title.as_str(), c.text.as_str())).collect::<Vec<_>>(), [("First", "First\n\nHello."), ("Second", "Second\n\nWorld.")]);
    }

    #[test]
    fn text_and_html_files_are_stored_as_epubs() {
        let d = tempfile::tempdir().unwrap();
        let paths = LibraryPaths::new(d.path().join("lib"));
        paths.ensure().unwrap();
        let db = Db::open(paths.meta().join("bookheaven.db")).unwrap();
        std::fs::write(d.path().join("story.txt"), "Chapter 1\n\nHello.\n\nChapter 2\n\nBye.").unwrap();
        std::fs::write(d.path().join("page.html"), "<title>Page</title><body><p>Hi</p></body>").unwrap();
        for f in ["story.txt", "page.html"] { import_file(&db, &paths, &d.path().join(f), 1).unwrap(); }
        let rows: Vec<(String, String, String)> = db.conn.prepare("SELECT title,format,path FROM books ORDER BY id").unwrap().query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?))).unwrap().map(|r| r.unwrap()).collect();
        assert_eq!((rows[0].0.as_str(), rows[0].1.as_str(), rows[1].0.as_str()), ("story", "epub", "Page"));
        assert_eq!(crate::text::extract(&paths.abs(&rows[0].2)).unwrap().len(), 2);
        assert!(paths.abs(&rows[0].2).with_file_name("original.txt").exists());
    }

    #[test]
    fn natural_order_and_hash() {
        let mut v = vec!["ch10.mp3", "ch2.mp3", "ch1.mp3"];
        v.sort_by(|a, b| natural(a, b));
        assert_eq!(v, ["ch1.mp3", "ch2.mp3", "ch10.mp3"]);
        let d = tempfile::tempdir().unwrap();
        std::fs::write(d.path().join("a"), b"abc").unwrap();
        // sha256(size u64 BE + all bytes) for a file under 1 MiB
        assert_eq!(content_hash(&d.path().join("a")).unwrap(), hex::encode(Sha256::digest([&3u64.to_be_bytes()[..], b"abc"].concat())));
    }

    #[test]
    fn unsupported_and_empty_folder_are_errors() {
        let d = tempfile::tempdir().unwrap();
        let paths = LibraryPaths::new(d.path().join("lib"));
        paths.ensure().unwrap();
        let db = Db::open(paths.meta().join("bookheaven.db")).unwrap();
        std::fs::write(d.path().join("x.exe"), b"x").unwrap();
        assert!(import_file(&db, &paths, &d.path().join("x.exe"), 0).is_err());
        assert!(import_audio_folder(&db, &paths, d.path(), 0).is_err());
    }
}
