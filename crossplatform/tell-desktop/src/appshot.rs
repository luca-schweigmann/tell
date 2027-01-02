//! App-Shot: Foto des Vordergrundfensters, darauf zeichnen und schwärzen, eine Sprachnotiz dazu, mehrere Bilder als
//! Bildleiste, dann Bild + Markdown in die Zwischenablage und an den zuletzt aktiven Coding-Agent.
//!
//! Alles hier außer `run` (Windows) ist rein und auf jedem System testbar (`tests/appshot_privacy_mbt.rs`).
//!
//! Datenschutz, fail-closed:
//! - Vor dem Foto und noch einmal danach prüft [`guarded`] Passwortfeld, gesperrte und nicht lesbare Apps, nachher für das
//!   aufgenommene Fenster und das aktuelle Vordergrundfenster. Dasselbe Tor gilt für `POST /api/clips/capture`. Schlägt
//!   eine Prüfung an, gibt es kein Bild auf der Platte und keine Zwischenablage; ein schon aufgenommener Puffer wird
//!   überschrieben. Aufgenommen wird nur das Fenster vom Tastendruck, nie ersatzweise ein anderes.
//! - Schwärzen und Verpixeln werden in [`render`] direkt in die Pixel gebacken, bevor irgendetwas gespeichert oder kopiert
//!   wird. Nach außen ([`Sink`]) geht nur das fertige Bild, nie das Original.
//! - Abbrechen räumt Sitzung und Puffer vollständig weg.

use crate::clips::encode_png;
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};

// ---------------------------------------------------------------------------------------------------------------------
// Geometrie und Bild
// ---------------------------------------------------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Point {
    pub x: f32,
    pub y: f32,
}

impl Point {
    pub fn new(x: f32, y: f32) -> Self {
        Self { x, y }
    }
}

/// Rechteck in Bildpixeln (oben links)
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Rect {
    pub x: i32,
    pub y: i32,
    pub w: u32,
    pub h: u32,
}

impl Rect {
    /// Aus zwei Eckpunkten einer Ziehbewegung, egal in welche Richtung gezogen wurde
    pub fn spanning(a: Point, b: Point) -> Self {
        let (x0, x1) = (a.x.min(b.x).floor(), a.x.max(b.x).ceil());
        let (y0, y1) = (a.y.min(b.y).floor(), a.y.max(b.y).ceil());
        Self { x: x0 as i32, y: y0 as i32, w: (x1 - x0).max(0.) as u32, h: (y1 - y0).max(0.) as u32 }
    }

    /// Schnitt mit dem Bild; leer ⇒ `None`
    pub fn clamp(&self, width: u32, height: u32) -> Option<Rect> {
        let x0 = self.x.max(0) as i64;
        let y0 = self.y.max(0) as i64;
        let x1 = (self.x as i64 + self.w as i64).min(width as i64);
        let y1 = (self.y as i64 + self.h as i64).min(height as i64);
        (x1 > x0 && y1 > y0).then(|| Rect { x: x0 as i32, y: y0 as i32, w: (x1 - x0) as u32, h: (y1 - y0) as u32 })
    }

    pub fn contains(&self, x: u32, y: u32) -> bool {
        let (x, y) = (x as i64, y as i64);
        x >= self.x as i64 && y >= self.y as i64 && x < self.x as i64 + self.w as i64 && y < self.y as i64 + self.h as i64
    }
}

/// Bild als RGBA (8 Bit, oben links). Wird beim Fallen überschrieben: ein verworfenes Foto bleibt nicht im Speicher liegen.
#[derive(Clone, PartialEq, Eq)]
pub struct Raster {
    width: u32,
    height: u32,
    rgba: Vec<u8>,
}

impl std::fmt::Debug for Raster {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "Raster({}×{})", self.width, self.height)
    }
}

impl Raster {
    pub fn new(width: u32, height: u32, rgba: Vec<u8>) -> Option<Self> {
        (width > 0 && height > 0 && rgba.len() as u64 == width as u64 * height as u64 * 4).then_some(Self { width, height, rgba })
    }

    pub fn filled(width: u32, height: u32, color: [u8; 4]) -> Self {
        let rgba = color.iter().copied().cycle().take(width as usize * height as usize * 4).collect();
        Self { width, height, rgba }
    }

    /// BGRA (GDI) → RGBA, Alpha voll
    pub fn from_bgra(width: u32, height: u32, mut bgra: Vec<u8>) -> Option<Self> {
        for p in bgra.chunks_exact_mut(4) {
            p.swap(0, 2);
            p[3] = 255;
        }
        Self::new(width, height, bgra)
    }

