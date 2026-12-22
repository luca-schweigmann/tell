//! Zeichen- und Schwärzungs-Overlay für den App-Shot, dazu die Bereichswahl für Videos.
//!
//! Das Overlay liegt genau über dem fotografierten Fenster und zeigt das eingefrorene Foto. Es nimmt nie den Fokus
//! (`WS_EX_NOACTIVATE`, `MA_NOACTIVATE`): das Zielfenster bleibt vorne, die Zustellung danach landet dort. Tasten kommen
//! über einen Low-Level-Tastatur-Hook, der nur die Overlay-Tasten verschluckt (Esc, Enter, Strg+Z, Leertaste, 1…6).
//!
//! Die Fensterprozedur sammelt nur Ereignisse; `edit` verarbeitet sie mit der Sitzung und zeichnet neu. Gezeichnet wird in
//! einen eigenen DIB-Puffer: das gebackene Bild (`appshot::render`) plus eine GDI-Vorschau des gerade gezogenen Strichs.

use crate::appshot::{render, Point, Raster, Session, Tool};
use std::cell::RefCell;
use std::ptr::null_mut;
use std::sync::atomic::{AtomicIsize, Ordering};
use windows_sys::Win32::Foundation::{HWND, LPARAM, LRESULT, POINT, RECT, WPARAM};
use windows_sys::Win32::Graphics::Gdi::*;
use windows_sys::Win32::System::LibraryLoader::GetModuleHandleW;
use windows_sys::Win32::UI::Input::KeyboardAndMouse::{GetAsyncKeyState, ReleaseCapture, SetCapture, VK_CONTROL, VK_ESCAPE, VK_RETURN, VK_SPACE};
use windows_sys::Win32::UI::WindowsAndMessaging::*;

/// Was der Nutzer am Ende entschieden hat
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Verdict {
    /// Enter / „Fertig“
    Done,
    /// Leertaste / „Weiteres Bild“: in die Bildleiste
    Keep,
    /// Esc / „Abbrechen“
    Cancel,
}

#[derive(Debug, Clone, Copy, PartialEq)]
enum Ev {
    Down(i32, i32),
    Move(i32, i32),
    Up(i32, i32),
    Undo,
    Tool(Tool),
    Verdict(Verdict),
    Tick,
    /// Maus-Capture verloren (Alt+Tab, Systemdialog): laufende Ziehbewegung endet ohne Markierung
    CaptureLost,
}

const BAND: i32 = 64;
const MIN_W: i32 = 960;
const WM_APP_KEY: u32 = WM_APP + 41;
const TIMER: usize = 7;

thread_local! {
    static EVENTS: RefCell<Vec<Ev>> = const { RefCell::new(Vec::new()) };
    static CANVAS: RefCell<Option<Canvas>> = const { RefCell::new(None) };
}

/// Fenster des offenen Overlays (für den Tastatur-Hook)
static OVERLAY: AtomicIsize = AtomicIsize::new(0);
/// 1 = App-Shot-Overlay (alle Tasten), 2 = Bereichswahl (nur Esc/Enter)
static MODE: AtomicIsize = AtomicIsize::new(0);

fn push(ev: Ev) {
    EVENTS.with(|e| e.borrow_mut().push(ev));
}

fn wide(s: &str) -> Vec<u16> {
    s.encode_utf16().chain([0]).collect()
}

const fn rgb(r: u8, g: u8, b: u8) -> u32 {
    r as u32 | (g as u32) << 8 | (b as u32) << 16
}

/// Leert den Rückpuffer des Threads beim Verlassen, auch auf jedem frühen Ausstieg: kein Foto und keine GDI-Objekte
/// bleiben im Thread-Local hängen
struct CanvasSlot;

impl CanvasSlot {
    fn install(canvas: Canvas) -> Self {
        CANVAS.with(|c| *c.borrow_mut() = Some(canvas));
        CanvasSlot
    }
}

