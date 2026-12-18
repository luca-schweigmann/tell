//! Loopback-only app RPC. The UI and RPC share one exact origin. No CORS wildcard,
//! no disk-served paths, and no unauthenticated mutation.
use serde_json::{json, Value};
use std::{
    collections::BTreeMap,
    fs,
    io::{self, BufRead, BufReader, Read, Write},
    net::{TcpListener, TcpStream},
    path::{Path, PathBuf},
    sync::{Arc, Condvar, Mutex},
    time::{Duration, SystemTime, UNIX_EPOCH},
};
use tell_core::{
    config::{self, Config},
    fingerprint::{DirStamp, FileStamp},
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
        Err(RpcError(503, "Zwischenablage nicht verfügbar.".into()))
    }
    fn recover(&self) -> R<()> {
        Err(RpcError(503, "Wiederherstellung nicht verfügbar.".into()))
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
        Err(RpcError(503, "Autostart nicht verfügbar.".into()))
    }
    /// Zustand der Update-Suche; `None` = diese Plattform kann keine Updates suchen
    fn update_job(&self) -> Option<crate::updater::UpdateJob> {
        None
    }
    /// Die eigentliche Suche samt Download. Läuft nie im RPC-Thread, sondern in dem des `UpdateJob`.
    fn update_run(&self, _: &crate::updater::Reporter) -> Result<crate::updater::Checked, String> {
        Err("Updates nicht verfügbar.".into())
    }
    fn feedback(&self, _: &Value) -> RpcResult {
        Err(RpcError(503, "Feedback nicht verfügbar.".into()))
    }
    /// Feste Adresse im Standardbrowser öffnen; das App-Fenster selbst lädt nie fremde Seiten
    fn open_url(&self, _: &str) -> R<()> {
        Err(RpcError(503, "Browser nicht verfügbar.".into()))
    }
    /// Das Erscheinungsbild (`theme`) wurde gespeichert: Titelleiste und Fensterhintergrund sollen sofort passen
    fn theme_changed(&self) {}
    /// Pille kurz als Vorschau zeigen (Einstellungen: Anker und Stil ausprobieren, ziehen zum Andocken)
    fn hud_preview(&self) -> RpcResult {
        Err(RpcError(503, "Aufnahme-Anzeige nicht verfügbar.".into()))
    }
}

pub struct App {
    home: PathBuf,
    paths: Paths,
    platform: Arc<dyn Platform>,
    extensions: Extensions,
    mcp_command: String,
    /// Gecachter Verlauf, offene Aufnahmen und Statusfelder; invalidiert über Datei-Fingerprints (und explizit nach Schreiben)
    ui_cache: Mutex<UiCache>,
}

#[derive(Default)]
struct UiCache {
    history: Option<CachedHistory>,
    pending: Option<CachedPending>,
    config: Option<CachedConfig>,
}

