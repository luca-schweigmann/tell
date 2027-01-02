//! Text einfügen. Linux/Wayland: `wl-copy` + `wtype` (Strg+V) mit Zwischenablage-Wiederherstellung; X11: `xdotool type`.
//! Windows: siehe `windows.rs` (`SendInput`, `KEYEVENTF_UNICODE`).
//!
//! Zwischenablage-Regel: der alte Inhalt wird vor dem Einfügen gesichert und danach wiederhergestellt, auch im Fehlerpfad
//! (Drop-Guard). Hat der Nutzer inzwischen selbst etwas kopiert, bleibt das liegen. Liegt mehr als Text darin (Bild, HTML,
//! RTF, Dateien), werden alle Formate gesichert und gemeinsam zurückgelegt, wo der Compositor das kann (`serves_formats`,
//! Data-Control: KDE, Hyprland, Sway). Sonst (GNOME), bei Passwörtern und über `MAX_BACKUP_BYTES` bleibt die Zwischenablage
//! unberührt und der Text wird getippt. Gelesen wird mit Bytebudget: ein riesiges Bild wird nie ganz in den Speicher geladen,
//! `wl-paste` endet beim Überschreiten sofort. Zurückgelegt wird nur, solange dort noch das Diktat liegt, und immer über den
//! Anbieter (`serve_formats`), der das unmittelbar vor dem Belegen selbst prüft, auch für reinen Text und das Leeren. Ohne ihn
//! (kein Data-Control) bleibt das Diktat in der Zwischenablage liegen: ein `wl-copy` nach der Prüfung könnte eine Kopie
//! überschreiben, die der Nutzer genau dazwischen macht.
//!
//! Getippt wird in Stücken von höchstens `TYPE_CHUNK_CHARS` Zeichen, jedes mit eigener Zeitgrenze nach seiner Länge: auch
//! 3000 Zeichen werden nie nach einer festen Frist abgeschnitten.

use super::runner::{CmdOutput, CommandRunner, RunOptions, SelectionOwner};
use std::collections::VecDeque;
use std::sync::{Arc, Condvar, Mutex};
use std::time::Duration;

/// Höchstens so viele Zeichen je `wtype`-/`xdotool`-Aufruf
pub const TYPE_CHUNK_CHARS: usize = 200;
/// Standard-Wartezeit nach der Einfügen-Taste (Einstellung `paste-restore-delay`): Electron-Apps und LibreOffice lesen die
/// Zwischenablage spät; mit 250 ms kam dort manchmal noch der alte Inhalt an.
pub const PASTE_RESTORE_DELAY: Duration = Duration::from_millis(650);
/// Höchstens so viel Inhalt wird gesichert, um ihn zurückzulegen (ein 4K-Screenshot als PNG passt); mehr: Zwischenablage nicht
/// anfassen und tippen. Konservativ, weil der Dienst daneben das Modell im Speicher hält (2-GB-Rechner).
pub const MAX_BACKUP_BYTES: usize = 32 << 20;

/// Unter diesen Typen legt der Anbieter gesicherten reinen Text zurück (X11-Apps bekommen ihn über XWayland)
const TEXT_MIMES: [&str; 2] = ["text/plain;charset=utf-8", "text/plain"];

/// Pause zwischen zwei Tasten bei `xdotool type` (dessen eigener Standard). Zeichen, die nicht auf der Tastaturbelegung liegen
/// (ö, ß unter US-Belegung), legt xdotool kurz auf eine freie Taste. Unter Xvfb gingen davon mit 2 ms 47 von 2337 Zeichen
/// verloren, mit 12 ms noch vereinzelte; unter deutscher Belegung keines.
const XDOTOOL_DELAY_MS: &str = "12";

/// Zeitgrenze für einen Tipp-Aufruf: 5 s Grundzeit plus 25 ms je Zeichen (xdotool tippt mit 12 ms Pause, wtype je nach
/// Compositor langsamer). Ein Stück von 200 Zeichen darf so 10 s brauchen.
pub fn typing_timeout(chars: usize) -> Duration {
    Duration::from_secs(5) + Duration::from_millis(25 * chars as u64)
}

/// Text in Stücke von höchstens `max` Zeichen, bevorzugt nach einem Leerzeichen geschnitten und nie mitten in einem Zeichen mit
/// Akzent, Emoji-Verbindung oder Zeilenumbruch `\r\n`. Aneinandergehängt ergeben die Stücke genau den Text.
pub fn type_chunks(text: &str, max: usize) -> Vec<&str> {
    let max = max.max(1);
    let joins = |prev: char, next: char| {
        prev == '\u{200D}' || next == '\u{200D}' || ('\u{FE00}'..='\u{FE0F}').contains(&next) || ('\u{0300}'..='\u{036F}').contains(&next)
            || ('\u{1F3FB}'..='\u{1F3FF}').contains(&next) || (prev == '\r' && next == '\n')
    };
    let mut chunks = Vec::new();
    let mut rest = text;
    while rest.chars().count() > max {
        let bounds: Vec<(usize, char)> = rest.char_indices().take(max + 1).collect();
        // Schnitt vor Zeichen `i` (1..=max): nach Leerraum, sonst an der letzten sicheren Stelle
        let cut = ((max / 2).max(1)..=max)
            .rev()
            .find(|&i| bounds[i - 1].1.is_whitespace() && !joins(bounds[i - 1].1, bounds[i].1))
            .or_else(|| (1..=max).rev().find(|&i| !joins(bounds[i - 1].1, bounds[i].1)))
            .unwrap_or(max);
        let at = bounds[cut].0;
        chunks.push(&rest[..at]);
        rest = &rest[at..];
    }
    if !rest.is_empty() {
        chunks.push(rest);
    }
    chunks
}

#[derive(Debug, thiserror::Error)]
pub enum InjectError {
    #[error("Werkzeug fehlt: {0}")]
    ToolMissing(&'static str),
    #[error("{program} fehlgeschlagen (Status {status}): {stderr}")]
    Command { program: String, status: i32, stderr: String },
    #[error("{program} ließ sich nicht starten: {source}")]
    Spawn { program: String, #[source] source: std::io::Error },
    #[error("Einfügen auf dieser Plattform nicht verfügbar: {0}")]
    Unsupported(String),
    /// Vor jedem Effekt abgebrochen (z. B. Fokus gewechselt): ein zweites Werkzeug darf nicht blind hinterhertippen.
    #[error("{0}")]
    Aborted(String),
    /// Nach einem schon erfolgreichen Teilschritt gescheitert: ein Ersatzwerkzeug würde Text doppeln.
    #[error("Einfügen wurde unterbrochen ({0}); ein Teil kann bereits geschrieben sein")]
    MaybePartial(String),
}

impl InjectError {
    /// Nur ein sauberer Start- oder Verfügbarkeitsfehler von `wtype` vor jedem Effekt erlaubt den Wechsel auf `ydotool`.
    /// Timeouts, Fokuswechsel oder Fehler nach begonnenem Tippen sind unsicher und dürfen nicht erneut einfügen.
    pub fn safe_to_fallback(&self) -> bool {
        match self {
            InjectError::ToolMissing(program) => *program == "wtype",
            InjectError::Spawn { program, source } => {
                matches!(program.as_str(), "wtype" | "ydotool")
                    && matches!(source.kind(), std::io::ErrorKind::NotFound | std::io::ErrorKind::PermissionDenied)
            }
            // `wtype` beendet sich mit Fehler vor dem Senden von Tasten (z. B. Compositor kennt das virtuelle Tastatur-Protokoll
            // nicht); ein Fehler nach einem erfolgreichen Stück wird als `MaybePartial` gekapselt. Bei `ydotool` ist der
            // Fallback nur die Zwischenablage (nie Tippen), also ebenfalls ohne Doppelungsgefahr.
            InjectError::Command { program, status, .. } => matches!(program.as_str(), "wtype" | "ydotool") && *status > 0,
            InjectError::Aborted(_) | InjectError::MaybePartial(_) | InjectError::Unsupported(_) => false,
        }
    }
}

pub trait TextInjector: Send + Sync {
    fn name(&self) -> &'static str;
    /// Text an die Cursor-Position der fokussierten App einfügen
    fn insert(&self, text: &str) -> Result<(), InjectError>;
    /// Ziel-Fenster am Loslassen der Diktat-Taste erfassen; `None`, wo der Desktop keine stabile Kennung liefert.
    fn capture_focus(&self) -> Option<String> {
        None
    }
    /// Wie `insert`, prüft aber vor jedem Effekt, ob noch das beim Loslassen erfasste Fenster den Fokus hat.
    fn insert_at(&self, text: &str, expected_focus: Option<&str>) -> Result<(), InjectError> {
        let _ = expected_focus;
        self.insert(text)
    }
    /// Hinweis vom letzten Einfügen, das trotzdem geklappt hat (z. B. Zwischenablage ließ sich nicht wiederherstellen). Der
    /// Aufrufer meldet ihn dem Nutzer; nie still verschlucken.
    fn take_warning(&self) -> Option<String> {
        None
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum PasteChord {
    #[default]
    CtrlV,
    CtrlShiftV,
    ShiftInsert,
}

impl PasteChord {
    pub fn parse(s: &str) -> Option<Self> {
        match s {
            "ctrl-v" => Some(Self::CtrlV),
            "ctrl-shift-v" => Some(Self::CtrlShiftV),
            "shift-insert" => Some(Self::ShiftInsert),
            _ => None,
        }
    }

    fn wtype_args(self) -> &'static [&'static str] {
        match self {
            Self::CtrlV => &["-M", "ctrl", "-k", "v", "-m", "ctrl"],
            Self::CtrlShiftV => &["-M", "ctrl", "-M", "shift", "-k", "v", "-m", "shift", "-m", "ctrl"],
            Self::ShiftInsert => &["-M", "shift", "-k", "Insert", "-m", "shift"],
        }
    }

    fn ydotool_args(self) -> &'static [&'static str] {
        // Linux-Tastencodes: 29 Strg, 42 Umschalt, 47 V, 110 Einfg
        match self {
            Self::CtrlV => &["key", "29:1", "47:1", "47:0", "29:0"],
            Self::CtrlShiftV => &["key", "29:1", "42:1", "47:1", "47:0", "42:0", "29:0"],
            Self::ShiftInsert => &["key", "42:1", "110:1", "110:0", "42:0"],
        }
    }
}

/// Was ein Tasten-Adapter kann. `ydotool` kann nur bekannte Tastenkombinationen drücken, niemals Text tippen.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct KeyCapabilities {
    pub paste_shortcut: bool,
    pub type_text: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum KeyBackend {
    Wtype,
    Ydotool,
}

impl KeyBackend {
    fn program(self) -> &'static str {
        match self {
            Self::Wtype => "wtype",
            Self::Ydotool => "ydotool",
        }
    }

    pub fn capabilities(self) -> KeyCapabilities {
        match self {
            Self::Wtype => KeyCapabilities { paste_shortcut: true, type_text: true },
            // Bewusst kein `type_text`: `ydotool type` kennt keine Umlaute und darf nie versehentlich als Paste enden.
            Self::Ydotool => KeyCapabilities { paste_shortcut: true, type_text: false },
        }
    }
}

fn spawn_err(program: &str) -> impl FnOnce(std::io::Error) -> InjectError + '_ {
    move |source| InjectError::Spawn { program: program.to_string(), source }
}