impl Drop for CanvasSlot {
    fn drop(&mut self) {
        CANVAS.with(|c| *c.borrow_mut() = None);
    }
}

/// Rückpuffer des Overlays
struct Canvas {
    dc: HDC,
    bmp: HBITMAP,
    old: HGDIOBJ,
    bits: *mut u8,
    w: i32,
    h: i32,
}

impl Canvas {
    fn new(w: i32, h: i32) -> Option<Self> {
        if w <= 0 || h <= 0 || (w as usize).checked_mul(h as usize)?.checked_mul(4)? > isize::MAX as usize {
            return None;
        }
        // SAFETY: GDI-Objekte gehören `Canvas` und werden im Drop freigegeben.
        unsafe {
            let screen = GetDC(null_mut());
            let dc = CreateCompatibleDC(screen);
            ReleaseDC(null_mut(), screen);
            if dc.is_null() {
                return None;
            }
            let mut info: BITMAPINFO = std::mem::zeroed();
            info.bmiHeader = BITMAPINFOHEADER {
                biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
                biWidth: w,
                biHeight: -h,
                biPlanes: 1,
                biBitCount: 32,
                biCompression: BI_RGB,
                ..std::mem::zeroed()
            };
            let mut bits = null_mut();
            let bmp = CreateDIBSection(dc, &info, DIB_RGB_COLORS, &mut bits, null_mut(), 0);
            if bmp.is_null() || bits.is_null() {
                DeleteDC(dc);
                return None;
            }
            let old = SelectObject(dc, bmp);
            Some(Canvas { dc, bmp, old, bits: bits.cast(), w, h })
        }
    }

    fn pixels(&mut self) -> &mut [u8] {
        // SAFETY: DIB mit `w*h*4` Bytes, lebt so lange wie `self`.
        unsafe { std::slice::from_raw_parts_mut(self.bits, (self.w as usize) * (self.h as usize) * 4) }
    }
}

impl Drop for Canvas {
    fn drop(&mut self) {
        // Das Foto nicht im freigegebenen Speicher liegen lassen
        crate::appshot::wipe(self.pixels());
        // SAFETY: eigene Objekte, in umgekehrter Reihenfolge freigegeben.
        unsafe {
            GdiFlush();
            SelectObject(self.dc, self.old);
            DeleteObject(self.bmp);
            DeleteDC(self.dc);
        }
    }
}

unsafe extern "system" fn wndproc(hwnd: HWND, msg: u32, wp: WPARAM, lp: LPARAM) -> LRESULT {
    let xy = || ((lp & 0xFFFF) as i16 as i32, ((lp >> 16) & 0xFFFF) as i16 as i32);
    match msg {
        WM_MOUSEACTIVATE => MA_NOACTIVATE as LRESULT,
        WM_LBUTTONDOWN => {
            SetCapture(hwnd);
            let (x, y) = xy();
            push(Ev::Down(x, y));
            0
        }
        WM_MOUSEMOVE => {
            let (x, y) = xy();
            push(Ev::Move(x, y));
            0
        }
        WM_CAPTURECHANGED => {
            push(Ev::CaptureLost);
            0
        }
        WM_LBUTTONUP => {
            // Erst das Loslassen melden: `ReleaseCapture` schickt sofort WM_CAPTURECHANGED, das sonst die Markierung verwürfe
            let (x, y) = xy();
            push(Ev::Up(x, y));
            ReleaseCapture();
            0
        }
        WM_TIMER => {
            push(Ev::Tick);
            0
        }
        WM_APP_KEY => {
            let ev = match wp {
                1 => Ev::Verdict(Verdict::Cancel),
                2 => Ev::Verdict(Verdict::Done),
                3 => Ev::Undo,
                4 => Ev::Verdict(Verdict::Keep),
                d @ 11..=16 => Ev::Tool(Tool::from_digit(d as u32 - 10).unwrap_or(Tool::Frame)),
                _ => return 0,
            };
            push(ev);
            0
        }
        WM_PAINT => {
            let mut ps: PAINTSTRUCT = std::mem::zeroed();
            let hdc = BeginPaint(hwnd, &mut ps);
            CANVAS.with(|c| {
                if let Some(c) = c.borrow().as_ref() {
                    BitBlt(hdc, 0, 0, c.w, c.h, c.dc, 0, 0, SRCCOPY);
                }
            });
            EndPaint(hwnd, &ps);
            0
        }
        WM_CLOSE => {
            push(Ev::Verdict(Verdict::Cancel));
            0
        }
        _ => DefWindowProcW(hwnd, msg, wp, lp),
    }
}

