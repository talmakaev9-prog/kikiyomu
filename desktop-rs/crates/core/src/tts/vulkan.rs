//! Kokoro on any graphics card, through Vulkan (NVIDIA, AMD, Intel, integrated). The work is done by llama-voice.cpp's
//! server, started hidden on a random local port and stopped when the program closes; this file speaks to it.
//! Its files are one optional download in `models/vulkan/`: the program and the Kokoro model (see `features.json`).
use super::{pcm_from_bytes, Engine, Pcm, SynthParams, TtsError, SAMPLE_RATE};
use crate::{err, proc, Result};
use std::path::{Path, PathBuf};
use std::process::{Child, Stdio};
use std::sync::Mutex;
use std::time::{Duration, Instant};

pub const MODEL: &str = "kokoro-82m-q8_0.gguf";
pub const SERVER: &str = if cfg!(windows) { "llama-voice-server.exe" } else { "llama-voice-server" };
pub const CLI: &str = if cfg!(windows) { "llama-voice-cli.exe" } else { "llama-voice-cli" };

pub fn dir(models: &Path) -> PathBuf { models.join("vulkan") }
pub fn installed(dir: &Path) -> bool { [SERVER, CLI, MODEL].iter().all(|f| dir.join(f).exists()) }

/// The engine reads the text of languages that use Latin letters. Japanese, Chinese and Hindi text gives no sound
/// in it (checked with llama-voice.cpp 0.7.1), so those books use the other engines.
pub fn reads(lang: &str) -> bool { !matches!(lang.get(..2).unwrap_or(lang), "ja" | "zh" | "hi") }

#[derive(Debug, Clone, PartialEq, serde::Serialize)]
pub struct Device { pub index: usize, pub name: String, pub integrated: bool }

/// The graphics devices Vulkan offers, in the order the engine numbers them. Asks the engine itself (it names them as it starts),
/// so the numbers match what `--device` takes. Empty when there is no Vulkan driver or the engine cannot run.
pub fn devices(dir: &Path) -> Vec<Device> {
    let Ok(out) = proc::command(dir.join(CLI)).args(["--kokoro"]).arg(dir.join(MODEL)).args(["--text", " ", "--out"]).arg(std::env::temp_dir().join("kikiyomu-vk-probe.wav"))
        .stdin(Stdio::null()).output() else { return vec![] };
    let text = String::from_utf8_lossy(&out.stderr).into_owned() + &String::from_utf8_lossy(&out.stdout);
    text.lines().filter_map(parse_device).collect()
}

/// `devices`, asked once per run of the program (asking starts the engine, which takes a second or two).
pub fn devices_cached(dir: &Path) -> Vec<Device> {
    static CACHE: Mutex<Option<Vec<Device>>> = Mutex::new(None);
    let mut c = CACHE.lock().unwrap();
    if let Some(d) = c.as_ref() { return d.clone(); }
    let found = devices(dir);
    // An empty answer may be a driver that was not ready: ask again next time.
    if !found.is_empty() { *c = Some(found.clone()); }
    found
}

/// "ggml_vulkan: 1 = AMD Radeon 780M Graphics (AMD) | uma: 1 | fp16: 1 ..." gives device 1, integrated.
fn parse_device(line: &str) -> Option<Device> {
    let rest = line.strip_prefix("ggml_vulkan: ")?;
    let (index, rest) = rest.split_once(" = ")?;
    let (name, flags) = rest.split_once(" | ")?;
    let name = name.rsplit_once(" (").map_or(name, |n| n.0);
    Some(Device { index: index.trim().parse().ok()?, name: name.trim().into(), integrated: flags.starts_with("uma: 1") })
}

/// Makes Windows stop `child` when this program ends however it ends (closed, crashed, killed), so no server is left running.
#[cfg(windows)]
fn die_with_us(child: &Child) {
    use std::os::windows::io::AsRawHandle;
    extern "system" {
        fn CreateJobObjectW(attrs: *const u8, name: *const u16) -> isize;
        fn SetInformationJobObject(job: isize, class: i32, info: *const u8, len: u32) -> i32;
        fn AssignProcessToJobObject(job: isize, process: isize) -> i32;
    }
    static JOB: std::sync::OnceLock<isize> = std::sync::OnceLock::new();
    let job = *JOB.get_or_init(|| unsafe {
        let job = CreateJobObjectW(std::ptr::null(), std::ptr::null());
        // JOBOBJECT_EXTENDED_LIMIT_INFORMATION (144 bytes on x64); LimitFlags sits at offset 16: JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE.
        let mut info = [0u8; 144];
        info[16..20].copy_from_slice(&0x2000u32.to_le_bytes());
        SetInformationJobObject(job, 9, info.as_ptr(), info.len() as u32);
        job
    });
    unsafe { AssignProcessToJobObject(job, child.as_raw_handle() as isize) };
}
#[cfg(not(windows))]
fn die_with_us(_: &Child) {}

/// Servers started by this program, so they can be stopped when it closes (`exit` skips destructors).
static SERVERS: Mutex<Vec<Child>> = Mutex::new(Vec::new());

