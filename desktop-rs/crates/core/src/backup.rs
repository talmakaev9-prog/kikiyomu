//! `.bhbackup`: a ZIP with `library.db`, `settings.json`, `files/…` and `manifest.json`;
//! optionally wrapped as `BHENC1` (Argon2id key, AES-256-GCM in 1 MiB segments).
use crate::{db::{Db, SCHEMA_VERSION}, err, paths::LibraryPaths, Error, Result};
use aes_gcm::{aead::{Aead, KeyInit}, Aes256Gcm, Nonce};
use argon2::{Algorithm, Argon2, Params, Version};
use rand::RngCore;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::fs::File;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};

const MAGIC: &[u8] = b"BHENC1";
const SEGMENT: usize = 1 << 20;

#[derive(Default)]
pub struct BackupOptions {
    pub books: bool,
    pub audiobooks: bool,
    pub dictionaries: bool,
    pub models: bool,
    pub password: Option<String>,
}

fn key(password: &str, salt: &[u8]) -> Result<[u8; 32]> {
    let mut out = [0u8; 32];
    let params = Params::new(19456, 2, 1, Some(32)).map_err(|e| Error::Msg(e.to_string()))?;
    Argon2::new(Algorithm::Argon2id, Version::V0x13, params)
        .hash_password_into(password.as_bytes(), salt, &mut out)
        .map_err(|e| Error::Msg(e.to_string()))?;
    Ok(out)
}

fn nonce(prefix: &[u8], counter: u32) -> [u8; 12] {
    let mut n = [0u8; 12];
    n[..8].copy_from_slice(prefix);
    n[8..].copy_from_slice(&counter.to_be_bytes());
    n
}

fn read_full(r: &mut impl Read, buf: &mut [u8]) -> std::io::Result<usize> {
    let mut n = 0;
    while n < buf.len() {
        let k = r.read(&mut buf[n..])?;
        if k == 0 { break; }
        n += k;
    }
    Ok(n)
}

pub fn encrypt_file(input: &Path, output: &Path, password: &str) -> Result<()> {
    let mut rng = rand::thread_rng();
    let (mut salt, mut prefix) = ([0u8; 16], [0u8; 8]);
    rng.fill_bytes(&mut salt);
    rng.fill_bytes(&mut prefix);
    let aes = Aes256Gcm::new_from_slice(&key(password, &salt)?).unwrap();
    let mut src = File::open(input)?;
    let mut out = File::create(output)?;
    out.write_all(MAGIC)?;
    out.write_all(&salt)?;
    out.write_all(&prefix)?;
    let mut buf = vec![0u8; SEGMENT];
    let mut counter = 0u32;
    loop {
        let n = read_full(&mut src, &mut buf)?;
        if n == 0 { break; }
        let sealed = aes.encrypt(Nonce::from_slice(&nonce(&prefix, counter)), &buf[..n]).map_err(|_| Error::Msg("Encryption failed.".into()))?;
        counter += 1;
        let (ct, tag) = sealed.split_at(n);
        out.write_all(&(n as u32).to_be_bytes())?;
        out.write_all(ct)?;
        out.write_all(tag)?;
    }
    Ok(())
}

pub fn is_encrypted(path: &Path) -> bool {
    let mut h = [0u8; 6];
    File::open(path).and_then(|mut f| f.read_exact(&mut h)).is_ok() && h == *MAGIC
}

pub fn decrypt_file(input: &Path, output: &Path, password: &str) -> Result<()> {
    let mut src = File::open(input)?;
    let mut head = [0u8; 6 + 16 + 8];
    src.read_exact(&mut head)?;
    let (salt, prefix) = (&head[6..22], &head[22..30]);
    let aes = Aes256Gcm::new_from_slice(&key(password, salt)?).unwrap();
    let mut out = File::create(output)?;
    let mut counter = 0u32;
    loop {
        let mut len = [0u8; 4];
        if read_full(&mut src, &mut len)? < 4 { break; }
        let n = u32::from_be_bytes(len) as usize;
        if n > SEGMENT { return err("Wrong password, or the backup is damaged."); }
        let mut sealed = vec![0u8; n + 16];
        src.read_exact(&mut sealed)?;
        let clear = aes.decrypt(Nonce::from_slice(&nonce(prefix, counter)), sealed.as_slice())
            .map_err(|_| Error::Msg("Wrong password, or the backup is damaged.".into()))?;
        counter += 1;
        out.write_all(&clear)?;
    }
    Ok(())
}

// ------------------------------------------------------------------- export

