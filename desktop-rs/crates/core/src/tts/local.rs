//! Built-in Kokoro (sherpa-onnx). CPU or CUDA, a pool of `workers` engines with `threads` each.
//! The model files are plain sherpa-onnx Kokoro files in `<library>/models/<name>/`.
#[cfg(feature = "sherpa")]
use super::{Engine, Gate, Pcm, SynthParams, TtsError};
use crate::{err, Result};
use std::path::{Path, PathBuf};

/// The small (int8) model, which every install can have, and the full-precision one that graphics cards need to be fast.
pub const MODEL_NAME: &str = "kokoro-int8-multi-lang-v1_0";
pub const FULL_MODEL_NAME: &str = "kokoro-multi-lang-v1_0";

/// The model to speak with: the full one when it is installed, else the small one.
pub fn find_model(models: &Path) -> Option<ModelFiles> {
    ModelFiles::find(&models.join(FULL_MODEL_NAME)).or_else(|| ModelFiles::find(&models.join(MODEL_NAME)))
}

/// Whether the CUDA libraries can be used right now. A missing or mismatched library would otherwise stop the whole
/// program from inside the voice engine, so this is checked first and the caller falls back to the processor.
pub fn cuda_ready(program_dir: &Path) -> std::result::Result<(), String> {
    if crate::features::RESTART_NEEDED.load(std::sync::atomic::Ordering::SeqCst) { return Err("Restart Kikiyomu to start using the graphics card.".into()); }
    if !program_dir.join("onnxruntime_providers_cuda.dll").exists() { return Err("The graphics card pack is not installed. Install it in Settings.".into()); }
    // The provider itself refuses to load outside the voice engine, so check the libraries it needs: the engine aborts the whole program if one is missing.
    ["cudart64_110.dll", "cublas64_11.dll", "cufft64_10.dll", "cudnn64_8.dll"].iter().try_for_each(|n| load_check(&program_dir.join(n)))
}

#[cfg(windows)]
fn load_check(dll: &Path) -> std::result::Result<(), String> {
    use std::os::windows::ffi::OsStrExt;
    extern "system" { fn LoadLibraryExW(name: *const u16, file: isize, flags: u32) -> isize; fn GetLastError() -> u32; }
    let wide: Vec<u16> = dll.as_os_str().encode_wide().chain([0]).collect();
    // LOAD_WITH_ALTERED_SEARCH_PATH: the libraries next to it are found, as the voice engine will find them.
    if unsafe { LoadLibraryExW(wide.as_ptr(), 0, 0x8) } != 0 { return Ok(()); }
    Err(format!("The CUDA libraries could not be loaded (Windows error {}). Reinstall the graphics card pack in Settings, or update your NVIDIA driver.", unsafe { GetLastError() }))
}

#[cfg(not(windows))]
fn load_check(_: &Path) -> std::result::Result<(), String> { Err("The graphics card pack is only available on Windows so far.".into()) }

#[derive(Debug, Clone, PartialEq)]
pub struct ModelFiles {
    pub model: PathBuf,
    pub voices: PathBuf,
    pub tokens: PathBuf,
    pub data_dir: PathBuf,
    pub dict_dir: PathBuf,
    pub lexicon: String,
}

impl ModelFiles {
    /// Looks for the sherpa-onnx Kokoro files in `dir` (or one folder below it, as the archive unpacks).
    pub fn find(dir: &Path) -> Option<ModelFiles> {
        let root = if dir.join("tokens.txt").exists() { dir.to_path_buf() } else {
            std::fs::read_dir(dir).ok()?.flatten().map(|e| e.path()).find(|p| p.join("tokens.txt").exists())?
        };
        let names: Vec<String> = std::fs::read_dir(&root).ok()?.flatten().map(|e| e.file_name().to_string_lossy().into_owned()).collect();
        let model = names.iter().find(|n| n.starts_with("model") && n.ends_with(".onnx"))?;
        let mut lex: Vec<String> = names.iter().filter(|n| n.starts_with("lexicon") && n.ends_with(".txt")).map(|n| root.join(n).to_string_lossy().into_owned()).collect();
        lex.sort();
        Some(ModelFiles {
            model: root.join(model), voices: root.join("voices.bin"), tokens: root.join("tokens.txt"),
            data_dir: root.join("espeak-ng-data"), dict_dir: root.join("dict"), lexicon: lex.join(","),
        }).filter(|m| m.voices.exists())
    }
}

/// The model archive the offline installer puts next to the program, if this install has one.
pub fn bundled_archive() -> Option<PathBuf> {
    std::env::current_exe().ok()?.parent().map(|d| d.join(format!("{MODEL_NAME}.tar.bz2"))).filter(|p| p.exists())
}

