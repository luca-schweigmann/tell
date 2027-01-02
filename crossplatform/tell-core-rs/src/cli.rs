//! Agent-CLI-Vertrag (Entscheidung D-014, gilt auf allen Plattformen gleich): jeder Subcommand hat `--json` und `--help`.
//!
//! - Mit `--json`: genau ein JSON-Objekt auf stdout. Erfolg: `{"ok": true, …}`. Fehler: `{"ok": false, "error": {"code", "message"}}`.
//! - Ohne `--json`: kurze menschliche Ausgabe (Fehler auf stderr).
//! - Exit-Codes: 0 Erfolg, 1 Laufzeit-/Umgebungsfehler (nicht gefunden, Werkzeug fehlt, Modell fehlt), 2 falsche Eingabe
//!   (unbekannter Schlüssel, ungültiger Wert, Parse-Fehler). `doctor` endet mit 1, wenn eine nötige Prüfung scheitert.
//!
//! `run()` ist rein (Umgebung, Befehle und Dateiprüfungen kommen aus `Ctx`), damit Tests ohne echtes System laufen.

use crate::config::{self, Config, Entry, ValueType};
use crate::glossary::{GlossaryData, GlossaryStore};
use crate::home::{resolve_home, Paths};
use crate::pipeline;
use crate::platform::hotkey::{detect_backend, BackendDetection};
use crate::platform::mic::{choose_mic, MicDevice, MicError, MicSource, PactlMicSource};
use crate::platform::runner::{CommandRunner, SystemRunner};
use crate::platform::trigger_socket;
use crate::platform::{Chord, RunOptions, TriggerId};
use crate::recorder::RecordingStore;
use crate::snippets::{self, AddResult, PlaceholderValues, SnippetStore};
use clap::{Args, Parser, Subcommand};
use serde_json::{json, Map, Value};
use std::io::{self, BufRead, BufReader, IsTerminal, Read, Write};
use std::path::Path;
use std::sync::Arc;

/// Fassung des Kerns, unter Linux zugleich die der App (`tell --version`, Updates)
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

// MARK: Umgebung

type Stdio = (Box<dyn BufRead>, Box<dyn Write>);

/// Systemprüfungen und Terminal (in Tests ersetzbar)
pub trait Probe: Send + Sync {
    fn is_terminal(&self) -> bool {
        false
    }
    fn stdio(&self) -> Option<Stdio> {
        None
    }
    fn exists(&self, path: &str) -> bool;
    fn writable(&self, path: &str) -> bool;
    /// Läuft hinter dem Socket ein Prozess?
    fn socket_alive(&self, path: &Path) -> bool;
    /// Zustand der Diktat-Taste, wie ihn der laufende Dienst meldet (`None`: Dienst läuft nicht oder meldet keinen)
    fn daemon_hotkey(&self, _socket: &Path) -> Option<(bool, String)> {
        None
    }
    /// Probegriff unter X11: lassen sich diese Tasten jetzt belegen? Die Griffe enden mit der Verbindung gleich wieder.
    fn x11_grab(&self, _chords: &[(TriggerId, Chord)]) -> Result<(), String> {
        Err("X11 lässt sich hier nicht prüfen".into())
    }
}

pub struct SystemProbe;

impl Probe for SystemProbe {
    fn is_terminal(&self) -> bool {
        io::stdin().is_terminal() && io::stdout().is_terminal()
    }
    fn stdio(&self) -> Option<Stdio> {
        Some((Box::new(BufReader::new(io::stdin())), Box::new(io::stdout())))
    }
    fn exists(&self, path: &str) -> bool {
        Path::new(path).exists()
    }
    fn writable(&self, path: &str) -> bool {
        std::fs::OpenOptions::new().write(true).open(path).is_ok()
    }
    fn socket_alive(&self, path: &Path) -> bool {
        #[cfg(unix)]
        {
            std::os::unix::net::UnixStream::connect(path).is_ok()
        }
        #[cfg(not(unix))]
        {
            let _ = path;
            false
        }
    }
    fn daemon_hotkey(&self, socket: &Path) -> Option<(bool, String)> {
        #[cfg(unix)]
        {
            let v = crate::daemon::request(socket, "status").ok()?;
            let h = v.get("hotkey").filter(|h| h.is_object())?;
            Some((h["ok"] == true, h["detail"].as_str().unwrap_or_default().to_string()))
        }
        #[cfg(not(unix))]
        {
            let _ = socket;
            None
        }
    }
    fn x11_grab(&self, chords: &[(TriggerId, Chord)]) -> Result<(), String> {
        #[cfg(target_os = "linux")]
        {
            let mut grab = crate::platform::x11::X11Hotkey::connect()?;
            chords.iter().try_for_each(|(t, c)| grab.register(*t, c))
        }
        #[cfg(not(target_os = "linux"))]
        {
            let _ = chords;
            Err("X11 gibt es nur unter Linux".into())
        }
    }
}

/// Was über dem Kern liegt: der App-Server `tell-desktop`. Der Kern kennt ihn nicht (sonst hinge er im Kreis von ihm ab), die
/// Linux-Binärdatei (`crossplatform/linux`) hängt ihn hier ein.
#[cfg(unix)]
pub trait Desktop: Send + Sync {
    /// App-Server auf 127.0.0.1 starten; er läuft im Hintergrund bis zum Ende des Prozesses. `port`: `None` nimmt
    /// [`API_PORT`] oder, wenn er belegt ist, einen freien; `Some(0)` einen freien; sonst genau diesen.
    fn start_ui(&self, ctx: &Ctx, port: Option<u16>) -> io::Result<RunningUi>;
    /// Eine MCP-Anfrage des App-Servers beantworten (stdio, ohne Token). Seine Werkzeuge ergänzen die des Kerns.
    fn mcp(&self, home: &Path, request: &Value) -> Option<Value>;
}

/// Laufender App-Server
#[cfg(unix)]
pub struct RunningUi {
    /// Sitzungsadresse mit Token: nur für das eigene Terminal, nie in Prozessargumente
    pub url: String,
    pub port: u16,
    pub token: String,
    /// Adresse für `xdg-open`, ohne Sitzungs-Token
    pub one_time_url: Box<dyn Fn() -> io::Result<String>>,
}

pub struct Ctx {
    pub env: Box<dyn Fn(&str) -> Option<String> + Send + Sync>,
    pub os: String,
    pub arch: String,
    pub runner: Arc<dyn CommandRunner>,
    pub probe: Box<dyn Probe>,
    /// Pfad dieser Binärdatei (für Compositor-Bindungen)
    pub tell_exe: String,
    /// Ordner mit mitgelieferten Dateien neben der Binärdatei (Windows: der Ordner von `tell.exe` mit `models/<modell>`)
    pub bundle_dir: Option<std::path::PathBuf>,
    /// Oberfläche und weitere MCP-Werkzeuge (`None`: der Kern allein bringt keine mit)
    #[cfg(unix)]
    pub desktop: Option<Arc<dyn Desktop>>,
}

impl Ctx {
    pub fn system() -> Self {
        Self {
            env: Box::new(|k| std::env::var(k).ok()),
            os: std::env::consts::OS.to_string(),
            arch: std::env::consts::ARCH.to_string(),
            runner: Arc::new(SystemRunner),
            probe: Box::new(SystemProbe),
            tell_exe: std::env::current_exe().map(|p| p.display().to_string()).unwrap_or_else(|_| "tell".into()),
            bundle_dir: None,
            #[cfg(unix)]
            desktop: None,
        }
    }

    pub fn home(&self) -> std::path::PathBuf {
        resolve_home(&*self.env, &self.os)
    }

    pub fn paths(&self) -> Paths {
        Paths::new(self.home())
    }

    fn socket_path(&self) -> std::path::PathBuf {
        trigger_socket::socket_path((self.env)("XDG_RUNTIME_DIR").as_deref(), &self.home())
    }

    fn backend(&self) -> BackendDetection {
        detect_backend(&*self.env, &self.os)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Outcome {
    pub code: i32,
    pub stdout: String,
    pub stderr: String,
}

// MARK: Befehle

#[derive(Parser, Debug)]
#[command(
    name = "tell",
    version = VERSION,
    about = "Tell: Diktat-Kern für Linux und Windows",
    long_about = "Tell: Diktat-Kern für Linux und Windows.\n\nJeder Befehl versteht --json (ein JSON-Objekt auf stdout, {\"ok\": true, …} oder {\"ok\": false, \"error\": {\"code\", \"message\"}}) und --help. Exit-Codes: 0 Erfolg, 1 Laufzeit-/Umgebungsfehler, 2 falsche Eingabe.",
    disable_help_subcommand = true
)]
pub struct Cli {
    /// Maschinenlesbare Ausgabe: ein JSON-Objekt auf stdout
    #[arg(long, global = true)]
    json: bool,
    #[command(subcommand)]
    cmd: Cmd,
}

#[derive(Subcommand, Debug)]
enum Cmd {
    /// Kurzer Zustand: Version, Backend, Modell, Trigger, offene Aufnahmen
    Status,
    /// Systemprüfung: Betriebssystem, Backend, Modell, Mikrofon, Trigger, Werkzeuge, uinput
    Doctor,
    /// In 60 Sekunden starten: Taste wählen, eigenen Namen lernen und Tell kennenlernen
    #[command(visible_alias = "onboard")]
    Setup(SetupArgs),
    /// MCP-Konfiguration für Coding-Agents ausgeben
    McpConfig,
    /// Lokalen MCP-Server über stdin/stdout starten (JSON-RPC)
    Mcp,
    /// Lokale Agent-API der laufenden App finden: Port, REST- und MCP-Adresse (aus `<home>/api.port`)
    Api,
    /// Konfiguration lesen und ändern
    Config {
        #[command(subcommand)]
        action: ConfigCmd,
    },
    /// Tastenkombinationen (primary, secondary, appshot)
    Trigger {
        #[command(subcommand)]
        action: TriggerCmd,
    },
    /// Mikrofone auflisten und wählen
    Mic {
        #[command(subcommand)]
        action: MicCmd,
    },
    /// Glossar (Begriffe und Aliase, glossary.json wie Tell macOS)
    Dictionary {
        #[command(subcommand)]
        action: DictionaryCmd,
    },
    /// Voice-Snippets (snippets.json wie Tell macOS)
    #[command(visible_alias = "snippets")]
    Snippet {
        #[command(subcommand)]
        action: SnippetCmd,
    },
    /// Text nachbearbeiten (Aliase, Füllwörter, Schleifen, Kontext, Glossar, Snippets)
    Postprocess {
        /// Der erkannte Rohtext
        #[arg(long)]
        text: String,
        /// Glossar nicht anwenden
        #[arg(long)]
        no_glossary: bool,
        /// Snippets nicht anwenden
        #[arg(long)]
        no_snippets: bool,
    },
    /// WAV-Datei erkennen (16 kHz mono; nur mit Feature `sherpa` oder `cohere-onnx`)
    Transcribe {
        /// Pfad der WAV-Datei
        wav: String,
        /// Threads der Erkennung (überschreibt num-threads)
        #[arg(long)]
        threads: Option<i32>,
    },
    /// Gesicherte, nicht zugestellte Aufnahmen und Texte (nach Absturz oder Einfügefehler)
    Recover {
        /// Offene Aufnahmen jetzt erkennen, den Text sichern und als erledigt markieren (fügt nichts ein)
        #[arg(long)]
        transcribe: bool,
    },
    /// Korrektur des zuletzt eingefügten Textes melden: Tell lernt daraus (wenn `auto-learn` an ist)
    Correct {
        /// Der richtige Text
        text: String,
        /// Diktat-ID (Standard: das letzte zugestellte)
        #[arg(long)]
        id: Option<String>,
    },
    /// Eigene Diktate lesen, neueste zuerst (nur lesend; nur mit Freigabe `dictations: true` in mcp-access.json)
    History {
        /// Nur Diktate, die alle Wörter enthalten (ohne Groß-/Kleinschreibung und Akzente)
        #[arg(long, allow_hyphen_values = true)]
        query: Option<String>,
        /// Ab diesem Zeitpunkt: ISO 8601 (2026-12-09, 2026-12-09T08:00:00Z) oder relativ (30m, 24h, 7d, 2w)
        #[arg(long, allow_hyphen_values = true)]
        since: Option<String>,
        /// Bis zu diesem Zeitpunkt: ISO 8601 oder relativ; ein Datum ohne Uhrzeit schließt den ganzen Tag (UTC) ein
        #[arg(long, allow_hyphen_values = true)]
        until: Option<String>,
        /// Anzahl der Diktate, 1 bis 50 (Standard 10)
        #[arg(long, allow_hyphen_values = true)]
        limit: Option<String>,
    },
    /// Ausgehende Webhooks (Tell Events v1): Endpunkt prüfen, Zustell-Log ansehen
    Webhook {
        #[command(subcommand)]
        action: WebhookCmd,
    },
    /// Tell-Oberfläche im Browser öffnen (dieselbe wie Tell für Windows) samt REST und MCP für Agenten: lokaler Server auf 127.0.0.1
    #[cfg(unix)]
    Ui {
        /// Port auf 127.0.0.1 (0 = frei wählen; ohne Angabe 47731, ist er belegt, ein freier)
        #[arg(long)]
        port: Option<u16>,
        /// Nur die Adresse ausgeben, keinen Browser öffnen
        #[arg(long)]
        no_open: bool,
    },
    /// Startprüfung einer neuen Version für den Updater
    #[command(hide = true)]
    Selfcheck,
    /// Zwischenablage mit allen Formaten bedienen (intern, für das Zurücklegen nach dem Einfügen)
    #[cfg(target_os = "linux")]
    #[command(hide = true)]
    ClipboardServe {
        /// Nur prüfen, ob der Compositor das kann
        #[arg(long)]
        probe: bool,
    },
    /// Diktat-Dienst im Vordergrund starten (läuft sonst über `systemctl --user start tell`)
    #[cfg(unix)]
    Daemon,
    /// Diktat über den laufenden Dienst: start, stop oder toggle
    #[cfg(unix)]
    Dictate {
        #[arg(value_parser = ["start", "stop", "toggle"])]
        action: String,
    },
    /// Neue Version laden, Signatur prüfen und umschalten
    #[cfg(unix)]
    Update,
}

#[derive(Subcommand, Debug)]
enum WebhookCmd {
    /// Ein `webhook.test` an einen konfigurierten Endpunkt senden (ID oder genau dessen Adresse aus webhooks.json)
    Test {
        /// Endpunkt-ID oder Adresse; Adressen außerhalb von webhooks.json werden nie angesprochen
        target: String,
    },
    /// Endpunkte (ohne Secret, ohne Pfad der Adresse) und letzte Zustellungen (ohne Inhalte)
    Status,
}

