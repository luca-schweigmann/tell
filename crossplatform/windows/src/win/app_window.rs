//! App window lives on the tray STA. Closing hides it; the RPC server stays alive.
use super::wide;
use crate::theme::{self, Theme};
use std::{
    cell::{Cell, RefCell},
    path::{Path, PathBuf},
    ptr::{null, null_mut},
    sync::OnceLock,
};
use windows_sys::Win32::{
    Foundation::*,
    Graphics::{
        Dwm::{DwmSetWindowAttribute, DWMSBT_MAINWINDOW, DWMWA_CAPTION_COLOR, DWMWA_SYSTEMBACKDROP_TYPE, DWMWA_USE_IMMERSIVE_DARK_MODE},
        Gdi::{CreateSolidBrush, DeleteObject, InvalidateRect, HBRUSH},
    },
    System::Registry::{RegGetValueW, HKEY_CURRENT_USER, RRF_RT_REG_DWORD},
    UI::{Shell::ShellExecuteW, WindowsAndMessaging::*},
};

#[cfg(target_env = "msvc")]
use crate::hud::Rect;
#[cfg(target_env = "msvc")]
use crate::webview_recovery::{Action, Failure, Recovery};
#[cfg(target_env = "msvc")]
use windows_sys::Win32::System::LibraryLoader::GetModuleHandleW;

/// Datenordner (für das gespeicherte Theme); gesetzt beim ersten `open`
static HOME: OnceLock<PathBuf> = OnceLock::new();

thread_local! { static WINDOW: RefCell<HWND> = const { RefCell::new(null_mut()) }; }
// Hintergrundpinsel der Fensterklasse in der aktuellen Theme-Farbe (wird bei Theme-Wechsel ersetzt und freigegeben)
// Zuletzt minimiert: nur der Übergang zurück holt den WebView-Fokus, nicht jedes Bild beim Ziehen der Fenstergröße
thread_local! { static MINIMIZED: Cell<bool> = const { Cell::new(false) }; }
thread_local! { static BRUSH: RefCell<HBRUSH> = const { RefCell::new(null_mut()) }; }
#[cfg(target_env = "msvc")]
thread_local! { static RECOVERY: RefCell<Recovery> = const { RefCell::new(Recovery::new()) }; }
// Adresse der Oberfläche, für den Neuaufbau nach einem Absturz
#[cfg(target_env = "msvc")]
thread_local! { static URL: RefCell<String> = const { RefCell::new(String::new()) }; }
#[cfg(target_env = "msvc")]
thread_local! { static VIEW: RefCell<Option<webview2_com::Microsoft::Web::WebView2::Win32::ICoreWebView2Controller>> = const { RefCell::new(None) }; }

/// Das Tell-Symbol in Kantenlänge `size`: aus der Ressource `1 ICON` (MSVC-Build, `build.rs`), sonst aus dem eingebetteten
/// `assets/tell.ico` (GNU-Prüfbau ohne Ressourcen-Compiler). Nie das generische Windows-Symbol.
pub fn app_icon(size: i32) -> HICON {
    // SAFETY: Ressource Nummer 1 des eigenen Moduls bzw. Bilddaten aus dem eingebetteten ICO mit korrekter Länge.
    unsafe {
        let instance = windows_sys::Win32::System::LibraryLoader::GetModuleHandleW(null());
        let icon = LoadImageW(instance, std::ptr::without_provenance::<u16>(1), IMAGE_ICON, size, size, LR_DEFAULTCOLOR);
        if !icon.is_null() {
            return icon as HICON;
        }
        static ICO: &[u8] = include_bytes!("../../assets/tell.ico");
        match crate::ico::best_entry(ICO, size.max(16) as u32) {
            Some(data) => CreateIconFromResourceEx(data.as_ptr(), data.len() as u32, 1, 0x0003_0000, size, size, LR_DEFAULTCOLOR),
            None => null_mut(),
        }
    }
}