/// Unpacks a downloaded model archive into `dest` (replacing what is there) and checks the files are the ones Kokoro needs.
pub fn unpack_model(archive: &Path, dest: &Path) -> Result<()> {
    let tmp = dest.with_extension("part");
    let _ = std::fs::remove_dir_all(&tmp);
    tar::Archive::new(bzip2::read::BzDecoder::new(std::fs::File::open(archive)?)).unpack(&tmp)?;
    if ModelFiles::find(&tmp).is_none() { let _ = std::fs::remove_dir_all(&tmp); return err("The downloaded archive is not a Kokoro model"); }
    let _ = std::fs::remove_dir_all(dest);
    std::fs::rename(&tmp, dest)?;
    Ok(())
}

/// Candidate (workers, threads-per-worker) splits of `cores`: every worker count that leaves a whole number of threads.
pub fn splits(cores: usize) -> Vec<(usize, usize)> {
    let cores = cores.max(1);
    // Per thread count keep the most workers, so every core is used.
    let mut v: Vec<(usize, usize)> = (1..=cores).rev().map(|w| (w, cores / w)).collect();
    v.dedup_by_key(|(_, t)| *t);
    v.reverse();
    v
}

/// Picks the split with the highest throughput. `measure(workers, threads)` returns audio seconds produced per wall second.
pub fn best_split(cores: usize, mut measure: impl FnMut(usize, usize) -> f64) -> (usize, usize) {
    splits(cores).into_iter().map(|(w, t)| (measure(w, t), (w, t))).max_by(|a, b| a.0.total_cmp(&b.0)).map(|x| x.1).unwrap_or((1, 1))
}

#[derive(Debug, Clone, PartialEq)]
pub enum Device { Cpu, Cuda }

#[derive(Debug, Clone)]
pub struct LocalConfig {
    pub files: ModelFiles,
    pub device: Device,
    pub workers: usize,
    pub threads: usize,
}

/// The espeak-ng language the built-in model needs to read a voice's language. Without it the model reads everything but
/// English and Chinese with English rules (Japanese comes out as "Japanese letter, Japanese letter"). Empty for English and Chinese,
/// which the model has its own readers for.
#[cfg(feature = "sherpa")]
fn espeak_lang(sid: i32) -> &'static str {
    let name = usize::try_from(sid).ok().and_then(|i| super::kokoro::NAMES.get(i)).copied().unwrap_or("af_heart");
    match &name[..1] { "e" => "es", "f" => "fr-fr", "h" => "hi", "i" => "it", "j" => "ja", "p" => "pt-br", _ => "" }
}

#[cfg(feature = "sherpa")]
type Pool = Vec<std::sync::Mutex<sherpa_rs::tts::KokoroTts>>;

/// One set of engines per reading language, made the first time a voice of that language is used.
#[cfg(feature = "sherpa")]
pub struct LocalKokoro {
    config: LocalConfig,
    pools: std::sync::Mutex<std::collections::HashMap<&'static str, std::sync::Arc<Pool>>>,
    gate: Gate,
    workers: usize,
}

#[cfg(feature = "sherpa")]
impl LocalKokoro {
    pub fn new(c: &LocalConfig) -> Result<Self> {
        let me = Self { config: c.clone(), pools: Default::default(), gate: Gate::new(c.workers.max(1)), workers: c.workers.max(1) };
        me.pool("")?;
        Ok(me)
    }

    fn pool(&self, lang: &'static str) -> Result<std::sync::Arc<Pool>> {
        use sherpa_rs::tts::{CommonTtsConfig, KokoroTts, KokoroTtsConfig};
        let mut pools = self.pools.lock().unwrap();
        if let Some(p) = pools.get(lang) { return Ok(p.clone()); }
        let (c, s) = (&self.config, |p: &Path| p.to_string_lossy().into_owned());
        let pool: Pool = (0..self.workers).map(|_| {
            let mut cfg = KokoroTtsConfig {
                model: s(&c.files.model), voices: s(&c.files.voices), tokens: s(&c.files.tokens), data_dir: s(&c.files.data_dir),
                dict_dir: s(&c.files.dict_dir), lexicon: c.files.lexicon.clone(), lang: lang.into(), length_scale: 1.0, common_config: CommonTtsConfig::default(), ..Default::default()
            };
            cfg.onnx_config.num_threads = c.threads.max(1) as i32;
            cfg.onnx_config.provider = if c.device == Device::Cuda { "cuda".into() } else { "cpu".into() };
            std::sync::Mutex::new(KokoroTts::new(cfg))
        }).collect();
        let pool = std::sync::Arc::new(pool);
        pools.insert(lang, pool.clone());
        Ok(pool)
    }
}