    pub fn width(&self) -> u32 {
        self.width
    }

    pub fn height(&self) -> u32 {
        self.height
    }

    pub fn rgba(&self) -> &[u8] {
        &self.rgba
    }

    pub fn pixel(&self, x: u32, y: u32) -> [u8; 4] {
        let i = (y as usize * self.width as usize + x as usize) * 4;
        [self.rgba[i], self.rgba[i + 1], self.rgba[i + 2], self.rgba[i + 3]]
    }

    fn set(&mut self, x: u32, y: u32, c: [u8; 4]) {
        let i = (y as usize * self.width as usize + x as usize) * 4;
        self.rgba[i..i + 4].copy_from_slice(&c);
    }

    /// BGRA für `CF_DIB` (oben links, 32 Bit)
    pub fn to_bgra(&self) -> Vec<u8> {
        let mut out = self.rgba.clone();
        for p in out.chunks_exact_mut(4) {
            p.swap(0, 2);
        }
        out
    }

    pub fn png(&self) -> std::io::Result<Vec<u8>> {
        encode_png(self.width, self.height, &self.rgba)
    }
}

impl Drop for Raster {
    fn drop(&mut self) {
        wipe(&mut self.rgba);
    }
}

/// Puffer überschreiben, ohne dass der Optimierer das Schreiben auf bald freigegebenen Speicher streicht
pub fn wipe(bytes: &mut [u8]) {
    for b in bytes.iter_mut() {
        // SAFETY: gültige, exklusiv geliehene Bytes.
        unsafe { std::ptr::write_volatile(b, 0) };
    }
    std::sync::atomic::compiler_fence(std::sync::atomic::Ordering::SeqCst);
}

// ---------------------------------------------------------------------------------------------------------------------
// Werkzeuge und Markierungen
// ---------------------------------------------------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Tool {
    Pen,
    Arrow,
    Frame,
    Redact,
    Blur,
    Pin,
}

impl Tool {
    pub const ALL: [Tool; 6] = [Tool::Pen, Tool::Arrow, Tool::Frame, Tool::Redact, Tool::Blur, Tool::Pin];

    pub fn label(self) -> &'static str {
        match self {
            Tool::Pen => "Stift",
            Tool::Arrow => "Pfeil",
            Tool::Frame => "Rahmen",
            Tool::Redact => "Schwärzen",
            Tool::Blur => "Verpixeln",
            Tool::Pin => "Pin",
        }
    }

    /// Zifferntaste im Overlay (1…6)
    pub fn from_digit(d: u32) -> Option<Tool> {
        Tool::ALL.get((d as usize).checked_sub(1)?).copied()
    }

    /// Aus einer abgeschlossenen Ziehbewegung (`path` mit Start und Ende) die Markierung bauen
    pub fn mark(self, path: &[Point], pin: u32) -> Option<Mark> {
        let (first, last) = (*path.first()?, *path.last()?);
        Some(match self {
            Tool::Pen => Mark::Pen { points: path.to_vec() },
            Tool::Arrow => Mark::Arrow { from: first, to: last },
            Tool::Frame => Mark::Frame { rect: Rect::spanning(first, last) },
            Tool::Redact => Mark::Redact { rect: Rect::spanning(first, last) },
            Tool::Blur => Mark::Blur { rect: Rect::spanning(first, last) },
            Tool::Pin => Mark::Pin { at: last, number: pin },
        })
    }
}

#[derive(Debug, Clone, PartialEq)]
pub enum Mark {
    Pen { points: Vec<Point> },
    Arrow { from: Point, to: Point },
    Frame { rect: Rect },
    /// Deckend schwarz: kein Originalpixel bleibt
    Redact { rect: Rect },
    /// Grobe Blöcke ([`BLUR_BLOCK`]): jeder Block wird einfarbig
    Blur { rect: Rect },
    Pin { at: Point, number: u32 },
}

impl Mark {
    /// Markierung, die mehr als einen Punkt braucht, aber keine Fläche hat, zählt nicht (Fehlklick)
    fn is_meaningful(&self, width: u32, height: u32) -> bool {
        match self {
            Mark::Pen { points } => points.len() >= 2,
            Mark::Arrow { from, to } => (from.x - to.x).hypot(from.y - to.y) >= 4.,
            Mark::Frame { rect } | Mark::Redact { rect } | Mark::Blur { rect } => rect.clamp(width, height).is_some_and(|r| r.w >= 2 && r.h >= 2),
            Mark::Pin { at, .. } => at.x >= 0. && at.y >= 0. && at.x < width as f32 && at.y < height as f32,
        }
    }

