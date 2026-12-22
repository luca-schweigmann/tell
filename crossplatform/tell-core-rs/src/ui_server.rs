//! `tell ui`: schlanker Loopback-Server für dieselbe Oberfläche wie Tell für Windows (`windows/ui/`, zusammengesetzt von `build.rs`): Status,
//! Verlauf, Wörterbuch, Snippets und Einstellungen. Nur `127.0.0.1`, ein zufälliges Sitzungs-Token je Start, ein Thread je
//! Verbindung (höchstens `MAX_CONNECTIONS`), keine Dateien von der Platte, kein CORS.
//!
//! - **Token:** Die Seite selbst gibt es nur mit `/?token=…` (die Adresse mit Token druckt `tell ui` und öffnet `xdg-open`);
//!   jede `/api/…`-Anfrage braucht den Header `X-Tell-Token`. Ohne Token 401, falscher `Host` oder fremder `Origin` 403.
//! - **Nur lokale Daten:** Meetings, Clips und Geräte-Sync gibt es unter Linux noch nicht: die Oberfläche bekommt dafür leere
//!   Listen (wie Tell für Windows ohne diese Erweiterungen). Diktate gehen nie über das Netz.
//! - Der laufende Dienst (`tell daemon`) liefert Zustand und Modellstatus über seinen Socket; ohne Dienst zeigt die Seite das
//!   und liest weiterhin Verlauf, Wörterbuch und Einstellungen von der Platte.

