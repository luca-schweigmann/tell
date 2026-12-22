//! Per-user Run entry, never elevation. Portable installations only opt in on an explicit settings action.
//! The Store package cannot use the Run entry (Windows keeps its registry writes private to the package), so it
//! switches the startup task declared in `packaging/package-msix.ps1` instead.
#[cfg(windows)]
use super::wide;
#[cfg(windows)]
use std::{
    io,
    ptr::{null, null_mut},
};
#[cfg(windows)]
use windows_sys::Win32::{
    Foundation::{ERROR_FILE_NOT_FOUND, ERROR_SUCCESS},
    System::Registry::*,
};
#[cfg(windows)]
const KEY: &str = r"Software\Microsoft\Windows\CurrentVersion\Run";
#[cfg(windows)]
const NAME: &str = "Tell";
fn command(exe: &std::path::Path) -> String {
    format!("\"{}\"", exe.display())
}
#[cfg(windows)]
struct Key(HKEY);
#[cfg(windows)]
impl Drop for Key {
    fn drop(&mut self) {
        unsafe { RegCloseKey(self.0) };
    }
}
#[cfg(windows)]
fn open(access: REG_SAM_FLAGS) -> io::Result<Key> {
    let mut h = null_mut();
    let r = unsafe { RegOpenKeyExW(HKEY_CURRENT_USER, wide(KEY).as_ptr(), 0, access, &mut h) };
    if r == ERROR_SUCCESS {
        Ok(Key(h))
    } else {
        Err(io::Error::from_raw_os_error(r as i32))
    }
}
/// Läuft Tell aus dem Microsoft Store (Paketidentität)?
#[cfg(windows)]
pub fn store_package() -> bool {
    static STORE: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *STORE.get_or_init(|| {
        // Wine (und andere WinRT-Stubs) liefert bei `Current()` ein Objekt, dessen `Id()` fehlschlägt; ohne vollständigen
        // Paketnamen ist es kein Store-Paket. Sonst hielten Selftest, Update und Autostart die Setup-Fassung für MSIX.
        windows::ApplicationModel::Package::Current()
            .and_then(|package| package.Id())
            .and_then(|id| id.FullName())
            .is_ok_and(|full_name| !full_name.is_empty())
    })
}
/// Hat Windows dieses Store-Paket bei der Anmeldung gestartet (nicht der Mensch über Startmenü, Store oder Terminal)?
#[cfg(windows)]
pub fn started_by_windows() -> bool {
    use windows::ApplicationModel::{Activation::ActivationKind, AppInstance};
    AppInstance::GetActivatedEventArgs().and_then(|a| a.Kind()).is_ok_and(|k| k == ActivationKind::StartupTask)
}
/// `TaskId` im Manifest des Store-Pakets
#[cfg(windows)]
const STORE_TASK: &str = "TellStartup";
/// Wartet auf WinRT in einem eigenen Thread: der Aufrufer darf ein STA sein, dort würde das Warten hängen
#[cfg(windows)]
fn store_task(change: Option<bool>) -> io::Result<bool> {
    use windows::ApplicationModel::{StartupTask, StartupTaskState as S};
    let run = move || -> windows::core::Result<S> {
        let task = StartupTask::GetAsync(&STORE_TASK.into())?.join()?;
        match change {
            Some(true) => task.RequestEnableAsync()?.join(),
            Some(false) => {
                task.Disable()?;
                task.State()
            }
            None => task.State(),
        }
    };
    let state = std::thread::spawn(run)
        .join()
        .map_err(|_| io::Error::other("Autostart-Abfrage abgebrochen"))?
        .map_err(io::Error::other)?;
    let on = matches!(state, S::Enabled | S::EnabledByPolicy);
    match change {
        Some(true) if !on => Err(io::Error::other(
            "Windows hat den Autostart für Tell ausgeschaltet. Bitte im Task-Manager unter „Autostart von Apps“ einschalten.",
        )),
        Some(false) if on => Err(io::Error::other("Den Autostart von Tell gibt hier eine Richtlinie vor.")),
        _ => Ok(on),
    }
}
#[cfg(windows)]
pub fn enabled() -> io::Result<bool> {
    if store_package() {
        return store_task(None);
    }
    let key = match open(KEY_QUERY_VALUE) {
        Ok(k) => k,
        Err(e) if e.raw_os_error() == Some(ERROR_FILE_NOT_FOUND as i32) => return Ok(false),
        Err(e) => return Err(e),
    };
    let mut ty = 0;
    let mut size = 0;
    let name = wide(NAME);
    let r =
        unsafe { RegQueryValueExW(key.0, name.as_ptr(), null(), &mut ty, null_mut(), &mut size) };
    if r == ERROR_FILE_NOT_FOUND {
        return Ok(false);
    }
    if r != ERROR_SUCCESS {
        return Err(io::Error::from_raw_os_error(r as i32));
    }
    if ty != REG_SZ || size == 0 || size > 65536 || size % 2 != 0 {
        return Ok(false);
    }
    let mut buf = vec![0u16; size as usize / 2];
    let r = unsafe {
        RegQueryValueExW(
            key.0,
            name.as_ptr(),
            null(),
            &mut ty,
            buf.as_mut_ptr().cast(),
            &mut size,
        )
    };
    if r != ERROR_SUCCESS {
        return Err(io::Error::from_raw_os_error(r as i32));
    }
    let actual = String::from_utf16_lossy(&buf)
        .trim_end_matches('\0')
        .to_owned();
    Ok(matches_command(&actual, &std::env::current_exe()?))
}
#[cfg(windows)]
pub fn set(on: bool) -> io::Result<()> {
    if store_package() {
        return store_task(Some(on)).map(|_| ());
    }
    let key = open(KEY_SET_VALUE)?;
    let name = wide(NAME);
    let result = if on {
        let value = wide(&command(&std::env::current_exe()?));
        unsafe {
            RegSetValueExW(
                key.0,
                name.as_ptr(),
                0,
                REG_SZ,
                value.as_ptr().cast(),
                (value.len() * 2) as u32,
            )
        }
    } else {
        // Do not remove the Run entry of a different (e.g. installed versus portable) Tell.
        if !enabled()? {
            return Ok(());
        }
        unsafe { RegDeleteValueW(key.0, name.as_ptr()) }
    };
    if result == ERROR_SUCCESS || (!on && result == ERROR_FILE_NOT_FOUND) {
        Ok(())
    } else {
        Err(io::Error::from_raw_os_error(result as i32))
    }
}
/// Hängt `dir` an den Benutzer-`PATH` (`HKCU\Environment\Path`, nie der System-PATH) und meldet die
/// Änderung an laufende Programme (`WM_SETTINGCHANGE`), damit neue Terminals `tell` finden. `Ok(false)`: schon enthalten.
#[cfg(windows)]
pub fn add_user_path(dir: &std::path::Path) -> io::Result<bool> {
    use windows_sys::Win32::UI::WindowsAndMessaging::{SendMessageTimeoutW, HWND_BROADCAST, SMTO_ABORTIFHUNG, WM_SETTINGCHANGE};
    let env = wide("Environment");
    let mut h = null_mut();
    let r = unsafe { RegOpenKeyExW(HKEY_CURRENT_USER, env.as_ptr(), 0, KEY_QUERY_VALUE | KEY_SET_VALUE, &mut h) };
    if r != ERROR_SUCCESS {
        return Err(io::Error::from_raw_os_error(r as i32));
    }
    let key = Key(h);
    let name = wide("Path");
    let (mut ty, mut size) = (0, 0);
    let r = unsafe { RegQueryValueExW(key.0, name.as_ptr(), null(), &mut ty, null_mut(), &mut size) };
    // Vorhandenen Typ behalten: aus `REG_EXPAND_SZ` darf kein `REG_SZ` werden (sonst bleiben `%USERPROFILE%`-Einträge
    // unaufgelöst) und umgekehrt. Fehlt der Wert, legt Tell ihn wie Windows als `REG_EXPAND_SZ` an.
    let (current, kind) = match r {
        ERROR_FILE_NOT_FOUND => (String::new(), REG_EXPAND_SZ),
        ERROR_SUCCESS if (ty == REG_SZ || ty == REG_EXPAND_SZ) && size % 2 == 0 && size <= 65536 => {
            let mut buf = vec![0u16; size as usize / 2];
            let r = unsafe { RegQueryValueExW(key.0, name.as_ptr(), null(), &mut ty, buf.as_mut_ptr().cast(), &mut size) };
            if r != ERROR_SUCCESS {
                return Err(io::Error::from_raw_os_error(r as i32));
            }
            (String::from_utf16_lossy(&buf).trim_end_matches('\0').to_owned(), ty)
        }
        ERROR_SUCCESS => return Err(io::Error::other("Der Benutzer-PATH hat ein unerwartetes Format und bleibt unverändert.")),
        r => return Err(io::Error::from_raw_os_error(r as i32)),
    };
    let Some(next) = tell_core::cli::path_with(&current, &dir.display().to_string()) else {
        return Ok(false);
    };
    let value = wide(&next);
    let r = unsafe { RegSetValueExW(key.0, name.as_ptr(), 0, kind, value.as_ptr().cast(), (value.len() * 2) as u32) };
    if r != ERROR_SUCCESS {
        return Err(io::Error::from_raw_os_error(r as i32));
    }
    unsafe { SendMessageTimeoutW(HWND_BROADCAST, WM_SETTINGCHANGE, 0, env.as_ptr() as isize, SMTO_ABORTIFHUNG, 2000, null_mut()) };
    Ok(true)
}
fn matches_command(actual: &str, exe: &std::path::Path) -> bool {
    actual.eq_ignore_ascii_case(&command(exe))
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn does_not_treat_other_portable_or_installed_exe_as_owned() {
        let installed = std::path::Path::new(r"C:\Tell\current\tell.exe");
        assert!(matches_command(r#""c:\tell\current\tell.exe""#, installed));
        assert!(!matches_command(r#""D:\Portable\tell.exe""#, installed));
        assert!(!matches_command(
            r#""C:\Tell\current\tell.exe" --other"#,
            installed
        ));
    }
    #[test]
    fn quotes_path_without_args() {
        assert_eq!(
            command(std::path::Path::new(r"C:\Program Files\Tell\tell.exe")),
            r#""C:\Program Files\Tell\tell.exe""#
        );
    }
}