/// Titelleiste, Taskleiste und Alt+Tab: großes (32/48 px) und kleines (16/20 px) Symbol passend zur DPI des Fensters
pub(crate) fn set_window_icons(hwnd: HWND) {
    // SAFETY: Nachrichten an ein eigenes Fenster; die Symbole leben bis zum Prozessende (einmal je Fenster).
    unsafe {
        let dpi = windows_sys::Win32::UI::HiDpi::GetDpiForWindow(hwnd).max(96);
        let big = app_icon(windows_sys::Win32::UI::HiDpi::GetSystemMetricsForDpi(SM_CXICON, dpi));
        let small = app_icon(windows_sys::Win32::UI::HiDpi::GetSystemMetricsForDpi(SM_CXSMICON, dpi));
        if !big.is_null() {
            SendMessageW(hwnd, WM_SETICON, ICON_BIG as WPARAM, big as LPARAM);
        }
        if !small.is_null() {
            SendMessageW(hwnd, WM_SETICON, ICON_SMALL as WPARAM, small as LPARAM);
        }
    }
}

/// Dunkle Apps unter Windows? (`AppsUseLightTheme` = 0). Ist der Wert nicht lesbar, gilt dunkel wie die Voreinstellung von Tell.
fn system_apps_dark() -> bool {
    let mut value: u32 = 1;
    let mut size = std::mem::size_of::<u32>() as u32;
    // SAFETY: liest einen DWORD in einen lokalen Puffer passender Größe.
    let rc = unsafe {
        RegGetValueW(
            HKEY_CURRENT_USER,
            wide(r"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize").as_ptr(),
            wide("AppsUseLightTheme").as_ptr(),
            RRF_RT_REG_DWORD,
            null_mut(),
            (&mut value as *mut u32).cast(),
            &mut size,
        )
    };
    rc != 0 || value == 0
}

/// Ist die App gerade dunkel? Gewähltes Theme aus `windows-shell.json`, bei `system` die Windows-Einstellung.
fn dark_now() -> bool {
    let theme = HOME.get().map(|h| theme::read(h)).unwrap_or(Theme::System);
    theme.is_dark(system_apps_dark())
}

/// Titelleiste passend zum Theme: dunkle/helle Titelleiste (Windows 10 20H1+ und 11) und Mica als Titelleisten-Material (Windows 11
/// 22H2+). Alles fail-soft: Windows 10 kennt das Backdrop-Attribut nicht und behält die einfarbige Titelleiste; Windows 11 21H2 färbt
/// sie stattdessen in den Hintergrund der Oberfläche.
fn chrome(hwnd: HWND, dark: bool) {
    // SAFETY: Attribute eines eigenen Fensters, jeweils Zeiger auf einen lokalen Wert der angegebenen Größe.
    unsafe {
        let immersive = i32::from(dark);
        let size = std::mem::size_of::<i32>() as u32;
        // Attribut 19 hieß dasselbe in Windows-10-Vorabversionen (vor 20H1)
        if DwmSetWindowAttribute(hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE as u32, (&immersive as *const i32).cast(), size) < 0 {
            DwmSetWindowAttribute(hwnd, 19, (&immersive as *const i32).cast(), size);
        }
        let backdrop = DWMSBT_MAINWINDOW;
        let mica = DwmSetWindowAttribute(hwnd, DWMWA_SYSTEMBACKDROP_TYPE as u32, (&backdrop as *const i32).cast(), size) >= 0;
        // Mica trägt die Titelleiste selbst (Standardfarbe); ohne Mica die Farbe der Oberfläche, falls das System sie kennt
        let caption: u32 = if mica { 0xFFFF_FFFF } else { theme::colorref(theme::background(dark)) };
        DwmSetWindowAttribute(hwnd, DWMWA_CAPTION_COLOR as u32, (&caption as *const u32).cast(), 4);
    }
}

/// Neuer Klassenpinsel in der Farbe der Oberfläche; ersetzt und löscht den alten (nur im UI-Thread)
fn paint_background(hwnd: HWND, dark: bool) {
    // SAFETY: Pinsel gehört diesem Thread; der alte wird erst nach dem Austausch in der Klasse gelöscht.
    unsafe {
        let brush = CreateSolidBrush(theme::colorref(theme::background(dark)));
        if brush.is_null() {
            return;
        }
        SetClassLongPtrW(hwnd, GCLP_HBRBACKGROUND, brush as isize);
        BRUSH.with(|b| {
            let old = std::mem::replace(&mut *b.borrow_mut(), brush);
            if !old.is_null() {
                DeleteObject(old);
            }
        });
        InvalidateRect(hwnd, null(), 1);
    }
}

