//! Explicit Win32 GDI screenshot and clipboard operations.
//!
//! Bild und Text gehen in einer einzigen Zwischenablage-Sitzung hinein (`copy_image_and_text`): jedes `EmptyClipboard`
//! löscht alles Vorige, zwei getrennte Kopien hinterließen nur die zweite.
use std::{
    io,
    mem::{size_of, zeroed},
    ptr::null_mut,
    sync::Mutex,
};
use windows_sys::Win32::{
    Foundation::{GlobalFree, HWND, RECT},
    Graphics::Gdi::*,
    System::{
        DataExchange::{CloseClipboard, EmptyClipboard, OpenClipboard, SetClipboardData},
        Memory::{GlobalAlloc, GlobalLock, GlobalUnlock, GMEM_MOVEABLE},
        Ole::{CF_DIB, CF_UNICODETEXT},
    },
    UI::WindowsAndMessaging::{
        CreateWindowExW, DispatchMessageW, GetForegroundWindow, GetMessageW, GetSystemMetrics, GetWindowRect,
        GetWindowTextLengthW, GetWindowTextW, IsWindow, IsWindowVisible, HWND_MESSAGE, MSG, SM_CXSCREEN, SM_CXVIRTUALSCREEN, SM_CYSCREEN, SM_CYVIRTUALSCREEN, SM_XVIRTUALSCREEN,
        SM_YVIRTUALSCREEN,
    },
};

#[derive(Debug, Clone, Copy)]
pub enum CaptureTarget {
    PrimaryScreen,
    ForegroundWindow,
    /// ein bestimmtes Fenster (App-Shot: das Fenster, das beim Tastendruck vorne war)
    Window(HWND),
    /// Bereich in Bildschirmkoordinaten (virtueller Desktop)
    Region { x: i32, y: i32, w: i32, h: i32 },
}
pub struct Screenshot {
    pub window_title: String,
    pub width: u32,
    pub height: u32,
    // 32-bit top-down BGRA; alpha is normalized for PNG and clipboard.
    bgra: Vec<u8>,
}
impl Drop for Screenshot {
    fn drop(&mut self) {
        // Ein verworfenes Foto bleibt nicht im freigegebenen Speicher liegen
        crate::appshot::wipe(&mut self.bgra);
    }
}
struct ScreenDc(HWND, HDC);
impl Drop for ScreenDc {
    fn drop(&mut self) {
        unsafe {
            ReleaseDC(self.0, self.1);
        }
    }
}
struct MemDc(HDC);
impl Drop for MemDc {
    fn drop(&mut self) {
        unsafe {
            DeleteDC(self.0);
        }
    }
}
struct Bitmap(HBITMAP);
impl Drop for Bitmap {
    fn drop(&mut self) {
        unsafe {
            DeleteObject(self.0);
        }
    }
}
fn failure() -> io::Error {
    io::Error::last_os_error()
}

