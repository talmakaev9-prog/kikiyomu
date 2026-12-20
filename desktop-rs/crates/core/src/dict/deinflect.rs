//! Word finding for dictionaries: Japanese de-inflection (rule based, over-generates; the dictionary decides),
//! English lemmatising, a Russian suffix stripper, and pinyin tone marks.
use std::collections::HashSet;
use std::sync::OnceLock;

const U: [&str; 9] = ["う", "く", "ぐ", "す", "つ", "ぬ", "ぶ", "む", "る"];
const I: [&str; 9] = ["い", "き", "ぎ", "し", "ち", "に", "び", "み", "り"];
const A: [&str; 9] = ["わ", "か", "が", "さ", "た", "な", "ば", "ま", "ら"];
const E: [&str; 9] = ["え", "け", "げ", "せ", "て", "ね", "べ", "め", "れ"];
const O: [&str; 9] = ["お", "こ", "ご", "そ", "と", "の", "ぼ", "も", "ろ"];

fn ja_rules() -> &'static Vec<(String, String)> {
    static RULES: OnceLock<Vec<(String, String)>> = OnceLock::new();
    RULES.get_or_init(|| {
        let mut r: Vec<(String, String)> = vec![];
        let mut add = |from: String, to: &str| r.push((from, to.to_string()));
        let rows = |add: &mut dyn FnMut(String, &str), from: &[&str; 9], suffix: &str| for k in 0..9 { add(format!("{}{suffix}", from[k]), U[k]) };
        for s in ["ます", "ました", "ません", "ませんでした", "ましょう", "まして", "たい", "たかった", "たくない", "たくて", "たがる", "なさい", "そう"] {
            rows(&mut add, &I, s);
            add(s.into(), "る");
        }
        for s in ["ない", "なかった", "なくて", "なければ", "ず", "ずに", "ぬ", "れる", "せる", "れた", "せた", "れない", "せない"] { rows(&mut add, &A, s); }
        for s in ["ない", "なかった", "なくて", "なければ", "ず", "ずに", "られる", "させる", "られた", "させた", "よう", "れば", "ろ", "よ"] { add(s.into(), "る"); }
        rows(&mut add, &E, "る"); // potential: 書ける -> 書く
        rows(&mut add, &E, "ば"); // conditional
        rows(&mut add, &E, "た"); // potential past (rough)
        rows(&mut add, &O, "う"); // volitional
        for tail in ["", "は", "も", "いる", "いた", "います", "る", "た", "ら", "り", "しまう", "しまった", "おく", "ください"] {
            for t in ["て", "た"] {
                let d = if t == "て" { "で" } else { "だ" };
                if t == "た" && !tail.is_empty() && tail != "ら" && tail != "り" { continue; }
                for base in ["う", "つ", "る", "く"] { add(format!("っ{t}{tail}"), base); }
                add(format!("い{t}{tail}"), "く");
                add(format!("し{t}{tail}"), "す");
                add(format!("し{t}{tail}"), "する");
                add(format!("{t}{tail}"), "る");
                add(format!("き{t}{tail}"), "くる");
                add(format!("来{t}{tail}"), "来る");
                for base in ["む", "ぶ", "ぬ"] { add(format!("ん{d}{tail}"), base); }
                add(format!("い{d}{tail}"), "ぐ");
            }
        }
        for s in ["ちゃう", "ちゃった"] {
            for base in ["う", "つ", "る"] { add(format!("っ{s}"), base); }
            add(format!("い{s}"), "く");
            add(s.into(), "る");
        }
        for s in ["します", "しました", "しない", "しなかった", "した", "して", "される", "された", "させる", "しよう", "すれば", "しろ"] { add(s.into(), "する"); }
        for s in ["きます", "きました", "こない", "こなかった", "きた", "きて", "こよう", "くれば", "こい"] { add(s.into(), "くる"); }
        for s in ["来ます", "来ました", "来ない", "来なかった", "来た", "来て", "来よう", "来れば"] { add(s.into(), "来る"); }
        for s in ["く", "かった", "くない", "くなかった", "くて", "ければ", "さ", "そう", "すぎる", "かろう", "かったら", "き"] { add(s.into(), "い"); }
        for s in ["な", "に", "だ", "です", "だった", "でした", "で"] { add(s.into(), ""); }
        r
    })
}

