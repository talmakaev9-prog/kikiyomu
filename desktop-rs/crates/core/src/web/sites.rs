//! What the two story sites look like: Archive of Our Own (one "entire work" page) and Syosetu (the official
//! Narou API for details, one page per episode). Everything here works on text already downloaded, so it is testable.
use crate::convert::xml_escape;
use crate::{err, Result};
use scraper::{ElementRef, Html, Node, Selector};
use serde::Serialize;
use serde_json::Value;

#[derive(Debug, Clone, Copy, PartialEq, Serialize)]
pub enum Site { Ao3, Syosetu }

impl Site {
    pub fn id(self) -> &'static str { match self { Site::Ao3 => "ao3", Site::Syosetu => "syosetu" } }
    pub fn label(self) -> &'static str { match self { Site::Ao3 => "Archive of Our Own", Site::Syosetu => "小説家になろう" } }
    /// Seconds to wait between requests to the site.
    pub fn delay_secs(self) -> u64 { match self { Site::Ao3 => 8, Site::Syosetu => 3 } }
    pub fn from_id(id: &str) -> Option<Site> { [Site::Ao3, Site::Syosetu].into_iter().find(|s| s.id() == id) }
}

/// Which site a link belongs to: a work or series on AO3, or a story on Syosetu.
pub fn detect(url: &str) -> Option<Site> {
    let (host, path) = split_url(url)?;
    let host = host.to_lowercase();
    if (host.ends_with("archiveofourown.org") || host.ends_with("ao3.org")) && (ao3_work_id(url).is_some() || ao3_series_id(url).is_some()) { return Some(Site::Ao3); }
    if matches!(host.as_str(), "ncode.syosetu.com" | "novel18.syosetu.com" | "syosetu.com") && ncode(path).is_some() { return Some(Site::Syosetu); }
    None
}

fn split_url(url: &str) -> Option<(&str, &str)> {
    let rest = url.trim().strip_prefix("https://").or_else(|| url.trim().strip_prefix("http://"))?;
    let end = rest.find('/').unwrap_or(rest.len());
    Some((&rest[..end], &rest[end..]))
}

fn id_after(url: &str, marker: &str) -> Option<String> {
    let at = url.find(marker)? + marker.len();
    let id: String = url[at..].chars().take_while(char::is_ascii_digit).collect();
    (!id.is_empty()).then_some(id)
}
pub fn ao3_work_id(url: &str) -> Option<String> { id_after(url, "/works/") }
pub fn ao3_series_id(url: &str) -> Option<String> { id_after(url, "/series/") }

/// `n1234ab` in `/n1234ab/12/`: n, four digits, one to three letters.
pub fn ncode(path: &str) -> Option<String> {
    path.split('/').map(str::to_lowercase).find(|s| {
        let Some(rest) = s.strip_prefix('n') else { return false };
        let (digits, letters) = rest.split_at(rest.find(|c: char| !c.is_ascii_digit()).unwrap_or(rest.len()));
        digits.len() == 4 && (1..=3).contains(&letters.len()) && letters.chars().all(|c| c.is_ascii_lowercase())
    })
}

#[derive(Debug, Clone, Default, Serialize)]
pub struct StoryMeta {
    pub site: String,
    pub remote_id: String,
    pub url: String,
    pub title: String,
    pub author: String,
    pub summary: String,
    pub language: String,
    pub tags: Vec<String>,
    pub rating: Option<String>,
    pub words: Option<i64>,
    pub chapters: Option<usize>,
    pub complete: bool,
    pub updated: Option<String>,
    pub series: Option<String>,
    pub series_index: Option<f64>,
    pub notes_before: Option<String>,
    pub notes_after: Option<String>,
    pub adult_site: bool,
    /// A one-part story (Syosetu short story), read from the story page itself.
    pub single: bool,
}