#[derive(Args, Debug, Default)]
struct SetupArgs {
    /// Eigener Name oder ein oft falsch verstandenes Wort
    #[arg(long, visible_alias = "name")]
    word: Option<String>,
    /// So versteht die Erkennung das Wort (mehrfach möglich)
    #[arg(long, requires = "word")]
    alias: Vec<String>,
    /// Haupt-Taste fürs Diktat (z. B. f9)
    #[arg(long)]
    hotkey: Option<String>,
    /// Gespeicherte Stilpräferenz
    #[arg(long, value_parser = ["auto", "light", "raw"])]
    style: Option<String>,
}

#[derive(Subcommand, Debug)]
enum ConfigCmd {
    /// Alle Schlüssel mit Wert und Standard
    List,
    /// Einen Wert lesen
    Get { key: String },
    /// Einen Wert setzen (mit Typprüfung)
    Set { key: String, value: String },
}

#[derive(Subcommand, Debug)]
enum TriggerCmd {
    #[cfg(unix)]
    #[command(hide = true)]
    Escape {
        recording_id: u64,
        #[arg(value_parser = ["press", "release"])]
        edge: String,
    },
    /// Alle Trigger mit Tastenkombination
    List,
    /// Trigger setzen: primary, secondary oder appshot; `none` schaltet secondary/appshot ab
    Set {
        /// primary, secondary oder appshot
        name: String,
        /// z. B. rightalt oder ctrl+alt+space
        chord: String,
    },
    /// Ereignis an den laufenden Tell-Prozess schicken (für Compositor-Bindungen, z. B. Hyprland `bind`/`bindr`)
    #[command(hide = true)]
    Fire {
        name: String,
        /// press oder release
        edge: String,
    },
}

#[derive(Subcommand, Debug)]
enum MicCmd {
    /// Mikrofone auflisten (Linux: PipeWire/Pulse über pactl)
    List,
    /// Mikrofon wählen (`auto` = automatisch)
    Set { id: String },
}

#[derive(Subcommand, Debug)]
enum DictionaryCmd {
    /// Begriffe und Aliase
    List,
    /// Begriff hinzufügen; mit --heard zusätzlich Alias „gehört → Begriff“
    Add {
        term: String,
        /// So hört die Erkennung den Begriff (wird Alias)
        #[arg(long)]
        heard: Option<String>,
    },
    /// Begriff (samt seiner Aliase) entfernen; mit --alias den Alias „gehört“ entfernen
    Remove {
        term: String,
        /// Das Argument ist ein Alias (gehört), kein Begriff
        #[arg(long)]
        alias: bool,
    },
}

#[derive(Subcommand, Debug)]
enum SnippetCmd {
    /// Aktive Snippets
    List,
    /// Snippet anlegen oder (gleicher Auslöser) Text ersetzen
    Add { trigger: String, text: String },
    /// Snippet löschen (ID oder Auslöser)
    Remove { id_or_trigger: String },
}

// MARK: Ausgabe

struct Out {
    json: bool,
    code: i32,
    stdout: String,
    stderr: String,
}

impl Out {
    fn new(json: bool) -> Self {
        Self { json, code: 0, stdout: String::new(), stderr: String::new() }
    }

    /// Erfolg: JSON (mit `ok: true`) oder die menschliche Zeile(n)
    fn ok(&mut self, mut fields: Value, human: impl FnOnce() -> String) {
        if self.json {
            if let Value::Object(o) = &mut fields {
                o.entry("ok").or_insert(Value::Bool(true));
            }
            self.stdout = pretty(&fields);
        } else {
            let mut h = human();
            if !h.ends_with('\n') {
                h.push('\n');
            }
            self.stdout = h;
        }
    }

    fn fail(&mut self, code: &str, message: impl Into<String>, exit: i32) {
        let message = message.into();
        self.code = exit;
        if self.json {
            self.stdout = pretty(&json!({"ok": false, "error": {"code": code, "message": message}}));
        } else {
            self.stderr = format!("Fehler: {message}\n");
        }
    }
}

fn pretty(v: &Value) -> String {
    let mut s = serde_json::to_string_pretty(v).unwrap_or_else(|_| "{}".into());
    s.push('\n');
    s
}

// MARK: Einstieg

pub fn run(args: &[String], ctx: &Ctx) -> Outcome {
    let json_requested = args.iter().skip(1).any(|a| a == "--json");
    let cli = match Cli::try_parse_from(args) {
        Ok(c) => c,
        Err(e) => {
            use clap::error::ErrorKind;
            if matches!(e.kind(), ErrorKind::DisplayHelp | ErrorKind::DisplayVersion | ErrorKind::DisplayHelpOnMissingArgumentOrSubcommand) {
                let code = if e.kind() == ErrorKind::DisplayHelpOnMissingArgumentOrSubcommand { 2 } else { 0 };
                let text = e.render().to_string();
                return if code == 0 { Outcome { code, stdout: text, stderr: String::new() } } else { Outcome { code, stdout: String::new(), stderr: text } };
            }
            let mut out = Out::new(json_requested);
            let msg = e.to_string();
            let first = msg.lines().next().unwrap_or("Eingabefehler").trim_start_matches("error: ").to_string();
            if json_requested {
                out.fail("usage", first, 2);
            } else {
                out.code = 2;
                out.stderr = e.render().to_string();
            }
            return Outcome { code: out.code, stdout: out.stdout, stderr: out.stderr };
        }
    };
    let mut out = Out::new(cli.json);
    dispatch(&cli.cmd, ctx, &mut out);
    Outcome { code: out.code, stdout: out.stdout, stderr: out.stderr }
}

fn dispatch(cmd: &Cmd, ctx: &Ctx, out: &mut Out) {
    match cmd {
        Cmd::Status => status(ctx, out),
        Cmd::Doctor => doctor(ctx, out),
        Cmd::Setup(args) => setup(args, ctx, out),
        Cmd::McpConfig => mcp_config(ctx, out),
        Cmd::Api => api(ctx, out),
        Cmd::Mcp => mcp(ctx, out),
        Cmd::Config { action } => config_cmd(action, ctx, out),
        Cmd::Trigger { action } => trigger_cmd(action, ctx, out),
        Cmd::Mic { action } => mic_cmd(action, ctx, out),
        Cmd::Dictionary { action } => dictionary_cmd(action, ctx, out),
        Cmd::Snippet { action } => snippet_cmd(action, ctx, out),
        Cmd::Postprocess { text, no_glossary, no_snippets } => postprocess_cmd(text, *no_glossary, *no_snippets, ctx, out),
        Cmd::Transcribe { wav, threads } => transcribe_cmd(wav, *threads, ctx, out),
        Cmd::Recover { transcribe: false } => recover_cmd(ctx, out),
        Cmd::Recover { transcribe: true } => recover_transcribe(ctx, out),
        Cmd::Correct { text, id } => correct_cmd(text, id.as_deref(), ctx, out),
        Cmd::History { query, since, until, limit } => history_cmd(query.as_deref(), since.as_deref(), until.as_deref(), limit.as_deref(), ctx, out),
        Cmd::Webhook { action } => webhook_cmd(action, ctx, out),
        #[cfg(unix)]
        Cmd::Ui { port, no_open } => linux::ui(*port, *no_open, ctx, out),
        Cmd::Selfcheck => selfcheck(ctx, out),
        #[cfg(target_os = "linux")]
        Cmd::ClipboardServe { probe } => clipboard_serve(*probe, out),
        #[cfg(unix)]
        Cmd::Daemon => linux::daemon(ctx, out),
        #[cfg(unix)]
        Cmd::Dictate { action } => linux::dictate(action, ctx, out),
        #[cfg(unix)]
        Cmd::Update => linux::update(ctx, out),
    }
}

fn load_config(ctx: &Ctx) -> Config {
    Config::load(&ctx.paths().config())
}

fn now_secs() -> f64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs_f64()).unwrap_or(0.0)
}

/// Einstellung `model-dir`, sonst `<home>/models/<modell>`, sonst das mitgelieferte `models/<modell>` neben der Binärdatei
/// (wie die Windows-App). Fehlt beides, zeigt der Pfad in den Datenordner.
fn model_dir(ctx: &Ctx, cfg: &Config, paths: &Paths) -> std::path::PathBuf {
    let dir = cfg.string("model-dir");
    if !dir.is_empty() {
        return std::path::PathBuf::from(dir);
    }
    let in_home = paths.models().join(cfg.string("model"));
    match &ctx.bundle_dir {
        Some(b) if !in_home.is_dir() && b.join("models").join(cfg.string("model")).is_dir() => b.join("models").join(cfg.string("model")),
        _ => in_home,
    }
}

/// `<home>/models/cohere-…`, sonst das mitgelieferte neben der Binärdatei
fn cohere_dir(ctx: &Ctx, paths: &Paths) -> std::path::PathBuf {
    let in_home = paths.models().join(crate::asr::COHERE_MODEL_NAME);
    match &ctx.bundle_dir {
        Some(b) if !in_home.is_dir() && b.join("models").join(crate::asr::COHERE_MODEL_NAME).is_dir() => b.join("models").join(crate::asr::COHERE_MODEL_NAME),
        _ => in_home,
    }
}

/// Ort der ONNX Runtime im Datenordner
fn runtime_path(ctx: &Ctx, paths: &Paths) -> std::path::PathBuf {
    let (prefix, suffix) = match ctx.os.as_str() {
        "windows" => ("", ".dll"),
        "macos" => ("lib", ".dylib"),
        _ => ("lib", ".so"),
    };
    paths.home.join("runtime").join(format!("{prefix}onnxruntime{suffix}"))
}

fn engine_spec(ctx: &Ctx, cfg: &Config, paths: &Paths) -> crate::asr::EngineSpec {
    crate::asr::EngineSpec {
        engine: cfg.string("asr-engine"),
        parakeet_dir: model_dir(ctx, cfg, paths),
        cohere_dir: cohere_dir(ctx, paths),
        runtime: runtime_path(ctx, paths),
        threads: crate::asr::auto_threads(cfg.int("num-threads")),
        language: cfg.string("cohere-language"),
        config: Some(paths.config()),
        mode: crate::asr::CohereMode::parse(&cfg.string("cohere-mode")),
    }
}

/// Zustand von Cohere für `status --json` und `doctor --json`
fn cohere_json(spec: &crate::asr::EngineSpec, problem: Option<&str>) -> Value {
    json!({
        "selected": spec.wants_cohere(), "ready": problem.is_none(), "problem": problem,
        "engine_built": crate::asr::COHERE_BUILT, "dir": spec.cohere_dir.display().to_string(),
        "present": crate::asr::cohere_complete(&spec.cohere_dir), "language": spec.language, "mode": spec.mode.as_str(),
        "license": "Apache-2.0 (Cohere Labs)",
    })
}

fn triggers_json(cfg: &Config) -> Value {
    let mut m = Map::new();
    for t in TriggerId::ALL {
        let c = cfg.string(&format!("trigger.{}", t.as_str()));
        m.insert(t.as_str().into(), if c.is_empty() { Value::Null } else { Value::String(c) });
    }
    Value::Object(m)
}

// MARK: status / doctor

fn status(ctx: &Ctx, out: &mut Out) {
    let paths = ctx.paths();
    let cfg = load_config(ctx);
    let backend = ctx.backend();
    let dir = model_dir(ctx, &cfg, &paths);
    let present = crate::asr::model_complete(&dir);
    let spec = engine_spec(ctx, &cfg, &paths);
    let cohere_problem = spec.cohere_problem();
    let active = if spec.wants_cohere() && cohere_problem.is_none() { crate::asr::ENGINE_COHERE } else { crate::asr::ENGINE_PARAKEET };
    let pending = RecordingStore::new(paths.recordings()).pending();
    let glossary = GlossaryStore::at_home(&paths.home).load();
    let snippet_count = SnippetStore::at_home(&paths.home).active().len();
    let listening = ctx.probe.socket_alive(&ctx.socket_path());
    out.ok(
        json!({
            "version": VERSION, "os": ctx.os, "arch": ctx.arch, "home": paths.home.display().to_string(),
            "backend": {"kind": backend.backend, "session_type": backend.session_type, "compositor": backend.compositor},
            "model": {"name": cfg.string("model"), "dir": dir.display().to_string(), "present": present, "num_threads": cfg.int("num-threads"),
                      "threads": crate::asr::auto_threads(cfg.int("num-threads")), "engine_built": cfg!(feature = "sherpa")},
            "asr_engine": spec.engine, "active_engine": active, "cohere": cohere_json(&spec, cohere_problem.as_deref()),
            "mic": {"selected": if cfg.string("mic").is_empty() { Value::Null } else { Value::String(cfg.string("mic")) }, "avoid_bluetooth": cfg.bool("avoid-bluetooth-mic")},
            "triggers": triggers_json(&cfg),
            "listener": {"socket": ctx.socket_path().display().to_string(), "alive": listening},
            "pending_sessions": pending.len(),
            "glossary": {"terms": glossary.terms.len(), "aliases": glossary.aliases.len()},
            "snippets": snippet_count,
        }),
        || {
            let (name, present) = if active == crate::asr::ENGINE_COHERE { (crate::asr::COHERE_MODEL_NAME.to_string(), true) } else { (cfg.string("model"), present) };
            format!(
                "Tell {VERSION} auf {}/{} ({})\nDatenordner: {}\nModell: {} ({})\nOffene Aufnahmen: {}\nGlossar: {} Begriffe, {} Aliase · Snippets: {}",
                ctx.os, ctx.arch, backend.backend.as_str(), paths.home.display(), name,
                if present { "da" } else { "fehlt" }, pending.len(), glossary.terms.len(), glossary.aliases.len(), snippet_count
            )
        },
    );
}

struct Check {
    id: &'static str,
    ok: bool,
    required: bool,
    detail: String,
}

