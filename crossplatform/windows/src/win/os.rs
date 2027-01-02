//! Echtes Windows hinter `InsertOs`: Vordergrundfenster, Integritätsstufen, Zwischenablage, `SendInput`.

use super::wide;
use crate::clipboard_restore::{restore_with_retry, BUSY};
use crate::session::{secure_lock, FieldProbe, Lock, UiaProbe};
use crate::insert::{plain_text_only_marked, uipi_blocks, ClipboardContent, ClipboardToken, InsertOs, WindowId};
use std::cell::Cell;
use std::sync::atomic::{AtomicIsize, AtomicU32, Ordering};
use std::time::Duration;
use tell_core::platform::windows::{send_keys, KeyStep, WindowsInjector, MODIFIER_VKS, PASTE_STEPS};
use tell_core::platform::TextInjector;
use windows_sys::Win32::Foundation::{CloseHandle, GlobalFree, HANDLE, HGLOBAL, HWND};
use windows_sys::Win32::Security::{GetSidSubAuthority, GetSidSubAuthorityCount, GetTokenInformation, TokenIntegrityLevel, TOKEN_MANDATORY_LABEL, TOKEN_QUERY};
use windows_sys::Win32::System::DataExchange::{
    CloseClipboard, CountClipboardFormats, EmptyClipboard, EnumClipboardFormats, GetClipboardData, GetClipboardSequenceNumber, OpenClipboard,
    RegisterClipboardFormatW, SetClipboardData,
};
use windows_sys::Win32::System::Memory::{GlobalAlloc, GlobalLock, GlobalSize, GlobalUnlock, GMEM_MOVEABLE};
use windows_sys::Win32::System::Ole::CF_UNICODETEXT;
use windows_sys::Win32::System::Threading::{GetCurrentProcess, OpenProcess, OpenProcessToken, PROCESS_QUERY_LIMITED_INFORMATION};
use windows_sys::Win32::UI::Input::KeyboardAndMouse::GetAsyncKeyState;
use windows_sys::Win32::UI::WindowsAndMessaging::{
    CreateWindowExW, DispatchMessageW, GetClassNameW, GetForegroundWindow, GetGUIThreadInfo, GetWindowLongPtrW, GetWindowThreadProcessId,
    PeekMessageW, SendMessageTimeoutW, ES_PASSWORD, GUITHREADINFO, GWL_STYLE, HWND_MESSAGE, MSG, PM_REMOVE, SMTO_ABORTIFHUNG, SMTO_BLOCK,
};

/// Mandatory-Label-RID ab der ein Prozess erhöht läuft (`SECURITY_MANDATORY_HIGH_RID`)
pub const HIGH_INTEGRITY: u32 = 0x3000;

fn token_integrity(process: HANDLE) -> Option<u32> {
    // SAFETY: gültige Handles, Puffer groß genug für TOKEN_MANDATORY_LABEL samt SID; alle Handles werden geschlossen.
    unsafe {
        let mut token: HANDLE = std::ptr::null_mut();
        if OpenProcessToken(process, TOKEN_QUERY, &mut token) == 0 {
            return None;
        }
        let mut buf = [0u64; 16];
        let mut len = 0u32;
        let ok = GetTokenInformation(token, TokenIntegrityLevel, buf.as_mut_ptr().cast(), std::mem::size_of_val(&buf) as u32, &mut len);
        CloseHandle(token);
        if ok == 0 {
            return None;
        }
        let sid = (*(buf.as_ptr() as *const TOKEN_MANDATORY_LABEL)).Label.Sid;
        let count = *GetSidSubAuthorityCount(sid);
        (count > 0).then(|| *GetSidSubAuthority(sid, count as u32 - 1))
    }
}

pub fn own_integrity() -> Option<u32> {
    // SAFETY: das Pseudo-Handle des eigenen Prozesses ist immer gültig und muss nicht geschlossen werden.
    token_integrity(unsafe { GetCurrentProcess() })
}

