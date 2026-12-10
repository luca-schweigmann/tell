//! App window lives on the tray STA. Closing hides it; the RPC server stays alive.
use super::wide;
use crate::theme::{self, Theme};
use std::{
    cell::RefCell,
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
use windows_sys::Win32::System::LibraryLoader::GetModuleHandleW;

/// Datenordner (für das gespeicherte Theme); gesetzt beim ersten `open`
static HOME: OnceLock<PathBuf> = OnceLock::new();

thread_local! { static WINDOW: RefCell<HWND> = const { RefCell::new(null_mut()) }; }
// Hintergrundpinsel der Fensterklasse in der aktuellen Theme-Farbe (wird bei Theme-Wechsel ersetzt und freigegeben)
thread_local! { static BRUSH: RefCell<HBRUSH> = const { RefCell::new(null_mut()) }; }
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

pub fn open(url: &str, home: &Path) {
    let _ = HOME.set(home.to_path_buf());
    let existing = WINDOW.with(|w| *w.borrow());
    if !existing.is_null() {
        unsafe {
            ShowWindow(existing, SW_RESTORE);
            SetForegroundWindow(existing);
        }
        return;
    }
    #[cfg(target_env = "msvc")]
    if native(url, home).is_ok() {
        return;
    }
    let _ = home;
    // Edge app mode, otherwise the default browser. No command interpreter.
    unsafe {
        let result = ShellExecuteW(
            null_mut(),
            wide("open").as_ptr(),
            wide("msedge.exe").as_ptr(),
            wide(&format!("--app={url}/")).as_ptr(),
            null(),
            SW_SHOWNORMAL,
        );
        if result as isize <= 32 {
            ShellExecuteW(
                null_mut(),
                wide("open").as_ptr(),
                wide(&format!("{url}/")).as_ptr(),
                null(),
                null(),
                SW_SHOWNORMAL,
            );
        }
    }
}
#[cfg(target_env = "msvc")]
unsafe extern "system" fn proc(hwnd: HWND, msg: u32, w: WPARAM, l: LPARAM) -> LRESULT {
    match msg {
        WM_CLOSE => {
            ShowWindow(hwnd, SW_HIDE);
            0
        }
        WM_SIZE => {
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
            0
        }
        _ => DefWindowProcW(hwnd, msg, w, l),
    }
}
#[cfg(target_env = "msvc")]
fn native(url: &str, home: &Path) -> Result<(), Box<dyn std::error::Error>> {
    use std::sync::mpsc::channel;
    use webview2_com::{
        CreateCoreWebView2ControllerCompletedHandler,
        CreateCoreWebView2EnvironmentCompletedHandler, Microsoft::Web::WebView2::Win32::*,
        NavigationStartingEventHandler, NewWindowRequestedEventHandler,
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
        BRUSH.with(|b| *b.borrow_mut() = wc.hbrBackground);
        RegisterClassW(&wc);
        let hwnd = CreateWindowExW(
            0,
            class.as_ptr(),
            wide("Tell").as_ptr(),
            WS_OVERLAPPEDWINDOW,
            CW_USEDEFAULT,
            CW_USEDEFAULT,
            1120,
            740,
            null_mut(),
            null_mut(),
            instance,
            null(),
        );
        if hwnd.is_null() {
            return Err(std::io::Error::last_os_error().into());
        }
        WINDOW.with(|w| *w.borrow_mut() = hwnd);
        set_window_icons(hwnd);
        chrome(hwnd, dark);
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
            let mut r: RECT = std::mem::zeroed();
            GetClientRect(hwnd, &mut r);
            controller.SetBounds(windows::Win32::Foundation::RECT {
                left: r.left,
                top: r.top,
                right: r.right,
                bottom: r.bottom,
            })?;
            controller.SetIsVisible(true)?;
            web.Navigate(PCWSTR(wide(&format!("{url}/")).as_ptr()))?;
            VIEW.with(|v| *v.borrow_mut() = Some(controller));
            Ok(())
        })();
        if result.is_err() {
            WINDOW.with(|w| *w.borrow_mut() = null_mut());
            DestroyWindow(hwnd);
            windows::Win32::System::Com::CoUninitialize();
            return result;
        }
        ShowWindow(hwnd, SW_SHOW);
        SetForegroundWindow(hwnd);
        Ok(())
    }
}
