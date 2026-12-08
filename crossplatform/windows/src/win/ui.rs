//! Tray-Symbol und Pille. Die Pille ist ein randloses Fenster, das nie den Fokus nimmt (`WS_EX_NOACTIVATE`) und Klicks
//! durchlässt, damit das Zielfenster des Diktats im Vordergrund bleibt. Andere Threads ändern nur den Zustand und wecken den
//! UI-Thread per Nachricht.

use super::wide;
use crate::hud::{icon_pixels, pill_origin, Dot, Rect, BACKGROUND};
use std::sync::atomic::{AtomicIsize, Ordering};
use std::sync::{Mutex, OnceLock};
use windows_sys::Win32::Foundation::{HWND, LPARAM, LRESULT, POINT, RECT, WPARAM};
use windows_sys::Win32::Graphics::Gdi::{
    BeginPaint, CreateBitmap, CreateFontW, CreateRoundRectRgn, CreateSolidBrush, DeleteObject, DrawTextW, Ellipse, EndPaint, FillRect, GetDC,
    GetStockObject, InvalidateRect, ReleaseDC, SelectObject, SetBkMode, SetTextColor, SetWindowRgn, DT_CALCRECT, DT_NOPREFIX, DT_WORDBREAK, HFONT,
    NULL_PEN, PAINTSTRUCT, TRANSPARENT,
};
use windows_sys::Win32::System::LibraryLoader::GetModuleHandleW;
use windows_sys::Win32::UI::HiDpi::GetDpiForSystem;
use windows_sys::Win32::UI::Shell::{
    Shell_NotifyIconW, NIF_ICON, NIF_INFO, NIF_MESSAGE, NIF_TIP, NIIF_INFO, NIM_ADD, NIM_DELETE, NIM_MODIFY, NOTIFYICONDATAW,
};
use windows_sys::Win32::UI::WindowsAndMessaging::{
    AppendMenuW, CreateIconIndirect, CreatePopupMenu, CreateWindowExW, DefWindowProcW, DestroyIcon, DestroyMenu, DestroyWindow, DispatchMessageW,
    GetCursorPos, GetMessageW, GetSystemMetrics, KillTimer, PostMessageW, PostQuitMessage, RegisterClassW, RegisterWindowMessageW, SetForegroundWindow,
    SetLayeredWindowAttributes, SetTimer, SetWindowPos, ShowWindow, SystemParametersInfoW, TrackPopupMenu, TranslateMessage, HICON, HWND_TOPMOST,
    ICONINFO, LWA_ALPHA, MF_GRAYED, MF_SEPARATOR, MF_STRING, MSG, SM_CXSMICON, SPI_GETWORKAREA, SWP_NOACTIVATE, SW_HIDE, SW_SHOWNOACTIVATE,
    TPM_RETURNCMD, TPM_RIGHTBUTTON, WM_APP, WM_DESTROY, WM_PAINT, WM_RBUTTONUP, WM_TIMER, WNDCLASSW, WS_EX_LAYERED, WS_EX_NOACTIVATE,
    WS_EX_TOOLWINDOW, WS_EX_TOPMOST, WS_EX_TRANSPARENT, WS_POPUP,
};

const WM_TRAY: u32 = WM_APP + 1;
const WM_REFRESH: u32 = WM_APP + 2;
const WM_QUIT_APP: u32 = WM_APP + 3;
const WM_OPEN_APP: u32 = WM_APP + 4;
const NOTICE_TIMER: usize = 1;
const NOTICE_MS: u32 = 8000;
const TRAY_ID: u32 = 1;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MenuAction {
    CopyLast = 1,
    OpenHistory = 2,
    CatchUp = 3,
    CheckUpdates = 4,
    Quit = 5,
    OpenApp = 6,
}

#[derive(Default)]
struct State {
    recording: bool,
    busy: usize,
    /// offene Diktate (für den Menüpunkt „nachholen“)
    pending: usize,
    notice: Option<String>,
    /// noch nicht gezeigter Hinweis für die Windows-Benachrichtigung
    toast: Option<String>,
    /// neuer Hinweis: Anzeigedauer neu starten
    notice_fresh: bool,
    tooltip: String,
    anchor: String,
}

fn state() -> &'static Mutex<State> {
    static S: OnceLock<Mutex<State>> = OnceLock::new();
    S.get_or_init(Default::default)
}

