//! Studio-Finish für Videoclips auf der CPU (BGRA, oben links), plattformneutral und headless testbar.
//!
//! Spiegelt `ClipStudioLayout`, `ClipClickRipple` und die Kamera-Bubble aus `TellCore/Sources/TellClips/` (macOS 5.5.5):
//! - `Obsidian`: Fläche `#1B1D24` → `#0B0C10`, Bild mittig mit 6,5 % Rand (kurze Seite), runde Ecken (1,6 % der
//!   Bildbreite, mindestens 4 px) mit geglätteter Kante, feiner heller Rand (weiß 10 %), weicher Schatten darunter.
//! - `Original`: Bild füllt die Fläche (Letterbox auf `#0B0C10`), ohne Rand und Schatten.
//! - Klick-Ring (beide Stile): 0,55 s, Radius 1 % → 5,5 % der Bildhöhe mit Ease-out, Schichten Vermilion-Schein,
//!   weißer Rand, Vermilion-Kern, Deckkraft `(1-p)^1.6`.
//! - Kamera-Bubble unten links (rund, gespiegelt, heller Rand, weicher Schatten), nur wenn Kamerabilder kommen.
//!
//! Alles Statische (Fläche + Schatten, Eckmaske, Rand, Abtasttabellen, Bubble-Maske) wird einmal je Aufnahme gerechnet;
//! pro Bild bleiben Kopieren, bilineares Skalieren und die wenigen Kantenpixel.
use crate::clips::StudioStyle;
use std::io;

/// Klick während der Aufnahme: Sekunde seit Start, Punkt normiert auf die Aufnahmefläche (0…1, oben links)
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct ClickEvent {
    pub t: f64,
    pub nx: f32,
    pub ny: f32,
}

impl ClickEvent {
    pub fn is_inside(&self) -> bool {
        (0.0..=1.0).contains(&self.nx) && (0.0..=1.0).contains(&self.ny)
    }
}

/// Kürzester Zuschnitt in Sekunden
pub const MIN_TRIM_SEC: f64 = 0.5;

/// Start/Ende eines Zuschnitts auf die Videolänge begrenzen. `None` = ganzes Video (nichts weggeschnitten oder
/// ungültige Eingaben). Ein zu kurzer Rest wird auf `MIN_TRIM_SEC` gestreckt, solange das Video so lang ist.
pub fn normalize_trim(start: f64, end: f64, duration: f64) -> Option<(f64, f64)> {
    if !(duration.is_finite() && duration > 0.) || !start.is_finite() || !end.is_finite() {
        return None;
    }
    let s = start.clamp(0., duration);
    let mut e = if end <= 0. { duration } else { end.clamp(0., duration) };
    if e < s + MIN_TRIM_SEC {
        e = (s + MIN_TRIM_SEC).min(duration);
    }
    let s = s.min((e - MIN_TRIM_SEC).max(0.));
    if s <= 0.005 && e >= duration - 0.005 {
        return None;
    }
    Some(((s * 1000.).round() / 1000., (e * 1000.).round() / 1000.))
}

pub const RIPPLE_DURATION: f64 = 0.55;
pub const RIPPLE_START_RADIUS: f32 = 0.01;
pub const RIPPLE_END_RADIUS: f32 = 0.055;

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct RippleState {
    pub nx: f32,
    pub ny: f32,
    /// Anteil der Bildhöhe
    pub radius: f32,
    pub opacity: f32,
}