    fn describe(&self) -> String {
        match self {
            Mark::Pen { .. } => "Freihand-Markierung".into(),
            Mark::Arrow { to, .. } => format!("Pfeil auf ({}, {})", to.x.round() as i32, to.y.round() as i32),
            Mark::Frame { rect } => format!("Rahmen bei ({}, {}), {}×{} px", rect.x, rect.y, rect.w, rect.h),
            Mark::Redact { .. } => "geschwärzter Bereich".into(),
            Mark::Blur { .. } => "verpixelter Bereich".into(),
            Mark::Pin { at, number } => format!("Pin {number} bei ({}, {})", at.x.round() as i32, at.y.round() as i32),
        }
    }
}

/// Akzentfarbe der Markierungen (Vermilion wie am Mac)
pub const MARK_COLOR: [u8; 4] = [0xF2, 0x4A, 0x1D, 0xFF];
pub const REDACT_FILL: [u8; 4] = [0, 0, 0, 0xFF];
pub const BLUR_BLOCK: u32 = 16;

/// Markierungen in die Pixel backen: erst Striche, dann Verpixeln, zuletzt Schwärzen (überdeckt alles darunter).
pub fn render(base: &Raster, marks: &[Mark]) -> Raster {
    use tiny_skia::{Color, FillRule, IntSize, LineCap, LineJoin, Paint, PathBuilder, Pixmap, Stroke, Transform};
    let (w, h) = (base.width, base.height);
    let stroke_w = ((w.min(h) as f32) / 280.).clamp(3., 10.);
    let mut out = base.clone();
    if let Some(mut pm) = IntSize::from_wh(w, h).and_then(|s| Pixmap::from_vec(std::mem::take(&mut out.rgba), s)) {
        let mut paint = Paint::default();
        paint.anti_alias = true;
        paint.set_color(Color::from_rgba8(MARK_COLOR[0], MARK_COLOR[1], MARK_COLOR[2], MARK_COLOR[3]));
        let stroke = Stroke { width: stroke_w, line_cap: LineCap::Round, line_join: LineJoin::Round, ..Stroke::default() };
        for m in marks {
            let mut pb = PathBuilder::new();
            match m {
                Mark::Pen { points } => {
                    let mut it = points.iter();
                    if let Some(p) = it.next() {
                        pb.move_to(p.x, p.y);
                        for p in it {
                            pb.line_to(p.x, p.y);
                        }
                    }
                }
                Mark::Arrow { from, to } => {
                    pb.move_to(from.x, from.y);
                    pb.line_to(to.x, to.y);
                    let angle = (to.y - from.y).atan2(to.x - from.x);
                    let len = stroke_w * 5.;
                    for side in [-0.5f32, 0.5] {
                        let a = angle + std::f32::consts::PI + side;
                        pb.move_to(to.x, to.y);
                        pb.line_to(to.x + len * a.cos(), to.y + len * a.sin());
                    }
                }
                Mark::Frame { rect } => {
                    if let Some(r) = tiny_skia::Rect::from_xywh(rect.x as f32, rect.y as f32, rect.w as f32, rect.h as f32) {
                        pb.push_rect(r);
                    }
                }
                Mark::Pin { at, .. } => {
                    if let Some(c) = PathBuilder::from_circle(at.x, at.y, stroke_w * 3.) {
                        pm.fill_path(&c, &paint, FillRule::Winding, Transform::identity(), None);
                        let mut white = Paint::default();
                        white.anti_alias = true;
                        white.set_color(Color::WHITE);
                        if let Some(dot) = PathBuilder::from_circle(at.x, at.y, stroke_w) {
                            pm.fill_path(&dot, &white, FillRule::Winding, Transform::identity(), None);
                        }
                    }
                    continue;
                }
                Mark::Redact { .. } | Mark::Blur { .. } => continue,
            }
            if let Some(path) = pb.finish() {
                pm.stroke_path(&path, &paint, &stroke, Transform::identity(), None);
            }
        }
        out.rgba = pm.take();
        // Alles deckend: am Rand halbtransparent geglättete Striche liegen auf deckendem Grund, Alpha bleibt 255
        for p in out.rgba.chunks_exact_mut(4) {
            p[3] = 255;
        }
    }
    for m in marks {
        if let Mark::Blur { rect } = m {
            if let Some(r) = rect.clamp(w, h) {
                pixelate(&mut out, r);
            }
        }
    }
    for m in marks {
        if let Mark::Redact { rect } = m {
            if let Some(r) = rect.clamp(w, h) {
                for y in r.y as u32..r.y as u32 + r.h {
                    for x in r.x as u32..r.x as u32 + r.w {
                        out.set(x, y, REDACT_FILL);
                    }
                }
            }
        }
    }
    out
}

