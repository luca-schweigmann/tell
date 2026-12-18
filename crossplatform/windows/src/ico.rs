//! App-Symbol für Windows: `assets/tell.ico` entsteht reproduzierbar aus dem einen Master `app/Resources/AppIcon-master-1024.png`
//! (`cargo run --example build-ico`), damit Windows-CI weder Python noch Bildwerkzeuge braucht. Größen 16–256 px; bis 128 px
//! als 32-Bit-BGRA-DIB (mit AND-Maske, wie Explorer und `rc.exe` es erwarten), 256 px als PNG. Die vollflächige Mac-Kachel
//! bekommt unter Windows leicht gerundete Ecken (wie Windows-11-App-Symbole). Rein und überall getestet.

/// Größen im ICO (Taskleiste, Titelleiste, Alt+Tab, Explorer, Startmenü bei 100–200 %)
pub const SIZES: [u32; 8] = [16, 20, 24, 32, 48, 64, 128, 256];
/// Eckenradius relativ zur Kantenlänge
const CORNER: f32 = 0.18;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct IcoEntry {
    pub width: u32,
    pub height: u32,
    pub bit_count: u16,
    pub offset: usize,
    pub len: usize,
    pub png: bool,
}

fn decode_png(bytes: &[u8]) -> Result<(u32, u32, Vec<u8>), String> {
    let mut dec = png::Decoder::new(bytes);
    dec.set_transformations(png::Transformations::EXPAND | png::Transformations::STRIP_16);
    let mut reader = dec.read_info().map_err(|e| e.to_string())?;
    let mut buf = vec![0; reader.output_buffer_size()];
    let info = reader.next_frame(&mut buf).map_err(|e| e.to_string())?;
    let (w, h) = (info.width, info.height);
    let px = (w * h) as usize;
    let rgba = match info.color_type {
        png::ColorType::Rgba => buf[..px * 4].to_vec(),
        png::ColorType::Rgb => buf[..px * 3].chunks_exact(3).flat_map(|c| [c[0], c[1], c[2], 255]).collect(),
        png::ColorType::GrayscaleAlpha => buf[..px * 2].chunks_exact(2).flat_map(|c| [c[0], c[0], c[0], c[1]]).collect(),
        png::ColorType::Grayscale => buf[..px].iter().flat_map(|&g| [g, g, g, 255]).collect(),
        other => return Err(format!("PNG-Farbtyp {other:?} nicht unterstützt")),
    };
    Ok((w, h, rgba))
}

fn encode_png(w: u32, h: u32, rgba: &[u8]) -> Vec<u8> {
    let mut out = Vec::new();
    {
        let mut enc = png::Encoder::new(&mut out, w, h);
        enc.set_color(png::ColorType::Rgba);
        enc.set_depth(png::BitDepth::Eight);
        enc.set_compression(png::Compression::Best);
        let mut writer = enc.write_header().expect("PNG-Kopf");
        writer.write_image_data(rgba).expect("PNG-Daten");
    }
    out
}

/// Flächenmittel (exakt für beliebige Verkleinerung): je Zielpixel das gewichtete Mittel der überdeckten Quellpixel,
/// vormultipliziert, damit transparente Ecken nicht dunkel ausfransen.
fn resize_area(src: &[f32], sw: u32, sh: u32, dw: u32, dh: u32) -> Vec<f32> {
    let pass = |src: &[f32], sw: usize, sh: usize, dw: usize, horizontal: bool| -> Vec<f32> {
        let (slen, lines) = if horizontal { (sw, sh) } else { (sh, sw) };
        let dlen = dw;
        let ratio = slen as f32 / dlen as f32;
        let mut out = vec![0.0f32; dlen * lines * 4];
        for line in 0..lines {
            for d in 0..dlen {
                let (a, b) = (d as f32 * ratio, (d + 1) as f32 * ratio);
                let mut acc = [0.0f32; 4];
                let mut i = a.floor() as usize;
                while (i as f32) < b && i < slen {
                    let w = (b.min(i as f32 + 1.0) - a.max(i as f32)).max(0.0);
                    let si = if horizontal { line * sw + i } else { i * sw + line };
                    for c in 0..4 {
                        acc[c] += src[si * 4 + c] * w;
                    }
                    i += 1;
                }
                let di = if horizontal { line * dlen + d } else { d * sw + line };
                for c in 0..4 {
                    out[di * 4 + c] = acc[c] / ratio;
                }
            }
        }
        out
    };
    let h = pass(src, sw as usize, sh as usize, dw as usize, true);
    pass(&h, dw as usize, sh as usize, dh as usize, false)
}

