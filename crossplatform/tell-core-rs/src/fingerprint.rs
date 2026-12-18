//! Kleine Datei- und Verzeichnis-Fingerprints für RAM-Caches (UI-Verlauf, Status, Suche).
//!
//! Ein Fingerprint ist nur ein Vergleichsschlüssel: gleiche Dateinamen, Längen und Änderungszeiten (plus Hash über die
//! Einträge) bedeuten „seit dem letzten Laden unverändert“. Es wird nie Dateiinhalt gelesen, nur Metadaten.

use std::fs;
use std::path::Path;
use std::time::{SystemTime, UNIX_EPOCH};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FileStamp {
    pub exists: bool,
    pub len: u64,
    pub modified: Option<SystemTime>,
}

impl FileStamp {
    pub fn of(path: &Path) -> Self {
        match fs::metadata(path) {
            Ok(m) => Self { exists: true, len: m.len(), modified: m.modified().ok() },
            Err(_) => Self { exists: false, len: 0, modified: None },
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DirStamp {
    pub dir_modified: Option<SystemTime>,
    pub count: usize,
    pub total_len: u64,
    pub max_modified: Option<SystemTime>,
    /// Reihenfolge-unabhängiger Hash über `(Dateiname, Länge, mtime)` aller relevanten Einträge
    pub entries_hash: u64,
}

fn mix64(mut x: u64) -> u64 {
    x ^= x >> 30;
    x = x.wrapping_mul(0xbf58_476d_1ce4_e5b9);
    x ^= x >> 27;
    x = x.wrapping_mul(0x94d0_49bb_1331_11eb);
    x ^ (x >> 31)
}

fn entry_hash(name: &str, len: u64, modified: Option<SystemTime>) -> u64 {
    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    for &b in name.as_bytes() {
        h ^= b as u64;
        h = h.wrapping_mul(0x0000_0100_0000_01b3);
    }
    let (secs, nanos) = modified
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map_or((0, 0), |d| (d.as_secs(), d.subsec_nanos() as u64));
    h ^= mix64(len);
    h = h.wrapping_mul(0x0000_0100_0000_01b3) ^ mix64(secs);
    h = h.wrapping_mul(0x0000_0100_0000_01b3) ^ mix64(nanos);
    mix64(h)
}

impl DirStamp {
    pub fn of(dir: &Path, relevant: impl Fn(&str) -> bool) -> Self {
        let dir_modified = fs::metadata(dir).ok().and_then(|m| m.modified().ok());
        let Ok(entries) = fs::read_dir(dir) else {
            return Self { dir_modified, count: 0, total_len: 0, max_modified: None, entries_hash: 0 };
        };
        let mut count = 0usize;
        let mut total_len = 0u64;
        let mut max_modified: Option<SystemTime> = None;
        let mut entries_hash = 0u64;
        for e in entries.flatten() {
            let name = e.file_name().to_string_lossy().into_owned();
            if !relevant(&name) {
                continue;
            }
            let (len, modified) = e
                .metadata()
                .ok()
                .map_or((0, None), |m| (m.len(), m.modified().ok()));
            count += 1;
            total_len = total_len.wrapping_add(len);
            if let Some(t) = modified {
                max_modified = Some(match max_modified {
                    Some(prev) if prev >= t => prev,
                    _ => t,
                });
            }
            entries_hash = entries_hash.wrapping_add(entry_hash(&name, len, modified));
        }
        Self { dir_modified, count, total_len, max_modified, entries_hash }
    }

    /// Für Verzeichnisse mit einem Unterordner je Eintrag (z. B. `data/clips/<id>/clip.json`)
    pub fn of_nested_file(dir: &Path, child_file: &str) -> Self {
        let dir_modified = fs::metadata(dir).ok().and_then(|m| m.modified().ok());
        let Ok(entries) = fs::read_dir(dir) else {
            return Self { dir_modified, count: 0, total_len: 0, max_modified: None, entries_hash: 0 };
        };
        let mut count = 0usize;
        let mut total_len = 0u64;
        let mut max_modified: Option<SystemTime> = None;
        let mut entries_hash = 0u64;
        for e in entries.flatten() {
            let name = e.file_name().to_string_lossy().into_owned();
            if name.starts_with('.') {
                continue;
            }
            let Ok(m) = fs::metadata(e.path().join(child_file)) else {
                continue;
            };
            let len = m.len();
            let modified = m.modified().ok();
            count += 1;
            total_len = total_len.wrapping_add(len);
            if let Some(t) = modified {
                max_modified = Some(match max_modified {
                    Some(prev) if prev >= t => prev,
                    _ => t,
                });
            }
            entries_hash = entries_hash.wrapping_add(entry_hash(&name, len, modified));
        }
        Self { dir_modified, count, total_len, max_modified, entries_hash }
    }
}