/// Erscheinungsbild neu anwenden: nach dem Speichern des Themes in der Oberfläche und wenn Windows zwischen hell und dunkel
/// wechselt (nur im UI-Thread, tut nichts ohne offenes Fenster).
pub fn apply_theme() {
    let hwnd = WINDOW.with(|w| *w.borrow());
    if hwnd.is_null() {
        return;
    }
    let dark = dark_now();
    chrome(hwnd, dark);
    paint_background(hwnd, dark);
    #[cfg(target_env = "msvc")]
    VIEW.with(|v| {
        if let Some(c) = v.borrow().as_ref() {
            web_background(c, dark);
        }
    });
}

/// Startfarbe von WebView2: ohne sie zeigt es bis zum ersten Paint der Seite weiß
#[cfg(target_env = "msvc")]
fn web_background(controller: &webview2_com::Microsoft::Web::WebView2::Win32::ICoreWebView2Controller, dark: bool) {
    use webview2_com::Microsoft::Web::WebView2::Win32::{ICoreWebView2Controller2, COREWEBVIEW2_COLOR};
    use windows::core::Interface;
    let (r, g, b) = theme::background(dark);
    // SAFETY: COM-Aufruf im UI-Thread auf dem Controller dieses Fensters. Ältere WebView2-Laufzeiten ohne Controller2 bleiben weiß.
    unsafe {
        if let Ok(c2) = controller.cast::<ICoreWebView2Controller2>() {
            let _ = c2.SetDefaultBackgroundColor(COREWEBVIEW2_COLOR { A: 255, R: r, G: g, B: b });
        }
    }
}

/// Oberfläche sichtbar oder schlafend: verborgen pausiert die Seite ihre Statusabfragen (`document.hidden`) und holt beim
/// Zeigen sofort den echten Stand. `focus`: die Seite bekommt die Tastatur, damit Esc und Kürzel sofort wirken (nur beim
/// Öffnen, Wiederherstellen und `WM_SETFOCUS`, nie in jedem `WM_SIZE`).
fn web_visible(visible: bool, focus: bool) {
    #[cfg(target_env = "msvc")]
    VIEW.with(|v| {
        if let Some(c) = v.borrow().as_ref() {
            use webview2_com::Microsoft::Web::WebView2::Win32::COREWEBVIEW2_MOVE_FOCUS_REASON_PROGRAMMATIC;
            // SAFETY: COM-Aufrufe im UI-Thread auf dem Controller dieses Fensters.
            unsafe {
                let _ = c.SetIsVisible(visible);
                if visible && focus {
                    let _ = c.MoveFocus(COREWEBVIEW2_MOVE_FOCUS_REASON_PROGRAMMATIC);
                }
            }
        }
    });
    #[cfg(not(target_env = "msvc"))]
    let _ = (visible, focus);
}

