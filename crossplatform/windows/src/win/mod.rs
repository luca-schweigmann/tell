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
pub mod update;
pub mod winhttp;
pub mod video_clip;

use crate::hud::chord_label;
use crate::insert::{InsertOs, SafeInjector, Target, PASSWORD_FIELD_NOTICE};
use crate::paths::{self, Layout, Mode};
use crate::session::{self, latest_text, RecordingBinding, Released, Session};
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
use tell_core::platform::windows::{vk_for, WindowsHotkey};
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

type LiveIds = Arc<Mutex<std::collections::HashSet<String>>>;

enum Job {
    Deliver { rec: Recording, target: Target, early: Option<JoinHandle<Early>>, clipboard_seq: Option<u32> },
    CatchUp { exclude: Vec<String> },
    /// Eine beim Start aus `recover()` gemerkte alte Aufnahme, still im Hintergrund zu erkennen (nie einfügen).
    Recover(String),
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
            ui::notify("Das Sprachmodell lädt nicht. Aufnahmen werden gesichert und lassen sich später nachholen.", true);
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
        let _busy = ui::BusyGuard::new();
        if engine.is_err() && !RESTART.load(Ordering::SeqCst) {
            let t = std::time::Instant::now();
            engine = load_engine(&layout, &Config::load(&paths.config()));
            publish(&engine, Some(t.elapsed().as_millis() as u64));
        }
        let asr: SharedEngine = match &engine {
            Ok(e) => e.clone(),
            Err(e) => Arc::new(MissingEngine(e.clone())),
        };
        let Some(hung) = guarded_delivery_job(job, &store, &layout, asr, &gate, &injector, &mut known_pending) else {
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
fn guarded_delivery_job(
    job: Job,
    store: &RecordingStore,
    layout: &Layout,
    asr: SharedEngine,
    gate: &Arc<DecodeGate>,
    injector: &SafeInjector<os::WinOs>,
    known_pending: &mut std::collections::HashSet<String>,
) -> Option<bool> {
    match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| process_delivery_job(job, store, layout, asr, gate, injector, known_pending))) {
        Ok(hung) => Some(hung),
        Err(payload) => {
            let reason = payload.downcast_ref::<&str>().copied().or_else(|| payload.downcast_ref::<String>().map(String::as_str)).unwrap_or("Panic");
            log(&layout.home, &format!("Zustellung abgebrochen ({reason}); Aufnahme bleibt gesichert"));
            None
        }
    }
}