fn doctor(ctx: &Ctx, out: &mut Out) {
    let paths = ctx.paths();
    let cfg = load_config(ctx);
    let backend = ctx.backend();
    let linux = ctx.os == "linux";
    let windows = ctx.os == "windows";
    let mut checks: Vec<Check> = Vec::new();

    // Werkzeuge
    let tool_names: &[&str] = if linux { &["wtype", "wl-copy", "wl-paste", "ydotool", "xdotool", "hyprctl", "pactl", "parec", "pw-record", "arecord"] } else { &[] };
    let mut tools = Map::new();
    for t in tool_names {
        tools.insert(t.to_string(), Value::Bool(ctx.runner.exists(t)));
    }
    let has = |t: &str| ctx.runner.exists(t);

    // Einfügen
    // ehrlich: ohne wtype tippt ydotool über /dev/uinput, das muss dann beschreibbar sein
    let uinput_writable = ctx.probe.writable("/dev/uinput");
    let ydotool = linux && backend.session_type != "x11" && !has("wtype") && has("ydotool");
    let (inj_kind, inj_missing): (&str, Vec<&str>) = if windows {
        ("SendInput", vec![])
    } else if backend.session_type == "x11" {
        ("xdotool", if has("xdotool") { vec![] } else { vec!["xdotool"] })
    } else if ydotool {
        ("wl-copy+ydotool", ["wl-copy", "wl-paste"].into_iter().filter(|t| !has(t)).chain((!uinput_writable).then_some("/dev/uinput (beschreibbar)")).collect())
    } else {
        ("wl-copy+wtype", ["wtype", "wl-copy", "wl-paste"].into_iter().filter(|t| !has(t)).collect())
    };
    checks.push(Check {
        id: "injector",
        ok: inj_missing.is_empty() && backend.backend != crate::platform::HotkeyBackend::Unsupported,
        required: true,
        detail: if inj_missing.is_empty() { format!("{inj_kind} bereit") } else { format!("{inj_kind}: fehlt {}", inj_missing.join(", ")) },
    });

    // Aufnahme: dieselbe Wahl wie der Dienst (pw-record mit --raw, sonst arecord); ohne sie gibt es kein Diktat
    if linux {
        let capture = crate::platform::mic::capture_command(&*ctx.runner, None).map(|c| c.program.to_string()).map_err(|e| e.to_string());
        checks.push(Check {
            id: "capture",
            ok: capture.is_ok(),
            required: true,
            detail: match capture {
                Ok(program) => format!("Aufnahme über {program}"),
                Err(e) => format!("kein Aufnahmeprogramm: {e}"),
            },
        });
    }

    // Tasten
    // ehrlich: nur „ok“, wo Tell die Taste zum Halten wirklich selbst bekommt
    // unter X11 zählt, ob der laufende Dienst die Taste wirklich hält; läuft er nicht, ein Probegriff auf die eingestellten Tasten
    let x11_state = || -> Result<String, String> {
        #[cfg(unix)]
        let sock = crate::daemon::socket_path((ctx.env)("XDG_RUNTIME_DIR").as_deref(), &paths.home);
        #[cfg(not(unix))]
        let sock = (ctx.env)("XDG_RUNTIME_DIR")
            .filter(|v| !v.is_empty())
            .map(|d| std::path::PathBuf::from(d).join("tell.sock"))
            .unwrap_or_else(|| paths.home.join("tell.sock"));
        if let Some((ok, detail)) = ctx.probe.daemon_hotkey(&sock) {
            return if ok { Ok(format!("der Dienst meldet: {detail}")) } else { Err(format!("der Dienst meldet: {detail}")) };
        }
        let chords: Vec<(TriggerId, Chord)> = [TriggerId::Primary, TriggerId::Secondary]
            .into_iter()
            .filter_map(|t| {
                let c = cfg.string(&format!("trigger.{}", t.as_str()));
                (!c.is_empty()).then(|| Chord::parse(&c).map(|c| (t, c)).map_err(|e| format!("trigger.{}: {e}", t.as_str())))
            })
            .collect::<Result<_, _>>()?;
        if chords.is_empty() {
            return Err("keine Diktat-Taste eingestellt".into());
        }
        ctx.probe.x11_grab(&chords).map(|()| "Probegriff auf die eingestellten Tasten gelungen".into())
    };
    let (hotkey_ok, hotkey_detail) = crate::platform::hold_to_talk(&backend, &has, &x11_state);
    checks.push(Check { id: "hotkey", ok: hotkey_ok, required: true, detail: hotkey_detail });
    // GNOME und KDE unter Wayland: gibt es das GlobalShortcuts-Portal wirklich? Ehrlich geprüft, nie angenommen.
    let portal = (backend.backend == crate::platform::HotkeyBackend::WaylandPortal).then(|| portal_check(ctx, &backend));
    if let Some((ok, detail)) = &portal {
        checks.push(Check { id: "portal", ok: *ok, required: false, detail: detail.clone() });
    }

    // Modell
    let dir = model_dir(ctx, &cfg, &paths);
    let files: Vec<Value> = crate::asr::model_files(&dir).into_iter().map(|(p, ok)| json!({"file": p.file_name().map(|n| n.to_string_lossy().to_string()), "present": ok})).collect();
    let present = crate::asr::model_complete(&dir);
    let spec = engine_spec(ctx, &cfg, &paths);
    let cohere_problem = spec.cohere_problem();
    let cohere_active = spec.wants_cohere() && cohere_problem.is_none();
    // nötig ist das Modell, das wirklich läuft: Cohere, sonst (auch als Rückfall) Parakeet
    checks.push(if cohere_active {
        Check { id: "model", ok: true, required: true, detail: format!("{} (vollständig)", spec.cohere_dir.display()) }
    } else {
        Check { id: "model", ok: present, required: true, detail: format!("{} ({})", dir.display(), if present { "vollständig" } else { "unvollständig oder fehlt" }) }
    });
    if spec.wants_cohere() {
        checks.push(Check {
            id: "cohere",
            ok: cohere_problem.is_none(),
            required: false,
            detail: match &cohere_problem {
                None => format!("bereit ({}, {})", spec.language, spec.mode.as_str()),
                Some(why) => format!("nicht nutzbar, Rückfall auf Parakeet: {why}"),
            },
        });
    }
    let built: Vec<&str> = [(cfg!(feature = "sherpa"), "sherpa-onnx"), (crate::asr::COHERE_BUILT, "Cohere ONNX")].iter().filter(|(on, _)| *on).map(|(_, n)| *n).collect();
    checks.push(Check {
        id: "engine",
        ok: crate::asr::ENGINE_BUILT,
        required: false,
        detail: if built.is_empty() { "ohne Feature `sherpa` gebaut: keine Erkennung in dieser Binärdatei".into() } else { format!("{} eingebaut", built.join(" und ")) },
    });

    // Mikrofon
    let mut mic = json!({"supported": linux, "devices": 0, "selected": Value::Null, "chosen": Value::Null, "error": Value::Null});
    if linux {
        match PactlMicSource::new(ctx.runner.clone()).list() {
            Ok(devices) => {
                let sel = cfg.string("mic");
                let chosen = choose_mic(&devices, Some(&sel), cfg.bool("avoid-bluetooth-mic"));
                mic["devices"] = json!(devices.len());
                mic["selected"] = if sel.is_empty() { Value::Null } else { json!(sel) };
                match &chosen {
                    Ok(d) => mic["chosen"] = json!(d.id),
                    Err(e) => mic["error"] = json!(e.to_string()),
                }
                checks.push(Check { id: "mic", ok: chosen.is_ok(), required: true, detail: chosen.map(|d| d.name.clone()).unwrap_or_else(|e| e.to_string()) });
            }
            Err(e) => {
                mic["error"] = json!(e.to_string());
                checks.push(Check { id: "mic", ok: false, required: true, detail: e.to_string() });
            }
        }
    } else {
        mic["error"] = json!("Geräteliste nur in der Tell-App (Menü Mikrofon)");
        checks.push(Check { id: "mic", ok: true, required: false, detail: "Tell nimmt über WASAPI auf; das Gerät wählst du im Menü der Tell-App, ohne Wahl gilt das Standardgerät von Windows".into() });
    }

    // uinput
    let uinput = json!({"present": ctx.probe.exists("/dev/uinput"), "writable": uinput_writable});
    if linux {
        checks.push(Check {
            id: "uinput",
            ok: uinput_writable,
            required: ydotool,
            detail: if ydotool { "nötig: ydotool tippt über /dev/uinput".into() } else { "optional: /dev/uinput (nur für ydotool ohne wtype nötig)".into() },
        });
    }

    let socket = ctx.socket_path();
    let problems: Vec<String> = checks.iter().filter(|c| !c.ok && c.required).map(|c| format!("{}: {}", c.id, c.detail)).collect();
    let all_ok = problems.is_empty();
    let model_json = json!({"name": cfg.string("model"), "dir": dir.display().to_string(), "present": present, "files": files, "num_threads": cfg.int("num-threads"), "threads": crate::asr::auto_threads(cfg.int("num-threads")), "engine_built": cfg!(feature = "sherpa")});
    let checks_json: Vec<Value> = checks.iter().map(|c| json!({"id": c.id, "ok": c.ok, "required": c.required, "detail": c.detail})).collect();
    let human_lines: Vec<String> = checks.iter().map(|c| format!("[{}] {}: {}", if c.ok { "ok" } else if c.required { "FEHLT" } else { "Hinweis" }, check_label(c.id), c.detail)).collect();
    let json_body = json!({
        "ok": all_ok, "version": VERSION, "os": ctx.os, "arch": ctx.arch, "home": paths.home.display().to_string(),
        "backend": {"kind": backend.backend, "session_type": backend.session_type, "compositor": backend.compositor, "reason": backend.reason},
        "model": model_json, "asr_engine": spec.engine, "cohere": cohere_json(&spec, cohere_problem.as_deref()), "mic": mic, "triggers": triggers_json(&cfg),
        "listener": {"socket": socket.display().to_string(), "alive": ctx.probe.socket_alive(&socket)},
        "tools": Value::Object(tools), "uinput": uinput,
        "injector": {"kind": inj_kind, "missing": inj_missing},
        "checks": checks_json, "problems": problems,
    });
    out.ok(json_body, || {
        let mut s = format!("Tell {VERSION} · {}/{} · {}\n", ctx.os, ctx.arch, backend.backend.as_str());
        s.push_str(&human_lines.join("\n"));
        s.push_str(if all_ok { "\nAlles bereit." } else { "\nNicht bereit, siehe FEHLT." });
        s
    });
    if !all_ok {
        out.code = 1;
    }
}

/// Version des `org.freedesktop.portal.GlobalShortcuts`-Portals aus der Ausgabe von `gdbus` (`(<uint32 1>,)`) oder `busctl` (`u 1`)
fn portal_version(output: &str) -> Option<u32> {
    let after = output.split("uint32").nth(1).or_else(|| output.trim().strip_prefix("u "))?;
    after.trim_start().chars().take_while(char::is_ascii_digit).collect::<String>().parse().ok()
}

/// (verfügbar, Erklärung): fragt den laufenden Portal-Dienst nach `GlobalShortcuts`
fn portal_check(ctx: &Ctx, backend: &BackendDetection) -> (bool, String) {
    let desktop = backend.compositor.clone().unwrap_or_else(|| "Wayland".into());
    let gdbus = ["call", "--session", "--timeout", "3", "--dest", "org.freedesktop.portal.Desktop", "--object-path", "/org/freedesktop/portal/desktop", "--method", "org.freedesktop.DBus.Properties.Get", "org.freedesktop.portal.GlobalShortcuts", "version"];
    let busctl = ["--user", "get-property", "org.freedesktop.portal.Desktop", "/org/freedesktop/portal/desktop", "org.freedesktop.portal.GlobalShortcuts", "version"];
    let opts = RunOptions::default();
    let answer = if ctx.runner.exists("gdbus") {
        ctx.runner.run("gdbus", &gdbus, &opts)
    } else if ctx.runner.exists("busctl") {
        ctx.runner.run("busctl", &busctl, &opts)
    } else {
        return (false, format!("{desktop}: Portal nicht prüfbar (gdbus und busctl fehlen). Tell dictate toggle auf eine Taste legen: GNOME Einstellungen → Tastatur → Tastenkürzel anpassen, KDE Systemeinstellungen → Tastenkürzel"));
    };
    let how_to = "Tell bindet das Portal noch nicht selbst an. Lege ein eigenes Tastenkürzel auf `tell dictate toggle` (GNOME: Einstellungen → Tastatur → Tastenkürzel anpassen → Eigene Kürzel; KDE: Systemeinstellungen → Tastenkürzel → Befehl hinzufügen): einmal drücken startet, nochmal drücken fügt ein";
    match answer {
        Ok(o) if o.status == 0 => match portal_version(&String::from_utf8_lossy(&o.stdout)) {
            Some(v) => (true, format!("{desktop}: Portal org.freedesktop.portal.GlobalShortcuts Version {v} ist da. {how_to}")),
            None => (false, format!("{desktop}: Portal antwortet unverständlich. {how_to}")),
        },
        _ => (false, format!("{desktop}: kein GlobalShortcuts-Portal (ein aktuelles xdg-desktop-portal-gnome oder -kde mit GlobalShortcuts fehlt oder ist zu alt). {how_to}")),
    }
}

/// Deutscher Name einer Prüfung für die menschliche Ausgabe (im JSON bleibt die `id`)
fn check_label(id: &str) -> &'static str {
    match id {
        "injector" => "Einfügen",
        "capture" => "Aufnahme",
        "hotkey" => "Diktat-Taste",
        "model" => "Modell",
        "engine" => "Erkennung",
        "cohere" => "Cohere Transcribe 2.0 Nano",
        "mic" => "Mikrofon",
        "uinput" => "uinput",
        "portal" => "GlobalShortcuts-Portal",
        _ => "Prüfung",
    }
}

// MARK: setup / onboard

const FEATURES: &[&str] = &[
    "Überall diktieren: lokal sprechen, Text ins aktive Feld einfügen.",
    "Wörter & Snippets: eigene Schreibweisen lernen und Textbausteine abrufen.",
    "Meetings & Clips: Meetings mit Einverständnis aufnehmen, Mikrofon und Call-Ton getrennt, auf Wunsch nur Text ohne Audiodatei. Unter Linux in tell ui über PipeWire; Clips gibt es dort noch nicht.",
    "Geräte-Sync: Tell auf mehreren Geräten nutzen, Ende-zu-Ende verschlüsselt und ohne Konto. Unter Linux in tell ui.",
    "Agent-Verbindung: tell mcp-config für Claude Code, Codex, Cursor und Antigravity. Der lokale MCP-Server hat unter Linux 18 Werkzeuge.",
];
const MAURITZ_PROMPT: &str = "Wie heißt du — oder welches Wort schreibt jede App bei dir falsch?";
const GEMERKT: &str = "Gemerkt — weitere Wörter jederzeit mit `tell dictionary add` oder `tell correct`.";

fn doctor_snapshot(ctx: &Ctx) -> Value {
    let mut result = Out::new(true);
    doctor(ctx, &mut result);
    serde_json::from_str(&result.stdout).expect("doctor erzeugt JSON")
}

