//! Datenordner von Tell auf Linux und Windows. `TELL_HOME` überschreibt; sonst Linux `$XDG_DATA_HOME/tell`
//! (`~/.local/share/tell`), Windows `%APPDATA%\Tell`. Unterhalb wie bei Tell macOS: `data/glossary.json`, `data/snippets.json`,
//! `data/recordings/`; dazu `config.json` und `models/<modell>/`.

use std::path::{Path, PathBuf};

pub fn resolve_home(env: &dyn Fn(&str) -> Option<String>, os: &str) -> PathBuf {
    let get = |k: &str| env(k).filter(|v| !v.is_empty());
    if let Some(h) = get("TELL_HOME") {
        return expand_tilde(&h, get("HOME").as_deref());
    }
    if os == "windows" {
        if let Some(a) = get("APPDATA") {
            return Path::new(&a).join("Tell");
        }
        if let Some(u) = get("USERPROFILE") {
            return Path::new(&u).join("AppData").join("Roaming").join("Tell");
        }
        return PathBuf::from("Tell");
    }
    if let Some(x) = get("XDG_DATA_HOME") {
        return Path::new(&x).join("tell");
    }
    match get("HOME") {
        Some(h) => Path::new(&h).join(".local").join("share").join("tell"),
        None => PathBuf::from(".tell"),
    }
}

fn expand_tilde(p: &str, home: Option<&str>) -> PathBuf {
    match (p.strip_prefix("~/"), home) {
        (Some(rest), Some(h)) => Path::new(h).join(rest),
        _ => PathBuf::from(p),
    }
}

#[derive(Debug, Clone)]
pub struct Paths {
    pub home: PathBuf,
}

impl Paths {
    pub fn new(home: impl Into<PathBuf>) -> Self {
        Self { home: home.into() }
    }
    pub fn config(&self) -> PathBuf {
        self.home.join("config.json")
    }
    pub fn glossary(&self) -> PathBuf {
        self.home.join("data").join("glossary.json")
    }
    pub fn snippets(&self) -> PathBuf {
        self.home.join("data").join("snippets.json")
    }
    pub fn recordings(&self) -> PathBuf {
        self.home.join("data").join("recordings")
    }
    pub fn models(&self) -> PathBuf {
        self.home.join("models")
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashMap;

    fn env(pairs: &[(&str, &str)]) -> impl Fn(&str) -> Option<String> {
        let m: HashMap<String, String> = pairs.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect();
        move |k| m.get(k).cloned()
    }

    #[test]
    fn home_resolution() {
        assert_eq!(resolve_home(&env(&[("TELL_HOME", "/x/y"), ("XDG_DATA_HOME", "/d")]), "linux"), Path::new("/x/y"));
        assert_eq!(resolve_home(&env(&[("XDG_DATA_HOME", "/d")]), "linux"), Path::new("/d/tell"));
        assert_eq!(resolve_home(&env(&[("HOME", "/home/u")]), "linux"), Path::new("/home/u/.local/share/tell"));
        assert_eq!(resolve_home(&env(&[("APPDATA", "C:\\Users\\u\\AppData\\Roaming")]), "windows"), Path::new("C:\\Users\\u\\AppData\\Roaming").join("Tell"));
        assert_eq!(resolve_home(&env(&[("TELL_HOME", "~/t"), ("HOME", "/home/u")]), "linux"), Path::new("/home/u/t"));
        assert_eq!(resolve_home(&env(&[("TELL_HOME", "")]), "linux"), Path::new(".tell"));
    }
}
