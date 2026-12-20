//! The audiobook bundle: a plain ZIP with `manifest.json` (`format: "bookheaven-bundle"`,
//! `schemaVersion: 1`), `book/…`, `audio/…` and a README. Same rules as the mobile app:
//! safe relative paths, sizes and SHA-256 checked, and nothing unpacked beyond what the
//! manifest declares (the zip-bomb guard).
use crate::{err, Error, Result};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::{HashMap, HashSet};
use std::fs::File;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};

pub const FORMAT: &str = "bookheaven-bundle";
pub const SCHEMA: i64 = 1;
const MAX_MANIFEST: u64 = 32 * 1024 * 1024;
const MAX_FILE: i64 = 8 * 1024 * 1024 * 1024;

/// Relative, forward slashes, no empty, "." or ".." segment, no drive or control characters,
/// under `book/` or `audio/`.
pub fn safe_bundle_path(s: &str) -> bool {
    if s.is_empty() || s.chars().count() > 240 || s.contains('\\') || s.contains(':') || s.starts_with('/') {
        return false;
    }
    if s.chars().any(|c| (c as u32) < 0x20) || !(s.starts_with("book/") || s.starts_with("audio/")) {
        return false;
    }
    s.split('/').all(|seg| !seg.is_empty() && seg != "." && seg != "..")
}

fn unsafe_zip_name(n: &str) -> bool {
    n.starts_with('/') || n.contains('\\') || n.contains(':') || n.split('/').any(|s| s == "..")
}

pub fn is_pack(path: &Path) -> bool {
    if path.extension().and_then(|e| e.to_str()).map(str::to_lowercase).as_deref() != Some("zip") {
        return false;
    }
    (|| -> Result<bool> {
        let mut z = zip::ZipArchive::new(File::open(path)?)?;
        let m = read_manifest(&mut z)?;
        Ok(m["format"] == FORMAT)
    })()
    .unwrap_or(false)
}

fn read_manifest(z: &mut zip::ZipArchive<File>) -> Result<Value> {
    let f = z.by_name("manifest.json").map_err(|_| Error::Msg("Not a Kikiyomu audiobook (no manifest).".into()))?;
    if f.size() > MAX_MANIFEST {
        return err("Not a Kikiyomu audiobook (no manifest).");
    }
    let mut s = String::new();
    f.take(MAX_MANIFEST).read_to_string(&mut s).map_err(|_| Error::Msg("This audiobook ZIP is damaged (bad manifest).".into()))?;
    serde_json::from_str(&s).map_err(|_| Error::Msg("This audiobook ZIP is damaged (bad manifest).".into()))
}

/// A bundle checked and unpacked into a staging folder.
pub struct Staged {
    pub manifest: Value,
    /// role (`book`, `audio-track`, `timing`) -> unpacked file
    pub files: HashMap<String, PathBuf>,
}

/// Verifies [zip_path] and unpacks the files it lists into [staging] (created if needed).
pub fn stage(zip_path: &Path, staging: &Path) -> Result<Staged> {
    let mut z = zip::ZipArchive::new(File::open(zip_path)?)?;
    for i in 0..z.len() {
        let n = z.by_index(i)?.name().to_string();
        if unsafe_zip_name(&n) {
            return err(format!("This ZIP has an unsafe file name ({n}), so it was not imported."));
        }
    }
    let m = read_manifest(&mut z)?;
    let schema = m["schemaVersion"].as_i64().unwrap_or(0);
    if m["format"] != FORMAT || schema < 1 {
        return err("Not a Kikiyomu audiobook.");
    }
    if schema > SCHEMA {
        return err("This audiobook was exported by a newer Kikiyomu. Update the app first.");
    }
    let mut files = HashMap::new();
    let mut seen = HashSet::new();
    for e in m["files"].as_array().cloned().unwrap_or_default() {
        let path = e["path"].as_str().unwrap_or("").to_string();
        let role = e["role"].as_str().unwrap_or("").to_string();
        let bytes = e["bytes"].as_i64().unwrap_or(-1);
        if !safe_bundle_path(&path) || !seen.insert(path.clone()) {
            return err(format!("Bad file list in this audiobook ({path})."));
        }
        if !matches!(role.as_str(), "book" | "audio-track" | "timing") {
            continue;
        }
        let damaged = || Error::Msg(format!("The audiobook ZIP is damaged ({path} is missing or the wrong size)."));
        let entry = z.by_name(&path).map_err(|_| damaged())?;
        if !(0..=MAX_FILE).contains(&bytes) || entry.size() as i64 != bytes {
            return Err(damaged());
        }
        let dest = staging.join(&path);
        std::fs::create_dir_all(dest.parent().unwrap())?;
        let mut out = File::create(&dest)?;
        let mut hash = Sha256::new();
        // Never write more than the manifest declared, whatever the archive claims.
        let mut limited = entry.take(bytes as u64 + 1);
        let mut buf = vec![0u8; 1 << 16];
        let mut total = 0i64;
        loop {
            let n = limited.read(&mut buf)?;
            if n == 0 { break; }
            total += n as i64;
            if total > bytes { return Err(damaged()); }
            hash.update(&buf[..n]);
            out.write_all(&buf[..n])?;
        }
        if total != bytes || hex::encode(hash.finalize()) != e["sha256"].as_str().unwrap_or("") {
            return err(format!("The audiobook ZIP is damaged ({path} does not match its checksum)."));
        }
        files.insert(role, dest);
    }
    Ok(Staged { manifest: m, files })
}