pub fn export(paths: &LibraryPaths, db: &Db, o: &BackupOptions) -> Result<PathBuf> {
    let stamp = stamp_now();
    let tmp_zip = paths.backups().join(format!("Kikiyomu-{stamp}.zip.tmp"));
    let db_snap = paths.cache().join("backup-library.db");
    std::fs::create_dir_all(paths.backups())?;
    std::fs::create_dir_all(paths.cache())?;
    db.snapshot_to(&db_snap)?;
    let settings_file = paths.settings_file();

    let mut z = zip::ZipWriter::new(File::create(&tmp_zip)?);
    let opts = zip::write::SimpleFileOptions::default().compression_method(zip::CompressionMethod::Deflated).large_file(true);
    let mut contents = vec!["library.db".to_string(), "settings.json".to_string()];
    let db_bytes = std::fs::read(&db_snap)?;
    z.start_file("library.db", opts)?;
    z.write_all(&db_bytes)?;
    let mut checksums = json!({"library.db": hex::encode(Sha256::digest(&db_bytes))});
    if settings_file.exists() {
        let b = std::fs::read(&settings_file)?;
        z.start_file("settings.json", opts)?;
        z.write_all(&b)?;
        checksums["settings.json"] = hex::encode(Sha256::digest(&b)).into();
    }
    let mut add_dir = |dir: PathBuf, name: &str, z: &mut zip::ZipWriter<File>| -> Result<()> {
        if !dir.is_dir() { return Ok(()); }
        let mut stack = vec![dir];
        while let Some(d) = stack.pop() {
            for e in std::fs::read_dir(d)? {
                let p = e?.path();
                if p.is_dir() { stack.push(p); continue; }
                z.start_file(format!("files/{}", paths.rel(&p)), opts)?;
                std::io::copy(&mut File::open(&p)?, z)?;
            }
        }
        contents.push(name.to_string());
        Ok(())
    };
    if o.books { add_dir(paths.books(), "books", &mut z)?; }
    if o.audiobooks { add_dir(paths.audiobooks(), "audiobooks", &mut z)?; }
    if o.dictionaries { add_dir(paths.root.join("dictionaries"), "dictionaries", &mut z)?; }
    if o.models { add_dir(paths.root.join("models"), "models", &mut z)?; }
    add_dir(paths.root.join("fonts"), "fonts", &mut z)?;
    add_dir(paths.meta().join("recipes"), "recipes", &mut z)?;

    let manifest = json!({
        "app": "Kikiyomu",
        "appVersion": env!("CARGO_PKG_VERSION"),
        "schemaVersion": SCHEMA_VERSION,
        "created": iso_now(),
        "contents": contents,
        "checksums": checksums,
        "encrypted": o.password.as_deref().is_some_and(|p| !p.is_empty()),
    });
    z.start_file("manifest.json", opts)?;
    z.write_all(serde_json::to_string_pretty(&manifest)?.as_bytes())?;
    z.finish()?;
    let _ = std::fs::remove_file(&db_snap);

    let out = paths.backups().join(format!("Kikiyomu-{stamp}.bhbackup"));
    match o.password.as_deref() {
        Some(pw) if !pw.is_empty() => {
            encrypt_file(&tmp_zip, &out, pw)?;
            std::fs::remove_file(&tmp_zip)?;
        }
        _ => std::fs::rename(&tmp_zip, &out)?,
    }
    Ok(out)
}

// ------------------------------------------------------------------ restore

pub struct Restored {
    pub manifest: Value,
    /// The backup's database, extracted into the cache folder, already migrated.
    pub db_path: PathBuf,
    /// The backup's settings.json, if it had one.
    pub settings: Option<Value>,
    pub files_written: usize,
}

/// Unpacks a backup into the library folder (`files/…`, never outside it) and extracts its
/// database. With [overwrite] false, files that already exist are kept. Merging or replacing
/// the live database is the caller's job.
pub fn restore(paths: &LibraryPaths, backup: &Path, password: Option<&str>, overwrite: bool) -> Result<Restored> {
    std::fs::create_dir_all(paths.cache())?;
    let (zip_path, decrypted) = if is_encrypted(backup) {
        let pw = password.ok_or_else(|| Error::Msg("This backup is encrypted. Enter its password.".into()))?;
        let t = paths.cache().join("restore.zip");
        decrypt_file(backup, &t, pw)?;
        (t, true)
    } else {
        (backup.to_path_buf(), false)
    };
    let result = restore_zip(paths, &zip_path, overwrite);
    if decrypted { let _ = std::fs::remove_file(&zip_path); } // the plaintext copy must not stay behind
    result
}