fn window_integrity(window: WindowId) -> Option<u32> {
    // SAFETY: ein ungültiges Fenster liefert PID 0, ein gesperrter Prozess ein Null-Handle; beides wird abgefangen.
    unsafe {
        let mut pid = 0u32;
        GetWindowThreadProcessId(window as _, &mut pid);
        if pid == 0 {
            return None;
        }
        let process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid);
        if process.is_null() {
            return None;
        }
        let level = token_integrity(process);
        CloseHandle(process);
        level
    }
}

/// Voller EXE-Pfad des Prozesses hinter einem Fenster (`C:\\…\\slack.exe`), z. B. für App-Name und Icon im Verlauf
pub fn window_exe(window: WindowId) -> Option<String> {
    use windows_sys::Win32::System::Threading::{QueryFullProcessImageNameW, PROCESS_NAME_WIN32};
    // SAFETY: ein ungültiges Fenster liefert PID 0, ein gesperrter Prozess ein Null-Handle; das Handle wird geschlossen.
    unsafe {
        let mut pid = 0u32;
        GetWindowThreadProcessId(window as _, &mut pid);
        if pid == 0 {
            return None;
        }
        let process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid);
        if process.is_null() {
            return None;
        }
        let mut buf = vec![0u16; 1024];
        let mut size = buf.len() as u32;
        let ok = QueryFullProcessImageNameW(process, PROCESS_NAME_WIN32, buf.as_mut_ptr(), &mut size);
        CloseHandle(process);
        (ok != 0 && size > 0).then(|| String::from_utf16_lossy(&buf[..size as usize]))
    }
}

/// Fenster, dem die Zwischenablage gehört, solange Tell sie hält. In der Tray-App ist es das Hauptfenster, dessen
/// Nachrichtenschleife immer läuft.
static OWNER: AtomicIsize = AtomicIsize::new(0);

pub fn set_clipboard_owner(window: WindowId) {
    OWNER.store(window, Ordering::Relaxed);
}

thread_local! {
    /// Ohne Tray-App (CLI, Selbsttest): ein unsichtbares Nachrichtenfenster je Thread
    static CLI_OWNER: Cell<isize> = const { Cell::new(0) };
}

struct Clipboard {
    own_queue: bool,
}

impl Clipboard {
    /// `EmptyClipboard` macht das Fenster zum Besitzer, mit dem geöffnet wurde. Ohne Fenster bliebe der Besitzer leer und
    /// `SetClipboardData` verstieße gegen den Vertrag der Zwischenablage, darum wird nie mit einem Null-Handle geöffnet.
    fn owner() -> Option<(HWND, bool)> {
        let shared = OWNER.load(Ordering::Relaxed);
        if shared != 0 {
            return Some((shared as HWND, false));
        }
        let window = CLI_OWNER.with(|cell| {
            if cell.get() == 0 {
                // SAFETY: Nachrichtenfenster der vordefinierten Klasse „STATIC“; es lebt bis zum Ende des Threads.
                let created = unsafe {
                    CreateWindowExW(0, wide("STATIC").as_ptr(), wide("Tell Zwischenablage").as_ptr(), 0, 0, 0, 0, 0, HWND_MESSAGE, std::ptr::null_mut(), std::ptr::null_mut(), std::ptr::null())
                };
                cell.set(created as isize);
            }
            cell.get()
        });
        (window != 0).then_some((window as HWND, true))
    }

    /// Die Zwischenablage gehört kurzzeitig oft einer anderen App; ein paar kurze Versuche reichen in der Praxis.
    fn open() -> Option<Clipboard> {
        let (window, own_queue) = Self::owner()?;
        for _ in 0..10 {
            // SAFETY: gültiges Besitzerfenster; geschlossen wird in `Drop`.
            if unsafe { OpenClipboard(window) } != 0 {
                return Some(Clipboard { own_queue });
            }
            std::thread::sleep(Duration::from_millis(15));
        }
        None
    }

    fn formats(&self) -> Vec<u32> {
        let mut all = Vec::new();
        let mut format = 0;
        loop {
            // SAFETY: Zwischenablage ist offen.
            format = unsafe { EnumClipboardFormats(format) };
            if format == 0 {
                return all;
            }
            all.push(format);
        }
    }