pub fn capture(target: CaptureTarget) -> io::Result<Screenshot> {
    unsafe {
        let (hwnd, rect, title) = match target {
            CaptureTarget::PrimaryScreen => (
                null_mut(),
                RECT {
                    left: 0,
                    top: 0,
                    right: GetSystemMetrics(SM_CXSCREEN),
                    bottom: GetSystemMetrics(SM_CYSCREEN),
                },
                "Bildschirm".to_string(),
            ),
            CaptureTarget::Region { x, y, w, h } => {
                // Auf den virtuellen Desktop begrenzen
                let (vx, vy) = (GetSystemMetrics(SM_XVIRTUALSCREEN), GetSystemMetrics(SM_YVIRTUALSCREEN));
                let (vw, vh) = (GetSystemMetrics(SM_CXVIRTUALSCREEN), GetSystemMetrics(SM_CYVIRTUALSCREEN));
                let rect = RECT {
                    left: x.max(vx),
                    top: y.max(vy),
                    right: x.saturating_add(w).min(vx + vw),
                    bottom: y.saturating_add(h).min(vy + vh),
                };
                (null_mut(), rect, "Bildschirmbereich".to_string())
            }
            CaptureTarget::ForegroundWindow | CaptureTarget::Window(_) => {
                // Ein bestimmtes Fenster wird genau so aufgenommen; ist es zu oder unsichtbar, gibt es kein Foto statt
                // still eines anderen (des gerade vorderen) Fensters
                let hwnd = match target {
                    CaptureTarget::Window(h) if !h.is_null() && IsWindow(h) != 0 && IsWindowVisible(h) != 0 => h,
                    CaptureTarget::Window(_) => {
                        return Err(io::Error::new(io::ErrorKind::NotFound, "Fenster nicht mehr da"));
                    }
                    _ => GetForegroundWindow(),
                };
                if hwnd.is_null() {
                    return Err(io::Error::new(
                        io::ErrorKind::NotFound,
                        "Kein Vordergrundfenster",
                    ));
                }
                let mut rect = RECT::default();
                if GetWindowRect(hwnd, &mut rect) == 0 {
                    return Err(failure());
                }
                let n = GetWindowTextLengthW(hwnd).max(0) + 1;
                let mut text = vec![0u16; n as usize];
                let len = GetWindowTextW(hwnd, text.as_mut_ptr(), n).max(0) as usize;
                (hwnd, rect, String::from_utf16_lossy(&text[..len]))
            }
        };
        let w = rect.right.saturating_sub(rect.left);
        let h = rect.bottom.saturating_sub(rect.top);
        if w <= 0 || h <= 0 || (w as u64) * (h as u64) > 100_000_000 {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "Ungültige Bildgröße",
            ));
        }
        // Bereiche liegen in Bildschirmkoordinaten: vom Bildschirm-DC ab `rect.left/top` lesen
        let (src_x, src_y) = if hwnd.is_null() { (rect.left, rect.top) } else { (0, 0) };
        let screen = ScreenDc(
            hwnd,
            if hwnd.is_null() {
                GetDC(hwnd)
            } else {
                GetWindowDC(hwnd)
            },
        );
        if screen.1.is_null() {
            return Err(failure());
        }
        let memory = MemDc(CreateCompatibleDC(screen.1));
        if memory.0.is_null() {
            return Err(failure());
        }
        let bitmap = Bitmap(CreateCompatibleBitmap(screen.1, w, h));
        if bitmap.0.is_null() {
            return Err(failure());
        }
        let previous = SelectObject(memory.0, bitmap.0);
        if previous.is_null() || previous as isize == -1 {
            return Err(failure());
        }
        let copied = BitBlt(memory.0, 0, 0, w, h, screen.1, src_x, src_y, SRCCOPY | CAPTUREBLT);
        SelectObject(memory.0, previous);
        if copied == 0 {
            return Err(failure());
        }
        let mut info: BITMAPINFO = zeroed();
        info.bmiHeader = header(w, h);
        let mut bgra = vec![0u8; w as usize * h as usize * 4];
        let lines = GetDIBits(
            memory.0,
            bitmap.0,
            0,
            h as u32,
            bgra.as_mut_ptr().cast(),
            &mut info,
            DIB_RGB_COLORS,
        );
        if lines != h {
            return Err(failure());
        }
        for p in bgra.chunks_exact_mut(4) {
            p[3] = 255;
        }
        Ok(Screenshot {
            window_title: title,
            width: w as u32,
            height: h as u32,
            bgra,
        })
    }
}
fn header(w: i32, h: i32) -> BITMAPINFOHEADER {
    BITMAPINFOHEADER {
        biSize: size_of::<BITMAPINFOHEADER>() as u32,
        biWidth: w,
        biHeight: -h,
        biPlanes: 1,
        biBitCount: 32,
        biCompression: BI_RGB,
        biSizeImage: (w as u32) * (h as u32) * 4,
        biXPelsPerMeter: 0,
        biYPelsPerMeter: 0,
        biClrUsed: 0,
        biClrImportant: 0,
    }
}
/// App-Shot: genau dieses Fenster. Fehlt es, ist es zu oder unsichtbar: Fehler, nie ein anderes Fenster.
pub fn capture_window(hwnd: HWND) -> io::Result<Screenshot> {
    capture(CaptureTarget::Window(hwnd))
}

