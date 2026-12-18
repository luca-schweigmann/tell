//! Feedback is a user-authored form, never a dump of recordings, config or logs.
use crate::server::{RpcError, RpcResult};
use serde_json::{json, Value};

pub fn payload(input: &Value, os_version: &str) -> RpcResult {
    let field = |key: &str, max: usize| -> Result<&str, RpcError> {
        input[key]
            .as_str()
            .filter(|s| !s.trim().is_empty() && s.len() <= max)
            .ok_or_else(|| RpcError::bad(format!("Angabe fehlt oder ist ungültig: {key}")))
    };
    let kind = field("kind", 32)?;
    if !matches!(
        kind,
        "bug" | "feature" | "other" | "feedback" | "idea" | "question"
    ) {
        return Err(RpcError::bad("Ungültige Art der Meldung."));
    }
    let mut out = json!({"kind":kind,"title":field("title",200)?,"body":field("body",16000)?,"platform":"windows","source":"app","appVersion":env!("CARGO_PKG_VERSION"),"osVersion":os_version});
    if let Some(email) = input["email"].as_str().filter(|s| !s.trim().is_empty()) {
        if email.len() > 254 || email.contains(['\r', '\n']) {
            return Err(RpcError::bad("Ungültige E-Mail-Adresse."));
        }
        out["email"] = json!(email);
    }
    // Only bounded, typed counters/booleans. No arbitrary strings, filenames, raw logs or dictation data.
    let mut diagnostics = serde_json::Map::new();
    for k in ["pendingCount", "micCount"] {
        if let Some(n) = input["diagnostics"][k].as_u64().filter(|n| *n <= 100000) {
            diagnostics.insert(k.into(), json!(n));
        }
    }
    for k in ["modelLoaded", "portable", "autostart", "webviewAvailable"] {
        if let Some(b) = input["diagnostics"][k].as_bool() {
            diagnostics.insert(k.into(), json!(b));
        }
    }
    if !diagnostics.is_empty() {
        out["diagnostics"] = Value::Object(diagnostics);
    }
    Ok(out)
}

#[cfg(windows)]
pub fn send(input: &Value) -> RpcResult {
    use crate::win::wide;
    use std::{
        ffi::c_void,
        ptr::{null, null_mut},
    };
    use windows_sys::Win32::Networking::WinHttp::*;
    use windows_sys::Win32::System::SystemInformation::OSVERSIONINFOW;
    #[link(name = "ntdll")]
    extern "system" {
        fn RtlGetVersion(info: *mut OSVERSIONINFOW) -> i32;
    }
    let mut version = OSVERSIONINFOW::default();
    version.dwOSVersionInfoSize = std::mem::size_of::<OSVERSIONINFOW>() as u32;
    let os = if unsafe { RtlGetVersion(&mut version) } == 0 {
        format!(
            "{}.{}.{}",
            version.dwMajorVersion, version.dwMinorVersion, version.dwBuildNumber
        )
    } else {
        "unknown".into()
    };
    let bytes =
        serde_json::to_vec(&payload(input, &os)?).map_err(|e| RpcError::failed(e.to_string()))?;
    struct Handle(*mut c_void);
    impl Drop for Handle {
        fn drop(&mut self) {
            unsafe { WinHttpCloseHandle(self.0) };
        }
    }
    fn handle(p: *mut c_void) -> Result<Handle, RpcError> {
        if p.is_null() {
            Err(failure())
        } else {
            Ok(Handle(p))
        }
    }
    fn failure() -> RpcError {
        RpcError(503, "Feedback konnte nicht gesendet werden.".into())
    }
    // Windows trust store and system proxy; redirects forbidden so form data never reaches another endpoint.
    unsafe {
        let session = handle(WinHttpOpen(
            wide("Tell Windows").as_ptr(),
            WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY,
            null(),
            null(),
            0,
        ))?;
        if WinHttpSetTimeouts(session.0, 5000, 5000, 10000, 10000) == 0 {
            return Err(failure());
        }
        let connection = handle(WinHttpConnect(
            session.0,
            wide("feedback.usetell.app").as_ptr(),
            443,
            0,
        ))?;
        let request = handle(WinHttpOpenRequest(
            connection.0,
            wide("POST").as_ptr(),
            wide("/api/feedback").as_ptr(),
            null(),
            null(),
            null(),
            WINHTTP_FLAG_SECURE,
        ))?;
        let policy = WINHTTP_OPTION_REDIRECT_POLICY_NEVER;
        if WinHttpSetOption(
            request.0,
            WINHTTP_OPTION_REDIRECT_POLICY,
            (&policy as *const u32).cast(),
            4,
        ) == 0
        {
            return Err(failure());
        }
        if WinHttpSendRequest(
            request.0,
            wide("Content-Type: application/json\r\n").as_ptr(),
            u32::MAX,
            bytes.as_ptr().cast(),
            bytes.len() as u32,
            bytes.len() as u32,
            0,
        ) == 0
            || WinHttpReceiveResponse(request.0, null_mut()) == 0
        {
            return Err(failure());
        }
        let mut code = 0u32;
        let mut len = 4u32;
        if WinHttpQueryHeaders(
            request.0,
            WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER,
            null(),
            (&mut code as *mut u32).cast(),
            &mut len,
            null_mut(),
        ) == 0
        {
            return Err(failure());
        }
        if !(200..300).contains(&code) {
            return Err(RpcError(
                503,
                format!("Der Feedback-Server hat mit Status {code} geantwortet."),
            ));
        }
    }
    Ok(json!({"ok":true}))
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn strips_untrusted_fields_and_diagnostics() {
        let p=payload(&json!({"kind":"bug","title":"Audio","body":"User report","platform":"mac","dictation":"PRIVATE","osVersion":"fake","diagnostics":{"transcript":"PRIVATE","pendingCount":2,"modelLoaded":true,"logs":"PRIVATE"}}),"10.0.1").unwrap();
        assert_eq!(
            p["diagnostics"],
            json!({"pendingCount":2,"modelLoaded":true})
        );
        assert_eq!(p["platform"], "windows");
        assert_eq!(p["osVersion"], "10.0.1");
        assert!(!p.to_string().contains("PRIVATE"));
    }
}
