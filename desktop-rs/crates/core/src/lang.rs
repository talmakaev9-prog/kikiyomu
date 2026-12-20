//! Which language a book is in: the book's own metadata when it is usable, else a guess from a sample of its text.
//! Scripts decide the languages that have their own (Japanese, Korean, Chinese, Russian, Arabic, Hindi, Greek, Hebrew, Thai);
//! common words decide between the Latin-script languages. A short or mixed sample gives no answer rather than a bad one.

/// Common words, lowercase, that mark each Latin-script language. Chosen to be frequent and not shared with the others.
const WORDS: [(&str, &[&str]); 9] = [
    ("en", &["the", "and", "of", "to", "was", "with", "that", "his", "her", "you", "had", "not"]),
    ("es", &["el", "la", "los", "las", "que", "una", "por", "con", "para", "del", "pero", "como"]),
    ("fr", &["le", "les", "des", "une", "est", "que", "pas", "dans", "pour", "qui", "avec", "elle"]),
    ("de", &["der", "die", "und", "das", "nicht", "ich", "mit", "ein", "eine", "sie", "auf", "ist"]),
    ("it", &["il", "gli", "che", "non", "una", "con", "per", "sono", "della", "come", "anche", "più"]),
    ("pt", &["os", "as", "uma", "não", "com", "para", "que", "mais", "foi", "ela", "dos", "são"]),
    ("nl", &["de", "het", "een", "van", "en", "niet", "dat", "ik", "hij", "zij", "met", "was"]),
    ("sv", &["och", "att", "det", "som", "inte", "han", "hon", "med", "för", "var", "till", "den"]),
    ("pl", &["nie", "się", "na", "jest", "że", "to", "jak", "ale", "po", "czy", "tak", "już"]),
];

/// The two-letter code for what a book's metadata says ("en-GB", "eng", "Japanese", "ja_JP"), or None when it says nothing usable.
pub fn normalize(tag: &str) -> Option<String> {
    let t = tag.trim().to_lowercase().replace('_', "-");
    let head = t.split('-').next().unwrap_or("");
    let two = match head {
        "eng" | "english" => "en", "jpn" | "japanese" => "ja", "zho" | "chi" | "chinese" => "zh", "spa" | "spanish" => "es", "fra" | "fre" | "french" => "fr",
        "deu" | "ger" | "german" => "de", "ita" | "italian" => "it", "por" | "portuguese" => "pt", "rus" | "russian" => "ru", "kor" | "korean" => "ko",
        "hin" | "hindi" => "hi", "ara" | "arabic" => "ar", "nld" | "dut" | "dutch" => "nl", "pol" | "polish" => "pl", "tur" | "turkish" => "tr",
        h if h.len() == 2 && h.chars().all(|c| c.is_ascii_lowercase()) => h,
        _ => return None,
    };
    Some(two.into())
}

/// A guess from the text itself: None when the sample is too short or too mixed to say.
pub fn detect(text: &str) -> Option<&'static str> {
    let sample: String = text.chars().take(4000).collect();
    let (mut kana, mut han, mut hangul, mut cyr, mut arab, mut deva, mut greek, mut hebrew, mut thai, mut letters) = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
    for c in sample.chars().filter(|c| c.is_alphabetic()) {
        letters += 1;
        match c as u32 {
            0x3040..=0x30FF => kana += 1, 0x4E00..=0x9FFF | 0x3400..=0x4DBF => han += 1, 0xAC00..=0xD7AF | 0x1100..=0x11FF => hangul += 1,
            0x0400..=0x04FF => cyr += 1, 0x0600..=0x06FF => arab += 1, 0x0900..=0x097F => deva += 1, 0x0370..=0x03FF => greek += 1, 0x0590..=0x05FF => hebrew += 1, 0x0E00..=0x0E7F => thai += 1,
            _ => {}
        }
    }
    if letters < 20 { return None; }
    let share = |n: usize| n * 100 / letters;
    // Japanese uses Han characters too, so any real amount of kana decides it.
    if share(kana) >= 10 { return Some("ja"); }
    for (n, code) in [(han, "zh"), (hangul, "ko"), (cyr, "ru"), (arab, "ar"), (deva, "hi"), (greek, "el"), (hebrew, "he"), (thai, "th")] { if share(n) >= 40 { return Some(code); } }
    let lower = sample.to_lowercase();
    let words: Vec<&str> = lower.split(|c: char| !c.is_alphabetic()).filter(|w| !w.is_empty()).collect();
    if words.len() < 25 { return None; }
    let mut scores: Vec<(usize, &str)> = WORDS.iter().map(|(code, list)| (words.iter().filter(|w| list.contains(w)).count(), *code)).collect();
    scores.sort_by(|a, b| b.cmp(a));
    // The winner must clearly lead, or the text is too mixed to say.
    (scores[0].0 * 100 >= words.len() * 8 && scores[0].0 * 10 >= scores[1].0 * 13).then_some(scores[0].1)
}