fn check(program: &str, out: super::runner::CmdOutput) -> Result<super::runner::CmdOutput, InjectError> {
    if out.success() {
        Ok(out)
    } else {
        Err(InjectError::Command {
            program: program.to_string(),
            status: out.status,
            stderr: String::from_utf8_lossy(&out.stderr).trim().to_string(),
        })
    }
}

// MARK: Zwischenablage

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum Backup {
    /// Zwischenablage war leer
    Empty,
    Text(Vec<u8>),
    /// Mehr als Text (Bild, HTML, RTF …): alle Formate, gemeinsam zurückzulegen
    Formats(Vec<(String, Vec<u8>)>),
}

/// X11-Verwaltungsziele, die XWayland mitlistet; sie sind kein Inhalt
const META_TARGETS: [&str; 7] = ["TARGETS", "MULTIPLE", "TIMESTAMP", "SAVE_TARGETS", "DELETE", "INSERT_PROPERTY", "INSERT_SELECTION"];
/// Passwort-Manager markieren Geheimnisse so: die liest Tell nie aus
const SECRET_HINT: &str = "x-kde-passwordManagerHint";

fn is_clipboard_empty(out: &CmdOutput) -> bool {
    let err = String::from_utf8_lossy(&out.stderr).to_ascii_lowercase();
    err.contains("nothing is copied") || err.contains("no selection")
}

pub(crate) fn is_plain_text_mime(t: &str) -> bool {
    matches!(
        t.trim().to_ascii_lowercase().as_str(),
        "text/plain" | "text/plain;charset=utf-8" | "utf8_string" | "string" | "text"
    )
}

/// Inhalt der Zwischenablage sichern. Mehr als reiner Text wird mit `rich` als `Formats` gesichert, sonst (oder wenn ein Format
/// nicht lesbar, zu groß oder ein Passwort ist) `None`: dann bleibt die Zwischenablage unberührt. Unbekannte Fehler von
/// `wl-paste` brechen ab (`Err`), statt die Zwischenablage als leer zu behandeln.
pub(super) fn backup(runner: &dyn CommandRunner, rich: bool) -> Result<Option<Backup>, InjectError> {
    let types = runner.run("wl-paste", &["--list-types"], &RunOptions::default()).map_err(spawn_err("wl-paste"))?;
    if !types.success() {
        if is_clipboard_empty(&types) {
            return Ok(Some(Backup::Empty));
        }
        return Err(InjectError::Command {
            program: "wl-paste".into(),
            status: types.status,
            stderr: String::from_utf8_lossy(&types.stderr).trim().to_string(),
        });
    }
    let list = types.stdout_str();
    let lines: Vec<&str> = list.lines().map(str::trim).filter(|l| !l.is_empty()).collect();
    if lines.is_empty() {
        return Ok(Some(Backup::Empty));
    }
    if !lines.iter().all(|t| is_plain_text_mime(t)) {
        return Ok(if rich { backup_formats(runner, &lines) } else { None });
    }
    let budget = RunOptions { max_output: Some(MAX_BACKUP_BYTES), ..Default::default() };
    let body = match runner.run("wl-paste", &["--no-newline"], &budget) {
        Ok(b) => b,
        Err(e) if e.kind() == std::io::ErrorKind::FileTooLarge => return Ok(None), // zu groß zum Sichern: tippen
        Err(e) => return Err(spawn_err("wl-paste")(e)),
    };
    if !body.success() {
        if is_clipboard_empty(&body) {
            return Ok(Some(Backup::Empty));
        }
        return Err(InjectError::Command {
            program: "wl-paste".into(),
            status: body.status,
            stderr: String::from_utf8_lossy(&body.stderr).trim().to_string(),
        });
    }
    Ok(Some(Backup::Text(body.stdout)))
}

/// Jedes Format einzeln lesen, jedes nur mit dem noch freien Budget: wird es zu groß, beendet der Runner `wl-paste` sofort.
/// Scheitert eins oder reicht das Budget nicht, wird nichts gesichert (und die Zwischenablage nicht angefasst).
fn backup_formats(runner: &dyn CommandRunner, types: &[&str]) -> Option<Backup> {
    if types.contains(&SECRET_HINT) {
        return None;
    }
    let mut formats = Vec::new();
    let mut total = 0usize;
    for mime in types.iter().filter(|t| !META_TARGETS.contains(t)) {
        let opts = RunOptions { timeout: Duration::from_secs(2), max_output: Some(MAX_BACKUP_BYTES - total), ..Default::default() };
        let out = runner.run("wl-paste", &["--no-newline", "--type", mime], &opts).ok().filter(CmdOutput::success)?;
        total += out.stdout.len();
        formats.push((mime.to_string(), out.stdout));
    }
    (!formats.is_empty()).then_some(Backup::Formats(formats))
}

/// Stellt die Zwischenablage her, wenn er fällt (Fehlerpfad) oder `restore()` ruft (Normalpfad)
struct ClipboardGuard {
    runner: Arc<dyn CommandRunner>,
    backup: Backup,
    /// was Tell selbst hineingelegt hat
    inserted: String,
    owner: Option<Box<dyn SelectionOwner>>,
    armed: bool,
}

impl ClipboardGuard {
    /// `Err`: warum die Zwischenablage nicht zurückkam (Hinweis an den Nutzer). Hat der Nutzer selbst kopiert, ist das kein Fehler.
    fn restore(&mut self) -> Result<(), String> {
        self.armed = false;
        let Some(owner) = self.owner.as_mut() else {
            return Ok(()); // ohne bestätigten Eigentümer nie überschreiben
        };
        if !owner.still_owned() {
            return Ok(()); // eine andere App hat die Auswahl übernommen
        }
        let types = self.runner.run("wl-paste", &["--list-types"], &RunOptions::default()).map_err(|e| spawn_err("wl-paste")(e).to_string())?;
        if !types.success() {
            return Ok(()); // unklarer Zustand: nie überschreiben
        }
        let list = types.stdout_str();
        let lines: Vec<&str> = list.lines().map(str::trim).filter(|l| !l.is_empty()).collect();
        if lines.is_empty() || !lines.iter().all(|t| is_plain_text_mime(t)) {
            return Ok(()); // inzwischen zusätzliche Formate (z. B. HTML/Bild) in der Zwischenablage
        }
        // Nur so viel lesen, wie das Diktat plus ein Byte braucht: eine große neue Kopie ist sicher nicht das Diktat
        let budget = RunOptions { max_output: Some(self.inserted.len() + 1), ..Default::default() };
        let now = match self.runner.run("wl-paste", &["--no-newline"], &budget) {
            Ok(now) => now,
            Err(e) if e.kind() == std::io::ErrorKind::FileTooLarge => return Ok(()),
            Err(e) => return Err(spawn_err("wl-paste")(e).to_string()),
        };
        if !now.success() || now.stdout != self.inserted.as_bytes() {
            return Ok(()); // inzwischen hat der Nutzer etwas anderes kopiert oder Abfrage schlug fehl
        }
        // Direkt vor dem Zurückschreiben erneut prüfen, falls während der beiden Leseabfragen kopiert wurde.
        if !owner.still_owned() {
            return Ok(());
        }
        if !self.runner.serves_formats() {
            // Ohne bedingtes Belegen bliebe zwischen Prüfen und `wl-copy` ein Fenster für eine neue Kopie des Nutzers
            return match self.backup {
                Backup::Text(_) => Err("dieser Desktop kann sie nicht sicher zurücklegen (kein Data-Control), das Diktat liegt noch darin".into()),
                _ => Ok(()), // leer war sie: verloren geht nichts
            };
        }
        // Zurück nur über den Anbieter: er prüft unmittelbar vor dem Belegen selbst, ob dort noch das Diktat liegt
        // (`false`: genau jetzt hat jemand kopiert; seins bleibt). Leer heißt: ohne Formate belegen = leeren.
        let formats = match std::mem::replace(&mut self.backup, Backup::Empty) {
            Backup::Empty => vec![],
            Backup::Text(bytes) => vec![(TEXT_MIMES[0].to_string(), bytes.clone()), (TEXT_MIMES[1].to_string(), bytes)],
            Backup::Formats(formats) => formats,
        };
        self.runner.serve_formats(&formats, Some(self.inserted.as_bytes())).map_err(|e| spawn_err("tell clipboard-serve")(e).to_string())?;
        self.owner = None;
        Ok(())
    }
}

impl Drop for ClipboardGuard {
    fn drop(&mut self) {
        if self.armed {
            let _ = self.restore();
        }
    }
}

struct RestoreTask {
    delay: Duration,
    run: Box<dyn FnOnce() + Send>,
}

#[derive(Default)]
struct RestoreState {
    queue: VecDeque<RestoreTask>,
    /// Ein Hintergrund-Restore rechnet gerade (auch während seiner Wartezeit)
    processing: bool,
    worker: bool,
}

/// Geordnete Hintergrund-Wiederherstellung der Zwischenablage. Ein Diktat kehrt sofort zurück; jeder neue
/// Zwischenablage-Schreibvorgang wartet vorher auf noch offene Restores dieses Diktats, damit ein schneller zweiter
/// Paste den ersten nie überschreibt oder als alten Inhalt sichert.
#[derive(Default)]
pub(crate) struct RestoreCoordinator {
    state: Mutex<RestoreState>,
    wake: Condvar,
}

impl RestoreCoordinator {
    pub(crate) fn new() -> Arc<Self> {
        Arc::new(Self::default())
    }

    fn schedule(self: &Arc<Self>, delay: Duration, run: Box<dyn FnOnce() + Send>) {
        let mut st = self.state.lock().unwrap_or_else(|p| p.into_inner());
        st.queue.push_back(RestoreTask { delay, run });
        let spawn = !st.worker;
        if spawn {
            st.worker = true;
            let me = self.clone();
            if std::thread::Builder::new().name("tell-clipboard-restore".into()).spawn(move || me.worker()).is_err() {
                // Kein Thread verfügbar: sofort synchron abarbeiten, statt das Diktat zu verlieren
                st.worker = false;
                let task = st.queue.pop_front();
                drop(st);
                if let Some(task) = task {
                    (task.run)();
                }
                return;
            }
        }
        self.wake.notify_all();
    }

    fn worker(&self) {
        loop {
            let mut st = self.state.lock().unwrap_or_else(|p| p.into_inner());
            let Some(task) = st.queue.pop_front() else {
                st.worker = false;
                self.wake.notify_all();
                return;
            };
            st.processing = true;
            self.wake.notify_all();
            drop(st);
            if !task.delay.is_zero() {
                std::thread::sleep(task.delay);
            }
            (task.run)();
            let mut st = self.state.lock().unwrap_or_else(|p| p.into_inner());
            st.processing = false;
            self.wake.notify_all();
        }
    }

