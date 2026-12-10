//! Ausgehende Webhooks nach `contract/events-v1.md` (Tell Events v1) für Linux und Windows, Parität zu
//! `TellCore/Sources/TellMCP/WebhookEngine.swift`.
//!
//! - **Aus ohne Endpunkt, ohne Kosten:** Fehlt `<home>/webhooks.json` oder ist kein Endpunkt aktiv, kehrt `dictation_created`
//!   nach einem einzigen Dateizugriff zurück: kein Thread, keine Outbox, kein Netzaufruf.
//! - **Fail-closed:** kaputte Konfiguration, fehlendes oder kurzes Secret (< 16 Byte), ein für andere lesbares Secret
//!   (Unix), eine abgelehnte URL, ein ausgeschaltetes `dictations` in `mcp-access.json`, geschützte Apps und Wörter wie
//!   `Kunde`, `POINT` oder ein eigenes Lokal-Label: nichts wird gesendet.
//! - **Ziel-URL (SSRF):** remote nur `https://`, `http://` nur für `127.0.0.1`, `[::1]`, `localhost`; keine Zugangsdaten in
//!   der URL; mehrdeutige Zahlenformen und gesperrte Adressen (auch jede DNS-Antwort) abgelehnt; Weiterleitungen werden nie
//!   verfolgt. Mit `https` wird die geprüfte Adresse an `curl` festgenagelt (`--resolve`): Prüfung und Verbindung lösen den
//!   Namen nicht getrennt auf (kein DNS-Rebinding).
//! - **Zustellung:** mindestens einmal, 10 s Zeitgrenze, nach Fehlversuch 1 bis 4 Wartezeit 1 s, 5 s, 30 s, 2 min, nach dem
//!   5. Fehlversuch `dead`. Wiederholungen tragen denselben Body und dieselbe `X-Tell-Delivery`; Zeit und Signatur sind neu.
//! - **Outbox:** `<home>/data/webhooks-outbox.json` (0600, erst beim ersten Ereignis angelegt; JSON statt SQLite wie auf dem
//!   Mac, gleiche Felder). Der Body liegt nur, solange die Zustellung offen ist; bei `delivered`, `dead` und `cancelled` ist
//!   er `null`. Der Log enthält nie Inhalte, auch keine URL.
//! - **Secret:** nie in `webhooks.json`, sondern als Datei `<home>/webhook-secrets/<secret_ref>` (Unix: Rechte 0600).

use crate::fsutil;
use crate::history::{self, Access};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::HashSet;
use std::io::{Read, Write};
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr, TcpStream, ToSocketAddrs};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

pub const CONFIG_FILE: &str = "webhooks.json";
pub const SECRETS_DIR: &str = "webhook-secrets";
pub const SCHEMA: &str = "tell.event.v1";
pub const USER_AGENT: &str = "Tell-Webhooks/1";
/// Ereignisse, die ein Endpunkt abonnieren kann (`webhook.test` ist nie abonnierbar)
pub const EVENTS: [&str; 5] = ["dictation.created", "meeting.started", "meeting.completed", "transcript.ready", "clip.created"];
pub const MIN_SECRET_BYTES: usize = 16;
pub const TIMEOUT: Duration = Duration::from_secs(10);
/// Wartezeit nach Fehlversuch 1 bis 4 in Sekunden
pub const RETRY_WAITS: [u64; 4] = [1, 5, 30, 120];
pub const MAX_ATTEMPTS: u32 = 5;
/// So viele abgeschlossene Zustellungen (ohne Inhalt) bleiben im Log
const KEEP_FINISHED: usize = 200;

// MARK: HMAC

fn sha256(data: &[u8]) -> [u8; 32] {
    Sha256::digest(data).into()
}