static MAIN: AtomicIsize = AtomicIsize::new(0);
static PILL: AtomicIsize = AtomicIsize::new(0);
static TASKBAR_CREATED: AtomicIsize = AtomicIsize::new(0);

fn refresh() {
    let hwnd = MAIN.load(Ordering::Relaxed);
    if hwnd != 0 {
        // SAFETY: Nachricht an das eigene Fenster; ein inzwischen zerstörtes Fenster lässt den Aufruf nur scheitern.
        unsafe {
            PostMessageW(hwnd as HWND, WM_REFRESH, 0, 0);
        }
    }
}

fn change(f: impl FnOnce(&mut State)) {
    f(&mut state().lock().unwrap());
    refresh();
}

pub fn set_recording(on: bool) {
    change(|s| s.recording = on);
}

pub fn busy_started() {
    change(|s| s.busy += 1);
}

pub fn busy_finished() {
    change(|s| s.busy = s.busy.saturating_sub(1));
}

pub fn set_pending(n: usize) {
    change(|s| s.pending = n);
}

/// Hinweis in der Pille; mit `toast` zusätzlich als Windows-Benachrichtigung, die im Info-Center stehen bleibt
pub fn notify(text: &str, toast: bool) {
    change(|s| {
        s.notice = Some(text.to_string());
        s.notice_fresh = true;
        if toast {
            s.toast = Some(text.to_string());
        }
    });
}

pub fn quit() {
    let hwnd = MAIN.load(Ordering::Relaxed);
    if hwnd != 0 {
        // SAFETY: wie in `refresh`.
        unsafe {
            PostMessageW(hwnd as HWND, WM_QUIT_APP, 0, 0);
        }
    }
}

fn scale(v: i32) -> i32 {
    // SAFETY: reine Abfrage.
    v * unsafe { GetDpiForSystem() } as i32 / 96
}

fn rgb((r, g, b): (u8, u8, u8)) -> u32 {
    r as u32 | (g as u32) << 8 | (b as u32) << 16
}

fn font() -> HFONT {
    static FONT: AtomicIsize = AtomicIsize::new(0);
    let mut f = FONT.load(Ordering::Relaxed);
    if f == 0 {
        // SAFETY: Schriftname ist nullterminiert; die Schrift lebt bis zum Prozessende.
        f = unsafe { CreateFontW(-scale(14), 0, 0, 0, 400, 0, 0, 0, 1, 0, 0, 5, 0, wide("Segoe UI").as_ptr()) } as isize;
        FONT.store(f, Ordering::Relaxed);
    }
    f as HFONT
}

fn make_icon(dot: Dot) -> HICON {
    // SAFETY: Pixelpuffer und Maske haben die angegebene Größe; die Bitmaps werden nach dem Erzeugen des Symbols freigegeben.
    unsafe {
        let size = GetSystemMetrics(SM_CXSMICON).max(16);
        let pixels = icon_pixels(size as usize, dot);
        let mask = vec![0u8; (((size + 15) / 16) * 2 * size) as usize];
        let color = CreateBitmap(size, size, 1, 32, pixels.as_ptr().cast());
        let mono = CreateBitmap(size, size, 1, 1, mask.as_ptr().cast());
        let info = ICONINFO { fIcon: 1, xHotspot: 0, yHotspot: 0, hbmMask: mono, hbmColor: color };
        let icon = CreateIconIndirect(&info);
        DeleteObject(color);
        DeleteObject(mono);
        icon
    }
}

fn copy_into(dst: &mut [u16], text: &str) {
    let units: Vec<u16> = text.encode_utf16().collect();
    let n = units.len().min(dst.len() - 1);
    dst[..n].copy_from_slice(&units[..n]);
    dst[n] = 0;
}

fn tray(hwnd: HWND, message: u32, dot: Dot, tooltip: &str, toast: Option<&str>) {
    // SAFETY: vollständig initialisierte Struktur mit korrekter Größe; das Symbol wird nach der Übergabe freigegeben
    // (die Shell hält eine eigene Kopie).
    unsafe {
        let mut data: NOTIFYICONDATAW = std::mem::zeroed();
        data.cbSize = std::mem::size_of::<NOTIFYICONDATAW>() as u32;
        data.hWnd = hwnd;
        data.uID = TRAY_ID;
        data.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
        data.uCallbackMessage = WM_TRAY;
        data.hIcon = make_icon(dot);
        copy_into(&mut data.szTip, tooltip);
        if let Some(text) = toast {
            data.uFlags |= NIF_INFO;
            data.dwInfoFlags = NIIF_INFO;
            copy_into(&mut data.szInfoTitle, "Tell");
            copy_into(&mut data.szInfo, text);
        }
        Shell_NotifyIconW(message, &data);
        DestroyIcon(data.hIcon);
    }
}

