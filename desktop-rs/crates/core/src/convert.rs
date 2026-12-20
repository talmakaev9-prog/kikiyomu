//! Plain text, Markdown and HTML files become EPUBs, so they read and speak like any other book.
use crate::Result;
use std::io::Write;

/// UTF-8, UTF-16 (with byte order mark) or, failing that, Windows-1251.
pub fn decode_text(b: &[u8]) -> String {
    let utf16 = |be: bool| char::decode_utf16(b[2..].as_chunks::<2>().0.iter().map(|c| if be { u16::from_be_bytes([c[0], c[1]]) } else { u16::from_le_bytes([c[0], c[1]]) })).map(|r| r.unwrap_or('\u{FFFD}')).collect();
    match b {
        [0xFF, 0xFE, ..] => utf16(false),
        [0xFE, 0xFF, ..] => utf16(true),
        _ => match std::str::from_utf8(b) {
            Ok(s) => s.trim_start_matches('\u{FEFF}').to_string(),
            Err(_) => b.iter().map(|&c| match c { 0xC0..=0xFF => char::from_u32(0x0410 + (c as u32 - 0xC0)).unwrap(), 0xA8 => 'Ё', 0xB8 => 'ё', _ => c as char }).collect(),
        },
    }
}

#[derive(Debug, PartialEq)]
pub struct Section {
    pub title: String,
    pub paras: Vec<String>,
}

fn is_chapter_line(line: &str) -> bool {
    let t = line.trim();
    if t.is_empty() || t.chars().count() >= 90 { return false; }
    let lower = t.to_lowercase();
    let word = ["chapter", "part", "book", "prologue", "epilogue", "interlude", "глава", "часть", "пролог", "эпилог", "序章", "終章", "プロローグ", "エピローグ"];
    // Word followed by nothing, or by a number or a short title ("Chapter 3", "Part One: Dawn"), but not "Booking a room".
    if word.iter().any(|w| lower.strip_prefix(w).is_some_and(|rest| rest.is_empty() || rest.starts_with(|c: char| c.is_whitespace() || c.is_ascii_digit() || matches!(c, '.' | ':')))) { return true; }
    // 第12章 and friends
    t.strip_prefix('第').is_some_and(|r| r.trim_start_matches(|c: char| c.is_ascii_digit() || "０１２３４５６７８９一二三四五六七八九十百千".contains(c)).starts_with(['章', '話', '回', '節', '部']))
}

/// Guesses chapters from Markdown `#` / `##` headings and lines like "Chapter 3". A very long single chapter is cut every ~8000 characters.
pub fn split_text(text: &str, markdown: bool, fallback_title: &str) -> Vec<Section> {
    let mut sections: Vec<Section> = vec![];
    let mut cur = Section { title: fallback_title.into(), paras: vec![] };
    let mut para = String::new();
    let end_para = |para: &mut String, cur: &mut Section| { let t = para.trim().to_string(); para.clear(); if !t.is_empty() { cur.paras.push(t); } };
    for raw in text.lines() {
        let line = raw.trim_end();
        let md_heading = markdown.then(|| line.strip_prefix("# ").or_else(|| line.strip_prefix("## "))).flatten().map(|h| h.trim().to_string());
        let heading = md_heading.or_else(|| is_chapter_line(line).then(|| line.trim().to_string()));
        if let Some(h) = heading {
            end_para(&mut para, &mut cur);
            if !cur.paras.is_empty() { sections.push(std::mem::replace(&mut cur, Section { title: h.clone(), paras: vec![] })); }
            cur.title = h;
        } else if line.trim().is_empty() {
            end_para(&mut para, &mut cur);
        } else {
            if !para.is_empty() { para.push(if markdown { ' ' } else { '\n' }); }
            para.push_str(line.trim());
        }
    }
    end_para(&mut para, &mut cur);
    if !cur.paras.is_empty() || sections.is_empty() { sections.push(cur); }
    if sections.len() == 1 && sections[0].paras.iter().map(|p| p.chars().count()).sum::<usize>() > 40000 {
        let one = sections.remove(0);
        let (mut k, mut n) = (1, 0);
        let mut part = Section { title: format!("{} (1)", one.title), paras: vec![] };
        for p in one.paras {
            n += p.chars().count();
            part.paras.push(p);
            if n > 8000 { k += 1; n = 0; sections.push(std::mem::replace(&mut part, Section { title: format!("{} ({k})", one.title), paras: vec![] })); }
        }
        if !part.paras.is_empty() { sections.push(part); }
    }
    sections
}