/// Master auf `size` verkleinern, Ecken runden; Ergebnis gerades RGBA
pub fn render_size(master: &[f32], mw: u32, mh: u32, size: u32) -> Vec<u8> {
    let small = resize_area(master, mw, mh, size, size);
    let r = CORNER * size as f32;
    let s = size as f32;
    let mut out = Vec::with_capacity((size * size * 4) as usize);
    for y in 0..size {
        for x in 0..size {
            // Abdeckung des abgerundeten Quadrats (4×4 Unterabtastung)
            let mut cov = 0.0;
            for sy in 0..4 {
                for sx in 0..4 {
                    let (px, py) = (x as f32 + (sx as f32 + 0.5) / 4.0, y as f32 + (sy as f32 + 0.5) / 4.0);
                    let (cx, cy) = (px.clamp(r, s - r), py.clamp(r, s - r));
                    // ohne libm (`hypot`), damit das ICO auf jedem System bitgleich entsteht
                    if (px - cx) * (px - cx) + (py - cy) * (py - cy) <= r * r {
                        cov += 1.0 / 16.0;
                    }
                }
            }
            let i = ((y * size + x) * 4) as usize;
            let a = small[i + 3] * cov;
            let un = |c: f32| if small[i + 3] > 0.0 { (c / small[i + 3] * 255.0).round().clamp(0.0, 255.0) as u8 } else { 0 };
            out.extend_from_slice(&[un(small[i]), un(small[i + 1]), un(small[i + 2]), (a * 255.0).round().clamp(0.0, 255.0) as u8]);
        }
    }
    out
}

/// 32-Bit-DIB eines ICO-Eintrags: BITMAPINFOHEADER (doppelte Höhe), BGRA von unten nach oben, AND-Maske
fn dib(size: u32, rgba: &[u8]) -> Vec<u8> {
    let mask_stride = (size.div_ceil(32) * 4) as usize;
    let mut out = Vec::with_capacity(40 + rgba.len() + mask_stride * size as usize);
    out.extend_from_slice(&40u32.to_le_bytes());
    out.extend_from_slice(&(size as i32).to_le_bytes());
    out.extend_from_slice(&((size * 2) as i32).to_le_bytes());
    out.extend_from_slice(&1u16.to_le_bytes());
    out.extend_from_slice(&32u16.to_le_bytes());
    out.extend_from_slice(&0u32.to_le_bytes()); // BI_RGB
    out.extend_from_slice(&(size * size * 4).to_le_bytes());
    out.extend_from_slice(&[0u8; 16]);
    for y in (0..size).rev() {
        for x in 0..size {
            let i = ((y * size + x) * 4) as usize;
            out.extend_from_slice(&[rgba[i + 2], rgba[i + 1], rgba[i], rgba[i + 3]]);
        }
    }
    for y in (0..size).rev() {
        let mut row = vec![0u8; mask_stride];
        for x in 0..size {
            if rgba[((y * size + x) * 4 + 3) as usize] == 0 {
                row[(x / 8) as usize] |= 0x80 >> (x % 8);
            }
        }
        out.extend_from_slice(&row);
    }
    out
}

fn decode_master(master_png: &[u8]) -> Result<(u32, u32, Vec<f32>), String> {
    let (w, h, rgba) = decode_png(master_png)?;
    let master = rgba
        .chunks_exact(4)
        .flat_map(|p| {
            let a = p[3] as f32 / 255.0;
            [p[0] as f32 / 255.0 * a, p[1] as f32 / 255.0 * a, p[2] as f32 / 255.0 * a, a]
        })
        .collect();
    Ok((w, h, master))
}