/// Sichtbare Ringe zur Zeit t. Klicks außerhalb der Aufnahmefläche zeigen nichts.
pub fn ripple_states(t: f64, clicks: &[ClickEvent]) -> Vec<RippleState> {
    clicks
        .iter()
        .filter_map(|c| {
            let age = t - c.t;
            if !c.is_inside() || !(0.0..RIPPLE_DURATION).contains(&age) {
                return None;
            }
            let p = age / RIPPLE_DURATION;
            let grow = 1. - (1. - p).powi(3);
            Some(RippleState {
                nx: c.nx,
                ny: c.ny,
                radius: RIPPLE_START_RADIUS + (RIPPLE_END_RADIUS - RIPPLE_START_RADIUS) * grow as f32,
                opacity: (1. - p).powf(1.6) as f32,
            })
        })
        .collect()
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Rect {
    pub x: i32,
    pub y: i32,
    pub w: u32,
    pub h: u32,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct StudioLayout {
    pub canvas_w: u32,
    pub canvas_h: u32,
    pub frame: Rect,
    pub corner_radius: f32,
    pub shadow_blur: f32,
    pub shadow_offset: f32,
}

pub const PADDING_FRACTION: f32 = 0.065;
pub const RADIUS_FRACTION: f32 = 0.016;
pub const SHADOW_BLUR_FRACTION: f32 = 0.028;
pub const SHADOW_OFFSET_FRACTION: f32 = 0.014;

fn aspect_fit(cw: f32, ch: f32, bx: f32, by: f32, bw: f32, bh: f32) -> (f32, f32, f32, f32) {
    let k = (bw / cw.max(1.)).min(bh / ch.max(1.));
    let (w, h) = (cw * k, ch * k);
    (bx + (bw - w) / 2., by + (bh - h) / 2., w, h)
}

impl StudioLayout {
    pub fn new(style: StudioStyle, canvas_w: u32, canvas_h: u32, content_w: u32, content_h: u32) -> Self {
        let (cw, ch) = (canvas_w as f32, canvas_h as f32);
        let short = cw.min(ch);
        let pad = match style {
            StudioStyle::Obsidian => (short * PADDING_FRACTION).round(),
            StudioStyle::Original => 0.,
        };
        let (x, y, w, h) = aspect_fit(content_w as f32, content_h as f32, pad, pad, cw - 2. * pad, ch - 2. * pad);
        let frame = Rect {
            x: x.round() as i32,
            y: y.round() as i32,
            w: (w.round() as u32).clamp(1, canvas_w),
            h: (h.round() as u32).clamp(1, canvas_h),
        };
        let studio = style == StudioStyle::Obsidian;
        StudioLayout {
            canvas_w,
            canvas_h,
            frame,
            corner_radius: if studio { (frame.w as f32 * RADIUS_FRACTION).round().max(4.) } else { 0. },
            shadow_blur: if studio { short * SHADOW_BLUR_FRACTION } else { 0. },
            shadow_offset: if studio { short * SHADOW_OFFSET_FRACTION } else { 0. },
        }
    }
    /// Normierter Punkt im Videobild → Pixel auf der Fläche
    pub fn canvas_point(&self, nx: f32, ny: f32) -> (f32, f32) {
        (self.frame.x as f32 + nx * self.frame.w as f32, self.frame.y as f32 + ny * self.frame.h as f32)
    }
}

/// Ausgabegröße für H.264: Seitenverhältnis der Quelle, höchstens `max_w`×`max_h`, gerade Kantenlängen, mindestens 2.
pub fn output_size(src_w: u32, src_h: u32, max_w: u32, max_h: u32) -> (u32, u32) {
    let k = (max_w as f64 / src_w.max(1) as f64).min(max_h as f64 / src_h.max(1) as f64).min(1.);
    let even = |v: f64| ((v.floor() as u32) & !1).max(2);
    (even(src_w as f64 * k), even(src_h as f64 * k))
}

/// Signierter Abstand eines Punkts zum abgerundeten Rechteck (negativ = innen)
fn rounded_rect_sd(px: f32, py: f32, x: f32, y: f32, w: f32, h: f32, r: f32) -> f32 {
    let (hw, hh) = (w / 2., h / 2.);
    let r = r.min(hw).min(hh);
    let qx = (px - (x + hw)).abs() - (hw - r);
    let qy = (py - (y + hh)).abs() - (hh - r);
    let outside = (qx.max(0.).powi(2) + qy.max(0.).powi(2)).sqrt();
    outside + qx.max(qy).min(0.) - r
}

fn smoothstep(e0: f32, e1: f32, x: f32) -> f32 {
    let t = ((x - e0) / (e1 - e0)).clamp(0., 1.);
    t * t * (3. - 2. * t)
}

#[inline]
fn blend(px: &mut [u8], b: u8, g: u8, r: u8, a: f32) {
    if a <= 0. {
        return;
    }
    let a = (a.min(1.) * 256.) as u32;
    let ia = 256 - a;
    px[0] = ((px[0] as u32 * ia + b as u32 * a) >> 8) as u8;
    px[1] = ((px[1] as u32 * ia + g as u32 * a) >> 8) as u8;
    px[2] = ((px[2] as u32 * ia + r as u32 * a) >> 8) as u8;
    px[3] = 255;
}

/// Kamerabild (BGRA, oben links)
#[derive(Debug, Clone, Copy)]
pub struct WebcamFrame<'a> {
    pub width: u32,
    pub height: u32,
    pub bgra: &'a [u8],
}

struct Bubble {
    cam: (u32, u32),
    x: i32,
    y: i32,
    size: u32,
    /// je Pixel des Quadrats: Quellindex in der Kamera (oder u32::MAX), Bilddeckung, Randdeckung, Schatten
    cells: Vec<(u32, u8, u8, u8)>,
}

pub struct StudioRenderer {
    style: StudioStyle,
    layout: StudioLayout,
    src_w: u32,
    src_h: u32,
    background: Vec<u8>,
    /// Deckung des Bilds je Pixel des Rahmens (255 = innen)
    mask: Vec<u8>,
    /// Kantenpixel des hellen Rands: (Index auf der Fläche, Deckung)
    rim: Vec<(u32, u8)>,
    x_map: Vec<(u32, u32)>,
    y_map: Vec<(u32, u32)>,
    scale: f32,
    bubble: Option<Bubble>,
}

const OBSIDIAN_TOP: [u8; 3] = [0x1B, 0x1D, 0x24];
const OBSIDIAN_BOTTOM: [u8; 3] = [0x0B, 0x0C, 0x10];

fn sample_map(dst: u32, src: u32) -> Vec<(u32, u32)> {
    let k = src as f32 / dst.max(1) as f32;
    (0..dst)
        .map(|i| {
            let s = ((i as f32 + 0.5) * k - 0.5).clamp(0., (src.max(1) - 1) as f32);
            let i0 = s.floor() as u32;
            (i0, ((s - i0 as f32) * 256.) as u32)
        })
        .collect()
}

impl StudioRenderer {
    pub fn new(style: StudioStyle, out_w: u32, out_h: u32, src_w: u32, src_h: u32) -> Self {
        let layout = StudioLayout::new(style, out_w, out_h, src_w, src_h);
        let f = layout.frame;
        let (fx, fy, fw, fh) = (f.x as f32, f.y as f32, f.w as f32, f.h as f32);
        let radius = layout.corner_radius;
        let mut background = vec![0u8; out_w as usize * out_h as usize * 4];
        for y in 0..out_h {
            let t = if out_h > 1 { y as f32 / (out_h - 1) as f32 } else { 0. };
            let (top, bottom) = match style {
                StudioStyle::Obsidian => (OBSIDIAN_TOP, OBSIDIAN_BOTTOM),
                StudioStyle::Original => (OBSIDIAN_BOTTOM, OBSIDIAN_BOTTOM),
            };
            let c: Vec<u8> = (0..3).map(|i| (top[i] as f32 + (bottom[i] as f32 - top[i] as f32) * t).round() as u8).collect();
            let row = &mut background[(y * out_w * 4) as usize..((y + 1) * out_w * 4) as usize];
            for (x, px) in row.chunks_exact_mut(4).enumerate() {
                px.copy_from_slice(&[c[2], c[1], c[0], 255]);
                if style == StudioStyle::Obsidian {
                    let sd = rounded_rect_sd(x as f32 + 0.5, y as f32 + 0.5, fx, fy + layout.shadow_offset, fw, fh, radius);
                    let a = 0.62 * (1. - smoothstep(-layout.shadow_blur, layout.shadow_blur * 1.6, sd));
                    blend(px, 0, 0, 0, a);
                }
            }
        }
        let mut mask = vec![255u8; f.w as usize * f.h as usize];
        let mut rim = vec![];
        if style == StudioStyle::Obsidian {
            // Nur der Rahmenrand (Ecken + 2-px-Band) braucht Rechenarbeit
            let band = radius.ceil() as u32 + 2;
            for y in 0..f.h {
                for x in 0..f.w {
                    let near = x < band || y < band || x + band >= f.w || y + band >= f.h;
                    if !near {
                        continue;
                    }
                    let sd = rounded_rect_sd(x as f32 + 0.5, y as f32 + 0.5, 0., 0., fw, fh, radius);
                    mask[(y * f.w + x) as usize] = ((0.5 - sd).clamp(0., 1.) * 255.) as u8;
                    let r = ((sd + 1.5).clamp(0., 1.) * (0.5 - sd).clamp(0., 1.) * 255.) as u8;
                    let (cx, cy) = (f.x + x as i32, f.y + y as i32);
                    if r > 0 && cx >= 0 && cy >= 0 && (cx as u32) < out_w && (cy as u32) < out_h {
                        rim.push((cy as u32 * out_w + cx as u32, r));
                    }
                }
            }
        }
        StudioRenderer {
            style,
            layout,
            src_w,
            src_h,
            background,
            mask,
            rim,
            x_map: sample_map(f.w, src_w),
            y_map: sample_map(f.h, src_h),
            scale: (out_h as f32 / 720.).max(0.75),
            bubble: None,
        }
    }

    pub fn layout(&self) -> &StudioLayout {
        &self.layout
    }
    pub fn style(&self) -> StudioStyle {
        self.style
    }
    pub fn out_size(&self) -> (u32, u32) {
        (self.layout.canvas_w, self.layout.canvas_h)
    }

    /// Ein Ausgabebild rendern. `src` ist BGRA mit `src_stride` Bytes je Zeile, `out` hat genau Ausgabegröße × 4.
    pub fn render(
        &mut self,
        src: &[u8],
        src_stride: usize,
        t: f64,
        clicks: &[ClickEvent],
        webcam: Option<WebcamFrame>,
        out: &mut [u8],
    ) {
        let (ow, oh) = self.out_size();
        let len = ow as usize * oh as usize * 4;
        if out.len() < len || src.len() < src_stride * self.src_h.saturating_sub(1) as usize + self.src_w as usize * 4 {
            return;
        }
        out[..len].copy_from_slice(&self.background);
        self.draw_frame(src, src_stride, out);
        for (idx, a) in &self.rim {
            let i = *idx as usize * 4;
            blend(&mut out[i..i + 4], 255, 255, 255, 0.10 * *a as f32 / 255.);
        }
        for ripple in ripple_states(t, clicks) {
            self.draw_ripple(ripple, out);
        }
        if let Some(cam) = webcam {
            self.draw_bubble(cam, out);
        }
    }

    fn draw_frame(&self, src: &[u8], stride: usize, out: &mut [u8]) {
        let f = self.layout.frame;
        let ow = self.layout.canvas_w as i32;
        let oh = self.layout.canvas_h as i32;
        let identity = f.w == self.src_w && f.h == self.src_h;
        for fy in 0..f.h {
            let cy = f.y + fy as i32;
            if cy < 0 || cy >= oh {
                continue;
            }
            let (y0, wy) = self.y_map[fy as usize];
            let y1 = (y0 + 1).min(self.src_h - 1);
            let row0 = &src[y0 as usize * stride..];
            let row1 = &src[y1 as usize * stride..];
            for fx in 0..f.w {
                let cx = f.x + fx as i32;
                if cx < 0 || cx >= ow {
                    continue;
                }
                let cov = self.mask[(fy * f.w + fx) as usize];
                if cov == 0 {
                    continue;
                }
                let o = (cy as usize * ow as usize + cx as usize) * 4;
                let mut px = [0u8; 4];
                if identity {
                    let s = fx as usize * 4;
                    px.copy_from_slice(&row0[s..s + 4]);
                } else {
                    let (x0, wx) = self.x_map[fx as usize];
                    let x1 = (x0 + 1).min(self.src_w - 1);
                    let (a, b) = (x0 as usize * 4, x1 as usize * 4);
                    for c in 0..3 {
                        let top = row0[a + c] as u32 * (256 - wx) + row0[b + c] as u32 * wx;
                        let bot = row1[a + c] as u32 * (256 - wx) + row1[b + c] as u32 * wx;
                        px[c] = ((top * (256 - wy) + bot * wy) >> 16) as u8;
                    }
                }
                let dst = &mut out[o..o + 4];
                if cov == 255 {
                    dst.copy_from_slice(&[px[0], px[1], px[2], 255]);
                } else {
                    blend(dst, px[0], px[1], px[2], cov as f32 / 255.);
                }
            }
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn draw_ring(&self, out: &mut [u8], cx: f32, cy: f32, r: f32, width: f32, bgr: [u8; 3], alpha: f32) {
        let (ow, oh) = (self.layout.canvas_w as i32, self.layout.canvas_h as i32);
        let reach = r + width / 2. + 1.;
        let (x0, x1) = (((cx - reach).floor() as i32).max(0), ((cx + reach).ceil() as i32).min(ow - 1));
        let (y0, y1) = (((cy - reach).floor() as i32).max(0), ((cy + reach).ceil() as i32).min(oh - 1));
        for y in y0..=y1 {
            for x in x0..=x1 {
                let d = ((x as f32 + 0.5 - cx).powi(2) + (y as f32 + 0.5 - cy).powi(2)).sqrt();
                let cov = (width / 2. + 0.5 - (d - r).abs()).clamp(0., 1.);
                if cov > 0. {
                    let i = (y as usize * ow as usize + x as usize) * 4;
                    blend(&mut out[i..i + 4], bgr[0], bgr[1], bgr[2], alpha * cov);
                }
            }
        }
    }

    fn draw_ripple(&self, ripple: RippleState, out: &mut [u8]) {
        let (cx, cy) = self.layout.canvas_point(ripple.nx, ripple.ny);
        let r = ripple.radius * self.layout.frame.h as f32;
        let s = self.scale;
        let vermilion = [41, 79, 250]; // BGR von (0.98, 0.31, 0.16)
        let o = ripple.opacity;
        self.draw_ring(out, cx, cy, r, 8. * s, vermilion, 0.22 * o);
        self.draw_ring(out, cx, cy, r, 4.4 * s, [255, 255, 255], 0.92 * o);
        self.draw_ring(out, cx, cy, r, 2.6 * s, vermilion, 0.98 * o);
    }

    fn bubble_for(&mut self, cam_w: u32, cam_h: u32) -> &Bubble {
        if self.bubble.as_ref().map(|b| b.cam) != Some((cam_w, cam_h)) {
            let (ow, oh) = (self.layout.canvas_w, self.layout.canvas_h);
            let short = ow.min(oh) as f32;
            let s = self.scale;
            let size = ((oh as f32 * 0.24).round() as u32).max(16);
            let margin = (short * 0.035).round() as i32;
            let (x, y) = (margin, oh as i32 - margin - size as i32);
            let radius = size as f32 / 2.;
            let rim_w = (1.25 * s).max(1.5);
            let (shadow_dy, blur) = (4. * s, 9. * s);
            // Seitenverhältnis füllen: mittiges Quadrat der Kamera, horizontal gespiegelt
            let side = cam_w.min(cam_h).max(1) as f32;
            let (ox, oy) = ((cam_w as f32 - side) / 2., (cam_h as f32 - side) / 2.);
            let pad = (blur * 2. + shadow_dy).ceil() as u32;
            let full = size + 2 * pad;
            let mut cells = Vec::with_capacity((full * full) as usize);
            for py in 0..full {
                for px in 0..full {
                    let (lx, ly) = (px as f32 - pad as f32 + 0.5, py as f32 - pad as f32 + 0.5);
                    let d = ((lx - radius).powi(2) + (ly - radius).powi(2)).sqrt();
                    let cov = (radius + 0.5 - d).clamp(0., 1.);
                    let ring = (rim_w / 2. + 0.5 - (d - (radius - rim_w / 2.)).abs()).clamp(0., 1.);
                    let ds = ((lx - radius).powi(2) + (ly - radius - shadow_dy).powi(2)).sqrt() - radius;
                    let shadow = 0.38 * (1. - smoothstep(-blur, blur * 1.5, ds));
                    let src = if cov > 0. {
                        let u = (1. - (lx / size as f32).clamp(0., 0.9999)) * side + ox;
                        let v = (ly / size as f32).clamp(0., 0.9999) * side + oy;
                        (v as u32).min(cam_h - 1) * cam_w + (u as u32).min(cam_w - 1)
                    } else {
                        u32::MAX
                    };
                    cells.push((src, (cov * 255.) as u8, (ring * 0.85 * 255.) as u8, (shadow * 255.) as u8));
                }
            }
            self.bubble = Some(Bubble { cam: (cam_w, cam_h), x: x - pad as i32, y: y - pad as i32, size: full, cells });
        }
        self.bubble.as_ref().unwrap()
    }

    fn draw_bubble(&mut self, cam: WebcamFrame, out: &mut [u8]) {
        if cam.width == 0 || cam.height == 0 || cam.bgra.len() < (cam.width * cam.height * 4) as usize {
            return;
        }
        let (ow, oh) = (self.layout.canvas_w as i32, self.layout.canvas_h as i32);
        let b = self.bubble_for(cam.width, cam.height);
        for py in 0..b.size as i32 {
            let y = b.y + py;
            if y < 0 || y >= oh {
                continue;
            }
            for px in 0..b.size as i32 {
                let x = b.x + px;
                if x < 0 || x >= ow {
                    continue;
                }
                let (src, cov, ring, shadow) = b.cells[(py * b.size as i32 + px) as usize];
                if cov == 0 && ring == 0 && shadow == 0 {
                    continue;
                }
                let i = (y as usize * ow as usize + x as usize) * 4;
                let dst = &mut out[i..i + 4];
                if cov < 255 && shadow > 0 {
                    blend(dst, 0, 0, 0, shadow as f32 / 255. * (1. - cov as f32 / 255.));
                }
                if src != u32::MAX {
                    let s = src as usize * 4;
                    let c = &cam.bgra[s..s + 4];
                    blend(dst, c[0], c[1], c[2], cov as f32 / 255.);
                }
                if ring > 0 {
                    blend(dst, 255, 255, 255, ring as f32 / 255.);
                }
            }
        }
    }
}

/// BGRA (oben links) → NV12 (BT.709, begrenzter Bereich), wie es der H.264-Encoder von Media Foundation erwartet.
/// `w` und `h` müssen gerade sein.
pub fn bgra_to_nv12(w: u32, h: u32, bgra: &[u8], out: &mut Vec<u8>) {
    let (w, h) = (w as usize, h as usize);
    out.clear();
    out.resize(w * h * 3 / 2, 0);
    let (luma, chroma) = out.split_at_mut(w * h);
    for y in 0..h {
        let row = &bgra[y * w * 4..(y + 1) * w * 4];
        for x in 0..w {
            let (b, g, r) = (row[x * 4] as i32, row[x * 4 + 1] as i32, row[x * 4 + 2] as i32);
            luma[y * w + x] = (16 + ((47 * r + 157 * g + 16 * b + 128) >> 8)).clamp(16, 235) as u8;
        }
    }
    for cy in 0..h / 2 {
        for cx in 0..w / 2 {
            let (mut b, mut g, mut r) = (0i32, 0i32, 0i32);
            for (dy, dx) in [(0, 0), (0, 1), (1, 0), (1, 1)] {
                let i = ((cy * 2 + dy) * w + cx * 2 + dx) * 4;
                b += bgra[i] as i32;
                g += bgra[i + 1] as i32;
                r += bgra[i + 2] as i32;
            }
            let (b, g, r) = (b / 4, g / 4, r / 4);
            let u = 128 + ((-26 * r - 87 * g + 112 * b + 128) >> 8);
            let v = 128 + ((112 * r - 102 * g - 10 * b + 128) >> 8);
            chroma[cy * w + cx * 2] = u.clamp(16, 240) as u8;
            chroma[cy * w + cx * 2 + 1] = v.clamp(16, 240) as u8;
        }
    }
}

/// Flächenmittel auf höchstens `max_w` Breite, BGRA → BGRA
pub fn downscale(width: u32, height: u32, bgra: &[u8], max_w: u32) -> (u32, u32, Vec<u8>) {
    if width <= max_w || width == 0 || height == 0 {
        return (width, height, bgra[..(width * height * 4) as usize].to_vec());
    }
    let nw = max_w.max(1);
    let nh = ((height as u64 * nw as u64) / width as u64).max(1) as u32;
    let mut out = vec![0u8; (nw * nh * 4) as usize];
    for y in 0..nh {
        let (sy0, sy1) = (y * height / nh, ((y + 1) * height / nh).max(y * height / nh + 1));
        for x in 0..nw {
            let (sx0, sx1) = (x * width / nw, ((x + 1) * width / nw).max(x * width / nw + 1));
            let mut acc = [0u32; 4];
            for sy in sy0..sy1.min(height) {
                for sx in sx0..sx1.min(width) {
                    let i = ((sy * width + sx) * 4) as usize;
                    for c in 0..4 {
                        acc[c] += bgra[i + c] as u32;
                    }
                }
            }
            let n = ((sy1.min(height) - sy0) * (sx1.min(width) - sx0)).max(1);
            let o = ((y * nw + x) * 4) as usize;
            for c in 0..4 {
                out[o + c] = (acc[c] / n) as u8;
            }
        }
    }
    (nw, nh, out)
}

/// Vorschaubild: höchstens 640 px breit, PNG (RGBA, deckend)
pub fn encode_thumb_png(width: u32, height: u32, bgra: &[u8]) -> io::Result<Vec<u8>> {
    if width == 0 || height == 0 || bgra.len() < (width as usize * height as usize * 4) {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, "Ungültiges Bild"));
    }
    let (w, h, mut px) = downscale(width, height, bgra, 640);
    for p in px.chunks_exact_mut(4) {
        p.swap(0, 2);
        p[3] = 255;
    }
    crate::clips::encode_png(w, h, &px)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn trim_is_clamped_and_whole_video_means_none() {
        assert_eq!(normalize_trim(0., 0., 10.), None);
        assert_eq!(normalize_trim(0., 10., 10.), None);
        assert_eq!(normalize_trim(-3., 99., 10.), None);
        assert_eq!(normalize_trim(2., 7.5, 10.), Some((2., 7.5)));
        assert_eq!(normalize_trim(2., 0., 10.), Some((2., 10.)));
        // Ende vor Start: kürzester Zuschnitt ab Start
        assert_eq!(normalize_trim(4., 1., 10.), Some((4., 4.5)));
        // am Ende: Start rückt nach vorn
        assert_eq!(normalize_trim(9.9, 10., 10.), Some((9.5, 10.)));
        assert_eq!(normalize_trim(f64::NAN, 1., 10.), None);
        assert_eq!(normalize_trim(1., 2., 0.), None);
    }

    fn solid(w: u32, h: u32, bgr: [u8; 3]) -> Vec<u8> {
        (0..w * h).flat_map(|_| [bgr[0], bgr[1], bgr[2], 255]).collect()
    }
    fn at(buf: &[u8], w: u32, x: u32, y: u32) -> [u8; 4] {
        let i = ((y * w + x) * 4) as usize;
        buf[i..i + 4].try_into().unwrap()
    }

    #[test]
    fn layout_matches_mac_fractions() {
        let l = StudioLayout::new(StudioStyle::Obsidian, 1280, 720, 1280, 720);
        // Rand 6,5 % der kurzen Seite = 47 px, Bild 16:9 eingepasst
        assert_eq!(l.frame.y, 47);
        assert_eq!(l.frame.h, 720 - 94);
        assert_eq!(l.corner_radius, (l.frame.w as f32 * 0.016).round());
        let o = StudioLayout::new(StudioStyle::Original, 1280, 720, 1280, 720);
        assert_eq!(o.frame, Rect { x: 0, y: 0, w: 1280, h: 720 });
        assert_eq!(output_size(2560, 1440, 1920, 1080), (1920, 1080));
        assert_eq!(output_size(1365, 767, 1920, 1080), (1364, 766));
    }

    #[test]
    fn ripple_grows_and_fades_within_055s() {
        let clicks = [ClickEvent { t: 1.0, nx: 0.5, ny: 0.5 }, ClickEvent { t: 1.0, nx: 1.5, ny: 0.5 }];
        assert!(ripple_states(0.99, &clicks).is_empty());
        let a = ripple_states(1.0, &clicks);
        assert_eq!(a.len(), 1, "Klick außerhalb zeigt nichts");
        assert!((a[0].radius - RIPPLE_START_RADIUS).abs() < 1e-6 && (a[0].opacity - 1.).abs() < 1e-6);
        let b = ripple_states(1.3, &clicks);
        assert!(b[0].radius > a[0].radius && b[0].opacity < 1.);
        assert!(ripple_states(1.55, &clicks).is_empty());
    }

    #[test]
    fn obsidian_frame_has_dark_canvas_round_corners_and_rim() {
        let (w, h) = (320, 180);
        let src = solid(w, h, [200, 200, 200]);
        let mut r = StudioRenderer::new(StudioStyle::Obsidian, w, h, w, h);
        let mut out = vec![0u8; (w * h * 4) as usize];
        r.render(&src, (w * 4) as usize, 0., &[], None, &mut out);
        let f = r.layout().frame;
        // Ecke der Fläche: Obsidian (dunkel), Mitte: Quelle
        let corner = at(&out, w, 0, 0);
        assert!(corner[0] < 0x30 && corner[2] < 0x30);
        assert_eq!(at(&out, w, w / 2, h / 2)[..3], [200, 200, 200]);
        // äußerste Ecke des Rahmens ist abgerundet (nicht Quelle)
        let fc = at(&out, w, f.x as u32, f.y as u32);
        assert!(fc[0] < 120, "Ecke ist rund: {fc:?}");
        // Schatten: unter dem Rahmen dunkler als darüber
        let above = at(&out, w, w / 2, (f.y - 2) as u32)[0];
        let below = at(&out, w, w / 2, f.y as u32 + f.h + 2)[0];
        assert!(below <= above);
    }

    #[test]
    fn original_passthrough_ripple_and_bubble() {
        let (w, h) = (320, 180);
        let src = solid(w, h, [10, 20, 30]);
        let mut r = StudioRenderer::new(StudioStyle::Original, w, h, w, h);
        let mut out = vec![0u8; (w * h * 4) as usize];
        r.render(&src, (w * 4) as usize, 0., &[], None, &mut out);
        assert_eq!(out, src, "Original ohne Klick und Kamera ist unverändert");
        // Klick-Ring sichtbar bei t=0,2 s
        let click = [ClickEvent { t: 0., nx: 0.5, ny: 0.5 }];
        r.render(&src, (w * 4) as usize, 0.2, &click, None, &mut out);
        let st = ripple_states(0.2, &click)[0];
        let rr = (st.radius * h as f32) as u32;
        let ring = at(&out, w, w / 2 + rr, h / 2);
        assert!(ring[2] > 100, "Ring ist hell/vermilion: {ring:?}");
        assert_eq!(at(&out, w, w / 2, h / 2)[..3], [10, 20, 30], "Mitte des Rings bleibt frei");
        // Kamera-Bubble unten links
        let cam = solid(64, 48, [0, 250, 0]);
        r.render(&src, (w * 4) as usize, 0., &[], Some(WebcamFrame { width: 64, height: 48, bgra: &cam }), &mut out);
        let size = (h as f32 * 0.24).round() as u32;
        let margin = (h as f32 * 0.035).round() as u32;
        let center = at(&out, w, margin + size / 2, h - margin - size / 2);
        assert!(center[1] > 200 && center[0] < 30, "Kamera in der Bubble: {center:?}");
        assert_eq!(at(&out, w, w - 5, 5)[..3], [10, 20, 30], "Rest des Bilds unberührt");
    }

    #[test]
    fn scaled_source_and_nv12_and_thumb() {
        let src = solid(400, 300, [0, 0, 255]);
        let mut r = StudioRenderer::new(StudioStyle::Obsidian, 320, 180, 400, 300);
        let mut out = vec![0u8; 320 * 180 * 4];
        r.render(&src, 1600, 0., &[], None, &mut out);
        assert_eq!(at(&out, 320, 160, 90)[..3], [0, 0, 255]);
        let mut nv12 = vec![];
        bgra_to_nv12(320, 180, &out, &mut nv12);
        assert_eq!(nv12.len(), 320 * 180 * 3 / 2);
        // reines Rot in BT.709: Y ≈ 63, V hoch
        assert!((nv12[90 * 320 + 160] as i32 - 63).abs() <= 2);
        let v = nv12[320 * 180 + 45 * 320 + 80 * 2 + 1];
        assert!(v > 230);
        let big = solid(1280, 720, [1, 2, 3]);
        let png = encode_thumb_png(1280, 720, &big).unwrap();
        let reader = png::Decoder::new(png.as_slice()).read_info().unwrap();
        assert_eq!((reader.info().width, reader.info().height), (640, 360));
    }
}
