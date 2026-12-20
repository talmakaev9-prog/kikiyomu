//! Reads dictionary files (CC-CEDICT, Wiktionary JSONL from kaikki.org, Yomitan zip, StarDict) into rows.
use super::deinflect::{pinyin_marks, strip_stress};
use crate::{err, Result};
use serde_json::Value;
use std::collections::HashMap;
use std::io::{BufRead, BufReader, Read};
use std::path::PathBuf;

/// Where parsed rows go: `add(term, reading, definition, format)` and `add_form(inflected form, base form)`.
pub trait Sink {
    fn add(&mut self, term: &str, reading: Option<&str>, definition: &str, fmt: &str) -> Result<()>;
    fn add_form(&mut self, form: &str, lemma: &str) -> Result<()>;
}

pub fn cedict(files: &[PathBuf], out: &mut dyn Sink) -> Result<()> {
    for f in files {
        for line in BufReader::new(std::fs::File::open(f)?).lines() {
            let line = line?;
            let Some((head, rest)) = line.split_once(" [").filter(|_| !line.starts_with('#')) else { continue };
            let Some((pin, defs)) = rest.split_once("] /") else { continue };
            let mut words = head.split_whitespace();
            let (Some(trad), Some(simp)) = (words.next(), words.next()) else { continue };
            let defs: Vec<&str> = defs.trim_end().trim_end_matches('/').split('/').filter(|d| !d.is_empty()).collect();
            let def = if defs.len() == 1 { defs[0].to_string() } else { defs.iter().enumerate().map(|(i, d)| format!("{}. {d}", i + 1)).collect::<Vec<_>>().join("\n") };
            let pin = pinyin_marks(pin);
            out.add(simp, Some(&pin), &if trad == simp { def.clone() } else { format!("{def}\n[{trad}]") }, "text")?;
            if trad != simp { out.add(trad, Some(&pin), &format!("{def}\n[{simp}]"), "text")?; }
        }
    }
    Ok(())
}

pub fn wiktionary(files: &[PathBuf], out: &mut dyn Sink) -> Result<()> {
    for f in files {
        for line in BufReader::new(std::fs::File::open(f)?).split(b'\n') {
            let line = line?;
            if line.first() != Some(&b'{') { continue; }
            let Ok(j) = serde_json::from_slice::<Value>(&line) else { continue };
            let Some(word) = j["word"].as_str() else { continue };
            let senses = j["senses"].as_array().cloned().unwrap_or_default();
            let glosses: Vec<String> = senses.iter().filter_map(|s| s["glosses"].as_array().filter(|g| !g.is_empty()).map(|g| g.iter().filter_map(Value::as_str).collect::<Vec<_>>().join(": "))).take(12).collect();
            if glosses.is_empty() {
                // "plural of X" entries have no meaning of their own but tell us which word X is.
                for lemma in senses.iter().filter_map(|s| s["form_of"].as_array()).flatten().filter_map(|x| x["word"].as_str()) {
                    out.add_form(&strip_stress(&word.to_lowercase()), &strip_stress(lemma))?;
                }
                continue;
            }
            let ipa = j["sounds"].as_array().and_then(|s| s.iter().find_map(|x| x["ipa"].as_str()));
            let pos = j["pos"].as_str().unwrap_or("");
            let def = std::iter::once(if pos.is_empty() { String::new() } else { format!("({pos})") }).filter(|s| !s.is_empty())
                .chain(glosses.iter().enumerate().map(|(i, g)| format!("{}. {g}", i + 1))).collect::<Vec<_>>().join("\n");
            let term = strip_stress(word);
            out.add(&term, ipa, &def, "text")?;
            if term.to_lowercase() != term { out.add(&term.to_lowercase(), ipa, &def, "text")?; }
            for form in j["forms"].as_array().into_iter().flatten().filter_map(|f| f["form"].as_str()) {
                if form.contains(' ') && !word.contains(' ') { continue; }
                out.add_form(&strip_stress(&form.to_lowercase()), &term)?;
            }
        }
    }
    Ok(())
}

/// Yomitan glossaries nest content objects; this keeps the text and line breaks.
fn yomitan_text(g: &Value) -> String {
    match g {
        Value::String(s) => s.clone(),
        Value::Array(a) => a.iter().map(yomitan_text).collect(),
        Value::Object(o) => match o.get("type").and_then(Value::as_str) {
            Some("text") => o.get("text").and_then(Value::as_str).unwrap_or("").into(),
            Some("image") => String::new(),
            _ => {
                let inner = o.get("content").map(yomitan_text).unwrap_or_default();
                match o.get("tag").and_then(Value::as_str) {
                    Some("li" | "div" | "p" | "tr") => format!("{inner}\n"),
                    Some("br") => "\n".into(),
                    Some("rt" | "rp") => String::new(),
                    _ => inner,
                }
            }
        },
        other => other.to_string(),
    }
}

