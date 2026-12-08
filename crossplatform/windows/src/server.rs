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
    /// Optional large file streamed from disk with HTTP `Range` support (e.g. `GET /api/clips/{id}/video`).
    fn handle_media(&self, _method: &str, _path: &str) -> Option<Result<(String, PathBuf), RpcError>> {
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
    /// Pille kurz als Vorschau zeigen (Einstellungen: Anker und Stil ausprobieren, ziehen zum Andocken)
    fn hud_preview(&self) -> RpcResult {
        Err(RpcError(503, "HUD unavailable".into()))
    }
}

pub struct App {
    home: PathBuf,
    paths: Paths,
    platform: Arc<dyn Platform>,
    extensions: Extensions,
    mcp_command: String,
}
/// Erscheinungsbild der App (`windows-shell.json`)
const THEMES: [&str; 3] = ["system", "dark", "light"];

/// Befehl, den ein MCP-Client startet: `"<pfad>\tell.exe" mcp` (Pfad in Anführungszeichen, wenn er Leerzeichen enthält)
pub fn mcp_command_for(exe: &Path) -> String {
    let exe = exe.display().to_string();
    if exe.chars().any(char::is_whitespace) {
        format!("\"{exe}\" mcp")
    } else {
        format!("{exe} mcp")
    }
}
const CONFIG_KEYS: [(&str, &str); 6] = [
    ("hotkey", "trigger.primary"),
    ("mic", "mic"),
    ("avoidBluetooth", "avoid-bluetooth-mic"),
    ("preRollMs", "pre-roll"),
    ("hudAnchor", "hud-anchor"),
    ("pillStyle", "pill-style"),
];
const MAX_BODY: usize = 128 * 1024;
const MAX_HEADER: usize = 16 * 1024;

