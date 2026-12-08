//! Loopback-only app RPC. The UI and RPC share one exact origin. No CORS wildcard,
//! no disk-served paths, and no unauthenticated mutation.
use serde_json::{json, Value};
use std::{
    collections::BTreeMap,
    fs,
    io::{self, BufRead, BufReader, Read, Write},
    net::{TcpListener, TcpStream},
    path::{Path, PathBuf},
    sync::Arc,
    time::{Duration, SystemTime, UNIX_EPOCH},
};
use tell_core::{
    config::{self, Config},
    glossary::GlossaryStore,
    home::Paths,
    recorder::RecordingStore,
    snippets::{AddResult, SnippetStore},
};

pub type RpcResult = Result<Value, RpcError>;
#[derive(Debug)]
pub struct RpcError(pub u16, pub String);
impl RpcError {
    pub fn bad(message: impl Into<String>) -> Self {
        Self(400, message.into())
    }
    pub fn failed(message: impl Into<String>) -> Self {
        Self(500, message.into())
    }
}
type R<T> = Result<T, RpcError>;

/// Implement independently for meetings, sync and clips. Only authenticated routes arrive here.
pub trait Extension: Send + Sync {
    fn handle(&self, method: &str, path: &str, body: &Value) -> RpcResult;
    /// Optional binary response (e.g. PNG clip thumbnails via `GET /api/clips/{id}/image`).
    fn handle_binary(&self, _method: &str, _path: &str) -> Option<Result<(String, Vec<u8>), RpcError>> {
        None
    }
}
#[derive(Default)]
pub struct Extensions {
    pub meetings: Option<Arc<dyn Extension>>,
    pub sync: Option<Arc<dyn Extension>>,
    pub clips: Option<Arc<dyn Extension>>,
}

/// OS actions are injectable for headless tests. No clipboard or network access in tests.
pub trait Platform: Send + Sync {
    fn status(&self) -> Value {
        json!({})
    }
    fn copy(&self, _: &str) -> R<()> {
        Err(RpcError(503, "Clipboard unavailable".into()))
    }
    fn recover(&self) -> R<()> {
        Err(RpcError(503, "Recovery unavailable".into()))
    }
    fn mics(&self) -> RpcResult {
        Ok(json!({"ok":true,"mics":[]}))
    }
    fn mic_level(&self) -> RpcResult {
        Ok(json!({"level":0.0,"available":false}))
    }
    fn autostart(&self) -> R<bool> {
        Ok(false)
    }
    fn set_autostart(&self, _: bool) -> R<()> {
        Err(RpcError(503, "Autostart unavailable".into()))
    }
    fn update(&self) -> RpcResult {
        Err(RpcError(503, "Update unavailable".into()))
    }
    fn feedback(&self, _: &Value) -> RpcResult {
        Err(RpcError(503, "Feedback unavailable".into()))
    }
}

pub struct App {
    paths: Paths,
    platform: Arc<dyn Platform>,
    extensions: Extensions,
}
const CONFIG_KEYS: [(&str, &str); 4] = [
    ("hotkey", "trigger.primary"),
    ("mic", "mic"),
    ("avoidBluetooth", "avoid-bluetooth-mic"),
    ("preRollMs", "pre-roll"),
];
const MAX_BODY: usize = 128 * 1024;
const MAX_HEADER: usize = 16 * 1024;