    fn bytes(&self, format: u32) -> Option<Vec<u8>> {
        // SAFETY: Zwischenablage ist offen; der Speicher gehört ihr und wird nur kopiert, solange er gesperrt ist.
        unsafe {
            let mem = GetClipboardData(format);
            if mem.is_null() {
                return None;
            }
            let p = GlobalLock(mem) as *const u8;
            if p.is_null() {
                return None;
            }
            let copy = std::slice::from_raw_parts(p, GlobalSize(mem)).to_vec();
            GlobalUnlock(mem);
            Some(copy)
        }
    }

    fn text(&self) -> Option<String> {
        let bytes = self.bytes(CF_UNICODETEXT as u32)?;
        let units: Vec<u16> = bytes.chunks_exact(2).map(|b| u16::from_le_bytes([b[0], b[1]])).take_while(|u| *u != 0).collect();
        Some(String::from_utf16_lossy(&units))
    }

    /// Marke des Schreibvorgangs, der gerade in der Zwischenablage liegt (`None` = nicht von Tell)
    fn mark(&self) -> Option<u32> {
        let bytes = self.bytes(mark_format())?;
        Some(u32::from_le_bytes(bytes.get(..4)?.try_into().ok()?))
    }

    fn sequence(&self) -> u32 {
        // SAFETY: reine Abfrage; solange die Zwischenablage offen ist, kann niemand anderes sie ändern.
        unsafe { GetClipboardSequenceNumber() }
    }
}

impl Drop for Clipboard {
    fn drop(&mut self) {
        // SAFETY: nur nach erfolgreichem `OpenClipboard` erzeugt. Das Nachrichtenfenster eines CLI-Threads hat keine
        // Schleife, darum werden seine Nachrichten (z. B. WM_DESTROYCLIPBOARD) hier abgeholt.
        unsafe {
            CloseClipboard();
            if self.own_queue {
                let mut msg: MSG = std::mem::zeroed();
                while PeekMessageW(&mut msg, std::ptr::null_mut(), 0, 0, PM_REMOVE) != 0 {
                    DispatchMessageW(&msg);
                }
            }
        }
    }
}

fn registered(name: &str) -> u32 {
    // SAFETY: nullterminierter Name; derselbe Name liefert systemweit dieselbe Nummer.
    unsafe { RegisterClipboardFormatW(wide(name).as_ptr()) }
}

/// Eigenes Format mit der Marke des Schreibvorgangs. Jede andere App leert die Zwischenablage beim Kopieren und entfernt
/// es damit; so lässt sich bei geöffneter Zwischenablage sicher erkennen, ob dort noch Tells Text liegt.
fn mark_format() -> u32 {
    registered("Tell.ClipboardWrite")
}

/// Halten einen nur kurz geparkten Text aus Win+V-Verlauf und Cloud-Zwischenablage heraus
fn transient_formats() -> [(u32, Vec<u8>); 3] {
    [
        (registered("ExcludeClipboardContentFromMonitorProcessing"), vec![0]),
        (registered("CanIncludeInClipboardHistory"), 0u32.to_le_bytes().to_vec()),
        (registered("CanUploadToCloudClipboard"), 0u32.to_le_bytes().to_vec()),
    ]
}

/// Datenschutzformate, die Tell bei seinem transienten Text neben die Marke legt. Sie zählen nur mit Tells Marke als „eigen“:
/// setzt eine andere App sie (Passwortmanager), ist der Inhalt geschützt und Tell fasst ihn nicht an.
fn exclusion_formats() -> Vec<u32> {
    transient_formats().into_iter().map(|(f, _)| f).collect()
}

fn next_mark() -> u32 {
    static COUNTER: AtomicU32 = AtomicU32::new(0);
    let nanos = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.subsec_nanos()).unwrap_or(0);
    (std::process::id().wrapping_mul(0x9E37_79B1) ^ nanos).wrapping_add(COUNTER.fetch_add(1, Ordering::Relaxed)) | 1
}

