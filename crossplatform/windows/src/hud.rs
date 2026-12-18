//! Logik der Anzeige ohne Win32 und ohne Pixel: Anker und Wurf der Pille, Pillen-Stile, die perzeptive Pegelkurve der
//! Waveform, die Audio-Wahrheit (`AudioWatchdog`), Zeiten der Zustände und die Tastennamen. Alles ist rein und wird auf
//! jedem System getestet; gezeichnet wird in `hud_render`, angezeigt in `win::ui`. Vorlage ist Tell macOS
//! (`HUD.swift`, `AudioTruth.swift`, `TellMark.swift`, `DESIGN.md`).

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Rect {
    pub left: i32,
    pub top: i32,
    pub right: i32,
    pub bottom: i32,
}

impl Rect {
    pub fn width(&self) -> i32 {
        self.right - self.left
    }
    pub fn height(&self) -> i32 {
        self.bottom - self.top
    }
    pub fn contains(&self, x: i32, y: i32) -> bool {
        x >= self.left && x < self.right && y >= self.top && y < self.bottom
    }
}

// MARK: Signal-Farben (einheitliche Tell-Designsprache)

/// Signal-Vermilion für beschriftete Aktionen mit weißer Schrift (#D63A24, ≥ 4,5:1 Kontrast)
pub const VERMILION_ACTION: (u8, u8, u8) = (0xD6, 0x3A, 0x24);
/// Lebendiges Stimm-Band und Pegel (#FF5232)
pub const VERMILION_LIVE: (u8, u8, u8) = (0xFF, 0x52, 0x32);
/// Ruhiger Zustand vor dem ersten Audiosignal (Taste erkannt, noch keine Welle)
pub const KEY_DETECTED_LABEL: &str = "Taste erkannt";

/// Relative Leuchtdichte nach WCAG 2.x (sRGB)
pub fn relative_luminance(rgb: (u8, u8, u8)) -> f64 {
    let lin = |c: u8| {
        let s = c as f64 / 255.0;
        if s <= 0.04045 { s / 12.92 } else { ((s + 0.055) / 1.055).powf(2.4) }
    };
    0.2126 * lin(rgb.0) + 0.7152 * lin(rgb.1) + 0.0722 * lin(rgb.2)
}

/// Kontrastverhältnis zweier Farben (1 … 21)
pub fn contrast_ratio(a: (u8, u8, u8), b: (u8, u8, u8)) -> f64 {
    let (la, lb) = (relative_luminance(a), relative_luminance(b));
    (la.max(lb) + 0.05) / (la.min(lb) + 0.05)
}

/// Echte Wellenform erst bei hörbarem Signal: im Wartezustand bleibt die Pille ruhig, ohne erfundene Ausschläge.
pub fn visible_waveform(audio: AudioState, levels: &[f32]) -> Vec<f32> {
    if audio == AudioState::Live { levels.to_vec() } else { vec![0.0; levels.len()] }
}

/// Abstand der Pille zum Rand des Arbeitsbereichs (dp), wie `HUDPanelController.margin` auf dem Mac
pub const MARGIN_DP: f32 = 14.0;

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

/// Die sechs Andockpunkte der Pille
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HudAnchor {
    TopLeft,
    TopCenter,
    TopRight,
    BottomLeft,
    BottomCenter,
    BottomRight,
}

impl HudAnchor {
    pub const ALL: [HudAnchor; 6] =
        [HudAnchor::TopLeft, HudAnchor::TopCenter, HudAnchor::TopRight, HudAnchor::BottomLeft, HudAnchor::BottomCenter, HudAnchor::BottomRight];

