//! Downloads a file to disk. A partial download is continued, and a SHA-256 is checked before the file is kept.
use crate::{err, Result};
use sha2::{Digest, Sha256};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};

const CANCELLED: &str = "Cancelled. Install again to carry on where it stopped.";

pub fn is_cancelled(e: &crate::Error) -> bool { e.to_string() == CANCELLED }

fn part_of(dest: &Path) -> PathBuf { let mut n = dest.as_os_str().to_owned(); n.push(".part"); n.into() }

/// SHA-256 of a file, as lowercase hex.
pub fn sha256_of(path: &Path) -> Result<String> {
    let mut f = std::fs::File::open(path)?;
    let (mut h, mut buf) = (Sha256::new(), vec![0u8; 1 << 16]);
    loop { let n = f.read(&mut buf)?; if n == 0 { break; } h.update(&buf[..n]); }
    Ok(hex::encode(h.finalize()))
}

/// Fetches `url` into `dest`. `progress(done, total)` gets bytes so far and the full size (0 if unknown).
/// Stopped halfway (or cancelled), the next call carries on from `dest.part`. A wrong checksum deletes the partial file.
pub fn fetch(url: &str, dest: &Path, sha256: Option<&str>, cancel: &AtomicBool, progress: &mut dyn FnMut(u64, u64)) -> Result<()> {
    let check = |p: &Path| -> Result<bool> { Ok(sha256.is_none_or(|want| sha256_of(p).is_ok_and(|got| got.eq_ignore_ascii_case(want)))) };
    if dest.exists() && check(dest)? { return Ok(()); }
    if let Some(d) = dest.parent() { std::fs::create_dir_all(d)?; }
    let part = part_of(dest);
    let have = std::fs::metadata(&part).map(|m| m.len()).unwrap_or(0);
    let mut req = ureq::get(url);
    if have > 0 { req = req.set("Range", &format!("bytes={have}-")); }
    let r = match req.call() {
        Ok(r) => r,
        // The kept partial file is longer than the real one (the file changed): start again.
        Err(ureq::Error::Status(416, _)) => { let _ = std::fs::remove_file(&part); return err("The partial download did not match the file. Try again."); }
        Err(e) => return err(format!("Download failed: {e}")),
    };
    // 206: the server continues where we stopped. Anything else sends the whole file again.
    let resumed = r.status() == 206;
    let len: u64 = r.header("Content-Length").and_then(|v| v.parse().ok()).unwrap_or(0);
    let (mut done, total) = if resumed { (have, have + len) } else { (0, len) };
    let mut out = std::fs::OpenOptions::new().create(true).write(true).append(resumed).truncate(!resumed).open(&part)?;
    let (mut body, mut buf) = (r.into_reader(), vec![0u8; 1 << 16]);
    loop {
        let n = body.read(&mut buf).map_err(|e| crate::Error::Msg(format!("Download interrupted: {e}. Try again to continue.")))?;
        if n == 0 { break; }
        if cancel.load(Ordering::SeqCst) { return err(CANCELLED); }
        out.write_all(&buf[..n])?;
        done += n as u64;
        progress(done, total);
    }
    drop(out);
    if total > 0 && done < total { return err("Download interrupted. Try again to continue."); }
    if !check(&part)? { let _ = std::fs::remove_file(&part); return err("The download is damaged (its checksum does not match). Try again."); }
    std::fs::rename(&part, dest)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{BufRead, BufReader};
    use std::net::TcpListener;

    /// Serves `data` once, honouring `Range: bytes=N-`.
    fn serve(data: Vec<u8>) -> String {
        let l = TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}/f", l.local_addr().unwrap());
        std::thread::spawn(move || {
            let (mut s, _) = l.accept().unwrap();
            let mut from = 0usize;
            for line in BufReader::new(s.try_clone().unwrap()).lines().map_while(|x| x.ok()).take_while(|x| !x.is_empty()) {
                if let Some(r) = line.strip_prefix("Range: bytes=") { from = r.trim_end_matches('-').parse().unwrap(); }
            }
            let (status, body) = if from > 0 { ("206 Partial Content", &data[from..]) } else { ("200 OK", &data[..]) };
            write!(s, "HTTP/1.1 {status}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n", body.len()).unwrap();
            s.write_all(body).unwrap();
        });
        url
    }
    fn sha(data: &[u8]) -> String { hex::encode(Sha256::digest(data)) }

    #[test]
    fn a_stopped_download_carries_on_and_is_checked() {
        let data: Vec<u8> = (0..5000u32).map(|i| (i % 251) as u8).collect();
        let dir = tempfile::tempdir().unwrap();
        let dest = dir.path().join("model.bin");
        std::fs::write(part_of(&dest), &data[..1200]).unwrap();
        let mut last = (0, 0);
        fetch(&serve(data.clone()), &dest, Some(&sha(&data)), &AtomicBool::new(false), &mut |d, t| last = (d, t)).unwrap();
        assert_eq!(std::fs::read(&dest).unwrap(), data);
        assert_eq!(last, (5000, 5000));
        assert!(!part_of(&dest).exists());
    }

    #[test]
    fn a_cancelled_download_keeps_its_partial_file_and_resumes() {
        let data: Vec<u8> = (0..200_000u32).map(|i| (i % 251) as u8).collect();
        let dest = tempfile::tempdir().unwrap().keep().join("m.bin");
        let cancel = AtomicBool::new(false);
        let e = fetch(&serve(data.clone()), &dest, None, &cancel, &mut |_, _| cancel.store(true, Ordering::SeqCst)).unwrap_err();
        assert!(is_cancelled(&e) && !dest.exists());
        let kept = std::fs::metadata(part_of(&dest)).unwrap().len();
        assert!(kept > 0 && kept < data.len() as u64);
        fetch(&serve(data.clone()), &dest, Some(&sha(&data)), &AtomicBool::new(false), &mut |_, _| {}).unwrap();
        assert_eq!(std::fs::read(&dest).unwrap(), data);
    }

    #[test]
    fn a_wrong_checksum_is_refused_and_leaves_nothing_behind() {
        let dir = tempfile::tempdir().unwrap();
        let dest = dir.path().join("x.bin");
        let e = fetch(&serve(vec![1, 2, 3]), &dest, Some(&sha(b"other")), &AtomicBool::new(false), &mut |_, _| {}).unwrap_err();
        assert!(e.to_string().contains("damaged"), "{e}");
        assert!(!dest.exists() && !part_of(&dest).exists());
    }

    #[test]
    fn a_file_that_is_already_there_and_correct_is_not_fetched_again() {
        let dir = tempfile::tempdir().unwrap();
        let dest = dir.path().join("x.bin");
        std::fs::write(&dest, b"abc").unwrap();
        fetch("http://127.0.0.1:1/never", &dest, Some(&sha(b"abc")), &AtomicBool::new(false), &mut |_, _| {}).unwrap();
    }
}