impl App {
    pub fn new(home: &Path, platform: Arc<dyn Platform>, extensions: Extensions) -> Self {
        let exe = std::env::current_exe().unwrap_or_else(|_| PathBuf::from("tell.exe"));
        Self {
            home: home.to_path_buf(),
            paths: Paths::new(home),
            platform,
            extensions,
            mcp_command: mcp_command_for(&exe),
        }
    }
    fn mcp_access_json(&self) -> Value {
        let a = crate::mcp::McpAccess::load(&self.home);
        json!({
            "ok": true,
            "dictationsShared": a.dictations,
            "sharedMeetings": a.shared_meetings,
            "mcpCommand": self.mcp_command,
        })
    }
    /// `POST /api/mcp/access`: alles prüfen, dann schreiben. Lokale Meetings (POINT/Kunde) bleiben lokal (403).
    fn save_mcp_access(&self, body: &Value) -> RpcResult {
        use crate::mcp::McpAccess;
        let obj = body
            .as_object()
            .ok_or_else(|| RpcError::bad("Expected object"))?;
        let mut dictations = None;
        let mut share = None;
        let mut revoke = None;
        let mut meeting_id = None;
        let mut shared_flag = None;
        for (k, v) in obj {
            match (k.as_str(), v) {
                ("ok", _) => {}
                ("dictationsShared", Value::Bool(b)) => dictations = Some(*b),
                ("shareMeetingId", Value::String(id)) if !id.is_empty() && id.len() <= 128 => share = Some(id.clone()),
                ("revokeMeetingId", Value::String(id)) if !id.is_empty() && id.len() <= 128 => revoke = Some(id.clone()),
                ("meetingId", Value::String(id)) if !id.is_empty() && id.len() <= 128 => meeting_id = Some(id.clone()),
                ("shared", Value::Bool(b)) => shared_flag = Some(*b),
                _ => return Err(RpcError::bad(format!("Unknown or invalid field: {k}"))),
            }
        }
        if let (Some(id), Some(on)) = (meeting_id, shared_flag) {
            if on { share = Some(id); } else { revoke = Some(id); }
        }
        let meeting = share
            .as_deref()
            .map(|id| {
                crate::meetings::MeetingStore::new(&self.home)
                    .get_optional(id)
                    .map_err(|e| RpcError::bad(e.to_string()))?
                    .ok_or_else(|| RpcError(404, "Meeting nicht gefunden.".into()))
            })
            .transpose()?;
        if meeting
            .as_ref()
            .is_some_and(|m| m.privacy != crate::meetings::MeetingPrivacy::Standard)
        {
            return Err(RpcError(403, "Lokale Meetings bleiben lokal und lassen sich nicht für Agents freigeben.".into()));
        }
        let fail = |e: io::Error| {
            if e.kind() == io::ErrorKind::PermissionDenied {
                RpcError(403, e.to_string())
            } else {
                io_error(e)
            }
        };
        if let Some(on) = dictations {
            McpAccess::set_dictations(&self.home, on).map_err(fail)?;
        }
        if let Some(m) = &meeting {
            McpAccess::share_meeting(&self.home, m).map_err(fail)?;
        }
        if let Some(id) = &revoke {
            McpAccess::revoke_meeting(&self.home, id).map_err(fail)?;
        }
        Ok(self.mcp_access_json())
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
        let shell = self.shell();
        let theme = shell["theme"]
            .as_str()
            .filter(|t| THEMES.contains(t))
            .unwrap_or("system");
        let mut out = json!({"onboardingDone":self.onboarding_done(),"style":shell["style"].as_str().unwrap_or("auto"),"theme":theme,"autostart":self.platform.autostart()?});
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
                    (
                        config::ValueType::String
                        | config::ValueType::Chord
                        | config::ValueType::Enum { .. },
                        Value::String(s),
                    ) => s.clone(),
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
                    "theme" if v.as_str().is_some_and(|t| THEMES.contains(&t)) => shell[k] = v.clone(),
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
                let items: Vec<_> = history(&store, &self.home)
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
            ("GET", "/api/search") => {
                let q = query
                    .split('&')
                    .find_map(|pair| pair.strip_prefix("q="))
                    .map(decode)
                    .transpose()?
                    .unwrap_or_default();
                if q.len() > 1024 {
                    return Err(RpcError::bad("Query too long"));
                }
                let mut out = crate::search::search_all(&self.home, &q).to_json();
                out["ok"] = json!(true);
                Ok(out)
            }
            ("GET", "/api/mcp/access") => Ok(self.mcp_access_json()),
            ("POST", "/api/mcp/access") => self.save_mcp_access(body),
            ("GET", "/api/config") => self.configuration(),
            ("POST", "/api/config") => self.save_config(body),
            ("GET", "/api/mics") => self.platform.mics(),
            ("GET", "/api/mic-level") => self.platform.mic_level(),
            ("POST", "/api/update/check") => self.platform.update(),
            ("POST", "/api/feedback") => self.platform.feedback(body),
            ("POST", "/api/hud/preview") => self.platform.hud_preview(),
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
        if let Some(key) = path.strip_prefix("/api/icons/") {
            // Echte App-Icons aus `<home>/cache/icons/` (Schlüssel = bereinigter EXE-Name, nie ein Pfad)
            return Some(if method != "GET" {
                Err(RpcError(404, "Unknown route".into()))
            } else {
                crate::app_icons::AppIconCache::new(&self.home)
                    .get(key)
                    .map(|png| ("image/png".to_string(), png))
                    .ok_or_else(|| RpcError(404, "Icon not found".into()))
            });
        }
        let (ext, path) = self.extension_for(target)?;
        ext.handle_binary(method, path)
    }
    pub fn route_media(&self, method: &str, target: &str) -> Option<Result<(String, PathBuf), RpcError>> {
        let (ext, path) = self.extension_for(target)?;
        ext.handle_media(method, path)
    }
    fn extension_for<'a>(&self, target: &'a str) -> Option<(&Arc<dyn Extension>, &'a str)> {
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
        Some((ext, path))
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
/// Ziel-App eines Diktats aus `<id>.meta.json` (`{"app": "Slack", "exe": "C:\\…\\slack.exe"}`): Anzeigename und
/// Icon-Schlüssel, Letzterer nur, wenn das Icon schon im Cache liegt.
fn app_meta(store: &RecordingStore, icons: &crate::app_icons::AppIconCache, id: &str) -> (Option<String>, Option<String>) {
    let meta: Value = fs::read(store.dir().join(format!("{id}.meta.json")))
        .ok()
        .and_then(|b| serde_json::from_slice(&b).ok())
        .unwrap_or_default();
    let field = |k: &str| {
        meta[k]
            .as_str()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string)
    };
    let icon_key = field("exe")
        .and_then(|exe| crate::app_icons::sanitize_key(&exe))
        .filter(|key| icons.path_for(key).is_some_and(|p| p.is_file()));
    (field("app"), icon_key)
}
fn history(store: &RecordingStore, home: &Path) -> Vec<Value> {
    let icons = crate::app_icons::AppIconCache::new(home);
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
    for (id, row) in rows.iter_mut() {
        let (app, icon_key) = app_meta(store, &icons, id);
        if let Some(app) = app {
            row["app"] = json!(app);
        }
        if let Some(key) = icon_key {
            row["iconKey"] = json!(key);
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
    for suffix in [".done.wav", ".raw.txt", ".meta.json", ".txt"] {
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
        Ok((method, path, _body, _)) if method == "GET" && (path == "/" || path == "/index.html") => {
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
        Ok((method, path, body, range)) => {
            if let Some(media) = app.route_media(&method, &path) {
                match media {
                    Ok((kind, file)) => serve_file(&mut stream, &kind, &file, range.as_deref()),
                    Err(e) => error(&mut stream, e),
                }
            } else if let Some(bin) = app.route_binary(&method, &path) {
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
/// `<img>` und `<video>` können keinen Header setzen: Bilder, Videos und App-Icons nehmen `?token=` an (nur GET).
fn clip_image_token_ok(method: &str, path: &str, token: &str) -> bool {
    if method != "GET" {
        return false;
    }
    let Some((p, q)) = path.split_once('?') else {
        return false;
    };
    let media = (p.starts_with("/api/clips/") && (p.ends_with("/image") || p.ends_with("/video")))
        || p.strip_prefix("/api/icons/").is_some_and(|k| !k.is_empty() && !k.contains('/'));
    media && q.split('&').any(|pair| pair == format!("token={token}"))
}
fn read_request(
    stream: &mut TcpStream,
    authority: &str,
    token: &str,
) -> R<(String, String, Value, Option<String>)> {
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
        || !matches!(method, "GET" | "POST" | "PUT" | "PATCH" | "DELETE")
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
    let range = h.get("range").map(|v| v.to_string());
    Ok((method.into(), path.into(), body, range))
}

/// Largest slice sent per `Range` response. The RPC server is serial: a capped slice keeps other requests responsive
/// while `<video>` scrubs; browsers request the next slice on their own.
const MAX_RANGE_SLICE: u64 = 4 * 1024 * 1024;

/// Single byte range, same semantics as `parseRange` in `clip-worker`. `None` = ignore header (serve 200).
pub fn parse_range(header: Option<&str>, size: u64) -> Option<Result<(u64, u64), ()>> {
    let spec = header?.trim().strip_prefix("bytes=")?;
    let (start, end) = spec.split_once('-')?;
    if spec.contains(',') || (start.is_empty() && end.is_empty()) {
        return None;
    }
    let num = |s: &str| s.parse::<u64>().ok();
    if start.is_empty() {
        let suffix = num(end)?;
        if suffix == 0 || size == 0 {
            return Some(Err(()));
        }
        let len = suffix.min(size);
        return Some(Ok((size - len, len)));
    }
    let start = num(start)?;
    if start >= size {
        return Some(Err(()));
    }
    let last = if end.is_empty() { size - 1 } else { num(end)?.min(size - 1) };
    if last < start {
        return None;
    }
    Some(Ok((start, last - start + 1)))
}

fn serve_file(s: &mut TcpStream, kind: &str, path: &Path, range: Option<&str>) -> io::Result<()> {
    use std::io::{Seek, SeekFrom};
    let mut file = match fs::File::open(path) {
        Ok(f) => f,
        Err(_) => return error(s, RpcError(404, "Datei nicht gefunden.".into())),
    };
    let size = file.metadata()?.len();
    let (code, offset, len) = match parse_range(range, size) {
        None => (200, 0, size),
        Some(Ok((offset, len))) => (206, offset, len.min(MAX_RANGE_SLICE)),
        Some(Err(())) => {
            write!(s, "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */{size}\r\nContent-Length: 0\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n")?;
            return Ok(());
        }
    };
    let reason = if code == 206 { "Partial Content" } else { "OK" };
    let content_range = if code == 206 {
        format!("Content-Range: bytes {offset}-{}/{size}\r\n", offset + len - 1)
    } else {
        String::new()
    };
    write!(s, "HTTP/1.1 {code} {reason}\r\nContent-Type: {kind}\r\nContent-Length: {len}\r\n{content_range}Accept-Ranges: bytes\r\nConnection: close\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nCross-Origin-Resource-Policy: same-origin\r\nReferrer-Policy: no-referrer\r\n\r\n")?;
    file.seek(SeekFrom::Start(offset))?;
    io::copy(&mut file.take(len), s)?;
    Ok(())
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
    fn hud_anchor_pill_style_mouse_hotkey_and_preview() {
        let tmp = tempfile::tempdir().unwrap();
        let app = App::new(tmp.path(), Arc::new(Fake::default()), Extensions::default());
        let c = app.route("GET", "/api/config", &Value::Null).unwrap();
        assert_eq!(c["hudAnchor"], "topCenter");
        assert_eq!(c["pillStyle"], "compact");
        let c = app
            .route("POST", "/api/config", &json!({"hudAnchor":"bottom-right","pillStyle":"sculpted","hotkey":"ctrl+XButton1"}))
            .unwrap();
        assert_eq!(c["hudAnchor"], "bottomRight");
        assert_eq!(c["pillStyle"], "sculpted");
        assert_eq!(c["hotkey"], "ctrl+mouse4");
        assert!(app.route("POST", "/api/config", &json!({"hudAnchor":"mitte"})).is_err());
        assert!(app.route("POST", "/api/config", &json!({"pillStyle":"rund"})).is_err());
        assert!(app.route("POST", "/api/config", &json!({"pillStyle":3})).is_err());
        // ohne Windows-Pille: sauberer 503, kein Absturz
        assert_eq!(app.route("POST", "/api/hud/preview", &Value::Null).unwrap_err().0, 503);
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