    pub fn as_str(self) -> &'static str {
        match self {
            HudAnchor::TopLeft => "topLeft",
            HudAnchor::TopCenter => "topCenter",
            HudAnchor::TopRight => "topRight",
            HudAnchor::BottomLeft => "bottomLeft",
            HudAnchor::BottomCenter => "bottomCenter",
            HudAnchor::BottomRight => "bottomRight",
        }
    }

    /// Wert aus der Konfiguration; Unbekanntes wird `topCenter` (Standard auf dem Mac)
    pub fn parse(s: &str) -> HudAnchor {
        let n = s.to_lowercase().replace(['-', '_'], "");
        HudAnchor::ALL.into_iter().find(|a| a.as_str().to_lowercase() == n).unwrap_or(HudAnchor::TopCenter)
    }

    pub fn is_top(self) -> bool {
        matches!(self, HudAnchor::TopLeft | HudAnchor::TopCenter | HudAnchor::TopRight)
    }

    /// Linke obere Ecke der Pille an diesem Anker (Bildschirmkoordinaten, y nach unten)
    pub fn origin(self, work: Rect, width: i32, height: i32, margin: i32) -> (i32, i32) {
        pill_origin(self.as_str(), work, width, height, margin)
    }

    /// Nächster Anker zur Mitte einer Pille mit linker oberer Ecke `(x, y)`
    pub fn nearest(x: f32, y: f32, work: Rect, width: i32, height: i32, margin: i32) -> HudAnchor {
        let (cx, cy) = (x + width as f32 / 2.0, y + height as f32 / 2.0);
        let dist = |a: HudAnchor| {
            let (ox, oy) = a.origin(work, width, height, margin);
            let (ax, ay) = (ox as f32 + width as f32 / 2.0, oy as f32 + height as f32 / 2.0);
            (cx - ax).hypot(cy - ay)
        };
        HudAnchor::ALL.into_iter().min_by(|a, b| dist(*a).total_cmp(&dist(*b))).unwrap_or(HudAnchor::TopCenter)
    }
}

/// Drei Pillen-Varianten wie auf dem Mac (`PillStyle`): eingebaut ist `compact`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PillStyle {
    /// B — Ultra-Compact (Standard): 32 dp, 12 enge Balken, kein Glühen
    Compact,
    /// A — Sculpted Obsidian: 38 dp, 18 Balken, Vermilion-Kernglühen
    Sculpted,
    /// C — Ambient Glow: 40 dp, zusätzlich Vermilion-Unterlicht unter der Kapsel
    Ambient,
}

impl PillStyle {
    pub const ALL: [PillStyle; 3] = [PillStyle::Compact, PillStyle::Sculpted, PillStyle::Ambient];

    pub fn as_str(self) -> &'static str {
        match self {
            PillStyle::Compact => "compact",
            PillStyle::Sculpted => "sculpted",
            PillStyle::Ambient => "ambient",
        }
    }
    pub fn parse(s: &str) -> PillStyle {
        PillStyle::ALL.into_iter().find(|p| p.as_str() == s.trim().to_lowercase()).unwrap_or(PillStyle::Compact)
    }
    pub fn height(self) -> f32 {
        match self {
            PillStyle::Sculpted => 38.0,
            PillStyle::Compact => 32.0,
            PillStyle::Ambient => 40.0,
        }
    }
    pub fn bars(self) -> usize {
        if self == PillStyle::Compact {
            12
        } else {
            BAR_COUNT
        }
    }
    pub fn bar_width(self) -> f32 {
        if self == PillStyle::Compact {
            2.0
        } else {
            2.5
        }
    }
    pub fn bar_spacing(self) -> f32 {
        if self == PillStyle::Compact {
            1.75
        } else {
            2.0
        }
    }
    pub fn bar_max(self) -> f32 {
        match self {
            PillStyle::Sculpted => 20.0,
            PillStyle::Compact => 15.0,
            PillStyle::Ambient => 21.0,
        }
    }
    pub fn padding(self) -> f32 {
        match self {
            PillStyle::Sculpted => 14.0,
            PillStyle::Compact => 11.0,
            PillStyle::Ambient => 15.0,
        }
    }
    /// Abstand zwischen den Elementen der Pille
    pub fn spacing(self) -> f32 {
        if self == PillStyle::Compact {
            8.0
        } else {
            10.0
        }
    }
    /// Schriftgröße der Zeile (pt, `.medium`)
    pub fn font_size(self) -> f32 {
        if self == PillStyle::Compact {
            11.5
        } else {
            12.0
        }
    }
    /// Vermilion-Kernglühen hinter den mittleren Balken (Deckkraft bei voller Stimme)
    pub fn core_glow(self) -> f32 {
        match self {
            PillStyle::Sculpted => 0.30,
            PillStyle::Compact => 0.0,
            PillStyle::Ambient => 0.42,
        }
    }
    /// Unterlicht außerhalb der Kapsel (nur C)
    pub fn underlight(self) -> f32 {
        if self == PillStyle::Ambient {
            0.55
        } else {
            0.0
        }
    }
}