fn current_dot(s: &State) -> Dot {
    if s.recording {
        Dot::Recording
    } else if s.busy > 0 {
        Dot::Busy
    } else {
        Dot::Idle
    }
}

fn pill_text(s: &State) -> Option<String> {
    if let Some(n) = &s.notice {
        return Some(n.clone());
    }
    match current_dot(s) {
        Dot::Recording => Some("Aufnahme".into()),
        Dot::Busy => Some("Erkenne …".into()),
        Dot::Idle => None,
    }
}

/// Zustand auf Tray und Pille übertragen (nur im UI-Thread)
unsafe fn apply(hwnd: HWND) {
    let pill = PILL.load(Ordering::Relaxed) as HWND;
    let (dot, tooltip, toast, text, anchor, fresh) = {
        let mut s = state().lock().unwrap();
        (current_dot(&s), s.tooltip.clone(), s.toast.take(), pill_text(&s), s.anchor.clone(), std::mem::take(&mut s.notice_fresh))
    };
    tray(hwnd, NIM_MODIFY, dot, &tooltip, toast.as_deref());
    if fresh {
        SetTimer(hwnd, NOTICE_TIMER, NOTICE_MS, None);
    }
    let Some(text) = text else {
        ShowWindow(pill, SW_HIDE);
        return;
    };
    // Größe aus dem Text: Zustände sind einzeilig, Hinweise brechen auf höchstens 440 dp Breite um.
    let pad = scale(14);
    let dot_space = if dot == Dot::Idle { 0 } else { scale(18) };
    let mut r = RECT { left: 0, top: 0, right: scale(440), bottom: 0 };
    let dc = GetDC(pill);
    let old = SelectObject(dc, font());
    let units: Vec<u16> = text.encode_utf16().collect();
    DrawTextW(dc, units.as_ptr(), units.len() as i32, &mut r, DT_CALCRECT | DT_WORDBREAK | DT_NOPREFIX);
    SelectObject(dc, old);
    ReleaseDC(pill, dc);
    let (w, h) = (r.right + 2 * pad + dot_space, (r.bottom + 2 * scale(9)).max(scale(34)));
    let mut work: RECT = std::mem::zeroed();
    SystemParametersInfoW(SPI_GETWORKAREA, 0, (&mut work as *mut RECT).cast(), 0);
    let (x, y) = pill_origin(&anchor, Rect { left: work.left, top: work.top, right: work.right, bottom: work.bottom }, w, h, scale(12));
    let radius = h.min(scale(34));
    SetWindowRgn(pill, CreateRoundRectRgn(0, 0, w + 1, h + 1, radius, radius), 1);
    SetWindowPos(pill, HWND_TOPMOST, x, y, w, h, SWP_NOACTIVATE);
    InvalidateRect(pill, std::ptr::null(), 1);
    ShowWindow(pill, SW_SHOWNOACTIVATE);
}

unsafe fn paint_pill(hwnd: HWND) {
    let (dot, text) = {
        let s = state().lock().unwrap();
        (current_dot(&s), pill_text(&s).unwrap_or_default())
    };
    let mut ps: PAINTSTRUCT = std::mem::zeroed();
    let dc = BeginPaint(hwnd, &mut ps);
    let mut client: RECT = std::mem::zeroed();
    windows_sys::Win32::UI::WindowsAndMessaging::GetClientRect(hwnd, &mut client);
    let background = CreateSolidBrush(rgb(BACKGROUND));
    FillRect(dc, &client, background);
    DeleteObject(background);
    let pad = scale(14);
    let mut text_rect = RECT { left: pad, top: scale(9), right: client.right - pad, bottom: client.bottom - scale(9) };
    if dot != Dot::Idle {
        let d = scale(10);
        let top = (client.bottom - d) / 2;
        let brush = CreateSolidBrush(rgb(dot.rgb()));
        let old_brush = SelectObject(dc, brush);
        let old_pen = SelectObject(dc, GetStockObject(NULL_PEN));
        Ellipse(dc, pad, top, pad + d + 1, top + d + 1);
        SelectObject(dc, old_pen);
        SelectObject(dc, old_brush);
        DeleteObject(brush);
        text_rect.left += scale(18);
    }
    let old_font = SelectObject(dc, font());
    SetBkMode(dc, TRANSPARENT as i32);
    SetTextColor(dc, rgb((0xF2, 0xF2, 0xF7)));
    let units: Vec<u16> = text.encode_utf16().collect();
    DrawTextW(dc, units.as_ptr(), units.len() as i32, &mut text_rect, DT_WORDBREAK | DT_NOPREFIX);
    SelectObject(dc, old_font);
    EndPaint(hwnd, &ps);
}

