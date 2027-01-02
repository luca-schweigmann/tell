//! Tell als Windows-Programm. Ohne Argumente startet die Tray-App; mit Argumenten antwortet dieselbe `tell.exe` als CLI
//! (`win-selftest`, `win-update` oder ein Befehl des Kerns wie `status`, `config`, `transcribe`, immer gegen den Windows-Datenordner).
//!
//! Threads: der UI-Thread (Tray, Pille), ein Thread für Taste und Aufnahme, einer für Erkennung und Einfügen (Diktate werden
//! der Reihe nach zugestellt, eine neue Aufnahme kann währenddessen schon laufen) und der Mikrofon-Thread aus `audio`.
//! Vorab-Erkennung und Zustellung teilen sich ein `DecodeGate`: nie zwei Erkennungen gleichzeitig, die Zustellung zuerst.
//!
//! Hängt eine Erkennung, bleibt ihr Thread mit dem ganzen Modell (gut 1 GB) im Speicher. Ein zweites Modell daneben zu laden
//! hieße, nach jedem Hänger mehr Speicher zu belegen; deshalb startet Tell dann kontrolliert neu, sobald keine Aufnahme läuft
//! (alle Aufnahmen liegen da schon auf der Platte). Endet der hängende Thread doch noch rechtzeitig, reicht Neuladen.

pub mod audio;
pub mod app_window;
pub mod autostart;
pub mod os;
pub mod powerwatch;
pub mod selftest;
pub mod ui;
pub mod uia;
pub mod media_decode;
pub mod update;
pub mod winhttp;
pub mod video_clip;

use crate::calls::{meeting_hint::MeetingHint, CallHint, HintNotice, HintStart};
use crate::hud::chord_label;
use crate::insert::{InsertOs, SafeInjector, Target, PASSWORD_FIELD_NOTICE};
use crate::paths::{self, Layout, Mode};
use crate::server::InsertVia;
use crate::session::{self, latest_text, LiveIds, RecordingBinding, Released, Session};
use std::io::Write;
use std::path::Path;
use std::sync::mpsc::{channel, Receiver, RecvTimeoutError, Sender};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;
use std::time::Duration;
use tell_core::asr::{stuck_decoders, AsrEngine, AsrError, DecodeGate, Early, Gated, SharedEngine, Watchdog};
use tell_core::config::Config;
use tell_core::home::Paths;
use tell_core::activation::{Action, ActivationEngine, Binding, CancelKind, Phase, TickClock};
use tell_core::platform::windows::{activation_input, vk_for, WindowsHotkey, WindowsHotkeyEvent};
use tell_core::platform::{Chord, GlobalHotkey, TriggerId};
use tell_core::recorder::{Recording, RecordingStore};
use windows_sys::Win32::Foundation::{CloseHandle, GetLastError, LocalFree, ERROR_ALREADY_EXISTS, GENERIC_READ, GENERIC_WRITE, HANDLE, INVALID_HANDLE_VALUE};
use windows_sys::Win32::Security::Authorization::ConvertSidToStringSidW;
use windows_sys::Win32::Security::{GetTokenInformation, TokenUser, TOKEN_QUERY, TOKEN_USER};
use windows_sys::Win32::Storage::FileSystem::{CreateFileW, FILE_SHARE_READ, FILE_SHARE_WRITE, OPEN_EXISTING};
use windows_sys::Win32::System::Console::{AttachConsole, GetStdHandle, SetStdHandle, ATTACH_PARENT_PROCESS, STD_ERROR_HANDLE, STD_OUTPUT_HANDLE};
use windows_sys::Win32::System::Threading::{CreateMutexW, GetCurrentProcess, OpenProcess, OpenProcessToken, TerminateProcess, WaitForSingleObject};
use windows_sys::Win32::UI::HiDpi::{SetProcessDpiAwarenessContext, DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2};
use windows_sys::Win32::UI::Shell::ShellExecuteW;
use windows_sys::Win32::UI::WindowsAndMessaging::{MessageBoxW, MB_ICONERROR, MB_OK, SW_SHOWNORMAL};

/// Nullterminiertes UTF-16 für Win32
pub fn wide(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(std::iter::once(0)).collect()
}

fn layout() -> Layout {
    let exe = std::env::current_exe().unwrap_or_default();
    paths::resolve(&exe, &|p| p.exists(), &|k| std::env::var(k).ok())
}

/// Kurzes Protokoll im Datenordner (`logs\tell.log`); bei 1 MB beginnt es neu. Enthält nie diktierten Text.
fn log(home: &Path, line: &str) {
    let dir = home.join("logs");
    let _ = std::fs::create_dir_all(&dir);
    let path = dir.join("tell.log");
    if std::fs::metadata(&path).map(|m| m.len() > 1_000_000).unwrap_or(false) {
        let _ = std::fs::remove_file(&path);
    }
    if let Ok(mut f) = std::fs::OpenOptions::new().create(true).append(true).open(&path) {
        let secs = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0);
        let _ = writeln!(f, "{secs} {line}");
    }
}

/// Eine GUI-Anwendung hat keine Konsole. Sind stdout/stderr nicht umgeleitet, hängt sich Tell für CLI-Befehle an die
/// Konsole des Aufrufers.
fn attach_console() {
    let valid = |h: HANDLE| !h.is_null() && h != INVALID_HANDLE_VALUE;
    // SAFETY: Handles werden nur geprüft und gesetzt; `CONOUT$` bleibt bis zum Prozessende offen.
    unsafe {
        if valid(GetStdHandle(STD_OUTPUT_HANDLE)) || AttachConsole(ATTACH_PARENT_PROCESS) == 0 {
            return;
        }
        let out = CreateFileW(wide("CONOUT$").as_ptr(), GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, std::ptr::null(), OPEN_EXISTING, 0, std::ptr::null_mut());
        if valid(out) {
            SetStdHandle(STD_OUTPUT_HANDLE, out);
            SetStdHandle(STD_ERROR_HANDLE, out);
        }
    }
}

fn cli(args: &[String], layout: &Layout) -> i32 {
    if args[1] == "mcp" {
        // MCP-Clients reichen stdin/stdout als Pipes durch: keine Konsole anhängen, nichts außer JSON-RPC auf stdout
        return crate::mcp::run_cli(&layout.home, &args[2..]);
    }
    attach_console();
    if args[1] == "win-rpc-probe" {
        // Läuft bis zum Ende der Prüfung und schreibt selbst; kein gebündeltes stdout am Ende
        return rpc_probe(args, layout);
    }
    let (code, stdout, stderr) = if args[1] == "win-render-hud" {
        // Offscreen-Bögen der Pille und der Tray-Symbole (Sichtprüfung gegen Tell macOS, ohne Fenster)
        let out = args.get(2).map(std::path::PathBuf::from).unwrap_or_else(|| std::path::PathBuf::from("tell-win-hud-ref"));
        match crate::hud_render::render_all(&out) {
            Ok(files) => (0, files.iter().map(|f| f.display().to_string() + "\n").collect::<String>(), String::new()),
            Err(e) => (1, String::new(), format!("win-render-hud: {e}\n")),
        }
    } else if args[1] == "win-selftest" {
        let (code, text) = selftest::run(layout, args.iter().any(|a| a == "--json"));
        (code, text, String::new())
    } else if args[1] == "win-update" {
        // Headless-Gegenstück zum Menüpunkt „Nach Updates suchen“ (für die E2E-Prüfung und Skripte)
        match crate::feed::explicit(args, crate::feed::OVERRIDES) {
            Err(e) => (2, serde_json::json!({"ok": false, "error": {"code": "feed_locked", "message": e}}).to_string() + "\n", String::new()),
            Ok(source) => match update::check_and_download(source.as_deref(), &crate::updater::Reporter::none()) {
                Ok(c) => {
                    let (state, version) = match c {
                        update::Checked::NotPackaged => ("not_packaged", String::new()),
                        update::Checked::Store => ("store", String::new()),
                        update::Checked::UpToDate(v) => ("up_to_date", v),
                        update::Checked::Downloaded(v) => ("downloaded", v),
                    };
                    let feed = source.clone().unwrap_or_else(update::feed);
                    (0, serde_json::json!({"ok": true, "state": state, "version": version, "feed": feed}).to_string() + "\n", String::new())
                }
                Err(e) => (1, serde_json::json!({"ok": false, "error": {"code": "update_failed", "message": e}}).to_string() + "\n", String::new()),
            },
        }
    } else {
        let mut ctx = tell_core::cli::Ctx::system();
        let home = layout.home.display().to_string();
        ctx.env = Box::new(move |k| if k == "TELL_HOME" { Some(home.clone()) } else { std::env::var(k).ok() });
        // ein mitgeliefertes Modell neben tell.exe (`current/models/…`) zählt wie in der App
        ctx.bundle_dir = Some(layout.exe_dir.clone());
        let out = tell_core::cli::run(args, &ctx);
        (out.code, out.stdout, out.stderr)
    };
    let _ = std::io::stdout().write_all(stdout.as_bytes());
    let _ = std::io::stderr().write_all(stderr.as_bytes());
    code
}

fn fatal(text: &str) -> i32 {
    // SAFETY: nullterminierte Zeichenketten, kein Besitzerfenster.
    unsafe {
        MessageBoxW(std::ptr::null_mut(), wide(text).as_ptr(), wide("Tell").as_ptr(), MB_OK | MB_ICONERROR);
    }
    1
}

struct MissingEngine(String);

impl AsrEngine for MissingEngine {
    fn name(&self) -> String {
        "keine".into()
    }
    fn transcribe(&self, _samples: &[f32], _rate: u32) -> Result<String, AsrError> {
        Err(AsrError::ModelMissing(self.0.clone()))
    }
}

/// Erkennung nach Einstellung `asr-engine`. Fehlt für Cohere etwas, übernimmt Parakeet.
fn load_engine(layout: &Layout, config: &Config) -> Result<SharedEngine, String> {
    let loaded = tell_core::asr::load_service_engine(&selftest::engine_spec(layout, config)).map_err(|e| e.to_string())?;
    if let Some(note) = &loaded.fallback {
        log(&layout.home, note);
    }
    Ok(loaded.engine)
}

/// Stand der geladenen Erkennung, geteilt zwischen Zustell-Thread, Vorab-Erkennung und Status-API
#[derive(Default)]
struct EngineState {
    engine: Option<SharedEngine>,
    name: Option<String>,
    error: Option<String>,
    load_ms: Option<u64>,
}

/// Die geladene Erkennung, auch für die Vorab-Erkennung im Tasten-Thread (`engine == None`, solange sie lädt oder fehlgeschlagen ist)
type EngineSlot = Arc<Mutex<EngineState>>;

fn slot_engine(slot: &EngineSlot) -> Option<SharedEngine> {
    slot.lock().unwrap_or_else(|e| e.into_inner()).engine.clone()
}

/// Ein hängender Erkennungs-Thread hält noch sein Modell: Tell startet neu, sobald keine Aufnahme läuft
static RESTART: AtomicBool = AtomicBool::new(false);
/// Umgebungsvariable des neuen Prozesses: PID des alten, auf dessen Ende er wartet
const RESTART_WAIT: &str = "TELL_RESTART_WAIT";

enum Job {
    Deliver {
        rec: Recording,
        target: Target,
        early: Option<JoinHandle<Early>>,
        clipboard_seq: Option<u32>,
        /// Beim Start angestoßene Fokus-Prüfung (UIA), falls sie beim Loslassen noch nicht beantwortet war
        guard: Option<Receiver<Option<session::UiaField>>>,
        /// Beim Start angestoßene Bildschirm-Texte des Zielfensters
        screen: Option<Receiver<Vec<String>>>,
        _busy: ui::BusyGuard,
    },
    /// Hochgeladene Audiodatei erkennen und in den Verlauf legen
    TranscribeFile { path: std::path::PathBuf, name: String },
    CatchUp { exclude: Vec<String> },
    /// Eine beim Start aus `recover()` gemerkte alte Aufnahme, still im Hintergrund zu erkennen (nie einfügen).
    Recover(String),
    Aborted(String),
    /// Im Verlauf gelöscht: zählt nicht mehr als offenes Diktat
    Forgotten(String),
    /// Der Erststart-Download hat das Modell installiert: Erkennung jetzt laden, ohne Neustart
    ModelInstalled,
}

/// Kurzes Zeitbudget für das Warmup: ein hängender Graph darf den Start nie blockieren.
const WARMUP_BUDGET: Duration = Duration::from_secs(5);