/// Verschluckt nur die Overlay-Tasten; alles andere (auch die App-Shot-Taste als Sprechtaste) geht weiter.
unsafe extern "system" fn key_hook(code: i32, wp: WPARAM, lp: LPARAM) -> LRESULT {
    let overlay = OVERLAY.load(Ordering::SeqCst);
    if code >= 0 && overlay != 0 {
        let k = &*(lp as *const KBDLLHOOKSTRUCT);
        let down = wp as u32 == WM_KEYDOWN || wp as u32 == WM_SYSKEYDOWN;
        let up = wp as u32 == WM_KEYUP || wp as u32 == WM_SYSKEYUP;
        // Im Low-Level-Hook gibt es keinen Tastaturzustand des Threads: physischen Zustand abfragen
        let ctrl = GetAsyncKeyState(VK_CONTROL as i32) < 0;
        let full = MODE.load(Ordering::SeqCst) == 1;
        let code_for = match k.vkCode {
            v if v == VK_ESCAPE as u32 => Some(1),
            v if v == VK_RETURN as u32 => Some(2),
            0x5A if ctrl && full => Some(3),
            v if v == VK_SPACE as u32 && !ctrl && full => Some(4),
            v @ 0x31..=0x36 if !ctrl && full => Some(10 + (v - 0x30) as usize),
            _ => None,
        };
        if let Some(c) = code_for {
            if down {
                PostMessageW(overlay as HWND, WM_APP_KEY, c, 0);
            }
            if down || up {
                return 1;
            }
        }
    }
    CallNextHookEx(null_mut(), code, wp, lp)
}

/// Fenster der Klasse anlegen (einmal je Prozess registriert)
unsafe fn create(rect: RECT, layered: bool) -> HWND {
    let class = wide("TellAppShotOverlay");
    let instance = GetModuleHandleW(null_mut());
    let wc = WNDCLASSW {
        style: CS_HREDRAW | CS_VREDRAW,
        lpfnWndProc: Some(wndproc),
        cbClsExtra: 0,
        cbWndExtra: 0,
        hInstance: instance,
        hIcon: null_mut(),
        hCursor: LoadCursorW(null_mut(), IDC_CROSS),
        hbrBackground: null_mut(),
        lpszMenuName: null_mut(),
        lpszClassName: class.as_ptr(),
    };
    RegisterClassW(&wc); // zweiter Aufruf scheitert harmlos (Klasse existiert)
    let ex = WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | if layered { WS_EX_LAYERED } else { 0 };
    let title = wide("Tell App-Shot");
    let hwnd = CreateWindowExW(
        ex,
        class.as_ptr(),
        title.as_ptr(),
        WS_POPUP,
        rect.left,
        rect.top,
        rect.right - rect.left,
        rect.bottom - rect.top,
        null_mut(),
        null_mut(),
        instance,
        null_mut(),
    );
    if !hwnd.is_null() && layered {
        SetLayeredWindowAttributes(hwnd, 0, 150, LWA_ALPHA);
    }
    hwnd
}

/// Hook und Fenster gehören zusammen; beides fällt gemeinsam
struct Live {
    hwnd: HWND,
    hook: HHOOK,
}