// MARK: Waveform

/// Balken des vollen Pegelverlaufs (die kompakte Pille zeigt die mittleren 12)
pub const BAR_COUNT: usize = 18;

/// Perzeptiver Pegel wie auf dem Mac: `rms → 20·log10 → (dB + 46) / 36 → ^0,82`. −46 dB (Raumrauschen) bleibt 0,
/// −10 dB (nah am Mikro) ist voll. `rms` relativ zum Vollausschlag (0…1).
pub fn level_from_rms(rms: f32) -> f32 {
    if rms.is_nan() || rms <= 0.0 {
        return 0.0;
    }
    let db = 20.0 * rms.log10();
    ((db + 46.0) / 36.0).clamp(0.0, 1.0).powf(0.82)
}

/// RMS und Spitzenwert (Int16-Betrag) eines PCM-Blocks; eine Schleife, keine Allokation
pub fn rms_and_peak(samples: &[i16]) -> (f32, i16) {
    if samples.is_empty() {
        return (0.0, 0);
    }
    let mut sum = 0f64;
    let mut peak = 0i32;
    for &s in samples {
        let v = s as i32;
        sum += (v * v) as f64;
        peak = peak.max(v.abs());
    }
    (((sum / samples.len() as f64).sqrt() / 32768.0) as f32, peak.min(i16::MAX as i32) as i16)
}

/// Symmetrisch, mittengewichtet: neuester Pegel in der Mitte, ältere wandern nach außen.
pub fn mirror(half: &[f32]) -> Vec<f32> {
    let n = half.len();
    (0..2 * n)
        .map(|i| {
            let d = if i < n { n - 1 - i } else { i - n };
            let w = 0.55 + 0.45 * (d as f32 / n as f32 * std::f32::consts::FRAC_PI_2).cos();
            (half[d] * w).clamp(0.0, 1.0)
        })
        .collect()
}

/// Mittlere `n` Balken eines Verlaufs (die Mitte bleibt die neueste)
pub fn center_bars(levels: &[f32], n: usize) -> Vec<f32> {
    if levels.len() <= n {
        return levels.to_vec();
    }
    levels.iter().skip((levels.len() - n) / 2).take(n).copied().collect()
}

/// Sanfte Beispielwelle für die Vorschau (`t` in Sekunden)
pub fn preview_levels(t: f64) -> Vec<f32> {
    let half: Vec<f32> = (0..BAR_COUNT / 2)
        .map(|d| {
            let x = t * 2.1 - d as f64 * 0.42;
            (0.28 + 0.34 * (0.5 + 0.5 * x.sin()) * (0.6 + 0.4 * (x * 0.37 + 1.0).sin())) as f32
        })
        .collect();
    mirror(&half)
}

/// Fester Pegelverlauf für Offscreen-Bilder (wie `HUDRenderer.sampleLevels`)
pub fn sample_levels() -> Vec<f32> {
    let half: Vec<f32> = (0..BAR_COUNT / 2).map(|d| (0.85 - 0.08 * d as f32 + 0.12 * (d as f32 * 1.7).sin()).clamp(0.06, 1.0)).collect();
    mirror(&half)
}

/// Stimmstärke fürs Kernglühen und das Atmen des Apfels: Mittel der mittleren vier Balken
pub fn glow(levels: &[f32]) -> f32 {
    if levels.len() < 4 {
        return 0.0;
    }
    let m = levels.len() / 2;
    levels[m - 2..m + 2].iter().sum::<f32>() / 4.0
}