fn readiness(snapshot: &Value, cfg: &Config) -> String {
    let mut lines = vec![format!("Backend: {}", show(&snapshot["backend"]["kind"]))];
    if let Some(checks) = snapshot["checks"].as_array() {
        for check in checks {
            let id = check["id"].as_str().unwrap_or_default();
            if ["mic", "hotkey", "model", "engine", "capture", "injector"].contains(&id) {
                let state = if check["ok"] == true { "OK" } else if check["required"] == true { "FEHLT" } else { "Hinweis" };
                lines.push(format!("[{state}] {}: {}", check_label(id), show(&check["detail"])));
            }
        }
    }
    lines.push(format!("Bluetooth-Schutz bei automatischer Mikrofonwahl: {}", if cfg.bool("avoid-bluetooth-mic") { "an" } else { "aus" }));
    if snapshot["ok"] != true {
        lines.push("Noch nicht vollständig bereit. Details: tell doctor".into());
    }
    lines.join("\n")
}

fn prompt(input: &mut dyn BufRead, output: &mut dyn Write, question: &str) -> io::Result<Option<String>> {
    write!(output, "{question} ")?;
    output.flush()?;
    let mut line = String::new();
    if input.read_line(&mut line)? == 0 {
        return Err(io::Error::new(io::ErrorKind::UnexpectedEof, "Eingabe beendet; Setup nicht gespeichert"));
    }
    let trimmed = line.trim();
    Ok((!trimmed.is_empty()).then(|| trimmed.to_string()))
}

fn interactive_setup(input: &mut dyn BufRead, output: &mut dyn Write, cfg: &Config, ctx: &Ctx) -> io::Result<SetupArgs> {
    writeln!(output, "Schritt 1 · Start-Check & Einstellungen\n{}", readiness(&doctor_snapshot(ctx), cfg))?;
    let hotkey = prompt(input, output, &format!("Diktat-Taste [{}] (Enter behält sie):", cfg.string("trigger.primary")))?;
    let style = prompt(input, output, &format!("Stilpräferenz auto/light/raw [{}] (Enter behält sie; gilt ab dem nächsten Diktat):", cfg.string("style")))?;
    writeln!(output, "\nSchritt 2 · Der Mauritz-Moment")?;
    let word = prompt(input, output, MAURITZ_PROMPT)?;
    let alias = if word.is_some() {
        prompt(input, output, "Gehört als (optional, z. B. Moritz):")?.into_iter().collect()
    } else {
        vec![]
    };
    Ok(SetupArgs { word, alias, hotkey, style })
}

fn setup(args: &SetupArgs, ctx: &Ctx, out: &mut Out) {
    let mut cfg = load_config(ctx);
    let no_flags = args.word.is_none() && args.hotkey.is_none() && args.style.is_none();
    let interactive = no_flags && !out.json && ctx.probe.is_terminal();
    let chosen;
    let args = if interactive {
        let Some((mut input, mut output)) = ctx.probe.stdio() else {
            return out.fail("input_unavailable", "Terminal nicht verfügbar", 1);
        };
        chosen = match interactive_setup(&mut *input, &mut *output, &cfg, ctx) {
            Ok(a) => a,
            Err(e) => return out.fail("input_closed", e.to_string(), 1),
        };
        &chosen
    } else {
        args
    };

    // Alle Eingaben vor der ersten Änderung prüfen, auch im Terminalmodus.
    let hotkey = match args.hotkey.as_deref() {
        Some(h) => match config::parse_value(&config::def("trigger.primary").expect("Konfigurationsschlüssel"), h) {
            Ok(v) => {
                let chord = show(&v);
                for id in [TriggerId::Secondary, TriggerId::Appshot] {
                    if cfg.string(&format!("trigger.{}", id.as_str())) == chord {
                        return out.fail("chord_in_use", format!("„{chord}“ gehört schon zu {}", id.as_str()), 2);
                    }
                }
                Some(chord)
            }
            Err(e) => return config_error(out, &e),
        },
        None => None,
    };
    if let Some(style) = args.style.as_deref() {
        if let Err(e) = config::parse_value(&config::def("style").expect("Konfigurationsschlüssel"), style) {
            return config_error(out, &e);
        }
    }
    let term = args.word.as_deref().map(str::trim);
    let mut aliases = Vec::new();
    if let Some(term) = term {
        if !crate::glossary::valid_term(term) {
            return out.fail("invalid_term", "Name/Wort: 1 bis 64 Zeichen, kein Zeilenumbruch", 2);
        }
        for alias in &args.alias {
            let heard = crate::glossary::heard_key(alias);
            if !crate::glossary::valid_term(&heard) || heard == term {
                return out.fail("invalid_alias", format!("Ungültiger oder gleicher Alias „{alias}“"), 2);
            }
            if !aliases.contains(&heard) {
                aliases.push(heard);
            }
        }
        let store = GlossaryStore::at_home(&ctx.home());
        if !store.add_term(term) && !store.load().terms.iter().any(|t| t == term) {
            return out.fail("not_saved", "Wort nicht gespeichert (Glossar voll oder Dateifehler)", 1);
        }
        for heard in &aliases {
            if store.load().aliases.get(heard).is_some_and(|fixed| fixed == term) {
                continue;
            }
            if !store.set_alias(heard, term) {
                return out.fail("not_saved", format!("Alias „{heard}“ nicht gespeichert"), 1);
            }
        }
    }
    for (key, value) in [("trigger.primary", hotkey.as_deref()), ("style", args.style.as_deref())] {
        if let Some(value) = value {
            if let Err(e) = cfg.set(key, value) {
                return config_error(out, &e);
            }
        }
    }
    let snapshot = doctor_snapshot(ctx);
    let config = json!({
        "trigger.primary": cfg.string("trigger.primary"),
        "style": cfg.string("style"),
        "avoid-bluetooth-mic": cfg.bool("avoid-bluetooth-mic"),
    });
    out.ok(json!({
        "learned": {"term": term, "aliases": aliases},
        "config": config,
        "doctor_ok": snapshot["ok"],
        "features": FEATURES,
        "mcp_command": "tell mcp-config --json",
    }), || {
        let mut steps = if interactive {
            String::new()
        } else {
            format!("Schritt 1 · Start-Check & Einstellungen\n{}\nTaste: {} · Stilpräferenz: {} (gilt ab dem nächsten Diktat)",
                readiness(&snapshot, &cfg), cfg.string("trigger.primary"), cfg.string("style"))
        };
        if hotkey.is_some() {
            steps.push_str("\nTaste gespeichert. Unter Linux: nach dem Diktat Dienst neu starten (systemctl --user restart tell); bei Wayland zusätzlich die Compositor-Taste anpassen.");
        }
        if !interactive {
            steps.push_str("\n\nSchritt 2 · Der Mauritz-Moment\n");
        } else {
            steps.push('\n');
        }
        if let Some(term) = term {
            steps.push_str(&format!("{term} — {GEMERKT}"));
        } else {
            steps.push_str(&format!("{MAURITZ_PROMPT}\nBeispiel: tell setup --word Mauritz --alias Moritz"));
        }
        steps.push_str("\n\nSchritt 3 · Was Tell alles kann\n");
        steps.push_str(&FEATURES.join("\n"));
        steps
    });
}

// MARK: MCP-Konfiguration und lokaler stdio-Server

fn mcp_server_config(ctx: &Ctx) -> Value {
    // Nach einem Update bleibt die Linux-Installation unter current erreichbar.
    let current = ctx.home().join("current/bin/tell");
    let command = if ctx.os == "linux" && ctx.probe.exists(&current.to_string_lossy()) {
        current.display().to_string()
    } else {
        ctx.tell_exe.clone()
    };
    json!({"command": command, "args": ["mcp"], "env": {"TELL_HOME": ctx.home().display().to_string()}})
}

// MARK: Agent-API finden und CLI in den PATH

/// Fester Wunsch-Port der lokalen Agent-API. Ist er belegt, wählt die App einen freien Port und schreibt ihn in die Portdatei.
pub const API_PORT: u16 = 47_731;
/// Portdatei im Datenordner: eine Zeile mit der Portnummer, atomar geschrieben, solange die App läuft
pub const API_PORT_FILE: &str = "api.port";

/// Port der laufenden App aus `<home>/api.port`; `None`, wenn die Datei fehlt oder keinen gültigen Port enthält
pub fn read_api_port(home: &std::path::Path) -> Option<u16> {
    let raw = std::fs::read_to_string(home.join(API_PORT_FILE)).ok()?;
    raw.trim().parse::<u16>().ok().filter(|p| *p != 0)
}

/// Ordner für den Kommandozeilen-Starter: `<Velopack-Ordner>\bin` neben `current\` (die Deinstallation räumt ihn mit
/// weg), sonst `bin` neben `tell.exe`
pub fn cli_bin_dir(exe: &std::path::Path) -> std::path::PathBuf {
    let dir = exe.parent().unwrap_or(std::path::Path::new("."));
    let velopack = dir.file_name().is_some_and(|n| n.to_string_lossy().eq_ignore_ascii_case("current"));
    match dir.parent() {
        Some(root) if velopack => root.join("bin"),
        _ => dir.join("bin"),
    }
}

/// Inhalt von `tell.cmd`: ruft genau diese `tell.exe` mit allen Argumenten auf. `%` im Pfad wird verdoppelt, sonst
/// läse `cmd` ihn als Variable (`C:\Users\a%PATH%b\…`).
pub fn cli_shim(exe: &std::path::Path) -> String {
    format!("@echo off\r\n\"{}\" %*\r\n", exe.display().to_string().replace('%', "%%"))
}

/// `PATH` des Benutzers mit `dir` am Ende. `None`: schon enthalten (ohne Groß-/Kleinschreibung, ohne Schrägstrich am Ende).
pub fn path_with(current: &str, dir: &str) -> Option<String> {
    // `PATH`-Einträge dürfen in Anführungszeichen stehen (`"C:\Program Files\x"`); Windows sucht trotzdem dort
    let norm = |p: &str| p.trim().trim_matches('"').trim().trim_end_matches(['\\', '/']).to_ascii_lowercase();
    let want = norm(dir);
    if current.split(';').any(|p| norm(p) == want) {
        return None;
    }
    let base = current.trim_end_matches(';');
    Some(if base.is_empty() { dir.to_string() } else { format!("{base};{dir}") })
}

fn api(ctx: &Ctx, out: &mut Out) {
    let home = ctx.home();
    let Some(port) = read_api_port(&home) else {
        out.fail("api_not_running", "Tell läuft nicht oder hat noch keinen API-Port gemeldet. Starte Tell und versuche es erneut.", 1);
        return;
    };
    let addr = std::net::SocketAddr::from(([127, 0, 0, 1], port));
    if std::net::TcpStream::connect_timeout(&addr, std::time::Duration::from_millis(500)).is_err() {
        out.fail("api_not_running", "Tell antwortet nicht auf dem gemeldeten Port (veraltete Portdatei). Starte Tell und versuche es erneut.", 1);
        return;
    }
    let base = format!("http://127.0.0.1:{port}");
    let v = json!({"port": port, "url": format!("{base}/v1"), "mcp": format!("{base}/mcp"), "fixedPort": port == API_PORT,
        "auth": "Authorization: Bearer <Token aus Tell › Einstellungen › Agents>"});
    out.ok(v, || format!("REST: {base}/v1\nMCP:  {base}/mcp\nToken: Tell › Einstellungen › Agents › Token erstellen"));
}

fn mcp_config(ctx: &Ctx, out: &mut Out) {
    let server = mcp_server_config(ctx);
    let servers = json!({"tell": server});
    let cli = json!(["tell status --json", "tell doctor --json", "tell transcribe <wav> --json",
        "tell dictionary list --json", "tell snippets list --json", "tell correct <text> --json", "tell setup --json",
        "tell history [--query <text>] [--since <iso|24h|7d>] [--until <iso>] [--limit <1..50>] --json"]);
    let privacy = "Tell läuft lokal über stdio, ohne Port und ohne Token. Der verbundene Agent kann das Wörterbuch lesen/ändern und Textbausteine lesen (keine, die nach Passwort oder Schlüssel aussehen). Diktate liest er nur mit Freigabe in Tell, Meetings nur einzeln freigegebene, Aufnahmen nie. „Agent-Zugriff sperren“ in Tell schließt alles sofort. Agent-Clients können Tool-Ergebnisse ihrerseits übertragen.";
    out.ok(json!({"mcpServers": servers, "cli": cli, "privacy": privacy}), || {
        format!("Claude Code / Cursor / Antigravity: diesen MCP-Block in den Client übernehmen:\n{}\nCodex (config.toml):\n[mcp_servers.tell]\ncommand = {}\nargs = [\"mcp\"]\n[mcp_servers.tell.env]\nTELL_HOME = {}\n\nCLI (JSON):\n{}\n\n{privacy}",
            pretty(&json!({"mcpServers": servers})), server["command"], server["env"]["TELL_HOME"],
            cli.as_array().unwrap().iter().map(show).collect::<Vec<_>>().join("\n"))
    });
}

fn mcp_tools(ctx: &Ctx) -> Value {
    let empty = json!({"type": "object", "properties": {}, "additionalProperties": false});
    let mut list = json!([
        {"name": "status", "description": "Lokaler Tell-Status, keine Diktate.", "inputSchema": empty},
        {"name": "doctor", "description": "Lokale Systemprüfung.", "inputSchema": empty},
        {"name": "dictionary_list", "description": "Persönliches Wörterbuch (Begriffe und Aliase).", "inputSchema": empty},
        {"name": "dictionary_add", "description": "Begriff und optionalen Alias lokal speichern; nur auf Wunsch des Nutzers.", "inputSchema": {
            "type": "object", "properties": {"term": {"type": "string"}, "heard": {"type": "string"}},
            "required": ["term"], "additionalProperties": false
        }, "annotations": {"readOnlyHint": false, "destructiveHint": true, "idempotentHint": true, "openWorldHint": false}},
        {"name": "snippets_list", "description": "Lokale Snippet-Auslöser (ohne Snippet-Texte).", "inputSchema": empty}
    ]);
    let all = list.as_array_mut().unwrap();
    all.extend(crate::connections::tools());
    // Werkzeuge des App-Servers dazu; bei gleichem Namen gilt das des Kerns
    if let Some(Value::Array(more)) = desktop_mcp(ctx, "tools/list", &json!({})).and_then(|mut r| r["result"].get_mut("tools").map(Value::take)) {
        for tool in more {
            if !all.iter().any(|t| t["name"] == tool["name"]) {
                all.push(tool);
            }
        }
    }
    list
}