/// HMAC-SHA256 nach RFC 2104 (Referenzvektoren: RFC 4231 und `contract/events-v1.md`)
pub fn hmac_sha256(key: &[u8], msg: &[u8]) -> [u8; 32] {
    let mut k = [0u8; 64];
    if key.len() > 64 {
        k[..32].copy_from_slice(&sha256(key));
    } else {
        k[..key.len()].copy_from_slice(key);
    }
    let inner = Sha256::new().chain_update(k.map(|b| b ^ 0x36)).chain_update(msg).finalize();
    Sha256::new().chain_update(k.map(|b| b ^ 0x5c)).chain_update(inner).finalize().into()
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

/// `sha256=<hex>`: HMAC mit dem Secret über `"<timestamp>.<raw_body>"`
pub fn signature(secret: &[u8], timestamp: u64, body: &[u8]) -> String {
    let mut msg = format!("{timestamp}.").into_bytes();
    msg.extend_from_slice(body);
    format!("sha256={}", hex(&hmac_sha256(secret, &msg)))
}

// MARK: Ziel-URL

/// Eine geprüfte Ziel-URL
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Target {
    pub https: bool,
    /// Name ohne eckige Klammern, klein geschrieben
    pub host: String,
    pub port: u16,
    /// Pfad samt Abfrage, beginnt mit `/`
    pub path: String,
    /// `127.0.0.1`, `[::1]` oder `localhost`
    pub loopback: bool,
    /// Der Host ist ein IP-Literal
    pub ip: Option<IpAddr>,
}

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum UrlError {
    #[error("Die Adresse ist leer oder enthält Leerzeichen und Steuerzeichen")]
    Malformed,
    #[error("Nur https:// ist erlaubt (http:// nur für 127.0.0.1, [::1] und localhost)")]
    Scheme,
    #[error("Zugangsdaten in der Adresse (user:pass@) sind nicht erlaubt")]
    Credentials,
    #[error("Mehrdeutige Zahlenform des Hosts (zum Beispiel 2130706433 oder 0x7f.1) ist nicht erlaubt: bitte die gewohnte Schreibweise a.b.c.d")]
    AmbiguousNumber,
    #[error("Die Adresse zeigt auf einen gesperrten Bereich ({0})")]
    Blocked(&'static str),
    #[error("Der Name löst sich nicht auf: {0}")]
    Unresolvable(String),
}

impl UrlError {
    pub fn code(&self) -> &'static str {
        match self {
            UrlError::Malformed => "malformed",
            UrlError::Scheme => "scheme",
            UrlError::Credentials => "credentials",
            UrlError::AmbiguousNumber => "ambiguous_number",
            UrlError::Blocked(_) => "blocked_address",
            UrlError::Unresolvable(_) => "unresolvable",
        }
    }
}

/// Gesperrter Bereich nach der Sperrliste des Contracts (für Remote-Ziele); `None`: erlaubt. IPv4 in IPv6 (`::ffff:a.b.c.d`)
/// gilt als die eingebettete IPv4-Adresse.
pub fn blocked_range(ip: IpAddr) -> Option<&'static str> {
    match ip {
        IpAddr::V4(v4) => blocked_v4(v4),
        IpAddr::V6(v6) => {
            if let Some(v4) = v6.to_ipv4_mapped() {
                return blocked_v4(v4);
            }
            let s = v6.segments();
            if v6.is_unspecified() {
                Some("::")
            } else if s[0] & 0xffc0 == 0xfe80 {
                Some("fe80::/10 Link-Local")
            } else if s[0] & 0xff00 == 0xff00 {
                Some("ff00::/8 Multicast")
            } else if v6 == Ipv6Addr::new(0xfd00, 0x0ec2, 0, 0, 0, 0, 0, 0x0254) {
                Some("fd00:ec2::254 Cloud-Metadata")
            } else {
                None
            }
        }
    }
}

fn blocked_v4(ip: Ipv4Addr) -> Option<&'static str> {
    let o = ip.octets();
    if o[0] == 0 {
        Some("0.0.0.0/8")
    } else if o[0] == 127 {
        Some("127.0.0.0/8 Loopback")
    } else if o[0] == 169 && o[1] == 254 {
        Some("169.254.0.0/16 Link-Local und Cloud-Metadata")
    } else if o[0] >= 224 && o[0] <= 239 {
        Some("224.0.0.0/4 Multicast")
    } else if o[0] >= 240 {
        Some("240.0.0.0/4 reserviert")
    } else if o == [100, 100, 100, 200] {
        Some("100.100.100.200 Cloud-Metadata")
    } else {
        None
    }
}

/// Ein Label, das ein Resolver als Zahl lesen könnte (`2130706433`, `0x7f`, `0177`)
fn numeric_label(l: &str) -> bool {
    let l = l.to_ascii_lowercase();
    match l.strip_prefix("0x") {
        Some(h) => h.bytes().all(|b| b.is_ascii_hexdigit()),
        None => !l.is_empty() && l.bytes().all(|b| b.is_ascii_digit()),
    }
}

/// URL zerlegen und gegen die SSRF-Regeln prüfen (ohne DNS: `resolve` löst Namen auf und prüft jede Antwort)
pub fn parse_url(raw: &str) -> Result<Target, UrlError> {
    let raw = raw.trim();
    if raw.is_empty() || raw.chars().any(|c| c.is_control() || c.is_whitespace()) {
        return Err(UrlError::Malformed);
    }
    let lower = raw.to_ascii_lowercase();
    let (https, rest) = if lower.starts_with("https://") {
        (true, &raw[8..])
    } else if lower.starts_with("http://") {
        (false, &raw[7..])
    } else {
        return Err(UrlError::Scheme);
    };
    let rest = rest.split('#').next().unwrap_or("");
    let end = rest.find(['/', '?']).unwrap_or(rest.len());
    let (authority, tail) = rest.split_at(end);
    if authority.contains('@') {
        return Err(UrlError::Credentials);
    }
    let path = if tail.is_empty() { "/".to_string() } else if tail.starts_with('?') { format!("/{tail}") } else { tail.to_string() };
    let default_port = if https { 443 } else { 80 };
    let port_of = |p: &str| -> Result<u16, UrlError> { p.parse::<u16>().ok().filter(|p| *p > 0).ok_or(UrlError::Malformed) };
    let (host, port) = if let Some(inner) = authority.strip_prefix('[') {
        let (addr, after) = inner.split_once(']').ok_or(UrlError::Malformed)?;
        let port = match after {
            "" => default_port,
            p => port_of(p.strip_prefix(':').ok_or(UrlError::Malformed)?)?,
        };
        (format!("[{}]", addr.to_ascii_lowercase()), port)
    } else {
        match authority.rsplit_once(':') {
            Some((h, p)) => (h.to_ascii_lowercase(), port_of(p)?),
            None => (authority.to_ascii_lowercase(), default_port),
        }
    };
    let bare = host.trim_start_matches('[').trim_end_matches(']').to_string();
    if bare.is_empty() || bare.contains('%') {
        return Err(UrlError::Malformed);
    }
    let ip = if host.starts_with('[') {
        Some(IpAddr::V6(bare.parse::<Ipv6Addr>().map_err(|_| UrlError::Malformed)?))
    } else if bare.split('.').all(numeric_label) {
        // nur die gewohnte Schreibweise a.b.c.d (ohne führende Nullen) ist eindeutig
        Some(IpAddr::V4(bare.parse::<Ipv4Addr>().map_err(|_| UrlError::AmbiguousNumber)?))
    } else if bare.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'.' || b == b'_') && !bare.starts_with(['.', '-']) {
        None
    } else {
        return Err(UrlError::Malformed);
    };
    let loopback = bare == "localhost" || ip == Some(IpAddr::V4(Ipv4Addr::LOCALHOST)) || ip == Some(IpAddr::V6(Ipv6Addr::LOCALHOST));
    if !https && !loopback {
        return Err(UrlError::Scheme);
    }
    if let (Some(ip), false) = (ip, loopback) {
        if let Some(range) = blocked_range(ip) {
            return Err(UrlError::Blocked(range));
        }
    }
    Ok(Target { https, host: bare, port, path, loopback, ip })
}