/// Bewegliches globales Speicherobjekt, das wieder freigegeben wird, solange die Zwischenablage es nicht übernommen hat
struct Global(HGLOBAL);

impl Global {
    fn new(bytes: &[u8]) -> Option<Global> {
        // SAFETY: der Speicher ist mindestens `bytes.len()` groß und während des Kopierens gesperrt.
        unsafe {
            let mem = GlobalAlloc(GMEM_MOVEABLE, bytes.len().max(1));
            if mem.is_null() {
                return None;
            }
            let global = Global(mem);
            let p = GlobalLock(mem) as *mut u8;
            if p.is_null() {
                return None;
            }
            std::ptr::copy_nonoverlapping(bytes.as_ptr(), p, bytes.len());
            GlobalUnlock(mem);
            Some(global)
        }
    }

    /// Nach Erfolg gehört der Speicher der Zwischenablage.
    fn give(self, _open: &Clipboard, format: u32) -> bool {
        // SAFETY: Zwischenablage ist offen und wurde von diesem Thread geleert.
        let taken = !unsafe { SetClipboardData(format, self.0) }.is_null();
        if taken {
            std::mem::forget(self);
        }
        taken
    }
}

impl Drop for Global {
    fn drop(&mut self) {
        // SAFETY: nur Speicher, den die Zwischenablage nicht übernommen hat.
        unsafe {
            GlobalFree(self.0);
        }
    }
}

/// Bedingung, unter der Tell die Zwischenablage anfasst; geprüft bei geöffneter Zwischenablage
enum Only {
    Always,
    /// Seit dem Lesen mit dieser Sequenznummer hat niemand etwas geändert
    Unchanged(u32),
    /// Dort liegt noch exakt der eigene Schreibvorgang (Marke und Sequenznummer stimmen beide überein)
    StillOurs(ClipboardToken),
}

/// Inhalt ersetzen (`None` = leeren). Alles, was hineinkommt, ist fertig angelegt, bevor die Zwischenablage geleert wird;
/// scheitert etwas davor, bleibt der alte Inhalt stehen. `Ok(None)`: Bedingung nicht erfüllt, nichts angefasst.
fn replace(text: Option<&str>, transient: bool, only: Only) -> Result<Option<ClipboardToken>, String> {
    let mark = next_mark();
    let mut extras = Vec::new();
    let mut body = None;
    if let Some(text) = text {
        let no_memory = || "Windows hat keinen Speicher für die Zwischenablage geliefert.".to_string();
        let units = wide(text);
        let bytes: Vec<u8> = units.iter().flat_map(|u| u.to_le_bytes()).collect();
        body = Some(Global::new(&bytes).ok_or_else(no_memory)?);
        extras.push((mark_format(), Global::new(&mark.to_le_bytes()).ok_or_else(no_memory)?));
        if transient {
            for (format, bytes) in transient_formats() {
                extras.push((format, Global::new(&bytes).ok_or_else(no_memory)?));
            }
        }
    }
    let open = Clipboard::open().ok_or(BUSY)?;
    let allowed = match only {
        Only::Always => true,
        Only::Unchanged(seen) => open.sequence() == seen,
        Only::StillOurs(ours) => open.mark() == Some(ours.mark) && open.sequence() == ours.sequence,
    };
    if !allowed {
        return Ok(None);
    }
    // SAFETY: Zwischenablage ist mit Besitzerfenster offen.
    if unsafe { EmptyClipboard() } == 0 {
        return Err("Windows hat die Zwischenablage nicht freigegeben.".into());
    }
    if let Some(body) = body {
        if !body.give(&open, CF_UNICODETEXT as u32) {
            return Err("Windows hat den Text für die Zwischenablage nicht angenommen.".into());
        }
        for (format, global) in extras {
            global.give(&open, format);
        }
    }
    // Erst nach CloseClipboard() ablesen: Windows/Wine erzeugen beim Schließen die abgeleiteten Textformate
    // (CF_TEXT/CF_OEMTEXT/CF_LOCALE) und zählen dabei die Sequenznummer weiter.
    drop(open);
    // SAFETY: reine Abfrage der aktuellen Sequenznummer.
    let sequence = unsafe { GetClipboardSequenceNumber() };
    Ok(Some(ClipboardToken { mark, sequence }))
}