#[derive(Debug, Clone, Default)]
pub struct Chapter {
    pub title: String,
    /// Clean XHTML, no heading.
    pub html: String,
    pub notes_before: Option<String>,
    pub notes_after: Option<String>,
}

fn sel(s: &str) -> Selector { Selector::parse(s).expect("fixed selector") }
fn text(e: Option<ElementRef>) -> String { e.map(|e| e.text().collect::<Vec<_>>().join(" ")).unwrap_or_default().split_whitespace().collect::<Vec<_>>().join(" ") }
fn first<'a>(h: &'a Html, s: &str) -> Option<ElementRef<'a>> { h.select(&sel(s)).next() }
fn first_in<'a>(e: ElementRef<'a>, s: &str) -> Option<ElementRef<'a>> { e.select(&sel(s)).next() }

/// Turns messy page HTML into well-formed XHTML for an EPUB: keeps paragraphs, emphasis and ruby, drops scripts,
/// images and links (links are no use offline; their text stays).
pub fn sanitize(html: &str) -> String {
    const KEEP: &[&str] = &["p", "br", "hr", "em", "i", "strong", "b", "u", "s", "sub", "sup", "blockquote", "h1", "h2", "h3", "h4", "h5", "h6", "ul", "ol", "li", "ruby", "rt", "rp", "rb", "span", "div", "pre", "code", "small", "big", "table", "tr", "td", "th", "tbody", "thead", "center", "del", "ins", "dl", "dt", "dd"];
    const DROP: &[&str] = &["script", "style", "iframe", "form", "input", "button", "noscript", "img", "svg", "video", "audio"];
    fn walk(n: ego_tree::NodeRef<Node>, out: &mut String) {
        match n.value() {
            Node::Text(t) => out.push_str(&xml_escape(t).replace("&quot;", "\"")),
            Node::Element(e) => {
                let tag = e.name();
                // "landmark" headings are screen-reader labels such as "Chapter Text".
                if DROP.contains(&tag) || e.classes().any(|c| c == "landmark") { return; }
                if !KEEP.contains(&tag) { return n.children().for_each(|c| walk(c, out)); }
                let name = if tag == "center" { "div" } else { tag };
                if matches!(name, "br" | "hr") { return out.push_str(&format!("<{name}/>")); }
                let align = e.attr("align").filter(|a| matches!(*a, "center" | "right" | "left")).map(|a| format!(" style=\"text-align:{a}\"")).unwrap_or_default();
                out.push_str(&format!("<{name}{align}>"));
                n.children().for_each(|c| walk(c, out));
                out.push_str(&format!("</{name}>"));
            }
            _ => n.children().for_each(|c| walk(c, out)),
        }
    }
    let frag = Html::parse_fragment(html);
    let mut out = String::new();
    frag.tree.root().children().for_each(|c| walk(c, &mut out));
    out
}
fn clean(e: Option<ElementRef>) -> Option<String> { e.map(|e| sanitize(&e.inner_html())).filter(|s| !s.trim().is_empty()) }

// ------------------------------------------------------------------------------------------------ AO3

pub fn ao3_work_url(id: &str) -> String { format!("https://archiveofourown.org/works/{id}") }

/// Fails with a sentence the user can act on when AO3 shows a gate instead of the work.
fn ao3_check_access(h: &Html, raw: &str, allow_adult: bool) -> Result<()> {
    if raw.contains("This work could have adult content") || first(h, "p.caution").is_some() {
        return err(if allow_adult { "AO3 asked for an adult-content confirmation." } else { "This work is marked as adult content. Turn on \"Allow adult works on AO3\" in Settings to download it." });
    }
    if first(h, "#workskin").is_none() && (raw.contains("only available to registered users") || first(h, "form#new_user_session_small").is_some() || first(h, "#loginform").is_some()) {
        return err("This work is only for logged-in AO3 users. Signing in is not supported in this app yet.");
    }
    Ok(())
}