/// Steht der Tastaturfokus gerade in einem Passwortfeld? Fragt UI Automation über den eigenen Fokus-Arbeiter
/// (`tell-uia-focus`, mit Zeitlimit `uia::FOCUS_TIMEOUT`), nie auf dem aufrufenden Thread: eine hängende App hält so weder
/// Overlay noch Tastatur auf. Keine Antwort, ein verworfener Auftrag oder ein unlesbares Feld gelten als geschützt:
/// lieber kein Foto als eines vom Passwortfeld.
pub fn focused_is_password() -> bool {
    crate::win::uia::focused(crate::win::uia::FOCUS_TIMEOUT).is_none_or(|field| field.is_password)
}

impl Screenshot {
    pub fn png(&self) -> io::Result<Vec<u8>> {
        let mut rgba = self.bgra.clone();
        for p in rgba.chunks_exact_mut(4) {
            p.swap(0, 2);
        }
        let png = crate::clips::encode_png(self.width, self.height, &rgba);
        crate::appshot::wipe(&mut rgba);
        png
    }

    /// Für den App-Shot: Pixel wandern in die Sitzung, kein zweiter Puffer bleibt hier liegen
    pub fn into_raster(mut self) -> Option<crate::appshot::Raster> {
        crate::appshot::Raster::from_bgra(self.width, self.height, std::mem::take(&mut self.bgra))
    }

    pub fn copy_image(&self, owner: HWND) -> io::Result<()> {
        put(owner, &[(CF_DIB as u32, dib(self.width, self.height, &self.bgra))])
    }
}

/// `CF_DIB`: BITMAPINFOHEADER (oben links, 32 Bit) und die Pixel dahinter
fn dib(width: u32, height: u32, bgra: &[u8]) -> Vec<u8> {
    let h = header(width as i32, height as i32);
    // BITMAPINFOHEADER is already little-endian on Win32, with no padding.
    let mut dib = unsafe {
        std::slice::from_raw_parts((&h as *const BITMAPINFOHEADER).cast::<u8>(), size_of::<BITMAPINFOHEADER>())
    }
    .to_vec();
    dib.extend_from_slice(bgra);
    dib
}

fn unicode(text: &str) -> Vec<u8> {
    text.replace("\r\n", "\n")
        .replace('\n', "\r\n")
        .encode_utf16()
        .chain([0])
        .flat_map(u16::to_le_bytes)
        .collect()
}

pub fn copy_markdown(owner: HWND, markdown: &str) -> io::Result<()> {
    put(owner, &[(CF_UNICODETEXT as u32, unicode(markdown))])
}

/// Ein einziges unsichtbares Nachrichtenfenster für den ganzen Prozess als Besitzer der Zwischenablage. Es lebt in einem
/// eigenen Thread mit Nachrichtenschleife, so dass kein HTTP- oder Arbeits-Thread ein eigenes Fenster anlegt.
fn shared_owner() -> io::Result<HWND> {
    static OWNER: Mutex<isize> = Mutex::new(0);
    let mut owner = OWNER.lock().unwrap_or_else(|e| e.into_inner());
    if *owner != 0 && unsafe { IsWindow(*owner as HWND) } != 0 {
        return Ok(*owner as HWND);
    }
    let (tx, rx) = std::sync::mpsc::sync_channel::<isize>(1);
    std::thread::Builder::new()
        .name("tell-clipboard-owner".into())
        .spawn(move || {
            let class: Vec<u16> = "STATIC\0".encode_utf16().collect();
            // SAFETY: Systemklasse STATIC, Nachrichtenfenster ohne Eltern-Daten; die Schleife hält es am Leben.
            unsafe {
                let h = CreateWindowExW(0, class.as_ptr(), class.as_ptr(), 0, 0, 0, 0, 0, HWND_MESSAGE, null_mut(), null_mut(), null_mut());
                let _ = tx.send(h as isize);
                if h.is_null() {
                    return;
                }
                let mut msg: MSG = zeroed();
                while GetMessageW(&mut msg, null_mut(), 0, 0) > 0 {
                    DispatchMessageW(&msg);
                }
            }
        })?;
    let h = rx.recv_timeout(std::time::Duration::from_secs(5)).unwrap_or(0);
    if h == 0 {
        return Err(io::Error::other("Tell-Fenster für Zwischenablage fehlt"));
    }
    *owner = h;
    Ok(h as HWND)
}

