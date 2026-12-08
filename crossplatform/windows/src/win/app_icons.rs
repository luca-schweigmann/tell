//! Echte App-Icons für den Verlauf (wie Tell macOS): Das Icon der Ziel-App eines Diktats wird einmal aus der EXE
//! gelesen, auf 32×32 RGBA gebracht und als PNG unter `<home>/cache/icons/<schlüssel>.png` abgelegt. Schlüssel ist der
//! bereinigte EXE-Name (`winword`, `ms-teams`), nie ein Pfad: Pfadtrenner, `..`, reservierte Gerätenamen und lange
//! Namen werden abgewiesen.
//!
//! Reine Teile (Schlüssel, Cache, Pixel-Umwandlung, Skalierung, PNG) testen auf jedem System. Die Extraktion
//! (`ExtractIconExW`, `GetIconInfo`, `GetDIBits`, Fallback `WM_GETICON`) gibt es nur unter Windows.

use std::{
    fs, io,
    path::{Path, PathBuf},
};
use tell_core::fsutil::{ensure_private_dir, write_atomic};

pub const ICON_SIZE: u32 = 32;
const MAX_KEY_LEN: usize = 64;

/// Bereinigter Cache-Schlüssel aus einem EXE-Namen oder -Pfad: Dateiname ohne `.exe`, klein, nur `[a-z0-9._-]`
/// (anderes wird `_`). `None` für leere Namen, reine Punkte, Gerätenamen (`con`, `nul`, `com1`, …) und Überlänge.
pub fn sanitize_key(raw: &str) -> Option<String> {
    let name = raw.rsplit(['\\', '/']).next().unwrap_or("").trim();
    let lower = name.to_lowercase();
    let stem = lower.strip_suffix(".exe").unwrap_or(&lower);
    let key: String = stem
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-') { c } else { '_' })
        .collect();
    let key = key.trim_matches('.').to_string();
    if key.is_empty() || key.len() > MAX_KEY_LEN || key.contains("..") || key.chars().all(|c| c == '_') {
        return None;
    }
    let base = key.split('.').next().unwrap_or(&key);
    let reserved = matches!(base, "con" | "prn" | "aux" | "nul" | "conin$" | "conout$")
        || (base.len() == 4 && (base.starts_with("com") || base.starts_with("lpt")) && base.as_bytes()[3].is_ascii_digit());
    (!reserved).then_some(key)
}

/// Icon-Cache unter `<home>/cache/icons/`
#[derive(Debug, Clone)]
pub struct AppIconCache {
    dir: PathBuf,
}

impl AppIconCache {
    pub fn new(home: &Path) -> Self {
        Self {
            dir: home.join("cache").join("icons"),
        }
    }

    pub fn dir(&self) -> &Path {
        &self.dir
    }

    /// Pfad der PNG für einen Schlüssel; `None`, wenn der Schlüssel nicht schon bereinigt ist (kein Ausbruch aus dem Ordner)
    pub fn path_for(&self, key: &str) -> Option<PathBuf> {
        (sanitize_key(key).as_deref() == Some(key)).then(|| self.dir.join(format!("{key}.png")))
    }

    /// PNG-Bytes aus dem Cache (nur gültige PNG-Dateien)
    pub fn get(&self, key: &str) -> Option<Vec<u8>> {
        let bytes = fs::read(self.path_for(key)?).ok()?;
        bytes.starts_with(b"\x89PNG\r\n\x1a\n").then_some(bytes)
    }

    /// Straight-Alpha-RGBA beliebiger Größe ablegen: wird auf 32×32 skaliert und als PNG geschrieben
    pub fn put_rgba(&self, key: &str, width: u32, height: u32, rgba: &[u8]) -> io::Result<PathBuf> {
        let path = self.path_for(key).ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "Ungültiger Icon-Schlüssel"))?;
        let icon = resize_rgba(width, height, rgba, ICON_SIZE)
            .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "Ungültige Icon-Pixel"))?;
        let png = crate::clips::encode_png(ICON_SIZE, ICON_SIZE, &icon)?;
        ensure_private_dir(&self.dir)?;
        write_atomic(&path, &png)?;
        Ok(path)
    }

    /// Aus dem Cache oder einmal über `extract` (z. B. `extract_exe_icon`) holen und ablegen
    pub fn get_or_extract(
        &self,
        exe_or_name: &str,
        extract: impl FnOnce() -> Option<(u32, u32, Vec<u8>)>,
    ) -> Option<Vec<u8>> {
        let key = sanitize_key(exe_or_name)?;
        if let Some(hit) = self.get(&key) {
            return Some(hit);
        }
        let (w, h, rgba) = extract()?;
        self.put_rgba(&key, w, h, &rgba).ok()?;
        self.get(&key)
    }

    /// Unter Windows: Icon der EXE (Pfad) aus dem Cache oder frisch extrahiert
    #[cfg(windows)]
    pub fn icon_for_exe(&self, exe_path: &str) -> Option<Vec<u8>> {
        self.get_or_extract(exe_path, || extract_exe_icon(exe_path))
    }
}

