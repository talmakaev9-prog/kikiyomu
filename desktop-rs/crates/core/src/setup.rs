//! Small helpers for the features the app can install: where tools go, the graphics card, unpacking ffmpeg.
use crate::{err, Result};
use std::path::{Path, PathBuf};

/// Where tools the app fetched for itself live (the program folder may be read-only).
pub fn user_bin_dir() -> PathBuf {
    let base = if cfg!(windows) { std::env::var_os("LOCALAPPDATA").map(PathBuf::from) }
        else { std::env::var_os("XDG_DATA_HOME").map(PathBuf::from).or_else(|| std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".local/share"))) };
    base.unwrap_or_else(std::env::temp_dir).join(if cfg!(windows) { "Kikiyomu" } else { "kikiyomu" }).join("bin")
}

/// The first NVIDIA graphics card and its driver version, if the driver tool is there to say.
#[derive(Debug, Clone, PartialEq, serde::Serialize)]
pub struct Gpu { pub name: String, pub driver: String }

/// The oldest Windows driver that runs CUDA 11.8 programs.
pub const MIN_DRIVER: (u32, u32) = (452, 39);

impl Gpu {
    pub fn driver_ok(&self) -> bool {
        let mut v = self.driver.split('.').map(|p| p.trim().parse::<u32>().unwrap_or(0));
        (v.next().unwrap_or(0), v.next().unwrap_or(0)) >= MIN_DRIVER
    }
}

pub fn nvidia_gpu() -> Option<Gpu> {
    let out = crate::proc::command("nvidia-smi").args(["--query-gpu=name,driver_version", "--format=csv,noheader"]).output().ok()?;
    if !out.status.success() { return None; }
    let text = String::from_utf8_lossy(&out.stdout);
    let (name, driver) = text.lines().next()?.split_once(',')?;
    Some(Gpu { name: name.trim().into(), driver: driver.trim().into() }).filter(|g| !g.name.is_empty())
}

/// The AMD and Intel graphics adapters (Windows only; an empty list elsewhere). Used to explain what the card can and cannot do here.
pub fn other_gpus() -> Vec<String> {
    if !cfg!(windows) { return vec![]; }
    let out = crate::proc::command("powershell").args(["-NoProfile", "-NonInteractive", "-Command", "(Get-CimInstance Win32_VideoController).Name"]).output();
    out.map(|o| amd_intel(&String::from_utf8_lossy(&o.stdout))).unwrap_or_default()
}

fn amd_intel(names: &str) -> Vec<String> {
    names.lines().map(str::trim).filter(|n| { let n = n.to_lowercase(); n.contains("amd") || n.contains("radeon") || n.contains("intel") && (n.contains("arc") || n.contains("iris") || n.contains("uhd")) }).map(String::from).collect()
}

/// Copies `bin/ffmpeg.exe` out of the archive.
pub(crate) fn unpack_ffmpeg(zip: &Path, to: &Path) -> Result<()> {
    let mut a = zip::ZipArchive::new(std::fs::File::open(zip)?)?;
    let i = (0..a.len()).find(|&i| a.name_for_index(i).is_some_and(|n| n.ends_with("/bin/ffmpeg.exe") || n == "bin/ffmpeg.exe"));
    let Some(i) = i else { return err("The ffmpeg download has no ffmpeg.exe inside."); };
    let tmp = to.with_extension("tmp");
    std::io::copy(&mut a.by_index(i)?, &mut std::fs::File::create(&tmp)?)?;
    std::fs::rename(tmp, to)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    #[test]
    fn only_amd_and_intel_adapters_are_listed() {
        assert_eq!(super::amd_intel("NVIDIA GeForce RTX 3080\r\nAMD Radeon RX 7800 XT\nIntel(R) Arc(TM) A770 Graphics\nMicrosoft Basic Display Adapter\n"), ["AMD Radeon RX 7800 XT", "Intel(R) Arc(TM) A770 Graphics"]);
        assert!(super::amd_intel("NVIDIA GeForce RTX 3080").is_empty());
    }

    #[test]
    fn old_drivers_are_told_apart() {
        let g = |d: &str| super::Gpu { name: "x".into(), driver: d.into() };
        assert!(g("621.47").driver_ok() && g("452.39").driver_ok() && g("1000.1").driver_ok());
        assert!(!g("452.38").driver_ok() && !g("391.01").driver_ok() && !g("").driver_ok());
    }

    use super::*;
    use std::io::Write;

    #[test]
    fn ffmpeg_is_taken_out_of_the_release_archive() {
        let dir = tempfile::tempdir().unwrap();
        let zip_path = dir.path().join("f.zip");
        let mut z = zip::ZipWriter::new(std::fs::File::create(&zip_path).unwrap());
        let o = zip::write::SimpleFileOptions::default();
        z.start_file("ffmpeg-7.1-essentials_build/bin/ffprobe.exe", o).unwrap(); z.write_all(b"probe").unwrap();
        z.start_file("ffmpeg-7.1-essentials_build/bin/ffmpeg.exe", o).unwrap(); z.write_all(b"the program").unwrap();
        z.finish().unwrap();
        let to = dir.path().join("ffmpeg.exe");
        unpack_ffmpeg(&zip_path, &to).unwrap();
        assert_eq!(std::fs::read(&to).unwrap(), b"the program");
    }
}