/// The language to read a book in: its metadata, unless that is missing or the text is plainly another script.
pub fn resolve(meta: &str, text: &str) -> String {
    match (normalize(meta), detect(text)) {
        (Some(m), Some(d)) if m != d && ["ja", "zh", "ko", "ru", "ar", "hi", "el", "he", "th"].contains(&d) => d.into(),
        (Some(m), _) => m,
        (None, Some(d)) => d.into(),
        (None, None) => "en".into(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn metadata_tags_become_two_letter_codes() {
        assert_eq!(normalize("en-GB").as_deref(), Some("en"));
        assert_eq!(normalize("jpn").as_deref(), Some("ja"));
        assert_eq!(normalize("ja_JP").as_deref(), Some("ja"));
        assert_eq!(normalize("German").as_deref(), Some("de"));
        assert_eq!(normalize(""), None);
        assert_eq!(normalize("und"), None);
    }

    #[test]
    fn scripts_and_common_words_decide_the_language() {
        assert_eq!(detect("吾輩は猫である。名前はまだ無い。どこで生れたかとんと見当がつかぬ。"), Some("ja"));
        assert_eq!(detect("天下大势，分久必合，合久必分。周末七国分争，并入于秦。"), Some("zh"));
        assert_eq!(detect("Война и мир. Все счастливые семьи похожи друг на друга, каждая несчастливая семья несчастлива по-своему."), Some("ru"));
        assert_eq!(detect("모든 행복한 가정은 서로 비슷하지만 모든 불행한 가정은 저마다의 이유로 불행하다."), Some("ko"));
        let de = "Es war einmal ein König, der hatte eine Tochter, und die war so schön, dass die Sonne selbst sich wunderte, wenn sie ihr ins Gesicht schien. Sie ging nicht oft aus dem Haus, aber wenn sie es tat, dann sahen alle auf sie.";
        let es = "En un lugar de la Mancha, de cuyo nombre no quiero acordarme, no ha mucho tiempo que vivía un hidalgo de los de lanza en astillero, que tenía una rodela y un rocín flaco, y los días por la tarde con los amigos, pero nunca para nada.";
        let en = "It was the best of times, it was the worst of times, it was the age of wisdom, it was the age of foolishness, and the people of that town had not seen a stranger with his kind of face since the war ended.";
        assert_eq!((detect(de), detect(es), detect(en)), (Some("de"), Some("es"), Some("en")));
        assert_eq!(detect("Hi."), None);
    }

    #[test]
    fn metadata_wins_unless_the_text_is_plainly_another_script() {
        let ja = "吾輩は猫である。名前はまだ無い。どこで生れたかとんと見当がつかぬ。";
        assert_eq!(resolve("en", "A short line."), "en");
        assert_eq!(resolve("en", ja), "ja");
        assert_eq!(resolve("", ja), "ja");
        assert_eq!(resolve("", ""), "en");
    }
}
