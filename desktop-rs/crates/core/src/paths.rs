use std::path::{Path, PathBuf};

/// Layout of the library folder the user picked (the same as the mobile app's).
#[derive(Clone, Debug)]
pub struct LibraryPaths {
    pub root: PathBuf,
}

impl LibraryPaths {
    pub fn new(root: impl Into<PathBuf>) -> Self {
        Self { root: root.into() }
    }
    pub fn meta(&self) -> PathBuf { self.root.join(".bookheaven") }
    pub fn db_mirror(&self) -> PathBuf { self.meta().join("library.db") }
    pub fn settings_file(&self) -> PathBuf { self.meta().join("settings.json") }
    pub fn books(&self) -> PathBuf { self.root.join("books") }
    pub fn audiobooks(&self) -> PathBuf { self.root.join("audiobooks") }
    pub fn backups(&self) -> PathBuf { self.root.join("backups") }
    pub fn cache(&self) -> PathBuf { self.root.join("cache") }
    pub fn tts_cache(&self) -> PathBuf { self.cache().join("tts") }
    pub fn audiobook_dir(&self, book_id: i64) -> PathBuf { self.audiobooks().join(book_id.to_string()) }
    pub fn parts_dir(&self, book_id: i64) -> PathBuf { self.audiobook_dir(book_id).join(".parts") }

    pub fn ensure(&self) -> std::io::Result<()> {
        for d in [
            self.meta(), self.meta().join("recipes"), self.books(), self.audiobooks(), self.root.join("dictionaries"),
            self.root.join("models"), self.root.join("fonts"), self.backups(), self.cache(), self.cache().join("web"),
            self.tts_cache(), self.cache().join("covers"),
        ] {
            std::fs::create_dir_all(d)?;
        }
        Ok(())
    }

    /// Library-relative path with forward slashes, as stored in the database.
    pub fn rel(&self, abs: &Path) -> String {
        abs.strip_prefix(&self.root).unwrap_or(abs).to_string_lossy().replace('\\', "/")
    }
    pub fn abs(&self, rel: &str) -> PathBuf {
        let p = Path::new(rel);
        if p.is_absolute() { p.to_path_buf() } else { self.root.join(rel) }
    }
}

/// A safe file or folder name.
pub fn safe_name(s: &str, max: usize) -> String {
    let t: String = s.chars().map(|c| if matches!(c, '\\' | '/' | ':' | '*' | '?' | '"' | '<' | '>' | '|') || (c as u32) < 0x20 { '_' } else { c }).collect();
    let mut t = t.split_whitespace().collect::<Vec<_>>().join(" ");
    if let Some(rest) = t.strip_prefix('.') { t = format!("_{rest}"); }
    if t.is_empty() { t = "Untitled".into(); }
    if t.chars().count() > max { t = t.chars().take(max).collect::<String>().trim().to_string(); }
    t
}

/// Write via a temp file, then rename, so a crash never leaves half a file.
pub fn atomic_write(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    if let Some(p) = path.parent() { std::fs::create_dir_all(p)?; }
    let tmp = path.with_extension(format!("tmp{}", std::process::id()));
    std::fs::write(&tmp, bytes)?;
    if path.exists() { std::fs::remove_file(path)?; }
    std::fs::rename(tmp, path)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn names() {
        assert_eq!(safe_name("a/b:c  d", 80), "a_b_c d");
        assert_eq!(safe_name(".hidden", 80), "_hidden");
        assert_eq!(safe_name("   ", 80), "Untitled");
        let p = LibraryPaths::new("/lib");
        assert_eq!(p.rel(Path::new("/lib/books/a.epub")), "books/a.epub");
        assert_eq!(p.abs("books/a.epub"), Path::new("/lib/books/a.epub"));
    }
}
