//! Offline dictionaries (StarDict, Yomitan, Wiktionary from kaikki.org, CC-CEDICT) indexed into the library
//! database, word finding per language, and the saved vocabulary list.
pub mod deinflect;
pub mod index;

use crate::db::Db;
use crate::library::now_ms;
use crate::paths::{safe_name, LibraryPaths};
use crate::{err, Result};
use deinflect::{deinflect_japanese, lemmatize_english, russian_stems, strip_stress};
use rusqlite::{params, params_from_iter, Connection};
use serde::Serialize;
use std::path::PathBuf;

#[derive(Debug, Serialize)]
pub struct DictInfo { pub id: i64, pub name: String, pub lang: String, pub format: String, pub entries: i64, pub enabled: bool, pub license: Option<String> }

#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct Hit { pub dict: String, pub term: String, pub reading: Option<String>, pub definition: String, pub html: bool }

#[derive(Debug, Serialize)]
pub struct Lookup { pub query: String, pub hits: Vec<Hit>, pub lang: String }

pub fn list(db: &Db) -> Result<Vec<DictInfo>> {
    let mut st = db.conn.prepare("SELECT id,name,lang,format,COALESCE(entries,0),COALESCE(enabled,1),license FROM dictionaries ORDER BY lang,name")?;
    let rows = st.query_map([], |r| Ok(DictInfo { id: r.get(0)?, name: r.get(1)?, lang: r.get(2)?, format: r.get(3)?, entries: r.get(4)?, enabled: r.get::<_, i64>(5)? == 1, license: r.get(6)? }))?.collect::<std::result::Result<Vec<_>, _>>()?;
    Ok(rows)
}

pub fn set_enabled(db: &Db, id: i64, on: bool) -> Result<()> {
    db.conn.execute("UPDATE dictionaries SET enabled=? WHERE id=?", params![on as i64, id])?;
    Ok(())
}

pub fn remove(db: &Db, paths: &LibraryPaths, id: i64) -> Result<()> {
    let dir: Option<String> = db.conn.query_row("SELECT path FROM dictionaries WHERE id=?", [id], |r| r.get(0)).ok().flatten();
    for t in ["dict_entries", "dict_forms"] { db.conn.execute(&format!("DELETE FROM {t} WHERE dict_id=?"), [id])?; }
    db.conn.execute("DELETE FROM dictionaries WHERE id=?", [id])?;
    if let Some(d) = dir { let _ = std::fs::remove_dir_all(paths.abs(&d)); }
    Ok(())
}

struct Rows<'a> { conn: &'a Connection, dict: i64, count: i64 }

impl index::Sink for Rows<'_> {
    fn add(&mut self, term: &str, reading: Option<&str>, definition: &str, fmt: &str) -> Result<()> {
        if term.is_empty() || definition.is_empty() { return Ok(()); }
        self.conn.prepare_cached("INSERT INTO dict_entries(dict_id,term,reading,definition,fmt) VALUES(?,?,?,?,?)")?.execute(params![self.dict, term, reading, definition, fmt])?;
        self.count += 1;
        Ok(())
    }
    fn add_form(&mut self, form: &str, lemma: &str) -> Result<()> {
        if form.is_empty() || form == lemma { return Ok(()); }
        self.conn.prepare_cached("INSERT INTO dict_forms(dict_id,form,lemma) VALUES(?,?,?)")?.execute(params![self.dict, form, lemma])?;
        Ok(())
    }
}