/// Possible dictionary forms of `word`, not including `word` itself.
pub fn deinflect_japanese(word: &str) -> Vec<String> {
    let (mut out, mut seen, mut frontier) = (vec![], HashSet::new(), vec![word.to_string()]);
    for _ in 0..2 {
        let mut next = vec![];
        for w in &frontier {
            let n = w.chars().count();
            for (from, to) in ja_rules() {
                let c = if n > from.chars().count() && w.ends_with(from.as_str()) { format!("{}{to}", &w[..w.len() - from.len()]) }
                    else if w == from && !to.is_empty() && w != to { to.clone() } else { continue };
                if !c.is_empty() && c != word && seen.insert(c.clone()) { out.push(c.clone()); next.push(c); }
            }
        }
        if next.is_empty() { break; }
        frontier = next;
    }
    out
}

const EN_IRREGULAR: &[(&str, &str)] = &[
    ("was", "be"), ("were", "be"), ("been", "be"), ("is", "be"), ("are", "be"), ("am", "be"), ("had", "have"), ("has", "have"), ("did", "do"), ("does", "do"), ("done", "do"),
    ("went", "go"), ("gone", "go"), ("ran", "run"), ("saw", "see"), ("seen", "see"), ("came", "come"), ("took", "take"), ("taken", "take"), ("made", "make"), ("said", "say"),
    ("got", "get"), ("gotten", "get"), ("knew", "know"), ("known", "know"), ("thought", "think"), ("told", "tell"), ("found", "find"), ("gave", "give"), ("given", "give"),
    ("felt", "feel"), ("left", "leave"), ("brought", "bring"), ("began", "begin"), ("begun", "begin"), ("kept", "keep"), ("held", "hold"), ("stood", "stand"), ("heard", "hear"),
    ("meant", "mean"), ("met", "meet"), ("paid", "pay"), ("sat", "sit"), ("spoke", "speak"), ("spoken", "speak"), ("lay", "lie"), ("led", "lead"), ("grew", "grow"),
    ("grown", "grow"), ("lost", "lose"), ("fell", "fall"), ("fallen", "fall"), ("sent", "send"), ("built", "build"), ("understood", "understand"), ("drew", "draw"),
    ("drawn", "draw"), ("broke", "break"), ("broken", "break"), ("spent", "spend"), ("rose", "rise"), ("risen", "rise"), ("drove", "drive"), ("driven", "drive"),
    ("bought", "buy"), ("wore", "wear"), ("worn", "wear"), ("chose", "choose"), ("chosen", "choose"), ("ate", "eat"), ("eaten", "eat"), ("wrote", "write"),
    ("written", "write"), ("flew", "fly"), ("flown", "fly"), ("threw", "throw"), ("thrown", "throw"), ("caught", "catch"), ("fought", "fight"), ("taught", "teach"),
    ("sold", "sell"), ("slept", "sleep"), ("men", "man"), ("women", "woman"), ("children", "child"), ("feet", "foot"), ("teeth", "tooth"), ("mice", "mouse"),
    ("better", "good"), ("best", "good"), ("worse", "bad"), ("worst", "bad"),
];

pub fn lemmatize_english(w: &str) -> Vec<String> {
    let s = w.to_lowercase();
    let mut out: Vec<String> = vec![];
    let mut add = |x: &str| { if x.chars().count() >= 2 && x != s && !out.iter().any(|o| o == x) { out.push(x.to_string()) } };
    if let Some((_, l)) = EN_IRREGULAR.iter().find(|(k, _)| *k == s) { add(l); }
    let cut = |n: usize| &s[..s.len() - n];
    if let Some(x) = s.strip_suffix("'s") { add(x); }
    if s.ends_with("ies") { add(&format!("{}y", cut(3))); }
    if s.ends_with("es") { add(cut(2)); }
    if s.ends_with('s') && !s.ends_with("ss") { add(cut(1)); }
    if s.ends_with("ied") { add(&format!("{}y", cut(3))); }
    for (suffix, n) in [("ed", 2), ("ing", 3)] {
        if s.ends_with(suffix) {
            let st = cut(n);
            add(st);
            add(&format!("{st}e"));
            let b = st.as_bytes();
            if b.len() > 2 && b[b.len() - 1] == b[b.len() - 2] { add(&st[..st.len() - 1]); }
        }
    }
    if s.ends_with("ier") { add(&format!("{}y", cut(3))); }
    if s.ends_with("iest") { add(&format!("{}y", cut(4))); }
    if s.ends_with("er") { add(cut(2)); }
    if s.ends_with("est") { add(cut(3)); }
    if s.ends_with("ly") { add(cut(2)); }
    out
}

