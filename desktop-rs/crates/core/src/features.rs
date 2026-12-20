//! The things the app can install after the program itself: what they are, where they come from, and how they are fetched.
//! The list (names, sizes, download links in the order they are tried, checksums) is `features.json`.
//! Set `KIKIYOMU_FEATURES` to another file to replace it, for example behind a firewall or to test a dead link.
use crate::{download, err, Result};
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};
use std::sync::atomic::AtomicBool;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Source {
    pub url: String,
    #[serde(default)]
    pub sha256: Option<String>,
    /// A small file next to the download that holds the checksum, for links whose file changes.
    #[serde(default)]
    pub sha256_url: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Feature {
    pub id: String,
    pub label: String,
    pub description: String,
    pub size_mb: u32,
    pub default_on: bool,
    /// How the download is unpacked: `ffmpeg-zip`, `kokoro-tar`, `dll-pack` (into the program folder, needs a restart), `files-pack` (into a folder of its own), or `none` (nothing to install yet).
    pub kind: String,
    /// `built_in_voice` (this build has it) or `nvidia` (a card was found); the feature is hidden otherwise.
    #[serde(default)]
    pub requires: Option<String>,
    /// `windows` or `linux` when the feature only exists there.
    #[serde(default)]
    pub os: Option<String>,
    /// Links in the order they are tried; the first that works wins.
    #[serde(default)]
    pub sources: Vec<Source>,
    /// For `dll-pack` and `files-pack`: several downloads, each giving some files (matched by file name wherever they sit in the archive).
    #[serde(default)]
    pub parts: Vec<Part>,
}

/// One download of a `dll-pack`: the archive (links in the order they are tried) and the files wanted from it.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Part {
    pub label: String,
    pub size_mb: u32,
    pub files: Vec<String>,
    pub sources: Vec<Source>,
}

pub fn catalog() -> Result<Vec<Feature>> {
    let text = match std::env::var_os("KIKIYOMU_FEATURES") {
        Some(p) => std::fs::read_to_string(p)?,
        None => include_str!("features.json").to_string(),
    };
    serde_json::from_str(&text).map_err(|e| crate::Error::Msg(format!("The feature list is broken: {e}")))
}

/// What a feature needs to know about this computer.
pub struct Machine { pub built_in_voice: bool, pub nvidia: bool }

impl Feature {
    /// False when the feature does not apply here (no built-in voice in this build, no NVIDIA card).
    pub fn applies(&self, m: &Machine) -> bool {
        self.os.as_deref().is_none_or(|o| o == std::env::consts::OS)
            && match self.requires.as_deref() { Some("built_in_voice") => m.built_in_voice, Some("nvidia") => m.nvidia, _ => true }
    }
    pub fn installable(&self) -> bool { !self.sources.is_empty() || !self.parts.is_empty() }

    /// A `dll-pack` or `files-pack` is installed when every file it brings is in `dir`.
    pub fn pack_installed(&self, dir: &Path) -> bool {
        !self.parts.is_empty() && self.parts.iter().flat_map(|p| &p.files).all(|f| dir.join(f).exists())
    }
}