/// Pegelverlauf der Pille: geglättet (schneller Anstieg 0,55, ruhiges Abklingen 0,18), höchstens 30 Bilder/s
#[derive(Debug, Clone)]
pub struct HudLevels {
    history: Vec<f32>,
    smoothed: f32,
    last_frame: Option<f64>,
}

impl Default for HudLevels {
    fn default() -> Self {
        Self { history: vec![0.0; BAR_COUNT / 2], smoothed: 0.0, last_frame: None }
    }
}

impl HudLevels {
    pub const FRAME: f64 = 1.0 / 30.0;

    /// Pegel eines Audioblocks zur Zeit `now` (s). `true`, wenn ein neues Bild fällig ist.
    pub fn push(&mut self, level: f32, now: f64) -> bool {
        let l = level.clamp(0.0, 1.0);
        self.smoothed += (l - self.smoothed) * if l > self.smoothed { 0.55 } else { 0.18 };
        if self.last_frame.is_some_and(|t| now - t < Self::FRAME - 1e-6) {
            return false;
        }
        self.last_frame = Some(now);
        self.history.insert(0, self.smoothed);
        self.history.pop();
        true
    }

    pub fn smoothed(&self) -> f32 {
        self.smoothed
    }

    /// Alle 18 Balken, gespiegelt
    pub fn levels(&self) -> Vec<f32> {
        mirror(&self.history)
    }
}

// MARK: Audio-Wahrheit

/// Zustand der laufenden Aufnahme aus Sicht des Mikrofons (`AudioWatchdog.State` auf dem Mac)
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AudioState {
    /// Taste gedrückt, noch kein hörbarer Block: Signet in Elfenbein, kein Schuss
    Waiting,
    /// echtes Signal angekommen: Signet lebt (Vermilion)
    Live,
    /// keine Frames (Gerät liefert nichts)
    NoSignal,
    /// Frames kommen, aber nur digitale Stille (≤ −80 dBFS)
    Silent,
}

impl AudioState {
    pub fn is_fault(self) -> bool {
        matches!(self, AudioState::NoSignal | AudioState::Silent)
    }
    /// orange Zeile in der Pille
    pub fn message(self) -> Option<&'static str> {
        match self {
            AudioState::NoSignal => Some("Kein Signal vom Mikrofon"),
            AudioState::Silent => Some("Mikrofon stumm"),
            _ => None,
        }
    }
}

/// Erkennt stille Audio-Fehler: 2 s ohne Frames → „Kein Signal“, 1,2 s nur digitale Stille → „Mikrofon stumm“;
/// erholt sich nach 0,5 s echtem Signal. Raumrauschen (−46 dB) warnt nie.
#[derive(Debug, Clone)]
pub struct AudioWatchdog {
    state: AudioState,
    started: f64,
    last_frame: Option<f64>,
    silent_since: Option<f64>,
    sound_since: Option<f64>,
    saw_fault: bool,
}

impl AudioWatchdog {
    pub const NO_SIGNAL_AFTER: f64 = 2.0;
    pub const SILENT_AFTER: f64 = 1.2;
    pub const RECOVER_AFTER: f64 = 0.5;
    pub const TICK: f64 = 0.25;
    /// −80 dBFS als Int16-Betrag (32768 · 10^(−80/20) ≈ 3,3)
    pub const SILENT_PEAK: i16 = 3;

    pub fn new(start: f64) -> Self {
        Self { state: AudioState::Waiting, started: start, last_frame: None, silent_since: None, sound_since: None, saw_fault: false }
    }

    pub fn state(&self) -> AudioState {
        self.state
    }

    pub fn saw_fault(&self) -> bool {
        self.saw_fault
    }

