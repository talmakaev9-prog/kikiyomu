//! What Kokoro offers: its voice names (and so the built-in engine's speaker numbers), the eight starter voices,
//! and the blend text a Kokoro server reads ("af_heart(0.7)+af_bella(0.3)", the same form the phone app uses).
use crate::Result;

/// The speaker numbers of the built-in model, in order: `NAMES[n]` is speaker `n`.
pub const NAMES: [&str; 53] = [
    "af_alloy", "af_aoede", "af_bella", "af_heart", "af_jessica", "af_kore", "af_nicole", "af_nova", "af_river", "af_sarah",
    "af_sky", "am_adam", "am_echo", "am_eric", "am_fenrir", "am_liam", "am_michael", "am_onyx", "am_puck", "am_santa",
    "bf_alice", "bf_emma", "bf_isabella", "bf_lily", "bm_daniel", "bm_fable", "bm_george", "bm_lewis", "ef_dora", "em_alex",
    "ff_siwis", "hf_alpha", "hf_beta", "hm_omega", "hm_psi", "if_sara", "im_nicola", "jf_alpha", "jf_gongitsune", "jf_nezumi",
    "jf_tebukuro", "jm_kumo", "pf_dora", "pm_alex", "pm_santa", "zf_xiaobei", "zf_xiaoni", "zf_xiaoxiao", "zf_xiaoyi",
    "zm_yunjian", "zm_yunxi", "zm_yunxia", "zm_yunyang",
];

/// The voices everyone starts with: four UK and four US voices (women and men), then French, Spanish, Japanese and Mandarin.
/// The rest of the model's voices are in the Voices screen's full list.
pub const STARTERS: [&str; 16] = ["af_heart", "am_michael", "af_nicole", "am_fenrir", "bf_emma", "bm_george", "bf_isabella", "bm_lewis", "ff_siwis", "ef_dora", "jf_alpha", "jf_gongitsune", "jf_nezumi", "jf_tebukuro", "jm_kumo", "zf_xiaobei"];

/// Language code, accent and gender of a voice, from its name ("bf_emma": British, female).
pub fn describe(name: &str) -> Option<(&'static str, &'static str, &'static str)> {
    let mut c = name.chars();
    let (region, gender) = (c.next()?, c.next()?);
    let (lang, accent) = match region { 'a' => ("en", "US"), 'b' => ("en", "UK"), 'j' => ("ja", "Japan"), 'z' => ("zh", "Mandarin"), 'e' => ("es", "Spain"), 'f' => ("fr", "France"), 'h' => ("hi", "India"), 'i' => ("it", "Italy"), 'p' => ("pt", "Brazil"), _ => return None };
    Some((lang, accent, if gender == 'f' { "woman" } else { "man" }))
}

/// "Heart" from "af_heart".
pub fn display(name: &str) -> String {
    let w = name.split('_').nth(1).unwrap_or(name);
    w[..1].to_uppercase() + &w[1..]
}

/// How the built-in engine stores a voice: "3:af_heart" (speaker number and name, as on the phone).
pub fn local_voice(name: &str) -> Result<String> {
    match NAMES.iter().position(|n| *n == name) { Some(i) => Ok(format!("{i}:{name}")), None => crate::err(format!("The built-in model has no voice called \"{name}\".")) }
}

/// The voice name inside a stored voice: "3:af_heart" and "af_heart" both give "af_heart". A blend is returned as it is.
pub fn plain(voice: &str) -> &str { voice.split_once(':').map_or(voice, |x| x.1) }

/// Joins voices and weights into the blend text. Weights are made to add up to 1; a single voice is just its name.
pub fn blend(parts: &[(String, f64)]) -> Result<String> {
    let parts: Vec<_> = parts.iter().filter(|p| p.1 > 0.0).collect();
    if parts.is_empty() { return crate::err("Pick at least one voice with a weight above zero."); }
    if let Some(p) = parts.iter().find(|p| !NAMES.contains(&p.0.as_str())) { return crate::err(format!("\"{}\" is not a Kokoro voice.", p.0)); }
    if parts.len() == 1 { return Ok(parts[0].0.clone()); }
    let total: f64 = parts.iter().map(|p| p.1).sum();
    Ok(parts.iter().map(|p| format!("{}({})", p.0, ((p.1 / total * 100.0).round() / 100.0))).collect::<Vec<_>>().join("+"))
}

const DATA: &str = include_str!("voices.json");

fn data() -> &'static serde_json::Value {
    static V: std::sync::OnceLock<serde_json::Value> = std::sync::OnceLock::new();
    V.get_or_init(|| serde_json::from_str(DATA).expect("voices.json is valid"))
}

/// A short sample sentence in the language, for the Preview button (English when the language has none).
pub fn sample(lang: &str) -> &'static str {
    let s = &data()["samples"];
    s[lang].as_str().or_else(|| s["en"].as_str()).unwrap_or_default()
}

/// The genre recommendations: `[{id, name, tags, voices, why}]`.
pub fn genres() -> &'static serde_json::Value { &data()["genres"] }

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn starters_exist_cover_the_mix_and_have_speaker_numbers() {
        assert!(STARTERS.iter().all(|v| NAMES.contains(v)));
        assert_eq!(local_voice("af_heart").unwrap(), "3:af_heart");
        assert!(local_voice("nope").is_err());
        assert_eq!(describe("bf_emma"), Some(("en", "UK", "woman")));
        assert_eq!(display("zf_xiaobei"), "Xiaobei");
        assert_eq!(plain("45:zf_xiaobei"), "zf_xiaobei");
    }

    #[test]
    fn data_file_covers_every_language_and_names_real_voices() {
        for n in NAMES { assert!(!sample(describe(n).unwrap().0).is_empty()); }
        assert_ne!(sample("ja"), sample("en"));
        for g in genres().as_array().unwrap() {
            for v in g["voices"].as_array().unwrap() { assert!(NAMES.contains(&v.as_str().unwrap()), "{v}"); }
        }
    }

    #[test]
    fn blends_are_normalised_and_one_voice_stays_plain() {
        let v = |n: &str, w| (n.to_string(), w);
        assert_eq!(blend(&[v("af_heart", 2.0), v("af_bella", 1.0)]).unwrap(), "af_heart(0.67)+af_bella(0.33)");
        assert_eq!(blend(&[v("af_heart", 5.0), v("af_bella", 0.0)]).unwrap(), "af_heart");
        assert!(blend(&[v("af_heart", 0.0)]).is_err());
        assert!(blend(&[v("xx_nope", 1.0)]).is_err());
    }
}