/// Antwort des App-Servers auf eine MCP-Methode; `None`, wenn diese Fassung keinen mitbringt
fn desktop_mcp(ctx: &Ctx, method: &str, params: &Value) -> Option<Value> {
    #[cfg(unix)]
    {
        ctx.desktop.as_ref()?.mcp(&ctx.home(), &json!({"jsonrpc": "2.0", "id": 0, "method": method, "params": params}))
    }
    #[cfg(not(unix))]
    {
        let _ = (ctx, method, params);
        None
    }
}

fn rpc_error(id: Value, code: i32, message: &str) -> Value {
    json!({"jsonrpc": "2.0", "id": id, "error": {"code": code, "message": message}})
}

fn mcp_call(params: &Value, ctx: &Ctx) -> Result<Value, (i32, String)> {
    let own = |(code, message): (i32, &str)| (code, message.to_string());
    let name = params["name"].as_str().ok_or_else(|| own((-32602, "Tool-Name fehlt")))?;
    if CORE_TOOLS.contains(&name) || crate::connections::tools().iter().any(|t| t["name"] == name) {
        return core_mcp_call(params, ctx).map_err(own);
    }
    match desktop_mcp(ctx, "tools/call", params) {
        Some(mut reply) if reply["error"].is_null() => Ok(reply["result"].take()),
        Some(reply) => Err((reply["error"]["code"].as_i64().unwrap_or(-32603) as i32, reply["error"]["message"].as_str().unwrap_or("Interner Fehler").to_string())),
        None => Err(own((-32602, "Unbekanntes Tool"))),
    }
}

const CORE_TOOLS: [&str; 5] = ["status", "doctor", "dictionary_list", "dictionary_add", "snippets_list"];

fn core_mcp_call(params: &Value, ctx: &Ctx) -> Result<Value, (i32, &'static str)> {
    let name = params["name"].as_str().ok_or((-32602, "Tool-Name fehlt"))?;
    let empty = Map::new();
    let arguments = match params.get("arguments") {
        Some(value) => value.as_object().ok_or((-32602, "arguments muss ein Objekt sein"))?,
        None => &empty,
    };
    if crate::connections::tools().iter().any(|tool| tool["name"] == name) {
        return match crate::connections::Connections::new(&ctx.home()).operation(name, &json!(arguments)) {
            Ok(data) => Ok(json!({"content":[{"type":"text","text":data.to_string()}],"structuredContent":data,"isError":false})),
            Err(e) if e.0 == 400 => Err((-32602,"Ungültige Parameter")),
            Err(e) => Ok(json!({"content":[{"type":"text","text":e.1}],"isError":true})),
        };
    }
    if name != "dictionary_add" && !arguments.is_empty() {
        return Err((-32602, "Tool erwartet keine Argumente"));
    }
    if matches!(name, "dictionary_list" | "dictionary_add" | "snippets_list") && !crate::history::Access::load(&ctx.home()).words() {
        return Ok(json!({"content": [{"type": "text", "text": crate::history::WORDS_OFF_HINT}], "isError": true}));
    }
    let mut o = Out::new(true);
    match name {
        "status" => status(ctx, &mut o),
        "doctor" => doctor(ctx, &mut o),
        "dictionary_list" => dictionary_cmd(&DictionaryCmd::List, ctx, &mut o),
        "dictionary_add" => {
            if arguments.keys().any(|k| k != "term" && k != "heard") {
                return Err((-32602, "Unbekanntes Argument"));
            }
            let term = arguments.get("term").and_then(Value::as_str).ok_or((-32602, "term muss ein String sein"))?.to_string();
            let heard = arguments.get("heard").map(|v| v.as_str().map(str::to_string).ok_or((-32602, "heard muss ein String sein"))).transpose()?;
            dictionary_cmd(&DictionaryCmd::Add {term, heard}, ctx, &mut o);
        }
        "snippets_list" => {
            let triggers: Vec<String> = SnippetStore::at_home(&ctx.home()).active().into_iter().map(|s| s.trigger).collect();
            o.ok(json!({"count": triggers.len(), "triggers": triggers}), String::new);
        }
        _ => return Err((-32602, "Unbekanntes Tool")),
    }
    Ok(json!({"content": [{"type": "text", "text": o.stdout}], "isError": o.code != 0}))
}

fn mcp_response(request: &Value, ctx: &Ctx) -> Option<Value> {
    let id = request.get("id").cloned().unwrap_or(Value::Null);
    if request["jsonrpc"] != "2.0" || request["method"].as_str().is_none() || !(id.is_null() || id.is_string() || id.is_i64() || id.is_u64()) {
        return Some(rpc_error(Value::Null, -32600, "Ungültige JSON-RPC-Anfrage"));
    }
    // Notifications bekommen nie eine Antwort und führen keine Tool-Aufrufe aus.
    if request.get("id").is_none() {
        return None;
    }
    let method = request["method"].as_str().unwrap();
    // Alles mit Inhalt steht unter dem Schalter „Agent-Zugriff sperren“, wie bei `/v1` und `/mcp`
    if matches!(method, "tools/list" | "tools/call" | "resources/list" | "resources/read") {
        let home = ctx.home();
        return crate::connections::sealed(|| crate::connections::lock_set(&home), || mcp_answer(id.clone(), method, &request["params"], ctx))
            .unwrap_or_else(|| Some(rpc_error(id, -32004, "Agent-Zugriff ist in Tell gesperrt.")));
    }
    mcp_answer(id, method, &request["params"], ctx)
}

fn mcp_answer(id: Value, method: &str, params: &Value, ctx: &Ctx) -> Option<Value> {
    let result = match method {
        "initialize" => {
            let version = match params["protocolVersion"].as_str() {
                Some(v @ ("2024-11-05" | "2025-03-26" | "2025-06-18" | "2025-11-25")) => v,
                Some(_) => "2025-11-25",
                None => return Some(rpc_error(id, -32602, "protocolVersion fehlt")),
            };
            json!({"protocolVersion": version, "capabilities": {"tools": {}, "resources":{}}, "serverInfo": {"name": "tell", "version": VERSION}})
        }
        "ping" => json!({}),
        "resources/list" => crate::connections::Connections::new(&ctx.home()).resources(),
        "resources/read" => match crate::connections::Connections::new(&ctx.home()).resource(params["uri"].as_str().unwrap_or("")) {
            Ok(value) => value,
            Err(_) => return Some(rpc_error(id,-32002,"Resource not found")),
        },
        "tools/list" => json!({"tools": mcp_tools(ctx)}),
        "tools/call" => match mcp_call(params, ctx) {
            Ok(v) => v,
            Err((code, message)) => return Some(rpc_error(id, code, &message)),
        },
        _ => return Some(rpc_error(id, -32601, "Unbekannte Methode")),
    };
    Some(json!({"jsonrpc": "2.0", "id": id, "result": result}))
}

fn mcp(ctx: &Ctx, out: &mut Out) {
    if out.json {
        return out.ok(json!({"transport": "stdio", "tools": mcp_tools(ctx)}), String::new);
    }
    let Some((mut input, mut output)) = ctx.probe.stdio() else {
        return out.fail("input_unavailable", "stdio nicht verfügbar", 1);
    };
    let result = (|| -> io::Result<()> {
        loop {
            // MCP stdio: eine Nachricht pro Zeile, ohne unbegrenzte Eingabepuffer.
            const MAX_MESSAGE: u64 = 1024 * 1024;
            let mut line = Vec::new();
            let count = (&mut input).take(MAX_MESSAGE + 1).read_until(b'\n', &mut line)?;
            if count == 0 {
                return Ok(());
            }
            let too_large = count as u64 > MAX_MESSAGE;
            let response = if too_large {
                Some(rpc_error(Value::Null, -32600, "Nachricht zu groß"))
            } else {
                match serde_json::from_slice::<Value>(&line) {
                    Ok(v) => mcp_response(&v, ctx),
                    Err(_) => Some(rpc_error(Value::Null, -32700, "Ungültiges JSON")),
                }
            };
            if let Some(v) = response {
                writeln!(output, "{v}")?;
                output.flush()?;
            }
            if too_large {
                return Ok(());
            }
        }
    })();
    if let Err(e) = result {
        out.fail("stdio", e.to_string(), 1);
    }
}

// MARK: config

fn type_json(e: &Entry) -> Value {
    let mut m = Map::new();
    let name = match &e.ty {
        ValueType::Bool => "bool",
        ValueType::Int { min, max } => {
            m.insert("range".into(), json!([min, max]));
            "int"
        }
        ValueType::Enum { values } => {
            m.insert("values".into(), json!(values));
            "enum"
        }
        ValueType::List { values } => {
            m.insert("values".into(), json!(values));
            "list"
        }
        ValueType::String => "string",
        ValueType::Chord => "chord",
    };
    m.insert("type".into(), json!(name));
    Value::Object(m)
}

fn entry_json(e: &Entry) -> Value {
    let mut o = match type_json(e) {
        Value::Object(o) => o,
        _ => Map::new(),
    };
    o.insert("key".into(), json!(e.key));
    o.insert("value".into(), e.value.clone());
    o.insert("default".into(), e.default.clone());
    o.insert("is_default".into(), json!(e.is_default));
    o.insert("description".into(), json!(e.description));
    Value::Object(o)
}

fn show(v: &Value) -> String {
    match v {
        Value::String(s) if s.is_empty() => "(leer)".into(),
        Value::String(s) => s.clone(),
        other => other.to_string(),
    }
}

fn config_error(out: &mut Out, e: &config::ConfigError) {
    let exit = if matches!(e, config::ConfigError::Write(_)) { 1 } else { 2 };
    out.fail(e.code(), e.to_string(), exit);
}

fn config_cmd(action: &ConfigCmd, ctx: &Ctx, out: &mut Out) {
    let path = ctx.paths().config();
    let mut cfg = Config::load(&path);
    match action {
        ConfigCmd::List => {
            let entries = cfg.list();
            out.ok(json!({"path": path.display().to_string(), "entries": entries.iter().map(entry_json).collect::<Vec<_>>()}), || {
                entries.iter().map(|e| format!("{} = {}{}", e.key, show(&e.value), if e.is_default { "  (Standard)" } else { "" })).collect::<Vec<_>>().join("\n")
            });
        }
        ConfigCmd::Get { key } => match cfg.get(key) {
            Ok(e) => out.ok(entry_json(&e), || show(&e.value)),
            Err(e) => config_error(out, &e),
        },
        ConfigCmd::Set { key, value } => {
            let previous = cfg.get(key).ok().map(|e| e.value);
            match cfg.set(key, value) {
                Ok(e) => {
                    let mut body = entry_json(&e);
                    body["previous"] = previous.unwrap_or(Value::Null);
                    out.ok(body, || format!("{} = {}", e.key, show(&e.value)));
                }
                Err(e) => config_error(out, &e),
            }
        }
    }
}

// MARK: trigger

fn trigger_cmd(action: &TriggerCmd, ctx: &Ctx, out: &mut Out) {
    let path = ctx.paths().config();
    let mut cfg = Config::load(&path);
    match action {
        TriggerCmd::List => {
            let items: Vec<Value> = TriggerId::ALL
                .iter()
                .map(|t| {
                    let key = format!("trigger.{}", t.as_str());
                    let chord = cfg.string(&key);
                    let default = config::def(&key).and_then(|d| d.default.as_str().map(str::to_string)).unwrap_or_default();
                    json!({"name": t.as_str(), "chord": if chord.is_empty() { Value::Null } else { json!(chord) }, "default": if default.is_empty() { Value::Null } else { json!(default) }})
                })
                .collect();
            out.ok(json!({"triggers": items}), || {
                TriggerId::ALL
                    .iter()
                    .map(|t| {
                        let c = cfg.string(&format!("trigger.{}", t.as_str()));
                        format!("{} = {}", t.as_str(), if c.is_empty() { "(aus)".to_string() } else { c })
                    })
                    .collect::<Vec<_>>()
                    .join("\n")
            });
        }
        TriggerCmd::Set { name, chord } => {
            let Some(id) = TriggerId::parse(name) else {
                return out.fail("unknown_trigger", format!("unbekannter Trigger „{name}“ (primary, secondary oder appshot)"), 2);
            };
            // dieselbe Kombination nicht doppelt belegen
            if let Ok(c) = Chord::parse(chord) {
                for other in TriggerId::ALL.into_iter().filter(|o| *o != id) {
                    if cfg.string(&format!("trigger.{}", other.as_str())) == c.canonical() {
                        return out.fail("chord_in_use", format!("„{}“ gehört schon zu {}", c.canonical(), other.as_str()), 2);
                    }
                }
            }
            let key = format!("trigger.{}", id.as_str());
            match cfg.set(&key, chord) {
                Ok(e) => {
                    let value = e.value.as_str().unwrap_or("").to_string();
                    out.ok(json!({"name": id.as_str(), "chord": if value.is_empty() { Value::Null } else { json!(value) }}), || {
                        format!("{} = {}", id.as_str(), if value.is_empty() { "(aus)" } else { &value })
                    });
                }
                Err(e) => config_error(out, &e),
            }
        }
        #[cfg(unix)]
        TriggerCmd::Escape { recording_id, edge } => {
            let body = json!({"cmd":"escape", "recording_id":recording_id, "down":edge == "press"});
            match crate::daemon::request_json(&linux::socket(ctx), &body) {
                Ok(reply) => out.ok(reply, String::new),
                Err(e) => out.fail("not_running", e.to_string(), 1),
            }
        }
        TriggerCmd::Fire { name, edge } => {
            let Some(id) = TriggerId::parse(name) else {
                return out.fail("unknown_trigger", format!("unbekannter Trigger „{name}“ (primary, secondary oder appshot)"), 2);
            };
            let pressed = match edge.as_str() {
                "press" => true,
                "release" => false,
                _ => return out.fail("usage", format!("Flanke „{edge}“ unbekannt (press oder release)"), 2),
            };
            match trigger_socket::send(&ctx.socket_path(), id, pressed) {
                Ok(()) => out.ok(json!({"trigger": id.as_str(), "edge": edge}), || format!("{} {edge}", id.as_str())),
                Err(e) => out.fail("not_running", format!("{e} (läuft Tell?)"), 1),
            }
        }
    }
}

// MARK: mic

fn mic_json(d: &MicDevice, selected: &str, chosen: Option<&str>) -> Value {
    json!({"id": d.id, "name": d.name, "bluetooth": d.bluetooth, "default": d.default, "selected": d.id == selected, "auto_choice": chosen == Some(d.id.as_str())})
}

