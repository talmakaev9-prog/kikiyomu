//! Kanji to sound. The built-in model reads kana well but sends every kanji to its Chinese reader, so Japanese text is
//! rewritten in katakana first, the way a dictionary (IPAdic, built into the program) says it is pronounced.
use lindera::dictionary::load_dictionary;
use lindera::mode::Mode;
use lindera::segmenter::Segmenter;
use lindera::analysis::tokenizer::Tokenizer;
use std::sync::OnceLock;

fn tokenizer() -> Option<&'static Tokenizer> {
    static T: OnceLock<Option<Tokenizer>> = OnceLock::new();
    T.get_or_init(|| Some(Tokenizer::new(Segmenter::new(Mode::Normal, load_dictionary("embedded://ipadic").ok()?, None)))).as_ref()
}

fn has_kanji(s: &str) -> bool { s.chars().any(|c| ('\u{4e00}'..='\u{9fff}').contains(&c) || c == '々') }

/// `text` with every word that has kanji (and every particle) replaced by its pronunciation in katakana; other text is kept.
/// If the dictionary cannot be read the text is returned as it is.
pub fn to_kana(text: &str) -> String {
    let Some(t) = tokenizer() else { return text.to_string() };
    // The tokenizer drops spaces, so work on each run of non-space text and keep the spaces as they were.
    let mut out = String::with_capacity(text.len());
    for run in text.split_inclusive(char::is_whitespace) {
        let word = run.trim_end_matches(char::is_whitespace);
        out.push_str(&match t.tokenize(word) {
            Ok(tokens) if !word.is_empty() => tokens.into_iter().map(|mut tok| {
                // IPAdic details: part of speech x4, conjugation x2, base form, reading, pronunciation (は as a particle is ワ).
                let sound = tok.details().get(8).map(|s| s.to_string()).filter(|s| s != "*" && !s.is_empty());
                match sound { Some(s) if has_kanji(&tok.surface) || is_kana(&tok.surface) => s, _ => tok.surface.to_string() }
            }).collect(),
            _ => word.to_string(),
        });
        out.push_str(&run[word.len()..]);
    }
    out
}

fn is_kana(s: &str) -> bool { s.chars().all(|c| ('\u{3041}'..='\u{309f}').contains(&c)) }

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn kanji_become_katakana_and_particles_are_said_as_spoken() {
        assert_eq!(to_kana("吾輩は猫である。"), "ワガハイワネコデアル。");
        assert!(!has_kanji(&to_kana("今日はいい天気ですね。")));
    }

    #[test]
    fn other_scripts_and_punctuation_are_kept() {
        assert_eq!(to_kana("Hello, world 123."), "Hello, world 123.");
        assert_eq!(to_kana(""), "");
    }
}