    /// Ein Audio-Block mit seinem Spitzenwert. `true`, wenn sich der Zustand geändert hat.
    pub fn frame(&mut self, t: f64, peak: i16) -> bool {
        let before = self.state;
        self.last_frame = Some(t);
        if peak.unsigned_abs() <= Self::SILENT_PEAK as u16 {
            self.sound_since = None;
            self.silent_since.get_or_insert(t);
        } else {
            self.silent_since = None;
            let since = *self.sound_since.get_or_insert(t);
            if self.state == AudioState::Waiting || (self.state.is_fault() && t - since >= Self::RECOVER_AFTER) {
                self.state = AudioState::Live;
            }
        }
        self.state != before
    }

    /// Zeit vergeht ohne neuen Block. `true`, wenn sich der Zustand geändert hat.
    pub fn tick(&mut self, t: f64) -> bool {
        let before = self.state;
        let since_frame = t - self.last_frame.unwrap_or(self.started);
        if since_frame >= Self::NO_SIGNAL_AFTER {
            self.state = AudioState::NoSignal;
            self.sound_since = None;
        } else if self.silent_since.is_some_and(|s| t - s >= Self::SILENT_AFTER) {
            self.state = AudioState::Silent;
        }
        if self.state.is_fault() {
            self.saw_fault = true;
        }
        self.state != before
    }
}

// MARK: Wurf + Andocken

/// Wurf beim Loslassen: Geschwindigkeit der letzten 80 ms, 0,08 s nach vorn projiziert, gedeckelt auf 4000 dp/s.
pub struct HudFlick;

impl HudFlick {
    pub const WINDOW: f64 = 0.08;
    pub const LOOKAHEAD: f64 = 0.08;
    pub const MAX_SPEED: f32 = 4000.0;
    /// Ruht die Maus länger vor dem Loslassen, gibt es keinen Wurf
    pub const REST: f64 = 0.06;

    /// `samples`: (Zeit s, x, y) in dp, aufsteigend. Ergebnis in dp/s.
    pub fn velocity(samples: &[(f64, f32, f32)], released_at: f64) -> (f32, f32) {
        let Some(&(lt, lx, ly)) = samples.last() else { return (0.0, 0.0) };
        if released_at - lt > Self::REST {
            return (0.0, 0.0);
        }
        let Some(&(ft, fx, fy)) = samples.iter().find(|s| lt - s.0 <= Self::WINDOW) else { return (0.0, 0.0) };
        let dt = (lt - ft) as f32;
        if dt < 0.012 {
            return (0.0, 0.0);
        }
        let (mut vx, mut vy) = ((lx - fx) / dt, (ly - fy) / dt);
        let m = vx.hypot(vy);
        if m > Self::MAX_SPEED {
            vx *= Self::MAX_SPEED / m;
            vy *= Self::MAX_SPEED / m;
        }
        (vx, vy)
    }

    pub fn project(x: f32, y: f32, v: (f32, f32)) -> (f32, f32) {
        (x + v.0 * Self::LOOKAHEAD as f32, y + v.1 * Self::LOOKAHEAD as f32)
    }
}

/// Gleitdauer zum Anker: 0,18 s, wächst mit dem Weg (dp), höchstens 0,28 s
pub fn dock_duration(distance_dp: f32) -> f64 {
    (0.18 + distance_dp as f64 / 9000.0).min(0.28)
}

/// Kubische Bézier-Kurve (x1, y1, x2, y2) wie `CAMediaTimingFunction`: Fortschritt für Zeitanteil `t`
pub fn cubic_bezier(x1: f64, y1: f64, x2: f64, y2: f64, t: f64) -> f64 {
    let t = t.clamp(0.0, 1.0);
    let bez = |a: f64, b: f64, s: f64| 3.0 * a * s * (1.0 - s).powi(2) + 3.0 * b * s * s * (1.0 - s) + s.powi(3);
    // x(s) = t nach s auflösen (Bisektion, monoton für 0 ≤ x1, x2 ≤ 1)
    let (mut lo, mut hi) = (0.0, 1.0);
    for _ in 0..40 {
        let mid = (lo + hi) / 2.0;
        if bez(x1, x2, mid) < t {
            lo = mid;
        } else {
            hi = mid;
        }
    }
    bez(y1, y2, (lo + hi) / 2.0)
}

