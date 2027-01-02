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

use crate::{connections, fsutil};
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
pub const EVENTS: [&str; 6] = ["dictation.created", "meeting.started", "meeting.completed", "meeting.failed", "transcript.ready", "clip.created"];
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

/// Gesperrter Bereich nach der Sperrliste des Contracts (für Remote-Ziele); `None`: erlaubt. IPv4 in IPv6 (mapped, kompatibel, NAT64, 6to4)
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
            } else if v6.is_loopback() {
                Some("::1 Loopback")
            } else if s[..6] == [0; 6] || s[..6] == [0x0064, 0xff9b, 0, 0, 0, 0] {
                blocked_v4(Ipv4Addr::from((u32::from(s[6]) << 16) | u32::from(s[7])))
            } else if s[0] == 0x2002 {
                blocked_v4(Ipv4Addr::from((u32::from(s[1]) << 16) | u32::from(s[2])))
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
    let loopback = bare == "localhost" || ip == Some(IpAddr::V4(Ipv4Addr::LOCALHOST)) || host == "[::1]";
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
/// Unter Windows liegt das Secret versiegelt (DPAPI, [`crate::connections::sealer`]); ein altes Klartext-Secret wird beim
/// ersten Lesen versiegelt zurückgeschrieben.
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
    let mut bytes = crate::connections::read_secret(crate::connections::sealer(), &path)
        .ok()
        .flatten()
        .ok_or_else(|| SecretError::Missing(secret_ref.into()))?;
    while bytes.last().is_some_and(|b| matches!(b, b'\n' | b'\r')) {
        bytes.pop();
    }
    if bytes.len() < MIN_SECRET_BYTES {
        return Err(SecretError::TooShort);
    }
    Ok(bytes)
}

// MARK: Verwaltung (Einstellungen › Agents)

/// Anzeige-Namen der abonnierbaren Ereignisse: `meeting.completed` ist „Meeting beendet“, `transcript.ready` ist
/// „Meeting transkribiert“ (Namen laut `contract/events-v1.md`).
pub const EVENT_LABELS: [(&str, &str); 6] = [
    ("meeting.started", "Meeting gestartet"),
    ("meeting.completed", "Meeting beendet"),
    ("transcript.ready", "Meeting transkribiert"),
    ("meeting.failed", "Meeting fehlgeschlagen"),
    ("dictation.created", "Neues Diktat"),
    ("clip.created", "Neuer Clip"),
];

fn raw_config(home: &Path) -> Result<Value, String> {
    match std::fs::read(home.join(CONFIG_FILE)) {
        Ok(bytes) => serde_json::from_slice::<Value>(&bytes)
            .ok()
            .filter(|v| v.is_object() && v["schema"].as_i64() == Some(1) && v["endpoints"].is_array())
            .ok_or_else(|| "webhooks.json ist beschädigt und bleibt unverändert.".to_string()),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(json!({"schema": 1, "endpoints": []})),
        Err(e) => Err(e.to_string()),
    }
}

fn save_config(home: &Path, v: &Value) -> Result<(), String> {
    fsutil::write_atomic(&home.join(CONFIG_FILE), &serde_json::to_vec_pretty(v).map_err(|e| e.to_string())?).map_err(|e| e.to_string())
}

/// Endpunkte für die Oberfläche: nie das Secret, nur ob es lesbar ist
pub fn endpoints_json(home: &Path) -> Vec<Value> {
    Config::load(home)
        .map(|c| {
            c.endpoints
                .iter()
                .map(|e| json!({"id": e.id, "url": e.url, "events": e.events, "enabled": e.enabled,
                    "secretOk": load_secret(home, &e.secret_ref).is_ok(), "urlOk": parse_url(&e.url).is_ok()}))
                .collect()
        })
        .unwrap_or_default()
}

