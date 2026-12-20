//! Piper voices for the languages Kokoro does not have, run by the same engine library as the built-in Kokoro voice.
//! `piper.json` lists one small (int8) voice per language; each is a download of about 20 MB kept under `models/piper/`.
use crate::features::{Feature, Source};
use crate::{err, Result};
use serde::Deserialize;
use std::path::{Path, PathBuf};

#[derive(Debug, Clone, Deserialize)]
pub struct Entry {
    pub lang: String,
    /// The language's name in its own script, and in English.
    pub native: String,
    pub english: String,
    pub name: String,
    #[serde(default)]
    pub who: String,
    pub quality: String,
    pub asset: String,
    pub size_mb: u32,
    pub sha256: String,
}

pub fn catalog() -> &'static [Entry] {
    static C: std::sync::OnceLock<Vec<Entry>> = std::sync::OnceLock::new();
    C.get_or_init(|| serde_json::from_str(include_str!("piper.json")).expect("piper.json is valid"))
}

pub fn entry(lang: &str) -> Option<&'static Entry> { catalog().iter().find(|e| e.lang == lang) }

impl Entry {
    pub fn dir(&self, models: &Path) -> PathBuf { models.join("piper").join(&self.asset) }

    /// The download as a feature the ordinary installer can fetch, check and unpack.
    pub fn feature(&self) -> Feature {
        Feature {
            id: format!("piper-{}", self.lang), label: format!("{} voice ({})", self.english, self.name), description: String::new(), size_mb: self.size_mb, default_on: false,
            kind: "piper-tar".into(), requires: None, os: None, parts: vec![],
            sources: vec![Source { url: format!("https://github.com/k2-fsa/sherpa-onnx/releases/download/tts-models/{}.tar.bz2", self.asset), sha256: Some(self.sha256.clone()), sha256_url: None }],
        }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct Files { pub model: PathBuf, pub tokens: PathBuf, pub data_dir: PathBuf }

impl Files {
    pub fn find(dir: &Path) -> Option<Files> {
        let model = std::fs::read_dir(dir).ok()?.flatten().map(|e| e.path()).find(|p| p.extension().is_some_and(|x| x == "onnx"))?;
        let (tokens, data_dir) = (dir.join("tokens.txt"), dir.join("espeak-ng-data"));
        (tokens.is_file() && data_dir.is_dir()).then_some(Files { model, tokens, data_dir })
    }
}

/// Unpacks a downloaded voice into `dest` (replacing what is there) after checking it has the files Piper needs.
pub fn unpack(archive: &Path, dest: &Path) -> Result<()> {
    let tmp = dest.with_extension("part");
    let _ = std::fs::remove_dir_all(&tmp);
    tar::Archive::new(bzip2::read::BzDecoder::new(std::fs::File::open(archive)?)).unpack(&tmp)?;
    // The archive holds one folder named like the voice.
    let inner = std::fs::read_dir(&tmp)?.flatten().map(|e| e.path()).find(|p| p.is_dir());
    let Some(inner) = inner.filter(|p| Files::find(p).is_some()) else { let _ = std::fs::remove_dir_all(&tmp); return err("The downloaded archive is not a Piper voice."); };
    if let Some(parent) = dest.parent() { std::fs::create_dir_all(parent)?; }
    let _ = std::fs::remove_dir_all(dest);
    std::fs::rename(inner, dest)?;
    let _ = std::fs::remove_dir_all(&tmp);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn catalog_has_one_voice_per_language_with_a_checksum_and_a_preview_sentence() {
        let langs: std::collections::HashSet<_> = catalog().iter().map(|e| e.lang.as_str()).collect();
        assert_eq!(langs.len(), catalog().len());
        for e in catalog() {
            assert_eq!(e.sha256.len(), 64, "{}", e.asset);
            assert_ne!(super::super::kokoro::sample(&e.lang), super::super::kokoro::sample("en"), "{} has no sample sentence", e.lang);
            assert!(e.feature().installable());
        }
        assert!(entry("de").is_some() && entry("ja").is_none());
    }

    #[test]
    fn a_voice_archive_is_unpacked_and_a_wrong_one_is_refused() {
        let d = tempfile::tempdir().unwrap();
        let src = d.path().join("v");
        std::fs::create_dir_all(src.join("espeak-ng-data")).unwrap();
        for f in ["m.onnx", "tokens.txt"] { std::fs::write(src.join(f), b"x").unwrap(); }
        let tar = |from: &Path, name: &str| {
            let file = d.path().join(name);
            let mut b = tar::Builder::new(bzip2::write::BzEncoder::new(std::fs::File::create(&file).unwrap(), bzip2::Compression::fast()));
            b.append_dir_all("vits-test", from).unwrap();
            b.into_inner().unwrap().finish().unwrap();
            file
        };
        let dest = d.path().join("models/piper/vits-test");
        unpack(&tar(&src, "ok.tar.bz2"), &dest).unwrap();
        assert!(Files::find(&dest).is_some());
        let empty = d.path().join("e");
        std::fs::create_dir_all(&empty).unwrap();
        assert!(unpack(&tar(&empty, "bad.tar.bz2"), &d.path().join("models/piper/bad")).is_err());
    }
}