/// Tell-Fenster öffnen (oder nach vorn holen), mit `route` direkt auf einer Seite, etwa `#/einstellungen/allgemein`
pub fn open(url: &str, home: &Path, route: &str) {
    let _ = HOME.set(home.to_path_buf());
    let existing = WINDOW.with(|w| *w.borrow());
    if !existing.is_null() {
        #[cfg(target_env = "msvc")]
        if !route.is_empty() {
            VIEW.with(|v| {
                if let Some(web) = v.borrow().as_ref().and_then(|c| unsafe { c.CoreWebView2() }.ok()) {
                    // SAFETY: COM-Aufruf im UI-Thread auf der WebView dieses Fensters; die Zieladresse lebt bis nach dem Aufruf.
                    let _ = unsafe { web.Navigate(windows::core::PCWSTR(wide(&format!("{url}/{route}")).as_ptr())) };
                }
            });
        }
        // SAFETY: eigenes Fenster im UI-Thread. Minimiert wiederherstellen, sonst nur zeigen: SW_RESTORE würde ein
        // maximiert geschlossenes Fenster verkleinern.
        unsafe {
            ShowWindow(existing, if IsIconic(existing) != 0 { SW_RESTORE } else { SW_SHOW });
            SetForegroundWindow(existing);
        }
        MINIMIZED.with(|m| m.set(false));
        web_visible(true, true);
        return;
    }
    #[cfg(target_env = "msvc")]
    {
        // Selbst geöffnet: Das neue Fenster bekommt wieder einen automatischen Versuch
        RECOVERY.with(|r| *r.borrow_mut() = Recovery::new());
        if native(url, home, route, true).is_ok() {
            return;
        }
    }
    let _ = home;
    // Edge app mode, otherwise the default browser. No command interpreter.
    unsafe {
        let result = ShellExecuteW(
            null_mut(),
            wide("open").as_ptr(),
            wide("msedge.exe").as_ptr(),
            wide(&format!("--app={url}/{route}")).as_ptr(),
            null(),
            SW_SHOWNORMAL,
        );
        if result as isize <= 32 {
            ShellExecuteW(
                null_mut(),
                wide("open").as_ptr(),
                wide(&format!("{url}/{route}")).as_ptr(),
                null(),
                null(),
                SW_SHOWNORMAL,
            );
        }
    }
}
/// Äußere Fenstergröße zu einer Innenfläche in logischen Pixeln auf der DPI des Fensters (Rahmen und Titelleiste kommen dazu)
#[cfg(target_env = "msvc")]
unsafe fn outer_size(hwnd: HWND, (w, h): (i32, i32)) -> (i32, i32) {
    use windows_sys::Win32::UI::HiDpi::{AdjustWindowRectExForDpi, GetDpiForWindow};
    let dpi = GetDpiForWindow(hwnd).max(96);
    let mut r = RECT { left: 0, top: 0, right: theme::scale_px(w, dpi), bottom: theme::scale_px(h, dpi) };
    AdjustWindowRectExForDpi(&mut r, WS_OVERLAPPEDWINDOW, 0, 0, dpi);
    (r.right - r.left, r.bottom - r.top)
}

/// Arbeitsbereich (ohne Taskleiste) des Bildschirms, auf dem das Fenster liegt
#[cfg(target_env = "msvc")]
unsafe fn work_area(hwnd: HWND) -> Option<Rect> {
    use windows_sys::Win32::Graphics::Gdi::{GetMonitorInfoW, MonitorFromWindow, MONITORINFO, MONITOR_DEFAULTTONEAREST};
    let mut info: MONITORINFO = std::mem::zeroed();
    info.cbSize = std::mem::size_of::<MONITORINFO>() as u32;
    let known = GetMonitorInfoW(MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST), &mut info) != 0;
    let w = info.rcWork;
    known.then_some(Rect { left: w.left, top: w.top, right: w.right, bottom: w.bottom })
}

/// `ProcessFailed` als Nachricht an das eigene Fenster (`wparam` = Art): WebView2 verbietet, im Ereignis selbst eine neue
/// WebView anzulegen
#[cfg(target_env = "msvc")]
const WM_PROCESS_FAILED: u32 = WM_APP + 1;

#[cfg(target_env = "msvc")]
fn note(line: &str) {
    if let Some(home) = HOME.get() {
        super::log(home, line);
    }
}

/// Fenster und Controller verwerfen; das nächste `open` baut beides neu auf
#[cfg(target_env = "msvc")]
fn discard(hwnd: HWND) {
    let controller = VIEW.with(|v| v.borrow_mut().take());
    WINDOW.with(|w| *w.borrow_mut() = null_mut());
    MINIMIZED.with(|m| m.set(false));
    // SAFETY: eigenes Fenster und eigener Controller im UI-Thread; `CoUninitialize` gehört zum `CoInitializeEx` in `native`.
    unsafe {
        if let Some(c) = controller {
            let _ = c.Close(); // nach einem Browser-Absturz ist er schon zu
        }
        DestroyWindow(hwnd);
        windows::Win32::System::Com::CoUninitialize();
    }
}