impl App {
    pub fn new(home: &Path, platform: Arc<dyn Platform>, extensions: Extensions) -> Self {
        Self {
            paths: Paths::new(home),
            platform,
            extensions,
        }
    }
    fn shell_path(&self) -> PathBuf {
        self.paths.config().with_file_name("windows-shell.json")
    }
    fn shell(&self) -> Value {
        fs::read(self.shell_path())
            .ok()
            .and_then(|v| serde_json::from_slice(&v).ok())
            .filter(Value::is_object)
            .unwrap_or_else(|| json!({}))
    }
    pub fn onboarding_done(&self) -> bool {
        self.shell()["onboardingDone"].as_bool().unwrap_or(false)
    }
    fn configuration(&self) -> RpcResult {
        let c = Config::load(&self.paths.config());
        let mut out = json!({"onboardingDone":self.onboarding_done(),"style":self.shell()["style"].as_str().unwrap_or("auto"),"autostart":self.platform.autostart()?});
        for (external, internal) in CONFIG_KEYS {
            out[external] = c
                .get(internal)
                .map_err(|e| RpcError::failed(e.to_string()))?
                .value;
        }
        Ok(out)
    }
    fn save_config(&self, body: &Value) -> RpcResult {
        let obj = body
            .as_object()
            .ok_or_else(|| RpcError::bad("Expected object"))?;
        let mut updates = Vec::new();
        let mut shell = self.shell();
        let mut autostart = None;
        // Validate every field before making changes.
        for (k, v) in obj {
            if k == "ok" {
                continue;
            }
            if let Some((_, internal)) = CONFIG_KEYS.iter().find(|(external, _)| *external == k) {
                let def = config::def(internal).unwrap();
                let raw = match (&def.ty, v) {
                    (config::ValueType::String, Value::Null) if k == "mic" => String::new(),
                    (config::ValueType::String | config::ValueType::Chord, Value::String(s)) => {
                        s.clone()
                    }
                    (config::ValueType::Bool, Value::Bool(_))
                    | (config::ValueType::Int { .. }, Value::Number(_)) => v.to_string(),
                    _ => return Err(RpcError::bad(format!("Wrong type: {k}"))),
                };
                config::parse_value(&def, &raw).map_err(|e| RpcError::bad(e.to_string()))?;
                if k == "hotkey" {
                    let chord = tell_core::platform::Chord::parse(&raw)
                        .map_err(|e| RpcError::bad(e.to_string()))?;
                    if tell_core::platform::windows::chord_vks(&chord).is_none() {
                        return Err(RpcError::bad("Unsupported Windows hotkey"));
                    }
                }
                updates.push((*internal, raw));
            } else {
                match k.as_str() {
                    "style" if v.as_str().is_some_and(|s| !s.is_empty() && s.len() <= 64) => {
                        shell[k] = v.clone()
                    }
                    "onboardingDone" if v.is_boolean() => shell[k] = v.clone(),
                    "autostart" if v.is_boolean() => autostart = v.as_bool(),
                    _ => return Err(RpcError::bad(format!("Unknown or invalid setting: {k}"))),
                }
            }
        }
        if let Some(on) = autostart {
            self.platform.set_autostart(on)?;
        }
        let mut c = Config::load(&self.paths.config());
        for (k, v) in updates {
            c.set(k, &v).map_err(|e| RpcError::failed(e.to_string()))?;
        }
        tell_core::fsutil::write_atomic(&self.shell_path(), &serde_json::to_vec(&shell).unwrap())
            .map_err(io_error)?;
        self.configuration()
    }
    pub fn route(&self, method: &str, target: &str, body: &Value) -> RpcResult {
        let (path, query) = target.split_once('?').unwrap_or((target, ""));
        let store = RecordingStore::new(self.paths.recordings());
        let g = GlossaryStore::new(self.paths.glossary());
        let s = SnippetStore::at_home(&self.paths.config().parent().unwrap());
        match (method, path) {
            ("GET", "/api/status") => {
                let c = Config::load(&self.paths.config());
                let mut status = self.platform.status();
                status["ok"] = json!(true);
                status["version"] = json!(env!("CARGO_PKG_VERSION"));
                status["platform"] = json!("windows");
                status["pending"] = json!(store.pending().len());
                status["onboardingDone"] = json!(self.onboarding_done());
                status["hotkey"] = json!(c.string("trigger.primary"));
                status["mic"] = json!(c.string("mic"));
                status["autostart"] = json!(self.platform.autostart().unwrap_or(false));
                if status.get("engineReady").is_none() {
                    status["engineReady"] = json!(status["modelLoaded"].as_bool().unwrap_or(false));
                }
                if status.get("mode").is_none() {
                    status["mode"] = json!(if status["portable"].as_bool().unwrap_or(false) { "portable" } else { "installed" });
                }
                let sync_enabled = self
                    .extensions
                    .sync
                    .as_ref()
                    .and_then(|e| e.handle("GET", "/api/sync", &Value::Null).ok())
                    .and_then(|v| v["enabled"].as_bool())
                    .unwrap_or(false);
                let meeting_active = self
                    .extensions
                    .meetings
                    .as_ref()
                    .and_then(|e| e.handle("GET", "/api/meetings", &Value::Null).ok())
                    .map(|v| !v["active"].is_null())
                    .unwrap_or(false);
                status["syncEnabled"] = json!(sync_enabled);
                status["meetingActive"] = json!(meeting_active);
                Ok(status)
            }
            ("GET", "/api/history") => {
                let q = query
                    .split('&')
                    .find_map(|pair| pair.strip_prefix("q="))
                    .map(decode)
                    .transpose()?
                    .unwrap_or_default()
                    .to_lowercase();
                let items: Vec<_> = history(&store)
                    .into_iter()
                    .filter(|v| {
                        q.is_empty()
                            || v["text"].as_str().unwrap_or("").to_lowercase().contains(&q)
                            || v["rawText"].as_str().unwrap_or("").to_lowercase().contains(&q)
                    })
                    .collect();
                Ok(json!({"ok":true,"items":items}))
            }
            ("POST", "/api/history/recover") => {
                let pending = store.pending().len();
                self.platform.recover()?;
                Ok(json!({"ok":true,"queued":true,"pending":pending}))
            }
            ("GET", "/api/glossary") => {
                let data = g.load();
                let terms:Vec<_>=data.terms.iter().map(|term|json!({"term":term,"aliases":data.aliases.iter().filter(|(_,fixed)|*fixed==term).map(|(heard,_)|heard).collect::<Vec<_>>()})).collect();
                Ok(json!({"ok":true,"terms":terms}))
            }
            ("POST", "/api/glossary") => {
                if body.get("heard").is_some() {
                    if !g.set_alias(required(body, "heard")?, required(body, "fixed")?) {
                        return Err(RpcError::bad("Glossary entry unchanged or invalid"));
                    }
                } else {
                    let term = required(body, "term")?.trim();
                    let aliases = body
                        .get("aliases")
                        .map(|v| v.as_array().ok_or_else(|| RpcError::bad("Invalid aliases")))
                        .transpose()?;
                    if !tell_core::glossary::valid_term(term)
                        || aliases.is_some_and(|a| {
                            a.iter().any(|v| {
                                !v.as_str()
                                    .map(str::trim)
                                    .is_some_and(tell_core::glossary::valid_term)
                            })
                        })
                    {
                        return Err(RpcError::bad("Invalid term or alias"));
                    }
                    let _ = g.add_term(term);
                    if let Some(aliases) = aliases {
                        let wanted: Vec<String> = aliases
                            .iter()
                            .filter_map(|v| v.as_str().map(|s| s.trim().to_string()))
                            .filter(|a| !a.eq_ignore_ascii_case(term))
                            .collect();
                        let existing = g.load();
                        for (heard, fixed) in existing.aliases {
                            if fixed.eq_ignore_ascii_case(term)
                                && !wanted.iter().any(|w| w.eq_ignore_ascii_case(&heard))
                            {
                                let _ = g.remove_alias(&heard);
                            }
                        }
                        for a in wanted {
                            let _ = g.set_alias(&a, term);
                        }
                    }
                }
                self.route("GET", path, &Value::Null)
            }
            ("DELETE", "/api/glossary") => {
                let ok = if body.get("heard").is_some() {
                    g.remove_alias(required(body, "heard")?)
                } else {
                    g.remove_term(required(body, "term")?)
                };
                if !ok {
                    return Err(RpcError(404, "Glossary entry not found".into()));
                }
                self.route("GET", path, &Value::Null)
            }
            ("GET", "/api/snippets") => Ok(json!({"ok":true,"items":s.active()})),
            ("POST", "/api/snippets") => {
                match s.upsert(required(body, "trigger")?, required(body, "text")?, now()) {
                    AddResult::Added(v) | AddResult::Updated(v) => Ok(json!(v)),
                    AddResult::Invalid(e) => Err(RpcError::bad(e)),
                }
            }
            ("DELETE", "/api/snippets") => {
                let target_id = if let Some(id) = body["id"].as_str() {
                    Some(id.to_string())
                } else if let Some(trigger) = body["trigger"].as_str() {
                    s.active()
                        .into_iter()
                        .find(|item| item.trigger.eq_ignore_ascii_case(trigger.trim()))
                        .map(|item| item.id)
                } else {
                    return Err(RpcError::bad("Missing id or trigger"));
                };
                if target_id.is_some_and(|id| s.remove(&id, now())) {
                    Ok(json!({"ok":true}))
                } else {
                    Err(RpcError(404, "Snippet not found".into()))
                }
            }
            ("GET", "/api/config") => self.configuration(),
            ("POST", "/api/config") => self.save_config(body),
            ("GET", "/api/mics") => self.platform.mics(),
            ("GET", "/api/mic-level") => self.platform.mic_level(),
            ("POST", "/api/update/check") => self.platform.update(),
            ("POST", "/api/feedback") => self.platform.feedback(body),
            _ if path.starts_with("/api/history/") => {
                let tail = &path["/api/history/".len()..];
                if let ("POST", Some(id)) = (method, tail.strip_suffix("/copy")) {
                    if !valid_id(id) {
                        return Err(RpcError::bad("Invalid recording ID"));
                    }
                    let (_, _, text) = store
                        .dictation_text(Some(id))
                        .ok_or_else(|| RpcError(404, "Text not found".into()))?;
                    self.platform.copy(&text)?;
                    Ok(json!({"ok":true}))
                } else if method == "DELETE" && valid_id(tail) {
                    delete_history(&store, tail)?;
                    Ok(json!({"ok":true}))
                } else {
                    Err(RpcError(404, "Unknown history route".into()))
                }
            }
            _ => {
                let root = path
                    .strip_prefix("/api/")
                    .unwrap_or("")
                    .split('/')
                    .next()
                    .unwrap_or("");
                let ext = match root {
                    "meetings" => &self.extensions.meetings,
                    "sync" => &self.extensions.sync,
                    "clips" => &self.extensions.clips,
                    _ => return Err(RpcError(404, "Unknown route".into())),
                };
                match ext {
                    Some(adapter) => adapter.handle(method, path, body),
                    None if method == "GET" && path == format!("/api/{root}") => {
                        Ok(if root == "sync" {
                            json!({"ok":true,"available":false,"enabled":false,"phase":"off"})
                        } else if root == "meetings" {
                            json!({"ok":true,"active":null,"items":[]})
                        } else {
                            json!({"ok":true,"items":[]})
                        })
                    }
                    None => Err(RpcError(503, format!("{root} not available"))),
                }
            }
        }
    }
    pub fn route_binary(&self, method: &str, target: &str) -> Option<Result<(String, Vec<u8>), RpcError>> {
        let (path, _) = target.split_once('?').unwrap_or((target, ""));
        let root = path
            .strip_prefix("/api/")
            .unwrap_or("")
            .split('/')
            .next()
            .unwrap_or("");
        let ext = match root {
            "meetings" => self.extensions.meetings.as_ref(),
            "sync" => self.extensions.sync.as_ref(),
            "clips" => self.extensions.clips.as_ref(),
            _ => None,
        }?;
        ext.handle_binary(method, path)
    }
}
fn required<'a>(v: &'a Value, k: &str) -> R<&'a str> {
    v[k].as_str()
        .ok_or_else(|| RpcError::bad(format!("Missing {k}")))
}
fn io_error(e: io::Error) -> RpcError {
    RpcError::failed(e.to_string())
}
fn now() -> f64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs_f64()
}
fn valid_id(id: &str) -> bool {
    id.starts_with("rec-")
        && id.len() <= 128
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}
fn file_mtime_ms(path: &Path) -> Option<u64> {
    fs::metadata(path)
        .ok()
        .and_then(|m| m.modified().ok())
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_millis() as u64)
}
fn history(store: &RecordingStore) -> Vec<Value> {
    let mut rows = BTreeMap::new();
    for p in store.pending() {
        let ts = file_mtime_ms(&store.dir().join(format!("{}.wav", p.id)))
            .or_else(|| file_mtime_ms(&store.dir().join(format!("{}.wav.part", p.id))));
        rows.insert(
            p.id.clone(),
            json!({"id":p.id,"timestamp":ts,"text":p.text,"rawText":"","seconds":p.seconds,"durationSec":p.seconds,"state":p.state,"status":"pending","partial":p.partial,"quarantined":p.quarantined}),
        );
    }
    if let Ok(entries) = fs::read_dir(store.dir()) {
        for e in entries.flatten() {
            let name = e.file_name().to_string_lossy().into_owned();
            if let Some(id) = name.strip_suffix(".txt").filter(|id| valid_id(id)) {
                if let Some((_, _, text)) = store.dictation_text(Some(id)) {
                    let ts = file_mtime_ms(&store.dir().join(format!("{id}.txt")));
                    let raw_text = fs::read_to_string(store.dir().join(format!("{id}.raw.txt")))
                        .ok()
                        .map(|s| s.trim().to_string())
                        .unwrap_or_default();
                    rows.entry(id.into()).or_insert(json!({"id":id,"timestamp":ts,"text":text,"rawText":raw_text,"state":"delivered","status":"done"}));
                }
            }
        }
    }
    rows.into_values().rev().collect()
}
fn delete_history(store: &RecordingStore, id: &str) -> R<()> {
    // Never delete pending audio (may be actively decoding). User can recover it first.
    if store.pending().iter().any(|p| p.id == id)
        || store.dir().join(format!("{id}.wav.part")).exists()
    {
        return Err(RpcError(
            409,
            "Recover pending recording before deleting".into(),
        ));
    }
    if store.dictation_text(Some(id)).is_none() {
        return Err(RpcError(404, "Recording not found".into()));
    }
    for suffix in [".done.wav", ".raw.txt", ".txt"] {
        let p = store.dir().join(format!("{id}{suffix}"));
        match fs::remove_file(p) {
            Ok(()) => {}
            Err(e) if e.kind() == io::ErrorKind::NotFound => {}
            Err(e) => return Err(io_error(e)),
        }
    }
    Ok(())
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
                    _ => return Err(RpcError::bad("Invalid percent escape")),
                }
            }
            b => b,
        });
    }
    String::from_utf8(out).map_err(|_| RpcError::bad("Invalid UTF-8"))
}