fn process_delivery_job(
    job: Job,
    store: &RecordingStore,
    layout: &Layout,
    asr: SharedEngine,
    gate: &Arc<DecodeGate>,
    injector: &SafeInjector<os::WinOs>,
    known_pending: &mut std::collections::HashSet<String>,
) -> bool {
    match job {
        Job::Deliver { rec, target, early, clipboard_seq } => {
            // EXE-Pfad früh (vor der Erkennung) festhalten; die Metadatendatei wird erst nach der zeitkritischen
            // Zustellung geschrieben.
            let target_exe = if injector.is_password_target(target) { None } else { capture_target_exe(target) };
            if let Some(seq) = clipboard_seq {
                injector.remember_clipboard_sequence(seq);
            } else {
                injector.clear_clipboard_sequence();
            }
            let (report, hung) = session::deliver_guarded(store, &layout.home, &rec, asr, early, session::PATIENCE, gate, injector, target);
            if rec.done_path().exists() && !rec.wav.exists() {
                known_pending.remove(&rec.id);
            }
            let late_password = report.notice.as_deref() == Some(crate::insert::LATE_PASSWORD_FIELD_NOTICE);
            if !late_password {
                if let Some(exe) = &target_exe {
                    write_target_meta(store, &rec.id, exe);
                }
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
                let _ = crate::app_icons::AppIconCache::new(&layout.home).icon_for_exe(&exe);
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
                let Ok(rec) = store.open(p) else { continue };
                let report = session::deliver(store, &layout.home, &rec, &guarded, injector, Target::StoreOnlyNoClipboard);
                if rec.done_path().exists() && !rec.wav.exists() {
                    known_pending.remove(&rec.id);
                }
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
            ui::notify(&notice, true);
            dog.hung()
        }
        Job::Recover(id) => {
            let Some(p) = store.pending().into_iter().find(|p| p.id == id && !p.quarantined && p.state == tell_core::recorder::SessionState::Recorded) else {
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
fn write_target_meta(store: &RecordingStore, id: &str, exe: &str) {
    let meta = serde_json::json!({"app": app_name(exe), "exe": exe});
    let _ = tell_core::fsutil::write_atomic(&store.dir().join(format!("{id}.meta.json")), meta.to_string().as_bytes());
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

fn queue(jobs: &Sender<Job>, job: Job) {
    ui::busy_started();
    if jobs.send(job).is_err() {
        ui::busy_finished();
    }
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
            ui::notify("Die Erkennung hing und Tell kann nicht selbst neu starten. Beende Tell und starte es neu; deine Aufnahmen sind gesichert.", true);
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
    for (id, key) in [(TriggerId::Primary, "trigger.primary"), (TriggerId::Secondary, "trigger.secondary")] {
        let value = config.string(key);
        if value.is_empty() {
            continue;
        }
        match Chord::parse(&value).map_err(|e| e.to_string()).and_then(|c| hotkey.register(id, &c).map(|_| c).map_err(|e| e.to_string())) {
            Ok(c) => chords.push((id, c)),
            Err(e) => {
                log(&layout.home, &format!("Taste {value}: {e}"));
                ui::notify(&format!("Die Diktat-Taste „{value}“ lässt sich nicht einrichten. Wähle in den Einstellungen eine andere Taste."), true);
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
    let mut session = Session::new(RecordingStore::new(paths.recordings()), audio::WasapiMic::new(prefs)).with_early(source, gate);
    let mut held: Vec<u16> = Vec::new();
    let mut held_chord: Option<Chord> = None;
    let mut active: Option<(RecordingBinding, Target)> = None;
    let active_shared: Arc<Mutex<Option<RecordingBinding>>> = Arc::new(Mutex::new(None));
    let cancel_pending: Arc<Mutex<Option<RecordingBinding>>> = Arc::new(Mutex::new(None));
    let mut pressed_at_ms: Option<u32> = None;
    let mut pressed_instant: Option<std::time::Instant> = None;
    let mut ticks = 0u32;
    let config_path = paths.config();
    let config_stamp = |p: &Path| std::fs::metadata(p).ok().map(|m| (m.modified().ok(), m.len()));
    let mut last_config_stamp = config_stamp(&config_path);
    {
        let active_shared = active_shared.clone();
        let cancel_pending = cancel_pending.clone();
        ui::set_cancel_handler(Box::new(move || {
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
                   held: Option<Duration>| {
        let Some((binding, target)) = active.take() else { return };
        *active_shared.lock().unwrap_or_else(|e| e.into_inner()) = None;
        let released = session.release_bound_at(binding, held);
        ui::set_recording(false);
        match released {
            Released::Idle | Released::TooShort => {}
            Released::NoAudio => {
                log(&layout.home, session::NO_AUDIO_NOTICE);
                ui::notify(session::NO_AUDIO_NOTICE, true);
            }
            Released::Ready(rec) => {
                // Clipboard-Sequenznummer beim Loslassen merken: eine Nutzer-Kopie während der Erkennung bleibt unberührt.
                let clipboard_seq = os::clipboard_sequence();
                live_ids.lock().unwrap_or_else(|e| e.into_inner()).insert(rec.id.clone());
                queue(
                    &jobs,
                    Job::Deliver { rec, target, early: session.take_early(), clipboard_seq: Some(clipboard_seq) },
                );
            }
            Released::ReadyWithWarning(rec, warning) => {
                ui::notify(&warning, true);
                let clipboard_seq = os::clipboard_sequence();
                live_ids.lock().unwrap_or_else(|e| e.into_inner()).insert(rec.id.clone());
                queue(
                    &jobs,
                    Job::Deliver { rec, target, early: session.take_early(), clipboard_seq: Some(clipboard_seq) },
                );
            }
            Released::Failed(e) => {
                log(&layout.home, &e);
                if e.contains(session::NO_AUDIO_NOTICE) {
                    // Verworfene Leer-Aufnahme: keine Wiederherstellung versprechen.
                    ui::notify(&e, true);
                } else {
                    ui::notify("Die Aufnahme konnte nicht abgeschlossen werden. Sie ist gesichert und wird beim nächsten Start gerettet.", true);
                }
            }
        }
    };

    loop {
        if let Some(binding) = cancel_pending.lock().unwrap_or_else(|e| e.into_inner()).take() {
            if active.is_some_and(|(b, _)| b == binding) {
                session.cancel_bound(binding);
                active = None;
                *active_shared.lock().unwrap_or_else(|e| e.into_inner()) = None;
                pressed_at_ms = None;
                pressed_instant = None;
                held.clear();
                held_chord = None;
                ui::set_recording(false);
            }
        }
        match events.recv_timeout(Duration::from_millis(100)) {
            Ok(ev) if ev.trigger == TriggerId::Appshot => {}
            Ok(ev) if ev.pressed => {
                let binding = RecordingBinding::new(ev.trigger, ev.recording_id);
                if session.is_recording() {
                    continue;
                }
                if RESTART.load(Ordering::SeqCst) {
                    ui::notify("Tell startet gerade neu. Gleich wieder bereit.", false);
                    continue;
                }
                // Das Vordergrundfenster wurde direkt im Hook beim Drücken erfasst (nicht erst hier oder beim Loslassen).
                let target = ev.foreground.map(Target::Window).unwrap_or(Target::None);
                if let Target::Window(hwnd) = target {
                    if os::WinOs.is_password_field(hwnd) {
                        active = None;
                        ui::warn(PASSWORD_FIELD_NOTICE, true);
                        continue;
                    }
                }
                // Pille reagiert sofort auf „Taste erkannt“; die Wellenform beginnt erst mit echtem Audio.
                ui::set_recording(true);
                match session.press_bound(binding) {
                    Ok(()) => {
                        active = Some((binding, target));
                        *active_shared.lock().unwrap_or_else(|e| e.into_inner()) = Some(binding);
                        pressed_at_ms = Some(ev.time_ms);
                        pressed_instant = Some(std::time::Instant::now());
                        held_chord = chords.iter().find(|(id, _)| *id == ev.trigger).map(|(_, c)| c.clone());
                        held = held_chord.as_ref().map(held_vks).unwrap_or_default();
                    }
                    Err(e) => {
                        active = None;
                        ui::set_recording(false);
                        log(&layout.home, &e);
                        ui::notify("Die Aufnahme lässt sich nicht starten. Prüfe den freien Speicherplatz oder den Mikrofonzugriff und versuche es noch einmal.", true);
                    }
                }
            }
            // AltGr+Q und ähnliche Tastenkombinationen: nur der Abbruch genau der laufenden Bindung verwirft sie.
            Ok(ev) if ev.cancelled => {
                let binding = RecordingBinding::new(ev.trigger, ev.recording_id);
                if active.is_some_and(|(b, _)| b == binding) {
                    session.cancel_bound(binding);
                    active = None;
                    *active_shared.lock().unwrap_or_else(|e| e.into_inner()) = None;
                    pressed_at_ms = None;
                    pressed_instant = None;
                    held.clear();
                    held_chord = None;
                    ui::set_recording(false);
                }
            }
            Ok(ev) => {
                // Verspätetes Loslassen eines älteren Drucks (andere Kennung) lässt die nächste Aufnahme unberührt.
                let binding = RecordingBinding::new(ev.trigger, ev.recording_id);
                if active.is_some_and(|(b, _)| b == binding) {
                    let held = pressed_at_ms.map(|start| Duration::from_millis(ev.time_ms.wrapping_sub(start) as u64));
                    pressed_at_ms = None;
                    pressed_instant = None;
                    release(&mut session, &mut active, &active_shared, held);
                }
            }
            // Loslassen verpasst (UAC-Abfrage, Sperrbildschirm): der physische Tastenzustand entscheidet.
            Err(RecvTimeoutError::Timeout) => {
                ticks = ticks.wrapping_add(1);
                if !ticks.is_multiple_of(5) {
                    continue; // alle 500 ms: Tastenzustand und geänderte Diktat-Tasten prüfen
                }
                if session.is_recording() && held_chord.is_some() && !still_held(held_chord.as_ref(), &held) {
                    let held_duration = pressed_instant.map(|t| t.elapsed());
                    pressed_at_ms = None;
                    pressed_instant = None;
                    release(&mut session, &mut active, &active_shared, held_duration);
                }
                if !session.is_recording() {
                    let stamp = config_stamp(&config_path);
                    if stamp != last_config_stamp {
                        last_config_stamp = stamp;
                        let cfg = Config::load(&config_path);
                        let keys = [(TriggerId::Primary, "trigger.primary"), (TriggerId::Secondary, "trigger.secondary")];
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
            Err(RecvTimeoutError::Disconnected) => break,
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
            let _ = std::fs::create_dir_all(&recordings);
            // SAFETY: nullterminierte Zeichenketten; öffnet den Ordner im Explorer.
            unsafe {
                ShellExecuteW(std::ptr::null_mut(), wide("open").as_ptr(), wide(&recordings.display().to_string()).as_ptr(), std::ptr::null(), std::ptr::null(), SW_SHOWNORMAL);
            }
        }
        ui::MenuAction::CatchUp => queue(jobs, Job::CatchUp { exclude: Vec::new() }),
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
fn build_app(layout: &Layout, jobs: &Sender<Job>, slot: &EngineSlot, live_ids: &LiveIds) -> (crate::server::App, Arc<crate::extensions::MeetingsExtension>) {
    let platform = Arc::new(RpcPlatform { layout: layout.clone(), jobs: jobs.clone(), slot: slot.clone(), live_ids: live_ids.clone() });
    let meetings = Arc::new(crate::extensions::MeetingsExtension::new(&layout.home, Arc::new(WinMeetingLauncher { slot: slot.clone() })));
    let extensions = crate::server::Extensions {
        meetings: Some(meetings.clone()),
        sync: Some(Arc::new(crate::extensions::SyncExtension::new(&layout.home, Arc::new(WinSyncRunner)))),
        clips: Some(Arc::new(crate::extensions::ClipsExtension::new(&layout.home, Arc::new(WinClipRuntime { slot: slot.clone() })))),
    };
    (crate::server::App::new(&layout.home, platform, extensions), meetings)
}

/// `tell.exe win-rpc-probe <Portdatei> [--load-model] [--max-seconds N]`: der echte RPC-Server der App (`Server::start`, echte
/// `RpcPlatform`, dieselben Erweiterungen) ohne Tray, Pille, Hotkey und Mikrofon, für die headless E2E-Prüfung auf dem
/// Windows-Runner. Bindet nur `127.0.0.1` (freier Port) und schreibt `{"url","pid"}` atomar in die Portdatei; das
/// Sitzungs-Token steht wie in der App nur im ausgelieferten HTML von `GET /`, nie in einer Datei. Mit `--load-model` lädt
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
    let (app, _meetings) = build_app(layout, &jobs, &slot, &live_ids);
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
    let info = serde_json::json!({"url": server.url, "pid": std::process::id()});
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
    if args.len() > 1 {
        return cli(&args, &layout);
    }

    let restarted = std::env::var_os(RESTART_WAIT).is_some();
    wait_for_previous();
    if already_running(&layout.home) {
        ui::activate_existing(&instance_id(&layout.home));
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
    let recovered_sessions = RecordingStore::new(paths.recordings()).recover().unwrap_or_default();
    let pending = recovered_sessions.len();
    let startup_pending_ids: Vec<String> = recovered_sessions.iter().map(|p| p.id.clone()).collect();
    let recovered_ids: Vec<String> = recovered_sessions
        .iter()
        .filter(|p| !p.quarantined && p.state == tell_core::recorder::SessionState::Recorded)
        .map(|p| p.id.clone())
        .collect();
    let key = Chord::parse(&config.string("trigger.primary")).map(|c| chord_label(c.tokens())).unwrap_or_default();

    let (jobs, job_rx) = channel();
    let slot: EngineSlot = Arc::default();
    let delivery_slot = slot.clone();
    let gate: Arc<DecodeGate> = Arc::default();
    let delivery_gate = gate.clone();
    let live_ids: LiveIds = Arc::default();
    let delivery_live_ids = live_ids.clone();
    let hotkey_live_ids = live_ids.clone();
    let (app, call_meetings) = build_app(&layout, &jobs, &slot, &live_ids);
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
    ui::run(
        instance_id(&layout.home),
        server.url,
        layout.home.clone(),
        open_on_start,
        format!("Tell: {key} halten und sprechen"),
        config.string("hud-anchor"),
        Box::new(move |action| on_menu(action, &menu_layout, &menu_jobs)),
        move || {
            ui::set_pending(pending);
            let mut text = if pending > 0 {
                format!("Tell läuft. {pending} Diktate sind noch offen (Infobereich → Offene Diktate nachholen).")
            } else {
                format!("Tell läuft. {key} halten und sprechen.")
            };
            if conflicts > 0 {
                text.push_str(&format!(" Beim Umzug lagen {conflicts} Dateien doppelt vor; die älteren liegen im Datenordner."));
            }
            ui::notify(&text, false);
            let l = start_layout.clone();
            std::thread::spawn(move || {
                delivery_thread(job_rx, l, delivery_slot, delivery_gate, recovered_ids, startup_pending_ids, delivery_live_ids);
            });
            let l = start_layout.clone();
            std::thread::spawn(move || hotkey_thread(l, jobs, slot, gate, hotkey_live_ids));
            let _ = std::thread::Builder::new().name("tell-call-watch".into()).spawn(move || call_watch_thread(call_meetings));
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
    fn recover(&self) -> Result<(), crate::server::RpcError> {
        ui::busy_started();
        // Laufende/eingereihte Live-IDs werden vom manuellen Catch-up ausgeschlossen.
        let exclude: Vec<String> = self.live_ids.lock().unwrap_or_else(|e| e.into_inner()).iter().cloned().collect();
        self.jobs.send(Job::CatchUp { exclude }).map_err(|_| {
            ui::busy_finished();
            crate::server::RpcError::failed("Wiederherstellung ist gerade nicht verfügbar.")
        })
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
        session: crate::meetings::MeetingSession,
    ) -> Result<Box<dyn crate::extensions::ActiveMeetingHandle>, String> {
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
}

struct WinClipRuntime {
    slot: EngineSlot,
}

impl crate::extensions::ClipRuntime for WinClipRuntime {
    fn capture(&self, mode: &str) -> Result<(String, Vec<u8>), String> {
        let target = if mode == "window" {
            crate::capture::CaptureTarget::ForegroundWindow
        } else {
            crate::capture::CaptureTarget::PrimaryScreen
        };
        let shot = crate::capture::capture(target).map_err(|e| e.to_string())?;
        let png = shot.png().map_err(|e| e.to_string())?;
        Ok((shot.window_title, png))
    }
    fn copy_clip(&self, markdown: &str, _png_path: &Path) -> Result<(), String> {
        os::WinOs
            .write_clipboard(markdown, false, None)
            .map(|_| ())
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