/// Nach einem WebView2-Absturz: neu laden, neu aufbauen oder verwerfen (`webview_recovery`). Nur im UI-Thread.
#[cfg(target_env = "msvc")]
fn recover(hwnd: HWND, kind: i32) {
    // SAFETY: reine Abfragen auf dem eigenen Fenster.
    let showing = unsafe { IsWindowVisible(hwnd) != 0 && IsIconic(hwnd) == 0 };
    let action = RECOVERY.with(|r| r.borrow_mut().failed(Failure::from_kind(kind), showing, std::time::Instant::now()));
    note(&format!("WebView2-Prozess ausgefallen (Art {kind}): {action:?}"));
    match action {
        Action::Ignore => {}
        Action::Reload => {
            let web = VIEW.with(|v| v.borrow().as_ref().and_then(|c| unsafe { c.CoreWebView2() }.ok()));
            // SAFETY: COM-Aufruf im UI-Thread auf der WebView dieses Fensters.
            if !web.is_some_and(|web| unsafe { web.Reload() }.is_ok()) {
                note("Tell-Fenster ließ sich nicht neu laden, es wird verworfen");
                discard(hwnd);
            }
        }
        Action::Rebuild => {
            // SAFETY: reine Abfrage.
            let active = unsafe { GetForegroundWindow() } == hwnd;
            discard(hwnd);
            let (url, home) = (URL.with(|u| u.borrow().clone()), HOME.get());
            if let Some(Err(e)) = home.map(|home| native(&url, home, "", active)) {
                note(&format!("Tell-Fenster ließ sich nicht neu aufbauen: {e}"));
            }
        }
        Action::Discard => discard(hwnd),
    }
}