/// Edit-Control-Nachricht für das Passwortzeichen (`EM_GETPASSWORDCHAR`)
const EM_GETPASSWORDCHAR: u32 = 0x00D2;

/// Ist `hwnd` ein Passwortfeld? Prüft das Fenster-Style (`ES_PASSWORD`) und fragt bei Edit-/RichEdit-Fenstern
/// mit Zeitlimit nach dem Passwortzeichen (`EM_GETPASSWORDCHAR`). Niemals blockierend, ungültige Handles sicher ignorieren.
fn password_control(hwnd: HWND) -> bool {
    if hwnd.is_null() {
        return false;
    }
    // SAFETY: reine Abfrage; ungültige oder zerstörte Fenster liefern 0/null.
    unsafe {
        let style = GetWindowLongPtrW(hwnd, GWL_STYLE);
        if (style as i32) & ES_PASSWORD != 0 {
            return true;
        }
        let mut class = [0u16; 128];
        let n = GetClassNameW(hwnd, class.as_mut_ptr(), class.len() as i32);
        if n <= 0 {
            return false;
        }
        let name = String::from_utf16_lossy(&class[..n as usize]).to_ascii_lowercase();
        if !name.contains("edit") && !name.contains("richedit") {
            return false;
        }
        let mut result: usize = 0;
        let ok = SendMessageTimeoutW(
            hwnd,
            EM_GETPASSWORDCHAR,
            0,
            0,
            SMTO_ABORTIFHUNG | SMTO_BLOCK,
            80,
            &mut result,
        );
        ok != 0 && result != 0
    }
}

// MARK: Sicherer Kontext (Passwortfelder, ausgeschlossene Apps, Sicherer Desktop)

/// `Some(true)`, wenn die Eingabe auf einem anderen als dem normalen Desktop liegt (UAC-Abfrage, Anmeldung, Sperrbildschirm);
/// `None`, wenn sich das nicht feststellen lässt
pub fn secure_desktop() -> Option<bool> {
    use windows_sys::Win32::System::StationsAndDesktops::{CloseDesktop, GetUserObjectInformationW, OpenInputDesktop, DESKTOP_READOBJECTS, UOI_NAME};
    // SAFETY: Handle wird nur gelesen und sofort geschlossen; der Puffer hat die übergebene Größe.
    unsafe {
        let desk = OpenInputDesktop(0, 0, DESKTOP_READOBJECTS);
        if desk.is_null() {
            // Auf den Winlogon-Desktop kommt ein normaler Prozess nicht: genau das ist der sichere Desktop
            return Some(true);
        }
        let mut name = [0u16; 64];
        let mut needed = 0u32;
        let ok = GetUserObjectInformationW(desk, UOI_NAME, name.as_mut_ptr().cast(), (name.len() * 2) as u32, &mut needed);
        CloseDesktop(desk);
        if ok == 0 {
            return None;
        }
        let len = name.iter().position(|&c| c == 0).unwrap_or(name.len());
        Some(!String::from_utf16_lossy(&name[..len]).eq_ignore_ascii_case("Default"))
    }
}

/// Alles außer UIA (schnell, Win32): für den Hotkey-Thread, der die UIA-Antwort asynchron nachholt
pub fn quick_probe(target: Option<WindowId>, cfg: &tell_core::config::Config) -> FieldProbe {
    let window = target.or_else(|| WinOs.foreground());
    FieldProbe {
        secure_desktop: secure_desktop(),
        // Programm nicht lesbar, aber Ausschlussliste aktiv: fail-closed gesperrt (auch keine Bildschirm-Begriffe)
        excluded: window.is_some_and(|w| tell_core::config::profiles::is_excluded_window(cfg, window_exe(w).as_deref())),
        win32_password: window.is_some_and(|w| WinOs.is_password_field(w)),
        uia: UiaProbe::NotAsked,
    }
}