/// Adressen, an die gesendet wird. Loopback-Namen gehen nie über DNS; jede DNS-Antwort wird gegen die Sperrliste geprüft.
pub fn resolve(t: &Target) -> Result<Vec<SocketAddr>, UrlError> {
    if t.loopback {
        let ip = t.ip.unwrap_or(IpAddr::V4(Ipv4Addr::LOCALHOST));
        return Ok(vec![SocketAddr::new(ip, t.port)]);
    }
    if let Some(ip) = t.ip {
        return Ok(vec![SocketAddr::new(ip, t.port)]);
    }
    let addrs: Vec<SocketAddr> = (t.host.as_str(), t.port).to_socket_addrs().map_err(|_| UrlError::Unresolvable("DNS-Anfrage fehlgeschlagen".into()))?.collect();
    if addrs.is_empty() {
        return Err(UrlError::Unresolvable("keine Adresse".into()));
    }
    if let Some(range) = addrs.iter().find_map(|a| blocked_range(a.ip())) {
        return Err(UrlError::Blocked(range));
    }
    Ok(addrs)
}

// MARK: Konfiguration und Secret

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Endpoint {
    pub id: String,
    pub url: String,
    pub events: Vec<String>,
    pub inline: bool,
    pub enabled: bool,
    pub secret_ref: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Config {
    pub source_device: String,
    pub endpoints: Vec<Endpoint>,
}

fn default_device() -> &'static str {
    if cfg!(windows) { "tell-windows" } else { "tell-linux" }
}

impl Config {
    /// Fehlt die Datei oder ist sie kaputt: `None` (keine Endpunkte, fail-closed). Legt nie etwas an.
    pub fn load(home: &Path) -> Option<Config> {
        let v: Value = serde_json::from_slice(&std::fs::read(home.join(CONFIG_FILE)).ok()?).ok()?;
        if !v.is_object() || v["schema"].as_i64() != Some(1) {
            return None;
        }
        let endpoints = v["endpoints"]
            .as_array()?
            .iter()
            .filter_map(|e| {
                let events = e["events"].as_array()?.iter().filter_map(|x| x.as_str()).filter(|x| EVENTS.contains(x)).map(str::to_string).collect();
                Some(Endpoint {
                    id: e["id"].as_str().filter(|s| !s.is_empty() && s.len() <= 128)?.to_string(),
                    url: e["url"].as_str()?.to_string(),
                    events,
                    inline: e["payload_mode"].as_str() == Some("inline"),
                    enabled: e["enabled"].as_bool().unwrap_or(false),
                    secret_ref: e["secret_ref"].as_str()?.to_string(),
                })
            })
            .collect();
        let device = v["source_device"].as_str().map(str::trim).filter(|s| !s.is_empty() && s.len() <= 64).unwrap_or(default_device());
        Some(Config { source_device: device.to_string(), endpoints })
    }

    /// Aktive Endpunkte für ein Ereignis (eingeschaltet, abonniert, URL formal erlaubt)
    pub fn active_for(&self, event: &str) -> Vec<&Endpoint> {
        self.endpoints.iter().filter(|e| e.enabled && e.events.iter().any(|x| x == event) && parse_url(&e.url).is_ok()).collect()
    }
}

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum SecretError {
    #[error("Secret fehlt ({0})")]
    Missing(String),
    #[error("Secret ist kürzer als {MIN_SECRET_BYTES} Byte")]
    TooShort,
    #[error("Secret-Datei ist für andere Nutzer lesbar: chmod 600")]
    Permissions,
}

fn valid_ref(r: &str) -> bool {
    !r.is_empty() && r.len() <= 128 && !r.starts_with('.') && r.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
}

/// Secret des Endpunkts aus `<home>/webhook-secrets/<secret_ref>`. Kein Pfad aus der Konfiguration: nur ein bereinigter Name.
pub fn load_secret(home: &Path, secret_ref: &str) -> Result<Vec<u8>, SecretError> {
    if !valid_ref(secret_ref) {
        return Err(SecretError::Missing("ungültiger Name".into()));
    }
    let path = home.join(SECRETS_DIR).join(secret_ref);
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = std::fs::metadata(&path).map_err(|_| SecretError::Missing(secret_ref.into()))?.permissions().mode();
        if mode & 0o077 != 0 {
            return Err(SecretError::Permissions);
        }
    }
    let mut bytes = std::fs::read(&path).map_err(|_| SecretError::Missing(secret_ref.into()))?;
    while bytes.last().is_some_and(|b| matches!(b, b'\n' | b'\r')) {
        bytes.pop();
    }
    if bytes.len() < MIN_SECRET_BYTES {
        return Err(SecretError::TooShort);
    }
    Ok(bytes)
}