/// Andock-Kurve `(0.2, 0.9, 0.25, 1)`: bremst weich ohne Überschwingen
pub fn dock_ease(t: f64) -> f64 {
    cubic_bezier(0.2, 0.9, 0.25, 1.0, t)
}

pub fn ease_out_cubic(t: f64) -> f64 {
    1.0 - (1.0 - t.clamp(0.0, 1.0)).powi(3)
}

// MARK: Zeiten der Zustände

/// Verarbeitung erscheint erst nach 250 ms (`PillPhaseGate`); schnellere Diktate springen direkt auf den Treffer
pub const PROCESSING_GATE: f64 = 0.25;
/// Das Wort „Wandle um …“ folgt erst 0,75 s nach dem Erscheinen der Verarbeitung (also nach 1 s)
pub const PROCESSING_LABEL_DELAY: f64 = 0.75;
/// Treffer-Animation (Pfeil trifft nach 0,24 s, Apfel federt) und danach Haltezeit von „Eingefügt“
pub const HIT_HOLD: f64 = 0.35;
/// Auftauchen (Feder 0,24 s) und Verschwinden (easeOut 0,16 s); reduzierte Bewegung: nur Überblendung 0,12 s
pub const POP_IN: f64 = 0.24;
pub const POP_OUT: f64 = 0.16;
pub const REDUCED_FADE: f64 = 0.12;
/// Versatz beim Auftauchen aus der Ankerkante (dp)
pub const POP_OFFSET_DP: f32 = 8.0;

/// Timer der Aufnahme: erst ab 5 s sichtbar
pub fn timer_text(elapsed: f64) -> Option<String> {
    if elapsed < 5.0 {
        return None;
    }
    let s = elapsed as u64;
    Some(format!("{}:{:02}", s / 60, s % 60))
}

