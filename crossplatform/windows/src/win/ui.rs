//! Tray-Symbol und Pille. Die Pille ist ein Layered Window mit Pixel-Alpha (`UpdateLayeredWindow`), gezeichnet von
//! `hud_render` (Sculpted Obsidian wie Tell macOS). Sie nimmt nie den Fokus (`WS_EX_NOACTIVATE`, `MA_NOACTIVATE`), lässt
//! Klicks außerhalb der Kapsel durch (`WS_EX_TRANSPARENT` wird nur über der Kapsel aufgehoben) und lässt sich ziehen:
//! Wurf, Andocken an sechs Punkten, Gleiten, Anker wird gespeichert. Andere Threads ändern nur den Zustand und wecken den
//! UI-Thread per Nachricht; Pegel aus dem Audio-Thread holt sich der Bild-Takt der Pille selbst.

use super::wide;
use crate::hud::{
    self, dock_duration, dock_ease, ease_out_cubic, AudioState, AudioWatchdog, HudAnchor, HudFlick, HudLevels, PillStyle, Rect, TrayState, MARGIN_DP,
    POP_IN, POP_OFFSET_DP, POP_OUT, PROCESSING_GATE, PROCESSING_LABEL_DELAY, REDUCED_FADE,
};
use crate::hud_render::{self, HudRenderer, PillContent, PillScene};
use std::cell::RefCell;
use std::sync::atomic::{AtomicIsize, Ordering};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};
use windows_sys::Win32::Foundation::{HWND, LPARAM, LRESULT, POINT, SIZE, WPARAM};
use windows_sys::Win32::Graphics::Gdi::{
    CreateBitmap, CreateCompatibleDC, CreateDIBSection, DeleteDC, DeleteObject, GetMonitorInfoW, MonitorFromPoint, SelectObject, AC_SRC_ALPHA,
    AC_SRC_OVER, BITMAPINFO, BITMAPINFOHEADER, BI_RGB, BLENDFUNCTION, DIB_RGB_COLORS, HBITMAP, HDC, HGDIOBJ, MONITORINFO,
    MONITOR_DEFAULTTONEAREST, MONITOR_DEFAULTTONULL,
};
use windows_sys::Win32::System::LibraryLoader::GetModuleHandleW;
use windows_sys::Win32::System::Registry::{RegGetValueW, HKEY_CURRENT_USER, RRF_RT_REG_DWORD};
use windows_sys::Win32::UI::HiDpi::{GetDpiForMonitor, MDT_EFFECTIVE_DPI};
use windows_sys::Win32::UI::Input::KeyboardAndMouse::{ReleaseCapture, SetCapture};
use windows_sys::Win32::UI::Shell::{
    Shell_NotifyIconW, NIF_ICON, NIF_INFO, NIF_MESSAGE, NIF_TIP, NIIF_INFO, NIM_ADD, NIM_DELETE, NIM_MODIFY, NOTIFYICONDATAW,
};
use windows_sys::Win32::UI::WindowsAndMessaging::{
    AppendMenuW, CreateIconIndirect, CreatePopupMenu, CreateWindowExW, DefWindowProcW, DestroyIcon, DestroyMenu, DestroyWindow, DispatchMessageW,
    GetCursorPos, GetMessageW, GetSystemMetrics, GetWindowLongPtrW, KillTimer, PostMessageW, PostQuitMessage, RegisterClassW, RegisterWindowMessageW,
    SetForegroundWindow, SetTimer, SetWindowLongPtrW, SetWindowPos, ShowWindow, SystemParametersInfoW, TrackPopupMenu, TranslateMessage,
    UpdateLayeredWindow, GWL_EXSTYLE, HICON, HWND_TOPMOST, ICONINFO, MA_NOACTIVATE, MF_GRAYED, MF_SEPARATOR, MF_STRING, MSG, SM_CXSMICON,
    SPI_GETCLIENTAREAANIMATION, SWP_NOACTIVATE, SWP_NOMOVE, SWP_NOSIZE, SW_HIDE, SW_SHOWNOACTIVATE, TPM_RETURNCMD, TPM_RIGHTBUTTON, ULW_ALPHA, WM_APP,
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

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MenuAction {
    CopyLast = 1,
    OpenHistory = 2,
    CatchUp = 3,
    CheckUpdates = 4,
    Quit = 5,
    OpenApp = 6,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum NoticeKind {
    Info,
    Warning,
}

#[derive(Debug, Clone)]
struct Notice {
    text: String,
    kind: NoticeKind,
    until: Instant,
}

/// Zustand, den alle Threads ändern dürfen
struct State {
    recording: bool,
    busy: usize,
    /// offene Diktate (für den Menüpunkt „nachholen“)
    pending: usize,
    notice: Option<Notice>,
    /// noch nicht gezeigter Hinweis für die Windows-Benachrichtigung
    toast: Option<String>,
    tooltip: String,
    anchor: HudAnchor,
    style: PillStyle,
    /// Aufnahme: Beginn, geglätteter Pegel, Audio-Wahrheit, erstes echtes Audio (Start-Animation)
    rec_start: Option<Instant>,
    levels: HudLevels,
    watchdog: Option<AudioWatchdog>,
    live_since: Option<Instant>,
    busy_since: Option<Instant>,
    /// Treffer (`Eingefügt`/`Gesendet`) seit
    hit: Option<(String, Instant)>,
    preview_until: Option<Instant>,
}

impl Default for State {
    fn default() -> Self {
        State {
            recording: false,
            busy: 0,
            pending: 0,
            notice: None,
            toast: None,
            tooltip: String::new(),
            anchor: HudAnchor::TopCenter,
            style: PillStyle::Compact,
            rec_start: None,
            levels: HudLevels::default(),
            watchdog: None,
            live_since: None,
            busy_since: None,
            hit: None,
            preview_until: None,
        }
    }
}

fn state() -> &'static Mutex<State> {
    static S: OnceLock<Mutex<State>> = OnceLock::new();
    S.get_or_init(Default::default)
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
    change(|s| {
        if on && !s.recording {
            let now = Instant::now();
            s.rec_start = Some(now);
            s.levels = HudLevels::default();
            s.watchdog = Some(AudioWatchdog::new(secs(now)));
            s.live_since = None;
            s.hit = None;
            s.notice = None;
        }
        if !on {
            s.rec_start = None;
            s.watchdog = None;
        }
        s.recording = on;
    });
}

/// Pegel eines Audioblocks aus dem Mikrofon-Thread (RMS 0…1 und Spitzenwert als Int16-Betrag). Weckt niemanden: der Bild-Takt
/// der Pille liest ihn höchstens 30-mal je Sekunde.
pub fn push_audio(rms: f32, peak: i16) {
    let now = Instant::now();
    let Ok(mut s) = state().lock() else { return };
    if !s.recording {
        return;
    }
    s.levels.push(hud::level_from_rms(rms), secs(now));
    if let Some(w) = s.watchdog.as_mut() {
        w.frame(secs(now), peak);
        if w.state() == AudioState::Live && s.live_since.is_none() {
            s.live_since = Some(now);
        }
    }
}

pub fn busy_started() {
    change(|s| {
        if s.busy == 0 {
            s.busy_since = Some(Instant::now());
        }
        s.busy += 1;
    });
}

pub fn busy_finished() {
    change(|s| {
        s.busy = s.busy.saturating_sub(1);
        if s.busy == 0 {
            s.busy_since = None;
        }
    });
}

/// Gibt den `busy`-Zähler eines Zustell-Jobs auch bei einem Panic per `Drop` frei.
pub struct BusyGuard;

impl BusyGuard {
    pub fn new() -> Self {
        busy_started();
        Self
    }
}

impl Drop for BusyGuard {
    fn drop(&mut self) {
        busy_finished();
    }
}

pub fn set_pending(n: usize) {
    change(|s| s.pending = n);
}

/// Treffer in der Pille: der Pfeil fliegt in den Apfel, daneben `label` (`Eingefügt`, `Gesendet`)
pub fn delivered(label: &str) {
    change(|s| {
        s.hit = Some((label.to_string(), Instant::now()));
        s.notice = None;
    });
}

fn notice_duration(text: &str) -> Duration {
    Duration::from_secs_f64((2.5 + text.chars().count() as f64 * 0.05).clamp(3.0, 8.0))
}

fn post_notice(text: &str, toast: bool, kind: NoticeKind) {
    change(|s| {
        s.notice = Some(Notice { text: text.to_string(), kind, until: Instant::now() + notice_duration(text) });
        if toast {
            s.toast = Some(text.to_string());
        }
    });
}

/// Ruhiger Hinweis in der Pille; mit `toast` zusätzlich als Windows-Benachrichtigung, die im Info-Center stehen bleibt
pub fn notify(text: &str, toast: bool) {
    post_notice(text, toast, NoticeKind::Info);
}

/// Hinweis mit Handlungsbedarf (Warndreieck), z. B. `Passwortfeld: nicht gespeichert`
pub fn warn(text: &str, toast: bool) {
    post_notice(text, toast, NoticeKind::Warning);
}

/// Vorschau aus den Einstellungen: Beispielwelle und „Ziehen zum Andocken“, 6 s lang
pub fn preview() {
    change(|s| {
        reload_hud_config(s);
        s.preview_until = Some(Instant::now() + Duration::from_secs(6));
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

type CancelHandler = Mutex<Option<Box<dyn Fn() + Send>>>;

fn cancel_handler() -> &'static CancelHandler {
    static H: OnceLock<CancelHandler> = OnceLock::new();
    H.get_or_init(Default::default)
}

/// Was das `×` in der Pille tut (Aufnahme verwerfen)
pub fn set_cancel_handler(f: Box<dyn Fn() + Send>) {
    *cancel_handler().lock().unwrap() = Some(f);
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

fn save_anchor(anchor: HudAnchor) {
    let Some(home) = HOME.get().cloned() else { return };
    std::thread::spawn(move || {
        let mut c = tell_core::config::Config::load(&tell_core::home::Paths::new(&home).config());
        let _ = c.set("hud-anchor", anchor.as_str());
    });
}

// MARK: Was die Pille jetzt zeigt

fn tray_state(s: &State) -> TrayState {
    if s.recording {
        TrayState::Recording
    } else if s.busy > 0 {
        TrayState::Busy
    } else {
        TrayState::Idle
    }
}

/// Inhalt zur Zeit `now` (None = Pille ausblenden). Räumt abgelaufene Hinweise weg.
fn desired(s: &mut State, now: Instant) -> Option<PillContent> {
    if let Some(w) = s.watchdog.as_mut() {
        w.tick(secs(now));
    }
    if s.notice.as_ref().is_some_and(|n| now >= n.until) {
        s.notice = None;
    }
    if s.hit.as_ref().is_some_and(|(_, t)| now.duration_since(*t).as_secs_f64() >= hud::HIT_HOLD) {
        s.hit = None;
    }
    if s.preview_until.is_some_and(|t| now >= t) {
        s.preview_until = None;
    }
    if s.recording {
        let audio = s.watchdog.as_ref().map(|w| w.state()).unwrap_or(AudioState::Waiting);
        return Some(PillContent::Recording {
            elapsed: s.rec_start.map(|t| now.duration_since(t).as_secs_f64()).unwrap_or(0.0),
            audio,
            fly: s.live_since.map(|t| now.duration_since(t).as_secs_f64()),
        });
    }
    if let Some((label, t)) = &s.hit {
        return Some(PillContent::Hit { label: label.clone(), t: now.duration_since(*t).as_secs_f64() });
    }
    if let Some(n) = &s.notice {
        return Some(match n.kind {
            NoticeKind::Info => PillContent::Info { text: n.text.clone() },
            NoticeKind::Warning => PillContent::Warning { text: n.text.clone() },
        });
    }
    if let Some(since) = s.busy_since {
        // Verarbeitung erst nach 250 ms (schnelle Diktate springen direkt auf den Treffer), das Wort erst nach 1 s
        let t = now.duration_since(since).as_secs_f64() - PROCESSING_GATE;
        if t >= 0.0 {
            let label = (t >= PROCESSING_LABEL_DELAY).then(|| "Wandle um …".to_string());
            return Some(PillContent::Processing { sheen: (t / 0.7).min(1.0) as f32, label });
        }
    }
    if s.preview_until.is_some() {
        return Some(PillContent::Preview);
    }
    None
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
    moved: bool,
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
    shown: bool,
    /// Auftauchen (true) oder Verschwinden (false) seit
    pop: Option<(Instant, bool)>,
    last: Option<PillContent>,
    /// linke obere Ecke der Kapsel (px), solange gezogen oder geglitten wird
    pos: Option<(f32, f32)>,
    glide: Option<Glide>,
    drag: Option<Drag>,
    hover: bool,
    /// zuletzt gezeigte Kapsel (Bildschirm-px) und Abbrechen-Knopf
    capsule: Option<(i32, i32, i32, i32)>,
    cancel: Option<(i32, i32, i32, i32)>,
    scale: f32,
    work: Option<Rect>,
    /// Bildschirm, auf den die Pille gezogen wurde (Mitte seines Arbeitsbereichs)
    pinned: Option<POINT>,
    reduced_motion: bool,
    fast: bool,
    transparent: bool,
    window_visible: bool,
    renderer: HudRenderer,
    surface: Option<LayeredSurface>,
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

/// Ein Bild der Pille: Zustand holen, zeichnen, positionieren, Takt anpassen
unsafe fn frame(hwnd: HWND) {
    let now = Instant::now();
    let (content, style, anchor, levels, recording, waiting) = {
        let mut s = state().lock().unwrap();
        let content = desired(&mut s, now);
        if content.is_some() && !PILL_UI.with(|c| c.borrow().shown) {
            // Anker und Stil aus den Einstellungen gelten ab dem nächsten Auftauchen
            reload_hud_config(&mut s);
        }
        let levels = match &content {
            Some(PillContent::Preview) => hud::preview_levels(secs(now)),
            _ => s.levels.levels(),
        };
        // Verarbeitung läuft, ist aber noch unter der 250-ms-Schwelle: der Takt muss weiterlaufen
        let waiting = s.busy_since.is_some();
        (content, s.style, s.anchor, levels, s.recording, waiting)
    };
    PILL_UI.with(|cell| {
        let mut p = cell.borrow_mut();
        let p = &mut *p;
        match (&content, p.shown) {
            (Some(_), false) => {
                p.shown = true;
                p.reduced_motion = reduced_motion();
                p.pop = Some((now, true));
                p.pos = None;
                p.glide = None;
                let (work, scale) = monitor(p.pinned);
                p.work = Some(work);
                p.scale = scale;
            }
            (Some(_), true) if matches!(p.pop, Some((_, false))) => p.pop = Some((now, true)),
            (None, true) if !matches!(p.pop, Some((_, false))) && p.drag.is_none() => p.pop = Some((now, false)),
            _ => {}
        }
        if content.is_some() {
            p.last = content.clone();
        }
        if !p.shown {
            if waiting {
                SetTimer(hwnd, FRAME_TIMER, 33, None);
            } else {
                KillTimer(hwnd, FRAME_TIMER);
            }
            return;
        }
        // Ein-/Ausblenden: Dynamic-Island aus der Ankerkante (±8 dp + Überblendung), reduzierte Bewegung nur Überblendung
        let (mut alpha, mut offset) = (1.0f32, 0.0f32);
        let mut popping = false;
        if let Some((t0, appearing)) = p.pop {
            let d = if p.reduced_motion { REDUCED_FADE } else if appearing { POP_IN } else { POP_OUT };
            let f = (now.duration_since(t0).as_secs_f64() / d).min(1.0);
            let e = ease_out_cubic(f) as f32;
            let dir = if anchor.is_top() { -1.0 } else { 1.0 };
            let travel = if p.reduced_motion { 0.0 } else { POP_OFFSET_DP * dir };
            if appearing {
                alpha = e;
                offset = (1.0 - e) * travel;
            } else {
                alpha = 1.0 - e;
                offset = e * travel;
            }
            popping = f < 1.0;
            if f >= 1.0 {
                p.pop = None;
                if !appearing {
                    p.shown = false;
                    p.last = None;
                    p.capsule = None;
                    p.cancel = None;
                    p.hover = false;
                    set_click_through(hwnd, p, true);
                    ShowWindow(hwnd, SW_HIDE);
                    p.window_visible = false;
                    if waiting {
                        SetTimer(hwnd, FRAME_TIMER, 33, None);
                    } else {
                        KillTimer(hwnd, FRAME_TIMER);
                    }
                    return;
                }
            }
        }
        let Some(content) = p.last.clone() else { return };
        let hovering = p.hover && recording;
        let scene = PillScene { style, content, levels, hovering };
        let (pm, g) = p.renderer.render_pill(&scene, p.scale);
        let work = p.work.unwrap_or(Rect { left: 0, top: 0, right: 1920, bottom: 1080 });
        let margin = (MARGIN_DP * p.scale).round() as i32;
        let docked = anchor.origin(work, g.w.round() as i32, g.h.round() as i32, margin);
        let mut pos = (docked.0 as f32, docked.1 as f32);
        if p.drag.is_some() {
            if let Some(dp) = p.pos {
                pos = dp;
            }
        } else if let Some(gl) = &p.glide {
            let f = (now.duration_since(gl.start).as_secs_f64() / gl.duration).min(1.0);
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
        p.cancel = g.cancel.map(|(x, y, w, h)| (cx + x.round() as i32, cy + y.round() as i32, w.round() as i32, h.round() as i32));
        let c = cursor();
        let over = p.pop.is_none() && inside(p.capsule, c);
        set_click_through(hwnd, p, !(over || p.drag.is_some()));
        p.hover = over;
        // Takt: 60 Bilder/s für Bewegung, sonst 30
        let fast = popping || p.glide.is_some() || p.drag.is_some() || matches!(scene.content, PillContent::Hit { t, .. } if t < 1.0)
            || matches!(scene.content, PillContent::Recording { fly: Some(t), .. } if t < 0.7);
        p.fast = fast;
        SetTimer(hwnd, FRAME_TIMER, if p.fast { 16 } else { 33 }, None);
    });
}

unsafe fn begin_drag(hwnd: HWND) {
    let c = cursor();
    let cancel = PILL_UI.with(|cell| {
        let p = cell.borrow();
        inside(p.cancel, c) && p.hover
    });
    if cancel {
        if let Some(h) = cancel_handler().lock().unwrap().as_ref() {
            h();
        }
        return;
    }
    PILL_UI.with(|cell| {
        let mut p = cell.borrow_mut();
        let Some((x, y, _, _)) = p.capsule else { return };
        p.glide = None;
        p.pos = Some((x as f32, y as f32));
        let k = p.scale;
        p.drag = Some(Drag { grab: (c.x - x, c.y - y), samples: vec![(secs(Instant::now()), c.x as f32 / k, c.y as f32 / k)], moved: false });
    });
    SetCapture(hwnd);
    frame(hwnd);
}

unsafe fn drag_moved(hwnd: HWND) {
    let c = cursor();
    let active = PILL_UI.with(|cell| {
        let mut p = cell.borrow_mut();
        let k = p.scale;
        let Some(d) = p.drag.as_mut() else { return false };
        let (gx, gy) = d.grab;
        d.moved = true;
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

/// Loslassen: Wurf projizieren, nächsten Anker auf dem Bildschirm darunter wählen, hingleiten, Anker speichern
unsafe fn end_drag(hwnd: HWND) {
    let target = PILL_UI.with(|cell| {
        let mut p = cell.borrow_mut();
        let d = p.drag.take()?;
        let (x, y, w, h) = p.capsule?;
        if !d.moved {
            return None;
        }
        let k = p.scale;
        let v = HudFlick::velocity(&d.samples, secs(Instant::now()));
        let (px, py) = HudFlick::project(x as f32 / k, y as f32 / k, v);
        let (px, py) = (px * k, py * k);
        let center = POINT { x: (px + w as f32 / 2.0) as i32, y: (py + h as f32 / 2.0) as i32 };
        p.pinned = Some(center);
        let (work, scale) = monitor(Some(center));
        p.work = Some(work);
        p.scale = scale;
        let anchor = HudAnchor::nearest(px, py, work, w, h, (MARGIN_DP * scale).round() as i32);
        let to = anchor.origin(work, w, h, (MARGIN_DP * scale).round() as i32);
        let dist = ((to.0 - x) as f32).hypot((to.1 - y) as f32) / scale;
        let duration = if p.reduced_motion { 0.0 } else { dock_duration(dist) };
        p.glide = (duration > 0.0).then(|| Glide { from: (x as f32, y as f32), start: Instant::now(), duration });
        p.pos = None;
        Some(anchor)
    });
    ReleaseCapture();
    if let Some(anchor) = target {
        state().lock().unwrap().anchor = anchor;
        save_anchor(anchor);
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
        let mut s = state().lock().unwrap();
        (tray_state(&s), s.tooltip.clone(), s.toast.take())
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
    let p = cursor();
    // Ohne Vordergrund schließt sich das Kontextmenü im Infobereich nicht, wenn man daneben klickt.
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
                let s = state().lock().unwrap();
                (tray_state(&s), s.tooltip.clone())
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
            end_drag(hwnd);
            0
        }
        WM_CAPTURECHANGED => {
            if PILL_UI.with(|c| c.borrow().drag.is_some()) {
                end_drag(hwnd);
            }
            0
        }
        WM_DESTROY => {
            PILL_UI.with(|c| c.borrow_mut().surface = None);
            0
        }
        _ => DefWindowProcW(hwnd, msg, wparam, lparam),
    }
}

/// Fenster anlegen und die Nachrichtenschleife fahren, bis „Tell beenden“ gewählt wird. `ready` läuft, sobald Tray und Pille
/// stehen (ab dann kommen Hinweise an).
pub fn run(instance_name: String, url: String, home: std::path::PathBuf, open_on_start: bool, tooltip: String, anchor: String, on_action: Box<dyn Fn(MenuAction) + Send>, ready: impl FnOnce()) {
    let _ = epoch();
    let _ = HOME.set(home.clone());
    {
        let mut s = state().lock().unwrap();
        s.tooltip = tooltip;
        reload_hud_config(&mut s);
        if !anchor.is_empty() {
            s.anchor = HudAnchor::parse(&anchor);
        }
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
        wc.hCursor = windows_sys::Win32::UI::WindowsAndMessaging::LoadCursorW(std::ptr::null_mut(), windows_sys::Win32::UI::WindowsAndMessaging::IDC_ARROW);
        RegisterClassW(&wc);

        TASKBAR_CREATED.store(RegisterWindowMessageW(wide("TaskbarCreated").as_ptr()) as isize, Ordering::Relaxed);
        let main = CreateWindowExW(0, main_class.as_ptr(), wide(&instance_name).as_ptr(), WS_POPUP, 0, 0, 0, 0, std::ptr::null_mut(), std::ptr::null_mut(), instance, std::ptr::null());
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
        PILL.store(pill as isize, Ordering::Relaxed);
        MAIN.store(main as isize, Ordering::Relaxed);
        super::os::set_clipboard_owner(main as isize);
        super::powerwatch::register(main);
        let tip = state().lock().unwrap().tooltip.clone();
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
        PILL_UI.with(|c| c.borrow_mut().surface = None);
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
    let s = state().lock().unwrap();
    serde_json::json!({"recording":s.recording,"busy":s.busy>0,"pending":s.pending})
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn busy_guard_releases_counter_on_panic() {
        let before = state().lock().unwrap().busy;
        let result = std::panic::catch_unwind(|| {
            let _guard = BusyGuard::new();
            assert_eq!(state().lock().unwrap().busy, before + 1);
            panic!("simulierter Zustell-Panic");
        });
        assert!(result.is_err());
        let s = state().lock().unwrap();
        assert_eq!(s.busy, before);
        if before == 0 {
            assert!(s.busy_since.is_none());
        }
    }
}