/// Fetches and installs `f` into `dest` (the ffmpeg program, or the model folder). Returns the index of the link that worked.
/// A dead or damaged link is skipped and the next one tried. Cancelling stops at once and keeps the partial download.
/// `bundled` is an archive that came with the installer; it is used first when its checksum matches.
pub fn install(f: &Feature, dest: &Path, bundled: Option<&Path>, cancel: &AtomicBool, progress: &mut dyn FnMut(u64, u64)) -> Result<usize> {
    if f.kind == "dll-pack" || f.kind == "files-pack" { return install_pack(f, dest, cancel, progress); }
    let archive = |i: usize| -> PathBuf { dest.with_extension(format!("{i}.download")) };
    let first_sha = f.sources.first().and_then(|s| s.sha256.clone());
    if let (Some(b), Some(want)) = (bundled, first_sha) {
        if download::sha256_of(b).is_ok_and(|h| h.eq_ignore_ascii_case(&want)) { unpack(&f.kind, b, dest)?; return Ok(usize::MAX); }
    }
    let mut last_error = String::from("This feature has no download link.");
    for (i, src) in f.sources.iter().enumerate() {
        let mut attempt = || -> Result<()> {
            let sha = match (&src.sha256, &src.sha256_url) {
                (Some(h), _) => Some(h.clone()),
                (None, Some(u)) => Some(ureq::get(u).call().map_err(|e| crate::Error::Msg(format!("Download failed: {e}")))?.into_string()?.split_whitespace().next().unwrap_or("").to_string()),
                (None, None) => None,
            };
            let file = archive(i);
            download::fetch(&src.url, &file, sha.as_deref(), cancel, progress)?;
            unpack(&f.kind, &file, dest)?;
            let _ = std::fs::remove_file(&file);
            Ok(())
        };
        match attempt() {
            Ok(()) => return Ok(i),
            Err(e) if download::is_cancelled(&e) => return Err(e),
            Err(e) => last_error = e.to_string(),
        }
    }
    err(format!("Could not install {}: {last_error}", f.label))
}

/// Set once a pack replaced program files that are already loaded: the new ones are used after a restart.
pub static RESTART_NEEDED: std::sync::atomic::AtomicBool = AtomicBool::new(false);

/// Installs a `dll-pack` into `dir` (the program folder). Every part is downloaded (links tried in order, checksums checked)
/// and its files are collected in a staging folder first; only when all parts are there are the files moved in. A file that
/// is already there, even one in use, is renamed to `<name>.old` (removed by `remove_old` at the next start).
/// Returns the highest link index any part needed (0 means every first link worked).
fn install_pack(f: &Feature, dir: &Path, cancel: &AtomicBool, progress: &mut dyn FnMut(u64, u64)) -> Result<usize> {
    if !crate::location::is_writable(dir) { return err("Kikiyomu's own folder cannot be written, so this cannot be installed there. Install Kikiyomu for your user account, or move it to a folder you can write to."); }
    let staging = dir.join("pack.tmp");
    std::fs::create_dir_all(&staging)?;
    let total: u64 = f.parts.iter().map(|p| p.size_mb as u64 * 1_000_000).sum();
    let (mut before, mut worst) = (0u64, 0usize);
    for part in &f.parts {
        if part.files.iter().all(|n| staging.join(n).exists()) { before += part.size_mb as u64 * 1_000_000; continue; }
        let mut last_error = String::from("No download link.");
        let mut done = false;
        for (i, src) in part.sources.iter().enumerate() {
            let file = staging.join(format!("{}.{i}.download", part.label.replace(' ', "-")));
            let mut attempt = || -> Result<()> {
                download::fetch(&src.url, &file, src.sha256.as_deref(), cancel, &mut |d, _| progress(before + d, total))?;
                // In a files-pack a link that is not an archive is the one file the part wants.
                if f.kind == "files-pack" && !(src.url.ends_with(".zip") || src.url.ends_with(".tar.bz2")) { std::fs::copy(&file, staging.join(&part.files[0]))?; } else { extract_named(&file, src.url.ends_with(".tar.bz2"), &part.files, &staging)?; }
                Ok(())
            };
            let r = attempt();
            let _ = std::fs::remove_file(&file);
            match r {
                Ok(()) => { worst = worst.max(i); done = true; break; }
                Err(e) if download::is_cancelled(&e) => return Err(e),
                Err(e) => last_error = e.to_string(),
            }
        }
        if !done { return err(format!("Could not download {}: {last_error}", part.label)); }
        before += part.size_mb as u64 * 1_000_000;
    }
    for name in f.parts.iter().flat_map(|p| &p.files) {
        let target = dir.join(name);
        if target.exists() {
            let old = dir.join(format!("{name}.old"));
            let _ = std::fs::remove_file(&old);
            std::fs::rename(&target, &old)?;
        }
        std::fs::rename(staging.join(name), &target)?;
    }
    let _ = std::fs::remove_dir_all(&staging);
    // Program files that are already loaded are replaced for the next start; a pack of plain files is used at once.
    if f.kind == "dll-pack" { RESTART_NEEDED.store(true, std::sync::atomic::Ordering::SeqCst); }
    Ok(worst)
}