/// Symbole des Store-Pakets als (Dateiname, PNG): je Skalierung eine Datei, dazu feste Größen für Taskleiste und Startmenü.
/// Die Namen liest `makepri` (`packaging/package-msix.ps1`); `unplated` heißt ohne farbigen Kasten dahinter.
pub fn store_logos(master_png: &[u8]) -> Result<Vec<(String, Vec<u8>)>, String> {
    let (w, h, master) = decode_master(master_png)?;
    let png = |size: u32| encode_png(size, size, &render_size(&master, w, h, size));
    let mut out = Vec::new();
    for base in [44u32, 50, 150] {
        for scale in [100u32, 125, 150, 200, 400] {
            // 600 px wären größer als Microsofts 200 KB je Symbol, Windows nimmt dann die 200er-Stufe
            if base * scale > 40_000 {
                continue;
            }
            out.push((format!("Logo{base}.scale-{scale}.png"), png((base * scale).div_ceil(100))));
        }
    }
    for size in [16u32, 20, 24, 32, 48, 64, 256] {
        let data = png(size);
        for form in ["", "_altform-unplated", "_altform-lightunplated"] {
            out.push((format!("Logo44.targetsize-{size}{form}.png"), data.clone()));
        }
    }
    Ok(out)
}

/// ICO aus dem 1024er-Master
pub fn build_ico(master_png: &[u8]) -> Result<Vec<u8>, String> {
    let (w, h, master) = decode_master(master_png)?;
    let images: Vec<(u32, Vec<u8>, bool)> = SIZES
        .iter()
        .map(|&s| {
            let px = render_size(&master, w, h, s);
            if s >= 256 {
                (s, encode_png(s, s, &px), true)
            } else {
                (s, dib(s, &px), false)
            }
        })
        .collect();
    let mut out = Vec::new();
    out.extend_from_slice(&[0, 0, 1, 0]);
    out.extend_from_slice(&(images.len() as u16).to_le_bytes());
    let mut offset = 6 + 16 * images.len();
    for (s, data, _) in &images {
        let dim = if *s >= 256 { 0 } else { *s as u8 };
        out.extend_from_slice(&[dim, dim, 0, 0]);
        out.extend_from_slice(&1u16.to_le_bytes());
        out.extend_from_slice(&32u16.to_le_bytes());
        out.extend_from_slice(&(data.len() as u32).to_le_bytes());
        out.extend_from_slice(&(offset as u32).to_le_bytes());
        offset += data.len();
    }
    for (_, data, _) in images {
        out.extend_from_slice(&data);
    }
    Ok(out)
}

/// Verzeichnis eines ICO lesen und prüfen (Kopf, Grenzen, Inhalt PNG oder DIB passender Größe)
pub fn parse_ico(bytes: &[u8]) -> Result<Vec<IcoEntry>, String> {
    let u16le = |o: usize| bytes.get(o..o + 2).map(|b| u16::from_le_bytes([b[0], b[1]])).ok_or("ICO zu kurz");
    let u32le = |o: usize| bytes.get(o..o + 4).map(|b| u32::from_le_bytes([b[0], b[1], b[2], b[3]])).ok_or("ICO zu kurz");
    if u16le(0)? != 0 || u16le(2)? != 1 {
        return Err("kein ICO-Kopf".into());
    }
    let n = u16le(4)? as usize;
    if n == 0 {
        return Err("ICO ohne Bilder".into());
    }
    let mut out = Vec::new();
    for i in 0..n {
        let e = 6 + i * 16;
        let dim = |b: u8| if b == 0 { 256 } else { b as u32 };
        let (width, height) = (dim(*bytes.get(e).ok_or("ICO zu kurz")?), dim(*bytes.get(e + 1).ok_or("ICO zu kurz")?));
        let bit_count = u16le(e + 6)?;
        let len = u32le(e + 8)? as usize;
        let offset = u32le(e + 12)? as usize;
        let data = bytes.get(offset..offset + len).ok_or_else(|| format!("Eintrag {i} zeigt außerhalb der Datei"))?;
        let png = data.starts_with(b"\x89PNG\r\n\x1a\n");
        if !png {
            let hdr = |o: usize| data.get(o..o + 4).map(|b| i32::from_le_bytes([b[0], b[1], b[2], b[3]])).ok_or("DIB zu kurz");
            if hdr(0)? != 40 || hdr(4)? as u32 != width || hdr(8)? as u32 != height * 2 {
                return Err(format!("Eintrag {i}: DIB-Kopf passt nicht zu {width}×{height}"));
            }
        }
        out.push(IcoEntry { width, height, bit_count, offset, len, png });
    }
    Ok(out)
}