struct CachedHistory {
    fingerprint: HistoryFingerprint,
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

#[derive(Debug, Clone, PartialEq, Eq)]
struct HistoryFingerprint {
    recordings: DirStamp,
    icons: DirStamp,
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
/// Datenschutzerklärung, verlinkt in Einstellungen, Datenschutz (verlangt der Microsoft Store)
pub const PRIVACY_URL: &str = "https://usetell.app/datenschutz";
/// Windows-Mikrofon-Datenschutzeinstellungen (nur über festen Endpunkt, nie beliebige URLs)
pub const MIC_SETTINGS_URL: &str = "ms-settings:privacy-microphone";
/// Erscheinungsbild der App (`windows-shell.json`)
const THEMES: [&str; 3] = ["system", "dark", "light"];

/// Läuft die EXE aus einem Microsoft-Store-Paketordner (`Program Files\WindowsApps\…`), den fremde Prozesse nicht direkt
/// starten dürfen? Dann ist das AppExecutionAlias `tell.exe` der einzige von außen aufrufbare Befehl.
pub fn is_store_exe_path(exe: &Path) -> bool {
    let lower = exe.to_string_lossy().to_ascii_lowercase();
    lower.contains("\\windowsapps\\") || lower.contains("/windowsapps/")
}

/// Befehl, den ein MCP-Client startet: `"<pfad>\tell.exe" mcp` (Pfad in Anführungszeichen, wenn er Leerzeichen enthält),
/// bei Microsoft-Store-Paketen der paketweite Ausführungsalias `tell.exe mcp`.
pub fn mcp_command_for(exe: &Path) -> String {
    if is_store_exe_path(exe) {
        return "tell.exe mcp".into();
    }
    let exe = exe.display().to_string();
    if exe.chars().any(char::is_whitespace) {
        format!("\"{exe}\" mcp")
    } else {
        format!("{exe} mcp")
    }
}
const CONFIG_KEYS: [(&str, &str); 7] = [
    ("hotkey", "trigger.primary"),
    ("mic", "mic"),
    ("avoidBluetooth", "avoid-bluetooth-mic"),
    ("preRollMs", "pre-roll"),
    ("hudAnchor", "hud-anchor"),
    ("pillStyle", "pill-style"),
    ("autoLearn", "auto-learn"),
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
            ui_cache: Mutex::new(UiCache::default()),
        }
    }
    fn cached_history(&self, store: &RecordingStore) -> Arc<Vec<Value>> {
        let icons = crate::app_icons::AppIconCache::new(&self.home);
        let fingerprint = HistoryFingerprint {
            recordings: recordings_fingerprint(store),
            icons: DirStamp::of(icons.dir(), |name| name.ends_with(".png")),
        };
        {
            let guard = self.ui_cache.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(hit) = guard.history.as_ref().filter(|h| h.fingerprint == fingerprint) {
                return Arc::clone(&hit.rows);
            }
        }
        let rows = Arc::new(load_history(store, &self.home));
        let mut guard = self.ui_cache.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(hit) = guard.history.as_ref().filter(|h| h.fingerprint == fingerprint) {
            return Arc::clone(&hit.rows);
        }
        guard.history = Some(CachedHistory { fingerprint, rows: Arc::clone(&rows) });
        rows
    }
    fn cached_pending_count(&self, store: &RecordingStore) -> usize {
        let fingerprint = recordings_fingerprint(store);
        {
            let guard = self.ui_cache.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(count) = guard.pending.as_ref().filter(|p| p.fingerprint == fingerprint).map(|p| p.count) {
                return count;
            }
        }
        let count = store.pending().len();
        let mut guard = self.ui_cache.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(hit) = guard.pending.as_ref().filter(|p| p.fingerprint == fingerprint) {
            return hit.count;
        }
        guard.pending = Some(CachedPending { fingerprint, count });
        count
    }
    fn cached_config_fields(&self) -> (String, String) {
        let stamp = FileStamp::of(&self.paths.config());
        {
            let guard = self.ui_cache.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(hit) = guard.config.as_ref().filter(|c| c.stamp == stamp) {
                return (hit.hotkey.clone(), hit.mic.clone());
            }
        }
        let c = Config::load(&self.paths.config());
        let fields = (c.string("trigger.primary"), c.string("mic"));
        let mut guard = self.ui_cache.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(hit) = guard.config.as_ref().filter(|c| c.stamp == stamp) {
            return (hit.hotkey.clone(), hit.mic.clone());
        }
        guard.config = Some(CachedConfig { stamp, hotkey: fields.0.clone(), mic: fields.1.clone() });
        fields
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
            .ok_or_else(|| RpcError::bad("Objekt erwartet."))?;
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
                _ => return Err(RpcError::bad(format!("Unbekanntes oder ungültiges Feld: {k}"))),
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
        crate::theme::shell_path(&self.home)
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
        let style = crate::session::active_style(&self.home).as_str();
        let meeting_privacy = shell["meetingPrivacy"]
            .as_str()
            .filter(|p| matches!(*p, "standard" | "local"))
            .unwrap_or("standard");
        let mut out = json!({"onboardingDone":self.onboarding_done(),"style":style,"theme":theme,"meetingPrivacy":meeting_privacy,"autostart":self.platform.autostart()?});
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
            .ok_or_else(|| RpcError::bad("Objekt erwartet."))?;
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
                    _ => return Err(RpcError::bad(format!("Falscher Typ: {k}"))),
                };
                config::parse_value(&def, &raw).map_err(|e| RpcError::bad(e.to_string()))?;
                if k == "hotkey" {
                    let chord = tell_core::platform::Chord::parse(&raw)
                        .map_err(|e| RpcError::bad(e.to_string()))?;
                    if tell_core::platform::windows::chord_vks(&chord).is_none() {
                        return Err(RpcError::bad("Diese Tastenkombination wird unter Windows nicht unterstützt."));
                    }
                }
                updates.push((*internal, raw));
            } else {
                match k.as_str() {
                    "style" if v.as_str().is_some_and(|s| matches!(s, "auto" | "light" | "raw")) => {
                        let s = v.as_str().unwrap().to_string();
                        shell[k] = v.clone();
                        updates.push(("style", s));
                    }
                    "onboardingDone" if v.is_boolean() => shell[k] = v.clone(),
                    "theme" if v.as_str().is_some_and(|t| THEMES.contains(&t)) => shell[k] = v.clone(),
                    "meetingPrivacy" if v.as_str().is_some_and(|p| matches!(p, "standard" | "local")) => shell[k] = v.clone(),
                    "autostart" if v.is_boolean() => autostart = v.as_bool(),
                    _ => return Err(RpcError::bad(format!("Unbekannte oder ungültige Einstellung: {k}"))),
                }
            }
        }
        let theme_changed = obj.contains_key("theme");
        if let Some(on) = autostart {
            self.platform.set_autostart(on)?;
        }
        let mut c = Config::load(&self.paths.config());
        for (k, v) in updates {
            c.set(k, &v).map_err(|e| RpcError::failed(e.to_string()))?;
        }
        tell_core::fsutil::write_atomic(&self.shell_path(), &serde_json::to_vec(&shell).unwrap())
            .map_err(io_error)?;
        if theme_changed {
            self.platform.theme_changed();
        }
        self.ui_cache.lock().unwrap_or_else(|e| e.into_inner()).invalidate_config();
        self.configuration()
    }
    pub fn route(&self, method: &str, target: &str, body: &Value) -> RpcResult {
        let (path, query) = target.split_once('?').unwrap_or((target, ""));
        let store = RecordingStore::new(self.paths.recordings());
        let g = GlossaryStore::new(self.paths.glossary());
        let s = SnippetStore::at_home(&self.paths.config().parent().unwrap());
        match (method, path) {
            ("GET", "/api/status") => {
                let (hotkey, mic) = self.cached_config_fields();
                let mut status = self.platform.status();
                status["ok"] = json!(true);
                status["version"] = json!(env!("CARGO_PKG_VERSION"));
                status["platform"] = json!("windows");
                status["capabilities"] = json!({
                    "platform": "windows",
                    "meetings": true,
                    "clips": true,
                    "sync": true,
                    "mics": true,
                    "autostart": true,
                    "updates": true,
                    "feedback": true,
                    "pill": true,
                });
                status["pending"] = json!(self.cached_pending_count(&store));
                status["onboardingDone"] = json!(self.onboarding_done());
                status["hotkey"] = json!(hotkey);
                status["mic"] = json!(mic);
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
                // Nach der ersten Suche zeigt `update` den echten Stand (suche, lädt, bereit, Fehler) statt des Grundzustands
                if let Some(job) = self.platform.update_job().filter(|j| j.state() != crate::updater::State::Idle) {
                    status["update"] = job.snapshot();
                }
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
                let rows = self.cached_history(&store);
                let items: Vec<_> = rows
                    .iter()
                    .filter(|v| {
                        q.is_empty()
                            || v["text"].as_str().unwrap_or("").to_lowercase().contains(&q)
                            || v["rawText"].as_str().unwrap_or("").to_lowercase().contains(&q)
                    })
                    .cloned()
                    .collect();
                Ok(json!({"ok":true,"items":items}))
            }
            ("POST", "/api/history/recover") => {
                let pending = self.cached_pending_count(&store);
                self.platform.recover()?;
                self.ui_cache.lock().unwrap_or_else(|e| e.into_inner()).invalidate_history();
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
                        return Err(RpcError::bad("Eintrag unverändert oder ungültig."));
                    }
                } else {
                    let term = required(body, "term")?.trim();
                    let aliases = body
                        .get("aliases")
                        .map(|v| v.as_array().ok_or_else(|| RpcError::bad("Ungültige Aliase.")))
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
                        return Err(RpcError::bad("Ungültiger Begriff oder Alias."));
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
                    return Err(RpcError(404, "Eintrag nicht gefunden.".into()));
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
                    return Err(RpcError::bad("id oder trigger fehlt."));
                };
                if target_id.is_some_and(|id| s.remove(&id, now())) {
                    Ok(json!({"ok":true}))
                } else {
                    Err(RpcError(404, "Snippet nicht gefunden.".into()))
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
                    return Err(RpcError::bad("Suchanfrage zu lang."));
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
            // Stößt die Suche an und antwortet sofort; den Verlauf liefert `GET /api/update/status`. Höchstens ein Lauf zur Zeit.
            ("POST", "/api/update/check") => {
                let job = self.platform.update_job().ok_or_else(|| RpcError(503, "Updates nicht verfügbar.".into()))?;
                let platform = self.platform.clone();
                let started = job.start(move |reporter| platform.update_run(reporter));
                let mut out = if started { json!({"state": "checking"}) } else { job.snapshot() };
                out["ok"] = json!(true);
                out["started"] = json!(started);
                Ok(out)
            }
            ("GET", "/api/update/status") => {
                let job = self.platform.update_job().ok_or_else(|| RpcError(503, "Updates nicht verfügbar.".into()))?;
                let mut out = job.snapshot();
                out["ok"] = json!(true);
                Ok(out)
            }
            ("POST", "/api/feedback") => self.platform.feedback(body),
            ("POST", "/api/hud/preview") => self.platform.hud_preview(),
            ("POST", "/api/privacy/open") => {
                self.platform.open_url(PRIVACY_URL)?;
                Ok(json!({"ok":true}))
            }
            ("POST", "/api/system/open-mic-settings") => {
                self.platform.open_url(MIC_SETTINGS_URL)?;
                Ok(json!({"ok":true}))
            }
            _ if path.starts_with("/api/history/") => {
                let tail = &path["/api/history/".len()..];
                if let ("POST", Some(id)) = (method, tail.strip_suffix("/copy")) {
                    if !valid_id(id) {
                        return Err(RpcError::bad("Ungültige Aufnahme-ID."));
                    }
                    let (_, _, text) = store
                        .dictation_text(Some(id))
                        .ok_or_else(|| RpcError(404, "Text nicht gefunden.".into()))?;
                    self.platform.copy(&text)?;
                    Ok(json!({"ok":true}))
                } else if let ("POST", Some(id)) = (method, tail.strip_suffix("/text")) {
                    if !valid_id(id) {
                        return Err(RpcError::bad("Ungültige Aufnahme-ID."));
                    }
                    let text = updated_history_text(&store, id, body)?;
                    self.ui_cache.lock().unwrap_or_else(|e| e.into_inner()).invalidate_history();
                    Ok(json!({"ok":true,"id":id,"text":text}))
                } else if method == "DELETE" && valid_id(tail) {
                    delete_history(&store, tail)?;
                    self.ui_cache.lock().unwrap_or_else(|e| e.into_inner()).invalidate_history();
                    Ok(json!({"ok":true}))
                } else {
                    Err(RpcError(404, "Unbekannte Verlaufsroute.".into()))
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
                    _ => return Err(RpcError(404, "Unbekannte Route.".into())),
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
                    None => Err(RpcError(503, format!("Bereich „{root}“ ist nicht verfügbar."))),
                }
            }
        }
    }
    pub fn route_binary(&self, method: &str, target: &str) -> Option<Result<(String, Vec<u8>), RpcError>> {
        let (path, _) = target.split_once('?').unwrap_or((target, ""));
        if let Some(key) = path.strip_prefix("/api/icons/") {
            // Echte App-Icons aus `<home>/cache/icons/` (Schlüssel = bereinigter EXE-Name, nie ein Pfad)
            return Some(if method != "GET" {
                Err(RpcError(404, "Unbekannte Route.".into()))
            } else {
                crate::app_icons::AppIconCache::new(&self.home)
                    .get(key)
                    .map(|png| ("image/png".to_string(), png))
                    .ok_or_else(|| RpcError(404, "Icon nicht gefunden.".into()))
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
        .ok_or_else(|| RpcError::bad(format!("{k} fehlt.")))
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
/// Relevante Dateien für Verlauf/offene Aufnahmen. `.wav.part` bleibt außen vor: eine laufende Aufnahme darf den Cache
/// nicht bei jedem Schreibblock ungültig machen (sie zählt weder als offene Sitzung noch im Verlauf).
fn relevant_recording_file(name: &str) -> bool {
    name.ends_with(".txt") || name.ends_with(".meta.json") || name.ends_with(".quarantine") || name.ends_with(".wav")
}

fn recordings_fingerprint(store: &RecordingStore) -> DirStamp {
    DirStamp::of(store.dir(), relevant_recording_file)
}

fn load_history(store: &RecordingStore, home: &Path) -> Vec<Value> {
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
/// „Korrigieren und merken“: den gespeicherten Diktattext atomar ersetzen (das Glossar pflegt die Oberfläche über
/// `/api/glossary`). Nur bestehende Texte, nie leere oder unbegrenzte Eingaben.
fn updated_history_text(store: &RecordingStore, id: &str, body: &Value) -> R<String> {
    if store.dictation_text(Some(id)).is_none() {
        return Err(RpcError(404, "Text nicht gefunden.".into()));
    }
    let text = body["text"]
        .as_str()
        .ok_or_else(|| RpcError::bad("text fehlt."))?;
    if text.trim().is_empty() || text.chars().count() > 200_000 || text.contains('\0') {
        return Err(RpcError::bad("Ungültiger Text."));
    }
    tell_core::fsutil::write_atomic(&store.dir().join(format!("{id}.txt")), text.as_bytes())
        .map_err(io_error)?;
    Ok(text.to_string())
}
fn delete_history(store: &RecordingStore, id: &str) -> R<()> {
    // Never delete pending audio (may be actively decoding). User can recover it first.
    if store.pending().iter().any(|p| p.id == id)
        || store.dir().join(format!("{id}.wav.part")).exists()
    {
        return Err(RpcError(
            409,
            "Offene Aufnahme erst wiederherstellen, bevor sie gelöscht wird.".into(),
        ));
    }
    if store.dictation_text(Some(id)).is_none() {
        return Err(RpcError(404, "Aufnahme nicht gefunden.".into()));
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
                    _ => return Err(RpcError::bad("Ungültige Prozent-Kodierung.")),
                }
            }
            b => b,
        });
    }
    String::from_utf8(out).map_err(|_| RpcError::bad("Ungültiges UTF-8."))
}

/// Höchstens so viele Verbindungen werden gleichzeitig bedient. Der Rest wartet im Listen-Backlog des Betriebssystems (kein
/// Fehler, nur kurz Warten); jede Verbindung ist durch die 3-s-Fristen in `serve` zeitlich begrenzt.
const MAX_CONNECTIONS: usize = 8;

/// Zählsemaphor für gleichzeitige Verbindungen
struct Slots {
    used: Mutex<usize>,
    freed: Condvar,
    max: usize,
}
/// Ein belegter Platz; gibt sich beim Beenden (auch bei Panik des Handlers) wieder frei
struct Slot(Arc<Slots>);

impl Slots {
    fn new(max: usize) -> Arc<Self> {
        Arc::new(Self { used: Mutex::new(0), freed: Condvar::new(), max })
    }
    /// Wartet, bis ein Platz frei ist
    fn acquire(self: &Arc<Self>) -> Slot {
        let mut used = self.used.lock().unwrap_or_else(|e| e.into_inner());
        while *used >= self.max {
            used = self.freed.wait(used).unwrap_or_else(|e| e.into_inner());
        }
        *used += 1;
        Slot(self.clone())
    }
}
impl Drop for Slot {
    fn drop(&mut self) {
        *self.0.used.lock().unwrap_or_else(|e| e.into_inner()) -= 1;
        self.0.freed.notify_one();
    }
}

/// Zustand, den alle Verbindungen teilen
struct Shared {
    app: App,
    authority: String,
    token: String,
    /// Schreibende Anfragen an den Kern-Speicher (Einstellungen, Glossar, Snippets, Verlauf löschen) laufen nacheinander, damit
    /// zwei gleichzeitige Lese-ändern-schreiben-Vorgänge auf derselben Datei sich nie überschreiben. Lesende laufen nie darauf.
    write_gate: Mutex<()>,
}

/// `path` ist `root` selbst oder liegt darunter (`/api/sync` und `/api/sync/pair`, nicht `/api/syncfoo`)
fn under(path: &str, root: &str) -> bool {
    path.strip_prefix(root).is_some_and(|rest| rest.is_empty() || rest.starts_with('/'))
}

/// Muss diese Anfrage das Schreib-Tor nehmen? Lesende nie. Erweiterungen (eigene Sperren), Update-Suche, Feedback (Netz), Pille
/// und das Anstoßen der Wiederherstellung berühren den Kern-Speicher nicht und dürfen nebenher laufen.
fn needs_write_gate(method: &str, path: &str) -> bool {
    if method == "GET" {
        return false;
    }
    let path = path.split_once('?').map_or(path, |(p, _)| p);
    !["/api/meetings", "/api/sync", "/api/clips", "/api/update", "/api/feedback", "/api/hud", "/api/privacy", "/api/history/recover"]
        .iter()
        .any(|root| under(path, root))
}

pub struct Server {
    pub url: String,
}
impl Server {
    /// Startet den Loopback-Server. Jede Verbindung läuft in einem eigenen kurzlebigen Thread, höchstens `MAX_CONNECTIONS`
    /// gleichzeitig: ein langsamer Aufruf (Mikrofon-Pegel, `<video>`-Range, Suche) hält nie `/api/status` oder den Verlauf auf.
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
        let shared = Arc::new(Shared { app, authority, token, write_gate: Mutex::new(()) });
        let slots = Slots::new(MAX_CONNECTIONS);
        std::thread::Builder::new()
            .name("tell-rpc".into())
            .spawn(move || {
                for stream in listener.incoming().flatten() {
                    let slot = slots.acquire();
                    let shared = shared.clone();
                    // Scheitert das Starten, wird der Verschluss samt Stream und Platz freigegeben; die Verbindung schließt.
                    let _ = std::thread::Builder::new().name("tell-rpc-conn".into()).spawn(move || {
                        let _slot = slot;
                        let _ = serve(stream, &shared);
                    });
                }
            })?;
        Ok(Self { url })
    }
}
fn serve(mut stream: TcpStream, shared: &Shared) -> io::Result<()> {
    let (app, authority, token) = (&shared.app, shared.authority.as_str(), shared.token.as_str());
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
                let routed = {
                    let _gate = needs_write_gate(&method, &path).then(|| shared.write_gate.lock().unwrap_or_else(|e| e.into_inner()));
                    app.route(&method, &path, &body)
                };
                match routed {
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
            return Err(RpcError(431, "Header zu groß.".into()));
        }
        let b = reader
            .fill_buf()
            .map_err(io_error)?
            .first()
            .copied()
            .ok_or_else(|| RpcError::bad("Anfrage unvollständig."))?;
        reader.consume(1);
        raw.push(b);
    }
    let headers = std::str::from_utf8(&raw).map_err(|_| RpcError::bad("Ungültiger Header."))?;
    let mut lines = headers.trim_end_matches("\r\n").split("\r\n");
    let mut request = lines.next().unwrap_or("").split(' ');
    let method = request.next().unwrap_or("");
    let path = request.next().unwrap_or("");
    if request.next() != Some("HTTP/1.1")
        || request.next().is_some()
        || !path.starts_with('/')
        || !matches!(method, "GET" | "POST" | "PUT" | "PATCH" | "DELETE")
    {
        return Err(RpcError::bad("Ungültige Anfrage."));
    }
    let mut h = BTreeMap::new();
    for line in lines {
        let (k, v) = line
            .split_once(':')
            .ok_or_else(|| RpcError::bad("Ungültiger Header."))?;
        if h.insert(k.to_ascii_lowercase(), v.trim()).is_some() {
            return Err(RpcError::bad("Doppelter Header."));
        }
    }
    if h.get("host").copied() != Some(authority)
        || h.get("origin")
            .is_some_and(|v| *v != format!("http://{authority}"))
        || h.get("sec-fetch-site").is_some_and(|v| *v == "cross-site")
    {
        return Err(RpcError(403, "Origin nicht erlaubt.".into()));
    }
    if path.starts_with("/api/")
        && h.get("x-tell-token").copied() != Some(token)
        && !clip_image_token_ok(method, path, token)
    {
        return Err(RpcError(401, "Sitzungs-Token fehlt.".into()));
    }
    if h.contains_key("transfer-encoding") {
        return Err(RpcError::bad("Transfer-Encoding nicht unterstützt."));
    }
    let len = h
        .get("content-length")
        .map(|v| v.parse::<usize>())
        .transpose()
        .map_err(|_| RpcError::bad("Ungültige Länge."))?
        .unwrap_or(0);
    if len > MAX_BODY {
        return Err(RpcError(413, "Anfrage zu groß.".into()));
    }
    let mut bytes = vec![0; len];
    reader.read_exact(&mut bytes).map_err(io_error)?;
    let body = if len == 0 {
        Value::Null
    } else {
        serde_json::from_slice(&bytes).map_err(|_| RpcError::bad("Ungültiges JSON."))?
    };
    let range = h.get("range").map(|v| v.to_string());
    Ok((method.into(), path.into(), body, range))
}

