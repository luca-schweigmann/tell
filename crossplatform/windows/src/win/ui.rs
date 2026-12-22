//! Tray-Symbol und Pille. Die Pille ist ein Layered Window mit Pixel-Alpha (`UpdateLayeredWindow`), gezeichnet von
//! `hud_render` (Sculpted Obsidian wie Tell macOS). Sie nimmt nie den Fokus (`WS_EX_NOACTIVATE`, `MA_NOACTIVATE`), lässt
//! Klicks außerhalb der Kapsel durch (`WS_EX_TRANSPARENT` wird nur über der Kapsel aufgehoben) und lässt sich ziehen:
//! Wurf, Andocken an sechs Punkten mit Zielrahmen beim Ziehen, Gleiten, Anker und Bildschirm werden gespeichert. Der Knopf
//! eines Hinweises löst seine Handlung aus (kein Ziehen), und solange die Maus über der Pille steht, läuft der Hinweis nicht ab. Andere Threads ändern nur den Zustand und wecken den
//! UI-Thread per Nachricht; Pegel aus dem Audio-Thread holt sich der Bild-Takt der Pille selbst.

use super::wide;
use crate::hud::{
    self, dock_duration, dock_ease, drag_threshold, DragGesture, DragOutcome, HandlerSlot, HudAnchor, HudFlick, NoticeKind, PillAction, PillModel, PillPresence, PillStep, PillStyle, Rect,
    TrayItem, TrayState, MARGIN_DP, POP_OFFSET_DP,
};
pub use crate::hud::{MenuAction, TrayEvent, TrayMenu};
use crate::hud_render::{self, HudRenderer, PillContent, PillScene};
use std::cell::RefCell;
use std::sync::atomic::{AtomicIsize, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, OnceLock};
use std::time::{Duration, Instant};
use windows_sys::core::BOOL;
use windows_sys::Win32::Foundation::{HWND, LPARAM, LRESULT, POINT, RECT, SIZE, WPARAM};
use windows_sys::Win32::Graphics::Gdi::{
    CreateBitmap, CreateCompatibleDC, CreateDIBSection, DeleteDC, DeleteObject, EnumDisplayMonitors, GetMonitorInfoW, MonitorFromPoint, SelectObject,
    AC_SRC_ALPHA, AC_SRC_OVER, BITMAPINFO, BITMAPINFOHEADER, BI_RGB, BLENDFUNCTION, DIB_RGB_COLORS, HBITMAP, HDC, HGDIOBJ, HMONITOR, MONITORINFO,
    MONITORINFOEXW, MONITOR_DEFAULTTONEAREST, MONITOR_DEFAULTTONULL,
};
use windows_sys::Win32::System::LibraryLoader::GetModuleHandleW;
use windows_sys::Win32::System::Registry::{RegGetValueW, HKEY_CURRENT_USER, RRF_RT_REG_DWORD};
use windows_sys::Win32::UI::HiDpi::{GetDpiForMonitor, MDT_EFFECTIVE_DPI};
use windows_sys::Win32::UI::Input::KeyboardAndMouse::{GetAsyncKeyState, ReleaseCapture, SetCapture, VK_LBUTTON, VK_RBUTTON};
use windows_sys::Win32::UI::Shell::{
    Shell_NotifyIconW, NIF_ICON, NIF_INFO, NIF_MESSAGE, NIF_TIP, NIIF_INFO, NIM_ADD, NIM_DELETE, NIM_MODIFY, NOTIFYICONDATAW,
};
use windows_sys::Win32::UI::WindowsAndMessaging::{
    AppendMenuW, CreateIconIndirect, CreatePopupMenu, CreateWindowExW, DefWindowProcW, DestroyIcon, DestroyMenu, DestroyWindow, DispatchMessageW,
    GetCursorPos, GetMessageW, GetSystemMetrics, GetWindowLongPtrW, KillTimer, PostMessageW, PostQuitMessage, RegisterClassW, RegisterWindowMessageW,
    SetForegroundWindow, SetTimer, SetWindowLongPtrW, SetWindowPos, ShowWindow, SystemParametersInfoW, TrackPopupMenu, TranslateMessage,
    UpdateLayeredWindow, GWL_EXSTYLE, HICON, HMENU, HWND_TOPMOST, ICONINFO, MA_NOACTIVATE, MF_CHECKED, MF_GRAYED, MF_POPUP, MF_SEPARATOR, MF_STRING, MSG, SM_CXSMICON,
    SM_CXDRAG, SM_SWAPBUTTON, SPI_GETCLIENTAREAANIMATION, SWP_NOACTIVATE, SWP_NOMOVE, SWP_NOSIZE, SW_HIDE, SW_SHOWNOACTIVATE, TPM_RETURNCMD, TPM_RIGHTBUTTON, ULW_ALPHA, WM_APP, WM_NULL,
    WM_CAPTURECHANGED, WM_DESTROY, WM_LBUTTONDOWN, WM_LBUTTONUP, WM_MOUSEACTIVATE, WM_MOUSEMOVE, WM_RBUTTONUP, WM_SETTINGCHANGE, WM_TIMER, WNDCLASSW,
    WS_EX_LAYERED, WS_EX_NOACTIVATE, WS_EX_TOOLWINDOW, WS_EX_TOPMOST, WS_EX_TRANSPARENT, WS_POPUP,
};

const WM_TRAY: u32 = WM_APP + 1;
const WM_REFRESH: u32 = WM_APP + 2;
const WM_QUIT_APP: u32 = WM_APP + 3;
const WM_OPEN_APP: u32 = WM_APP + 4;
const WM_THEME: u32 = WM_APP + 5;
/// Bild-Takt der Pille (auf dem Pillen-Fenster)
const FRAME_TIMER: usize = 2;
const TRAY_ID: u32 = 1;

/// Zustand, den alle Threads ändern dürfen. Was die Pille zeigt, entscheidet allein `hud::PillModel`.
struct State {
    pill: PillModel,
    /// offene Diktate (für den Menüpunkt „nachholen“)
    pending: usize,
    /// noch nicht gezeigter Hinweis für die Windows-Benachrichtigung
    toast: Option<String>,
    tooltip: String,
    anchor: HudAnchor,
    style: PillStyle,
    /// Statuszeile und Mikrofone für das Tray-Menü (vom Aufrufer)
    tray_menu: TrayMenu,
}

impl Default for State {
    fn default() -> Self {
        State {
            pill: PillModel::default(),
            pending: 0,
            toast: None,
            tooltip: String::new(),
            anchor: HudAnchor::TopCenter,
            style: PillStyle::Compact,
            tray_menu: TrayMenu::default(),
        }
    }
}

fn state() -> &'static Mutex<State> {
    static S: OnceLock<Mutex<State>> = OnceLock::new();
    S.get_or_init(Default::default)
}

/// Sperre auch nach einem Panic in einem anderen Thread: der Zustand bleibt gültig, und ein `BusyGuard`, der beim Abwickeln
/// fällt, darf nie selbst in Panik geraten (das beendete den Prozess, und die Pille bliebe auf „Wandle um …“ stehen).
fn lock() -> MutexGuard<'static, State> {
    state().lock().unwrap_or_else(|e| e.into_inner())
}

