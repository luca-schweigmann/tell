//! Erscheinungsbild der App (`dark` / `light` / `system`) für das native Fenster. Die Oberfläche speichert die Wahl in
//! `windows-shell.json`; Titelleiste, Fensterhintergrund und WebView2-Startfarbe müssen dazu passen, sonst blitzt beim Öffnen ein
//! weißes Rechteck auf. Reine Logik, läuft auf jedem System; `win/app_window.rs` setzt sie mit DWM und WebView2 um.

use std::path::{Path, PathBuf};
use tell_core::home::Paths;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Theme {
    System,
    Dark,
    Light,
}

/// Hintergrund der Oberfläche (`--bg` in `ui/index.html`), damit das Fenster vor dem ersten Paint dieselbe Farbe hat
pub const DARK_BG: (u8, u8, u8) = (0x0B, 0x0C, 0x10);
pub const LIGHT_BG: (u8, u8, u8) = (0xF3, 0xF3, 0xF5);

impl Theme {
    /// Unbekannte oder leere Werte gelten als `system`, wie in der Oberfläche
    pub fn parse(value: &str) -> Self {
        match value {
            "dark" => Theme::Dark,
            "light" => Theme::Light,
            _ => Theme::System,
        }
    }

    /// Dunkel? `system` folgt der App-Einstellung von Windows (`system_dark`).
    pub fn is_dark(self, system_dark: bool) -> bool {
        match self {
            Theme::Dark => true,
            Theme::Light => false,
            Theme::System => system_dark,
        }
    }
}

pub fn background(dark: bool) -> (u8, u8, u8) {
    if dark {
        DARK_BG
    } else {
        LIGHT_BG
    }
}

/// Win32-`COLORREF` (0x00BBGGRR)
pub fn colorref((r, g, b): (u8, u8, u8)) -> u32 {
    u32::from(r) | u32::from(g) << 8 | u32::from(b) << 16
}

/// Datei mit den Shell-Einstellungen (Theme, Stil, Einführung)
pub fn shell_path(home: &Path) -> PathBuf {
    Paths::new(home).config().with_file_name("windows-shell.json")
}

/// Gewähltes Theme aus `windows-shell.json` (fehlt die Datei oder ist sie unlesbar: `system`)
pub fn read(home: &Path) -> Theme {
    std::fs::read(shell_path(home))
        .ok()
        .and_then(|bytes| serde_json::from_slice::<serde_json::Value>(&bytes).ok())
        .and_then(|v| v["theme"].as_str().map(Theme::parse))
        .unwrap_or(Theme::System)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_und_aufloesung() {
        assert_eq!(Theme::parse("dark"), Theme::Dark);
        assert_eq!(Theme::parse("light"), Theme::Light);
        assert_eq!(Theme::parse("system"), Theme::System);
        assert_eq!(Theme::parse(""), Theme::System);
        assert_eq!(Theme::parse("neon"), Theme::System);
        for system_dark in [false, true] {
            assert!(Theme::Dark.is_dark(system_dark));
            assert!(!Theme::Light.is_dark(system_dark));
            assert_eq!(Theme::System.is_dark(system_dark), system_dark);
        }
    }

    #[test]
    fn hintergrund_passt_zur_oberflaeche() {
        assert_eq!(background(true), (0x0B, 0x0C, 0x10));
        assert_eq!(background(false), (0xF3, 0xF3, 0xF5));
        let html = include_str!("../ui/index.html");
        assert!(html.contains("--bg:#0B0C10"), "ui/index.html: dunkler Hintergrund hat sich geändert");
        assert!(html.contains("--bg:#F3F3F5"), "ui/index.html: heller Hintergrund hat sich geändert");
    }

    #[test]
    fn colorref_ist_bgr() {
        assert_eq!(colorref((0x11, 0x22, 0x33)), 0x0033_2211);
        assert_eq!(colorref((0, 0, 0)), 0);
        assert_eq!(colorref((255, 255, 255)), 0x00FF_FFFF);
    }

    #[test]
    fn liest_theme_aus_der_shell_datei() {
        let tmp = tempfile::tempdir().unwrap();
        assert_eq!(read(tmp.path()), Theme::System, "ohne Datei");
        let path = shell_path(tmp.path());
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        for (json, want) in [
            (r#"{"theme":"dark"}"#, Theme::Dark),
            (r#"{"theme":"light","style":"auto"}"#, Theme::Light),
            (r#"{"theme":"system"}"#, Theme::System),
            (r#"{"theme":"bunt"}"#, Theme::System),
            (r#"{"theme":3}"#, Theme::System),
            (r#"{"style":"auto"}"#, Theme::System),
            ("kaputt", Theme::System),
        ] {
            std::fs::write(&path, json).unwrap();
            assert_eq!(read(tmp.path()), want, "{json}");
        }
    }
}