/// Einmaliges Aufwärmen des ONNX-Graphen/Allocators direkt nach dem Laden (0,25 s Stille, über `MIN_DECODE_SAMPLES`),
/// damit das allererste echte Diktat nicht die erste Inferenz-Spitze (~250 ms) bezahlt. Läuft über den Watchdog mit
/// kurzem Zeitbudget; `true` bedeutet, das Warmup hing und die Engine gehört neu geladen.
fn warmup_engine(engine: &SharedEngine, gate: &DecodeGate, home: &Path) -> bool {
    let t0 = std::time::Instant::now();
    let silence = vec![0.0f32; 4_000];
    let dog = Watchdog::new(engine.clone(), WARMUP_BUDGET);
    let _turn = gate.hold();
    let result = dog.transcribe(&silence, session::SAMPLE_RATE);
    drop(_turn);
    match result {
        Ok(_) => {
            log(home, &format!("Warmup bereit in {} ms", t0.elapsed().as_millis()));
            false
        }
        Err(e) => {
            log(home, &format!("Warmup übersprungen: {e}"));
            dog.hung()
        }
    }
}

const MODEL_MISSING_NOTICE: &str = "Das Sprachmodell lädt nicht. Aufnahmen werden gesichert und lassen sich später nachholen.";

/// Erkennung und Einfügen, ein Diktat nach dem anderen. Das Modell wird beim Start geladen und aufgewärmt, damit das erste
/// Diktat nicht wartet; fehlt es, bleibt jede Aufnahme gesichert und lässt sich später nachholen. Jede Erkennung hat eine
/// Zeitgrenze: hängt sie, bleibt die Aufnahme offen, das Modell wird neu geladen und das nächste Diktat läuft normal.
fn delivery_thread(
    jobs: Receiver<Job>,
    layout: Layout,
    slot: EngineSlot,
    gate: Arc<DecodeGate>,
    recovered_ids: Vec<String>,
    startup_pending_ids: Vec<String>,
    live_ids: LiveIds,
    rescue: Arc<crate::rescue::RescueStore>,
    model_downloading: bool,
) {
    let paths = Paths::new(&layout.home);
    let store = RecordingStore::new(paths.recordings());
    let config = Config::load(&paths.config());
    let injector = SafeInjector::new(os::WinOs, config.bool("restore-clipboard"));
    let publish = |engine: &Result<SharedEngine, String>, load_ms: Option<u64>| {
        let mut st = slot.lock().unwrap_or_else(|e| e.into_inner());
        match engine {
            Ok(e) => {
                st.name = Some(e.name());
                st.engine = Some(e.clone());
                st.error = None;
                st.load_ms = load_ms;
            }
            Err(err) => {
                st.engine = None;
                st.name = None;
                st.error = Some(crate::updater::sanitize_detail(err));
                st.load_ms = load_ms;
            }
        }
    };
    let t0 = std::time::Instant::now();
    let mut engine = load_engine(&layout, &config);
    let mut load_ms = t0.elapsed().as_millis() as u64;
    if let Ok(e) = &engine {
        // Warmup vor `engineReady`: erst nach Abschluss (oder Zeitbudget) wird die Engine veröffentlicht.
        if warmup_engine(e, &gate, &layout.home) {
            slot.lock().unwrap_or_else(|e| e.into_inner()).engine = None;
            if stuck_decoders() > 0 {
                log(&layout.home, "Warmup hing, Tell startet neu");
                RESTART.store(true, Ordering::SeqCst);
            }
            engine = Err("Warmup der Erkennung hing".into());
        }
        load_ms = t0.elapsed().as_millis() as u64;
    }
    publish(&engine, Some(load_ms));
    match &engine {
        Ok(e) => log(&layout.home, &format!("Modell bereit in {load_ms} ms ({})", e.name())),
        Err(e) => {
            log(&layout.home, &format!("Modell: {e}"));
            // Beim ersten Start lädt es gerade herunter; das Ende des Downloads meldet sich selbst (`model_setup`)
            if !model_downloading {
                ui::notify(MODEL_MISSING_NOTICE, true);
            }
        }
    }
    let mut recovery: std::collections::VecDeque<String> = recovered_ids.into_iter().collect();
    let mut known_pending: std::collections::HashSet<String> = startup_pending_ids.into_iter().collect();
    loop {
        // Nach jeder alten Aufnahme werden neue Live-Jobs vorgezogen.
        let mut job = match jobs.try_recv() {
            Ok(job) => job,
            Err(std::sync::mpsc::TryRecvError::Empty) => {
                if let Some(id) = recovery.pop_front() {
                    Job::Recover(id)
                } else {
                    match jobs.recv() {
                        Ok(job) => job,
                        Err(_) => break,
                    }
                }
            }
            Err(std::sync::mpsc::TryRecvError::Disconnected) => {
                if let Some(id) = recovery.pop_front() {
                    Job::Recover(id)
                } else {
                    break;
                }
            }
        };
        if let Job::Aborted(id) = job {
            known_pending.insert(id);
            ui::set_pending(known_pending.len());
            continue;
        }
        if let Job::Forgotten(id) = job {
            session::settle_pending(&mut known_pending, store.dir(), &id);
            ui::set_pending(known_pending.len());
            continue;
        }
        if let Job::ModelInstalled = job {
            if engine.is_err() && !RESTART.load(Ordering::SeqCst) {
                let t = std::time::Instant::now();
                // Der alte Fehler („kein Modell“) gilt nicht mehr, sonst zeigte die Oberfläche bis zum Ende des Ladens „fehlt“
                slot.lock().unwrap_or_else(|e| e.into_inner()).error = None;
                engine = load_engine(&layout, &Config::load(&paths.config()));
                // Wie beim Start: erst aufwärmen, dann veröffentlichen, damit das erste Diktat nicht die erste Inferenz bezahlt
                if let Ok(e) = &engine {
                    if warmup_engine(e, &gate, &layout.home) {
                        if stuck_decoders() > 0 {
                            log(&layout.home, "Warmup nach Download hing, Tell startet neu");
                            RESTART.store(true, Ordering::SeqCst);
                        }
                        engine = Err("Warmup der Erkennung hing".into());
                    }
                }
                publish(&engine, Some(t.elapsed().as_millis() as u64));
                match &engine {
                    Ok(e) => {
                        log(&layout.home, &format!("Modell nach Download bereit ({})", e.name()));
                        ui::notify("Das Sprachmodell ist bereit. Du kannst jetzt diktieren.", false);
                    }
                    Err(e) => {
                        log(&layout.home, &format!("Modell nach Download: {e}"));
                        ui::notify(MODEL_MISSING_NOTICE, true);
                    }
                }
            }
            continue;
        }
        if let Job::CatchUp { exclude } = &mut job {
            for id in live_ids.lock().unwrap_or_else(|e| e.into_inner()).iter() {
                if !exclude.contains(id) {
                    exclude.push(id.clone());
                }
            }
        }
        let live_job_id = if let Job::Deliver { rec, .. } = &job {
            known_pending.insert(rec.id.clone());
            Some(rec.id.clone())
        } else {
            None
        };
        let _recovery = live_job_id.is_none().then(ui::BusyGuard::recovery);
        if engine.is_err() && !RESTART.load(Ordering::SeqCst) {
            let t = std::time::Instant::now();
            engine = load_engine(&layout, &Config::load(&paths.config()));
            publish(&engine, Some(t.elapsed().as_millis() as u64));
        }
        let asr: SharedEngine = match &engine {
            Ok(e) => e.clone(),
            Err(e) => Arc::new(MissingEngine(e.clone())),
        };
        let Some(hung) = guarded_delivery_job(job, &store, &layout, asr, &gate, &injector, &mut known_pending, &live_ids, &rescue) else {
            if let Some(id) = &live_job_id {
                live_ids.lock().unwrap_or_else(|e| e.into_inner()).remove(id);
            }
            ui::set_pending(known_pending.len());
            continue;
        };
        if let Some(id) = &live_job_id {
            live_ids.lock().unwrap_or_else(|e| e.into_inner()).remove(id);
        }
        if hung {
            // Der hängende Thread läuft im Hintergrund weiter; sein Ergebnis wird nie eingefügt.
            slot.lock().unwrap_or_else(|e| e.into_inner()).engine = None;
            if stuck_decoders() > 0 {
                log(&layout.home, &format!("Erkennung hing ({} Thread(s) hängen noch), Tell startet neu", stuck_decoders()));
                RESTART.store(true, Ordering::SeqCst);
                engine = Err("Tell startet nach einer hängenden Erkennung neu".into());
            } else {
                log(&layout.home, "Erkennung hing, Modell wird neu geladen");
                let t = std::time::Instant::now();
                engine = load_engine(&layout, &Config::load(&paths.config()));
                publish(&engine, Some(t.elapsed().as_millis() as u64));
            }
        }
        ui::set_pending(known_pending.len());
    }
}