pub fn xml_escape(s: &str) -> String { s.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;").replace('"', "&quot;") }

/// `**bold**` and `*italic*` / `_italic_`, on already escaped text.
fn inline_markdown(s: &str) -> String {
    fn wrap(s: &str, mark: &str, tag: &str) -> String {
        let mut out = String::new();
        let mut rest = s;
        while let Some(a) = rest.find(mark) {
            let after = &rest[a + mark.len()..];
            match after.find(mark) {
                Some(b) if b > 0 && !after[..b].starts_with(' ') && !after[..b].ends_with(' ') => {
                    out.push_str(&rest[..a]);
                    out.push_str(&format!("<{tag}>{}</{tag}>", &after[..b]));
                    rest = &after[b + mark.len()..];
                }
                _ => { out.push_str(&rest[..a + mark.len()]); rest = after; }
            }
        }
        out.push_str(rest);
        out
    }
    wrap(&wrap(&wrap(&xml_escape(s), "**", "strong"), "*", "em"), "_", "em")
}

fn is_separator(p: &str) -> bool {
    let t = p.trim();
    (t.len() >= 3 && t.chars().all(|c| c == '-')) || (t.chars().filter(|c| *c == '*').count() >= 3 && t.chars().all(|c| c == '*' || c == ' ')) || (!t.is_empty() && t.chars().all(|c| c == '＊'))
}

pub struct EpubChapter {
    pub title: String,
    pub body: String, // XHTML body content
}

/// A small, valid EPUB 3: one XHTML file per chapter, a navigation document and an optional cover.
pub fn write_epub(title: &str, author: &str, language: &str, id: &str, chapters: &[EpubChapter], cover: Option<&[u8]>) -> Result<Vec<u8>> {
    let mut z = zip::ZipWriter::new(std::io::Cursor::new(vec![]));
    let stored = zip::write::SimpleFileOptions::default().compression_method(zip::CompressionMethod::Stored);
    let deflated = zip::write::SimpleFileOptions::default().compression_method(zip::CompressionMethod::Deflated);
    let mut put = |name: &str, data: &[u8], o| -> Result<()> { z.start_file(name, o)?; z.write_all(data)?; Ok(()) };
    put("mimetype", b"application/epub+zip", stored)?;
    put("META-INF/container.xml", br#"<?xml version="1.0"?><container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>"#, deflated)?;
    let (mut manifest, mut spine, mut nav) = (String::new(), String::new(), String::new());
    for (i, c) in chapters.iter().enumerate() {
        let xhtml = format!("<?xml version=\"1.0\" encoding=\"utf-8\"?><html xmlns=\"http://www.w3.org/1999/xhtml\"><head><title>{t}</title></head><body>{b}</body></html>", t = xml_escape(&c.title), b = c.body);
        put(&format!("OEBPS/c{i}.xhtml"), xhtml.as_bytes(), deflated)?;
        manifest.push_str(&format!("<item id=\"c{i}\" href=\"c{i}.xhtml\" media-type=\"application/xhtml+xml\"/>"));
        spine.push_str(&format!("<itemref idref=\"c{i}\"/>"));
        nav.push_str(&format!("<li><a href=\"c{i}.xhtml\">{}</a></li>", xml_escape(&c.title)));
    }
    put("OEBPS/nav.xhtml", format!("<?xml version=\"1.0\" encoding=\"utf-8\"?><html xmlns=\"http://www.w3.org/1999/xhtml\" xmlns:epub=\"http://www.idpf.org/2007/ops\"><head><title>Contents</title></head><body><nav epub:type=\"toc\"><ol>{nav}</ol></nav></body></html>").as_bytes(), deflated)?;
    let mut cover_meta = String::new();
    if let Some(c) = cover {
        let png = c.starts_with(&[0x89, b'P']);
        put(if png { "OEBPS/cover.png" } else { "OEBPS/cover.jpg" }, c, deflated)?;
        manifest.push_str(&format!("<item id=\"cover\" href=\"cover.{0}\" media-type=\"image/{1}\" properties=\"cover-image\"/>", if png { "png" } else { "jpg" }, if png { "png" } else { "jpeg" }));
        cover_meta = "<meta name=\"cover\" content=\"cover\"/>".into();
    }
    let lang = if language.is_empty() { "en" } else { language };
    let opf = format!("<?xml version=\"1.0\" encoding=\"utf-8\"?><package xmlns=\"http://www.idpf.org/2007/opf\" version=\"3.0\" unique-identifier=\"id\"><metadata xmlns:dc=\"http://purl.org/dc/elements/1.1/\"><dc:identifier id=\"id\">{id}</dc:identifier><dc:title>{t}</dc:title><dc:creator>{a}</dc:creator><dc:language>{lang}</dc:language>{cover_meta}</metadata><manifest><item id=\"nav\" href=\"nav.xhtml\" media-type=\"application/xhtml+xml\" properties=\"nav\"/>{manifest}</manifest><spine>{spine}</spine></package>", t = xml_escape(title), a = xml_escape(author));
    put("OEBPS/content.opf", opf.as_bytes(), deflated)?;
    Ok(z.finish()?.into_inner())
}

/// `.txt` or `.md` bytes to an EPUB.
pub fn text_to_epub(bytes: &[u8], title: &str, author: &str, language: &str, markdown: bool) -> Result<Vec<u8>> {
    let text = decode_text(bytes);
    let chapters: Vec<EpubChapter> = split_text(&text, markdown, title).iter().map(|s| {
        let mut body = format!("<h2>{}</h2>\n", xml_escape(&s.title));
        for p in &s.paras {
            if is_separator(p) { body.push_str("<p>* * *</p>\n"); }
            else if markdown { body.push_str(&format!("<p>{}</p>\n", inline_markdown(p))); }
            else { body.push_str(&format!("<p>{}</p>\n", xml_escape(p).replace('\n', "<br/>"))); }
        }
        EpubChapter { title: s.title.clone(), body }
    }).collect();
    write_epub(title, author, language, &format!("urn:kikiyomu:{}", hex::encode(&sha2::Sha256::digest(text.as_bytes())[..8])), &chapters, None)
}

/// `.html` bytes to an EPUB, split at `h1` and `h2` headings. Formatting is reduced to paragraphs.
pub fn html_to_epub(bytes: &[u8], fallback_title: &str, author: &str, language: &str) -> Result<(String, Vec<u8>)> {
    let html = decode_text(bytes);
    let lower = html.to_ascii_lowercase();
    let doc_title = lower.find("<title").and_then(|a| html[a..].find('>').map(|g| a + g + 1)).and_then(|s| lower[s..].find("</title>").map(|e| html[s..s + e].trim().to_string())).filter(|t| !t.is_empty());
    let title = doc_title.unwrap_or_else(|| fallback_title.to_string());
    let body = lower.find("<body").and_then(|a| html[a..].find('>').map(|g| &html[a + g + 1..])).unwrap_or(&html);
    // Cut before every h1/h2 start tag.
    let low_body = body.to_ascii_lowercase();
    let mut cuts: Vec<usize> = low_body.match_indices("<h1").chain(low_body.match_indices("<h2")).map(|(i, _)| i).collect();
    cuts.sort_unstable();
    let mut parts = vec![];
    let mut start = 0;
    for c in cuts { if c > start { parts.push(&body[start..c]); start = c; } }
    parts.push(&body[start..]);
    let mut chapters = vec![];
    for part in parts {
        let (heading, text) = crate::text::html_to_text(part);
        if text.is_empty() { continue; }
        let t = heading.clone().unwrap_or_else(|| if chapters.is_empty() { title.clone() } else { format!("Part {}", chapters.len() + 1) });
        let lines = text.split('\n').filter(|l| !l.is_empty()).skip(usize::from(heading.is_some()));
        let body = format!("<h2>{}</h2>\n{}", xml_escape(&t), lines.map(|l| format!("<p>{}</p>\n", xml_escape(l))).collect::<String>());
        chapters.push(EpubChapter { title: t, body });
    }
    if chapters.is_empty() { chapters.push(EpubChapter { title: title.clone(), body: "<p></p>".into() }); }
    let epub = write_epub(&title, author, language, &format!("urn:kikiyomu:{}", hex::encode(&sha2::Sha256::digest(html.as_bytes())[..8])), &chapters, None)?;
    Ok((title, epub))
}

use sha2::Digest;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn decodes_utf8_utf16_and_cyrillic() {
        assert_eq!(decode_text("\u{FEFF}héllo".as_bytes()), "héllo");
        assert_eq!(decode_text(&[0xFF, 0xFE, b'h', 0, b'i', 0]), "hi");
        assert_eq!(decode_text(&[0xCF, 0xF0, 0xE8, 0xE2, 0xE5, 0xF2]), "Привет");
    }

    #[test]
    fn finds_chapters_and_ignores_look_alikes() {
        let s = split_text("Intro words here.\n\nChapter 1\n\nFirst text.\nsame para.\n\nBooking a room is hard.\n\nPart One: Dawn\n\nMore.\n\n第12章 夜\n\nText", false, "Book");
        assert_eq!(s.iter().map(|x| x.title.as_str()).collect::<Vec<_>>(), ["Book", "Chapter 1", "Part One: Dawn", "第12章 夜"]);
        assert_eq!(s[1].paras, ["First text.\nsame para.", "Booking a room is hard."]);
    }

    #[test]
    fn markdown_headings_and_emphasis() {
        let s = split_text("# One\n\nSome **bold** and *slanted* & _more_.\n\n## Two\n\ntext", true, "B");
        assert_eq!(s.iter().map(|x| x.title.as_str()).collect::<Vec<_>>(), ["One", "Two"]);
        assert_eq!(inline_markdown(&s[0].paras[0]), "Some <strong>bold</strong> and <em>slanted</em> &amp; <em>more</em>.");
    }

    #[test]
    fn long_text_without_headings_is_cut_into_parts() {
        let long = "word ".repeat(1500) + "\n\n";
        let s = split_text(&long.repeat(8), false, "Big");
        assert!(s.len() >= 2 && s[0].title == "Big (1)");
    }

    #[test]
    fn made_epub_reads_back_through_the_normal_path() {
        let d = tempfile::tempdir().unwrap();
        let f = d.path().join("t.epub");
        std::fs::write(&f, text_to_epub(b"# One\n\nHello there.\n\n# Two\n\nWorld.", "T", "A", "en", true).unwrap()).unwrap();
        let ch = crate::text::extract(&f).unwrap();
        assert_eq!(ch.iter().map(|c| (c.title.as_str(), c.text.as_str())).collect::<Vec<_>>(), [("One", "One\n\nHello there."), ("Two", "Two\n\nWorld.")]);
    }

    #[test]
    fn html_is_split_at_headings_and_titled() {
        let (t, e) = html_to_epub(b"<html><head><title>My Page</title></head><body><p>Intro</p><h1>A</h1><p>x</p><h2>B</h2><p>y &amp; z</p></body></html>", "file", "", "").unwrap();
        assert_eq!(t, "My Page");
        let d = tempfile::tempdir().unwrap();
        let f = d.path().join("t.epub");
        std::fs::write(&f, e).unwrap();
        let ch = crate::text::extract(&f).unwrap();
        assert_eq!(ch.iter().map(|c| c.title.as_str()).collect::<Vec<_>>(), ["My Page", "A", "B"]);
        assert!(ch[2].text.contains("y & z"));
    }
}