/// Copies the files called `wanted` (by file name, from anywhere inside the archive) into `to`.
fn extract_named(archive: &Path, tar: bool, wanted: &[String], to: &Path) -> Result<()> {
    let take = |name: &str, r: &mut dyn std::io::Read| -> Result<()> {
        let base = name.rsplit(['/', '\\']).next().unwrap_or(name);
        if wanted.iter().any(|w| w == base) && !to.join(base).exists() {
            let mut out = std::fs::File::create(to.join(base))?;
            std::io::copy(r, &mut out)?;
        }
        Ok(())
    };
    if tar {
        let mut a = tar::Archive::new(bzip2::read::BzDecoder::new(std::fs::File::open(archive)?));
        for e in a.entries()? { let mut e = e?; let n = e.path()?.to_string_lossy().into_owned(); take(&n, &mut e)?; }
    } else {
        let mut z = zip::ZipArchive::new(std::fs::File::open(archive)?)?;
        for i in 0..z.len() { let mut e = z.by_index(i)?; let n = e.name().to_string(); if !e.is_dir() { take(&n, &mut e)?; } }
    }
    if !wanted.iter().all(|w| to.join(w).exists()) { return err("The download does not hold the files it should."); }
    Ok(())
}

/// Removes the `.old` copies left by a pack install. Call once at start, before anything is loaded.
pub fn remove_old(dir: &Path) {
    for e in std::fs::read_dir(dir).into_iter().flatten().flatten() {
        if e.file_name().to_string_lossy().ends_with(".old") { let _ = std::fs::remove_file(e.path()); }
    }
}