/// Blöcke auf festem Raster (an der Bildecke ausgerichtet, nicht am Rechteck): derselbe Bereich ergibt immer dieselben
/// Blöcke, mehrfaches Verpixeln verrät nichts Neues.
fn pixelate(img: &mut Raster, r: Rect) {
    let b = BLUR_BLOCK;
    let (x_end, y_end) = (r.x as u32 + r.w, r.y as u32 + r.h);
    let mut by = r.y as u32 / b * b;
    while by < y_end {
        let mut bx = r.x as u32 / b * b;
        while bx < x_end {
            let (x0, y0) = (bx.max(r.x as u32), by.max(r.y as u32));
            let (x1, y1) = ((bx + b).min(x_end), (by + b).min(y_end));
            let mut sum = [0u64; 3];
            let n = ((x1 - x0) * (y1 - y0)) as u64;
            for y in y0..y1 {
                for x in x0..x1 {
                    let p = img.pixel(x, y);
                    for c in 0..3 {
                        sum[c] += p[c] as u64;
                    }
                }
            }
            // Auf 16 Stufen gerundet: auch ein einzelnes Pixel im Block lässt sich nicht exakt zurückrechnen
            let q = |s: u64| (((s / n.max(1)) as u8) & 0xF0) | 0x08;
            let c = [q(sum[0]), q(sum[1]), q(sum[2]), 255];
            for y in y0..y1 {
                for x in x0..x1 {
                    img.set(x, y, c);
                }
            }
            bx += b;
        }
        by += b;
    }
}

// ---------------------------------------------------------------------------------------------------------------------
// Datenschutz
// ---------------------------------------------------------------------------------------------------------------------