fn ao3_language(name: &str) -> &'static str {
    match name.to_lowercase().as_str() { "english" => "en", "русский" | "russian" => "ru", "日本語" | "japanese" => "ja", "中文-普通话 國語" | "中文" | "chinese" => "zh", "español" => "es", "français" => "fr", "deutsch" => "de", n if n.contains("中文") => "zh", _ => "en" }
}

/// "3/10" or "3/?": chapters posted, and chapters planned if known.
fn ao3_progress(h: &Html) -> (usize, Option<usize>) {
    let t = text(first(h, "dd.chapters"));
    let mut p = t.split('/');
    (p.next().and_then(|d| d.trim().parse().ok()).unwrap_or(0), p.next().and_then(|d| d.trim().parse().ok()))
}

/// What the "entire work" page says: details and every chapter.
pub fn ao3_work(raw: &str, id: &str, allow_adult: bool) -> Result<(StoryMeta, Vec<Chapter>)> {
    let h = Html::parse_document(raw);
    ao3_check_access(&h, raw, allow_adult)?;
    let title = text(first(&h, "h2.title.heading"));
    let authors: Vec<String> = h.select(&sel("h3.byline a[rel=author]")).map(|a| text(Some(a))).filter(|s| !s.is_empty()).collect();
    let (done, total) = ao3_progress(&h);
    let status = text(first(&h, "dd.status"));
    let tags = ["dd.fandom a.tag", "dd.relationship a.tag", "dd.freeform a.tag"].iter().flat_map(|s| h.select(&sel(s)).map(|a| text(Some(a))).collect::<Vec<_>>()).collect();
    let pos = first(&h, "dd.series span.position");
    let part = pos.and_then(|p| p.text().collect::<String>().split("Part ").nth(1).and_then(|r| r.split_whitespace().next().and_then(|n| n.parse::<f64>().ok())));
    let summary = first(&h, "div.preface.group div.summary blockquote.userstuff").or_else(|| first(&h, "div.summary blockquote.userstuff"));
    let rating = text(first(&h, "dd.rating a.tag"));
    let meta = StoryMeta {
        site: "ao3".into(), remote_id: id.into(), url: ao3_work_url(id),
        title: if title.is_empty() { format!("AO3 work {id}") } else { title },
        author: if authors.is_empty() { "Anonymous".into() } else { authors.join(", ") },
        summary: summary.map(|s| s.text().collect::<String>().trim().to_string()).unwrap_or_default(),
        language: ao3_language(&text(first(&h, "dd.language"))).into(),
        tags, rating: (!rating.is_empty()).then_some(rating),
        words: text(first(&h, "dd.words")).chars().filter(char::is_ascii_digit).collect::<String>().parse().ok(),
        chapters: Some(done), complete: total.is_some_and(|t| done >= t),
        updated: Some(if status.is_empty() { text(first(&h, "dd.published")) } else { status }),
        series: pos.and_then(|p| first_in(p, "a")).map(|a| text(Some(a))), series_index: part,
        notes_before: clean(first(&h, "div.preface.group div.notes.module blockquote.userstuff")),
        notes_after: clean(first(&h, "#work_endnotes blockquote.userstuff")),
        adult_site: false, single: false,
    };
    let blocks: Vec<ElementRef> = h.select(&sel("#chapters > div.chapter")).collect();
    let chapters = if blocks.is_empty() {
        let body = first(&h, "#chapters > div.userstuff").or_else(|| first(&h, "#chapters .userstuff"));
        let Some(body) = body else { return err("AO3 page changed: chapter text not found") };
        vec![Chapter { title: meta.title.clone(), html: sanitize(&body.inner_html()), ..Default::default() }]
    } else {
        let mut out = vec![];
        for (i, c) in blocks.iter().enumerate() {
            let body = first_in(*c, "div.userstuff.module").or_else(|| first_in(*c, "div.userstuff"));
            let Some(body) = body else { return err("AO3 page changed: chapter text not found") };
            let html = sanitize(&body.inner_html());
            let t = text(first_in(*c, "div.chapter.preface.group h3.title, h3.title"));
            out.push(Chapter {
                title: if t.is_empty() { format!("Chapter {}", i + 1) } else { t }, html,
                notes_before: clean(first_in(*c, "div.chapter.preface.group div.notes blockquote.userstuff")),
                notes_after: clean(first_in(*c, "div.end.notes blockquote.userstuff")),
            });
        }
        out
    };
    Ok((meta, chapters))
}