#[cfg(feature = "sherpa")]
impl Engine for LocalKokoro {
    fn name(&self) -> String { "Kokoro (this computer)".into() }
    fn max_parallel(&self) -> usize { self.workers }
    fn max_chars(&self) -> usize { 300 }
    fn synth(&self, text: &str, voice: &str, p: &SynthParams) -> std::result::Result<Pcm, TtsError> {
        // Voice is "<speaker id>" or "<speaker id>:<name>", as the mobile app stores local voices.
        let sid: i32 = voice.split(':').next().and_then(|s| s.trim().parse().ok()).unwrap_or(0);
        let lang = espeak_lang(sid);
        let pool = self.pool(lang).map_err(|e| TtsError::Fatal(e.to_string()))?;
        let _permit = self.gate.acquire();
        let mut e = pool.iter().find_map(|m| m.try_lock().ok()).ok_or_else(|| TtsError::Retry("no free engine".into()))?;
        // The model reads kana but sends every kanji to its Chinese reader, so Japanese goes in as katakana.
        let spoken = if lang == "ja" { super::ja::to_kana(text) } else { text.to_string() };
        let a = e.create(&spoken, sid, p.speed).map_err(|e| TtsError::Retry(e.to_string()))?;
        Ok(Pcm { samples: a.samples.iter().map(|f| (f.clamp(-1.0, 1.0) * 32767.0) as i16).collect(), rate: a.sample_rate })
    }
}

/// A Piper voice (one speaker, any language Piper has) run on the processor.
#[cfg(feature = "sherpa")]
pub struct LocalPiper { engine: std::sync::Mutex<sherpa_rs::tts::VitsTts> }

#[cfg(feature = "sherpa")]
impl LocalPiper {
    pub fn new(files: &super::piper::Files, threads: usize) -> Self {
        let s = |p: &Path| p.to_string_lossy().into_owned();
        let mut cfg = sherpa_rs::tts::VitsTtsConfig { model: s(&files.model), tokens: s(&files.tokens), data_dir: s(&files.data_dir), length_scale: 1.0, noise_scale: 0.667, noise_scale_w: 0.8, ..Default::default() };
        cfg.onnx_config.num_threads = threads.max(1) as i32;
        Self { engine: std::sync::Mutex::new(sherpa_rs::tts::VitsTts::new(cfg)) }
    }
}

#[cfg(feature = "sherpa")]
impl Engine for LocalPiper {
    fn name(&self) -> String { "Piper (this computer)".into() }
    fn max_chars(&self) -> usize { 300 }
    fn synth(&self, text: &str, _voice: &str, p: &SynthParams) -> std::result::Result<Pcm, TtsError> {
        let a = self.engine.lock().unwrap().create(text, 0, p.speed).map_err(|e| TtsError::Retry(e.to_string()))?;
        // The scheduler joins audio at one rate (Kokoro's); Piper voices come in their own (often 22050).
        let samples: Vec<i16> = a.samples.iter().map(|f| (f.clamp(-1.0, 1.0) * 32767.0) as i16).collect();
        Ok(Pcm { samples: super::audio::resample(&samples, a.sample_rate, super::SAMPLE_RATE), rate: super::SAMPLE_RATE })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(feature = "sherpa")]
    #[test]
    fn each_voice_is_read_with_its_own_languages_rules() {
        let sid = |n: &str| super::super::kokoro::NAMES.iter().position(|x| *x == n).unwrap() as i32;
        assert_eq!(espeak_lang(sid("jf_alpha")), "ja");
        assert_eq!(espeak_lang(sid("ef_dora")), "es");
        assert_eq!(espeak_lang(sid("pm_alex")), "pt-br");
        assert_eq!(espeak_lang(sid("af_heart")), "");
        assert_eq!(espeak_lang(sid("zf_xiaobei")), "");
        assert_eq!(espeak_lang(-1), "");
    }

    #[test]
    fn splits_use_every_core_and_the_best_one_wins() {
        assert_eq!(splits(8), [(1, 8), (2, 4), (4, 2), (8, 1)]);
        // Pretend two workers of four threads is the sweet spot.
        assert_eq!(best_split(8, |w, t| if (w, t) == (2, 4) { 3.0 } else { 1.0 }), (2, 4));
        assert_eq!(best_split(1, |_, _| 1.0), (1, 1));
    }

    #[test]
    fn model_files_are_found_in_the_unpacked_folder() {
        let d = tempfile::tempdir().unwrap();
        let sub = d.path().join(MODEL_NAME);
        std::fs::create_dir_all(&sub).unwrap();
        assert!(ModelFiles::find(d.path()).is_none());
        for f in ["model.int8.onnx", "voices.bin", "tokens.txt", "lexicon-us-en.txt", "lexicon-zh.txt"] { std::fs::write(sub.join(f), b"x").unwrap(); }
        let m = ModelFiles::find(d.path()).unwrap();
        assert!(m.model.ends_with("model.int8.onnx") && m.lexicon.contains("lexicon-us-en.txt,") && m.data_dir.ends_with("espeak-ng-data"));
    }
}