fn restore_zip(paths: &LibraryPaths, zip_path: &Path, overwrite: bool) -> Result<Restored> {
    let mut z = zip::ZipArchive::new(File::open(zip_path)?)?;
    let manifest: Value = {
        let mut s = String::new();
        z.by_name("manifest.json").map_err(|_| Error::Msg("Not a Kikiyomu backup (no manifest).".into()))?.read_to_string(&mut s)?;
        serde_json::from_str(&s)?
    };
    let schema = manifest["schemaVersion"].as_i64().unwrap_or(1);
    if schema > SCHEMA_VERSION {
        return err("This backup is from a newer Kikiyomu. Update the app first.");
    }
    let mut db_bytes = vec![];
    z.by_name("library.db").map_err(|_| Error::Msg("Backup has no database.".into()))?.read_to_end(&mut db_bytes)?;
    if let Some(want) = manifest["checksums"]["library.db"].as_str() {
        if hex::encode(Sha256::digest(&db_bytes)) != want {
            return err("Checksum mismatch: the backup is damaged.");
        }
    }
    let db_path = paths.cache().join("restore-library.db");
    std::fs::write(&db_path, &db_bytes)?;
    drop(Db::open(&db_path)?); // migrates an older schema in place

    let settings = match z.by_name("settings.json") {
        Ok(mut f) => { let mut s = String::new(); f.read_to_string(&mut s)?; serde_json::from_str(&s).ok() }
        Err(_) => None,
    };
    let mut written = 0;
    for i in 0..z.len() {
        let mut f = z.by_index(i)?;
        let Some(rel) = f.name().strip_prefix("files/").map(str::to_string) else { continue };
        if f.is_dir() { continue; }
        // A name like "files//data/x" or "files/../x" must not leave the library.
        let parts: Vec<&str> = rel.split('/').collect();
        if parts.iter().any(|s| s.is_empty() || *s == ".." || s.contains(':') || s.contains('\\')) { continue; }
        let dest = parts.iter().fold(paths.root.clone(), |p, s| p.join(s));
        if !overwrite && dest.exists() { continue; }
        std::fs::create_dir_all(dest.parent().unwrap())?;
        std::io::copy(&mut f, &mut File::create(&dest)?)?;
        written += 1;
    }
    Ok(Restored { manifest, db_path, settings, files_written: written })
}

// --------------------------------------------------------------------- time

fn civil(secs: u64) -> (u64, u64, u64, u64, u64, u64) {
    let (days, rem) = (secs / 86400, secs % 86400);
    let z = days as i64 + 719468;
    let era = z.div_euclid(146097);
    let doe = z.rem_euclid(146097);
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let y = yoe + era * 400 + (m <= 2) as i64;
    (y as u64, m as u64, d as u64, rem / 3600, rem % 3600 / 60, rem % 60)
}

fn now_secs() -> u64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
}

/// UTC, `2026-12-18T12:00:00Z`.
pub fn iso_now() -> String {
    let (y, mo, d, h, mi, s) = civil(now_secs());
    format!("{y:04}-{mo:02}-{d:02}T{h:02}:{mi:02}:{s:02}Z")
}

fn stamp_now() -> String {
    let (y, mo, d, h, mi, s) = civil(now_secs());
    format!("{y:04}-{mo:02}-{d:02}-{h:02}-{mi:02}-{s:02}")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn civil_dates() {
        assert_eq!(civil(0), (1970, 1, 1, 0, 0, 0));
        assert_eq!(civil(1_797_422_400), (2026, 12, 16, 12, 0, 0));
    }

    #[test]
    fn encrypted_round_trip_and_wrong_password() {
        let d = tempfile::tempdir().unwrap();
        let (a, b, c) = (d.path().join("a"), d.path().join("b"), d.path().join("c"));
        let data: Vec<u8> = (0..(SEGMENT * 2 + 17)).map(|i| (i % 251) as u8).collect();
        std::fs::write(&a, &data).unwrap();
        encrypt_file(&a, &b, "pw").unwrap();
        assert!(is_encrypted(&b) && !is_encrypted(&a));
        decrypt_file(&b, &c, "pw").unwrap();
        assert_eq!(std::fs::read(&c).unwrap(), data);
        assert!(decrypt_file(&b, &c, "nope").unwrap_err().to_string().contains("Wrong password"));
    }

    #[test]
    fn export_then_restore_keeps_the_library() {
        let d = tempfile::tempdir().unwrap();
        let p = LibraryPaths::new(d.path().join("lib"));
        p.ensure().unwrap();
        let db = Db::open(p.root.join("live.db")).unwrap();
        db.kv_set("library_root", "x").unwrap();
        std::fs::create_dir_all(p.books().join("A")).unwrap();
        std::fs::write(p.books().join("A/b.epub"), b"book").unwrap();
        for pw in [None, Some("secret".to_string())] {
            let out = export(&p, &db, &BackupOptions { books: true, password: pw.clone(), ..Default::default() }).unwrap();
            let q = LibraryPaths::new(d.path().join(format!("restored{}", pw.is_some())));
            q.ensure().unwrap();
            assert!(restore(&q, &out, None, true).is_err() == pw.is_some());
            let r = restore(&q, &out, pw.as_deref(), true).unwrap();
            assert_eq!(r.files_written, 1);
            assert_eq!(std::fs::read(q.books().join("A/b.epub")).unwrap(), b"book");
            assert_eq!(Db::open(&r.db_path).unwrap().kv_get("library_root").unwrap().as_deref(), Some("x"));
            assert!(!q.cache().join("restore.zip").exists(), "decrypted copy left behind");
            std::fs::remove_file(&out).unwrap();
        }
    }
}
