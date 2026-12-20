//! Book text for TTS: turns each supported format into a list of titled chapters.
use crate::{err, Result};
use quick_xml::events::Event;
use quick_xml::Reader;
use std::io::Read;
use std::path::Path;

#[derive(Debug, Clone, PartialEq)]
pub struct Chapter {
    pub title: String,
    pub text: String,
}

fn entity(e: &str) -> Option<String> {
    Some(match e {
        "amp" => "&".into(), "lt" => "<".into(), "gt" => ">".into(), "quot" => "\"".into(), "apos" => "'".into(),
        "nbsp" => " ".into(), "hellip" => "…".into(), "mdash" => "—".into(), "ndash" => "–".into(),
        "lsquo" => "‘".into(), "rsquo" => "’".into(), "ldquo" => "“".into(), "rdquo" => "”".into(),
        _ => {
            let n = e.strip_prefix('#')?;
            let cp = match n.strip_prefix(['x', 'X']) { Some(h) => u32::from_str_radix(h, 16).ok()?, None => n.parse().ok()? };
            char::from_u32(cp)?.to_string()
        }
    })
}

/// HTML to plain text: paragraphs become lines, scripts/styles vanish. Returns (first heading, text).
pub fn html_to_text(html: &str) -> (Option<String>, String) {
    let (mut out, mut heading) = (String::new(), None::<String>);
    let (mut skip, mut in_h, mut h_buf) = (0u32, false, String::new());
    let mut rest = html;
    while !rest.is_empty() {
        if let Some(lt) = rest.find('<') {
            push_text(&rest[..lt], skip, &mut out, in_h, &mut h_buf);
            rest = &rest[lt..];
            if let Some(r) = rest.strip_prefix("<!--") { rest = r.split_once("-->").map_or("", |x| x.1); continue; }
            let Some(gt) = rest.find('>') else { break };
            let tag = &rest[1..gt];
            rest = &rest[gt + 1..];
            let closing = tag.starts_with('/');
            let name: String = tag.trim_start_matches('/').chars().take_while(|c| c.is_ascii_alphanumeric()).collect::<String>().to_ascii_lowercase();
            match name.as_str() {
                "script" | "style" if !closing && !tag.ends_with('/') => {
                    let close = format!("</{name}");
                    rest = rest.to_ascii_lowercase().find(&close).map_or("", |i| &rest[i..]);
                }
                // Furigana: the reading above a word would be read out a second time.
                "head" | "rt" | "rp" => if closing { skip = skip.saturating_sub(1) } else { skip += 1 },
                "h1" | "h2" | "h3" => {
                    if closing { if in_h && heading.is_none() { let h = h_buf.split_whitespace().collect::<Vec<_>>().join(" "); if !h.is_empty() { heading = Some(h); } } in_h = false; h_buf.clear(); out.push_str("\n\n"); }
                    else { in_h = true; out.push_str("\n\n"); }
                }
                "p" | "div" | "br" | "li" | "tr" | "blockquote" | "section" | "h4" | "h5" | "h6" if !out.ends_with('\n') => { out.push('\n') },
                _ => {}
            }
        } else {
            push_text(rest, skip, &mut out, in_h, &mut h_buf);
            break;
        }
    }
    (heading, tidy(&out))
}

fn push_text(t: &str, skip: u32, out: &mut String, in_h: bool, h: &mut String) {
    if skip > 0 { return; }
    let mut s = String::with_capacity(t.len());
    let mut i = 0;
    while i < t.len() {
        if t.as_bytes()[i] == b'&' {
            if let Some(semi) = t[i..].find(';').filter(|n| *n < 10) {
                if let Some(r) = entity(&t[i + 1..i + semi]) { s.push_str(&r); i += semi + 1; continue; }
            }
        }
        let c = t[i..].chars().next().unwrap();
        s.push(c);
        i += c.len_utf8();
    }
    out.push_str(&s);
    if in_h { h.push_str(&s); }
}

fn tidy(s: &str) -> String {
    let mut lines: Vec<String> = vec![];
    for l in s.split('\n') {
        let l = l.split_whitespace().collect::<Vec<_>>().join(" ");
        if l.is_empty() { if lines.last().is_some_and(|p| !p.is_empty()) { lines.push(String::new()); } } else { lines.push(l); }
    }
    lines.join("\n").trim().to_string()
}

pub(crate) fn read_zip(z: &mut zip::ZipArchive<std::fs::File>, name: &str) -> Result<Vec<u8>> {
    let mut f = z.by_name(name)?;
    let mut v = vec![];
    f.read_to_end(&mut v)?;
    Ok(v)
}

/// Resolves `href` relative to the OPF's folder, dropping any `#fragment`.
pub(crate) fn join_href(base: &str, href: &str) -> String {
    let href = href.split('#').next().unwrap_or("");
    let href = percent_decode(href);
    let mut parts: Vec<&str> = base.rsplit_once('/').map(|(d, _)| d.split('/').collect()).unwrap_or_default();
    for seg in href.split('/') {
        match seg { "" | "." => {}, ".." => { parts.pop(); } s => parts.push(s) }
    }
    parts.join("/")
}