/// Endpunkt anlegen. `secret` (32 Zufallsbytes) und `id` kommen vom Aufrufer. Rückgabe: Eintrag und Signatur-Secret
/// (`whsec_…`), das genau einmal angezeigt wird.
pub fn add_endpoint(home: &Path, url: &str, events: &[String], id: &str, secret: [u8; 32]) -> Result<(Value, String), String> {
    let url = url.trim();
    parse_url(url).map_err(|e| format!("Adresse abgelehnt: {e}"))?;
    if events.is_empty() || events.iter().any(|e| !EVENTS.contains(&e.as_str())) {
        return Err("Mindestens ein bekanntes Ereignis auswählen.".into());
    }
    if id.is_empty() || id.len() > 64 || !id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-') {
        return Err("Ungültige ID.".into());
    }
    let mut cfg = raw_config(home)?;
    let list = cfg["endpoints"].as_array_mut().ok_or("webhooks.json ist beschädigt.")?;
    if list.len() >= 16 {
        return Err("Höchstens 16 Webhooks.".into());
    }
    if list.iter().any(|e| e["id"] == id) {
        return Err("ID schon vergeben.".into());
    }
    let secret_ref = format!("tell.webhook.{id}");
    let secret_text = format!("whsec_{}", hex(&secret));
    let secret_path = home.join(SECRETS_DIR).join(&secret_ref);
    crate::connections::write_secret(crate::connections::sealer(), &secret_path, secret_text.as_bytes()).map_err(|e| e.to_string())?;
    let mut events: Vec<String> = events.to_vec();
    events.sort();
    events.dedup();
    let entry = json!({"id": id, "url": url, "events": events, "payload_mode": "id_only", "enabled": true, "secret_ref": secret_ref});
    list.push(entry.clone());
    if let Err(e) = save_config(home, &cfg) {
        // Kein Endpunkt ohne Eintrag: das eben geschriebene Secret nicht als Waise liegen lassen
        let _ = std::fs::remove_file(&secret_path);
        return Err(e);
    }
    Ok((entry, secret_text))
}

pub fn set_endpoint_enabled(home: &Path, id: &str, enabled: bool) -> Result<(), String> {
    let mut cfg = raw_config(home)?;
    let ep = cfg["endpoints"]
        .as_array_mut()
        .and_then(|l| l.iter_mut().find(|e| e["id"] == id))
        .ok_or("Webhook nicht gefunden.")?;
    ep["enabled"] = json!(enabled);
    save_config(home, &cfg)
}

