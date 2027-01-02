//! Meetings unter Linux hinter [`tell_desktop::extensions::MeetingLauncher`]. Einverständnis, „Nur Text“, Speicherort, Marker und
//! Notizen erzwingt der gemeinsame Kern; hier kommen Aufnahme ([`crate::linux_capture`]) und Spracherkennung dazu.
//!
//! Die Erkennung lädt für die Dauer des Meetings in diesem Prozess (`tell ui`), nicht im Diktat-Dienst: Der kennt nur Diktate, und
//! ein langes Meeting hielte sie sonst auf.

use crate::linux_capture::{Audio, LinuxCapture};
use serde_json::Value;
use std::{
    fs::File,
    io::{self, Read, Seek, SeekFrom, Write},
    path::{Path, PathBuf},
    sync::{Arc, Condvar, Mutex, MutexGuard, PoisonError},
    time::{Duration, Instant},
};
use tell_core::{
    asr::{self, SharedEngine},
    cli::Ctx,
    config::Config,
    home::Paths,
    platform::mic::capture_command,
};
use tell_desktop::{
    extensions::{ActiveMeetingHandle, MeetingLauncher, MeetingsExtension},
    meetings::{Meeting, MeetingPrivacy, MeetingSession, MeetingStore},
    server::{Extension, RpcError, RpcResult},
};

/// Nach einem Ladefehler so lange warten, bevor die Live-Erkennung es wieder versucht
const RETRY: Duration = Duration::from_secs(15);
/// So lange wartet der Stopp auf ein Modell, das noch lädt
const LOAD_PATIENCE: Duration = Duration::from_secs(120);

// MARK: Spracherkennung

pub trait Recognition: Send + Sync {
    /// Was sicher fehlt, ohne etwas zu laden (`None`: laden lohnt sich)
    fn missing(&self) -> Option<String>;
    fn load(&self) -> Result<SharedEngine, String>;
}

/// Dieselbe Engine und dasselbe Modell wie der Dienst, aus `config.json`
pub struct LocalModel {
    pub home: PathBuf,
    /// Ordner der Installation mit mitgelieferten Modellen
    pub bundle_dir: Option<PathBuf>,
}

impl LocalModel {
    fn spec(&self) -> asr::EngineSpec {
        let paths = Paths::new(&self.home);
        let config = Config::load(&paths.config());
        let model = |name: &str| {
            let own = paths.models().join(name);
            let bundled = self.bundle_dir.as_ref().map(|b| b.join("models").join(name));
            bundled.filter(|b| !own.is_dir() && b.is_dir()).unwrap_or(own)
        };
        let chosen = config.string("model-dir");
        asr::EngineSpec {
            engine: config.string("asr-engine"),
            parakeet_dir: if chosen.is_empty() { model(&config.string("model")) } else { chosen.into() },
            cohere_dir: model(asr::COHERE_MODEL_NAME),
            runtime: self.home.join("runtime/libonnxruntime.so"),
            threads: asr::auto_threads(config.int("num-threads")),
            language: config.string("cohere-language"),
            config: Some(paths.config()),
            mode: asr::CohereMode::parse(&config.string("cohere-mode")),
        }
    }
}

impl Recognition for LocalModel {
    fn missing(&self) -> Option<String> {
        if !asr::ENGINE_BUILT {
            return Some("Diese Tell-Fassung ist ohne Spracherkennung gebaut.".into());
        }
        let spec = self.spec();
        let ready = asr::model_complete(&spec.parakeet_dir) || (spec.wants_cohere() && spec.cohere_problem().is_none());
        (!ready).then(|| "Das Sprachmodell fehlt. `tell doctor` sagt, wie du es bekommst.".into())
    }
    fn load(&self) -> Result<SharedEngine, String> {
        asr::load_service_engine(&self.spec()).map(|l| l.engine).map_err(|e| e.to_string())
    }
}

/// Stand einer [`Engine`]
enum Loading {
    Running,
    Ready(SharedEngine),
    Failed(Instant),
}

/// Erkennung eines Meetings oder Videos: lädt im Hintergrund ab dem Start, endet mit ihm (und gibt den Speicher frei)
pub(crate) struct Engine {
    source: Arc<dyn Recognition>,
    state: Mutex<Loading>,
    loaded: Condvar,
}