/// Was über das Ziel des Fotos bekannt ist
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ShotContext {
    /// voller EXE-Pfad oder Dateiname
    pub exe: Option<String>,
    pub window_title: String,
    /// Fokus im Passwortfeld oder sonst geschütztem Eingabekontext
    pub password_field: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Blocked {
    PasswordField,
    ExcludedApp(String),
    /// Fenster ohne lesbare App (erhöhter Anmeldedialog, geschützter Prozess, geschlossenes Fenster)
    UnknownApp,
}

impl Blocked {
    /// Kurzer Hinweis für die Pille
    pub fn notice(&self) -> String {
        match self {
            Blocked::PasswordField => "Passwortfeld: kein App-Shot, nichts gespeichert.".into(),
            Blocked::ExcludedApp(app) => format!("{app} ist für App-Shots gesperrt. Nichts gespeichert."),
            Blocked::UnknownApp => "Fenster nicht erkennbar (z. B. Anmeldedialog): kein Foto, nichts gespeichert.".into(),
        }
    }
}

/// Immer gesperrt: Passwortmanager, Anmeldedialoge und Sperrbildschirme (Windows, darunter Linux)
pub const DEFAULT_EXCLUDED: &[&str] = &[
    "1password.exe",
    "bitwarden.exe",
    "keepass.exe",
    "keepassxc.exe",
    "dashlane.exe",
    "enpass.exe",
    "lastpass.exe",
    "proton pass.exe",
    "credentialuibroker.exe",
    "consent.exe",
    "logonui.exe",
    "pinentry",
    "pinentry-gtk",
    "pinentry-gtk-2",
    "pinentry-gnome3",
    "pinentry-qt",
    "pinentry-qt5",
    "pinentry-qt6",
    "gcr-prompter",
    "polkit-gnome-authentication-agent-1",
    "polkit-kde-authentication-agent-1",
    "hyprpolkitagent",
    "ksshaskpass",
    "hyprlock",
    "swaylock",
];

/// `C:\\Programme\\KeePass\\KeePass.exe` → `keepass.exe`
pub fn exe_name(path: &str) -> String {
    path.rsplit(['\\', '/']).next().unwrap_or(path).trim().to_lowercase()
}

/// Darf von diesem Ziel ein Bild entstehen? Passwortfeld nie, gesperrte App nie, und eine App, die sich nicht lesen
/// lässt, auch nicht: genau dort (erhöhter Anmeldedialog, geschützter Prozess) liegen die heiklen Fenster.
pub fn gate(ctx: &ShotContext, settings: &Settings) -> Result<(), Blocked> {
    if ctx.password_field {
        return Err(Blocked::PasswordField);
    }
    let name = ctx.exe.as_deref().map(exe_name).filter(|n| !n.is_empty()).ok_or(Blocked::UnknownApp)?;
    let mut excluded = DEFAULT_EXCLUDED.iter().map(|s| s.to_string()).chain(settings.excluded.iter().map(|s| exe_name(s)));
    if excluded.any(|e| !e.is_empty() && (e == name || e.trim_end_matches(".exe") == name.trim_end_matches(".exe"))) {
        let shown = name.trim_end_matches(".exe");
        let mut chars = shown.chars();
        let shown = chars.next().map(|c| c.to_uppercase().collect::<String>() + chars.as_str()).unwrap_or_default();
        return Err(Blocked::ExcludedApp(shown));
    }
    Ok(())
}

/// Alle Kontexte müssen durch [`gate`]; keiner bekannt ⇒ gesperrt
pub fn gate_all(contexts: &[ShotContext], settings: &Settings) -> Result<(), Blocked> {
    if contexts.is_empty() {
        return Err(Blocked::UnknownApp);
    }
    contexts.iter().try_for_each(|c| gate(c, settings))
}

/// Ein Foto fail-closed aufnehmen: `before` wird geprüft, bevor `take` überhaupt läuft; `take` liefert das Bild und die
/// Kontexte danach (aufgenommenes Fenster und aktuelles Vordergrundfenster), die noch einmal geprüft werden. Gesperrt ⇒
/// das Bild fällt sofort (ein [`Raster`] wird dabei überschrieben), nichts geht nach außen.
pub fn guarded<T>(
    settings: &Settings,
    before: &[ShotContext],
    take: impl FnOnce() -> Result<(T, Vec<ShotContext>), String>,
) -> Result<(T, Vec<ShotContext>), SessionError> {
    gate_all(before, settings).map_err(SessionError::Blocked)?;
    let (shot, after) = take().map_err(SessionError::Capture)?;
    if let Err(b) = gate_all(&after, settings) {
        drop(shot);
        return Err(SessionError::Blocked(b));
    }
    Ok((shot, after))
}

/// Welches Fenster der App-Shot aufnimmt: genau das angefragte, solange es lebt. Kein Ausweichen auf ein anderes Fenster
/// (etwa das gerade vordere): fehlt es oder ist es zu, gibt es kein Foto.
pub fn window_to_capture(requested: Option<isize>, alive: impl Fn(isize) -> bool) -> Result<isize, Blocked> {
    requested.filter(|h| *h != 0 && alive(*h)).ok_or(Blocked::UnknownApp)
}

// ---------------------------------------------------------------------------------------------------------------------
// Einstellungen (Windows-eigen, `appshot.json` im Datenordner)
// ---------------------------------------------------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Settings {
    /// zusätzlich gesperrte Apps (EXE-Namen)
    pub excluded: Vec<String>,
    /// Taste für Videoaufnahmen (leer = aus)
    pub video_key: String,
    /// Was die Video-Taste aufnimmt: `screen`, `window` oder `region`
    pub video_mode: String,
    /// App-Shot nach „Fertig“ an den zuletzt aktiven Coding-Agent geben
    pub deliver_to_agent: bool,
    /// T3-Chat für „Direkt an T3“ (leer = aus)
    pub t3_thread: String,
}

impl Default for Settings {
    fn default() -> Self {
        Self {
            excluded: vec![],
            video_key: String::new(),
            video_mode: "screen".into(),
            deliver_to_agent: true,
            t3_thread: String::new(),
        }
    }
}

impl Settings {
    pub fn path(home: &Path) -> PathBuf {
        home.join("appshot.json")
    }

    /// Fehlt oder ist kaputt: Vorgaben (die festen Sperren gelten trotzdem)
    pub fn load(home: &Path) -> Self {
        std::fs::read(Self::path(home)).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or_default()
    }

    pub fn save(&self, home: &Path) -> std::io::Result<()> {
        let bytes = serde_json::to_vec_pretty(self)?;
        tell_core::fsutil::write_atomic(&Self::path(home), &bytes)
    }