/// From the plain work page: chapters posted so far, the status line, and whether it is finished.
pub fn ao3_check(raw: &str, allow_adult: bool) -> Result<(usize, Option<String>, bool)> {
    let h = Html::parse_document(raw);
    ao3_check_access(&h, raw, allow_adult)?;
    let (done, total) = ao3_progress(&h);
    Ok((done, Some(text(first(&h, "dd.status"))), total.is_some_and(|t| done >= t)))
}

/// The works listed on one page of a series, and whether there is a next page.
pub fn ao3_series_page(raw: &str) -> (Vec<String>, bool) {
    let h = Html::parse_document(raw);
    let works = h.select(&sel("ul.series.work li.work h4.heading a")).filter_map(|a| a.value().attr("href").and_then(ao3_work_id)).map(|id| ao3_work_url(&id)).collect();
    (works, first(&h, "ol.pagination li.next a").is_some())
}

// ------------------------------------------------------------------------------------------- Syosetu

pub fn syosetu_host(r18: bool) -> &'static str { if r18 { "novel18.syosetu.com" } else { "ncode.syosetu.com" } }
pub fn syosetu_api_url(code: &str, r18: bool) -> String { format!("https://api.syosetu.com/{}/api/?out=json&ncode={code}", if r18 { "novel18api" } else { "novelapi" }) }
pub fn syosetu_episode_url(code: &str, n: usize, r18: bool) -> String { format!("https://{}/{code}/{n}/", syosetu_host(r18)) }

/// The API answers `[{"allcount":1},{...story...}]`.
fn syosetu_story(api: &str) -> Result<Value> {
    let v: Value = serde_json::from_str(api)?;
    match v.as_array().and_then(|a| a.get(1)) { Some(s) => Ok(s.clone()), None => err("Syosetu: story not found") }
}

pub fn syosetu_meta(api: &str, code: &str, r18: bool) -> Result<StoryMeta> {
    let j = syosetu_story(api)?;
    let s = |k: &str| j[k].as_str().unwrap_or("").to_string();
    let short = j["novel_type"].as_i64() == Some(2);
    Ok(StoryMeta {
        site: "syosetu".into(), remote_id: code.into(), url: format!("https://{}/{code}/", syosetu_host(r18)),
        title: if s("title").is_empty() { code.into() } else { s("title") }, author: s("writer"), summary: s("story"), language: "ja".into(),
        tags: s("keyword").split_whitespace().map(String::from).collect(),
        words: j["length"].as_i64(), chapters: if short { Some(1) } else { j["general_all_no"].as_u64().map(|n| n as usize) },
        complete: j["end"].as_i64() == Some(0),
        updated: j["general_lastup"].as_str().or(j["novelupdated_at"].as_str()).map(String::from),
        adult_site: r18, single: short, ..Default::default()
    })
}

/// (chapters on the site, last update, finished) from the API.
pub fn syosetu_check(api: &str) -> Result<(usize, Option<String>, bool)> {
    let j = syosetu_story(api)?;
    let short = j["novel_type"].as_i64() == Some(2);
    Ok((if short { 1 } else { j["general_all_no"].as_u64().unwrap_or(0) as usize }, j["general_lastup"].as_str().or(j["novelupdated_at"].as_str()).map(String::from), j["end"].as_i64() == Some(0)))
}