/// Tray-Zustand
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TrayState {
    Idle,
    Recording,
    Busy,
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
            "mouse3" => "Mittlere Maustaste".into(),
            "mouse4" => "Maustaste 4 (Zurück)".into(),
            "mouse5" => "Maustaste 5 (Vor)".into(),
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
    fn anchor_names_round_trip_and_nearest_snaps_to_six_points() {
        for a in HudAnchor::ALL {
            assert_eq!(HudAnchor::parse(a.as_str()), a);
        }
        assert_eq!(HudAnchor::parse("bottom-right"), HudAnchor::BottomRight);
        assert_eq!(HudAnchor::parse("quatsch"), HudAnchor::TopCenter);
        // Pille unten rechts abgelegt
        assert_eq!(HudAnchor::nearest(1600.0, 900.0, WORK, 200, 40, 14), HudAnchor::BottomRight);
        assert_eq!(HudAnchor::nearest(900.0, 30.0, WORK, 200, 40, 14), HudAnchor::TopCenter);
        assert_eq!(HudAnchor::nearest(10.0, 600.0, WORK, 200, 40, 14), HudAnchor::BottomLeft);
        // Wurf: von der Mitte oben kräftig nach links unten geworfen
        let v = HudFlick::velocity(&[(0.0, 600.0, 300.0), (0.04, 500.0, 380.0), (0.08, 400.0, 460.0)], 0.09);
        let (x, y) = HudFlick::project(400.0, 460.0, v);
        assert!(x < 400.0 && y > 460.0);
        assert_eq!(HudAnchor::nearest(400.0, 460.0, WORK, 200, 40, 14), HudAnchor::TopLeft, "ohne Wurf bliebe sie oben");
        assert_eq!(HudAnchor::nearest(x, y, WORK, 200, 40, 14), HudAnchor::BottomLeft);
    }

    #[test]
    fn flick_uses_the_last_80_ms_caps_speed_and_ignores_a_resting_mouse() {
        let s = [(0.0, 0.0, 0.0), (0.5, 0.0, 0.0), (0.54, 20.0, 0.0), (0.58, 40.0, 0.0)];
        let (vx, vy) = HudFlick::velocity(&s, 0.59);
        assert!((vx - 500.0).abs() < 1.0 && vy.abs() < 1e-3, "{vx}");
        // Maus ruht > 60 ms vor dem Loslassen: kein Wurf
        assert_eq!(HudFlick::velocity(&s, 0.70), (0.0, 0.0));
        // gedeckelt auf 4000 dp/s
        let fast = [(0.0, 0.0, 0.0), (0.02, 400.0, 300.0)];
        let (vx, vy) = HudFlick::velocity(&fast, 0.02);
        assert!((vx.hypot(vy) - 4000.0).abs() < 0.5);
        assert_eq!(HudFlick::project(10.0, 10.0, (1000.0, -500.0)), (90.0, -30.0));
        assert_eq!(HudFlick::velocity(&[], 1.0), (0.0, 0.0));
    }

    #[test]
    fn dock_glide_is_short_and_eases_without_overshoot() {
        assert!((dock_duration(0.0) - 0.18).abs() < 1e-9);
        assert!((dock_duration(5000.0) - 0.28).abs() < 1e-9);
        let mut last = 0.0;
        for i in 0..=100 {
            let v = dock_ease(i as f64 / 100.0);
            assert!(v >= last - 1e-9 && v <= 1.0 + 1e-9, "monoton, kein Überschwingen");
            last = v;
        }
        assert!(dock_ease(0.0).abs() < 1e-6 && (dock_ease(1.0) - 1.0).abs() < 1e-6);
        assert!(dock_ease(0.3) > 0.6, "schneller Start, weiches Bremsen");
    }

    #[test]
    fn perceptual_db_curve_matches_the_mac() {
        assert_eq!(level_from_rms(0.0), 0.0);
        // −46 dB Raumrauschen bleibt 0, −10 dB ist voll
        assert!(level_from_rms(10f32.powf(-46.0 / 20.0)) < 1e-4);
        assert!((level_from_rms(10f32.powf(-10.0 / 20.0)) - 1.0).abs() < 1e-4);
        // zurückgelehnt (−34 … −24 dB) gibt etwa 40–67 %
        let back = level_from_rms(10f32.powf(-34.0 / 20.0));
        let near = level_from_rms(10f32.powf(-24.0 / 20.0));
        assert!((0.38..0.45).contains(&back), "{back}");
        assert!((0.62..0.70).contains(&near), "{near}");
        let (rms, peak) = rms_and_peak(&[0, 16384, -16384, 0]);
        assert!((rms - 0.3535).abs() < 1e-3);
        assert_eq!(peak, 16384);
        assert_eq!(rms_and_peak(&[i16::MIN]).1, i16::MAX);
    }

    #[test]
    fn levels_smooth_fast_up_slow_down_at_30_fps_and_mirror_to_the_center() {
        let mut m = HudLevels::default();
        assert!(m.push(1.0, 0.0));
        assert!((m.smoothed() - 0.55).abs() < 1e-6);
        assert!(!m.push(1.0, 0.01), "höchstens 30 Bilder/s");
        assert!(m.push(0.0, 0.04));
        let s = m.smoothed();
        m.push(0.0, 0.08);
        assert!((m.smoothed() - s * 0.82).abs() < 1e-6, "Abklingen 0,18");
        let l = m.levels();
        assert_eq!(l.len(), BAR_COUNT);
        // Spiegelbild und neueste Werte in der Mitte
        for i in 0..BAR_COUNT {
            assert!((l[i] - l[BAR_COUNT - 1 - i]).abs() < 1e-6);
        }
        let half = [1.0f32; 9];
        let mirrored = mirror(&half);
        assert!((mirrored[8] - 1.0).abs() < 1e-6 && mirrored[0] < mirrored[8], "mittengewichtet");
        assert_eq!(center_bars(&mirrored, 12).len(), 12);
        assert_eq!(center_bars(&mirrored, 12)[5], mirrored[8]);
        assert!(glow(&sample_levels()) > 0.6);
        assert!(preview_levels(1.3).iter().all(|l| (0.0..=1.0).contains(l)));
    }

    #[test]
    fn watchdog_warns_on_missing_frames_and_digital_silence_but_never_on_room_noise() {
        let mut w = AudioWatchdog::new(0.0);
        assert_eq!(w.state(), AudioState::Waiting);
        assert!(!w.tick(1.9));
        assert!(w.tick(2.0));
        assert_eq!(w.state(), AudioState::NoSignal);
        assert_eq!(w.state().message(), Some("Kein Signal vom Mikrofon"));
        // Signal kommt zurück: erst nach 0,5 s echtem Signal wieder live
        assert!(!w.frame(2.1, 4000));
        assert!(!w.frame(2.4, 4000));
        assert!(w.frame(2.6, 4000));
        assert_eq!(w.state(), AudioState::Live);
        assert!(w.saw_fault());

        // Raumrauschen (−46 dB ≈ Spitzen um 165) warnt nie
        let mut room = AudioWatchdog::new(0.0);
        for i in 0..100 {
            let t = i as f64 * 0.05;
            room.frame(t, 165);
            room.tick(t);
        }
        assert_eq!(room.state(), AudioState::Live);

        // digitale Stille: nach 1,2 s „Mikrofon stumm“
        let mut mute = AudioWatchdog::new(0.0);
        for i in 0..=30 {
            let t = i as f64 * 0.05;
            mute.frame(t, 0);
            mute.tick(t);
        }
        assert_eq!(mute.state(), AudioState::Silent);
        assert_eq!(mute.state().message(), Some("Mikrofon stumm"));
    }

    #[test]
    fn timer_shows_only_from_five_seconds() {
        assert_eq!(timer_text(4.99), None);
        assert_eq!(timer_text(5.0).as_deref(), Some("0:05"));
        assert_eq!(timer_text(74.5).as_deref(), Some("1:14"));
    }

    #[test]
    fn styles_match_the_mac_metrics() {
        assert_eq!(PillStyle::parse("sculpted"), PillStyle::Sculpted);
        assert_eq!(PillStyle::parse("?"), PillStyle::Compact);
        assert_eq!((PillStyle::Compact.height(), PillStyle::Compact.bars()), (32.0, 12));
        assert_eq!((PillStyle::Sculpted.height(), PillStyle::Sculpted.bars(), PillStyle::Sculpted.bar_max()), (38.0, 18, 20.0));
        assert_eq!(PillStyle::Ambient.height(), 40.0);
        assert!(PillStyle::Ambient.underlight() > 0.0 && PillStyle::Compact.core_glow() == 0.0);
    }

    #[test]
    fn vermilion_tokens_keep_contrast_and_waveform_waits_for_signal() {
        assert!(contrast_ratio(VERMILION_ACTION, (255, 255, 255)) >= 4.5);
        assert_eq!(VERMILION_LIVE, (0xFF, 0x52, 0x32));
        assert_eq!(KEY_DETECTED_LABEL, "Taste erkannt");
        let live = [0.0, 0.4, 0.9, 0.2];
        assert_eq!(visible_waveform(AudioState::Waiting, &live), vec![0.0; 4]);
        assert_eq!(visible_waveform(AudioState::Silent, &live), vec![0.0; 4]);
        assert_eq!(visible_waveform(AudioState::Live, &live), live.to_vec());
    }

    #[test]
    fn chord_labels_read_like_a_german_keyboard() {
        let t = |s: &str| s.split('+').map(String::from).collect::<Vec<_>>();
        assert_eq!(chord_label(&t("rightalt")), "AltGr");
        assert_eq!(chord_label(&t("ctrl+shift+space")), "Strg + Umschalt + Leertaste");
        assert_eq!(chord_label(&t("f9")), "F9");
        assert_eq!(chord_label(&t("ctrl+mouse4")), "Strg + Maustaste 4 (Zurück)");
    }
}