    /// Wartet, bis kein Restore mehr aussteht oder läuft. Wird nur vor dem Schreiben eines neuen Diktats in die
    /// Zwischenablage gerufen, nicht im Leerlauf nach dem Einfügen.
    fn wait_idle(&self) {
        let mut st = self.state.lock().unwrap_or_else(|p| p.into_inner());
        while !st.queue.is_empty() || st.processing {
            st = self.wake.wait(st).unwrap_or_else(|p| p.into_inner());
        }
    }
}

pub struct WtypeInjector {
    runner: Arc<dyn CommandRunner>,
    pub paste_chord: PasteChord,
    /// Zwischenablage sichern und wiederherstellen (Standard: ja)
    pub restore_clipboard: bool,
    /// Pause zwischen `wl-copy` und Einfügen-Taste
    pub before_paste: Duration,
    /// Pause nach der Einfügen-Taste, bevor die Zwischenablage zurückkommt (die Ziel-App liest sie asynchron)
    pub after_paste: Duration,
    warning: Arc<Mutex<Option<String>>>,
    /// Best-effort-Fokusabfrage des Compositors (nur gesetzt, wo abfragbar)
    focus_probe: Option<Arc<dyn Fn() -> Option<String> + Send + Sync>>,
    expected_focus: Option<String>,
    backend: KeyBackend,
    restore: Arc<RestoreCoordinator>,
}

impl WtypeInjector {
    pub fn new(runner: Arc<dyn CommandRunner>) -> Self {
        Self {
            runner,
            paste_chord: PasteChord::CtrlV,
            restore_clipboard: true,
            before_paste: Duration::from_millis(30),
            after_paste: PASTE_RESTORE_DELAY,
            warning: Arc::new(Mutex::new(None)),
            focus_probe: None,
            expected_focus: None,
            backend: KeyBackend::Wtype,
            restore: RestoreCoordinator::new(),
        }
    }

    pub(crate) fn with_backend(mut self, backend: KeyBackend) -> Self {
        self.backend = backend;
        self
    }

    pub(crate) fn with_warning(mut self, warning: Arc<Mutex<Option<String>>>) -> Self {
        self.warning = warning;
        self
    }

    pub(crate) fn with_restore(mut self, restore: Arc<RestoreCoordinator>) -> Self {
        self.restore = restore;
        self
    }

    /// Ohne Wartezeiten (Tests)
    pub fn without_delays(mut self) -> Self {
        self.before_paste = Duration::ZERO;
        self.after_paste = Duration::ZERO;
        self
    }

    /// Vor dem Einfügen und vor jedem Tastenstück prüfen, ob noch dasselbe Fenster den Fokus hat.
    #[allow(dead_code)] // wird nur vom Linux-Modul gesetzt
    pub(crate) fn set_focus_guard(&mut self, probe: Arc<dyn Fn() -> Option<String> + Send + Sync>, expected: Option<String>) {
        if expected.is_some() {
            self.focus_probe = Some(probe);
            self.expected_focus = expected;
        }
    }

    fn check_focus(&self, override_expected: Option<&str>) -> Result<(), InjectError> {
        let expected = override_expected.or(self.expected_focus.as_deref());
        let (Some(probe), Some(expected)) = (&self.focus_probe, expected) else { return Ok(()) };
        match probe() {
            Some(now) if now == expected => Ok(()),
            Some(_) => Err(InjectError::Aborted(
                "Das Zielfenster hat den Fokus gewechselt; der Text wurde nicht eingefügt und bleibt im Verlauf gesichert.".into(),
            )),
            None => Err(InjectError::Aborted(
                "Das Zielfenster ist nicht mehr bestimmbar; der Text wurde nicht eingefügt und bleibt im Verlauf gesichert.".into(),
            )),
        }
    }

    fn type_direct(&self, text: &str, override_expected: Option<&str>) -> Result<(), InjectError> {
        if !self.backend.capabilities().type_text {
            return Err(InjectError::Unsupported(
                "ydotool kann Text nicht sicher direkt tippen. Dein Diktat ist gesichert und im Verlauf kopierbar; die Zwischenablage bleibt unverändert.".into(),
            ));
        }
        let mut typed = false;
        for chunk in type_chunks(text, TYPE_CHUNK_CHARS) {
            if let Err(e) = self.check_focus(override_expected) {
                return Err(if typed { InjectError::MaybePartial(e.to_string()) } else { e });
            }
            // `wtype -` liest den Text über stdin: kein Diktat in der Prozessliste und kein ARG_MAX-Limit bei langen Texten.
            let opts = RunOptions { stdin: Some(chunk.as_bytes().to_vec()), timeout: typing_timeout(chunk.chars().count()), ..Default::default() };
            let res = self.runner.run("wtype", &["-"], &opts).map_err(spawn_err("wtype")).and_then(|out| check("wtype", out));
            match res {
                Ok(_) => typed = true,
                Err(e) if typed => return Err(InjectError::MaybePartial(e.to_string())),
                Err(e) => return Err(e),
            }
        }
        Ok(())
    }

    fn paste_key(&self) -> Result<(), InjectError> {
        let (program, args) = match self.backend {
            KeyBackend::Wtype => ("wtype", self.paste_chord.wtype_args()),
            KeyBackend::Ydotool => ("ydotool", self.paste_chord.ydotool_args()),
        };
        check(program, self.runner.run(program, args, &RunOptions::default()).map_err(spawn_err(program))?).map(|_| ())
    }

    fn insert_inner(&self, text: &str, override_expected: Option<&str>) -> Result<(), InjectError> {
        let key_tool = self.backend.program();
        for tool in ["wl-copy", "wl-paste", key_tool] {
            if !self.runner.exists(tool) {
                return Err(InjectError::ToolMissing(match tool {
                    "wl-copy" => "wl-copy (Paket wl-clipboard)",
                    "wl-paste" => "wl-paste (Paket wl-clipboard)",
                    "ydotool" => "ydotool",
                    _ => "wtype",
                }));
            }
        }
        if text.is_empty() {
            return Ok(());
        }
        *self.warning.lock().unwrap() = None;
        self.check_focus(override_expected)?;
        // Ein noch laufender Restore muss fertig sein, bevor wir die Zwischenablage für dieses Diktat lesen:
        // sonst sähen wir das vorige Diktat als „alten Inhalt“ und würden den echten Inhalt verlieren.
        self.restore.wait_idle();
        let rich = self.restore_clipboard && self.runner.serves_formats();
        let Some(backup) = backup(&*self.runner, rich)? else { return self.type_direct(text, override_expected) };
        let owner = if self.restore_clipboard {
            self.runner
                .own_selection("wl-copy", &["--foreground", "--type", "text/plain;charset=utf-8"], text.as_bytes())
                .map_err(spawn_err("wl-copy"))?
        } else {
            None
        };
        if owner.is_none() {
            let copy = RunOptions { stdin: Some(text.as_bytes().to_vec()), capture: false, ..Default::default() };
            check("wl-copy", self.runner.run("wl-copy", &["--type", "text/plain;charset=utf-8"], &copy).map_err(spawn_err("wl-copy"))?)?;
        }
        // ab hier ist die Zwischenablage verändert: der Guard stellt sie in jedem Fall wieder her
        let mut guard = ClipboardGuard { runner: self.runner.clone(), backup, inserted: text.into(), owner, armed: self.restore_clipboard };
        // Auch wenn der eigene Anbieter bereit ist, bleibt die konfigurierte Pause (Standard 30 ms) als Nutzer-Schutzfenster:
        // eine Kopie genau in dieser Lücke wird unmittelbar danach vor dem Tastendruck erkannt und nie eingefügt.
        if !self.before_paste.is_zero() {
            std::thread::sleep(self.before_paste);
        }
        if let Err(e) = self.check_focus(override_expected) {
            return Err(e);
        }
        // Unmittelbar vor der Einfügen-Taste prüfen, dass Tell die Auswahl noch besitzt: eine Kopie des Nutzers in der
        // Wartezeit darf niemals in die Ziel-App eingefügt werden.
        if let Some(owner) = guard.owner.as_mut() {
            if !owner.still_owned() {
                guard.armed = false;
                return Err(InjectError::Aborted(
                    "Die Zwischenablage wurde inzwischen geändert; der Text wurde nicht eingefügt und bleibt im Verlauf gesichert.".into(),
                ));
            }
        }
        self.paste_key()?;
        if self.restore_clipboard {
            if self.after_paste.is_zero() {
                if let Err(e) = guard.restore() {
                    *self.warning.lock().unwrap() = Some(format!("Zwischenablage nicht wiederhergestellt: {e}"));
                }
            } else {
                let warning = self.warning.clone();
                let delay = self.after_paste;
                self.restore.schedule(
                    delay,
                    Box::new(move || {
                        if let Err(e) = guard.restore() {
                            *warning.lock().unwrap() = Some(format!("Zwischenablage nicht wiederhergestellt: {e}"));
                        }
                    }),
                );
            }
        }
        Ok(())
    }
}

impl TextInjector for WtypeInjector {
    fn name(&self) -> &'static str {
        "wl-copy + wtype"
    }

    fn take_warning(&self) -> Option<String> {
        self.warning.lock().unwrap().take()
    }

    fn insert(&self, text: &str) -> Result<(), InjectError> {
        self.insert_inner(text, None)
    }

    fn insert_at(&self, text: &str, expected_focus: Option<&str>) -> Result<(), InjectError> {
        self.insert_inner(text, expected_focus)
    }
}

/// X11: schneller Weg über die X11-Zwischenablage (`xclip`) mit Fokus- und Besitzprüfung; fällt bei geschützter oder
/// ungeeigneter Zwischenablage sicher auf `xdotool type` zurück.
pub struct XdotoolInjector {
    runner: Arc<dyn CommandRunner>,
    pub paste_chord: PasteChord,
    pub restore_clipboard: bool,
    /// Wartezeit nach dem Einfügen, bevor der alte X11-Clipboard-Inhalt zurückkommt (Restore läuft im Hintergrund)
    pub after_paste: Duration,
    warning: Arc<Mutex<Option<String>>>,
}

/// Kurze Pause, damit die Ziel-App die Auswahl nach der X11-Tastenkombination gelesen hat, bevor der alte Inhalt zurückkommt.
const X11_RESTORE_DELAY: Duration = Duration::from_millis(20);
/// `WM_CLASS` unter X11; GNOME Terminal und Konsole heißen dort anders als ihre App-ID unter Wayland.
const X11_TERMINALS: [&str; 14] = [
    "alacritty", "foot", "footclient", "kitty", "com.mitchellh.ghostty", "org.wezfurlong.wezterm", "org.kde.konsole",
    "org.gnome.terminal", "gnome-terminal-server", "org.gnome.ptyxis", "xfce4-terminal", "terminator", "gnome-terminal",
    "konsole",
];

enum FastPaste {
    Done,
    Fallback,
}

fn x11_clipboard_empty(out: &CmdOutput) -> bool {
    let err = String::from_utf8_lossy(&out.stderr).to_ascii_lowercase();
    err.contains("no selection") || err.contains("no owner") || err.contains("not available") || err.contains("cannot")
}