impl Live {
    unsafe fn open(rect: RECT, mode: isize, layered: bool) -> Option<Self> {
        let hwnd = create(rect, layered);
        if hwnd.is_null() {
            return None;
        }
        MODE.store(mode, Ordering::SeqCst);
        OVERLAY.store(hwnd as isize, Ordering::SeqCst);
        let hook = SetWindowsHookExW(WH_KEYBOARD_LL, Some(key_hook), GetModuleHandleW(null_mut()), 0);
        if hook.is_null() {
            // Ohne Hook kämen weder Esc noch Enter an: kein taubes Overlay öffnen
            OVERLAY.store(0, Ordering::SeqCst);
            MODE.store(0, Ordering::SeqCst);
            DestroyWindow(hwnd);
            return None;
        }
        EVENTS.with(|e| e.borrow_mut().clear());
        ShowWindow(hwnd, SW_SHOWNOACTIVATE);
        SetTimer(hwnd, TIMER, 100, None);
        Some(Live { hwnd, hook })
    }

    /// Nachrichten verarbeiten, bis welche da sind; `false` = Fenster weg
    unsafe fn pump(&self) -> bool {
        let mut msg: MSG = std::mem::zeroed();
        if GetMessageW(&mut msg, null_mut(), 0, 0) <= 0 {
            return false;
        }
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
        while PeekMessageW(&mut msg, null_mut(), 0, 0, PM_REMOVE) != 0 {
            if msg.message == WM_QUIT {
                return false;
            }
            TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
        IsWindow(self.hwnd) != 0
    }
}

impl Drop for Live {
    fn drop(&mut self) {
        OVERLAY.store(0, Ordering::SeqCst);
        MODE.store(0, Ordering::SeqCst);
        // SAFETY: eigene Handles.
        unsafe {
            KillTimer(self.hwnd, TIMER);
            UnhookWindowsHookEx(self.hook);
            DestroyWindow(self.hwnd);
        }
        EVENTS.with(|e| e.borrow_mut().clear());
    }
}

fn target_rect(target: Option<isize>, img: &Raster) -> RECT {
    let mut r = RECT { left: 0, top: 0, right: img.width() as i32, bottom: img.height() as i32 };
    if let Some(h) = target.filter(|h| *h != 0) {
        let mut wr = RECT { left: 0, top: 0, right: 0, bottom: 0 };
        // SAFETY: reine Abfrage.
        if unsafe { GetWindowRect(h as HWND, &mut wr) } != 0 {
            r = RECT { left: wr.left, top: wr.top, right: wr.left + img.width() as i32, bottom: wr.top + img.height() as i32 };
        }
    }
    r
}

/// Buttons der Leiste: (Beschriftung, Ereignis, Rechteck in Overlay-Koordinaten)
fn buttons(w: i32, band_top: i32) -> Vec<(String, Ev, RECT)> {
    let mut out = vec![];
    let (y0, y1) = (band_top + 8, band_top + 36);
    let mut x = 8;
    for (k, t) in Tool::ALL.iter().enumerate() {
        let label = format!("{} {}", k + 1, t.label());
        let bw = 22 + 8 * label.chars().count() as i32;
        out.push((label, Ev::Tool(*t), RECT { left: x, top: y0, right: x + bw, bottom: y1 }));
        x += bw + 6;
    }
    let mut right = w - 8;
    for (label, ev) in [("Fertig", Ev::Verdict(Verdict::Done)), ("Weiteres Bild", Ev::Verdict(Verdict::Keep)), ("Abbrechen", Ev::Verdict(Verdict::Cancel))] {
        let bw = 24 + 8 * label.chars().count() as i32;
        out.push((label.to_string(), ev, RECT { left: right - bw, top: y0, right, bottom: y1 }));
        right -= bw + 6;
    }
    out
}

fn inside(r: &RECT, x: i32, y: i32) -> bool {
    x >= r.left && x < r.right && y >= r.top && y < r.bottom
}

unsafe fn text(dc: HDC, x: i32, y: i32, s: &str, color: u32) {
    let w: Vec<u16> = s.encode_utf16().collect();
    SetTextColor(dc, color);
    TextOutW(dc, x, y, w.as_ptr(), w.len() as i32);
}

unsafe fn fill(dc: HDC, r: &RECT, color: u32) {
    let b = CreateSolidBrush(color);
    FillRect(dc, r, b);
    DeleteObject(b);
}

/// Bild + Vorschau + Leiste in den Rückpuffer
fn compose(baked: &Raster, session: &Session, drag: &[Point], band_top: i32) {
    CANVAS.with(|c| {
        let mut c = c.borrow_mut();
        let Some(c) = c.as_mut() else { return };
        let (w, h) = (c.w, c.h);
        let px = c.pixels();
        // Vorschau zeigt nur das gebackene Bild: geschwärzte Stellen sind auch hier schon schwarz
        px.iter_mut().for_each(|b| *b = 0x10);
        let (iw, ih) = (baked.width() as i32, baked.height() as i32);
        let src = baked.rgba();
        let img_top = if band_top == 0 { BAND } else { 0 };
        for y in 0..ih.min(h - img_top) {
            for x in 0..iw.min(w) {
                let s = ((y * iw + x) * 4) as usize;
                let d = (((y + img_top) * w + x) * 4) as usize;
                px[d] = src[s + 2];
                px[d + 1] = src[s + 1];
                px[d + 2] = src[s];
                px[d + 3] = 255;
            }
        }
        // SAFETY: Zeichnen in den eigenen Speicher-DC; Stifte und Schriften werden wieder freigegeben.
        unsafe {
            GdiFlush();
            let dc = c.dc;
            SetBkMode(dc, TRANSPARENT as _);
            if drag.len() >= 2 {
                let pen = CreatePen(PS_SOLID, 3, rgb(0xF2, 0x4A, 0x1D));
                let old_pen = SelectObject(dc, pen);
                let old_brush = SelectObject(dc, GetStockObject(NULL_BRUSH));
                let p = |q: &Point| POINT { x: q.x as i32, y: q.y as i32 + img_top };
                let (a, b) = (p(&drag[0]), p(drag.last().unwrap()));
                match session.tool() {
                    Tool::Pen => {
                        let pts: Vec<POINT> = drag.iter().map(p).collect();
                        Polyline(dc, pts.as_ptr(), pts.len() as i32);
                    }
                    Tool::Arrow => {
                        MoveToEx(dc, a.x, a.y, null_mut());
                        LineTo(dc, b.x, b.y);
                    }
                    Tool::Pin => {}
                    Tool::Frame | Tool::Redact | Tool::Blur => {
                        Rectangle(dc, a.x.min(b.x), a.y.min(b.y), a.x.max(b.x), a.y.max(b.y));
                    }
                }
                SelectObject(dc, old_brush);
                SelectObject(dc, old_pen);
                DeleteObject(pen);
            }
            let band = RECT { left: 0, top: band_top, right: w, bottom: band_top + BAND };
            fill(dc, &band, rgb(0x16, 0x18, 0x20));
            let face = wide("Segoe UI");
            let font = CreateFontW(-15, 0, 0, 0, 500, 0, 0, 0, 1, 0, 0, 5, 0, face.as_ptr());
            let old_font = SelectObject(dc, font);
            for (label, ev, r) in buttons(w, band_top) {
                let on = matches!(ev, Ev::Tool(t) if t == session.tool()) || ev == Ev::Verdict(Verdict::Done);
                fill(dc, &r, if on { rgb(0xF2, 0x4A, 0x1D) } else { rgb(0x2A, 0x2D, 0x38) });
                text(dc, r.left + 10, r.top + 5, &label, rgb(0xFF, 0xFF, 0xFF));
            }
            let note = session.note();
            let line = if note.is_empty() {
                format!(
                    "App-Shot-Taste halten und sprechen: Notiz zum Bild.   Strg+Z Rückgängig · Leertaste weiteres Bild · Enter Fertig · Esc Abbrechen{}",
                    if session.strip_len() > 0 { format!(" · {} Bild(er) in der Leiste", session.strip_len()) } else { String::new() }
                )
            } else {
                format!("Notiz: {}", note.chars().rev().take(140).collect::<Vec<_>>().into_iter().rev().collect::<String>())
            };
            text(dc, 10, band_top + 42, &line, rgb(0xC8, 0xCC, 0xD6));
            SelectObject(dc, old_font);
            DeleteObject(font);
        }
    });
}

/// App-Shot bearbeiten, bis Fertig, Weiteres Bild oder Abbrechen. Läuft auf dem aufrufenden Thread mit eigener Schleife.
pub fn edit(session: &mut Session, poll_voice: &dyn Fn() -> Option<String>, target: Option<isize>) -> Verdict {
    let Some(base) = session.current().cloned() else { return Verdict::Cancel };
    let r = target_rect(target, &base);
    // Leiste unten, sonst (kein Platz am Bildschirmrand) oben
    // SAFETY: reine Abfragen.
    let (vy, vh) = unsafe { (GetSystemMetrics(SM_YVIRTUALSCREEN), GetSystemMetrics(SM_CYVIRTUALSCREEN)) };
    let below = r.bottom + BAND <= vy + vh;
    let w = (r.right - r.left).max(MIN_W);
    let h = r.bottom - r.top + BAND;
    let top = if below { r.top } else { r.top - BAND };
    let band_top = if below { h - BAND } else { 0 };
    let img_top = if below { 0 } else { BAND };
    let rect = RECT { left: r.left, top, right: r.left + w, bottom: top + h };
    let Some(canvas) = Canvas::new(w, h) else { return Verdict::Cancel };
    let _canvas = CanvasSlot::install(canvas);
    // SAFETY: Fenster und Hook leben in `live` und fallen am Ende dieser Funktion (vor `_canvas`).
    let Some(live) = (unsafe { Live::open(rect, 1, false) }) else { return Verdict::Cancel };
    let mut baked = render(&base, session.marks());
    let mut drag: Vec<Point> = vec![];
    let mut dragging = false;
    let redraw = |baked: &Raster, session: &Session, drag: &[Point]| {
        compose(baked, session, drag, band_top);
        // SAFETY: eigenes Fenster.
        unsafe { InvalidateRect(live.hwnd, null_mut(), 0) };
    };
    redraw(&baked, session, &drag);
    loop {
        // SAFETY: Nachrichtenschleife dieses Threads.
        if !unsafe { live.pump() } {
            return Verdict::Cancel;
        }
        let events: Vec<Ev> = EVENTS.with(|e| std::mem::take(&mut *e.borrow_mut()));
        let mut changed = false;
        for ev in events {
            match ev {
                Ev::Verdict(v) => return v,
                Ev::Undo => {
                    if session.undo() {
                        baked = render(&base, session.marks());
                        changed = true;
                    }
                }
                Ev::Tool(t) => {
                    session.select(t);
                    changed = true;
                }
                Ev::Tick => {
                    while let Some(text) = poll_voice() {
                        changed |= session.voice(&text);
                    }
                }
                Ev::Down(x, y) => {
                    if let Some((_, ev, _)) = buttons(w, band_top).into_iter().find(|(_, _, r)| inside(r, x, y)) {
                        match ev {
                            Ev::Verdict(v) => return v,
                            Ev::Tool(t) => session.select(t),
                            _ => {}
                        }
                        changed = true;
                    } else if y >= band_top && y < band_top + BAND {
                        // Klick in die Leiste neben die Knöpfe: nichts
                    } else {
                        dragging = true;
                        drag = vec![Point::new(x as f32, (y - img_top) as f32)];
                    }
                }
                Ev::Move(x, y) if dragging => {
                    drag.push(Point::new(x as f32, (y - img_top) as f32));
                    changed = true;
                }
                Ev::Move(..) => {}
                Ev::CaptureLost => {
                    if dragging {
                        dragging = false;
                        drag.clear();
                        changed = true;
                    }
                }
                Ev::Up(x, y) => {
                    if dragging {
                        dragging = false;
                        drag.push(Point::new(x as f32, (y - img_top) as f32));
                        let pin = session.next_pin();
                        if let Some(m) = session.tool().mark(&drag, pin) {
                            if session.mark(m) {
                                baked = render(&base, session.marks());
                            }
                        }
                        drag.clear();
                        changed = true;
                    }
                }
            }
        }
        if changed {
            redraw(&baked, session, &drag);
        }
    }
}

/// Bereichswahl für Videos: abgedunkelter Bildschirm, Rechteck ziehen, Enter oder Loslassen übernimmt, Esc bricht ab.
/// Liefert (x, y, Breite, Höhe) in Bildschirmkoordinaten.
pub fn pick_region() -> Option<(i32, i32, i32, i32)> {
    // SAFETY: reine Abfragen.
    let (vx, vy, vw, vh) = unsafe {
        (GetSystemMetrics(SM_XVIRTUALSCREEN), GetSystemMetrics(SM_YVIRTUALSCREEN), GetSystemMetrics(SM_CXVIRTUALSCREEN), GetSystemMetrics(SM_CYVIRTUALSCREEN))
    };
    let canvas = Canvas::new(vw, vh)?;
    let _canvas = CanvasSlot::install(canvas);
    // SAFETY: wie in `edit`.
    let live = unsafe { Live::open(RECT { left: vx, top: vy, right: vx + vw, bottom: vy + vh }, 2, true) }?;
    let paint = |sel: Option<RECT>| {
        CANVAS.with(|c| {
            if let Some(c) = c.borrow_mut().as_mut() {
                c.pixels().iter_mut().for_each(|b| *b = 0x08);
                // SAFETY: eigener Speicher-DC.
                unsafe {
                    GdiFlush();
                    SetBkMode(c.dc, TRANSPARENT as _);
                    if let Some(r) = sel {
                        fill(c.dc, &r, rgb(0xE8, 0xE8, 0xE8));
                    }
                    let face = wide("Segoe UI");
                    let font = CreateFontW(-22, 0, 0, 0, 600, 0, 0, 0, 1, 0, 0, 5, 0, face.as_ptr());
                    let old = SelectObject(c.dc, font);
                    text(c.dc, 32, 28, "Bereich für das Video aufziehen. Enter übernimmt, Esc bricht ab.", rgb(0xFF, 0xFF, 0xFF));
                    SelectObject(c.dc, old);
                    DeleteObject(font);
                }
            }
        });
        // SAFETY: eigenes Fenster.
        unsafe { InvalidateRect(live.hwnd, null_mut(), 0) };
    };
    paint(None);
    let (mut start, mut sel): (Option<(i32, i32)>, Option<RECT>) = (None, None);
    let result = |r: RECT| (r.right - r.left >= 16 && r.bottom - r.top >= 16).then_some((r.left + vx, r.top + vy, r.right - r.left, r.bottom - r.top));
    loop {
        // SAFETY: Nachrichtenschleife dieses Threads.
        if !unsafe { live.pump() } {
            return None;
        }
        let events: Vec<Ev> = EVENTS.with(|e| std::mem::take(&mut *e.borrow_mut()));
        for ev in events {
            match ev {
                Ev::Verdict(Verdict::Done) => return sel.and_then(result),
                Ev::Verdict(_) => return None,
                Ev::Down(x, y) => start = Some((x, y)),
                Ev::CaptureLost => start = None,
                Ev::Move(x, y) | Ev::Up(x, y) => {
                    if let Some((sx, sy)) = start {
                        let r = RECT { left: sx.min(x), top: sy.min(y), right: sx.max(x), bottom: sy.max(y) };
                        sel = Some(r);
                        paint(sel);
                        if matches!(ev, Ev::Up(..)) {
                            if let Some(found) = result(r) {
                                return Some(found);
                            }
                            start = None;
                        }
                    }
                }
                _ => {}
            }
        }
    }
}