unsafe fn show_menu(hwnd: HWND) -> Option<MenuAction> {
    let pending = state().lock().unwrap().pending;
    let menu = CreatePopupMenu();
    let item = |action: MenuAction, label: &str, flags: u32| {
        AppendMenuW(menu, MF_STRING | flags, action as usize, wide(label).as_ptr());
    };
    item(MenuAction::OpenApp, "Tell öffnen", 0);
    item(MenuAction::CopyLast, "Letztes Diktat kopieren", 0);
    item(MenuAction::OpenHistory, "Verlauf öffnen", 0);
    item(MenuAction::CatchUp, &format!("Offene Diktate nachholen ({pending})"), if pending == 0 { MF_GRAYED } else { 0 });
    AppendMenuW(menu, MF_SEPARATOR, 0, std::ptr::null());
    item(MenuAction::CheckUpdates, "Nach Updates suchen", 0);
    AppendMenuW(menu, MF_SEPARATOR, 0, std::ptr::null());
    item(MenuAction::Quit, "Tell beenden", 0);
    let mut p = POINT { x: 0, y: 0 };
    GetCursorPos(&mut p);
    // Ohne Vordergrund schließt sich ein Tray-Menü nicht, wenn man daneben klickt.
    SetForegroundWindow(hwnd);
    let cmd = TrackPopupMenu(menu, TPM_RETURNCMD | TPM_RIGHTBUTTON, p.x, p.y, 0, hwnd, std::ptr::null());
    DestroyMenu(menu);
    [MenuAction::OpenApp, MenuAction::CopyLast, MenuAction::OpenHistory, MenuAction::CatchUp, MenuAction::CheckUpdates, MenuAction::Quit].into_iter().find(|a| *a as i32 == cmd)
}

fn handler() -> &'static Mutex<Option<Box<dyn Fn(MenuAction) + Send>>> {
    static H: OnceLock<Mutex<Option<Box<dyn Fn(MenuAction) + Send>>>> = OnceLock::new();
    H.get_or_init(Default::default)
}

unsafe extern "system" fn main_proc(hwnd: HWND, msg: u32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    match msg {
        WM_OPEN_APP => {
            open_app();
            0
        }
        WM_TRAY if lparam as u32 == windows_sys::Win32::UI::WindowsAndMessaging::WM_LBUTTONDBLCLK => {
            open_app();
            0
        }
        WM_TRAY if lparam as u32 == WM_RBUTTONUP => {
            if let Some(action) = show_menu(hwnd) {
                if action == MenuAction::OpenApp {
                    open_app();
                    return 0;
                }
                if let Some(h) = handler().lock().unwrap().as_ref() {
                    h(action);
                }
            }
            0
        }
        WM_REFRESH => {
            apply(hwnd);
            0
        }
        WM_TIMER if wparam == NOTICE_TIMER => {
            KillTimer(hwnd, NOTICE_TIMER);
            state().lock().unwrap().notice = None;
            apply(hwnd);
            0
        }
        WM_QUIT_APP => {
            DestroyWindow(hwnd);
            0
        }
        WM_DESTROY => {
            tray(hwnd, NIM_DELETE, Dot::Idle, "", None);
            PostQuitMessage(0);
            0
        }
        // Der Explorer wurde neu gestartet: das Symbol muss neu angemeldet werden.
        m if m != 0 && m as isize == TASKBAR_CREATED.load(Ordering::Relaxed) => {
            let (dot, tip) = {
                let s = state().lock().unwrap();
                (current_dot(&s), s.tooltip.clone())
            };
            tray(hwnd, NIM_ADD, dot, &tip, None);
            0
        }
        _ => DefWindowProcW(hwnd, msg, wparam, lparam),
    }
}