/// Endpunkt und sein Secret entfernen; offene Zustellungen brechen beim nächsten Versuch ab (kein Endpunkt, kein Secret)
pub fn remove_endpoint(home: &Path, id: &str) -> Result<(), String> {
    let mut cfg = raw_config(home)?;
    let list = cfg["endpoints"].as_array_mut().ok_or("webhooks.json ist beschädigt.")?;
    let pos = list.iter().position(|e| e["id"] == id).ok_or("Webhook nicht gefunden.")?;
    let removed = list.remove(pos);
    save_config(home, &cfg)?;
    if let Some(r) = removed["secret_ref"].as_str().filter(|r| valid_ref(r)) {
        match std::fs::remove_file(home.join(SECRETS_DIR).join(r)) {
            Err(e) if e.kind() != std::io::ErrorKind::NotFound => return Err(e.to_string()),
            _ => {}
        }
    }
    Ok(())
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

const REVOKED: &str = "Freigabe zurückgenommen";

/// Ein Meeting meldet sich nur, wenn Agents es auch lesen dürfen. Liest den Stand jedes Mal neu von der Platte.
fn meeting_permitted(home: &Path, id: &str) -> bool {
    connections::Connections::new(home).is_shared(id)
}

fn permits_attempt(home: &Path, event: &str, body: &str) -> bool {
    if connections::privacy_locked(home) { return false; }
    let Ok(data) = serde_json::from_str::<Value>(body) else { return false };
    if data["event"] != event { return false; }
    match event {
        "meeting.started" | "meeting.completed" | "transcript.ready" | "meeting.failed" =>
            data["data"] == json!({"resource":"meeting"}) && data["payload_mode"] == "id_only"
                && data["resource_id"].as_str().is_some_and(|id| meeting_permitted(home, id)),
        "dictation.created" => data["data"]["resource"] == "dictation" && Access::load(home).dictations,
        "webhook.test" => data["data"]["resource"] == "test",
        _ => false,
    }
}

/// Ein Versuch: URL prüfen, auflösen, signieren, senden. `Err` enthält nie Inhalte und nie die URL.
fn attempt(home: &Path, transport: &dyn Transport, url: &str, secret: &[u8], event: &str, delivery: &str, body: &str) -> Result<u16, String> {
    let target = parse_url(url).map_err(|e| format!("URL abgelehnt ({})", e.code()))?;
    let addrs = resolve(&target).map_err(|e| format!("URL abgelehnt ({})", e.code()))?;
    let ts = now_secs();
    let headers = headers_for(event, delivery, ts, signature(secret, ts, body.as_bytes()));
    // DNS may block long enough for a permission change. Check again at the transport boundary.
    if !permits_attempt(home, event, body) { return Err(REVOKED.into()); }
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
        Ok(b) => serde_json::from_slice::<Value>(&b).ok()?["deliveries"].as_array()?.clone(),
        Err(e) if create && e.kind() == std::io::ErrorKind::NotFound => vec![],
        Err(_) => return None,
    };
    let before = Value::Array(rows.clone());
    let out = f(&mut rows);
    if Value::Array(rows.clone()) != before {
        let finished = rows.iter().filter(|r| r["status"] != "pending").count();
        let mut drop_n = finished.saturating_sub(KEEP_FINISHED);
        rows.retain(|r| r["status"] == "pending" || { let keep = drop_n == 0; drop_n = drop_n.saturating_sub(1); keep });
        fsutil::write_atomic(&path, &serde_json::to_vec_pretty(&json!({"schema": 1, "deliveries": rows})).ok()?).ok()?;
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
        let next = row["next_at"].as_u64().unwrap_or_default();
        if next > now_secs() {
            std::thread::sleep(Duration::from_secs(next.saturating_sub(now_secs()).min(120)));
            continue;
        }
        let body = row["body"].as_str().unwrap_or("");
        if !permits_attempt(home, &event, body) { return cancel(REVOKED); }
        // Der Mensch kann zwischen den Versuchen alles zurücknehmen: Endpunkt, Freigabe, Secret
        let endpoint = Config::load(home).and_then(|c| c.endpoints.into_iter().find(|e| e.id == endpoint_id && e.enabled && e.events.contains(&event)));
        let Some(endpoint) = endpoint else { return cancel("Endpunkt entfernt oder ausgeschaltet") };
        let secret = match load_secret(home, &endpoint.secret_ref) {
            Ok(s) => s,
            Err(e) => return cancel(&e.to_string()),
        };
        let result = attempt(home, transport, &endpoint.url, &secret, &event, id, body);
        if matches!(&result, Err(reason) if reason == REVOKED) { return cancel(REVOKED); }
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

#[derive(Clone, Copy)]
pub enum MeetingEvent {
    Started,
    Completed,
    Ready,
    Failed,
}

pub fn meeting_event(home: &Path, id: &str, event: MeetingEvent) {
    for delivery in enqueue_meeting(home, id, event) {
        spawn_delivery(home.to_owned(), delivery, Arc::new(SystemTransport), RETRY_WAITS.to_vec());
    }
}

fn enqueue_meeting(home: &Path, id: &str, event: MeetingEvent) -> Vec<String> {
    let name = match event {
        MeetingEvent::Started => "meeting.started",
        MeetingEvent::Completed => "meeting.completed",
        MeetingEvent::Ready => "transcript.ready",
        MeetingEvent::Failed => "meeting.failed",
    };
    let Some(config) = Config::load(home) else { return vec![] };
    if connections::privacy_locked(home) || !meeting_permitted(home, id) {
        return vec![];
    }
    let event_id = fsutil::uuid_v4();
    let body = envelope(&config.source_device, name, &event_id, id, "meeting", None);
    config.active_for(name).into_iter().filter_map(|ep| {
        load_secret(home, &ep.secret_ref).ok()?;
        let delivery = fsutil::uuid_v4();
        let entry = json!({"delivery_id": delivery, "endpoint_id": ep.id, "event_id": event_id,
            "event": name, "status": "pending", "attempts": 0, "http_code": null,
            "last_error": null, "created_at": now_secs(), "next_at": now_secs(), "body": body});
        with_outbox(home, true, |rows| rows.push(entry))?;
        Some(delivery)
    }).collect()
}

// MARK: Diktat

/// Darf dieses Diktat überhaupt ein Ereignis auslösen? Gleiche Freigabe und Filter wie `tell history`.
pub fn dictation_permitted(home: &Path, recordings: &Path, id: &str, text: &str) -> bool {
    let access = Access::load(home);
    if !access.dictations || connections::privacy_locked(home) {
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
    #[error("Agent-Zugriff ist in Tell gesperrt. Solange geht auch kein Test hinaus.")]
    Locked,
    #[error("{0}")]
    Send(String),
}

impl TestError {
    pub fn code(&self) -> &'static str {
        match self {
            TestError::Url(e) => e.code(),
            TestError::NotConfigured => "not_configured",
            TestError::Secret(_) => "secret",
            TestError::Locked => "locked",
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
    if connections::privacy_locked(home) {
        return Err(TestError::Locked);
    }
    let secret = load_secret(home, &ep.secret_ref)?;
    let (delivery, event_id) = (fsutil::uuid_v4(), fsutil::uuid_v4());
    let body = envelope(&cfg.source_device, "webhook.test", &event_id, &ep.id, "test", None);
    let started = Instant::now();
    let code = attempt(home, transport, &ep.url, &secret, "webhook.test", &delivery, &body).map_err(TestError::Send)?;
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
        assert!(blocked_range(IpAddr::V6(Ipv6Addr::LOCALHOST)).is_some());
        for ok in [
            "https://hooks.example.org/tell", "http://127.0.0.1:8080/x", "http://[::1]:9/x", "http://localhost/x",
            "https://10.0.0.5/x", "https://100.64.0.1/x", "https://192.168.1.2:8443/x",
            "https://[::8.8.8.8]/", "https://[64:ff9b::808:808]/", "https://[2002:808:808::]/",
        ] {
            assert!(parse_url(ok).is_ok(), "{ok}");
        }
        for bad in [
            "http://example.com", "ftp://x.org", "https://user:pw@example.com", "https://2130706433/", "https://0x7f.1/", "https://0177.0.0.1/", "https://127.0.0.2/",
            "https://169.254.169.254/latest", "https://100.100.100.200/", "https://0.0.0.0/", "https://224.0.0.1/", "https://240.0.0.1/", "https://[::]/", "https://[fe80::1]/",
            "https://[0:0:0:0:0:0:0:1]/", "https://[::127.0.0.1]/", "https://[::169.254.169.254]/",
            "https://[64:ff9b::a9fe:a9fe]/", "https://[2002:7f00:1::]/",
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
    fn loopback_lock_after_first_post_cancels_retry_without_a_second_connection() {
        use std::{io::{BufRead, BufReader}, net::TcpListener};
        let tmp = setup(false, "0123456789abcdef");
        let home = tmp.path();
        let receiver = TcpListener::bind("127.0.0.1:0").unwrap();
        receiver.set_nonblocking(true).unwrap();
        let url = format!("http://{}/events", receiver.local_addr().unwrap());
        std::fs::write(home.join(CONFIG_FILE), json!({"schema":1,"endpoints":[{
            "id":"a","url":url,"events":["meeting.started"],"payload_mode":"id_only",
            "enabled":true,"secret_ref":"tell.webhook.ep-1"
        }]}).to_string()).unwrap();
        let dir = home.join("data/meetings");
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join("fixture.json");
        std::fs::write(&file, br#"{"id":"fixture","title":"T","started":1,"privacy":"standard"}"#).unwrap();
        std::fs::write(home.join(history::ACCESS_FILE), r#"{"sharedMeetings":["fixture"]}"#).unwrap();
        let job = enqueue_meeting(home, "fixture", MeetingEvent::Started).pop().unwrap();
        std::thread::scope(|scope| {
            let sender = scope.spawn(|| run_delivery(home, &job, &SystemTransport, &[0; 4]));
            let deadline = Instant::now() + Duration::from_secs(5);
            let mut socket = loop {
                match receiver.accept() {
                    Ok((socket, _)) => break socket,
                    Err(e) if e.kind() == std::io::ErrorKind::WouldBlock && Instant::now() < deadline =>
                        std::thread::sleep(Duration::from_millis(5)),
                    Err(e) => panic!("missing first request: {e}"),
                }
            };
            // Windows vererbt den Non-Blocking-Modus des Listeners: ohne Umschalten bricht das Lesen mit `WouldBlock` ab
            socket.set_nonblocking(false).unwrap();
            socket.set_read_timeout(Some(Duration::from_secs(3))).unwrap();
            let mut request = BufReader::new(&socket);
            let headers = request.by_ref().lines().map(Result::unwrap).take_while(|line| !line.is_empty()).collect::<Vec<_>>();
            let header = |key: &str| headers.iter().find_map(|s| s.strip_prefix(key)).unwrap();
            let mut body = vec![0; header("Content-Length: ").parse().unwrap()];
            request.read_exact(&mut body).unwrap();
            assert_eq!(header("X-Tell-Signature-256: "), signature(b"0123456789abcdef", header("X-Tell-Timestamp: ").parse().unwrap(), &body));
            std::fs::write(&file, br#"{"id":"fixture","title":"T","started":1,"privacy":"local"}"#).unwrap();
            socket.write_all(b"HTTP/1.1 503 Busy\r\nContent-Length: 0\r\n\r\n").unwrap();
            sender.join().unwrap();
        });
        assert_eq!(receiver.accept().unwrap_err().kind(), std::io::ErrorKind::WouldBlock);
        let rows = log(home);
        assert_eq!(rows[0]["attempts"], 1);
        assert_eq!(rows[0]["status"], "cancelled");
        assert!(!std::fs::read_to_string(outbox_path(home)).unwrap().contains("fixture"));
    }

    #[test]
    fn meeting_policy_model_blocks_every_locked_trace_before_io_and_resume() {
        let events = [MeetingEvent::Started, MeetingEvent::Completed, MeetingEvent::Ready, MeetingEvent::Failed];
        for (privacy, profile, permitted) in [
            ("standard", None, true), ("standard", Some("privat"), true), ("standard", Some("genai"), true),
            ("local", None, false), ("point", None, false), ("kunde", None, false),
            ("standard", Some("point"), false), ("standard", Some("kunde"), false),
            ("standard", Some("local"), false), ("standard", Some("future"), false), ("", None, false),
        ] {
            let tmp = setup(false, "0123456789abcdef");
            let home = tmp.path();
            let dir = home.join("data/meetings");
            std::fs::create_dir_all(&dir).unwrap();
            let path = dir.join("fixture.json");
            std::fs::write(home.join(CONFIG_FILE), json!({"schema":1,"endpoints":[{
                "id":"a","url":"http://127.0.0.1:9/hook","events":EVENTS,"payload_mode":"inline",
                "enabled":true,"secret_ref":"tell.webhook.ep-1"
            }]}).to_string()).unwrap();
            let write = |privacy: &str, profile: Option<&str>| std::fs::write(&path, json!({
                "id":"fixture","privacy":privacy,"sync_profile":profile,"title":"NEVER SEND","started":1
            }).to_string()).unwrap();
            std::fs::write(home.join(history::ACCESS_FILE), r#"{"sharedMeetings":["fixture"]}"#).unwrap();
            let transport = Recorder(Mutex::new(vec![]), Mutex::new(vec![503, 204]));
            write(privacy, profile);
            for event in events {
                let jobs = enqueue_meeting(home, "fixture", event);
                assert_eq!(jobs.len(), usize::from(permitted), "{privacy}/{profile:?}");
                for job in jobs { run_delivery(home, &job, &transport, &[0]); }
            }
            if permitted {
                let calls = transport.0.lock().unwrap();
                assert_eq!(calls.len(), 5);
                assert_eq!(calls[0].1, calls[1].1);
                for (headers, body) in calls.iter() {
                    let header = |name| headers.iter().find(|(k,_)| k == name).unwrap().1.clone();
                    assert_eq!(header("X-Tell-Signature-256"), signature(b"0123456789abcdef", header("X-Tell-Timestamp").parse().unwrap(), body));
                    assert!(!String::from_utf8_lossy(body).contains("NEVER SEND"));
                }
                assert!(log(home).iter().all(|r| r["status"] == "delivered" && r["body"].is_null()));
            } else {
                assert!(!outbox_path(home).exists());
                // Crash between enqueue and dispatch. The authoritative profile now denies every retry.
                write("standard", None);
                let job = enqueue_meeting(home, "fixture", MeetingEvent::Ready).pop().unwrap();
                write(privacy, profile);
                run_delivery(home, &job, &transport, &[0]);
                assert!(transport.0.lock().unwrap().is_empty(), "zero HTTP calls, including headers");
                assert_eq!(log(home)[0]["status"], "cancelled");
                assert_eq!(log(home)[0]["attempts"], 0);
            }
        }
    }

    /// Bereich „Meetings“ aus: kein neuer Auftrag, und ein schon wartender geht nicht mehr hinaus
    #[test]
    fn a_closed_meeting_area_stops_waiting_and_new_deliveries() {
        let tmp = setup(false, "0123456789abcdef");
        let home = tmp.path();
        std::fs::create_dir_all(home.join("data/meetings")).unwrap();
        std::fs::write(home.join("data/meetings/m.json"), r#"{"id":"m","title":"T","started":1,"privacy":"standard"}"#).unwrap();
        std::fs::write(home.join(CONFIG_FILE), json!({"schema":1,"endpoints":[{"id":"a","url":"http://127.0.0.1:9/hook","events":EVENTS,
            "payload_mode":"inline","enabled":true,"secret_ref":"tell.webhook.ep-1"}]}).to_string()).unwrap();
        let access = |v: &str| std::fs::write(home.join(history::ACCESS_FILE), v).unwrap();
        let transport = Recorder(Mutex::new(vec![]), Mutex::new(vec![204]));
        access(r#"{"sharedMeetings":["m"]}"#);
        let waiting = enqueue_meeting(home, "m", MeetingEvent::Ready).pop().expect("einzeln freigegeben");
        access(r#"{"areas":{"meetings":"off"}}"#);
        run_delivery(home, &waiting, &transport, &[0]);
        assert!(transport.0.lock().unwrap().is_empty());
        assert!(enqueue_meeting(home, "m", MeetingEvent::Ready).is_empty());
        access(r#"{"areas":{"meetings":"on"}}"#);
        assert_eq!(enqueue_meeting(home, "m", MeetingEvent::Ready).len(), 1);
    }

    /// Ein Endpunkt für jedes Ereignis, ein freigegebenes Standard-Meeting `m`, Diktate frei
    fn open_home() -> tempfile::TempDir {
        let tmp = setup(true, "0123456789abcdef");
        let home = tmp.path();
        std::fs::create_dir_all(home.join("data/meetings")).unwrap();
        std::fs::write(home.join("data/meetings/m.json"), r#"{"id":"m","title":"Ausflug","started":1,"privacy":"standard","finished":true}"#).unwrap();
        std::fs::write(home.join(CONFIG_FILE), json!({"schema":1,"endpoints":[{"id":"ep-1","url":"http://127.0.0.1:9/hook","events":EVENTS,
            "payload_mode":"inline","enabled":true,"secret_ref":"tell.webhook.ep-1"}]}).to_string()).unwrap();
        std::fs::write(home.join(history::ACCESS_FILE), r#"{"dictations":true,"sharedMeetings":["m"]}"#).unwrap();
        tmp
    }

    /// „Agent-Zugriff sperren“ und eine unlesbare Freigabedatei halten alles zurück: neue Diktate und Meetings, schon
    /// Wartendes und den letzten Schritt vor dem Senden.
    #[test]
    fn the_privacy_lock_stops_new_and_waiting_deliveries() {
        let recordings = |home: &Path| home.join("data/recordings");
        let locks: [(&str, fn(&Path)); 2] = [
            ("Schalter", |home| crate::connections::set_privacy_lock(home, true).unwrap()),
            ("kaputte Freigabedatei", |home| std::fs::write(home.join(history::ACCESS_FILE), "{kaputt").unwrap()),
        ];
        for (name, lock) in locks {
            let tmp = open_home();
            let home = tmp.path();
            // Vor der Sperre eingereiht: ein Diktat, dessen erster Versuch scheitert, und ein Meeting
            let busy = Arc::new(Recorder(Mutex::new(vec![]), Mutex::new(vec![503])));
            dictation_created_with(home, &recordings(home), "rec-1", "Hallo Welt", busy.clone(), vec![1]);
            let waiting = wait_for(home, |l| l.first().is_some_and(|r| r["attempts"] == 1));
            assert_eq!((waiting[0]["event"].as_str(), waiting[0]["status"].as_str()), (Some("dictation.created"), Some("pending")), "{name}");
            let meeting = enqueue_meeting(home, "m", MeetingEvent::Ready).pop().unwrap();
            let body = envelope("test", "dictation.created", "e", "rec-1", "dictation", None);
            lock(home);

            let sent = Arc::new(Recorder(Mutex::new(vec![]), Mutex::new(vec![])));
            run_delivery(home, &meeting, &*sent, &[0]);
            let after_dns = attempt(home, &*sent, "http://127.0.0.1:9/hook", b"0123456789abcdef", "dictation.created", "d", &body);
            let rows = wait_for(home, |l| l.iter().all(|r| r["status"] != "pending"));
            assert_eq!(busy.0.lock().unwrap().len(), 1, "{name}: wartendes Diktat ging trotz Sperre hinaus");
            assert!(rows.iter().all(|r| r["status"] == "cancelled"), "{name}: {rows:?}");
            assert_eq!(after_dns, Err(REVOKED.to_string()), "{name}");

            assert!(!dictation_permitted(home, &recordings(home), "rec-1", "Hallo Welt"), "{name}");
            dictation_created_with(home, &recordings(home), "rec-1", "Hallo Welt", sent.clone(), vec![0]);
            assert!(enqueue_meeting(home, "m", MeetingEvent::Started).is_empty(), "{name}");
            std::thread::sleep(Duration::from_millis(150));
            assert_eq!(log(home).len(), rows.len(), "{name}: trotz Sperre eingereiht");
            assert!(sent.0.lock().unwrap().is_empty(), "{name}: trotz Sperre gesendet");
        }
    }

    #[test]
    fn the_privacy_lock_stops_the_test_event() {
        let tmp = open_home();
        let sent = Recorder(Mutex::new(vec![]), Mutex::new(vec![]));
        assert!(send_test(tmp.path(), "ep-1", &sent).unwrap().delivered);
        crate::connections::set_privacy_lock(tmp.path(), true).unwrap();
        assert_eq!(send_test(tmp.path(), "ep-1", &sent).map_err(|e| e.code()), Err("locked"));
        assert_eq!(sent.0.lock().unwrap().len(), 1);
    }

    /// Meeting-Ereignisse folgen derselben Freigabe wie das Lesen: nur einzeln Freigegebenes, nie Zurückgenommenes
    #[test]
    fn meeting_events_need_the_same_grant_as_reading() {
        for (access, permitted) in [
            (r#"{}"#, false),
            (r#"{"sharedMeetings":[]}"#, false),
            (r#"{"areas":{"meetings":"selected"},"sharedMeetings":[]}"#, false),
            (r#"{"areas":{"meetings":"selected"},"sharedMeetings":["andere"]}"#, false),
            (r#"{"areas":{"meetings":"on","excludedMeetings":["m"]}}"#, false),
            (r#"{"areas":{"meetings":"off"},"sharedMeetings":["m"]}"#, false),
            (r#"{"areas":{"meetings":"selected"},"sharedMeetings":["m"]}"#, true),
            (r#"{"areas":{"meetings":"on"}}"#, true),
        ] {
            let tmp = open_home();
            let home = tmp.path();
            let waiting = enqueue_meeting(home, "m", MeetingEvent::Ready).pop().unwrap();
            std::fs::write(home.join(history::ACCESS_FILE), access).unwrap();
            let sent = Recorder(Mutex::new(vec![]), Mutex::new(vec![]));
            run_delivery(home, &waiting, &sent, &[0]);
            assert_eq!(sent.0.lock().unwrap().len(), usize::from(permitted), "wartend, {access}");
            for event in [MeetingEvent::Started, MeetingEvent::Completed, MeetingEvent::Ready, MeetingEvent::Failed] {
                assert_eq!(enqueue_meeting(home, "m", event).len(), usize::from(permitted), "neu, {access}");
            }
        }
        let tmp = open_home();
        std::fs::remove_file(tmp.path().join(history::ACCESS_FILE)).unwrap();
        assert!(enqueue_meeting(tmp.path(), "m", MeetingEvent::Ready).is_empty(), "ohne Freigabedatei ist nichts freigegeben");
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

    #[test]
    fn endpoints_are_added_toggled_and_removed_with_their_secret() {
        let home = tempfile::tempdir().unwrap();
        let events = vec!["transcript.ready".to_string(), "meeting.started".to_string()];
        assert!(add_endpoint(home.path(), "ftp://x", &events, "a", [1; 32]).is_err());
        assert!(add_endpoint(home.path(), "https://example.org/hook", &["root".into()], "a", [1; 32]).is_err());
        let (entry, secret) = add_endpoint(home.path(), "https://example.org/hook", &events, "a", [1; 32]).unwrap();
        assert_eq!(entry["payload_mode"], "id_only");
        assert!(secret.starts_with("whsec_"));
        let listed = endpoints_json(home.path());
        assert_eq!(listed.len(), 1);
        assert_eq!(listed[0]["secretOk"], true);
        assert!(!serde_json::to_string(&listed).unwrap().contains(&secret));
        assert_eq!(load_secret(home.path(), "tell.webhook.a").unwrap(), secret.as_bytes());
        assert!(add_endpoint(home.path(), "https://example.org/hook", &events, "a", [1; 32]).is_err());

        set_endpoint_enabled(home.path(), "a", false).unwrap();
        assert!(Config::load(home.path()).unwrap().active_for("transcript.ready").is_empty());
        set_endpoint_enabled(home.path(), "a", true).unwrap();
        assert_eq!(Config::load(home.path()).unwrap().active_for("transcript.ready").len(), 1);

        remove_endpoint(home.path(), "a").unwrap();
        assert!(endpoints_json(home.path()).is_empty());
        assert!(!home.path().join(SECRETS_DIR).join("tell.webhook.a").exists());
        assert!(remove_endpoint(home.path(), "a").is_err());

        std::fs::write(home.path().join(CONFIG_FILE), "{kaputt").unwrap();
        assert!(add_endpoint(home.path(), "https://example.org/hook", &events, "b", [1; 32]).is_err());
        assert_eq!(std::fs::read_to_string(home.path().join(CONFIG_FILE)).unwrap(), "{kaputt");
    }

    #[cfg(unix)]
    #[test]
    fn a_failed_save_leaves_no_orphaned_secret() {
        use std::os::unix::fs::PermissionsExt;
        let home = tempfile::tempdir().unwrap();
        let events = vec!["meeting.started".to_string()];
        add_endpoint(home.path(), "https://example.org/hook", &events, "a", [1; 32]).unwrap();
        // Secrets-Ordner bleibt beschreibbar, `webhooks.json` lässt sich nicht mehr ersetzen
        std::fs::set_permissions(home.path(), std::fs::Permissions::from_mode(0o555)).unwrap();
        let result = add_endpoint(home.path(), "https://example.org/other", &events, "b", [2; 32]);
        std::fs::set_permissions(home.path(), std::fs::Permissions::from_mode(0o755)).unwrap();
        assert!(result.is_err());
        assert!(!home.path().join(SECRETS_DIR).join("tell.webhook.b").exists(), "Secret ohne Endpunkt liegt noch da");
        assert!(home.path().join(SECRETS_DIR).join("tell.webhook.a").exists());
        assert_eq!(endpoints_json(home.path()).len(), 1);
    }

}