pub struct Server {
    pub url: String,
}
impl Server {
    pub fn start(app: App) -> io::Result<Self> {
        let listener = TcpListener::bind(("127.0.0.1", 0))?;
        let authority = listener.local_addr()?.to_string();
        let url = format!("http://{authority}");
        let mut random = [0u8; 32];
        getrandom::fill(&mut random).map_err(io::Error::other)?;
        let token = random
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect::<String>();
        std::thread::Builder::new()
            .name("tell-rpc".into())
            .spawn(move || {
                for stream in listener.incoming().flatten() {
                    let _ = serve(stream, &app, &authority, &token);
                }
            })?;
        Ok(Self { url })
    }
}
fn serve(mut stream: TcpStream, app: &App, authority: &str, token: &str) -> io::Result<()> {
    stream.set_read_timeout(Some(Duration::from_secs(3)))?;
    stream.set_write_timeout(Some(Duration::from_secs(3)))?;
    let result = read_request(&mut stream, authority, token);
    match result {
        Ok((method, path, _body)) if method == "GET" && (path == "/" || path == "/index.html") => {
            let raw_html = include_str!(concat!(env!("OUT_DIR"), "/tell-ui.html"));
            let html = if raw_html.contains("__TELL_TOKEN__") {
                raw_html.replacen("__TELL_TOKEN__", token, 1)
            } else {
                raw_html.replacen(
                    "<head>",
                    &format!("<head><meta name=\"tell-token\" content=\"{token}\">"),
                    1,
                )
            };
            response(
                &mut stream,
                200,
                "text/html; charset=utf-8",
                html.as_bytes(),
            )
        }
        Ok((method, path, body)) => {
            if let Some(bin) = app.route_binary(&method, &path) {
                match bin {
                    Ok((kind, bytes)) => response(&mut stream, 200, &kind, &bytes),
                    Err(e) => error(&mut stream, e),
                }
            } else {
                match app.route(&method, &path, &body) {
                    Ok(value) => response(
                        &mut stream,
                        200,
                        "application/json",
                        &serde_json::to_vec(&value)?,
                    ),
                    Err(e) => error(&mut stream, e),
                }
            }
        }
        Err(e) => error(&mut stream, e),
    }
}
fn clip_image_token_ok(method: &str, path: &str, token: &str) -> bool {
    if method != "GET" {
        return false;
    }
    let Some((p, q)) = path.split_once('?') else {
        return false;
    };
    p.starts_with("/api/clips/")
        && p.ends_with("/image")
        && q.split('&').any(|pair| pair == format!("token={token}"))
}
fn read_request(
    stream: &mut TcpStream,
    authority: &str,
    token: &str,
) -> R<(String, String, Value)> {
    let mut reader = BufReader::new(stream);
    let mut raw = Vec::new();
    while !raw.ends_with(b"\r\n\r\n") {
        if raw.len() >= MAX_HEADER {
            return Err(RpcError(431, "Header too large".into()));
        }
        let b = reader
            .fill_buf()
            .map_err(io_error)?
            .first()
            .copied()
            .ok_or_else(|| RpcError::bad("Incomplete headers"))?;
        reader.consume(1);
        raw.push(b);
    }
    let headers = std::str::from_utf8(&raw).map_err(|_| RpcError::bad("Invalid header"))?;
    let mut lines = headers.trim_end_matches("\r\n").split("\r\n");
    let mut request = lines.next().unwrap_or("").split(' ');
    let method = request.next().unwrap_or("");
    let path = request.next().unwrap_or("");
    if request.next() != Some("HTTP/1.1")
        || request.next().is_some()
        || !path.starts_with('/')
        || !matches!(method, "GET" | "POST" | "DELETE")
    {
        return Err(RpcError::bad("Invalid request"));
    }
    let mut h = BTreeMap::new();
    for line in lines {
        let (k, v) = line
            .split_once(':')
            .ok_or_else(|| RpcError::bad("Invalid header"))?;
        if h.insert(k.to_ascii_lowercase(), v.trim()).is_some() {
            return Err(RpcError::bad("Duplicate header"));
        }
    }
    if h.get("host").copied() != Some(authority)
        || h.get("origin")
            .is_some_and(|v| *v != format!("http://{authority}"))
        || h.get("sec-fetch-site").is_some_and(|v| *v == "cross-site")
    {
        return Err(RpcError(403, "Origin denied".into()));
    }
    if path.starts_with("/api/")
        && h.get("x-tell-token").copied() != Some(token)
        && !clip_image_token_ok(method, path, token)
    {
        return Err(RpcError(401, "Session token required".into()));
    }
    if h.contains_key("transfer-encoding") {
        return Err(RpcError::bad("Transfer encoding unsupported"));
    }
    let len = h
        .get("content-length")
        .map(|v| v.parse::<usize>())
        .transpose()
        .map_err(|_| RpcError::bad("Invalid length"))?
        .unwrap_or(0);
    if len > MAX_BODY {
        return Err(RpcError(413, "Body too large".into()));
    }
    let mut bytes = vec![0; len];
    reader.read_exact(&mut bytes).map_err(io_error)?;
    let body = if len == 0 {
        Value::Null
    } else {
        serde_json::from_slice(&bytes).map_err(|_| RpcError::bad("Invalid JSON"))?
    };
    Ok((method.into(), path.into(), body))
}
fn error(s: &mut TcpStream, e: RpcError) -> io::Result<()> {
    response(
        s,
        e.0,
        "application/json",
        &serde_json::to_vec(&json!({"error":e.1}))?,
    )
}
fn response(s: &mut TcpStream, code: u16, kind: &str, body: &[u8]) -> io::Result<()> {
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
    write!(s,"HTTP/1.1 {code} {reason}\r\nContent-Type: {kind}\r\nContent-Length: {}\r\nConnection: close\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nCross-Origin-Resource-Policy: same-origin\r\nReferrer-Policy: no-referrer\r\nContent-Security-Policy: default-src 'self'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'\r\n\r\n",body.len())?;
    s.write_all(body)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::{
        atomic::{AtomicBool, Ordering},
        Mutex,
    };
    #[derive(Default)]
    struct Fake {
        clipboard: Mutex<String>,
        autostart: AtomicBool,
    }
    impl Platform for Fake {
        fn copy(&self, text: &str) -> R<()> {
            *self.clipboard.lock().unwrap() = text.into();
            Ok(())
        }
        fn autostart(&self) -> R<bool> {
            Ok(self.autostart.load(Ordering::SeqCst))
        }
        fn set_autostart(&self, b: bool) -> R<()> {
            self.autostart.store(b, Ordering::SeqCst);
            Ok(())
        }
        fn recover(&self) -> R<()> {
            Ok(())
        }
    }
    #[test]
    fn crud_and_validation() {
        let tmp = tempfile::tempdir().unwrap();
        let platform = Arc::new(Fake::default());
        let app = App::new(tmp.path(), platform.clone(), Extensions::default());
        let route = |method, path, body| app.route(method, path, &body).unwrap();
        let store = Paths::new(tmp.path()).recordings();
        fs::create_dir_all(&store).unwrap();
        fs::write(store.join("rec-1.txt"), "Test recording").unwrap();
        assert_eq!(
            route("GET", "/api/history?q=test", Value::Null)["items"][0]["id"],
            "rec-1"
        );
        assert_eq!(
            route("GET", "/api/history?q=absent", Value::Null)["items"],
            json!([])
        );
        route("POST", "/api/history/rec-1/copy", Value::Null);
        assert_eq!(*platform.clipboard.lock().unwrap(), "Test recording");
        route("DELETE", "/api/history/rec-1", Value::Null);
        assert_eq!(route("GET", "/api/history", Value::Null)["items"], json!([]));
        route("POST", "/api/history/recover", Value::Null);
        route("POST", "/api/glossary", json!({"term":"Acme","aliases":["akme"]}));
        assert_eq!(
            route("GET", "/api/glossary", Value::Null)["terms"],
            json!([{"term":"Acme","aliases":["akme"]}])
        );
        // Editing aliases removes dropped aliases cleanly without 400
        route("POST", "/api/glossary", json!({"term":"Acme","aliases":[]}));
        assert_eq!(
            route("GET", "/api/glossary", Value::Null)["terms"],
            json!([{"term":"Acme","aliases":[]}])
        );
        route("DELETE", "/api/glossary", json!({"term":"Acme"}));
        assert_eq!(
            route("GET", "/api/glossary", Value::Null)["terms"],
            json!([])
        );
        let snippet = route(
            "POST",
            "/api/snippets",
            json!({"trigger":"hello","text":"hello there"}),
        );
        assert_eq!(
            route("GET", "/api/snippets", Value::Null)["items"][0]["text"],
            "hello there"
        );
        route("DELETE", "/api/snippets", json!({"trigger":"hello"}));
        assert_eq!(route("GET", "/api/snippets", Value::Null)["items"], json!([]));
        let _ = snippet;
        route(
            "POST",
            "/api/config",
            json!({"hotkey":"f9","mic":null,"avoidBluetooth":false,"preRollMs":450,"onboardingDone":true,"autostart":true,"style":"auto"}),
        );
        let c = route("GET", "/api/config", Value::Null);
        assert_eq!(c["hotkey"], "f9");
        assert_eq!(c["mic"], "");
        assert_eq!(c["avoidBluetooth"], false);
        assert_eq!(c["preRollMs"], 450);
        assert_eq!(c["onboardingDone"], true);
        assert_eq!(c["autostart"], true);
        assert_eq!(c["style"], "auto");
        let st = route("GET", "/api/status", Value::Null);
        assert_eq!(st["ok"], true);
        assert_eq!(st["onboardingDone"], true);
        assert_eq!(st["hotkey"], "f9");
        assert_eq!(st["autostart"], true);
        assert!(app
            .route(
                "POST",
                "/api/config",
                &json!({"preRollMs":-1,"onboardingDone":false})
            )
            .is_err());
        assert!(app.onboarding_done());
    }
    fn request(server: &Server, path: &str, extra: &str) -> String {
        let authority = server.url.strip_prefix("http://").unwrap();
        let mut stream = TcpStream::connect(authority).unwrap();
        write!(
            stream,
            "GET {path} HTTP/1.1\r\nHost: {authority}\r\n{extra}\r\n"
        )
        .unwrap();
        let mut out = String::new();
        stream.read_to_string(&mut out).unwrap();
        out
    }
    #[test]
    fn http_auth_origin_and_ephemeral_token() {
        let tmp = tempfile::tempdir().unwrap();
        let server = Server::start(App::new(
            tmp.path(),
            Arc::new(Fake::default()),
            Extensions::default(),
        ))
        .unwrap();
        let root = request(&server, "/", "");
        assert!(root.starts_with("HTTP/1.1 200"));
        let token = root
            .split("name=\"tell-token\" content=\"")
            .nth(1)
            .unwrap()
            .split('"')
            .next()
            .unwrap();
        assert_eq!(token.len(), 64);
        assert!(token.bytes().all(|b| b.is_ascii_hexdigit()));
        assert!(request(&server, "/api/status", "").starts_with("HTTP/1.1 401"));
        assert!(
            request(&server, "/api/status", "X-Tell-Token: wrong\r\n").starts_with("HTTP/1.1 401")
        );
        assert!(request(
            &server,
            "/api/status",
            &format!("X-Tell-Token: {token}\r\n")
        )
        .starts_with("HTTP/1.1 200"));
        assert!(
            request(&server, "/", &format!("Origin: https://example.com\r\n"))
                .starts_with("HTTP/1.1 403")
        );
    }
}