/// Gemeinsame Uhr für Audio- und UI-Thread (Sekunden)
fn epoch() -> Instant {
    static E: OnceLock<Instant> = OnceLock::new();
    *E.get_or_init(Instant::now)
}

fn secs(t: Instant) -> f64 {
    t.saturating_duration_since(epoch()).as_secs_f64()
}

static MAIN: AtomicIsize = AtomicIsize::new(0);
static PILL: AtomicIsize = AtomicIsize::new(0);
/// Zielrahmen beim Ziehen (eigenes Layered Window unter der Pille, nimmt keine Klicks)
static GUIDE: AtomicIsize = AtomicIsize::new(0);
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
    f(&mut lock());
    refresh();
}

fn now_secs() -> f64 {
    secs(Instant::now())
}

pub fn arm_cancel(left: Duration) {
    change(|s| s.pill.arm_cancel(left.as_secs_f64(), now_secs()));
}

pub fn set_recording(on: bool) {
    change(|s| s.pill.set_recording(on, now_secs()));
}

/// Die laufende Aufnahme rastet freihändig ein (Schloss am Signet) oder wieder aus
pub fn set_latched(on: bool) {
    change(|s| s.pill.set_latched(on));
}

/// Pegel eines Audioblocks aus dem Mikrofon-Thread (RMS 0…1 und Spitzenwert als Int16-Betrag). Weckt niemanden: der Bild-Takt
/// der Pille liest ihn höchstens 30-mal je Sekunde.
pub fn push_audio(rms: f32, peak: i16) {
    let now = now_secs();
    lock().pill.push_audio(rms, peak, now);
}

/// Der Live-Job hält den Guard vom Loslassen bis zur Zustellung, auch bei Sendefehler oder Panic.
/// Der einzelne Zustell-Thread meldet Nachholen nur an Tray und Hauptfenster.
pub struct BusyGuard {
    recovery: bool,
}

impl BusyGuard {
    pub fn new() -> Self {
        change(|s| s.pill.busy_begin(now_secs()));
        Self { recovery: false }
    }

    /// Zähler statt Schalter: jeder Recovery-Guard nimmt beim Fallen genau seinen eigenen Beitrag zurück
    pub fn recovery() -> Self {
        change(|s| s.pill.recover_begin());
        Self { recovery: true }
    }
}

impl Drop for BusyGuard {
    fn drop(&mut self) {
        change(|s| if self.recovery { s.pill.recover_end() } else { s.pill.busy_end() });
    }
}

pub fn set_pending(n: usize) {
    change(|s| s.pending = n);
}

/// Treffer in der Pille: der Pfeil fliegt in den Apfel, daneben `label` (`Eingefügt`, `Gesendet`)
pub fn delivered(label: &str) {
    change(|s| s.pill.delivered(label, now_secs()));
}

fn post_notice(text: &str, toast: bool, kind: NoticeKind) {
    change(|s| {
        s.pill.notify(text, kind, now_secs());
        if toast {
            s.toast = Some(text.to_string());
        }
    });
}

/// Ruhiger Hinweis in der Pille; mit `toast` zusätzlich als Windows-Benachrichtigung, die im Info-Center stehen bleibt
pub fn notify(text: &str, toast: bool) {
    post_notice(text, toast, NoticeKind::Info);
}

pub fn notify_tray(text: String) {
    change(|s| s.toast = Some(text));
}

/// Hinweis mit Knopf: `action.label` steht als Knopf in der Pille, ein Klick darauf meldet `action.id` an den Handler aus
/// [`set_pill_action_handler`]. Steht `ttl` lang (höchstens `hud::NOTICE_MAX`), länger, solange die Maus darüber ist.
pub fn notify_action(text: &str, warning: bool, action: PillAction, ttl: Duration) {
    let kind = if warning { NoticeKind::Warning } else { NoticeKind::Info };
    change(|s| s.pill.notify_action(text, kind, action, ttl.as_secs_f64(), now_secs()));
}

/// Rückmeldung mit optionaler Handlung (`coding_agent::Feedback`): mit Handlung als Knopf in der Pille (so lange wie
/// möglich, `hud::NOTICE_MAX`), sonst als Hinweis oder Warnung
pub fn feedback(fb: &crate::coding_agent::Feedback) {
    let warning = fb.kind == NoticeKind::Warning;
    match &fb.action {
        Some(action) => notify_action(&fb.text, warning, action.clone(), Duration::from_secs_f64(hud::NOTICE_MAX)),
        None if warning => warn(&fb.text, false),
        None => notify(&fb.text, false),
    }
}

/// Hinweis mit Handlungsbedarf (Warndreieck), z. B. `Passwortfeld: nicht gespeichert`
pub fn warn(text: &str, toast: bool) {
    post_notice(text, toast, NoticeKind::Warning);
}

/// Vorschau aus den Einstellungen: Beispielwelle und „Ziehen zum Andocken“, 6 s lang
pub fn preview() {
    change(|s| {
        reload_hud_config(s);
        s.pill.preview(now_secs());
    });
}