fn mic_source(ctx: &Ctx) -> Result<Box<dyn MicSource>, MicError> {
    if ctx.os == "linux" {
        Ok(Box::new(PactlMicSource::new(ctx.runner.clone())))
    } else {
        Err(MicError::Unsupported(format!("{}: Das Mikrofon wählst du im Menü der Tell-App (WASAPI); ohne Wahl gilt das Standardgerät von Windows", ctx.os)))
    }
}

fn mic_error(out: &mut Out, e: MicError) {
    let code = match &e {
        MicError::Unsupported(_) => "unsupported_platform",
        MicError::ToolMissing(_) => "tool_missing",
        MicError::NoDevice => "no_device",
        MicError::OnlyBluetooth => "only_bluetooth",
        MicError::Command { .. } => "command_failed",
    };
    out.fail(code, e.to_string(), 1);
}

fn mic_cmd(action: &MicCmd, ctx: &Ctx, out: &mut Out) {
    let path = ctx.paths().config();
    let mut cfg = Config::load(&path);
    let source = match mic_source(ctx) {
        Ok(s) => s,
        Err(e) => return mic_error(out, e),
    };
    let devices = match source.list() {
        Ok(d) => d,
        Err(e) => return mic_error(out, e),
    };
    let selected = cfg.string("mic");
    let avoid = cfg.bool("avoid-bluetooth-mic");
    match action {
        MicCmd::List => {
            let auto = choose_mic(&devices, Some(&selected), avoid);
            let auto_id = auto.as_ref().ok().map(|d| d.id.clone());
            let list: Vec<Value> = devices.iter().map(|d| mic_json(d, &selected, auto_id.as_deref())).collect();
            out.ok(
                json!({"devices": list, "selected": if selected.is_empty() { Value::Null } else { json!(selected) }, "avoid_bluetooth": avoid,
                       "auto_choice": auto_id, "auto_error": auto.as_ref().err().map(|e| e.to_string())}),
                || {
                    if devices.is_empty() {
                        return "Keine Mikrofone gefunden.".to_string();
                    }
                    devices
                        .iter()
                        .map(|d| {
                            format!(
                                "{} {}{}{}  [{}]",
                                if auto_id.as_deref() == Some(d.id.as_str()) { "*" } else { " " },
                                d.name,
                                if d.bluetooth { " (Bluetooth)" } else { "" },
                                if d.default { " (Standard)" } else { "" },
                                d.id
                            )
                        })
                        .collect::<Vec<_>>()
                        .join("\n")
                },
            );
        }
        MicCmd::Set { id } => {
            if id == "auto" {
                if let Err(e) = cfg.set("mic", "") {
                    return config_error(out, &e);
                }
                return out.ok(json!({"selected": Value::Null}), || "Mikrofon: automatisch".into());
            }
            let Some(d) = devices.iter().find(|d| &d.id == id) else {
                return out.fail("unknown_mic", format!("Mikrofon „{id}“ nicht gefunden (siehe `tell mic list`)"), 2);
            };
            if let Err(e) = cfg.set("mic", id) {
                return config_error(out, &e);
            }
            let warning = (d.bluetooth && avoid).then(|| "Bluetooth-Mikrofon ausdrücklich gewählt; avoid-bluetooth-mic gilt nur für die automatische Wahl".to_string());
            out.ok(json!({"selected": d.id, "name": d.name, "bluetooth": d.bluetooth, "warning": warning}), || {
                format!("Mikrofon: {}{}", d.name, warning.as_ref().map(|w| format!("\nHinweis: {w}")).unwrap_or_default())
            });
        }
    }
}

// MARK: dictionary

fn dictionary_cmd(action: &DictionaryCmd, ctx: &Ctx, out: &mut Out) {
    let store = GlossaryStore::at_home(&ctx.home());
    match action {
        DictionaryCmd::List => {
            let g = store.load();
            let aliases: Vec<Value> = g.aliases.iter().map(|(h, f)| json!({"heard": h, "fixed": f})).collect();
            out.ok(json!({"path": store.path().display().to_string(), "terms": g.terms, "aliases": aliases}), || {
                let mut lines: Vec<String> = g.terms.clone();
                lines.extend(g.aliases.iter().map(|(h, f)| format!("{h} -> {f}")));
                if lines.is_empty() { "Glossar ist leer.".into() } else { lines.join("\n") }
            });
        }
        DictionaryCmd::Add { term, heard } => {
            let t = term.trim();
            if !crate::glossary::valid_term(t) {
                return out.fail("invalid_term", format!("„{term}“ ist kein gültiger Begriff (1 bis {} Zeichen, kein Zeilenumbruch)", crate::glossary::MAX_TERM_LENGTH), 2);
            }
            if let Some(h) = heard {
                let heard = crate::glossary::heard_key(h);
                if !crate::glossary::valid_term(&heard) || heard == t {
                    return out.fail("invalid_alias", format!("Alias „{h}“ → „{t}“ ungültig oder gleich"), 2);
                }
                let glossary = store.load();
                if !glossary.terms.iter().any(|term| term == t) && glossary.terms.len() >= crate::glossary::MAX_TERMS {
                    return out.fail("not_saved", "Glossar voll", 1);
                }
                let known = glossary.aliases.get(&heard).is_some_and(|fixed| fixed == t) && glossary.terms.iter().any(|term| term == t);
                if known || store.set_alias(&heard, t) {
                    return out.ok(json!({"term": t, "heard": heard, "alias": true}), || format!("{heard} -> {t}"));
                }
                return out.fail("not_saved", format!("Alias „{h}“ → „{t}“ nicht gespeichert"), 1);
            }
            let added = store.add_term(t);
            let known = !added && store.load().terms.iter().any(|x| x == t);
            if !added && !known {
                return out.fail("not_saved", format!("„{t}“ nicht gespeichert (Grenze von {} Begriffen oder Dateifehler)", crate::glossary::MAX_TERMS), 1);
            }
            out.ok(json!({"term": t, "added": added, "reason": if added { Value::Null } else { json!("exists") }}), || {
                if added { format!("Hinzugefügt: {t}") } else { format!("Schon da: {t}") }
            });
        }
        DictionaryCmd::Remove { term, alias } => {
            let removed = if *alias { store.remove_alias(term) } else { store.remove_term(term) };
            if !removed {
                return out.fail("not_found", format!("{} „{term}“ nicht im Glossar", if *alias { "Alias" } else { "Begriff" }), 1);
            }
            out.ok(json!({"removed": term, "alias": alias}), || format!("Entfernt: {term}"));
        }
    }
}

// MARK: snippet

fn snippet_json(s: &snippets::Snippet) -> Value {
    json!({"id": s.id, "trigger": s.trigger, "text": s.text, "rev": s.rev, "device": s.device, "updated": s.updated})
}

fn snippet_cmd(action: &SnippetCmd, ctx: &Ctx, out: &mut Out) {
    let store = SnippetStore::at_home(&ctx.home());
    match action {
        SnippetCmd::List => {
            let active = store.active();
            out.ok(json!({"path": store.path().display().to_string(), "count": active.len(), "snippets": active.iter().map(snippet_json).collect::<Vec<_>>()}), || {
                if active.is_empty() {
                    "Keine Snippets.".into()
                } else {
                    active.iter().map(|s| format!("{}  ->  {}", s.trigger, s.text.replace('\n', "⏎"))).collect::<Vec<_>>().join("\n")
                }
            });
        }
        SnippetCmd::Add { trigger, text } => match store.upsert(trigger, text, now_secs()) {
            AddResult::Added(s) => out.ok(json!({"result": "added", "snippet": snippet_json(&s)}), || format!("Hinzugefügt: {}", s.trigger)),
            AddResult::Updated(s) => out.ok(json!({"result": "updated", "snippet": snippet_json(&s)}), || format!("Aktualisiert: {}", s.trigger)),
            AddResult::Invalid(why) => out.fail("invalid_snippet", why, 2),
        },
        SnippetCmd::Remove { id_or_trigger } => {
            let active = store.active();
            let key = snippets::key(id_or_trigger);
            let Some(hit) = active.iter().find(|s| &s.id == id_or_trigger || (!key.is_empty() && snippets::key(&s.trigger) == key)) else {
                return out.fail("not_found", format!("Snippet „{id_or_trigger}“ nicht gefunden"), 1);
            };
            if store.remove(&hit.id, now_secs()) {
                out.ok(json!({"removed": hit.id, "trigger": hit.trigger}), || format!("Entfernt: {}", hit.trigger));
            } else {
                out.fail("not_saved", "Snippet ließ sich nicht entfernen (Dateifehler)", 1);
            }
        }
    }
}

// MARK: postprocess / transcribe / recover

fn postprocess_cmd(text: &str, no_glossary: bool, no_snippets: bool, ctx: &Ctx, out: &mut Out) {
    let home = ctx.home();
    let glossary = if no_glossary { GlossaryData::default() } else { GlossaryStore::at_home(&home).load() };
    let snips = if no_snippets { vec![] } else { SnippetStore::at_home(&home).active() };
    let values = PlaceholderValues::now();
    let fill = |t: &str| snippets::fill_placeholders(t, &values);
    let f = pipeline::finish_with(text, &glossary, &snips, &[], &fill, &finish_options(&home, &load_config(ctx), None));
    out.ok(
        json!({"input": text, "text": f.text, "snapped": f.snapped, "loops": f.loops,
               "snippets": f.snippet_hits.iter().map(|h| json!({"trigger": h.trigger, "spoken": h.spoken, "alone": h.alone})).collect::<Vec<_>>()}),
        || f.text.clone(),
    );
}

#[cfg(any(feature = "sherpa", feature = "cohere-onnx"))]
fn transcribe_cmd(wav_path: &str, threads: Option<i32>, ctx: &Ctx, out: &mut Out) {
    use crate::asr::{transcribe_long, AsrOutcome, Watchdog};
    let cfg = load_config(ctx);
    let mut spec = engine_spec(ctx, &cfg, &ctx.paths());
    spec.threads = threads.unwrap_or(spec.threads);
    let pcm = match crate::wav::read_f32(Path::new(wav_path)) {
        Ok(p) => p,
        Err(e) => return out.fail("bad_wav", e.to_string(), 2),
    };
    if pcm.channels != 1 || pcm.sample_rate != 16_000 {
        return out.fail("bad_wav", format!("{} Hz / {} Kanäle statt 16 kHz mono", pcm.sample_rate, pcm.channels), 2);
    }
    let t_load = std::time::Instant::now();
    let loaded = match crate::asr::load_engine(&spec) {
        Ok(l) => l,
        Err(e) => return out.fail("model_unavailable", e.to_string(), 1),
    };
    let load_ms = t_load.elapsed().as_secs_f64() * 1000.0;
    let (engine, fallback) = (loaded.engine, loaded.fallback);
    let samples = pcm.samples;
    let t0 = std::time::Instant::now();
    // wie ein Diktat: mit zweitem Lauf an den Sprechpausen und Schrift-Sperre
    let dog = Watchdog::new(engine.clone(), std::time::Duration::from_secs(600));
    match transcribe_long(&dog, &samples, 16_000) {
        Ok(raw) => {
            let AsrOutcome { text, confidence, status, reason } = AsrOutcome::judge(Ok(&raw), &engine.languages(), || crate::asr::has_speech(&samples, 16_000));
            let ms = t0.elapsed().as_secs_f64() * 1000.0;
            let seconds = samples.len() as f64 / 16_000.0;
            out.ok(json!({"text": text, "seconds": seconds, "load_ms": load_ms, "elapsed_ms": ms, "rtf": if seconds > 0.0 { ms / 1000.0 / seconds } else { 0.0 }, "threads": spec.threads, "engine": engine.name(), "fallback": fallback,
                          "status": status.as_str(), "reason": reason, "confidence": confidence}), || text.clone());
        }
        Err(e) => out.fail("transcribe_failed", e.to_string(), 1),
    }
}

#[cfg(not(any(feature = "sherpa", feature = "cohere-onnx")))]
fn transcribe_cmd(_wav: &str, _threads: Option<i32>, _ctx: &Ctx, out: &mut Out) {
    out.fail("feature_disabled", "Diese Binärdatei hat keine Spracherkennung. Mit `cargo build --release --features sherpa` bauen.", 1);
}

fn recover_cmd(ctx: &Ctx, out: &mut Out) {
    let store = RecordingStore::new(ctx.paths().recordings());
    match store.recover() {
        Ok(pending) => {
            let items: Vec<Value> = pending
                .iter()
                .map(|p| json!({"id": p.id, "state": p.state, "wav": p.wav.display().to_string(), "seconds": p.seconds, "text": p.text, "partial": p.partial, "quarantined": p.quarantined, "notUnderstood": p.not_understood}))
                .collect();
            out.ok(json!({"count": pending.len(), "sessions": items}), || {
                if pending.is_empty() {
                    "Nichts offen.".into()
                } else {
                    pending
                        .iter()
                        .map(|p| {
                            let note = if p.quarantined { " (Erkennung hing hier, kommt nur ausdrücklich dran)" } else if p.not_understood { " (nicht verstanden, kommt nur ausdrücklich dran)" } else if p.partial { " (unvollständig)" } else { "" };
                            format!("{}  {:.1} s{note}  {}", p.id, p.seconds, p.text.as_deref().map(|t| format!("Text gesichert: {t}")).unwrap_or_else(|| "nur Audio".into()))
                        })
                        .collect::<Vec<_>>()
                        .join("\n")
                }
            });
        }
        Err(e) => out.fail("io", format!("Aufnahmen nicht lesbar: {e}"), 1),
    }
}

/// `tell recover --transcribe`: über den laufenden Dienst (warmes Modell), sonst mit eigener Erkennung
fn recover_transcribe(ctx: &Ctx, out: &mut Out) {
    #[cfg(unix)]
    if let Ok(v) = crate::daemon::request_json(&linux::socket(ctx), &json!({"cmd": "recover"})) {
        return caught_up(v, out);
    }
    let cfg = load_config(ctx);
    let engine = match local_engine(&cfg, ctx) {
        Ok(e) => e,
        Err(e) => return out.fail("model_unavailable", e, 1),
    };
    let home = ctx.paths().home;
    let rec_dir = ctx.paths().recordings();
    let meta_dir = rec_dir.clone();
    let post = move |id: &str, raw: &str| {
        let app = crate::history::read_meta(&meta_dir, id).app;
        post_text(&home, raw, app.as_deref())
    };
    let items = RecordingStore::new(rec_dir).catch_up_for(&*engine, &post, true, None);
    let done = items.iter().filter(|i| i.text.is_some()).count();
    caught_up(json!({"ok": true, "count": items.len(), "transcribed": done, "sessions": items}), out);
}