/// GDI liefert BGRA zeilenweise von oben. Hat die Farbe keinen Alphakanal (alle Alpha 0), kommt die Deckung aus der
/// AND-Maske (`mask_and`: 1 Byte je Pixel, 0 = deckend). Ergebnis: RGBA mit Straight-Alpha.
pub fn bgra_to_rgba(bgra: &[u8], mask_and: Option<&[u8]>) -> Vec<u8> {
    let has_alpha = bgra.chunks_exact(4).any(|p| p[3] != 0);
    bgra.chunks_exact(4)
        .enumerate()
        .flat_map(|(i, p)| {
            let a = if has_alpha {
                p[3]
            } else {
                match mask_and.and_then(|m| m.get(i)) {
                    Some(0) => 255,
                    Some(_) => 0,
                    None => 255,
                }
            };
            [p[2], p[1], p[0], a]
        })
        .collect()
}

/// Flächengewichtete Skalierung (Box-Filter) auf `size`×`size`, Farben alpha-gewichtet (keine dunklen Ränder)
pub fn resize_rgba(width: u32, height: u32, rgba: &[u8], size: u32) -> Option<Vec<u8>> {
    let (w, h) = (width as usize, height as usize);
    if w == 0 || h == 0 || size == 0 || rgba.len() != w * h * 4 {
        return None;
    }
    if width == size && height == size {
        return Some(rgba.to_vec());
    }
    let n = size as usize;
    let mut out = vec![0u8; n * n * 4];
    let (sx, sy) = (w as f64 / n as f64, h as f64 / n as f64);
    for oy in 0..n {
        let (y0, y1) = (oy as f64 * sy, (oy + 1) as f64 * sy);
        for ox in 0..n {
            let (x0, x1) = (ox as f64 * sx, (ox + 1) as f64 * sx);
            let mut acc = [0f64; 4];
            let mut area = 0f64;
            let mut y = y0.floor() as usize;
            while (y as f64) < y1 && y < h {
                let wy = (y1.min(y as f64 + 1.) - y0.max(y as f64)).max(0.);
                let mut x = x0.floor() as usize;
                while (x as f64) < x1 && x < w {
                    let wx = (x1.min(x as f64 + 1.) - x0.max(x as f64)).max(0.);
                    let wgt = wx * wy;
                    let p = &rgba[(y * w + x) * 4..(y * w + x) * 4 + 4];
                    let a = p[3] as f64 / 255.;
                    for c in 0..3 {
                        acc[c] += p[c] as f64 * a * wgt;
                    }
                    acc[3] += a * wgt;
                    area += wgt;
                    x += 1;
                }
                y += 1;
            }
            let o = &mut out[(oy * n + ox) * 4..(oy * n + ox) * 4 + 4];
            if area > 0. && acc[3] > 0. {
                for c in 0..3 {
                    o[c] = (acc[c] / acc[3]).round().clamp(0., 255.) as u8;
                }
                o[3] = (acc[3] / area * 255.).round().clamp(0., 255.) as u8;
            }
        }
    }
    Some(out)
}