fn x11_owns(runner: &dyn CommandRunner, text: &str) -> bool {
    let budget = RunOptions { max_output: Some(text.len() + 1), ..Default::default() };
    let args = ["-selection", "clipboard", "-o"];
    matches!(runner.run("xclip", &args, &budget), Ok(o) if o.success() && o.stdout == text.as_bytes())
}

fn write_x11_clipboard(runner: &dyn CommandRunner, bytes: &[u8]) -> bool {
    let opts = RunOptions { stdin: Some(bytes.to_vec()), capture: false, ..Default::default() };
    runner.run("xclip", &["-selection", "clipboard", "-i"], &opts).is_ok_and(|o| o.success())
}

fn restore_x11_clipboard(runner: &dyn CommandRunner, inserted: &str, backup: Backup) -> Result<(), String> {
    if !x11_owns(runner, inserted) {
        return Ok(()); // der Nutzer oder eine andere App besitzt die Auswahl inzwischen
    }
    let bytes: Vec<u8> = match backup {
        Backup::Empty => Vec::new(),
        Backup::Text(bytes) => bytes,
        Backup::Formats(_) => return Ok(()), // auf X11 nie angenommen
    };
    let opts = RunOptions { stdin: Some(bytes), capture: false, ..Default::default() };
    let out = runner.run("xclip", &["-selection", "clipboard", "-i"], &opts).map_err(|e| e.to_string())?;
    if out.success() {
        Ok(())
    } else {
        Err(format!("xclip fehlgeschlagen (Status {}): {}", out.status, String::from_utf8_lossy(&out.stderr).trim()))
    }
}

impl XdotoolInjector {
    pub fn new(runner: Arc<dyn CommandRunner>) -> Self {
        Self {
            runner,
            paste_chord: PasteChord::CtrlV,
            restore_clipboard: true,
            after_paste: X11_RESTORE_DELAY,
            warning: Arc::new(Mutex::new(None)),
        }
    }

    /// Ohne Wartezeiten (Tests)
    pub fn without_delays(mut self) -> Self {
        self.after_paste = Duration::ZERO;
        self
    }

    /// Aktives X11-Fenster (numerische Fenster-ID), falls `xdotool` sie meldet
    fn active_window(&self) -> Option<String> {
        let out = self.runner.run("xdotool", &["getactivewindow"], &RunOptions::default()).ok()?;
        if !out.success() {
            return None;
        }
        let id = String::from_utf8_lossy(&out.stdout).trim().to_string();
        (!id.is_empty()).then_some(id)
    }

    fn check_focus(&self, expected: &Option<String>) -> Result<(), InjectError> {
        let Some(expected) = expected else { return Ok(()) };
        match self.active_window() {
            Some(now) if now == *expected => Ok(()),
            Some(_) => Err(InjectError::Aborted(
                "Das Zielfenster hat den Fokus gewechselt; der Text wurde nicht eingefügt und bleibt im Verlauf gesichert.".into(),
            )),
            None => Err(InjectError::Aborted(
                "Das Zielfenster ist nicht mehr bestimmbar; der Text wurde nicht eingefügt und bleibt im Verlauf gesichert.".into(),
            )),
        }
    }

    fn window_class(&self, window: &str) -> Option<String> {
        let out = self.runner.run("xdotool", &["getwindowclassname", window], &RunOptions::default()).ok();
        let class = out.filter(CmdOutput::success).map(|o| o.stdout_str().trim().to_string());
        // Das `xdotool` aus Ubuntu 24.04 kennt den Befehl nicht; dann antwortet der X-Server selbst.
        #[cfg(target_os = "linux")]
        let class = class.or_else(|| super::x11::window_class(window.parse().ok()?));
        class.map(|c| c.to_ascii_lowercase())
    }

    /// `None`: tippen. xterm fügt mit Umschalt+Einfg die Markierung ein statt der Zwischenablage, und in einem unbekannten
    /// Fenster, vielleicht einem Terminal, wäre Strg+V nur ein Steuerzeichen und das Diktat weg.
    fn chord_for(&self, window: Option<&str>) -> Option<PasteChord> {
        let class = window.and_then(|w| self.window_class(w));
        match class.as_deref() {
            None | Some("xterm") | Some("uxterm") => None,
            Some(c) if X11_TERMINALS.contains(&c) => Some(PasteChord::CtrlShiftV),
            _ => Some(self.paste_chord),
        }
    }

    fn x11_backup(&self) -> Option<Backup> {
        let out = match self
            .runner
            .run("xclip", &["-selection", "clipboard", "-t", "TARGETS", "-o"], &RunOptions::default())
        {
            Ok(o) => o,
            Err(_) => return None,
        };
        if !out.success() {
            return x11_clipboard_empty(&out).then_some(Backup::Empty);
        }
        let lines: Vec<String> = String::from_utf8_lossy(&out.stdout).lines().map(|l| l.trim().to_string()).filter(|l| !l.is_empty()).collect();
        if lines.is_empty() {
            return Some(Backup::Empty);
        }
        if lines.iter().any(|t| t == SECRET_HINT) {
            return None; // Passwortmanager: nicht anfassen, sicher tippen
        }
        let content: Vec<&String> = lines.iter().filter(|t| !META_TARGETS.contains(&t.as_str())).collect();
        if content.is_empty() {
            return Some(Backup::Empty);
        }
        if !content.iter().all(|t| is_plain_text_mime(t)) {
            return None; // Bild/HTML/Dateien: nicht verdrängen, tippen
        }
        let budget = RunOptions { max_output: Some(MAX_BACKUP_BYTES), ..Default::default() };
        let body = match self.runner.run("xclip", &["-selection", "clipboard", "-o"], &budget) {
            Ok(b) => b,
            Err(_) => return None, // zu groß oder unlesbar: tippen
        };
        if !body.success() {
            return x11_clipboard_empty(&body).then_some(Backup::Empty);
        }
        Some(Backup::Text(body.stdout))
    }

    fn try_fast_paste(&self, text: &str, expected: &Option<String>) -> Result<FastPaste, InjectError> {
        if !self.runner.exists("xclip") {
            return Ok(FastPaste::Fallback);
        }
        let Some(chord) = self.chord_for(expected.as_deref()) else { return Ok(FastPaste::Fallback) };
        let Some(backup) = self.x11_backup() else { return Ok(FastPaste::Fallback) };
        if let Err(e) = self.check_focus(expected) {
            return Err(e);
        }
        if !write_x11_clipboard(&*self.runner, text.as_bytes()) {
            return Ok(FastPaste::Fallback);
        }
        if !x11_owns(&*self.runner, text) {
            return Ok(FastPaste::Fallback);
        }
        if let Err(e) = self.check_focus(expected) {
            if self.restore_clipboard {
                let _ = restore_x11_clipboard(&*self.runner, text, backup);
            }
            return Err(e);
        }
        // Unmittelbar vor der Tastenkombination: besitzt Tell die Auswahl noch mit genau diesem Text?
        if !x11_owns(&*self.runner, text) {
            return Ok(FastPaste::Fallback);
        }
        let args: &[&str] = match chord {
            PasteChord::CtrlV => &["key", "--clearmodifiers", "ctrl+v"],
            PasteChord::CtrlShiftV => &["key", "--clearmodifiers", "ctrl+shift+v"],
            PasteChord::ShiftInsert => &["key", "--clearmodifiers", "shift+Insert"],
        };
        check("xdotool", self.runner.run("xdotool", args, &RunOptions::default()).map_err(spawn_err("xdotool"))?)?;
        if self.restore_clipboard {
            if !self.after_paste.is_zero() {
                std::thread::sleep(self.after_paste);
            }
            if let Err(e) = restore_x11_clipboard(&*self.runner, text, backup) {
                *self.warning.lock().unwrap() = Some(format!("Zwischenablage nicht wiederhergestellt: {e}"));
            }
        }
        Ok(FastPaste::Done)
    }

    fn insert_inner(&self, text: &str, expected_override: Option<&str>) -> Result<(), InjectError> {
        if !self.runner.exists("xdotool") {
            return Err(InjectError::ToolMissing("xdotool"));
        }
        if text.is_empty() {
            return Ok(());
        }
        *self.warning.lock().unwrap() = None;
        let expected = match expected_override {
            Some(e) => Some(e.to_string()),
            None => self.active_window(),
        };
        if self.runner.exists("xclip") {
            match self.try_fast_paste(text, &expected)? {
                FastPaste::Done => return Ok(()),
                FastPaste::Fallback => {}
            }
        }
        let mut typed = false;
        for chunk in type_chunks(text, TYPE_CHUNK_CHARS) {
            // Vor jedem Stück prüfen, dass noch dasselbe Fenster den Fokus hat; sonst hört Tell auf, statt in eine fremde
            // App weiterzutippen.
            if let Err(e) = self.check_focus(&expected) {
                return Err(if typed { InjectError::MaybePartial(e.to_string()) } else { e });
            }
            let o = RunOptions { stdin: Some(chunk.as_bytes().to_vec()), timeout: typing_timeout(chunk.chars().count()), ..Default::default() };
            let res = self
                .runner
                .run("xdotool", &["type", "--clearmodifiers", "--delay", XDOTOOL_DELAY_MS, "--file", "-"], &o)
                .map_err(spawn_err("xdotool"))
                .and_then(|out| check("xdotool", out));
            match res {
                Ok(_) => typed = true,
                Err(e) if typed => return Err(InjectError::MaybePartial(e.to_string())),
                Err(e) => return Err(e),
            }
        }
        Ok(())
    }
}

impl TextInjector for XdotoolInjector {
    fn name(&self) -> &'static str {
        "xdotool"
    }

    fn capture_focus(&self) -> Option<String> {
        self.active_window()
    }

    fn insert(&self, text: &str) -> Result<(), InjectError> {
        self.insert_inner(text, None)
    }

    fn insert_at(&self, text: &str, expected_focus: Option<&str>) -> Result<(), InjectError> {
        self.insert_inner(text, expected_focus)
    }

    fn take_warning(&self) -> Option<String> {
        self.warning.lock().unwrap().take()
    }
}

/// X11 braucht zum Einfügen eine Zwischenablage, die sich wie `wl-copy` und `wl-paste` verhält
#[cfg(test)]
pub(super) mod fake {
    use super::*;
    use crate::platform::runner::{Call, CmdOutput, SelectionOwner};

    #[derive(Clone)]
    pub struct Clipboard(Arc<Mutex<(String, String, u64)>>);

    struct OwnedGen {
        clip: Clipboard,
        gen: u64,
    }

    impl SelectionOwner for OwnedGen {
        fn still_owned(&mut self) -> bool {
            self.clip.0.lock().unwrap().2 == self.gen
        }
    }