pub fn yomitan(zip_file: &PathBuf, out: &mut dyn Sink) -> Result<()> {
    let mut z = zip::ZipArchive::new(std::fs::File::open(zip_file)?)?;
    for i in 0..z.len() {
        let mut f = z.by_index(i)?;
        let name = f.name().to_lowercase();
        if !f.is_file() || !name.rsplit('/').next().unwrap_or("").starts_with("term_bank") { continue; }
        let mut text = String::new();
        f.read_to_string(&mut text)?;
        for row in serde_json::from_str::<Vec<Vec<Value>>>(&text).unwrap_or_default() {
            if row.len() < 6 { continue; }
            let (term, reading, tags) = (row[0].as_str().unwrap_or(""), row[1].as_str().unwrap_or(""), row[2].as_str().unwrap_or(""));
            let parts: Vec<String> = match &row[5] {
                Value::Array(g) => g.iter().map(|x| yomitan_text(x).trim().to_string()).filter(|s| !s.is_empty()).collect(),
                _ => row[5..].iter().filter_map(Value::as_str).filter(|s| !s.is_empty()).map(String::from).collect(),
            };
            if parts.is_empty() { continue; }
            let body = if parts.len() == 1 { parts[0].clone() } else { parts.iter().enumerate().map(|(i, p)| format!("{}. {p}", i + 1)).collect::<Vec<_>>().join("\n") };
            let def = if tags.is_empty() { body } else { format!("({tags})\n{body}") };
            out.add(term, (!reading.is_empty() && reading != term).then_some(reading), &def, "text")?;
        }
    }
    Ok(())
}

/// The `title` of a Yomitan dictionary, if its index.json has one.
pub fn yomitan_title(zip_file: &PathBuf) -> Option<String> {
    let mut z = zip::ZipArchive::new(std::fs::File::open(zip_file).ok()?).ok()?;
    let name = z.file_names().find(|n| n.to_lowercase().ends_with("index.json"))?.to_string();
    let mut s = String::new();
    z.by_name(&name).ok()?.read_to_string(&mut s).ok()?;
    serde_json::from_str::<Value>(&s).ok()?["title"].as_str().map(String::from)
}

fn gunzip(b: &[u8]) -> Result<Vec<u8>> {
    let mut out = vec![];
    flate2::read::MultiGzDecoder::new(b).read_to_end(&mut out)?;
    Ok(out)
}

/// StarDict: `.ifo`, `.idx` and `.dict` (or `.dict.dz`), loose or in one zip. `.syn` gives alternative spellings.
pub fn stardict(files: &[PathBuf], out: &mut dyn Sink) -> Result<()> {
    let mut parts: HashMap<String, Vec<u8>> = HashMap::new();
    for f in files {
        let lower = f.to_string_lossy().to_lowercase();
        if lower.ends_with(".zip") {
            let mut z = zip::ZipArchive::new(std::fs::File::open(f)?)?;
            for i in 0..z.len() {
                let mut e = z.by_index(i)?;
                if e.is_file() { let mut b = vec![]; e.read_to_end(&mut b)?; parts.insert(e.name().to_lowercase(), b); }
            }
        } else {
            parts.insert(lower, std::fs::read(f)?);
        }
    }
    let find = |ends: &[&str]| parts.iter().find(|(n, _)| ends.iter().any(|e| n.ends_with(e))).map(|(_, v)| v.as_slice());
    let ifo = find(&[".ifo"]);
    let idx = match (find(&[".idx"]), find(&[".idx.gz"])) { (Some(i), _) => Some(i.to_vec()), (None, Some(z)) => Some(gunzip(z)?), _ => None };
    let dict = match (find(&[".dict"]), find(&[".dict.dz", ".dz"])) { (Some(d), _) => Some(d.to_vec()), (None, Some(z)) => Some(gunzip(z)?), _ => None };
    let (Some(ifo), Some(idx), Some(dict)) = (ifo, idx, dict) else { return err("StarDict needs .ifo, .idx and .dict (or .dict.dz).") };

    let info: HashMap<String, String> = String::from_utf8_lossy(ifo).lines().filter_map(|l| l.split_once('=')).map(|(k, v)| (k.trim().into(), v.trim().into())).collect();
    let seq = info.get("sametypesequence");
    let wide = info.get("idxoffsetbits").is_some_and(|b| b == "64");
    let html_seq = seq.is_some_and(|s| s.contains(['h', 'g', 'x']));
    let (mut words, mut pos) = (vec![], 0);
    let off_len = if wide { 8 } else { 4 };
    while pos < idx.len() {
        let Some(len) = idx[pos..].iter().position(|&b| b == 0) else { break };
        let end = pos + len;
        if end + 1 + off_len + 4 > idx.len() { break; }
        let word = String::from_utf8_lossy(&idx[pos..end]).into_owned();
        let off = idx[end + 1..end + 1 + off_len].iter().fold(0u64, |a, b| a << 8 | *b as u64) as usize;
        let size = u32::from_be_bytes(idx[end + 1 + off_len..end + 5 + off_len].try_into().unwrap()) as usize;
        pos = end + 5 + off_len;
        words.push(word.clone());
        if off + size > dict.len() { continue; }
        let data = &dict[off..off + size];
        let (fmt, body) = if seq.is_some() { (html_seq, data) } else {
            // No sequence given: a type letter first, then the text.
            let ty = data.first().copied().unwrap_or(b'm');
            (b"hgx".contains(&ty), data.get(1..).unwrap_or(&[]))
        };
        let def = String::from_utf8_lossy(body).replace('\0', "\n");
        out.add(&word, None, def.trim(), if fmt { "html" } else { "text" })?;
    }
    if let Some(syn) = find(&[".syn"]) {
        let mut p = 0;
        while p < syn.len() {
            let Some(len) = syn[p..].iter().position(|&b| b == 0) else { break };
            let end = p + len;
            if end + 5 > syn.len() { break; }
            let at = u32::from_be_bytes(syn[end + 1..end + 5].try_into().unwrap()) as usize;
            if let Some(w) = words.get(at) { out.add_form(&String::from_utf8_lossy(&syn[p..end]).to_lowercase(), w)?; }
            p = end + 5;
        }
    }
    Ok(())
}