/// Largest slice sent per `Range` response. A capped slice keeps each `<video>` connection short, so it never holds one of the
/// `MAX_CONNECTIONS` slots for long while the player scrubs; browsers request the next slice on their own.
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
        opened: Mutex<Vec<String>>,
        autostart: AtomicBool,
        update: crate::updater::UpdateJob,
        /// Wenn gesetzt, wartet `update_run` darauf und liefert dann dieses Ergebnis
        update_gate: Mutex<Option<std::sync::mpsc::Receiver<Result<crate::updater::Checked, String>>>>,
        update_runs: std::sync::atomic::AtomicU32,
        /// Wenn gesetzt, hält der nächste `mic_level` an diesem Tor an (langsamer Aufruf für die Nebenläufigkeitsprüfung)
        slow_gate: Mutex<Option<std::sync::mpsc::Receiver<()>>>,
        slow_entered: AtomicBool,
        theme_calls: std::sync::atomic::AtomicU32,
    }
    impl Platform for Fake {
        fn theme_changed(&self) {
            self.theme_calls.fetch_add(1, Ordering::SeqCst);
        }
        fn mic_level(&self) -> RpcResult {
            let gate = self.slow_gate.lock().unwrap().take();
            if let Some(rx) = gate {
                self.slow_entered.store(true, Ordering::SeqCst);
                let _ = rx.recv_timeout(Duration::from_secs(10));
            }
            Ok(json!({"level":0.0,"available":false}))
        }
        fn update_job(&self) -> Option<crate::updater::UpdateJob> {
            Some(self.update.clone())
        }
        fn update_run(&self, reporter: &crate::updater::Reporter) -> Result<crate::updater::Checked, String> {
            self.update_runs.fetch_add(1, Ordering::SeqCst);
            let gate = self.update_gate.lock().unwrap().take();
            match gate {
                Some(rx) => {
                    reporter.downloading("9.9.9");
                    reporter.progress(25);
                    rx.recv().unwrap_or_else(|_| Err("Tor geschlossen".into()))
                }
                None => Ok(crate::updater::Checked::UpToDate("5.5.6".into())),
            }
        }
        fn open_url(&self, url: &str) -> R<()> {
            self.opened.lock().unwrap().push(url.into());
            Ok(())
        }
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
        let status = app.route("GET", "/api/status", &Value::Null).unwrap();
        assert_eq!(status["capabilities"]["platform"], "windows");
        for key in ["meetings", "clips", "sync", "mics", "autostart", "updates", "feedback", "pill"] {
            assert_eq!(status["capabilities"][key], true, "Windows kann {key}");
        }
        let cfg = app.route("POST", "/api/config", &json!({"meetingPrivacy": "local"})).unwrap();
        assert_eq!(cfg["meetingPrivacy"], "local");
        assert!(app.route("POST", "/api/config", &json!({"meetingPrivacy": "geheim"})).is_err());
    }
    #[test]
    fn privacy_link_opens_only_the_fixed_address() {
        let tmp = tempfile::tempdir().unwrap();
        let fake = Arc::new(Fake::default());
        let app = App::new(tmp.path(), fake.clone(), Extensions::default());
        app.route("POST", "/api/privacy/open", &json!({"url":"file:///C:/Windows/System32/cmd.exe"})).unwrap();
        assert_eq!(*fake.opened.lock().unwrap(), [PRIVACY_URL]);
        assert!(app.route("GET", "/api/privacy/open", &Value::Null).is_err(), "ein Bild-Tag darf nichts öffnen");
    }
    #[test]
    fn saving_the_theme_notifies_the_platform_once() {
        let tmp = tempfile::tempdir().unwrap();
        let fake = Arc::new(Fake::default());
        let app = App::new(tmp.path(), fake.clone(), Extensions::default());
        assert_eq!(app.route("POST", "/api/config", &json!({"theme":"light"})).unwrap()["theme"], "light");
        assert_eq!(fake.theme_calls.load(Ordering::SeqCst), 1);
        assert_eq!(crate::theme::read(tmp.path()), crate::theme::Theme::Light);
        app.route("POST", "/api/config", &json!({"preRollMs":300})).unwrap();
        assert!(app.route("POST", "/api/config", &json!({"theme":"bunt"})).is_err());
        assert_eq!(fake.theme_calls.load(Ordering::SeqCst), 1, "nur gültige Theme-Änderungen melden sich");
        app.route("POST", "/api/config", &json!({"theme":"dark"})).unwrap();
        assert_eq!(fake.theme_calls.load(Ordering::SeqCst), 2);
        assert_eq!(crate::theme::read(tmp.path()), crate::theme::Theme::Dark);
    }
    #[test]
    fn ui_cache_hits_and_invalidates_immediately_on_every_mutation() {
        let tmp = tempfile::tempdir().unwrap();
        let app = App::new(tmp.path(), Arc::new(Fake::default()), Extensions::default());
        let store = RecordingStore::new(Paths::new(tmp.path()).recordings());
        fs::create_dir_all(store.dir()).unwrap();
        fs::write(store.dir().join("rec-1.txt"), "Erster Text").unwrap();
        fs::write(store.dir().join("rec-1.raw.txt"), "Roh eins").unwrap();
        fs::write(
            store.dir().join("rec-1.meta.json"),
            r#"{"app":"Notizen","exe":"C:\\Program Files\\Notizen\\notes.exe"}"#,
        )
        .unwrap();

        let first = app.route("GET", "/api/history", &Value::Null).unwrap();
        let first_rows = app.cached_history(&store);
        assert!(
            Arc::ptr_eq(&first_rows, &app.cached_history(&store)),
            "unveränderter Verlauf muss aus dem RAM-Cache kommen"
        );
        assert_eq!(first["items"][0]["text"], "Erster Text");
        assert_eq!(first["items"][0]["rawText"], "Roh eins");
        assert_eq!(first["items"][0]["app"], "Notizen");
        assert!(first["items"][0].get("iconKey").is_none());

        // Icon später im Cache: sofort als iconKey sichtbar, ohne Verlaufsänderung
        fs::create_dir_all(tmp.path().join("cache/icons")).unwrap();
        fs::write(tmp.path().join("cache/icons/notes.png"), b"\x89PNG\r\n\x1a\n").unwrap();
        let with_icon = app.route("GET", "/api/history", &Value::Null).unwrap();
        assert_eq!(with_icon["items"][0]["iconKey"], "notes");
        assert!(!Arc::ptr_eq(&first_rows, &app.cached_history(&store)));

        // Inhalt ändern: sofort sichtbar, kein alter Cache
        fs::write(store.dir().join("rec-1.txt"), "Geänderter Text").unwrap();
        assert_eq!(
            app.route("GET", "/api/history", &Value::Null).unwrap()["items"][0]["text"],
            "Geänderter Text"
        );

        // Neue offene Aufnahme: sofort in Verlauf und Status-pending
        fs::write(store.dir().join("rec-2.wav"), tell_core::wav::header(0, 16_000, 1)).unwrap();
        fs::write(store.dir().join("rec-2.txt"), "Offener Text").unwrap();
        assert_eq!(app.route("GET", "/api/status", &Value::Null).unwrap()["pending"], 1);
        let with_pending = app.route("GET", "/api/history", &Value::Null).unwrap();
        assert_eq!(with_pending["items"].as_array().unwrap().len(), 2);
        assert_eq!(with_pending["items"][0]["id"], "rec-2");
        assert_eq!(with_pending["items"][0]["status"], "pending");

        // Zustellung und Löschen wirken sofort auf Verlauf und pending
        fs::rename(store.dir().join("rec-2.wav"), store.dir().join("rec-2.done.wav")).unwrap();
        assert_eq!(app.route("GET", "/api/status", &Value::Null).unwrap()["pending"], 0);
        assert_eq!(
            app.route("GET", "/api/history", &Value::Null).unwrap()["items"][0]["status"],
            "done"
        );
        app.route("DELETE", "/api/history/rec-1", &Value::Null).unwrap();
        app.route("DELETE", "/api/history/rec-2", &Value::Null).unwrap();
        assert_eq!(
            app.route("GET", "/api/history", &Value::Null).unwrap()["items"],
            json!([])
        );

        // Konfiguration: Standard, POST, externe Änderung — jeweils sofort im Status
        assert_eq!(app.route("GET", "/api/status", &Value::Null).unwrap()["hotkey"], "rightalt");
        app.route("POST", "/api/config", &json!({"hotkey": "f9"})).unwrap();
        assert_eq!(app.route("GET", "/api/status", &Value::Null).unwrap()["hotkey"], "f9");
        let mut c = Config::load(&Paths::new(tmp.path()).config());
        c.set("trigger.primary", "f10").unwrap();
        assert_eq!(app.route("GET", "/api/status", &Value::Null).unwrap()["hotkey"], "f10");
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
    fn wait_update(app: &App, done: impl Fn(&Value) -> bool) -> Value {
        let end = std::time::Instant::now() + Duration::from_secs(5);
        loop {
            let v = app.route("GET", "/api/update/status", &Value::Null).unwrap();
            if done(&v) {
                return v;
            }
            assert!(std::time::Instant::now() < end, "Update-Zustand nicht erreicht: {v}");
            std::thread::sleep(Duration::from_millis(2));
        }
    }
    #[test]
    fn update_check_starts_in_background_and_reports_through_status() {
        let tmp = tempfile::tempdir().unwrap();
        let fake = Arc::new(Fake::default());
        let (gate, rx) = std::sync::mpsc::channel();
        *fake.update_gate.lock().unwrap() = Some(rx);
        let app = App::new(tmp.path(), fake.clone(), Extensions::default());
        assert_eq!(app.route("GET", "/api/update/status", &Value::Null).unwrap()["state"], "idle");
        assert_eq!(app.route("GET", "/api/status", &Value::Null).unwrap()["update"], Value::Null);

        // POST kehrt zurück, obwohl die Suche noch blockiert ist
        let r = app.route("POST", "/api/update/check", &Value::Null).unwrap();
        assert_eq!((r["ok"].clone(), r["state"].clone(), r["started"].clone()), (json!(true), json!("checking"), json!(true)));
        let v = wait_update(&app, |v| v["state"] == "downloading");
        assert_eq!((v["version"].clone(), v["progress"].clone()), (json!("9.9.9"), json!(25)));
        let st = app.route("GET", "/api/status", &Value::Null).unwrap();
        assert_eq!(st["update"]["state"], "downloading");
        assert_eq!(st["update"]["progress"], 25);

        // zweiter Klick: kein zweiter Lauf, aktueller Stand kommt zurück
        let again = app.route("POST", "/api/update/check", &Value::Null).unwrap();
        assert_eq!((again["started"].clone(), again["state"].clone()), (json!(false), json!("downloading")));
        assert_eq!(fake.update_runs.load(Ordering::SeqCst), 1);

        gate.send(Ok(crate::updater::Checked::Downloaded("9.9.9".into()))).unwrap();
        let v = wait_update(&app, |v| v["state"] == "downloaded");
        assert_eq!(v["version"], "9.9.9");
        assert_eq!(app.route("GET", "/api/status", &Value::Null).unwrap()["update"]["state"], "downloaded");

        // danach ist eine neue Suche möglich (hier ohne Tor: sofort aktuell)
        assert_eq!(app.route("POST", "/api/update/check", &Value::Null).unwrap()["started"], true);
        let v = wait_update(&app, |v| v["state"] == "upToDate");
        assert_eq!(v["version"], "5.5.6");
        assert_eq!(fake.update_runs.load(Ordering::SeqCst), 2);
    }
    #[test]
    fn update_errors_and_not_packaged_reach_the_ui_state() {
        let tmp = tempfile::tempdir().unwrap();
        let fake = Arc::new(Fake::default());
        let (gate, rx) = std::sync::mpsc::channel();
        *fake.update_gate.lock().unwrap() = Some(rx);
        let app = App::new(tmp.path(), fake, Extensions::default());
        app.route("POST", "/api/update/check", &Value::Null).unwrap();
        gate.send(Err("Der Update-Feed wurde nicht gefunden (HTTP 404) unter C:\\Users\\x\\feed".into())).unwrap();
        let v = wait_update(&app, |v| v["state"] == "error");
        assert_eq!(v["detail"], "Der Update-Feed wurde nicht gefunden (HTTP 404) unter");
        // Ohne Update-Unterstützung der Plattform: sauberes 503 statt Absturz
        struct Bare;
        impl Platform for Bare {}
        let bare = App::new(tmp.path(), Arc::new(Bare), Extensions::default());
        assert_eq!(bare.route("POST", "/api/update/check", &Value::Null).unwrap_err().0, 503);
        assert_eq!(bare.route("GET", "/api/update/status", &Value::Null).unwrap_err().0, 503);
        assert_eq!(bare.route("GET", "/api/status", &Value::Null).unwrap()["update"], Value::Null);
    }
    fn http(server: &Server, token: &str, method: &str, path: &str) -> String {
        let authority = server.url.strip_prefix("http://").unwrap();
        let mut stream = TcpStream::connect(authority).unwrap();
        stream.set_read_timeout(Some(Duration::from_secs(3))).unwrap();
        write!(stream, "{method} {path} HTTP/1.1\r\nHost: {authority}\r\nX-Tell-Token: {token}\r\nContent-Length: 0\r\n\r\n").unwrap();
        let mut out = String::new();
        stream.read_to_string(&mut out).expect("RPC antwortet nicht innerhalb von 3 s");
        out
    }
    #[test]
    fn long_update_check_does_not_block_other_rpc_requests() {
        let tmp = tempfile::tempdir().unwrap();
        let fake = Arc::new(Fake::default());
        let (gate, rx) = std::sync::mpsc::channel();
        *fake.update_gate.lock().unwrap() = Some(rx);
        let server = Server::start(App::new(tmp.path(), fake, Extensions::default())).unwrap();
        let root = request(&server, "/", "");
        let token = root.split("name=\"tell-token\" content=\"").nth(1).unwrap().split('"').next().unwrap().to_string();
        let t = std::time::Instant::now();
        let post = http(&server, &token, "POST", "/api/update/check");
        assert!(post.starts_with("HTTP/1.1 200") && post.contains("\"state\":\"checking\""), "{post}");
        // Die Suche hängt noch am Tor; der serielle RPC-Thread muss trotzdem sofort antworten
        for path in ["/api/mic-level", "/api/status", "/api/update/status"] {
            let r = http(&server, &token, "GET", path);
            assert!(r.starts_with("HTTP/1.1 200"), "{path}: {r}");
        }
        assert!(t.elapsed() < Duration::from_secs(2), "RPC wurde durch die Update-Suche aufgehalten: {:?}", t.elapsed());
        gate.send(Ok(crate::updater::Checked::UpToDate("5.5.6".into()))).unwrap();
        let end = std::time::Instant::now() + Duration::from_secs(5);
        loop {
            let r = http(&server, &token, "GET", "/api/update/status");
            if r.contains("\"state\":\"upToDate\"") {
                break;
            }
            assert!(std::time::Instant::now() < end, "{r}");
            std::thread::sleep(Duration::from_millis(5));
        }
    }
    /// Erweiterung, die nur ein Video aus einer Datei ausliefert (Range-Streaming)
    struct MediaExt(PathBuf);
    impl Extension for MediaExt {
        fn handle(&self, _: &str, _: &str, _: &Value) -> RpcResult {
            Ok(json!({"ok":true,"items":[]}))
        }
        fn handle_media(&self, method: &str, path: &str) -> Option<Result<(String, PathBuf), RpcError>> {
            (method == "GET" && path.ends_with("/video")).then(|| Ok(("video/mp4".to_string(), self.0.clone())))
        }
    }
    fn token_of(server: &Server) -> String {
        let root = request(server, "/", "");
        root.split("name=\"tell-token\" content=\"").nth(1).unwrap().split('"').next().unwrap().to_string()
    }
    fn http_with(server: &Server, token: &str, method: &str, path: &str, extra: &str, body: &str) -> String {
        let authority = server.url.strip_prefix("http://").unwrap();
        let mut stream = TcpStream::connect(authority).unwrap();
        stream.set_read_timeout(Some(Duration::from_secs(3))).unwrap();
        write!(stream, "{method} {path} HTTP/1.1\r\nHost: {authority}\r\nX-Tell-Token: {token}\r\n{extra}Content-Length: {}\r\n\r\n{body}", body.len()).unwrap();
        let mut out = String::new();
        stream.read_to_string(&mut out).expect("RPC antwortet nicht innerhalb von 3 s");
        out
    }
    #[test]
    fn slow_request_does_not_block_parallel_requests_status_history_and_range_streaming() {
        let tmp = tempfile::tempdir().unwrap();
        let video = tmp.path().join("clip.mp4");
        fs::write(&video, (0..=255u8).cycle().take(64 * 1024).collect::<Vec<u8>>()).unwrap();
        let fake = Arc::new(Fake::default());
        let (release, gate) = std::sync::mpsc::channel();
        *fake.slow_gate.lock().unwrap() = Some(gate);
        let rec = Paths::new(tmp.path()).recordings();
        fs::create_dir_all(&rec).unwrap();
        fs::write(rec.join("rec-1.txt"), "Hallo Welt").unwrap();
        let extensions = Extensions { clips: Some(Arc::new(MediaExt(video))), ..Default::default() };
        let server = Arc::new(Server::start(App::new(tmp.path(), fake.clone(), extensions)).unwrap());
        let token = token_of(&server);

        // Der langsame Aufruf hängt (echter HTTP-Request über Loopback) …
        let slow = {
            let (server, token) = (server.clone(), token.clone());
            std::thread::spawn(move || http_with(&server, &token, "GET", "/api/mic-level", "", ""))
        };
        let end = std::time::Instant::now() + Duration::from_secs(3);
        while !fake.slow_entered.load(Ordering::SeqCst) {
            assert!(std::time::Instant::now() < end, "der langsame Aufruf kam nie beim Handler an");
            std::thread::sleep(Duration::from_millis(1));
        }
        // … und alle anderen Anfragen werden trotzdem sofort beantwortet
        let t = std::time::Instant::now();
        let status = http_with(&server, &token, "GET", "/api/status", "", "");
        assert!(status.starts_with("HTTP/1.1 200") && status.contains("\"ok\":true"), "{status}");
        let history = http_with(&server, &token, "GET", "/api/history", "", "");
        assert!(history.starts_with("HTTP/1.1 200") && history.contains("rec-1"), "{history}");
        let range = http_with(&server, &token, "GET", "/api/clips/x/video", "Range: bytes=10-19\r\n", "");
        assert!(range.starts_with("HTTP/1.1 206") && range.contains("Content-Range: bytes 10-19/65536"), "{range}");
        let write = http_with(&server, &token, "POST", "/api/config", "Content-Type: application/json\r\n", "{\"preRollMs\":450}");
        assert!(write.starts_with("HTTP/1.1 200"), "{write}");
        assert!(t.elapsed() < Duration::from_secs(2), "parallele Anfragen wurden aufgehalten: {:?}", t.elapsed());
        assert!(!slow.is_finished(), "der langsame Aufruf muss noch hängen, sonst beweist der Test nichts");

        release.send(()).unwrap();
        let done = slow.join().unwrap();
        assert!(done.starts_with("HTTP/1.1 200") && done.contains("\"available\":false"), "{done}");
    }

    #[test]
    fn parallel_writes_are_serialized_and_all_succeed() {
        let tmp = tempfile::tempdir().unwrap();
        let server = Arc::new(Server::start(App::new(tmp.path(), Arc::new(Fake::default()), Extensions::default())).unwrap());
        let token = token_of(&server);
        let threads: Vec<_> = (0..16)
            .map(|i| {
                let (server, token) = (server.clone(), token.clone());
                std::thread::spawn(move || {
                    let ms = 200 + i * 10;
                    let r = http_with(&server, &token, "POST", "/api/config", "Content-Type: application/json\r\n", &format!("{{\"preRollMs\":{ms}}}"));
                    assert!(r.starts_with("HTTP/1.1 200"), "{r}");
                    ms
                })
            })
            .collect();
        let written: Vec<i64> = threads.into_iter().map(|t| t.join().unwrap()).collect();
        let c = http_with(&server, &token, "GET", "/api/config", "", "");
        let body = c.split("\r\n\r\n").nth(1).unwrap();
        let v: Value = serde_json::from_str(body).unwrap();
        assert!(written.contains(&v["preRollMs"].as_i64().unwrap()), "Datei beschädigt oder fremder Wert: {v}");
    }

    #[test]
    fn more_connections_than_slots_all_get_served() {
        let tmp = tempfile::tempdir().unwrap();
        let server = Arc::new(Server::start(App::new(tmp.path(), Arc::new(Fake::default()), Extensions::default())).unwrap());
        let token = token_of(&server);
        let threads: Vec<_> = (0..(MAX_CONNECTIONS * 3))
            .map(|_| {
                let (server, token) = (server.clone(), token.clone());
                std::thread::spawn(move || http_with(&server, &token, "GET", "/api/status", "", ""))
            })
            .collect();
        for t in threads {
            assert!(t.join().unwrap().starts_with("HTTP/1.1 200"));
        }
    }

    #[test]
    fn connection_slots_are_bounded_and_released_on_drop() {
        let slots = Slots::new(2);
        let (a, b) = (slots.acquire(), slots.acquire());
        let got = Arc::new(AtomicBool::new(false));
        let waiter = {
            let (slots, got) = (slots.clone(), got.clone());
            std::thread::spawn(move || {
                let _third = slots.acquire();
                got.store(true, Ordering::SeqCst);
            })
        };
        std::thread::sleep(Duration::from_millis(50));
        assert!(!got.load(Ordering::SeqCst), "der dritte Platz darf erst nach einer Freigabe kommen");
        drop(a);
        waiter.join().unwrap();
        assert!(got.load(Ordering::SeqCst));
        // auch eine Panik gibt den Platz frei
        let slots = Slots::new(1);
        let s2 = slots.clone();
        let _ = std::thread::spawn(move || {
            let _slot = s2.acquire();
            panic!("Handler abgestürzt");
        })
        .join();
        let _again = slots.acquire();
        drop(b);
    }

    #[test]
    fn only_core_store_writes_take_the_write_gate() {
        for (m, p) in [("POST", "/api/config"), ("POST", "/api/glossary"), ("DELETE", "/api/snippets"), ("POST", "/api/mcp/access"), ("DELETE", "/api/history/rec-1"), ("POST", "/api/history/rec-1/copy")] {
            assert!(needs_write_gate(m, p), "{m} {p}");
        }
        for (m, p) in [
            ("GET", "/api/config"),
            ("GET", "/api/mic-level"),
            ("POST", "/api/update/check"),
            ("POST", "/api/feedback"),
            ("POST", "/api/hud/preview"),
            ("POST", "/api/history/recover"),
            ("POST", "/api/clips/x/share"),
            ("POST", "/api/sync/pair?x=1"),
            ("DELETE", "/api/meetings/m1"),
        ] {
            assert!(!needs_write_gate(m, p), "{m} {p}");
        }
        assert!(needs_write_gate("POST", "/api/syncfoo"), "nur echte Unterpfade zählen als Erweiterung");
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