fn unpack(kind: &str, archive: &Path, dest: &Path) -> Result<()> {
    match kind {
        "ffmpeg-zip" => crate::setup::unpack_ffmpeg(archive, dest),
        "kokoro-tar" => crate::tts::local::unpack_model(archive, dest),
        "piper-tar" => crate::tts::piper::unpack(archive, dest),
        other => err(format!("Nothing to unpack for \"{other}\".")),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;
    use std::net::TcpListener;

    /// A one-file web server that answers every request with `body`.
    fn serve(body: Vec<u8>) -> String {
        let l = TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}/f", l.local_addr().unwrap());
        std::thread::spawn(move || {
            for s in l.incoming().flatten() {
                let mut s = s;
                let mut buf = [0u8; 2048];
                let _ = std::io::Read::read(&mut s, &mut buf);
                let _ = write!(s, "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n", body.len());
                let _ = s.write_all(&body);
            }
        });
        url
    }
    fn zip_with_ffmpeg() -> Vec<u8> {
        let mut out = vec![];
        let mut z = zip::ZipWriter::new(std::io::Cursor::new(&mut out));
        z.start_file("ffmpeg-9/bin/ffmpeg.exe", zip::write::SimpleFileOptions::default()).unwrap();
        z.write_all(b"program").unwrap();
        z.finish().unwrap();
        out
    }
    fn feature(sources: Vec<Source>) -> Feature {
        Feature { id: "ffmpeg".into(), label: "ffmpeg".into(), description: String::new(), size_mb: 1, default_on: true, kind: "ffmpeg-zip".into(), requires: None, os: None, sources, parts: vec![] }
    }
    fn sha(b: &[u8]) -> String { use sha2::Digest; hex::encode(sha2::Sha256::digest(b)) }

    #[test]
    fn the_shipped_list_is_valid_and_every_download_has_a_checksum() {
        let list = catalog().unwrap();
        assert!(list.iter().any(|f| f.id == "ffmpeg") && list.iter().any(|f| f.id == "kokoro"));
        for f in list.iter().filter(|f| f.installable()) {
            let all = f.sources.iter().chain(f.parts.iter().flat_map(|p| &p.sources));
            assert!(all.into_iter().all(|s| s.sha256.is_some() || s.sha256_url.is_some()), "{}", f.id);
        }
        let gpu = list.iter().find(|f| f.id == "cuda").unwrap();
        assert!(gpu.parts.iter().all(|p| p.sources.len() == 2 || p.label.starts_with("Voice engine")), "every NVIDIA part has a second link");
        assert_eq!(gpu.size_mb, gpu.parts.iter().map(|p| p.size_mb).sum::<u32>());
    }

    #[test]
    fn a_dead_first_link_fails_over_to_the_second() {
        let zip = zip_with_ffmpeg();
        let dir = tempfile::tempdir().unwrap();
        let dest = dir.path().join("ffmpeg.exe");
        let f = feature(vec![
            Source { url: "http://127.0.0.1:1/dead".into(), sha256: Some("00".into()), sha256_url: None },
            Source { url: serve(zip.clone()), sha256: Some(sha(&zip)), sha256_url: None },
        ]);
        assert_eq!(install(&f, &dest, None, &AtomicBool::new(false), &mut |_, _| {}).unwrap(), 1);
        assert_eq!(std::fs::read(dest).unwrap(), b"program");
    }

    #[test]
    fn a_damaged_download_counts_as_a_failure_and_all_failing_says_so() {
        let dir = tempfile::tempdir().unwrap();
        let f = feature(vec![Source { url: serve(zip_with_ffmpeg()), sha256: Some(sha(b"something else")), sha256_url: None }]);
        let e = install(&f, &dir.path().join("ffmpeg.exe"), None, &AtomicBool::new(false), &mut |_, _| {}).unwrap_err();
        assert!(e.to_string().contains("damaged"), "{e}");
    }

    #[test]
    fn cancelling_stops_without_trying_the_next_link() {
        let big = vec![1u8; 300_000]; // more than one read, so there is a moment to cancel
        let dir = tempfile::tempdir().unwrap();
        let f = feature(vec![Source { url: serve(big.clone()), sha256: Some(sha(&big)), sha256_url: None }, Source { url: "http://127.0.0.1:1/x".into(), sha256: None, sha256_url: None }]);
        let cancel = AtomicBool::new(false);
        let e = install(&f, &dir.path().join("ffmpeg.exe"), None, &cancel, &mut |_, _| cancel.store(true, std::sync::atomic::Ordering::SeqCst)).unwrap_err();
        assert!(download::is_cancelled(&e));
    }

    fn tar_bz2_with(name: &str, body: &[u8]) -> Vec<u8> {
        let mut tar = tar::Builder::new(bzip2::write::BzEncoder::new(vec![], bzip2::Compression::fast()));
        let mut h = tar::Header::new_gnu();
        h.set_size(body.len() as u64);
        h.set_mode(0o644);
        tar.append_data(&mut h, name, body).unwrap();
        tar.into_inner().unwrap().finish().unwrap()
    }

    #[test]
    fn a_pack_collects_files_from_every_part_swaps_them_in_and_keeps_the_old_ones_until_restart() {
        let zip = {
            let mut out = vec![];
            let mut z = zip::ZipWriter::new(std::io::Cursor::new(&mut out));
            z.start_file("nvidia/cublas/bin/b.dll", zip::write::SimpleFileOptions::default()).unwrap();
            z.write_all(b"B").unwrap();
            z.finish().unwrap();
            out
        };
        let tar = tar_bz2_with("pack-1.0/lib/a.dll", b"NEW A");
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(dir.path().join("a.dll"), b"CPU A").unwrap();
        let part = |label: &str, files: &[&str], sources| Part { label: label.into(), size_mb: 1, files: files.iter().map(|s| s.to_string()).collect(), sources };
        let f = Feature { kind: "dll-pack".into(), parts: vec![
            part("libs", &["b.dll"], vec![Source { url: "http://127.0.0.1:1/dead.zip".into(), sha256: None, sha256_url: None }, Source { url: format!("{}.whl", serve(zip.clone())), sha256: Some(sha(&zip)), sha256_url: None }]),
            part("runtime", &["a.dll"], vec![Source { url: format!("{}.tar.bz2", serve(tar.clone())), sha256: Some(sha(&tar)), sha256_url: None }]),
        ], ..feature(vec![]) };
        assert!(f.installable() && !f.pack_installed(dir.path()));
        assert_eq!(install(&f, dir.path(), None, &AtomicBool::new(false), &mut |_, _| {}).unwrap(), 1);
        assert_eq!(std::fs::read(dir.path().join("a.dll")).unwrap(), b"NEW A");
        assert_eq!(std::fs::read(dir.path().join("a.dll.old")).unwrap(), b"CPU A");
        assert!(f.pack_installed(dir.path()) && !dir.path().join("pack.tmp").exists() && RESTART_NEEDED.load(std::sync::atomic::Ordering::SeqCst));
        remove_old(dir.path());
        assert!(!dir.path().join("a.dll.old").exists() && dir.path().join("a.dll").exists());
    }

    #[test]
    fn a_files_pack_takes_archives_and_plain_files_and_needs_no_restart() {
        let zip = zip_with_ffmpeg();
        let plain = b"model bytes".to_vec();
        let dir = tempfile::tempdir().unwrap();
        let part = |label: &str, file: &str, url: String, body: &[u8]| Part { label: label.into(), size_mb: 1, files: vec![file.into()], sources: vec![Source { url, sha256: Some(sha(body)), sha256_url: None }] };
        let f = Feature { kind: "files-pack".into(), parts: vec![
            part("engine", "ffmpeg.exe", format!("{}.zip", serve(zip.clone())), &zip),
            part("model", "m.gguf", format!("{}.gguf", serve(plain.clone())), &plain),
        ], ..feature(vec![]) };
        RESTART_NEEDED.store(false, std::sync::atomic::Ordering::SeqCst);
        install(&f, dir.path(), None, &AtomicBool::new(false), &mut |_, _| {}).unwrap();
        assert_eq!(std::fs::read(dir.path().join("m.gguf")).unwrap(), plain);
        assert!(f.pack_installed(dir.path()) && !RESTART_NEEDED.load(std::sync::atomic::Ordering::SeqCst));
    }

    #[test]
    fn a_pack_whose_download_lacks_a_file_is_not_installed() {
        let zip = zip_with_ffmpeg();
        let dir = tempfile::tempdir().unwrap();
        let f = Feature { kind: "dll-pack".into(), parts: vec![Part { label: "x".into(), size_mb: 1, files: vec!["missing.dll".into()], sources: vec![Source { url: serve(zip.clone()), sha256: Some(sha(&zip)), sha256_url: None }] }], ..feature(vec![]) };
        assert!(install(&f, dir.path(), None, &AtomicBool::new(false), &mut |_, _| {}).is_err());
        assert!(!dir.path().join("missing.dll").exists());
    }

    #[test]
    fn features_that_do_not_apply_are_hidden() {
        let mut f = feature(vec![]);
        f.requires = Some("nvidia".into());
        assert!(!f.applies(&Machine { built_in_voice: true, nvidia: false }) && f.applies(&Machine { built_in_voice: true, nvidia: true }));
        f.os = Some("beos".into());
        assert!(!f.applies(&Machine { built_in_voice: true, nvidia: true }));
    }
}
