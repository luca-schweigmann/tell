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
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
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
    /// Der Klick galt einer Rettungskarte, die nicht mehr die aktuelle ist. Die Antwort nennt die aktuelle ([`App::error_body`]).
    pub fn card_changed() -> Self {
        Self(409, "Diese Karte ist nicht mehr aktuell. Es wurde nichts verändert.".into())
    }
    /// Die Aufnahme, die gelöscht werden soll, geht gerade durch die Erkennung
    pub fn still_converting() -> Self {
        Self(409, "Die Aufnahme wird gerade umgewandelt. Lösche sie, sobald das fertig ist.".into())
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

/// Was die Oberfläche auf dieser Plattform zeigen darf. `false`: der Bereich ist aus und sagt das auch, nie ein Schein-Erfolg.
#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize)]
pub struct Capabilities {
    pub meetings: bool,
    pub clips: bool,
    pub sync: bool,
    pub mics: bool,
    pub autostart: bool,
    pub updates: bool,
    pub feedback: bool,
    pub pill: bool,
}

/// Feste Eigenschaften einer Plattform
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PlatformInfo {
    /// `platform` in `/api/status`
    pub name: &'static str,
    /// App-Version in Status und `/v1/health`
    pub version: &'static str,
    pub capabilities: Capabilities,
    /// Die Oberfläche führt durch den Erststart. `false`: das macht ein anderer Weg (Linux: `tell setup`), sie gilt als erledigt.
    pub onboarding: bool,
    /// Den Stil zusätzlich in der Oberflächen-Datei ablegen (ältere Windows-Fassungen lasen ihn dort)
    pub mirror_style: bool,
}

impl PlatformInfo {
    pub const WINDOWS: Self = Self {
        name: "windows",
        version: crate::VERSION,
        capabilities: Capabilities { meetings: true, clips: true, sync: true, mics: true, autostart: true, updates: true, feedback: true, pill: true },
        onboarding: true,
        mirror_style: true,
    };
}

/// OS actions are injectable for headless tests. No clipboard or network access in tests.
pub trait Platform: Send + Sync {
    /// Name, Version und Fähigkeiten. Standard: Windows.
    fn info(&self) -> PlatformInfo {
        PlatformInfo::WINDOWS
    }
    /// Programm, das ein Agent-Client als `<programm> mcp` startet. Standard: diese EXE, bei Store-Paketen der Alias.
    fn agent_exe(&self) -> PathBuf {
        crate::mcp::launch_exe()
    }
    /// `tell` im Terminal: Ordner, eingerichtet?, im PATH? Standard: `tell.cmd` unter Windows.
    fn cli_status(&self) -> Value {
        crate::mcp::windows_cli_status()
    }
    /// `tell` im Terminal einrichten. Standard: `tell.cmd` schreiben und [`Platform::add_cli_to_path`] fragen.
    fn install_cli(&self) -> RpcResult {
        crate::mcp::install_windows_cli(&|dir| self.add_cli_to_path(dir))
    }
    /// Rettungskarte vor jeder Anzeige mit dem Prozess abgleichen, der zustellt. Standard: er ist derselbe und füllt sie selbst.
    fn sync_rescue(&self, _: &crate::rescue::RescueStore) {}
    /// Diese Rettungskarte soll weg (`×`). `Err`: der zustellende Prozess weiß es nicht, die Karte bleibt.
    fn rescue_dismissed(&self, _: &crate::rescue::Rescue) -> R<()> {
        Ok(())
    }
    /// „Letztes Diktat hier einfügen“, wenn ein anderer Prozess einfügt. `only`: genau diese Karte, sonst 409.
    /// `None`: die Rettungskarte dieses Prozesses entscheidet.
    fn insert_last(&self, _only: Option<&crate::rescue::Rescue>) -> Option<RpcResult> {
        None
    }
    /// Mikrofon-Einstellungen des Systems öffnen
    fn open_mic_settings(&self) -> R<()> {
        self.open_url(MIC_SETTINGS_URL)
    }
    /// Kann diese Plattform die Diktat-Taste global belegen? `Err`: Hinweis für die Oberfläche. Standard: Windows-Regel.
    fn check_hotkey(&self, chord: &tell_core::platform::Chord) -> Result<(), String> {
        match tell_core::platform::windows::chord_vks(chord) {
            Some(_) => Ok(()),
            None => Err("Diese Tastenkombination wird unter Windows nicht unterstützt.".into()),
        }
    }
    /// Ordner der Kommandozeile in den Benutzer-PATH eintragen. `Ok(true)`: neu eingetragen.
    fn add_cli_to_path(&self, _dir: &Path) -> io::Result<bool> {
        Ok(false)
    }
    fn status(&self) -> Value {
        json!({})
    }
    fn copy(&self, _: &str) -> R<()> {
        Err(RpcError(503, "Zwischenablage nicht verfügbar.".into()))
    }
    fn recover(&self) -> R<()> {
        Err(RpcError(503, "Wiederherstellung nicht verfügbar.".into()))
    }
    /// Eine offene Aufnahme löschen (`delete`). Wer sie gerade umwandelt, lehnt ab ([`RpcError::still_converting`]).
    fn delete_open(&self, _id: &str, delete: &dyn Fn() -> R<()>) -> R<()> {
        delete()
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
    /// Text in ein Fenster einfügen (Rettungskarte „Einfügen“, Strg+Alt+V). `target`: ursprüngliches Zielfenster, sonst das
    /// aktive. Muss Passwortfelder und ausgeschlossene Apps ablehnen.
    fn insert_text(&self, _text: &str, _target: Option<isize>) -> R<()> {
        Err(RpcError(503, "Einfügen nicht verfügbar.".into()))
    }
    /// Hochgeladene Audiodatei (bereits unter `<home>/cache/imports/`) erkennen und in den Verlauf legen. Läuft im Hintergrund.
    fn transcribe_file(&self, _path: &Path, _name: &str) -> RpcResult {
        Err(RpcError(503, "Datei-Transkription nicht verfügbar.".into()))
    }
}

/// Woher „Einfügen“ kommt: aus dem Verlauf (Tell ist vorn, Ziel ist das ursprüngliche Fenster), über das globale
/// Strg+Alt+V oder aus dem Tray-Menü (Ziel ist immer das gerade aktive Fenster, nie das frühere der Karte)
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum InsertVia {
    HistoryButton,
    GlobalHotkey,
    Tray,
}

/// „Einfügen“ der Rettungskarte, sonst das neueste Diktat (Verlauf und globales Strg+Alt+V). Höchstens ein Einfügen zur
/// Zeit; die Karte verschwindet nur, wenn das Einfügen klappte.
pub fn insert_last(
    rescue: &crate::rescue::RescueStore,
    recordings: &Path,
    via: InsertVia,
    insert: &dyn Fn(&str, Option<isize>) -> R<()>,
) -> RpcResult {
    insert_card(rescue, recordings, via, None, insert)
}

/// Wie [`insert_last`]; mit `only` nur genau diese Karte, nie ersatzweise eine andere oder das neueste Diktat
fn insert_card(
    rescue: &crate::rescue::RescueStore,
    recordings: &Path,
    via: InsertVia,
    only: Option<&str>,
    insert: &dyn Fn(&str, Option<isize>) -> R<()>,
) -> RpcResult {
    use crate::rescue::Begin;
    match rescue.begin_insert_of(only, Instant::now()) {
        Begin::Changed => Err(RpcError::card_changed()),
        Begin::Go(ticket, r) => {
            let target = match via {
                InsertVia::HistoryButton => r.target,
                InsertVia::GlobalHotkey | InsertVia::Tray => None,
            };
            let result = insert(&r.text, target);
            rescue.finish_insert(ticket, result.is_ok());
            result.map(|_| json!({"ok":true,"inserted":"rescue"}))
        }
        Begin::Busy => Err(RpcError(409, "Einfügen läuft schon.".into())),
        Begin::Empty => {
            let (_, _, text) = RecordingStore::new(recordings).dictation_text(None).ok_or_else(|| RpcError(404, "Noch kein Diktat.".into()))?;
            insert(&text, None)?;
            Ok(json!({"ok":true,"inserted":"latest"}))
        }
    }
}

/// Seite, die das Tell-Fenster beim nächsten Statusabruf öffnen soll (Tray „Verlauf öffnen“, „Einstellungen öffnen“)
static OPEN_PAGE: Mutex<Option<String>> = Mutex::new(None);

/// Das Fenster soll `page` zeigen (`verlauf`, `einstellungen`, …); der nächste `GET /api/status` liefert sie einmal aus
pub fn request_page(page: &str) {
    *OPEN_PAGE.lock().unwrap_or_else(|e| e.into_inner()) = Some(page.to_string());
}

fn take_requested_page() -> Option<String> {
    OPEN_PAGE.lock().unwrap_or_else(|e| e.into_inner()).take()
}

pub struct App {
    home: PathBuf,
    paths: Paths,
    platform: Arc<dyn Platform>,
    extensions: Extensions,
    mcp_command: String,
    /// Erststart-Download des Sprachmodells (`None`: diese Plattform lädt kein Modell nach)
    model: Option<Arc<crate::model_setup::ModelSetup>>,
    /// Gecachter Verlauf, offene Aufnahmen und Statusfelder; invalidiert über Datei-Fingerprints (und explizit nach Schreiben)
    ui_cache: Mutex<UiCache>,
    /// Rettungskarte: Diktat, das nicht im Feld ankam
    rescue: Arc<crate::rescue::RescueStore>,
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
    count: PendingCount,
}

/// Offene Aufnahmen und wie viele davon nicht verstanden wurden (die warten auf den Nutzer, nicht auf Text)
#[derive(Clone, Copy)]
struct PendingCount {
    open: usize,
    not_understood: usize,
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
const CONFIG_KEYS: [(&str, &str); 13] = [
    ("hotkey", "trigger.primary"),
    ("activationMode", "activation-mode"),
    ("languages", "cohere-language"),
    ("mic", "mic"),
    ("avoidBluetooth", "avoid-bluetooth-mic"),
    ("preRollMs", "pre-roll"),
    ("hudAnchor", "hud-anchor"),
    ("pillStyle", "pill-style"),
    ("autoLearn", "auto-learn"),
    ("incognito", "incognito"),
    ("selfCorrection", "self-correction"),
    ("chameleon", "chameleon"),
    ("excludedApps", "excluded-apps"),
];
const MAX_BODY: usize = 128 * 1024;
/// Datei-Transkription: Audio kommt als roher Binär-Body (`?name=<Dateiname>`) und wird direkt in eine Temp-Datei geschrieben
pub const MAX_UPLOAD_BYTES: usize = 70 * 1024 * 1024;
pub const UPLOAD_ROUTE: &str = "/api/history/transcribe";
/// Lesezeitlimit je Leseschritt beim Upload (statt der 3 s für kleine JSON-Anfragen)
const UPLOAD_READ_TIMEOUT: Duration = Duration::from_secs(30);
/// Längste Gesamtdauer eines Uploads: ein tröpfelnder Absender hält keinen Verbindungsplatz ewig
const UPLOAD_DEADLINE: Duration = Duration::from_secs(300);
/// So lange liest Tell den Rest eines abgelehnten Uploads höchstens noch aus
const REJECT_DRAIN_DEADLINE: Duration = Duration::from_secs(3);
const MAX_HEADER: usize = 16 * 1024;

impl App {
    pub fn new(home: &Path, platform: Arc<dyn Platform>, extensions: Extensions) -> Self {
        let mcp_command = mcp_command_for(&platform.agent_exe());
        Self {
            home: home.to_path_buf(),
            paths: Paths::new(home),
            platform,
            extensions,
            mcp_command,
            model: None,
            ui_cache: Mutex::new(UiCache::default()),
            rescue: Arc::new(crate::rescue::RescueStore::new()),
        }
    }
    /// Teilt die Rettungskarte mit der Zustellung (die sie füllt) und dem globalen Strg+Alt+V
    pub fn with_rescue(mut self, rescue: Arc<crate::rescue::RescueStore>) -> Self {
        self.rescue = rescue;
        self
    }
    pub fn rescue(&self) -> &Arc<crate::rescue::RescueStore> {
        &self.rescue
    }
    /// Rettungskarte, wie die Oberfläche sie sieht (vorher mit dem zustellenden Prozess abgeglichen)
    fn rescue_view(&self) -> Option<crate::rescue::RescueView> {
        self.platform.sync_rescue(&self.rescue);
        self.rescue.view(Instant::now())
    }
    /// Die angezeigte Karte, sofern sie noch die aktuelle ist; sonst 409
    fn shown_card(&self, id: &str) -> R<crate::rescue::Rescue> {
        self.rescue_view().filter(|v| v.card_id == id).map(|v| v.rescue).ok_or_else(RpcError::card_changed)
    }
    /// `×` auf der Karte `id`. Kommt vorher ein neueres Diktat an, bleibt dessen Karte stehen (409).
    fn dismiss_rescue(&self, id: &str) -> RpcResult {
        if self.rescue_view().is_none() {
            return Ok(json!({"ok":true,"dismissed":false}));
        }
        self.platform.rescue_dismissed(&self.shown_card(id)?)?;
        Ok(json!({"ok":true,"dismissed":self.rescue.dismiss_card(id)}))
    }
    /// Antwort auf einen Fehler. Bei 409 auf den Karten-Wegen mit der aktuellen Karte, damit die Oberfläche sie sofort zeigt.
    fn error_body(&self, path: &str, e: &RpcError) -> Value {
        let mut body = json!({"error": e.1});
        if e.0 == 409 && matches!(path, "/api/rescue/dismiss" | "/api/rescue/copy" | "/api/history/last/insert") {
            body["rescue"] = json!(self.rescue_view());
        }
        body
    }
    /// `only`: „Einfügen“ auf genau dieser Karte
    pub fn insert_last(&self, only: Option<&str>) -> RpcResult {
        let card = only.map(|id| self.shown_card(id)).transpose()?;
        if let Some(result) = self.platform.insert_last(card.as_ref()) {
            self.platform.sync_rescue(&self.rescue);
            self.ui_cache.lock().unwrap_or_else(|e| e.into_inner()).invalidate_history();
            return result;
        }
        insert_card(&self.rescue, &self.paths.recordings(), InsertVia::HistoryButton, only, &|text, target| self.platform.insert_text(text, target))
    }
    /// Hängt den Erststart-Download an: `/api/status` meldet `modelDownload`, dazu `POST /api/model/download` und `/cancel`
    pub fn with_model_setup(mut self, model: Arc<crate::model_setup::ModelSetup>) -> Self {
        self.model = Some(model);
        self
    }
    fn model_setup(&self) -> R<&Arc<crate::model_setup::ModelSetup>> {
        self.model.as_ref().ok_or_else(|| RpcError(503, "Modell-Download nicht verfügbar.".into()))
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
    fn cached_pending_count(&self, store: &RecordingStore) -> PendingCount {
        let fingerprint = recordings_fingerprint(store);
        {
            let guard = self.ui_cache.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(count) = guard.pending.as_ref().filter(|p| p.fingerprint == fingerprint).map(|p| p.count) {
                return count;
            }
        }
        let pending = store.pending();
        let count = PendingCount { open: pending.len(), not_understood: pending.iter().filter(|p| p.not_understood).count() };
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
        use crate::mcp::Area;
        let a = crate::mcp::McpAccess::load(&self.home);
        json!({
            "ok": true,
            "dictationsShared": a.dictations,
            "sharedMeetings": a.shared_meetings,
            "sharedClipCount": a.shared_clips.len(),
            "meetingImport": a.meeting_import,
            "meetings": a.level(Area::Meetings),
            "clips": a.level(Area::Clips),
            "words": a.level(Area::Words),
            "locked": tell_core::connections::privacy_locked(&self.home),
            "mcpCommand": self.mcp_command,
            "apiEnabled": tell_core::connections::api_enabled(&self.home),
            "webhooksEnabled": tell_core::connections::webhooks_enabled(&self.home),
        })
    }
    /// `POST /api/mcp/access`: alles prüfen, dann schreiben. Lokale Meetings (POINT/Kunde) bleiben lokal (403).
    fn save_mcp_access(&self, body: &Value) -> RpcResult {
        use crate::mcp::{Area, McpAccess};
        let obj = body
            .as_object()
            .ok_or_else(|| RpcError::bad("Objekt erwartet."))?;
        let mut dictations = None;
        let mut import = None;
        let mut areas = vec![];
        let mut share = None;
        let mut revoke = None;
        let mut meeting_id = None;
        let mut shared_flag = None;
        for (k, v) in obj {
            match (k.as_str(), v) {
                ("ok", _) => {}
                ("dictationsShared", Value::Bool(b)) => dictations = Some(*b),
                ("meetingImport", Value::Bool(b)) => import = Some(*b),
                ("meetings", Value::Bool(b)) => areas.push((Area::Meetings, *b)),
                ("clips", Value::Bool(b)) => areas.push((Area::Clips, *b)),
                ("words", Value::Bool(b)) => areas.push((Area::Words, *b)),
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
            .is_some_and(|m| !m.exportable())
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
        McpAccess::update(&self.home, |a| {
            if let Some(on) = dictations {
                a.dictations = on;
            }
            if let Some(on) = import {
                a.meeting_import = on;
            }
            for (area, on) in areas {
                a.switch(area, on);
            }
            if let Some(m) = &meeting {
                a.share(&self.home, m)?;
            }
            if let Some(id) = &revoke {
                a.revoke(id);
            }
            Ok(())
        })
        .map_err(fail)?;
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
        !self.platform.info().onboarding || self.shell()["onboardingDone"].as_bool().unwrap_or(false)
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
        let mut out = json!({"onboardingDone":self.onboarding_done(),"style":style,"theme":theme,"meetingPrivacy":meeting_privacy,"videoPrivacy":crate::extensions::clips::default_privacy(&self.home).as_str(),"autostart":self.platform.autostart()?});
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
                        | config::ValueType::Enum { .. }
                        | config::ValueType::List { .. },
                        Value::String(s),
                    ) => s.clone(),
                    (config::ValueType::Bool, Value::Bool(_))
                    | (config::ValueType::Int { .. }, Value::Number(_)) => v.to_string(),
                    _ => return Err(RpcError::bad(format!("Falscher Typ: {k}"))),
                };
                config::parse_value(&def, &raw).map_err(|e| RpcError::bad(e.to_string()))?;
                // Nur die drei Werte genau so, wie `GET /api/config` sie liefert (keine Schreibvarianten)
                if k == "activationMode" && !tell_core::activation::ActivationMode::ALL.iter().any(|m| m.as_str() == raw) {
                    return Err(RpcError::bad("activationMode: auto, toggle oder hold erwartet."));
                }
                if k == "hotkey" {
                    let chord = tell_core::platform::Chord::parse(&raw)
                        .map_err(|e| RpcError::bad(e.to_string()))?;
                    self.platform.check_hotkey(&chord).map_err(RpcError::bad)?;
                }
                updates.push((*internal, raw));
            } else {
                match k.as_str() {
                    "style" if v.as_str().is_some_and(|s| matches!(s, "auto" | "light" | "raw")) => {
                        let s = v.as_str().unwrap().to_string();
                        if self.platform.info().mirror_style {
                            shell[k] = v.clone();
                        }
                        updates.push(("style", s));
                    }
                    "onboardingDone" if v.is_boolean() => shell[k] = v.clone(),
                    "theme" if v.as_str().is_some_and(|t| THEMES.contains(&t)) => shell[k] = v.clone(),
                    "meetingPrivacy" | "videoPrivacy" if v.as_str().is_some_and(|p| matches!(p, "standard" | "local")) => shell[k] = v.clone(),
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
    /// Roher Upload (`len` Bytes aus `body`) → Datei unter `<home>/cache/imports/` → Erkennung im Hintergrund. Liest in
    /// festen Blöcken direkt in die Datei (kein Base64, kein JSON, kein ganzer Puffer im Speicher). Scheitert irgendetwas,
    /// bleibt keine Teil-Datei liegen.
    pub fn transcribe_upload(&self, name: &str, body: &mut dyn Read, len: usize) -> RpcResult {
        let name = name.trim();
        let ext = Path::new(name)
            .extension()
            .map(|e| e.to_string_lossy().to_ascii_lowercase())
            .filter(|e| AUDIO_EXTENSIONS.contains(&e.as_str()))
            .ok_or_else(|| RpcError::bad("Nur Audio- oder Videodateien (WAV, MP3, M4A, MP4, WMA, AAC, FLAC)."))?;
        if len > MAX_UPLOAD_BYTES {
            return Err(RpcError(413, "Datei zu groß (max. 70 MB).".into()));
        }
        if len < 64 {
            return Err(RpcError::bad("Datei ist leer."));
        }
        let dir = crate::session::imports_dir(&self.home);
        fs::create_dir_all(&dir).map_err(io_error)?;
        let path = dir.join(format!("import-{}.{ext}", tell_core::fsutil::short_id()));
        let guard = crate::session::TempFile::new(path.clone());
        let mut file = fs::File::create(&path).map_err(io_error)?;
        let copied = io::copy(&mut body.take(len as u64), &mut file).map_err(io_error)?;
        if copied != len as u64 {
            return Err(RpcError::bad("Upload unvollständig."));
        }
        file.sync_all().map_err(io_error)?;
        drop(file);
        let result = self.platform.transcribe_file(&path, name);
        if result.is_ok() {
            // Ab hier gehört die Datei dem Transkriptions-Job (der sie selbst wegräumt)
            guard.keep();
        }
        result
    }
    pub fn route(&self, method: &str, target: &str, body: &Value) -> RpcResult {
        let (path, query) = target.split_once('?').unwrap_or((target, ""));
        if let Some(agents) = crate::mcp::agents_route(&self.home, &*self.platform, method, path, body) {
            return agents.map_err(|(code, message)| RpcError(code, message));
        }
        let store = RecordingStore::new(self.paths.recordings());
        let g = GlossaryStore::new(self.paths.glossary());
        let s = SnippetStore::at_home(&self.paths.config().parent().unwrap());
        match (method, path) {
            ("GET", "/api/status") => {
                let (hotkey, mic) = self.cached_config_fields();
                let mut status = self.platform.status();
                status["ok"] = json!(true);
                let info = self.platform.info();
                status["version"] = json!(info.version);
                status["platform"] = json!(info.name);
                status["capabilities"] = json!(info.capabilities);
                status["capabilities"]["platform"] = json!(info.name);
                let pending = self.cached_pending_count(&store);
                status["pending"] = json!(pending.open);
                status["notUnderstood"] = json!(pending.not_understood);
                if let Some(page) = take_requested_page() {
                    status["openPage"] = json!(page);
                }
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
                let sync = self.extensions.sync.as_ref().and_then(|e| e.handle("GET", "/api/sync", &Value::Null).ok()).unwrap_or(Value::Null);
                let meetings = self.extensions.meetings.as_ref().and_then(|e| e.handle("GET", "/api/meetings", &Value::Null).ok());
                let meeting_active = meetings.as_ref().is_some_and(|v| !v["active"].is_null());
                // Erkannter Call auch im Status: die Oberfläche vergisst ein Ausblenden, sobald der Call endet, auf jeder Seite
                let detected_call = meetings.as_ref().map(|v| v["detectedCall"].clone()).unwrap_or(Value::Null);
                // Nach der ersten Suche zeigt `update` den echten Stand (suche, lädt, bereit, Fehler) statt des Grundzustands
                if let Some(job) = self.platform.update_job().filter(|j| j.state() != crate::updater::State::Idle) {
                    status["update"] = job.snapshot();
                }
                status["syncEnabled"] = json!(sync["enabled"].as_bool().unwrap_or(false));
                // `error`: eingerichtet, aber der Schlüssel ist nicht lesbar
                status["syncPhase"] = sync["phase"].clone();
                status["meetingActive"] = json!(meeting_active);
                status["meetingPaused"] = json!(meetings.as_ref().is_some_and(|v| v["active"]["paused"] == true));
                status["detectedCall"] = detected_call;
                if let Some(model) = &self.model {
                    status["modelDownload"] = model.status();
                    status["modelInstalled"] = json!(model.is_installed());
                }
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
                let mut out = history_page(items, query)?;
                out["rescue"] = json!(self.rescue_view());
                Ok(out)
            }
            ("GET", "/api/rescue") => Ok(json!({"ok":true,"rescue":self.rescue_view()})),
            ("POST", "/api/rescue/dismiss") => self.dismiss_rescue(required(body, "id")?),
            ("POST", "/api/rescue/copy") => {
                let card = self.rescue_view().ok_or_else(|| RpcError(404, "Keine Rettungskarte.".into()))?;
                if !body["id"].is_null() && required(body, "id")? != card.card_id {
                    return Err(RpcError::card_changed());
                }
                let text = card.rescue.text;
                self.platform.copy(&text)?;
                Ok(json!({"ok":true}))
            }
            ("POST", "/api/history/last/insert") => {
                let only = (!body["id"].is_null()).then(|| required(body, "id")).transpose()?;
                self.insert_last(only)
            }
            ("DELETE", "/api/history/learned") => {
                // Mit `id` (`learnedUndo` aus der Korrektur) nur genau diesen Lern-Vorgang, sonst den letzten
                let undone = match body["id"].as_str() {
                    Some(id) => crate::session::undo_last_learned_if(&self.home, id),
                    None => crate::session::undo_last_learned(&self.home),
                };
                Ok(json!({"ok":true,"undone":undone.len()}))
            }
            ("GET", "/api/profiles") => Ok(json!({"ok":true,"items":config::profiles::ProfileStore::new(&self.home).list()})),
            ("POST", "/api/profiles") => {
                let p: config::profiles::DictationProfile =
                    serde_json::from_value(body.clone()).map_err(|_| RpcError::bad("Ungültiges Profil."))?;
                let saved = config::profiles::ProfileStore::new(&self.home).upsert(p).map_err(RpcError::bad)?;
                Ok(json!({"ok":true,"profile":saved}))
            }
            ("DELETE", "/api/profiles") => {
                let id = required(body, "id")?;
                if !config::profiles::ProfileStore::new(&self.home).remove(id).map_err(RpcError::failed)? {
                    return Err(RpcError(404, "Profil nicht gefunden.".into()));
                }
                Ok(json!({"ok":true}))
            }
            ("GET", "/api/glossary/export") => {
                let csv = query.split('&').any(|pair| pair == "format=csv");
                let data = g.load();
                let bytes = if csv { GlossaryStore::export_csv(&data) } else { GlossaryStore::export(&data) };
                Ok(json!({
                    "ok":true,
                    "filename": if csv { "tell-woerterbuch.csv" } else { "tell-woerterbuch.json" },
                    "mime": if csv { "text/csv" } else { "application/json" },
                    "content": String::from_utf8_lossy(&bytes),
                }))
            }
            ("POST", "/api/glossary/import") => {
                let content = required(body, "content")?;
                let data = GlossaryStore::parse_any(content.as_bytes())
                    .ok_or_else(|| RpcError::bad("Keine Wörterbuch-Datei (JSON oder CSV mit Schreibweise, Gehört als)."))?;
                let merged = g.merge(&data);
                Ok(json!({"ok":true,"terms":merged.terms,"aliases":merged.aliases}))
            }
            ("POST", "/api/history/recover") => {
                let pending = self.cached_pending_count(&store).open;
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
                    if !g.try_set_alias(required(body, "heard")?, required(body, "fixed")?).map_err(glossary_unsaved)? {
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
                    // `Ok(false)`: war schon da, kein Fehler
                    g.try_add_term(term).map_err(glossary_unsaved)?;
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
                                g.try_remove_alias(&heard).map_err(glossary_unsaved)?;
                            }
                        }
                        for a in wanted {
                            g.try_set_alias(&a, term).map_err(glossary_unsaved)?;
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
            ("GET", "/api/model") => Ok(self.model_setup()?.status()),
            ("POST", "/api/model/download") => Ok(self.model_setup()?.start()),
            ("POST", "/api/model/cancel") => Ok(self.model_setup()?.cancel()),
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
                self.platform.open_mic_settings()?;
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
                    let (_, raw, before) = store.dictation_text(Some(id)).ok_or_else(|| RpcError(404, "Text nicht gefunden.".into()))?;
                    let text = updated_history_text(&store, id, body)?;
                    self.ui_cache.lock().unwrap_or_else(|e| e.into_inner()).invalidate_history();
                    // Volltext-Korrektur: echte Wortänderungen lernen (nur auf Wunsch, mit „auto-learn“, nie inkognito)
                    let learned = if body["learn"].as_bool() == Some(true) && before != text {
                        let raw = if raw.trim().is_empty() { before.as_str() } else { raw.as_str() };
                        crate::session::learn_from_correction(&self.home, raw, &before, &text)
                    } else {
                        crate::session::LearnEvent::default()
                    };
                    Ok(json!({
                        "ok":true,"id":id,"text":text,
                        "learned": learned.pairs.iter().map(|l| json!({"heard":l.heard,"canonical":l.canonical})).collect::<Vec<_>>(),
                        "learnedLabel": crate::session::learned_label(&learned.pairs),
                        "learnedUndo": learned.id,
                    }))
                } else if let ("POST", Some(id)) = (method, tail.strip_suffix("/literal")) {
                    if !valid_id(id) {
                        return Err(RpcError::bad("Ungültige Aufnahme-ID."));
                    }
                    let literal = read_meta(&store, id)["literal"].as_str().map(str::to_string)
                        .filter(|t| !t.trim().is_empty())
                        .ok_or_else(|| RpcError(404, "Kein Snippet in diesem Diktat.".into()))?;
                    let text = updated_history_text(&store, id, &json!({"text": literal}))?;
                    // „Wörtlich“ ist eingelöst: ohne `literal` bietet der Verlauf den Knopf auch nach dem Neuladen nicht mehr an
                    let mut meta = read_meta(&store, id);
                    if let Some(obj) = meta.as_object_mut() {
                        obj.remove("literal");
                        let path = store.dir().join(format!("{id}.meta.json"));
                        tell_core::fsutil::write_atomic(&path, meta.to_string().as_bytes()).map_err(io_error)?;
                    }
                    self.ui_cache.lock().unwrap_or_else(|e| e.into_inner()).invalidate_history();
                    Ok(json!({"ok":true,"id":id,"text":text}))
                } else if method == "DELETE" && valid_id(tail) {
                    if store.pending().iter().any(|p| p.id == tail) {
                        self.platform.delete_open(tail, &|| delete_history(&store, tail))?;
                    } else {
                        delete_history(&store, tail)?;
                    }
                    self.rescue.forget(tail);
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
/// Verlauf seitenweise, sobald die Anfrage `limit` oder `cursor` nennt; sonst alles wie bisher
fn history_page(items: Vec<Value>, query: &str) -> RpcResult {
    let param = |key: &str| url::form_urlencoded::parse(query.as_bytes()).find(|(k, _)| k == key).map(|(_, v)| v.into_owned());
    let (limit, cursor) = (param("limit"), param("cursor").filter(|c| !c.is_empty()));
    if limit.is_none() && cursor.is_none() {
        return Ok(json!({"ok":true,"items":items}));
    }
    let limit = match limit {
        Some(raw) => raw.parse::<usize>().ok().filter(|n| (1..=500).contains(n)).ok_or_else(|| RpcError::bad("Limit muss zwischen 1 und 500 liegen."))?,
        None => 50,
    };
    // Zeiger ist die letzte gesehene Aufnahme (bleibt richtig, wenn oben neue Diktate dazukommen) oder eine Anzahl
    let offset = match cursor {
        None => 0,
        Some(c) => match c.parse::<usize>() {
            Ok(n) => n,
            Err(_) => items.iter().position(|v| v["id"] == c.as_str()).map(|i| i + 1).ok_or_else(|| RpcError::bad("Unbekannter Zeiger."))?,
        },
    };
    let total = items.len();
    let page: Vec<Value> = items.into_iter().skip(offset).take(limit).collect();
    let more = offset.saturating_add(page.len()) < total && !page.is_empty();
    let next = page.last().filter(|_| more).map(|v| v["id"].clone());
    Ok(json!({"ok":true,"items":page,"total":total,"hasMore":more,"nextCursor":next}))
}
fn required<'a>(v: &'a Value, k: &str) -> R<&'a str> {
    v[k].as_str()
        .ok_or_else(|| RpcError::bad(format!("{k} fehlt.")))
}
fn io_error(e: io::Error) -> RpcError {
    RpcError::failed(e.to_string())
}
/// Das Wort steht nicht auf der Platte: nie als gespeichert bestätigen
fn glossary_unsaved(e: io::Error) -> RpcError {
    RpcError::failed(format!("Wörterbuch wurde nicht gespeichert. Prüfe Speicherplatz und Schreibrechte des Tell-Ordners. ({e})"))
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
const AUDIO_EXTENSIONS: [&str; 10] = ["wav", "mp3", "m4a", "mp4", "wma", "aac", "flac", "ogg", "webm", "mov"];

fn read_meta(store: &RecordingStore, id: &str) -> Value {
    fs::read(store.dir().join(format!("{id}.meta.json"))).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or_default()
}

/// Aufnahmezeit aus der ID (`rec-JJJJMMTT-hhmmss-…`, UTC): bleibt gleich, wenn der Text später korrigiert wird
pub fn id_timestamp_ms(id: &str) -> Option<u64> {
    let rest = id.strip_prefix("rec-")?;
    let (date, rest) = rest.split_at_checked(8)?;
    let time = rest.strip_prefix('-')?.get(..6)?;
    let num = |s: &str| s.parse::<i64>().ok().filter(|_| s.bytes().all(|b| b.is_ascii_digit()));
    let (y, m, d) = (num(&date[..4])?, num(&date[4..6])?, num(&date[6..])?);
    let (hh, mm, ss) = (num(&time[..2])?, num(&time[2..4])?, num(&time[4..])?);
    let leap = (y % 4 == 0 && y % 100 != 0) || y % 400 == 0;
    let month_days = match m {
        2 if leap => 29,
        2 => 28,
        4 | 6 | 9 | 11 => 30,
        _ => 31,
    };
    if !(1..=12).contains(&m) || !(1..=month_days).contains(&d) || hh > 23 || mm > 59 || ss > 60 {
        return None;
    }
    // Tage seit 1970 (Howard Hinnant, `days_from_civil`)
    let y = if m <= 2 { y - 1 } else { y };
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let mp = (m + 9) % 12;
    let doy = (153 * mp + 2) / 5 + d - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    let days = era * 146_097 + doe - 719_468;
    u64::try_from(((days * 86_400) + hh * 3600 + mm * 60 + ss) * 1000).ok()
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
    let writing = |id: &str| store.dir().join(format!("{id}.wav.part")).exists();
    for p in store.pending() {
        let ts = id_timestamp_ms(&p.id)
            .or_else(|| file_mtime_ms(&store.dir().join(format!("{}.wav", p.id))))
            .or_else(|| file_mtime_ms(&store.dir().join(format!("{}.wav.part", p.id))));
        // Nicht verstanden: zeigen, was die Erkennung gehört hat
        let raw = if p.not_understood { fs::read_to_string(store.dir().join(format!("{}.raw.txt", p.id))).unwrap_or_default() } else { String::new() };
        rows.insert(
            p.id.clone(),
            json!({"id":p.id,"timestamp":ts,"text":p.text,"rawText":raw.trim(),"seconds":p.seconds,"durationSec":p.seconds,"state":p.state,"status":"pending","partial":p.partial,"quarantined":p.quarantined,"aborted":p.is_aborted(),"deletable":p.deletable() && !writing(&p.id),"notUnderstood":p.not_understood}),
        );
    }
    if let Ok(entries) = fs::read_dir(store.dir()) {
        for e in entries.flatten() {
            let name = e.file_name().to_string_lossy().into_owned();
            if let Some(id) = name.strip_suffix(".txt").filter(|id| valid_id(id)) {
                if let Some((_, _, text)) = store.dictation_text(Some(id)) {
                    // Zeit der Aufnahme, nicht der letzten Korrektur: ein bearbeiteter Eintrag springt nie nach „Heute“
                    let ts = id_timestamp_ms(id).or_else(|| file_mtime_ms(&store.dir().join(format!("{id}.txt"))));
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
        let meta = read_meta(store, id);
        if meta["literal"].as_str().is_some_and(|t| !t.trim().is_empty()) {
            row["hasLiteral"] = json!(true);
        }
        if let Some(p) = meta["profile"].as_str() {
            row["profile"] = json!(p);
        }
        if let Some(src) = meta["source"].as_str() {
            row["source"] = json!(src);
        }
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
    // Never delete pending audio (may be actively decoding). User can recover it first. Exceptions are recordings no text
    // will come from by itself: not understood, recognition hung, or cancelled (`PendingSession::deletable`). The caller
    // (`Platform::delete_open`) refuses while one of them is being converted.
    let open = store.pending().into_iter().find(|p| p.id == id);
    if open.as_ref().is_some_and(|p| !p.deletable())
        || store.dir().join(format!("{id}.wav.part")).exists()
    {
        return Err(RpcError(
            409,
            "Offene Aufnahme erst wiederherstellen, bevor sie gelöscht wird.".into(),
        ));
    }
    if open.is_none() && store.dictation_text(Some(id)).is_none() {
        return Err(RpcError(404, "Aufnahme nicht gefunden.".into()));
    }
    // Das Audio zuerst: scheitert es, fehlt nichts und der Eintrag bleibt, wie er war
    let audio: &[&str] = if open.is_some() { &[".wav", ".hang.wav", ".quarantine"] } else { &[] };
    for suffix in audio.iter().copied().chain([".done.wav", ".raw.txt", ".meta.json", ".txt"]) {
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

/// Höchstens so viele Verbindungen werden gleichzeitig bedient. Genug für mehrere `<video>` (je bis zu 6 Bereichs-Anfragen),
/// Pegel und Abfragen zugleich, sonst wartet `/api/status` und die Oberfläche hält Tell für aus. Der Rest wartet im Listen-Backlog des Betriebssystems (kein
/// Fehler, nur kurz Warten); jede Verbindung ist durch die 3-s-Fristen in `serve` zeitlich begrenzt.
const MAX_CONNECTIONS: usize = 24;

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
    /// Einmal-Link für den Browser ([`Server::one_time_url`]); ohne ausgestellten Link antwortet `/open/…` immer mit 401
    bootstrap: crate::bootstrap::OneTimeLink,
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
    // Der Datei-Upload schreibt nur seine eigene Temp-Datei und reiht einen Job ein: er hält das Tor nie minutenlang
    ![
        "/api/meetings",
        "/api/sync",
        "/api/clips",
        "/api/update",
        "/api/model",
        "/api/feedback",
        "/api/hud",
        "/api/privacy",
        "/api/history/recover",
        UPLOAD_ROUTE,
    ]
        .iter()
        .any(|root| under(path, root))
}

pub struct Server {
    pub url: String,
    pub port: u16,
    /// Private bootstrap path for the owner window. Never expose it via agent routes.
    pub ui_path: String,
    shared: Arc<Shared>,
}

/// Welchen Port der Server nimmt
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Port {
    /// [`tell_core::cli::API_PORT`], ist er belegt, ein freier
    Preferred,
    /// Genau dieser (0: ein freier); ist er belegt, scheitert der Start
    Exact(u16),
}

impl Server {
    /// Startet den Loopback-Server. Jede Verbindung läuft in einem eigenen kurzlebigen Thread, höchstens `MAX_CONNECTIONS`
    /// gleichzeitig: ein langsamer Aufruf (Mikrofon-Pegel, `<video>`-Range, Suche) hält nie `/api/status` oder den Verlauf auf.
    pub fn start(app: App) -> io::Result<Self> {
        Self::start_on(app, Port::Preferred)
    }
    /// Wie [`Server::start`], mit Portwahl (`tell ui --port`)
    pub fn start_on(app: App, port: Port) -> io::Result<Self> {
        // Fester Port für Agenten (`tell api`, 1-Klick-Verbinden); ist er belegt, ein freier. Die Portdatei nennt ihn.
        let listener = match port {
            Port::Preferred => TcpListener::bind(("127.0.0.1", tell_core::cli::API_PORT)).or_else(|_| TcpListener::bind(("127.0.0.1", 0)))?,
            Port::Exact(port) => TcpListener::bind(("127.0.0.1", port))?,
        };
        let port = listener.local_addr()?.port();
        let _ = tell_core::fsutil::write_atomic(&app.home.join(tell_core::cli::API_PORT_FILE), format!("{port}\n").as_bytes());
        let authority = listener.local_addr()?.to_string();
        let url = format!("http://{authority}");
        let token = crate::bootstrap::random_hex()?;
        let ui_path = format!("/session/{token}/");
        let shared = Arc::new(Shared { app, authority, token, write_gate: Mutex::new(()), bootstrap: Default::default() });
        let serving = shared.clone();
        let slots = Slots::new(MAX_CONNECTIONS);
        std::thread::Builder::new()
            .name("tell-rpc".into())
            .spawn(move || {
                for stream in listener.incoming().flatten() {
                    let slot = slots.acquire();
                    let shared = serving.clone();
                    // Scheitert das Starten, wird der Verschluss samt Stream und Platz freigegeben; die Verbindung schließt.
                    let _ = std::thread::Builder::new().name("tell-rpc-conn".into()).spawn(move || {
                        let _slot = slot;
                        let _ = serve(stream, &shared);
                    });
                }
            })?;
        Ok(Self { url, port, ui_path, shared })
    }
    /// Sitzungs-Token des Fensters. Nie in Prozessargumente, Logs oder Agent-Routen.
    pub fn token(&self) -> &str {
        &self.shared.token
    }
    /// Adresse für einen fremden Browser-Starter (`xdg-open`): führt genau einmal, kurz und nur denselben Benutzer in die
    /// Sitzung. Das Sitzungs-Token steht nicht darin, Prozessargumente kann schließlich jeder auf dem Rechner lesen.
    pub fn one_time_url(&self) -> io::Result<String> {
        let code = self.shared.bootstrap.issue(std::time::Instant::now())?;
        Ok(format!("{}{}{code}", self.url, crate::bootstrap::ROUTE))
    }
}
/// `GET /open/<code>`: Einmal-Link gegen die Sitzungsadresse tauschen
fn redeem(stream: &mut TcpStream, shared: &Shared, code: &str) -> io::Result<()> {
    use crate::bootstrap::{same_user, Redeem};
    let owner = same_user(stream);
    match shared.bootstrap.redeem(code, owner, std::time::Instant::now()) {
        Redeem::Granted => {
            write!(stream, "HTTP/1.1 303 See Other\r\nLocation: /session/{}/\r\nContent-Length: 0\r\nConnection: close\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\n\r\n", shared.token)
        }
        Redeem::Denied => error(stream, RpcError(401, "Dieser Link gilt nur einmal und nur kurz. Starte die Oberfläche neu oder nimm die Adresse aus dem Terminal.".into())),
    }
}
fn serve(mut stream: TcpStream, shared: &Shared) -> io::Result<()> {
    let (app, authority, token) = (&shared.app, shared.authority.as_str(), shared.token.as_str());
    stream.set_read_timeout(Some(Duration::from_secs(3)))?;
    stream.set_write_timeout(Some(Duration::from_secs(3)))?;
    let mut reader = BufReader::new(stream.try_clone()?);
    let result = read_request(&mut reader, authority, token, &app.home);
    match result {
        Ok(Request { method, path, upload: Some(len), .. }) => {
            // Roher Upload: eigenes Lesezeitlimit und Gesamtfrist, kein Schreib-Tor
            let query = path.split_once('?').map_or("", |(_, q)| q);
            let name = url::form_urlencoded::parse(query.as_bytes()).find(|(k, _)| k == "name").map(|(_, v)| v.into_owned()).unwrap_or_default();
            let mut body = Deadline { inner: &mut reader, idle: UPLOAD_READ_TIMEOUT, until: std::time::Instant::now() + UPLOAD_DEADLINE, read: 0 };
            debug_assert_eq!(method, "POST");
            let result = app.transcribe_upload(&name, &mut body, len);
            let unread = len.saturating_sub(body.read);
            match result {
                Ok(value) => response(&mut stream, 200, "application/json", &serde_json::to_vec(&value)?),
                Err(e) => {
                    // Abgelehnt, bevor der Body gelesen war (`.exe`, zu kurz): den Rest bis `MAX_BODY` auslesen. Sonst
                    // beantwortet der Kern die nachkommenden Bytes mit RST, und der Browser sieht statt der 400 einen Abbruch.
                    // Die Gesamtfrist gibt den Verbindungsplatz auch dann frei, wenn der Client nur tröpfelt.
                    let until = std::time::Instant::now() + REJECT_DRAIN_DEADLINE;
                    let rest = Deadline { inner: &mut reader, idle: REJECT_DRAIN_DEADLINE, until, read: 0 };
                    let _ = io::copy(&mut rest.take(unread.min(MAX_BODY) as u64), &mut io::sink());
                    error(&mut stream, e)
                }
            }
        }
        Ok(Request { method, path, agent: Some(_), bearer, body, .. }) => {
            // Während der Body kam, kann die Sperre gesetzt oder das Token widerrufen worden sein: direkt vor der Arbeit
            // (und unter dem Schreib-Riegel, den auch „Sperren“ nimmt) frisch prüfen
            let fresh = || crate::mcp::authorize(&app.home, &method, &path, bearer.as_deref()).map_err(|(code, message)| RpcError(code, message.into()));
            let (code, reply) = if !crate::mcp::is_mcp_path(&path) {
                let _gate = needs_write_gate(&method, &path).then(|| shared.write_gate.lock().unwrap_or_else(|e| e.into_inner()));
                let who = match fresh() {
                    Ok(who) => who,
                    Err(e) => return error(&mut stream, e),
                };
                match crate::mcp::v1(&app.home, app.platform.info().version, &who, &method, &path, &body) {
                    Ok(v) => (200, Some(v)),
                    Err((code, message)) => return error(&mut stream, RpcError(code, message)),
                }
            } else if method == "POST" {
                let _gate = shared.write_gate.lock().unwrap_or_else(|e| e.into_inner());
                match fresh() {
                    Ok(who) => crate::mcp::http(&app.home, who, &body),
                    Err(e) => return error(&mut stream, e),
                }
            } else {
                return error(&mut stream, RpcError(405, "Nur POST (MCP Streamable HTTP, ohne SSE).".into()));
            };
            match reply {
                Some(v) => response(&mut stream, code, "application/json", &serde_json::to_vec(&v)?),
                None => response(&mut stream, 202, "application/json", b""),
            }
        }
        Ok(Request { method, path, .. }) if method == "GET" && path.starts_with(crate::bootstrap::ROUTE) => {
            redeem(&mut stream, shared, &path[crate::bootstrap::ROUTE.len()..])
        }
        Ok(Request { method, path, .. }) if method == "GET" && session_path_ok(&path, token) => {
            let raw_html = crate::INDEX_HTML;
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
        Ok(Request { method, path, body, range, .. }) => {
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
                    Err(e) => response(&mut stream, e.0, "application/json", &serde_json::to_vec(&app.error_body(&path, &e))?),
                }
            }
        }
        Err(e) => error(&mut stream, e),
    }
}
fn session_path_ok(path: &str, token: &str) -> bool {
    let presented = path.strip_prefix("/session/").and_then(|s| s.strip_suffix('/'));
    tell_core::connections::token_matches(token, presented)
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
    media && q.split('&').any(|pair| tell_core::connections::token_matches(token, pair.strip_prefix("token=")))
}
/// Liest bis zu einer Gesamtfrist; danach endet jeder Lesezugriff mit `TimedOut`. Auch ein einzelner Lesezugriff wartet
/// höchstens `idle` und nie über die Frist hinaus.
struct Deadline<'a> {
    inner: &'a mut BufReader<TcpStream>,
    idle: Duration,
    until: std::time::Instant,
    /// schon gelesene Bytes (der Rest steht nach einer Ablehnung noch im Leser)
    read: usize,
}
impl Read for Deadline<'_> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let left = self.until.saturating_duration_since(std::time::Instant::now());
        if left.is_zero() {
            return Err(io::Error::new(io::ErrorKind::TimedOut, "Upload dauert zu lange"));
        }
        // Am Leser selbst: Windows führt die Lesefrist je Handle, eine Frist am geklonten Schreib-Stream wirkt hier nicht
        self.inner.get_ref().set_read_timeout(Some(left.min(self.idle)))?;
        let n = self.inner.read(buf)?;
        self.read += n;
        Ok(n)
    }
}

struct Request {
    method: String,
    path: String,
    body: Value,
    range: Option<String>,
    /// Roher Datei-Upload: so viele Bytes stehen noch ungelesen im Leser
    upload: Option<usize>,
    /// Angemeldetes Agent-Token (`/v1/*`, `/mcp`), Scope der Route schon geprüft
    agent: Option<tell_core::connections::Identity>,
    /// Vorgelegtes Bearer-Token, für die erneute Prüfung direkt vor der Ausführung
    bearer: Option<String>,
}
fn read_request(
    reader: &mut BufReader<TcpStream>,
    authority: &str,
    token: &str,
    home: &Path,
) -> R<Request> {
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
    let agent_path = crate::mcp::is_v1_path(path) || crate::mcp::is_mcp_path(path);
    // Agenten dürfen auch `localhost:<port>` schreiben; das Tell-Fenster nutzt immer die IP
    let local_alias = authority.strip_prefix("127.0.0.1:").map(|port| format!("localhost:{port}"));
    let host_ok = h.get("host").is_some_and(|v| *v == authority || (agent_path && local_alias.as_deref() == Some(*v)));
    if !host_ok
        || h.get("origin")
            .is_some_and(|v| *v != format!("http://{authority}"))
        || h.get("sec-fetch-site").is_some_and(|v| *v == "cross-site")
    {
        return Err(RpcError(403, "Origin nicht erlaubt.".into()));
    }
    if (path == "/" || path == "/index.html" || path.starts_with("/session/"))
        && !session_path_ok(path, token)
    {
        return Err(RpcError(401, "Sitzungs-Token fehlt.".into()));
    }
    // Erst nach dem Body abgelehnt: sonst sähe ein Agent-Client statt 401/403/503 nur einen Verbindungsabbruch
    let bearer = agent_path.then(|| h.get("authorization").and_then(|v| v.strip_prefix("Bearer ")).map(str::to_owned)).flatten();
    let agent = agent_path.then(|| {
        crate::mcp::authorize(home, method, path, bearer.as_deref()).map_err(|(code, message)| RpcError(code, message.into()))
    });
    if path.starts_with("/api/")
        && !tell_core::connections::token_matches(token, h.get("x-tell-token").copied())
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
    let range = h.get("range").map(|v| v.to_string());
    if method == "POST" && path.split_once('?').map_or(path, |(p, _)| p) == UPLOAD_ROUTE {
        if !h.contains_key("content-length") {
            return Err(RpcError(411, "Länge fehlt.".into()));
        }
        if len > MAX_UPLOAD_BYTES {
            return Err(RpcError(413, "Datei zu groß (max. 70 MB).".into()));
        }
        // Den Body liest `App::transcribe_upload` blockweise direkt in die Datei
        return Ok(Request { method: method.into(), path: path.into(), body: Value::Null, range, upload: Some(len), agent: None, bearer: None });
    }
    if len > MAX_BODY {
        return Err(RpcError(413, "Anfrage zu groß.".into()));
    }
    let mut bytes = vec![0; len];
    reader.read_exact(&mut bytes).map_err(io_error)?;
    let agent = agent.transpose()?;
    let body = if len == 0 {
        Value::Null
    } else {
        serde_json::from_slice(&bytes).map_err(|_| RpcError::bad("Ungültiges JSON."))?
    };
    Ok(Request { method: method.into(), path: path.into(), body, range, upload: None, agent, bearer })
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
        202 => "Accepted",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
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
    /// Nicht verstanden ist keine Sackgasse: Der Verlauf sagt es, und der Eintrag lässt sich löschen, außer während er
    /// gerade umgewandelt wird. Jede andere offene Aufnahme bleibt geschützt.
    #[test]
    fn a_dictation_that_was_not_understood_is_named_and_can_be_deleted() {
        #[derive(Default)]
        struct Converting(AtomicBool);
        impl Platform for Converting {
            fn delete_open(&self, _: &str, delete: &dyn Fn() -> R<()>) -> R<()> {
                if self.0.load(Ordering::SeqCst) { Err(RpcError::still_converting()) } else { delete() }
            }
        }
        let tmp = tempfile::tempdir().unwrap();
        let platform = Arc::new(Converting::default());
        let app = App::new(tmp.path(), platform.clone(), Extensions::default());
        let dir = Paths::new(tmp.path()).recordings();
        fs::create_dir_all(&dir).unwrap();
        let wav = tell_core::wav::header(0, 16_000, 1);
        for id in ["rec-1", "rec-2", "rec-3"] {
            fs::write(dir.join(format!("{id}.wav")), wav).unwrap();
        }
        // rec-1 wartet noch auf Text, rec-2 kam in fremder Schrift, rec-3 hat Text und wartet aufs Einfügen
        fs::write(dir.join("rec-2.raw.txt"), "Спасибо за внимание\n").unwrap();
        fs::write(dir.join("rec-2.meta.json"), r#"{"app":"Notizen"}"#).unwrap();
        fs::write(dir.join("rec-3.raw.txt"), "offener text").unwrap();
        fs::write(dir.join("rec-3.txt"), "Offener Text").unwrap();
        let rows = || app.route("GET", "/api/history", &Value::Null).unwrap()["items"].as_array().unwrap().clone();
        let counts = || {
            let s = app.route("GET", "/api/status", &Value::Null).unwrap();
            (s["pending"].clone(), s["notUnderstood"].clone())
        };
        let shown: Vec<_> = rows().iter().map(|r| (r["id"].clone(), r["status"].clone(), r["notUnderstood"].clone(), r["rawText"].clone())).collect();
        assert_eq!(shown, [
            (json!("rec-3"), json!("pending"), json!(false), json!("")),
            (json!("rec-2"), json!("pending"), json!(true), json!("Спасибо за внимание")),
            (json!("rec-1"), json!("pending"), json!(false), json!("")),
        ]);
        assert_eq!(counts(), (json!(3), json!(1)));

        let delete = |id: &str| app.route("DELETE", &format!("/api/history/{id}"), &Value::Null);
        for id in ["rec-1", "rec-3"] {
            assert_eq!(delete(id).unwrap_err().0, 409, "{id} wartet noch");
        }
        platform.0.store(true, Ordering::SeqCst);
        assert_eq!(delete("rec-2").unwrap_err().0, 409, "wird gerade umgewandelt");
        assert!(dir.join("rec-2.wav").exists() && dir.join("rec-2.raw.txt").exists());
        platform.0.store(false, Ordering::SeqCst);
        fs::write(dir.join("rec-2.quarantine"), "hing").unwrap();
        delete("rec-2").unwrap();
        let left: Vec<_> = fs::read_dir(&dir).unwrap().flatten().map(|e| e.file_name().to_string_lossy().into_owned()).filter(|n| n.starts_with("rec-2")).collect();
        assert!(left.is_empty(), "{left:?}");
        assert_eq!(counts(), (json!(2), json!(0)));
        assert!(rows().iter().all(|r| r["id"] != "rec-2"));
        assert!(dir.join("rec-1.wav").exists() && dir.join("rec-3.wav").exists());
        assert_eq!(delete("rec-2").unwrap_err().0, 404);
    }
    /// Endgültig gescheitert (Erkennung hing) oder abgebrochen ist keine Sackgasse: löschbar samt Ton und Markierung. Was noch
    /// läuft oder gerade umgewandelt wird, bleibt.
    #[test]
    fn quarantined_and_aborted_recordings_can_be_deleted_but_running_ones_never() {
        #[derive(Default)]
        struct Converting(AtomicBool);
        impl Platform for Converting {
            fn delete_open(&self, _: &str, delete: &dyn Fn() -> R<()>) -> R<()> {
                if self.0.load(Ordering::SeqCst) { Err(RpcError::still_converting()) } else { delete() }
            }
        }
        let tmp = tempfile::tempdir().unwrap();
        let platform = Arc::new(Converting::default());
        let app = App::new(tmp.path(), platform.clone(), Extensions::default());
        let store = RecordingStore::new(Paths::new(tmp.path()).recordings());
        fs::create_dir_all(store.dir()).unwrap();
        let wav = tell_core::wav::header(0, 16_000, 1);
        let put = |name: &str| fs::write(store.dir().join(name), wav).unwrap();
        for name in ["rec-1.wav", "rec-2.hang.wav", "rec-3-aborted.wav", "rec-4.wav", "rec-5-aborted.wav", "rec-5-aborted.wav.part"] {
            put(name);
        }
        fs::write(store.dir().join("rec-1.quarantine"), "hing").unwrap();
        let mut running = store.start(16_000).unwrap();
        running.write_block(&[9; 1600]).unwrap();

        let rows = app.route("GET", "/api/history", &Value::Null).unwrap()["items"].as_array().unwrap().clone();
        let deletable: Vec<_> = rows.iter().filter(|r| r["deletable"] == true).map(|r| r["id"].as_str().unwrap().to_string()).collect();
        assert_eq!(deletable, ["rec-3-aborted", "rec-2", "rec-1"], "{rows:?}");

        let delete = |id: &str| app.route("DELETE", &format!("/api/history/{id}"), &Value::Null);
        platform.0.store(true, Ordering::SeqCst);
        for id in ["rec-1", "rec-2", "rec-3-aborted"] {
            assert_eq!(delete(id).unwrap_err().0, 409, "{id} wird gerade umgewandelt");
        }
        platform.0.store(false, Ordering::SeqCst);
        for id in ["rec-1", "rec-2", "rec-3-aborted"] {
            delete(id).unwrap_or_else(|e| panic!("{id}: {e:?}"));
            assert_eq!(delete(id).unwrap_err().0, 404, "{id} ist ganz weg");
        }
        assert_eq!(delete("rec-4").unwrap_err().0, 409, "wartet noch auf Text");
        assert_eq!(delete("rec-5-aborted").unwrap_err().0, 409, "dieselbe Aufnahme wird noch geschrieben");
        assert!(delete(running.id()).is_err(), "laufende Aufnahme");
        let mut left: Vec<_> = fs::read_dir(store.dir()).unwrap().flatten().map(|e| e.file_name().to_string_lossy().into_owned()).collect();
        left.sort();
        let part = running.part_path().file_name().unwrap().to_string_lossy().into_owned();
        assert_eq!(left, [part, "rec-4.wav".into(), "rec-5-aborted.wav".into(), "rec-5-aborted.wav.part".into()]);
    }
    /// Der Schreibfehler entsteht wie beim Nutzer: `glossary.json` lässt sich nicht ersetzen (hier liegt dort ein Ordner)
    #[test]
    fn glossary_write_failure_is_a_500_not_a_silent_ok() {
        let tmp = tempfile::tempdir().unwrap();
        let app = App::new(tmp.path(), Arc::new(Fake::default()), Extensions::default());
        fs::create_dir_all(Paths::new(tmp.path()).glossary()).unwrap();
        for body in [json!({"term":"Acme"}), json!({"term":"Acme","aliases":["akme"]}), json!({"heard":"akme","fixed":"Acme"})] {
            let e = app.route("POST", "/api/glossary", &body).expect_err("still verlorenes Wort");
            assert_eq!(e.0, 500, "{body}: {e:?}");
            assert!(e.1.contains("nicht gespeichert"), "{body}: {e:?}");
        }
        // Eine ungültige Eingabe bleibt ein Eingabefehler
        assert_eq!(app.route("POST", "/api/glossary", &json!({"heard":"acme","fixed":"acme"})).unwrap_err().0, 400);
    }
    /// Schreibgeschützter Datenordner: Schon Gespeichertes bleibt 200, jede echte Änderung (auch nur ein Alias) ist 500
    #[cfg(unix)]
    #[test]
    fn glossary_in_a_read_only_folder_only_confirms_what_is_already_saved() {
        use std::os::unix::fs::PermissionsExt;
        let tmp = tempfile::tempdir().unwrap();
        let app = App::new(tmp.path(), Arc::new(Fake::default()), Extensions::default());
        let post = |body: Value| app.route("POST", "/api/glossary", &body);
        let known = json!({"term":"Acme","aliases":["akme"]});
        let saved = post(known.clone()).unwrap()["terms"].clone();
        assert_eq!(saved, json!([{"term":"Acme","aliases":["akme"]}]));
        assert_eq!(post(known.clone()).unwrap()["terms"], saved, "zweimal speichern ändert nichts");

        let dir = Paths::new(tmp.path()).glossary().parent().unwrap().to_path_buf();
        fs::set_permissions(&dir, fs::Permissions::from_mode(0o555)).unwrap();
        let protected = fs::write(dir.join("probe"), "").is_err();
        let same = [known, json!({"term":"Acme"}), json!({"heard":"akme","fixed":"Acme"})].map(&post);
        let changed = [
            json!({"term":"Neu"}),
            json!({"term":"Acme","aliases":["akme","ackme"]}),
            json!({"term":"Acme","aliases":[]}),
            json!({"heard":"ackme","fixed":"Acme"}),
        ]
        .map(&post);
        let after = app.route("GET", "/api/glossary", &Value::Null).unwrap()["terms"].clone();
        fs::set_permissions(&dir, fs::Permissions::from_mode(0o755)).unwrap();

        assert!(protected, "root umgeht den Schreibschutz: Test als normaler Nutzer starten (scripts/cloud-setup.sh)");
        for r in same {
            assert_eq!(r.expect("schon gespeichert ist kein Fehler")["terms"], saved);
        }
        for r in changed {
            assert_eq!(r.expect_err("nicht gespeichert, aber bestätigt").0, 500);
        }
        assert_eq!(after, saved);
        assert!(post(json!({"term":"Neu"})).is_ok(), "nach dem Schreibschutz geht es weiter");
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
        assert_eq!(c["languages"], "auto");
        for (sent, stored) in [("de", "de"), ("de,en", "de,en"), ("auto", "auto")] {
            assert_eq!(route("POST", "/api/config", json!({"languages": sent}))["languages"], stored);
            assert_eq!(Config::load(&Paths::new(tmp.path()).config()).string("cohere-language"), stored);
        }
        for bad in [json!("de,xx"), json!(""), json!(["de"]), Value::Null] {
            assert!(app.route("POST", "/api/config", &json!({"languages": bad})).is_err(), "{bad}");
        }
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
        let root = request(&server, &server.ui_path, "");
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
        let root = request(server, &server.ui_path, "");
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
    /// Server mit ausgestelltem Einmal-Link und dessen Pfad. Was auf jeder Plattform gilt, ist hier schon geprüft.
    fn server_with_link(tmp: &Path) -> (Server, String) {
        let server = Server::start(App::new(tmp, Arc::new(Fake::default()), Extensions::default())).unwrap();
        assert_denied(&server, "/open/geraten");
        let link = server.one_time_url().unwrap();
        assert!(!link.contains(server.token()), "der Link verrät das Sitzungs-Token nicht");
        let path = link.strip_prefix(&server.url).unwrap().to_string();
        assert!(http(&server, "", "POST", &path).starts_with("HTTP/1.1 4"), "nur GET löst ein");
        (server, path)
    }
    fn assert_denied(server: &Server, path: &str) {
        let answer = http(server, "", "GET", path);
        assert!(answer.starts_with("HTTP/1.1 401") && !answer.contains(server.token()) && !answer.contains("Location:"), "{answer}");
    }
    #[cfg(target_os = "linux")]
    #[test]
    fn one_time_link_opens_the_session_once_and_only_when_issued() {
        let tmp = tempfile::tempdir().unwrap();
        let (server, path) = server_with_link(tmp.path());
        let first = http(&server, "", "GET", &path);
        assert!(first.starts_with("HTTP/1.1 303") && first.contains(&server.ui_path), "{first}");
        assert_denied(&server, &path);
    }
    #[cfg(target_os = "linux")]
    #[test]
    fn an_expired_one_time_link_is_denied() {
        let tmp = tempfile::tempdir().unwrap();
        let (server, _) = server_with_link(tmp.path());
        let long_ago = std::time::Instant::now().checked_sub(crate::bootstrap::LIFETIME).unwrap();
        let code = server.shared.bootstrap.issue(long_ago).unwrap();
        assert_denied(&server, &format!("{}{code}", crate::bootstrap::ROUTE));
    }
    /// Ohne `/proc/net/tcp` ist der Besitzer der Verbindung unbekannt: auch der richtige Link öffnet nichts
    #[cfg(not(target_os = "linux"))]
    #[test]
    fn a_one_time_link_never_opens_the_session_outside_linux() {
        let tmp = tempfile::tempdir().unwrap();
        let (server, path) = server_with_link(tmp.path());
        assert_denied(&server, &path);
        assert_denied(&server, &path);
    }
    #[test]
    fn history_pages_cover_every_item_once_and_reject_bad_cursors() {
        let items = |n: usize| (0..n).map(|i| json!({"id": format!("rec-{i}")})).collect::<Vec<_>>();
        // Ohne Seitenangabe wie bisher: alles auf einmal, keine neuen Felder
        assert_eq!(history_page(items(3), "").unwrap(), json!({"ok":true,"items":items(3)}));
        for (n, limit) in [(0, 1), (1, 1), (5, 2), (6, 2), (7, 500)] {
            let (mut seen, mut query) = (vec![], format!("limit={limit}"));
            loop {
                let page = history_page(items(n), &query).unwrap();
                seen.extend(page["items"].as_array().unwrap().clone());
                assert_eq!((page["total"].as_u64(), page["hasMore"].as_bool()), (Some(n as u64), Some(seen.len() < n)));
                match page["nextCursor"].as_str() {
                    Some(c) => query = format!("limit={limit}&cursor={c}"),
                    None => break,
                }
            }
            assert_eq!(seen, items(n));
        }
        assert_eq!(history_page(items(60), "cursor=5").unwrap()["items"].as_array().unwrap().len(), 50);
        for bad in ["limit=0", "limit=501", "limit=x", "cursor=rec-fehlt"] {
            assert_eq!(history_page(items(3), bad).unwrap_err().0, 400, "{bad}");
        }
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

    /// Mehrere `<video>` laden in Stücken, dazu Pegel und Abfragen: Solange sie ihre Plätze halten, antwortet der Status sofort.
    /// Sonst hält die Oberfläche Tell für aus.
    #[test]
    fn busy_video_and_poll_connections_never_delay_the_status() {
        let tmp = tempfile::tempdir().unwrap();
        let server = Server::start(App::new(tmp.path(), Arc::new(Fake::default()), Extensions::default())).unwrap();
        let token = token_of(&server);
        let authority = server.url.strip_prefix("http://").unwrap();
        // Angefangene Anfragen belegen je einen Platz bis zur 3-s-Frist
        let held: Vec<_> = (0..16)
            .map(|_| {
                let mut s = TcpStream::connect(authority).unwrap();
                write!(s, "GET /api/clips/media HTTP/1.1\r\n").unwrap();
                s
            })
            .collect();
        let asked = std::time::Instant::now();
        assert!(http_with(&server, &token, "GET", "/api/status", "", "").starts_with("HTTP/1.1 200"));
        assert!(asked.elapsed() < Duration::from_secs(1), "Status wartete {:?}", asked.elapsed());
        drop(held);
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
            ("POST", "/api/history/transcribe"),
        ] {
            assert!(!needs_write_gate(m, p), "{m} {p}");
        }
        assert!(needs_write_gate("POST", "/api/syncfoo"), "nur echte Unterpfade zählen als Erweiterung");
    }
    #[test]
    fn open_interfaces_follow_the_same_grant_model_over_http_and_stdio() {
        use crate::mcp::{McpAccess, McpServer};
        use crate::meetings::{Meeting, MeetingPrivacy, MeetingSegment, MeetingStore, Speaker};
        use tell_core::meeting::{Lifecycle, Phase};
        let tmp = tempfile::tempdir().unwrap();
        let home = tmp.path();
        let store = MeetingStore::new(home);
        let server = Server::start(App::new(home, Arc::new(Fake::default()), Extensions::default())).unwrap();
        assert!(server.url.starts_with("http://127.0.0.1:"));
        let key = "a".repeat(64);
        let auth = format!("Authorization: Bearer {key}\r\n");
        let get = |path: &str| request(&server, path, &auth);
        for path in ["/", "/index.html", "/session/wrong/", "/api/meetings"] {
            let response = get(path);
            assert!(response.starts_with("HTTP/1.1 401"));
            assert!(!response.contains("tell-token"));
        }
        assert!(get("/v1/health").starts_with("HTTP/1.1 401"));
        tell_core::fsutil::write_atomic(&home.join("agent-api.token"), key.as_bytes()).unwrap();
        assert!(get("/v1/health").starts_with("HTTP/1.1 200"));
        assert!(get("/api/mcp/access").starts_with("HTTP/1.1 401"));
        assert!(request(&server, "/v1/status", "Authorization: Bearer invalid\r\n").starts_with("HTTP/1.1 401"));
        assert!(request(&server, "/v1/meetings", &format!("{auth}Origin: https://example.org\r\n")).starts_with("HTTP/1.1 403"));
        for index in [0, 32, 63] {
            let mut bad = key.clone();
            bad.replace_range(index..=index, "b");
            assert!(request(&server, "/v1/status", &format!("Authorization: Bearer {bad}\r\n")).starts_with("HTTP/1.1 401"));
        }
        let mcp = McpServer::new(home).with_include_protected(true);
        let rpc = |method: &str, params: Value| -> Value {
            let line = json!({"jsonrpc":"2.0","id":9,"method":method,"params":params}).to_string();
            serde_json::from_str(&mcp.handle_json_line(&line).unwrap()).unwrap()
        };
        let call = |name: &str, args: Value| rpc("tools/call",json!({"name":name,"arguments":args}))["result"].clone();
        let list = rpc("tools/list",json!({}));
        assert_eq!(list["result"]["tools"].as_array().unwrap().len(), 13);
        for (privacy, profile, open) in [
            (MeetingPrivacy::Local, None, false), (MeetingPrivacy::Standard, Some("point"), false),
            (MeetingPrivacy::Standard, Some("kunde"), false), (MeetingPrivacy::Standard, Some("unknown"), false),
            (MeetingPrivacy::Standard, None, true)
        ] {
            let mut m = Meeting::new(privacy, 42.);
            m.sync_profile = profile.map(str::to_owned);
            m.title = "FixtureTitle".into();
            m.duration_sec = 10.;
            m.segments.push(MeetingSegment::new(0., 1., Speaker::Du, "FixtureText".into()));
            let base = format!("/v1/meetings/{}",m.id);
            let uri = format!("tell://meetings/{}",m.id);
            for granted in [false,true,false] {
                McpAccess {shared_meetings: if granted {vec![m.id.clone()]} else {vec![]}, ..Default::default()}.save(home).unwrap();
                let visible = open && granted;
                for phase in [Phase::Recording, Phase::FinalizingAudio, Phase::Transcribing, Phase::Ready] {
                    m.lifecycle = Some(Lifecycle::new(phase, 123));
                    m.finished = phase == Phase::Ready;
                    store.save(&m).unwrap();
                    let expected = json!({"recording":visible && phase == Phase::Recording,
                        "processing": visible && matches!(phase, Phase::FinalizingAudio | Phase::Transcribing)});
                    assert_eq!(call("get_recording_status", json!({}))["structuredContent"],expected);
                    assert!(get("/v1/status").ends_with(&expected.to_string()));
                }
                for (path, tool, args, needle) in [
                    ("/v1/meetings".to_owned(), "list_meetings",json!({}),"FixtureTitle"),
                    ("/v1/meetings/search?q=Fixture%54e".to_owned(), "search_meetings",json!({"q":"FixtureTe"}),"FixtureText"),
                    (base.clone(), "get_meeting",json!({"id":m.id}),"FixtureTitle"),
                    (format!("{base}/transcript"), "get_transcript",json!({"id":m.id}),"FixtureText")
                ] {
                    let http = get(&path);
                    assert_eq!(http.contains(needle), visible, "{path}");
                    assert_eq!(call(tool,args).to_string().contains(needle),visible, "{tool}");
                    if path.starts_with(&base) && !visible { assert!(http.starts_with("HTTP/1.1 404")); }
                }
                assert_eq!(rpc("resources/list",json!({})).to_string().contains(&uri),visible);
                for resource in ["tell://meetings",&uri,&format!("{uri}/transcript")] {
                    assert_eq!(rpc("resources/read",json!({"uri":resource})).to_string().contains("Fixture"), visible);
                }
                if visible {
                    let invalid = http_with(&server, "", "POST", &format!("{base}/markers"), &auth, r#"{"ts_sec":11,"text":"late"}"#);
                    assert!(invalid.starts_with("HTTP/1.1 400"));
                    m.segments.resize(65, m.segments[0].clone());
                    store.save(&m).unwrap();
                    assert_eq!(call("search_meetings", json!({"q":"FixtureText"}))["structuredContent"]["count"], 50);
                }
                let post = http_with(&server,"","POST",&format!("{base}/markers"),&auth,r#"{"ts_sec":1,"text":"HTTP"}"#);
                assert_eq!(post.starts_with("HTTP/1.1 200"), visible);
                let mark = json!({"id":m.id,"ts_sec":2,"text":"MCP"});
                for _ in 0..2 {
                    assert_eq!(call("add_meeting_marker",mark.clone())["isError"],!visible);
                }
                m = store.get_optional(&m.id).unwrap().unwrap();
                assert_eq!(m.markers.len(),if open && (granted || !m.markers.is_empty()) {2} else {0});
            }
        }
        tell_core::connections::TokenStore::new(home).revoke("legacy").unwrap();
        assert!(get("/v1/health").starts_with("HTTP/1.1 401"));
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
        let root = request(&server, &server.ui_path, "");
        assert!(root.starts_with("HTTP/1.1 200"));
        let token = root
            .split("name=\"tell-token\" content=\"")
            .nth(1)
            .unwrap()
            .split('"')
            .next()
            .unwrap();
        assert_eq!(token.len(), 64);
        for index in [0, 32, 63] {
            let mut bad = token.to_owned();
            bad.replace_range(index..=index, "x");
            assert!(request(&server, "/api/status", &format!("X-Tell-Token: {bad}\r\n")).starts_with("HTTP/1.1 401"));
            assert!(request(&server, &format!("/session/{bad}/"), "").starts_with("HTTP/1.1 401"));
            assert!(!clip_image_token_ok("GET", &format!("/api/icons/test?token={bad}"), token));
        }
        assert!(clip_image_token_ok("GET", &format!("/api/icons/test?token={token}"), token));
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
    #[test]
    fn history_timestamp_comes_from_recording_id_not_edit_time() {
        assert_eq!(id_timestamp_ms("rec-19700101-000000-ab12"), Some(0));
        assert_eq!(id_timestamp_ms("rec-20261221-101500-ab12"), Some(1_797_848_100_000));
        assert_eq!(id_timestamp_ms("rec-20241301-000000-x"), None);
        assert_eq!(id_timestamp_ms("rec-1"), None);
        // echte Monatslängen und Schaltjahre
        assert_eq!(id_timestamp_ms("rec-20260231-000000-x"), None);
        assert_eq!(id_timestamp_ms("rec-20260431-000000-x"), None);
        assert_eq!(id_timestamp_ms("rec-20250229-000000-x"), None);
        assert_eq!(id_timestamp_ms("rec-21000229-000000-x"), None);
        assert!(id_timestamp_ms("rec-20240229-000000-x").is_some() && id_timestamp_ms("rec-20000229-000000-x").is_some());
        let tmp = tempfile::tempdir().unwrap();
        let app = App::new(tmp.path(), Arc::new(Fake::default()), Extensions::default());
        let store = RecordingStore::new(Paths::new(tmp.path()).recordings());
        fs::create_dir_all(store.dir()).unwrap();
        let id = "rec-20240102-030405-ab12";
        fs::write(store.dir().join(format!("{id}.txt")), "Hallo Welt").unwrap();
        let before = app.route("GET", "/api/history", &Value::Null).unwrap()["items"][0]["timestamp"].clone();
        app.route("POST", &format!("/api/history/{id}/text"), &json!({"text":"Hallo Welt neu"})).unwrap();
        let after = app.route("GET", "/api/history", &Value::Null).unwrap();
        assert_eq!(after["items"][0]["text"], "Hallo Welt neu");
        assert_eq!(after["items"][0]["timestamp"], before, "Korrektur darf den Zeitstempel nicht verschieben");
        assert_eq!(before, json!(id_timestamp_ms(id).unwrap()));
    }
    #[derive(Default)]
    struct Inserter {
        inserted: Mutex<Vec<(String, Option<isize>)>>,
        fail: AtomicBool,
        clipboard: Mutex<String>,
    }
    impl Platform for Inserter {
        fn copy(&self, text: &str) -> R<()> {
            *self.clipboard.lock().unwrap() = text.into();
            Ok(())
        }
        fn insert_text(&self, text: &str, target: Option<isize>) -> R<()> {
            if self.fail.load(Ordering::SeqCst) {
                return Err(RpcError(409, "Passwortfeld.".into()));
            }
            self.inserted.lock().unwrap().push((text.into(), target));
            Ok(())
        }
    }
    #[test]
    fn rescue_card_copy_insert_dismiss_routes() {
        use crate::rescue::{Rescue, RescueCause};
        let tmp = tempfile::tempdir().unwrap();
        let platform = Arc::new(Inserter::default());
        let app = App::new(tmp.path(), platform.clone(), Extensions::default());
        assert!(app.route("GET", "/api/rescue", &Value::Null).unwrap()["rescue"].is_null());
        assert_eq!(app.route("POST", "/api/history/last/insert", &Value::Null).unwrap_err().0, 404);
        let offer = |id: &str| {
            app.rescue().offer(Rescue {
                id: id.into(),
                text: "Gerettet".into(),
                cause: RescueCause::NoTarget,
                at_ms: 1,
                target: Some(42),
            })
        };
        offer("rec-1");
        let h = app.route("GET", "/api/history", &Value::Null).unwrap();
        assert_eq!(h["rescue"]["text"], "Gerettet");
        assert_eq!(h["rescue"]["detail"], RescueCause::NoTarget.detail());
        app.route("POST", "/api/rescue/copy", &Value::Null).unwrap();
        assert_eq!(*platform.clipboard.lock().unwrap(), "Gerettet");
        assert!(!app.route("GET", "/api/rescue", &Value::Null).unwrap()["rescue"].is_null(), "Kopieren lässt die Karte stehen");
        // Fehlgeschlagenes Einfügen: Karte bleibt, nichts hängt
        platform.fail.store(true, Ordering::SeqCst);
        assert_eq!(app.route("POST", "/api/history/last/insert", &Value::Null).unwrap_err().0, 409);
        let still = app.route("GET", "/api/rescue", &Value::Null).unwrap();
        assert_eq!(still["rescue"]["inserting"], false);
        platform.fail.store(false, Ordering::SeqCst);
        assert_eq!(app.route("POST", "/api/history/last/insert", &Value::Null).unwrap()["inserted"], "rescue");
        assert_eq!(platform.inserted.lock().unwrap().last().cloned(), Some(("Gerettet".into(), Some(42))));
        assert!(app.route("GET", "/api/rescue", &Value::Null).unwrap()["rescue"].is_null(), "nach Einfügen weg");
        offer("rec-2");
        let card = app.route("GET", "/api/rescue", &Value::Null).unwrap()["rescue"]["cardId"].clone();
        assert_eq!(app.route("POST", "/api/rescue/dismiss", &Value::Null).unwrap_err().0, 400, "ohne Kennung bleibt die Karte");
        assert_eq!(app.route("POST", "/api/rescue/dismiss", &json!({"id": card})).unwrap()["dismissed"], true);
        assert!(app.route("GET", "/api/rescue", &Value::Null).unwrap()["rescue"].is_null(), "nach × weg");
        // Löschen des Verlaufseintrags nimmt die Karte mit
        let store = RecordingStore::new(Paths::new(tmp.path()).recordings());
        fs::create_dir_all(store.dir()).unwrap();
        fs::write(store.dir().join("rec-20240102-030405-ab12.txt"), "Neuester").unwrap();
        offer("rec-20240102-030405-ab12");
        app.route("DELETE", "/api/history/rec-20240102-030405-ab12", &Value::Null).unwrap();
        assert!(app.route("GET", "/api/rescue", &Value::Null).unwrap()["rescue"].is_null());
        // ohne Karte: neuestes Diktat einfügen
        fs::write(store.dir().join("rec-20240103-030405-cd34.txt"), "Letztes Diktat").unwrap();
        assert_eq!(app.route("POST", "/api/history/last/insert", &Value::Null).unwrap()["inserted"], "latest");
        assert_eq!(platform.inserted.lock().unwrap().last().cloned(), Some(("Letztes Diktat".into(), None)));
    }
    #[test]
    fn profiles_glossary_transfer_and_learning_correction() {
        let tmp = tempfile::tempdir().unwrap();
        let app = App::new(tmp.path(), Arc::new(Fake::default()), Extensions::default());
        let saved = app
            .route("POST", "/api/profiles", &json!({"name":"Chat","apps":["Slack.exe"],"fillers":["halt"],"style":"auto","form":"chat"}))
            .unwrap();
        let id = saved["profile"]["id"].as_str().unwrap().to_string();
        assert_eq!(app.route("GET", "/api/profiles", &Value::Null).unwrap()["items"][0]["apps"][0], "slack.exe");
        assert!(app.route("POST", "/api/profiles", &json!({"name":""})).is_err());
        app.route("DELETE", "/api/profiles", &json!({"id": id})).unwrap();
        assert_eq!(app.route("DELETE", "/api/profiles", &json!({"id": id})).unwrap_err().0, 404);

        let imported = app
            .route("POST", "/api/glossary/import", &json!({"content":"Schreibweise,Gehört als\nKubernetes,kuber netis\nTell,\n"}))
            .unwrap();
        assert!(imported["terms"].as_u64().unwrap() >= 1);
        let csv = app.route("GET", "/api/glossary/export?format=csv", &Value::Null).unwrap();
        assert_eq!(csv["filename"], "tell-woerterbuch.csv");
        assert!(csv["content"].as_str().unwrap().contains("Kubernetes"));
        let js = app.route("GET", "/api/glossary/export", &Value::Null).unwrap();
        assert!(serde_json::from_str::<Value>(js["content"].as_str().unwrap()).is_ok());
        assert!(app.route("POST", "/api/glossary/import", &json!({"content":"   "})).is_err());

        let c = app.route("POST", "/api/config", &json!({"incognito":true,"excludedApps":"keepass.exe"})).unwrap();
        assert_eq!(c["incognito"], true);
        assert_eq!(c["excludedApps"], "keepass.exe");
        app.route("POST", "/api/config", &json!({"incognito":false})).unwrap();

        // Volltext-Korrektur lernt nur auf Wunsch; Rückgängig nimmt es wieder heraus
        let store = RecordingStore::new(Paths::new(tmp.path()).recordings());
        fs::create_dir_all(store.dir()).unwrap();
        let rid = "rec-20240102-030405-ab12";
        fs::write(store.dir().join(format!("{rid}.raw.txt")), "das läuft auf super base").unwrap();
        fs::write(store.dir().join(format!("{rid}.txt")), "Das läuft auf super base.").unwrap();
        let r = app
            .route("POST", &format!("/api/history/{rid}/text"), &json!({"text":"Das läuft auf Supabase.","learn":true}))
            .unwrap();
        assert_eq!(r["text"], "Das läuft auf Supabase.");
        assert!(!r["learned"].as_array().unwrap().is_empty(), "{r}");
        assert!(r["learnedLabel"].as_str().unwrap().starts_with("Gelernt:"));
        assert_eq!(app.route("DELETE", "/api/history/learned", &json!({"id":"learned-undo:alt"})).unwrap()["undone"], 0, "fremde Kennung");
        assert!(app.route("DELETE", "/api/history/learned", &json!({"id": r["learnedUndo"]})).unwrap()["undone"].as_u64().unwrap() >= 1);
        // Wörtlich: Text vor dem Snippet zurückholen
        fs::write(store.dir().join(format!("{rid}.meta.json")), r#"{"literal":"meine adresse"}"#).unwrap();
        assert_eq!(app.route("GET", "/api/history", &Value::Null).unwrap()["items"][0]["hasLiteral"], true);
        assert_eq!(app.route("POST", &format!("/api/history/{rid}/literal"), &Value::Null).unwrap()["text"], "meine adresse");
        // Nach dem Einlösen kein „Wörtlich“ mehr, auch nicht nach dem Neuladen
        assert!(app.route("GET", "/api/history", &Value::Null).unwrap()["items"][0].get("hasLiteral").is_none());
        assert_eq!(app.route("POST", &format!("/api/history/{rid}/literal"), &Value::Null).unwrap_err().0, 404);
    }
    #[test]
    fn transcribe_upload_validates_and_status_carries_requested_page() {
        let tmp = tempfile::tempdir().unwrap();
        let app = App::new(tmp.path(), Arc::new(Fake::default()), Extensions::default());
        let mut body = io::Cursor::new(vec![0u8; 256]);
        assert_eq!(app.transcribe_upload("x.exe", &mut body, 256).unwrap_err().0, 400);
        assert_eq!(app.transcribe_upload("a.wav", &mut io::Cursor::new(vec![0u8; 10]), 10).unwrap_err().0, 400);
        assert_eq!(app.transcribe_upload("a.wav", &mut io::empty(), MAX_UPLOAD_BYTES + 1).unwrap_err().0, 413);
        // ohne Windows-Plattform: sauberer 503, und die Kopie bleibt nicht liegen
        assert_eq!(app.transcribe_upload("a.wav", &mut io::Cursor::new(vec![0u8; 256]), 256).unwrap_err().0, 503);
        assert_eq!(fs::read_dir(tmp.path().join("cache/imports")).unwrap().count(), 0);
        // abgerissener Upload: Fehler, keine Teil-Datei
        assert_eq!(app.transcribe_upload("a.wav", &mut io::Cursor::new(vec![0u8; 100]), 256).unwrap_err().0, 400);
        assert_eq!(fs::read_dir(tmp.path().join("cache/imports")).unwrap().count(), 0);
        // Die Seite ist prozessweit gemerkt: ein parallel laufender Test kann sie mit seinem `/api/status` abholen,
        // dann erneut anfordern
        let seen = (0..50).any(|_| {
            request_page("verlauf");
            app.route("GET", "/api/status", &Value::Null).unwrap()["openPage"] == "verlauf"
        });
        assert!(seen, "openPage kam nie an");
        assert!(app.route("GET", "/api/status", &Value::Null).unwrap().get("openPage").is_none(), "nur einmal");
    }

    /// Strg+Alt+V und Tray fügen ins gerade aktive Fenster ein (kein erzwungenes altes Ziel), „Einfügen“ im Verlauf ins ursprüngliche
    #[test]
    fn hotkey_and_tray_insert_into_the_active_window_history_button_into_the_original() {
        let tmp = tempfile::tempdir().unwrap();
        let rescue = crate::rescue::RescueStore::new();
        let offer = || {
            rescue.offer(crate::rescue::Rescue {
                id: "rec-1".into(),
                text: "Hallo".into(),
                cause: crate::rescue::RescueCause::FocusChanged,
                at_ms: crate::rescue::now_ms(),
                target: Some(4242),
            })
        };
        let seen = Mutex::new(Vec::new());
        let insert = |text: &str, target: Option<isize>| -> R<()> {
            seen.lock().unwrap().push((text.to_string(), target));
            Ok(())
        };
        offer();
        insert_last(&rescue, tmp.path(), InsertVia::GlobalHotkey, &insert).unwrap();
        offer();
        insert_last(&rescue, tmp.path(), InsertVia::Tray, &insert).unwrap();
        offer();
        insert_last(&rescue, tmp.path(), InsertVia::HistoryButton, &insert).unwrap();
        let hallo = |target| ("Hallo".to_string(), target);
        assert_eq!(*seen.lock().unwrap(), vec![hallo(None), hallo(None), hallo(Some(4242))]);
    }

    /// Karte A ist zu sehen, B kommt dazu, dann treffen Klicks auf A ein: 409 mit B in der Antwort, B bleibt, nichts wird eingefügt
    #[test]
    fn clicks_on_a_replaced_card_answer_409_with_the_current_one() {
        let tmp = tempfile::tempdir().unwrap();
        let app = App::new(tmp.path(), Arc::new(Fake::default()), Extensions::default());
        let rescue = app.rescue().clone();
        let offer = |at_ms: u64, text: &str| {
            let cause = crate::rescue::RescueCause::NoTarget;
            rescue.offer(crate::rescue::Rescue { id: String::new(), text: text.into(), cause, at_ms, target: None });
            rescue.view(Instant::now()).unwrap().card_id
        };
        let a = offer(1, "A");
        let b = offer(2, "B");
        let server = Server::start(app).unwrap();
        let token = token_of(&server);
        let post = |path: &str, body: Value| {
            let answer = http_with(&server, &token, "POST", path, "Content-Type: application/json\r\n", &body.to_string());
            let (head, body) = answer.split_once("\r\n\r\n").unwrap();
            (head.split(' ').nth(1).unwrap().to_string(), serde_json::from_str::<Value>(body).unwrap())
        };
        for path in ["/api/rescue/dismiss", "/api/history/last/insert"] {
            let (code, body) = post(path, json!({"id": a}));
            assert_eq!((code.as_str(), &body["rescue"]["text"], &body["rescue"]["cardId"]), ("409", &json!("B"), &json!(b)), "{path}: {body}");
        }
        assert_eq!(post("/api/rescue/copy", json!({"id": a})).0, "409");
        assert_eq!(post("/api/rescue/dismiss", json!({})).0, "400", "ohne Kennung wird nichts verworfen");
        assert_eq!(rescue.text().as_deref(), Some("B"));
        assert_eq!(post("/api/rescue/dismiss", json!({"id": b})).1["dismissed"], true);
        assert_eq!(post("/api/rescue/dismiss", json!({"id": b})).1["dismissed"], false, "Doppelklick ist kein Fehler");
    }

    /// Die Rechneruhr springt während eines Einfügens (Zeitabgleich). Die Zeitgrenze misst vergangene Zeit, nicht die Uhrzeit:
    /// Die Karte gilt weder zu früh als frei (zweites Einfügen) noch hängt sie.
    #[test]
    fn a_clock_jump_neither_frees_nor_blocks_a_running_insert() {
        for jump in [3_600_000, -3_600_000] {
            let rescue = crate::rescue::RescueStore::new();
            let card = crate::rescue::Rescue { id: "rec-1".into(), text: "Hallo".into(), cause: crate::rescue::RescueCause::NoTarget, at_ms: 1, target: None };
            rescue.offer(card);
            let tmp = tempfile::tempdir().unwrap();
            let app = App::new(tmp.path(), Arc::new(Fake::default()), Extensions::default()).with_rescue(Arc::new(rescue));
            let second = Mutex::new(None);
            insert_last(app.rescue(), tmp.path(), InsertVia::HistoryButton, &|_, _| {
                crate::rescue::set_wall_clock_skew(jump);
                assert_eq!(app.rescue_view().unwrap().inserting, true, "Uhr springt um {jump} ms");
                *second.lock().unwrap() = Some(insert_last(app.rescue(), tmp.path(), InsertVia::HistoryButton, &|_, _| Ok(())));
                Ok(())
            })
            .unwrap();
            crate::rescue::set_wall_clock_skew(0);
            assert_eq!(second.into_inner().unwrap().unwrap().unwrap_err().0, 409, "kein zweites Einfügen");
        }
    }

    /// Plattform, die hochgeladene Dateien annimmt (wie der Transkriptions-Job)
    #[derive(Default)]
    struct Importer(Mutex<Vec<(PathBuf, String)>>);
    impl Platform for Importer {
        fn transcribe_file(&self, path: &Path, name: &str) -> RpcResult {
            self.0.lock().unwrap().push((path.to_path_buf(), name.to_string()));
            Ok(json!({"ok":true,"queued":true}))
        }
    }

    #[test]
    fn upload_streams_raw_body_to_a_temp_file_without_holding_the_write_gate() {
        let tmp = tempfile::tempdir().unwrap();
        let importer = Arc::new(Importer::default());
        let server = Server::start(App::new(tmp.path(), importer.clone(), Extensions::default())).unwrap();
        let token = token_of(&server);
        let authority = server.url.strip_prefix("http://").unwrap().to_string();
        let raw = |path: &str, len: usize, body: &[u8]| -> TcpStream {
            let mut stream = TcpStream::connect(&authority).unwrap();
            stream.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
            write!(stream, "POST {path} HTTP/1.1\r\nHost: {authority}\r\nX-Tell-Token: {token}\r\nContent-Type: application/octet-stream\r\nContent-Length: {len}\r\n\r\n").unwrap();
            stream.write_all(body).unwrap();
            stream
        };
        let answer = |mut s: TcpStream| {
            let mut out = String::new();
            let _ = s.read_to_string(&mut out);
            out
        };
        // .exe wird abgelehnt, bevor etwas geschrieben wird
        let r = answer(raw("/api/history/transcribe?name=setup.exe", 128, &[7u8; 128]));
        assert!(r.starts_with("HTTP/1.1 400"), "{r}");
        // über 70 MB: 413 schon am Kopf, ohne den Body zu lesen
        let r = answer(raw("/api/history/transcribe?name=a.wav", MAX_UPLOAD_BYTES + 1, b""));
        assert!(r.starts_with("HTTP/1.1 413"), "{r}");
        // Ein halb gesendeter Upload hält das Schreib-Tor nicht: Konfiguration speichern geht nebenher
        let body: Vec<u8> = (0..300_000u32).map(|i| (i % 251) as u8).collect();
        let mut slow = raw("/api/history/transcribe?name=Besprechung%20M%C3%A4rz.wav", body.len(), &body[..1000]);
        std::thread::sleep(Duration::from_millis(100));
        let t = std::time::Instant::now();
        let cfg = http_with(&server, &token, "POST", "/api/config", "Content-Type: application/json\r\n", r#"{"autoLearn":true}"#);
        assert!(cfg.starts_with("HTTP/1.1 200"), "{cfg}");
        assert!(t.elapsed() < Duration::from_secs(2), "Schreib-Tor blockiert durch Upload: {:?}", t.elapsed());
        slow.write_all(&body[1000..]).unwrap();
        let r = answer(slow);
        assert!(r.starts_with("HTTP/1.1 200") && r.contains("\"queued\":true"), "{r}");
        let got = importer.0.lock().unwrap().clone();
        assert_eq!(got.len(), 1);
        assert_eq!(got[0].1, "Besprechung März.wav");
        assert_eq!(fs::read(&got[0].0).unwrap(), body, "Datei kommt Byte für Byte an");
        assert!(got[0].0.starts_with(tmp.path().join("cache").join("imports")));
        assert!(!needs_write_gate("POST", "/api/history/transcribe?name=a.wav"));
    }

    /// Wie Chrome: der Body kommt erst nach dem Kopf und in Stücken. Lehnt Tell den Upload ab (`.exe`, zu kurz), liest es
    /// den Body trotzdem bis `MAX_BODY` aus, bevor die 400 rausgeht. Sonst schickt der Kern auf die nächsten Bytes ein RST,
    /// und der Browser meldet „Tell antwortet gerade nicht“ statt der Ablehnung.
    #[test]
    fn rejected_upload_drains_the_body_so_the_browser_sees_the_400_not_a_reset() {
        let tmp = tempfile::tempdir().unwrap();
        let server = Server::start(App::new(tmp.path(), Arc::new(Importer::default()), Extensions::default())).unwrap();
        let token = token_of(&server);
        let authority = server.url.strip_prefix("http://").unwrap().to_string();
        for (name, len) in [("setup.exe", 96 * 1024), ("a.wav", 40)] {
            let mut stream = TcpStream::connect(&authority).unwrap();
            stream.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
            write!(stream, "POST /api/history/transcribe?name={name} HTTP/1.1\r\nHost: {authority}\r\nX-Tell-Token: {token}\r\nContent-Type: application/octet-stream\r\nContent-Length: {len}\r\n\r\n").unwrap();
            stream.flush().unwrap();
            // Tell entscheidet schon am Kopf; der Browser schickt den Body trotzdem hinterher
            std::thread::sleep(Duration::from_millis(150));
            let body = vec![7u8; len];
            for chunk in body.chunks(8 * 1024) {
                stream.write_all(chunk).unwrap_or_else(|e| panic!("{name}: Upload abgebrochen ({e}), der Browser sähe einen Verbindungsabbruch"));
                std::thread::sleep(Duration::from_millis(15));
            }
            let mut out = String::new();
            stream.read_to_string(&mut out).unwrap_or_else(|e| panic!("{name}: Antwort nicht lesbar ({e})"));
            assert!(out.starts_with("HTTP/1.1 400"), "{name}: {out}");
        }
    }

    /// Ein Client, der nach der Ablehnung nur noch Bytes tröpfelt, hält seinen Verbindungsplatz höchstens bis zur Gesamtfrist.
    /// Jedes einzelne Byte käme rechtzeitig für ein Zeitlimit je Lesezugriff; das letzte kurz vor der Frist verlängert nichts.
    #[test]
    fn rejected_upload_drain_ends_at_the_total_deadline_for_a_trickling_client() {
        let tmp = tempfile::tempdir().unwrap();
        let server = Server::start(App::new(tmp.path(), Arc::new(Importer::default()), Extensions::default())).unwrap();
        let token = token_of(&server);
        let authority = server.url.strip_prefix("http://").unwrap().to_string();
        let mut stream = TcpStream::connect(&authority).unwrap();
        let len = 96 * 1024;
        write!(stream, "POST /api/history/transcribe?name=setup.exe HTTP/1.1\r\nHost: {authority}\r\nX-Tell-Token: {token}\r\nContent-Type: application/octet-stream\r\nContent-Length: {len}\r\n\r\n").unwrap();
        let start = std::time::Instant::now();
        let mut trickle = stream.try_clone().unwrap();
        std::thread::spawn(move || {
            for _ in 0..4 {
                std::thread::sleep(Duration::from_millis(700));
                let _ = trickle.write_all(&[7]);
            }
        });
        stream.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
        let mut head = [0u8; 12];
        stream.read_exact(&mut head).unwrap();
        let took = start.elapsed();
        assert_eq!(&head, b"HTTP/1.1 400");
        assert!(took >= Duration::from_millis(2500) && took < REJECT_DRAIN_DEADLINE + Duration::from_millis(1500), "Antwort nach {took:?}");
    }
}