/// Grund, warum gerade nicht diktiert oder eingefügt werden darf (fail-closed). Wartet höchstens `uia::FOCUS_TIMEOUT`.
pub fn secure_context_reason(target: Option<WindowId>, cfg: &tell_core::config::Config) -> Option<Lock> {
    let mut probe = quick_probe(target, cfg);
    if let Some(lock) = secure_lock(&probe) {
        return Some(lock);
    }
    probe.uia = super::uia::focused(super::uia::FOCUS_TIMEOUT).map(UiaProbe::Field).unwrap_or(UiaProbe::Failed);
    secure_lock(&probe)
}

/// Passwortfeld, ausgeschlossene App, Sicherer Desktop oder nicht prüfbar: dann kein Diktat, kein Einfügen, kein Lernen
pub fn is_secure_context(cfg: &tell_core::config::Config) -> bool {
    secure_context_reason(None, cfg).is_some()
}

/// Bildschirm-Begriffe im Hintergrund anstoßen; `None` bei Passwortfeldern, ausgeschlossenen Apps und Sicherem Desktop
pub fn screen_terms_async(target: Option<WindowId>, cfg: &tell_core::config::Config) -> Option<std::sync::mpsc::Receiver<Vec<String>>> {
    let window = target.or_else(|| WinOs.foreground())?;
    if secure_lock(&quick_probe(Some(window), cfg)).is_some() {
        return None;
    }
    Some(super::uia::screen_texts_async(window))
}

/// Begriffe aus angestoßenen Bildschirm-Texten (Produktnamen, Namen, Fachwörter); leer, wenn UIA nicht rechtzeitig antwortet
pub fn collect_screen_terms(rx: Option<std::sync::mpsc::Receiver<Vec<String>>>, timeout: Duration) -> Vec<String> {
    let texts = rx.and_then(|rx| rx.recv_timeout(timeout).ok()).unwrap_or_default();
    tell_core::context::terms_from_screen_text(&texts)
}

/// Begriffe aus dem Fenster `target` für die Nachbearbeitung. Leer bei Passwortfeldern, ausgeschlossenen Apps und wenn
/// UIA nicht antwortet.
pub fn read_screen_terms(target: Option<WindowId>, cfg: &tell_core::config::Config) -> Vec<String> {
    collect_screen_terms(screen_terms_async(target, cfg), Duration::from_millis(400))
}

/// Aktuelle Windows-Sequenznummer der Zwischenablage, ohne die Zwischenablage zu öffnen (schnell, release-tauglich)
pub fn clipboard_sequence() -> u32 {
    // SAFETY: reine Abfrage.
    unsafe { GetClipboardSequenceNumber() }
}

/// Pause vor dem zweiten Versuch; `Clipboard::open` hat dann schon 150 ms lang probiert
const RESTORE_RETRY: Duration = Duration::from_millis(500);

/// Vorherigen Inhalt zurückspielen. Scheitert das endgültig, steht der Grund in `tell.log`, nie der Inhalt.
fn restore_or_log(backup: &ClipboardContent, ours: ClipboardToken) {
    if let Err(e) = restore_with_retry(|| WinOs.restore_clipboard(backup, ours), || std::thread::sleep(RESTORE_RETRY)) {
        super::log(&super::layout().home, &format!("Zwischenablage nicht zurückgespielt: {e}"));
    }
}

pub struct WinOs;

impl WinOs {
    /// Sind alle Tasten physisch gedrückt? Fängt ein verpasstes Loslassen ab (z. B. wenn mittendrin die UAC-Abfrage kam).
    pub fn keys_down(vks: &[u16]) -> bool {
        // SAFETY: reine Abfrage des Tastenzustands.
        vks.iter().all(|vk| unsafe { GetAsyncKeyState(*vk as i32) } < 0)
    }
}

impl InsertOs for WinOs {
    fn foreground(&self) -> Option<WindowId> {
        // SAFETY: reine Abfrage.
        let w = unsafe { GetForegroundWindow() } as WindowId;
        (w != 0).then_some(w)
    }

