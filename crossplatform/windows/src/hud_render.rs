//! Pixel der Anzeige, plattformneutral (tiny-skia + ab_glyph, reines Rust): das Tell-Signet (`TellMark`, Apfel + Stiel +
//! Pfeil im 45°-Schuss) in allen Zuständen, die Obsidian-Pille mit Waveform, Text und Schatten, die Tray-Symbole und die
//! Offscreen-Bögen für `tell win-render-hud`. Geometrie und Werte sind 1:1 aus Tell macOS (`TellMark.swift`, `HUD.swift`,
//! `DesignTokens.swift`) übernommen. Ausgabe ist eine `Pixmap` mit vormultipliziertem Alpha; `win::ui` reicht sie per
//! `UpdateLayeredWindow` an Windows weiter, die Tests und der Renderer schreiben PNG.

use crate::hud::{self, AudioState, NoticeKind, PillAction, PillStyle, TrayState};
use ab_glyph::{Font, FontVec, GlyphId, PxScale, VariableFont};
use std::path::{Path as FsPath, PathBuf};
use std::sync::OnceLock;
use tiny_skia::{
    Color, FillRule, GradientStop, LineCap, LineJoin, LinearGradient, Mask, Paint, Path, PathBuilder, Pixmap, PixmapPaint, Point, RadialGradient,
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

// MARK: TellMark-Geometrie (Zeichen C, design/tell-mark/C; 18-Einheiten-Raster, y nach unten)

pub mod mark {
    use std::f32::consts::FRAC_1_SQRT_2;
    use tiny_skia::{Path, PathBuilder, Transform};

    /// Strichbreite des Umrisses (Einheiten)
    pub const OUTLINE_WIDTH: f32 = 2.0 * GRID;
    /// Die Vorlagen liegen im 32er-Raster. Pille und Tray zeigen das Zeichen immer 16 dp groß, darum gilt auf jeder
    /// Bildschirm-Skalierung die kleine Fassung (`14-20-*.svg`), wie auf dem Mac bis 20 pt.
    const GRID: f32 = 18.0 / 32.0;

    fn path(build: impl FnOnce(&mut PathBuilder)) -> Path {
        let mut pb = PathBuilder::new();
        build(&mut pb);
        pb.close();
        pb.finish().and_then(|p| p.transform(Transform::from_scale(GRID, GRID))).expect("Zeichen C")
    }

    /// Pfeil mit Spitze und Finne; `shift` schiebt entlang der Flugrichtung (45°, ↗) zurück
    pub fn arrow(shift: f32) -> Path {
        let d = shift * FRAC_1_SQRT_2;
        path(|p| {
            p.move_to(31.8, 0.2);
            p.line_to(29.8, 8.6);
            p.line_to(28.1, 5.5);
            p.line_to(6.1, 27.5);
            p.quad_to(6.1, 30.3, 2.95, 31.85);
            p.line_to(3.5, 28.5);
            p.line_to(0.15, 29.05);
            p.quad_to(1.7, 25.9, 4.5, 25.9);
            p.line_to(26.5, 3.9);
            p.line_to(23.4, 2.2);
        })
        .transform(Transform::from_translate(-d, d))
        .expect("Pfeil")
    }

    /// Wo der Pfeil sichtbar ist: alles außer dem Streifen hinter dem Apfel
    pub fn window() -> Path {
        path(|p| {
            p.move_to(-32.0, -14.8);
            p.line_to(46.8, 64.0);
            p.line_to(-32.0, 64.0);
            p.close();
            p.move_to(-15.7, -32.0);
            p.line_to(64.0, -32.0);
            p.line_to(64.0, 47.7);
        })
    }

    pub fn stem() -> Path {
        path(|p| {
            p.move_to(14.5, 8.35);
            p.cubic_to(13.8, 5.4, 15.9, 2.1, 19.15, 1.1);
            p.line_to(20.0, 3.6);
            p.quad_to(16.55, 5.1, 16.5, 8.35);
            p.quad_to(15.5, 8.8, 14.5, 8.35);
        })
    }

    fn fruit(p: &mut PathBuilder) {
        p.move_to(15.5, 10.4);
        p.cubic_to(13.75, 10.4, 12.85, 8.55, 10.75, 8.55);
        p.cubic_to(7.4, 8.55, 5.0, 11.5, 5.25, 15.7);
        p.cubic_to(5.5, 20.25, 9.35, 26.6, 12.65, 26.6);
        p.cubic_to(13.85, 26.6, 14.45, 25.8, 15.5, 25.8);
        p.cubic_to(16.55, 25.8, 17.15, 26.6, 18.35, 26.6);
        p.cubic_to(21.65, 26.6, 25.5, 20.25, 25.75, 15.7);
        p.cubic_to(26.0, 11.5, 23.6, 8.55, 20.25, 8.55);
        p.cubic_to(18.15, 8.55, 17.25, 10.4, 15.5, 10.4);
    }

    fn highlight(p: &mut PathBuilder) {
        p.move_to(8.0, 16.9);
        p.cubic_to(7.15, 14.35, 8.25, 11.25, 10.9, 11.25);
        p.cubic_to(12.1, 11.25, 12.36, 12.5, 11.28, 12.86);
        p.quad_to(9.42, 13.52, 8.8, 16.8);
        p.quad_to(8.45, 17.7, 8.0, 16.9);
    }

    pub fn apple() -> Path {
        path(fruit)
    }

    /// Glanzlicht auf der linken Schulter
    pub fn glint() -> Path {
        path(highlight)
    }

    /// Einfarbiger Apfel, Glanzlicht ausgespart (mit `FillRule::EvenOdd` füllen)
    pub fn apple_mono() -> Path {
        path(|p| {
            fruit(p);
            p.close();
            highlight(p);
        })
    }

    /// Mittellinie des Umrisses (Ruhe, kalt), Strichbreite `OUTLINE_WIDTH`
    pub fn contour() -> Path {
        path(|p| {
            p.move_to(15.5, 11.181);
            p.cubic_to(13.942, 11.181, 13.142, 9.535, 11.273, 9.535);
            p.cubic_to(8.291, 9.535, 6.155, 12.16, 6.377, 15.898);
            p.cubic_to(6.6, 19.948, 10.026, 25.599, 12.963, 25.599);
            p.cubic_to(14.031, 25.599, 14.566, 24.887, 15.5, 24.887);
            p.cubic_to(16.434, 24.887, 16.968, 25.599, 18.037, 25.599);
            p.cubic_to(20.973, 25.599, 24.4, 19.948, 24.623, 15.898);
            p.cubic_to(24.845, 12.16, 22.709, 9.535, 19.727, 9.535);
            p.cubic_to(17.858, 9.535, 17.058, 11.181, 15.5, 11.181);
        })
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
    /// nur Kontur
    Outline(Color),
    /// einfarbig, Glanzlicht ausgespart
    Solid(Color),
    /// Vermilion mit elfenbeinfarbenem Glanzlicht
    Vermilion,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct ArrowSpec {
    pub color: Color,
    /// zurück entlang der Flugrichtung (Einheiten)
    pub shift: f32,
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
    /// Elfenbein: Taste unten, noch kein Audio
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
        match state {
            MarkState::Cold => {
                let dim = col(IVORY, 0.45);
                let mut m = Self::base(AppleFill::Outline(dim), dim);
                m.arrows.push(ArrowSpec { color: ivory, shift: 0.0, alpha: 0.45 });
                m
            }
            MarkState::Ready => {
                let mut m = Self::base(AppleFill::Solid(ivory), ivory);
                m.arrows.push(ArrowSpec { color: ivory, shift: 0.0, alpha: 1.0 });
                m
            }
            MarkState::Listening { level, fly } => {
                let mut m = Self::base(AppleFill::Vermilion, ivory);
                m.scale = 1.0 + 0.06 * level.clamp(0.0, 1.0);
                match fly {
                    Some(t) if t < 0.6 => {
                        // Start-Animation: der Pfeil schießt einmal durch den Apfel und rastet ein
                        let f = (t / HIT_IMPACT).clamp(0.0, 1.0);
                        let shift = (1.0 - hud::ease_out_cubic(f)) as f32 * 30.0;
                        if f < 1.0 {
                            m.arrows.push(ArrowSpec { color: ivory, shift: shift + 5.0, alpha: 0.30 * (1.0 - f as f32) });
                            m.arrows.push(ArrowSpec { color: ivory, shift: shift + 10.0, alpha: 0.14 * (1.0 - f as f32) });
                        }
                        m.arrows.push(ArrowSpec { color: ivory, shift, alpha: (f as f32 * 4.0).min(1.0) });
                        let w = (t - HIT_IMPACT).max(0.0);
                        if t >= HIT_IMPACT {
                            m.twang = ((w * std::f64::consts::PI * 16.0).sin() * (-9.0 * w).exp() * 5.0) as f32;
                        }
                    }
                    _ => m.arrows.push(ArrowSpec { color: ivory, shift: 0.0, alpha: 1.0 }),
                }
                m
            }
            MarkState::Processing { sheen } => {
                let mut m = Self::base(AppleFill::Vermilion, ivory);
                m.arrows.push(ArrowSpec { color: ivory, shift: 0.0, alpha: 1.0 });
                m.sheen = Some(sheen);
                m
            }
            MarkState::Hit { t } => hit(t),
        }
    }

    /// Tray-Symbol: Tinte nach Taskleiste (hell: Tinte dunkel, dunkel: Elfenbein)
    pub fn tray(state: TrayState, light_taskbar: bool) -> Self {
        let ink = if light_taskbar { col(INK_LIGHT, 1.0) } else { col(IVORY, 1.0) };
        match state {
            // Ruhe: monochromer Umriss (`TellMark.drawOutline`)
            TrayState::Idle => {
                let mut m = Self::base(AppleFill::Outline(ink), ink);
                m.arrows.push(ArrowSpec { color: ink, shift: 0.0, alpha: 1.0 });
                m
            }
            // Aufnahme: Apfel Signal-Vermilion, Pfeil und Stiel in Label-Farbe (`TellMark.draw`)
            TrayState::Recording | TrayState::Busy => {
                let mut m = Self::base(AppleFill::Vermilion, ink);
                m.arrows.push(ArrowSpec { color: ink, shift: 0.0, alpha: 1.0 });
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
    let mut m = MarkSpec::base(AppleFill::Vermilion, ivory);
    let fly = (t / HIT_IMPACT).clamp(0.0, 1.0);
    let ease = hud::ease_out_cubic(fly);
    let shift = ((1.0 - ease) * 30.0) as f32;
    let w = (t - HIT_IMPACT).max(0.0);
    let hit = if t >= HIT_IMPACT { 1.0 } else { 0.0 };
    let decay = (-6.5 * w).exp() * hit;
    m.twang = ((w * std::f64::consts::PI * 16.0).sin() * (-9.0 * w).exp() * hit * 5.0) as f32;
    if t > 0.0 {
        if fly < 1.0 {
            m.arrows.push(ArrowSpec { color: ivory, shift: shift + 5.0, alpha: 0.30 * (1.0 - fly as f32) });
            m.arrows.push(ArrowSpec { color: ivory, shift: shift + 10.0, alpha: 0.14 * (1.0 - fly as f32) });
        }
        m.arrows.push(ArrowSpec { color: ivory, shift, alpha: (fly as f32 * 4.0).min(1.0) });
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

/// Wiederverwendbare Zeichenpuffer für `HudRenderer` (0 Allokationen pro Frame im eingeschwungenen Zustand)
#[derive(Default)]
struct HudScratch {
    scratch_pm: Option<Pixmap>,
    glow_buf: Vec<f32>,
    blur_tmp: Vec<f32>,
    mark_pm: Option<Pixmap>,
    mark_window: Option<Mask>,
    mark_sheen: Option<Mask>,
}

fn ensure_pixmap(slot: &mut Option<Pixmap>, w: u32, h: u32) -> Option<&mut Pixmap> {
    let (w, h) = (w.max(1), h.max(1));
    let needs_new = slot.as_ref().is_none_or(|pm| pm.width() != w || pm.height() != h);
    if needs_new {
        *slot = Pixmap::new(w, h);
    } else if let Some(pm) = slot.as_mut() {
        pm.data_mut().fill(0);
    }
    slot.as_mut()
}

fn ensure_mask(slot: &mut Option<Mask>, w: u32, h: u32) -> Option<&mut Mask> {
    let needs_new = slot.as_ref().is_none_or(|m| m.width() != w || m.height() != h);
    if needs_new {
        *slot = Mask::new(w, h);
    } else if let Some(m) = slot.as_mut() {
        m.data_mut().fill(0);
    }
    slot.as_mut()
}

fn draw_mark_with_scratch(dst: &mut Pixmap, x: f32, y: f32, size: f32, spec: &MarkSpec, scratch: &mut HudScratch) {
    let u = size / 18.0;
    // Zeichenfläche wie `TellHitCanvas`: 22 Einheiten links, 6 oben/unten zusätzlich, rechts Platz für Spritzer
    let (pad_l, pad_r, pad_v) = (22.0, 10.0, 6.0);
    let ox = (x - pad_l * u).floor();
    let oy = (y - pad_v * u).floor();
    let w = ((18.0 + pad_l + pad_r) * u).ceil() as u32 + 2;
    let h = ((18.0 + 2.0 * pad_v) * u).ceil() as u32 + 2;
    let Some(local) = ensure_pixmap(&mut scratch.mark_pm, w, h) else { return };
    let base = Transform::from_row(u, 0.0, 0.0, u, x - ox, y - oy);
    let t = base.pre_translate(9.0, 9.0).pre_scale(spec.scale, spec.scale).pre_translate(-9.0, -9.0);
    let apple = mark::apple();
    let (bl, bt, br, bb) = mark::apple_bounds();
    let (bcx, bcy) = ((bl + br) / 2.0, (bt + bb) / 2.0);

    if let Some(window) = ensure_mask(&mut scratch.mark_window, w, h) {
        window.fill_path(&mark::window(), FillRule::Winding, true, t);
        let ta = t.pre_translate(bcx, bcy).pre_rotate(spec.twang).pre_translate(-bcx, -bcy);
        for a in &spec.arrows {
            let mut color = a.color;
            color.apply_opacity(a.alpha);
            local.fill_path(&mark::arrow(a.shift), &solid(color), FillRule::Winding, ta, Some(window));
        }
    }

    let tp = t.pre_translate(bcx, bb).pre_rotate(spec.apple_rot).pre_scale(spec.apple_sx, spec.apple_sy).pre_translate(-bcx, -bb);
    match spec.apple {
        AppleFill::Solid(c) => local.fill_path(&mark::apple_mono(), &solid(c), FillRule::EvenOdd, tp, None),
        AppleFill::Vermilion => {
            local.fill_path(&apple, &solid(col(VERMILION, 1.0)), FillRule::Winding, tp, None);
            local.fill_path(&mark::glint(), &solid(col(IVORY, 1.0)), FillRule::Winding, tp, None);
        }
        AppleFill::Outline(c) => local.stroke_path(&mark::contour(), &solid(c), &stroke(mark::OUTLINE_WIDTH, LineCap::Round), tp, None),
    }
    if let Some(s) = spec.sheen {
        if let Some(mask) = ensure_mask(&mut scratch.mark_sheen, w, h) {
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
                local.fill_rect(rect, &shader_paint(shader), tp, Some(mask));
            }
        }
    }
    local.fill_path(&mark::stem(), &solid(spec.stem), FillRule::Winding, tp, None);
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

/// Signet mit linker oberer Ecke `(x, y)` (Pixel) und Kantenlänge `size` (Pixel) auf `dst` zeichnen
pub fn draw_mark(dst: &mut Pixmap, x: f32, y: f32, size: f32, spec: &MarkSpec) {
    let mut scratch = HudScratch::default();
    draw_mark_with_scratch(dst, x, y, size, spec, &mut scratch);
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

fn blur_with_tmp(buf: &mut [f32], tmp: &mut Vec<f32>, w: usize, h: usize, sigma: f32) {
    if sigma < 0.3 || w == 0 || h == 0 {
        return;
    }
    tmp.resize(buf.len(), 0.0);
    for b in boxes_for_gauss(sigma, 3) {
        let r = (b - 1) / 2;
        box_pass(buf, tmp, w, h, r, true);
        box_pass(tmp, buf, w, h, r, false);
    }
}

/// Gaußsche Unschärfe (drei Kastenfilter) auf einem Alpha-Puffer
pub fn blur(buf: &mut [f32], w: usize, h: usize, sigma: f32) {
    let mut tmp = Vec::new();
    blur_with_tmp(buf, &mut tmp, w, h, sigma);
}

fn alpha_into(pm: &Pixmap, dst: &mut Vec<f32>) {
    dst.clear();
    dst.extend(pm.pixels().iter().map(|p| p.alpha() as f32 / 255.0));
}

fn alpha_of(pm: &Pixmap) -> Vec<f32> {
    let mut out = Vec::with_capacity((pm.width() * pm.height()) as usize);
    alpha_into(pm, &mut out);
    out
}

/// Einfarbige Fläche mit Deckkraft aus `alpha` (gleich groß wie `dst`) per Source-over auftragen
fn composite_alpha(dst: &mut Pixmap, alpha: &[f32], color: Rgb, opacity: f32, dy: i32, clip: Option<&Mask>) {
    let (w, h) = (dst.width() as i32, dst.height() as i32);
    let clip = clip.map(|m| m.data());
    let px = dst.pixels_mut();
    for y in 0..h {
        let sy = y - dy;
        if sy < 0 || sy >= h {
            continue;
        }
        for x in 0..w {
            let mut a = alpha[(sy * w + x) as usize] * opacity;
            if let Some(c) = clip {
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
    /// ersten echten Audio (Start-Animation); `locked`: freihändig eingerastet (Schloss am Signet)
    Recording { cancel_hint: bool, elapsed: f64, audio: AudioState, fly: Option<f64>, locked: bool },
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
    /// Hinweis mit Handlung: Signet bzw. Warndreieck nach `glyph`, die Zeile in Weiß, dahinter `action.label` als Knopf (Kapsel).
    /// Wie lange er steht, regelt [`hud::PillModel::notify_action`].
    Action { glyph: NoticeKind, text: String, action: PillAction },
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
    /// Knopf einer Handlung (`PillActionButton` in Tell macOS)
    Button(String),
}

/// Knopf der Handlung: Innenabstand links/rechts und Höhe (dp)
const BUTTON_PAD: f32 = 9.0;
const BUTTON_H: f32 = 20.0;

/// Lage der Kapsel im Bild (Pixel), wo der Abbrechen-Knopf und wo der Knopf der Handlung liegt
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct PillGeometry {
    pub x: f32,
    pub y: f32,
    pub w: f32,
    pub h: f32,
    pub cancel: Option<(f32, f32, f32, f32)>,
    pub action: Option<(f32, f32, f32, f32)>,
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
        PillContent::Recording { cancel_hint, elapsed, audio, fly, .. } => {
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
            if *cancel_hint {
                v.push((text(tell_core::escape::HINT, WHITE, 0.92), sp));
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
        PillContent::Action { glyph, text: t, action } => {
            let (lead, slot) = match glyph {
                NoticeKind::Warning => (Item::Triangle, 13.0),
                NoticeKind::Info => (Item::Mark(MarkSpec::pill(MarkState::Ready), 16.0), 16.0),
            };
            let button_w = text_width(&action.label, fs, false) + 2.0 * BUTTON_PAD;
            vec![(lead, sp), (wrapped(t, slot + sp + button_w + sp), sp), (Item::Button(action.label.clone()), sp)]
        }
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
        Item::Button(label) => ((text_width(label, style.font_size(), false) + 2.0 * BUTTON_PAD).ceil(), BUTTON_H),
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

fn draw_waveform(pm: &mut Pixmap, levels: &[f32], style: PillStyle, x: f32, cy: f32, k: f32, scratch: &mut HudScratch) {
    let bars = hud::center_bars(levels, style.bars());
    let (bw, gap, max) = (style.bar_width() * k, style.bar_spacing() * k, style.bar_max());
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
    // Glühen der lauten Spitzen (Schatten r 2,5) unter den Balken: alle Balken in eine wiederverwendete Scratch-Pixmap
    if rects.iter().any(|(_, l)| ((*l - 0.55) * 1.8).clamp(0.0, 1.0) > 0.0) {
        if let Some(spm) = ensure_pixmap(&mut scratch.scratch_pm, pm.width(), pm.height()) {
            for (r, l) in &rects {
                let peak = ((l - 0.55) * 1.8).clamp(0.0, 1.0);
                if peak > 0.0 {
                    any = true;
                    let path = capsule(r.x(), r.y(), r.width(), r.height(), r.width() / 2.0);
                    spm.fill_path(&path, &solid(col(BLACK, peak * 0.7)), FillRule::Winding, Transform::identity(), None);
                }
            }
            if any {
                alpha_into(spm, &mut scratch.glow_buf);
                blur_with_tmp(&mut scratch.glow_buf, &mut scratch.blur_tmp, pm.width() as usize, pm.height() as usize, 1.25 * k);
                composite_alpha(pm, &scratch.glow_buf, VERMILION, 1.0, 0, None);
            }
        }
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

/// Knopf der Handlung: Kapsel in Weiß 16 % (unter der Maus 24 %), Beschriftung in Weiß
fn draw_button(pm: &mut Pixmap, label: &str, x: f32, cy: f32, w: f32, size: f32, hovering: bool, k: f32) {
    let h = BUTTON_H * k;
    let shape = capsule(x, cy - h / 2.0, w, h, h / 2.0);
    pm.fill_path(&shape, &solid(col(WHITE, if hovering { 0.24 } else { 0.16 })), FillRule::Winding, Transform::identity(), None);
    draw_text(pm, label, x + BUTTON_PAD * k, baseline_for(cy, size * k), size * k, WHITE, 1.0, false);
}

/// Schloss unten rechts am Signet (`lock.fill` in Tell macOS): eingerastete Aufnahme, Hände frei
fn draw_lock(pm: &mut Pixmap, cx: f32, cy: f32, k: f32) {
    if let Some(badge) = PathBuilder::from_circle(cx, cy, 5.0 * k) {
        pm.fill_path(&badge, &solid(col(PILL_TOP, 1.0)), FillRule::Winding, Transform::identity(), None);
    }
    let (bw, bh) = (5.0 * k, 3.6 * k);
    if let Some(body) = SkRect::from_xywh(cx - bw / 2.0, cy - 0.4 * k, bw, bh) {
        pm.fill_rect(body, &solid(col(WHITE, 1.0)), Transform::identity(), None);
    }
    let r = 1.6 * k;
    let mut pb = PathBuilder::new();
    pb.move_to(cx - r, cy - 0.4 * k);
    pb.line_to(cx - r, cy - 1.6 * k);
    pb.cubic_to(cx - r, cy - 1.6 * k - 1.33 * r, cx + r, cy - 1.6 * k - 1.33 * r, cx + r, cy - 1.6 * k);
    pb.line_to(cx + r, cy - 0.4 * k);
    if let Some(p) = pb.finish() {
        pm.stroke_path(&p, &solid(col(WHITE, 1.0)), &stroke(1.1 * k, LineCap::Butt), Transform::identity(), None);
    }
}

/// Zielrahmen beim Ziehen (`SnapGuidePanel` in Tell macOS): wo die Pille beim Loslassen andockt. Kapsel der Größe `w` × `h`
/// (Pixel) in Weiß 10 %, dunkler Rand 2 px und weiß gestrichelte Linie darüber.
pub fn render_dock_guide(w: u32, h: u32, scale: f32) -> Option<Pixmap> {
    let mut pm = Pixmap::new(w, h)?;
    let (wf, hf) = (w as f32, h as f32);
    let k = scale.max(1.0);
    let fill = capsule(0.0, 0.0, wf, hf, hf / 2.0);
    pm.fill_path(&fill, &solid(col(WHITE, 0.10)), FillRule::Winding, Transform::identity(), None);
    let outer = capsule(k, k, wf - 2.0 * k, hf - 2.0 * k, (hf - 2.0 * k) / 2.0);
    pm.stroke_path(&outer, &solid(col(BLACK, 0.18)), &stroke(2.0 * k, LineCap::Butt), Transform::identity(), None);
    let inner = capsule(0.5 * k, 0.5 * k, wf - k, hf - k, (hf - k) / 2.0);
    let dashed = Stroke { dash: tiny_skia::StrokeDash::new(vec![4.0 * k, 3.0 * k], 0.0), ..stroke(k, LineCap::Butt) };
    pm.stroke_path(&inner, &solid(col(WHITE, 0.55)), &dashed, Transform::identity(), None);
    Some(pm)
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

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct ShellKey {
    wdp_bits: u32,
    hdp_bits: u32,
    scale_bits: u32,
    style: PillStyle,
}

/// Vorberechnete statische Ebenen einer Kapselgröße `(wdp, hdp, scale, style)`:
/// Schatten, Glas, Specular-Rand sowie vorberechnete Unschärfe-Masken für Unterlicht und Kernglühen.
struct CachedShell {
    cw: u32,
    ch: u32,
    px: f32,
    py: f32,
    pw: f32,
    ph: f32,
    /// Umgebungs-/Kontaktschatten + Obsidian-Glas (hinter Kernglühen und Rand)
    base_shell: Pixmap,
    /// Specular-Rand + äußere Haarlinie (über Kernglühen)
    rim_overlay: Pixmap,
    /// `base_shell` + `rim_overlay` zusammen (direkt kopierbar, wenn `glow == 0` oder `Compact`)
    full_shell: Pixmap,
    /// Vorberechneter unscharfer Alpha-Puffer für das Ambient-Unterlicht
    underlight_alpha: Option<Vec<f32>>,
    /// Vorberechneter unscharfer, bereits auf die Kapsel beschnittener Alpha-Puffer für das Kernglühen
    core_glow_alpha: Option<Vec<f32>>,
}

impl CachedShell {
    fn build(wdp: f32, hdp: f32, style: PillStyle, scale: f32, blur_tmp: &mut Vec<f32>) -> Self {
        let k = scale;
        let pad = CANVAS_PAD;
        let cw = (((wdp + 2.0 * pad) * k).ceil() as u32).max(1);
        let ch = (((hdp + 2.0 * pad) * k).ceil() as u32).max(1);
        let (px, py, pw, ph) = (pad * k, pad * k, wdp * k, hdp * k);
        let radius = (style.height() / 2.0) * k;
        let body = capsule(px, py, pw, ph, radius);
        let (w, h) = (cw as usize, ch as usize);

        // Unterlicht-Maske (nur Ambient)
        let underlight_alpha = if style.underlight() > 0.0 {
            SkRect::from_xywh(px + pw / 2.0 - 60.0 * k, py + ph + 2.0 * k - 8.0 * k, 120.0 * k, 16.0 * k).map(|r| {
                let oval = PathBuilder::from_oval(r).expect("Oval");
                let mut a = shape_alpha(cw, ch, &oval, &solid(col(BLACK, 1.0)), Transform::identity());
                blur_with_tmp(&mut a, blur_tmp, w, h, 6.5 * k);
                a
            })
        } else {
            None
        };

        // Basis: Umgebungs- und Kontaktschatten + Obsidian-Glas
        let mut base_shell = Pixmap::new(cw, ch).expect("Größe");
        let shape = shape_alpha(cw, ch, &body, &solid(col(BLACK, 1.0)), Transform::identity());
        let mut ambient = shape.clone();
        blur_with_tmp(&mut ambient, blur_tmp, w, h, 7.0 * k);
        composite_alpha(&mut base_shell, &ambient, BLACK, 0.30 * PILL_OPACITY, (5.0 * k).round() as i32, None);
        let mut contact = shape;
        blur_with_tmp(&mut contact, blur_tmp, w, h, 0.5 * k);
        composite_alpha(&mut base_shell, &contact, BLACK, 0.30 * PILL_OPACITY, (0.5 * k).round().max(1.0) as i32, None);

        let stops = vec![GradientStop::new(0.0, col(PILL_TOP, PILL_OPACITY)), GradientStop::new(1.0, col(PILL_BOTTOM, PILL_OPACITY))];
        if let Some(sh) = LinearGradient::new(Point::from_xy(0.0, py), Point::from_xy(0.0, py + ph), stops, SpreadMode::Pad, Transform::identity()) {
            base_shell.fill_path(&body, &shader_paint(sh), FillRule::Winding, Transform::identity(), None);
        }

        // Kernglühen-Maske (Sculpted, Ambient), direkt mit der Kapselmaske vormultipliziert
        let core_glow_alpha = if style.core_glow() > 0.0 {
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
                blur_with_tmp(&mut a, blur_tmp, w, h, 3.0 * k);
                let mut clip = Mask::new(cw, ch).expect("Maske");
                clip.fill_path(&body, FillRule::Winding, true, Transform::identity());
                for (v, &c) in a.iter_mut().zip(clip.data()) {
                    *v *= c as f32 / 255.0;
                }
                Some(a)
            } else {
                None
            }
        } else {
            None
        };

        // Specular-Rand (innen, 0,75 dp) und äußere Haarlinie (0,5 dp)
        let mut rim_overlay = Pixmap::new(cw, ch).expect("Größe");
        let rim_w = 0.75 * k;
        let rim = capsule(px + rim_w / 2.0, py + rim_w / 2.0, pw - rim_w, ph - rim_w, radius - rim_w / 2.0);
        let stops = vec![GradientStop::new(0.0, col(WHITE, 0.24)), GradientStop::new(1.0, col(WHITE, 0.07))];
        if let Some(sh) = LinearGradient::new(Point::from_xy(0.0, py), Point::from_xy(0.0, py + ph), stops, SpreadMode::Pad, Transform::identity()) {
            rim_overlay.stroke_path(&rim, &shader_paint(sh), &stroke(rim_w, LineCap::Round), Transform::identity(), None);
        }
        let hw = 0.5 * k;
        let hair = capsule(px - hw / 2.0, py - hw / 2.0, pw + hw, ph + hw, radius + hw / 2.0);
        rim_overlay.stroke_path(&hair, &solid(col(BLACK, 0.5)), &stroke(hw, LineCap::Round), Transform::identity(), None);

        let mut full_shell = base_shell.clone();
        full_shell.draw_pixmap(0, 0, rim_overlay.as_ref(), &PixmapPaint::default(), Transform::identity(), None);

        Self { cw, ch, px, py, pw, ph, base_shell, rim_overlay, full_shell, underlight_alpha, core_glow_alpha }
    }
}

const MAX_CACHED_SHELLS: usize = 8;

/// Wiederverwendbarer Pillen-Renderer für 30–60 fps: cacht statische Glas-/Schatten-Ebenen je `(Größe, Stil, Skalierung)`
/// und verwendet Arbeits-`Pixmap`, Alpha-/Blur-Puffer sowie BGRA-Ausgabepuffer wieder.
#[derive(Default)]
pub struct HudRenderer {
    shells: Vec<(ShellKey, CachedShell)>,
    canvas: Option<Pixmap>,
    scratch: HudScratch,
    bgra: Vec<u32>,
}

impl HudRenderer {
    pub fn new() -> Self {
        Self::default()
    }

    /// Anzahl aktuell gecachter Kapsel-Ebenen (für Tests/Diagnose)
    pub fn cached_shells(&self) -> usize {
        self.shells.len()
    }

    fn shell_index(&mut self, wdp: f32, hdp: f32, style: PillStyle, scale: f32) -> usize {
        let key = ShellKey { wdp_bits: wdp.to_bits(), hdp_bits: hdp.to_bits(), scale_bits: scale.to_bits(), style };
        if let Some(pos) = self.shells.iter().position(|(k, _)| *k == key) {
            // LRU: zuletzt genutzten Eintrag ans Ende ziehen
            if pos + 1 < self.shells.len() {
                let entry = self.shells.remove(pos);
                self.shells.push(entry);
            }
            return self.shells.len() - 1;
        }
        if self.shells.len() >= MAX_CACHED_SHELLS {
            self.shells.remove(0);
        }
        let shell = CachedShell::build(wdp, hdp, style, scale, &mut self.scratch.blur_tmp);
        self.shells.push((key, shell));
        self.shells.len() - 1
    }

    /// Pille in den internen Arbeits-`Pixmap` zeichnen (ohne Neu-Allokation bei gleicher Größe).
    pub fn render_pill(&mut self, scene: &PillScene, scale: f32) -> (&Pixmap, PillGeometry) {
        let k = scale;
        let style = scene.style;
        let (wdp, hdp) = pill_size(scene);
        let idx = self.shell_index(wdp, hdp, style, scale);
        let shell = &self.shells[idx].1;
        let (cw, ch, px, py, pw, ph) = (shell.cw, shell.ch, shell.px, shell.py, shell.pw, shell.ph);
        let glow = match scene.content {
            PillContent::Recording { audio: AudioState::Live, .. } | PillContent::Preview => hud::glow(&scene.levels),
            _ => 0.0,
        };

        let needs_new = self.canvas.as_ref().is_none_or(|pm| pm.width() != cw || pm.height() != ch);
        if needs_new {
            self.canvas = Pixmap::new(cw, ch);
        }
        let pm = self.canvas.as_mut().expect("Größe");

        if glow > 0.0 && (shell.underlight_alpha.is_some() || shell.core_glow_alpha.is_some()) {
            if let Some(under) = &shell.underlight_alpha {
                pm.data_mut().fill(0);
                composite_alpha(pm, under, VERMILION, style.underlight() * glow, 0, None);
                pm.draw_pixmap(0, 0, shell.base_shell.as_ref(), &PixmapPaint::default(), Transform::identity(), None);
            } else {
                pm.data_mut().copy_from_slice(shell.base_shell.data());
            }
            if let Some(core) = &shell.core_glow_alpha {
                composite_alpha(pm, core, VERMILION, style.core_glow() * glow, 0, None);
            }
            pm.draw_pixmap(0, 0, shell.rim_overlay.as_ref(), &PixmapPaint::default(), Transform::identity(), None);
        } else {
            pm.data_mut().copy_from_slice(shell.full_shell.data());
        }

        // Inhalt
        let cy = py + ph / 2.0;
        let mut x = px + style.padding() * k;
        let mut cancel = None;
        let mut action = None;
        let locked = matches!(scene.content, PillContent::Recording { locked: true, .. }) && !scene.hovering;
        let its = items(scene);
        for (it, gap) in &its {
            let (iw, _) = item_size(it, style);
            match it {
                Item::Mark(spec, slot) => {
                    let size = 16.0 * k;
                    let mx = x + (slot * k - size) / 2.0;
                    draw_mark_with_scratch(pm, mx, cy - size / 2.0, size, spec, &mut self.scratch);
                    if locked {
                        draw_lock(pm, mx + size, cy + size / 2.0 - 1.5 * k, k);
                    }
                }
                Item::Cancel => {
                    draw_cancel(pm, x, cy, k);
                    cancel = Some((x, cy - 9.0 * k, 18.0 * k, 18.0 * k));
                }
                Item::Wave(levels) => draw_waveform(pm, levels, style, x, cy, k, &mut self.scratch),
                Item::Text { lines, color, alpha, tabular, size } => {
                    let lh = size * LINE_GAP * k;
                    let top = cy - lh * lines.len() as f32 / 2.0;
                    for (i, line) in lines.iter().enumerate() {
                        let lcy = top + lh * (i as f32 + 0.5);
                        draw_text(pm, line, x, baseline_for(lcy, size * k), size * k, *color, *alpha, *tabular);
                    }
                }
                Item::Triangle => draw_triangle(pm, x, cy, k),
                Item::MicSlash => draw_mic_slash(pm, x, cy, k),
                Item::Grip => draw_grip(pm, x, cy, k),
                Item::Button(label) => {
                    draw_button(pm, label, x, cy, iw * k, style.font_size(), scene.hovering, k);
                    action = Some((x, cy - BUTTON_H * k / 2.0, iw * k, BUTTON_H * k));
                }
            }
            x += (iw + gap) * k;
        }
        (self.canvas.as_ref().expect("Größe"), PillGeometry { x: px, y: py, w: pw, h: ph, cancel, action })
    }

    /// Pille zeichnen und direkt in den wiederverwendeten BGRA-Puffer wandeln (`(pixel, breite, höhe, geometrie)`).
    pub fn render_pill_bgra(&mut self, scene: &PillScene, scale: f32, premultiplied: bool) -> (&[u32], u32, u32, PillGeometry) {
        let (_, g) = self.render_pill(scene, scale);
        let pm = self.canvas.as_ref().expect("Größe");
        let (w, h) = (pm.width(), pm.height());
        let len = (w as usize) * (h as usize);
        self.bgra.resize(len, 0);
        to_bgra_into(pm, premultiplied, &mut self.bgra);
        (&self.bgra, w, h, g)
    }
}

/// Pille in ein Bild mit transparentem Rand (Schatten) zeichnen. `scale` = Pixel je dp (1 = 100 %, 2 = 200 %).
pub fn render_pill(scene: &PillScene, scale: f32) -> (Pixmap, PillGeometry) {
    let mut renderer = HudRenderer::new();
    let (_, g) = renderer.render_pill(scene, scale);
    (renderer.canvas.take().expect("Größe"), g)
}

// MARK: Ausgabe

/// BGRA-Pixel (0xAARRGGBB) direkt in einen Ziel-Slice schreiben (ohne Allokation, z. B. direkt in eine DIBSection).
pub fn to_bgra_into(pm: &Pixmap, premultiplied: bool, dst: &mut [u32]) {
    debug_assert_eq!(dst.len(), pm.pixels().len());
    for (out, p) in dst.iter_mut().zip(pm.pixels()) {
        let c = if premultiplied {
            (p.red(), p.green(), p.blue(), p.alpha())
        } else {
            let d = p.demultiply();
            (d.red(), d.green(), d.blue(), d.alpha())
        };
        *out = (c.3 as u32) << 24 | (c.0 as u32) << 16 | (c.1 as u32) << 8 | c.2 as u32;
    }
}

/// BGRA-Pixel als `u32` (0xAARRGGBB), Zeilen von oben; `premultiplied` für `UpdateLayeredWindow`, sonst gerades Alpha
/// (Symbole per `CreateIconIndirect`)
pub fn to_bgra(pm: &Pixmap, premultiplied: bool) -> Vec<u32> {
    let mut out = vec![0u32; pm.pixels().len()];
    to_bgra_into(pm, premultiplied, &mut out);
    out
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
        content: PillContent::Recording { cancel_hint: false, elapsed, audio, fly: None, locked: false },
        levels: hud::sample_levels(),
        hovering,
    };
    let other = |content: PillContent| PillScene { style: PillStyle::Compact, content, levels: hud::sample_levels(), hovering: false };
    vec![
        ("Aufnahme (< 5 s, kein Timer)", rec(2.0, AudioState::Live, false)),
        ("Aufnahme ab 5 s mit Timer", rec(12.0, AudioState::Live, false)),
        ("Bereit, noch kein Audio", rec(0.4, AudioState::Waiting, false)),
        ("Hover: × bricht ab", rec(8.0, AudioState::Live, true)),
        ("Verarbeitung", other(PillContent::Processing { sheen: 0.45, label: Some("Wandle um …".into()) })),
        ("Fertig", other(PillContent::Hit { label: "Eingefügt".into(), t: 2.0 })),
        ("Gesendet", other(PillContent::Hit { label: "Gesendet".into(), t: 2.0 })),
        ("Mikrofon stumm", rec(3.0, AudioState::Silent, false)),
        ("Kein Signal", rec(3.0, AudioState::NoSignal, false)),
        ("Hinweis / Schutz", other(PillContent::Warning { text: "Passwortfeld: nicht gespeichert".into() })),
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
    let scene = PillScene { style: PillStyle::Compact, content: PillContent::Recording { cancel_hint: false, elapsed: 12.0, audio: AudioState::Live, fly: None, locked: false }, levels: hud::sample_levels(), hovering: false };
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
        // symmetrisch um die Apfelachse (15,5 im 32er-Raster)
        assert!(((l + r) / 2.0 - 15.5 * 18.0 / 32.0).abs() < 1e-3);
        // Pfeil im 45°-Schuss auf x + y = 18, ganz im Kasten
        let arrow = mark::arrow(0.0).bounds();
        assert!((arrow.right() + arrow.top() - 18.0).abs() < 1e-3 && (arrow.left() + arrow.bottom() - 18.0).abs() < 1e-3);
        assert!(arrow.right() <= 18.0 && arrow.top() >= 0.0 && arrow.left() >= 0.0 && arrow.bottom() <= 18.0);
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
        // Bereit: Pfeil in Ruhelage wie auf dem Mac, Elfenbein; Hören atmet mit dem Pegel
        let ready = MarkSpec::pill(MarkState::Ready);
        assert_eq!(ready.arrows[0].shift, 0.0);
        assert!(matches!(ready.apple, AppleFill::Solid(c) if c.red() > 0.9 && c.green() > 0.9));
        assert!((MarkSpec::pill(MarkState::Listening { level: 1.0, fly: None }).scale - 1.06).abs() < 1e-6);
        assert!(matches!(MarkSpec::pill(MarkState::Cold).apple, AppleFill::Outline(..)));
    }

    #[test]
    fn pill_is_an_obsidian_capsule_with_soft_shadow_and_transparent_corners() {
        for style in PillStyle::ALL {
            let scene = PillScene { style, content: PillContent::Recording { cancel_hint: false, elapsed: 12.0, audio: AudioState::Live, fly: None, locked: false }, levels: hud::sample_levels(), hovering: false };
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
    fn armed_recording_keeps_wave_and_timer_beside_escape_hint() {
        let scene = PillScene {
            style: PillStyle::Compact,
            content: PillContent::Recording { cancel_hint: true, elapsed: 240.0, audio: AudioState::Live, fly: None, locked: false },
            levels: hud::sample_levels(),
            hovering: false,
        };
        let row = items(&scene);
        assert!(row.iter().any(|(item, _)| matches!(item, Item::Wave(_))));
        for label in ["Nochmal Esc zum Abbrechen", "4:00"] {
            assert!(row.iter().any(|(item, _)| matches!(item, Item::Text { lines, .. } if lines == &[label])));
        }
    }

    #[test]
    fn hover_shows_the_cancel_button_and_states_change_the_width() {
        let base = PillScene { style: PillStyle::Compact, content: PillContent::Recording { cancel_hint: false, elapsed: 2.0, audio: AudioState::Live, fly: None, locked: false }, levels: hud::sample_levels(), hovering: false };
        let (_, g) = render_pill(&base, 1.0);
        assert!(g.cancel.is_none());
        let (_, h) = render_pill(&PillScene { hovering: true, ..base.clone() }, 1.0);
        assert!(h.cancel.is_some());
        let (w_rec, _) = pill_size(&base);
        let (w_timer, _) = pill_size(&PillScene { content: PillContent::Recording { cancel_hint: false, elapsed: 12.0, audio: AudioState::Live, fly: None, locked: false }, ..base.clone() });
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

    #[test]
    fn hud_renderer_reuses_shell_cache_and_matches_fresh_render() {
        let mut renderer = HudRenderer::new();
        for style in PillStyle::ALL {
            let s1 = PillScene {
                style,
                content: PillContent::Recording { cancel_hint: false, elapsed: 2.0, audio: AudioState::Live, fly: None, locked: false },
                levels: hud::sample_levels(),
                hovering: false,
            };
            let (fresh_pm, fresh_g) = render_pill(&s1, 1.5);
            let (cached_pm, cached_g) = renderer.render_pill(&s1, 1.5);
            assert_eq!(cached_g, fresh_g);
            assert_eq!(cached_pm.data(), fresh_pm.data(), "erster Lauf identisch für {style:?}");
            let shells_after_first = renderer.cached_shells();

            // Zweiter Frame mit geänderten Pegeln, aber gleicher Kapselgröße -> Cache-Treffer
            let mut loud = hud::sample_levels();
            for v in &mut loud {
                *v = (*v * 0.8 + 0.2).min(1.0);
            }
            let s2 = PillScene { levels: loud, ..s1.clone() };
            let (fresh2, _) = render_pill(&s2, 1.5);
            let (bgra, w, h, _) = renderer.render_pill_bgra(&s2, 1.5, true);
            assert_eq!((w, h), (fresh2.width(), fresh2.height()));
            assert_eq!(bgra, to_bgra(&fresh2, true).as_slice());
            assert_eq!(renderer.cached_shells(), shells_after_first, "Shell-Cache wiederverwendet");
        }
        assert_eq!(renderer.cached_shells(), PillStyle::ALL.len());
    }

    #[test]
    fn action_notice_renders_glyph_text_and_label() {
        let action = PillAction { id: "undo".into(), label: "Rückgängig".into() };
        let scene = |content| PillScene { style: PillStyle::Compact, content, levels: hud::sample_levels(), hovering: false };
        let info = scene(PillContent::Info { text: "Eingefügt".into() });
        let with_action = scene(PillContent::Action { glyph: NoticeKind::Info, text: "Eingefügt".into(), action: action.clone() });
        assert!(pill_size(&with_action).0 > pill_size(&info).0, "Handlung macht die Pille breiter");
        let parts = items(&with_action);
        assert!(matches!(parts.first(), Some((Item::Mark(..), _))));
        assert!(matches!(parts.last(), Some((Item::Button(label), _)) if label == "Rückgängig"), "Knopf wie Tell macOS, kein Vermilion");
        let warning = scene(PillContent::Action { glyph: NoticeKind::Warning, text: "Passwortfeld".into(), action });
        assert!(matches!(items(&warning).first(), Some((Item::Triangle, _))));
        // lange Zeilen brechen um, die Handlung bleibt daneben
        let long = scene(PillContent::Action { glyph: NoticeKind::Info, text: "Tell läuft. AltGr halten und sprechen. ".repeat(6), action: PillAction { id: "x".into(), label: "Öffnen".into() } });
        let (w, h) = pill_size(&long);
        assert!(w <= MAX_TEXT_DP + 60.0 && h > 40.0, "{w} × {h}");
        let (pm, g) = render_pill(&with_action, 2.0);
        assert!(g.w > 0.0 && g.cancel.is_none() && pm.width() > 0);
        // Trefferfläche des Knopfs: rechts in der Kapsel, ganz innerhalb, und dort ist wirklich die helle Kapsel gezeichnet
        let (ax, ay, aw, ah) = g.action.expect("Knopf hat eine Trefferfläche");
        assert!(ax > g.x + g.w / 2.0 && ax + aw <= g.x + g.w && ay >= g.y && ay + ah <= g.y + g.h, "{:?} in {g:?}", g.action);
        assert!((ah - BUTTON_H * 2.0).abs() < 0.01 && aw > 40.0);
        let px = |x: f32, y: f32| pm.pixel(x as u32, y as u32).unwrap();
        let (inside, outside) = (px(ax + 3.0, ay + ah / 2.0), px(ax - 4.0, ay + ah / 2.0));
        assert!(inside.red() > outside.red(), "Knopf heller als die Kapsel daneben: {inside:?} / {outside:?}");
        let (_, plain) = render_pill(&info, 2.0);
        assert!(plain.action.is_none(), "ohne Handlung kein Knopf");
    }

    #[test]
    fn latched_recording_draws_the_lock_and_hover_swaps_it_for_cancel() {
        let rec = |locked, hovering| PillScene {
            style: PillStyle::Compact,
            content: PillContent::Recording { cancel_hint: false, elapsed: 2.0, audio: AudioState::Live, fly: None, locked },
            levels: hud::sample_levels(),
            hovering,
        };
        let (open, g) = render_pill(&rec(false, false), 2.0);
        let (locked, gl) = render_pill(&rec(true, false), 2.0);
        assert_eq!(g, gl, "Schloss ändert die Größe nicht");
        // Schloss sitzt unten rechts am Signet: dort unterscheiden sich die Bilder, links davon nicht
        let k = 2.0;
        let mark_x = g.x + PillStyle::Compact.padding() * k + k;
        let lock = (mark_x + 16.0 * k, g.y + g.h / 2.0 + 8.0 * k - 1.5 * k);
        let differs = |x: f32, y: f32| open.pixel(x as u32, y as u32) != locked.pixel(x as u32, y as u32);
        assert!(differs(lock.0, lock.1 - 1.0 * k), "Schloss gezeichnet");
        assert!(!differs(g.x + 2.0, g.y + g.h / 2.0), "Rest der Kapsel unverändert");
        let (hover_open, _) = render_pill(&rec(false, true), 2.0);
        let (hover_locked, _) = render_pill(&rec(true, true), 2.0);
        assert_eq!(hover_open.data(), hover_locked.data(), "unter der Maus steht das × statt des Schlosses");
    }

    #[test]
    fn dock_guide_is_a_dashed_capsule_with_a_clear_middle() {
        let pm = render_dock_guide(200, 40, 1.0).expect("Bild");
        let a = |x: u32, y: u32| pm.pixel(x, y).unwrap().alpha();
        assert_eq!(a(0, 0), 0, "Ecke außerhalb der Kapsel bleibt durchsichtig");
        let middle = a(100, 20);
        assert!(middle > 0 && middle < 60, "Innen nur ein Hauch Weiß: {middle}");
        let edge: Vec<u8> = (20..180).map(|x| a(x, 0)).collect();
        assert!(edge.iter().any(|&v| v > 120) && edge.iter().any(|&v| v < 100), "gestrichelte Kante: {edge:?}");
        assert!(render_dock_guide(0, 40, 1.0).is_none());
    }
}