/// Pixel eines HICON (32-bit BGRA über `GetIconInfo` + `GetDIBits`) als (Breite, Höhe, RGBA)
#[cfg(windows)]
unsafe fn hicon_rgba(icon: windows_sys::Win32::UI::WindowsAndMessaging::HICON) -> Option<(u32, u32, Vec<u8>)> {
    use windows_sys::Win32::{
        Graphics::Gdi::{
            DeleteObject, GetDC, GetDIBits, GetObjectW, ReleaseDC, BITMAP, BITMAPINFO, BITMAPINFOHEADER, BI_RGB, DIB_RGB_COLORS,
        },
        UI::WindowsAndMessaging::{GetIconInfo, ICONINFO},
    };
    let mut info: ICONINFO = std::mem::zeroed();
    if GetIconInfo(icon, &mut info) == 0 {
        return None;
    }
    struct Bitmaps(ICONINFO);
    impl Drop for Bitmaps {
        fn drop(&mut self) {
            unsafe {
                if !self.0.hbmColor.is_null() {
                    DeleteObject(self.0.hbmColor);
                }
                if !self.0.hbmMask.is_null() {
                    DeleteObject(self.0.hbmMask);
                }
            }
        }
    }
    let bitmaps = Bitmaps(info);
    if bitmaps.0.hbmColor.is_null() {
        return None; // monochrome Icons sind für den Verlauf nicht brauchbar
    }
    let mut bm: BITMAP = std::mem::zeroed();
    if GetObjectW(bitmaps.0.hbmColor, std::mem::size_of::<BITMAP>() as i32, &mut bm as *mut _ as *mut _) == 0 {
        return None;
    }
    let (w, h) = (bm.bmWidth, bm.bmHeight.abs());
    if w <= 0 || h <= 0 || w > 1024 || h > 1024 {
        return None;
    }
    let dc = GetDC(std::ptr::null_mut());
    if dc.is_null() {
        return None;
    }
    let read = |bitmap, buf: &mut Vec<u8>| {
        let mut bi: BITMAPINFO = std::mem::zeroed();
        bi.bmiHeader = BITMAPINFOHEADER {
            biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
            biWidth: w,
            biHeight: -h, // von oben nach unten
            biPlanes: 1,
            biBitCount: 32,
            biCompression: BI_RGB,
            ..std::mem::zeroed()
        };
        GetDIBits(dc, bitmap, 0, h as u32, buf.as_mut_ptr() as *mut _, &mut bi, DIB_RGB_COLORS) == h
    };
    let mut color = vec![0u8; (w * h * 4) as usize];
    let ok = read(bitmaps.0.hbmColor, &mut color);
    let mut mask_bytes = None;
    if ok && !bitmaps.0.hbmMask.is_null() {
        let mut mask = vec![0u8; (w * h * 4) as usize];
        if read(bitmaps.0.hbmMask, &mut mask) {
            // weiß (255) in der AND-Maske = durchsichtig
            mask_bytes = Some(mask.chunks_exact(4).map(|p| p[0]).collect::<Vec<u8>>());
        }
    }
    ReleaseDC(std::ptr::null_mut(), dc);
    ok.then(|| (w as u32, h as u32, bgra_to_rgba(&color, mask_bytes.as_deref())))
}

/// Großes Icon (Index 0) einer EXE über `ExtractIconExW`
#[cfg(windows)]
pub fn extract_exe_icon(exe_path: &str) -> Option<(u32, u32, Vec<u8>)> {
    use windows_sys::Win32::UI::{Shell::ExtractIconExW, WindowsAndMessaging::DestroyIcon};
    let wide: Vec<u16> = exe_path.encode_utf16().chain(std::iter::once(0)).collect();
    unsafe {
        let mut large = std::ptr::null_mut();
        let n = ExtractIconExW(wide.as_ptr(), 0, &mut large, std::ptr::null_mut(), 1);
        if n == 0 || n == u32::MAX || large.is_null() {
            return None;
        }
        let out = hicon_rgba(large);
        DestroyIcon(large);
        out
    }
}