// MARK: Ereignis

fn now_secs() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
}

/// Schlüssel sortiert, kompakt (wie `JSONSerialization` mit `.sortedKeys` auf dem Mac)
pub fn canonical(v: &Value) -> String {
    match v {
        Value::Object(m) => {
            let mut keys: Vec<&String> = m.keys().collect();
            keys.sort();
            let items: Vec<String> = keys.iter().map(|k| format!("{}:{}", Value::String((*k).clone()), canonical(&m[*k]))).collect();
            format!("{{{}}}", items.join(","))
        }
        Value::Array(a) => format!("[{}]", a.iter().map(canonical).collect::<Vec<_>>().join(",")),
        other => other.to_string(),
    }
}

/// Der Umschlag aus dem Contract. `extra` (nur bei `inline`) kommt in `data` neben `resource`.
pub fn envelope(device: &str, event: &str, event_id: &str, resource_id: &str, resource: &str, inline: Option<Value>) -> String {
    let mut data = json!({"resource": resource});
    if let (Some(Value::Object(extra)), Some(d)) = (&inline, data.as_object_mut()) {
        for (k, v) in extra {
            d.insert(k.clone(), v.clone());
        }
    }
    canonical(&json!({
        "schema": SCHEMA, "event_id": event_id, "event": event, "occurred_at": history::iso_utc(now_secs() as f64),
        "source_device": device, "resource_id": resource_id,
        "payload_mode": if inline.is_some() { "inline" } else { "id_only" }, "data": data,
    }))
}

// MARK: Übertragung

/// Sendet einen fertigen POST; `Ok(Statuscode)` bei jeder Antwort, `Err` ohne Inhalte und ohne URL bei Netzfehlern
pub trait Transport: Send + Sync {
    fn post(&self, t: &Target, addrs: &[SocketAddr], headers: &[(String, String)], body: &[u8]) -> Result<u16, String>;
}

pub struct SystemTransport;

fn host_header(t: &Target) -> String {
    let host = if t.host.contains(':') { format!("[{}]", t.host) } else { t.host.clone() };
    if (t.https && t.port == 443) || (!t.https && t.port == 80) { host } else { format!("{host}:{}", t.port) }
}

impl Transport for SystemTransport {
    fn post(&self, t: &Target, addrs: &[SocketAddr], headers: &[(String, String)], body: &[u8]) -> Result<u16, String> {
        if t.https { post_https(t, addrs, headers, body) } else { post_plain(t, addrs, headers, body) }
    }
}

/// `http://` nur zu Loopback: kein TLS nötig, rohes HTTP/1.1, nie Weiterleitungen
fn post_plain(t: &Target, addrs: &[SocketAddr], headers: &[(String, String)], body: &[u8]) -> Result<u16, String> {
    let deadline = Instant::now() + TIMEOUT;
    let left = || deadline.saturating_duration_since(Instant::now()).max(Duration::from_millis(1));
    let mut stream = TcpStream::connect_timeout(addrs.first().ok_or("keine Adresse")?, left()).map_err(|e| format!("Verbindung: {}", io_kind(&e)))?;
    let _ = stream.set_nodelay(true);
    let mut head = format!("POST {} HTTP/1.1\r\nHost: {}\r\nContent-Length: {}\r\nConnection: close\r\n", t.path, host_header(t), body.len());
    for (k, v) in headers {
        head.push_str(&format!("{k}: {v}\r\n"));
    }
    head.push_str("\r\n");
    stream.set_write_timeout(Some(left())).map_err(|e| e.to_string())?;
    stream.write_all(head.as_bytes()).and_then(|()| stream.write_all(body)).map_err(|e| format!("Senden: {}", io_kind(&e)))?;
    let mut raw = Vec::new();
    let mut chunk = [0u8; 1024];
    while !raw.windows(2).any(|w| w == b"\r\n") && raw.len() < 8192 {
        stream.set_read_timeout(Some(left())).map_err(|e| e.to_string())?;
        match stream.read(&mut chunk) {
            Ok(0) => break,
            Ok(n) => raw.extend_from_slice(&chunk[..n]),
            Err(e) => return Err(format!("Antwort: {}", io_kind(&e))),
        }
    }
    let line = String::from_utf8_lossy(&raw);
    line.split_whitespace().nth(1).and_then(|c| c.parse::<u16>().ok()).ok_or_else(|| "keine HTTP-Antwort".to_string())
}

fn io_kind(e: &std::io::Error) -> &'static str {
    use std::io::ErrorKind::*;
    match e.kind() {
        TimedOut | WouldBlock => "Zeitüberschreitung",
        ConnectionRefused => "abgelehnt",
        ConnectionReset | ConnectionAborted | BrokenPipe => "abgebrochen",
        _ => "Fehler",
    }
}