    impl Clipboard {
        pub fn new(types: &str, content: &str) -> Self {
            Self(Arc::new(Mutex::new((types.into(), content.into(), 0))))
        }
        pub fn set(&self, types: &str, content: &str) {
            let mut g = self.0.lock().unwrap();
            g.0 = types.into();
            g.1 = content.into();
            g.2 += 1;
        }
        /// Übernimmt die Auswahl wie `wl-copy --foreground` und liefert einen Eigentümer für diese Generation
        pub fn claim(&self, content: &str) -> Box<dyn SelectionOwner> {
            let mut g = self.0.lock().unwrap();
            g.0 = TEXT.into();
            g.1 = content.into();
            g.2 += 1;
            Box::new(OwnedGen { clip: self.clone(), gen: g.2 })
        }
        /// Wie `tell clipboard-serve`: alle Formate zugleich (Inhalt = der des ersten Formats), mit `expect` nur, wenn dort noch
        /// genau dieser reine Text liegt
        pub fn serve(&self, formats: &[(String, Vec<u8>)], expect: Option<&[u8]>) -> bool {
            if let Some(e) = expect {
                let (types, content) = self.get();
                if !types.lines().all(is_plain_text_mime) || types.is_empty() || content.as_bytes() != e {
                    return false;
                }
            }
            let types: String = formats.iter().map(|(m, _)| format!("{m}\n")).collect();
            self.set(&types, &formats.first().map(|f| String::from_utf8_lossy(&f.1).to_string()).unwrap_or_default());
            true
        }
        /// Typen und Inhalt
        pub fn get(&self) -> (String, String) {
            let g = self.0.lock().unwrap();
            (g.0.clone(), g.1.clone())
        }
        pub fn answer(&self, c: &Call) -> CmdOutput {
            let (types, content) = self.get();
            match (c.program.as_str(), c.args.first().map(String::as_str)) {
                ("wl-paste", _) if types.is_empty() => return CmdOutput::fail(1, "Nothing is copied"),
                ("wl-paste", Some("--list-types")) => return CmdOutput::ok(&types),
                ("wl-paste", _) => return CmdOutput::ok(&content),
                ("wl-copy", Some("--clear")) => self.set("", ""),
                ("wl-copy", _) => self.set(TEXT, c.stdin.as_deref().unwrap_or_default()),
                _ => {}
            }
            CmdOutput::default()
        }
    }

    pub const TEXT: &str = "text/plain\ntext/plain;charset=utf-8\nUTF8_STRING\n";
}

#[cfg(test)]
mod tests {
    use super::fake::{Clipboard, TEXT};
    use super::*;
    use crate::platform::runner::{CmdOutput, ScriptedRunner};

    /// `on_key` läuft beim Drücken der Einfügen-Taste
    fn runner(clip: &Clipboard, on_key: impl Fn(&Clipboard) -> CmdOutput + Send + Sync + 'static) -> Arc<ScriptedRunner> {
        let clip_run = clip.clone();
        let clip_own = clip.clone();
        Arc::new(
            ScriptedRunner::new(&["wl-copy", "wl-paste", "wtype"], move |c| {
                Ok(if c.program == "wtype" { on_key(&clip_run) } else { clip_run.answer(c) })
            })
            .with_owner(move |c| Ok(Some(clip_own.claim(c.stdin.as_deref().unwrap_or_default())))),
        )
    }

    fn works(_: &Clipboard) -> CmdOutput {
        CmdOutput::default()
    }

    /// Wie `runner`, aber der Compositor kann mehrere Formate zugleich (Data-Control: KDE, Hyprland, Sway)
    fn rich_runner(clip: &Clipboard, on_key: impl Fn(&Clipboard) -> CmdOutput + Send + Sync + 'static) -> Arc<ScriptedRunner> {
        let (clip_run, clip_own, clip_serve) = (clip.clone(), clip.clone(), clip.clone());
        Arc::new(
            ScriptedRunner::new(&["wl-copy", "wl-paste", "wtype"], move |c| Ok(if c.program == "wtype" { on_key(&clip_run) } else { clip_run.answer(c) }))
                .with_owner(move |c| Ok(Some(clip_own.claim(c.stdin.as_deref().unwrap_or_default()))))
                .with_formats(move |f, expect| Ok(clip_serve.serve(f, expect))),
        )
    }

    fn text(s: &str) -> (String, String) {
        (TEXT.into(), s.into())
    }

    /// So liegt gesicherter reiner Text nach dem Zurücklegen über den Anbieter da
    fn restored(s: &str) -> (String, String) {
        (TEXT_MIMES.iter().map(|m| format!("{m}\n")).collect(), s.into())
    }

    #[test]
    fn pastes_and_restores_previous_clipboard() {
        let clip = Clipboard::new(TEXT, "alt");
        let r = rich_runner(&clip, |c| {
            assert_eq!(c.get().1, "Hallo Welt", "beim Einfügen liegt der neue Text bereit");
            CmdOutput::default()
        });
        WtypeInjector::new(r.clone()).without_delays().insert("Hallo Welt").unwrap();
        assert!(r.lines().contains(&"wtype -M ctrl -k v -m ctrl".to_string()));
        assert_eq!(clip.get(), restored("alt"));
    }

    /// Diktieren über einer Auswahl ersetzt sie wie Tippen: Unter Wayland und X11 kommt genau eine Eingabe im Fenster an, keine Taste
    /// davor (Pfeil, Esc, Entf) löst die Auswahl auf oder löscht sie doppelt.
    #[test]
    fn dictating_over_a_selection_replaces_it_with_a_single_input() {
        for (tool, clipboard, class) in [("wtype", true, ""), ("xdotool", true, "firefox"), ("xdotool", true, "xterm"), ("xdotool", true, ""), ("xdotool", false, "firefox")] {
            let field = Arc::new(Mutex::new(["Hallo ", "alter Text", ", danke."].map(String::from)));
            let (clip, seen) = (Clipboard::new(TEXT, "alt"), field.clone());
            let (c, own, serve) = (clip.clone(), clip.clone(), clip.clone());
            let input = move |text: &str| {
                let mut f = seen.lock().unwrap();
                f[1].clear();
                f[0].push_str(text);
            };
            let tools: &[&str] = if tool == "wtype" { &["wl-copy", "wl-paste", "wtype"] } else if clipboard { &["xdotool", "xclip"] } else { &["xdotool"] };
            let runner = ScriptedRunner::new(tools, move |call| {
                let args = call.args.join(" ");
                match (call.program.as_str(), args.as_str()) {
                    ("wtype", "-M ctrl -k v -m ctrl") | ("xdotool", "key --clearmodifiers ctrl+v") => input(&c.get().1),
                    ("xdotool", "getactivewindow") => return Ok(CmdOutput::ok("101\n")),
                    ("xdotool", a) if a.starts_with("getwindowclassname") => return Ok(if class.is_empty() { CmdOutput::fail(1, "Unknown command: getwindowclassname") } else { CmdOutput::ok(class) }),
                    ("xdotool", a) if a.starts_with("type ") => input(call.stdin.as_deref().unwrap_or_default()),
                    ("wtype" | "xdotool", a) => panic!("unerwartete Taste: {a}"),
                    ("xclip", a) if a.contains("TARGETS") => return Ok(CmdOutput::ok(&c.get().0)),
                    ("xclip", a) if a.contains("-i") => c.set(TEXT, call.stdin.as_deref().unwrap_or_default()),
                    ("xclip", _) => return Ok(CmdOutput::ok(&c.get().1)),
                    _ => return Ok(c.answer(call)),
                }
                Ok(CmdOutput::default())
            })
            .with_owner(move |call| Ok(Some(own.claim(call.stdin.as_deref().unwrap_or_default()))))
            .with_formats(move |f, expect| Ok(serve.serve(f, expect)));
            let runner = Arc::new(runner);
            if tool == "wtype" {
                WtypeInjector::new(runner).without_delays().insert("neuer Satz").unwrap();
            } else {
                XdotoolInjector::new(runner).without_delays().insert("neuer Satz").unwrap();
            }
            assert_eq!(field.lock().unwrap().concat(), "Hallo neuer Satz, danke.", "{tool} {class}, Zwischenablage {clipboard}");
            assert_eq!(clip.get().1, "alt", "Zwischenablage zurück");
        }
    }

    #[test]
    fn restores_even_when_paste_key_fails() {
        let clip = Clipboard::new(TEXT, "alt");
        let r = rich_runner(&clip, |_| CmdOutput::fail(1, "compositor lehnt virtual-keyboard ab"));
        let err = WtypeInjector::new(r).without_delays().insert("Neu").unwrap_err();
        assert!(matches!(err, InjectError::Command { ref program, .. } if program == "wtype"), "{err}");
        assert_eq!(clip.get(), restored("alt"), "Drop-Guard stellt die Zwischenablage her");
    }

    #[test]
    fn what_the_user_copies_meanwhile_stays() {
        for before in [Clipboard::new(TEXT, "alt"), Clipboard::new("", "")] {
            for status in [0, 1] {
                let r = runner(&before, move |c| {
                    c.set("image/png", "neu kopiert");
                    CmdOutput::fail(status, "")
                });
                assert_eq!(WtypeInjector::new(r).without_delays().insert("Diktat").is_ok(), status == 0);
                assert_eq!(before.get(), ("image/png".into(), "neu kopiert".into()));
                before.set(TEXT, "alt");
            }
        }
    }

    #[test]
    fn empty_clipboard_is_cleared_afterwards() {
        let clip = Clipboard::new("", "");
        let r = rich_runner(&clip, works);
        WtypeInjector::new(r.clone()).without_delays().insert("x").unwrap();
        assert_eq!(clip.get(), (String::new(), String::new()));
        assert!(r.lines().iter().all(|l| l != "wl-copy --clear"), "geleert nur über den Anbieter: {:?}", r.lines());
    }

    #[test]
    fn plain_text_and_empty_restores_never_overwrite_a_copy_made_right_before_the_provider_takes_over() {
        // Der Nutzer kopiert reinen Text genau zwischen der Prüfung des Guards und dem Belegen: früher schrieb `wl-copy` darüber
        for (types, before) in [(TEXT, "alt"), ("", "")] {
            let clip = Clipboard::new(types, before);
            let (c1, c2, c3) = (clip.clone(), clip.clone(), clip.clone());
            let r = Arc::new(
                ScriptedRunner::new(&["wl-copy", "wl-paste", "wtype"], move |c| Ok(if c.program == "wtype" { CmdOutput::default() } else { c1.answer(c) }))
                    .with_owner(move |c| Ok(Some(c2.claim(c.stdin.as_deref().unwrap_or_default()))))
                    .with_formats(move |f, expect| {
                        c3.set(TEXT, "gerade kopiert");
                        Ok(c3.serve(f, expect))
                    }),
            );
            let w = WtypeInjector::new(r.clone()).without_delays();
            w.insert("Diktat").unwrap();
            assert_eq!(clip.get(), text("gerade kopiert"), "die neue Kopie bleibt ({before:?})");
            assert_eq!(w.take_warning(), None);
            assert!(r.lines().iter().filter(|l| l.starts_with("wl-copy")).all(|l| l.contains("--foreground")), "kein wl-copy nach der Prüfung: {:?}", r.lines());
            let served = r.calls().into_iter().find(|c| c.program == "tell").expect("über den Anbieter");
            assert_eq!(served.stdin.as_deref(), Some("Diktat"), "der Anbieter prüft selbst auf das Diktat");
        }
    }