/// Stops every server this program started. Called when the program closes.
pub fn stop_all() { for mut c in SERVERS.lock().unwrap().drain(..) { let _ = c.kill(); let _ = c.wait(); } }

pub struct VulkanKokoro { port: u16, key: String, pid: u32, parallel: usize, device: String }

impl VulkanKokoro {
    /// Starts the server on graphics device `device` and waits until it answers. The first start on a computer takes
    /// about 20 seconds while the graphics driver prepares its programs; later starts take about a second.
    pub fn start(dir: &Path, device: &Device, parallel: usize) -> Result<Self> {
        let port = std::net::TcpListener::bind("127.0.0.1:0")?.local_addr()?.port();
        let key = hex::encode(rand::random::<[u8; 16]>());
        let mut child = proc::command(dir.join(SERVER)).arg("--kokoro").arg(dir.join(MODEL))
            .args(["--http-host", "127.0.0.1", "--http-port", &port.to_string(), "--wyoming-port", "0", "--device", &device.index.to_string()])
            .env("VOICE_API_KEY", &key).stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null())
            .spawn().map_err(|e| crate::Error::Msg(format!("The graphics card engine could not start: {e}")))?;
        die_with_us(&child);
        let pid = child.id();
        let me = Self { port, key, pid, parallel, device: device.name.clone() };
        let t = Instant::now();
        loop {
            if let Ok(Some(status)) = child.try_wait() { return err(format!("The graphics card engine stopped while starting ({status}).")); }
            if me.healthy() { break; }
            if t.elapsed() > Duration::from_secs(180) { let _ = child.kill(); return err("The graphics card engine did not start within 3 minutes."); }
            std::thread::sleep(Duration::from_millis(250));
        }
        SERVERS.lock().unwrap().push(child);
        Ok(me)
    }

    fn healthy(&self) -> bool {
        ureq::get(&format!("http://127.0.0.1:{}/health", self.port)).set("Authorization", &format!("Bearer {}", self.key)).timeout(Duration::from_secs(2)).call().is_ok()
    }
}

impl Drop for VulkanKokoro {
    fn drop(&mut self) {
        let mut all = SERVERS.lock().unwrap();
        if let Some(i) = all.iter().position(|c| c.id() == self.pid) { let mut c = all.remove(i); let _ = c.kill(); let _ = c.wait(); }
    }
}

impl Engine for VulkanKokoro {
    fn name(&self) -> String { format!("Kokoro on {} (Vulkan)", self.device) }
    fn max_parallel(&self) -> usize { self.parallel }
    fn max_chars(&self) -> usize { 300 }
    fn synth(&self, text: &str, voice: &str, p: &SynthParams) -> std::result::Result<Pcm, TtsError> {
        if !reads(&p.lang) { return Err(TtsError::Fatal("The graphics card voice (Vulkan) does not read Japanese, Chinese or Hindi yet. Pick the processor or an NVIDIA card for this book.".into())); }
        let body = serde_json::json!({ "model": "kokoro", "input": text, "voice": super::kokoro::plain(voice), "speed": p.speed, "response_format": "wav" });
        let r = ureq::post(&format!("http://127.0.0.1:{}/v1/audio/speech", self.port)).set("Authorization", &format!("Bearer {}", self.key)).timeout(Duration::from_secs(120)).send_json(body);
        match r {
            Ok(r) => {
                let mut b = vec![];
                std::io::Read::read_to_end(&mut r.into_reader(), &mut b).map_err(|e| TtsError::Retry(e.to_string()))?;
                pcm_from_bytes(&b, SAMPLE_RATE).map_err(|e| TtsError::Retry(e.to_string()))
            }
            Err(ureq::Error::Status(c @ (400 | 404 | 422), _)) => Err(TtsError::Fatal(format!("The graphics card engine refused the voice \"{voice}\" (HTTP {c})."))),
            Err(e) => Err(TtsError::Retry(format!("The graphics card engine did not answer: {e}"))),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn devices_are_read_from_the_engines_own_lines() {
        let d = parse_device("ggml_vulkan: 0 = NVIDIA GeForce RTX 3080 (NVIDIA) | uma: 0 | rebar: 0 | fp16: 1").unwrap();
        assert_eq!(d, Device { index: 0, name: "NVIDIA GeForce RTX 3080".into(), integrated: false });
        let i = parse_device("ggml_vulkan: 1 = AMD Radeon(TM) 780M Graphics (AMD) | uma: 1 | fp16: 1").unwrap();
        assert!(i.integrated && i.index == 1 && i.name == "AMD Radeon(TM) 780M Graphics");
        assert!(parse_device("ggml_vulkan: Found 1 Vulkan devices:").is_none());
    }

    #[test]
    fn scripts_the_engine_cannot_read_are_refused_by_language() {
        assert!(reads("en") && reads("es") && reads("pt-br") && reads("fr"));
        assert!(!reads("ja") && !reads("zh-cn") && !reads("hi"));
    }
}
