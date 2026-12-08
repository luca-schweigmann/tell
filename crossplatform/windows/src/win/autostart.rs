//! Per-user Run entry, never elevation. Portable installations only opt in on an explicit settings action.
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
#[cfg(windows)]
pub fn enabled() -> io::Result<bool> {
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