    #[test]
    fn without_data_control_the_clipboard_is_left_alone_and_a_lost_text_is_reported() {
        for (types, before, warns) in [(TEXT, "alt", true), ("", "", false)] {
            let clip = Clipboard::new(types, before);
            let r = runner(&clip, works);
            let w = WtypeInjector::new(r.clone()).without_delays();
            w.insert("Diktat").unwrap();
            assert_eq!(clip.get().1, "Diktat", "nichts nach der Prüfung geschrieben ({before:?})");
            assert!(r.lines().iter().filter(|l| l.starts_with("wl-copy")).all(|l| l.contains("--foreground")), "{:?}", r.lines());
            let warning = w.take_warning();
            assert_eq!(warning.is_some(), warns, "{warning:?}");
            if let Some(warning) = warning {
                assert!(warning.contains("nicht wiederhergestellt") && warning.contains("Data-Control"), "{warning}");
            }
        }
    }

    #[test]
    fn the_restore_check_reads_at_most_one_byte_more_than_the_dictation() {
        // Der Nutzer kopiert einen großen Text genau nach der Eigentümerprüfung: der Vergleich liest ihn nie ganz
        struct Owned;
        impl SelectionOwner for Owned {
            fn still_owned(&mut self) -> bool {
                true
            }
        }
        let clip = Clipboard::new(TEXT, "alt");
        let big = "g".repeat(1 << 20);
        let (c1, c2, c3) = (clip.clone(), clip.clone(), clip.clone());
        let r = Arc::new(
            ScriptedRunner::new(&["wl-copy", "wl-paste", "wtype"], move |c| {
                Ok(if c.program == "wtype" {
                    c1.set(TEXT, &big);
                    CmdOutput::default()
                } else {
                    c1.answer(c)
                })
            })
            .with_owner(move |c| {
                c2.set(TEXT, c.stdin.as_deref().unwrap_or_default());
                Ok(Some(Box::new(Owned)))
            })
            .with_formats(move |f, expect| Ok(c3.serve(f, expect))),
        );
        let w = WtypeInjector::new(r.clone()).without_delays();
        w.insert("Diktat").unwrap();
        let check = r.calls().into_iter().rev().find(|c| c.program == "wl-paste" && c.args == ["--no-newline"]).expect("Vergleich");
        assert_eq!(check.max_output, Some("Diktat".len() + 1));
        assert_eq!(clip.get().1.len(), 1 << 20, "die große Kopie bleibt");
        assert!(r.calls().iter().all(|c| c.program != "tell"), "nichts zurückgelegt");
        assert_eq!(w.take_warning(), None, "zu groß heißt: nicht das Diktat, kein Fehler");
    }

    #[test]
    fn images_and_files_are_never_touched() {
        for types in [
            "image/png\n",
            "text/html\ntext/plain\n",
            "text/rtf\ntext/plain;charset=utf-8\n",
            "text/html\nimage/png\n",
            "text/uri-list\ntext/plain\n",
            "x-special/gnome-copied-files\nUTF8_STRING\n",
            "application/x-krita\n",
        ] {
            for restore in [true, false] {
                let clip = Clipboard::new(types, "Inhalt");
                let r = runner(&clip, works);
                let mut w = WtypeInjector::new(r.clone()).without_delays();
                w.restore_clipboard = restore;
                w.insert("Hallo").unwrap();
                assert!(r.lines().iter().all(|l| !l.starts_with("wl-copy")), "{:?}", r.lines());
                let last = r.calls().pop().unwrap();
                assert_eq!((last.program.as_str(), last.args, last.stdin.as_deref()), ("wtype", vec!["-".to_string()], Some("Hallo")));
            }
        }
    }

    #[test]
    fn unknown_wl_paste_error_fails_closed_without_touching_clipboard() {
        let r = Arc::new(ScriptedRunner::new(&["wl-copy", "wl-paste", "wtype"], |c| {
            Ok(match c.program.as_str() {
                "wl-paste" => CmdOutput::fail(1, "Failed to connect to a compositor"),
                _ => CmdOutput::default(),
            })
        }));
        let err = WtypeInjector::new(r.clone()).without_delays().insert("Hallo").unwrap_err();
        assert!(matches!(err, InjectError::Command { ref program, .. } if program == "wl-paste"), "{err}");
        assert!(r.lines().iter().all(|l| !l.starts_with("wl-copy")), "Zwischenablage bleibt unberührt: {:?}", r.lines());
    }

    #[test]
    fn identical_text_with_additional_format_is_not_overwritten_on_restore() {
        let clip = Clipboard::new(TEXT, "alt");
        let r = runner(&clip, |c| {
            // Nutzer kopiert denselben Text, aber als HTML aus dem Browser
            c.set("text/plain;charset=utf-8\ntext/html\n", "Diktat");
            CmdOutput::default()
        });
        WtypeInjector::new(r).without_delays().insert("Diktat").unwrap();
        assert_eq!(clip.get(), ("text/plain;charset=utf-8\ntext/html\n".into(), "Diktat".into()));
    }

    #[test]
    fn lost_selection_ownership_with_identical_plain_text_is_not_overwritten() {
        struct FakeOwner(Arc<std::sync::atomic::AtomicBool>);
        impl SelectionOwner for FakeOwner {
            fn still_owned(&mut self) -> bool {
                self.0.load(std::sync::atomic::Ordering::SeqCst)
            }
        }
        let clip = Clipboard::new(TEXT, "alt");
        let owned = Arc::new(std::sync::atomic::AtomicBool::new(true));
        let owned_for_key = owned.clone();
        let clip_for_owner = clip.clone();
        let owned_for_owner = owned.clone();
        let clip_for_run = clip.clone();
        let r = Arc::new(
            ScriptedRunner::new(&["wl-copy", "wl-paste", "wtype"], move |c| {
                Ok(if c.program == "wtype" {
                    // Eine andere App übernimmt die Auswahl mit exakt demselben Klartext
                    owned_for_key.store(false, std::sync::atomic::Ordering::SeqCst);
                    clip_for_run.set(TEXT, "Diktat");
                    CmdOutput::default()
                } else {
                    clip_for_run.answer(c)
                })
            })
            .with_owner(move |c| {
                clip_for_owner.set(TEXT, c.stdin.as_deref().unwrap_or_default());
                owned_for_owner.store(true, std::sync::atomic::Ordering::SeqCst);
                Ok(Some(Box::new(FakeOwner(owned_for_owner.clone()))))
            }),
        );
        WtypeInjector::new(r).without_delays().insert("Diktat").unwrap();
        assert_eq!(clip.get(), text("Diktat"), "fremde Kopie mit gleichem Text darf nicht überschrieben werden");
    }

    #[test]
    fn missing_tool_is_reported_not_swallowed() {
        let r = Arc::new(ScriptedRunner::ok(&["wl-copy", "wl-paste"]));
        let err = WtypeInjector::new(r).insert("x").unwrap_err();
        assert!(matches!(err, InjectError::ToolMissing("wtype")));
    }

    #[test]
    fn chord_variants_and_xdotool() {
        let r = runner(&Clipboard::new(TEXT, "a"), works);
        let mut w = WtypeInjector::new(r.clone()).without_delays();
        w.paste_chord = PasteChord::CtrlShiftV;
        w.insert("x").unwrap();
        assert!(r.lines().contains(&"wtype -M ctrl -M shift -k v -m shift -m ctrl".to_string()));
        let x = Arc::new(ScriptedRunner::ok(&["xdotool"]));
        XdotoolInjector::new(x.clone()).insert("äö").unwrap();
        assert_eq!(x.lines(), vec!["xdotool getactivewindow", "xdotool type --clearmodifiers --delay 12 --file -"]);
        assert_eq!(x.calls()[1].stdin.as_deref(), Some("äö"));
    }

    #[test]
    fn rich_clipboard_is_pasted_over_and_restored_with_every_format() {
        for types in ["text/html\ntext/plain;charset=utf-8\n", "image/png\n", "text/rtf\ntext/html\nTARGETS\nUTF8_STRING\n", "x-special/gnome-copied-files\ntext/uri-list\n"] {
            let clip = Clipboard::new(types, "Inhalt");
            let r = rich_runner(&clip, |c| {
                assert_eq!(c.get().1, "Diktat", "beim Einfügen liegt das Diktat bereit");
                CmdOutput::default()
            });
            WtypeInjector::new(r.clone()).without_delays().insert("Diktat").unwrap();
            assert!(r.lines().contains(&"wtype -M ctrl -k v -m ctrl".to_string()), "eingefügt statt getippt: {:?}", r.lines());
            let expected: String = types.lines().filter(|t| *t != "TARGETS").map(|t| format!("{t}\n")).collect();
            assert_eq!(clip.get(), (expected.clone(), "Inhalt".into()), "alle Formate zurück");
            let served = r.lines().into_iter().find(|l| l.starts_with("tell clipboard-serve")).expect("Formate zurückgelegt");
            assert_eq!(served, format!("tell clipboard-serve {}", expected.lines().collect::<Vec<_>>().join(" ")));
        }
    }

    #[test]
    fn rich_clipboard_stays_untouched_for_passwords_unreadable_formats_and_user_copies() {
        // Passwort-Manager: nie auslesen
        let clip = Clipboard::new("text/plain\nx-kde-passwordManagerHint\n", "geheim");
        let r = rich_runner(&clip, works);
        WtypeInjector::new(r.clone()).without_delays().insert("Hallo").unwrap();
        assert!(r.lines().iter().all(|l| !l.starts_with("wl-copy") && !l.contains("--type text/plain")), "{:?}", r.lines());
        assert_eq!(r.calls().last().unwrap().stdin.as_deref(), Some("Hallo"));
        // Ein Format lässt sich nicht lesen: lieber tippen als etwas verlieren
        let clip = Clipboard::new("text/html\nimage/png\n", "Inhalt");
        let (c2, c3) = (clip.clone(), clip.clone());
        let r = Arc::new(
            ScriptedRunner::new(&["wl-copy", "wl-paste", "wtype"], move |c| {
                Ok(if c.args.iter().any(|a| a == "image/png") { CmdOutput::fail(1, "kaputt") } else { c2.answer(c) })
            })
            .with_formats(move |f, expect| Ok(c3.serve(f, expect))),
        );
        WtypeInjector::new(r.clone()).without_delays().insert("Hallo").unwrap();
        assert_eq!(clip.get(), ("text/html\nimage/png\n".into(), "Inhalt".into()));
        assert_eq!(r.calls().last().unwrap().stdin.as_deref(), Some("Hallo"));
        // Nutzer kopiert während des Einfügens: seins bleibt
        let clip = Clipboard::new("text/html\n", "alt");
        let r = rich_runner(&clip, |c| {
            c.set("image/jpeg\n", "Foto");
            CmdOutput::default()
        });
        WtypeInjector::new(r.clone()).without_delays().insert("Diktat").unwrap();
        assert_eq!(clip.get(), ("image/jpeg\n".into(), "Foto".into()));
        assert!(r.lines().iter().all(|l| !l.starts_with("tell clipboard-serve")));
    }

