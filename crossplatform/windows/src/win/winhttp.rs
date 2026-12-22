//! Update-Feed und Pakete über WinHTTP statt über Velopacks eingebautes `ureq`: WinHTTP nutzt den Windows-Proxy
//! (automatische Erkennung, PAC) und den Windows-Zertifikatsspeicher, also auch auf Firmenrechnern mit Proxy oder
//! TLS-Prüfung; `ureq` bringt eigene Zertifikate mit und kennt beides nicht. Gleiche Technik wie `feedback.rs`.
//!
//! Nur `https`. Weiterleitungen sind erlaubt, nie von `https` auf `http`. Zeitgrenze 15 s je Verbindungsaufbau, Senden und
//! Empfangsschritt; der Download streamt in die Datei und meldet den Fortschritt, ohne das Paket im Speicher zu halten.
//! URL-Bau, Dateinamen und Fehlertexte stehen in `crate::feed` und sind dort auf jedem System getestet.

use crate::feed;
use crate::win::wide;
use std::ffi::c_void;
use std::io::Write;
use std::path::Path;
use std::ptr::{null, null_mut};
use std::sync::mpsc::Sender;
use velopack::{bundle::Manifest, sources::UpdateSource, Error, VelopackAsset, VelopackAssetFeed};
use windows_sys::Win32::Networking::WinHttp::*;

const TIMEOUT_MS: i32 = 15_000;
/// Der Feed ist eine kleine JSON-Datei
const MAX_FEED_BYTES: u64 = 8 * 1024 * 1024;
/// Obergrenze für ein Paket, gegen einen Feed, der endlos liefert
const MAX_PACKAGE_BYTES: u64 = 2 * 1024 * 1024 * 1024;
const CHUNK: usize = 64 * 1024;

/// Empfänger der Datenstücke: (Stück, Bytes bisher, Gesamtgröße falls bekannt)
type Sink<'a> = dyn FnMut(&[u8], u64, Option<u64>) -> Result<(), String> + 'a;

pub struct WinHttpSource {
    base: String,
}

impl WinHttpSource {
    pub fn new(base: &str) -> Self {
        Self { base: base.to_string() }
    }
}

impl UpdateSource for WinHttpSource {
    fn get_release_feed(&self, channel: &str, app: &Manifest, staged_user_id: &str) -> Result<VelopackAssetFeed, Error> {
        let url = feed::release_feed_url(&self.base, channel, &app.version.to_string(), &app.id, staged_user_id).map_err(Error::Other)?;
        let mut body = Vec::new();
        fetch(&url, MAX_FEED_BYTES, None, &mut |chunk, _, _| {
            body.extend_from_slice(chunk);
            Ok(())
        })
        .map_err(Error::Other)?;
        serde_json::from_slice(&body).map_err(|_| Error::Other("Der Update-Feed ist kein gültiges JSON".into()))
    }

    fn download_release_entry(&self, asset: &VelopackAsset, local_file: &Path, progress_sender: Option<Sender<i16>>) -> Result<(), Error> {
        let url = feed::asset_url(&self.base, &asset.FileName).map_err(Error::Other)?;
        let mut file = std::fs::File::create(local_file).map_err(|e| Error::Other(format!("Das Update-Paket kann nicht angelegt werden ({:?})", e.kind())))?;
        let mut last = -1i16;
        let mut report = |percent: i16| {
            if percent != last {
                last = percent;
                if let Some(tx) = &progress_sender {
                    let _ = tx.send(percent);
                }
            }
        };
        report(0);
        let size = (asset.Size > 0).then_some(asset.Size);
        let result = fetch(&url, MAX_PACKAGE_BYTES, size, &mut |chunk, done, total| {
            file.write_all(chunk).map_err(|e| format!("Das Update-Paket kann nicht geschrieben werden ({:?})", e.kind()))?;
            if let Some(total) = total.filter(|t| *t > 0) {
                report(((done.saturating_mul(100) / total).min(99)) as i16);
            }
            Ok(())
        });
        drop(file);
        match result {
            Ok(_) => {
                report(100);
                Ok(())
            }
            Err(e) => {
                let _ = std::fs::remove_file(local_file);
                Err(Error::Other(e))
            }
        }
    }
}

struct Handle(*mut c_void);
impl Drop for Handle {
    fn drop(&mut self) {
        // SAFETY: Handle stammt von WinHttpOpen/Connect/OpenRequest und wird genau einmal geschlossen.
        unsafe { WinHttpCloseHandle(self.0) };
    }
}

