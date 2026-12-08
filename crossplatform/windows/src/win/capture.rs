//! Explicit Win32 GDI screenshot and clipboard operations.
use std::{
    io,
    mem::{size_of, zeroed},
    ptr::null_mut,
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
        GetForegroundWindow, GetSystemMetrics, GetWindowRect, GetWindowTextLengthW, GetWindowTextW,
        SM_CXSCREEN, SM_CYSCREEN,
    },
};

#[derive(Debug, Clone, Copy)]
pub enum CaptureTarget {
    PrimaryScreen,
    ForegroundWindow,
}
pub struct Screenshot {
    pub window_title: String,
    pub width: u32,
    pub height: u32,
    // 32-bit top-down BGRA; alpha is normalized for PNG and clipboard.
    bgra: Vec<u8>,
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
            CaptureTarget::ForegroundWindow => {
                let hwnd = GetForegroundWindow();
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
        let copied = BitBlt(memory.0, 0, 0, w, h, screen.1, 0, 0, SRCCOPY | CAPTUREBLT);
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
impl Screenshot {
    pub fn png(&self) -> io::Result<Vec<u8>> {
        let mut rgba = self.bgra.clone();
        for p in rgba.chunks_exact_mut(4) {
            p.swap(0, 2);
        }
        crate::clips::encode_png(self.width, self.height, &rgba)
    }
    pub fn copy_image(&self, owner: HWND) -> io::Result<()> {
        let h = header(self.width as i32, self.height as i32);
        // BITMAPINFOHEADER is already little-endian on Win32, with no padding.
        let mut dib = unsafe {
            std::slice::from_raw_parts(
                (&h as *const BITMAPINFOHEADER).cast::<u8>(),
                size_of::<BITMAPINFOHEADER>(),
            )
        }
        .to_vec();
        dib.extend_from_slice(&self.bgra);
        copy(owner, CF_DIB as u32, &dib)
    }
}
pub fn copy_markdown(owner: HWND, markdown: &str) -> io::Result<()> {
    let bytes: Vec<u8> = markdown
        .replace("\r\n", "\n")
        .replace('\n', "\r\n")
        .encode_utf16()
        .chain([0])
        .flat_map(u16::to_le_bytes)
        .collect();
    copy(owner, CF_UNICODETEXT as u32, &bytes)
}
struct Clipboard;
impl Drop for Clipboard {
    fn drop(&mut self) {
        unsafe {
            CloseClipboard();
        }
    }
}
fn copy(owner: HWND, format: u32, bytes: &[u8]) -> io::Result<()> {
    // A real Tell-owned HWND is required: OpenClipboard(NULL)+EmptyClipboard leaves no owner.
    if owner.is_null() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "Tell-Fenster für Zwischenablage fehlt",
        ));
    }
    unsafe {
        let mem = GlobalAlloc(GMEM_MOVEABLE, bytes.len());
        if mem.is_null() {
            return Err(failure());
        }
        let ptr = GlobalLock(mem);
        if ptr.is_null() {
            let e = failure();
            GlobalFree(mem);
            return Err(e);
        }
        std::ptr::copy_nonoverlapping(bytes.as_ptr(), ptr.cast(), bytes.len());
        GlobalUnlock(mem);
        if OpenClipboard(owner) == 0 {
            let e = failure();
            GlobalFree(mem);
            return Err(e);
        }
        let _clipboard = Clipboard;
        if EmptyClipboard() == 0 || SetClipboardData(format, mem).is_null() {
            let e = failure();
            GlobalFree(mem);
            return Err(e);
        }
        // Windows owns the memory after SetClipboardData.
        Ok(())
    }
}
