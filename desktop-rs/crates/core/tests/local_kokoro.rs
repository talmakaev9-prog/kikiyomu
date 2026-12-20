//! Runs the real built-in Kokoro. Needs `--features sherpa`, network for the first download, and takes minutes:
//! `cargo test -p kikiyomu-core --features sherpa --test local_kokoro -- --ignored --nocapture`
//! The model is cached in `KIKIYOMU_MODEL_DIR` (default: the system temp folder).
#![cfg(feature = "sherpa")]
use kikiyomu_core::tts::local::*;
use kikiyomu_core::tts::{Engine, SynthParams};

fn model() -> ModelFiles {
    let dir = std::env::var_os("KIKIYOMU_MODEL_DIR").map(std::path::PathBuf::from).unwrap_or_else(|| std::env::temp_dir().join("kikiyomu-model")).join(MODEL_NAME);
    if ModelFiles::find(&dir).is_none() {
        let f = kikiyomu_core::features::catalog().unwrap().into_iter().find(|f| f.id == "kokoro").unwrap();
        kikiyomu_core::features::install(&f, &dir, None, &std::sync::atomic::AtomicBool::new(false), &mut |_, _| {}).unwrap();
    }
    ModelFiles::find(&dir).unwrap()
}

const TEXT: &str = "It was a bright cold day in April, and the clocks were striking thirteen.";

#[test]
#[ignore]
fn speaks_a_sentence_on_the_cpu_and_the_benchmark_picks_a_split() {
    let files = model();
    let p = SynthParams { lang: "en".into(), speed: 1.0 };
    let cores = std::thread::available_parallelism().unwrap().get().min(8);
    let (w, t) = best_split(cores, |w, t| {
        let e = LocalKokoro::new(&LocalConfig { files: files.clone(), device: Device::Cpu, workers: w, threads: t }).unwrap();
        let start = std::time::Instant::now();
        let n: usize = std::thread::scope(|s| (0..w * 2).map(|_| s.spawn(|| e.synth(TEXT, "3", &p).unwrap().samples.len())).collect::<Vec<_>>().into_iter().map(|h| h.join().unwrap()).sum());
        let speed = n as f64 / 24000.0 / start.elapsed().as_secs_f64();
        eprintln!("{w} voices x {t} threads: {speed:.1}x real time");
        speed
    });
    eprintln!("best: {w} x {t}");
    let e = LocalKokoro::new(&LocalConfig { files, device: Device::Cpu, workers: 1, threads: 2 }).unwrap();
    let audio = e.synth(TEXT, "3", &p).unwrap();
    assert!(audio.samples.len() > 24000 * 2 && audio.samples.iter().any(|s| s.abs() > 500), "no speech: {} samples", audio.samples.len());
}

/// Speed of one device, for comparing the CPU with the GPU pack: `KIKIYOMU_DEVICE=cuda` (default `cpu`), `KIKIYOMU_THREADS` for the CPU.
#[test]
#[ignore]
fn speed_on_the_device_named_by_the_environment() {
    let device = if std::env::var("KIKIYOMU_DEVICE").is_ok_and(|d| d == "cuda") { Device::Cuda } else { Device::Cpu };
    let threads = std::env::var("KIKIYOMU_THREADS").ok().and_then(|t| t.parse().ok()).unwrap_or(4);
    let e = LocalKokoro::new(&LocalConfig { files: model(), device: device.clone(), workers: 1, threads }).unwrap();
    let p = SynthParams { lang: "en".into(), speed: 1.0 };
    let passage = ["It was a bright cold day in April, and the clocks were striking thirteen.", "Winston Smith, his chin nuzzled into his breast in an effort to escape the vile wind, slipped quickly through the glass doors.",
        "The hallway smelt of boiled cabbage and old rag mats.", "At one end of it a coloured poster, too large for indoor display, had been tacked to the wall."];
    e.synth(passage[0], "3", &p).unwrap(); // the first call loads kernels
    let start = std::time::Instant::now();
    let seconds: f64 = passage.iter().map(|t| e.synth(t, "3", &p).unwrap().samples.len() as f64 / 24000.0).sum();
    eprintln!("{device:?} ({threads} threads): {seconds:.1}s of audio in {:.1}s = {:.1}x real time", start.elapsed().as_secs_f64(), seconds / start.elapsed().as_secs_f64());
}
