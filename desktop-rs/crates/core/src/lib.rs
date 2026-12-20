//! Kikiyomu core: library folder, database, settings and the file formats shared with the
//! mobile app (audiobook bundles, backups, M4B). The old on-disk names (`.bookheaven`,
//! `bookheaven.db`, `bookheaven-bundle`, `BHENC1`) are kept so existing files keep opening.
pub mod backup;
pub mod bundle;
pub mod convert;
pub mod db;
pub mod dict;
pub mod download;
pub mod features;
pub mod importer;
pub mod lang;
pub mod library;
pub mod location;
pub mod m4b;
pub mod paths;
pub mod proc;
pub mod settings;
pub mod setup;
pub mod tts;
pub mod web;
pub mod text;

#[derive(Debug, thiserror::Error)]
pub enum Error {
    #[error("{0}")]
    Msg(String),
    #[error(transparent)]
    Io(#[from] std::io::Error),
    #[error(transparent)]
    Db(#[from] rusqlite::Error),
    #[error(transparent)]
    Zip(#[from] zip::result::ZipError),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
}

pub type Result<T> = std::result::Result<T, Error>;

pub(crate) fn err<T>(m: impl Into<String>) -> Result<T> {
    Err(Error::Msg(m.into()))
}