/// `https://` über `curl` (auf Linux im System, ab Windows 10 als `curl.exe`), die geprüfte Adresse festgenagelt
fn post_https(t: &Target, addrs: &[SocketAddr], headers: &[(String, String)], body: &[u8]) -> Result<u16, String> {
    use std::process::{Command, Stdio};
    let mut cmd = Command::new(if cfg!(windows) { "curl.exe" } else { "curl" });
    let secs = TIMEOUT.as_secs().to_string();
    cmd.args(["-sS", "--proto", "=https", "--noproxy", "*", "--max-time", &secs, "--connect-timeout", &secs, "-o", if cfg!(windows) { "NUL" } else { "/dev/null" }, "-w", "%{http_code}", "-X", "POST"]);
    if t.ip.is_none() {
        let addr = addrs.first().ok_or("keine Adresse")?.ip();
        let addr = if addr.is_ipv6() { format!("[{addr}]") } else { addr.to_string() };
        cmd.args(["--resolve", &format!("{}:{}:{addr}", t.host, t.port)]);
    }
    for (k, v) in headers {
        cmd.args(["-H", &format!("{k}: {v}")]);
    }
    let host = if t.host.contains(':') { format!("[{}]", t.host) } else { t.host.clone() };
    cmd.args(["--data-binary", "@-", &format!("https://{host}:{}{}", t.port, t.path)]);
    cmd.stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::null());
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        cmd.creation_flags(0x0800_0000); // CREATE_NO_WINDOW
    }
    let mut child = cmd.spawn().map_err(|_| "curl fehlt".to_string())?;
    let mut stdin = child.stdin.take().ok_or("curl ohne Eingang")?;
    let body = body.to_vec();
    let writer = std::thread::spawn(move || stdin.write_all(&body));
    let out = child.wait_with_output().map_err(|_| "curl abgebrochen".to_string())?;
    let _ = writer.join();
    if !out.status.success() {
        return Err(format!("curl-Fehler {}", out.status.code().map_or("?".to_string(), |c| c.to_string())));
    }
    String::from_utf8_lossy(&out.stdout).trim().parse::<u16>().map_err(|_| "keine HTTP-Antwort".to_string())
}

fn headers_for(event: &str, delivery: &str, timestamp: u64, signature: String) -> Vec<(String, String)> {
    vec![
        ("Content-Type".into(), "application/json; charset=utf-8".into()),
        ("User-Agent".into(), USER_AGENT.into()),
        ("X-Tell-Event".into(), event.into()),
        ("X-Tell-Delivery".into(), delivery.into()),
        ("X-Tell-Timestamp".into(), timestamp.to_string()),
        ("X-Tell-Signature-256".into(), signature),
    ]
}

/// Ein Versuch: URL prüfen, auflösen, signieren, senden. `Err` enthält nie Inhalte und nie die URL.
fn attempt(transport: &dyn Transport, url: &str, secret: &[u8], event: &str, delivery: &str, body: &str) -> Result<u16, String> {
    let target = parse_url(url).map_err(|e| format!("URL abgelehnt ({})", e.code()))?;
    let addrs = resolve(&target).map_err(|e| format!("URL abgelehnt ({})", e.code()))?;
    let ts = now_secs();
    let headers = headers_for(event, delivery, ts, signature(secret, ts, body.as_bytes()));
    transport.post(&target, &addrs, &headers, body.as_bytes())
}

// MARK: Outbox

static OUTBOX_LOCK: Mutex<()> = Mutex::new(());
static RUNNING: Mutex<Option<HashSet<String>>> = Mutex::new(None);

pub fn outbox_path(home: &Path) -> PathBuf {
    home.join("data").join("webhooks-outbox.json")
}

/// Liest die Outbox, wendet `f` an und schreibt sie zurück (nur wenn `f` etwas geändert hat). Nie ohne Sperre.
fn with_outbox<R>(home: &Path, create: bool, f: impl FnOnce(&mut Vec<Value>) -> R) -> Option<R> {
    let _guard = OUTBOX_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let path = outbox_path(home);
    let mut rows: Vec<Value> = match std::fs::read(&path) {
        Ok(b) => serde_json::from_slice::<Value>(&b).ok().and_then(|v| v["deliveries"].as_array().cloned()).unwrap_or_default(),
        Err(_) if create => vec![],
        Err(_) => return None,
    };
    let before = Value::Array(rows.clone());
    let out = f(&mut rows);
    if Value::Array(rows.clone()) != before {
        let finished = rows.iter().filter(|r| r["status"] != "pending").count();
        let mut drop_n = finished.saturating_sub(KEEP_FINISHED);
        rows.retain(|r| r["status"] == "pending" || { let keep = drop_n == 0; drop_n = drop_n.saturating_sub(1); keep });
        let _ = fsutil::write_atomic(&path, serde_json::to_vec_pretty(&json!({"schema": 1, "deliveries": rows})).unwrap_or_default().as_slice());
    }
    Some(out)
}

/// Zustell-Log ohne Inhalte (`status`, `http_code`, `attempts`, `last_error`), neueste zuletzt; ohne Outbox leer
pub fn log(home: &Path) -> Vec<Value> {
    with_outbox(home, false, |rows| rows.iter().map(|r| { let mut r = r.clone(); r["body"] = Value::Null; r }).collect()).unwrap_or_default()
}

fn finish(row: &mut Value, status: &str) {
    row["status"] = json!(status);
    row["body"] = Value::Null;
    row["next_at"] = Value::Null;
}