/// Fehlertext zum letzten Windows-Fehler des Threads (sofort nach dem fehlgeschlagenen Aufruf lesen)
fn net_error() -> String {
    feed::describe_winhttp_error(std::io::Error::last_os_error().raw_os_error().unwrap_or(0) as u32)
}

fn handle(p: *mut c_void) -> Result<Handle, String> {
    if p.is_null() {
        Err(net_error())
    } else {
        Ok(Handle(p))
    }
}

/// Lädt `url` und reicht die Daten in Stücken an `sink(stück, bisher, gesamt)` weiter. `gesamt` ist die Content-Length des
/// Servers, sonst `fallback_len`. Gibt die Zahl der Bytes zurück.
fn fetch(url: &str, limit: u64, fallback_len: Option<u64>, sink: &mut Sink) -> Result<u64, String> {
    let ep = feed::endpoint(url)?;
    // SAFETY: alle Zeiger zeigen auf lebende, nullterminierte Puffer; Handles schließen sich beim Verlassen selbst.
    unsafe {
        let session = handle(WinHttpOpen(wide("Tell Windows Updater").as_ptr(), WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY, null(), null(), 0))?;
        if WinHttpSetTimeouts(session.0, TIMEOUT_MS, TIMEOUT_MS, TIMEOUT_MS, TIMEOUT_MS) == 0 {
            return Err(net_error());
        }
        let connection = handle(WinHttpConnect(session.0, wide(&ep.host).as_ptr(), ep.port, 0))?;
        let request = handle(WinHttpOpenRequest(connection.0, wide("GET").as_ptr(), wide(&ep.path).as_ptr(), null(), null(), null(), WINHTTP_FLAG_SECURE))?;
        let policy = WINHTTP_OPTION_REDIRECT_POLICY_DISALLOW_HTTPS_TO_HTTP;
        if WinHttpSetOption(request.0, WINHTTP_OPTION_REDIRECT_POLICY, (&policy as *const u32).cast(), 4) == 0 {
            return Err(net_error());
        }
        let mut proxy_login_tried = false;
        let status = loop {
            if WinHttpSendRequest(request.0, null(), 0, null(), 0, 0, 0) == 0 || WinHttpReceiveResponse(request.0, null_mut()) == 0 {
                return Err(net_error());
            }
            let status = query_number(&request, WINHTTP_QUERY_STATUS_CODE).unwrap_or(0);
            // Firmen-Proxy mit Windows-Anmeldung (NTLM/Kerberos): einmal mit den Anmeldedaten des Benutzers wiederholen
            if status == 407 && !proxy_login_tried {
                proxy_login_tried = true;
                let (mut supported, mut first, mut target) = (0u32, 0u32, 0u32);
                if WinHttpQueryAuthSchemes(request.0, &mut supported, &mut first, &mut target) != 0 {
                    let scheme = [WINHTTP_AUTH_SCHEME_NEGOTIATE, WINHTTP_AUTH_SCHEME_NTLM].into_iter().find(|s| supported & s != 0);
                    if let Some(scheme) = scheme {
                        if WinHttpSetCredentials(request.0, WINHTTP_AUTH_TARGET_PROXY, scheme, null(), null(), null_mut()) != 0 {
                            continue;
                        }
                    }
                }
            }
            break status;
        };
        if !(200..300).contains(&status) {
            return Err(feed::describe_http_status(status));
        }
        let total = query_number(&request, WINHTTP_QUERY_CONTENT_LENGTH).map(u64::from).or(fallback_len);
        let mut buffer = vec![0u8; CHUNK];
        let mut done = 0u64;
        loop {
            let mut read = 0u32;
            if WinHttpReadData(request.0, buffer.as_mut_ptr().cast(), CHUNK as u32, &mut read) == 0 {
                return Err(net_error());
            }
            if read == 0 {
                break;
            }
            done += u64::from(read);
            if done > limit {
                return Err("Die Antwort des Update-Servers ist größer als erlaubt".into());
            }
            sink(&buffer[..read as usize], done, total)?;
        }
        if let Some(expected) = query_number(&request, WINHTTP_QUERY_CONTENT_LENGTH).map(u64::from) {
            if expected != done {
                return Err("Der Download wurde vorzeitig beendet (unvollständig)".into());
            }
        }
        Ok(done)
    }
}

/// Numerischer Kopfwert (Status, Content-Length); `None`, wenn er fehlt
unsafe fn query_number(request: &Handle, which: u32) -> Option<u32> {
    let mut value = 0u32;
    let mut len = 4u32;
    // SAFETY: `value` und `len` leben über den Aufruf; der Rückgabewert prüft den Erfolg.
    let ok = unsafe { WinHttpQueryHeaders(request.0, which | WINHTTP_QUERY_FLAG_NUMBER, null(), (&mut value as *mut u32).cast(), &mut len, null_mut()) };
    (ok != 0).then_some(value)
}