    #[test]
    fn long_text_is_typed_in_chunks_with_a_timeout_that_fits_each_chunk() {
        let text: String = (0..400).map(|i| format!("Wort{i:03} ")).collect::<String>() + "Ende äöü ß € 👍🏽 e\u{0301}";
        assert!(text.chars().count() > 3000);
        let check = |r: &ScriptedRunner, program: &str| {
            let calls: Vec<_> = r
                .calls()
                .into_iter()
                .filter(|c| c.program == program && (program == "wtype" || c.args.first().map(String::as_str) == Some("type")))
                .collect();
            assert!(calls.len() >= 15, "{} Aufrufe", calls.len());
            let mut typed = String::new();
            for c in &calls {
                if program == "wtype" {
                    assert_eq!(c.args, vec!["-".to_string()], "Text geht über stdin, nicht als argv: {:?}", c.args);
                }
                let chunk = c.stdin.clone().expect("Text auf stdin");
                let n = chunk.chars().count();
                assert!(n <= TYPE_CHUNK_CHARS, "{n}");
                assert!(c.timeout >= typing_timeout(n) && c.timeout > Duration::from_secs(5), "keine feste 5-s-Grenze: {:?}", c.timeout);
                assert!(c.timeout >= Duration::from_millis(12 * n as u64 + 5000), "Grenze reicht für {n} Zeichen mit 12 ms Pause");
                typed.push_str(&chunk);
            }
            assert_eq!(typed, text, "nichts abgeschnitten, nichts doppelt");
        };
        let clip = Clipboard::new("image/png\n", "Bild");
        let r = runner(&clip, works);
        WtypeInjector::new(r.clone()).without_delays().insert(&text).unwrap();
        check(&r, "wtype");
        let x = Arc::new(ScriptedRunner::ok(&["xdotool"]));
        XdotoolInjector::new(x.clone()).insert(&text).unwrap();
        check(&x, "xdotool");
    }

    #[test]
    fn chunks_break_after_spaces_and_never_inside_a_character() {
        let s = "aaaa bbbb cccc";
        assert_eq!(type_chunks(s, 6), vec!["aaaa ", "bbbb ", "cccc"]);
        assert_eq!(type_chunks("abcdefgh", 3), vec!["abc", "def", "gh"]);
        let combining = "abe\u{0301}fg"; // é als e + Akzent
        assert!(type_chunks(combining, 3).iter().all(|c| !c.starts_with('\u{0301}')));
        let family = "ab👨\u{200D}👩\u{200D}👧cd";
        for c in type_chunks(family, 5) {
            assert!(!c.starts_with('\u{200D}') && !c.ends_with('\u{200D}'), "{c:?}");
        }
        assert_eq!(type_chunks(family, 5).concat(), family);
        let crlf = type_chunks("a\r\nb", 2);
        assert!(crlf.iter().all(|c| !c.ends_with('\r')), "{crlf:?}");
        assert_eq!(crlf.concat(), "a\r\nb");
        assert!(type_chunks("", 5).is_empty());
        assert_eq!(WtypeInjector::new(Arc::new(ScriptedRunner::ok(&[]))).after_paste, Duration::from_millis(650));
    }

    #[test]
    fn huge_clipboard_content_is_never_loaded_but_typed_with_the_remaining_budget() {
        // 20 MB HTML + 20 MB Bild: das zweite Format bekommt nur noch das Restbudget und sprengt es
        let html = "h".repeat(20 << 20);
        let png = "p".repeat(20 << 20);
        let clip = Clipboard::new("text/html\nimage/png\n", "");
        let (c, h, p) = (clip.clone(), html.clone(), png.clone());
        let r = Arc::new(
            ScriptedRunner::new(&["wl-copy", "wl-paste", "wtype"], move |call| {
                Ok(match call.args.last().map(String::as_str) {
                    Some("text/html") => CmdOutput::ok(&h),
                    Some("image/png") => CmdOutput::ok(&p),
                    _ => c.answer(call),
                })
            })
            .with_formats(|_, _| panic!("nichts gesichert, also nichts zurückzulegen")),
        );
        let w = WtypeInjector::new(r.clone()).without_delays();
        w.insert("Diktat").unwrap();
        let reads: Vec<_> = r.calls().into_iter().filter(|c| c.program == "wl-paste" && c.args.contains(&"--type".to_string())).collect();
        assert_eq!(reads[0].max_output, Some(MAX_BACKUP_BYTES));
        assert_eq!(reads[1].max_output, Some(MAX_BACKUP_BYTES - (20 << 20)), "Restbudget für das zweite Format");
        assert!(r.lines().iter().all(|l| !l.starts_with("wl-copy")), "Zwischenablage nie angefasst: {:?}", r.lines());
        let last = r.calls().pop().unwrap();
        assert_eq!((last.program.as_str(), last.stdin.as_deref()), ("wtype", Some("Diktat")));
        // auch reiner Text über dem Budget: tippen statt laden
        let big = "t".repeat(MAX_BACKUP_BYTES + 1);
        let r = Arc::new(ScriptedRunner::new(&["wl-copy", "wl-paste", "wtype"], move |call| {
            Ok(if call.args.first().map(String::as_str) == Some("--list-types") { CmdOutput::ok(TEXT) } else if call.program == "wl-paste" { CmdOutput::ok(&big) } else { CmdOutput::default() })
        }));
        WtypeInjector::new(r.clone()).without_delays().insert("Diktat").unwrap();
        let last = r.calls().pop().unwrap();
        assert_eq!((last.program.as_str(), last.stdin.as_deref()), ("wtype", Some("Diktat")));
        assert!(r.lines().iter().all(|l| !l.starts_with("wl-copy")));
    }

    #[test]
    fn rich_restore_never_overwrites_a_copy_made_right_before_the_provider_takes_over() {
        // Der Nutzer kopiert genau zwischen der Prüfung des Guards und dem Belegen durch den Anbieter
        let clip = Clipboard::new("text/html\n", "alt");
        let (c1, c2, c3) = (clip.clone(), clip.clone(), clip.clone());
        let r = Arc::new(
            ScriptedRunner::new(&["wl-copy", "wl-paste", "wtype"], move |c| Ok(if c.program == "wtype" { CmdOutput::default() } else { c1.answer(c) }))
                .with_owner(move |c| Ok(Some(c2.claim(c.stdin.as_deref().unwrap_or_default()))))
                .with_formats(move |f, expect| {
                    c3.set("text/plain;charset=utf-8\n", "gerade kopiert");
                    Ok(c3.serve(f, expect))
                }),
        );
        let w = WtypeInjector::new(r.clone()).without_delays();
        w.insert("Diktat").unwrap();
        assert_eq!(clip.get(), ("text/plain;charset=utf-8\n".into(), "gerade kopiert".into()), "die neue Kopie bleibt");
        assert_eq!(w.take_warning(), None, "kein Fehler: der Nutzer hat selbst kopiert");
        let served = r.calls().into_iter().find(|c| c.program == "tell").unwrap();
        assert_eq!(served.stdin.as_deref(), Some("Diktat"), "der Anbieter bekommt den erwarteten Text zum Prüfen");
    }

    #[test]
    fn wtype_focus_change_aborts_before_touching_clipboard() {
        let clip = Clipboard::new(TEXT, "alt");
        let r = rich_runner(&clip, works);
        let mut w = WtypeInjector::new(r.clone()).without_delays();
        w.set_focus_guard(Arc::new(|| Some("window-b".into())), Some("window-a".into()));
        let err = w.insert("Diktat").unwrap_err();
        assert!(matches!(&err, InjectError::Aborted(_)), "{err}");
        assert!(r.calls().is_empty(), "kein Werkzeug gestartet: {:?}", r.lines());
        assert_eq!(clip.get().1, "alt", "Zwischenablage unberührt");
    }

    #[test]
    fn wtype_timeout_after_first_typed_chunk_is_partial_and_not_safe_to_fallback() {
        let long = "a".repeat(TYPE_CHUNK_CHARS + 5);
        let seen = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let counter = seen.clone();
        let r = Arc::new(ScriptedRunner::new(&["wl-copy", "wl-paste", "wtype"], move |c| {
            if c.program == "wl-paste" {
                return Ok(CmdOutput::ok("image/png\n"));
            }
            if c.program == "wtype" {
                let n = counter.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                if n > 0 {
                    return Err(std::io::Error::new(std::io::ErrorKind::TimedOut, "wtype hängt"));
                }
            }
            Ok(CmdOutput::default())
        }));
        let err = WtypeInjector::new(r.clone()).without_delays().insert(&long).unwrap_err();
        assert!(matches!(&err, InjectError::MaybePartial(_)), "{err}");
        assert!(!err.safe_to_fallback(), "nach begonnenem Tippen kein zweites Werkzeug");
        let calls: Vec<_> = r.calls().into_iter().filter(|c| c.program == "wtype").collect();
        assert_eq!(calls.len(), 2);
        assert!(calls.iter().all(|c| c.args == ["-"] && c.stdin.is_some()), "Text nur über stdin, nie in argv");
    }

    #[test]
    fn xdotool_stops_when_focus_changes_between_chunks() {
        let long = "a".repeat(TYPE_CHUNK_CHARS + 5);
        let seen = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let counter = seen.clone();
        let r = Arc::new(ScriptedRunner::new(&["xdotool"], move |c| {
            if c.args.first().map(String::as_str) == Some("getactivewindow") {
                let n = counter.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                return Ok(CmdOutput::ok(if n < 2 { "101\n" } else { "202\n" }));
            }
            Ok(CmdOutput::default())
        }));
        let err = XdotoolInjector::new(r.clone()).insert(&long).unwrap_err();
        assert!(matches!(&err, InjectError::MaybePartial(_)), "{err}");
        assert!(!err.safe_to_fallback(), "nach getipptem ersten Stück kein Fallback");
        let calls = r.calls();
        let typed: Vec<_> = calls.iter().filter(|c| c.args.first().map(String::as_str) == Some("type")).collect();
        assert_eq!(typed.len(), 1, "nach dem Fokuswechsel wird nicht weitergetippt: {:?}", r.lines());
        assert!(calls.iter().filter(|c| c.args.first().map(String::as_str) == Some("getactivewindow")).count() >= 3);
    }

