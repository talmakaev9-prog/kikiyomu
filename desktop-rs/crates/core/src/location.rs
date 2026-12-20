//! Where the library lives: next to the program by default, anywhere the user picks, and how to move it.
use crate::{err, Result};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};

/// Name of the folder made next to the program on first start.
pub const FOLDER: &str = "Kikiyomu Library";
/// The file that remembers a chosen location. It sits next to the program, or in the app's config folder when the program folder is read-only.
pub const POINTER: &str = "library-location.txt";

pub struct Choice {
    pub path: PathBuf,
    /// True when the program folder could not be written and the Documents folder is used instead.
    pub fallback: bool,
}

/// True when files can be created in `dir` (it is created if missing).
pub fn is_writable(dir: &Path) -> bool {
    if std::fs::create_dir_all(dir).is_err() { return false; }
    let probe = dir.join(format!(".write-test-{}", std::process::id()));
    let ok = std::fs::write(&probe, b"").is_ok();
    let _ = std::fs::remove_file(probe);
    ok
}

fn read_pointer(dir: &Path, name: &str) -> Option<PathBuf> {
    let p = PathBuf::from(std::fs::read_to_string(dir.join(name)).ok()?.trim());
    p.is_dir().then_some(p)
}

/// The remembered location, looking next to the program first, then in the config folder (which older versions used, under the name `library`).
pub fn remembered(exe_dir: &Path, config_dir: &Path) -> Option<PathBuf> {
    read_pointer(exe_dir, POINTER).or_else(|| read_pointer(config_dir, POINTER)).or_else(|| read_pointer(config_dir, "library"))
}

/// Remembers `path`. Next to the program when it can be written, so a portable copy keeps its library; otherwise in the config folder.
pub fn remember(exe_dir: &Path, config_dir: &Path, path: &Path) -> Result<()> {
    let text = path.to_string_lossy();
    if is_writable(exe_dir) { std::fs::write(exe_dir.join(POINTER), text.as_bytes())?; let _ = std::fs::remove_file(config_dir.join(POINTER)); }
    else { std::fs::create_dir_all(config_dir)?; std::fs::write(config_dir.join(POINTER), text.as_bytes())?; }
    let _ = std::fs::remove_file(config_dir.join("library"));
    Ok(())
}

/// The remembered library, else `Kikiyomu Library` next to the program, else `Documents\Kikiyomu`.
pub fn choose(remembered: Option<PathBuf>, exe_dir: &Path, documents: &Path) -> Choice {
    if let Some(path) = remembered.filter(|p| is_writable(p)) { return Choice { path, fallback: false }; }
    let beside = exe_dir.join(FOLDER);
    if is_writable(&beside) { Choice { path: beside, fallback: false } } else { Choice { path: documents.join("Kikiyomu"), fallback: true } }
}

fn files_of(root: &Path) -> Result<Vec<(PathBuf, u64)>> {
    let mut out = vec![];
    let mut todo = vec![root.to_path_buf()];
    while let Some(d) = todo.pop() {
        for e in std::fs::read_dir(&d)? {
            let e = e?;
            let m = e.metadata()?;
            if m.is_dir() { todo.push(e.path()) } else { out.push((e.path().strip_prefix(root).unwrap().to_path_buf(), m.len())) }
        }
    }
    Ok(out)
}

/// The full path of `p` even when `p` itself does not exist yet (its parent must).
fn canonical(p: &Path) -> Result<PathBuf> {
    match p.canonicalize() {
        Ok(c) => Ok(c),
        Err(_) => Ok(p.parent().ok_or_else(|| crate::Error::Msg("That is not a usable folder.".into()))?.canonicalize()?.join(p.file_name().unwrap_or_default())),
    }
}

/// Copies the whole library folder `from` into the empty or missing folder `to`, then checks every file arrived at its size.
/// `progress(bytes_done, bytes_total)` is called as files are copied; setting `cancel` stops it.
/// Nothing in `from` is ever changed. If anything fails, what was copied is removed again.
pub fn copy_library(from: &Path, to: &Path, cancel: &AtomicBool, progress: &mut dyn FnMut(u64, u64)) -> Result<()> {
    let (a, b) = (from.canonicalize()?, canonical(to)?);
    if b.starts_with(&a) || a.starts_with(&b) { return err("Pick a folder that is not inside the library, and does not contain it."); }
    if to.exists() && std::fs::read_dir(to)?.next().is_some() { return err("That folder is not empty. Pick an empty one, or use \"Use an existing library\"."); }
    let files = files_of(from)?;
    let total: u64 = files.iter().map(|f| f.1).sum();
    let made_root = !to.exists();
    let mut copied: Vec<PathBuf> = vec![];
    let mut run = || -> Result<()> {
        std::fs::create_dir_all(to)?;
        let mut done = 0;
        for (rel, size) in &files {
            if cancel.load(Ordering::SeqCst) { return err("Stopped. The library was not changed."); }
            let dest = to.join(rel);
            if let Some(d) = dest.parent() { std::fs::create_dir_all(d)?; }
            std::fs::copy(from.join(rel), &dest)?;
            copied.push(dest);
            done += size;
            progress(done, total);
        }
        for (rel, size) in &files {
            if std::fs::metadata(to.join(rel)).map(|m| m.len()).ok() != Some(*size) { return err(format!("{} did not copy correctly.", rel.display())); }
        }
        Ok(())
    };
    let r = run();
    if r.is_err() {
        if made_root { let _ = std::fs::remove_dir_all(to); } else { for f in &copied { let _ = std::fs::remove_file(f); } }
    }
    r
}