impl Engine {
    pub(crate) fn prepare(source: Arc<dyn Recognition>) -> Arc<Self> {
        let engine = Arc::new(Self { source, state: Mutex::new(Loading::Running), loaded: Condvar::new() });
        engine.load();
        engine
    }
    fn state(&self) -> MutexGuard<'_, Loading> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }
    /// Zustand muss schon `Running` sein
    fn load(self: &Arc<Self>) {
        let me = self.clone();
        let run = move || {
            // Eine Panik beim Laden darf den Stopp nicht warten lassen
            let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| me.source.load())).unwrap_or_else(|_| Err("abgestürzt".into()));
            *me.state() = match result {
                Ok(engine) => Loading::Ready(engine),
                Err(e) => {
                    eprintln!("tell: Spracherkennung lädt nicht: {e}");
                    Loading::Failed(Instant::now())
                }
            };
            me.loaded.notify_all();
        };
        if std::thread::Builder::new().name("tell-meeting-model".into()).spawn(run).is_err() {
            *self.state() = Loading::Failed(Instant::now());
        }
    }
    /// Für den Live-Text: sofort, was da ist
    fn now(self: &Arc<Self>) -> Option<SharedEngine> {
        let mut state = self.state();
        match &*state {
            Loading::Ready(engine) => return Some(engine.clone()),
            Loading::Failed(at) if at.elapsed() > RETRY && self.source.missing().is_none() => *state = Loading::Running,
            _ => return None,
        }
        drop(state);
        self.load();
        None
    }
    /// Für den Abschluss: ein noch ladendes Modell abwarten, sonst wäre bei „Nur Text“ alles Gesagte weg
    pub(crate) fn wait(&self) -> Option<SharedEngine> {
        let waiting = self.loaded.wait_timeout_while(self.state(), LOAD_PATIENCE, |s| matches!(s, Loading::Running));
        match &*waiting.unwrap_or_else(PoisonError::into_inner).0 {
            Loading::Ready(engine) => Some(engine.clone()),
            _ => None,
        }
    }
    fn problem(&self) -> Option<String> {
        matches!(&*self.state(), Loading::Failed(_)).then(|| self.source.missing().unwrap_or_else(|| "Die Spracherkennung lädt nicht. Tell versucht es weiter.".into()))
    }
}

// MARK: Meeting

/// Gibt die Sperre ausdrücklich frei: Ein gerade gestarteter Prozess erbt die Datei bis zu seinem `exec` und hielte sie sonst
/// über das Schließen hinaus gesperrt.
pub(crate) struct LockGuard(File);

impl Drop for LockGuard {
    fn drop(&mut self) {
        let _ = self.0.unlock();
    }
}

/// Nur ein Tell je Datenordner nimmt auf: `tell ui` kann mehrfach laufen. Endet der Prozess, ist die Sperre frei.
fn recording_lock(home: &Path) -> io::Result<Option<LockGuard>> {
    lock_file(&home.join("meeting.lock"))
}

pub(crate) fn lock_file(path: &Path) -> io::Result<Option<LockGuard>> {
    let file = File::options().create(true).truncate(false).read(true).write(true).open(path)?;
    match file.try_lock() {
        Ok(()) => Ok(Some(LockGuard(file))),
        Err(std::fs::TryLockError::WouldBlock) => Ok(None),
        Err(std::fs::TryLockError::Error(e)) => Err(e),
    }
}

impl LockGuard {
    /// Kennung der laufenden Aufnahme, für [`locked_by`] in anderen Prozessen
    pub(crate) fn name(&mut self, id: &str) -> io::Result<()> {
        self.0.set_len(0)?;
        self.0.seek(SeekFrom::Start(0))?;
        self.0.write_all(id.as_bytes())?;
        self.0.flush()
    }
}

/// Läuft `id` gerade in einem anderen Prozess? Fail-closed bei nicht öffenbarer Sperrdatei oder leerer/unlesbarer Kennung.
pub(crate) fn locked_by(path: &Path, id: &str) -> bool {
    let mut file = match File::open(path) {
        Ok(file) => file,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return false,
        Err(_) => return true,
    };
    match file.try_lock_shared() {
        Ok(()) => {
            drop(LockGuard(file));
            false
        }
        Err(std::fs::TryLockError::WouldBlock) => {
            let mut active = String::new();
            match file.read_to_string(&mut active) {
                Ok(_) => {
                    let active = active.trim();
                    active.is_empty() || active == id
                }
                Err(_) => true,
            }
        }
        Err(std::fs::TryLockError::Error(_)) => true,
    }
}

pub struct LinuxMeetingLauncher {
    pub audio: Audio,
    pub recognition: Arc<dyn Recognition>,
    local_active: Arc<Mutex<Option<String>>>,
}

impl LinuxMeetingLauncher {
    pub fn new(audio: Audio, recognition: Arc<dyn Recognition>) -> Self {
        Self { audio, recognition, local_active: Arc::default() }
    }

    pub fn launch(&self, mut session: MeetingSession) -> Result<LinuxActiveMeeting, String> {
        let mut lock = recording_lock(session.home())
            .map_err(|e| format!("Datenordner nicht beschreibbar: {e}"))?
            .ok_or("In einem anderen Tell-Fenster läuft schon ein Meeting.")?;
        let m = session.meeting();
        let (id, title, started, privacy) = (m.id.clone(), m.title.clone(), m.started, m.privacy);
        lock.name(&id).map_err(|e| format!("Meeting-Sperre nicht schreibbar: {e}"))?;
        capture_command(&*self.audio.runner, None).map_err(|e| e.to_string())?;
        if !session.mode().keeps_audio() {
            // Ohne Erkennung bliebe von „Nur Text“ nichts übrig. Das sagt Tell vorher, nicht nach dem Gespräch.
            if let Some(why) = self.recognition.missing() {
                return Err(format!("{why} „Nur Text“ geht deshalb gerade nicht."));
            }
        }
        let engine = Engine::prepare(self.recognition.clone());
        let live = engine.clone();
        session.set_engine_provider(Arc::new(move || live.now()));
        let capture = LinuxCapture::start(session, self.audio.clone())?;
        let active = ActiveSlot::new(self.local_active.clone(), id.clone());
        Ok(LinuxActiveMeeting { id, title, started, privacy, capture, engine, _active: active, _lock: lock })
    }
}

