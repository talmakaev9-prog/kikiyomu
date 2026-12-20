//! Files written by the Flutter app (Android, iOS, Windows, Linux shapes, and BHENC1) must open here,
//! and our M4B must equal the Dart writer's, byte for byte.
use kikiyomu_core::{backup, bundle, db::Db, m4b, paths::LibraryPaths};
use std::path::PathBuf;

fn fx(name: &str) -> PathBuf { PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures").join(name) }

#[test]
fn bundles_from_every_platform_stage() {
    for p in ["android", "ios", "windows", "linux"] {
        let zip = fx(&format!("{p}-audiobook.zip"));
        assert!(bundle::is_pack(&zip), "{p}");
        let d = tempfile::tempdir().unwrap();
        let s = bundle::stage(&zip, d.path()).unwrap();
        assert!(String::from_utf8(std::fs::read(&s.files["book"]).unwrap().get(..2).unwrap().to_vec()).unwrap() == "PK", "{p}: the book is an EPUB");
        assert_eq!(std::fs::read(&s.files["audio-track"]).unwrap(), b"not really audio");
        assert_eq!(s.manifest["app"]["platform"], p);
    }
}

#[test]
fn backups_from_every_platform_restore() {
    for (name, password, title) in [
        ("android.bhbackup", None, "From android"), ("ios.bhbackup", None, "From ios"),
        ("windows.bhbackup", None, "From windows"), ("linux.bhbackup", None, "From linux"),
        ("ios-encrypted.bhbackup", Some("kikiyomu"), "From ios"),
    ] {
        let d = tempfile::tempdir().unwrap();
        let paths = LibraryPaths::new(d.path());
        paths.ensure().unwrap();
        let r = backup::restore(&paths, &fx(name), password, true).unwrap();
        assert_eq!(r.files_written, 1, "{name}");
        let db = Db::open(&r.db_path).unwrap();
        let (t, progress): (String, f64) = db.conn.query_row(
            "SELECT b.title, p.total FROM books b JOIN progress p ON p.book_id=b.id", [], |r| Ok((r.get(0)?, r.get(1)?))).unwrap();
        assert_eq!((t.as_str(), progress), (title, 0.5), "{name}");
        let rel: String = db.conn.query_row("SELECT path FROM books", [], |r| r.get(0)).unwrap();
        assert!(paths.abs(&rel).exists(), "{name}: restored file is where the database says");
    }
}

#[test]
fn encrypted_backup_needs_the_right_password() {
    let d = tempfile::tempdir().unwrap();
    let paths = LibraryPaths::new(d.path());
    paths.ensure().unwrap();
    assert!(backup::restore(&paths, &fx("ios-encrypted.bhbackup"), None, true).is_err());
    assert!(backup::restore(&paths, &fx("ios-encrypted.bhbackup"), Some("wrong"), true).is_err());
}

#[test]
fn m4b_matches_the_dart_writer_byte_for_byte() {
    let d = tempfile::tempdir().unwrap();
    let chapters: Vec<m4b::AacChapter> = [("Chapter One", "67.aac"), ("Kapitel Zwei – 二", "75.aac")]
        .iter().map(|(t, f)| m4b::AacChapter { title: t.to_string(), adts_path: fx(f) }).collect();
    let out = d.path().join("rust.m4b");
    m4b::write(&out, &chapters, &m4b::M4bInfo { sample_rate: 24000, channels: 1, bitrate: 64000, title: "T", artist: "A", album: "T", cover: Some(&[0x89, 1, 2, 3]) }).unwrap();
    assert!(std::fs::read(&out).unwrap() == std::fs::read(fx("dart.m4b")).unwrap(), "differs from the Dart writer");
}

#[test]
fn chapters_of_the_dart_made_m4b_are_read_back() {
    let (ms, ch) = m4b::read_chapters(&fx("dart.m4b")).unwrap();
    assert_eq!(ch.iter().map(|c| c.0.as_str()).collect::<Vec<_>>(), ["Chapter One", "Kapitel Zwei – 二"]);
    assert_eq!(ch[0].1, 0);
    assert!(ch[1].1 > 0 && ch[1].1 < ms, "{ch:?} of {ms}");
}