#[cfg(target_env = "msvc")]
unsafe extern "system" fn proc(hwnd: HWND, msg: u32, w: WPARAM, l: LPARAM) -> LRESULT {
    match msg {
        WM_GETMINMAXINFO => {
            if l == 0 {
                return 0;
            }
            let info = &mut *(l as *mut MINMAXINFO);
            let (mut mw, mut mh) = outer_size(hwnd, theme::WINDOW_MIN_CLIENT);
            // Sonst zöge Windows das Fenster auf kleinen Bildschirmen wieder unter die Taskleiste
            if let Some(work) = work_area(hwnd) {
                (mw, mh) = (mw.min(work.width()), mh.min(work.height()));
            }
            info.ptMinTrackSize = POINT { x: mw, y: mh };
            0
        }
        WM_DPICHANGED => {
            // Windows schlägt die neue Größe für den anderen Bildschirm vor
            if l == 0 {
                return 0;
            }
            let r = &*(l as *const RECT);
            SetWindowPos(hwnd, null_mut(), r.left, r.top, r.right - r.left, r.bottom - r.top, SWP_NOZORDER | SWP_NOACTIVATE);
            0
        }
        WM_PROCESS_FAILED => {
            recover(hwnd, w as i32);
            0
        }
        WM_CLOSE => {
            ShowWindow(hwnd, SW_HIDE);
            web_visible(false, false);
            0
        }
        WM_SETFOCUS => {
            if IsWindowVisible(hwnd) != 0 && IsIconic(hwnd) == 0 {
                web_visible(true, true);
            }
            0
        }
        WM_MOVE => {
            VIEW.with(|v| {
                if let Some(c) = v.borrow().as_ref() {
                    let _ = c.NotifyParentWindowPositionChanged();
                }
            });
            0
        }
        WM_SIZE => {
            if w == SIZE_MINIMIZED as WPARAM {
                MINIMIZED.with(|m| m.set(true));
                web_visible(false, false);
                return 0;
            }
            VIEW.with(|v| {
                if let Some(c) = v.borrow().as_ref() {
                    let mut r: RECT = std::mem::zeroed();
                    GetClientRect(hwnd, &mut r);
                    let _ = c.SetBounds(windows::Win32::Foundation::RECT {
                        left: r.left,
                        top: r.top,
                        right: r.right,
                        bottom: r.bottom,
                    });
                }
            });
            let restored = MINIMIZED.with(|m| m.replace(false));
            if IsWindowVisible(hwnd) != 0 {
                web_visible(true, restored);
            }
            0
        }
        _ => DefWindowProcW(hwnd, msg, w, l),
    }
}
/// `activate`: nach vorn holen. Ein Neuaufbau im Hintergrund nimmt der App, in die gerade diktiert wird, nicht den Fokus.
#[cfg(target_env = "msvc")]
fn native(url: &str, home: &Path, route: &str, activate: bool) -> Result<(), Box<dyn std::error::Error>> {
    use std::sync::mpsc::channel;
    use webview2_com::{
        CreateCoreWebView2ControllerCompletedHandler,
        CreateCoreWebView2EnvironmentCompletedHandler, Microsoft::Web::WebView2::Win32::*,
        NavigationCompletedEventHandler, NavigationStartingEventHandler, NewWindowRequestedEventHandler, ProcessFailedEventHandler,
    };
    use windows::core::PCWSTR;
    use windows::Win32::{
        Foundation::HWND as WinHwnd,
        System::Com::{CoInitializeEx, COINIT_APARTMENTTHREADED},
    };
    unsafe {
        CoInitializeEx(None, COINIT_APARTMENTTHREADED).ok()?;
        let class = wide("TellAppWindow");
        let instance = GetModuleHandleW(null());
        let mut wc: WNDCLASSW = std::mem::zeroed();
        wc.hInstance = instance;
        wc.lpfnWndProc = Some(proc);
        wc.lpszClassName = class.as_ptr();
        wc.hIcon = app_icon(GetSystemMetrics(SM_CXICON));
        // Fensterhintergrund in der Farbe der Oberfläche, damit vor dem ersten Paint nichts Weißes aufblitzt
        let dark = dark_now();
        wc.hbrBackground = CreateSolidBrush(theme::colorref(theme::background(dark)));
        let first = RegisterClassW(&wc) != 0;
        if first {
            BRUSH.with(|b| *b.borrow_mut() = wc.hbrBackground);
        } else {
            DeleteObject(wc.hbrBackground); // Neuaufbau: Die Klasse steht schon und behält ihren Pinsel
        }
        let hwnd = CreateWindowExW(
            0,
            class.as_ptr(),
            wide("Tell").as_ptr(),
            WS_OVERLAPPEDWINDOW,
            CW_USEDEFAULT,
            CW_USEDEFAULT,
            theme::WINDOW_CLIENT.0,
            theme::WINDOW_CLIENT.1,
            null_mut(),
            null_mut(),
            instance,
            null(),
        );
        if hwnd.is_null() {
            return Err(std::io::Error::last_os_error().into());
        }
        WINDOW.with(|w| *w.borrow_mut() = hwnd);
        // Erst jetzt ist der Bildschirm (und seine DPI) bekannt: 820 × 600 logische Pixel Innenfläche wie Tell macOS
        let (ow, oh) = outer_size(hwnd, theme::WINDOW_CLIENT);
        match work_area(hwnd).map(|work| theme::place_window(work, (ow, oh))) {
            Some(r) => SetWindowPos(hwnd, null_mut(), r.left, r.top, r.width(), r.height(), SWP_NOZORDER | SWP_NOACTIVATE),
            None => SetWindowPos(hwnd, null_mut(), 0, 0, ow, oh, SWP_NOMOVE | SWP_NOZORDER | SWP_NOACTIVATE),
        };
        set_window_icons(hwnd);
        chrome(hwnd, dark);
        if !first {
            paint_background(hwnd, dark); // das Theme kann ohne Fenster gewechselt haben
        }
        let result = (|| -> Result<(), Box<dyn std::error::Error>> {
            let (tx, rx) = channel();
            let profile = wide(&home.join("webview").to_string_lossy());
            CreateCoreWebView2EnvironmentCompletedHandler::wait_for_async_operation(
                Box::new(move |handler| {
                    CreateCoreWebView2EnvironmentWithOptions(
                        PCWSTR::null(),
                        PCWSTR(profile.as_ptr()),
                        None,
                        &handler,
                    )
                    .map_err(webview2_com::Error::WindowsError)
                }),
                Box::new(move |code, env| {
                    code?;
                    let _ = tx.send(env);
                    Ok(())
                }),
            )?;
            let env = rx.recv()?.ok_or("Missing WebView2 environment")?;
            let (tx, rx) = channel();
            let parent = WinHwnd(hwnd);
            CreateCoreWebView2ControllerCompletedHandler::wait_for_async_operation(
                Box::new(move |handler| {
                    env.CreateCoreWebView2Controller(parent, &handler)
                        .map_err(webview2_com::Error::WindowsError)
                }),
                Box::new(move |code, controller| {
                    code?;
                    let _ = tx.send(controller);
                    Ok(())
                }),
            )?;
            let controller = rx.recv()?.ok_or("Missing WebView2 controller")?;
            web_background(&controller, dark);
            let web = controller.CoreWebView2()?;
            let settings = web.Settings()?;
            settings.SetAreDevToolsEnabled(false)?;
            settings.SetAreDefaultContextMenusEnabled(false)?;
            // Sonst zeigt Edge unten links die Adresse unter dem Mauszeiger, samt Sitzungs-Token
            settings.SetIsStatusBarEnabled(false)?;
            let allowed = format!("{url}/");
            let mut event = 0i64;
            web.add_NavigationStarting(
                &NavigationStartingEventHandler::create(Box::new(move |_, args| {
                    if let Some(args) = args {
                        let mut uri = windows::core::PWSTR::null();
                        args.Uri(&mut uri)?;
                        let value = uri.to_string().unwrap_or_default();
                        windows::Win32::System::Com::CoTaskMemFree(Some(uri.0.cast()));
                        if !value.starts_with(&allowed) {
                            args.SetCancel(true)?;
                        }
                    }
                    Ok(())
                })),
                &mut event,
            )?;
            web.add_NewWindowRequested(
                &NewWindowRequestedEventHandler::create(Box::new(|_, args| {
                    if let Some(args) = args {
                        args.SetHandled(true)?;
                    }
                    Ok(())
                })),
                &mut event,
            )?;
            let window = hwnd as isize;
            web.add_ProcessFailed(
                &ProcessFailedEventHandler::create(Box::new(move |_, args| {
                    if let Some(args) = args {
                        let mut kind = COREWEBVIEW2_PROCESS_FAILED_KIND::default();
                        args.ProcessFailedKind(&mut kind)?;
                        PostMessageW(window as HWND, WM_PROCESS_FAILED, kind.0 as WPARAM, 0);
                    }
                    Ok(())
                })),
                &mut event,
            )?;
            web.add_NavigationCompleted(
                &NavigationCompletedEventHandler::create(Box::new(|_, args| {
                    if let Some(args) = args {
                        let mut ok = windows::core::BOOL::default();
                        args.IsSuccess(&mut ok)?;
                        if ok.as_bool() {
                            RECOVERY.with(|r| r.borrow_mut().loaded());
                        }
                    }
                    Ok(())
                })),
                &mut event,
            )?;
            let mut r: RECT = std::mem::zeroed();
            GetClientRect(hwnd, &mut r);
            controller.SetBounds(windows::Win32::Foundation::RECT {
                left: r.left,
                top: r.top,
                right: r.right,
                bottom: r.bottom,
            })?;
            controller.SetIsVisible(true)?;
            web.Navigate(PCWSTR(wide(&format!("{url}/{route}")).as_ptr()))?;
            VIEW.with(|v| *v.borrow_mut() = Some(controller));
            Ok(())
        })();
        if result.is_err() {
            WINDOW.with(|w| *w.borrow_mut() = null_mut());
            DestroyWindow(hwnd);
            windows::Win32::System::Com::CoUninitialize();
            return result;
        }
        URL.with(|u| *u.borrow_mut() = url.to_string());
        ShowWindow(hwnd, if activate { SW_SHOW } else { SW_SHOWNOACTIVATE });
        if activate {
            SetForegroundWindow(hwnd);
        }
        Ok(())
    }
}