/// Zustellung, bis sie `delivered`, `dead` oder `cancelled` ist. Blockiert (Wartezeiten schläft sie aus), also im eigenen Thread.
fn run_delivery(home: &Path, id: &str, transport: &dyn Transport, waits: &[u64]) {
    loop {
        let Some(Some(row)) = with_outbox(home, false, |rows| rows.iter().find(|r| r["delivery_id"] == id && r["status"] == "pending").cloned()) else { return };
        let (event, endpoint_id) = (row["event"].as_str().unwrap_or("").to_string(), row["endpoint_id"].as_str().unwrap_or("").to_string());
        let cancel = |reason: &str| {
            with_outbox(home, false, |rows| {
                if let Some(r) = rows.iter_mut().find(|r| r["delivery_id"] == id) {
                    finish(r, "cancelled");
                    r["last_error"] = json!(reason);
                }
            });
        };
        // Der Mensch kann zwischen den Versuchen alles zurücknehmen: Endpunkt, Freigabe, Secret
        let endpoint = Config::load(home).and_then(|c| c.endpoints.into_iter().find(|e| e.id == endpoint_id && e.enabled && e.events.contains(&event)));
        let Some(endpoint) = endpoint else { return cancel("Endpunkt entfernt oder ausgeschaltet") };
        if event == "dictation.created" && !Access::load(home).dictations {
            return cancel("Freigabe für Diktate zurückgenommen");
        }
        let secret = match load_secret(home, &endpoint.secret_ref) {
            Ok(s) => s,
            Err(e) => return cancel(&e.to_string()),
        };
        let result = attempt(transport, &endpoint.url, &secret, &event, id, row["body"].as_str().unwrap_or(""));
        let attempts = row["attempts"].as_u64().unwrap_or(0) as u32 + 1;
        let delivered = matches!(result, Ok(200..=299));
        let wait = (!delivered && attempts < MAX_ATTEMPTS).then(|| waits.get(attempts as usize - 1).copied().unwrap_or(120));
        with_outbox(home, false, |rows| {
            if let Some(r) = rows.iter_mut().find(|r| r["delivery_id"] == id) {
                r["attempts"] = json!(attempts);
                r["http_code"] = result.as_ref().map(|c| json!(c)).unwrap_or(Value::Null);
                r["last_error"] = match &result {
                    Ok(200..=299) => Value::Null,
                    Ok(code) => json!(format!("HTTP {code}")),
                    Err(e) => json!(e),
                };
                match wait {
                    _ if delivered => finish(r, "delivered"),
                    None => finish(r, "dead"),
                    Some(w) => r["next_at"] = json!(now_secs() + w),
                }
            }
        });
        match wait {
            Some(w) if !delivered => std::thread::sleep(Duration::from_secs(w)),
            _ => return,
        }
    }
}

/// Startet `run_delivery` in einem Thread, höchstens einmal je Zustellung und Prozess
fn spawn_delivery(home: PathBuf, id: String, transport: Arc<dyn Transport>, waits: Vec<u64>) {
    let fresh = RUNNING.lock().unwrap_or_else(|e| e.into_inner()).get_or_insert_with(HashSet::new).insert(id.clone());
    if !fresh {
        return;
    }
    let _ = std::thread::Builder::new().name("tell-webhook".into()).spawn(move || {
        run_delivery(&home, &id, &*transport, &waits);
        if let Some(set) = RUNNING.lock().unwrap_or_else(|e| e.into_inner()).as_mut() {
            set.remove(&id);
        }
    });
}

/// Offene Zustellungen nach einem Neustart weiterführen (billig: ohne Outbox ein einziger Dateizugriff)
pub fn resume(home: &Path) {
    resume_with(home, Arc::new(SystemTransport), RETRY_WAITS.to_vec());
}

pub fn resume_with(home: &Path, transport: Arc<dyn Transport>, waits: Vec<u64>) {
    let open: Vec<String> = with_outbox(home, false, |rows| rows.iter().filter(|r| r["status"] == "pending").filter_map(|r| r["delivery_id"].as_str().map(str::to_string)).collect()).unwrap_or_default();
    for id in open {
        spawn_delivery(home.to_path_buf(), id, transport.clone(), waits.clone());
    }
}

// MARK: Diktat

/// Darf dieses Diktat überhaupt ein Ereignis auslösen? Gleiche Freigabe und Filter wie `tell history`.
pub fn dictation_permitted(home: &Path, recordings: &Path, id: &str, text: &str) -> bool {
    let access = Access::load(home);
    if !access.dictations {
        return false;
    }
    // ohne lesbare Meta-Daten (App) und ohne Rohtext gilt nur der fertige Text; ein Fehler dort sperrt nie weniger
    match history::read_row(recordings, id, None) {
        Some(row) => {
            !access.is_protected_app(row.app.as_deref(), row.exe.as_deref()) && !access.mentions_label(&row.text) && !access.mentions_label(&row.raw_text) && !access.mentions_label(text)
        }
        None => false,
    }
}

/// Ein Diktat ist fertig und gespeichert: `dictation.created` an alle aktiven Endpunkte, ohne zu blockieren.
/// Ohne aktiven Endpunkt kehrt die Funktion nach einem Dateizugriff zurück.
pub fn dictation_created(home: &Path, recordings: &Path, id: &str, text: &str) {
    dictation_created_with(home, recordings, id, text, Arc::new(SystemTransport), RETRY_WAITS.to_vec());
}