    #[test]
    fn xdotool_focus_change_before_first_chunk_is_aborted_and_error_after_first_chunk_is_maybe_partial() {
        // Fokuswechsel vor dem ersten Stück -> Aborted, 0 Tipp-Aufrufe
        let seen = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let counter = seen.clone();
        let r = Arc::new(ScriptedRunner::new(&["xdotool"], move |c| {
            if c.args.first().map(String::as_str) == Some("getactivewindow") {
                let n = counter.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                return Ok(CmdOutput::ok(if n == 0 { "101\n" } else { "202\n" }));
            }
            Ok(CmdOutput::default())
        }));
        let err = XdotoolInjector::new(r.clone()).insert("kurz").unwrap_err();
        assert!(matches!(&err, InjectError::Aborted(_)), "{err}");
        assert!(!err.safe_to_fallback());
        assert!(r.calls().iter().all(|c| c.args.first().map(String::as_str) != Some("type")));

        // Ausführungsfehler nach dem ersten getippten Stück -> MaybePartial
        let long = "b".repeat(TYPE_CHUNK_CHARS + 5);
        let typed_calls = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let tc = typed_calls.clone();
        let r = Arc::new(ScriptedRunner::new(&["xdotool"], move |c| {
            if c.args.first().map(String::as_str) == Some("getactivewindow") {
                return Ok(CmdOutput::ok("101\n"));
            }
            if tc.fetch_add(1, std::sync::atomic::Ordering::SeqCst) > 0 {
                return Ok(CmdOutput::fail(1, "X11 Fehler"));
            }
            Ok(CmdOutput::default())
        }));
        let err = XdotoolInjector::new(r).insert(&long).unwrap_err();
        assert!(matches!(&err, InjectError::MaybePartial(_)), "{err}");
        assert!(!err.safe_to_fallback());
    }

    #[test]
    fn wtype_focus_change_after_first_typed_chunk_is_maybe_partial_and_not_safe_to_fallback() {
        let long = "c".repeat(TYPE_CHUNK_CHARS + 5);
        let clip = Clipboard::new("image/png\n", "Bild");
        let r = runner(&clip, works);
        let probes = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let p = probes.clone();
        let mut w = WtypeInjector::new(r.clone()).without_delays();
        // Probe 0 (vor backup) und Probe 1 (vor Stück 1): gleiches Fenster; Probe 2 (vor Stück 2): Fokus gewechselt
        w.set_focus_guard(
            Arc::new(move || {
                let n = p.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                Some(if n < 2 { "window-a".into() } else { "window-b".into() })
            }),
            Some("window-a".into()),
        );
        let err = w.insert(&long).unwrap_err();
        assert!(matches!(&err, InjectError::MaybePartial(_)), "{err}");
        assert!(!err.safe_to_fallback());
        let typed: Vec<_> = r.calls().into_iter().filter(|c| c.program == "wtype").collect();
        assert_eq!(typed.len(), 1, "genau ein Stück vor dem Fokuswechsel getippt: {:?}", r.lines());
    }

    #[test]
    fn clipboard_owner_is_checked_immediately_before_the_paste_key() {
        // Der Nutzer kopiert in der Pause zwischen wl-copy und Einfügen-Taste: die Auswahl gehört nicht mehr Tell.
        let clip = Clipboard::new(TEXT, "alt");
        let r = rich_runner(&clip, works);
        let mut w = WtypeInjector::new(r.clone());
        w.before_paste = Duration::from_millis(30);
        w.after_paste = Duration::ZERO;
        let calls = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let c = calls.clone();
        let clip_p = clip.clone();
        w.set_focus_guard(
            Arc::new(move || {
                // zweiter Check ist unmittelbar nach der Pause, direkt vor der Einfügen-Taste
                if c.fetch_add(1, std::sync::atomic::Ordering::SeqCst) == 1 {
                    clip_p.set(TEXT, "gerade kopiert");
                }
                Some("window-a".into())
            }),
            Some("window-a".into()),
        );
        let err = w.insert("Diktat").unwrap_err();
        assert!(matches!(err, InjectError::Aborted(_)), "{err}");
        assert!(r.calls().iter().all(|c| !(c.program == "wtype" && c.args.contains(&"-M".to_string()))), "keine Einfügen-Taste: {:?}", r.lines());
        assert_eq!(clip.get().1, "gerade kopiert", "die Nutzerkopie bleibt");
    }

    #[test]
    fn x11_fast_paste_uses_xclip_and_restores_the_old_clipboard() {
        #[derive(Default)]
        struct Board {
            types: String,
            content: String,
            writes: usize,
            keys: usize,
            typed: usize,
        }
        let board = Arc::new(Mutex::new(Board { types: "TARGETS\ntext/plain\nUTF8_STRING\n".into(), content: "alt".into(), ..Default::default() }));
        let b = board.clone();
        let r = Arc::new(ScriptedRunner::new(&["xdotool", "xclip"], move |c| {
            Ok(match c.program.as_str() {
                "xdotool" => match c.args.first().map(String::as_str) {
                    Some("getactivewindow") => CmdOutput::ok("101\n"),
                    Some("getwindowclassname") => CmdOutput::ok("firefox\n"),
                    Some("key") => {
                        b.lock().unwrap().keys += 1;
                        CmdOutput::default()
                    }
                    Some("type") => {
                        b.lock().unwrap().typed += 1;
                        CmdOutput::default()
                    }
                    _ => CmdOutput::default(),
                },
                "xclip" => {
                    let mut b = b.lock().unwrap();
                    if c.args.iter().any(|a| a == "TARGETS") {
                        CmdOutput::ok(&b.types)
                    } else if c.args.iter().any(|a| a == "-i") {
                        b.content = c.stdin.clone().unwrap_or_default();
                        b.writes += 1;
                        CmdOutput::default()
                    } else {
                        CmdOutput::ok(&b.content)
                    }
                }
                _ => CmdOutput::default(),
            })
        }));
        let text: String = (1..=401).map(|i| char::from(b'a' + (i % 26) as u8)).collect();
        XdotoolInjector::new(r).without_delays().insert(&text).unwrap();
        {
            let b = board.lock().unwrap();
            assert_eq!(b.typed, 0, "nicht Zeichen für Zeichen getippt");
            assert_eq!(b.keys, 1, "genau eine Einfügen-Tastenkombination");
            assert_eq!(b.writes, 2, "Diktat setzen und alten Inhalt zurücklegen");
            assert_eq!(b.content, "alt", "alter Inhalt wieder da");
        }
    }

    #[test]
    fn x11_fast_paste_falls_back_to_typing_for_password_clipboard_and_aborts_on_focus_loss() {
        #[derive(Default)]
        struct Board {
            types: String,
            content: String,
            writes: usize,
            typed: usize,
            active: usize,
        }
        let board = Arc::new(Mutex::new(Board { types: "text/plain\nx-kde-passwordManagerHint\n".into(), content: "geheim".into(), active: 101, ..Default::default() }));
        let b = board.clone();
        let r = Arc::new(ScriptedRunner::new(&["xdotool", "xclip"], move |c| {
            Ok(match c.program.as_str() {
                "xdotool" => match c.args.first().map(String::as_str) {
                    Some("getactivewindow") => {
                        b.lock().unwrap().active += 1;
                        CmdOutput::ok(&format!("{}\n", b.lock().unwrap().active))
                    }
                    Some("getwindowclassname") => CmdOutput::ok("firefox\n"),
                    Some("type") => {
                        b.lock().unwrap().typed += 1;
                        CmdOutput::default()
                    }
                    _ => CmdOutput::default(),
                },
                "xclip" => {
                    let mut b = b.lock().unwrap();
                    if c.args.iter().any(|a| a == "TARGETS") {
                        CmdOutput::ok(&b.types)
                    } else if c.args.iter().any(|a| a == "-i") {
                        b.writes += 1;
                        CmdOutput::default()
                    } else {
                        CmdOutput::ok(&b.content)
                    }
                }
                _ => CmdOutput::default(),
            })
        }));
        let _ = r;
        let _ = b;
        let inj = XdotoolInjector::new(Arc::new(ScriptedRunner::new(&["xdotool", "xclip"], {
            let b = board.clone();
            move |c| {
                Ok(match c.program.as_str() {
                    "xdotool" if c.args.first().map(String::as_str) == Some("type") => {
                        b.lock().unwrap().typed += 1;
                        CmdOutput::default()
                    }
                    "xdotool" if c.args.first().map(String::as_str) == Some("getactivewindow") => CmdOutput::ok("101\n"),
                    "xdotool" if c.args.first().map(String::as_str) == Some("getwindowclassname") => CmdOutput::ok("firefox\n"),
                    "xclip" if c.args.iter().any(|a| a == "TARGETS") => CmdOutput::ok(&b.lock().unwrap().types),
                    "xclip" if c.args.iter().any(|a| a == "-i") => {
                        b.lock().unwrap().writes += 1;
                        CmdOutput::default()
                    }
                    "xclip" => CmdOutput::ok(&b.lock().unwrap().content),
                    _ => CmdOutput::default(),
                })
            }
        })));
        inj.without_delays().insert("Hallo").unwrap();
        assert!(board.lock().unwrap().typed >= 1, "geschütztes Clipboard: sicher tippen");
        assert_eq!(board.lock().unwrap().writes, 0, "geschütztes Clipboard nie überschreiben");
        assert_eq!(board.lock().unwrap().content, "geheim");

        // Fokuswechsel vor der Einfügen-Taste: keine Auswahl schreiben, keine Taste
        let board2 = Arc::new(Mutex::new(Board { types: "text/plain\n".into(), content: "alt".into(), active: 202, ..Default::default() }));
        let b2 = board2.clone();
        let r2 = Arc::new(ScriptedRunner::new(&["xdotool", "xclip"], move |c| {
            Ok(match c.program.as_str() {
                "xdotool" if c.args.first().map(String::as_str) == Some("getactivewindow") => CmdOutput::ok(&format!("{}\n", b2.lock().unwrap().active)),
                "xclip" if c.args.iter().any(|a| a == "TARGETS") => CmdOutput::ok("TARGETS\ntext/plain\n"),
                "xclip" if c.args.iter().any(|a| a == "-i") => {
                    b2.lock().unwrap().writes += 1;
                    CmdOutput::default()
                }
                "xclip" => CmdOutput::ok("alt"),
                _ => CmdOutput::default(),
            })
        }));
        let err = XdotoolInjector::new(r2).without_delays().insert_at("Diktat", Some("101")).unwrap_err();
        assert!(matches!(err, InjectError::Aborted(_)), "{err}");
        assert_eq!(board2.lock().unwrap().writes, 0);
        assert_eq!(board2.lock().unwrap().content, "alt");
    }

    #[test]
    fn a_failed_restore_is_reported_as_warning_not_swallowed() {
        let clip = Clipboard::new("text/html\n", "alt");
        let (c1, c2) = (clip.clone(), clip.clone());
        let r = Arc::new(
            ScriptedRunner::new(&["wl-copy", "wl-paste", "wtype"], move |c| Ok(if c.program == "wtype" { CmdOutput::default() } else { c1.answer(c) }))
                .with_owner(move |c| Ok(Some(c2.claim(c.stdin.as_deref().unwrap_or_default()))))
                .with_formats(|_, _| Err(std::io::Error::other("Compositor weg"))),
        );
        let w = WtypeInjector::new(r).without_delays();
        w.insert("Diktat").unwrap();
        let warning = w.take_warning().expect("Hinweis");
        assert!(warning.contains("nicht wiederhergestellt") && warning.contains("Compositor weg"), "{warning}");
        assert_eq!(w.take_warning(), None, "einmal abgeholt");
    }
}
