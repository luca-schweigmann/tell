//! `tell ui`: schlanker Loopback-Server für dieselbe Oberfläche wie Tell für Windows (`windows/ui/index.html`): Status,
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

const HTML: &str = include_str!("../../windows/ui/index.html");
const MAX_BODY: usize = 128 * 1024;
const MAX_HEADER: usize = 16 * 1024;
const MAX_CONNECTIONS: usize = 16;
const THEMES: [&str; 3] = ["system", "dark", "light"];
const CONFIG_KEYS: [(&str, &str); 6] = [
    ("hotkey", "trigger.primary"),
    ("mic", "mic"),
    ("avoidBluetooth", "avoid-bluetooth-mic"),
    ("preRollMs", "pre-roll"),
    ("hudAnchor", "hud-anchor"),
    ("pillStyle", "pill-style"),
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
        let shared = Arc::new(Shared { ctx, authority, token: token.clone(), open: AtomicUsize::new(0), write_gate: Mutex::new(()) });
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
        if query_token != Some(shared.token.as_str()) {
            return respond(&mut stream, 401, "application/json", br#"{"error":"Session token required"}"#);
        }
        let page = HTML.replacen("__TELL_TOKEN__", &shared.token, 1);
        return respond(&mut stream, 200, "text/html; charset=utf-8", page.as_bytes());
    }
    if !req.path.starts_with("/api/") {
        return respond(&mut stream, 404, "application/json", br#"{"error":"Unknown route"}"#);
    }
    if h("x-tell-token") != Some(shared.token.as_str()) {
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

fn history_rows(store: &RecordingStore) -> Vec<Value> {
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
    // unter Linux gibt es keinen Einrichtungsassistenten der Oberfläche: das macht `tell setup`
    let mut out = json!({"onboardingDone": true, "style": c.string("style"), "theme": theme, "autostart": false});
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
                "style" if v.as_str().is_some_and(|s| !s.is_empty() && s.len() <= 64) => sh[k] = v.clone(),
                "theme" if v.as_str().is_some_and(|t| THEMES.contains(&t)) => sh[k] = v.clone(),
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
    let c = Config::load(&paths.config());
    let store = RecordingStore::new(paths.recordings());
    let live = daemon::request(&ctx.socket, "status").ok().filter(|v| v["ok"] == true);
    let state = live.as_ref().and_then(|v| v["state"].as_str()).unwrap_or("off");
    let model = live.as_ref().and_then(|v| v["model"].as_str()).unwrap_or("off");
    json!({
        "ok": true, "version": ctx.version, "platform": "linux", "mode": "installed",
        "daemon": live.is_some(), "state": state, "model": model, "modelLoaded": model == "ready", "engineReady": model == "ready",
        "recording": state == "recording", "busy": state == "transcribing",
        "pending": store.pending().len(), "onboardingDone": true, "hotkey": c.string("trigger.primary"), "mic": c.string("mic"),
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
            let items: Vec<Value> = history_rows(&store)
                .into_iter()
                .filter(|v| q.is_empty() || v["text"].as_str().unwrap_or("").to_lowercase().contains(&q) || v["rawText"].as_str().unwrap_or("").to_lowercase().contains(&q))
                .collect();
            Ok(json!({"ok": true, "items": items}))
        }
        ("POST", "/api/history/recover") => {
            let pending = store.pending().len();
            let socket = ctx.socket.clone();
            std::thread::spawn(move || daemon::request(&socket, "recover"));
            Ok(json!({"ok": true, "queued": true, "pending": pending}))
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
        ("POST", "/api/config") => save_config(&ctx.home, body),
        ("GET", "/api/mcp/access") => {
            let a = history::Access::load(&ctx.home);
            Ok(json!({"ok": true, "dictationsShared": a.dictations, "sharedMeetings": [], "mcpCommand": "tell mcp"}))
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
            Ok(json!({"ok": true, "dictationsShared": a.dictations, "sharedMeetings": [], "mcpCommand": "tell mcp"}))
        }
        ("GET", "/api/mics") => Ok(json!({"ok": true, "mics": []})),
        ("GET", "/api/mic-level") => Ok(json!({"ok": true, "level": 0})),
        ("GET", "/api/update/status") => Ok(json!({"ok": true, "state": "idle"})),
        ("POST", "/api/update/check") => Err(Fail(503, "Updates unter Linux: tell update".into())),
        ("GET", "/api/meetings") => Ok(json!({"ok": true, "active": null, "items": []})),
        ("GET", "/api/clips") => Ok(json!({"ok": true, "items": []})),
        ("GET", "/api/sync") => Ok(json!({"ok": true, "available": false, "enabled": false, "phase": "off"})),
        ("GET", "/api/clips/record/status") => Ok(json!({"ok": true, "recording": null})),
        _ if path.starts_with("/api/history/") => {
            let tail = &path["/api/history/".len()..];
            if let ("POST", Some(id)) = (method, tail.strip_suffix("/copy")) {
                if !valid_id(id) {
                    return bad("Ungültige Aufnahme-ID");
                }
                let (_, _, text) = store.dictation_text(Some(id)).ok_or(Fail(404, "Text nicht gefunden".into()))?;
                (ctx.copy)(&text).map_err(|e| Fail(503, e))?;
                Ok(json!({"ok": true}))
            } else if method == "DELETE" && valid_id(tail) {
                if store.pending().iter().any(|p| p.id == tail) || store.dir().join(format!("{tail}.wav.part")).exists() {
                    return Err(Fail(409, "Offene Aufnahme erst wiederherstellen (tell recover)".into()));
                }
                store.dictation_text(Some(tail)).ok_or(Fail(404, "Aufnahme nicht gefunden".into()))?;
                for suffix in [".done.wav", ".raw.txt", ".meta.json", ".txt"] {
                    match std::fs::remove_file(store.dir().join(format!("{tail}{suffix}"))) {
                        Ok(()) => {}
                        Err(e) if e.kind() == io::ErrorKind::NotFound => {}
                        Err(e) => return Err(io_fail(e)),
                    }
                }
                Ok(json!({"ok": true}))
            } else {
                Err(Fail(404, "Unbekannte Verlaufs-Route".into()))
            }
        }
        _ => Err(Fail(404, "Unbekannte Route".into())),
    }
}

/// Text in die Zwischenablage legen: `wl-copy` (Wayland) oder `xclip` (X11)
pub fn copy_to_clipboard(text: &str) -> Result<(), String> {
    use std::process::{Command, Stdio};
    for (program, args) in [("wl-copy", &[][..]), ("xclip", &["-selection", "clipboard"][..])] {
        let Ok(mut child) = Command::new(program).args(args).stdin(Stdio::piped()).stdout(Stdio::null()).stderr(Stdio::null()).spawn() else { continue };
        if let Some(mut stdin) = child.stdin.take() {
            let _ = stdin.write_all(text.as_bytes());
        }
        // wl-copy bleibt als Besitzer der Auswahl im Hintergrund; der Aufrufer wartet nicht darauf
        std::thread::spawn(move || child.wait());
        return Ok(());
    }
    Err("Weder wl-copy noch xclip gefunden".into())
}