unsafe extern "system" fn pill_proc(hwnd: HWND, msg: u32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    if msg == WM_PAINT {
        paint_pill(hwnd);
        return 0;
    }
    DefWindowProcW(hwnd, msg, wparam, lparam)
}

/// Fenster anlegen und die Nachrichtenschleife fahren, bis „Tell beenden“ gewählt wird. `ready` läuft, sobald Tray und Pille
/// stehen (ab dann kommen Hinweise an).
pub fn run(instance_name: String, url: String, home: std::path::PathBuf, open_on_start: bool, tooltip: String, anchor: String, on_action: Box<dyn Fn(MenuAction) + Send>, ready: impl FnOnce()) {
    {
        let mut s = state().lock().unwrap();
        s.tooltip = tooltip;
        s.anchor = anchor;
    }
    *handler().lock().unwrap() = Some(on_action);
    let _ = APP.set((url, home));
    // SAFETY: Klassen und Fenster gehören diesem Thread; Zeiger auf Klassennamen leben bis nach `RegisterClassW`.
    unsafe {
        let instance = GetModuleHandleW(std::ptr::null());
        let main_class = wide("TellMain");
        let pill_class = wide("TellPill");
        let mut wc: WNDCLASSW = std::mem::zeroed();
        wc.hInstance = instance;
        wc.lpfnWndProc = Some(main_proc);
        wc.lpszClassName = main_class.as_ptr();
        RegisterClassW(&wc);
        wc.lpfnWndProc = Some(pill_proc);
        wc.lpszClassName = pill_class.as_ptr();
        RegisterClassW(&wc);

        TASKBAR_CREATED.store(RegisterWindowMessageW(wide("TaskbarCreated").as_ptr()) as isize, Ordering::Relaxed);
        let main = CreateWindowExW(0, main_class.as_ptr(), wide(&instance_name).as_ptr(), WS_POPUP, 0, 0, 0, 0, std::ptr::null_mut(), std::ptr::null_mut(), instance, std::ptr::null());
        let pill = CreateWindowExW(
            WS_EX_NOACTIVATE | WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_LAYERED | WS_EX_TRANSPARENT,
            pill_class.as_ptr(),
            wide("Tell").as_ptr(),
            WS_POPUP,
            0,
            0,
            0,
            0,
            std::ptr::null_mut(),
            std::ptr::null_mut(),
            instance,
            std::ptr::null(),
        );
        SetLayeredWindowAttributes(pill, 0, 240, LWA_ALPHA);
        PILL.store(pill as isize, Ordering::Relaxed);
        MAIN.store(main as isize, Ordering::Relaxed);
        super::os::set_clipboard_owner(main as isize);
        let tip = state().lock().unwrap().tooltip.clone();
        tray(main, NIM_ADD, Dot::Idle, &tip, None);
        ready();
        if open_on_start {
            PostMessageW(main, WM_OPEN_APP, 0, 0);
        }

        let mut msg: MSG = std::mem::zeroed();
        while GetMessageW(&mut msg, std::ptr::null_mut(), 0, 0) > 0 {
            TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
        super::os::set_clipboard_owner(0);
        MAIN.store(0, Ordering::Relaxed);
    }
}

static APP: OnceLock<(String, std::path::PathBuf)> = OnceLock::new();
pub fn open_app() {
    if let Some((url, home)) = APP.get() {
        super::app_window::open(url, home);
    }
}
pub fn activate_existing(name: &str) {
    use windows_sys::Win32::UI::WindowsAndMessaging::{
        AllowSetForegroundWindow, FindWindowW, GetWindowThreadProcessId,
    };
    // The first instance may still be creating its tray window.
    for _ in 0..40 {
        let hwnd = unsafe { FindWindowW(wide("TellMain").as_ptr(), wide(name).as_ptr()) };
        if !hwnd.is_null() {
            unsafe {
                let mut pid = 0;
                GetWindowThreadProcessId(hwnd, &mut pid);
                if pid != 0 {
                    AllowSetForegroundWindow(pid);
                }
                PostMessageW(hwnd, WM_OPEN_APP, 0, 0);
            };
            return;
        }
        std::thread::sleep(std::time::Duration::from_millis(50));
    }
}
pub fn set_hotkey_label(label: &str) {
    change(|s| s.tooltip = format!("Tell: {label} halten und sprechen"));
}
pub fn rpc_status() -> serde_json::Value {
    let s = state().lock().unwrap();
    serde_json::json!({"recording":s.recording,"busy":s.busy>0,"pending":s.pending})
}
