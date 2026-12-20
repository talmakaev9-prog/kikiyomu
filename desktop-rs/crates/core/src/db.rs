//! The SQLite library. Same schema (version 3) as the mobile app, so a `bookheaven.db` or a
//! `.bookheaven/library.db` mirror made by any platform opens here and the other way round.
use crate::Result;
use rusqlite::{Connection, OptionalExtension};
use std::path::Path;

pub const SCHEMA_VERSION: i64 = 3;
const SCHEMA: &str = include_str!("schema.sql");

pub struct Db {
    pub conn: Connection,
}

impl Db {
    /// Opens (and migrates) the live database; `":memory:"` for tests.
    pub fn open(path: impl AsRef<Path>) -> Result<Db> {
        let conn = Connection::open(path)?;
        conn.busy_timeout(std::time::Duration::from_secs(5))?;
        let _: String = conn.query_row("PRAGMA journal_mode=WAL", [], |r| r.get(0))?;
        conn.execute_batch("PRAGMA synchronous=NORMAL; PRAGMA foreign_keys=OFF;")?;
        migrate(&conn)?;
        Ok(Db { conn })
    }

    pub fn kv_get(&self, key: &str) -> Result<Option<String>> {
        Ok(self.conn.query_row("SELECT value FROM kv WHERE key=?", [key], |r| r.get(0)).optional()?)
    }
    pub fn kv_set(&self, key: &str, value: &str) -> Result<()> {
        self.conn.execute("INSERT OR REPLACE INTO kv(key, value) VALUES(?, ?)", [key, value])?;
        Ok(())
    }

    /// A consistent copy (VACUUM INTO), used for the library mirror and backups.
    pub fn snapshot_to(&self, target: &Path) -> Result<()> {
        if let Some(p) = target.parent() { std::fs::create_dir_all(p)?; }
        let tmp = target.with_extension("db.tmp");
        let _ = std::fs::remove_file(&tmp);
        self.conn.execute("VACUUM INTO ?", [tmp.to_string_lossy().as_ref()])?;
        if target.exists() { std::fs::remove_file(target)?; }
        std::fs::rename(tmp, target)?;
        Ok(())
    }
}

/// Brings any older database (schema 1 or 2) up to [`SCHEMA_VERSION`].
pub fn migrate(conn: &Connection) -> Result<()> {
    let v: i64 = conn.query_row("PRAGMA user_version", [], |r| r.get(0))?;
    if v < 1 {
        conn.execute_batch(SCHEMA)?;
    }
    if v < 2 {
        let cols = columns(conn, "tts_jobs")?;
        for (name, ddl) in [
            ("place", "ALTER TABLE tts_jobs ADD COLUMN place TEXT NOT NULL DEFAULT 'phone'"),
            ("server_session", "ALTER TABLE tts_jobs ADD COLUMN server_session TEXT"),
            ("server_info", "ALTER TABLE tts_jobs ADD COLUMN server_info TEXT"),
        ] {
            if !cols.iter().any(|c| c == name) { conn.execute(ddl, [])?; }
        }
    }
    if v < 3 {
        conn.execute_batch(
            "CREATE TABLE IF NOT EXISTS tts_providers(id INTEGER PRIMARY KEY AUTOINCREMENT, kind TEXT NOT NULL, name TEXT NOT NULL, config TEXT NOT NULL DEFAULT '{}', created_at INTEGER)",
        )?;
    }
    if v < SCHEMA_VERSION {
        conn.execute_batch(&format!("PRAGMA user_version = {SCHEMA_VERSION}"))?;
    }
    Ok(())
}

fn columns(conn: &Connection, table: &str) -> Result<Vec<String>> {
    let mut st = conn.prepare(&format!("PRAGMA table_info({table})"))?;
    let cols = st.query_map([], |r| r.get::<_, String>(1))?.collect::<std::result::Result<Vec<_>, _>>()?;
    Ok(cols)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fresh_database_is_current() {
        let db = Db::open(":memory:").unwrap();
        let v: i64 = db.conn.query_row("PRAGMA user_version", [], |r| r.get(0)).unwrap();
        assert_eq!(v, SCHEMA_VERSION);
        db.kv_set("library_root", "x").unwrap();
        assert_eq!(db.kv_get("library_root").unwrap().as_deref(), Some("x"));
        assert!(columns(&db.conn, "tts_jobs").unwrap().contains(&"place".to_string()));
    }

    #[test]
    fn schema_1_database_is_migrated() {
        let c = Connection::open_in_memory().unwrap();
        c.execute_batch(SCHEMA).unwrap();
        c.execute_batch("PRAGMA user_version=1").unwrap();
        migrate(&c).unwrap();
        assert!(columns(&c, "tts_jobs").unwrap().contains(&"server_session".to_string()));
        assert_eq!(c.query_row("PRAGMA user_version", [], |r| r.get::<_, i64>(0)).unwrap(), 3);
    }
}
