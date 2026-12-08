//! Pixel der Anzeige, plattformneutral (tiny-skia + ab_glyph, reines Rust): das Tell-Signet (`TellMark`, Apfel + Stiel +
//! Pfeil im 45°-Schuss) in allen Zuständen, die Obsidian-Pille mit Waveform, Text und Schatten, die Tray-Symbole und die
//! Offscreen-Bögen für `tell win-render-hud`. Geometrie und Werte sind 1:1 aus Tell macOS (`TellMark.swift`, `HUD.swift`,
//! `DesignTokens.swift`) übernommen. Ausgabe ist eine `Pixmap` mit vormultipliziertem Alpha; `win::ui` reicht sie per
//! `UpdateLayeredWindow` an Windows weiter, die Tests und der Renderer schreiben PNG.

use crate::hud::{self, AudioState, PillStyle, TrayState};
use ab_glyph::{Font, FontVec, GlyphId, PxScale, VariableFont};
use std::path::{Path as FsPath, PathBuf};
use std::sync::OnceLock;
use tiny_skia::{
    BlendMode, Color, FillRule, GradientStop, LineCap, LineJoin, LinearGradient, Mask, Paint, Path, PathBuilder, Pixmap, PixmapPaint, Point, RadialGradient,
    Rect as SkRect, Shader, SpreadMode, Stroke, Transform,
};

// MARK: Farben (DesignTokens.swift)

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Rgb(pub u8, pub u8, pub u8);

pub const VERMILION: Rgb = Rgb(0xFF, 0x52, 0x32);
pub const VERMILION_BRIGHT: Rgb = Rgb(0xFF, 0x74, 0x48);
pub const IVORY: Rgb = Rgb(0xF4, 0xEF, 0xE6);
pub const WARNING: Rgb = Rgb(0xFF, 0x9F, 0x0A);
pub const PILL_TOP: Rgb = Rgb(0x1B, 0x1D, 0x24);
pub const PILL_BOTTOM: Rgb = Rgb(0x0B, 0x0C, 0x10);
pub const PLATINUM_BOTTOM: Rgb = Rgb(0xD4, 0xD8, 0xE1);
pub const WHITE: Rgb = Rgb(0xFF, 0xFF, 0xFF);
pub const BLACK: Rgb = Rgb(0, 0, 0);
/// Tinte auf hellem Grund (Tray bei heller Taskleiste)
pub const INK_LIGHT: Rgb = Rgb(0x1D, 0x1D, 0x1F);
pub const PILL_OPACITY: f32 = 0.90;

fn col(c: Rgb, a: f32) -> Color {
    Color::from_rgba(c.0 as f32 / 255.0, c.1 as f32 / 255.0, c.2 as f32 / 255.0, a.clamp(0.0, 1.0)).unwrap_or(Color::TRANSPARENT)
}

fn solid(c: Color) -> Paint<'static> {
    let mut p = Paint::default();
    p.set_color(c);
    p.anti_alias = true;
    p
}