/// Icon eines Fensters: zuerst aus der EXE des Prozesses, sonst `WM_GETICON` (mit Zeitlimit, hängt nie)
#[cfg(windows)]
pub fn extract_window_icon(hwnd: isize, exe_path: Option<&str>) -> Option<(u32, u32, Vec<u8>)> {
    use windows_sys::Win32::UI::WindowsAndMessaging::{SendMessageTimeoutW, ICON_BIG, SMTO_ABORTIFHUNG, WM_GETICON};
    if let Some(found) = exe_path.filter(|p| !p.is_empty()).and_then(extract_exe_icon) {
        return Some(found);
    }
    unsafe {
        let mut result: usize = 0;
        let ok = SendMessageTimeoutW(hwnd as _, WM_GETICON, ICON_BIG as usize, 0, SMTO_ABORTIFHUNG, 200, &mut result);
        // geteiltes Icon des Fensters: nicht zerstören
        (ok != 0 && result != 0).then(|| hicon_rgba(result as _)).flatten()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn keys_are_safe_file_names() {
        assert_eq!(sanitize_key(r"C:\Program Files\Microsoft Office\root\Office16\WINWORD.EXE").as_deref(), Some("winword"));
        assert_eq!(sanitize_key("ms-teams.exe").as_deref(), Some("ms-teams"));
        assert_eq!(sanitize_key("/usr/bin/Code Insiders").as_deref(), Some("code_insiders"));
        assert_eq!(sanitize_key("Notepad++.exe").as_deref(), Some("notepad__"));
        for bad in ["", "..", "../..", "...", "C:\\x\\..\\", "con", "NUL.exe", "com1", "LPT9.exe", "con.txt", "a..b", "€€", &"x".repeat(65)] {
            assert_eq!(sanitize_key(bad), None, "{bad:?}");
        }
        let cache = AppIconCache::new(Path::new("/home"));
        assert_eq!(cache.path_for("winword"), Some(Path::new("/home/cache/icons/winword.png").to_path_buf()));
        for traversal in ["../secret", "a/b", "a\\b", "WINWORD", "winword.exe", ".."] {
            assert_eq!(cache.path_for(traversal), None, "{traversal}");
        }
    }

    #[test]
    fn cache_stores_32px_png_once() {
        let tmp = tempfile::tempdir().unwrap();
        let cache = AppIconCache::new(tmp.path());
        let mut calls = 0;
        let big: Vec<u8> = (0..64 * 64).flat_map(|i| if i % 64 < 32 { [255, 0, 0, 255] } else { [0, 0, 255, 0] }).collect();
        let png = cache
            .get_or_extract(r"C:\Apps\Slack.exe", || {
                calls += 1;
                Some((64, 64, big.clone()))
            })
            .unwrap();
        assert_eq!(calls, 1);
        let again = cache.get_or_extract("slack.exe", || panic!("Cache muss treffen")).unwrap();
        assert_eq!(png, again);
        assert!(tmp.path().join("cache/icons/slack.png").is_file());
        let mut reader = png::Decoder::new(png.as_slice()).read_info().unwrap();
        let mut px = vec![0; reader.output_buffer_size()];
        let info = reader.next_frame(&mut px).unwrap();
        assert_eq!((info.width, info.height), (32, 32));
        assert_eq!(&px[0..4], &[255, 0, 0, 255], "linke Hälfte deckend rot");
        assert_eq!(px[31 * 4 + 3], 0, "rechte Hälfte durchsichtig");
        assert!(cache.get_or_extract("..", || Some((1, 1, vec![0; 4]))).is_none());
        assert!(cache.get_or_extract("broken", || Some((2, 2, vec![0; 3]))).is_none());
        assert!(cache.put_rgba("../x", 1, 1, &[0; 4]).is_err());
        fs::write(tmp.path().join("cache/icons/fake.png"), b"no png").unwrap();
        assert!(cache.get("fake").is_none());
    }

    #[test]
    fn pixels_convert_and_scale_without_dark_fringes() {
        // BGRA ohne Alpha: Deckung aus der Maske
        let rgba = bgra_to_rgba(&[10, 20, 30, 0, 40, 50, 60, 0], Some(&[0, 255]));
        assert_eq!(rgba, vec![30, 20, 10, 255, 60, 50, 40, 0]);
        assert_eq!(bgra_to_rgba(&[1, 2, 3, 128], None), vec![3, 2, 1, 128]);
        // halb durchsichtiges Weiß neben durchsichtigem Schwarz bleibt weiß
        let src = [255, 255, 255, 255, 0, 0, 0, 0];
        let out = resize_rgba(2, 1, &src, 1).unwrap();
        assert_eq!(out, vec![255, 255, 255, 128]);
        assert_eq!(resize_rgba(16, 16, &vec![9; 16 * 16 * 4], 32).unwrap()[..4], [9, 9, 9, 9]);
        assert!(resize_rgba(0, 1, &[], 32).is_none());
    }
}