/// Deletes an old library folder after a move. Refuses anything that does not look like a library.
pub fn delete_library(dir: &Path) -> Result<()> {
    if !dir.join(".bookheaven").join("library.db").exists() { return err("That folder does not look like a Kikiyomu library, so it was not deleted."); }
    std::fs::remove_dir_all(dir)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    fn library(at: &Path) {
        std::fs::create_dir_all(at.join(".bookheaven")).unwrap();
        std::fs::create_dir_all(at.join("books/1")).unwrap();
        std::fs::write(at.join(".bookheaven/library.db"), b"db").unwrap();
        std::fs::write(at.join("books/1/a.epub"), vec![7u8; 5000]).unwrap();
        std::fs::write(at.join("books/1/b.epub"), vec![8u8; 300]).unwrap();
    }

    #[test]
    fn first_start_uses_a_folder_next_to_the_program() {
        let (exe, docs) = (tempdir().unwrap(), tempdir().unwrap());
        let c = choose(None, exe.path(), docs.path());
        assert_eq!(c.path, exe.path().join(FOLDER));
        assert!(!c.fallback && c.path.is_dir());
    }

    #[test]
    fn a_read_only_program_folder_falls_back_to_documents() {
        let (dir, docs) = (tempdir().unwrap(), tempdir().unwrap());
        let not_a_folder = dir.path().join("file");
        std::fs::write(&not_a_folder, b"x").unwrap(); // a folder cannot be made inside a file
        let c = choose(None, &not_a_folder, docs.path());
        assert_eq!(c.path, docs.path().join("Kikiyomu"));
        assert!(c.fallback);
    }

    #[test]
    fn a_remembered_folder_wins_and_a_vanished_one_is_ignored() {
        let (exe, cfg, docs, mine) = (tempdir().unwrap(), tempdir().unwrap(), tempdir().unwrap(), tempdir().unwrap());
        remember(exe.path(), cfg.path(), mine.path()).unwrap();
        let r = remembered(exe.path(), cfg.path());
        assert_eq!(choose(r, exe.path(), docs.path()).path, mine.path());
        let gone = mine.path().to_path_buf();
        drop(mine);
        assert!(remembered(exe.path(), cfg.path()).is_none(), "{gone:?} was removed");
    }

    #[test]
    fn the_old_config_file_is_still_read_and_replaced() {
        let (exe, cfg, mine) = (tempdir().unwrap(), tempdir().unwrap(), tempdir().unwrap());
        std::fs::write(cfg.path().join("library"), mine.path().to_string_lossy().as_bytes()).unwrap();
        assert_eq!(remembered(exe.path(), cfg.path()).unwrap(), mine.path());
        remember(exe.path(), cfg.path(), mine.path()).unwrap();
        assert!(!cfg.path().join("library").exists() && exe.path().join(POINTER).exists());
    }

    #[test]
    fn a_library_is_copied_and_checked() {
        let (from, to) = (tempdir().unwrap(), tempdir().unwrap());
        library(from.path());
        let mut last = (0, 0);
        copy_library(from.path(), &to.path().join("new"), &AtomicBool::new(false), &mut |d, t| last = (d, t)).unwrap();
        assert_eq!(last, (5302, 5302));
        assert_eq!(std::fs::read(to.path().join("new/books/1/a.epub")).unwrap().len(), 5000);
        assert!(from.path().join("books/1/a.epub").exists(), "the old copy stays until the user deletes it");
    }

    #[test]
    fn a_stopped_move_leaves_the_old_library_whole_and_removes_the_partial_copy() {
        let (from, to) = (tempdir().unwrap(), tempdir().unwrap());
        library(from.path());
        let (cancel, dest) = (AtomicBool::new(false), to.path().join("new"));
        let e = copy_library(from.path(), &dest, &cancel, &mut |_, _| cancel.store(true, Ordering::SeqCst)).unwrap_err();
        assert!(e.to_string().contains("Stopped"), "{e}");
        assert!(!dest.exists());
        assert!(from.path().join("books/1/b.epub").exists() && from.path().join(".bookheaven/library.db").exists());
    }

    #[test]
    fn an_existing_empty_target_is_cleaned_but_kept_when_a_move_fails() {
        let (from, to) = (tempdir().unwrap(), tempdir().unwrap());
        library(from.path());
        let cancel = AtomicBool::new(false);
        copy_library(from.path(), to.path(), &cancel, &mut |_, _| cancel.store(true, Ordering::SeqCst)).unwrap_err();
        assert!(to.path().is_dir() && std::fs::read_dir(to.path()).unwrap().all(|e| e.unwrap().path().is_dir()), "no files left behind");
    }

    #[test]
    fn bad_targets_are_refused() {
        let (from, other) = (tempdir().unwrap(), tempdir().unwrap());
        library(from.path());
        let go = |to: &Path| copy_library(from.path(), to, &AtomicBool::new(false), &mut |_, _| {}).unwrap_err().to_string();
        assert!(go(&from.path().join("inside")).contains("not inside"));
        std::fs::write(other.path().join("x"), b"1").unwrap();
        assert!(go(other.path()).contains("not empty"));
    }

    #[test]
    fn only_a_real_library_can_be_deleted() {
        let (lib, other) = (tempdir().unwrap(), tempdir().unwrap());
        library(lib.path());
        std::fs::write(other.path().join("holiday.jpg"), b"1").unwrap();
        assert!(delete_library(other.path()).is_err() && other.path().join("holiday.jpg").exists());
        delete_library(lib.path()).unwrap();
        assert!(!lib.path().exists());
    }
}