/// Bilddaten des Eintrags, der `size` am nächsten kommt (für `CreateIconFromResourceEx`)
pub fn best_entry(bytes: &[u8], size: u32) -> Option<&[u8]> {
    let entries = parse_ico(bytes).ok()?;
    let best = entries.iter().filter(|e| e.width >= size).min_by_key(|e| e.width).or_else(|| entries.iter().max_by_key(|e| e.width))?;
    bytes.get(best.offset..best.offset + best.len)
}

#[cfg(test)]
mod tests {
    use super::*;

    const ICO: &[u8] = include_bytes!("../assets/tell.ico");

    fn master() -> Vec<u8> {
        std::fs::read(concat!(env!("CARGO_MANIFEST_DIR"), "/../../app/Resources/AppIcon-master-1024.png")).expect("Master-Icon")
    }

    #[test]
    fn committed_ico_has_every_size_and_a_valid_header() {
        let entries = parse_ico(ICO).unwrap();
        assert_eq!(entries.iter().map(|e| e.width).collect::<Vec<_>>(), SIZES.to_vec());
        assert!(entries.iter().all(|e| e.width == e.height && e.bit_count == 32));
        assert!(entries.iter().all(|e| e.png == (e.width == 256)), "256 px als PNG, kleine als BGRA-DIB");
        assert!(best_entry(ICO, 32).is_some_and(|d| d.len() > 32 * 32 * 4));
        assert!(best_entry(ICO, 300).is_some_and(|d| d.starts_with(b"\x89PNG")));
    }

    #[test]
    fn committed_ico_is_reproducible_from_the_master() {
        let fresh = build_ico(&master()).unwrap();
        let a = parse_ico(&fresh).unwrap();
        let b = parse_ico(ICO).unwrap();
        assert_eq!(a.len(), b.len(), "assets/tell.ico ist veraltet: cargo run --example build-ico");
        for (ea, eb) in a.iter().zip(b.iter()) {
            assert_eq!((ea.width, ea.height, ea.bit_count, ea.png), (eb.width, eb.height, eb.bit_count, eb.png));
            let ba = &fresh[ea.offset..ea.offset + ea.len];
            let bb = &ICO[eb.offset..eb.offset + eb.len];
            if ea.png {
                let (wa, ha, pa) = decode_png(ba).unwrap();
                let (wb, hb, pb) = decode_png(bb).unwrap();
                assert_eq!((wa, ha, pa.len()), (wb, hb, pb.len()));
                assert!(
                    pa.iter().zip(pb.iter()).all(|(&x, &y)| x.abs_diff(y) <= 1),
                    "256-px-PNG weicht ab – assets/tell.ico neu bauen: cargo run --example build-ico"
                );
            } else {
                // 40-Byte BITMAPINFOHEADER exakt, BGRA-Pixel bis auf ±1 Rundung (arm64 vs x86_64) gleich
                assert_eq!(&ba[..40], &bb[..40]);
                let px_len = (ea.width * ea.height * 4) as usize;
                assert!(
                    ba[40..40 + px_len].iter().zip(&bb[40..40 + px_len]).all(|(&x, &y)| x.abs_diff(y) <= 1),
                    "{}px-DIB weicht ab – assets/tell.ico neu bauen: cargo run --example build-ico",
                    ea.width
                );
            }
        }
    }

    #[test]
    fn small_sizes_keep_the_vermilion_tile_and_round_the_corners() {
        let (w, h, rgba) = decode_png(&master()).unwrap();
        let m: Vec<f32> = rgba.chunks_exact(4).flat_map(|p| [p[0] as f32 / 255.0, p[1] as f32 / 255.0, p[2] as f32 / 255.0, 1.0]).collect();
        let px = render_size(&m, w, h, 32);
        assert_eq!(px[3], 0, "Ecke rund und durchsichtig");
        let edge = ((16 * 32 + 1) * 4) as usize;
        assert!(px[edge] > 180 && px[edge + 1] < 90 && px[edge + 3] == 255, "Vermilion am Rand: {:?}", &px[edge..edge + 4]);
        let center = ((17 * 32 + 15) * 4) as usize;
        assert!(px[center] < 60, "Obsidian-Apfel in der Mitte: {:?}", &px[center..center + 4]);
        assert!(parse_ico(b"\0\0\x02\0\x01\0").is_err());
    }
}