fn caught_up(v: Value, out: &mut Out) {
    if v["ok"] != true {
        let (code, message) = (v["error"]["code"].as_str().unwrap_or("recover"), v["error"]["message"].as_str().unwrap_or("unbekannter Fehler"));
        return out.fail(code, message, 1);
    }
    let failed = v["sessions"].as_array().map(|a| a.iter().filter(|i| i["error"].is_string()).count()).unwrap_or(0);
    let human = v["sessions"]
        .as_array()
        .map(|a| {
            a.iter()
                .map(|i| match i["text"].as_str() {
                    Some(t) => format!("{}  {t}", i["id"].as_str().unwrap_or("")),
                    None => format!("{}  offen: {}", i["id"].as_str().unwrap_or(""), i["error"].as_str().unwrap_or("")),
                })
                .collect::<Vec<_>>()
                .join("\n")
        })
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "Nichts offen.".into());
    out.ok(v, || human);
    if failed > 0 {
        out.code = 1;
    }
}

/// `tell history`: Diktatverlauf für Agents, rein lesend. Eingaben werden vor allem anderen streng geprüft (Exit 2, der
/// Fehler nennt nur den Parameter, nie den Wert); ohne Freigabe in `mcp-access.json` kommt `enabled: false` mit Exit 0.
fn webhook_cmd(action: &WebhookCmd, ctx: &Ctx, out: &mut Out) {
    use crate::webhooks;
    let home = ctx.home();
    match action {
        WebhookCmd::Test { target } => match webhooks::send_test(&home, target, &webhooks::SystemTransport) {
            Ok(r) => {
                let human = format!("webhook.test an {}: HTTP {} in {} ms{}", r.endpoint_id, r.http_code, r.millis, if r.delivered { " (zugestellt)" } else { " (nicht zugestellt)" });
                out.ok(json!({"endpoint": r.endpoint_id, "http_code": r.http_code, "delivered": r.delivered, "millis": r.millis}), || human);
                if !r.delivered {
                    out.code = 1;
                }
            }
            Err(e) => {
                let exit = if matches!(e, webhooks::TestError::Send(_)) { 1 } else { 2 };
                out.fail(e.code(), e.to_string(), exit);
            }
        },
        WebhookCmd::Status => {
            let cfg = webhooks::Config::load(&home);
            let endpoints: Vec<Value> = cfg
                .iter()
                .flat_map(|c| &c.endpoints)
                .map(|e| {
                    // nur Schema, Host und Port: der Pfad einer Adresse ist oft selbst das Geheimnis
                    let origin = webhooks::parse_url(&e.url).map(|t| format!("{}://{}:{}", if t.https { "https" } else { "http" }, t.host, t.port)).unwrap_or_else(|err| format!("abgelehnt ({})", err.code()));
                    let secret = webhooks::load_secret(&home, &e.secret_ref).map(|_| "ok".to_string()).unwrap_or_else(|err| err.to_string());
                    json!({"id": e.id, "origin": origin, "events": e.events, "payload_mode": if e.inline { "inline" } else { "id_only" }, "enabled": e.enabled, "secret": secret})
                })
                .collect();
            let log: Vec<Value> = webhooks::log(&home).into_iter().rev().take(20).map(|r| json!({"delivery_id": r["delivery_id"], "endpoint_id": r["endpoint_id"], "event": r["event"], "status": r["status"], "attempts": r["attempts"], "http_code": r["http_code"], "last_error": r["last_error"]})).collect();
            let human = if endpoints.is_empty() {
                "Keine Webhooks konfiguriert (webhooks.json fehlt oder ist leer).".to_string()
            } else {
                let mut lines: Vec<String> = endpoints.iter().map(|e| format!("{} {} {} {} (Secret: {})", e["id"].as_str().unwrap_or(""), e["origin"].as_str().unwrap_or(""), if e["enabled"] == true { "an" } else { "aus" }, e["events"], e["secret"].as_str().unwrap_or(""))).collect();
                lines.extend(log.iter().map(|r| format!("  {} {} {} nach {} Versuch(en)", r["event"].as_str().unwrap_or(""), r["endpoint_id"].as_str().unwrap_or(""), r["status"].as_str().unwrap_or(""), r["attempts"])));
                lines.join("\n")
            };
            out.ok(json!({"endpoints": endpoints, "deliveries": log}), || human);
        }
    }
}

fn history_cmd(query: Option<&str>, since: Option<&str>, until: Option<&str>, limit: Option<&str>, ctx: &Ctx, out: &mut Out) {
    use crate::history;
    let limit = match limit.map(str::trim) {
        None => history::DEFAULT_LIMIT,
        Some(raw) => match raw.parse::<usize>() {
            Ok(n) if (1..=history::MAX_LIMIT).contains(&n) => n,
            _ => return out.fail("invalid_limit", format!("--limit muss eine ganze Zahl von 1 bis {} sein.", history::MAX_LIMIT), 2),
        },
    };
    let query = match query.map(str::trim) {
        Some("") => return out.fail("invalid_query", "--query braucht mindestens ein Wort.", 2),
        other => other.unwrap_or(""),
    };
    let range = match history::range(since, until, now_secs()) {
        Ok(r) => r,
        Err(e) => {
            return out.fail("invalid_date", format!("--{} ist kein gültiges Datum. Erlaubt: ISO 8601 (2026-12-09 oder 2026-12-09T08:00:00Z) oder relativ wie 30m, 24h, 7d, 2w.", e.param), 2);
        }
    };
    let result = history::search(&ctx.home(), &ctx.paths().recordings(), query, &range, limit);
    let human = || -> String {
        if result["enabled"] != true {
            return history::OFF_HINT.to_string();
        }
        let rows = result["dictations"].as_array().map(Vec::as_slice).unwrap_or_default();
        if rows.is_empty() {
            return "Keine Diktate gefunden".into();
        }
        rows.iter()
            .map(|r| {
                let when = r["at"].as_str().map(|a| format!("{} {} UTC", &a[..10], &a[11..16])).unwrap_or_else(|| "?".into());
                let app = r["app"].as_str().map(|a| format!(" ({a})")).unwrap_or_default();
                format!("#{} {when}{app}\n{}", r["id"].as_str().unwrap_or(""), r["text"].as_str().unwrap_or(""))
            })
            .collect::<Vec<_>>()
            .join("\n\n")
    };
    let text = human();
    out.ok(result, || text);
}

/// Stil, Selbstkorrektur, Füllwörter und Form für die Ziel-App: ihr Profil, sonst die Einstellungen
fn finish_options(home: &Path, cfg: &Config, app: Option<&str>) -> pipeline::FinishOptions {
    use crate::config::profiles::resolve;
    let general = resolve(home, cfg, None);
    // unter Linux heißt dieselbe App je nach Paket `slack`, `Slack` oder `com.slack.Slack`
    let named: Vec<_> = app.map(crate::history::app_names).unwrap_or_default().iter().map(|n| resolve(home, cfg, Some(n))).collect();
    let options = named.iter().find(|r| r.profile.is_some()).or_else(|| named.iter().find(|r| r.options.form != general.options.form)).unwrap_or(&general).options.clone();
    #[cfg(unix)]
    if cfg.bool("chameleon") && named.iter().all(|r| r.profile.is_none()) && app.is_some_and(crate::platform::linux::is_terminal) {
        return pipeline::FinishOptions { form: crate::context::StyleProfile::Terminal, ..options };
    }
    options
}

/// Nachbearbeitung wie im Dienst (Glossar, Snippets, Platzhalter aus der Ortszeit, Einstellungen für die Ziel-App)
fn post_text(home: &Path, raw: &str, app: Option<&str>) -> String {
    let values = PlaceholderValues::now();
    let fill = |t: &str| snippets::fill_placeholders(t, &values);
    let options = finish_options(home, &Config::load(&Paths::new(home.to_path_buf()).config()), app);
    pipeline::finish_with(raw, &GlossaryStore::at_home(home).load(), &SnippetStore::at_home(home).active(), &[], &fill, &options).text
}

/// Regeln des Dienstes aus Einstellungen (`config.json`), Freigaben (`mcp-access.json`) und dem Desktop, je Diktat neu gelesen
#[cfg(unix)]
pub fn dictation_rules(home: &Path, backend: crate::platform::HotkeyBackend, runner: Arc<dyn CommandRunner>) -> crate::daemon::Rules {
    use crate::daemon::{Policy, Rules, MAX_RECORDING};
    use crate::platform::linux::{active_app, screen_locked};
    let config = Paths::new(home.to_path_buf()).config();
    let (policy_home, policy_config, post_home) = (home.to_path_buf(), config.clone(), home.to_path_buf());
    let (lock_backend, lock_runner) = (backend.clone(), runner.clone());
    Rules {
        policy: Box::new(move || {
            Policy::decide(crate::history::Access::read(&policy_home).as_ref(), &Config::load(&policy_config), active_app(&backend, &*runner))
        }),
        post: Box::new(move |raw, app| post_text(&post_home, raw, app)),
        activation_mode: Box::new(move || Config::load(&config).activation_mode()),
        screen_locked: Box::new(move || screen_locked(&lock_backend, &*lock_runner)),
        close_mic: None,
        max_recording: MAX_RECORDING,
    }
}

#[cfg(any(feature = "sherpa", feature = "cohere-onnx"))]
fn local_engine(cfg: &Config, ctx: &Ctx) -> Result<crate::asr::SharedEngine, String> {
    crate::asr::load_engine(&engine_spec(ctx, cfg, &ctx.paths())).map(|l| l.engine).map_err(|e| e.to_string())
}

#[cfg(not(any(feature = "sherpa", feature = "cohere-onnx")))]
fn local_engine(_cfg: &Config, _ctx: &Ctx) -> Result<crate::asr::SharedEngine, String> {
    Err("Diese Binärdatei hat keine Spracherkennung und der Dienst läuft nicht".into())
}

/// Korrektur melden: Rohtext und eingefügter Text des Diktats gegen den richtigen Text. Gelernt wird nur mit `auto-learn`;
/// sonst wird die Korrektur nur für später festgehalten.
fn correct_cmd(corrected: &str, id: Option<&str>, ctx: &Ctx, out: &mut Out) {
    let cfg = load_config(ctx);
    let paths = ctx.paths();
    let store = RecordingStore::new(paths.recordings());
    let Some((id, raw, polished)) = store.dictation_text(id) else {
        let what = id.map(|i| format!("Diktat {i}")).unwrap_or_else(|| "Kein zugestelltes Diktat".into());
        return out.fail("not_found", format!("{what} hat keinen gespeicherten Text"), 1);
    };
    if corrected.trim().is_empty() || corrected.trim() == polished.trim() {
        return out.fail("invalid_value", "Der korrigierte Text ist leer oder gleich dem eingefügten", 2);
    }
    let glossary = GlossaryStore::at_home(&paths.home);
    let auto_learn = cfg.bool("auto-learn");
    let learned = if auto_learn { glossary.learn_correction(&raw, &polished, corrected, true) } else { glossary.record_correction(&raw, &polished, corrected) };
    let items: Vec<Value> = learned.iter().map(|l| json!({"heard": l.heard, "canonical": l.canonical, "alias": l.alias_set})).collect();
    out.ok(json!({"id": id, "auto_learn": auto_learn, "learned": items}), || {
        if !auto_learn {
            "Korrektur festgehalten. Lernen ist aus (tell config set auto-learn true).".into()
        } else if learned.is_empty() {
            "Korrektur festgehalten, kein neuer Begriff.".into()
        } else {
            format!("Gelernt: {}", learned.iter().map(|l| format!("{} → {}", l.heard, l.canonical)).collect::<Vec<_>>().join(", "))
        }
    });
}

/// Startprüfung für den Updater: Diese Binärdatei startet, lädt ihre Bibliotheken, liest die Konfiguration, kann Aufnahmen
/// sichern und hat die Erkennung eingebaut (eine Release-Version ohne Erkennung ist kaputt). Endet mit 1, wenn etwas davon
/// nicht geht. Nur Debug-Builds dürfen ohne Erkennung bestehen (Tests).
fn selfcheck(ctx: &Ctx, out: &mut Out) {
    let paths = ctx.paths();
    let cfg = load_config(ctx);
    let dir = paths.recordings();
    let writable = crate::fsutil::ensure_private_dir(&dir).is_ok() && {
        let probe = dir.join(format!(".selfcheck-{}", std::process::id()));
        let ok = std::fs::write(&probe, b"ok").is_ok();
        let _ = std::fs::remove_file(&probe);
        ok
    };
    let spec = engine_spec(ctx, &cfg, &paths);
    let model = crate::asr::model_complete(&spec.parakeet_dir) || (spec.wants_cohere() && crate::asr::cohere_complete(&spec.cohere_dir));
    let engine = crate::asr::ENGINE_BUILT;
    let ok = writable && (engine || cfg!(debug_assertions));
    let body = json!({"ok": ok, "version": VERSION, "engine_built": engine, "recordings_writable": writable, "model_present": model});
    if ok {
        out.ok(body, || format!("Tell {VERSION} startet."));
    } else if !writable {
        out.fail("selfcheck", format!("Aufnahmen unter {} lassen sich nicht sichern", dir.display()), 1);
    } else {
        out.fail("selfcheck", "Diese Version hat keine Spracherkennung eingebaut", 1);
    }
}

#[cfg(target_os = "linux")]
fn clipboard_serve(probe: bool, out: &mut Out) {
    let result = if probe { crate::platform::wl_serve::probe() } else { crate::platform::wl_serve::serve_stdin() };
    if let Err(e) = result {
        out.code = 1;
        out.stderr = format!("{e}\n");
    }
}

// MARK: Linux-Dienst

#[cfg(unix)]
pub use linux::open_browser;

#[cfg(unix)]
mod linux {
    use super::*;
    use crate::daemon::{self, Daemon, End, Engine, Services, Started};
    use crate::platform::linux::{capture_command, source_fingerprint, MicChoice, MicSettings, WarmMic, WaylandInjector};
    use crate::platform::{HotkeyBackend, PasteChord, RunOptions, TextInjector, XdotoolInjector};
    use crate::updater::{self, Updater};
    use std::os::unix::process::CommandExt;
    use std::time::Duration;

    pub(super) fn socket(ctx: &Ctx) -> std::path::PathBuf {
        daemon::socket_path((ctx.env)("XDG_RUNTIME_DIR").as_deref(), &ctx.home())
    }

    fn load_engine(spec: crate::asr::EngineSpec) -> Result<Engine, crate::asr::AsrError> {
        crate::asr::load_service_engine(&spec).map(|l| l.engine)
    }