fn percent_decode(s: &str) -> String {
    let b = s.as_bytes();
    let (mut out, mut i) = (Vec::with_capacity(b.len()), 0);
    while i < b.len() {
        if b[i] == b'%' && i + 2 < b.len() {
            if let Ok(v) = u8::from_str_radix(&s[i + 1..i + 3], 16) { out.push(v); i += 3; continue; }
        }
        out.push(b[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

pub(crate) struct Opf {
    pub path: String,
    pub xml: String,
}

pub(crate) fn open_opf(z: &mut zip::ZipArchive<std::fs::File>) -> Result<Opf> {
    let c = String::from_utf8_lossy(&read_zip(z, "META-INF/container.xml")?).into_owned();
    let mut r = Reader::from_str(&c);
    let mut path = None;
    loop {
        match r.read_event() {
            Ok(Event::Empty(e)) | Ok(Event::Start(e)) if e.local_name().as_ref() == b"rootfile" => {
                path = e.attributes().flatten().find(|a| a.key.as_ref() == b"full-path").map(|a| String::from_utf8_lossy(&a.value).into_owned());
                break;
            }
            Ok(Event::Eof) | Err(_) => break,
            _ => {}
        }
    }
    let Some(path) = path else { return err("EPUB has no package file") };
    let xml = String::from_utf8_lossy(&read_zip(z, &path)?).into_owned();
    Ok(Opf { path, xml })
}

fn attr(e: &quick_xml::events::BytesStart, k: &str) -> Option<String> {
    e.attributes().flatten().find(|a| a.key.as_ref() == k.as_bytes()).map(|a| String::from_utf8_lossy(&a.value).into_owned())
}

/// Spine documents in reading order.
pub(crate) fn spine(opf: &Opf) -> Vec<String> {
    let mut r = Reader::from_str(&opf.xml);
    let (mut manifest, mut order) = (std::collections::HashMap::new(), vec![]);
    loop {
        match r.read_event() {
            Ok(Event::Empty(e)) | Ok(Event::Start(e)) => match e.local_name().as_ref() {
                b"item" => if let (Some(id), Some(h)) = (attr(&e, "id"), attr(&e, "href")) {
                    manifest.insert(id, (h, attr(&e, "media-type").unwrap_or_default()));
                },
                b"itemref" => if let Some(id) = attr(&e, "idref") { if attr(&e, "linear").as_deref() != Some("no") { order.push(id); } },
                _ => {}
            },
            Ok(Event::Eof) | Err(_) => break,
            _ => {}
        }
    }
    order.iter().filter_map(|id| manifest.get(id)).filter(|(_, m)| m.contains("html")).map(|(h, _)| join_href(&opf.path, h)).collect()
}

fn epub(path: &Path) -> Result<Vec<Chapter>> {
    let mut z = zip::ZipArchive::new(std::fs::File::open(path)?)?;
    let opf = open_opf(&mut z)?;
    let mut out = vec![];
    for doc in spine(&opf) {
        let Ok(bytes) = read_zip(&mut z, &doc) else { continue };
        let (h, text) = html_to_text(&String::from_utf8_lossy(&bytes));
        if text.chars().count() < 2 { continue; }
        out.push(Chapter { title: h.unwrap_or_else(|| format!("Chapter {}", out.len() + 1)), text });
    }
    Ok(out)
}

fn fb2(bytes: &[u8]) -> Result<Vec<Chapter>> {
    let s = String::from_utf8_lossy(bytes);
    let mut r = Reader::from_str(&s);
    let (mut out, mut depth_body, mut in_title, mut cur) = (vec![], 0, false, None::<Chapter>);
    let (mut title, mut text) = (String::new(), String::new());
    let mut notes = false;
    loop {
        match r.read_event() {
            Ok(Event::Start(e)) => match e.local_name().as_ref() {
                b"body" => { depth_body += 1; notes = attr(&e, "name").as_deref() == Some("notes"); }
                b"section" if depth_body > 0 && !notes => { if let Some(c) = cur.take() { out.push(c); } title.clear(); text.clear(); cur = Some(Chapter { title: String::new(), text: String::new() }); }
                b"title" if cur.is_some() => in_title = true,
                _ => {}
            },
            Ok(Event::End(e)) => match e.local_name().as_ref() {
                b"title" => { in_title = false; if let Some(c) = cur.as_mut() { if c.title.is_empty() { c.title = title.trim().to_string(); } } }
                b"p" => if let Some(c) = cur.as_mut() { if !in_title { c.text.push_str(text.trim()); c.text.push('\n'); } text.clear(); },
                b"body" => { depth_body -= 1; }
                _ => {}
            },
            Ok(Event::Text(t)) => if cur.is_some() {
                let t = t.unescape().unwrap_or_default();
                if in_title { title.push_str(&t); title.push(' '); } else { text.push_str(&t); }
            },
            Ok(Event::Eof) | Err(_) => break,
            _ => {}
        }
    }
    if let Some(c) = cur { out.push(c); }
    out.retain(|c| !c.text.trim().is_empty());
    for (i, c) in out.iter_mut().enumerate() { if c.title.is_empty() { c.title = format!("Section {}", i + 1); } }
    Ok(out)
}

fn pdf(path: &Path) -> Result<Vec<Chapter>> {
    let doc = lopdf::Document::load(path).map_err(|e| crate::Error::Msg(format!("PDF: {e}")))?;
    let pages: Vec<u32> = doc.get_pages().keys().copied().collect();
    let mut out = vec![];
    for group in pages.chunks(10) {
        let text = doc.extract_text(group).unwrap_or_default();
        let text = tidy(&text);
        if !text.is_empty() { out.push(Chapter { title: format!("Pages {}–{}", group[0], group[group.len() - 1]), text }); }
    }
    Ok(out)
}

fn mobi_book(path: &Path) -> Result<Vec<Chapter>> {
    let m = mobi::Mobi::from_path(path).map_err(|e| crate::Error::Msg(format!("MOBI: {e}")))?;
    let html = m.content_as_string_lossy();
    let mut out = vec![];
    for part in html.split("<mbp:pagebreak").map(|s| s.split_once('>').map(|x| x.1).unwrap_or(s)) {
        let (h, text) = html_to_text(part);
        if text.chars().count() >= 2 { out.push(Chapter { title: h.unwrap_or_else(|| format!("Chapter {}", out.len() + 1)), text }); }
    }
    Ok(out)
}

/// Chapters of an ebook file, by extension. Comics and audio have no text and are an error.
pub fn extract(path: &Path) -> Result<Vec<Chapter>> {
    let ext = path.extension().and_then(|e| e.to_str()).unwrap_or("").to_ascii_lowercase();
    let chapters = match ext.as_str() {
        "epub" => epub(path)?,
        "fb2" => fb2(&std::fs::read(path)?)?,
        "fbz" => { let mut z = zip::ZipArchive::new(std::fs::File::open(path)?)?; let n = (0..z.len()).find_map(|i| z.by_index(i).ok().map(|f| f.name().to_string()).filter(|n| n.ends_with(".fb2"))); match n { Some(n) => fb2(&read_zip(&mut z, &n)?)?, None => return err("No FB2 inside") } }
        "pdf" => pdf(path)?,
        "mobi" | "azw" | "azw3" | "prc" => mobi_book(path)?,
        "txt" | "md" => { let t = String::from_utf8_lossy(&std::fs::read(path)?).into_owned(); vec![Chapter { title: path.file_stem().map(|s| s.to_string_lossy().into_owned()).unwrap_or_default(), text: tidy(&t) }] }
        "html" | "htm" => { let (h, t) = html_to_text(&String::from_utf8_lossy(&std::fs::read(path)?)); vec![Chapter { title: h.unwrap_or_default(), text: t }] }
        _ => return err(format!("No text in .{ext} files")),
    };
    if chapters.is_empty() { return err("No readable text found"); }
    Ok(chapters)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn furigana_readings_are_not_read_twice() {
        assert_eq!(html_to_text("<p><ruby>漢字<rp>(</rp><rt>かんじ</rt><rp>)</rp></ruby>を読む</p>").1, "漢字を読む");
    }

    #[test]
    fn html_becomes_lines_and_heading() {
        let (h, t) = html_to_text("<html><head><title>x</title><style>p{}</style></head><body><h1>Intro &amp; more</h1><p>One &#8212; two&nbsp;three.</p><script>var a=1<2;</script><p>Four</p></body></html>");
        assert_eq!(h.as_deref(), Some("Intro & more"));
        assert_eq!(t, "Intro & more\n\nOne — two three.\nFour");
    }

    #[test]
    fn hrefs_resolve_against_the_package() {
        assert_eq!(join_href("OEBPS/content.opf", "text/ch%201.xhtml#a"), "OEBPS/text/ch 1.xhtml");
        assert_eq!(join_href("content.opf", "../x.html"), "x.html");
    }

    #[test]
    fn fb2_sections() {
        let x = br#"<FictionBook><body><section><title><p>One</p></title><p>Hello</p><p>World</p></section><section><p>Next</p></section></body><body name="notes"><section><p>skip</p></section></body></FictionBook>"#;
        let c = fb2(x).unwrap();
        assert_eq!(c.len(), 2);
        assert_eq!((c[0].title.as_str(), c[0].text.as_str()), ("One", "Hello\nWorld\n"));
        assert_eq!(c[1].title, "Section 2");
    }
}