fn shader_paint(shader: Shader<'static>) -> Paint<'static> {
    Paint { shader, anti_alias: true, ..Default::default() }
}

fn stroke(width: f32, cap: LineCap) -> Stroke {
    Stroke { width, line_cap: cap, line_join: LineJoin::Round, ..Default::default() }
}

// MARK: TellMark-Geometrie (18-Einheiten-Raster, y nach unten)

pub mod mark {
    use std::f32::consts::FRAC_1_SQRT_2;
    use tiny_skia::{Path, PathBuilder};

    /// Flugrichtung (45°, ↗) und Querachse (↘)
    pub const DIRECTION: (f32, f32) = (FRAC_1_SQRT_2, -FRAC_1_SQRT_2);
    const ACROSS: (f32, f32) = (FRAC_1_SQRT_2, FRAC_1_SQRT_2);
    /// Achse des Apfels; der Pfeil läuft auf x + y = 18 durch die Apfelmitte
    const CX: f32 = 8.4;
    const CY: f32 = 9.6;
    /// Apfel + Stiel um (CX, CY) verkleinert
    const APPLE_SCALE: f32 = 0.9;
    /// Pfeilspitze und Ende der Finne (Ruhelage)
    pub const TIP: (f32, f32) = (17.2, 0.8);
    pub const TAIL: (f32, f32) = (1.15, 16.85);
    const HEAD_LENGTH: f32 = 4.0;
    const HEAD_HALF: f32 = 2.0;
    const HEAD_NOTCH: f32 = 0.6;
    const FIN_SPAN: f32 = 1.45;
    const FIN_LENGTH: f32 = 2.5;
    /// Gespannter Bogen (`TellStateMark.drawBack`): Pfeil 1,5 Einheiten zurück
    pub const DRAW_BACK: f32 = 1.5;
    /// Freistellung des Pfeils um den Apfel (Strichbreite der ausgestanzten Kontur)
    pub const CLEARANCE: f32 = 2.6;

    pub fn along(p: (f32, f32), t: f32, s: f32) -> (f32, f32) {
        (p.0 + DIRECTION.0 * t + ACROSS.0 * s, p.1 + DIRECTION.1 * t + ACROSS.1 * s)
    }

    fn pt(x: f32, y: f32) -> (f32, f32) {
        (CX + x * APPLE_SCALE, CY + (y - CY) * APPLE_SCALE)
    }

    /// rechte Hälfte (Ziel, Kontrollpunkt 1, Kontrollpunkt 2), vermessen am 1024er-Master
    type Segment = ((f32, f32), (f32, f32), (f32, f32));
    const RIGHT: [Segment; 5] = [
        ((2.95, 4.05), (0.8, 4.2), (1.8, 3.95)),
        ((6.05, 8.3), (5.0, 4.15), (6.1, 5.9)),
        ((4.6, 13.8), (6.05, 10.6), (5.5, 12.6)),
        ((1.9, 15.25), (3.8, 14.9), (2.8, 15.25)),
        ((0.0, 14.85), (1.1, 15.25), (0.5, 14.85)),
    ];

    /// Apfelkörper: breite Schultern, mittige Kerbe oben, zwei sanfte Backen unten (gespiegelt um CX)
    pub fn apple() -> Path {
        let r = |p: (f32, f32)| pt(p.0, p.1);
        let l = |p: (f32, f32)| pt(-p.0, p.1);
        let mut pb = PathBuilder::new();
        let start = r((0.0, 4.85));
        pb.move_to(start.0, start.1);
        for (to, c1, c2) in RIGHT {
            let (a, b, c) = (r(c1), r(c2), r(to));
            pb.cubic_to(a.0, a.1, b.0, b.1, c.0, c.1);
        }
        let mut starts = vec![(0.0, 4.85)];
        starts.extend(RIGHT.iter().map(|r| r.0));
        for i in (0..RIGHT.len()).rev() {
            let (_, c1, c2) = RIGHT[i];
            let (a, b, c) = (l(c2), l(c1), l(starts[i]));
            pb.cubic_to(a.0, a.1, b.0, b.1, c.0, c.1);
        }
        pb.close();
        pb.finish().expect("Apfel")
    }

    /// Stiel: wächst senkrecht aus der Kerbe und biegt kräftig nach rechts (Strich 1,6, runde Enden)
    pub fn stem() -> Path {
        let mut pb = PathBuilder::new();
        let (a, b, c, d) = (pt(0.0, 5.1), pt(-0.1, 3.3), pt(0.55, 1.8), pt(1.9, 1.3));
        pb.move_to(a.0, a.1);
        pb.cubic_to(b.0, b.1, c.0, c.1, d.0, d.1);
        pb.finish().expect("Stiel")
    }

    /// Schaft von der Finne bis in die Spitze (als Linie, wird mit der Schaftbreite gestrichen)
    pub fn shaft(shift: f32) -> Path {
        let a = along(TAIL, 0.9 - shift, 0.0);
        let b = along(TIP, -HEAD_LENGTH + HEAD_NOTCH + 0.2 - shift, 0.0);
        let mut pb = PathBuilder::new();
        pb.move_to(a.0, a.1);
        pb.line_to(b.0, b.1);
        pb.finish().expect("Schaft")
    }

    fn polygon(pb: &mut PathBuilder, pts: &[(f32, f32)]) {
        pb.move_to(pts[0].0, pts[0].1);
        for p in &pts[1..] {
            pb.line_to(p.0, p.1);
        }
        pb.close();
    }

    /// Spitze und Finne (zwei nach hinten gepfeilte Flügel) als Flächen
    pub fn head_and_fletching(shift: f32) -> Path {
        let mut pb = PathBuilder::new();
        let t = along(TIP, -shift, 0.0);
        let base = along(TIP, -HEAD_LENGTH - shift, 0.0);
        polygon(&mut pb, &[t, along(base, 0.0, HEAD_HALF), along(base, HEAD_NOTCH, 0.0), along(base, 0.0, -HEAD_HALF)]);
        let e = along(TAIL, -shift, 0.0);
        for side in [1.0, -1.0] {
            polygon(&mut pb, &[along(e, FIN_LENGTH, 0.0), along(e, FIN_LENGTH * 0.5, side * FIN_SPAN), along(e, -0.05, side * FIN_SPAN), along(e, 0.6, 0.0)]);
        }
        pb.finish().expect("Spitze")
    }

    /// Umrandung des Apfels in Einheiten (links, oben, rechts, unten)
    pub fn apple_bounds() -> (f32, f32, f32, f32) {
        let b = apple().bounds();
        (b.left(), b.top(), b.right(), b.bottom())
    }
}

// MARK: Signet zeichnen

/// Wie der Apfel gefüllt ist
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum AppleFill {
    /// nur Kontur (Strichbreite in Einheiten)
    Outline(Color, f32),
    Solid(Color),
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct ArrowSpec {
    pub color: Color,
    /// zurück entlang der Flugrichtung (Einheiten)
    pub shift: f32,
    pub width: f32,
    pub alpha: f32,
}

/// Ein Bild des Signets (beliebiger Zustand, beliebige Animationszeit)
#[derive(Debug, Clone, PartialEq)]
pub struct MarkSpec {
    pub apple: AppleFill,
    pub stem: Color,
    /// Pfeile von hinten nach vorn (Geister zuerst)
    pub arrows: Vec<ArrowSpec>,
    /// Pfeil schwingt nach dem Treffer um den Apfel (Grad)
    pub twang: f32,
    /// Glanzkante 0…1 (läuft einmal über den Apfel)
    pub sheen: Option<f32>,
    /// ganzes Signet um die Mitte skaliert (Atmen)
    pub scale: f32,
    /// Apfel: Drehung (Grad), Skalierung x/y um die Unterkante (Treffer-Federn)
    pub apple_rot: f32,
    pub apple_sx: f32,
    pub apple_sy: f32,
    /// Ring-Puls: Radius (Einheiten), Deckkraft, Strichbreite
    pub ring: Option<(f32, f32, f32)>,
    /// Saftspritzer: x, y, Radius (Einheiten), Deckkraft
    pub droplets: Vec<(f32, f32, f32, f32)>,
    pub opacity: f32,
}

/// Zustände des Apfels (T1, „der Apfel ist der Zustand“)
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum MarkState {
    /// Umriss, Elfenbein 45 %: Fehler, kein Signal
    Cold,
    /// Elfenbein, Pfeil gespannt: Taste unten, noch kein Audio
    Ready,
    /// Vermilion, atmet mit dem Pegel; `fly` = Sekunden seit dem ersten echten Audio (Pfeil schießt herein)
    Listening { level: f32, fly: Option<f64> },
    /// Vermilion mit Glanzkante (0…1)
    Processing { sheen: f32 },
    /// Treffer-Animation zur Zeit `t` (s); ab ~0,9 s Endbild
    Hit { t: f64 },
}

impl MarkSpec {
    fn base(apple: AppleFill, stem: Color) -> Self {
        MarkSpec { apple, stem, arrows: vec![], twang: 0.0, sheen: None, scale: 1.0, apple_rot: 0.0, apple_sx: 1.0, apple_sy: 1.0, ring: None, droplets: vec![], opacity: 1.0 }
    }

    /// Signet in der Pille (auf Obsidian, Tinte Elfenbein)
    pub fn pill(state: MarkState) -> Self {
        let ivory = col(IVORY, 1.0);
        let verm = col(VERMILION, 1.0);
        let back = mark::DRAW_BACK;
        match state {
            MarkState::Cold => {
                let dim = col(IVORY, 0.45);
                let mut m = Self::base(AppleFill::Outline(dim, 1.2), dim);
                m.arrows.push(ArrowSpec { color: ivory, shift: 0.0, width: 1.3, alpha: 0.45 });
                m
            }
            MarkState::Ready => {
                let mut m = Self::base(AppleFill::Solid(ivory), ivory);
                m.arrows.push(ArrowSpec { color: ivory, shift: back, width: 1.6, alpha: 1.0 });
                m
            }
            MarkState::Listening { level, fly } => {
                let mut m = Self::base(AppleFill::Solid(verm), ivory);
                m.scale = 1.0 + 0.06 * level.clamp(0.0, 1.0);
                match fly {
                    Some(t) if t < 0.6 => {
                        // Start-Animation: der Pfeil schießt einmal durch den Apfel und rastet gespannt ein
                        let f = (t / HIT_IMPACT).clamp(0.0, 1.0);
                        let shift = back + (1.0 - hud::ease_out_cubic(f)) as f32 * 30.0;
                        if f < 1.0 {
                            m.arrows.push(ArrowSpec { color: ivory, shift: shift + 5.0, width: 1.6, alpha: 0.30 * (1.0 - f as f32) });
                            m.arrows.push(ArrowSpec { color: ivory, shift: shift + 10.0, width: 1.6, alpha: 0.14 * (1.0 - f as f32) });
                        }
                        m.arrows.push(ArrowSpec { color: ivory, shift, width: 1.6, alpha: (f as f32 * 4.0).min(1.0) });
                        let w = (t - HIT_IMPACT).max(0.0);
                        if t >= HIT_IMPACT {
                            m.twang = ((w * std::f64::consts::PI * 16.0).sin() * (-9.0 * w).exp() * 5.0) as f32;
                        }
                    }
                    _ => m.arrows.push(ArrowSpec { color: ivory, shift: back, width: 1.6, alpha: 1.0 }),
                }
                m
            }
            MarkState::Processing { sheen } => {
                let mut m = Self::base(AppleFill::Solid(verm), ivory);
                m.arrows.push(ArrowSpec { color: ivory, shift: back, width: 1.6, alpha: 1.0 });
                m.sheen = Some(sheen);
                m
            }
            MarkState::Hit { t } => hit(t),
        }
    }

    /// Tray-Symbol: Tinte nach Taskleiste (hell: Tinte dunkel, dunkel: Elfenbein)
    pub fn tray(state: TrayState, light_taskbar: bool) -> Self {
        let ink = if light_taskbar { col(INK_LIGHT, 1.0) } else { col(IVORY, 1.0) };
        let verm = col(VERMILION, 1.0);
        match state {
            // Ruhe: monochromer Umriss (`TellMark.drawOutline`)
            TrayState::Idle => {
                let mut m = Self::base(AppleFill::Outline(ink, 1.25), ink);
                m.arrows.push(ArrowSpec { color: ink, shift: 0.0, width: 1.4, alpha: 1.0 });
                m
            }
            // Aufnahme: Apfel Signal-Vermilion, Pfeil und Stiel in Label-Farbe (`TellMark.draw`)
            TrayState::Recording | TrayState::Busy => {
                let mut m = Self::base(AppleFill::Solid(verm), ink);
                m.arrows.push(ArrowSpec { color: ink, shift: 0.0, width: 1.6, alpha: 1.0 });
                if state == TrayState::Busy {
                    m.sheen = Some(0.42);
                }
                m
            }
        }
    }
}

/// Zeitpunkt, an dem der Pfeil den Apfel trifft (`TellHitCanvas.impact`)
pub const HIT_IMPACT: f64 = 0.24;

/// Ein Bild der Treffer-Animation (`TellHitCanvas`) zur Zeit `t`
fn hit(t: f64) -> MarkSpec {
    let ivory = col(IVORY, 1.0);
    let verm = col(VERMILION, 1.0);
    let mut m = MarkSpec::base(AppleFill::Solid(verm), ivory);
    let fly = (t / HIT_IMPACT).clamp(0.0, 1.0);
    let ease = hud::ease_out_cubic(fly);
    let shift = ((1.0 - ease) * 30.0) as f32;
    let w = (t - HIT_IMPACT).max(0.0);
    let hit = if t >= HIT_IMPACT { 1.0 } else { 0.0 };
    let decay = (-6.5 * w).exp() * hit;
    m.twang = ((w * std::f64::consts::PI * 16.0).sin() * (-9.0 * w).exp() * hit * 5.0) as f32;
    if t > 0.0 {
        if fly < 1.0 {
            m.arrows.push(ArrowSpec { color: ivory, shift: shift + 5.0, width: 1.6, alpha: 0.30 * (1.0 - fly as f32) });
            m.arrows.push(ArrowSpec { color: ivory, shift: shift + 10.0, width: 1.6, alpha: 0.14 * (1.0 - fly as f32) });
        }
        m.arrows.push(ArrowSpec { color: ivory, shift, width: 1.6, alpha: (fly as f32 * 4.0).min(1.0) });
    }
    let rp = (w / 0.38).clamp(0.0, 1.0);
    if hit > 0.0 && rp < 1.0 {
        let r = 7.0 + 5.5 * (1.0 - (1.0 - rp).powi(3));
        m.ring = Some((r as f32, (0.75 * (1.0 - rp)) as f32, (1.1 * (1.0 - rp)) as f32 + 0.3));
    }
    let dp = (w / 0.42).clamp(0.0, 1.0);
    if hit > 0.0 && dp < 1.0 {
        let tt = dp * 0.42;
        for (vx, vy, r) in [(1.0, -0.55, 1.0), (0.35, -1.0, 0.8), (1.15, 0.15, 0.7)] {
            let x = 12.5 + vx * 26.0 * tt;
            let y = 5.5 + vy * 26.0 * tt + 40.0 * tt * tt;
            m.droplets.push((x as f32, y as f32, (r * (1.0 - dp)) as f32, (1.0 - dp * dp) as f32));
        }
    }
    let pop = (t / 0.12).clamp(0.0, 1.0);
    let appear = 0.82 + 0.18 * (1.0 - (1.0 - pop).powi(3));
    let wobble = (w * std::f64::consts::PI * 9.0).sin() * decay;
    m.apple_rot = (-10.0 * wobble) as f32;
    m.apple_sx = (appear * (1.0 + 0.12 * decay)) as f32;
    m.apple_sy = (appear * (1.0 - 0.10 * decay)) as f32;
    m
}

fn fill_arrow(pm: &mut Pixmap, shift: f32, width: f32, color: Color, t: Transform) {
    let paint = solid(color);
    pm.stroke_path(&mark::shaft(shift), &paint, &stroke(width, LineCap::Butt), t, None);
    pm.fill_path(&mark::head_and_fletching(shift), &paint, FillRule::Winding, t, None);
}

/// Signet mit linker oberer Ecke `(x, y)` (Pixel) und Kantenlänge `size` (Pixel) auf `dst` zeichnen
pub fn draw_mark(dst: &mut Pixmap, x: f32, y: f32, size: f32, spec: &MarkSpec) {
    let u = size / 18.0;
    // Zeichenfläche wie `TellHitCanvas`: 22 Einheiten links, 6 oben/unten zusätzlich, rechts Platz für Spritzer
    let (pad_l, pad_r, pad_v) = (22.0, 10.0, 6.0);
    let ox = (x - pad_l * u).floor();
    let oy = (y - pad_v * u).floor();
    let w = ((18.0 + pad_l + pad_r) * u).ceil() as u32 + 2;
    let h = ((18.0 + 2.0 * pad_v) * u).ceil() as u32 + 2;
    let Some(mut local) = Pixmap::new(w, h) else { return };
    let base = Transform::from_row(u, 0.0, 0.0, u, x - ox, y - oy);
    let t = base.pre_translate(9.0, 9.0).pre_scale(spec.scale, spec.scale).pre_translate(-9.0, -9.0);
    let apple = mark::apple();
    let (bl, bt, br, bb) = mark::apple_bounds();
    let (bcx, bcy) = ((bl + br) / 2.0, (bt + bb) / 2.0);

    for a in &spec.arrows {
        if a.alpha <= 0.0 {
            continue;
        }
        let Some(mut layer) = Pixmap::new(w, h) else { continue };
        let ta = t.pre_translate(bcx, bcy).pre_rotate(spec.twang).pre_translate(-bcx, -bcy);
        fill_arrow(&mut layer, a.shift, a.width, a.color, ta);
        // Freistellung: Apfel + 1,3 Einheiten Rand aus dem Pfeil ausstanzen
        let mut clear = Paint { blend_mode: BlendMode::Clear, anti_alias: true, ..Default::default() };
        clear.set_color(Color::BLACK);
        layer.fill_path(&apple, &clear, FillRule::Winding, t, None);
        layer.stroke_path(&apple, &clear, &stroke(mark::CLEARANCE, LineCap::Round), t, None);
        local.draw_pixmap(0, 0, layer.as_ref(), &PixmapPaint { opacity: a.alpha, ..Default::default() }, Transform::identity(), None);
    }

    let tp = t.pre_translate(bcx, bb).pre_rotate(spec.apple_rot).pre_scale(spec.apple_sx, spec.apple_sy).pre_translate(-bcx, -bb);
    match spec.apple {
        AppleFill::Solid(c) => local.fill_path(&apple, &solid(c), FillRule::Winding, tp, None),
        AppleFill::Outline(c, width) => local.stroke_path(&apple, &solid(c), &stroke(width, LineCap::Round), tp, None),
    }
    if let Some(s) = spec.sheen {
        if let Some(mut mask) = Mask::new(w, h) {
            mask.fill_path(&apple, FillRule::Winding, true, tp);
            let bw = br - bl;
            let x0 = bl - bw * 0.6 + bw * 2.2 * s.clamp(0.0, 1.0);
            let band = bw * 0.45;
            let stops = vec![
                GradientStop::new(0.0, col(WHITE, 0.0)),
                GradientStop::new(0.5, col(WHITE, 0.55)),
                GradientStop::new(1.0, col(WHITE, 0.0)),
            ];
            if let (Some(shader), Some(rect)) = (
                LinearGradient::new(Point::from_xy(x0, 0.0), Point::from_xy(x0 + band, 0.0), stops, SpreadMode::Pad, Transform::identity()),
                SkRect::from_xywh(x0, bt - 1.0, band, bb - bt + 2.0),
            ) {
                local.fill_rect(rect, &shader_paint(shader), tp, Some(&mask));
            }
        }
    }
    local.stroke_path(&mark::stem(), &solid(spec.stem), &stroke(1.6, LineCap::Round), tp, None);
    if let Some((r, a, width)) = spec.ring {
        if let Some(circle) = PathBuilder::from_circle(bcx, bcy, r) {
            local.stroke_path(&circle, &solid(col(VERMILION, a)), &stroke(width, LineCap::Round), t, None);
        }
    }
    for &(dx, dy, r, a) in &spec.droplets {
        if r > 0.01 {
            if let Some(circle) = PathBuilder::from_circle(dx, dy, r) {
                local.fill_path(&circle, &solid(col(VERMILION, a)), FillRule::Winding, t, None);
            }
        }
    }
    dst.draw_pixmap(ox as i32, oy as i32, local.as_ref(), &PixmapPaint { opacity: spec.opacity, ..Default::default() }, Transform::identity(), None);
}

/// Tray-Symbol in Kantenlänge `size` (Pixel)
pub fn tray_icon(size: u32, state: TrayState, light_taskbar: bool) -> Pixmap {
    let mut pm = Pixmap::new(size.max(1), size.max(1)).expect("Größe > 0");
    draw_mark(&mut pm, 0.0, 0.0, size as f32, &MarkSpec::tray(state, light_taskbar));
    pm
}

// MARK: Schrift

struct Typeface {
    font: FontVec,
}

fn font_candidates() -> Vec<(PathBuf, u32)> {
    let mut v = Vec::new();
    if let Some(dir) = std::env::var_os("TELL_HUD_FONT") {
        v.push((PathBuf::from(dir), 0));
    }
    let windir = std::env::var_os("WINDIR").map(PathBuf::from).unwrap_or_else(|| PathBuf::from(r"C:\Windows"));
    let fonts = windir.join("Fonts");
    // Windows 11: Segoe UI Variable (wght-Achse); Windows 10: Segoe UI Semibold, sonst Segoe UI
    for f in ["SegUIVar.ttf", "seguisb.ttf", "segoeui.ttf"] {
        v.push((fonts.join(f), 0));
    }
    // macOS (Offscreen-Render auf dem Mac): SF Pro als variable Systemschrift, sonst Helvetica Neue Medium
    v.push((PathBuf::from("/System/Library/Fonts/SFNS.ttf"), 0));
    v.push((PathBuf::from("/System/Library/Fonts/HelveticaNeue.ttc"), 10));
    // Linux
    for f in ["/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf", "/usr/share/fonts/dejavu/DejaVuSans.ttf", "/usr/share/fonts/TTF/DejaVuSans.ttf"] {
        v.push((PathBuf::from(f), 0));
    }
    v
}

fn load_typeface() -> Option<Typeface> {
    for (path, index) in font_candidates() {
        let Ok(data) = std::fs::read(&path) else { continue };
        let font = FontVec::try_from_vec_and_index(data.clone(), index).or_else(|_| FontVec::try_from_vec_and_index(data, 0));
        let Ok(mut font) = font else { continue };
        // `.medium` wie auf dem Mac; bei festen Schnitten wirkungslos
        font.set_variation(b"wght", 600.0);
        font.set_variation(b"opsz", 12.0);
        return Some(Typeface { font });
    }
    None
}

fn typeface() -> Option<&'static Typeface> {
    static T: OnceLock<Option<Typeface>> = OnceLock::new();
    T.get_or_init(load_typeface).as_ref()
}

/// Ist eine Schrift geladen? (Ohne Schrift zeichnet die Pille alles außer Text.)
pub fn has_font() -> bool {
    typeface().is_some()
}

fn px_scale(font: &FontVec, size_px: f32) -> PxScale {
    let upem = font.units_per_em().unwrap_or(1000.0);
    PxScale::from(size_px * font.height_unscaled() / upem)
}

/// Text-Layout: Glyphen mit x-Position relativ zum Textanfang
fn layout(font: &FontVec, text: &str, size_px: f32, tabular: bool) -> (Vec<(GlyphId, f32, f32)>, f32) {
    let upem = font.units_per_em().unwrap_or(1000.0);
    let k = size_px / upem;
    let digit = if tabular { "0123456789".chars().map(|c| font.h_advance_unscaled(font.glyph_id(c))).fold(0.0, f32::max) * k } else { 0.0 };
    let mut out = Vec::new();
    let mut x = 0.0;
    let mut prev: Option<GlyphId> = None;
    for c in text.chars() {
        let id = font.glyph_id(c);
        let adv = font.h_advance_unscaled(id) * k;
        if tabular && c.is_ascii_digit() {
            out.push((id, x + (digit - adv) / 2.0, adv));
            x += digit;
        } else {
            if let Some(p) = prev {
                x += font.kern_unscaled(p, id) * k;
            }
            out.push((id, x, adv));
            x += adv;
        }
        prev = Some(id);
    }
    (out, x)
}

/// Breite eines Texts in Pixeln
pub fn text_width(text: &str, size_px: f32, tabular: bool) -> f32 {
    match typeface() {
        Some(t) => layout(&t.font, text, size_px, tabular).1,
        None => text.chars().count() as f32 * size_px * 0.55,
    }
}

/// (Oberlänge, Unterlänge als positive Zahl) in Pixeln
fn metrics(size_px: f32) -> (f32, f32) {
    match typeface() {
        Some(t) => {
            let upem = t.font.units_per_em().unwrap_or(1000.0);
            (t.font.ascent_unscaled() / upem * size_px, -t.font.descent_unscaled() / upem * size_px)
        }
        None => (size_px * 0.95, size_px * 0.25),
    }
}

/// Grundlinie, auf der ein Text vertikal mittig zu `center_y` sitzt (Versalhöhe mittig, wie SF in der Pille)
fn baseline_for(center_y: f32, size_px: f32) -> f32 {
    let (a, d) = metrics(size_px);
    // Mitte der Zeilenbox, leicht zur Versalhöhe hin korrigiert
    center_y + (a - d) / 2.0 - size_px * 0.06
}

/// Text mit Grundlinie `baseline` ab `x` zeichnen (Pixel, Farbe mit Deckkraft)
#[allow(clippy::too_many_arguments)]
pub fn draw_text(pm: &mut Pixmap, text: &str, x: f32, baseline: f32, size_px: f32, color: Rgb, alpha: f32, tabular: bool) {
    let Some(t) = typeface() else { return };
    let (glyphs, _) = layout(&t.font, text, size_px, tabular);
    let scale = px_scale(&t.font, size_px);
    let (w, h) = (pm.width() as i32, pm.height() as i32);
    let pixels = pm.pixels_mut();
    for (id, gx, _) in glyphs {
        let glyph = id.with_scale_and_position(scale, ab_glyph::point(x + gx, baseline));
        let Some(outlined) = t.font.outline_glyph(glyph) else { continue };
        let b = outlined.px_bounds();
        outlined.draw(|px, py, c| {
            let (ix, iy) = (b.min.x as i32 + px as i32, b.min.y as i32 + py as i32);
            if ix < 0 || iy < 0 || ix >= w || iy >= h {
                return;
            }
            let a = (c.clamp(0.0, 1.0).powf(0.9)) * alpha;
            blend_pixel(&mut pixels[(iy * w + ix) as usize], color, a);
        });
    }
}

fn blend_pixel(p: &mut tiny_skia::PremultipliedColorU8, c: Rgb, a: f32) {
    if a <= 0.0 {
        return;
    }
    let inv = 1.0 - a;
    let mix = |src: u8, dst: u8| (src as f32 * a + dst as f32 * inv).round().clamp(0.0, 255.0) as u8;
    let na = (255.0 * a + p.alpha() as f32 * inv).round().clamp(0.0, 255.0) as u8;
    let (r, g, b) = (mix(c.0, p.red()), mix(c.1, p.green()), mix(c.2, p.blue()));
    if let Some(v) = tiny_skia::PremultipliedColorU8::from_rgba(r.min(na), g.min(na), b.min(na), na) {
        *p = v;
    }
}

// MARK: Unschärfe (Schatten, Glühen)

fn boxes_for_gauss(sigma: f32, n: usize) -> Vec<usize> {
    let w_ideal = ((12.0 * sigma * sigma / n as f32) + 1.0).sqrt();
    let mut wl = w_ideal.floor() as i32;
    if wl % 2 == 0 {
        wl -= 1;
    }
    let wu = wl + 2;
    let m_ideal = (12.0 * sigma * sigma - (n as i32 * wl * wl) as f32 - 4.0 * n as f32 * wl as f32 - 3.0 * n as f32) / (-4.0 * wl as f32 - 4.0);
    let m = m_ideal.round() as i32;
    (0..n as i32).map(|i| if i < m { wl.max(1) as usize } else { wu.max(1) as usize }).collect()
}

fn box_pass(src: &[f32], dst: &mut [f32], w: usize, h: usize, r: usize, horizontal: bool) {
    let (len, lines) = if horizontal { (w, h) } else { (h, w) };
    let idx = |line: usize, i: usize| if horizontal { line * w + i } else { i * w + line };
    let norm = 1.0 / (2 * r + 1) as f32;
    for line in 0..lines {
        let mut acc = 0.0f32;
        for i in 0..=r.min(len.saturating_sub(1)) {
            acc += src[idx(line, i)];
        }
        for i in 0..len {
            dst[idx(line, i)] = acc * norm;
            let add = i + r + 1;
            if add < len {
                acc += src[idx(line, add)];
            }
            if i >= r {
                acc -= src[idx(line, i - r)];
            }
        }
    }
}

/// Gaußsche Unschärfe (drei Kastenfilter) auf einem Alpha-Puffer
pub fn blur(buf: &mut [f32], w: usize, h: usize, sigma: f32) {
    if sigma < 0.3 || w == 0 || h == 0 {
        return;
    }
    let mut tmp = vec![0.0f32; buf.len()];
    for b in boxes_for_gauss(sigma, 3) {
        let r = (b - 1) / 2;
        box_pass(buf, &mut tmp, w, h, r, true);
        box_pass(&tmp, buf, w, h, r, false);
    }
}

fn alpha_of(pm: &Pixmap) -> Vec<f32> {
    pm.pixels().iter().map(|p| p.alpha() as f32 / 255.0).collect()
}

/// Einfarbige Fläche mit Deckkraft aus `alpha` (gleich groß wie `dst`) per Source-over auftragen
fn composite_alpha(dst: &mut Pixmap, alpha: &[f32], color: Rgb, opacity: f32, dy: i32, clip: Option<&Mask>) {
    let (w, h) = (dst.width() as i32, dst.height() as i32);
    let clip = clip.map(|m| m.data().to_vec());
    let px = dst.pixels_mut();
    for y in 0..h {
        let sy = y - dy;
        if sy < 0 || sy >= h {
            continue;
        }
        for x in 0..w {
            let mut a = alpha[(sy * w + x) as usize] * opacity;
            if let Some(c) = &clip {
                a *= c[(y * w + x) as usize] as f32 / 255.0;
            }
            if a > 0.001 {
                blend_pixel(&mut px[(y * w + x) as usize], color, a.min(1.0));
            }
        }
    }
}

// MARK: Pille

/// Was die Pille zeigt
#[derive(Debug, Clone, PartialEq)]
pub enum PillContent {
    /// Aufnahme: Signet nach Audio-Wahrheit, Waveform (oder orange Störzeile), Timer ab 5 s; `fly` = Sekunden seit dem
    /// ersten echten Audio (Start-Animation)
    Recording { elapsed: f64, audio: AudioState, fly: Option<f64> },
    /// Verarbeitung: Glanzkante über dem Apfel, das Wort erst nach der Verzögerung
    Processing { sheen: f32, label: Option<String> },
    /// Treffer + „Eingefügt“/„Gesendet“ zur Animationszeit `t`
    Hit { label: String, t: f64 },
    /// Hinweis mit Handlungsbedarf (Warndreieck, Zeile in Weiß)
    Warning { text: String },
    /// ruhige Bestätigung / Info (bereites Signet, Zeile in Weiß)
    Info { text: String },
    /// Vorschau aus den Einstellungen: Griff, Beispielwelle, „Ziehen zum Andocken“
    Preview,
}

/// Alles, was ein Bild der Pille braucht
#[derive(Debug, Clone, PartialEq)]
pub struct PillScene {
    pub style: PillStyle,
    pub content: PillContent,
    /// voller Pegelverlauf (18 Balken)
    pub levels: Vec<f32>,
    pub hovering: bool,
}

/// Rand um die Kapsel für Schatten und Unterlicht (dp)
pub const CANVAS_PAD: f32 = 28.0;
/// Breiteste Zeile in der Pille, danach Umbruch (dp)
pub const MAX_TEXT_DP: f32 = 420.0;

#[derive(Debug, Clone, PartialEq)]
enum Item {
    Mark(MarkSpec, f32),
    Cancel,
    Wave(Vec<f32>),
    Text { lines: Vec<String>, color: Rgb, alpha: f32, tabular: bool, size: f32 },
    Triangle,
    MicSlash,
    Grip,
}

/// Lage der Kapsel im Bild (Pixel) und wo der Abbrechen-Knopf liegt
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct PillGeometry {
    pub x: f32,
    pub y: f32,
    pub w: f32,
    pub h: f32,
    pub cancel: Option<(f32, f32, f32, f32)>,
}

const LINE_GAP: f32 = 1.25;

fn wrap(text: &str, size_dp: f32, max_dp: f32) -> Vec<String> {
    let mut lines = Vec::new();
    for para in text.split('\n') {
        let mut line = String::new();
        for word in para.split_whitespace() {
            let candidate = if line.is_empty() { word.to_string() } else { format!("{line} {word}") };
            if !line.is_empty() && text_width(&candidate, size_dp, false) > max_dp {
                lines.push(std::mem::take(&mut line));
                line = word.to_string();
            } else {
                line = candidate;
            }
        }
        lines.push(line);
    }
    lines
}

fn items(scene: &PillScene) -> Vec<(Item, f32)> {
    let s = scene.style;
    let fs = s.font_size();
    let text = |t: &str, color: Rgb, alpha: f32| Item::Text { lines: vec![t.to_string()], color, alpha, tabular: false, size: fs };
    let wrapped = |t: &str, reserve: f32| Item::Text { lines: wrap(t, fs, MAX_TEXT_DP - reserve), color: WHITE, alpha: 1.0, tabular: false, size: fs };
    let sp = s.spacing();
    let glow = hud::glow(&scene.levels);
    match &scene.content {
        PillContent::Recording { elapsed, audio, fly } => {
            let mut v = Vec::new();
            if scene.hovering {
                v.push((Item::Cancel, sp));
            } else {
                let state = match audio {
                    AudioState::Live => MarkState::Listening { level: glow, fly: *fly },
                    AudioState::Waiting => MarkState::Ready,
                    _ => MarkState::Cold,
                };
                v.push((Item::Mark(MarkSpec::pill(state), 18.0), sp));
            }
            if let Some(msg) = audio.message() {
                v.push((Item::MicSlash, 5.0));
                v.push((Item::Text { lines: vec![msg.into()], color: WARNING, alpha: 1.0, tabular: false, size: fs }, sp));
            } else {
                let lv = if *audio == AudioState::Live { scene.levels.clone() } else { vec![0.0; scene.levels.len()] };
                v.push((Item::Wave(lv), sp));
            }
            if let Some(t) = hud::timer_text(*elapsed) {
                v.push((Item::Text { lines: vec![t], color: WHITE, alpha: 0.62, tabular: true, size: fs }, sp));
            }
            v
        }
        PillContent::Processing { sheen, label } => {
            let mut v = vec![(Item::Mark(MarkSpec::pill(MarkState::Processing { sheen: *sheen }), 16.0), sp)];
            if let Some(l) = label {
                v.push((text(l, WHITE, 0.92), sp));
            }
            v
        }
        PillContent::Hit { label, t } => {
            let p = ((t - HIT_IMPACT + 0.04) / 0.22).clamp(0.0, 1.0);
            let e = hud::ease_out_cubic(p) as f32;
            vec![(Item::Mark(MarkSpec::pill(MarkState::Hit { t: *t }), 16.0), sp), (text(label, WHITE, e), sp)]
        }
        PillContent::Warning { text: t } => vec![(Item::Triangle, sp), (wrapped(t, 13.0 + sp), sp)],
        PillContent::Info { text: t } => vec![(Item::Mark(MarkSpec::pill(MarkState::Ready), 16.0), sp), (wrapped(t, 16.0 + sp), sp)],
        PillContent::Preview => vec![(Item::Grip, sp), (Item::Wave(scene.levels.clone()), sp), (text("Ziehen zum Andocken", WHITE, 0.85), sp)],
    }
}

fn item_size(item: &Item, style: PillStyle) -> (f32, f32) {
    match item {
        Item::Mark(_, slot) => (*slot, *slot),
        Item::Cancel => (18.0, 18.0),
        Item::Wave(levels) => {
            let n = style.bars().min(levels.len().max(style.bars())) as f32;
            (n * style.bar_width() + (n - 1.0) * style.bar_spacing(), style.bar_max())
        }
        Item::Text { lines, tabular, size, .. } => {
            let w = lines.iter().map(|l| text_width(l, *size, *tabular)).fold(0.0, f32::max);
            (w.ceil(), lines.len() as f32 * size * LINE_GAP)
        }
        Item::Triangle => (13.0, 12.0),
        Item::MicSlash => (11.0, 12.0),
        Item::Grip => (11.0, 12.0),
    }
}

/// Größe der Kapsel in dp (Breite, Höhe)
pub fn pill_size(scene: &PillScene) -> (f32, f32) {
    let s = scene.style;
    let its = items(scene);
    let mut w = 2.0 * s.padding();
    let mut h: f32 = s.height();
    for (i, (it, gap)) in its.iter().enumerate() {
        let (iw, ih) = item_size(it, s);
        w += iw;
        if i + 1 < its.len() {
            w += gap;
        }
        if matches!(it, Item::Text { lines, .. } if lines.len() > 1) {
            // mehrzeilige Hinweise: Zeilen plus 9 dp oben und unten
            h = h.max(ih + 18.0);
        }
    }
    (w.ceil(), h.ceil())
}

fn capsule(x: f32, y: f32, w: f32, h: f32, r: f32) -> Path {
    let r = r.min(h / 2.0).min(w / 2.0);
    let k = 0.552_284_8 * r;
    let mut pb = PathBuilder::new();
    pb.move_to(x + r, y);
    pb.line_to(x + w - r, y);
    pb.cubic_to(x + w - r + k, y, x + w, y + r - k, x + w, y + r);
    pb.line_to(x + w, y + h - r);
    pb.cubic_to(x + w, y + h - r + k, x + w - r + k, y + h, x + w - r, y + h);
    pb.line_to(x + r, y + h);
    pb.cubic_to(x + r - k, y + h, x, y + h - r + k, x, y + h - r);
    pb.line_to(x, y + r);
    pb.cubic_to(x, y + r - k, x + r - k, y, x + r, y);
    pb.close();
    pb.finish().expect("Kapsel")
}

fn shape_alpha(w: u32, h: u32, path: &Path, paint: &Paint, t: Transform) -> Vec<f32> {
    let mut pm = Pixmap::new(w, h).expect("Größe");
    pm.fill_path(path, paint, FillRule::Winding, t, None);
    alpha_of(&pm)
}

fn draw_waveform(pm: &mut Pixmap, levels: &[f32], style: PillStyle, x: f32, cy: f32, k: f32) {
    let bars = hud::center_bars(levels, style.bars());
    let (bw, gap, max) = (style.bar_width() * k, style.bar_spacing() * k, style.bar_max());
    // Glühen der lauten Spitzen (Schatten r 2,5) unter den Balken
    let mut glow = vec![0.0f32; (pm.width() * pm.height()) as usize];
    let mut any = false;
    let rects: Vec<(SkRect, f32)> = bars
        .iter()
        .enumerate()
        .filter_map(|(i, l)| {
            let l = l.clamp(0.0, 1.0);
            let bh = (3.0 + (max - 3.0) * l) * k;
            SkRect::from_xywh(x + i as f32 * (bw + gap), cy - bh / 2.0, bw, bh).map(|r| (r, l))
        })
        .collect();
    for (r, l) in &rects {
        let peak = ((l - 0.55) * 1.8).clamp(0.0, 1.0);
        if peak > 0.0 {
            any = true;
            let path = capsule(r.x(), r.y(), r.width(), r.height(), r.width() / 2.0);
            let a = shape_alpha(pm.width(), pm.height(), &path, &solid(col(BLACK, 1.0)), Transform::identity());
            for (g, v) in glow.iter_mut().zip(a) {
                *g = (*g + v * peak * 0.7).min(1.0);
            }
        }
    }
    if any {
        blur(&mut glow, pm.width() as usize, pm.height() as usize, 1.25 * k);
        composite_alpha(pm, &glow, VERMILION, 1.0, 0, None);
    }
    for (r, l) in rects {
        let path = capsule(r.x(), r.y(), r.width(), r.height(), r.width() / 2.0);
        let o = 0.55 + 0.42 * l;
        let stops = vec![GradientStop::new(0.0, col(WHITE, o)), GradientStop::new(1.0, col(PLATINUM_BOTTOM, o))];
        let paint = match LinearGradient::new(Point::from_xy(0.0, r.top()), Point::from_xy(0.0, r.bottom()), stops, SpreadMode::Pad, Transform::identity()) {
            Some(s) => shader_paint(s),
            None => solid(col(WHITE, o)),
        };
        pm.fill_path(&path, &paint, FillRule::Winding, Transform::identity(), None);
        let peak = ((l - 0.55) * 1.8).clamp(0.0, 1.0);
        if peak > 0.0 {
            pm.fill_path(&path, &solid(col(VERMILION_BRIGHT, peak)), FillRule::Winding, Transform::identity(), None);
        }
    }
}

fn draw_cancel(pm: &mut Pixmap, x: f32, cy: f32, k: f32) {
    let r = 9.0 * k;
    let (cx, c) = (x + r, cy);
    if let Some(circle) = PathBuilder::from_circle(cx, c, r) {
        pm.fill_path(&circle, &solid(col(WHITE, 0.14)), FillRule::Winding, Transform::identity(), None);
    }
    let d = 2.9 * k;
    let mut pb = PathBuilder::new();
    pb.move_to(cx - d, c - d);
    pb.line_to(cx + d, c + d);
    pb.move_to(cx + d, c - d);
    pb.line_to(cx - d, c + d);
    if let Some(p) = pb.finish() {
        pm.stroke_path(&p, &solid(col(WHITE, 0.8)), &stroke(1.5 * k, LineCap::Round), Transform::identity(), None);
    }
}

/// `exclamationmark.triangle.fill` in Warnorange
fn draw_triangle(pm: &mut Pixmap, x: f32, cy: f32, k: f32) {
    let (w, h) = (12.6 * k, 11.2 * k);
    let (l, t) = (x + 0.2 * k, cy - h / 2.0);
    let mut pb = PathBuilder::new();
    pb.move_to(l + w / 2.0, t + 0.9 * k);
    pb.line_to(l + w - 0.9 * k, t + h - 0.8 * k);
    pb.line_to(l + 0.9 * k, t + h - 0.8 * k);
    pb.close();
    if let Some(p) = pb.finish() {
        let paint = solid(col(WARNING, 1.0));
        pm.fill_path(&p, &paint, FillRule::Winding, Transform::identity(), None);
        pm.stroke_path(&p, &paint, &Stroke { width: 1.8 * k, line_join: LineJoin::Round, ..Default::default() }, Transform::identity(), None);
    }
    let ink = solid(col(PILL_BOTTOM, 1.0));
    let mx = l + w / 2.0;
    let mut pb = PathBuilder::new();
    pb.move_to(mx, t + 4.0 * k);
    pb.line_to(mx, t + 7.2 * k);
    if let Some(p) = pb.finish() {
        pm.stroke_path(&p, &ink, &stroke(1.45 * k, LineCap::Round), Transform::identity(), None);
    }
    if let Some(dot) = PathBuilder::from_circle(mx, t + 9.0 * k, 0.8 * k) {
        pm.fill_path(&dot, &ink, FillRule::Winding, Transform::identity(), None);
    }
}

/// `mic.slash.fill` in Warnorange
fn draw_mic_slash(pm: &mut Pixmap, x: f32, cy: f32, k: f32) {
    let paint = solid(col(WARNING, 1.0));
    let cx = x + 5.5 * k;
    let top = cy - 5.6 * k;
    let body = capsule(cx - 2.2 * k, top, 4.4 * k, 6.6 * k, 2.2 * k);
    pm.fill_path(&body, &paint, FillRule::Winding, Transform::identity(), None);
    let mut pb = PathBuilder::new();
    // Bügel
    pb.move_to(cx - 3.9 * k, top + 4.0 * k);
    pb.cubic_to(cx - 3.9 * k, top + 8.6 * k, cx + 3.9 * k, top + 8.6 * k, cx + 3.9 * k, top + 4.0 * k);
    // Fuß
    pb.move_to(cx, top + 8.3 * k);
    pb.line_to(cx, top + 10.6 * k);
    if let Some(p) = pb.finish() {
        pm.stroke_path(&p, &paint, &stroke(1.25 * k, LineCap::Round), Transform::identity(), None);
    }
    // Schrägstrich mit Freistellung
    let mut pb = PathBuilder::new();
    pb.move_to(cx - 4.6 * k, top + 0.4 * k);
    pb.line_to(cx + 4.6 * k, top + 10.4 * k);
    if let Some(p) = pb.finish() {
        pm.stroke_path(&p, &solid(col(PILL_BOTTOM, 1.0)), &stroke(3.0 * k, LineCap::Round), Transform::identity(), None);
        pm.stroke_path(&p, &paint, &stroke(1.3 * k, LineCap::Round), Transform::identity(), None);
    }
}

/// Griff der Vorschau (statt `hand.draw`): 2 × 3 Punkte
fn draw_grip(pm: &mut Pixmap, x: f32, cy: f32, k: f32) {
    let paint = solid(col(WHITE, 0.75));
    for col_i in 0..2 {
        for row in 0..3 {
            if let Some(dot) = PathBuilder::from_circle(x + (3.2 + 4.4 * col_i as f32) * k, cy + (row as f32 - 1.0) * 4.0 * k, 1.15 * k) {
                pm.fill_path(&dot, &paint, FillRule::Winding, Transform::identity(), None);
            }
        }
    }
}

/// Pille in ein Bild mit transparentem Rand (Schatten) zeichnen. `scale` = Pixel je dp (1 = 100 %, 2 = 200 %).
pub fn render_pill(scene: &PillScene, scale: f32) -> (Pixmap, PillGeometry) {
    let k = scale;
    let style = scene.style;
    let (wdp, hdp) = pill_size(scene);
    let pad = CANVAS_PAD;
    let cw = ((wdp + 2.0 * pad) * k).ceil() as u32;
    let ch = ((hdp + 2.0 * pad) * k).ceil() as u32;
    let mut pm = Pixmap::new(cw.max(1), ch.max(1)).expect("Größe");
    let (px, py, pw, ph) = (pad * k, pad * k, wdp * k, hdp * k);
    let radius = (style.height() / 2.0) * k;
    let body = capsule(px, py, pw, ph, radius);
    let glow = match scene.content {
        PillContent::Recording { audio: AudioState::Live, .. } | PillContent::Preview => hud::glow(&scene.levels),
        _ => 0.0,
    };
    let (w, h) = (cw as usize, ch as usize);

    // Unterlicht (nur Ambient), hinter allem
    if style.underlight() > 0.0 && glow > 0.0 {
        if let Some(r) = SkRect::from_xywh(px + pw / 2.0 - 60.0 * k, py + ph + 2.0 * k - 8.0 * k, 120.0 * k, 16.0 * k) {
            let oval = PathBuilder::from_oval(r).expect("Oval");
            let mut a = shape_alpha(cw, ch, &oval, &solid(col(BLACK, 1.0)), Transform::identity());
            blur(&mut a, w, h, 6.5 * k);
            composite_alpha(&mut pm, &a, VERMILION, style.underlight() * glow, 0, None);
        }
    }
    // Umgebungs- und Kontaktschatten
    let shape = shape_alpha(cw, ch, &body, &solid(col(BLACK, 1.0)), Transform::identity());
    let mut ambient = shape.clone();
    blur(&mut ambient, w, h, 7.0 * k);
    composite_alpha(&mut pm, &ambient, BLACK, 0.30 * PILL_OPACITY, (5.0 * k).round() as i32, None);
    let mut contact = shape;
    blur(&mut contact, w, h, 0.5 * k);
    composite_alpha(&mut pm, &contact, BLACK, 0.30 * PILL_OPACITY, (0.5 * k).round().max(1.0) as i32, None);

    // Obsidian-Glas
    let stops = vec![GradientStop::new(0.0, col(PILL_TOP, PILL_OPACITY)), GradientStop::new(1.0, col(PILL_BOTTOM, PILL_OPACITY))];
    if let Some(sh) = LinearGradient::new(Point::from_xy(0.0, py), Point::from_xy(0.0, py + ph), stops, SpreadMode::Pad, Transform::identity()) {
        pm.fill_path(&body, &shader_paint(sh), FillRule::Winding, Transform::identity(), None);
    }
    // Vermilion-Kernglühen hinter den mittleren Balken (Sculpted, Ambient)
    if style.core_glow() > 0.0 && glow > 0.0 {
        let (gw, gh) = (104.0 * k, style.height() * 1.15 * k);
        let (gcx, gcy) = (px + pw / 2.0, py + ph / 2.0);
        if let (Some(r), Some(sh)) = (
            SkRect::from_xywh(gcx - gw / 2.0, gcy - gh / 2.0, gw, gh),
            RadialGradient::new(
                Point::from_xy(gcx, gcy),
                Point::from_xy(gcx, gcy),
                46.0 * k,
                vec![GradientStop::new(0.0, col(BLACK, 1.0)), GradientStop::new(1.0, col(BLACK, 0.0))],
                SpreadMode::Pad,
                Transform::identity(),
            ),
        ) {
            let oval = PathBuilder::from_oval(r).expect("Oval");
            let mut a = shape_alpha(cw, ch, &oval, &shader_paint(sh), Transform::identity());
            blur(&mut a, w, h, 3.0 * k);
            let mut clip = Mask::new(cw, ch).expect("Maske");
            clip.fill_path(&body, FillRule::Winding, true, Transform::identity());
            composite_alpha(&mut pm, &a, VERMILION, style.core_glow() * glow, 0, Some(&clip));
        }
    }
    // Specular-Rand oben hell, unten zart (innen, 0,75 dp) und äußere Haarlinie (0,5 dp)
    let rim_w = 0.75 * k;
    let rim = capsule(px + rim_w / 2.0, py + rim_w / 2.0, pw - rim_w, ph - rim_w, radius - rim_w / 2.0);
    let stops = vec![GradientStop::new(0.0, col(WHITE, 0.24)), GradientStop::new(1.0, col(WHITE, 0.07))];
    if let Some(sh) = LinearGradient::new(Point::from_xy(0.0, py), Point::from_xy(0.0, py + ph), stops, SpreadMode::Pad, Transform::identity()) {
        pm.stroke_path(&rim, &shader_paint(sh), &stroke(rim_w, LineCap::Round), Transform::identity(), None);
    }
    let hw = 0.5 * k;
    let hair = capsule(px - hw / 2.0, py - hw / 2.0, pw + hw, ph + hw, radius + hw / 2.0);
    pm.stroke_path(&hair, &solid(col(BLACK, 0.5)), &stroke(hw, LineCap::Round), Transform::identity(), None);

    // Inhalt
    let cy = py + ph / 2.0;
    let mut x = px + style.padding() * k;
    let mut cancel = None;
    let its = items(scene);
    for (it, gap) in &its {
        let (iw, _) = item_size(it, style);
        match it {
            Item::Mark(spec, slot) => {
                let size = 16.0 * k;
                draw_mark(&mut pm, x + (slot * k - size) / 2.0, cy - size / 2.0, size, spec);
            }
            Item::Cancel => {
                draw_cancel(&mut pm, x, cy, k);
                cancel = Some((x, cy - 9.0 * k, 18.0 * k, 18.0 * k));
            }
            Item::Wave(levels) => draw_waveform(&mut pm, levels, style, x, cy, k),
            Item::Text { lines, color, alpha, tabular, size } => {
                let lh = size * LINE_GAP * k;
                let top = cy - lh * lines.len() as f32 / 2.0;
                for (i, line) in lines.iter().enumerate() {
                    let lcy = top + lh * (i as f32 + 0.5);
                    draw_text(&mut pm, line, x, baseline_for(lcy, size * k), size * k, *color, *alpha, *tabular);
                }
            }
            Item::Triangle => draw_triangle(&mut pm, x, cy, k),
            Item::MicSlash => draw_mic_slash(&mut pm, x, cy, k),
            Item::Grip => draw_grip(&mut pm, x, cy, k),
        }
        x += (iw + gap) * k;
    }
    (pm, PillGeometry { x: px, y: py, w: pw, h: ph, cancel })
}

// MARK: Ausgabe

/// BGRA-Pixel als `u32` (0xAARRGGBB), Zeilen von oben; `premultiplied` für `UpdateLayeredWindow`, sonst gerades Alpha
/// (Symbole per `CreateIconIndirect`)
pub fn to_bgra(pm: &Pixmap, premultiplied: bool) -> Vec<u32> {
    pm.pixels()
        .iter()
        .map(|p| {
            let c = if premultiplied { (p.red(), p.green(), p.blue(), p.alpha()) } else {
                let d = p.demultiply();
                (d.red(), d.green(), d.blue(), d.alpha())
            };
            (c.3 as u32) << 24 | (c.0 as u32) << 16 | (c.1 as u32) << 8 | c.2 as u32
        })
        .collect()
}

/// PNG (RGBA, gerades Alpha) schreiben
pub fn write_png(pm: &Pixmap, path: &FsPath) -> std::io::Result<()> {
    let mut data = Vec::with_capacity((pm.width() * pm.height() * 4) as usize);
    for p in pm.pixels() {
        let d = p.demultiply();
        data.extend_from_slice(&[d.red(), d.green(), d.blue(), d.alpha()]);
    }
    let file = std::fs::File::create(path)?;
    let mut enc = png::Encoder::new(std::io::BufWriter::new(file), pm.width(), pm.height());
    enc.set_color(png::ColorType::Rgba);
    enc.set_depth(png::BitDepth::Eight);
    let mut writer = enc.write_header().map_err(std::io::Error::other)?;
    writer.write_image_data(&data).map_err(std::io::Error::other)?;
    Ok(())
}

fn background(w: u32, h: u32, light: bool) -> Pixmap {
    let mut pm = Pixmap::new(w, h).expect("Größe");
    let (a, b) = if light { (Rgb(230, 232, 240), Rgb(179, 191, 214)) } else { (Rgb(41, 43, 54), Rgb(13, 15, 20)) };
    let stops = vec![GradientStop::new(0.0, col(a, 1.0)), GradientStop::new(1.0, col(b, 1.0))];
    if let Some(sh) = LinearGradient::new(Point::from_xy(0.0, 0.0), Point::from_xy(w as f32, h as f32), stops, SpreadMode::Pad, Transform::identity()) {
        pm.fill_rect(SkRect::from_xywh(0.0, 0.0, w as f32, h as f32).expect("Rechteck"), &shader_paint(sh), Transform::identity(), None);
    }
    pm
}

/// Zeilen des Zustandsbogens (wie `HUDRenderer.rows` auf dem Mac)
pub fn sheet_rows() -> Vec<(&'static str, PillScene)> {
    let rec = |elapsed: f64, audio: AudioState, hovering: bool| PillScene {
        style: PillStyle::Compact,
        content: PillContent::Recording { elapsed, audio, fly: None },
        levels: hud::sample_levels(),
        hovering,
    };
    let other = |content: PillContent| PillScene { style: PillStyle::Compact, content, levels: hud::sample_levels(), hovering: false };
    vec![
        ("Aufnahme (< 5 s, kein Timer)", rec(2.0, AudioState::Live, false)),
        ("Aufnahme ab 5 s mit Timer", rec(12.0, AudioState::Live, false)),
        ("Bereit, noch kein Audio", rec(0.4, AudioState::Waiting, false)),
        ("Hover: × bricht ab", rec(8.0, AudioState::Live, true)),
        ("Verarbeitung", other(PillContent::Processing { sheen: 0.45, label: Some("Wandle um".into()) })),
        ("Fertig", other(PillContent::Hit { label: "Eingefügt".into(), t: 2.0 })),
        ("Gesendet", other(PillContent::Hit { label: "Gesendet".into(), t: 2.0 })),
        ("Mikrofon stumm", rec(3.0, AudioState::Silent, false)),
        ("Kein Signal", rec(3.0, AudioState::NoSignal, false)),
        ("Hinweis / Schutz", other(PillContent::Warning { text: "Passwortfeld – nichts eingefügt".into() })),
        ("Vorschau aus Einstellungen", PillScene { style: PillStyle::Compact, content: PillContent::Preview, levels: hud::preview_levels(1.3), hovering: false }),
        ("Ruhige Bestätigung", other(PillContent::Info { text: "Rückgängig gemacht".into() })),
        ("Sculpted Obsidian (38 dp)", PillScene { style: PillStyle::Sculpted, ..rec(12.0, AudioState::Live, false) }),
        ("Ambient Glow (40 dp)", PillScene { style: PillStyle::Ambient, ..rec(12.0, AudioState::Live, false) }),
    ]
}

/// Alle Zustände auf hellem und dunklem Grund nebeneinander (2x, wie `mac-hud.png`)
pub fn render_states_sheet() -> Pixmap {
    let k = 2.0;
    let rows = sheet_rows();
    let (half_w, row_h, top) = (640.0, 52.0, 26.0);
    let (w, h) = ((2.0 * half_w * k) as u32, ((top * 2.0 + row_h * rows.len() as f32) * k) as u32);
    let mut sheet = Pixmap::new(w, h).expect("Größe");
    for (side, light) in [(0, true), (1, false)] {
        let bg = background((half_w * k) as u32, h, light);
        sheet.draw_pixmap((side as f32 * half_w * k) as i32, 0, bg.as_ref(), &PixmapPaint::default(), Transform::identity(), None);
        let ox = side as f32 * half_w * k;
        for (i, (caption, scene)) in rows.iter().enumerate() {
            let cy = (top + row_h * (i as f32 + 0.5)) * k;
            let size = 13.0 * k;
            let cw = text_width(caption, size, false);
            let (c, a) = if light { (Rgb(60, 60, 67), 0.85) } else { (Rgb(235, 235, 245), 0.6) };
            draw_text(&mut sheet, caption, ox + 230.0 * k - cw, baseline_for(cy, size), size, c, a, false);
            let (pill, g) = render_pill(scene, k);
            let x = ox + 248.0 * k - g.x;
            let y = cy - g.y - g.h / 2.0;
            sheet.draw_pixmap(x.round() as i32, y.round() as i32, pill.as_ref(), &PixmapPaint::default(), Transform::identity(), None);
        }
    }
    sheet
}

fn upscale_nearest(src: &Pixmap, f: u32) -> Pixmap {
    let mut out = Pixmap::new(src.width() * f, src.height() * f).expect("Größe");
    let sw = src.width();
    let s = src.pixels();
    let ow = out.width();
    let o = out.pixels_mut();
    for y in 0..src.height() * f {
        for x in 0..ow {
            o[(y * ow + x) as usize] = s[((y / f) * sw + x / f) as usize];
        }
    }
    out
}

/// Aufnahme-Pille bei 100 % (Pixel verdoppelt) neben 200 % und die Tray-Symbole vergrößert, hell und dunkel
pub fn render_dpi_sheet() -> Pixmap {
    let k = 2.0;
    let (w, h) = (1280u32, 520u32);
    let mut sheet = background((w as f32 * k) as u32, (h as f32 * k) as u32, false);
    let label = |sheet: &mut Pixmap, text: &str, x: f32, y: f32| {
        draw_text(sheet, text, x * k, baseline_for(y * k, 13.0 * k), 13.0 * k, Rgb(235, 235, 245), 0.7, false);
    };
    let scene = PillScene { style: PillStyle::Compact, content: PillContent::Recording { elapsed: 12.0, audio: AudioState::Live, fly: None }, levels: hud::sample_levels(), hovering: false };
    let (one, _) = render_pill(&scene, 1.0);
    let one = upscale_nearest(&one, 2);
    let (two, _) = render_pill(&scene, 2.0);
    label(&mut sheet, "100 % (1x, Pixel verdoppelt)", 40.0, 40.0);
    sheet.draw_pixmap((40.0 * k) as i32, (56.0 * k) as i32, one.as_ref(), &PixmapPaint::default(), Transform::identity(), None);
    label(&mut sheet, "200 % (2x)", 520.0, 40.0);
    sheet.draw_pixmap((520.0 * k) as i32, (56.0 * k) as i32, two.as_ref(), &PixmapPaint::default(), Transform::identity(), None);

    // Tray: 16 / 24 / 32 px je Zustand, auf dunkler und heller Taskleiste, 8-fach vergrößert
    label(&mut sheet, "Tray-Symbole 16 / 24 / 32 px (100 / 150 / 200 %), vergrößert und in echter Größe", 40.0, 210.0);
    let mut y = 240.0;
    for light in [false, true] {
        let bar_h = 64.0 + 34.0;
        let (c, _) = if light { (Rgb(243, 243, 243), 0) } else { (Rgb(32, 32, 32), 0) };
        if let Some(r) = SkRect::from_xywh(30.0 * k, (y - 10.0) * k, (w as f32 - 60.0) * k, bar_h * k) {
            sheet.fill_rect(r, &solid(col(c, 1.0)), Transform::identity(), None);
        }
        let mut x = 50.0;
        for (state, name) in [(TrayState::Idle, "Ruhe"), (TrayState::Recording, "Aufnahme"), (TrayState::Busy, "Erkennt")] {
            let ink = if light { Rgb(30, 30, 30) } else { Rgb(235, 235, 245) };
            draw_text(&mut sheet, name, x * k, baseline_for((y + 4.0) * k, 12.0 * k), 12.0 * k, ink, 0.8, false);
            let mut ix = x;
            for size in [16u32, 24, 32] {
                let factor = match size {
                    16 => 8,
                    24 => 5,
                    _ => 4,
                };
                let icon = upscale_nearest(&tray_icon(size, state, light), factor);
                sheet.draw_pixmap((ix * k) as i32, ((y + 14.0) * k) as i32, icon.as_ref(), &PixmapPaint::default(), Transform::identity(), None);
                // daneben in echter Größe
                let native = tray_icon(size, state, light);
                sheet.draw_pixmap((ix * k) as i32 + icon.width() as i32 + 8, ((y + 14.0) * k) as i32, native.as_ref(), &PixmapPaint::default(), Transform::identity(), None);
                ix += (icon.width() as f32 + native.width() as f32 + 24.0) / k;
            }
            x = ix + 20.0;
        }
        y += bar_h + 30.0;
    }
    sheet
}

/// `tell win-render-hud <out_dir>`: schreibt `win-hud-states.png` und `win-hud-dpi.png`
pub fn render_all(out_dir: &FsPath) -> std::io::Result<Vec<PathBuf>> {
    std::fs::create_dir_all(out_dir)?;
    let states = out_dir.join("win-hud-states.png");
    write_png(&render_states_sheet(), &states)?;
    let dpi = out_dir.join("win-hud-dpi.png");
    write_png(&render_dpi_sheet(), &dpi)?;
    Ok(vec![states, dpi])
}

#[cfg(test)]
mod tests {
    use super::*;

    fn px(pm: &Pixmap, x: u32, y: u32) -> tiny_skia::ColorU8 {
        pm.pixel(x, y).expect("im Bild").demultiply()
    }

    #[test]
    fn apple_geometry_is_symmetric_and_fits_the_18_unit_box() {
        let (l, t, r, b) = mark::apple_bounds();
        assert!(l > 0.0 && t > 0.0 && r < 18.0 && b < 18.0, "{l} {t} {r} {b}");
        // symmetrisch um die Apfelachse 8,4
        assert!(((l + r) / 2.0 - 8.4).abs() < 0.05);
        // Pfeil im 45°-Schuss auf x + y = 18
        assert!((mark::TIP.0 + mark::TIP.1 - 18.0).abs() < 1e-4 && (mark::TAIL.0 + mark::TAIL.1 - 18.0).abs() < 1e-4);
        let head = mark::head_and_fletching(0.0).bounds();
        assert!(head.right() <= 18.0 && head.top() >= 0.0 && head.left() >= 0.0 && head.bottom() <= 18.0);
    }

    #[test]
    fn tray_icons_are_the_tell_mark_not_a_dot() {
        for size in [16, 20, 24, 32] {
            let rec = tray_icon(size, TrayState::Recording, false);
            assert_eq!(rec.pixel(0, size - 1).map(|p| p.alpha()), Some(0), "Ecke unten links frei (keine Scheibe)");
            assert_eq!(px(&rec, size - 1, size - 1).alpha(), 0, "Ecke unten rechts frei");
            // Apfelmitte Vermilion
            let c = px(&rec, (size as f32 * 8.4 / 18.0) as u32, (size as f32 * 11.5 / 18.0) as u32);
            assert!(c.red() > 240 && (70..100).contains(&c.green()) && c.alpha() > 240, "{c:?}");
            // Pfeilspitze oben rechts ist da
            let tip = px(&rec, (size as f32 * 16.0 / 18.0) as u32, (size as f32 * 2.0 / 18.0) as u32);
            assert!(tip.alpha() > 100, "Spitze {size}: {tip:?}");
            // Ruhe: Apfel innen leer (Umriss), Rand gefüllt
            let idle = tray_icon(size, TrayState::Idle, false);
            assert!(px(&idle, (size as f32 * 8.4 / 18.0) as u32, (size as f32 * 11.0 / 18.0) as u32).alpha() < 30);
            // helle Taskleiste: dunkle Tinte
            let light = tray_icon(size, TrayState::Idle, true);
            let ink = light.pixels().iter().map(|p| p.demultiply()).filter(|p| p.alpha() > 200).map(|p| p.red() as u32).max().unwrap_or(255);
            assert!(ink < 60, "dunkle Tinte auf heller Taskleiste: {ink}");
        }
        assert_ne!(tray_icon(16, TrayState::Recording, false).data(), tray_icon(16, TrayState::Busy, false).data());
        let bgra = to_bgra(&tray_icon(16, TrayState::Recording, false), true);
        assert!(bgra.iter().all(|p| ((p >> 16) & 0xFF) <= p >> 24 && (p & 0xFF) <= p >> 24), "vormultipliziert");
    }

    #[test]
    fn hit_animation_flies_in_then_rests_pierced() {
        let early = MarkSpec::pill(MarkState::Hit { t: 0.05 });
        assert!(early.arrows.len() == 3 && early.arrows[2].shift > 10.0, "Anflug mit zwei Geistern");
        let impact = MarkSpec::pill(MarkState::Hit { t: 0.3 });
        assert!(impact.ring.is_some() && !impact.droplets.is_empty() && impact.apple_sx > 1.0);
        let end = MarkSpec::pill(MarkState::Hit { t: 2.0 });
        assert_eq!(end.arrows.len(), 1);
        assert!(end.arrows[0].shift.abs() < 1e-4 && end.ring.is_none() && end.droplets.is_empty());
        assert!((end.apple_sx - 1.0).abs() < 1e-3 && end.twang.abs() < 1e-3);
        // Bereit: gespannt um 1,5, Elfenbein; Hören atmet mit dem Pegel
        let ready = MarkSpec::pill(MarkState::Ready);
        assert_eq!(ready.arrows[0].shift, mark::DRAW_BACK);
        assert!(matches!(ready.apple, AppleFill::Solid(c) if c.red() > 0.9 && c.green() > 0.9));
        assert!((MarkSpec::pill(MarkState::Listening { level: 1.0, fly: None }).scale - 1.06).abs() < 1e-6);
        assert!(matches!(MarkSpec::pill(MarkState::Cold).apple, AppleFill::Outline(..)));
    }

    #[test]
    fn pill_is_an_obsidian_capsule_with_soft_shadow_and_transparent_corners() {
        for style in PillStyle::ALL {
            let scene = PillScene { style, content: PillContent::Recording { elapsed: 12.0, audio: AudioState::Live, fly: None }, levels: hud::sample_levels(), hovering: false };
            let (pm, g) = render_pill(&scene, 2.0);
            assert!((g.h - style.height() * 2.0).abs() < 2.1, "Höhe {style:?}: {}", g.h);
            // Ecken des Bilds frei, Schatten unter der Kapsel, Glas dunkel
            assert_eq!(pm.pixel(0, 0).map(|p| p.alpha()), Some(0));
            let below = px(&pm, (g.x + g.w / 2.0) as u32, (g.y + g.h + 6.0) as u32);
            if style == PillStyle::Ambient {
                assert!(below.alpha() > 10 && below.red() > 2 * below.green(), "Vermilion-Unterlicht: {below:?}");
            } else {
                assert!(below.alpha() > 10 && below.red() < 10, "Schatten {style:?}: {below:?}");
            }
            let glass = px(&pm, (g.x + g.w / 2.0) as u32, (g.y + g.h - 4.0) as u32);
            assert!(glass.red() < 70 && glass.blue() < 40 && glass.alpha() > 200, "Glas (mit Kernglühen) {style:?}: {glass:?}");
            // kein roter Punkt: links in der Pille liegt der Apfel, keine Scheibe; Vermilion nur dort und in den Balken
            let reds = pm.pixels().iter().map(|p| p.demultiply()).filter(|p| p.alpha() > 200 && p.red() > 230 && p.green() < 110 && p.blue() < 80).count();
            assert!(reds > 20, "Apfel und Spitzen Vermilion: {reds}");
        }
    }

    #[test]
    fn hover_shows_the_cancel_button_and_states_change_the_width() {
        let base = PillScene { style: PillStyle::Compact, content: PillContent::Recording { elapsed: 2.0, audio: AudioState::Live, fly: None }, levels: hud::sample_levels(), hovering: false };
        let (_, g) = render_pill(&base, 1.0);
        assert!(g.cancel.is_none());
        let (_, h) = render_pill(&PillScene { hovering: true, ..base.clone() }, 1.0);
        assert!(h.cancel.is_some());
        let (w_rec, _) = pill_size(&base);
        let (w_timer, _) = pill_size(&PillScene { content: PillContent::Recording { elapsed: 12.0, audio: AudioState::Live, fly: None }, ..base.clone() });
        assert!(w_timer > w_rec, "Timer ab 5 s macht die Pille breiter");
        // lange Hinweise brechen um, statt die Pille endlos breit zu machen
        let long = PillScene { content: PillContent::Info { text: "Tell läuft. AltGr halten und sprechen. ".repeat(6) }, ..base };
        let (w, h) = pill_size(&long);
        assert!(w <= MAX_TEXT_DP + 60.0 && h > 40.0, "{w} × {h}");
    }

    #[test]
    fn blur_keeps_energy_and_spreads() {
        let (w, h) = (41, 41);
        let mut buf = vec![0.0f32; w * h];
        buf[20 * w + 20] = 1.0;
        blur(&mut buf, w, h, 3.0);
        let sum: f32 = buf.iter().sum();
        assert!((sum - 1.0).abs() < 0.02, "{sum}");
        assert!(buf[20 * w + 20] < 0.1 && buf[20 * w + 24] > 0.0);
    }

    #[test]
    fn offscreen_sheets_render_to_png() {
        let dir = tempfile::tempdir().unwrap();
        let files = render_all(dir.path()).unwrap();
        assert_eq!(files.len(), 2);
        for f in files {
            let bytes = std::fs::read(&f).unwrap();
            assert_eq!(&bytes[..8], b"\x89PNG\r\n\x1a\n");
            assert!(bytes.len() > 10_000, "{}", f.display());
        }
    }
}
