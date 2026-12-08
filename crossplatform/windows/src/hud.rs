//! Geometrie und Pixel der Anzeige, ohne Win32: Lage der Pille nach `hud-anchor` und das zur Laufzeit gezeichnete
//! Tray-Symbol (dunkle Scheibe mit Zustandspunkt). Beides ist rein und wird überall getestet.

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Rect {
    pub left: i32,
    pub top: i32,
    pub right: i32,
    pub bottom: i32,
}

/// Linke obere Ecke der Pille im Arbeitsbereich (ohne Taskleiste) für einen Wert von `hud-anchor`
pub fn pill_origin(anchor: &str, work: Rect, width: i32, height: i32, margin: i32) -> (i32, i32) {
    let x = if anchor.ends_with("Left") {
        work.left + margin
    } else if anchor.ends_with("Right") {
        work.right - width - margin
    } else {
        work.left + (work.right - work.left - width) / 2
    };
    let y = if anchor.starts_with("bottom") { work.bottom - height - margin } else { work.top + margin };
    (x.max(work.left), y.max(work.top))
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Dot {
    Idle,
    Recording,
    Busy,
}

impl Dot {
    /// Farbe als (r, g, b)
    pub fn rgb(self) -> (u8, u8, u8) {
        match self {
            Dot::Idle => (0xF2, 0xF2, 0xF7),
            Dot::Recording => (0xFF, 0x45, 0x3A),
            Dot::Busy => (0xFF, 0x9F, 0x0A),
        }
    }
}

pub const BACKGROUND: (u8, u8, u8) = (0x1C, 0x1C, 0x1E);

fn coverage(distance: f32, radius: f32) -> f32 {
    (radius - distance + 0.5).clamp(0.0, 1.0)
}

/// Tray-Symbol als BGRA-Pixel mit vormultipliziertem Alpha (Zeilen von oben nach unten)
pub fn icon_pixels(size: usize, dot: Dot) -> Vec<u32> {
    let center = (size as f32 - 1.0) / 2.0;
    let outer = size as f32 / 2.0 - 0.5;
    let inner = outer * 0.45;
    let (dr, dg, db) = dot.rgb();
    let mut out = Vec::with_capacity(size * size);
    for y in 0..size {
        for x in 0..size {
            let d = ((x as f32 - center).powi(2) + (y as f32 - center).powi(2)).sqrt();
            let alpha = coverage(d, outer);
            let mix = coverage(d, inner);
            let channel = |bg: u8, fg: u8| ((bg as f32 * (1.0 - mix) + fg as f32 * mix) * alpha).round() as u32;
            let a = (alpha * 255.0).round() as u32;
            out.push(a << 24 | channel(BACKGROUND.0, dr) << 16 | channel(BACKGROUND.1, dg) << 8 | channel(BACKGROUND.2, db));
        }
    }
    out
}

/// Tastenkombination so, wie sie auf einer deutschen Tastatur steht (für Tooltip und Starthinweis)
pub fn chord_label(tokens: &[String]) -> String {
    let name = |t: &str| -> String {
        match t {
            "rightalt" => "AltGr".into(),
            "leftalt" | "alt" => "Alt".into(),
            "ctrl" | "leftctrl" => "Strg".into(),
            "rightctrl" => "Strg rechts".into(),
            "shift" | "leftshift" => "Umschalt".into(),
            "rightshift" => "Umschalt rechts".into(),
            "super" | "leftsuper" | "rightsuper" => "Windows".into(),
            "space" => "Leertaste".into(),
            "enter" => "Eingabe".into(),
            "esc" => "Esc".into(),
            "capslock" => "Feststelltaste".into(),
            other => other.to_uppercase(),
        }
    };
    tokens.iter().map(|t| name(t)).collect::<Vec<_>>().join(" + ")
}

#[cfg(test)]
mod tests {
    use super::*;

    const WORK: Rect = Rect { left: 0, top: 0, right: 1920, bottom: 1040 };

    #[test]
    fn anchors() {
        assert_eq!(pill_origin("topCenter", WORK, 200, 40, 12), (860, 12));
        assert_eq!(pill_origin("topLeft", WORK, 200, 40, 12), (12, 12));
        assert_eq!(pill_origin("topRight", WORK, 200, 40, 12), (1708, 12));
        assert_eq!(pill_origin("bottomCenter", WORK, 200, 40, 12), (860, 988));
        assert_eq!(pill_origin("bottomRight", WORK, 200, 40, 12), (1708, 988));
        // zweiter Monitor links vom Hauptbildschirm und eine Pille, die breiter ist als der Bildschirm
        let left = Rect { left: -1280, top: 0, right: 0, bottom: 984 };
        assert_eq!(pill_origin("topCenter", left, 200, 40, 12), (-740, 12));
        assert_eq!(pill_origin("topCenter", left, 2000, 40, 12).0, -1280);
    }

    #[test]
    fn icon_has_a_colored_center_and_transparent_corners() {
        for size in [16, 20, 24, 32] {
            let px = icon_pixels(size, Dot::Recording);
            assert_eq!(px.len(), size * size);
            assert_eq!(px[0], 0, "Ecke ist durchsichtig");
            let mid = px[size / 2 * size + size / 2];
            assert_eq!(mid >> 24, 0xFF);
            assert_eq!((mid >> 16) & 0xFF, 0xFF, "Mitte ist rot");
            // vormultipliziert: kein Kanal über Alpha
            assert!(px.iter().all(|p| ((p >> 16) & 0xFF) <= p >> 24 && (p & 0xFF) <= p >> 24));
        }
        assert_ne!(icon_pixels(16, Dot::Idle), icon_pixels(16, Dot::Busy));
    }

    #[test]
    fn chord_labels_read_like_a_german_keyboard() {
        let t = |s: &str| s.split('+').map(String::from).collect::<Vec<_>>();
        assert_eq!(chord_label(&t("rightalt")), "AltGr");
        assert_eq!(chord_label(&t("ctrl+shift+space")), "Strg + Umschalt + Leertaste");
        assert_eq!(chord_label(&t("f9")), "F9");
    }
}