pub fn dictation_created_with(home: &Path, recordings: &Path, id: &str, text: &str, transport: Arc<dyn Transport>, waits: Vec<u64>) {
    let Some(config) = Config::load(home) else { return };
    if config.active_for("dictation.created").is_empty() {
        return;
    }
    let (home, recordings, id, text) = (home.to_path_buf(), recordings.to_path_buf(), id.to_string(), text.to_string());
    let _ = std::thread::Builder::new().name("tell-webhook-enqueue".into()).spawn(move || {
        if !dictation_permitted(&home, &recordings, &id, &text) {
            return;
        }
        let Some(config) = Config::load(&home) else { return };
        let row = history::read_row(&recordings, &id, None);
        let event_id = fsutil::uuid_v4();
        for ep in config.active_for("dictation.created") {
            // fail-closed: ohne gültiges Secret wird nicht einmal eingereiht
            if load_secret(&home, &ep.secret_ref).is_err() {
                continue;
            }
            let inline = ep.inline.then(|| {
                let mut d = json!({"text": text});
                if let Some(app) = row.as_ref().and_then(|r| r.app.clone()) {
                    d["app"] = json!(app);
                }
                d
            });
            let delivery_id = fsutil::uuid_v4();
            let body = envelope(&config.source_device, "dictation.created", &event_id, &id, "dictation", inline);
            let entry = json!({"delivery_id": delivery_id, "endpoint_id": ep.id, "event_id": event_id, "event": "dictation.created", "status": "pending",
                               "attempts": 0, "http_code": null, "last_error": null, "created_at": now_secs(), "next_at": now_secs(), "body": body});
            with_outbox(&home, true, |rows| rows.push(entry));
            spawn_delivery(home.clone(), delivery_id, transport.clone(), waits.clone());
        }
    });
}