/// Kapselt einen Zustell-Job in `catch_unwind`, damit ein Panic nur diesen Job beendet und der Zähler (`BusyGuard`)
/// sofort freigegeben wird; `None` bedeutet abgebrochen, das nächste Diktat läuft weiter.
#[allow(clippy::too_many_arguments)]
fn guarded_delivery_job(
    job: Job,
    store: &RecordingStore,
    layout: &Layout,
    asr: SharedEngine,
    gate: &Arc<DecodeGate>,
    injector: &SafeInjector<os::WinOs>,
    known_pending: &mut std::collections::HashSet<String>,
    live_ids: &LiveIds,
    rescue: &crate::rescue::RescueStore,
) -> Option<bool> {
    match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| process_delivery_job(job, store, layout, asr, gate, injector, known_pending, live_ids, rescue))) {
        Ok(hung) => Some(hung),
        Err(payload) => {
            let reason = payload.downcast_ref::<&str>().copied().or_else(|| payload.downcast_ref::<String>().map(String::as_str)).unwrap_or("Panic");
            log(&layout.home, &format!("Zustellung abgebrochen ({reason}); Aufnahme bleibt gesichert"));
            None
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn process_delivery_job(
    job: Job,
    store: &RecordingStore,
    layout: &Layout,
    asr: SharedEngine,
    gate: &Arc<DecodeGate>,
    injector: &SafeInjector<os::WinOs>,
    known_pending: &mut std::collections::HashSet<String>,
    live_ids: &LiveIds,
    rescue: &crate::rescue::RescueStore,
) -> bool {
    match job {
        Job::Deliver { rec, target, early, clipboard_seq, guard, screen, _busy } => {
            // Fokus-Prüfung vom Start noch offen (sehr kurzes Diktat): jetzt abwarten, fail-closed
            if let Some(rx) = guard {
                let uia = rx.recv_timeout(uia::FOCUS_TIMEOUT).ok().flatten().map(session::UiaProbe::Field).unwrap_or(session::UiaProbe::Failed);
                let probe = session::FieldProbe { secure_desktop: Some(false), excluded: false, win32_password: false, uia };
                if let Some(lock) = session::secure_lock(&probe) {
                    drop(early);
                    session::forget_recording(store.dir(), &rec.id);
                    known_pending.remove(&rec.id);
                    ui::warn(lock.notice(), true);
                    return false;
                }
            }
            // EXE-Pfad früh (vor der Erkennung) festhalten; die Metadatendatei wird erst nach der zeitkritischen
            // Zustellung geschrieben.
            let target_exe = if injector.is_password_target(target) { None } else { capture_target_exe(target) };
            let terms = os::collect_screen_terms(screen, Duration::from_millis(150));
            let ctx = session::DictationContext::for_app(&layout.home, target_exe.as_deref(), terms);
            if let Some(seq) = clipboard_seq {
                injector.remember_clipboard_sequence(seq);
            } else {
                injector.clear_clipboard_sequence();
            }
            let (report, hung) =
                session::deliver_guarded_with(store, &layout.home, &rec, asr, early, session::PATIENCE, gate, injector, target, &ctx);
            session::settle_pending(known_pending, store.dir(), &rec.id);
            let late_password = report.notice.as_deref() == Some(crate::insert::LATE_PASSWORD_FIELD_NOTICE);
            // Inkognito: Verlauf ist schon gelöscht, keine Metadaten neu anlegen
            if !late_password && !ctx.incognito {
                write_target_meta(store, &rec.id, target_exe.as_deref(), report.literal.as_deref(), ctx.profile.as_deref());
            }
            // Inkognito nie auf die Rettungskarte (zusätzlich zu `deliver_with`, das die Ursache schon löscht)
            if !ctx.incognito {
                session::offer_rescue(rescue, &report, &rec.id, target, ctx.incognito);
            }
            // Angekommen: kurz beobachten, ob der Nutzer im Feld korrigiert, und daraus lernen
            if report.notice.is_none() && !ctx.incognito && !late_password {
                if let Some(text) = &report.text {
                    spawn_learn_watch(layout.home.clone(), rec.id.clone(), text.clone(), target);
                }
            } else {
                // Jedes neue Diktat beendet einen laufenden Beobachter des vorigen
                LEARN_GENERATION.fetch_add(1, Ordering::SeqCst);
            }
            match (&report.notice, &report.text) {
                (Some(n), _) => {
                    log(&layout.home, &format!("{}: {n}", rec.id));
                    ui::warn(n, true);
                }
                // Der Apfel-Treffer bestätigt allein: Pfeil fliegt ein, „Eingefügt“
                (None, Some(_)) => ui::delivered("Eingefügt"),
                (None, None) => {}
            }
            // Icon erst nach dem Einfügen holen: das Diktat wartet nie auf GDI
            if let Some(exe) = target_exe {
                let _ = crate::app_icons::icon_for_exe(&crate::app_icons::AppIconCache::new(&layout.home), &exe);
            }
            hung
        }
        Job::CatchUp { exclude } => {
            injector.clear_clipboard_sequence();
            // Älteste zuerst; Aufnahmen, an denen die Erkennung schon einmal hing, zuletzt. Zeitgrenze je Stück, unter
            // dem Tor. Laufende/eingereihte Live-IDs sind ausgeschlossen; die Zwischenablage wird erst am Ende genau
            // einmal mit dem neuesten erfolgreichen Text befüllt.
            let dog = Arc::new(Watchdog::new(asr, session::PATIENCE));
            let guarded = Gated::new(&*dog, gate);
            let mut todo = store.pending();
            todo.reverse();
            todo.sort_by_key(|p| p.quarantined);
            for p in &todo {
                known_pending.insert(p.id.clone());
            }
            let (mut done, mut newest_text) = (0usize, None::<String>);
            for p in &todo {
                if exclude.contains(&p.id) {
                    continue;
                }
                if dog.hung() {
                    break; // der Rest bleibt offen
                }
                // Bis dieses Stück fertig ist, lehnt der Verlauf das Löschen ab
                let Some(_claim) = session::Claim::take(live_ids, &p.id) else { continue };
                let Ok(rec) = store.open(p) else {
                    session::settle_pending(known_pending, store.dir(), &p.id); // inzwischen gelöscht
                    continue;
                };
                let report = session::deliver(store, &layout.home, &rec, &guarded, injector, Target::StoreOnlyNoClipboard);
                session::settle_pending(known_pending, store.dir(), &rec.id);
                if let Some(text) = report.text.clone() {
                    done += 1;
                    newest_text = Some(text);
                }
            }
            let newest_on_clipboard = newest_text.as_deref().is_some_and(|text| injector.copy_text(text));
            let notice = session::catch_up_notice(done, known_pending.len(), newest_on_clipboard);
            if done > 0 && !newest_on_clipboard {
                log(&layout.home, "Nachholen: Zwischenablage nicht erreichbar");
            }
            ui::notify_tray(notice);
            dog.hung()
        }
        Job::TranscribeFile { path, name } => {
            // Die Upload-Kopie verschwindet in jedem Fall, auch wenn Erkennung oder Dekodierung in Panik geraten
            let upload = session::TempFile::new(path);
            let dog = Arc::new(Watchdog::new(asr, session::PATIENCE.max(Duration::from_secs(600))));
            let guarded = Gated::new(&*dog, gate);
            let result =
                media_decode::decode(upload.path()).and_then(|samples| session::transcribe_samples(store, &layout.home, &samples, &guarded, &name));
            drop(upload);
            match result {
                Ok((id, _)) => {
                    log(&layout.home, &format!("Datei transkribiert: {id}"));
                    ui::notify("Datei transkribiert – im Verlauf", false);
                }
                Err(e) => {
                    log(&layout.home, &format!("Datei-Transkription: {e}"));
                    ui::notify("Datei nicht transkribiert", true);
                }
            }
            dog.hung()
        }
        Job::Aborted(_) => unreachable!("Abbrüche werden vor der Erkennung gezählt"),
        Job::Forgotten(_) => unreachable!("Gelöschtes wird vor der Erkennung abgezogen"),
        Job::ModelInstalled => unreachable!("Modell-Neuladen läuft vor der Erkennung"),
        Job::Recover(id) => {
            let Some(p) = store.pending().into_iter().find(|p| p.id == id && p.auto_recover()) else {
                return false;
            };
            let Ok(rec) = store.open(&p) else { return false };
            let dog = Arc::new(Watchdog::new(asr, session::PATIENCE));
            let guarded = Gated::new(&*dog, gate);
            let post = |raw: &str| session::finish_text(&layout.home, raw);
            match store.transcribe_only(&rec, &guarded, &post) {
                Ok(_) => log(&layout.home, &format!("Unterbrochenes Diktat wiederhergestellt: {id}")),
                Err(e) => log(&layout.home, &format!("Unterbrochenes Diktat {id} nicht wiederhergestellt: {e}")),
            }
            dog.hung()
        }
    }
}

/// Anzeigename aus dem EXE-Pfad: Dateiname ohne `.exe`, Schreibweise wie auf der Platte (`Slack`, `Code`, `chrome`)
fn app_name(exe: &str) -> Option<String> {
    let file = exe.rsplit(['\\', '/']).next().unwrap_or("").trim();
    let stem = if file.to_ascii_lowercase().ends_with(".exe") { &file[..file.len() - 4] } else { file };
    (!stem.is_empty()).then(|| stem.to_string())
}

/// Ziel-EXE früh am Jobbeginn erfassen, bevor das Fenster verschwinden kann; nur der Pfad, kein Dateizugriff.
fn capture_target_exe(target: Target) -> Option<String> {
    let Target::Window(hwnd) = target else { return None };
    os::window_exe(hwnd)
}

/// Ziel-App eines Diktats nach der zeitkritischen Zustellung neben der Aufnahme ablegen (`<id>.meta.json`), für
/// Verlauf, Strg+K und App-Icon. Schlägt es fehl, geht nur die App-Angabe verloren, nie das Diktat.
fn write_target_meta(store: &RecordingStore, id: &str, exe: Option<&str>, literal: Option<&str>, profile: Option<&str>) {
    if exe.is_none() && literal.is_none() && profile.is_none() {
        return;
    }
    let mut meta = serde_json::json!({});
    if let Some(exe) = exe {
        meta["app"] = serde_json::json!(app_name(exe));
        meta["exe"] = serde_json::json!(exe);
    }
    if let Some(l) = literal {
        meta["literal"] = serde_json::json!(l);
    }
    if let Some(p) = profile {
        meta["profile"] = serde_json::json!(p);
    }
    let _ = tell_core::fsutil::write_atomic(&store.dir().join(format!("{id}.meta.json")), meta.to_string().as_bytes());
}

/// Generation des Lern-Beobachters: nur der jüngste läuft, jeder ältere endet bei seinem nächsten Blick
static LEARN_GENERATION: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

/// Nach dem Einfügen das Feld beobachten (UIA, alle 400 ms, höchstens `LEARN_WINDOW_MS`): korrigiert der Nutzer und hält
/// inne, wird gelernt und „Gelernt: X → Y“ gezeigt (Rückgängig in der Pille und im Verlauf). Jeder Blick prüft die Einstellungen frisch
/// (Auto-Lernen aus oder Inkognito an beendet sofort), dazu Sicheren Desktop, ausgeschlossene Apps und Passwortfelder, und
/// liest den Feldtext in einem UIA-Zug nur aus einem Eingabefeld des Zielprozesses. Ein neues Diktat beendet den alten
/// Beobachter.
fn spawn_learn_watch(home: std::path::PathBuf, id: String, inserted: String, target: Target) {
    let generation = LEARN_GENERATION.fetch_add(1, Ordering::SeqCst) + 1;
    let learning = |cfg: &Config| cfg.bool("auto-learn") && !cfg.bool("incognito");
    if !learning(&Config::load(&Paths::new(&home).config())) {
        return;
    }
    let Target::Window(window) = target else { return };
    let mut pid = 0u32;
    // SAFETY: reine Abfrage des Fenster-Prozesses.
    unsafe { windows_sys::Win32::UI::WindowsAndMessaging::GetWindowThreadProcessId(window as _, &mut pid) };
    if pid == 0 {
        return;
    }
    let _ = std::thread::Builder::new().name("tell-learn-watch".into()).spawn(move || {
        let mut watch = session::LearnWatch::new(&inserted, crate::rescue::now_ms());
        loop {
            std::thread::sleep(Duration::from_millis(400));
            if LEARN_GENERATION.load(Ordering::SeqCst) != generation {
                return; // ein neueres Diktat beobachtet jetzt
            }
            let cfg = Config::load(&Paths::new(&home).config());
            if !learning(&cfg) {
                return;
            }
            let field = if os::is_secure_context(&cfg) { None } else { uia::focused_text_in(Some(pid), Duration::from_millis(300)) };
            match watch.observe(field.as_deref(), crate::rescue::now_ms()) {
                session::WatchStep::Watch => continue,
                session::WatchStep::Done(None) => return,
                session::WatchStep::Done(Some(corrected)) => {
                    if LEARN_GENERATION.load(Ordering::SeqCst) != generation {
                        return;
                    }
                    let store = RecordingStore::new(Paths::new(&home).recordings());
                    let raw = store.dictation_text(Some(&id)).map(|(_, raw, _)| raw).filter(|r| !r.trim().is_empty()).unwrap_or_else(|| inserted.clone());
                    let learned = session::learn_from_correction(&home, &raw, &inserted, &corrected);
                    if let Some(label) = session::learned_label(&learned.pairs) {
                        log(&home, &format!("Auto-Lernen: {} Paar(e)", learned.pairs.len()));
                        match learned.undo_action() {
                            Some(undo) => ui::notify_action(&label, false, undo, Duration::from_secs_f64(crate::hud::NOTICE_MAX)),
                            None => ui::notify(&label, false),
                        }
                    }
                    return;
                }
            }
        }
    });
}

/// Text in `target` (sonst das aktive Fenster) einfügen: Rettungskarte und Strg+Alt+V. Nie in Passwortfelder,
/// ausgeschlossene Apps oder Tell selbst.
fn insert_into(home: &Path, text: &str, target: Option<isize>) -> Result<(), crate::server::RpcError> {
    use windows_sys::Win32::UI::WindowsAndMessaging::{GetForegroundWindow, IsWindow, SetForegroundWindow};
    let refuse = |m: &str| Err(crate::server::RpcError(409, m.to_string()));
    let cfg = Config::load(&Paths::new(home).config());
    // SAFETY: reine Fensterabfragen; `SetForegroundWindow` darf Tell, solange sein Fenster vorn ist (Klick im Verlauf).
    let window = unsafe {
        match target.filter(|w| IsWindow(*w as _) != 0) {
            Some(w) => {
                if GetForegroundWindow() as isize != w {
                    SetForegroundWindow(w as _);
                    for _ in 0..25 {
                        if GetForegroundWindow() as isize == w {
                            break;
                        }
                        std::thread::sleep(Duration::from_millis(20));
                    }
                }
                GetForegroundWindow() as isize
            }
            None => GetForegroundWindow() as isize,
        }
    };
    if window == 0 || target.is_some_and(|w| w != window) {
        return refuse("Zielfenster nicht erreichbar – Kopieren nutzen");
    }
    let mut pid = 0u32;
    // SAFETY: Abfrage des Fenster-Prozesses.
    unsafe { windows_sys::Win32::UI::WindowsAndMessaging::GetWindowThreadProcessId(window as _, &mut pid) };
    if pid == std::process::id() {
        return refuse("Kein Zielfenster – Kopieren nutzen");
    }
    if let Some(lock) = os::secure_context_reason(Some(window), &cfg) {
        return refuse(lock.notice());
    }
    let injector = SafeInjector::new(os::WinOs, cfg.bool("restore-clipboard"));
    injector.arm(Target::Window(window));
    use tell_core::platform::TextInjector as _;
    injector.insert(text).map_err(|e| crate::server::RpcError(409, e.to_string()))?;
    match injector.take_outcome() {
        Some(crate::insert::Outcome::Typed | crate::insert::Outcome::Pasted) => Ok(()),
        Some(other) => refuse(other.notice().unwrap_or("Nicht eingefügt")),
        None => refuse("Nicht eingefügt"),
    }
}

/// Globales Strg+Alt+V: Rettungskarte (sonst letztes Diktat) ins aktive Fenster
fn paste_hotkey_thread(home: std::path::PathBuf, rescue: Arc<crate::rescue::RescueStore>) {
    use windows_sys::Win32::UI::Input::KeyboardAndMouse::{RegisterHotKey, MOD_ALT, MOD_CONTROL, MOD_NOREPEAT};
    use windows_sys::Win32::UI::WindowsAndMessaging::{GetMessageW, MSG, WM_HOTKEY};
    const PASTE_ID: i32 = 0x7E11;
    // SAFETY: Hotkey an die Nachrichtenschlange dieses Threads; er lebt bis Prozessende.
    if unsafe { RegisterHotKey(std::ptr::null_mut(), PASTE_ID, MOD_CONTROL | MOD_ALT | MOD_NOREPEAT, u32::from(b'V')) } == 0 {
        log(&home, "Strg+Alt+V ist schon belegt");
        return;
    }
    // SAFETY: `msg` ist ein gültiger Puffer; GetMessageW blockiert nur diesen Thread.
    let mut msg: MSG = unsafe { std::mem::zeroed() };
    while unsafe { GetMessageW(&mut msg, std::ptr::null_mut(), 0, 0) } > 0 {
        if msg.message != WM_HOTKEY || msg.wParam as i32 != PASTE_ID {
            continue;
        }
        // Ziel ist das gerade aktive Fenster, nie das ursprüngliche der Karte
        paste_last(&home, &rescue, InsertVia::GlobalHotkey, None);
    }
}

/// Rettungskarte (sonst letztes Diktat) einfügen wie Strg+Alt+V: ins aktive Fenster oder, aus dem Tray, in `window`
fn paste_last(home: &Path, rescue: &crate::rescue::RescueStore, via: InsertVia, window: Option<isize>) {
    let recordings = Paths::new(home).recordings();
    match crate::server::insert_last(rescue, &recordings, via, &|text, _| insert_into(home, text, window)) {
        Ok(_) => ui::delivered("Eingefügt"),
        Err(e) => ui::warn(&e.1, true),
    }
}

/// Das Fenster, in dem man vor dem Klick ins Tray gearbeitet hat: das oberste sichtbare App-Fenster (Z-Reihenfolge wie
/// Alt+Tab). Tray-Menü und Taskleiste nehmen selbst kurz den Vordergrund; Desktop und minimierte Fenster zählen nicht.
fn app_window_before_tray() -> Option<isize> {
    use windows_sys::Win32::UI::WindowsAndMessaging::{GetClassNameW, IsIconic};
    crate::coding_agent::z_order().into_iter().map(|(h, _)| h).find(|&h| {
        let mut class = [0u16; 64];
        // SAFETY: reine Abfragen; der Puffer fasst 64 Zeichen.
        let (iconic, n) = unsafe { (IsIconic(h as _) != 0, GetClassNameW(h as _, class.as_mut_ptr(), class.len() as i32).max(0) as usize) };
        !iconic && !matches!(String::from_utf16_lossy(&class[..n]).as_str(), "Progman" | "WorkerW" | "Shell_TrayWnd" | "Shell_SecondaryTrayWnd")
    })
}

/// Punkte des Tray-Menüs (UI-Thread: alles, was wartet oder Geräte fragt, läuft in einem eigenen Thread)
fn on_tray(event: ui::TrayEvent, layout: &Layout, jobs: &Sender<Job>, rescue: &Arc<crate::rescue::RescueStore>) {
    match event {
        ui::TrayEvent::Menu(action) => on_menu(action, layout, jobs),
        ui::TrayEvent::PasteLast => {
            let (home, rescue) = (layout.home.clone(), rescue.clone());
            std::thread::spawn(move || {
                // Menü erst ganz zu, dann das Fenster davor zurück nach vorn
                std::thread::sleep(Duration::from_millis(120));
                match app_window_before_tray() {
                    Some(window) => paste_last(&home, &rescue, InsertVia::Tray, Some(window)),
                    None => ui::warn("Kein Zielfenster – Kopieren nutzen", true),
                }
            });
        }
        ui::TrayEvent::OpenSettings => ui::open_app_at("#/einstellungen/allgemein"),
        ui::TrayEvent::PickMic(id) => {
            let home = layout.home.clone();
            std::thread::spawn(move || {
                let mut cfg = Config::load(&Paths::new(&home).config());
                if let Err(e) = cfg.set("mic", &id) {
                    log(&home, &format!("Mikrofon {id}: {e}"));
                }
                refresh_tray_menu(&home);
            });
        }
        ui::TrayEvent::RecordVideo => {
            std::thread::spawn(video_clip::toggle);
        }
    }
}

/// Mikrofone und gewähltes Mikrofon für das Tray-Menü (wirkt beim nächsten Öffnen)
fn refresh_tray_menu(home: &Path) {
    let mic = Config::load(&Paths::new(home).config()).string("mic");
    let mics = audio::list_mics().unwrap_or_default().into_iter().map(|m| (m.id, m.name)).collect();
    ui::set_tray_menu(ui::TrayMenu { status: String::new(), mics, mic });
}

/// Knopf eines Hinweises in der Pille (UI-Thread)
fn on_pill_action(home: &Path, id: &str) {
    match id {
        id if session::is_undo_learned_action(id) => {
            let (home, id) = (home.to_path_buf(), id.to_string());
            std::thread::spawn(move || {
                let undone = session::undo_last_learned_if(&home, &id);
                ui::notify(if undone.is_empty() { "Nichts mehr zurückzunehmen." } else { "Rückgängig gemacht" }, false);
            });
        }
        crate::coding_agent::OPEN_ACTION => ui::open_app_at("#/clips"),
        other => log(home, &format!("Unbekannte Pillen-Handlung {other}")),
    }
}

/// Leiser Call-Hinweis: im Leerlauf alle 10 s, bei offenem Call/Kandidaten alle 3 s die vorgefilterten Hauptfenster
/// lesen (nie Fokus nehmen, nie ein Fenster zeigen). Läuft ein Meeting, ruht die Erkennung; die Oberfläche fragt den
/// Hinweis über `GET /api/meetings` (`detectedCall`) ab.
fn call_watch_thread(meetings: Arc<crate::extensions::MeetingsExtension>) {
    let mut watcher = crate::calls::CallWatcher::default();
    let mut interval = crate::calls::POLL_IDLE;
    loop {
        std::thread::sleep(interval);
        if meetings.is_active() {
            meetings.poll_calls(&mut watcher, &[]);
            interval = crate::calls::POLL_IDLE;
            continue;
        }
        let windows = crate::calls::enumerate_top_windows();
        let has_candidates = !windows.is_empty();
        meetings.poll_calls(&mut watcher, &windows);
        interval = watcher.next_poll_interval(has_candidates);
    }
}

/// Tastencodes, deren physischer Zustand „Kombination wird noch gehalten“ belegt. Maustasten zählen hier nicht: der Hook
/// schluckt sie, `GetAsyncKeyState` sieht sie darum nie gedrückt (dafür `still_held`).
fn held_vks(chord: &Chord) -> Vec<u16> {
    chord
        .tokens()
        .iter()
        .filter(|t| !tell_core::platform::chord::is_mouse_button(t))
        .filter_map(|t| match t.as_str() {
            "ctrl" => Some(0x11),
            "alt" => Some(0x12),
            "shift" => Some(0x10),
            "super" => None,
            other => vk_for(other),
        })
        .collect()
}

/// Liegt die Eingabe gerade auf dem normalen Desktop? Auf dem sicheren Desktop (UAC-Abfrage, Sperrbildschirm) sieht kein
/// Hook ein Loslassen; dort gilt eine gehaltene Maustaste als losgelassen.
fn input_desktop_is_ours() -> bool {
    use windows_sys::Win32::System::StationsAndDesktops::{CloseDesktop, OpenInputDesktop, DESKTOP_READOBJECTS};
    // SAFETY: Handle wird nur geprüft und sofort geschlossen.
    unsafe {
        let desk = OpenInputDesktop(0, 0, DESKTOP_READOBJECTS);
        if desk.is_null() {
            return false;
        }
        CloseDesktop(desk);
        true
    }
}

/// Wird die Diktat-Kombination noch gehalten? Tasten über `GetAsyncKeyState`, Maustasten über den Hook-Zustand.
fn still_held(chord: Option<&Chord>, vks: &[u16]) -> bool {
    let keys = vks.is_empty() || os::WinOs::keys_down(vks);
    let mouse = match chord.and_then(|c| c.key()).filter(|k| tell_core::platform::chord::is_mouse_button(k)) {
        Some(button) => tell_core::platform::windows::mouse_button_held(button) && input_desktop_is_ours(),
        None => true,
    };
    keys && mouse
}

/// Neuer Prozess, der auf das Ende dieses wartet; danach endet dieser (siehe `main`)
fn restart(home: &Path) {
    let spawned = std::env::current_exe().and_then(|exe| std::process::Command::new(exe).env(RESTART_WAIT, std::process::id().to_string()).spawn());
    match spawned {
        Ok(_) => {
            log(home, "Neustart nach hängender Erkennung");
            ui::quit();
        }
        Err(e) => {
            log(home, &format!("Neustart nicht möglich: {e}"));
            ui::notify("Erkennung hängt – Tell neu starten", true);
        }
    }
}

/// Der neue Prozess nach `restart`: warten, bis der alte samt hängendem Thread weg ist (höchstens 15 s)
fn wait_for_previous() {
    let Some(pid) = std::env::var(RESTART_WAIT).ok().and_then(|p| p.parse::<u32>().ok()) else { return };
    std::env::remove_var(RESTART_WAIT); // noch vor weiteren Threads
    const SYNCHRONIZE: u32 = 0x0010_0000;
    // SAFETY: Handle wird nur hier benutzt und geschlossen.
    unsafe {
        let h = OpenProcess(SYNCHRONIZE, 0, pid);
        if !h.is_null() {
            WaitForSingleObject(h, 15_000);
            CloseHandle(h);
        }
    }
}

fn hotkey_thread(layout: Layout, jobs: Sender<Job>, slot: EngineSlot, gate: Arc<DecodeGate>, live_ids: LiveIds) {
    let paths = Paths::new(&layout.home);
    let config = Config::load(&paths.config());
    // Tray-Modus: der ungenutzte zweite Hotkey-Kanal bleibt geschlossen.
    let mut hotkey = WindowsHotkey::tray();
    let mut chords: Vec<(TriggerId, Chord)> = Vec::new();
    for (id, key) in [(TriggerId::Primary, "trigger.primary"), (TriggerId::Secondary, "trigger.secondary"), (TriggerId::Appshot, "trigger.appshot")] {
        let value = config.string(key);
        if value.is_empty() {
            continue;
        }
        match Chord::parse(&value).map_err(|e| e.to_string()).and_then(|c| hotkey.register(id, &c).map(|_| c).map_err(|e| e.to_string())) {
            Ok(c) => chords.push((id, c)),
            Err(e) => {
                log(&layout.home, &format!("Taste {value}: {e}"));
                ui::notify(&format!("Taste „{value}“ belegt"), true);
            }
        }
    }
    let Some(events) = hotkey.trigger_events() else { return };
    let home = layout.home.clone();
    let prefs = Box::new(move || {
        let c = Config::load(&Paths::new(&home).config());
        (c.string("mic"), c.bool("avoid-bluetooth-mic"), c.int("pre-roll"))
    });
    let source: session::EngineSource = Arc::new(move || slot_engine(&slot));
    // App-Shot: dieselbe Erkennung und dasselbe Tor für die Sprachnotiz zum Bild
    let (appshot_engine, appshot_gate) = (source.clone(), gate.clone());
    // Laufende Sprachnotiz zum App-Shot: Bindung und Sitzungsmarke vom Start (verspätete Notizen erreichen nie ein anderes Bild)
    let mut appshot_voice: Option<(RecordingBinding, u64)> = None;
    let mut session = Session::new(RecordingStore::new(paths.recordings()), audio::WasapiMic::new(prefs)).with_early(source, gate);
    // Wie die Taste startet und stoppt (auto/toggle/hold); die Sitzung folgt nur den Aktionen der Maschine.
    let mut activation = ActivationEngine::new(config.activation_mode());
    let mut clock = TickClock::default();
    let mut active: Option<(RecordingBinding, Target)> = None;
    // UIA-Fokusprüfung der laufenden Aufnahme (asynchron, fail-closed) und die angestoßenen Bildschirm-Texte
    let mut pending_probe: Option<(RecordingBinding, Receiver<Option<session::UiaField>>, std::time::Instant)> = None;
    let mut pending_screen: Option<Receiver<Vec<String>>> = None;
    let active_shared: Arc<Mutex<Option<RecordingBinding>>> = Arc::new(Mutex::new(None));
    let cancel_pending: Arc<Mutex<Option<RecordingBinding>>> = Arc::new(Mutex::new(None));
    let mut ticks = 0u32;
    // Schloss an der Pille: steht, solange die Maschine freihändig eingerastet ist (Auto nach kurzem Tippen, Umschalten)
    let mut latched_shown = false;
    let config_path = paths.config();
    let config_stamp = |p: &Path| std::fs::metadata(p).ok().map(|m| (m.modified().ok(), m.len()));
    let mut last_config_stamp = config_stamp(&config_path);
    {
        let active_shared = active_shared.clone();
        let cancel_pending = cancel_pending.clone();
        ui::set_cancel_handler(Arc::new(move || {
            // Das × der Pille ist an genau die laufende `RecordingBinding` gebunden, nie ein globales Flag.
            let current = *active_shared.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(binding) = current {
                *cancel_pending.lock().unwrap_or_else(|e| e.into_inner()) = Some(binding);
            }
        }));
    }

    let release = |session: &mut Session<audio::WasapiMic>,
                   active: &mut Option<(RecordingBinding, Target)>,
                   active_shared: &Arc<Mutex<Option<RecordingBinding>>>,
                   held: Option<Duration>,
                   guard: Option<Receiver<Option<session::UiaField>>>,
                   screen: Option<Receiver<Vec<String>>>| {
        let Some((binding, target)) = active.take() else { return };
        *active_shared.lock().unwrap_or_else(|e| e.into_inner()) = None;
        WindowsHotkey::end_recording(binding.recording_id);
        ui::set_recording(false);
        let released = session.release_bound_at(binding, held);
        if let Released::ReadyWithWarning(_, warning) = &released {
            ui::notify(warning, true);
        }
        match released {
            Released::Idle | Released::TooShort => {}
            Released::NoAudio => {
                log(&layout.home, session::NO_AUDIO_NOTICE);
                ui::notify(session::NO_AUDIO_NOTICE, true);
            }
            Released::Ready(rec) | Released::ReadyWithWarning(rec, _) => {
                // Clipboard-Sequenznummer beim Loslassen merken: eine Nutzer-Kopie während der Erkennung bleibt unberührt.
                let clipboard_seq = os::clipboard_sequence();
                live_ids.lock().unwrap_or_else(|e| e.into_inner()).insert(rec.id.clone());
                let _ = jobs.send(Job::Deliver {
                    rec,
                    target,
                    early: session.take_early(),
                    clipboard_seq: Some(clipboard_seq),
                    guard,
                    screen,
                    _busy: ui::BusyGuard::new(),
                });
            }
            Released::Failed(e) => {
                log(&layout.home, &e);
                if e.contains(session::NO_AUDIO_NOTICE) {
                    // Verworfene Leer-Aufnahme: keine Wiederherstellung versprechen.
                    ui::notify(&e, true);
                } else {
                    ui::notify("Aufnahme gesichert – Rettung beim Start", true);
                }
            }
        }
    };

    // Sprachnotiz beenden: Hook-Bindung und Pille immer freigeben; `deliver` erkennt und hängt sie an den App-Shot an,
    // sonst wird sie verworfen (Overlay schon zu)
    let end_appshot_voice = |session: &mut Session<audio::WasapiMic>, slot: &mut Option<(RecordingBinding, u64)>, deliver: bool| {
        let Some((binding, token)) = slot.take() else { return };
        WindowsHotkey::end_recording(binding.recording_id);
        ui::set_recording(false);
        if !deliver {
            session.cancel_bound(binding);
            return;
        }
        if let Released::Ready(rec) | Released::ReadyWithWarning(rec, _) = session.release_bound_at(binding, None) {
            let (engine, gate, home, dir) = (appshot_engine.clone(), appshot_gate.clone(), layout.home.clone(), paths.recordings());
            std::thread::spawn(move || {
                let Some(asr) = engine() else {
                    ui::notify("Die Erkennung lädt noch. Die Notiz ist im Verlauf gesichert.", false);
                    return;
                };
                let dog = Watchdog::new(asr, session::PATIENCE);
                let injector = SafeInjector::new(os::WinOs, false);
                let report = session::deliver(&RecordingStore::new(dir), &home, &rec, &Gated::new(&dog, &gate), &injector, Target::StoreOnlyNoClipboard);
                if let Some(text) = report.text {
                    crate::appshot::voice(&home, token, text);
                }
            });
        }
    };

    loop {
        let mut actions: Vec<Action> = Vec::new();
        let mut press: Option<WindowsHotkeyEvent> = None;
        let mut tick = false;
        if let Some(binding) = cancel_pending.lock().unwrap_or_else(|e| e.into_inner()).take() {
            if active.is_some_and(|(b, _)| b == binding) {
                // × der Pille: Maschine zurück auf Ruhe, sonst stoppte das spätere Loslassen eine Zombie-Aufnahme
                let _ = activation.abort();
                actions.push(Action::Cancel { binding: Binding { trigger: binding.trigger_id, id: binding.recording_id }, kind: CancelKind::External });
            }
        }
        match events.recv_timeout(Duration::from_millis(100)) {
            Ok(ev) if ev.trigger == TriggerId::Appshot => {
                let token = if ev.pressed { crate::appshot::voice_token() } else { None };
                if let Some(token) = token {
                    // Overlay offen: die App-Shot-Taste ist Sprechtaste für die Notiz zum Bild
                    let binding = RecordingBinding::new(ev.trigger, ev.recording_id);
                    if active.is_none() && appshot_voice.is_none() && !session.is_recording() && session.press_bound(binding).is_ok() {
                        appshot_voice = Some((binding, token));
                        ui::set_recording(true);
                    } else {
                        WindowsHotkey::end_recording(ev.recording_id);
                    }
                } else if ev.pressed {
                    if active.is_none() && appshot_voice.is_none() {
                        crate::appshot::press(&layout.home, ev.foreground);
                    }
                    WindowsHotkey::end_recording(ev.recording_id);
                } else if appshot_voice.is_some_and(|(b, _)| b.recording_id == ev.recording_id) {
                    end_appshot_voice(&mut session, &mut appshot_voice, true);
                }
            }
            Ok(ev) if ev.arm_cancel => {
                if active.is_some_and(|(b, _)| b == RecordingBinding::new(ev.trigger, ev.recording_id)) {
                    // Die Warteschlange darf das Bestätigungsfenster nicht verlängern.
                    let now = unsafe { windows_sys::Win32::System::SystemInformation::GetTickCount() };
                    let age = ev.age_at(now);
                    if let Some(left) = tell_core::escape::WINDOW.checked_sub(age) {
                        ui::arm_cancel(left);
                    }
                }
            }
            Ok(ev) => {
                // Verspätetes Loslassen eines älteren Drucks (andere Kennung) lässt die nächste Aufnahme unberührt.
                if let Some(input) = activation_input(&ev, clock.at(ev.time_ms)) {
                    actions.extend(activation.handle(input));
                }
                if ev.pressed {
                    press = Some(ev);
                }
            }
            Err(RecvTimeoutError::Timeout) => {
                ticks = ticks.wrapping_add(1);
                // alle 500 ms: verpasstes Loslassen (UAC-Abfrage, Admin-Fenster, Sperrbildschirm) und geänderte Einstellungen
                tick = ticks.is_multiple_of(5);
                if tick {
                    // Erst den Hook entklemmen (sonst bliebe der nächste echte Druck stumm), dann die Maschine selbst.
                    WindowsHotkey::reconcile(input_desktop_is_ours());
                    let now = clock.at(unsafe { windows_sys::Win32::System::SystemInformation::GetTickCount() });
                    let held = |t: TriggerId| chords.iter().find(|(id, _)| *id == t).is_some_and(|(_, c)| still_held(Some(c), &held_vks(c)));
                    actions.extend(activation.reconcile(now, &held));
                    // Sprachnotiz: Overlay inzwischen zu ⇒ verwerfen; Loslassen verpasst ⇒ wie Loslassen behandeln
                    if appshot_voice.is_some() {
                        if !crate::appshot::is_open() {
                            end_appshot_voice(&mut session, &mut appshot_voice, false);
                        } else if !held(TriggerId::Appshot) {
                            end_appshot_voice(&mut session, &mut appshot_voice, true);
                        }
                    }
                }
            }
            Err(RecvTimeoutError::Disconnected) => break,
        }

        // Antwort der UIA-Fokusprüfung: Passwortfeld oder keine Antwort (fail-closed) verwirft die laufende Aufnahme
        if let Some((binding, rx, since)) = &pending_probe {
            let answer = match rx.try_recv() {
                Ok(field) => Some(field.map(session::UiaProbe::Field).unwrap_or(session::UiaProbe::Failed)),
                Err(std::sync::mpsc::TryRecvError::Empty) if since.elapsed() < uia::FOCUS_TIMEOUT => None,
                Err(_) => Some(session::UiaProbe::Failed),
            };
            if let Some(uia) = answer {
                let binding = *binding;
                pending_probe = None;
                let probe = session::FieldProbe { secure_desktop: Some(false), excluded: false, win32_password: false, uia };
                if let Some(lock) = session::secure_lock(&probe) {
                    if active.is_some_and(|(b, _)| b == binding) {
                        let _ = activation.abort();
                        session.cancel_bound(binding);
                        WindowsHotkey::end_recording(binding.recording_id);
                        active = None;
                        pending_screen = None;
                        *active_shared.lock().unwrap_or_else(|e| e.into_inner()) = None;
                        ui::set_recording(false);
                        ui::warn(lock.notice(), true);
                    }
                }
            }
        }

        let mut started = false;
        for action in actions {
            match action {
                Action::Start(b) => {
                    let binding = RecordingBinding::new(b.trigger, b.id);
                    let Some(ev) = press.as_ref().filter(|e| e.recording_id == b.id) else {
                        let _ = activation.abort();
                        continue;
                    };
                    if session.is_recording() {
                        let _ = activation.abort();
                        continue;
                    }
                    if RESTART.load(Ordering::SeqCst) {
                        let _ = activation.abort();
                        ui::notify("Tell startet gerade neu. Gleich wieder bereit.", false);
                        continue;
                    }
                    // Das Vordergrundfenster wurde direkt im Hook beim Drücken erfasst (nicht erst hier oder beim Loslassen).
                    let target = ev.foreground.map(Target::Window).unwrap_or(Target::None);
                    // Schnelle Sperren (Sicherer Desktop, ausgeschlossene App, Win32-Passwortfeld); UIA antwortet asynchron
                    let live_config = Config::load(&config_path);
                    let window = if let Target::Window(w) = target { Some(w) } else { None };
                    if let Some(lock) = session::secure_lock(&os::quick_probe(window, &live_config)) {
                        let _ = activation.abort();
                        ui::warn(lock.notice(), true);
                        continue;
                    }
                    // Pille reagiert sofort auf „Taste erkannt“; die Wellenform beginnt erst mit echtem Audio.
                    ui::set_recording(true);
                    match session.press_bound(binding) {
                        Ok(()) => {
                            // Der Hook eilt voraus: hat er Esc beim Startdruck noch der vorigen Aufnahme gelassen (schnelles
                            // Stopp→Start), bindet erst das hier Esc an diese Aufnahme.
                            WindowsHotkey::bind_escape(ev);
                            active = Some((binding, target));
                            *active_shared.lock().unwrap_or_else(|e| e.into_inner()) = Some(binding);
                            started = true;
                            pending_probe = Some((binding, uia::focus_async(), std::time::Instant::now()));
                            pending_screen = os::screen_terms_async(window, &live_config);
                        }
                        Err(e) => {
                            let _ = activation.abort();
                            ui::set_recording(false);
                            log(&layout.home, &e);
                            ui::notify("Aufnahme startet nicht – Mikrofon prüfen", true);
                        }
                    }
                }
                Action::Stop { binding: b, held_ms } => {
                    if active.is_some_and(|(a, _)| a == RecordingBinding::new(b.trigger, b.id)) {
                        let guard = pending_probe.take().filter(|(p, _, _)| *p == RecordingBinding::new(b.trigger, b.id)).map(|(_, rx, _)| rx);
                        release(&mut session, &mut active, &active_shared, Some(Duration::from_millis(held_ms)), guard, pending_screen.take());
                    }
                }
                Action::Cancel { binding: b, kind } => {
                    let binding = RecordingBinding::new(b.trigger, b.id);
                    let Some((_, target)) = active.filter(|(a, _)| *a == binding) else { continue };
                    if kind == CancelKind::Escape {
                        let protected = os::WinOs.password_at_target_or_foreground(target);
                        match session.escape_bound(binding, protected) {
                            Ok(Some(rec)) => { let _ = jobs.send(Job::Aborted(rec.id)); }
                            Ok(None) if protected => ui::warn(PASSWORD_FIELD_NOTICE, true),
                            Ok(None) => {}
                            Err(e) => {
                                log(&layout.home, &e);
                                ui::warn("Aufnahme nicht abgeschlossen. Tell versucht beim nächsten Start, sie zu retten.", true);
                            }
                        }
                    } else {
                        session.cancel_bound(binding);
                    }
                    WindowsHotkey::end_recording(binding.recording_id);
                    active = None;
                    pending_probe = None;
                    pending_screen = None;
                    *active_shared.lock().unwrap_or_else(|e| e.into_inner()) = None;
                    ui::set_recording(false);
                }
            }
        }
        let latched = active.is_some() && matches!(activation.phase(), Phase::Latched { .. });
        if latched != latched_shown {
            latched_shown = latched;
            ui::set_latched(latched);
        }
        // Esc bindet der Hook schon beim Drücken. Ein Druck, der keine Aufnahme gestartet hat (Stopp-Tipp, Wiederholung,
        // gescheiterter Start), gibt Esc sofort wieder frei; die laufende Aufnahme hat eine andere Kennung.
        if let Some(ev) = press.filter(|_| !started) {
            if !active.is_some_and(|(b, _)| b.recording_id == ev.recording_id) {
                WindowsHotkey::end_recording(ev.recording_id);
            }
        }

        if !tick {
            continue;
        }
        if !session.is_recording() && !activation.is_recording() {
            let stamp = config_stamp(&config_path);
            if stamp != last_config_stamp {
                last_config_stamp = stamp;
                let cfg = Config::load(&config_path);
                activation.set_mode(cfg.activation_mode());
                let keys = [(TriggerId::Primary, "trigger.primary"), (TriggerId::Secondary, "trigger.secondary"), (TriggerId::Appshot, "trigger.appshot")];
                let desired: Vec<(TriggerId, Option<Chord>)> = keys
                    .iter()
                    .map(|(id, key)| {
                        let raw = cfg.string(key);
                        if raw.trim().is_empty() {
                            (*id, None)
                        } else {
                            match Chord::parse(&raw) {
                                Ok(c) => (*id, Some(c)),
                                Err(e) => {
                                    log(&layout.home, &format!("Taste {raw}: {e}"));
                                    (*id, None)
                                }
                            }
                        }
                    })
                    .collect();
                for (id, want) in desired {
                    let current = chords.iter().find(|(tid, _)| *tid == id).map(|(_, c)| c.clone());
                    if current == want {
                        continue;
                    }
                    match want {
                        Some(c) => {
                            if hotkey.register(id, &c).is_ok() {
                                chords.retain(|(tid, _)| *tid != id);
                                chords.push((id, c.clone()));
                                if id == TriggerId::Primary {
                                    ui::set_hotkey_label(&chord_label(c.tokens()));
                                }
                            } else {
                                log(&layout.home, &format!("Taste {c} lässt sich nicht registrieren"));
                            }
                        }
                        None => {
                            if let Some(old) = current {
                                let _ = hotkey.unregister(id, &old);
                            }
                            chords.retain(|(tid, _)| *tid != id);
                            if id == TriggerId::Primary {
                                ui::set_hotkey_label("");
                            }
                        }
                    }
                }
            }
        }
        if RESTART.load(Ordering::SeqCst) && !session.is_recording() {
            restart(&layout.home);
            return;
        }
    }
}

/// Der eine Update-Lauf des Prozesses: Menüpunkt, Tages-Timer und Oberfläche teilen ihn (höchstens eine Suche zur Zeit)
fn update_job() -> crate::updater::UpdateJob {
    static JOB: std::sync::OnceLock<crate::updater::UpdateJob> = std::sync::OnceLock::new();
    JOB.get_or_init(|| {
        if autostart::store_package() {
            crate::updater::UpdateJob::store()
        } else {
            crate::updater::UpdateJob::new()
        }
    })
    .clone()
}

/// Suche samt Download; jeder Fehler steht ungekürzt in `tell.log`, die Oberfläche bekommt eine bereinigte Kurzfassung
fn run_update(home: &Path, reporter: &crate::updater::Reporter) -> Result<update::Checked, String> {
    update::check_and_download(None, reporter).inspect_err(|e| log(home, &format!("Update: {e}")))
}

/// Installierte Fassung: eine Minute nach dem Start und dann täglich nach Updates sehen. Die Portable-Fassung geht nie von
/// selbst ins Netz, dort sucht nur der Menüpunkt.
fn update_thread(home: std::path::PathBuf) {
    std::thread::sleep(Duration::from_secs(60));
    loop {
        let h = home.clone();
        // Läuft schon eine Suche (Menüpunkt, Oberfläche), überspringt der Tages-Timer diese Runde
        update_job().start(move |reporter| {
            let outcome = run_update(&h, reporter);
            if let Ok(update::Checked::Downloaded(v)) = &outcome {
                ui::notify(&format!("Tell {v} ist geladen und wird beim nächsten Start installiert."), true);
            }
            outcome
        });
        std::thread::sleep(Duration::from_secs(24 * 3600));
    }
}

fn on_menu(action: ui::MenuAction, layout: &Layout, jobs: &Sender<Job>) {
    let recordings = Paths::new(&layout.home).recordings();
    match action {
        ui::MenuAction::OpenApp => ui::open_app(),
        ui::MenuAction::CopyLast => match latest_text(&recordings) {
            Some(text) => match os::WinOs.write_clipboard(&text, false, None) {
                Ok(_) => ui::notify("Das letzte Diktat liegt in der Zwischenablage (Strg+V).", false),
                Err(_) => ui::notify("Das letzte Diktat konnte nicht in die Zwischenablage kopiert werden.", false),
            },
            None => ui::notify("Im Verlauf steht noch kein Diktat.", false),
        },
        ui::MenuAction::OpenHistory => {
            // Tell-Fenster auf dem Verlauf statt des Aufnahme-Ordners im Explorer
            crate::server::request_page("verlauf");
            ui::open_app();
        }
        ui::MenuAction::CatchUp => {
            let _ = jobs.send(Job::CatchUp { exclude: Vec::new() });
        }
        ui::MenuAction::CheckUpdates => {
            let home = layout.home.clone();
            let started = update_job().start(move |reporter| {
                ui::notify("Suche nach Updates …", false);
                let outcome = run_update(&home, reporter);
                let text = match &outcome {
                    Ok(update::Checked::Downloaded(v)) => format!("Tell {v} ist geladen und wird beim nächsten Start installiert."),
                    Ok(update::Checked::UpToDate(v)) => format!("Tell {v} ist aktuell."),
                    Ok(update::Checked::NotPackaged) => "Diese Kopie von Tell stammt nicht aus einem Installationspaket und aktualisiert sich nicht selbst.".into(),
                    Ok(update::Checked::Store) => "Updates für Tell kommen automatisch über den Microsoft Store.".into(),
                    Err(e) => format!("Die Update-Suche ist fehlgeschlagen: {}", crate::updater::sanitize_detail(e)),
                };
                ui::notify(&text, false);
                outcome
            });
            if !started {
                ui::notify("Die Update-Suche läuft bereits.", false);
            }
        }
        ui::MenuAction::Quit => ui::quit(),
    }
}

/// SID des angemeldeten Benutzers (`S-1-5-21-…`)
fn user_sid() -> Option<String> {
    // SAFETY: Token und SID-Zeichenkette werden nach Gebrauch freigegeben; der Puffer ist auf 8 Byte ausgerichtet (TOKEN_USER).
    unsafe {
        let mut token: HANDLE = std::ptr::null_mut();
        if OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &mut token) == 0 {
            return None;
        }
        let mut len = 0u32;
        GetTokenInformation(token, TokenUser, std::ptr::null_mut(), 0, &mut len);
        let mut buf = vec![0u64; (len as usize).div_ceil(8)];
        let ok = len > 0 && GetTokenInformation(token, TokenUser, buf.as_mut_ptr().cast(), len, &mut len) != 0;
        CloseHandle(token);
        if !ok {
            return None;
        }
        let user = &*(buf.as_ptr() as *const TOKEN_USER);
        let mut text: *mut u16 = std::ptr::null_mut();
        if ConvertSidToStringSidW(user.User.Sid, &mut text) == 0 || text.is_null() {
            return None;
        }
        let n = (0..).take_while(|&i| *text.add(i) != 0).count();
        let sid = String::from_utf16_lossy(std::slice::from_raw_parts(text, n));
        LocalFree(text.cast());
        Some(sid)
    }
}

/// Läuft für diesen Benutzer und diesen Datenordner schon ein Tell? `Global\`, damit es auch über Anmeldesitzungen hinweg
/// (Remotedesktop neben der Konsole) bei einem bleibt; geht das nicht, gilt die eigene Sitzung.
fn instance_id(home: &Path) -> String {
    paths::instance_name(&user_sid().unwrap_or_else(|| "ohne-sid".into()), home)
}
fn already_running(home: &Path) -> bool {
    let name = instance_id(home);
    for scope in ["Global", "Local"] {
        // SAFETY: benannter Mutex; das Handle bleibt bis zum Prozessende offen und hält die Sperre.
        let (handle, error) = unsafe {
            let h = CreateMutexW(std::ptr::null(), 0, wide(&format!("{scope}\\{name}")).as_ptr());
            (h, GetLastError())
        };
        if !handle.is_null() {
            return error == ERROR_ALREADY_EXISTS;
        }
    }
    false
}

/// Der RPC-Kern der App samt Erweiterungen (Meetings, Sync, Clips) mit der echten Windows-Plattform. Tray-App und
/// `win-rpc-probe` bauen ihn gleich auf; zurück kommt zusätzlich die Meeting-Erweiterung für den Call-Hinweis.
fn build_app(
    layout: &Layout,
    jobs: &Sender<Job>,
    slot: &EngineSlot,
    live_ids: &LiveIds,
    rescue: &Arc<crate::rescue::RescueStore>,
) -> (crate::server::App, Arc<crate::extensions::MeetingsExtension>, Arc<crate::model_setup::ModelSetup>) {
    let platform = Arc::new(RpcPlatform { layout: layout.clone(), jobs: jobs.clone(), slot: slot.clone(), live_ids: live_ids.clone() });
    let meetings = Arc::new(crate::extensions::MeetingsExtension::new(&layout.home, Arc::new(WinMeetingLauncher { slot: slot.clone() })));
    let extensions = crate::server::Extensions {
        meetings: Some(meetings.clone()),
        sync: Some(Arc::new(crate::extensions::SyncExtension::new(&layout.home, Arc::new(WinSyncRunner)))),
        clips: Some(Arc::new(crate::extensions::ClipsExtension::new(&layout.home, Arc::new(WinClipRuntime { slot: slot.clone() })))),
    };
    let model = model_setup(layout, jobs);
    (crate::server::App::new(&layout.home, platform, extensions).with_model_setup(model.clone()).with_rescue(rescue.clone()), meetings, model)
}

/// Erststart-Download über WinHTTP. Liegt das Modell schon vollständig vor (Offline-Paket neben `tell.exe`, früherer
/// Download), zeigt `model-dir` auf einen eigenen Ordner oder ist `asr-engine` Cohere mit vollständigem Modell (dann wird
/// Parakeet nicht gebraucht), steht der Zustand sofort auf `ready`. Nach einem Download lädt der Zustell-Thread die
/// Erkennung neu (`Job::ModelInstalled`).
fn model_setup(layout: &Layout, jobs: &Sender<Job>) -> Arc<crate::model_setup::ModelSetup> {
    use crate::model_setup::RunEnd;
    let config = Config::load(&Paths::new(&layout.home).config());
    let spec = selftest::engine_spec(layout, &config);
    let cohere_ready = spec.wants_cohere() && tell_core::asr::COHERE_BUILT && tell_core::asr::cohere_complete(&spec.cohere_dir);
    let installed = !config.string("model-dir").is_empty() || cohere_ready || tell_core::asr::model_complete(&spec.parakeet_dir);
    let jobs = jobs.clone();
    crate::model_setup::ModelSetup::new(
        crate::model_setup::ModelSetupOptions {
            transport: Arc::new(winhttp::WinHttpModelTransport),
            manifest_url: crate::model_setup::manifest_url(&|k| std::env::var(k).ok()),
            models_root: layout.home.join("models"),
            model_name: config.string("model"),
            installed,
            retry: crate::model_download::RetryPolicy::default(),
            expected_manifest_sha256: crate::model_setup::RELEASE_MANIFEST_SHA256.map(Into::into),
        },
        move |end| match end {
            RunEnd::Ready => {
                let _ = jobs.send(Job::ModelInstalled);
            }
            RunEnd::Failed => ui::notify(MODEL_MISSING_NOTICE, true),
            RunEnd::Cancelled => {}
        },
    )
}

/// `tell.exe win-rpc-probe <Portdatei> [--load-model] [--max-seconds N]`: der echte RPC-Server der App (`Server::start`, echte
/// `RpcPlatform`, dieselben Erweiterungen) ohne Tray, Pille, Hotkey und Mikrofon, für die headless E2E-Prüfung auf dem
/// Windows-Runner. Bindet nur `127.0.0.1` (freier Port) und schreibt `{"url","pid","uiPath"}` atomar in die private
/// Portdatei. Der Pfad authentifiziert die Oberfläche und darf nicht ins Log. Mit `--load-model` lädt
/// die Probe das Sprachmodell wie die App (für eine ehrliche Ruhe-Messung). Aufträge der Wiederherstellung werden hier
/// nicht abgearbeitet. Endet nach `--max-seconds` (Standard 1800) oder wenn der Prozess beendet wird.
fn rpc_probe(args: &[String], layout: &Layout) -> i32 {
    let fail = |text: String| -> i32 {
        let _ = writeln!(std::io::stderr(), "win-rpc-probe: {text}");
        1
    };
    let Some(portfile) = args.get(2).filter(|a| !a.starts_with("--")).map(std::path::PathBuf::from) else {
        return fail("Aufruf: tell.exe win-rpc-probe <Portdatei> [--load-model] [--max-seconds N]".into());
    };
    let max_seconds = args.windows(2).find(|w| w[0] == "--max-seconds").and_then(|w| w[1].parse::<u64>().ok()).unwrap_or(1800);
    let paths = Paths::new(&layout.home);
    if let Err(e) = std::fs::create_dir_all(paths.recordings()) {
        return fail(format!("Datenordner nicht anlegbar: {e}"));
    }
    let (jobs, job_rx) = channel::<Job>();
    // Niemand arbeitet Aufträge ab; der Empfänger bleibt offen, damit `POST /api/history/recover` nicht an einem toten Kanal scheitert
    std::thread::spawn(move || job_rx.into_iter().for_each(drop));
    let slot: EngineSlot = Arc::default();
    let live_ids: LiveIds = Arc::default();
    let (app, _meetings, _model) = build_app(layout, &jobs, &slot, &live_ids, &Arc::default());
    let server = match crate::server::Server::start(app) {
        Ok(s) => s,
        Err(e) => return fail(format!("Server startet nicht: {e}")),
    };
    if args.iter().any(|a| a == "--load-model") {
        let (layout, slot) = (layout.clone(), slot.clone());
        std::thread::spawn(move || {
            let t0 = std::time::Instant::now();
            match load_engine(&layout, &Config::load(&Paths::new(&layout.home).config())) {
                Ok(engine) => {
                    let mut st = slot.lock().unwrap_or_else(|e| e.into_inner());
                    st.name = Some(engine.name());
                    st.engine = Some(engine);
                    st.error = None;
                    st.load_ms = Some(t0.elapsed().as_millis() as u64);
                }
                Err(e) => {
                    log(&layout.home, &format!("win-rpc-probe: Modell: {e}"));
                    let mut st = slot.lock().unwrap_or_else(|e| e.into_inner());
                    st.error = Some(crate::updater::sanitize_detail(&e));
                    st.load_ms = Some(t0.elapsed().as_millis() as u64);
                }
            }
        });
    }
    if let Some(dir) = portfile.parent().filter(|d| !d.as_os_str().is_empty()) {
        let _ = std::fs::create_dir_all(dir);
    }
    let info = serde_json::json!({"url": server.url, "uiPath": server.ui_path, "pid": std::process::id()});
    if let Err(e) = tell_core::fsutil::write_atomic(&portfile, info.to_string().as_bytes()) {
        return fail(format!("Portdatei nicht schreibbar: {e}"));
    }
    std::thread::sleep(Duration::from_secs(max_seconds));
    0
}

pub fn main() -> i32 {
    // Als Erstes, noch vor Velopack und allem anderen: DLLs nur noch aus System32 laden, nie aus dem Arbeitsverzeichnis, aus PATH
    // oder neben einer Datei, die der Nutzer geöffnet hat (DLL-Planting). Tell liefert keine eigenen DLLs, die Erkennung ist statisch gelinkt.
    // SAFETY: reiner Prozess-Schalter ohne Zeiger. Scheitert er (sehr altes Windows), bleibt es bei der Windows-Voreinstellung.
    unsafe { windows_sys::Win32::System::LibraryLoader::SetDefaultDllDirectories(windows_sys::Win32::System::LibraryLoader::LOAD_LIBRARY_SEARCH_SYSTEM32) };
    update::startup();
    let args: Vec<String> = std::env::args().collect();
    let layout = layout();
    // Daten älterer Versionen aus dem Programmordner holen, bevor irgendetwas sie liest (die Deinstallation löscht ihn). Geht das
    // nicht, startet Tell nicht: sonst lägen Aufnahmen dort, wo die nächste Deinstallation sie löscht.
    let mut conflicts = 0;
    if let Some(old) = paths::legacy_home(&layout, &|k| std::env::var(k).ok()) {
        let list = |l: &[std::path::PathBuf]| l.iter().map(|p| p.display().to_string()).collect::<Vec<_>>().join(", ");
        match paths::migrate(&old, &layout.home) {
            Ok(m) => {
                if !m.moved.is_empty() {
                    log(&layout.home, &format!("Daten aus {} umgezogen: {}", old.display(), list(&m.moved)));
                }
                if !m.conflicts.is_empty() {
                    log(&layout.home, &format!("Beim Umzug doppelt (neu bleibt, alt liegt unter {}): {}", paths::CONFLICT_DIR, list(&m.conflicts)));
                }
                conflicts = m.conflicts.len();
            }
            Err(e) => {
                let text = format!(
                    "Tell kann die Daten der älteren Version nicht umziehen:\n{e}\n\nBeende alle laufenden Tell-Fenster (auch im Infobereich) und starte Tell neu. Es wurde nichts gelöscht."
                );
                log(&layout.home, &text.replace('\n', " "));
                if args.len() > 1 {
                    attach_console();
                    let _ = writeln!(std::io::stderr(), "tell: {}", text.replace('\n', " "));
                    return 1;
                }
                return fatal(&text);
            }
        }
    }
    // `tell://video`: Videoaufnahme starten oder stoppen. Läuft Tell schon, übernimmt die laufende Instanz die Anfrage.
    let video_link = args.len() == 2 && crate::clips::is_video_link(&args[1]);
    if video_link {
        let _ = std::fs::create_dir_all(&layout.home);
        let _ = std::fs::write(crate::clips::video_request_path(&layout.home), b"");
    }
    if args.len() > 1 && !video_link {
        return cli(&args, &layout);
    }

    let restarted = std::env::var_os(RESTART_WAIT).is_some();
    wait_for_previous();
    if already_running(&layout.home) {
        // Bei `tell://video` nimmt die laufende Instanz die Anfrage-Marke auf; ihr Fenster bleibt, wo es ist.
        if !video_link {
            ui::activate_existing(&instance_id(&layout.home));
        }
        return 0;
    }
    let paths = Paths::new(&layout.home);
    if let Err(e) = std::fs::create_dir_all(paths.recordings()) {
        return fatal(&format!("Tell kann seinen Datenordner nicht anlegen:\n{}\n\n{e}", layout.home.display()));
    }
    // SAFETY: einmaliger Aufruf vor dem ersten Fenster.
    unsafe {
        SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    }
    log(&layout.home, &format!("Start {} ({})", env!("CARGO_PKG_VERSION"), layout.mode.as_str()));

    let config = Config::load(&paths.config());
    // offene Webhook-Zustellungen nach einem Neustart weiterführen (ohne Outbox ein einziger Dateizugriff)
    tell_core::webhooks::resume(&layout.home);
    if crate::meetings::MeetingStore::new(&layout.home).recover_interrupted().is_err() {
        log(&layout.home, "Meeting-Wiederherstellung unvollständig");
    }
    let recovered_sessions = RecordingStore::new(paths.recordings()).recover().unwrap_or_default();
    let startup_pending_ids: Vec<String> = recovered_sessions.iter().map(|p| p.id.clone()).collect();
    let recovered_ids: Vec<String> = recovered_sessions
        .iter()
        .filter(|p| p.auto_recover())
        .map(|p| p.id.clone())
        .collect();
    let key = Chord::parse(&config.string("trigger.primary")).map(|c| chord_label(c.tokens())).unwrap_or_default();

    // Uploads eines früheren Laufs (Absturz, Abbruch) wegräumen, bevor der Server neue annimmt
    let stale_imports = session::clean_imports(&layout.home);
    if stale_imports > 0 {
        log(&layout.home, &format!("{stale_imports} liegengebliebene Datei-Uploads entfernt"));
    }
    let (jobs, job_rx) = channel();
    let slot: EngineSlot = Arc::default();
    let delivery_slot = slot.clone();
    let gate: Arc<DecodeGate> = Arc::default();
    let delivery_gate = gate.clone();
    let live_ids: LiveIds = Arc::default();
    let delivery_live_ids = live_ids.clone();
    let hotkey_live_ids = live_ids.clone();
    let rescue: Arc<crate::rescue::RescueStore> = Arc::new(crate::rescue::RescueStore::new());
    let delivery_rescue = rescue.clone();
    let (app, call_meetings, model) = build_app(&layout, &jobs, &slot, &live_ids, &rescue);
    // Video-Taste und `tell://video`
    video_clip::spawn_trigger(layout.home.clone());
    // Aus dem Store öffnet jeder Start von Hand das Fenster, sonst sähe man nach dem Klick im Startmenü nur die Pille. Der
    // Windows-Autostart und der Neustart nach hängender Erkennung bleiben still.
    let open_on_start = !app.onboarding_done() || (!restarted && autostart::store_package() && !autostart::started_by_windows());
    let server = match crate::server::Server::start(app) {
        Ok(s) => s,
        Err(e) => return fatal(&format!("Tell App: {e}")),
    };
    let menu_jobs = jobs.clone();
    let menu_layout = layout.clone();
    let start_layout = layout.clone();
    // Tray wie Tell macOS (Einfügen, Einstellungen, Mikrofon, Video) und Knöpfe in der Pille
    {
        let (tray_layout, tray_jobs, tray_rescue) = (layout.clone(), jobs.clone(), rescue.clone());
        ui::set_tray_handler(Arc::new(move |event| on_tray(event, &tray_layout, &tray_jobs, &tray_rescue)));
        let pill_home = layout.home.clone();
        ui::set_pill_action_handler(Arc::new(move |id| on_pill_action(&pill_home, id)));
        let mic_home = layout.home.clone();
        let _ = std::thread::Builder::new().name("tell-tray-mics".into()).spawn(move || loop {
            refresh_tray_menu(&mic_home);
            std::thread::sleep(Duration::from_secs(10));
        });
    }
    ui::run(
        instance_id(&layout.home),
        format!("{}{}", server.url, server.ui_path.trim_end_matches('/')),
        layout.home.clone(),
        open_on_start,
        format!("Tell: {key} halten und sprechen"),
        config.string("hud-anchor"),
        Arc::new(move |action| on_menu(action, &menu_layout, &menu_jobs)),
        move || {
            ui::set_pending(startup_pending_ids.len());
            if conflicts > 0 {
                ui::notify(&format!("Beim Umzug lagen {conflicts} Dateien doppelt vor; die älteren liegen im Datenordner."), false);
            } else if let Some(text) = session::startup_notice(&key, &recovered_sessions) {
                ui::notify(&text, false);
            }
            let l = start_layout.clone();
            let model_downloading = !model.is_installed();
            std::thread::spawn(move || {
                delivery_thread(job_rx, l, delivery_slot, delivery_gate, recovered_ids, startup_pending_ids, delivery_live_ids, delivery_rescue, model_downloading);
            });
            let home = start_layout.home.clone();
            let _ = std::thread::Builder::new().name("tell-paste-hotkey".into()).spawn(move || paste_hotkey_thread(home, rescue));
            uia::warm_up();
            let l = start_layout.clone();
            std::thread::spawn(move || hotkey_thread(l, jobs, slot, gate, hotkey_live_ids));
            let _ = std::thread::Builder::new().name("tell-call-watch".into()).spawn(move || call_watch_thread(call_meetings));
            // Erster Start ohne Modell (schlankes Paket): im Hintergrund laden, die Oberfläche zeigt den Fortschritt
            if model_downloading {
                log(&start_layout.home, "Sprachmodell fehlt, Download startet");
                model.start();
            }
            if start_layout.mode == Mode::Installed {
                let home = start_layout.home.clone();
                std::thread::spawn(move || update_thread(home));
            }
        },
    );
    if RESTART.load(Ordering::SeqCst) {
        // Der hängende Erkennungs-Thread steckt in der C++-Bibliothek; normales Beenden räumt sie auf, während er noch
        // rechnet. Alle Aufnahmen sind auf der Platte, der neue Prozess wartet schon.
        // SAFETY: beendet nur den eigenen Prozess.
        unsafe { TerminateProcess(GetCurrentProcess(), 0) };
    }
    0
}

struct RpcPlatform {
    layout: Layout,
    jobs: Sender<Job>,
    slot: EngineSlot,
    live_ids: LiveIds,
}
impl crate::server::Platform for RpcPlatform {
    fn add_cli_to_path(&self, dir: &Path) -> std::io::Result<bool> {
        autostart::add_user_path(dir)
    }
    fn status(&self) -> serde_json::Value {
        let mut value = ui::rpc_status();
        let (ready, loaded, engine_name, model_error, load_ms) = {
            let st = self.slot.lock().unwrap_or_else(|e| e.into_inner());
            let loaded = st.engine.as_ref().is_some_and(|e| e.model_loaded());
            (st.engine.is_some(), loaded, st.name.clone(), st.error.clone(), st.load_ms)
        };
        let portable = self.layout.mode == Mode::Portable;
        let store = autostart::store_package();
        value["modelLoaded"] = serde_json::json!(loaded);
        value["engineReady"] = serde_json::json!(ready);
        if let Some(name) = engine_name {
            value["engineName"] = serde_json::json!(name);
        }
        if let Some(err) = model_error {
            value["modelError"] = serde_json::json!(err);
        }
        if let Some(ms) = load_ms {
            value["modelLoadMs"] = serde_json::json!(ms);
        }
        value["portable"] = serde_json::json!(portable);
        value["store"] = serde_json::json!(store);
        value["distribution"] = serde_json::json!(if store { "store" } else if portable { "portable" } else { "installed" });
        value["mode"] = serde_json::json!(if portable { "portable" } else { "installed" });
        value["update"] = serde_json::json!({
            "state": if store { "store" } else if portable { "manual" } else { "uptodate" },
            "version": env!("CARGO_PKG_VERSION"),
        });
        value
    }
    fn copy(&self, text: &str) -> Result<(), crate::server::RpcError> {
        os::WinOs
            .write_clipboard(text, false, None)
            .map(|_| ())
            .map_err(crate::server::RpcError::failed)
    }
    fn insert_text(&self, text: &str, target: Option<isize>) -> Result<(), crate::server::RpcError> {
        insert_into(&self.layout.home, text, target)
    }
    fn transcribe_file(&self, path: &Path, name: &str) -> crate::server::RpcResult {
        if slot_engine(&self.slot).is_none() {
            return Err(crate::server::RpcError(503, "Sprachmodell noch nicht bereit".into()));
        }
        self.jobs
            .send(Job::TranscribeFile { path: path.to_path_buf(), name: name.to_string() })
            .map_err(|_| crate::server::RpcError(503, "Tell startet gerade neu".into()))?;
        Ok(serde_json::json!({"ok":true,"queued":true}))
    }
    fn recover(&self) -> Result<(), crate::server::RpcError> {
        // Laufende/eingereihte Live-IDs werden vom manuellen Catch-up ausgeschlossen.
        let exclude: Vec<String> = self.live_ids.lock().unwrap_or_else(|e| e.into_inner()).iter().cloned().collect();
        self.jobs.send(Job::CatchUp { exclude }).map_err(|_| {
            crate::server::RpcError::failed("Wiederherstellung ist gerade nicht verfügbar.")
        })
    }
    fn delete_open(&self, id: &str, delete: &dyn Fn() -> Result<(), crate::server::RpcError>) -> Result<(), crate::server::RpcError> {
        session::delete_unless_live(&self.live_ids, id, delete)?;
        let _ = self.jobs.send(Job::Forgotten(id.to_string()));
        Ok(())
    }
    fn mics(&self) -> crate::server::RpcResult {
        audio::list_mics()
            .map(|v| {
                let mics: Vec<_> = v
                    .into_iter()
                    .map(|m| {
                        serde_json::json!({
                            "id": m.id,
                            "name": m.name,
                            "bluetooth": m.bluetooth,
                            "default": m.default,
                            "isDefault": m.default,
                        })
                    })
                    .collect();
                serde_json::json!({"ok": true, "mics": mics})
            })
            .map_err(crate::server::RpcError::failed)
    }
    fn mic_level(&self) -> crate::server::RpcResult {
        let config = Config::load(&Paths::new(&self.layout.home).config());
        audio::cached_mic_level(config.string("mic"), config.bool("avoid-bluetooth-mic"))
            .map(|v| serde_json::json!({"level":v,"available":true}))
            .map_err(crate::server::RpcError::failed)
    }
    fn autostart(&self) -> Result<bool, crate::server::RpcError> {
        autostart::enabled().map_err(|e| crate::server::RpcError::failed(e.to_string()))
    }
    fn set_autostart(&self, on: bool) -> Result<(), crate::server::RpcError> {
        autostart::set(on).map_err(|e| crate::server::RpcError::failed(e.to_string()))
    }
    fn update_job(&self) -> Option<crate::updater::UpdateJob> {
        Some(update_job())
    }
    fn update_run(&self, reporter: &crate::updater::Reporter) -> Result<update::Checked, String> {
        run_update(&self.layout.home, reporter)
    }
    fn theme_changed(&self) {
        ui::theme_changed();
    }
    fn hud_preview(&self) -> crate::server::RpcResult {
        ui::preview();
        Ok(serde_json::json!({"ok": true}))
    }
    fn open_url(&self, url: &str) -> Result<(), crate::server::RpcError> {
        use windows::Win32::System::Com::{CoInitializeEx, COINIT_APARTMENTTHREADED, COINIT_DISABLE_OLE1DDE};
        let url = url.to_owned();
        // Eigener Thread: `ShellExecute` verlangt ein STA, der RPC-Thread soll keines werden
        let opened = std::thread::spawn(move || unsafe {
            // SAFETY: nullterminierte Zeichenketten; der Thread endet gleich danach und räumt COM auf.
            let _ = CoInitializeEx(None, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE);
            ShellExecuteW(std::ptr::null_mut(), wide("open").as_ptr(), wide(&url).as_ptr(), std::ptr::null(), std::ptr::null(), SW_SHOWNORMAL) as isize > 32
        })
        .join()
        .unwrap_or(false);
        if opened {
            Ok(())
        } else {
            Err(crate::server::RpcError(503, "Der Browser ließ sich nicht öffnen.".into()))
        }
    }
    fn feedback(&self, body: &serde_json::Value) -> crate::server::RpcResult {
        let mut enriched = body.clone();
        if enriched["includeDiagnostics"].as_bool() == Some(true)
            && enriched.get("diagnostics").is_none()
        {
            let pending = RecordingStore::new(Paths::new(&self.layout.home).recordings())
                .pending()
                .len();
            let mic_count = audio::list_mics().map(|m| m.len()).unwrap_or(0);
            let loaded = slot_engine(&self.slot).is_some_and(|e| e.model_loaded());
            let portable = self.layout.mode == Mode::Portable;
            let auto = autostart::enabled().unwrap_or(false);
            enriched["diagnostics"] = serde_json::json!({
                "pendingCount": pending,
                "micCount": mic_count,
                "modelLoaded": loaded,
                "portable": portable,
                "autostart": auto,
            });
        }
        crate::feedback::send(&enriched)
    }
}

struct WinActiveMeeting {
    id: String,
    title: String,
    started: f64,
    privacy: crate::meetings::MeetingPrivacy,
    capture: crate::loopback::LoopbackCapture,
    slot: EngineSlot,
}

impl crate::extensions::ActiveMeetingHandle for WinActiveMeeting {
    fn id(&self) -> &str {
        &self.id
    }
    fn title(&self) -> &str {
        &self.title
    }
    fn started(&self) -> f64 {
        self.started
    }
    fn privacy(&self) -> crate::meetings::MeetingPrivacy {
        self.privacy
    }
    fn levels(&self) -> (f32, f32, Option<String>) {
        let st = self.capture.status();
        (st.mic_level, st.sys_level, st.warning)
    }
    fn mark(&mut self, text: String) -> Result<(), String> {
        self.capture.mark(text)
    }
    fn write_note(&mut self, note_id: &str, text: &str, anchor_sec: f64) -> Result<(), String> {
        let note_id = Some(note_id.to_string()).filter(|n| !n.is_empty());
        self.capture.write_note(note_id, text.to_string(), anchor_sec)
    }
    fn pause(&mut self) -> Result<(), String> {
        self.capture.pause()
    }
    fn resume(&mut self) -> Result<(), String> {
        self.capture.resume()
    }
    fn stop(self: Box<Self>) -> Result<(crate::meetings::Meeting, Option<String>), String> {
        let engine = slot_engine(&self.slot);
        self.capture.stop(engine.as_ref())
    }
}

struct WinMeetingLauncher {
    slot: EngineSlot,
}

impl crate::extensions::MeetingLauncher for WinMeetingLauncher {
    fn start(
        &self,
        mut session: crate::meetings::MeetingSession,
    ) -> Result<Box<dyn crate::extensions::ActiveMeetingHandle>, String> {
        // Live-Transkript: die Sitzung holt sich die geladene Erkennung selbst.
        let slot = self.slot.clone();
        session.set_engine_provider(Arc::new(move || slot_engine(&slot)));
        let id = session.meeting().id.clone();
        let title = session.meeting().title.clone();
        let started = session.meeting().started;
        let privacy = session.meeting().privacy;
        let capture = crate::loopback::LoopbackCapture::start(session)?;
        Ok(Box::new(WinActiveMeeting {
            id,
            title,
            started,
            privacy,
            capture,
            slot: self.slot.clone(),
        }))
    }
    fn call_hint(&self, start: HintStart, notice: HintNotice) -> Option<Box<dyn CallHint>> {
        MeetingHint::spawn(start, notice).map(|hint| Box::new(hint) as Box<dyn CallHint>)
    }
}

struct WinSyncRunner;

impl crate::extensions::SyncRunner for WinSyncRunner {
    fn run_once(
        &self,
        home: &Path,
        pairing: &crate::sync::SyncPairing,
    ) -> Result<crate::sync::SyncReport, String> {
        let relay =
            crate::sync::RelayClient::new(pairing, crate::sync::WinHttp).map_err(|e| e.to_string())?;
        crate::sync::sync_once(home, &relay).map_err(|e| e.to_string())
    }
    fn clear_vault(&self, pairing: &crate::sync::SyncPairing) -> Result<usize, String> {
        crate::sync::RelayClient::new(pairing, crate::sync::WinHttp)
            .and_then(|relay| relay.clear_all())
            .map_err(|e| e.to_string())
    }
}

struct WinClipRuntime {
    slot: EngineSlot,
}

impl crate::extensions::ClipRuntime for WinClipRuntime {
    fn shot_target(&self, mode: &str) -> Result<crate::extensions::ShotTarget, String> {
        use crate::extensions::ShotTarget;
        match mode {
            // Das Fenster wird hier einmal festgelegt; geprüft und aufgenommen wird genau dieses
            "window" => {
                let h = unsafe { windows_sys::Win32::UI::WindowsAndMessaging::GetForegroundWindow() } as isize;
                (h != 0).then_some(ShotTarget::Window(h)).ok_or_else(|| "Kein Fenster vorne.".into())
            }
            "region" => crate::appshot::overlay::pick_region().map(|(x, y, w, h)| ShotTarget::Region(x, y, w, h)).ok_or_else(|| "Kein Bereich gewählt.".into()),
            _ => Ok(ShotTarget::Screen),
        }
    }
    fn shot_contexts(&self, target: &crate::extensions::ShotTarget) -> Vec<crate::appshot::ShotContext> {
        let front = crate::appshot::foreground_context();
        match target {
            crate::extensions::ShotTarget::Window(h) => vec![crate::appshot::context(*h), front],
            _ => vec![front],
        }
    }
    fn capture(&self, target: &crate::extensions::ShotTarget) -> Result<(String, Vec<u8>), String> {
        use crate::capture::CaptureTarget;
        let target = match *target {
            crate::extensions::ShotTarget::Window(h) => CaptureTarget::Window(h as _),
            crate::extensions::ShotTarget::Region(x, y, w, h) => CaptureTarget::Region { x, y, w, h },
            crate::extensions::ShotTarget::Screen => CaptureTarget::PrimaryScreen,
        };
        let shot = crate::capture::capture(target).map_err(|e| e.to_string())?;
        let png = shot.png().map_err(|e| e.to_string())?;
        Ok((shot.window_title.clone(), png))
    }
    fn copy_clip(&self, markdown: &str, png_path: &Path) -> Result<(), String> {
        // Bild und Markdown in einer Sitzung: ein Bild-Composer nimmt das Bild, ein Textfeld den Text
        let png = std::fs::read(png_path).map_err(|e| format!("Bild nicht lesbar: {e}"))?;
        let (w, h, rgba) = crate::clips::decode_png(&png).map_err(|e| format!("Bild nicht lesbar: {e}"))?;
        let bgra = crate::appshot::Raster::new(w, h, rgba).ok_or("Bild nicht lesbar")?.to_bgra();
        crate::capture::copy_image_and_text(w, h, &bgra, markdown).map_err(|e| e.to_string())
    }
    fn pick_region(&self) -> Option<(i32, i32, i32, i32)> {
        crate::appshot::overlay::pick_region()
    }
    fn export_video(&self, src: &Path, dst: &Path, trim: Option<(f64, f64)>) -> Result<(), String> {
        video_clip::export(src, dst, trim)
    }
    fn start_video(
        &self,
        store: &crate::clips::ClipStore,
        partial: crate::clips::PartialVideo,
        request: &crate::extensions::VideoRecordRequest,
    ) -> Result<Box<dyn crate::extensions::ActiveVideoClip>, String> {
        let slot = self.slot.clone();
        let recorder = video_clip::VideoClipRecorder::start(
            store.clone(),
            partial,
            video_clip::VideoClipOptions::from_request(request),
            Box::new(move || slot_engine(&slot)),
        )?;
        Ok(Box::new(recorder))
    }
    fn share_transport(&self) -> Option<Arc<dyn crate::clip_share::HttpTransport>> {
        Some(video_clip::transport())
    }
}
