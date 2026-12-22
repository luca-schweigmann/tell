//! Tell-Relay über WinHTTP: Zertifikatsprüfung und Proxy von Windows, nie Umleitungen.

use crate::sync::{RelayHttp, Result, SyncError, MAX_BLOB};
use std::{
    ffi::c_void,
    io,
    ptr::{null, null_mut},
};
use url::Url;
use windows_sys::Win32::Networking::WinHttp::*;

struct Handle(*mut c_void);
impl Handle {
    fn new(h: *mut c_void) -> Result<Self> {
        if h.is_null() {
            Err(io::Error::last_os_error().into())
        } else {
            Ok(Self(h))
        }
    }
}
impl Drop for Handle {
    fn drop(&mut self) {
        unsafe {
            WinHttpCloseHandle(self.0);
        }
    }
}
fn check(ok: i32) -> Result<()> {
    if ok == 0 {
        Err(io::Error::last_os_error().into())
    } else {
        Ok(())
    }
}
fn wide(s: &str) -> Vec<u16> {
    s.encode_utf16().chain([0]).collect()
}
pub struct WinHttp;
impl RelayHttp for WinHttp {
    fn request(
        &self,
        method: &str,
        url: &Url,
        bearer: &str,
        content_type: Option<&str>,
        body: &[u8],
    ) -> Result<(u32, Vec<u8>)> {
        if url.scheme() != "https" || body.len() > MAX_BLOB {
            return Err(SyncError::Response);
        }
        // WinHTTP provides Windows certificate validation and TLS without OpenSSL or a native Rust TLS build dependency.
        unsafe {
            let session = Handle::new(WinHttpOpen(
                wide("Tell Windows").as_ptr(),
                WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY,
                null(),
                null(),
                0,
            ))?;
            check(WinHttpSetTimeouts(
                session.0, 10_000, 10_000, 30_000, 30_000,
            ))?;
            let server = Handle::new(WinHttpConnect(
                session.0,
                wide(url.host_str().ok_or(SyncError::Response)?).as_ptr(),
                url.port_or_known_default().ok_or(SyncError::Response)?,
                0,
            ))?;
            let path = format!(
                "{}{}",
                url.path(),
                url.query().map(|q| format!("?{q}")).unwrap_or_default()
            );
            let request = Handle::new(WinHttpOpenRequest(
                server.0,
                wide(method).as_ptr(),
                wide(&path).as_ptr(),
                null(),
                null(),
                null(),
                WINHTTP_FLAG_SECURE,
            ))?;
            let policy = WINHTTP_OPTION_REDIRECT_POLICY_NEVER;
            check(WinHttpSetOption(
                request.0,
                WINHTTP_OPTION_REDIRECT_POLICY,
                (&policy as *const u32).cast(),
                4,
            ))?;
            let mut headers = format!("Authorization: Bearer {bearer}\r\n");
            if let Some(ty) = content_type {
                headers.push_str(&format!("Content-Type: {ty}\r\n"));
            }
            check(WinHttpSendRequest(
                request.0,
                wide(&headers).as_ptr(),
                u32::MAX,
                body.as_ptr().cast(),
                body.len() as u32,
                body.len() as u32,
                0,
            ))?;
            check(WinHttpReceiveResponse(request.0, null_mut()))?;
            let mut code = 0u32;
            let mut size = 4;
            check(WinHttpQueryHeaders(
                request.0,
                WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER,
                null(),
                (&mut code as *mut u32).cast(),
                &mut size,
                null_mut(),
            ))?;
            let mut out = vec![];
            let mut buf = [0u8; 16384];
            loop {
                let mut count = 0;
                check(WinHttpReadData(
                    request.0,
                    buf.as_mut_ptr().cast(),
                    buf.len() as u32,
                    &mut count,
                ))?;
                if count == 0 {
                    break;
                }
                if out.len() + count as usize > MAX_BLOB {
                    return Err(SyncError::TooLarge);
                }
                out.extend_from_slice(&buf[..count as usize]);
            }
            Ok((code, out))
        }
    }
}