// ---------------------------------------------------------------------------------------------------------------------
// Sprachmodell beim ersten Start: `model_download::Transport` über WinHTTP

/// Zeitgrenze je Verbindungsaufbau, Senden und Empfangsschritt beim Modell-Download
const MODEL_TIMEOUT_MS: i32 = 20_000;

/// Lädt Modelldateien über WinHTTP: Windows-Proxy (automatische Erkennung, PAC, NTLM/Kerberos-Anmeldung am Proxy),
/// Windows-Zertifikatsspeicher, `Range` für die Fortsetzung. Der Körper streamt Stück für Stück aus WinHTTP und liegt
/// nie ganz im Speicher. Release-Builds laden nur über `https`; `http` gibt es nur in Prüfbauten (`test-model-feed`).
/// Weiterleitungen nie von `https` auf `http`.
pub struct WinHttpModelTransport;

/// Die drei WinHTTP-Handles einer laufenden Antwort; `request` zuerst schließen
struct ModelBody {
    request: Handle,
    _connection: Handle,
    _session: Handle,
}

// SAFETY: WinHTTP-Handles im synchronen Modus dürfen von einem anderen Thread benutzt werden; `ModelBody` gehört immer
// genau einem Leser.
unsafe impl Send for ModelBody {}

impl std::io::Read for ModelBody {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        if buf.is_empty() {
            return Ok(0);
        }
        let want = buf.len().min(CHUNK) as u32;
        let mut read = 0u32;
        // SAFETY: `buf` lebt über den Aufruf und fasst `want` Bytes; `read` wird vom Aufruf gesetzt.
        if unsafe { WinHttpReadData(self.request.0, buf.as_mut_ptr().cast(), want, &mut read) } == 0 {
            let code = std::io::Error::last_os_error().raw_os_error().unwrap_or(0) as u32;
            let kind = if code == ERROR_WINHTTP_TIMEOUT { std::io::ErrorKind::TimedOut } else { std::io::ErrorKind::ConnectionAborted };
            return Err(std::io::Error::new(kind, crate::model_download::winhttp_fail_reason(code).message()));
        }
        Ok(read as usize)
    }
}

/// `FailReason` zum letzten WinHTTP-Fehler des Threads (sofort nach dem fehlgeschlagenen Aufruf lesen)
fn model_error() -> crate::model_download::FailReason {
    crate::model_download::winhttp_fail_reason(std::io::Error::last_os_error().raw_os_error().unwrap_or(0) as u32)
}

fn model_handle(p: *mut c_void) -> Result<Handle, crate::model_download::FailReason> {
    if p.is_null() {
        Err(model_error())
    } else {
        Ok(Handle(p))
    }
}

/// Größter Textwert eines Antwortkopfs, den [`query_text`] nachlädt (in Bytes)
const MAX_HEADER_TEXT_BYTES: u32 = 16 * 1024;

/// Textwert eines Antwortkopfs (z. B. `Content-Range`); `None`, wenn er fehlt oder größer als 16 KiB ist
unsafe fn query_text(request: &Handle, which: u32) -> Option<String> {
    let mut buf = vec![0u16; 256];
    loop {
        let mut len = (buf.len() * 2) as u32;
        // SAFETY: `buf` und `len` leben über den Aufruf; `len` nennt die Puffergröße in Bytes.
        let ok = unsafe { WinHttpQueryHeaders(request.0, which, null(), buf.as_mut_ptr().cast(), &mut len, null_mut()) };
        if ok != 0 {
            let text = &buf[..(len as usize / 2).min(buf.len())];
            let end = text.iter().rposition(|&c| c != 0).map_or(0, |i| i + 1);
            return Some(String::from_utf16_lossy(&text[..end]));
        }
        // Zu kleiner Puffer: WinHTTP nennt in `len` die nötige Größe in Bytes (mit Nullzeichen)
        let code = std::io::Error::last_os_error().raw_os_error().unwrap_or(0) as u32;
        if code != windows_sys::Win32::Foundation::ERROR_INSUFFICIENT_BUFFER || len > MAX_HEADER_TEXT_BYTES || (len as usize) <= buf.len() * 2 {
            return None;
        }
        buf = vec![0u16; (len as usize).div_ceil(2) + 1];
    }
}