    /// Mikrofon wie in `tell mic`: ausdrückliche Wahl, sonst automatisch ohne Bluetooth. Ohne `pactl` ist unbekannt, ob das
    /// Standardgerät Bluetooth ist; dann bleibt es nie warm.
    fn probe_mic(runner: &Arc<dyn CommandRunner>, config: &Path) -> Result<MicChoice, String> {
        let cfg = Config::load(config);
        let (device, bluetooth) = if runner.exists("pactl") {
            let devices = PactlMicSource::new(runner.clone()).list().map_err(|e| e.to_string())?;
            let mic = choose_mic(&devices, Some(&cfg.string("mic")), cfg.bool("avoid-bluetooth-mic")).map_err(|e| e.to_string())?;
            (Some(mic.id.clone()), mic.bluetooth)
        } else {
            (None, true)
        };
        let cmd = capture_command(&**runner, device.as_deref()).map_err(|e| e.to_string())?;
        Ok(MicChoice { cmd, bluetooth })
    }

    /// Mikrofon des Dienstes: einmal prüfen, mit Vorpuffer warm halten
    /// Wechselt das Standardgerät oder kommt eines dazu oder weg, wählt der nächste Tastendruck neu.
    fn warm_mic(runner: Arc<dyn CommandRunner>, config: std::path::PathBuf, backend: HotkeyBackend) -> WarmMic {
        let (probe_config, probe_runner, lock_runner) = (config.clone(), runner.clone(), runner.clone());
        WarmMic::new(
            move |_| probe_mic(&probe_runner, &probe_config),
            move || {
                let cfg = Config::load(&config);
                MicSettings { key: format!("{}|{}", cfg.string("mic"), cfg.bool("avoid-bluetooth-mic")), pre_roll_ms: cfg.int("pre-roll") }
            },
            crate::preroll::WARM_FOR,
        )
        .with_fingerprint(move || source_fingerprint(&*runner))
        .with_screen_locked(move || crate::platform::linux::screen_locked(&backend, &*lock_runner))
    }

    /// Tasten unter X11 selbst greifen (halten zum Sprechen); Fehler kommen als Hinweis, `tell trigger fire` geht weiter
    #[cfg(target_os = "linux")]
    fn x11_hotkeys(cfg: &Config, reporter: daemon::HotkeyReporter) -> Result<std::sync::mpsc::Receiver<crate::platform::HotkeyEvent>, String> {
        let mut grab = crate::platform::x11::X11Hotkey::connect()?;
        let mut bound = 0;
        for t in [TriggerId::Primary, TriggerId::Secondary] {
            let chord = cfg.string(&format!("trigger.{}", t.as_str()));
            if chord.is_empty() {
                continue;
            }
            let chord = Chord::parse(&chord).map_err(|e| format!("trigger.{}: {e}", t.as_str()))?;
            grab.register(t, &chord)?;
            bound += 1;
        }
        if bound == 0 {
            return Err("keine Diktat-Taste eingestellt".into());
        }
        let (tx, rx) = std::sync::mpsc::channel();
        let ended = reporter.clone();
        std::thread::Builder::new()
            .name("tell-x11-keys".into())
            .spawn(move || {
                let why = match grab.run(tx) {
                    Err(e) => e.to_string(),
                    Ok(()) => "Verbindung zum X-Server beendet".into(),
                };
                eprintln!("tell: Tastenkürzel unter X11 beendet: {why}");
                ended.report(false, format!("Tastengriff beendet: {why}"));
            })
            .map_err(|e| e.to_string())?;
        reporter.report(true, format!("{bound} Taste(n) belegt"));
        Ok(rx)
    }

    #[cfg(not(target_os = "linux"))]
    fn x11_hotkeys(_cfg: &Config, _reporter: daemon::HotkeyReporter) -> Result<std::sync::mpsc::Receiver<crate::platform::HotkeyEvent>, String> {
        Err("X11-Tastenkürzel werden nur unter Linux unterstützt".into())
    }

    fn injector(ctx: &Ctx, cfg: &Config) -> Box<dyn TextInjector> {
        let backend = ctx.backend();
        if backend.session_type == "x11" {
            return Box::new(XdotoolInjector::new(ctx.runner.clone()));
        }
        let mut w = WaylandInjector::new(ctx.runner.clone(), backend.backend == HotkeyBackend::Hyprland);
        w.paste_chord = PasteChord::parse(&cfg.string("paste-chord")).unwrap_or_default();
        w.restore_clipboard = cfg.bool("restore-clipboard");
        w.restore_delay = Duration::from_millis(cfg.int("paste-restore-delay").max(0) as u64);
        Box::new(w)
    }

    pub(super) fn daemon(ctx: &Ctx, out: &mut Out) {
        let (paths, cfg) = (ctx.paths(), load_config(ctx));
        let spec = engine_spec(ctx, &cfg, &paths);
        let threads = spec.threads;
        let (home, notify_runner) = (paths.home.clone(), ctx.runner.clone());
        // Gerät und Aufnahmeprogramm einmal beim Start prüfen, nicht bei jedem Tastendruck
        let mic = Arc::new(warm_mic(ctx.runner.clone(), paths.config(), ctx.backend().backend));
        let (primed, mic_lock) = (mic.clone(), mic.clone());
        std::thread::spawn(move || primed.prime());
        eprintln!("tell: Erkennung mit {threads} Threads");
        let services = Services {
            recordings: paths.recordings(),
            load_engine: Box::new(move || load_engine(spec)),
            capture: Box::new(move |on_block| mic.start(on_block).map(|(stop, pre_roll)| Started { stop, pre_roll })),
            post: Box::new(move |raw| post_text(&home, raw, None)),
            injector: injector(ctx, &cfg),
            notify: Box::new(move |message| {
                eprintln!("tell: {message}");
                let _ = notify_runner.run("notify-send", &["--app-name=Tell", "Tell", message], &RunOptions::default());
            }),
            patience: Duration::from_secs(120),
        };
        let hook_home = (paths.home.clone(), paths.recordings());
        let interrupted = std::fs::read_dir(paths.recordings()).is_ok_and(|d| d.flatten().any(|e| e.file_name().to_string_lossy().ends_with(".wav.part")));

        let path = socket(ctx);
        let service = match Daemon::bind(&path, services) {
            Ok(d) => d,
            Err(e) => return out.fail("not_started", e.to_string(), 1),
        };
        service.set_escape_backend(ctx.backend().backend, ctx.runner.clone());
        let mut rules = dictation_rules(&paths.home, ctx.backend().backend, ctx.runner.clone());
        rules.close_mic = Some(Box::new(move || mic_lock.close_warm()));
        service.set_rules(rules);
        // Webhooks: ohne webhooks.json passiert hier nichts (ein Dateizugriff je Diktat)
        service.set_dictation_hook(Box::new(move |id, text| crate::webhooks::dictation_created(&hook_home.0, &hook_home.1, id, text)));
        crate::webhooks::resume(&paths.home);
        match trigger_socket::listen(&ctx.socket_path()) {
            Ok(events) => service.follow(events),
            Err(e) => return out.fail("not_started", e.to_string(), 1),
        }
        if ctx.backend().backend == HotkeyBackend::X11 {
            match x11_hotkeys(&cfg, service.hotkey_reporter()) {
                Ok(events) => service.follow(events),
                Err(e) => {
                    service.hotkey_reporter().report(false, e.clone());
                    let message = format!("Diktat-Taste nicht belegt: {e}. Diktieren geht weiter mit `tell dictate toggle`.");
                    eprintln!("tell: {message}");
                    let _ = ctx.runner.run("notify-send", &["--app-name=Tell", "Tell", &message], &RunOptions::default());
                }
            }
        }
        if interrupted && RecordingStore::new(paths.recordings()).recover().is_ok_and(|r| !r.is_empty()) {
            eprintln!("tell: unterbrochene Aufnahme gerettet, siehe `tell recover`");
        }
        let stopper = service.stopper();
        match signal_hook::iterator::Signals::new([signal_hook::consts::SIGTERM, signal_hook::consts::SIGINT]) {
            Ok(mut signals) => {
                std::thread::spawn(move || signals.forever().for_each(|_| stopper.stop()));
            }
            Err(e) => return out.fail("not_started", e.to_string(), 1),
        }
        eprintln!("tell: bereit auf {}", path.display());
        let ended = service.run();
        let _ = std::fs::remove_file(ctx.socket_path());
        let (message, code) = match ended {
            Ok(End::Stopped) => ("beendet".into(), 0),
            Ok(End::Restart) => {
                // dieselbe PID, damit es mit und ohne systemd geht
                let e = std::process::Command::new(ctx.home().join("current/bin/tell")).arg("daemon").exec();
                (format!("Die neue Version startet nicht: {e}"), 1)
            }
            Err(e) => (e.to_string(), e.exit_code()),
        };
        eprintln!("tell: {message}");
        // ohne Aufräumen der C++-Bibliothek: das stürzt ab, solange noch ein Thread lädt oder erkennt
        unsafe { libc::_exit(code) }
    }

    /// Öffnet den Browser, ohne auf ihn zu warten (`xdg-open` bleibt bei manchen Browsern bis zu deren Ende stehen). Die
    /// Adresse sieht jeder Prozess auf dem Rechner: nie eine mit Token übergeben.
    pub fn open_browser(url: &str) -> bool {
        std::process::Command::new("xdg-open")
            .arg(url)
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .spawn()
            .map(|mut child| {
                std::thread::spawn(move || child.wait());
            })
            .is_ok()
    }

    pub(super) fn ui(port: Option<u16>, no_open: bool, ctx: &Ctx, out: &mut Out) {
        let Some(desktop) = &ctx.desktop else {
            return out.fail("ui_unavailable", "Diese Fassung ist nur der Kern und bringt keine Oberfläche mit. Sie steckt im Linux-Paket von Tell.", 1);
        };
        // Vor dem Start: danach endet Strg+C geordnet und nimmt die Portdatei mit
        let mut signals = match signal_hook::iterator::Signals::new([signal_hook::consts::SIGTERM, signal_hook::consts::SIGINT]) {
            Ok(s) => s,
            Err(e) => return out.fail("not_started", e.to_string(), 1),
        };
        let ui = match desktop.start_ui(ctx, port) {
            Ok(ui) => ui,
            Err(e) => return out.fail("ui_bind", format!("Die Oberfläche startet nicht (127.0.0.1:{}): {e}", port.unwrap_or(API_PORT)), 1),
        };
        // Prozessargumente sieht jeder auf dem Rechner (`ps`): der Browser-Starter bekommt nur den Einmal-Link
        let opened = !no_open && (ui.one_time_url)().is_ok_and(|url| open_browser(&url));
        let hint = if no_open { "" } else if opened { "Der Browser öffnet sich." } else { "Öffne die Adresse selbst im Browser (xdg-open fehlt oder scheiterte)." };
        let line = if out.json {
            pretty(&json!({"ok": true, "url": ui.url, "port": ui.port, "token": ui.token, "opened": opened}))
        } else {
            format!("Tell-Oberfläche: {}\n{hint} Strg+C beendet sie.\n", ui.url)
        };
        // sofort ausgeben: `out` wird erst am Ende des Befehls geschrieben, und der kommt erst mit einem Signal
        let _ = std::io::stdout().write_all(line.as_bytes());
        let _ = std::io::stdout().flush();
        let _ = signals.forever().next();
        let home = ctx.home();
        // Eine zweite Oberfläche kann die Portdatei inzwischen übernommen haben
        if read_api_port(&home) == Some(ui.port) {
            let _ = std::fs::remove_file(home.join(API_PORT_FILE));
        }
    }

    pub(super) fn dictate(action: &str, ctx: &Ctx, out: &mut Out) {
        match daemon::request(&socket(ctx), action) {
            Ok(v) if v["ok"] == true => {
                let human = v["text"].as_str().unwrap_or("Aufnahme läuft.").to_string();
                out.ok(v, || human);
            }
            Ok(v) if out.json => {
                out.stdout = pretty(&v);
                out.code = 1;
            }
            Ok(v) => out.fail("dictate", v["error"]["message"].as_str().unwrap_or("unbekannter Fehler"), 1),
            Err(_) => out.fail("not_running", "Tell läuft nicht. Starten: systemctl --user start tell", 1),
        }
    }

    pub(super) fn update(ctx: &Ctx, out: &mut Out) {
        let updater = Updater {
            home: ctx.home(),
            // jede Quelle muss mit dem fest eingebauten Schlüssel signiert sein; die Linux-E2E nutzt einen lokalen Spiegel
            base_url: (ctx.env)("TELL_UPDATE_URL").unwrap_or_else(|| updater::BASE_URL.into()),
            public_key: updater::PUBLIC_KEY.trim().into(),
            current: VERSION.into(),
            runner: ctx.runner.clone(),
            require_engine: crate::asr::ENGINE_BUILT,
        };
        match updater.run() {
            Ok(None) => out.ok(json!({"version": VERSION, "updated": false}), || format!("Tell {VERSION} ist aktuell.")),
            Ok(Some(new)) => {
                // der Dienst schaltet selbst um, sobald kein Diktat mehr läuft
                let (service, hint) = match daemon::request(&socket(ctx), "restart") {
                    Ok(v) if v["restarting"] == true => ("restarting", "Tell startet damit neu."),
                    Ok(v) if v["ok"] == true => ("after_dictation", "Nach dem laufenden Diktat startet Tell damit neu."),
                    _ => ("not_running", "Sie gilt ab dem nächsten Start: systemctl --user restart tell"),
                };
                let _ = ctx.runner.run("systemctl", &["--user", "try-restart", "tell-pill.service"], &RunOptions::default());
                out.ok(json!({"version": new, "updated": true, "service": service}), || format!("Tell {new} ist installiert. {hint}"));
            }
            Err(e) => out.fail(e.code(), e.to_string(), 1),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cli_shim_escapes_percent_signs() {
        let shim = cli_shim(std::path::Path::new(r"C:\Users\a%PATH%b\Tell\current\tell.exe"));
        assert_eq!(shim, "@echo off\r\n\"C:\\Users\\a%%PATH%%b\\Tell\\current\\tell.exe\" %*\r\n");
    }

    #[test]
    fn path_with_ignores_quotes_case_and_trailing_slashes() {
        let dir = r"C:\Users\Luca\AppData\Local\Tell\bin";
        assert_eq!(path_with(r#"C:\x;"C:\Users\luca\AppData\Local\Tell\bin\""#, dir), None);
        assert_eq!(path_with(r"C:\x;c:\users\luca\appdata\local\tell\bin/", dir), None);
        assert_eq!(path_with(r"C:\x;", dir).as_deref(), Some(r"C:\x;C:\Users\Luca\AppData\Local\Tell\bin"));
        assert_eq!(path_with("", dir).as_deref(), Some(dir));
    }
}
