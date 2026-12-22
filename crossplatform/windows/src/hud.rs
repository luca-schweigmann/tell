//! Logik der Anzeige ohne Win32 und ohne Pixel: Anker und Wurf der Pille, Pillen-Stile, die perzeptive Pegelkurve der
//! Waveform, die Audio-Wahrheit (`AudioWatchdog`), Zeiten der Zustände, die Zustandsmaschine der Pille
//! (`PillModel`, `PillPresence`) und die Tastennamen. Alles ist rein (bis auf die kleine Datei mit dem gemerkten Bildschirm)
//! und wird auf jedem System getestet; gezeichnet wird in `hud_render`, angezeigt in `win::ui`. Vorlage ist Tell macOS
//! (`HUD.swift`, `AudioTruth.swift`, `TellMark.swift`, `DESIGN.md`).

use crate::hud_render::PillContent;
use std::sync::{Arc, Mutex};
pub use tell_desktop::shell::{PillAction, Rect};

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

/// Zieh-Schwelle in px: 4 dp, mindestens die Systemschwelle (`SM_CXDRAG`). Darunter ist Mauszittern ein Klick.
pub fn drag_threshold(scale: f32, system_px: i32) -> f32 {
    (4.0 * scale).max(system_px as f32)
}

/// Wie ein Druck auf die Pille endet
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DragOutcome {
    /// Über die Schwelle gezogen: andocken und Anker speichern
    Dock,
    /// Losgelassen ohne Ziehen: wegklicken, was die Pille zeigt
    Click,
    /// Maus verloren ohne Loslassen und ohne Ziehen (Alt+Tab, UAC): still verwerfen
    Discard,
}

/// Ein Druck auf die Pille, vom `WM_LBUTTONDOWN` bis zum Ende. Koordinaten in Bildschirm-px.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct DragGesture {
    origin: (i32, i32),
    threshold: f32,
    moved: bool,
}

impl DragGesture {
    pub fn new(origin: (i32, i32), threshold: f32) -> Self {
        Self { origin, threshold, moved: false }
    }

    /// Maus bei `(x, y)`. `true`, sobald (und solange) die Geste als Ziehen gilt; einmal über der Schwelle bleibt es Ziehen.
    pub fn track(&mut self, x: i32, y: i32) -> bool {
        if !self.moved {
            let d = ((x - self.origin.0) as f32).hypot((y - self.origin.1) as f32);
            self.moved = d >= self.threshold;
        }
        self.moved
    }

    pub fn moved(&self) -> bool {
        self.moved
    }