/// Imports one dictionary from the picked files (a zip, StarDict files together, a kaikki.org `.jsonl`, or a CC-CEDICT file).
/// The files are copied into `dictionaries/` with their licence text. Returns a sentence for the user.
pub fn import(db: &Db, paths: &LibraryPaths, files: &[PathBuf], lang: &str) -> Result<String> {
    let Some(first) = files.first() else { return Ok("No files.".into()) };
    let names: Vec<String> = files.iter().map(|f| f.to_string_lossy().to_lowercase()).collect();
    let has = |ext: &[&str]| names.iter().any(|n| ext.iter().any(|e| n.ends_with(e)));
    let mut name = first.file_stem().map(|s| s.to_string_lossy().into_owned()).unwrap_or_default();
    let mut lang = lang.to_string();
    if has(&[".mdx", ".mdd"]) { return Ok("MDict (.mdx) files are not supported. Use a StarDict, Yomitan or Wiktionary (kaikki.org) version.".into()); }
    let zip = files.iter().zip(&names).find(|(_, n)| n.ends_with(".zip")).map(|(f, _)| f);
    let kind = if let Some(z) = zip {
        let arc = zip::ZipArchive::new(std::fs::File::open(z)?)?;
        let inner: Vec<String> = arc.file_names().map(str::to_lowercase).collect();
        if inner.iter().any(|n| n.ends_with("index.json")) && inner.iter().any(|n| n.contains("term_bank")) {
            if let Some(t) = index::yomitan_title(z) { name = t; }
            "yomitan"
        } else if inner.iter().any(|n| n.ends_with(".ifo")) { "stardict" } else { return Ok("This zip does not look like a Yomitan or StarDict dictionary.".into()) }
    } else if has(&[".ifo", ".idx", ".dict", ".dz"]) {
        if !has(&[".ifo"]) || !has(&[".idx"]) { return Ok("Pick all StarDict files together (.ifo, .idx and .dict or .dict.dz).".into()); }
        "stardict"
    } else if has(&[".jsonl", ".json"]) { "wiktionary" }
    else if names.iter().any(|n| n.contains("cedict") || n.ends_with(".u8")) { (lang, name) = ("zh".into(), "CC-CEDICT".into()); "cedict" }
    else { return Ok("Unrecognised dictionary format.".into()) };

    let dir = paths.root.join("dictionaries").join(safe_name(&name, 60));
    std::fs::create_dir_all(&dir)?;
    let mut copied = vec![];
    for f in files {
        let dest = dir.join(f.file_name().unwrap_or_default());
        if f != &dest { std::fs::copy(f, &dest)?; }
        copied.push(dest);
    }
    let license = match kind { "cedict" => Some("CC-CEDICT, CC BY-SA 4.0, MDBG."), "wiktionary" => Some("Wiktionary content (CC BY-SA 4.0 / GFDL), via kaikki.org."), _ => None };
    db.conn.execute("INSERT INTO dictionaries(name,lang,format,path,license,entries,enabled,created_at) VALUES(?,?,?,?,?,0,1,?)", params![name, lang, kind, paths.rel(&dir), license, now_ms()])?;
    let id = db.conn.last_insert_rowid();
    let indexed = (|| -> Result<i64> {
        let tx = db.conn.unchecked_transaction()?;
        let mut rows = Rows { conn: &tx, dict: id, count: 0 };
        match kind {
            "cedict" => index::cedict(&copied, &mut rows)?,
            "wiktionary" => index::wiktionary(&copied, &mut rows)?,
            "yomitan" => index::yomitan(copied.iter().find(|f| f.extension().is_some_and(|e| e.eq_ignore_ascii_case("zip"))).unwrap(), &mut rows)?,
            _ => index::stardict(&copied, &mut rows)?,
        }
        let n = rows.count;
        tx.commit()?;
        Ok(n)
    })();
    match indexed {
        Ok(n) => { db.conn.execute("UPDATE dictionaries SET entries=? WHERE id=?", params![n, id])?; Ok(format!("Imported {name}: {n} entries.")) }
        Err(e) => { remove(db, paths, id)?; Ok(format!("Import failed: {e}")) }
    }
}