pub struct BundleFile<'a> {
    pub path: String,
    pub src: &'a Path,
    pub role: &'a str,
}

/// Writes a bundle. [book] and [audio] are the manifest's `book` and `audio` objects.
pub fn export(out: &Path, book: Value, audio: Value, files: &[BundleFile], readme: &str) -> Result<()> {
    let mut z = zip::ZipWriter::new(File::create(out)?);
    let opts = zip::write::SimpleFileOptions::default().compression_method(zip::CompressionMethod::Deflated).large_file(true);
    let mut listed = vec![];
    for f in files {
        if !safe_bundle_path(&f.path) {
            return err(format!("Bad name in export: {}", f.path));
        }
        let mut src = File::open(f.src)?;
        z.start_file(&f.path, opts)?;
        let mut hash = Sha256::new();
        let mut buf = vec![0u8; 1 << 16];
        let mut total = 0u64;
        loop {
            let n = src.read(&mut buf)?;
            if n == 0 { break; }
            hash.update(&buf[..n]);
            z.write_all(&buf[..n])?;
            total += n as u64;
        }
        listed.push(json!({"path": f.path, "bytes": total, "sha256": hex::encode(hash.finalize()), "role": f.role}));
    }
    z.start_file("README.txt", opts)?;
    z.write_all(readme.as_bytes())?;
    let manifest = json!({
        "format": FORMAT,
        "schemaVersion": SCHEMA,
        "exportedAt": crate::backup::iso_now(),
        "app": {"name": "Kikiyomu", "version": env!("CARGO_PKG_VERSION"), "platform": std::env::consts::OS},
        "book": book,
        "audio": audio,
        "files": listed,
    });
    z.start_file("manifest.json", opts)?;
    z.write_all(serde_json::to_string_pretty(&manifest)?.as_bytes())?;
    z.finish()?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    #[test]
    fn paths_stay_inside_the_pack() {
        for ok in ["book/a.epub", "audio/x y/z.m4b"] { assert!(safe_bundle_path(ok), "{ok}"); }
        for bad in ["", "/book/a", "book/../a", "book//a", "book/./a", "c:/a", "book\\a", "other/a", "book/a\u{1}", "audio/.."] {
            assert!(!safe_bundle_path(bad), "{bad:?}");
        }
    }

    fn pack(dir: &Path, entries: &[(&str, &[u8])], manifest: Value) -> PathBuf {
        let p = dir.join("p.zip");
        let mut z = zip::ZipWriter::new(File::create(&p).unwrap());
        let o = zip::write::SimpleFileOptions::default();
        for (n, d) in entries { z.start_file(*n, o).unwrap(); z.write_all(d).unwrap(); }
        z.start_file("manifest.json", o).unwrap();
        z.write_all(manifest.to_string().as_bytes()).unwrap();
        z.finish().unwrap();
        p
    }

    #[test]
    fn export_then_stage_round_trips() {
        let d = tempfile::tempdir().unwrap();
        let src = d.path().join("a.epub");
        std::fs::write(&src, b"epub bytes").unwrap();
        let out = d.path().join("out.zip");
        export(&out, json!({"title": "T"}), json!({"status": "complete"}),
            &[BundleFile { path: "book/T.epub".into(), src: &src, role: "book" }], "hi").unwrap();
        assert!(is_pack(&out));
        let s = stage(&out, &d.path().join("stage")).unwrap();
        assert_eq!(std::fs::read(&s.files["book"]).unwrap(), b"epub bytes");
        assert_eq!(s.manifest["book"]["title"], "T");
    }

    #[test]
    fn rejects_tampering() {
        let d = tempfile::tempdir().unwrap();
        let sha = hex::encode(Sha256::digest(b"abc"));
        let m = |bytes: i64, sha: &str, path: &str| json!({"format": FORMAT, "schemaVersion": 1,
            "files": [{"path": path, "bytes": bytes, "sha256": sha, "role": "book"}]});
        let st = |p: &Path| stage(p, &d.path().join("s")).err().map(|e| e.to_string()).unwrap_or_default();
        assert!(st(&pack(d.path(), &[("book/a", b"abc")], m(3, &sha, "book/a"))).is_empty());
        assert!(st(&pack(d.path(), &[("book/a", b"abc")], m(3, "00", "book/a"))).contains("checksum"));
        assert!(st(&pack(d.path(), &[("book/a", b"abc")], m(4, &sha, "book/a"))).contains("damaged"));
        assert!(st(&pack(d.path(), &[("book/a", b"abc")], m(3, &sha, "book/../a"))).contains("Bad file list"));
        assert!(st(&pack(d.path(), &[("../evil", b"abc")], m(3, &sha, "book/a"))).contains("unsafe"));
        let newer = json!({"format": FORMAT, "schemaVersion": 2, "files": []});
        assert!(st(&pack(d.path(), &[], newer)).contains("newer"));
    }
}