    /// `released`: die Taste wurde losgelassen (`WM_LBUTTONUP` oder physisch oben). `false` bei `WM_CAPTURECHANGED`.
    pub fn finish(&self, released: bool) -> DragOutcome {
        if self.moved {
            DragOutcome::Dock
        } else if released {
            DragOutcome::Click
        } else {
            DragOutcome::Discard
        }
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

// MARK: Tray-Menü
//
// Aufbau wie das Statusmenü von Tell macOS (`AppController.populateStatusMenu`): graue Statuszeile, Mikrofon ▸, Letztes Diktat
// einfügen, nicht eingefügte Diktate, Video aufnehmen, Trenner, Tell öffnen …, Einstellungen …, Updates, Beenden. Rein, damit Aufbau und
// Zuordnung der Befehle überall getestet werden; `win::ui` zeichnet es mit `AppendMenuW`.

/// Handlungen des bisherigen Tray-Menüs (Werte sind die Befehls-IDs; bleiben für bestehende Aufrufer stabil)
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MenuAction {
    CopyLast = 1,
    OpenHistory = 2,
    CatchUp = 3,
    CheckUpdates = 4,
    Quit = 5,
    OpenApp = 6,
}

impl MenuAction {
    pub const ALL: [MenuAction; 6] =
        [MenuAction::CopyLast, MenuAction::OpenHistory, MenuAction::CatchUp, MenuAction::CheckUpdates, MenuAction::Quit, MenuAction::OpenApp];
}

/// Was ein Punkt im Tray-Menü auslöst
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TrayEvent {
    Menu(MenuAction),
    /// Letztes Diktat noch einmal einfügen (Strg+Alt+V)
    PasteLast,
    /// Einstellungen öffnen (Strg+,)
    OpenSettings,
    /// Mikrofon gewählt: Kennung aus [`TrayMenu::mics`], leer = automatisch
    PickMic(String),
    /// Videoaufnahme starten oder stoppen (wie die Video-Taste und `tell://video`)
    RecordVideo,
}

impl TrayEvent {
    /// Für Aufrufer ohne eigenen Tray-Handler: die nächstliegende bisherige Handlung (Mikrofonwahl gibt es dort nicht)
    pub fn legacy(&self) -> Option<MenuAction> {
        match self {
            TrayEvent::Menu(a) => Some(*a),
            TrayEvent::PasteLast => Some(MenuAction::CopyLast),
            TrayEvent::OpenSettings => Some(MenuAction::OpenApp),
            TrayEvent::PickMic(_) | TrayEvent::RecordVideo => None,
        }
    }
}

/// Was nur der Aufrufer weiß (Statuszeile, Mikrofone); alles leer ergibt das Menü aus dem Zustand der Pille
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct TrayMenu {
    /// graue Statuszeile, etwa `Bereit · Studio Display`; leer: aus dem Tray-Zustand
    pub status: String,
    /// Mikrofone als (Kennung, Name); leer: kein Untermenü
    pub mics: Vec<(String, String)>,
    /// gewählte Kennung, leer = automatisch
    pub mic: String,
}

/// Ein Eintrag des Tray-Menüs
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TrayItem {
    /// grau, nicht wählbar
    Status(String),
    Entry { id: usize, label: String, checked: bool },
    Submenu { label: String, items: Vec<TrayItem> },
    Separator,
}

const TRAY_PASTE_LAST: usize = 7;
const TRAY_OPEN_SETTINGS: usize = 8;
const TRAY_RECORD_VIDEO: usize = 9;
/// Mikrofone: `TRAY_MIC` = automatisch, danach je eins
const TRAY_MIC: usize = 100;

/// Einträge des Tray-Menüs. `full`: es gibt einen Tray-Handler, der Einfügen und Mikrofonwahl kann; sonst bleibt es beim
/// Kopieren des letzten Diktats.
/// Wörtlicher Menütext für Win32: `&` würde sonst den nächsten Buchstaben zur Zugriffstaste machen
pub fn menu_text(text: &str) -> String {
    text.replace('&', "&&")
}

pub fn tray_menu(state: TrayState, pending: usize, info: &TrayMenu, full: bool) -> Vec<TrayItem> {
    let entry = |id: usize, label: &str| TrayItem::Entry { id, label: label.to_string(), checked: false };
    let status = if !info.status.is_empty() {
        info.status.clone()
    } else {
        match state {
            TrayState::Idle => "Bereit",
            TrayState::Recording => "Nimmt auf …",
            TrayState::Busy => "Wandle um …",
        }
        .to_string()
    };
    let mut items = vec![TrayItem::Status(status)];
    if full && !info.mics.is_empty() {
        let mut mics = vec![TrayItem::Entry { id: TRAY_MIC, label: "Automatisch".into(), checked: info.mic.is_empty() }, TrayItem::Separator];
        for (i, (id, name)) in info.mics.iter().enumerate() {
            mics.push(TrayItem::Entry { id: TRAY_MIC + 1 + i, label: name.clone(), checked: *id == info.mic });
        }
        items.push(TrayItem::Submenu { label: "Mikrofon".into(), items: mics });
    }
    items.push(if full { entry(TRAY_PASTE_LAST, "Letztes Diktat einfügen\tStrg+Alt+V") } else { entry(MenuAction::CopyLast as usize, "Letztes Diktat kopieren") });
    if pending > 0 {
        items.push(entry(MenuAction::CatchUp as usize, &format!("Nicht eingefügte Diktate nachholen ({pending})")));
    }
    if full {
        items.push(entry(TRAY_RECORD_VIDEO, "Video aufnehmen"));
    }
    items.push(TrayItem::Separator);
    items.push(entry(MenuAction::OpenApp as usize, "Tell öffnen …"));
    items.push(entry(TRAY_OPEN_SETTINGS, "Einstellungen …\tStrg+,"));
    items.push(entry(MenuAction::CheckUpdates as usize, "Nach Updates suchen …"));
    items.push(entry(MenuAction::Quit as usize, "Tell beenden"));
    items
}

/// Befehls-ID aus `TrackPopupMenu` → Ereignis (0 = nichts gewählt)
pub fn tray_event(id: usize, info: &TrayMenu) -> Option<TrayEvent> {
    match id {
        TRAY_PASTE_LAST => Some(TrayEvent::PasteLast),
        TRAY_OPEN_SETTINGS => Some(TrayEvent::OpenSettings),
        TRAY_RECORD_VIDEO => Some(TrayEvent::RecordVideo),
        TRAY_MIC => Some(TrayEvent::PickMic(String::new())),
        n if n > TRAY_MIC => info.mics.get(n - TRAY_MIC - 1).map(|(id, _)| TrayEvent::PickMic(id.clone())),
        n => MenuAction::ALL.into_iter().find(|a| *a as usize == n).map(TrayEvent::Menu),
    }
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

// MARK: Zustandsmaschine der Pille
//
// Was die Pille zeigt (`PillModel`, von jedem Thread geändert) und ob sie auf dem Bildschirm steht (`PillPresence`, nur im
// UI-Thread), ohne Win32 und mit Zeit in Sekunden. `win::ui` ruft genau diese Übergänge auf; `tests/pill_stuck_mbt.rs`
// prüft sie mit Zufallsfolgen gegen die Zusage: ohne Aufnahme und ohne gehaltene Maustaste ist die Pille spätestens nach
// `PILL_HIDE_DEADLINE` verschwunden und ihr Takt steht.

/// Ruhige Bestätigung oder Hinweis mit Handlungsbedarf (Warndreieck)
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NoticeKind {
    Info,
    Warning,
}

/// Ablage für einen Handler des UI-Threads. Der Handler darf Fenster öffnen, und dabei pumpt Win32 neue Nachrichten
/// (WebView2: `wait_for_async_operation`), die denselben Handler wieder aufrufen. Darum läuft er nie unter der Sperre.
pub struct HandlerSlot<F: ?Sized>(Mutex<Option<Arc<F>>>);

impl<F: ?Sized> HandlerSlot<F> {
    pub const fn new() -> Self {
        Self(Mutex::new(None))
    }

    pub fn set(&self, handler: Arc<F>) {
        *self.0.lock().unwrap_or_else(|e| e.into_inner()) = Some(handler);
    }

    pub fn is_set(&self) -> bool {
        self.0.lock().unwrap_or_else(|e| e.into_inner()).is_some()
    }

    /// Ruft `run` mit dem Handler auf; die Sperre ist dann schon frei. `false` ohne Handler.
    pub fn call(&self, run: impl FnOnce(&F)) -> bool {
        let handler = self.0.lock().unwrap_or_else(|e| e.into_inner()).clone();
        handler.map(|h| run(&h)).is_some()
    }
}

impl<F: ?Sized> Default for HandlerSlot<F> {
    fn default() -> Self {
        Self::new()
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct Notice {
    pub text: String,
    pub kind: NoticeKind,
    pub until: f64,
    pub action: Option<PillAction>,
}

/// Hinweise stehen 3 bis 8 s, je nach Länge
pub const NOTICE_MIN: f64 = 3.0;
pub const NOTICE_MAX: f64 = 8.0;
/// Ein Hinweis läuft nicht ab, solange die Maus über der Pille steht; danach steht er noch so lange (Tell macOS: 0,9 s)
pub const HOVER_GRACE: f64 = 0.9;
/// Vorschau aus den Einstellungen
pub const PREVIEW_SECONDS: f64 = 6.0;
/// Längste Zeit mit „Wandle um …“ in der Pille. Liegt über der Geduld der Erkennung (`session::PATIENCE`, 120 s), damit ein
/// normaler langer Lauf sichtbar bleibt. Danach übernimmt das Tray-Symbol; die Erkennung selbst läuft unverändert weiter.
pub const PROCESSING_PILL_MAX: f64 = 150.0;
pub const PROCESSING_MOVED_ON: &str = "Tell wandelt im Hintergrund weiter. Der Text kommt, sobald er fertig ist.";
/// Bild-Takt der Pille
pub const PILL_FRAME: f64 = 1.0 / 30.0;
/// Spätestens so lange nach dem letzten Ereignis ist die Pille ohne Aufnahme und ohne gehaltene Maustaste verschwunden und
/// ihr Takt aus, auch wenn eine Verarbeitung hängt: Verarbeitung bis zur Grenze, dann der Hinweis, dann das Ausblenden.
pub const PILL_HIDE_DEADLINE: f64 = PROCESSING_PILL_MAX + NOTICE_MAX + POP_OUT + 4.0 * PILL_FRAME;

pub fn notice_seconds(text: &str) -> f64 {
    (2.5 + text.chars().count() as f64 * 0.05).clamp(NOTICE_MIN, NOTICE_MAX)
}

/// Inhalt der Pille. Zeiten sind Sekunden auf einer gemeinsamen monotonen Uhr.
#[derive(Debug, Clone, Default)]
pub struct PillModel {
    recording: bool,
    cancel_until: Option<f64>,
    /// laufende Live-Zustellungen (je ein `BusyGuard`)
    busy: usize,
    /// laufende stille Nachhol-Läufe (je ein Recovery-Guard; nur das Tray zeigt sie)
    recovering: usize,
    notice: Option<Notice>,
    rec_start: Option<f64>,
    levels: HudLevels,
    watchdog: Option<AudioWatchdog>,
    live_since: Option<f64>,
    busy_since: Option<f64>,
    /// Verarbeitung aus der Pille genommen (Klick oder `PROCESSING_PILL_MAX`), bis der letzte Guard fällt
    busy_hidden: bool,
    /// Treffer (`Eingefügt`/`Gesendet`) seit
    hit: Option<(String, f64)>,
    preview_until: Option<f64>,
    /// Maus über der Kapsel (hält den Hinweis an)
    hovered: bool,
    /// Freihändig eingerastete Aufnahme (Schloss am Signet)
    latched: bool,
}

impl PillModel {
    pub fn recording(&self) -> bool {
        self.recording
    }

    /// Läuft eine Zustellung oder ein Nachhol-Lauf? (Tray und `/api/status`)
    pub fn is_busy(&self) -> bool {
        self.busy > 0 || self.recovering > 0
    }

    pub fn busy_count(&self) -> usize {
        self.busy
    }

    pub fn recovering_count(&self) -> usize {
        self.recovering
    }

    pub fn notice(&self) -> Option<&Notice> {
        self.notice.as_ref()
    }

    pub fn levels(&self) -> Vec<f32> {
        self.levels.levels()
    }

    pub fn tray_state(&self) -> TrayState {
        if self.recording {
            TrayState::Recording
        } else if self.is_busy() {
            TrayState::Busy
        } else {
            TrayState::Idle
        }
    }

    pub fn set_recording(&mut self, on: bool, now: f64) {
        if on && !self.recording {
            self.rec_start = Some(now);
            self.levels = HudLevels::default();
            self.watchdog = Some(AudioWatchdog::new(now));
            self.live_since = None;
            self.hit = None;
            self.notice = None;
        }
        if on != self.recording {
            self.latched = false;
        }
        if !on {
            self.rec_start = None;
            self.watchdog = None;
            self.live_since = None;
        }
        self.cancel_until = None;
        self.recording = on;
    }

    /// Aufnahme rastet freihändig ein (Schloss) oder wieder aus; ohne laufende Aufnahme gibt es nichts einzurasten
    pub fn set_latched(&mut self, on: bool) {
        self.latched = on && self.recording;
    }

    /// Maus über der Kapsel oder nicht mehr. Solange sie dort steht, läuft der Hinweis nicht ab; beim Verlassen steht er noch
    /// mindestens `HOVER_GRACE`.
    pub fn set_hover(&mut self, on: bool, now: f64) {
        if self.hovered && !on {
            if let Some(n) = self.notice.as_mut() {
                n.until = n.until.max(now + HOVER_GRACE);
            }
        }
        self.hovered = on;
    }

    /// Esc-Bestätigung: „Nochmal Esc zum Verwerfen“ für `left` Sekunden, nur während einer Aufnahme
    pub fn arm_cancel(&mut self, left: f64, now: f64) {
        if self.recording {
            self.cancel_until = Some(now + left);
        }
    }

    /// Pegel eines Audioblocks (RMS 0…1, Spitzenwert als Int16-Betrag)
    pub fn push_audio(&mut self, rms: f32, peak: i16, now: f64) {
        if !self.recording {
            return;
        }
        self.levels.push(level_from_rms(rms), now);
        if let Some(w) = self.watchdog.as_mut() {
            w.frame(now, peak);
            if w.state() == AudioState::Live && self.live_since.is_none() {
                self.live_since = Some(now);
            }
        }
    }

    pub fn busy_begin(&mut self, now: f64) {
        if self.busy == 0 {
            self.busy_since = Some(now);
            self.busy_hidden = false;
        }
        self.busy += 1;
    }

    pub fn busy_end(&mut self) {
        self.busy = self.busy.saturating_sub(1);
        if self.busy == 0 {
            self.busy_since = None;
            self.busy_hidden = false;
        }
    }

    pub fn recover_begin(&mut self) {
        self.recovering += 1;
    }

    pub fn recover_end(&mut self) {
        self.recovering = self.recovering.saturating_sub(1);
    }

    /// Treffer: der Pfeil fliegt in den Apfel, daneben `label`
    pub fn delivered(&mut self, label: &str, now: f64) {
        self.hit = Some((label.to_string(), now));
        self.notice = None;
    }

    pub fn notify(&mut self, text: &str, kind: NoticeKind, now: f64) {
        self.notice = Some(Notice { text: text.to_string(), kind, until: now + notice_seconds(text), action: None });
    }

    /// Hinweis mit Handlung, sichtbar für `ttl` Sekunden, höchstens `NOTICE_MAX` (unendlich oder NaN: gar nicht). Wie
    /// [`notify`](Self::notify) verdrängt er den vorigen Hinweis.
    pub fn notify_action(&mut self, text: &str, kind: NoticeKind, action: PillAction, ttl: f64, now: f64) {
        let ttl = if ttl.is_finite() { ttl.clamp(0.0, NOTICE_MAX) } else { 0.0 };
        self.notice = Some(Notice { text: text.to_string(), kind, until: now + ttl, action: Some(action) });
    }

    /// Handlung des Hinweises, den die Pille zur Zeit `now` zeigt (Aufnahme und Treffer verdecken ihn)
    pub fn action(&self, now: f64) -> Option<&PillAction> {
        if self.recording || self.hit.is_some() {
            return None;
        }
        self.notice.as_ref().filter(|n| self.hovered || now < n.until).and_then(|n| n.action.as_ref())
    }

    /// Klick auf den Knopf des Hinweises: liefert die Handlung, die gerade zu sehen ist, und schließt den Hinweis
    pub fn take_action(&mut self, now: f64) -> Option<PillAction> {
        let action = self.action(now).cloned()?;
        self.notice = None;
        Some(action)
    }

    /// Loslassen nach einem Druck auf den Knopf der Handlung `pressed`: löst nur aus, wenn die Pille noch genau diese
    /// Handlung zeigt. Hat inzwischen ein anderer Hinweis den gedrückten verdrängt, passiert nichts.
    pub fn take_pressed_action(&mut self, pressed: &str, now: f64) -> Option<PillAction> {
        if self.action(now).map(|a| a.id.as_str()) != Some(pressed) {
            return None;
        }
        self.take_action(now)
    }

    pub fn preview(&mut self, now: f64) {
        self.preview_until = Some(now + PREVIEW_SECONDS);
    }

    /// Klick auf die Pille ohne Ziehen: Hinweis, Treffer, Vorschau und Verarbeitung verschwinden sofort. Eine Aufnahme bleibt
    /// (dafür gibt es das `×`). `true`, wenn etwas weggeklickt wurde.
    pub fn dismiss(&mut self) -> bool {
        if self.recording {
            return false;
        }
        let shown = self.hit.is_some() || self.notice.is_some() || self.preview_until.is_some() || (self.busy_since.is_some() && !self.busy_hidden);
        self.hit = None;
        self.notice = None;
        self.preview_until = None;
        if self.busy_since.is_some() {
            self.busy_hidden = true;
        }
        shown
    }

    /// Muss der Takt laufen, obwohl die Pille gerade nichts zeigt? Nur, wenn eine Verarbeitung gleich sichtbar wird.
    pub fn needs_clock(&self) -> bool {
        self.busy_since.is_some() && !self.busy_hidden
    }

    /// Inhalt zur Zeit `now` (None = Pille ausblenden). Räumt Abgelaufenes weg.
    pub fn desired(&mut self, now: f64) -> Option<PillContent> {
        if let Some(w) = self.watchdog.as_mut() {
            w.tick(now);
        }
        if let Some(since) = self.busy_since.filter(|_| !self.busy_hidden && !self.recording) {
            if now - since >= PROCESSING_PILL_MAX {
                self.busy_hidden = true;
                // Ein stehender Hinweis (etwa „Passwortfeld: nicht gespeichert“) oder Treffer hat Vorrang
                if self.notice.is_none() && self.hit.is_none() {
                    self.notify(PROCESSING_MOVED_ON, NoticeKind::Info, now);
                }
            }
        }
        if !self.hovered && self.notice.as_ref().is_some_and(|n| now >= n.until) {
            self.notice = None;
        }
        if self.hit.as_ref().is_some_and(|(_, t)| now - t >= HIT_HOLD) {
            self.hit = None;
        }
        if self.preview_until.is_some_and(|t| now >= t) {
            self.preview_until = None;
        }
        if self.recording {
            let audio = self.watchdog.as_ref().map(|w| w.state()).unwrap_or(AudioState::Waiting);
            return Some(PillContent::Recording {
                cancel_hint: self.cancel_until.is_some_and(|until| now <= until),
                elapsed: self.rec_start.map(|t| (now - t).max(0.0)).unwrap_or(0.0),
                audio,
                fly: self.live_since.map(|t| (now - t).max(0.0)),
                locked: self.latched,
            });
        }
        if let Some((label, t)) = &self.hit {
            return Some(PillContent::Hit { label: label.clone(), t: (now - t).max(0.0) });
        }
        if let Some(n) = &self.notice {
            return Some(match (&n.action, n.kind) {
                (Some(action), glyph) => PillContent::Action { glyph, text: n.text.clone(), action: action.clone() },
                (None, NoticeKind::Info) => PillContent::Info { text: n.text.clone() },
                (None, NoticeKind::Warning) => PillContent::Warning { text: n.text.clone() },
            });
        }
        if let Some(since) = self.busy_since.filter(|_| !self.busy_hidden) {
            // Verarbeitung erst nach 250 ms (schnelle Diktate springen direkt auf den Treffer), das Wort erst nach 1 s
            let t = now - since - PROCESSING_GATE;
            if t >= 0.0 {
                let label = (t >= PROCESSING_LABEL_DELAY).then(|| "Wandle um …".to_string());
                return Some(PillContent::Processing { sheen: (t / 0.7).min(1.0) as f32, label });
            }
        }
        if self.preview_until.is_some() {
            return Some(PillContent::Preview);
        }
        None
    }
}

/// Was der UI-Thread mit dem Fenster der Pille tun soll
#[derive(Debug, Clone, PartialEq)]
pub enum PillStep {
    /// Pille ist (jetzt) unsichtbar. `clock`: Takt weiterlaufen lassen, sonst `KillTimer`. `hide`: gerade ausgeblendet,
    /// also `SW_HIDE`, Klicks durchlassen, Kapsel vergessen.
    Hidden { clock: bool, hide: bool },
    /// Ein Bild zeichnen. `alpha` 0…1, `slide` Anteil des Auftauch-Versatzes (0 = Ruhelage), `appeared`: erstes Bild nach
    /// dem Auftauchen (Bildschirm und Skalierung neu bestimmen).
    Draw { content: PillContent, alpha: f32, slide: f32, popping: bool, appeared: bool },
}

impl PillStep {
    /// Läuft danach der Bild-Takt?
    pub fn clock(&self) -> bool {
        match self {
            PillStep::Hidden { clock, .. } => *clock,
            PillStep::Draw { .. } => true,
        }
    }
}

/// Sichtbarkeit, Auf-/Abtauchen und Ziehen der Pille (nur UI-Thread). `D` trägt die Daten des laufenden Ziehens.
#[derive(Debug, Clone)]
pub struct PillPresence<D = ()> {
    shown: bool,
    /// Auftauchen (true) oder Verschwinden (false) seit
    pop: Option<(f64, bool)>,
    last: Option<PillContent>,
    drag: Option<D>,
    reduced_motion: bool,
}

impl<D> Default for PillPresence<D> {
    fn default() -> Self {
        Self { shown: false, pop: None, last: None, drag: None, reduced_motion: false }
    }
}

impl<D> PillPresence<D> {
    pub fn shown(&self) -> bool {
        self.shown
    }

    /// Ist das Auf- oder Abtauchen noch im Gang?
    pub fn popping(&self) -> bool {
        self.pop.is_some()
    }

    pub fn reduced_motion(&self) -> bool {
        self.reduced_motion
    }

    pub fn dragging(&self) -> bool {
        self.drag.is_some()
    }

    pub fn drag_mut(&mut self) -> Option<&mut D> {
        self.drag.as_mut()
    }

    /// Ziehen beginnt nur auf einer sichtbaren Pille
    pub fn begin_drag(&mut self, drag: D) -> bool {
        if !self.shown {
            return false;
        }
        self.drag = Some(drag);
        true
    }

    pub fn take_drag(&mut self) -> Option<D> {
        self.drag.take()
    }

    /// Die Maustaste ist physisch oben, aber kein `WM_LBUTTONUP`/`WM_CAPTURECHANGED` kam an (Sperrbildschirm, UAC, Touch):
    /// das Ziehen gilt als beendet. Sonst hielte ein verlorenes Loslassen die Pille für immer fest.
    pub fn drag_orphaned(&self, button_down: bool) -> bool {
        self.drag.is_some() && !button_down
    }

    /// Ein Takt: Inhalt `content` zur Zeit `now`. `clock` ist `PillModel::needs_clock`; `reduced_motion` fragt das System
    /// nur beim Auftauchen.
    pub fn step(&mut self, content: Option<PillContent>, now: f64, clock: bool, reduced_motion: impl FnOnce() -> bool) -> PillStep {
        let mut appeared = false;
        match (&content, self.shown) {
            (Some(_), false) => {
                self.shown = true;
                self.reduced_motion = reduced_motion();
                self.pop = Some((now, true));
                appeared = true;
            }
            (Some(_), true) if matches!(self.pop, Some((_, false))) => self.pop = Some((now, true)),
            (None, true) if !matches!(self.pop, Some((_, false))) && self.drag.is_none() => self.pop = Some((now, false)),
            _ => {}
        }
        if content.is_some() {
            self.last = content;
        }
        if !self.shown {
            return PillStep::Hidden { clock, hide: false };
        }
        let (mut alpha, mut slide, mut popping) = (1.0f32, 0.0f32, false);
        if let Some((t0, appearing)) = self.pop {
            let d = if self.reduced_motion { REDUCED_FADE } else if appearing { POP_IN } else { POP_OUT };
            let f = ((now - t0) / d).clamp(0.0, 1.0);
            let e = ease_out_cubic(f) as f32;
            (alpha, slide) = if appearing { (e, 1.0 - e) } else { (1.0 - e, e) };
            popping = f < 1.0;
            if !popping {
                self.pop = None;
                if !appearing {
                    self.shown = false;
                    self.last = None;
                    return PillStep::Hidden { clock, hide: true };
                }
            }
        }
        match self.last.clone() {
            Some(content) => PillStep::Draw { content, alpha, slide, popping, appeared },
            None => {
                // Kann nicht vorkommen (sichtbar heißt: es gab Inhalt); sicherheitshalber sofort ausblenden
                self.shown = false;
                self.pop = None;
                PillStep::Hidden { clock, hide: true }
            }
        }
    }
}

// MARK: Gemerkter Bildschirm der Pille

/// Datei mit `hud-screen`, dem Gerätenamen des Bildschirms, auf den die Pille zuletzt gezogen wurde (`MONITORINFOEXW::szDevice`,
/// etwa `\\.\DISPLAY2`). Eigene Datei: `config.json` nimmt nur bekannte Schlüssel an, und `windows-shell.json` schreibt der Server.
pub fn hud_screen_path(home: &std::path::Path) -> std::path::PathBuf {
    tell_core::home::Paths::new(home).config().with_file_name("windows-hud.json")
}

/// Gemerkter Bildschirm (fehlt die Datei, ist sie kaputt oder leer: keiner, die Pille folgt der Maus)
pub fn read_hud_screen(home: &std::path::Path) -> Option<String> {
    let bytes = std::fs::read(hud_screen_path(home)).ok()?;
    let v: serde_json::Value = serde_json::from_slice(&bytes).ok()?;
    v["hud-screen"].as_str().filter(|d| !d.is_empty()).map(str::to_string)
}

pub fn write_hud_screen(home: &std::path::Path, device: &str) -> std::io::Result<()> {
    let bytes = serde_json::to_vec(&serde_json::json!({ "hud-screen": device }))?;
    tell_core::fsutil::write_atomic(&hud_screen_path(home), &bytes)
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

    #[test]
    fn action_notice_shows_until_its_ttl_and_hides_behind_recording_and_hits() {
        let undo = PillAction { id: "undo".into(), label: "Rückgängig".into() };
        let mut m = PillModel::default();
        m.notify_action("Eingefügt in Notepad", NoticeKind::Info, undo.clone(), 4.0, 10.0);
        assert_eq!(m.action(10.0), Some(&undo));
        assert_eq!(
            m.desired(13.9),
            Some(PillContent::Action { glyph: NoticeKind::Info, text: "Eingefügt in Notepad".into(), action: undo.clone() })
        );
        assert_eq!(m.action(14.0), None, "abgelaufen");
        assert_eq!(m.desired(14.0), None);

        // Ein gewöhnlicher Hinweis trägt keine Handlung; ein neuer Hinweis verdrängt die Handlung
        m.notify_action("Passwortfeld", NoticeKind::Warning, undo.clone(), 4.0, 20.0);
        assert!(matches!(m.desired(20.5), Some(PillContent::Action { glyph: NoticeKind::Warning, .. })));
        m.notify("Rückgängig gemacht", NoticeKind::Info, 21.0);
        assert_eq!(m.action(21.0), None);
        assert!(matches!(m.desired(21.0), Some(PillContent::Info { .. })));

        // Aufnahme und Treffer verdecken die Handlung, Wegklicken räumt sie ab
        m.notify_action("x", NoticeKind::Info, undo.clone(), 4.0, 30.0);
        m.set_recording(true, 30.5);
        assert_eq!(m.action(30.5), None);
        m.set_recording(false, 31.0);
        m.notify_action("x", NoticeKind::Info, undo.clone(), 4.0, 31.0);
        m.delivered("Eingefügt", 31.2);
        assert_eq!(m.action(31.2), None);
        m.notify_action("x", NoticeKind::Info, undo, 4.0, 40.0);
        assert!(m.dismiss());
        assert_eq!(m.action(40.0), None);
    }

    /// Ein Handler öffnet ein Fenster, WebView2 pumpt Nachrichten, und ein Klick darin ruft denselben Handler wieder auf
    #[test]
    fn a_handler_may_reenter_its_own_slot_without_deadlock() {
        type Slot = HandlerSlot<dyn Fn(&str) + Send + Sync>;
        let (done, finished) = std::sync::mpsc::channel();
        std::thread::spawn(move || {
            let slot: Arc<Slot> = Arc::default();
            assert!(!slot.is_set() && !slot.call(|h| h("ohne Handler")));
            let seen: Arc<Mutex<Vec<String>>> = Arc::default();
            let (inner, log) = (slot.clone(), seen.clone());
            slot.set(Arc::new(move |id: &str| {
                log.lock().unwrap().push(id.to_string());
                if id == "außen" {
                    assert!(inner.is_set());
                    assert!(inner.call(|h| h("innen")));
                }
            }));
            assert!(slot.call(|h| h("außen")));
            let seen = seen.lock().unwrap().clone();
            done.send(seen).unwrap();
        });
        let seen = finished.recv_timeout(std::time::Duration::from_secs(5)).expect("Handler blockiert sich selbst");
        assert_eq!(seen, ["außen", "innen"]);
    }

    #[test]
    fn menu_text_escapes_ampersands_literally() {
        assert_eq!(menu_text("Mikrofon (Realtek High Definition Audio & USB)"), "Mikrofon (Realtek High Definition Audio && USB)");
        assert_eq!(menu_text("A&&B"), "A&&&&B");
        assert_eq!(menu_text("ohne"), "ohne");
    }

    #[test]
    fn action_ttl_is_clamped_to_notice_max_and_non_finite_means_gone() {
        let undo = PillAction { id: "undo".into(), label: "Rückgängig".into() };
        for (ttl, until) in [(999.0, NOTICE_MAX), (f64::INFINITY, 0.0), (f64::NAN, 0.0), (f64::NEG_INFINITY, 0.0), (-3.0, 0.0), (4.0, 4.0)] {
            let mut m = PillModel::default();
            m.notify_action("x", NoticeKind::Info, undo.clone(), ttl, 100.0);
            assert_eq!(m.notice().map(|n| n.until), Some(100.0 + until), "ttl {ttl}");
            assert_eq!(m.desired(100.0 + NOTICE_MAX), None, "ttl {ttl}: spätestens nach NOTICE_MAX weg");
        }
    }

    #[test]
    fn hover_holds_the_notice_and_leaving_gives_a_short_grace() {
        let undo = PillAction { id: "undo".into(), label: "Rückgängig".into() };
        let mut m = PillModel::default();
        m.notify_action("Eingefügt", NoticeKind::Info, undo.clone(), 2.0, 0.0);
        m.set_hover(true, 1.0);
        assert!(m.desired(30.0).is_some(), "Maus über der Pille: Hinweis steht");
        assert_eq!(m.action(30.0), Some(&undo));
        m.set_hover(false, 30.0);
        assert!(m.desired(30.0 + HOVER_GRACE - 0.01).is_some(), "kurze Nachfrist");
        assert_eq!(m.desired(30.0 + HOVER_GRACE), None);
        // Verlassen vor dem Ablauf verkürzt nichts
        m.notify_action("x", NoticeKind::Info, undo.clone(), 6.0, 40.0);
        m.set_hover(true, 40.5);
        m.set_hover(false, 41.0);
        assert_eq!(m.notice().map(|n| n.until), Some(46.0));
        // Klick auf den Knopf: Handlung einmal, Hinweis weg
        assert_eq!(m.take_action(41.0), Some(undo));
        assert_eq!(m.take_action(41.0), None);
        assert_eq!(m.desired(41.0), None);
    }

    #[test]
    fn latch_shows_the_lock_only_during_its_own_recording() {
        let mut m = PillModel::default();
        m.set_latched(true);
        m.set_recording(true, 0.0);
        assert!(matches!(m.desired(0.1), Some(PillContent::Recording { locked: false, .. })), "ohne Aufnahme rastet nichts ein");
        m.set_latched(true);
        assert!(matches!(m.desired(0.2), Some(PillContent::Recording { locked: true, .. })));
        m.set_recording(true, 0.3);
        assert!(matches!(m.desired(0.3), Some(PillContent::Recording { locked: true, .. })), "erneutes Melden ändert nichts");
        m.set_recording(false, 1.0);
        m.set_recording(true, 2.0);
        assert!(matches!(m.desired(2.1), Some(PillContent::Recording { locked: false, .. })), "nächste Aufnahme beginnt offen");
    }

    #[test]
    fn tray_menu_follows_the_mac_order_and_maps_every_id_back() {
        fn ids(items: &[TrayItem], out: &mut Vec<(usize, String)>) {
            for it in items {
                match it {
                    TrayItem::Entry { id, label, .. } => out.push((*id, label.clone())),
                    TrayItem::Submenu { items, .. } => ids(items, out),
                    _ => {}
                }
            }
        }
        let info = TrayMenu { status: "Bereit · Studio Display".into(), mics: vec![("a".into(), "USB".into()), ("b".into(), "Headset".into())], mic: "b".into() };
        let full = tray_menu(TrayState::Idle, 2, &info, true);
        assert_eq!(full[0], TrayItem::Status("Bereit · Studio Display".into()));
        let TrayItem::Submenu { label, items } = &full[1] else { panic!("{:?}", full[1]) };
        assert_eq!(label, "Mikrofon");
        assert!(matches!(&items[0], TrayItem::Entry { label, checked: false, .. } if label == "Automatisch"));
        assert!(matches!(&items[3], TrayItem::Entry { label, checked: true, .. } if label == "Headset"));
        let labels: Vec<String> = full[2..].iter().map(|i| match i { TrayItem::Entry { label, .. } => label.clone(), TrayItem::Separator => "—".into(), other => format!("{other:?}") }).collect();
        assert_eq!(labels, ["Letztes Diktat einfügen\tStrg+Alt+V", "Nicht eingefügte Diktate nachholen (2)", "Video aufnehmen", "—", "Tell öffnen …", "Einstellungen …\tStrg+,", "Nach Updates suchen …", "Tell beenden"]);
        let mut all = Vec::new();
        ids(&full, &mut all);
        let events: Vec<TrayEvent> = all.iter().map(|(id, l)| tray_event(*id, &info).unwrap_or_else(|| panic!("{l} ohne Ereignis"))).collect();
        assert_eq!(events[..3], [TrayEvent::PickMic(String::new()), TrayEvent::PickMic("a".into()), TrayEvent::PickMic("b".into())]);
        assert!(events.contains(&TrayEvent::PasteLast) && events.contains(&TrayEvent::OpenSettings) && events.contains(&TrayEvent::Menu(MenuAction::Quit)));
        assert!(events.contains(&TrayEvent::RecordVideo), "Video aufnehmen aus dem Tray");
        let mut unique = all.iter().map(|(id, _)| *id).collect::<Vec<_>>();
        unique.sort();
        unique.dedup();
        assert_eq!(unique.len(), all.len(), "jede ID einmal");
        assert_eq!(tray_event(0, &info), None);
        assert_eq!(tray_event(TRAY_MIC + 9, &info), None, "verschwundenes Mikrofon");

        // Ohne Tray-Handler: kein Mikrofon-Untermenü, Kopieren statt Einfügen, nichts nachzuholen → kein Eintrag
        let legacy = tray_menu(TrayState::Recording, 0, &TrayMenu::default(), false);
        assert_eq!(legacy[0], TrayItem::Status("Nimmt auf …".into()));
        assert!(!legacy.iter().any(|i| matches!(i, TrayItem::Submenu { .. })));
        let mut all = Vec::new();
        ids(&legacy, &mut all);
        for (id, label) in &all {
            let e = tray_event(*id, &TrayMenu::default()).unwrap();
            assert!(e.legacy().is_some(), "{label}: bisherige Aufrufer bekommen eine Handlung");
        }
        assert!(all.iter().any(|(id, l)| *id == MenuAction::CopyLast as usize && l == "Letztes Diktat kopieren"));
        assert!(!all.iter().any(|(id, _)| *id == MenuAction::CatchUp as usize));
        assert_eq!(TrayEvent::OpenSettings.legacy(), Some(MenuAction::OpenApp));
        assert_eq!(TrayEvent::PickMic("a".into()).legacy(), None);
        assert!(!all.iter().any(|(id, _)| *id == TRAY_RECORD_VIDEO), "ohne Tray-Handler kein Video-Eintrag");
    }

    #[test]
    fn hud_screen_is_remembered_in_its_own_file() {
        let tmp = tempfile::tempdir().unwrap();
        assert_eq!(read_hud_screen(tmp.path()), None);
        write_hud_screen(tmp.path(), r"\\.\DISPLAY2").unwrap();
        assert_eq!(read_hud_screen(tmp.path()).as_deref(), Some(r"\\.\DISPLAY2"));
        write_hud_screen(tmp.path(), "").unwrap();
        assert_eq!(read_hud_screen(tmp.path()), None, "leer heißt: der Maus folgen");
        std::fs::write(hud_screen_path(tmp.path()), "kaputt").unwrap();
        assert_eq!(read_hud_screen(tmp.path()), None);
        assert_ne!(hud_screen_path(tmp.path()), tell_core::home::Paths::new(tmp.path()).config());
    }
}