impl crate::model_download::Transport for WinHttpModelTransport {
    fn get(&self, url: &str, offset: u64) -> Result<crate::model_download::Response, crate::model_download::FailReason> {
        use crate::model_download::{content_range_start, FailReason, Response};
        let u = url::Url::parse(url).map_err(|e| FailReason::Unsupported(format!("{url}: {e}")))?;
        let secure = match u.scheme() {
            "https" => true,
            "http" if cfg!(any(test, feature = "test-model-feed")) => false,
            other => return Err(FailReason::Unsupported(format!("{other}:// (nur https)"))),
        };
        // WinHttpConnect erwartet IPv6-Adressen ohne die eckigen Klammern der URL
        let host = u.host_str().map(|h| h.trim_start_matches('[').trim_end_matches(']')).filter(|h| !h.is_empty());
        let host = host.ok_or_else(|| FailReason::Unsupported("Adresse ohne Host".into()))?.to_string();
        let port = u.port_or_known_default().unwrap_or(if secure { 443 } else { 80 });
        let path = match u.query() {
            Some(q) => format!("{}?{q}", u.path()),
            None => u.path().to_string(),
        };
        // SAFETY: alle Zeiger zeigen auf lebende, nullterminierte Puffer; Handles schließen sich beim Verlassen selbst.
        unsafe {
            let session = model_handle(WinHttpOpen(wide("Tell Model Downloader").as_ptr(), WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY, null(), null(), 0))?;
            if WinHttpSetTimeouts(session.0, MODEL_TIMEOUT_MS, MODEL_TIMEOUT_MS, MODEL_TIMEOUT_MS, MODEL_TIMEOUT_MS) == 0 {
                return Err(model_error());
            }
            let connection = model_handle(WinHttpConnect(session.0, wide(&host).as_ptr(), port, 0))?;
            let flags = if secure { WINHTTP_FLAG_SECURE } else { 0 };
            let request = model_handle(WinHttpOpenRequest(connection.0, wide("GET").as_ptr(), wide(&path).as_ptr(), null(), null(), null(), flags))?;
            let policy = WINHTTP_OPTION_REDIRECT_POLICY_DISALLOW_HTTPS_TO_HTTP;
            if WinHttpSetOption(request.0, WINHTTP_OPTION_REDIRECT_POLICY, (&policy as *const u32).cast(), 4) == 0 {
                return Err(model_error());
            }
            // Nullterminiert wie alle anderen Puffer; die Länge zählt das Nullzeichen nicht mit
            let headers: Option<Vec<u16>> = (offset > 0).then(|| wide(&format!("Range: bytes={offset}-\r\n")));
            let (headers_ptr, headers_len) = match &headers {
                Some(h) => (h.as_ptr(), (h.len() - 1) as u32),
                None => (null(), 0),
            };
            let mut proxy_login_tried = false;
            let status = loop {
                if WinHttpSendRequest(request.0, headers_ptr, headers_len, null(), 0, 0, 0) == 0 || WinHttpReceiveResponse(request.0, null_mut()) == 0 {
                    return Err(model_error());
                }
                let status = query_number(&request, WINHTTP_QUERY_STATUS_CODE).unwrap_or(0);
                // Firmen-Proxy mit Windows-Anmeldung (NTLM/Kerberos): einmal mit den Anmeldedaten des Benutzers wiederholen
                if status == 407 && !proxy_login_tried {
                    proxy_login_tried = true;
                    let (mut supported, mut first, mut target) = (0u32, 0u32, 0u32);
                    if WinHttpQueryAuthSchemes(request.0, &mut supported, &mut first, &mut target) != 0 {
                        let scheme = [WINHTTP_AUTH_SCHEME_NEGOTIATE, WINHTTP_AUTH_SCHEME_NTLM].into_iter().find(|s| supported & s != 0);
                        if let Some(scheme) = scheme {
                            if WinHttpSetCredentials(request.0, WINHTTP_AUTH_TARGET_PROXY, scheme, null(), null(), null_mut()) != 0 {
                                continue;
                            }
                        }
                    }
                }
                break status;
            };
            let status = u16::try_from(status).unwrap_or(0);
            if status != 200 && status != 206 {
                return Err(FailReason::Http(status));
            }
            // Als Text gelesen: `WINHTTP_QUERY_FLAG_NUMBER` fasst nur 32 Bit
            let length = query_text(&request, WINHTTP_QUERY_CONTENT_LENGTH).and_then(|v| v.trim().parse::<u64>().ok());
            let range_start = query_text(&request, WINHTTP_QUERY_CONTENT_RANGE).as_deref().and_then(content_range_start);
            let body = ModelBody { request, _connection: connection, _session: session };
            Ok(Response { status, length, range_start, body: Box::new(body) })
        }
    }
}
