//! App window lives on the tray STA. Closing hides it; the RPC server stays alive.
use super::wide;
use std::{
    cell::RefCell,
    path::Path,
    ptr::{null, null_mut},
};
use windows_sys::Win32::{
    Foundation::*,
    UI::{Shell::ShellExecuteW, WindowsAndMessaging::*},
};

#[cfg(target_env = "msvc")]
use windows_sys::Win32::{Graphics::Dwm::*, System::LibraryLoader::GetModuleHandleW};

thread_local! { static WINDOW: RefCell<HWND> = const { RefCell::new(null_mut()) }; }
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

pub fn open(url: &str, home: &Path) {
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
        let dark = 1i32;
        DwmSetWindowAttribute(
            hwnd,
            DWMWA_USE_IMMERSIVE_DARK_MODE as u32,
            (&dark as *const i32).cast(),
            4,
        );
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