    fn is_elevated(&self, window: WindowId) -> bool {
        // Ohne eigene Stufe lässt sich nichts vergleichen: dann entscheidet der Versuch (SendInput meldet zu kurze Eingaben).
        own_integrity().map(|own| uipi_blocks(own, window_integrity(window))).unwrap_or(false)
    }

    fn is_password_field(&self, window: WindowId) -> bool {
        if window == 0 {
            return false;
        }
        // SAFETY: Fenster-Handle nur lesen; GetGUIThreadInfo arbeitet mit eigener Größe und wird bei Fehlern ignoriert.
        unsafe {
            let hwnd = window as HWND;
            if password_control(hwnd) {
                return true;
            }
            let mut pid = 0u32;
            let tid = GetWindowThreadProcessId(hwnd, &mut pid);
            if tid != 0 {
                let mut info: GUITHREADINFO = std::mem::zeroed();
                info.cbSize = std::mem::size_of::<GUITHREADINFO>() as u32;
                if GetGUIThreadInfo(tid, &mut info) != 0 && !info.hwndFocus.is_null() && password_control(info.hwndFocus) {
                    return true;
                }
            }
            false
        }
    }

    fn type_text(&self, text: &str) -> Result<(), String> {
        WindowsInjector.insert(text).map_err(|e| e.to_string())
    }

    fn read_clipboard(&self) -> (ClipboardContent, u32) {
        let Some(open) = Clipboard::open() else { return (ClipboardContent::Unavailable, 0) };
        let sequence = open.sequence();
        // SAFETY: Zwischenablage ist offen.
        if unsafe { CountClipboardFormats() } == 0 {
            return (ClipboardContent::Empty, sequence);
        }
        if !plain_text_only_marked(&open.formats(), mark_format(), &exclusion_formats()) {
            return (ClipboardContent::Other, sequence);
        }
        (open.text().map(ClipboardContent::Text).unwrap_or(ClipboardContent::Unavailable), sequence)
    }

    fn write_clipboard(&self, text: &str, transient: bool, unchanged_since: Option<u32>) -> Result<Option<ClipboardToken>, String> {
        replace(Some(text), transient, unchanged_since.map(Only::Unchanged).unwrap_or(Only::Always))
    }

    fn promote_clipboard(&self, text: &str, ours: ClipboardToken) -> Result<Option<ClipboardToken>, String> {
        replace(Some(text), false, Only::StillOurs(ours))
    }

    fn restore_clipboard(&self, backup: &ClipboardContent, ours: ClipboardToken) -> Result<bool, String> {
        let text = match backup {
            ClipboardContent::Empty => None,
            ClipboardContent::Text(t) => Some(t.as_str()),
            other => return Err(format!("{other:?} lässt sich nicht zurückspielen")),
        };
        replace(text, false, Only::StillOurs(ours)).map(|done| done.is_some())
    }

    fn send_paste(&self) -> Result<(), String> {
        send_keys(&PASTE_STEPS)
    }

    fn held_modifiers(&self) -> Vec<u16> {
        MODIFIER_VKS.into_iter().filter(|&vk| Self::keys_down(&[vk])).collect()
    }

    fn send_keys(&self, steps: &[KeyStep]) -> Result<(), String> {
        send_keys(steps)
    }

    fn sleep(&self, d: Duration) {
        std::thread::sleep(d);
    }

    fn schedule_restore(&self, backup: ClipboardContent, ours: ClipboardToken, delay: Duration) {
        // Zurückspielen im Hintergrund: die Pille bestätigt sofort und das nächste Diktat blockiert nicht 1,2 s.
        // `restore_clipboard` prüft unter geöffneter Zwischenablage atomar Marke + Sequenznummer (`Only::StillOurs`),
        // sodass eine frische Kopie oder ein zweites Diktat in diesen 1,2 s nie überschrieben wird.
        let bg = backup.clone();
        if std::thread::Builder::new()
            .name("tell-clip-restore".into())
            .spawn(move || {
                std::thread::sleep(delay);
                restore_or_log(&bg, ours);
            })
            .is_err()
        {
            self.sleep(delay);
            restore_or_log(&backup, ours);
        }
    }
}