const RU_ENDINGS: &[&str] = &["иями", "ями", "ами", "ого", "его", "ому", "ему", "ыми", "ими", "ешь", "ишь", "ете", "ите", "ться", "тся", "ала", "яла", "ила", "ела", "ало", "ило", "али", "или", "ают", "яют", "уют", "ает", "ует", "ое", "ее", "ые", "ие", "ый", "ий", "ой", "ая", "яя", "ую", "юю", "ом", "ем", "ам", "ям", "ах", "ях", "ов", "ев", "ей", "ть", "ла", "ло", "ли", "ют", "ут", "ет", "ит", "а", "я", "о", "е", "ы", "и", "у", "ю", "ь", "й", "л"];

/// Candidate stems for a Russian word, for a prefix search when the dictionary has no form table.
pub fn russian_stems(w: &str) -> Vec<String> {
    let s = w.to_lowercase().replace('ё', "е");
    RU_ENDINGS.iter().filter(|e| s.chars().count() >= e.chars().count() + 3 && s.ends_with(**e)).map(|e| s[..s.len() - e.len()].to_string()).collect()
}

/// Removes the stress marks some Wiktionary words carry.
pub fn strip_stress(s: &str) -> String { s.chars().filter(|c| !matches!(c, '\u{300}' | '\u{301}')).collect() }

/// "ni3 hao3" becomes "nǐ hǎo".
pub fn pinyin_marks(numbered: &str) -> String {
    fn mark(v: char, tone: usize) -> char {
        let row = match v { 'a' => "āáǎà", 'e' => "ēéěè", 'i' => "īíǐì", 'o' => "ōóǒò", 'u' => "ūúǔù", _ => "ǖǘǚǜ" };
        row.chars().nth(tone - 1).unwrap()
    }
    numbered.split(' ').map(|syl| {
        let s = syl.replace("u:", "ü").replace('v', "ü");
        let Some(tone) = s.chars().last().and_then(|c| c.to_digit(10)).filter(|t| (1..=5).contains(t)) else { return s };
        let body: Vec<char> = s.chars().take(s.chars().count() - 1).collect();
        if !body.iter().all(|c| c.is_alphabetic()) { return s; }
        if tone == 5 { return body.into_iter().collect(); }
        let lower: Vec<char> = body.iter().flat_map(|c| c.to_lowercase()).collect();
        let at = ['a', 'e'].iter().find_map(|v| lower.iter().position(|c| c == v))
            .or_else(|| lower.windows(2).position(|w| w == ['o', 'u']))
            .or_else(|| lower.iter().rposition(|c| "aeiouü".contains(*c)));
        let mut body = body;
        if let Some(i) = at { body[i] = mark(lower[i], tone as usize); }
        body.into_iter().collect()
    }).collect::<Vec<_>>().join(" ")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn japanese_forms_lead_back_to_the_dictionary_form() {
        for (inflected, base) in [("食べます", "食べる"), ("書いた", "書く"), ("読んで", "読む"), ("行かない", "行く"), ("高かった", "高い"), ("勉強した", "勉強する")] {
            assert!(deinflect_japanese(inflected).iter().any(|c| c == base), "{inflected} should give {base}: {:?}", deinflect_japanese(inflected));
        }
        assert!(!deinflect_japanese("本").iter().any(|c| c == "本"));
    }

    #[test]
    fn english_words_give_their_base_forms() {
        for (w, base) in [("went", "go"), ("cities", "city"), ("stopped", "stop"), ("making", "make"), ("walked", "walk"), ("boxes", "box")] {
            assert!(lemmatize_english(w).iter().any(|c| c == base), "{w}: {:?}", lemmatize_english(w));
        }
        assert!(lemmatize_english("glass").iter().all(|c| c != "glas"));
    }

    #[test]
    fn pinyin_gets_its_tone_marks_and_russian_loses_endings() {
        assert_eq!(pinyin_marks("ni3 hao3"), "nǐ hǎo");
        assert_eq!(pinyin_marks("lu:4 shi1"), "lǜ shī");
        assert_eq!(pinyin_marks("ma5"), "ma");
        assert_eq!(pinyin_marks("hui4"), "huì");
        assert!(russian_stems("красивая").contains(&"красив".to_string()));
        assert_eq!(strip_stress("сло\u{301}во"), "слово");
    }
}
