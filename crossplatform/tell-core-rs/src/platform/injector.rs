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
use std::sync::{Arc, Mutex};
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
}

pub trait TextInjector: Send + Sync {
    fn name(&self) -> &'static str;
    /// Text an die Cursor-Position der fokussierten App einfügen
    fn insert(&self, text: &str) -> Result<(), InjectError>;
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

pub struct WtypeInjector {
    runner: Arc<dyn CommandRunner>,
    pub paste_chord: PasteChord,
    /// Zwischenablage sichern und wiederherstellen (Standard: ja)
    pub restore_clipboard: bool,
    /// Pause zwischen `wl-copy` und Einfügen-Taste
    pub before_paste: Duration,
    /// Pause nach der Einfügen-Taste, bevor die Zwischenablage zurückkommt (die Ziel-App liest sie asynchron)
    pub after_paste: Duration,
    warning: Mutex<Option<String>>,
}

impl WtypeInjector {
    pub fn new(runner: Arc<dyn CommandRunner>) -> Self {
        Self {
            runner,
            paste_chord: PasteChord::CtrlV,
            restore_clipboard: true,
            before_paste: Duration::from_millis(30),
            after_paste: PASTE_RESTORE_DELAY,
            warning: Mutex::new(None),
        }
    }

    /// Ohne Wartezeiten (Tests)
    pub fn without_delays(mut self) -> Self {
        self.before_paste = Duration::ZERO;
        self.after_paste = Duration::ZERO;
        self
    }

    fn type_direct(&self, text: &str) -> Result<(), InjectError> {
        for chunk in type_chunks(text, TYPE_CHUNK_CHARS) {
            let opts = RunOptions { timeout: typing_timeout(chunk.chars().count()), ..Default::default() };
            check("wtype", self.runner.run("wtype", &["--", chunk], &opts).map_err(spawn_err("wtype"))?)?;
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
        for tool in ["wl-copy", "wl-paste", "wtype"] {
            if !self.runner.exists(tool) {
                return Err(InjectError::ToolMissing(match tool {
                    "wl-copy" => "wl-copy (Paket wl-clipboard)",
                    "wl-paste" => "wl-paste (Paket wl-clipboard)",
                    _ => "wtype",
                }));
            }
        }
        if text.is_empty() {
            return Ok(());
        }
        *self.warning.lock().unwrap() = None;
        let rich = self.restore_clipboard && self.runner.serves_formats();
        let Some(backup) = backup(&*self.runner, rich)? else { return self.type_direct(text) };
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
        std::thread::sleep(self.before_paste);
        check("wtype", self.runner.run("wtype", self.paste_chord.wtype_args(), &RunOptions::default()).map_err(spawn_err("wtype"))?)?;
        std::thread::sleep(self.after_paste);
        if self.restore_clipboard {
            if let Err(e) = guard.restore() {
                *self.warning.lock().unwrap() = Some(format!("Zwischenablage nicht wiederhergestellt: {e}"));
            }
        }
        Ok(())
    }
}

/// X11: der Text wird direkt getippt (`xdotool type`), die Zwischenablage bleibt unberührt
pub struct XdotoolInjector {
    runner: Arc<dyn CommandRunner>,
}

impl XdotoolInjector {
    pub fn new(runner: Arc<dyn CommandRunner>) -> Self {
        Self { runner }
    }
}

impl TextInjector for XdotoolInjector {
    fn name(&self) -> &'static str {
        "xdotool"
    }

    fn insert(&self, text: &str) -> Result<(), InjectError> {
        if !self.runner.exists("xdotool") {
            return Err(InjectError::ToolMissing("xdotool"));
        }
        if text.is_empty() {
            return Ok(());
        }
        for chunk in type_chunks(text, TYPE_CHUNK_CHARS) {
            let o = RunOptions { stdin: Some(chunk.as_bytes().to_vec()), timeout: typing_timeout(chunk.chars().count()), ..Default::default() };
            check("xdotool", self.runner.run("xdotool", &["type", "--clearmodifiers", "--delay", XDOTOOL_DELAY_MS, "--file", "-"], &o).map_err(spawn_err("xdotool"))?)?;
        }
        Ok(())
    }
}

/// Zwischenablage, die sich wie `wl-copy` und `wl-paste` verhält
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
                assert_eq!(r.lines().last().unwrap(), "wtype -- Hallo");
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
        assert_eq!(x.lines(), vec!["xdotool type --clearmodifiers --delay 12 --file -"]);
        assert_eq!(x.calls()[0].stdin.as_deref(), Some("äö"));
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
        assert_eq!(r.lines().last().unwrap(), "wtype -- Hallo");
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
        assert_eq!(r.lines().last().unwrap(), "wtype -- Hallo");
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
            let calls: Vec<_> = r.calls().into_iter().filter(|c| c.program == program).collect();
            assert!(calls.len() >= 15, "{} Aufrufe", calls.len());
            let mut typed = String::new();
            for c in &calls {
                let chunk = if program == "wtype" { c.args[1].clone() } else { c.stdin.clone().unwrap() };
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
        assert_eq!(r.lines().last().unwrap(), "wtype -- Diktat");
        // auch reiner Text über dem Budget: tippen statt laden
        let big = "t".repeat(MAX_BACKUP_BYTES + 1);
        let r = Arc::new(ScriptedRunner::new(&["wl-copy", "wl-paste", "wtype"], move |call| {
            Ok(if call.args.first().map(String::as_str) == Some("--list-types") { CmdOutput::ok(TEXT) } else if call.program == "wl-paste" { CmdOutput::ok(&big) } else { CmdOutput::default() })
        }));
        WtypeInjector::new(r.clone()).without_delays().insert("Diktat").unwrap();
        assert_eq!(r.lines().last().unwrap(), "wtype -- Diktat");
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