/// One episode page. The current layout (2024 on) first, the old one second.
pub fn syosetu_episode(raw: &str, fallback_title: &str) -> Result<Chapter> {
    let h = Html::parse_document(raw);
    let title = ["h1.p-novel__title.p-novel__title--rensai", ".p-novel__subtitle-episode", ".novel_subtitle", "h1.p-novel__title"].iter()
        .find_map(|s| first(&h, s).map(|e| text(Some(e))).filter(|t| !t.is_empty())).unwrap_or_else(|| fallback_title.to_string());
    let main: Vec<String> = h.select(&sel(".p-novel__text")).filter(|e| !e.value().classes().any(|c| c == "p-novel__text--preface" || c == "p-novel__text--afterword")).map(|e| sanitize(&e.inner_html())).collect();
    let section = |sels: &[&str]| sels.iter().find_map(|s| first(&h, s).filter(|e| !text(Some(*e)).is_empty())).map(|e| sanitize(&e.inner_html()));
    let html = if main.is_empty() { section(&["#novel_honbun", ".js-novel-text"]) } else { Some(main.join("\n")) };
    let Some(html) = html else { return err("Syosetu page changed: the story text was not found") };
    Ok(Chapter { title, html, notes_before: section(&[".p-novel__text--preface", "#novel_p"]), notes_after: section(&[".p-novel__text--afterword", "#novel_a"]) })
}

#[cfg(test)]
mod tests {
    use super::*;

    const WORK: &str = r#"<html><body><div id="workskin">
      <div class="preface group"><h2 class="title heading"> Night  Train </h2><h3 class="byline heading"><a rel="author" href="/users/a">Ann</a>, <a rel="author">Bo</a></h3>
        <div class="summary module"><blockquote class="userstuff"><p>A ride.</p></blockquote></div>
        <div class="notes module"><blockquote class="userstuff"><p>Hello readers</p></blockquote></div></div>
      <dl class="work meta"><dd class="rating"><a class="tag">Teen</a></dd><dd class="fandom"><a class="tag">Trains</a></dd><dd class="freeform"><a class="tag">Slow</a></dd>
        <dd class="language">English</dd><dd class="words">12,345</dd><dd class="chapters">2/3</dd><dd class="status">Updated: 2026-01-02</dd>
        <dd class="series"><span class="position">Part 2 of <a href="/series/1">Rails</a></span></dd></dl>
      <div id="chapters">
        <div class="chapter"><div class="chapter preface group"><h3 class="title">Chapter 1: Depart</h3></div><div class="userstuff module"><h3 class="landmark heading">Chapter Text</h3><p>The <em>train</em> left. <a href="x">Link</a><img src="x.png"/><script>bad()</script></p></div></div>
        <div class="chapter"><div class="chapter preface group"><h3 class="title">Chapter 2</h3><div class="notes module"><blockquote class="userstuff"><p>Before</p></blockquote></div></div><div class="userstuff module"><p>It arrived &amp; stopped.</p></div></div>
      </div></div></body></html>"#;

    #[test]
    fn links_are_told_apart_by_site() {
        assert_eq!(detect("https://archiveofourown.org/works/123/chapters/9"), Some(Site::Ao3));
        assert_eq!(detect("https://archiveofourown.org/series/55"), Some(Site::Ao3));
        assert_eq!(detect("https://ncode.syosetu.com/n1234ab/5/"), Some(Site::Syosetu));
        assert_eq!(detect("https://novel18.syosetu.com/n0001a/"), Some(Site::Syosetu));
        assert_eq!((detect("https://example.com/works/1"), detect("https://archiveofourown.org/tags/x"), detect("not a link")), (None, None, None));
        assert_eq!(ao3_work_id("https://archiveofourown.org/works/123?view_adult=true").as_deref(), Some("123"));
        assert_eq!(ncode("/N1234AB/").as_deref(), Some("n1234ab"));
    }

