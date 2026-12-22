//! App-Icons aus EXE und Fenster lesen (`ExtractIconExW`, `GetIconInfo`, `GetDIBits`, Fallback `WM_GETICON`). Schlüssel,
//! Cache und Pixel-Umwandlung liegen OS-neutral in `tell_desktop::app_icons`.

pub use tell_desktop::app_icons::*;

/// Icon der EXE (Pfad) aus dem Cache oder frisch extrahiert
#[cfg(windows)]
pub fn icon_for_exe(cache: &AppIconCache, exe_path: &str) -> Option<Vec<u8>> {
    cache.get_or_extract(exe_path, || extract_exe_icon(exe_path))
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