    /// Eingaben aus der Oberfläche säubern: EXE-Namen klein, ohne Leerzeilen und Dubletten, höchstens 100
    pub fn normalized(mut self) -> Self {
        let mut seen = std::collections::BTreeSet::new();
        self.excluded = self
            .excluded
            .iter()
            .map(|s| exe_name(s))
            .filter(|s| !s.is_empty() && s.len() <= 260)
            .map(|s| if s.ends_with(".exe") { s } else { format!("{s}.exe") })
            .filter(|s| seen.insert(s.clone()))
            .take(100)
            .collect();
        self.video_key = self.video_key.trim().chars().take(60).collect();
        if !matches!(self.video_mode.as_str(), "screen" | "window" | "region") {
            self.video_mode = "screen".into();
        }
        self.t3_thread = self.t3_thread.trim().chars().filter(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | ':')).take(200).collect();
        self
    }
}

// ---------------------------------------------------------------------------------------------------------------------
// Sitzung
// ---------------------------------------------------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Phase {
    /// nichts offen
    Idle,
    /// Overlay offen, das aktuelle Bild wird bearbeitet
    Editing,
    /// Bildleiste offen: mindestens ein fertiges Bild wartet, die App-Shot-Taste nimmt das nächste auf
    Strip,
}

struct Shot {
    raster: Raster,
    ctx: ShotContext,
    marks: Vec<Mark>,
}

/// Wohin die fertigen Bilder gehen. Bekommt ausschließlich gebackene Bilder.
pub trait Sink {
    /// Ein Bild ablegen (Galerie „App-Shots“), liefert den Dateipfad
    fn save(&mut self, title: &str, note: &str, png: &[u8]) -> Result<PathBuf, String>;
    /// Bild und Markdown zusammen in die Zwischenablage
    fn copy(&mut self, image: &Raster, markdown: &str) -> Result<(), String>;
}

#[derive(Debug, Clone, PartialEq)]
pub struct Finished {
    pub paths: Vec<PathBuf>,
    pub markdown: String,
    /// das kopierte Bild (bei mehreren Bildern die Leiste nebeneinander)
    pub image: Raster,
    /// Anwendungen der Bilder (für die Zustellung)
    pub contexts: Vec<ShotContext>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SessionError {
    Blocked(Blocked),
    /// Aufruf passt nicht zum Zustand (z. B. „Fertig“ ohne Bild)
    NotNow,
    Capture(String),
    Save(String),
}

impl SessionError {
    pub fn notice(&self) -> String {
        match self {
            SessionError::Blocked(b) => b.notice(),
            SessionError::NotNow => "Gerade ist kein App-Shot offen.".into(),
            SessionError::Capture(_) => "Das Foto ließ sich nicht aufnehmen. Versuch es noch einmal.".into(),
            SessionError::Save(_) => "Der App-Shot ließ sich nicht sichern. Prüfe den freien Speicherplatz.".into(),
        }
    }
}

/// Höchstens so viele Bilder in einer Leiste
pub const MAX_STRIP: usize = 8;

pub struct Session {
    phase: Phase,
    settings: Settings,
    strip: Vec<Shot>,
    current: Option<Shot>,
    tool: Tool,
    note: Vec<String>,
}

impl Session {
    pub fn new(settings: Settings) -> Self {
        Self { phase: Phase::Idle, settings, strip: vec![], current: None, tool: Tool::Frame, note: vec![] }
    }

    pub fn phase(&self) -> Phase {
        self.phase
    }

    pub fn tool(&self) -> Tool {
        self.tool
    }

    pub fn settings(&self) -> &Settings {
        &self.settings
    }

    pub fn set_settings(&mut self, settings: Settings) {
        self.settings = settings;
    }

    /// Fertige Bilder in der Leiste (ohne das gerade bearbeitete)
    pub fn strip_len(&self) -> usize {
        self.strip.len()
    }

    pub fn marks(&self) -> &[Mark] {
        self.current.as_ref().map(|s| s.marks.as_slice()).unwrap_or(&[])
    }

    pub fn note(&self) -> String {
        self.note.join(" ")
    }

    /// Das Bild, das gerade bearbeitet wird (Overlay zeigt es mit den Markierungen)
    pub fn current(&self) -> Option<&Raster> {
        self.current.as_ref().map(|s| &s.raster)
    }