impl MeetingLauncher for LinuxMeetingLauncher {
    fn start(&self, session: MeetingSession) -> Result<Box<dyn ActiveMeetingHandle>, String> {
        Ok(Box::new(self.launch(session)?))
    }
}

struct ActiveSlot {
    slot: Arc<Mutex<Option<String>>>,
    id: String,
}

impl ActiveSlot {
    fn new(slot: Arc<Mutex<Option<String>>>, id: String) -> Self {
        *slot.lock().unwrap_or_else(PoisonError::into_inner) = Some(id.clone());
        Self { slot, id }
    }
}

impl Drop for ActiveSlot {
    fn drop(&mut self) {
        let mut active = self.slot.lock().unwrap_or_else(PoisonError::into_inner);
        if active.as_deref() == Some(self.id.as_str()) {
            *active = None;
        }
    }
}

pub struct LinuxActiveMeeting {
    id: String,
    title: String,
    started: f64,
    privacy: MeetingPrivacy,
    /// Vor der Sperre: Erst endet die Aufnahme, dann darf ein anderes Tell
    pub capture: LinuxCapture,
    engine: Arc<Engine>,
    _active: ActiveSlot,
    _lock: LockGuard,
}

impl ActiveMeetingHandle for LinuxActiveMeeting {
    fn id(&self) -> &str {
        &self.id
    }
    fn title(&self) -> &str {
        &self.title
    }
    fn started(&self) -> f64 {
        self.started
    }
    fn privacy(&self) -> MeetingPrivacy {
        self.privacy
    }
    fn levels(&self) -> (f32, f32, Option<String>) {
        let status = self.capture.status();
        let muted = self.capture.newly_muted().then(|| "Mikrofon ist stumm. Stummschaltung oder Gerät prüfen.".to_string());
        let warning = [muted, status.warning, self.engine.problem()].into_iter().flatten().reduce(|a, b| format!("{a} {b}"));
        (status.mic_level, status.sys_level, warning)
    }
    fn mark(&mut self, text: String) -> Result<(), String> {
        self.capture.mark(text)
    }
    fn write_note(&mut self, note_id: &str, text: &str, anchor_sec: f64) -> Result<(), String> {
        self.capture.write_note(Some(note_id.to_string()).filter(|n| !n.is_empty()), text.to_string(), anchor_sec)
    }
    fn pause(&mut self) -> Result<(), String> {
        self.capture.pause()
    }
    fn resume(&mut self) -> Result<(), String> {
        self.capture.resume()
    }
    fn stop(self: Box<Self>) -> Result<(Meeting, Option<String>), String> {
        let Self { capture, engine, _active, _lock, .. } = *self;
        capture.stop(|| engine.wait())
    }
}

/// Schützt ein in einem anderen `tell ui` laufendes Meeting vor Löschung oder Schreibzugriff über `/api/meetings/<id>`.
pub struct LinuxMeetings {
    inner: MeetingsExtension,
    home: PathBuf,
    local_active: Arc<Mutex<Option<String>>>,
}

impl Extension for LinuxMeetings {
    fn handle(&self, method: &str, path: &str, body: &Value) -> RpcResult {
        if method != "GET" {
            if let Some(tail) = path.strip_prefix("/api/meetings/") {
                let id = tail.split('/').next().unwrap_or("");
                if !matches!(id, "" | "start" | "pause" | "resume" | "stop" | "notice") {
                    let owned_here = self.local_active.lock().unwrap_or_else(PoisonError::into_inner).as_deref() == Some(id);
                    if !owned_here && locked_by(&self.home.join("meeting.lock"), id) {
                        return Err(RpcError(409, "Laufendes Meeting erst beenden.".into()));
                    }
                }
            }
        }
        self.inner.handle(method, path, body)
    }
}

/// Meetings für `tell ui`. Meetings, die ein Absturz offen ließ, werden vorher als unterbrochen vermerkt, außer ein anderes
/// Tell nimmt gerade auf.
pub fn extension(ctx: &Ctx) -> LinuxMeetings {
    let home = ctx.home();
    if let Ok(Some(_lock)) = recording_lock(&home) {
        if let Err(e) = MeetingStore::new(&home).recover_interrupted() {
            eprintln!("tell: unterbrochene Meetings nicht aufgeräumt: {e}");
        }
    }
    let recognition = LocalModel { home: home.clone(), bundle_dir: ctx.bundle_dir.clone() };
    let launcher = LinuxMeetingLauncher::new(Audio::system(ctx.runner.clone()), Arc::new(recognition));
    let local_active = launcher.local_active.clone();
    LinuxMeetings { inner: MeetingsExtension::new(&home, Arc::new(launcher)), home, local_active }
}