/// Bild (`CF_DIB`) und Text (`CF_UNICODETEXT`) zusammen: Bild-Apps nehmen das Bild, Textfelder den Markdown-Text
pub fn copy_image_and_text(width: u32, height: u32, bgra: &[u8], markdown: &str) -> io::Result<()> {
    if width == 0 || height == 0 || bgra.len() as u64 != width as u64 * height as u64 * 4 {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, "Ungültige Bildgröße"));
    }
    let owner = shared_owner()?;
    put(owner, &[(CF_DIB as u32, dib(width, height, bgra)), (CF_UNICODETEXT as u32, unicode(markdown))])
}

struct Clipboard;
impl Drop for Clipboard {
    fn drop(&mut self) {
        unsafe {
            CloseClipboard();
        }
    }
}

struct Global(*mut core::ffi::c_void);
impl Drop for Global {
    fn drop(&mut self) {
        if !self.0.is_null() {
            unsafe {
                GlobalFree(self.0);
            }
        }
    }
}

fn global(bytes: &[u8]) -> io::Result<Global> {
    unsafe {
        let mem = Global(GlobalAlloc(GMEM_MOVEABLE, bytes.len()));
        if mem.0.is_null() {
            return Err(failure());
        }
        let ptr = GlobalLock(mem.0);
        if ptr.is_null() {
            return Err(failure());
        }
        std::ptr::copy_nonoverlapping(bytes.as_ptr(), ptr.cast(), bytes.len());
        GlobalUnlock(mem.0);
        Ok(mem)
    }
}

/// Alle Formate in einer Sitzung: einmal leeren, dann jedes Format setzen
fn put(owner: HWND, items: &[(u32, Vec<u8>)]) -> io::Result<()> {
    // A real Tell-owned HWND is required: OpenClipboard(NULL)+EmptyClipboard leaves no owner.
    if owner.is_null() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "Tell-Fenster für Zwischenablage fehlt",
        ));
    }
    if items.is_empty() || items.iter().any(|(_, b)| b.is_empty()) {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, "Nichts zu kopieren"));
    }
    let mut blocks = items.iter().map(|(_, b)| global(b)).collect::<io::Result<Vec<_>>>()?;
    unsafe {
        // Andere Programme halten die Zwischenablage manchmal kurz offen: einige Versuche
        let mut opened = false;
        for _ in 0..10 {
            if OpenClipboard(owner) != 0 {
                opened = true;
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(20));
        }
        if !opened {
            return Err(failure());
        }
        let _clipboard = Clipboard;
        if EmptyClipboard() == 0 {
            return Err(failure());
        }
        for ((format, _), mem) in items.iter().zip(blocks.iter_mut()) {
            if SetClipboardData(*format, mem.0).is_null() {
                let err = failure();
                // Nicht halb kopiert zurücklassen (etwa Bild ohne Text): Zwischenablage wieder leeren
                EmptyClipboard();
                return Err(err);
            }
            // Windows owns the memory after SetClipboardData.
            mem.0 = null_mut();
        }
        Ok(())
    }
}