    /// Foto aufnehmen über [`guarded`]: alle Kontexte vorher und nachher müssen durchs Tor. Der erste Kontext gehört zum
    /// aufgenommenen Fenster und wird zur Beschreibung des Bildes. Gesperrt ⇒ kein Bild bleibt, die Bildleiste bleibt.
    pub fn capture(&mut self, before: &[ShotContext], take: impl FnOnce() -> Result<(Raster, Vec<ShotContext>), String>) -> Result<(), SessionError> {
        if self.phase == Phase::Editing || self.strip.len() >= MAX_STRIP {
            return Err(SessionError::NotNow);
        }
        let (raster, after) = guarded(&self.settings, before, take)?;
        let mut ctx = after.into_iter().next().unwrap_or_default();
        if ctx.window_title.is_empty() {
            ctx.window_title = before.first().map(|c| c.window_title.clone()).unwrap_or_default();
        }
        self.current = Some(Shot { raster, ctx, marks: vec![] });
        self.phase = Phase::Editing;
        Ok(())
    }

    pub fn select(&mut self, tool: Tool) {
        self.tool = tool;
    }

    /// Markierung auf das aktuelle Bild; leere Fehlklicks zählen nicht
    pub fn mark(&mut self, mark: Mark) -> bool {
        let Some(shot) = self.current.as_mut().filter(|_| self.phase == Phase::Editing) else { return false };
        if !mark.is_meaningful(shot.raster.width, shot.raster.height) {
            return false;
        }
        shot.marks.push(mark);
        true
    }

    /// Nummer des nächsten Pins
    pub fn next_pin(&self) -> u32 {
        self.marks().iter().filter(|m| matches!(m, Mark::Pin { .. })).count() as u32 + 1
    }

    /// Strg+Z: letzte Markierung weg
    pub fn undo(&mut self) -> bool {
        self.current.as_mut().filter(|_| self.phase == Phase::Editing).and_then(|s| s.marks.pop()).is_some()
    }

    /// Diktierte Notiz zum App-Shot (während des Bearbeitens oder bei offener Bildleiste)
    pub fn voice(&mut self, text: &str) -> bool {
        let text = text.trim();
        if self.phase == Phase::Idle || text.is_empty() {
            return false;
        }
        self.note.push(text.to_string());
        true
    }

    /// Aktuelles Bild in die Bildleiste legen, das nächste kommt mit der App-Shot-Taste
    pub fn keep(&mut self) -> Result<(), SessionError> {
        let shot = self.current.take().filter(|_| self.phase == Phase::Editing).ok_or(SessionError::NotNow)?;
        self.strip.push(shot);
        self.phase = Phase::Strip;
        Ok(())
    }

    /// Esc: alles verwerfen, nichts wurde geschrieben
    pub fn cancel(&mut self) {
        self.current = None;
        self.strip.clear();
        self.note.clear();
        self.phase = Phase::Idle;
    }