use crate::config::{self, Config};
use crate::daemon;
use crate::fingerprint::{DirStamp, FileStamp};
use crate::glossary::{self, GlossaryStore};
use crate::history;
use crate::home::Paths;
use crate::recorder::RecordingStore;
use crate::snippets::{AddResult, SnippetStore};
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::io::{self, BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

const HTML: &str = include_str!(concat!(env!("OUT_DIR"), "/index.html"));
const MAX_BODY: usize = 128 * 1024;
const MAX_HEADER: usize = 16 * 1024;
const MAX_CONNECTIONS: usize = 16;
const THEMES: [&str; 3] = ["system", "dark", "light"];
const CONFIG_KEYS: [(&str, &str); 8] = [
    ("hotkey", "trigger.primary"),
    ("mic", "mic"),
    ("avoidBluetooth", "avoid-bluetooth-mic"),
    ("preRollMs", "pre-roll"),
    ("hudAnchor", "hud-anchor"),
    ("pillStyle", "pill-style"),
    ("style", "style"),
    ("autoLearn", "auto-learn"),
];

/// Was die Oberfläche von außen braucht (in Tests ersetzbar)
pub struct UiCtx {
    pub home: PathBuf,
    pub socket: PathBuf,
    pub version: &'static str,
    /// Text in die Zwischenablage legen
    pub copy: Box<dyn Fn(&str) -> Result<(), String> + Send + Sync>,
}

pub struct UiServer {
    pub port: u16,
    pub token: String,
    /// `http://127.0.0.1:<port>/?token=<token>`: die Adresse, die der Browser öffnet
    pub url: String,
    listener: TcpListener,
    shared: Arc<Shared>,
}

struct Shared {
    ctx: UiCtx,
    authority: String,
    token: String,
    open: AtomicUsize,
    /// Schreibende Anfragen laufen nacheinander (Lesen-ändern-Schreiben auf denselben Dateien)
    write_gate: Mutex<()>,
    /// Gecachter Verlauf, offene Aufnahmen und Statusfelder; invalidiert über Datei-Fingerprints (und explizit nach Schreiben)
    cache: Mutex<UiCache>,
}

#[derive(Default)]
struct UiCache {
    history: Option<CachedHistory>,
    pending: Option<CachedPending>,
    config: Option<CachedConfig>,
}

struct CachedHistory {
    fingerprint: DirStamp,
    rows: Arc<Vec<Value>>,
}

struct CachedPending {
    fingerprint: DirStamp,
    count: usize,
}

struct CachedConfig {
    stamp: FileStamp,
    hotkey: String,
    mic: String,
}

impl UiCache {
    fn invalidate_history(&mut self) {
        self.history = None;
        self.pending = None;
    }
    fn invalidate_config(&mut self) {
        self.config = None;
    }
}

struct Fail(u16, String);
type R<T> = Result<T, Fail>;

fn bad<T>(m: impl Into<String>) -> R<T> {
    Err(Fail(400, m.into()))
}

fn token() -> String {
    format!("{}{}", crate::fsutil::uuid_v4().replace('-', ""), crate::fsutil::uuid_v4().replace('-', ""))
}

impl UiServer {
    /// Bindet `127.0.0.1:<port>` (0 = freier Port). Es lauscht erst `serve`.
    pub fn bind(ctx: UiCtx, port: u16) -> io::Result<Self> {
        let listener = TcpListener::bind(("127.0.0.1", port))?;
        let port = listener.local_addr()?.port();
        let token = token();
        let authority = format!("127.0.0.1:{port}");
        let shared = Arc::new(Shared { ctx, authority, token: token.clone(), open: AtomicUsize::new(0), write_gate: Mutex::new(()), cache: Mutex::new(UiCache::default()) });
        Ok(Self { port, url: format!("http://127.0.0.1:{port}/?token={token}"), token, listener, shared })
    }

    /// Bedient Verbindungen bis zum Ende des Prozesses (blockiert)
    pub fn serve(self) {
        for stream in self.listener.incoming().flatten() {
            let shared = self.shared.clone();
            if shared.open.fetch_add(1, Ordering::SeqCst) >= MAX_CONNECTIONS {
                shared.open.fetch_sub(1, Ordering::SeqCst);
                let mut s = stream;
                let _ = respond(&mut s, 503, "application/json", br#"{"error":"Zu viele Verbindungen"}"#);
                continue;
            }
            let spawned = std::thread::Builder::new().name("tell-ui-conn".into()).spawn(move || {
                let _ = handle(stream, &shared);
                shared.open.fetch_sub(1, Ordering::SeqCst);
            });
            if spawned.is_err() {
                self.shared.open.fetch_sub(1, Ordering::SeqCst);
            }
        }
    }

    /// Wie `serve`, in einem eigenen Thread (Tests)
    pub fn spawn(self) {
        std::thread::spawn(move || self.serve());
    }
}

// MARK: HTTP

struct Request {
    method: String,
    path: String,
    query: String,
    body: Value,
    headers: BTreeMap<String, String>,
}

fn read_request(stream: &mut TcpStream) -> R<Request> {
    let mut reader = BufReader::new(stream);
    let mut raw = Vec::new();
    while !raw.ends_with(b"\r\n\r\n") {
        if raw.len() >= MAX_HEADER {
            return Err(Fail(431, "Header zu groß".into()));
        }
        let b = reader.fill_buf().map_err(|_| Fail(400, "Anfrage unvollständig".into()))?.first().copied().ok_or(Fail(400, "Anfrage unvollständig".into()))?;
        reader.consume(1);
        raw.push(b);
    }
    let head = std::str::from_utf8(&raw).map_err(|_| Fail(400, "Ungültiger Header".into()))?;
    let mut lines = head.trim_end_matches("\r\n").split("\r\n");
    let mut first = lines.next().unwrap_or("").split(' ');
    let (method, target) = (first.next().unwrap_or(""), first.next().unwrap_or(""));
    if first.next() != Some("HTTP/1.1") || !target.starts_with('/') || !matches!(method, "GET" | "POST" | "PUT" | "DELETE") {
        return bad("Ungültige Anfrage");
    }
    let mut headers = BTreeMap::new();
    for line in lines {
        let (k, v) = line.split_once(':').ok_or(Fail(400, "Ungültiger Header".into()))?;
        if headers.insert(k.to_ascii_lowercase(), v.trim().to_string()).is_some() {
            return bad("Doppelter Header");
        }
    }
    if headers.contains_key("transfer-encoding") {
        return bad("Transfer-Encoding nicht unterstützt");
    }
    let len = headers.get("content-length").map(|v| v.parse::<usize>()).transpose().map_err(|_| Fail(400, "Ungültige Länge".into()))?.unwrap_or(0);
    if len > MAX_BODY {
        return Err(Fail(413, "Anfrage zu groß".into()));
    }
    let mut bytes = vec![0; len];
    reader.read_exact(&mut bytes).map_err(|_| Fail(400, "Anfrage unvollständig".into()))?;
    let body = if len == 0 { Value::Null } else { serde_json::from_slice(&bytes).map_err(|_| Fail(400, "Ungültiges JSON".into()))? };
    let (path, query) = target.split_once('?').unwrap_or((target, ""));
    Ok(Request { method: method.into(), path: path.into(), query: query.into(), body, headers })
}

fn respond(s: &mut TcpStream, code: u16, kind: &str, body: &[u8]) -> io::Result<()> {
    let reason = match code {
        200 => "OK",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        409 => "Conflict",
        413 => "Payload Too Large",
        431 => "Request Header Fields Too Large",
        503 => "Service Unavailable",
        _ => "Internal Server Error",
    };
    write!(
        s,
        "HTTP/1.1 {code} {reason}\r\nContent-Type: {kind}\r\nContent-Length: {}\r\nConnection: close\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nCross-Origin-Resource-Policy: same-origin\r\nReferrer-Policy: no-referrer\r\nContent-Security-Policy: default-src 'self'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'\r\n\r\n",
        body.len()
    )?;
    s.write_all(body)
}

fn handle(mut stream: TcpStream, shared: &Shared) -> io::Result<()> {
    stream.set_read_timeout(Some(Duration::from_secs(3)))?;
    stream.set_write_timeout(Some(Duration::from_secs(3)))?;
    let req = match read_request(&mut stream) {
        Ok(r) => r,
        Err(Fail(code, m)) => return respond(&mut stream, code, "application/json", json!({"error": m}).to_string().as_bytes()),
    };
    let h = |k: &str| req.headers.get(k).map(String::as_str);
    let origin_ok = h("origin").is_none_or(|o| o == format!("http://{}", shared.authority)) && h("sec-fetch-site") != Some("cross-site");
    if h("host") != Some(shared.authority.as_str()) || !origin_ok {
        return respond(&mut stream, 403, "application/json", br#"{"error":"Origin denied"}"#);
    }
    let query_token = req.query.split('&').find_map(|p| p.strip_prefix("token="));
    if req.method == "GET" && (req.path == "/" || req.path == "/index.html") {
        if !crate::connections::token_matches(&shared.token, query_token) {
            return respond(&mut stream, 401, "application/json", br#"{"error":"Session token required"}"#);
        }
        let page = HTML.replacen("__TELL_TOKEN__", &shared.token, 1);
        return respond(&mut stream, 200, "text/html; charset=utf-8", page.as_bytes());
    }
    if req.path.starts_with("/v1/") {
        let presented = h("authorization").and_then(|v| v.strip_prefix("Bearer "));
        if !crate::connections::authorized(&shared.ctx.home, presented) {
            return respond(&mut stream, 401, "application/json", br#"{"error":"Bearer token required"}"#);
        }
        let target = format!("{}?{}",req.path,req.query);
        let api = crate::connections::Connections::new(&shared.ctx.home);
        return match api.api(&req.method,&target,&req.body) {
            Ok(data) => respond(&mut stream,200,"application/json",&serde_json::to_vec(&data)?),
            Err(e) => respond(&mut stream,e.0,"application/json",json!({"error":e.1}).to_string().as_bytes()),
        };
    }
    if !req.path.starts_with("/api/") {
        return respond(&mut stream, 404, "application/json", br#"{"error":"Unknown route"}"#);
    }
    if !crate::connections::token_matches(&shared.token, h("x-tell-token")) {
        return respond(&mut stream, 401, "application/json", br#"{"error":"Session token required"}"#);
    }
    let routed = {
        let _gate = (req.method != "GET").then(|| shared.write_gate.lock().unwrap_or_else(|e| e.into_inner()));
        route(shared, &req)
    };
    match routed {
        Ok(v) => respond(&mut stream, 200, "application/json", &serde_json::to_vec(&v)?),
        Err(Fail(code, m)) => respond(&mut stream, code, "application/json", json!({"error": m}).to_string().as_bytes()),
    }
}

// MARK: Routen

fn now() -> f64 {
    SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_secs_f64()
}

fn required<'a>(v: &'a Value, k: &str) -> R<&'a str> {
    v[k].as_str().ok_or_else(|| Fail(400, format!("{k} fehlt")))
}

fn valid_id(id: &str) -> bool {
    id.starts_with("rec-") && id.len() <= 128 && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

fn decode(s: &str) -> R<String> {
    let mut out = Vec::new();
    let mut bytes = s.bytes();
    while let Some(b) = bytes.next() {
        out.push(match b {
            b'+' => b' ',
            b'%' => {
                let a = bytes.next().and_then(|b| (b as char).to_digit(16));
                let b = bytes.next().and_then(|b| (b as char).to_digit(16));
                match (a, b) {
                    (Some(a), Some(b)) => (a * 16 + b) as u8,
                    _ => return bad("Ungültige Prozent-Kodierung"),
                }
            }
            b => b,
        });
    }
    String::from_utf8(out).or_else(|_| bad("Ungültiges UTF-8"))
}

fn mtime_ms(path: &Path) -> Option<u64> {
    std::fs::metadata(path).ok()?.modified().ok()?.duration_since(UNIX_EPOCH).ok().map(|d| d.as_millis() as u64)
}

/// Relevante Dateien für Verlauf/offene Aufnahmen. `.wav.part` bleibt außen vor: eine laufende Aufnahme darf den Cache
/// nicht bei jedem Schreibblock ungültig machen (sie zählt weder als offene Sitzung noch im Verlauf).
fn relevant_recording_file(name: &str) -> bool {
    name.ends_with(".txt") || name.ends_with(".meta.json") || name.ends_with(".quarantine") || name.ends_with(".wav")
}

fn recordings_fingerprint(store: &RecordingStore) -> DirStamp {
    DirStamp::of(store.dir(), relevant_recording_file)
}

fn load_history_rows(store: &RecordingStore) -> Vec<Value> {
    let mut rows = BTreeMap::new();
    for p in store.pending() {
        let ts = mtime_ms(&store.dir().join(format!("{}.wav", p.id))).or_else(|| mtime_ms(&store.dir().join(format!("{}.wav.part", p.id))));
        rows.insert(p.id.clone(), json!({"id": p.id, "timestamp": ts, "text": p.text, "rawText": "", "seconds": p.seconds, "durationSec": p.seconds, "state": p.state, "status": "pending", "partial": p.partial, "quarantined": p.quarantined}));
    }
    if let Ok(entries) = std::fs::read_dir(store.dir()) {
        for e in entries.flatten() {
            let name = e.file_name().to_string_lossy().into_owned();
            let Some(id) = name.strip_suffix(".txt").filter(|id| valid_id(id)) else { continue };
            let Some((_, raw, text)) = store.dictation_text(Some(id)) else { continue };
            let meta: Value = std::fs::read(store.dir().join(format!("{id}.meta.json"))).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or_default();
            let mut row = json!({"id": id, "timestamp": mtime_ms(&store.dir().join(format!("{id}.txt"))), "text": text, "rawText": raw.trim(), "state": "delivered", "status": "done"});
            if let Some(app) = meta["app"].as_str().map(str::trim).filter(|s| !s.is_empty()) {
                row["app"] = json!(app);
            }
            rows.entry(id.to_string()).or_insert(row);
        }
    }
    rows.into_values().rev().collect()
}

fn history_rows(store: &RecordingStore, cache: &Mutex<UiCache>) -> Arc<Vec<Value>> {
    let fingerprint = recordings_fingerprint(store);
    {
        let guard = cache.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(hit) = guard.history.as_ref().filter(|h| h.fingerprint == fingerprint) {
            return Arc::clone(&hit.rows);
        }
    }
    let rows = Arc::new(load_history_rows(store));
    let mut guard = cache.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(hit) = guard.history.as_ref().filter(|h| h.fingerprint == fingerprint) {
        return Arc::clone(&hit.rows);
    }
    guard.history = Some(CachedHistory { fingerprint, rows: Arc::clone(&rows) });
    rows
}

fn pending_count(store: &RecordingStore, cache: &Mutex<UiCache>) -> usize {
    let fingerprint = recordings_fingerprint(store);
    {
        let guard = cache.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(count) = guard.pending.as_ref().filter(|p| p.fingerprint == fingerprint).map(|p| p.count) {
            return count;
        }
    }
    let count = store.pending().len();
    let mut guard = cache.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(hit) = guard.pending.as_ref().filter(|p| p.fingerprint == fingerprint) {
        return hit.count;
    }
    guard.pending = Some(CachedPending { fingerprint, count });
    count
}

fn config_fields(home: &Path, cache: &Mutex<UiCache>) -> (String, String) {
    let path = Paths::new(home).config();
    let stamp = FileStamp::of(&path);
    {
        let guard = cache.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(hit) = guard.config.as_ref().filter(|c| c.stamp == stamp) {
            return (hit.hotkey.clone(), hit.mic.clone());
        }
    }
    let c = Config::load(&path);
    let fields = (c.string("trigger.primary"), c.string("mic"));
    let mut guard = cache.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(hit) = guard.config.as_ref().filter(|c| c.stamp == stamp) {
        return (hit.hotkey.clone(), hit.mic.clone());
    }
    guard.config = Some(CachedConfig { stamp, hotkey: fields.0.clone(), mic: fields.1.clone() });
    fields
}

fn shell_path(home: &Path) -> PathBuf {
    home.join("ui-shell.json")
}

fn shell(home: &Path) -> Value {
    std::fs::read(shell_path(home)).ok().and_then(|b| serde_json::from_slice(&b).ok()).filter(Value::is_object).unwrap_or_else(|| json!({}))
}

fn io_fail(e: io::Error) -> Fail {
    Fail(500, e.to_string())
}

fn configuration(home: &Path) -> Value {
    let paths = Paths::new(home);
    let c = Config::load(&paths.config());
    let sh = shell(home);
    let theme = sh["theme"].as_str().filter(|t| THEMES.contains(t)).unwrap_or("system");
    let meeting_privacy = sh["meetingPrivacy"].as_str().filter(|p| matches!(*p, "standard" | "local")).unwrap_or("standard");
    // unter Linux gibt es keinen Einrichtungsassistenten der Oberfläche: das macht `tell setup`
    let mut out = json!({"onboardingDone": true, "style": c.string("style"), "theme": theme, "meetingPrivacy": meeting_privacy, "autostart": false});
    for (external, internal) in CONFIG_KEYS {
        if let Ok(e) = c.get(internal) {
            out[external] = e.value;
        }
    }
    out
}

fn save_config(home: &Path, body: &Value) -> R<Value> {
    let obj = body.as_object().ok_or(Fail(400, "Objekt erwartet".into()))?;
    let mut updates = Vec::new();
    let mut sh = shell(home);
    for (k, v) in obj {
        if k == "ok" {
            continue;
        }
        if let Some((_, internal)) = CONFIG_KEYS.iter().find(|(e, _)| e == k) {
            let def = config::def(internal).ok_or(Fail(400, format!("Unbekannte Einstellung: {k}")))?;
            let raw = match (&def.ty, v) {
                (config::ValueType::String, Value::Null) if k == "mic" => String::new(),
                (config::ValueType::String | config::ValueType::Chord | config::ValueType::Enum { .. }, Value::String(s)) => s.clone(),
                (config::ValueType::Bool, Value::Bool(_)) | (config::ValueType::Int { .. }, Value::Number(_)) => v.to_string(),
                _ => return bad(format!("Falscher Typ: {k}")),
            };
            config::parse_value(&def, &raw).map_err(|e| Fail(400, e.to_string()))?;
            if k == "hotkey" {
                crate::platform::Chord::parse(&raw).map_err(|e| Fail(400, e.to_string()))?;
            }
            updates.push((*internal, raw));
        } else {
            match k.as_str() {
                "theme" if v.as_str().is_some_and(|t| THEMES.contains(&t)) => sh[k] = v.clone(),
                "meetingPrivacy" if v.as_str().is_some_and(|p| matches!(p, "standard" | "local")) => sh[k] = v.clone(),
                "onboardingDone" | "autostart" if v.is_boolean() => {} // gilt unter Linux nicht, wird angenommen und ignoriert
                _ => return bad(format!("Unbekannte oder ungültige Einstellung: {k}")),
            }
        }
    }
    let paths = Paths::new(home);
    let mut c = Config::load(&paths.config());
    for (k, v) in updates {
        c.set(k, &v).map_err(|e| Fail(500, e.to_string()))?;
    }
    crate::fsutil::write_atomic(&shell_path(home), &serde_json::to_vec(&sh).unwrap_or_default()).map_err(io_fail)?;
    Ok(configuration(home))
}

fn status(shared: &Shared) -> Value {
    let (home, ctx) = (&shared.ctx.home, &shared.ctx);
    let paths = Paths::new(home);
    let (hotkey, mic) = config_fields(home, &shared.cache);
    let store = RecordingStore::new(paths.recordings());
    let live = daemon::request(&ctx.socket, "status").ok().filter(|v| v["ok"] == true);
    let state = live.as_ref().and_then(|v| v["state"].as_str()).unwrap_or("off");
    let model = live.as_ref().and_then(|v| v["model"].as_str()).unwrap_or("off");
    let loaded = live.as_ref().and_then(|v| v["model_loaded"].as_bool()).unwrap_or(model == "ready");
    let model_error = live.as_ref().and_then(|v| v["model_error"].as_str());
    let hotkey_state = live.as_ref().and_then(|v| v["hotkey"].as_object()).map(|h| json!({"ok": h.get("ok").and_then(Value::as_bool), "detail": h.get("detail").and_then(Value::as_str)}));
    let hotkey_ok = hotkey_state.as_ref().and_then(|h| h["ok"].as_bool());
    let hotkey_detail = hotkey_state.as_ref().and_then(|h| h["detail"].as_str());
    json!({
        "ok": true, "version": ctx.version, "platform": "linux", "mode": "installed",
        "capabilities": {
            "platform": "linux",
            "meetings": false,
            "clips": false,
            "sync": false,
            "mics": false,
            "autostart": false,
            "updates": false,
            "feedback": false,
            "pill": false,
        },
        "daemon": live.is_some(), "state": state, "model": model, "model_error": model_error, "modelError": model_error,
        "modelLoaded": loaded, "engineReady": model == "ready",
        "recording": state == "recording", "busy": state == "transcribing",
        "pending": pending_count(&store, &shared.cache), "onboardingDone": true, "hotkey": hotkey, "mic": mic,
        "hotkey_ok": hotkey_ok, "hotkey_detail": hotkey_detail, "daemon_hotkey": hotkey_state,
        "autostart": false, "syncEnabled": false, "meetingActive": false,
    })
}

fn route(shared: &Shared, req: &Request) -> R<Value> {
    let ctx = &shared.ctx;
    let (method, path, body) = (req.method.as_str(), req.path.as_str(), &req.body);
    let paths = Paths::new(&ctx.home);
    let store = RecordingStore::new(paths.recordings());
    let g = GlossaryStore::at_home(&ctx.home);
    let s = SnippetStore::at_home(&ctx.home);
    match (method, path) {
        ("GET", "/api/status") => Ok(status(shared)),
        ("GET", "/api/history") => {
            let q = req.query.split('&').find_map(|p| p.strip_prefix("q=")).map(decode).transpose()?.unwrap_or_default().to_lowercase();
            let limit = match req.query.split('&').find_map(|p| p.strip_prefix("limit=")) {
                Some(v) => v.parse::<usize>().map_err(|_| Fail(400, "Ungültiges Limit".into()))?,
                None => 50,
            };
            if !(1..=500).contains(&limit) {
                return bad("Limit muss zwischen 1 und 500 liegen");
            }
            let cursor = req.query.split('&').find_map(|p| p.strip_prefix("cursor=")).map(decode).transpose()?.filter(|c| !c.is_empty());
            let rows = history_rows(&store, &shared.cache);
            let filtered: Vec<Value> = rows
                .iter()
                .filter(|v| q.is_empty() || v["text"].as_str().unwrap_or("").to_lowercase().contains(&q) || v["rawText"].as_str().unwrap_or("").to_lowercase().contains(&q))
                .cloned()
                .collect();
            let offset = match cursor {
                None => 0,
                Some(c) => {
                    if let Ok(n) = c.parse::<usize>() {
                        n
                    } else {
                        filtered.iter().position(|v| v["id"].as_str() == Some(c.as_str())).map(|i| i + 1).unwrap_or(0)
                    }
                }
            };
            let total = filtered.len();
            let items: Vec<Value> = filtered.into_iter().skip(offset).take(limit).collect();
            let next = (offset + items.len() < total).then(|| (offset + items.len()).to_string());
            let more = next.is_some();
            Ok(json!({"ok": true, "items": items, "total": total, "hasMore": more, "has_more": more, "cursor": next, "nextCursor": next, "next_cursor": next}))
        }
        ("POST", "/api/history/recover") => {
            // Recovery erst bestätigen, wenn der Daemon den Auftrag wirklich angenommen hat.
            let socket = ctx.socket.clone();
            let pending = store.pending().len();
            match daemon::request_json(&socket, &json!({"cmd": "recover", "queued": true})) {
                Ok(v) if v["ok"] == true && v["queued"] == true => Ok(json!({"ok": true, "queued": true, "pending": pending})),
                Ok(v) => Err(Fail(409, v["error"]["message"].as_str().unwrap_or("Recovery wurde nicht angenommen").into())),
                Err(e) => Err(Fail(503, format!("Tell-Dienst nicht erreichbar: {e}"))),
            }
        }
        ("GET", "/api/glossary") => {
            let data = g.load();
            let terms: Vec<Value> = data.terms.iter().map(|t| json!({"term": t, "aliases": data.aliases.iter().filter(|(_, fixed)| *fixed == t).map(|(heard, _)| heard).collect::<Vec<_>>()})).collect();
            Ok(json!({"ok": true, "terms": terms}))
        }
        ("POST", "/api/glossary") => {
            if body.get("heard").is_some() {
                if !g.set_alias(required(body, "heard")?, required(body, "fixed")?) {
                    return bad("Eintrag unverändert oder ungültig");
                }
            } else {
                let term = required(body, "term")?.trim();
                let aliases = body.get("aliases").map(|v| v.as_array().ok_or(Fail(400, "Ungültige Aliase".into()))).transpose()?;
                if !glossary::valid_term(term) || aliases.is_some_and(|a| a.iter().any(|v| !v.as_str().map(str::trim).is_some_and(glossary::valid_term))) {
                    return bad("Ungültiger Begriff oder Alias");
                }
                let _ = g.add_term(term);
                if let Some(aliases) = aliases {
                    let wanted: Vec<String> = aliases.iter().filter_map(|v| v.as_str().map(|s| s.trim().to_string())).filter(|a| !a.eq_ignore_ascii_case(term)).collect();
                    for (heard, fixed) in g.load().aliases {
                        if fixed.eq_ignore_ascii_case(term) && !wanted.iter().any(|w| w.eq_ignore_ascii_case(&heard)) {
                            let _ = g.remove_alias(&heard);
                        }
                    }
                    for a in wanted {
                        let _ = g.set_alias(&a, term);
                    }
                }
            }
            route(shared, &Request { method: "GET".into(), path: path.into(), query: String::new(), body: Value::Null, headers: BTreeMap::new() })
        }
        ("DELETE", "/api/glossary") => {
            let ok = if body.get("heard").is_some() { g.remove_alias(required(body, "heard")?) } else { g.remove_term(required(body, "term")?) };
            if !ok {
                return Err(Fail(404, "Eintrag nicht gefunden".into()));
            }
            route(shared, &Request { method: "GET".into(), path: path.into(), query: String::new(), body: Value::Null, headers: BTreeMap::new() })
        }
        ("GET", "/api/snippets") => Ok(json!({"ok": true, "items": s.active()})),
        ("POST", "/api/snippets") => match s.upsert(required(body, "trigger")?, required(body, "text")?, now()) {
            AddResult::Added(v) | AddResult::Updated(v) => Ok(json!(v)),
            AddResult::Invalid(e) => bad(e),
        },
        ("DELETE", "/api/snippets") => {
            let id = if let Some(id) = body["id"].as_str() {
                Some(id.to_string())
            } else if let Some(t) = body["trigger"].as_str() {
                s.active().into_iter().find(|i| i.trigger.eq_ignore_ascii_case(t.trim())).map(|i| i.id)
            } else {
                return bad("id oder trigger fehlt");
            };
            if id.is_some_and(|id| s.remove(&id, now())) { Ok(json!({"ok": true})) } else { Err(Fail(404, "Snippet nicht gefunden".into())) }
        }
        ("GET", "/api/config") => Ok(configuration(&ctx.home)),
        ("POST", "/api/config") => {
            let out = save_config(&ctx.home, body)?;
            shared.cache.lock().unwrap_or_else(|e| e.into_inner()).invalidate_config();
            Ok(out)
        }
        ("GET", "/api/mcp/access") => {
            let a = history::Access::load(&ctx.home);
            Ok(json!({"ok": true, "dictationsShared": a.dictations, "sharedMeetings": crate::connections::Connections::new(&ctx.home).shared_ids(),
                "mcpCommand": {"command":"tell","args":["mcp"]},
                "apiEnabled": crate::connections::api_token(&ctx.home).is_some(),
                "webhooksEnabled": crate::connections::webhooks_enabled(&ctx.home)}))
        }
        ("POST", "/api/mcp/access") => {
            let obj = body.as_object().ok_or(Fail(400, "Objekt erwartet".into()))?;
            for (k, v) in obj {
                match (k.as_str(), v) {
                    ("ok", _) => {}
                    ("dictationsShared", Value::Bool(on)) => history::set_dictations(&ctx.home, *on).map_err(io_fail)?,
                    _ => return bad(format!("Unbekanntes oder ungültiges Feld: {k}")),
                }
            }
            let a = history::Access::load(&ctx.home);
            Ok(json!({"ok": true, "dictationsShared": a.dictations, "sharedMeetings": crate::connections::Connections::new(&ctx.home).shared_ids(),
                "mcpCommand": {"command":"tell","args":["mcp"]},
                "apiEnabled": crate::connections::api_token(&ctx.home).is_some(),
                "webhooksEnabled": crate::connections::webhooks_enabled(&ctx.home)}))
        }
        ("GET", "/api/mics") => Ok(json!({"ok": true, "mics": []})),
        ("GET", "/api/mic-level") => Ok(json!({"ok": true, "level": 0})),
        ("GET", "/api/update/status") => Ok(json!({"ok": true, "state": "idle"})),
        ("POST", "/api/update/check") => Err(Fail(503, "Updates unter Linux: tell update".into())),
        ("GET", "/api/meetings") => Ok(json!({"ok": true, "active": null, "items": []})),
        ("GET", "/api/clips") => Ok(json!({"ok": true, "items": []})),
        ("GET", "/api/sync") => Ok(json!({"ok": true, "available": false, "enabled": false, "phase": "off"})),
        ("GET", "/api/clips/record/status") => Ok(json!({"ok": true, "recording": null})),
        ("POST", "/api/history/last/insert") | ("POST", "/api/history/insert-last") => {
            let socket = ctx.socket.clone();
            match daemon::request_json(&socket, &json!({"cmd": "insert_last"})) {
                Ok(v) if v["ok"] == true => Ok(v),
                Ok(v) => Err(Fail(409, v["error"]["message"].as_str().unwrap_or("Letztes Diktat konnte nicht eingefügt werden").into())),
                Err(e) => Err(Fail(503, format!("Tell-Dienst nicht erreichbar: {e}"))),
            }
        }
        _ if path.starts_with("/api/history/") => {
            let tail = &path["/api/history/".len()..];
            if let ("POST", Some(id)) = (method, tail.strip_suffix("/copy")) {
                if !valid_id(id) {
                    return bad("Ungültige Aufnahme-ID");
                }
                let (_, _, text) = store.dictation_text(Some(id)).ok_or(Fail(404, "Text nicht gefunden".into()))?;
                (ctx.copy)(&text).map_err(|e| Fail(503, e))?;
                Ok(json!({"ok": true}))
            } else if let ("POST", Some(id)) = (method, tail.strip_suffix("/text")) {
                if !valid_id(id) {
                    return bad("Ungültige Aufnahme-ID");
                }
                let text = updated_history_text(&store, id, body)?;
                shared.cache.lock().unwrap_or_else(|e| e.into_inner()).invalidate_history();
                Ok(json!({"ok": true, "id": id, "text": text}))
            } else if method == "DELETE" && valid_id(tail) {
                if store.pending().iter().any(|p| p.id == tail) || store.dir().join(format!("{tail}.wav.part")).exists() {
                    return Err(Fail(409, "Offene Aufnahme erst im Verlauf wiederherstellen, bevor sie gelöscht wird.".into()));
                }
                store.dictation_text(Some(tail)).ok_or(Fail(404, "Aufnahme nicht gefunden".into()))?;
                for suffix in [".done.wav", ".raw.txt", ".meta.json", ".txt"] {
                    match std::fs::remove_file(store.dir().join(format!("{tail}{suffix}"))) {
                        Ok(()) => {}
                        Err(e) if e.kind() == io::ErrorKind::NotFound => {}
                        Err(e) => return Err(io_fail(e)),
                    }
                }
                shared.cache.lock().unwrap_or_else(|e| e.into_inner()).invalidate_history();
                Ok(json!({"ok": true}))
            } else {
                Err(Fail(404, "Unbekannte Verlaufs-Route".into()))
            }
        }
        _ => Err(Fail(404, "Unbekannte Route".into())),
    }
}

/// „Korrigieren und merken“: gespeicherten Diktattext atomar ersetzen, das Glossar pflegt die Oberfläche über
/// `POST /api/glossary`. Nur bestehende Texte, nie leere oder unbegrenzte Eingaben.
fn updated_history_text(store: &RecordingStore, id: &str, body: &Value) -> R<String> {
    if store.dictation_text(Some(id)).is_none() {
        return Err(Fail(404, "Text nicht gefunden".into()));
    }
    let text = body["text"].as_str().ok_or_else(|| Fail(400, "text fehlt".into()))?;
    if text.trim().is_empty() || text.chars().count() > 200_000 || text.contains('\0') {
        return bad("Ungültiger Text");
    }
    crate::fsutil::write_atomic(&store.dir().join(format!("{id}.txt")), text.as_bytes()).map_err(io_fail)?;
    Ok(text.to_string())
}

fn copy_candidates(wayland: bool, x11: bool) -> &'static [(&'static str, &'static [&'static str])] {
    const WL: (&str, &[&str]) = ("wl-copy", &[]);
    const XCLIP: (&str, &[&str]) = ("xclip", &["-selection", "clipboard", "-i"]);
    if wayland && !x11 { &[WL] } else if x11 && !wayland { &[XCLIP] } else { &[WL, XCLIP] }
}

/// Text passend zur Sitzung in die Zwischenablage legen (Wayland: `wl-copy`, X11: `xclip`) und echten Schreib-/Exit-Erfolg prüfen.
pub fn copy_to_clipboard(text: &str) -> Result<(), String> {
    use std::process::{Command, Stdio};
    let nonempty = |k: &str| std::env::var(k).ok().is_some_and(|v| !v.trim().is_empty());
    let wayland = nonempty("WAYLAND_DISPLAY") || std::env::var("XDG_SESSION_TYPE").is_ok_and(|v| v.eq_ignore_ascii_case("wayland"));
    let x11 = nonempty("DISPLAY") || std::env::var("XDG_SESSION_TYPE").is_ok_and(|v| v.eq_ignore_ascii_case("x11"));
    let mut last = "Weder wl-copy noch xclip gefunden".to_string();
    for (program, args) in copy_candidates(wayland, x11) {
        let mut child = match Command::new(program).args(*args).stdin(Stdio::piped()).stdout(Stdio::null()).stderr(Stdio::piped()).spawn() {
            Ok(c) => c,
            Err(e) => {
                last = format!("{program} nicht startbar: {e}");
                continue;
            }
        };
        if let Some(mut stdin) = child.stdin.take() {
            if let Err(e) = stdin.write_all(text.as_bytes()) {
                let _ = child.kill();
                let _ = child.wait();
                last = format!("{program}: Schreiben fehlgeschlagen: {e}");
                continue;
            }
            // stdin schließen, damit wl-copy/xclip die Eingabe abschließen und den Exit-Status melden
        }
        match child.wait() {
            Ok(status) if status.success() => return Ok(()),
            Ok(status) => {
                let mut detail = String::new();
                if let Some(e) = child.stderr.take() {
                    let _ = e.take(1024).read_to_string(&mut detail);
                }
                last = format!("{program} fehlgeschlagen ({status}): {}", detail.trim());
            }
            Err(e) => last = format!("{program}: {e}"),
        }
    }
    Err(last)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn api_requires_exact_session_token() {
        let tmp = tempfile::tempdir().unwrap();
        let server = UiServer::bind(
            UiCtx { home: tmp.path().to_owned(), socket: tmp.path().join("no.sock"), version: "test", copy: Box::new(|_| Ok(())) },
            0,
        ).unwrap();
        let status = |header: &str| {
            let host = &server.shared.authority;
            let mut client = TcpStream::connect(host).unwrap();
            write!(client, "GET /api/status HTTP/1.1\r\nHost: {host}\r\n{header}\r\n").unwrap();
            handle(server.listener.accept().unwrap().0, &server.shared).unwrap();
            let mut line = String::new();
            BufReader::new(client).read_line(&mut line).unwrap();
            line
        };
        assert!(status("").starts_with("HTTP/1.1 401"));
        for index in [0, 32, 63] {
            let mut bad = server.token.clone();
            bad.replace_range(index..=index, "x");
            assert!(status(&format!("X-Tell-Token: {bad}\r\n")).starts_with("HTTP/1.1 401"));
        }
        assert!(status(&format!("X-Tell-Token: {}\r\n", server.token)).starts_with("HTTP/1.1 200"));
    }

    #[test]
    fn linux_status_advertises_platform_capabilities() {
        let tmp = tempfile::tempdir().unwrap();
        let server = UiServer::bind(
            UiCtx {
                home: tmp.path().to_path_buf(),
                socket: tmp.path().join("kein-daemon.sock"),
                version: "test",
                copy: Box::new(|_| Ok(())),
            },
            0,
        )
        .unwrap();
        let st = status(&server.shared);
        assert_eq!(st["platform"], "linux");
        let c = &st["capabilities"];
        assert_eq!(c["platform"], "linux");
        for key in ["meetings", "clips", "sync", "mics", "autostart", "updates", "feedback", "pill"] {
            assert_eq!(c[key], false, "Linux kann {key} in `tell ui` nicht");
        }
    }

    fn call(server: &UiServer, method: &str, path: &str, body: Value) -> Value {
        route(&server.shared, &Request { method: method.into(), path: path.into(), query: String::new(), body, headers: BTreeMap::new() })
            .unwrap_or_else(|Fail(code, msg)| panic!("{method} {path} → {code}: {msg}"))
    }

    fn call_query(server: &UiServer, method: &str, path: &str, query: &str, body: Value) -> Value {
        route(&server.shared, &Request { method: method.into(), path: path.into(), query: query.into(), body, headers: BTreeMap::new() })
            .unwrap_or_else(|Fail(code, msg)| panic!("{method} {path}?{query} → {code}: {msg}"))
    }

    #[test]
    fn history_is_paginated_with_default_50_and_cursor() {
        let tmp = tempfile::tempdir().unwrap();
        let server = UiServer::bind(
            UiCtx { home: tmp.path().to_path_buf(), socket: tmp.path().join("kein-daemon.sock"), version: "test", copy: Box::new(|_| Ok(())) },
            0,
        )
        .unwrap();
        let store = RecordingStore::new(Paths::new(tmp.path()).recordings());
        std::fs::create_dir_all(store.dir()).unwrap();
        for i in 1..=60 {
            let id = format!("rec-0000{i:02}");
            std::fs::write(store.dir().join(format!("{id}.txt")), format!("Text {i}")).unwrap();
        }
        let first = call(&server, "GET", "/api/history", Value::Null);
        assert_eq!(first["items"].as_array().unwrap().len(), 50);
        assert_eq!(first["total"].as_u64(), Some(60));
        assert_eq!(first["hasMore"].as_bool(), Some(true));
        let cursor = first["nextCursor"].as_str().expect("Cursor");
        let second = call_query(&server, "GET", "/api/history", &format!("cursor={cursor}"), Value::Null);
        assert_eq!(second["items"].as_array().unwrap().len(), 10);
        assert_eq!(second["hasMore"].as_bool(), Some(false));
        assert!(second["nextCursor"].is_null());
        assert_eq!(first["items"][0]["text"], "Text 60");
        assert_eq!(second["items"][9]["text"], "Text 1");
    }

    #[test]
    fn style_is_read_and_written_from_the_single_config_source() {
        let tmp = tempfile::tempdir().unwrap();
        let server = UiServer::bind(
            UiCtx { home: tmp.path().to_path_buf(), socket: tmp.path().join("kein-daemon.sock"), version: "test", copy: Box::new(|_| Ok(())) },
            0,
        )
        .unwrap();
        let v = call(&server, "POST", "/api/config", json!({"style": "raw"}));
        assert_eq!(v["style"], "raw");
        assert_eq!(call(&server, "GET", "/api/config", Value::Null)["style"], "raw");
        let p = Paths::new(tmp.path());
        assert_eq!(Config::load(&p.config()).string("style"), "raw");
        let shell = std::fs::read_to_string(p.home.join("ui-shell.json")).unwrap_or_default();
        assert!(!shell.contains("\"style\""), "Stil liegt nur in config.json: {shell}");
    }

    fn status_with_reply(answer: Value) -> Value {
        use std::io::{BufRead, BufReader};
        let tmp = tempfile::tempdir().unwrap();
        let socket = tmp.path().join("tell.sock");
        let listener = std::os::unix::net::UnixListener::bind(&socket).unwrap();
        std::thread::spawn(move || {
            if let Ok((stream, _)) = listener.accept() {
                let mut line = String::new();
                let _ = BufReader::new((&stream).take(4096)).read_line(&mut line);
                let _ = writeln!(&stream, "{answer}");
            }
        });
        let server = UiServer::bind(
            UiCtx { home: tmp.path().to_path_buf(), socket: socket.clone(), version: "test", copy: Box::new(|_| Ok(())) },
            0,
        )
        .unwrap();
        status(&server.shared)
    }

    #[test]
    fn ready_service_with_unloaded_model_can_still_take_dictation() {
        let cold = status_with_reply(json!({"ok": true, "state": "idle", "model": "ready", "model_loaded": false}));
        assert_eq!(cold["modelLoaded"], false);
        assert_eq!(cold["engineReady"], true);
        let previous = status_with_reply(json!({"ok": true, "state": "idle", "model": "ready"}));
        assert_eq!(previous["modelLoaded"], true);
    }

    #[test]
    fn status_passes_through_hotkey_detail_and_model_error() {
        let st = status_with_reply(json!({"ok": true, "state": "idle", "model": "failed", "model_error": "modell kaputt",
                                         "hotkey": {"ok": false, "detail": "Taste belegt"}}));
        assert_eq!(st["model_error"], "modell kaputt");
        assert_eq!(st["modelError"], "modell kaputt");
        assert_eq!(st["hotkey_ok"], false);
        assert_eq!(st["hotkey_detail"], "Taste belegt");
        assert_eq!(st["daemon_hotkey"]["ok"], false);
        // bestehende Clients lesen weiterhin den Tastennamen als String
        assert_eq!(st["hotkey"], "rightalt");
    }

    #[test]
    fn copy_command_follows_the_session_type() {
        assert_eq!(copy_candidates(true, true)[0].0, "wl-copy");
        assert_eq!(copy_candidates(true, false), &[("wl-copy", &[][..])]);
        assert_eq!(copy_candidates(false, true)[0].0, "xclip");
        assert_eq!(copy_candidates(false, false).len(), 2);
    }

    fn call_raw(server: &UiServer, method: &str, path: &str, body: Value) -> R<Value> {
        route(&server.shared, &Request { method: method.into(), path: path.into(), query: String::new(), body, headers: BTreeMap::new() })
    }

    #[test]
    fn word_correction_persists_history_text_and_learns_glossary() {
        let tmp = tempfile::tempdir().unwrap();
        let server = UiServer::bind(
            UiCtx { home: tmp.path().to_path_buf(), socket: tmp.path().join("kein-daemon.sock"), version: "test", copy: Box::new(|_| Ok(())) },
            0,
        )
        .unwrap();
        let store = RecordingStore::new(Paths::new(tmp.path()).recordings());
        std::fs::create_dir_all(store.dir()).unwrap();
        std::fs::write(store.dir().join("rec-1.txt"), "Hallo Moritz, wie geht es dir?").unwrap();
        let v = call(&server, "POST", "/api/history/rec-1/text", json!({"text": "Hallo Mauritz, wie geht es dir?"}));
        assert_eq!(v["ok"], true);
        assert_eq!(v["text"], "Hallo Mauritz, wie geht es dir?");
        assert_eq!(std::fs::read_to_string(store.dir().join("rec-1.txt")).unwrap(), "Hallo Mauritz, wie geht es dir?");
        let hist = call(&server, "GET", "/api/history", Value::Null);
        assert_eq!(hist["items"][0]["text"], "Hallo Mauritz, wie geht es dir?");
        // „Korrigieren und merken“ nutzt den bestehenden Glossar-Endpunkt
        call(&server, "POST", "/api/glossary", json!({"heard": "Moritz", "fixed": "Mauritz"}));
        let g = call(&server, "GET", "/api/glossary", Value::Null);
        let term = g["terms"].as_array().unwrap().iter().find(|t| t["term"] == "Mauritz").expect("Begriff gelernt");
        assert_eq!(term["aliases"], json!(["moritz"]));
        // Nur bestehende Texte, nie leer oder mit ungültiger ID
        assert!(call_raw(&server, "POST", "/api/history/rec-1/text", json!({"text": "   "})).is_err());
        assert!(call_raw(&server, "POST", "/api/history/rec-404/text", json!({"text": "Text"})).is_err());
        assert!(call_raw(&server, "POST", "/api/history/../text", json!({"text": "Text"})).is_err());
        assert_eq!(std::fs::read_to_string(store.dir().join("rec-1.txt")).unwrap(), "Hallo Mauritz, wie geht es dir?");
    }

    #[test]
    fn auto_learn_can_be_disabled_while_glossary_stays_viewable_and_deletable() {
        let tmp = tempfile::tempdir().unwrap();
        let server = UiServer::bind(
            UiCtx { home: tmp.path().to_path_buf(), socket: tmp.path().join("kein-daemon.sock"), version: "test", copy: Box::new(|_| Ok(())) },
            0,
        )
        .unwrap();
        assert_eq!(call(&server, "POST", "/api/config", json!({"autoLearn": false}))["autoLearn"], false);
        assert_eq!(call(&server, "GET", "/api/config", Value::Null)["autoLearn"], false);
        call(&server, "POST", "/api/glossary", json!({"heard": "Moritz", "fixed": "Mauritz"}));
        let g = call(&server, "GET", "/api/glossary", Value::Null);
        let term = g["terms"].as_array().unwrap().iter().find(|t| t["term"] == "Mauritz").expect("Gelerntes bleibt sichtbar");
        assert_eq!(term["aliases"], json!(["moritz"]));
        let removed = call(&server, "DELETE", "/api/glossary", json!({"heard": "moritz"}));
        let term = removed["terms"].as_array().unwrap().iter().find(|t| t["term"] == "Mauritz").unwrap();
        assert_eq!(term["aliases"], json!([]));
    }

    #[test]
    fn shared_ui_matches_design_copy_reduced_motion_hidden_qr_and_word_correction() {
        for needle in [
            "Wie schreibt man das Wort?",
            "Korrigieren und merken",
            "Nur diesmal ändern",
            "Gehört als",
            "Auf diesem Gerät eingerichtet",
            "Weiteres Gerät koppeln",
            "Gerät hinzufügen",
            "Dein erstes Diktat.",
            "${readyHint(st.hotkey, S.config?.activationMode)}. Deine Diktate findest du hier wieder.",
            "Noch keine Meetings",
            "Nimm ein Gespräch auf und finde später jede wichtige Stelle wieder.",
            "Wie heißt jemand, den du oft erwähnst?",
            "Bring Tell die richtige Schreibweise bei.",
            "Ein Wort für einen ganzen Text.",
            "Sage „Meine Adresse“ und Tell setzt sie ein.",
            "Was hast du gesagt?",
            "Finde Wörter, Nachrichten und Gesprächsstellen wieder.",
            "Letztes Diktat hier einfügen",
            "/api/history/last/insert",
            "@media (prefers-reduced-motion:reduce)",
            "--signal:#D63A24",
            "--signal-live:#FF5232",
            "--ok:",
            "Automatisch aus Korrekturen lernen",
            "/text`",
        ] {
            assert!(HTML.contains(needle), "gemeinsame Oberfläche fehlt: {needle}");
        }
        assert!(!HTML.contains("Geräte verbunden"));
        assert!(!HTML.contains("Supabase") && !HTML.contains("Figma"));
        // QR und Kopplungs-Link werden erst im Klick-Handler geladen, nie aus dem Status gezeichnet
        assert!(HTML.contains("addToggle.onclick = async () => {"));
        assert_eq!(HTML.matches("showQr(").count(), 2, "nur Definition und Klick");
        assert!(HTML.contains("showQr(await POST(\"/api/sync/pairing\"))"));
        assert!(!HTML.contains("sy.qrSvg") && !HTML.contains("sy.pairingUri"));
        assert!(HTML.contains("body.replaceChildren(status, el(\"div\", { style: \"height:12px\" }), addCard, advCard);"));
    }

    #[test]
    fn tell_pill_keeps_signal_tokens_gate_and_redraw_dedup() {
        let pill = include_str!("../../linux/tell-pill");
        for needle in [
            "--self-test",
            "SIGNAL = (1.0, 0.322, 0.196)",
            "ACTION = (0.839, 0.227, 0.141)",
            "PROCESSING_GATE = 0.25",
            "def waiting_for(held, state):",
            "def bar_heights(levels, waiting=False):",
            "def bar_color(level):",
            "def process_phase(held):",
            "if draw_key != self._draw_key:",
            "self._phase = phase or 0",
        ] {
            assert!(pill.contains(needle), "tell-pill fehlt: {needle}");
        }
        assert!(pill.lines().count() < 260, "tell-pill bleibt eine schlanke 32-px-Pille");
    }

    #[test]
    fn ui_cache_hits_and_invalidates_immediately_on_every_mutation() {
        let tmp = tempfile::tempdir().unwrap();
        let server = UiServer::bind(
            UiCtx {
                home: tmp.path().to_path_buf(),
                socket: tmp.path().join("kein-daemon.sock"),
                version: "test",
                copy: Box::new(|_| Ok(())),
            },
            0,
        )
        .unwrap();
        let store = RecordingStore::new(Paths::new(tmp.path()).recordings());
        std::fs::create_dir_all(store.dir()).unwrap();
        std::fs::write(store.dir().join("rec-1.txt"), "Erster Text").unwrap();
        std::fs::write(store.dir().join("rec-1.raw.txt"), "Roh eins").unwrap();
        std::fs::write(store.dir().join("rec-1.meta.json"), r#"{"app":"Notizen"}"#).unwrap();

        let first = call(&server, "GET", "/api/history", Value::Null);
        let first_rows = history_rows(&store, &server.shared.cache);
        assert!(Arc::ptr_eq(&first_rows, &history_rows(&store, &server.shared.cache)), "unveränderter Verlauf muss aus dem RAM-Cache kommen");
        assert_eq!(first["items"][0]["text"], "Erster Text");
        assert_eq!(first["items"][0]["rawText"], "Roh eins");
        assert_eq!(first["items"][0]["app"], "Notizen");

        // Inhalt ändern: sofort sichtbar, kein alter Cache
        std::fs::write(store.dir().join("rec-1.txt"), "Geänderter Text").unwrap();
        let changed = call(&server, "GET", "/api/history", Value::Null);
        assert_eq!(changed["items"][0]["text"], "Geänderter Text");
        assert!(!Arc::ptr_eq(&first_rows, &history_rows(&store, &server.shared.cache)));

        // Neue offene Aufnahme: sofort in Verlauf und Status-pending
        std::fs::write(store.dir().join("rec-2.wav"), crate::wav::header(0, 16_000, 1)).unwrap();
        std::fs::write(store.dir().join("rec-2.txt"), "Offener Text").unwrap();
        let st = status(&server.shared);
        assert_eq!(st["pending"], 1);
        let with_pending = call(&server, "GET", "/api/history", Value::Null);
        assert_eq!(with_pending["items"].as_array().unwrap().len(), 2);
        assert_eq!(with_pending["items"][0]["id"], "rec-2");
        assert_eq!(with_pending["items"][0]["status"], "pending");

        // Zustellung und Löschen wirken sofort auf Verlauf und pending
        std::fs::rename(store.dir().join("rec-2.wav"), store.dir().join("rec-2.done.wav")).unwrap();
        assert_eq!(status(&server.shared)["pending"], 0);
        assert_eq!(call(&server, "GET", "/api/history", Value::Null)["items"][0]["status"], "done");
        call(&server, "DELETE", "/api/history/rec-1", Value::Null);
        call(&server, "DELETE", "/api/history/rec-2", Value::Null);
        assert_eq!(call(&server, "GET", "/api/history", Value::Null)["items"], json!([]));

        // Konfiguration: Standard, POST, externe Änderung — jeweils sofort im Status
        assert_eq!(status(&server.shared)["hotkey"], "rightalt");
        call(&server, "POST", "/api/config", json!({"hotkey": "f9"}));
        assert_eq!(status(&server.shared)["hotkey"], "f9");
        let paths = Paths::new(tmp.path());
        let mut c = Config::load(&paths.config());
        c.set("trigger.primary", "f10").unwrap();
        assert_eq!(status(&server.shared)["hotkey"], "f10");
    }
}