// MARK: Test

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum TestError {
    #[error("{0}")]
    Url(#[from] UrlError),
    #[error("Kein konfigurierter Endpunkt mit dieser ID oder Adresse. Endpunkte stehen in webhooks.json (mit secret_ref auf eine Secret-Datei).")]
    NotConfigured,
    #[error("{0}")]
    Secret(#[from] SecretError),
    #[error("{0}")]
    Send(String),
}

impl TestError {
    pub fn code(&self) -> &'static str {
        match self {
            TestError::Url(e) => e.code(),
            TestError::NotConfigured => "not_configured",
            TestError::Secret(_) => "secret",
            TestError::Send(_) => "send_failed",
        }
    }
}

/// Ergebnis von `tell webhook test`
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TestResult {
    pub endpoint_id: String,
    pub http_code: u16,
    pub delivered: bool,
    pub millis: u128,
}

/// `webhook.test` an einen konfigurierten Endpunkt (ID oder genau dessen URL): ein Versuch, keine Outbox, keine Wiederholung.
/// Gleiche Regeln wie im Betrieb: URL-Sperrliste, Secret, Signatur. Ein Endpunkt, der nicht in `webhooks.json` steht, wird nie angesprochen.
pub fn send_test(home: &Path, url_or_id: &str, transport: &dyn Transport) -> Result<TestResult, TestError> {
    let key = url_or_id.trim();
    let cfg = Config::load(home);
    let ep = cfg.as_ref().and_then(|c| c.endpoints.iter().find(|e| e.id == key || e.url == key));
    // auch ohne Endpunkt zuerst die URL prüfen: die Sperrliste gilt auch für Eingaben, die nie gesendet werden
    if let Some(url) = ep.map(|e| e.url.as_str()).or_else(|| (key.contains("://")).then_some(key)) {
        resolve(&parse_url(url)?)?;
    }
    let (cfg, ep) = (cfg.as_ref().ok_or(TestError::NotConfigured)?, ep.ok_or(TestError::NotConfigured)?);
    let secret = load_secret(home, &ep.secret_ref)?;
    let (delivery, event_id) = (fsutil::uuid_v4(), fsutil::uuid_v4());
    let body = envelope(&cfg.source_device, "webhook.test", &event_id, &ep.id, "test", None);
    let started = Instant::now();
    let code = attempt(transport, &ep.url, &secret, "webhook.test", &delivery, &body).map_err(TestError::Send)?;
    Ok(TestResult { endpoint_id: ep.id.clone(), http_code: code, delivered: (200..300).contains(&code), millis: started.elapsed().as_millis() })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hmac_reference_vectors() {
        // contract/events-v1.md
        assert_eq!(
            signature(b"whsec_test_secret_0123456789abcdef", 1765268130, br#"{"schema":"tell.event.v1"}"#),
            "sha256=3bb1991d26ae67dc191c8721c9bc9a2214bc0594e68f874918118df43b33bb0f"
        );
        // RFC 4231, Testfall 2
        assert_eq!(hex(&hmac_sha256(b"Jefe", b"what do ya want for nothing?")), "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843");
        // Schlüssel länger als der Block (RFC 4231, Testfall 6)
        assert_eq!(hex(&hmac_sha256(&[0xaa; 131], b"Test Using Larger Than Block-Size Key - Hash Key First")), "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54");
    }

    #[test]
    fn ssrf_table() {
        for ok in ["https://hooks.example.org/tell", "http://127.0.0.1:8080/x", "http://[::1]:9/x", "http://localhost/x", "https://10.0.0.5/x", "https://100.64.0.1/x", "https://192.168.1.2:8443/x"] {
            assert!(parse_url(ok).is_ok(), "{ok}");
        }
        for bad in [
            "http://example.com", "ftp://x.org", "https://user:pw@example.com", "https://2130706433/", "https://0x7f.1/", "https://0177.0.0.1/", "https://127.0.0.2/",
            "https://169.254.169.254/latest", "https://100.100.100.200/", "https://0.0.0.0/", "https://224.0.0.1/", "https://240.0.0.1/", "https://[::]/", "https://[fe80::1]/",
            "https://[ff02::1]/", "https://[fd00:ec2::254]/", "https://[::ffff:127.0.0.1]/", "https://[::ffff:169.254.169.254]/", "http://10.0.0.5/", "https://exa mple.com", "",
        ] {
            assert!(parse_url(bad).is_err(), "{bad}");
        }
    }

    struct Recorder(Mutex<Vec<(Vec<(String, String)>, Vec<u8>)>>, Mutex<Vec<u16>>);
    impl Transport for Recorder {
        fn post(&self, _: &Target, _: &[SocketAddr], h: &[(String, String)], b: &[u8]) -> Result<u16, String> {
            self.0.lock().unwrap().push((h.to_vec(), b.to_vec()));
            let mut answers = self.1.lock().unwrap();
            Ok(if answers.is_empty() { 200 } else { answers.remove(0) })
        }
    }

    fn setup(dictations: bool, secret: &str) -> tempfile::TempDir {
        let home = tempfile::tempdir().unwrap();
        let rec = home.path().join("data/recordings");
        std::fs::create_dir_all(&rec).unwrap();
        std::fs::write(rec.join("rec-1.txt"), "Hallo Welt").unwrap();
        std::fs::write(home.path().join("webhooks.json"), json!({"schema": 1, "endpoints": [{"id": "ep-1", "url": "http://127.0.0.1:9/hook", "events": ["dictation.created"], "payload_mode": "inline", "enabled": true, "secret_ref": "tell.webhook.ep-1"}]}).to_string()).unwrap();
        std::fs::create_dir_all(home.path().join(SECRETS_DIR)).unwrap();
        let sp = home.path().join(SECRETS_DIR).join("tell.webhook.ep-1");
        std::fs::write(&sp, secret).unwrap();
        fsutil::set_mode(&sp, 0o600);
        if dictations {
            std::fs::write(home.path().join(history::ACCESS_FILE), r#"{"dictations": true}"#).unwrap();
        }
        home
    }

    fn wait_for(home: &Path, f: impl Fn(&[Value]) -> bool) -> Vec<Value> {
        for _ in 0..200 {
            let l = log(home);
            if f(&l) {
                return l;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        log(home)
    }

    #[test]
    fn dictation_is_signed_inline_and_retried_then_logged_without_content() {
        let home = setup(true, "whsec_test_secret_0123456789abcdef");
        let t = Arc::new(Recorder(Mutex::new(vec![]), Mutex::new(vec![500, 200])));
        dictation_created_with(home.path(), &home.path().join("data/recordings"), "rec-1", "Hallo Welt", t.clone(), vec![0, 0, 0, 0]);
        let l = wait_for(home.path(), |l| l.first().is_some_and(|r| r["status"] == "delivered"));
        assert_eq!((l[0]["attempts"].clone(), l[0]["status"].clone(), l[0]["body"].clone()), (json!(2), json!("delivered"), Value::Null));
        let calls = t.0.lock().unwrap();
        assert_eq!(calls.len(), 2);
        let (h, body) = &calls[0];
        let get = |n: &str| h.iter().find(|(k, _)| k == n).map(|(_, v)| v.clone()).unwrap();
        assert_eq!(get("X-Tell-Event"), "dictation.created");
        let sig = signature(b"whsec_test_secret_0123456789abcdef", get("X-Tell-Timestamp").parse().unwrap(), body);
        assert_eq!(get("X-Tell-Signature-256"), sig);
        assert_eq!(get("X-Tell-Delivery"), calls[1].0.iter().find(|(k, _)| k == "X-Tell-Delivery").unwrap().1, "Wiederholung: dieselbe Zustellungs-ID");
        assert_eq!(calls[0].1, calls[1].1, "Wiederholung: derselbe Body");
        let v: Value = serde_json::from_slice(body).unwrap();
        assert_eq!((v["schema"].clone(), v["payload_mode"].clone(), v["data"]["text"].clone(), v["resource_id"].clone()), (json!(SCHEMA), json!("inline"), json!("Hallo Welt"), json!("rec-1")));
        assert!(!std::fs::read_to_string(outbox_path(home.path())).unwrap().contains("Hallo Welt"), "Log und Outbox ohne Inhalte nach der Zustellung");
    }

    #[test]
    fn nothing_is_sent_without_optin_label_secret_or_endpoint() {
        let cases: Vec<(&str, Box<dyn Fn() -> tempfile::TempDir>)> = vec![
            ("Freigabe aus", Box::new(|| setup(false, "whsec_test_secret_0123456789abcdef"))),
            ("Secret zu kurz", Box::new(|| setup(true, "kurz"))),
            ("Kunde im Text", Box::new(|| {
                let h = setup(true, "whsec_test_secret_0123456789abcdef");
                std::fs::write(h.path().join("data/recordings/rec-1.txt"), "Rechnung für den Kunde Müller").unwrap();
                h
            })),
            ("keine webhooks.json", Box::new(|| {
                let h = setup(true, "whsec_test_secret_0123456789abcdef");
                std::fs::remove_file(h.path().join(CONFIG_FILE)).unwrap();
                h
            })),
        ];
        for (name, make) in cases {
            let home = make();
            let text = std::fs::read_to_string(home.path().join("data/recordings/rec-1.txt")).unwrap();
            let t = Arc::new(Recorder(Mutex::new(vec![]), Mutex::new(vec![])));
            dictation_created_with(home.path(), &home.path().join("data/recordings"), "rec-1", &text, t.clone(), vec![0]);
            std::thread::sleep(Duration::from_millis(150));
            assert!(t.0.lock().unwrap().is_empty(), "{name}: es wurde gesendet");
            assert!(!outbox_path(home.path()).exists(), "{name}: Outbox angelegt");
        }
    }
}
