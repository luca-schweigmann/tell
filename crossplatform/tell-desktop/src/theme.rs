//! Erscheinungsbild der App (`dark` / `light` / `system`) für das native Fenster. Die Oberfläche speichert die Wahl in
//! `windows-shell.json`; Titelleiste, Fensterhintergrund und WebView2-Startfarbe müssen dazu passen, sonst blitzt beim Öffnen ein
//! weißes Rechteck auf. Reine Logik, läuft auf jedem System; `win/app_window.rs` setzt sie mit DWM und WebView2 um.

use crate::shell::Rect;
use std::path::{Path, PathBuf};
use tell_core::home::Paths;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Theme {
    System,
    Dark,
    Light,
}

/// Hintergrund der Oberfläche (`--bg` in `ui/tokens.css`), damit das Fenster vor dem ersten Paint dieselbe Farbe hat
pub const DARK_BG: (u8, u8, u8) = (0x1D, 0x1D, 0x1F);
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

/// Innenfläche des Hauptfensters in logischen Pixeln (96 dpi) wie das Fenster von Tell macOS, und die kleinste Größe, bei der
/// Navigation und Einstellungen ohne Überlauf nebeneinander passen
pub const WINDOW_CLIENT: (i32, i32) = (820, 600);
pub const WINDOW_MIN_CLIENT: (i32, i32) = (720, 520);

/// Logische Pixel auf `dpi` skaliert (gerundet wie `MulDiv`)
pub fn scale_px(px: i32, dpi: u32) -> i32 {
    ((i64::from(px) * i64::from(dpi.max(96)) + 48) / 96) as i32
}

/// Lage des Hauptfensters beim Öffnen: mittig im Arbeitsbereich `work` (`rcWork`, ohne Taskleiste) und nie größer als dieser,
/// damit die Taskleiste auch auf kleinen Bildschirmen nichts verdeckt
pub fn place_window(work: Rect, (w, h): (i32, i32)) -> Rect {
    let (w, h) = (w.min(work.width()), h.min(work.height()));
    let (left, top) = (work.left + (work.width() - w) / 2, work.top + (work.height() - h) / 2);
    Rect { left, top, right: left + w, bottom: top + h }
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
    fn window_opens_centered_and_never_under_the_taskbar() {
        let rect = |left, top, right, bottom| Rect { left, top, right, bottom };
        // 820 × 600 Innenfläche samt Rahmen und Titelleiste bei 100, 125 und 150 % Skalierung
        let sizes = [(836, 639), (1043, 797), (1246, 956)];
        // 1280 × 800 mit 48 px Taskleiste unten
        let small = rect(0, 0, 1280, 752);
        assert_eq!(place_window(small, sizes[0]), rect(222, 56, 1058, 695));
        assert_eq!(place_window(small, sizes[1]), rect(118, 0, 1161, 752), "höher als der Platz: auf ihn begrenzt");
        let areas = [
            small,
            rect(0, 48, 1280, 800),        // Taskleiste oben
            rect(62, 0, 1280, 800),        // Taskleiste links
            rect(0, 0, 800, 552),          // kleiner als das Fenster
            rect(-1280, -200, 0, 552),     // zweiter Bildschirm links oben
            rect(0, 0, 2560, 1392),
        ];
        for work in areas {
            for size in sizes {
                let r = place_window(work, size);
                assert!(r.left >= work.left && r.top >= work.top && r.right <= work.right && r.bottom <= work.bottom, "{r:?} ragt aus {work:?}");
                assert_eq!((r.width(), r.height()), (size.0.min(work.width()), size.1.min(work.height())));
                assert!(((r.left - work.left) - (work.right - r.right)).abs() <= 1 && ((r.top - work.top) - (work.bottom - r.bottom)).abs() <= 1, "{r:?} nicht mittig in {work:?}");
            }
        }
    }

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
        assert_eq!(background(true), (0x1D, 0x1D, 0x1F));
        assert_eq!(background(false), (0xF3, 0xF3, 0xF5));
        let html = crate::INDEX_HTML;
        assert!(html.contains("--bg:#1D1D1F"), "Oberfläche: dunkler Hintergrund hat sich geändert");
        assert!(html.contains("--bg:#F3F3F5"), "Oberfläche: heller Hintergrund hat sich geändert");
    }

    #[test]
    fn fenstergroesse_skaliert_mit_dpi() {
        assert_eq!(WINDOW_CLIENT, (820, 600));
        assert_eq!(WINDOW_MIN_CLIENT, (720, 520));
        assert_eq!(scale_px(820, 96), 820);
        assert_eq!(scale_px(820, 144), 1230);
        assert_eq!(scale_px(600, 120), 750);
        assert_eq!(scale_px(721, 120), 901, "rundet wie MulDiv");
        assert_eq!(scale_px(720, 0), 720, "unbekannte DPI gilt als 96");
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