/// Das Theme wurde gespeichert (RPC, beliebiger Thread): Titelleiste und Fensterhintergrund im UI-Thread nachziehen
pub fn theme_changed() {
    let hwnd = MAIN.load(Ordering::Relaxed);
    if hwnd != 0 {
        // SAFETY: wie in `refresh`.
        unsafe {
            PostMessageW(hwnd as HWND, WM_THEME, 0, 0);
        }
    }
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

static CANCEL_HANDLER: HandlerSlot<dyn Fn() + Send + Sync> = HandlerSlot::new();
static PILL_ACTION_HANDLER: HandlerSlot<dyn Fn(&str) + Send + Sync> = HandlerSlot::new();
static TRAY_HANDLER: HandlerSlot<dyn Fn(TrayEvent) + Send + Sync> = HandlerSlot::new();
static MENU_HANDLER: HandlerSlot<dyn Fn(MenuAction) + Send + Sync> = HandlerSlot::new();

/// Was das `×` in der Pille tut (Aufnahme verwerfen)
pub fn set_cancel_handler(f: Arc<dyn Fn() + Send + Sync>) {
    CANCEL_HANDLER.set(f);
}

/// `on_pill_action`: bekommt die `id` der Handlung, deren Knopf in der Pille geklickt wurde (läuft im UI-Thread, also kurz halten)
pub fn set_pill_action_handler(f: Arc<dyn Fn(&str) + Send + Sync>) {
    PILL_ACTION_HANDLER.set(f);
}

/// Alle Punkte des Tray-Menüs (auch Einfügen, Einstellungen, Mikrofonwahl) gehen ab jetzt hierhin statt an `on_action` aus
/// [`run`]. Ohne diesen Handler bleibt das bisherige Verhalten (Kopieren statt Einfügen, kein Mikrofon-Untermenü).
pub fn set_tray_handler(f: Arc<dyn Fn(TrayEvent) + Send + Sync>) {
    TRAY_HANDLER.set(f);
}

/// Statuszeile und Mikrofone für das Tray-Menü (wirkt beim nächsten Öffnen)
pub fn set_tray_menu(menu: TrayMenu) {
    lock().tray_menu = menu;
}

static HOME: OnceLock<std::path::PathBuf> = OnceLock::new();

/// `hud-anchor` und `pill-style` frisch aus der Konfiguration (Einstellungen der App wirken beim nächsten Auftauchen)
fn reload_hud_config(s: &mut State) {
    if let Some(home) = HOME.get() {
        let c = tell_core::config::Config::load(&tell_core::home::Paths::new(home).config());
        s.anchor = HudAnchor::parse(&c.string("hud-anchor"));
        s.style = PillStyle::parse(&c.string("pill-style"));
    }
}

/// Laufende Nummer des letzten Speicherns: ein älterer, später geplanter Schreiber überschreibt den neueren Anker nicht
static SAVE_GEN: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
static SAVE_LOCK: Mutex<()> = Mutex::new(());

fn save_anchor(anchor: HudAnchor, screen: Option<String>) {
    let Some(home) = HOME.get().cloned() else { return };
    let gen = SAVE_GEN.fetch_add(1, Ordering::SeqCst) + 1;
    std::thread::spawn(move || {
        // Zwei schnelle Drags: nacheinander schreiben, und nur der jüngste schreibt überhaupt
        let _guard = SAVE_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        if SAVE_GEN.load(Ordering::SeqCst) != gen {
            return;
        }
        let mut c = tell_core::config::Config::load(&tell_core::home::Paths::new(&home).config());
        let _ = c.set("hud-anchor", anchor.as_str());
        if let Some(device) = screen {
            let _ = hud::write_hud_screen(&home, &device);
        }
    });
}

/// Gerätename (`MONITORINFOEXW::szDevice`, etwa `\\.\DISPLAY2`) eines Bildschirms
fn device_name(mon: HMONITOR) -> Option<String> {
    // SAFETY: lokal initialisierte Struktur mit gesetzter Größe; `GetMonitorInfoW` nimmt die EX-Variante über `cbSize` an.
    unsafe {
        let mut info: MONITORINFOEXW = std::mem::zeroed();
        info.monitorInfo.cbSize = std::mem::size_of::<MONITORINFOEXW>() as u32;
        if GetMonitorInfoW(mon, (&mut info as *mut MONITORINFOEXW).cast()) == 0 {
            return None;
        }
        let n = info.szDevice.iter().position(|&c| c == 0).unwrap_or(info.szDevice.len());
        Some(String::from_utf16_lossy(&info.szDevice[..n])).filter(|d| !d.is_empty())
    }
}

/// Mitte des Arbeitsbereichs des Bildschirms mit diesem Gerätenamen (None: gerade nicht angeschlossen)
fn screen_center(device: &str) -> Option<POINT> {
    unsafe extern "system" fn each(mon: HMONITOR, _: HDC, _: *mut RECT, data: LPARAM) -> BOOL {
        // SAFETY: `data` zeigt auf das Paar in `screen_center`, das während `EnumDisplayMonitors` lebt.
        let found = &mut *(data as *mut (String, Option<POINT>));
        if device_name(mon).as_deref() != Some(found.0.as_str()) {
            return 1;
        }
        let mut info: MONITORINFO = std::mem::zeroed();
        info.cbSize = std::mem::size_of::<MONITORINFO>() as u32;
        if GetMonitorInfoW(mon, &mut info) != 0 {
            let w = info.rcWork;
            found.1 = Some(POINT { x: (w.left + w.right) / 2, y: (w.top + w.bottom) / 2 });
        }
        0
    }
    let mut found: (String, Option<POINT>) = (device.to_string(), None);
    // SAFETY: Rückruf läuft synchron in diesem Aufruf.
    unsafe { EnumDisplayMonitors(std::ptr::null_mut(), std::ptr::null(), Some(each), &mut found as *mut (String, Option<POINT>) as LPARAM) };
    found.1
}

// MARK: Pille (nur UI-Thread)

struct Glide {
    from: (f32, f32),
    start: Instant,
    duration: f64,
}

struct Drag {
    /// Abstand Maus → linke obere Ecke der Kapsel (px)
    grab: (i32, i32),
    samples: Vec<(f64, f32, f32)>,
    /// Startpunkt und Schwelle: erst darüber wird aus dem Klick ein Ziehen
    gesture: DragGesture,
}

/// Dauerhafte GDI-Zeichenfläche (Speicher-DC + DIBSection) für die Pille: vermeidet pro Frame `GetDC`/
/// `CreateCompatibleDC`/`CreateDIBSection` + Zerstörung; legt nur bei Größenänderung neu an.
struct LayeredSurface {
    mem_dc: HDC,
    dib: HBITMAP,
    old_bmp: HGDIOBJ,
    bits: *mut u32,
    w: i32,
    h: i32,
}

impl Default for LayeredSurface {
    fn default() -> Self {
        Self {
            mem_dc: std::ptr::null_mut(),
            dib: std::ptr::null_mut(),
            old_bmp: std::ptr::null_mut(),
            bits: std::ptr::null_mut(),
            w: 0,
            h: 0,
        }
    }
}

impl LayeredSurface {
    unsafe fn release_dib(&mut self) {
        if !self.mem_dc.is_null() && !self.old_bmp.is_null() {
            SelectObject(self.mem_dc, self.old_bmp);
            self.old_bmp = std::ptr::null_mut();
        }
        if !self.dib.is_null() {
            DeleteObject(self.dib as _);
            self.dib = std::ptr::null_mut();
        }
        self.bits = std::ptr::null_mut();
        self.w = 0;
        self.h = 0;
    }

    unsafe fn ensure(&mut self, w: i32, h: i32) -> bool {
        if w <= 0 || h <= 0 {
            return false;
        }
        if self.mem_dc.is_null() {
            self.mem_dc = CreateCompatibleDC(std::ptr::null_mut());
            if self.mem_dc.is_null() {
                return false;
            }
        }
        if self.w == w && self.h == h && !self.dib.is_null() && !self.bits.is_null() {
            return true;
        }
        self.release_dib();
        let mut bmi: BITMAPINFO = std::mem::zeroed();
        bmi.bmiHeader = BITMAPINFOHEADER {
            biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
            biWidth: w,
            biHeight: -h,
            biPlanes: 1,
            biBitCount: 32,
            biCompression: BI_RGB,
            ..std::mem::zeroed()
        };
        let mut bits: *mut core::ffi::c_void = std::ptr::null_mut();
        let dib = CreateDIBSection(self.mem_dc, &bmi, DIB_RGB_COLORS, &mut bits, std::ptr::null_mut(), 0);
        if dib.is_null() || bits.is_null() {
            if !dib.is_null() {
                DeleteObject(dib as _);
            }
            return false;
        }
        self.old_bmp = SelectObject(self.mem_dc, dib as _);
        self.dib = dib;
        self.bits = bits.cast::<u32>();
        self.w = w;
        self.h = h;
        true
    }

    /// Pixel direkt in die bestehende DIBSection schreiben und per `UpdateLayeredWindow` übergeben
    unsafe fn present(&mut self, hwnd: HWND, pm: &tiny_skia::Pixmap, x: i32, y: i32, alpha: u8) {
        let (w, h) = (pm.width() as i32, pm.height() as i32);
        if !self.ensure(w, h) {
            return;
        }
        let dst_pixels = std::slice::from_raw_parts_mut(self.bits, (w as usize) * (h as usize));
        hud_render::to_bgra_into(pm, true, dst_pixels);
        let blend = BLENDFUNCTION { BlendOp: AC_SRC_OVER as u8, BlendFlags: 0, SourceConstantAlpha: alpha, AlphaFormat: AC_SRC_ALPHA as u8 };
        let (dst, size, src) = (POINT { x, y }, SIZE { cx: w, cy: h }, POINT { x: 0, y: 0 });
        UpdateLayeredWindow(hwnd, std::ptr::null_mut(), &dst, &size, self.mem_dc, &src, 0, &blend, ULW_ALPHA);
        SetWindowPos(hwnd, HWND_TOPMOST, 0, 0, 0, 0, SWP_NOACTIVATE | SWP_NOMOVE | SWP_NOSIZE);
    }
}

impl Drop for LayeredSurface {
    fn drop(&mut self) {
        // SAFETY: Gibt nur eigene GDI-Objekte in umgekehrter Reihenfolge frei.
        unsafe {
            self.release_dib();
            if !self.mem_dc.is_null() {
                DeleteDC(self.mem_dc);
                self.mem_dc = std::ptr::null_mut();
            }
        }
    }
}

#[derive(Default)]
struct Pill {
    /// Sichtbarkeit, Auf-/Abtauchen und das laufende Ziehen (rein, siehe `hud::PillPresence`)
    presence: PillPresence<Drag>,
    /// linke obere Ecke der Kapsel (px), solange gezogen oder geglitten wird
    pos: Option<(f32, f32)>,
    glide: Option<Glide>,
    hover: bool,
    /// zuletzt gezeigte Kapsel (Bildschirm-px), Abbrechen-Knopf und Knopf der Handlung
    capsule: Option<(i32, i32, i32, i32)>,
    cancel: Option<(i32, i32, i32, i32)>,
    action: Option<(i32, i32, i32, i32)>,
    /// Maustaste wurde auf dem Knopf dieser Handlung gedrückt (kein Ziehen)
    action_press: Option<String>,
    scale: f32,
    work: Option<Rect>,
    /// Bildschirm, auf den die Pille gezogen wurde (Mitte seines Arbeitsbereichs)
    pinned: Option<POINT>,
    fast: bool,
    transparent: bool,
    window_visible: bool,
    renderer: HudRenderer,
    surface: Option<LayeredSurface>,
    /// Zielrahmen: Bild je (Breite, Höhe, Skalierung), Zeichenfläche, sichtbar
    guide: Option<((i32, i32, u32), tiny_skia::Pixmap)>,
    guide_surface: Option<LayeredSurface>,
    guide_visible: bool,
}

thread_local! {
    static PILL_UI: RefCell<Pill> = RefCell::new(Pill { scale: 1.0, transparent: true, ..Default::default() });
}

fn cursor() -> POINT {
    let mut p = POINT { x: 0, y: 0 };
    // SAFETY: reine Abfrage in einen lokalen Puffer.
    unsafe { GetCursorPos(&mut p) };
    p
}

/// Arbeitsbereich und Skalierung des Bildschirms: der gepinnte, sonst der mit der Maus
fn monitor(pinned: Option<POINT>) -> (Rect, f32) {
    // SAFETY: Abfragen mit lokal initialisierten Strukturen.
    unsafe {
        let mut mon = pinned.map(|p| MonitorFromPoint(p, MONITOR_DEFAULTTONULL)).unwrap_or(std::ptr::null_mut());
        if mon.is_null() {
            mon = MonitorFromPoint(cursor(), MONITOR_DEFAULTTONEAREST);
        }
        let mut info: MONITORINFO = std::mem::zeroed();
        info.cbSize = std::mem::size_of::<MONITORINFO>() as u32;
        GetMonitorInfoW(mon, &mut info);
        let (mut dx, mut dy) = (96u32, 96u32);
        if GetDpiForMonitor(mon, MDT_EFFECTIVE_DPI, &mut dx, &mut dy) != 0 {
            dx = 96;
        }
        let w = info.rcWork;
        (Rect { left: w.left, top: w.top, right: w.right, bottom: w.bottom }, dx as f32 / 96.0)
    }
}

fn reduced_motion() -> bool {
    let mut on: i32 = 1;
    // SAFETY: SPI_GETCLIENTAREAANIMATION schreibt ein BOOL.
    unsafe { SystemParametersInfoW(SPI_GETCLIENTAREAANIMATION, 0, (&mut on as *mut i32).cast(), 0) };
    on == 0
}

/// Helle Taskleiste? (`SystemUsesLightTheme`)
fn light_taskbar() -> bool {
    let mut value: u32 = 0;
    let mut size = std::mem::size_of::<u32>() as u32;
    // SAFETY: liest einen DWORD in einen lokalen Puffer passender Größe.
    let rc = unsafe {
        RegGetValueW(
            HKEY_CURRENT_USER,
            wide(r"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize").as_ptr(),
            wide("SystemUsesLightTheme").as_ptr(),
            RRF_RT_REG_DWORD,
            std::ptr::null_mut(),
            (&mut value as *mut u32).cast(),
            &mut size,
        )
    };
    rc == 0 && value != 0
}

/// Klicks gehen nur über der Kapsel an die Pille, daneben (Schatten) an das Fenster darunter
unsafe fn set_click_through(hwnd: HWND, p: &mut Pill, through: bool) {
    if p.transparent == through {
        return;
    }
    p.transparent = through;
    let ex = GetWindowLongPtrW(hwnd, GWL_EXSTYLE);
    let ex = if through { ex | WS_EX_TRANSPARENT as isize } else { ex & !(WS_EX_TRANSPARENT as isize) };
    SetWindowLongPtrW(hwnd, GWL_EXSTYLE, ex);
}

fn inside(r: Option<(i32, i32, i32, i32)>, pt: POINT) -> bool {
    r.is_some_and(|(x, y, w, h)| pt.x >= x && pt.x < x + w && pt.y >= y && pt.y < y + h)
}

/// Ist die (logisch) linke Maustaste physisch gedrückt? Bei vertauschten Tasten ist das die rechte.
fn primary_button_down() -> bool {
    // SAFETY: reine Abfragen ohne Zeiger.
    unsafe {
        let vk = if GetSystemMetrics(SM_SWAPBUTTON) != 0 { VK_RBUTTON } else { VK_LBUTTON };
        GetAsyncKeyState(vk as i32) < 0
    }
}

/// Ein Bild der Pille: Zustand holen, zeichnen, positionieren, Takt anpassen
unsafe fn frame(hwnd: HWND) {
    // Loslassen ohne `WM_LBUTTONUP`/`WM_CAPTURECHANGED` (Sperrbildschirm, UAC, Touch): Ziehen beenden, sonst bliebe die Pille
    // für immer stehen. `end_drag` zeichnet danach selbst.
    if PILL_UI.with(|c| c.borrow().presence.drag_orphaned(primary_button_down())) {
        end_drag(hwnd, true);
        return;
    }
    if PILL_UI.with(|c| c.borrow().action_press.is_some()) && !primary_button_down() {
        release_action(hwnd, false);
        return;
    }
    let now = secs(Instant::now());
    let (content, clock, style, anchor, levels) = {
        let mut s = lock();
        let content = s.pill.desired(now);
        if content.is_some() && !PILL_UI.with(|c| c.borrow().presence.shown()) {
            // Anker und Stil aus den Einstellungen gelten ab dem nächsten Auftauchen
            reload_hud_config(&mut s);
        }
        let levels = match &content {
            Some(PillContent::Preview) => hud::preview_levels(now),
            _ => s.pill.levels(),
        };
        (content, s.pill.needs_clock(), s.style, s.anchor, levels)
    };
    PILL_UI.with(|cell| {
        let mut p = cell.borrow_mut();
        let p = &mut *p;
        let (content, alpha, slide, popping) = match p.presence.step(content, now, clock, reduced_motion) {
            PillStep::Hidden { clock, hide } => {
                if hide {
                    p.capsule = None;
                    p.cancel = None;
                    p.action = None;
                    p.action_press = None;
                    p.hover = false;
                    lock().pill.set_hover(false, now);
                    show_guide(p, hwnd, None);
                    set_click_through(hwnd, p, true);
                    ShowWindow(hwnd, SW_HIDE);
                    p.window_visible = false;
                }
                // Ohne sichtbare Pille läuft der Takt nur, solange eine Verarbeitung gleich auftauchen soll
                if clock {
                    SetTimer(hwnd, FRAME_TIMER, 33, None);
                } else {
                    KillTimer(hwnd, FRAME_TIMER);
                }
                return;
            }
            PillStep::Draw { content, alpha, slide, popping, appeared } => {
                if appeared {
                    p.pos = None;
                    p.glide = None;
                    let (work, scale) = monitor(p.pinned);
                    p.work = Some(work);
                    p.scale = scale;
                }
                (content, alpha, slide, popping)
            }
        };
        // Ein-/Ausblenden: Dynamic-Island aus der Ankerkante (±8 dp + Überblendung), reduzierte Bewegung nur Überblendung
        let travel = if p.presence.reduced_motion() { 0.0 } else { POP_OFFSET_DP * if anchor.is_top() { -1.0 } else { 1.0 } };
        let offset = slide * travel;
        // Unter der Maus: × statt Signet in der Aufnahme, hellerer Knopf bei einer Handlung
        let scene = PillScene { style, content, levels, hovering: p.hover };
        let (pm, g) = p.renderer.render_pill(&scene, p.scale);
        let work = p.work.unwrap_or(Rect { left: 0, top: 0, right: 1920, bottom: 1080 });
        let margin = (MARGIN_DP * p.scale).round() as i32;
        let docked = anchor.origin(work, g.w.round() as i32, g.h.round() as i32, margin);
        let mut pos = (docked.0 as f32, docked.1 as f32);
        let dragging = p.presence.dragging();
        if dragging {
            if let Some(dp) = p.pos {
                pos = dp;
            }
        } else if let Some(gl) = &p.glide {
            let f = (Instant::now().duration_since(gl.start).as_secs_f64() / gl.duration).min(1.0);
            let e = dock_ease(f) as f32;
            // Ziel neu: Breite kann sich während des Gleitens ändern
            let to = (docked.0 as f32, docked.1 as f32);
            pos = (gl.from.0 + (to.0 - gl.from.0) * e, gl.from.1 + (to.1 - gl.from.1) * e);
            if f >= 1.0 {
                p.glide = None;
            }
        }
        let cx = (pos.0 - g.x).round() as i32;
        let cy = (pos.1 - g.y + offset * p.scale).round() as i32;
        p.surface.get_or_insert_with(LayeredSurface::default).present(hwnd, pm, cx, cy, (alpha * 255.0).round() as u8);
        if !p.window_visible {
            // erst zeigen, wenn das erste Bild schon im Fenster liegt (kein Aufblitzen)
            ShowWindow(hwnd, SW_SHOWNOACTIVATE);
            p.window_visible = true;
        }
        p.capsule = Some((pos.0.round() as i32, pos.1.round() as i32, g.w.round() as i32, g.h.round() as i32));
        let screen = |(x, y, w, h): (f32, f32, f32, f32)| (cx + x.round() as i32, cy + y.round() as i32, w.round() as i32, h.round() as i32);
        p.cancel = g.cancel.map(screen);
        p.action = g.action.map(screen);
        let c = cursor();
        let over = !p.presence.popping() && inside(p.capsule, c);
        set_click_through(hwnd, p, !(over || dragging));
        p.hover = over;
        // Maus über der Pille hält den Hinweis an (Tell macOS: Ausblenden pausiert)
        lock().pill.set_hover(over, now);
        // Beim Ziehen zeigt ein Rahmen, wo die Pille andockt: nächster Anker auf dem Bildschirm mit der Maus
        let moved = dragging && p.presence.drag_mut().is_some_and(|d| d.gesture.moved());
        let target = moved.then(|| {
            let (w, h) = (g.w.round() as i32, g.h.round() as i32);
            let (work, scale) = monitor(Some(c));
            let margin = (MARGIN_DP * scale).round() as i32;
            (HudAnchor::nearest(pos.0, pos.1, work, w, h, margin).origin(work, w, h, margin), w, h, scale)
        });
        show_guide(p, hwnd, target);
        // Takt: 60 Bilder/s für Bewegung, sonst 30
        let fast = popping || p.glide.is_some() || dragging || matches!(scene.content, PillContent::Hit { t, .. } if t < 1.0)
            || matches!(scene.content, PillContent::Recording { fly: Some(t), .. } if t < 0.7);
        p.fast = fast;
        SetTimer(hwnd, FRAME_TIMER, if p.fast { 16 } else { 33 }, None);
    });
}

/// Zielrahmen an `target` (linke obere Ecke, Breite, Höhe in px, Skalierung des Zielbildschirms) zeigen, direkt unter der
/// Pille; `None` blendet ihn aus
unsafe fn show_guide(p: &mut Pill, pill: HWND, target: Option<((i32, i32), i32, i32, f32)>) {
    let hwnd = GUIDE.load(Ordering::Relaxed) as HWND;
    if hwnd.is_null() {
        return;
    }
    let Some(((x, y), w, h, scale)) = target else {
        if p.guide_visible {
            ShowWindow(hwnd, SW_HIDE);
            p.guide_visible = false;
        }
        return;
    };
    let key = (w, h, scale.to_bits());
    if p.guide.as_ref().map(|(k, _)| *k) != Some(key) {
        p.guide = u32::try_from(w).ok().zip(u32::try_from(h).ok()).and_then(|(w, h)| hud_render::render_dock_guide(w, h, scale)).map(|pm| (key, pm));
    }
    let Some((_, pm)) = &p.guide else { return };
    p.guide_surface.get_or_insert_with(LayeredSurface::default).present(hwnd, pm, x, y, 255);
    // `present` holt das Fenster nach oben: wieder unter die Pille legen
    SetWindowPos(hwnd, pill, 0, 0, 0, 0, SWP_NOACTIVATE | SWP_NOMOVE | SWP_NOSIZE);
    if !p.guide_visible {
        ShowWindow(hwnd, SW_SHOWNOACTIVATE);
        p.guide_visible = true;
    }
}

/// Loslassen nach einem Druck auf den Knopf der Handlung: über dem Knopf löst sie aus (`on_pill_action`), aber nur, wenn
/// die Pille noch dieselbe Handlung zeigt wie beim Druck. Sonst nichts, kein Ziehen und kein Wegklicken. `false`, wenn der
/// Knopf gar nicht gedrückt war.
unsafe fn release_action(hwnd: HWND, released: bool) -> bool {
    let c = cursor();
    let pressed = PILL_UI.with(|cell| {
        let mut p = cell.borrow_mut();
        let id = p.action_press.take()?;
        Some((id, released && inside(p.action, c)))
    });
    let Some((id, hit)) = pressed else { return false };
    ReleaseCapture();
    let fired = if hit { lock().pill.take_pressed_action(&id, now_secs()) } else { None };
    if let Some(action) = fired {
        PILL_ACTION_HANDLER.call(|h| h(&action.id));
    }
    frame(hwnd);
    true
}

unsafe fn begin_drag(hwnd: HWND) {
    let c = cursor();
    // Knopf der Handlung: Druck merken, ausgelöst wird beim Loslassen über dem Knopf (die Pille bleibt stehen)
    let on_action = PILL_UI.with(|cell| {
        let mut p = cell.borrow_mut();
        let id = (!p.presence.popping() && inside(p.action, c)).then(|| lock().pill.action(now_secs()).map(|a| a.id.clone())).flatten();
        let hit = id.is_some();
        p.action_press = id;
        hit
    });
    if on_action {
        SetCapture(hwnd);
        return;
    }
    let cancel = PILL_UI.with(|cell| {
        let p = cell.borrow();
        inside(p.cancel, c) && p.hover
    });
    if cancel {
        CANCEL_HANDLER.call(|h| h());
        return;
    }
    let started = PILL_UI.with(|cell| {
        let mut p = cell.borrow_mut();
        let p = &mut *p;
        let Some((x, y, _, _)) = p.capsule else { return false };
        let k = p.scale;
        let gesture = DragGesture::new((c.x, c.y), drag_threshold(k, GetSystemMetrics(SM_CXDRAG)));
        let drag = Drag { grab: (c.x - x, c.y - y), samples: vec![(secs(Instant::now()), c.x as f32 / k, c.y as f32 / k)], gesture };
        if !p.presence.begin_drag(drag) {
            return false;
        }
        p.glide = None;
        p.pos = Some((x as f32, y as f32));
        true
    });
    if started {
        SetCapture(hwnd);
    }
    frame(hwnd);
}

unsafe fn drag_moved(hwnd: HWND) {
    let c = cursor();
    let active = PILL_UI.with(|cell| {
        let mut p = cell.borrow_mut();
        let p = &mut *p;
        let k = p.scale;
        let Some(d) = p.presence.drag_mut() else { return false };
        let (gx, gy) = d.grab;
        // Zittern unter der Schwelle bleibt ein Klick: Pille steht, kein Wurf-Sample
        if !d.gesture.track(c.x, c.y) {
            return false;
        }
        d.samples.push((secs(Instant::now()), c.x as f32 / k, c.y as f32 / k));
        if d.samples.len() > 64 {
            d.samples.drain(..32);
        }
        p.pos = Some(((c.x - gx) as f32, (c.y - gy) as f32));
        true
    });
    if active {
        frame(hwnd);
    }
}

/// Wie das Ziehen endet
enum DragEnd {
    /// Gezogen: an diesen Anker gleiten und ihn samt Bildschirm speichern
    Dock(HudAnchor, Option<String>),
    /// Nur geklickt: Hinweis, Treffer, Vorschau oder Verarbeitung wegklicken
    Click,
    Nothing,
}

/// Loslassen: Wurf projizieren, nächsten Anker auf dem Bildschirm darunter wählen, hingleiten, Anker speichern. Ein Klick ohne
/// Ziehen schließt, was die Pille gerade zeigt (außer einer Aufnahme). `released`: die Taste wurde losgelassen; bei
/// `WM_CAPTURECHANGED` (Alt+Tab, UAC) ohne Loslassen wird ein ungezogener Druck still verworfen statt weggeklickt.
unsafe fn end_drag(hwnd: HWND, released: bool) {
    let end = PILL_UI.with(|cell| {
        let mut p = cell.borrow_mut();
        let p = &mut *p;
        let Some(d) = p.presence.take_drag() else { return DragEnd::Nothing };
        match d.gesture.finish(released) {
            DragOutcome::Dock => {}
            DragOutcome::Click => {
                p.pos = None;
                return DragEnd::Click;
            }
            DragOutcome::Discard => {
                p.pos = None;
                return DragEnd::Nothing;
            }
        }
        let Some((x, y, w, h)) = p.capsule else {
            p.pos = None;
            return DragEnd::Nothing;
        };
        let k = p.scale;
        let v = HudFlick::velocity(&d.samples, secs(Instant::now()));
        let (px, py) = HudFlick::project(x as f32 / k, y as f32 / k, v);
        let (px, py) = (px * k, py * k);
        let center = POINT { x: (px + w as f32 / 2.0) as i32, y: (py + h as f32 / 2.0) as i32 };
        p.pinned = Some(center);
        let screen = device_name(MonitorFromPoint(center, MONITOR_DEFAULTTONEAREST));
        let (work, scale) = monitor(Some(center));
        p.work = Some(work);
        p.scale = scale;
        let anchor = HudAnchor::nearest(px, py, work, w, h, (MARGIN_DP * scale).round() as i32);
        let to = anchor.origin(work, w, h, (MARGIN_DP * scale).round() as i32);
        let dist = ((to.0 - x) as f32).hypot((to.1 - y) as f32) / scale;
        let duration = if p.presence.reduced_motion() { 0.0 } else { dock_duration(dist) };
        p.glide = (duration > 0.0).then(|| Glide { from: (x as f32, y as f32), start: Instant::now(), duration });
        p.pos = None;
        DragEnd::Dock(anchor, screen)
    });
    ReleaseCapture();
    match end {
        DragEnd::Dock(anchor, screen) => {
            lock().anchor = anchor;
            save_anchor(anchor, screen);
        }
        DragEnd::Click => {
            lock().pill.dismiss();
        }
        DragEnd::Nothing => {}
    }
    frame(hwnd);
}

// MARK: Tray

fn make_icon(tray: TrayState, light: bool) -> HICON {
    // SAFETY: Pixelpuffer und Maske haben die angegebene Größe; die Bitmaps werden nach dem Erzeugen des Symbols freigegeben.
    unsafe {
        let size = GetSystemMetrics(SM_CXSMICON).max(16);
        let pixels = hud_render::to_bgra(&hud_render::tray_icon(size as u32, tray, light), false);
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

fn tray(hwnd: HWND, message: u32, icon: TrayState, tooltip: &str, toast: Option<&str>) {
    // SAFETY: vollständig initialisierte Struktur mit korrekter Größe; das Symbol wird nach der Übergabe freigegeben
    // (die Shell hält eine eigene Kopie).
    unsafe {
        let mut data: NOTIFYICONDATAW = std::mem::zeroed();
        data.cbSize = std::mem::size_of::<NOTIFYICONDATAW>() as u32;
        data.hWnd = hwnd;
        data.uID = TRAY_ID;
        data.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
        data.uCallbackMessage = WM_TRAY;
        data.hIcon = make_icon(icon, light_taskbar());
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

thread_local! {
    /// zuletzt an die Shell gegebenes Tray-Bild (Zustand, Tooltip, helle Taskleiste)
    static TRAY_SHOWN: RefCell<Option<(TrayState, String, bool)>> = const { RefCell::new(None) };
}

/// Zustand auf Tray und Pille übertragen (nur im UI-Thread)
unsafe fn apply(hwnd: HWND, force_tray: bool) {
    let (icon, tooltip, toast) = {
        let mut s = lock();
        (s.pill.tray_state(), s.tooltip.clone(), s.toast.take())
    };
    let light = light_taskbar();
    let key = (icon, tooltip.clone(), light);
    let changed = TRAY_SHOWN.with(|t| {
        let mut t = t.borrow_mut();
        let changed = t.as_ref() != Some(&key);
        *t = Some(key);
        changed
    });
    if changed || force_tray || toast.is_some() {
        tray(hwnd, NIM_MODIFY, icon, &tooltip, toast.as_deref());
    }
    let pill = PILL.load(Ordering::Relaxed) as HWND;
    if !pill.is_null() {
        frame(pill);
    }
}

/// Einträge aus `hud::tray_menu` in ein Win32-Menü (Untermenüs gehören danach dem Menü und fallen mit ihm)
/// Texte sind wörtlich: `&` aus Status- und Mikrofonnamen wird zu `&&` (sonst Zugriffstaste statt Zeichen).
unsafe fn fill_menu(menu: HMENU, items: &[TrayItem]) {
    for it in items {
        match it {
            TrayItem::Status(text) => {
                AppendMenuW(menu, MF_STRING | MF_GRAYED, 0, wide(&hud::menu_text(text)).as_ptr());
            }
            TrayItem::Entry { id, label, checked } => {
                AppendMenuW(menu, MF_STRING | if *checked { MF_CHECKED } else { 0 }, *id, wide(&hud::menu_text(label)).as_ptr());
            }
            TrayItem::Submenu { label, items } => {
                let sub = CreatePopupMenu();
                if sub.is_null() {
                    continue;
                }
                fill_menu(sub, items);
                if AppendMenuW(menu, MF_STRING | MF_POPUP, sub as usize, wide(&hud::menu_text(label)).as_ptr()) == 0 {
                    // Nicht angehängt: das Untermenü gehört niemandem und fiele sonst nie
                    DestroyMenu(sub);
                }
            }
            TrayItem::Separator => {
                AppendMenuW(menu, MF_SEPARATOR, 0, std::ptr::null());
            }
        }
    }
}

unsafe fn show_menu(hwnd: HWND) -> Option<TrayEvent> {
    let full = TRAY_HANDLER.is_set();
    let (items, info) = {
        let s = lock();
        (hud::tray_menu(s.pill.tray_state(), s.pending, &s.tray_menu, full), s.tray_menu.clone())
    };
    let menu = CreatePopupMenu();
    if menu.is_null() {
        return None;
    }
    fill_menu(menu, &items);
    let p = cursor();
    // Ohne Vordergrund schließt sich das Kontextmenü im Infobereich nicht, wenn man daneben klickt.
    SetForegroundWindow(hwnd);
    let cmd = TrackPopupMenu(menu, TPM_RETURNCMD | TPM_RIGHTBUTTON, p.x, p.y, 0, hwnd, std::ptr::null());
    // KB135788: ohne eine Nachricht danach öffnet sich das Menü beim nächsten Mal nur jedes zweite Mal
    PostMessageW(hwnd, WM_NULL, 0, 0);
    DestroyMenu(menu);
    hud::tray_event(usize::try_from(cmd).unwrap_or(0), &info)
}

/// Gewählten Punkt ausliefern: „Tell öffnen“ öffnet selbst, sonst der Tray-Handler, ohne ihn die bisherige Handlung an `on_action`
fn dispatch(event: TrayEvent) {
    if event == TrayEvent::Menu(MenuAction::OpenApp) {
        open_app();
        return;
    }
    if TRAY_HANDLER.call(|h| h(event.clone())) {
        return;
    }
    match event.legacy() {
        Some(MenuAction::OpenApp) => open_app(),
        Some(action) => {
            MENU_HANDLER.call(|h| h(action));
        }
        None => {}
    }
}

unsafe extern "system" fn main_proc(hwnd: HWND, msg: u32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    // Akku, Sperre, Bildschirm aus, Ruhezustand: das Mikrofon sofort freigeben (siehe `powerwatch`)
    if let Some(result) = super::powerwatch::handle(msg, wparam, lparam) {
        return result;
    }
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
            if let Some(event) = show_menu(hwnd) {
                dispatch(event);
            }
            0
        }
        WM_REFRESH => {
            apply(hwnd, false);
            0
        }
        // Hell/Dunkel der Taskleiste gewechselt: Tray-Symbol in passender Tinte neu zeichnen
        WM_SETTINGCHANGE => {
            apply(hwnd, true);
            super::app_window::apply_theme(); // `system`: Windows wechselt zwischen hell und dunkel
            DefWindowProcW(hwnd, msg, wparam, lparam)
        }
        WM_THEME => {
            super::app_window::apply_theme();
            0
        }
        WM_QUIT_APP => {
            DestroyWindow(hwnd);
            0
        }
        WM_DESTROY => {
            super::powerwatch::unregister(hwnd);
            tray(hwnd, NIM_DELETE, TrayState::Idle, "", None);
            PostQuitMessage(0);
            0
        }
        // Der Explorer wurde neu gestartet: das Symbol muss neu angemeldet werden.
        m if m != 0 && m as isize == TASKBAR_CREATED.load(Ordering::Relaxed) => {
            let (icon, tip) = {
                let s = lock();
                (s.pill.tray_state(), s.tooltip.clone())
            };
            tray(hwnd, NIM_ADD, icon, &tip, None);
            0
        }
        _ => DefWindowProcW(hwnd, msg, wparam, lparam),
    }
}

unsafe extern "system" fn pill_proc(hwnd: HWND, msg: u32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    match msg {
        // Nie aktivieren: das Zielfenster des Diktats bleibt im Vordergrund, auch beim Klicken und Ziehen
        WM_MOUSEACTIVATE => MA_NOACTIVATE as LRESULT,
        WM_TIMER if wparam == FRAME_TIMER => {
            frame(hwnd);
            0
        }
        WM_LBUTTONDOWN => {
            begin_drag(hwnd);
            0
        }
        WM_MOUSEMOVE => {
            drag_moved(hwnd);
            0
        }
        WM_LBUTTONUP => {
            if !release_action(hwnd, true) {
                end_drag(hwnd, true);
            }
            0
        }
        WM_CAPTURECHANGED => {
            if !release_action(hwnd, false) && PILL_UI.with(|c| c.borrow().presence.dragging()) {
                end_drag(hwnd, false);
            }
            0
        }
        WM_DESTROY => {
            PILL_UI.with(|c| {
                let mut p = c.borrow_mut();
                p.surface = None;
                p.guide_surface = None;
            });
            0
        }
        _ => DefWindowProcW(hwnd, msg, wparam, lparam),
    }
}

/// Fenster anlegen und die Nachrichtenschleife fahren, bis „Tell beenden“ gewählt wird. `ready` läuft, sobald Tray und Pille
/// stehen (ab dann kommen Hinweise an).
pub fn run(instance_name: String, url: String, home: std::path::PathBuf, open_on_start: bool, tooltip: String, anchor: String, on_action: Arc<dyn Fn(MenuAction) + Send + Sync>, ready: impl FnOnce()) {
    let _ = epoch();
    let _ = HOME.set(home.clone());
    {
        let mut s = lock();
        s.tooltip = tooltip;
        reload_hud_config(&mut s);
        if !anchor.is_empty() {
            s.anchor = HudAnchor::parse(&anchor);
        }
    }
    MENU_HANDLER.set(on_action);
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
        wc.hCursor = windows_sys::Win32::UI::WindowsAndMessaging::LoadCursorW(std::ptr::null_mut(), windows_sys::Win32::UI::WindowsAndMessaging::IDC_ARROW);
        RegisterClassW(&wc);

        TASKBAR_CREATED.store(RegisterWindowMessageW(wide("TaskbarCreated").as_ptr()) as isize, Ordering::Relaxed);
        let main = CreateWindowExW(0, main_class.as_ptr(), wide(&instance_name).as_ptr(), WS_POPUP, 0, 0, 0, 0, std::ptr::null_mut(), std::ptr::null_mut(), instance, std::ptr::null());
        if main.is_null() {
            if let Some(home) = HOME.get() {
                super::log(home, "Hauptfenster konnte nicht angelegt werden");
            }
            return;
        }
        super::app_window::set_window_icons(main);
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
        // Zielrahmen: wie die Pille, aber immer durchklickbar (Fensterprozedur ohne eigene Nachrichten)
        let guide_class = wide("TellPillGuide");
        wc.lpfnWndProc = Some(DefWindowProcW);
        wc.lpszClassName = guide_class.as_ptr();
        RegisterClassW(&wc);
        let guide = CreateWindowExW(
            WS_EX_NOACTIVATE | WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_LAYERED | WS_EX_TRANSPARENT,
            guide_class.as_ptr(),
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
        // Ohne Pille oder Zielrahmen läuft Tell weiter (Tray, Kurzbefehl); `frame` und `show_guide` prüfen auf null
        if pill.is_null() || guide.is_null() {
            if let Some(home) = HOME.get() {
                super::log(home, &format!("Fenster der Pille fehlt (Pille {}, Zielrahmen {})", !pill.is_null(), !guide.is_null()));
            }
        }
        GUIDE.store(guide as isize, Ordering::Relaxed);
        // Zuletzt gewählter Bildschirm der Pille, falls er angeschlossen ist (sonst folgt sie der Maus)
        if let Some(center) = HOME.get().and_then(|h| hud::read_hud_screen(h)).and_then(|d| screen_center(&d)) {
            PILL_UI.with(|c| c.borrow_mut().pinned = Some(center));
        }
        PILL.store(pill as isize, Ordering::Relaxed);
        MAIN.store(main as isize, Ordering::Relaxed);
        super::os::set_clipboard_owner(main as isize);
        super::powerwatch::register(main);
        let tip = lock().tooltip.clone();
        tray(main, NIM_ADD, TrayState::Idle, &tip, None);
        ready();
        if open_on_start {
            PostMessageW(main, WM_OPEN_APP, 0, 0);
        }

        let mut msg: MSG = std::mem::zeroed();
        while GetMessageW(&mut msg, std::ptr::null_mut(), 0, 0) > 0 {
            TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
        PILL_UI.with(|c| {
            let mut p = c.borrow_mut();
            p.surface = None;
            p.guide_surface = None;
        });
        let guide = GUIDE.swap(0, Ordering::Relaxed) as HWND;
        if !guide.is_null() {
            DestroyWindow(guide);
        }
        super::os::set_clipboard_owner(0);
        MAIN.store(0, Ordering::Relaxed);
    }
}

static APP: OnceLock<(String, std::path::PathBuf)> = OnceLock::new();
pub fn open_app() {
    open_app_at("");
}
/// Tell öffnen, direkt auf `route` (etwa `#/einstellungen/allgemein`); nur im UI-Thread (Tray, Pille)
pub fn open_app_at(route: &str) {
    if let Some((url, home)) = APP.get() {
        super::app_window::open(url, home, route);
    }
}
pub fn activate_existing(name: &str) {
    use windows_sys::Win32::UI::WindowsAndMessaging::{AllowSetForegroundWindow, FindWindowW, GetWindowThreadProcessId};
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
    let s = lock();
    serde_json::json!({"recording":s.pill.recording(),"busy":s.pill.is_busy(),"pending":s.pending})
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn recovery_stays_in_tray_and_only_live_delivery_drives_the_pill() {
        let later = || now_secs() + 2.0;
        set_pending(5);
        let recovery = BusyGuard::recovery();
        let nested = BusyGuard::recovery();
        notify_tray(crate::session::catch_up_notice(1, 5, true));
        {
            let mut s = lock();
            assert_eq!(s.pill.tray_state(), TrayState::Busy);
            assert!(s.toast.take().unwrap().contains("5 bleiben offen"));
            assert!(s.pill.desired(later()).is_none());
        }
        let first = BusyGuard::new();
        let second = BusyGuard::new();
        drop(first);
        assert!(matches!(lock().pill.desired(later()), Some(PillContent::Processing { .. })));
        drop(second);
        assert!(lock().pill.desired(later()).is_none());
        drop(nested);
        assert_eq!(lock().pill.tray_state(), TrayState::Busy, "der zweite Nachhol-Lauf läuft noch");
        drop(recovery);
        {
            let s = lock();
            assert_eq!(s.pill.tray_state(), TrayState::Idle);
            assert_eq!(s.pending, 5);
        }
        set_pending(0);
        let before = lock().pill.busy_count();
        let result = std::panic::catch_unwind(|| {
            let _guard = BusyGuard::new();
            assert_eq!(lock().pill.busy_count(), before + 1);
            // Panic mit gehaltener Sperre vergiftet den Mutex: der Guard muss trotzdem sauber fallen
            let _held = lock();
            panic!("simulierter Zustell-Panic");
        });
        assert!(result.is_err());
        assert_eq!(lock().pill.busy_count(), before);
        assert_eq!(rpc_status()["busy"], false);
    }
}