    #[test]
    fn an_ao3_work_gives_details_and_clean_chapters() {
        let (m, ch) = ao3_work(WORK, "42", false).unwrap();
        assert_eq!((m.title.as_str(), m.author.as_str(), m.language.as_str(), m.words, m.chapters, m.complete), ("Night Train", "Ann, Bo", "en", Some(12345), Some(2), false));
        assert_eq!((m.series.as_deref(), m.series_index, m.tags.len(), m.rating.as_deref()), (Some("Rails"), Some(2.0), 2, Some("Teen")));
        assert_eq!(m.notes_before.as_deref(), Some("<p>Hello readers</p>"));
        assert_eq!(ch.len(), 2);
        assert_eq!((ch[0].title.as_str(), ch[0].html.as_str()), ("Chapter 1: Depart", "<p>The <em>train</em> left. Link</p>"));
        assert_eq!((ch[1].html.as_str(), ch[1].notes_before.as_deref()), ("<p>It arrived &amp; stopped.</p>", Some("<p>Before</p>")));
        assert_eq!(ao3_check(WORK, false).unwrap(), (2, Some("Updated: 2026-01-02".into()), false));
    }

    #[test]
    fn gates_and_missing_text_are_explained() {
        let adult = r#"<html><body><p class="caution">adult</p></body></html>"#;
        assert!(ao3_work(adult, "1", false).unwrap_err().to_string().contains("adult content"));
        assert!(ao3_work(r#"<html><body><form id="new_user_session_small"></form></body></html>"#, "1", false).unwrap_err().to_string().contains("logged-in"));
        assert!(ao3_work("<html><body><div id=\"workskin\"></div></body></html>", "1", false).is_err());
        let (w, more) = ao3_series_page(r#"<ul class="series work"><li class="work"><h4 class="heading"><a href="/works/7">A</a></h4></li></ul><ol class="pagination"><li class="next"><a>Next</a></li></ol>"#);
        assert_eq!((w, more), (vec!["https://archiveofourown.org/works/7".to_string()], true));
    }

    #[test]
    fn syosetu_details_and_episodes_are_read_in_both_layouts() {
        let api = r#"[{"allcount":1},{"title":"月","writer":"作者","story":"あらすじ","keyword":"異世界 ファンタジー","length":5000,"general_all_no":12,"end":1,"novel_type":1,"general_lastup":"2026-01-01 10:00:00"}]"#;
        let m = syosetu_meta(api, "n1234ab", false).unwrap();
        assert_eq!((m.title.as_str(), m.chapters, m.complete, m.tags.len(), m.language.as_str()), ("月", Some(12), false, 2, "ja"));
        assert_eq!(syosetu_check(api).unwrap(), (12, Some("2026-01-01 10:00:00".into()), false));
        assert!(syosetu_meta("[{\"allcount\":0}]", "n1", false).is_err());
        let new = r#"<h1 class="p-novel__title p-novel__title--rensai">第一話</h1><div class="p-novel__text p-novel__text--preface"><p>前書き</p></div><div class="p-novel__text"><p>本文</p><p><ruby>漢<rt>かん</rt></ruby></p></div><div class="p-novel__text p-novel__text--afterword"><p>後書き</p></div>"#;
        let c = syosetu_episode(new, "x").unwrap();
        assert_eq!((c.title.as_str(), c.html.as_str(), c.notes_before.as_deref(), c.notes_after.as_deref()), ("第一話", "<p>本文</p><p><ruby>漢<rt>かん</rt></ruby></p>", Some("<p>前書き</p>"), Some("<p>後書き</p>")));
        let old = r#"<p class="novel_subtitle">題</p><div id="novel_honbun"><p>古い</p></div>"#;
        assert_eq!(syosetu_episode(old, "x").unwrap().html, "<p>古い</p>");
        assert!(syosetu_episode("<html></html>", "x").is_err());
        assert_eq!(syosetu_episode_url("n1234ab", 3, true), "https://novel18.syosetu.com/n1234ab/3/");
    }
}