    /// Fertig: Bilder backen, ablegen, Bild + Markdown kopieren. Danach ist die Sitzung leer.
    pub fn finish(&mut self, sink: &mut dyn Sink) -> Result<Finished, SessionError> {
        if self.phase == Phase::Idle {
            return Err(SessionError::NotNow);
        }
        let mut shots = std::mem::take(&mut self.strip);
        shots.extend(self.current.take());
        let note = self.note();
        self.cancel();
        if shots.is_empty() {
            return Err(SessionError::NotNow);
        }
        let baked: Vec<Raster> = shots.iter().map(|s| render(&s.raster, &s.marks)).collect();
        let mut paths = vec![];
        for (k, (shot, img)) in shots.iter().zip(&baked).enumerate() {
            let png = img.png().map_err(|e| SessionError::Save(e.to_string()))?;
            let title = if shots.len() > 1 { format!("App-Shot {} von {}", k + 1, shots.len()) } else { "App-Shot".to_string() };
            let title = if shot.ctx.window_title.trim().is_empty() { title } else { format!("{title}: {}", shot.ctx.window_title.trim()) };
            paths.push(sink.save(&title, &note, &png).map_err(SessionError::Save)?);
        }
        let marks: Vec<&[Mark]> = shots.iter().map(|s| s.marks.as_slice()).collect();
        let contexts: Vec<ShotContext> = shots.iter().map(|s| s.ctx.clone()).collect();
        let markdown = markdown(&contexts, &marks, &note, &paths);
        let image = strip_image(&baked);
        sink.copy(&image, &markdown).map_err(SessionError::Save)?;
        Ok(Finished { paths, markdown, image, contexts })
    }
}

/// Mehrere Bilder nebeneinander (oben bündig, 16 px Abstand, dunkler Grund); ein Bild bleibt wie es ist
pub fn strip_image(images: &[Raster]) -> Raster {
    if images.len() == 1 {
        return images[0].clone();
    }
    const GAP: u32 = 16;
    let w = images.iter().map(|i| i.width).sum::<u32>() + GAP * (images.len() as u32).saturating_sub(1);
    let h = images.iter().map(|i| i.height).max().unwrap_or(1);
    let mut out = Raster::filled(w.max(1), h.max(1), [0x0B, 0x0C, 0x10, 0xFF]);
    let mut x0 = 0u32;
    for img in images {
        for y in 0..img.height {
            let src = &img.rgba[(y * img.width * 4) as usize..((y + 1) * img.width * 4) as usize];
            let at = ((y * out.width + x0) * 4) as usize;
            out.rgba[at..at + src.len()].copy_from_slice(src);
        }
        x0 += img.width + GAP;
    }
    out
}

/// Bekannte Agent-Apps: EXE-Name (klein) → Anzeigename
pub const KNOWN: &[(&str, &str)] = &[
    ("t3 code.exe", "T3 Code"),
    ("t3code.exe", "T3 Code"),
    ("t3-code.exe", "T3 Code"),
    ("code.exe", "VS Code"),
    ("code - insiders.exe", "VS Code"),
    ("cursor.exe", "Cursor"),
    ("windsurf.exe", "Windsurf"),
    ("zed.exe", "Zed"),
    ("claude.exe", "Claude"),
    ("codex.exe", "Codex"),
    ("antigravity.exe", "Antigravity"),
    ("windowsterminal.exe", "Terminal"),
    ("wt.exe", "Terminal"),
    ("warp.exe", "Warp"),
    ("wezterm-gui.exe", "WezTerm"),
    ("alacritty.exe", "Alacritty"),
];

/// `C:\\…\\Cursor.exe` → `Cursor`; Browser, Explorer und Tell selbst sind nie ein Agent
pub fn name_for_exe(exe: &str) -> Option<&'static str> {
    let name = exe_name(exe);
    KNOWN.iter().find(|(e, _)| *e == name).map(|(_, n)| *n)
}

fn app_label(ctx: &ShotContext) -> String {
    let exe = ctx.exe.as_deref().map(exe_name).unwrap_or_default();
    name_for_exe(&exe).map(str::to_string).unwrap_or_else(|| exe.trim_end_matches(".exe").to_string())
}

/// Strukturierte Notiz für Mensch und Coding-Agent: je Bild App, Fenster, Datei und Markierungen, danach die Notiz
pub fn markdown(contexts: &[ShotContext], marks: &[&[Mark]], note: &str, paths: &[PathBuf]) -> String {
    let mut md = String::from("## App-Shot\n\n");
    for (k, ctx) in contexts.iter().enumerate() {
        if contexts.len() > 1 {
            md.push_str(&format!("### Bild {}\n\n", k + 1));
        }
        let app = app_label(ctx);
        if !app.is_empty() {
            md.push_str(&format!("- App: {app}\n"));
        }
        let title = ctx.window_title.replace(['\r', '\n'], " ");
        if !title.trim().is_empty() {
            md.push_str(&format!("- Fenster: {}\n", title.trim()));
        }
        if let Some(p) = paths.get(k) {
            md.push_str(&format!("- Bild: {}\n", p.display()));
        }
        let list: Vec<String> = marks.get(k).map(|m| m.iter().map(Mark::describe).collect()).unwrap_or_default();
        if !list.is_empty() {
            md.push_str(&format!("- Markiert: {}\n", list.join("; ")));
        }
        md.push('\n');
    }
    if !note.trim().is_empty() {
        md.push_str(&format!("### Notiz\n\n{}\n", note.trim()));
    }
    md
}

// ---------------------------------------------------------------------------------------------------------------------
// Windows: Ablauf der Taste
// ---------------------------------------------------------------------------------------------------------------------

/// Gehört eine Sprachnotiz noch zu dieser Sitzung? Die Marke wird beim Start der Notiz vergeben (Overlay offen) und
/// wechselt, sobald die Sitzung endet: eine verspätete Notiz eines verworfenen App-Shots landet nie im nächsten.
pub fn voice_belongs(token: u64, current: u64) -> bool {
    token == current
}
