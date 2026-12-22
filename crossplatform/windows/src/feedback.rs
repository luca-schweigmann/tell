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
    let mut out = json!({"kind":kind,"title":redact_secrets(field("title",200)?),"body":redact_secrets(field("body",16000)?),"platform":"windows","source":"app","appVersion":env!("CARGO_PKG_VERSION"),"osVersion":os_version});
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

/// Agent-Tokens (`tell_<id>.<geheimnis>`), Webhook-Secrets (`whsec_…`), Sync-Kopplungs-Links (`tell-sync://…`, enthalten
/// den Tresor-Schlüssel) und alte 64-stellige Hex-Tokens, die jemand in die Meldung kopiert, verlassen das Gerät nie: sie
/// werden durch einen Platzhalter ersetzt.
fn redact_secrets(text: &str) -> String {
    redact_hex_runs(&redact_sync_links(&redact_prefixed(text)))
}

const REDACTED: &str = "[Geheimnis entfernt]";

/// `tell-sync://…` (ohne Groß-/Kleinschreibung) bis zum nächsten Leerraum, Anführungszeichen oder schließender Klammer
fn redact_sync_links(text: &str) -> String {
    const SCHEME: &str = "tell-sync://";
    let lower = text.to_ascii_lowercase();
    let mut out = String::with_capacity(text.len());
    let mut at = 0;
    while let Some(found) = lower[at..].find(SCHEME) {
        let start = at + found;
        let end = text[start..].find(|c: char| c.is_whitespace() || matches!(c, '"' | '\'' | '<' | '>' | '`' | '“' | '”' | '„' | '‘' | '’' | ')' | ']')).map_or(text.len(), |n| start + n);
        out.push_str(&text[at..start]);
        out.push_str(REDACTED);
        at = end;
    }
    out.push_str(&text[at..]);
    out
}

/// Freistehende Hex-Folgen ab 64 Zeichen (altes `agent-api.token`, rohe Schlüssel); nicht mitten in einem Wort
fn redact_hex_runs(text: &str) -> String {
    let word = |c: Option<char>| c.is_some_and(|c| c.is_ascii_alphanumeric() || c == '_');
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    while let Some(start) = rest.find(|c: char| c.is_ascii_hexdigit()) {
        let len = rest[start..].find(|c: char| !c.is_ascii_hexdigit()).unwrap_or(rest.len() - start);
        let (before, after) = (rest[..start].chars().next_back(), rest[start + len..].chars().next());
        out.push_str(&rest[..start]);
        if len >= 64 && !word(before) && !word(after) {
            out.push_str(REDACTED);
        } else {
            out.push_str(&rest[start..start + len]);
        }
        rest = &rest[start + len..];
    }
    out.push_str(rest);
    out
}

fn redact_prefixed(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    while let Some(at) = ["tell_", "whsec_"].iter().filter_map(|p| rest.find(p).map(|i| (i, p.len()))).min() {
        let (start, prefix) = at;
        let tail = &rest[start + prefix..];
        let len = tail.find(|c: char| !(c.is_ascii_hexdigit() || c == '.')).unwrap_or(tail.len());
        out.push_str(&rest[..start]);
        if len >= 32 {
            out.push_str(REDACTED);
        } else {
            out.push_str(&rest[start..start + prefix + len]);
        }
        rest = &tail[len..];
    }
    out.push_str(rest);
    out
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
    #[test]
    fn pasted_agent_tokens_and_webhook_secrets_never_leave() {
        let token = format!("tell_{}.{}", "a1".repeat(8), "f0".repeat(32));
        let secret = format!("whsec_{}", "0b".repeat(32));
        let p = payload(&json!({"kind":"bug","title":format!("Fehler {token}"),"body":format!("Mein Token {token}, Secret {secret}; tell_status bleibt")}), "10").unwrap();
        let text = p.to_string();
        assert!(!text.contains(&token[5..]) && !text.contains(&secret[6..]), "{text}");
        assert!(text.contains("[Geheimnis entfernt]") && text.contains("tell_status bleibt"));
    }
    #[test]
    fn pasted_sync_links_and_legacy_tokens_never_leave() {
        let link = "tell-sync://v1/abandon-ability-able-about-above-absent-absorb-abstract-absurd-abuse-access-accident?relay=https%3A%2F%2Fr.example";
        let legacy = "9f".repeat(32);
        let body = format!("Link: {link}\nAlt: {legacy}.\n„{}“ und Build 1a2b3c bleiben, ebenso id_{legacy}", link.to_uppercase());
        let p = payload(&json!({"kind":"bug","title":format!("Kopplung {link}"),"body":body}), "10").unwrap();
        let (title, body) = (p["title"].as_str().unwrap(), p["body"].as_str().unwrap());
        for secret in ["abandon-ability", "ABANDON-ABILITY", "relay=", "RELAY="] {
            assert!(!title.contains(secret) && !body.contains(secret), "{secret}: {title} / {body}");
        }
        assert_eq!(title, "Kopplung [Geheimnis entfernt]");
        assert!(body.starts_with("Link: [Geheimnis entfernt]\nAlt: [Geheimnis entfernt].\n„[Geheimnis entfernt]“"), "{body}");
        // Kurze Hex-Werte und Hex mitten in einem Bezeichner bleiben lesbar
        assert!(body.contains("Build 1a2b3c bleiben") && body.contains(&format!("id_{legacy}")), "{body}");
    }
}