fn query(db: &Db, terms: &[String], lang: &str) -> Result<Vec<Hit>> {
    if terms.is_empty() { return Ok(vec![]); }
    let q = vec!["?"; terms.len()].join(",");
    let mut st = db.conn.prepare(&format!("SELECT e.term,e.reading,e.definition,e.fmt,d.name FROM dict_entries e JOIN dictionaries d ON d.id=e.dict_id
        WHERE d.enabled=1 AND (d.lang=? OR d.lang='any') AND (e.term IN ({q}) OR e.reading IN ({q})) ORDER BY d.id LIMIT 40"))?;
    let args = std::iter::once(lang).chain(terms.iter().map(String::as_str)).chain(terms.iter().map(String::as_str));
    let mut hits = st.query_map(params_from_iter(args), |r| Ok(Hit { term: r.get(0)?, reading: r.get(1)?, definition: r.get(2)?, html: r.get::<_, Option<String>>(3)?.as_deref() == Some("html"), dict: r.get(4)? }))?.collect::<std::result::Result<Vec<_>, _>>()?;
    // The word as written comes before its base forms.
    hits.sort_by_key(|h| terms.iter().position(|t| *t == h.term).unwrap_or(terms.len()));
    Ok(hits)
}

fn lemmas(db: &Db, form: &str, lang: &str) -> Result<Vec<String>> {
    let mut st = db.conn.prepare("SELECT DISTINCT f.lemma FROM dict_forms f JOIN dictionaries d ON d.id=f.dict_id WHERE d.enabled=1 AND d.lang=? AND f.form=? LIMIT 8")?;
    let rows = st.query_map([lang, form], |r| r.get(0))?.collect::<std::result::Result<Vec<String>, _>>()?;
    Ok(rows)
}

/// Looks up `selected`. `following` is the text from the start of the selection onwards: Japanese and Chinese
/// have no spaces, so the longest word that starts there wins.
pub fn lookup(db: &Db, selected: &str, following: &str, lang: &str) -> Result<Lookup> {
    let l = lang.split('-').next().unwrap_or("").to_lowercase();
    let sel = selected.trim();
    let empty = |q: &str| Lookup { query: q.into(), hits: vec![], lang: l.clone() };
    if l == "ja" || l == "zh" {
        let src: Vec<char> = (if following.trim().is_empty() { sel } else { following.trim() }).chars().filter(|c| !c.is_whitespace()).collect();
        for n in (1..=src.len().min(if l == "ja" { 14 } else { 10 })).rev() {
            let cand: String = src[..n].iter().collect();
            let mut terms = vec![cand.clone()];
            if l == "ja" { terms.extend(deinflect_japanese(&cand)); }
            let hits = query(db, &terms, &l)?;
            if !hits.is_empty() { return Ok(Lookup { query: cand, hits, lang: l }); }
        }
        return Ok(empty(sel));
    }
    let word = sel.trim_matches(|c: char| !c.is_alphanumeric());
    if word.is_empty() { return Ok(empty(sel)); }
    let lower = word.to_lowercase();
    let mut terms: Vec<String> = vec![];
    for t in [word.to_string(), lower.clone(), strip_stress(&lower)] { if !terms.contains(&t) { terms.push(t); } }
    for t in terms.clone() { for m in lemmas(db, &t, &l)? { if !terms.contains(&m) { terms.push(m); } } }
    if l == "en" { for m in lemmatize_english(word) { if !terms.contains(&m) { terms.push(m); } } }
    let mut hits = query(db, &terms, &l)?;
    if hits.is_empty() && l == "ru" {
        for stem in russian_stems(&lower) {
            let mut st = db.conn.prepare("SELECT e.term FROM dict_entries e JOIN dictionaries d ON d.id=e.dict_id WHERE d.enabled=1 AND d.lang='ru' AND e.term>=? AND e.term<? ORDER BY length(e.term) LIMIT 3")?;
            let found = st.query_map([&stem, &format!("{stem}\u{ffff}")], |r| r.get(0))?.collect::<std::result::Result<Vec<String>, _>>()?;
            hits = query(db, &found, &l)?;
            if !hits.is_empty() { break; }
        }
    }
    // Many people read with an English dictionary for any language.
    if hits.is_empty() && l != "en" && !l.is_empty() { hits = query(db, &terms, "any")?; }
    Ok(Lookup { query: word.into(), hits, lang: l })
}

#[derive(Debug, Serialize, serde::Deserialize)]
pub struct Word { #[serde(default)] pub id: i64, pub term: String, pub reading: Option<String>, pub definition: Option<String>, pub sentence: Option<String>, pub book_id: Option<i64>, #[serde(default)] pub book: Option<String>, pub locator: Option<String>, pub lang: Option<String> }

pub fn save_word(db: &Db, w: &Word) -> Result<i64> {
    if w.term.trim().is_empty() { return err("Select a word first."); }
    db.conn.execute("INSERT INTO vocab(term,reading,definition,sentence,book_id,locator,lang,created_at) VALUES(?,?,?,?,?,?,?,?)",
        params![w.term.trim(), w.reading, w.definition, w.sentence, w.book_id, w.locator, w.lang, now_ms()])?;
    Ok(db.conn.last_insert_rowid())
}

pub fn vocabulary(db: &Db, q: &str) -> Result<Vec<Word>> {
    let mut st = db.conn.prepare("SELECT v.id,v.term,v.reading,v.definition,v.sentence,v.book_id,b.title,v.locator,v.lang FROM vocab v LEFT JOIN books b ON b.id=v.book_id
        WHERE v.term LIKE ?1 OR v.definition LIKE ?1 ORDER BY v.created_at DESC, v.id DESC")?;
    let rows = st.query_map([format!("%{q}%")], |r| Ok(Word { id: r.get(0)?, term: r.get(1)?, reading: r.get(2)?, definition: r.get(3)?, sentence: r.get(4)?, book_id: r.get(5)?, book: r.get(6)?, locator: r.get(7)?, lang: r.get(8)? }))?.collect::<std::result::Result<Vec<_>, _>>()?;
    Ok(rows)
}

pub fn delete_word(db: &Db, id: i64) -> Result<()> {
    db.conn.execute("DELETE FROM vocab WHERE id=?", [id])?;
    Ok(())
}

/// Anki-friendly CSV: Front, Reading, Back, Sentence, Source.
pub fn vocabulary_csv(db: &Db) -> Result<String> {
    let esc = |s: &Option<String>| format!("\"{}\"", s.as_deref().unwrap_or("").replace('"', "\"\"").replace('\n', "<br>"));
    let mut out = String::from("#separator:Comma\n#html:true\n#columns:Front,Reading,Back,Sentence,Source\n");
    for w in vocabulary(db, "")? {
        out.push_str(&[esc(&Some(w.term)), esc(&w.reading), esc(&w.definition), esc(&w.sentence), esc(&w.book)].join(","));
        out.push('\n');
    }
    Ok(out)
}

/// Plain text of a definition that came as HTML.
pub fn plain(h: &Hit) -> String {
    if !h.html { return h.definition.clone(); }
    let mut out = String::new();
    let mut rest = h.definition.as_str();
    while let Some(i) = rest.find('<') {
        out.push_str(&rest[..i]);
        let tag_end = rest[i..].find('>').map_or(rest.len(), |e| i + e + 1);
        let tag = rest[i + 1..tag_end.saturating_sub(1)].trim_start_matches('/').to_lowercase();
        if tag.starts_with("br") || (rest[i..].starts_with("</") && ["p", "div", "li"].iter().any(|t| tag == *t)) { out.push('\n'); }
        rest = &rest[tag_end..];
    }
    out.push_str(rest);
    out.replace("&nbsp;", " ").replace("&lt;", "<").replace("&gt;", ">").replace("&amp;", "&").trim().to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn setup() -> (tempfile::TempDir, Db, LibraryPaths) {
        let d = tempfile::tempdir().unwrap();
        let p = LibraryPaths::new(d.path());
        p.ensure().unwrap();
        (d, Db::open(":memory:").unwrap(), p)
    }

    #[test]
    fn cedict_is_imported_and_found_with_tone_marks_and_traditional_forms() {
        let (d, db, p) = setup();
        let f = d.path().join("cedict_ts.u8");
        std::fs::write(&f, "# comment\n你好 你好 [ni3 hao3] /hello/hi/\n學習 学习 [xue2 xi2] /to learn/\n").unwrap();
        assert_eq!(import(&db, &p, &[f], "en").unwrap(), "Imported CC-CEDICT: 3 entries.");
        let hit = lookup(&db, "你", "你好吗", "zh").unwrap();
        assert_eq!((hit.query.as_str(), hit.hits[0].reading.as_deref(), hit.hits[0].definition.as_str()), ("你好", Some("nǐ hǎo"), "1. hello\n2. hi"));
        assert_eq!(lookup(&db, "學習", "", "zh").unwrap().hits[0].definition, "to learn\n[學習]".replace("學習", "学习"));
        set_enabled(&db, list(&db).unwrap()[0].id, false).unwrap();
        assert!(lookup(&db, "你好", "", "zh").unwrap().hits.is_empty());
    }

    #[test]
    fn wiktionary_gives_definitions_and_base_forms_for_english() {
        let (d, db, p) = setup();
        let f = d.path().join("en.jsonl");
        std::fs::write(&f, concat!(
            r#"{"word":"go","pos":"verb","senses":[{"glosses":["to move"]}],"forms":[{"form":"went"},{"form":"going"}]}"#, "\n",
            r#"{"word":"gone","senses":[{"form_of":[{"word":"go"}]}]}"#, "\n",
            "not json\n")).unwrap();
        import(&db, &p, &[f], "en").unwrap();
        for w in ["went", "gone", "Go"] {
            let r = lookup(&db, w, "", "en").unwrap();
            assert_eq!(r.hits[0].definition, "(verb)\n1. to move", "{w}");
        }
        assert!(lookup(&db, "xyz", "", "en").unwrap().hits.is_empty());
    }

    #[test]
    fn yomitan_zip_is_read_and_japanese_inflections_find_it() {
        use std::io::Write;
        let (d, db, p) = setup();
        let f = d.path().join("jmdict.zip");
        let mut z = zip::ZipWriter::new(std::fs::File::create(&f).unwrap());
        let o = zip::write::SimpleFileOptions::default();
        z.start_file("index.json", o).unwrap();
        z.write_all(br#"{"title":"Mini JMdict","revision":"1"}"#).unwrap();
        z.start_file("term_bank_1.json", o).unwrap();
        z.write_all(r#"[["食べる","たべる","v1","v1",0,[{"type":"structured-content","content":[{"tag":"li","content":"to eat"}]}],1,""],["本","ほん","n","",0,["book","volume"],2,""]]"#.as_bytes()).unwrap();
        z.finish().unwrap();
        assert_eq!(import(&db, &p, &[f], "ja").unwrap(), "Imported Mini JMdict: 2 entries.");
        let r = lookup(&db, "食", "食べました。", "ja").unwrap();
        assert_eq!((r.query.as_str(), r.hits[0].term.as_str(), r.hits[0].reading.as_deref()), ("食べました", "食べる", Some("たべる")));
        assert_eq!(lookup(&db, "ほん", "", "ja").unwrap().hits[0].definition, "(n)\n1. book\n2. volume");
    }

    #[test]
    fn stardict_files_are_read_with_synonyms() {
        let (d, db, p) = setup();
        let ifo = d.path().join("mini.ifo");
        std::fs::write(&ifo, "StarDict's dict ifo file\nversion=2.4.2\nwordcount=1\nsametypesequence=m\n").unwrap();
        let body = b"a small thing";
        let mut idx = b"tiny\0".to_vec();
        idx.extend(0u32.to_be_bytes());
        idx.extend((body.len() as u32).to_be_bytes());
        std::fs::write(d.path().join("mini.idx"), idx).unwrap();
        std::fs::write(d.path().join("mini.dict"), body).unwrap();
        let mut syn = b"wee\0".to_vec();
        syn.extend(0u32.to_be_bytes());
        std::fs::write(d.path().join("mini.syn"), syn).unwrap();
        let files = ["mini.ifo", "mini.idx", "mini.dict", "mini.syn"].map(|n| d.path().join(n));
        assert_eq!(import(&db, &p, &files, "en").unwrap(), "Imported mini: 1 entries.");
        assert_eq!(lookup(&db, "wee", "", "en").unwrap().hits[0].definition, "a small thing");
        assert_eq!(import(&db, &p, &files[..1], "en").unwrap(), "Pick all StarDict files together (.ifo, .idx and .dict or .dict.dz).");
    }

    #[test]
    fn a_broken_import_is_rolled_back_and_removing_deletes_everything() {
        let (d, db, p) = setup();
        let f = d.path().join("bad.zip");
        std::fs::write(&f, b"not a zip").unwrap();
        assert!(import(&db, &p, &[f], "en").is_err());
        let g = d.path().join("x.u8");
        std::fs::write(&g, "a a [a1] /b/\n").unwrap();
        import(&db, &p, &[g], "en").unwrap();
        let id = list(&db).unwrap()[0].id;
        remove(&db, &p, id).unwrap();
        assert!(list(&db).unwrap().is_empty() && !p.root.join("dictionaries/CC-CEDICT").exists());
        assert_eq!(db.conn.query_row("SELECT COUNT(*) FROM dict_entries", [], |r| r.get::<_, i64>(0)).unwrap(), 0);
    }

    #[test]
    fn vocabulary_is_saved_searched_and_exported_for_anki() {
        let (_d, db, _p) = setup();
        let w = |t: &str, def: &str| Word { id: 0, term: t.into(), reading: None, definition: Some(def.into()), sentence: Some("He said \"hi\".".into()), book_id: None, book: None, locator: None, lang: Some("en".into()) };
        save_word(&db, &w("hello", "a greeting\nline two")).unwrap();
        let id = save_word(&db, &w("bye", "farewell")).unwrap();
        assert!(save_word(&db, &w(" ", "x")).is_err());
        assert_eq!(vocabulary(&db, "").unwrap().len(), 2);
        assert_eq!(vocabulary(&db, "greet").unwrap()[0].term, "hello");
        assert!(vocabulary_csv(&db).unwrap().contains("\"hello\",\"\",\"a greeting<br>line two\",\"He said \"\"hi\"\".\",\"\""));
        delete_word(&db, id).unwrap();
        assert_eq!(vocabulary(&db, "").unwrap().len(), 1);
        let h = Hit { dict: "d".into(), term: "t".into(), reading: None, definition: "<p>One &amp; two</p><p>Three<br/>four</p>".into(), html: true };
        assert_eq!(plain(&h), "One & two\n\nThree\nfour".replace("\n\n", "\n"));
    }
}
