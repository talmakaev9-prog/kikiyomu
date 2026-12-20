//! `<Library>/.bookheaven/settings.json`: a flat JSON map shared with the mobile app.
//! Unknown keys are kept, so settings written by either app survive a round trip.
use crate::{paths::atomic_write, Result};
use serde_json::{Map, Value};
use std::path::PathBuf;

const DEFAULTS: &str = include_str!("defaults.json");

pub struct Settings {
    file: PathBuf,
    data: Map<String, Value>,
    defaults: Map<String, Value>,
}

impl Settings {
    pub fn load(file: impl Into<PathBuf>) -> Settings {
        let file = file.into();
        let data = std::fs::read_to_string(&file)
            .ok()
            .and_then(|s| serde_json::from_str::<Value>(&s).ok())
            .and_then(|v| if let Value::Object(m) = v { Some(m) } else { None })
            .unwrap_or_default();
        let Value::Object(defaults) = serde_json::from_str(DEFAULTS).expect("defaults.json") else { unreachable!() };
        Settings { file, data, defaults }
    }

    /// Every setting: defaults overlaid with what was saved.
    pub fn all(&self) -> Map<String, Value> {
        let mut m = self.defaults.clone();
        m.extend(self.data.clone());
        m
    }

    pub fn value(&self, key: &str) -> Option<&Value> {
        self.data.get(key).or_else(|| self.defaults.get(key))
    }
    pub fn int(&self, key: &str) -> i64 {
        self.value(key).and_then(|v| v.as_f64()).map(|f| f as i64).unwrap_or(0)
    }
    pub fn bool(&self, key: &str) -> bool {
        self.value(key).and_then(Value::as_bool).unwrap_or(false)
    }
    pub fn str(&self, key: &str) -> String {
        self.value(key).and_then(Value::as_str).unwrap_or("").to_string()
    }
    pub fn set(&mut self, key: &str, v: impl Into<Value>) {
        self.data.insert(key.to_string(), v.into());
    }
    pub fn save(&self) -> Result<()> {
        atomic_write(&self.file, serde_json::to_string_pretty(&self.data)?.as_bytes())?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn defaults_and_round_trip_keep_unknown_keys() {
        let dir = tempfile::tempdir().unwrap();
        let f = dir.path().join(".bookheaven").join("settings.json");
        let mut s = Settings::load(&f);
        assert_eq!(s.int("booksAtOnce"), 1);
        assert_eq!(s.str("localDevice"), "cpu");
        assert_eq!(s.str("serverUrl"), "https://tts.sutekihost.com");
        s.set("booksAtOnce", 3);
        s.set("fromTheMobileApp", "kept");
        s.save().unwrap();
        let again = Settings::load(&f);
        assert_eq!(again.int("booksAtOnce"), 3);
        assert_eq!(again.str("fromTheMobileApp"), "kept");
    }
}
