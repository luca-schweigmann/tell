//! Text ins Zielfenster bringen, ohne je ein Diktat zu verlieren.
//!
//! Der Text liegt schon als `<id>.txt` im Verlauf, bevor diese Schicht läuft (`RecordingStore::deliver`). Hier fällt nur
//! die Entscheidung, wie er ankommt:
//!
//! 1. **Tippen** (`SendInput`, Unicode) für kurze Texte, in kleinen Stücken. Vor jedem Stück wird geprüft, ob das
//!    Zielfenster noch vorn ist; wechselt es mittendrin, hört Tell auf zu tippen.
//! 2. **Einfügen** über die Zwischenablage (Strg+V) für lange Texte. Der alte Inhalt wird gesichert und danach
//!    wiederhergestellt. Sichern, Schreiben und Zurückspielen prüfen jeweils bei geöffneter Zwischenablage, ob inzwischen
//!    jemand anderes kopiert hat; dann bleibt dessen Inhalt stehen. Liegt dort mehr als reiner Text (Bild, Dateien,
//!    formatierter Text aus Word oder dem Browser), kann Tell ihn nicht verlustfrei zurückspielen: die Zwischenablage
//!    bleibt unberührt und der Text wird getippt.
//! 3. **Ablegen**, wenn das Zielfenster nicht erreichbar ist: es läuft mit Administratorrechten (UIPI verwirft `SendInput`
//!    dort stumm, darum wird vorher geprüft), der Fokus hat seit dem Loslassen der Taste gewechselt, oder es gibt kein
//!    Eingabefenster (Sperrbildschirm, UAC-Abfrage). Dann kommt der Text in die Zwischenablage und bleibt dort, dazu ein
//!    deutscher Hinweis.
//!
//! Das Betriebssystem steckt hinter `InsertOs`, damit alle Wege headless getestet werden.

use std::sync::Mutex;
use std::time::Duration;
use tell_core::platform::windows::{release_steps, KeyStep};
use tell_core::platform::{InjectError, TextInjector};

/// Fenster-Handle (HWND als Zahl)
pub type WindowId = isize;

/// Ab dieser Länge (Zeichen) wird eingefügt statt getippt
pub const PASTE_THRESHOLD: usize = 400;
/// So lange bekommt die Ziel-App Zeit, die Zwischenablage nach Strg+V zu lesen, bevor der alte Inhalt zurückkehrt.
/// Langsame Office-Apps (Word, Outlook) lesen erst spät; bei 400 ms fügten sie sonst den alten Inhalt ein.
pub const PASTE_SETTLE: Duration = Duration::from_millis(1200);
/// So viele Zeichen gehen höchstens in einem `SendInput`-Aufruf hinaus; dazwischen wird der Fokus neu geprüft
pub const TYPE_BATCH: usize = 50;

const MODIFIER_POLL: Duration = Duration::from_millis(15);
/// Danach gilt eine gehaltene Umschalttaste als hängen geblieben und wird einmal künstlich losgelassen
const MODIFIER_STUCK: Duration = Duration::from_secs(3);
/// So lange zeigt sich nach dem künstlichen Loslassen, ob der Finger noch drauf ist: die langsamste Tastenwiederholung von
/// Windows kommt alle 500 ms.
const MODIFIER_SETTLE: Duration = Duration::from_millis(600);
/// Eine wirklich gehaltene Taste meldet sich durch die Tastenwiederholung zurück (etwa beim nächsten Diktat). Dann wartet
/// Tell bis hierhin auf den Nutzer und legt den Text danach in die Zwischenablage.
const MODIFIER_LIMIT: Duration = Duration::from_secs(60);

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ClipboardContent {
    Empty,
    Text(String),
    /// Mehr als reiner Text (Bild, Dateien, HTML/RTF neben dem Text): lässt sich nicht verlustfrei zurückspielen
    Other,
    /// Zwischenablage ließ sich nicht öffnen (eine andere App hält sie gerade)
    Unavailable,
}

/// Eindeutige Quittung für einen eigenen Schreibvorgang in der Zwischenablage: Marke und Windows-Sequenznummer zusammen
/// belegen, dass seither keine andere App die Zwischenablage verändert hat.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ClipboardToken {
    pub mark: u32,
    pub sequence: u32,
}

pub trait InsertOs: Send + Sync {
    /// Fenster im Vordergrund; `None` auf dem Sperrbildschirm oder dem sicheren Desktop
    fn foreground(&self) -> Option<WindowId>;
    /// Läuft das Fenster mit höherer Integrität als Tell (UIPI blockt dann `SendInput`)?
    fn is_elevated(&self, window: WindowId) -> bool;
    /// Sitzt der Fokus des Fensters in einem Passwortfeld? Solche Diktate werden weder gespeichert noch eingefügt.
    fn is_password_field(&self, _window: WindowId) -> bool {
        false
    }
    fn password_at_target_or_foreground(&self, target: Target) -> bool {
        matches!(target, Target::Window(hwnd) if self.is_password_field(hwnd))
            || self.foreground().is_some_and(|now| self.is_password_field(now))
    }
    fn type_text(&self, text: &str) -> Result<(), String>;
    /// Inhalt und Stand der Zwischenablage, beides gelesen, solange sie geöffnet ist
    fn read_clipboard(&self) -> (ClipboardContent, u32);
    /// Text setzen und Marke + Sequenznummer dieses Schreibvorgangs liefern. `transient` hält ihn aus Windows-Verlauf und
    /// Cloud-Sync heraus. Mit `unchanged_since` (Stand aus `read_clipboard`) wird nur geschrieben, wenn seither niemand
    /// kopiert hat; sonst bleibt die Zwischenablage unberührt und das Ergebnis ist `Ok(None)`. Prüfung und Schreiben
    /// geschehen in einem Zug bei geöffneter Zwischenablage.
    fn write_clipboard(&self, text: &str, transient: bool, unchanged_since: Option<u32>) -> Result<Option<ClipboardToken>, String>;
    /// Einen zuvor transient gesetzten eigenen Text dauerhaft (nicht-transient) liegen lassen, aber nur, wenn noch exakt
    /// derselbe eigene Schreibvorgang (`ours`) in der Zwischenablage steht. `Ok(None)` = jemand anderes hat inzwischen
    /// kopiert, nichts wurde angefasst.
    fn promote_clipboard(&self, text: &str, ours: ClipboardToken) -> Result<Option<ClipboardToken>, String>;
    /// Gesicherten Inhalt (`Empty` oder `Text`) zurückspielen, aber nur, wenn dort noch exakt der eigene Schreibvorgang
    /// `ours` (Marke und Sequenznummer) liegt. Prüfung und Zurückspielen geschehen in einem Zug bei geöffneter
    /// Zwischenablage. `Ok(false)` = jemand anderes hat inzwischen kopiert, nichts wurde angefasst.
    fn restore_clipboard(&self, backup: &ClipboardContent, ours: ClipboardToken) -> Result<bool, String>;
    /// Strg+V senden
    fn send_paste(&self) -> Result<(), String>;
    /// Umschalttasten, die gerade gedrückt sind (aus `MODIFIER_VKS`)
    fn held_modifiers(&self) -> Vec<u16>;
    fn send_keys(&self, steps: &[KeyStep]) -> Result<(), String>;
    /// Hängende Umschalttasten (aus [`held_modifiers`](Self::held_modifiers)) künstlich loslassen. Standard: Windows-Tastenfolge.
    fn release_modifiers(&self, held: &[u16]) -> Result<(), String> {
        self.send_keys(&release_steps(held))
    }
    fn sleep(&self, d: Duration);
    /// Gesicherten Zwischenablage-Inhalt nach `delay` wiederherstellen. Die Standard-Implementierung wartet synchron
    /// (deterministisch in Tests); `WinOs` legt das Warten in einen eigenen Thread, damit Pille, Verlauf und nächstes
    /// Diktat nicht 1,2 s auf das Zurückspielen warten.
    fn schedule_restore(&self, backup: ClipboardContent, ours: ClipboardToken, delay: Duration) {
        self.sleep(delay);
        let _ = self.restore_clipboard(&backup, ours);
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Blocked {
    Elevated,
    FocusChanged,
    NoTarget,
    InputRejected,
    /// Der Fokus wechselte, nachdem schon ein Teil getippt war
    FocusLostMidway,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Outcome {
    Typed,
    Pasted,
    /// Nicht eingefügt; Text liegt in der Zwischenablage und im Verlauf
    Clipboard(Blocked),
    /// Auf Wunsch nur abgelegt (nachgeholte Diktate werden nie in ein Fenster getippt). Der Text steht im Verlauf;
    /// `on_clipboard` sagt, ob er zusätzlich in die Zwischenablage kam.
    Stored { on_clipboard: bool },
    /// Der Fokus sitzt inzwischen in einem Passwortfeld: weder tippen noch Zwischenablage, Text bleibt lokal gesichert.
    PasswordField,
}

impl Outcome {
    /// Hinweis für Pille und Tray; `None`, wenn der Text normal angekommen ist
    pub fn notice(self) -> Option<&'static str> {
        let why = match self {
            Outcome::Typed | Outcome::Pasted | Outcome::Stored { .. } => return None,
            Outcome::PasswordField => return Some(LATE_PASSWORD_FIELD_NOTICE),
            Outcome::Clipboard(b) => b,
        };
        Some(match why {
            Blocked::Elevated => "Fenster mit Administratorrechten – kopiert",
            Blocked::FocusChanged => "Fenster gewechselt – kopiert",
            Blocked::NoTarget => "Kein Textfeld – kopiert",
            Blocked::InputRejected => "Eingabe blockiert – kopiert",
            Blocked::FocusLostMidway => "Teilweise eingefügt – ein Teil steht schon dort",
        })
    }

    /// Liegt der Text nach dieser Zustellung in der Zwischenablage?
    pub fn on_clipboard(self) -> bool {
        matches!(self, Outcome::Clipboard(_) | Outcome::Stored { on_clipboard: true })
    }
}

/// Hinweis, wenn weder Fenster noch Zwischenablage erreichbar waren (der Text bleibt als offenes Diktat im Verlauf)
pub const NOTICE_HISTORY_ONLY: &str = "Nicht eingefügt, im Verlauf gespeichert – „Kopieren“";
/// Hinweis bei einem Diktat in ein Passwortfeld: nichts gespeichert, nichts eingefügt.
pub const PASSWORD_FIELD_NOTICE: &str = "Passwortfeld — nicht gespeichert";
/// Hinweis, wenn der Fokus erst während Aufnahme/Erkennung ins Passwortfeld wechselte: lokal erhalten, nichts eingefügt.
pub const LATE_PASSWORD_FIELD_NOTICE: &str = "Passwortfeld – nur lokal gesichert";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Target {
    /// In dieses Fenster gehört der Text (Vordergrund beim Loslassen der Taste)
    Window(WindowId),
    /// Beim Loslassen war kein Fenster im Vordergrund
    None,
    /// Nur ablegen, nichts tippen
    StoreOnly,
    /// Nur im Verlauf sichern, auch die Zwischenablage unberührt lassen (z. B. beim Nachholen mehrerer Diktate)
    StoreOnlyNoClipboard,
}

/// Wartet, bis keine Umschalttaste mehr gedrückt ist. Die Erkennung ist oft fertig, bevor der Finger die Diktat-Taste
/// losgelassen hat: getippte Zeichen kämen dann als Alt+Zeichen an (Leertaste öffnet das Systemmenü, „n“ minimiert).
/// `false`, wenn die Taste bis zuletzt gehalten wird.
pub fn wait_for_free_modifiers(os: &impl InsertOs) -> bool {
    let (mut waited, mut released) = (Duration::ZERO, false);
    loop {
        let held = os.held_modifiers();
        if held.is_empty() {
            return true;
        }
        if waited >= MODIFIER_LIMIT {
            return false;
        }
        let mut pause = MODIFIER_POLL;
        if waited >= MODIFIER_STUCK && !released {
            released = true;
            let _ = os.release_modifiers(&held);
            pause = MODIFIER_SETTLE;
        }
        os.sleep(pause);
        waited += pause;
    }
}

/// Darf jetzt eine Eingabe ins Zielfenster?
enum Gate {
    Open,
    Password,
    Blocked(Blocked),
}

struct PendingPaste {
    text: String,
    backup: ClipboardContent,
    token: ClipboardToken,
}

pub struct SafeInjector<O: InsertOs> {
    os: O,
    restore_clipboard: bool,
    target: Mutex<Target>,
    pinned_clipboard: Mutex<Option<u32>>,
    /// Beim Loslassen beobachtete Zwischenablage-Sequenznummer der laufenden Aufnahme
    release_sequence: Mutex<Option<u32>>,
    last: Mutex<Option<Outcome>>,
    last_token: Mutex<Option<ClipboardToken>>,
    /// Letzter Einfüge-Vorgang, dessen alter Inhalt noch im Hintergrund zurückgespielt wird
    pending_paste: Mutex<Option<PendingPaste>>,
}

impl<O: InsertOs> SafeInjector<O> {
    pub fn new(os: O, restore_clipboard: bool) -> Self {
        Self {
            os,
            restore_clipboard,
            target: Mutex::new(Target::None),
            pinned_clipboard: Mutex::new(None),
            release_sequence: Mutex::new(None),
            last: Mutex::new(None),
            last_token: Mutex::new(None),
            pending_paste: Mutex::new(None),
        }
    }

    pub fn os(&self) -> &O {
        &self.os
    }

    /// Geht dieses Diktat in ein Passwortfeld? Dann wird es weder gespeichert noch zugestellt.
    pub fn is_password_target(&self, target: Target) -> bool {
        matches!(target, Target::Window(w) if self.os.is_password_field(w))
    }

    /// Sequenznummer der Zwischenablage beim Loslassen der Diktat-Taste merken: hat der Nutzer während der Erkennung
    /// selbst kopiert, wird seine Zwischenablage weder überschrieben noch zurückgespielt.
    pub fn remember_clipboard_sequence(&self, seen: u32) {
        *self.release_sequence.lock().unwrap() = Some(seen);
    }

    pub fn clear_clipboard_sequence(&self) {
        *self.release_sequence.lock().unwrap() = None;
    }

    /// Direktes „Kopieren“ aus dem Verlauf/der Pille, ohne fremde geschützte Inhalte zu überschreiben.
    pub fn copy_text(&self, text: &str) -> bool {
        let (content, seen) = self.os.read_clipboard();
        if matches!(content, ClipboardContent::Other | ClipboardContent::Unavailable) {
            return false;
        }
        matches!(self.os.write_clipboard(text, false, Some(seen)), Ok(Some(_)))
    }

    /// Vor jeder Zustellung setzen
    pub fn arm(&self, target: Target) {
        *self.target.lock().unwrap() = target;
        let pinned = self.release_sequence.lock().unwrap().take();
        *self.pinned_clipboard.lock().unwrap() = pinned;
        *self.last.lock().unwrap() = None;
        *self.last_token.lock().unwrap() = None;
    }

    /// Wie `arm`, bindet das Schreiben in die Zwischenablage aber an eine schon gelesene Sequenznummer
    /// (so stammen Sicherung und Schreibbedingung im Selbsttest aus demselben Schnappschuss).
    pub fn arm_with_clipboard_sequence(&self, target: Target, seen: u32) {
        self.arm(target);
        *self.pinned_clipboard.lock().unwrap() = Some(seen);
    }

    /// Ergebnis der letzten Zustellung (einmal abholbar)
    pub fn take_outcome(&self) -> Option<Outcome> {
        self.last.lock().unwrap().take()
    }

    /// Quittung eines letzten Ablegens in der Zwischenablage (für den bedingten Rückbau im Selbsttest)
    pub fn take_clipboard_token(&self) -> Option<ClipboardToken> {
        self.last_token.lock().unwrap().take()
    }

    /// Sitzt der aktuelle Fokus (oder das Zielfenster selbst) gerade in einem Passwortfeld?
    fn password_now(&self, target: Target) -> bool {
        matches!(target, Target::Window(_)) && self.os.password_at_target_or_foreground(target)
    }

    fn blocked(&self, target: Target) -> Option<Blocked> {
        let Target::Window(wanted) = target else { return Some(Blocked::NoTarget) };
        let Some(now) = self.os.foreground() else { return Some(Blocked::NoTarget) };
        if now != wanted {
            return Some(Blocked::FocusChanged);
        }
        self.os.is_elevated(now).then_some(Blocked::Elevated)
    }

    /// Vor jeder Eingabe: Umschalttasten frei, kein Passwortfeld, Zielfenster vorn. Die beiden Fensterprüfungen dauern,
    /// darum zählen die Tasten danach noch einmal.
    fn gate(&self, target: Target) -> Gate {
        loop {
            let free = wait_for_free_modifiers(&self.os);
            if self.password_now(target) {
                return Gate::Password;
            }
            if let Some(why) = self.blocked(target) {
                return Gate::Blocked(why);
            }
            if !free {
                return Gate::Blocked(Blocked::InputRejected);
            }
            if self.os.held_modifiers().is_empty() {
                return Gate::Open;
            }
        }
    }

    fn clipboard_err(stderr: impl Into<String>) -> InjectError {
        InjectError::Command { program: "Zwischenablage".into(), status: 0, stderr: stderr.into() }
    }

    /// Prüft unabhängig von `restore_clipboard`, ob die Zwischenablage frei von geschützten Inhalten (Bild, Dateien,
    /// HTML/RTF) ist, und liefert Inhalt + Sequenznummer für einen bedingten Schreibvorgang.
    fn safe_clipboard_snapshot(&self) -> Option<(ClipboardContent, u32)> {
        let pinned = *self.pinned_clipboard.lock().unwrap();
        let (content, seen) = self.os.read_clipboard();
        if matches!(content, ClipboardContent::Other | ClipboardContent::Unavailable) {
            return None;
        }
        if pinned.is_some_and(|expected| expected != seen) {
            return None;
        }
        Some((content, pinned.unwrap_or(seen)))
    }

    /// Text ablegen, ohne formatierte/fremde Inhalte oder frisch kopierte Daten des Nutzers zu überschreiben.
    /// Gilt unabhängig von `restore_clipboard`: geschützte Inhalte bleiben stehen, der Text bleibt im Verlauf (`NOTICE_HISTORY_ONLY`).
    fn keep_on_clipboard(&self, text: &str, why: Blocked) -> Result<Outcome, InjectError> {
        let Some((_, seen)) = self.safe_clipboard_snapshot() else {
            return Err(Self::clipboard_err("Die Zwischenablage enthält mehr als reinen Text, ist belegt oder hat sich geändert; sie bleibt unverändert."));
        };
        match self.os.write_clipboard(text, false, Some(seen)).map_err(Self::clipboard_err)? {
            Some(token) => {
                *self.last_token.lock().unwrap() = Some(token);
                Ok(Outcome::Clipboard(why))
            }
            None => Err(Self::clipboard_err("Die Zwischenablage hat sich inzwischen geändert; der Text bleibt im Verlauf.")),
        }
    }

    /// Nach dem Vorbereiten für Strg+V: nur dauerhaft in der Zwischenablage halten, solange noch exakt unser eigener
    /// Schreibvorgang `ours` dort steht; eine frischere Kopie des Nutzers wird nie überschrieben.
    fn promote_or_leave(&self, text: &str, ours: ClipboardToken, why: Blocked) -> Result<Outcome, InjectError> {
        match self.os.promote_clipboard(text, ours).map_err(Self::clipboard_err)? {
            Some(token) => {
                *self.last_token.lock().unwrap() = Some(token);
                Ok(Outcome::Clipboard(why))
            }
            None => Err(Self::clipboard_err("Die Zwischenablage wurde inzwischen neu belegt; der Text bleibt im Verlauf.")),
        }
    }

    /// Stückweise tippen. Vor jedem Stück muss das Zielfenster noch vorn und jede Umschalttaste losgelassen sein; sonst hört Tell auf und legt den ganzen
    /// Text ab (nur wenn `allow_clipboard_fallback` gesetzt und die Zwischenablage frei von geschützten/neueren Inhalten ist).
    fn type_or_keep(&self, text: &str, target: Target, allow_clipboard_fallback: bool) -> Result<Outcome, InjectError> {
        for (i, batch) in typing_batches(text, TYPE_BATCH).into_iter().enumerate() {
            // Unmittelbar vor jedem Tipp-Stück den aktuellen Feldkontext prüfen: ein Passwortfeld bekommt weder
            // Tastatur noch Zwischenablage.
            match self.gate(target) {
                Gate::Open => {}
                Gate::Password => return Ok(Outcome::PasswordField),
                Gate::Blocked(_) if !allow_clipboard_fallback => {
                    return Err(Self::clipboard_err("Die Zwischenablage wurde inzwischen neu belegt; der Text bleibt im Verlauf."));
                }
                Gate::Blocked(why) => return self.keep_on_clipboard(text, if i == 0 { why } else { Blocked::FocusLostMidway }),
            }
            if self.os.type_text(batch).is_err() {
                if !allow_clipboard_fallback {
                    return Err(Self::clipboard_err("Tippen abgelehnt und die Zwischenablage wurde inzwischen neu belegt; der Text bleibt im Verlauf."));
                }
                // Ein Teil kann schon im Fenster stehen; auch ein später gescheiterter Batch wird als „Teilweise
                // eingefügt“ gemeldet, nicht wie ein kompletter Fehlschlag des ersten Batches.
                let why = if i > 0 { Blocked::FocusLostMidway } else { Blocked::InputRejected };
                return self.keep_on_clipboard(text, why);
            }
        }
        Ok(Outcome::Typed)
    }

    fn paste(&self, text: &str, target: Target) -> Result<Outcome, InjectError> {
        // Schon hier warten, damit der Diktattext nicht in der Zwischenablage liegt, solange der Nutzer eine Taste hält
        match self.gate(target) {
            Gate::Open => {}
            Gate::Password => return Ok(Outcome::PasswordField),
            Gate::Blocked(why) => return self.keep_on_clipboard(text, why),
        }
        let Some((mut backup, seen)) = self.safe_clipboard_snapshot() else {
            return self.type_or_keep(text, target, true);
        };
        // Folgt ein zweites langes Diktat, bevor der erste Hintergrund-Restore lief, liegt in der Zwischenablage noch
        // Tells eigener Text. Dann gehört zur Sicherung der ursprüngliche Inhalt von damals, nicht das erste Diktat.
        if let Some(pending) = self.pending_paste.lock().unwrap().as_ref() {
            if seen == pending.token.sequence && matches!(&backup, ClipboardContent::Text(t) if *t == pending.text) {
                backup = pending.backup.clone();
            }
        }
        // `transient = true` gilt immer für das vorübergehende Einfügen (kein Verlauf/Cloud-Sync).
        // `Ok(None)`: zwischen Sichern und Schreiben hat der Nutzer selbst kopiert; sein Inhalt bleibt stehen und
        // darf auch bei einem späteren Tipp-Fehler nicht mehr überschrieben werden.
        let Ok(Some(ours)) = self.os.write_clipboard(text, true, Some(seen)) else {
            return self.type_or_keep(text, target, false);
        };
        // Das Schreiben hat gedauert: Strg+V geht nur hinaus, wenn jetzt noch alles passt.
        loop {
            match self.gate(target) {
                Gate::Open => {}
                // Seine Zwischenablage bleibt unberührt: unser transienter Text wird zurückgenommen.
                Gate::Password => {
                    let _ = self.os.restore_clipboard(&backup, ours);
                    return Ok(Outcome::PasswordField);
                }
                Gate::Blocked(why) => return self.promote_or_leave(text, ours, why),
            }
            // Hat der Nutzer inzwischen etwas kopiert, wird nicht eingefügt und seine Zwischenablage bleibt unangetastet
            // (der Text steht im Verlauf).
            let (_, current_sequence) = self.os.read_clipboard();
            if current_sequence != ours.sequence {
                return Err(Self::clipboard_err(
                    "Die Zwischenablage hat sich zwischen Schreiben und Einfügen geändert; der Text bleibt im Verlauf.",
                ));
            }
            if self.os.held_modifiers().is_empty() {
                break;
            }
        }
        if self.os.send_paste().is_err() {
            return self.promote_or_leave(text, ours, Blocked::InputRejected);
        }
        if self.restore_clipboard {
            *self.pending_paste.lock().unwrap() = Some(PendingPaste {
                text: text.to_string(),
                backup: backup.clone(),
                token: ours,
            });
            self.os.schedule_restore(backup, ours, PASTE_SETTLE);
        }
        Ok(Outcome::Pasted)
    }

    fn deliver(&self, text: &str) -> Result<Outcome, InjectError> {
        let target = *self.target.lock().unwrap();
        if target == Target::StoreOnlyNoClipboard {
            return Ok(Outcome::Stored { on_clipboard: false });
        }
        if target == Target::StoreOnly {
            let on_clipboard = match self.safe_clipboard_snapshot() {
                Some((_, seen)) => matches!(self.os.write_clipboard(text, false, Some(seen)), Ok(Some(_))),
                None => false,
            };
            return Ok(Outcome::Stored { on_clipboard });
        }
        // Späterer Wechsel ins Passwortfeld: keine automatische Eingabe, keine Zwischenablage, Text bleibt im Verlauf.
        if self.password_now(target) {
            return Ok(Outcome::PasswordField);
        }
        if let Some(why) = self.blocked(target) {
            return self.keep_on_clipboard(text, why);
        }
        if text.chars().count() > PASTE_THRESHOLD {
            self.paste(text, target)
        } else {
            self.type_or_keep(text, target, true)
        }
    }
}

impl<O: InsertOs> TextInjector for SafeInjector<O> {
    fn name(&self) -> &'static str {
        "SendInput + Zwischenablage (Windows)"
    }

    /// `Err` nur, wenn der Text weder im Fenster noch in der Zwischenablage gelandet ist; die Sitzung bleibt dann offen.
    fn insert(&self, text: &str) -> Result<(), InjectError> {
        let outcome = self.deliver(text)?;
        *self.last.lock().unwrap() = Some(outcome);
        Ok(())
    }
}

/// Integritätsstufe (RID des Mandatory Labels) von Tell und Zielprozess vergleichen. Ein Prozess, dessen Token Tell nicht
/// lesen darf, gilt als höher eingestuft.
pub fn uipi_blocks(own: u32, target: Option<u32>) -> bool {
    target.map(|t| t > own).unwrap_or(true)
}

/// Text in Stücke von höchstens `max` Zeichen teilen, nie zwischen `\r` und `\n` (das Paar ist ein einziges Enter)
pub fn typing_batches(text: &str, max: usize) -> Vec<&str> {
    let max = max.max(1);
    let mut out = Vec::new();
    let (mut start, mut count, mut prev) = (0, 0, '\0');
    for (i, c) in text.char_indices() {
        if count >= max && !(prev == '\r' && c == '\n') {
            out.push(&text[start..i]);
            start = i;
            count = 0;
        }
        count += 1;
        prev = c;
    }
    if start < text.len() {
        out.push(&text[start..]);
    }
    out
}

/// `CF_TEXT`, `CF_OEMTEXT`, `CF_UNICODETEXT` und `CF_LOCALE`: Windows erzeugt sie alle aus einem reinen Unicode-Text
const PLAIN_TEXT_FORMATS: [u32; 4] = [1, 7, 13, 16];

/// Lässt sich der Inhalt der Zwischenablage allein aus seinem Unicode-Text wiederherstellen? Nur dann, wenn außer den
/// reinen Textformaten und Tells eigenen Marken (`own`) nichts dort liegt.
pub fn plain_text_only(formats: &[u32], own: &[u32]) -> bool {
    formats.contains(&13) && formats.iter().all(|f| PLAIN_TEXT_FORMATS.contains(f) || own.contains(f))
}

/// Wie `plain_text_only`, aber Tells Datenschutzformate (`exclusions`: kein Verlauf, kein Cloud-Sync) zählen nur, wenn Tells eigene
/// Marke (`mark`) im Inhalt steht. Hat eine andere App (Passwortmanager, Banking) diese Formate gesetzt, ist der Inhalt geschützt
/// (`Other`): Tell überschreibt ihn nicht und spielt ihn nicht ohne die Ausschlüsse zurück, sondern tippt den Text.
pub fn plain_text_only_marked(formats: &[u32], mark: u32, exclusions: &[u32]) -> bool {
    if formats.contains(&mark) {
        formats.contains(&13) && formats.iter().all(|f| PLAIN_TEXT_FORMATS.contains(f) || *f == mark || exclusions.contains(f))
    } else {
        plain_text_only(formats, &[])
    }
}

/// Headless-Ersatz für das Betriebssystem (Tests dieses Crates und die Ablaufprüfung in `tests/`)
pub mod fake {
    use super::*;

    #[derive(Debug, Default)]
    pub struct State {
        pub foreground: Option<WindowId>,
        pub elevated: Vec<WindowId>,
        pub password_fields: Vec<WindowId>,
        pub clipboard: Option<ClipboardContent>,
        pub sequence: u32,
        pub mark: Option<u32>,
        pub next_mark: u32,
        pub typed: Vec<String>,
        /// Textfeld im Zielfenster: vor der Auswahl, Auswahl, danach. Die erste Eingabe ersetzt die Auswahl wie in jeder App.
        pub field: [String; 3],
        pub pastes: Vec<String>,
        pub transient_writes: usize,
        pub fail_type: bool,
        /// Nach so vielen erfolgreichen Tipp-Stücken scheitert `type_text`
        pub fail_type_after: Option<usize>,
        pub fail_paste: bool,
        pub fail_clipboard_write: bool,
        /// Simuliert einen Nutzer, der während der Wartezeit selbst etwas kopiert
        pub copy_during_settle: Option<String>,
        /// Simuliert einen Nutzer, der zwischen Sichern und Schreiben selbst etwas kopiert
        pub copy_after_read: Option<String>,
        /// Simuliert einen Nutzer, der direkt nach Tells transientem Schreiben etwas kopiert
        pub copy_after_write: Option<ClipboardContent>,
        /// Nach so vielen getippten Stücken wechselt der Vordergrund zu diesem Fenster
        pub focus_after_batches: Option<(usize, WindowId)>,
        /// Nach dem nächsten Schreiben in die Zwischenablage wechselt der Vordergrund zu diesem Fenster
        pub focus_after_write: Option<WindowId>,
    }

    impl State {
        fn input(&mut self, text: &str) {
            self.field[1].clear();
            self.field[0].push_str(text);
        }
    }

    #[derive(Default)]
    pub struct FakeOs(pub Mutex<State>);

    impl FakeOs {
        pub fn with(f: impl FnOnce(&mut State)) -> Self {
            let mut s = State { clipboard: Some(ClipboardContent::Empty), next_mark: 1, ..Default::default() };
            f(&mut s);
            FakeOs(Mutex::new(s))
        }

        pub fn clipboard(&self) -> ClipboardContent {
            self.0.lock().unwrap().clipboard.clone().unwrap_or(ClipboardContent::Empty)
        }
    }

    impl InsertOs for FakeOs {
        fn foreground(&self) -> Option<WindowId> {
            self.0.lock().unwrap().foreground
        }
        fn is_elevated(&self, w: WindowId) -> bool {
            self.0.lock().unwrap().elevated.contains(&w)
        }
        fn is_password_field(&self, w: WindowId) -> bool {
            self.0.lock().unwrap().password_fields.contains(&w)
        }
        fn type_text(&self, text: &str) -> Result<(), String> {
            let mut s = self.0.lock().unwrap();
            if s.fail_type || s.fail_type_after.is_some_and(|n| s.typed.len() >= n) {
                return Err("SendInput lieferte 0".into());
            }
            s.typed.push(text.to_string());
            s.input(text);
            if let Some((after, window)) = s.focus_after_batches {
                if s.typed.len() >= after {
                    s.foreground = Some(window);
                }
            }
            Ok(())
        }
        fn read_clipboard(&self) -> (ClipboardContent, u32) {
            let mut s = self.0.lock().unwrap();
            let seen = (s.clipboard.clone().unwrap_or(ClipboardContent::Empty), s.sequence);
            if let Some(t) = s.copy_after_read.take() {
                s.clipboard = Some(ClipboardContent::Text(t));
                s.mark = None;
                s.sequence += 1;
            }
            seen
        }
        fn write_clipboard(&self, text: &str, transient: bool, unchanged_since: Option<u32>) -> Result<Option<ClipboardToken>, String> {
            let mut s = self.0.lock().unwrap();
            if s.fail_clipboard_write {
                return Err("OpenClipboard schlug fehl".into());
            }
            if unchanged_since.is_some_and(|seen| seen != s.sequence) {
                return Ok(None);
            }
            s.clipboard = Some(ClipboardContent::Text(text.to_string()));
            s.sequence += 1;
            let mark = s.next_mark;
            s.next_mark += 1;
            s.mark = Some(mark);
            let token = ClipboardToken { mark, sequence: s.sequence };
            s.transient_writes += transient as usize;
            if let Some(window) = s.focus_after_write.take() {
                s.foreground = Some(window);
            }
            if let Some(other) = s.copy_after_write.take() {
                s.clipboard = Some(other);
                s.mark = None;
                s.sequence += 1;
            }
            Ok(Some(token))
        }
        fn promote_clipboard(&self, text: &str, ours: ClipboardToken) -> Result<Option<ClipboardToken>, String> {
            let mut s = self.0.lock().unwrap();
            if s.fail_clipboard_write {
                return Err("OpenClipboard schlug fehl".into());
            }
            if s.mark != Some(ours.mark) || s.sequence != ours.sequence {
                return Ok(None);
            }
            s.clipboard = Some(ClipboardContent::Text(text.to_string()));
            s.sequence += 1;
            let mark = s.next_mark;
            s.next_mark += 1;
            s.mark = Some(mark);
            Ok(Some(ClipboardToken { mark, sequence: s.sequence }))
        }
        fn restore_clipboard(&self, backup: &ClipboardContent, ours: ClipboardToken) -> Result<bool, String> {
            let mut s = self.0.lock().unwrap();
            if s.mark != Some(ours.mark) || s.sequence != ours.sequence {
                return Ok(false);
            }
            s.clipboard = Some(backup.clone());
            s.mark = None;
            s.sequence += 1;
            Ok(true)
        }
        fn send_paste(&self) -> Result<(), String> {
            let mut s = self.0.lock().unwrap();
            if s.fail_paste {
                return Err("SendInput lieferte 0".into());
            }
            if let Some(ClipboardContent::Text(t)) = s.clipboard.clone() {
                s.input(&t);
                s.pastes.push(t);
            }
            Ok(())
        }
        fn held_modifiers(&self) -> Vec<u16> {
            vec![]
        }
        fn send_keys(&self, _steps: &[KeyStep]) -> Result<(), String> {
            Ok(())
        }
        fn sleep(&self, _d: Duration) {
            let mut s = self.0.lock().unwrap();
            if let Some(t) = s.copy_during_settle.take() {
                s.clipboard = Some(ClipboardContent::Text(t));
                s.mark = None;
                s.sequence += 1;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::fake::FakeOs;
    use super::*;

    const UMLAUTS: &str = "Größe: 5 €, Maß für Müller & Söhne – „äöüß€“ 😀";

    fn long_text() -> String {
        format!("{UMLAUTS} ").repeat(20)
    }

    fn run(os: FakeOs, target: Target, text: &str, restore: bool) -> (SafeInjector<FakeOs>, Result<(), InjectError>) {
        let inj = SafeInjector::new(os, restore);
        inj.arm(target);
        let r = inj.insert(text);
        (inj, r)
    }

    #[test]
    fn short_text_is_typed_unchanged_and_the_clipboard_stays_untouched() {
        let os = FakeOs::with(|s| {
            s.foreground = Some(7);
            s.clipboard = Some(ClipboardContent::Text("meins".into()));
        });
        let (inj, r) = run(os, Target::Window(7), UMLAUTS, true);
        assert!(r.is_ok());
        assert_eq!(inj.take_outcome(), Some(Outcome::Typed));
        let s = inj.os().0.lock().unwrap();
        assert_eq!(s.typed.concat(), UMLAUTS);
        assert_eq!(s.clipboard, Some(ClipboardContent::Text("meins".into())));
        assert_eq!(s.sequence, 0);
    }

    #[test]
    fn umlauts_and_euro_become_single_utf16_units_for_sendinput() {
        use tell_core::platform::windows::{plan_keystrokes, Stroke};
        let plan = plan_keystrokes("äöüß€");
        assert_eq!(plan, [0xE4, 0xF6, 0xFC, 0xDF, 0x20AC].map(Stroke::Unit).to_vec());
        // Zeichen außerhalb der BMP gehen als Surrogatpaar, Zeilenumbrüche als echte Enter-Taste.
        assert_eq!(plan_keystrokes("😀\n"), vec![Stroke::Unit(0xD83D), Stroke::Unit(0xDE00), Stroke::ShiftEnter]);
    }

    #[test]
    fn long_text_is_pasted_and_the_old_clipboard_comes_back() {
        let text = long_text();
        let os = FakeOs::with(|s| {
            s.foreground = Some(7);
            s.clipboard = Some(ClipboardContent::Text("vorher kopiert".into()));
        });
        let (inj, r) = run(os, Target::Window(7), &text, true);
        assert!(r.is_ok());
        assert_eq!(inj.take_outcome(), Some(Outcome::Pasted));
        let s = inj.os().0.lock().unwrap();
        assert_eq!(s.pastes, vec![text]);
        assert!(s.typed.is_empty());
        assert_eq!(s.transient_writes, 1, "der eingefügte Text bleibt aus dem Windows-Verlauf");
        assert_eq!(s.clipboard, Some(ClipboardContent::Text("vorher kopiert".into())));
    }

    #[test]
    fn empty_clipboard_is_empty_again_after_pasting() {
        let os = FakeOs::with(|s| s.foreground = Some(7));
        let (inj, _) = run(os, Target::Window(7), &long_text(), true);
        assert_eq!(inj.os().clipboard(), ClipboardContent::Empty);
    }

    #[test]
    fn a_copy_by_the_user_during_the_paste_is_never_overwritten() {
        let os = FakeOs::with(|s| {
            s.foreground = Some(7);
            s.clipboard = Some(ClipboardContent::Text("alt".into()));
            s.copy_during_settle = Some("neu vom Nutzer".into());
        });
        let (inj, _) = run(os, Target::Window(7), &long_text(), true);
        assert_eq!(inj.take_outcome(), Some(Outcome::Pasted));
        assert_eq!(inj.os().clipboard(), ClipboardContent::Text("neu vom Nutzer".into()));
    }

    /// Diktieren über einer Auswahl ersetzt sie wie Tippen, kurz (getippt) wie lang (eingefügt), einmal und ohne Rest. Kann Tell
    /// nicht einfügen, bleibt die Auswahl stehen und der Text liegt bereit.
    #[test]
    fn dictating_over_a_selection_replaces_it_once_and_a_blocked_insert_leaves_it_alone() {
        let field = ["Hallo ", "alter Text", ", danke."].map(String::from);
        for text in ["neu".to_string(), "x".repeat(TYPE_BATCH * 3), long_text()] {
            for clipboard in [ClipboardContent::Text("vorher".into()), ClipboardContent::Other] {
                let os = FakeOs::with(|s| (s.foreground, s.field, s.clipboard) = (Some(7), field.clone(), Some(clipboard.clone())));
                let (inj, r) = run(os, Target::Window(7), &text, true);
                r.unwrap();
                assert_eq!(inj.os().0.lock().unwrap().field.concat(), format!("Hallo {text}, danke."));
            }
            for block in [0, 1, 2] {
                let os = FakeOs::with(|s| {
                    (s.foreground, s.field) = (Some(7), field.clone());
                    match block {
                        0 => s.foreground = Some(8),
                        1 => s.password_fields.push(7),
                        _ => (s.fail_type, s.fail_paste) = (true, true),
                    }
                });
                let (inj, _) = run(os, Target::Window(7), &text, true);
                assert_eq!(inj.os().0.lock().unwrap().field, field, "Auswahl angetastet: {block}");
            }
        }
    }

    #[test]
    fn image_or_busy_clipboard_is_left_alone_and_long_text_is_typed() {
        for content in [ClipboardContent::Other, ClipboardContent::Unavailable] {
            let text = long_text();
            let os = FakeOs::with(|s| {
                s.foreground = Some(7);
                s.clipboard = Some(content.clone());
            });
            let (inj, _) = run(os, Target::Window(7), &text, true);
            assert_eq!(inj.take_outcome(), Some(Outcome::Typed));
            let s = inj.os().0.lock().unwrap();
            assert_eq!(s.typed.concat(), text);
            assert!(s.typed.iter().all(|b| b.chars().count() <= TYPE_BATCH));
            assert_eq!(s.clipboard, Some(content));
            assert_eq!(s.sequence, 0);
        }
    }

    #[test]
    fn restore_switched_off_leaves_plain_text_on_clipboard_but_still_protects_rich_content() {
        let text = long_text();
        let os = FakeOs::with(|s| {
            s.foreground = Some(7);
            s.clipboard = Some(ClipboardContent::Text("vorher".into()));
        });
        let (inj, _) = run(os, Target::Window(7), &text, false);
        assert_eq!(inj.take_outcome(), Some(Outcome::Pasted));
        assert_eq!(inj.os().clipboard(), ClipboardContent::Text(text.clone()));

        // Auch mit restore=false bleiben formatierte Inhalte (Bild/HTML/Dateien) unangetastet:
        let os = FakeOs::with(|s| {
            s.foreground = Some(7);
            s.clipboard = Some(ClipboardContent::Other);
            s.fail_type = true;
        });
        let (inj, r) = run(os, Target::Window(7), &text, false);
        assert!(r.is_err());
        assert_eq!(inj.os().clipboard(), ClipboardContent::Other);

        let os = FakeOs::with(|s| {
            s.clipboard = Some(ClipboardContent::Other);
        });
        let (inj, r) = run(os, Target::StoreOnly, UMLAUTS, false);
        assert!(r.is_ok());
        assert_eq!(inj.take_outcome(), Some(Outcome::Stored { on_clipboard: false }));
        assert_eq!(inj.os().clipboard(), ClipboardContent::Other);
    }

    #[test]
    fn elevated_window_gets_nothing_typed_and_the_text_waits_on_the_clipboard() {
        for text in [UMLAUTS.to_string(), long_text()] {
            let os = FakeOs::with(|s| {
                s.foreground = Some(9);
                s.elevated = vec![9];
                s.clipboard = Some(ClipboardContent::Text("alt".into()));
            });
            let (inj, r) = run(os, Target::Window(9), &text, true);
            assert!(r.is_ok());
            let outcome = inj.take_outcome().unwrap();
            assert_eq!(outcome, Outcome::Clipboard(Blocked::Elevated));
            assert!(outcome.notice().unwrap().contains("Administratorrechten"));
            let s = inj.os().0.lock().unwrap();
            assert!(s.typed.is_empty() && s.pastes.is_empty());
            assert_eq!(s.clipboard, Some(ClipboardContent::Text(text)));
            assert_eq!(s.transient_writes, 0, "der abgelegte Text darf im Windows-Verlauf bleiben");
        }
    }

    #[test]
    fn focus_change_during_recognition_keeps_the_text_out_of_the_wrong_window() {
        let os = FakeOs::with(|s| s.foreground = Some(2));
        let (inj, r) = run(os, Target::Window(1), UMLAUTS, true);
        assert!(r.is_ok());
        let outcome = inj.take_outcome().unwrap();
        assert_eq!(outcome, Outcome::Clipboard(Blocked::FocusChanged));
        assert!(outcome.notice().unwrap().contains("gewechselt"));
        assert!(inj.os().0.lock().unwrap().typed.is_empty());
        assert_eq!(inj.os().clipboard(), ClipboardContent::Text(UMLAUTS.into()));
    }

    #[test]
    fn lock_screen_or_uac_prompt_counts_as_no_target() {
        for (target, foreground) in [(Target::Window(1), None), (Target::None, Some(1))] {
            let os = FakeOs::with(|s| s.foreground = foreground);
            let (inj, _) = run(os, target, UMLAUTS, true);
            assert_eq!(inj.take_outcome(), Some(Outcome::Clipboard(Blocked::NoTarget)));
            assert_eq!(inj.os().clipboard(), ClipboardContent::Text(UMLAUTS.into()));
        }
    }

    #[test]
    fn rejected_input_falls_back_to_the_clipboard() {
        let os = FakeOs::with(|s| {
            s.foreground = Some(7);
            s.fail_type = true;
        });
        let (inj, r) = run(os, Target::Window(7), UMLAUTS, true);
        assert!(r.is_ok());
        assert_eq!(inj.take_outcome(), Some(Outcome::Clipboard(Blocked::InputRejected)));
        assert_eq!(inj.os().clipboard(), ClipboardContent::Text(UMLAUTS.into()));

        let text = long_text();
        let os = FakeOs::with(|s| {
            s.foreground = Some(7);
            s.clipboard = Some(ClipboardContent::Text("alt".into()));
            s.fail_paste = true;
        });
        let (inj, _) = run(os, Target::Window(7), &text, true);
        assert_eq!(inj.take_outcome(), Some(Outcome::Clipboard(Blocked::InputRejected)));
        assert_eq!(inj.os().clipboard(), ClipboardContent::Text(text), "nach gescheitertem Strg+V wird nichts zurückgespielt");
    }

    #[test]
    fn only_a_dead_clipboard_on_top_of_a_blocked_window_is_an_error() {
        let os = FakeOs::with(|s| {
            s.foreground = Some(9);
            s.elevated = vec![9];
            s.fail_clipboard_write = true;
        });
        let (inj, r) = run(os, Target::Window(9), UMLAUTS, true);
        assert!(r.is_err(), "die Sitzung muss offen bleiben");
        assert_eq!(inj.take_outcome(), None);
    }

    #[test]
    fn store_only_never_types() {
        let os = FakeOs::with(|s| s.foreground = Some(7));
        let (inj, r) = run(os, Target::StoreOnly, UMLAUTS, true);
        assert!(r.is_ok());
        assert_eq!(inj.take_outcome(), Some(Outcome::Stored { on_clipboard: true }));
        assert!(inj.os().0.lock().unwrap().typed.is_empty());
        assert_eq!(inj.os().clipboard(), ClipboardContent::Text(UMLAUTS.into()));
    }

    #[test]
    fn store_only_reports_honestly_when_the_clipboard_refuses() {
        let os = FakeOs::with(|s| {
            s.clipboard = Some(ClipboardContent::Text("alt".into()));
            s.fail_clipboard_write = true;
        });
        let (inj, r) = run(os, Target::StoreOnly, UMLAUTS, true);
        assert!(r.is_ok(), "der Text steht im Verlauf, die Sitzung gilt als zugestellt");
        let outcome = inj.take_outcome().unwrap();
        assert_eq!(outcome, Outcome::Stored { on_clipboard: false });
        assert!(!outcome.on_clipboard());
        assert_eq!(inj.os().clipboard(), ClipboardContent::Text("alt".into()));
    }

    #[test]
    fn typing_stops_as_soon_as_the_focus_moves_between_batches() {
        let text = "x".repeat(TYPE_BATCH * 3 + 10);
        let os = FakeOs::with(|s| {
            s.foreground = Some(7);
            s.focus_after_batches = Some((2, 8));
        });
        let (inj, r) = run(os, Target::Window(7), &text, true);
        assert!(r.is_ok());
        let outcome = inj.take_outcome().unwrap();
        assert_eq!(outcome, Outcome::Clipboard(Blocked::FocusLostMidway));
        assert!(outcome.notice().unwrap().contains("ein Teil steht schon dort"));
        let s = inj.os().0.lock().unwrap();
        assert_eq!(s.typed.len(), 2, "nach dem Wechsel geht kein weiteres Stück hinaus");
        assert_eq!(s.clipboard, Some(ClipboardContent::Text(text)));
    }

    #[test]
    fn focus_is_checked_again_right_before_ctrl_v() {
        let text = long_text();
        let os = FakeOs::with(|s| {
            s.foreground = Some(7);
            s.clipboard = Some(ClipboardContent::Text("alt".into()));
            s.focus_after_write = Some(8);
        });
        let (inj, r) = run(os, Target::Window(7), &text, true);
        assert!(r.is_ok());
        assert_eq!(inj.take_outcome(), Some(Outcome::Clipboard(Blocked::FocusChanged)));
        let s = inj.os().0.lock().unwrap();
        assert!(s.pastes.is_empty() && s.typed.is_empty(), "nichts landet im falschen Fenster");
        assert_eq!(s.clipboard, Some(ClipboardContent::Text(text)));
    }

    #[test]
    fn a_copy_between_backup_and_write_is_never_overwritten() {
        let text = long_text();
        let os = FakeOs::with(|s| {
            s.foreground = Some(7);
            s.clipboard = Some(ClipboardContent::Text("alt".into()));
            s.copy_after_read = Some("gerade kopiert".into());
        });
        let (inj, _) = run(os, Target::Window(7), &text, true);
        assert_eq!(inj.take_outcome(), Some(Outcome::Typed));
        let s = inj.os().0.lock().unwrap();
        assert_eq!(s.clipboard, Some(ClipboardContent::Text("gerade kopiert".into())));
        assert!(s.pastes.is_empty());
        assert_eq!(s.typed.concat(), text);
    }

    #[test]
    fn batches_respect_characters_and_line_breaks() {
        assert!(typing_batches("", 50).is_empty());
        assert_eq!(typing_batches("abc", 50), vec!["abc"]);
        assert_eq!(typing_batches("äöü€😀ß", 2), vec!["äö", "ü€", "😀ß"]);
        assert_eq!(typing_batches("ab\r\ncd", 3), vec!["ab\r\n", "cd"], "\\r\\n bleibt zusammen");
        assert_eq!(typing_batches("abc\ncd", 3), vec!["abc", "\ncd"]);
        let text = long_text();
        let batches = typing_batches(&text, TYPE_BATCH);
        assert_eq!(batches.concat(), text);
        assert!(batches.iter().all(|b| b.chars().count() <= TYPE_BATCH));
    }

    #[test]
    fn only_plain_text_can_be_restored() {
        const HTML: u32 = 0xC0F1;
        const MARK: u32 = 0xC123;
        assert!(plain_text_only(&[13], &[]));
        assert!(plain_text_only(&[13, 16, 1, 7], &[]), "von Windows erzeugte Textformate zählen als Text");
        assert!(plain_text_only(&[13, MARK, 1], &[MARK]), "Tells eigene Marke stört nicht");
        assert!(!plain_text_only(&[13, HTML], &[MARK]), "Text mit HTML aus Browser oder Word");
        assert!(!plain_text_only(&[13, 8], &[]), "Text und Bild (CF_DIB)");
        assert!(!plain_text_only(&[15], &[]), "Dateien (CF_HDROP)");
        assert!(!plain_text_only(&[1], &[]), "ohne Unicode-Text nichts zum Zurückspielen");
        assert!(!plain_text_only(&[], &[]));
    }

    #[test]
    fn another_apps_privacy_formats_protect_the_clipboard_but_tells_own_do_not() {
        const MARK: u32 = 0xC123;
        const EXCLUDE: u32 = 0xC200; // ExcludeClipboardContentFromMonitorProcessing
        const NO_HISTORY: u32 = 0xC201; // CanIncludeInClipboardHistory
        const NO_CLOUD: u32 = 0xC202; // CanUploadToCloudClipboard
        let privacy = [EXCLUDE, NO_HISTORY, NO_CLOUD];
        // Tells eigener transienter Text (Marke + Ausschlüsse): gilt als reiner Text
        assert!(plain_text_only_marked(&[13, MARK, EXCLUDE, NO_HISTORY, NO_CLOUD], MARK, &privacy));
        // Passwortmanager: Text + Ausschlüsse, aber ohne Tells Marke: geschützt
        assert!(!plain_text_only_marked(&[13, EXCLUDE], MARK, &privacy));
        assert!(!plain_text_only_marked(&[13, NO_HISTORY, NO_CLOUD], MARK, &privacy));
        assert!(!plain_text_only_marked(&[13, 1, EXCLUDE, NO_HISTORY, NO_CLOUD], MARK, &privacy));
        // Tells Marke plus fremdes HTML bleibt geschützt
        assert!(!plain_text_only_marked(&[13, MARK, 0xC0F1], MARK, &privacy));
        // normaler Text ohne alles
        assert!(plain_text_only_marked(&[13, 16, 1], MARK, &privacy));
        assert!(!plain_text_only_marked(&[1], MARK, &privacy));
    }

    #[test]
    fn a_protected_clipboard_is_never_pasted_over_the_text_is_typed_instead() {
        // `Other` ist, was `read_clipboard` bei fremden Datenschutzformaten meldet: lange Texte werden getippt, nichts überschrieben
        let os = FakeOs::with(|s| {
            s.foreground = Some(7);
            s.clipboard = Some(ClipboardContent::Other);
        });
        let inj = SafeInjector::new(os, true);
        inj.arm(Target::Window(7));
        let text = "y".repeat(PASTE_THRESHOLD + 30);
        inj.insert(&text).unwrap();
        assert_eq!(inj.take_outcome(), Some(Outcome::Typed));
        assert_eq!(inj.os().clipboard(), ClipboardContent::Other);
        assert_eq!(inj.os().0.lock().unwrap().pastes.len(), 0);
        assert_eq!(inj.os().0.lock().unwrap().transient_writes, 0);
    }

    #[test]
    fn office_apps_get_over_a_second_before_the_clipboard_is_restored() {
        assert!(PASTE_SETTLE >= Duration::from_millis(1200));
    }

    #[test]
    fn password_fields_are_recognized_and_mocks_default_to_false() {
        let normal = FakeOs::with(|s| s.foreground = Some(5));
        let inj = SafeInjector::new(normal, true);
        assert!(!inj.is_password_target(Target::Window(5)));
        assert!(!inj.is_password_target(Target::StoreOnly));

        let secret = FakeOs::with(|s| {
            s.foreground = Some(5);
            s.password_fields = vec![5];
        });
        let inj = SafeInjector::new(secret, true);
        assert!(inj.is_password_target(Target::Window(5)));
        assert!(!inj.is_password_target(Target::Window(6)));
        assert!(!inj.is_password_target(Target::StoreOnly));
        assert_eq!(PASSWORD_FIELD_NOTICE, "Passwortfeld — nicht gespeichert");
    }

    #[test]
    fn integrity_levels() {
        const MEDIUM: u32 = 0x2000;
        const HIGH: u32 = 0x3000;
        assert!(!uipi_blocks(MEDIUM, Some(MEDIUM)));
        assert!(!uipi_blocks(MEDIUM, Some(0x1000)));
        assert!(uipi_blocks(MEDIUM, Some(HIGH)));
        assert!(uipi_blocks(MEDIUM, None), "unlesbares Token gilt als höher");
        assert!(!uipi_blocks(HIGH, Some(HIGH)));
    }

    #[test]
    fn failed_typing_or_focus_drift_never_overwrites_rich_clipboard() {
        for (fail_type, focus_change) in [(true, false), (false, true)] {
            let os = FakeOs::with(|s| {
                s.foreground = Some(7);
                s.clipboard = Some(ClipboardContent::Other);
                s.fail_type = fail_type;
                if focus_change {
                    s.focus_after_batches = Some((1, 8));
                }
            });
            let text = "x".repeat(TYPE_BATCH * 2 + 5);
            let (inj, r) = run(os, Target::Window(7), &text, true);
            assert!(r.is_err(), "Text bleibt im Verlauf statt formatierte Zwischenablage zu zerstören");
            assert_eq!(inj.os().clipboard(), ClipboardContent::Other);
            assert_eq!(inj.os().0.lock().unwrap().sequence, 0);
        }
    }

    #[test]
    fn focus_drift_or_failed_paste_never_overwrites_newer_user_copy() {
        for fail_paste in [false, true] {
            let text = long_text();
            let os = FakeOs::with(|s| {
                s.foreground = Some(7);
                s.clipboard = Some(ClipboardContent::Text("alt".into()));
                s.copy_after_write = Some(ClipboardContent::Text("neu vom Nutzer".into()));
                if fail_paste {
                    s.fail_paste = true;
                } else {
                    s.focus_after_write = Some(8);
                }
            });
            let (inj, r) = run(os, Target::Window(7), &text, true);
            assert!(r.is_err(), "neuere Nutzer-Kopie bleibt erhalten, Text im Verlauf");
            assert_eq!(inj.os().clipboard(), ClipboardContent::Text("neu vom Nutzer".into()));
        }
    }

    #[test]
    fn copy_after_write_before_ctrl_v_is_not_pasted_and_stays_untouched() {
        let text = long_text();
        let os = FakeOs::with(|s| {
            s.foreground = Some(7);
            s.clipboard = Some(ClipboardContent::Text("alt".into()));
            s.copy_after_write = Some(ClipboardContent::Text("neu vom Nutzer".into()));
        });
        let (inj, r) = run(os, Target::Window(7), &text, true);
        assert!(r.is_err(), "fremder Inhalt wird nicht eingefügt, Text bleibt im Verlauf");
        let s = inj.os().0.lock().unwrap();
        assert!(s.pastes.is_empty(), "kein Strg+V mit neuerem Nutzer-Inhalt");
        assert!(s.typed.is_empty());
        assert_eq!(s.clipboard, Some(ClipboardContent::Text("neu vom Nutzer".into())));
    }

    #[test]
    fn fallback_write_never_overwrites_copy_that_arrived_after_read() {
        let os = FakeOs::with(|s| {
            s.foreground = Some(9);
            s.elevated = vec![9];
            s.clipboard = Some(ClipboardContent::Text("alt".into()));
            s.copy_after_read = Some("frisch kopiert".into());
        });
        let (inj, r) = run(os, Target::Window(9), UMLAUTS, true);
        assert!(r.is_err(), "Text bleibt im Verlauf, neuere Kopie bleibt stehen");
        assert_eq!(inj.os().clipboard(), ClipboardContent::Text("frisch kopiert".into()));
    }

    #[test]
    fn store_only_leaves_rich_clipboard_untouched() {
        let os = FakeOs::with(|s| {
            s.clipboard = Some(ClipboardContent::Other);
        });
        let (inj, r) = run(os, Target::StoreOnly, UMLAUTS, true);
        assert!(r.is_ok());
        assert_eq!(inj.take_outcome(), Some(Outcome::Stored { on_clipboard: false }));
        assert_eq!(inj.os().clipboard(), ClipboardContent::Other);
    }

    #[test]
    fn restore_requires_both_matching_mark_and_sequence() {
        let os = FakeOs::with(|s| {
            s.clipboard = Some(ClipboardContent::Text("alt".into()));
        });
        let token = os.write_clipboard("tell", true, Some(0)).unwrap().unwrap();
        // Simuliert eine fremde Änderung mit neuer Sequenznummer trotz gleicher Marke
        os.0.lock().unwrap().sequence += 1;
        assert!(!os.restore_clipboard(&ClipboardContent::Text("alt".into()), token).unwrap());
    }

    #[test]
    fn rejected_paste_write_followed_by_failed_typing_never_overwrites_newer_copy() {
        let text = long_text();
        let os = FakeOs::with(|s| {
            s.foreground = Some(7);
            s.clipboard = Some(ClipboardContent::Text("alt".into()));
            s.copy_after_read = Some("neu vom Nutzer".into());
            s.fail_type = true;
        });
        let (inj, r) = run(os, Target::Window(7), &text, true);
        assert!(r.is_err(), "Text bleibt im Verlauf statt die neuere Nutzer-Kopie zu überschreiben");
        assert_eq!(inj.os().clipboard(), ClipboardContent::Text("neu vom Nutzer".into()));
    }

    struct CountingSleepOs {
        inner: FakeOs,
        sleeps: Mutex<Vec<Duration>>,
        scheduled: Mutex<Vec<Duration>>,
    }

    impl InsertOs for CountingSleepOs {
        fn foreground(&self) -> Option<WindowId> { self.inner.foreground() }
        fn is_elevated(&self, w: WindowId) -> bool { self.inner.is_elevated(w) }
        fn type_text(&self, text: &str) -> Result<(), String> { self.inner.type_text(text) }
        fn read_clipboard(&self) -> (ClipboardContent, u32) { self.inner.read_clipboard() }
        fn write_clipboard(&self, text: &str, transient: bool, unchanged_since: Option<u32>) -> Result<Option<ClipboardToken>, String> {
            self.inner.write_clipboard(text, transient, unchanged_since)
        }
        fn promote_clipboard(&self, text: &str, ours: ClipboardToken) -> Result<Option<ClipboardToken>, String> {
            self.inner.promote_clipboard(text, ours)
        }
        fn restore_clipboard(&self, backup: &ClipboardContent, ours: ClipboardToken) -> Result<bool, String> {
            self.inner.restore_clipboard(backup, ours)
        }
        fn send_paste(&self) -> Result<(), String> { self.inner.send_paste() }
        fn held_modifiers(&self) -> Vec<u16> { self.inner.held_modifiers() }
        fn send_keys(&self, steps: &[KeyStep]) -> Result<(), String> { self.inner.send_keys(steps) }
        fn sleep(&self, d: Duration) {
            self.sleeps.lock().unwrap().push(d);
            self.inner.sleep(d);
        }
        fn schedule_restore(&self, backup: ClipboardContent, ours: ClipboardToken, delay: Duration) {
            self.scheduled.lock().unwrap().push(delay);
            let _ = self.restore_clipboard(&backup, ours);
        }
    }

    #[test]
    fn paste_without_restore_clipboard_skips_settle_sleep() {
        let os = CountingSleepOs {
            inner: FakeOs::with(|s| {
                s.foreground = Some(7);
                s.clipboard = Some(ClipboardContent::Text("alt".into()));
            }),
            sleeps: Mutex::default(),
            scheduled: Mutex::default(),
        };
        let inj = SafeInjector::new(os, false);
        inj.arm(Target::Window(7));
        inj.insert(&long_text()).unwrap();
        assert_eq!(inj.take_outcome(), Some(Outcome::Pasted));
        assert!(inj.os().sleeps.lock().unwrap().is_empty(), "ohne Restore keine 1,2-s-Wartezeit");
        assert!(inj.os().scheduled.lock().unwrap().is_empty());
    }

    #[test]
    fn paste_with_restore_clipboard_delegates_to_schedule_restore_without_blocking_sleep() {
        let os = CountingSleepOs {
            inner: FakeOs::with(|s| {
                s.foreground = Some(7);
                s.clipboard = Some(ClipboardContent::Text("alt".into()));
            }),
            sleeps: Mutex::default(),
            scheduled: Mutex::default(),
        };
        let inj = SafeInjector::new(os, true);
        inj.arm(Target::Window(7));
        inj.insert(&long_text()).unwrap();
        assert_eq!(inj.take_outcome(), Some(Outcome::Pasted));
        assert!(inj.os().sleeps.lock().unwrap().is_empty(), "blockierendes sleep entfällt");
        assert_eq!(*inj.os().scheduled.lock().unwrap(), vec![PASTE_SETTLE]);
        assert_eq!(inj.os().inner.clipboard(), ClipboardContent::Text("alt".into()));
    }

    struct DeferredRestoreOs {
        inner: FakeOs,
        pending: Mutex<Vec<(ClipboardContent, ClipboardToken)>>,
    }

    impl InsertOs for DeferredRestoreOs {
        fn foreground(&self) -> Option<WindowId> { self.inner.foreground() }
        fn is_elevated(&self, w: WindowId) -> bool { self.inner.is_elevated(w) }
        fn type_text(&self, text: &str) -> Result<(), String> { self.inner.type_text(text) }
        fn read_clipboard(&self) -> (ClipboardContent, u32) { self.inner.read_clipboard() }
        fn write_clipboard(&self, text: &str, transient: bool, unchanged_since: Option<u32>) -> Result<Option<ClipboardToken>, String> {
            self.inner.write_clipboard(text, transient, unchanged_since)
        }
        fn promote_clipboard(&self, text: &str, ours: ClipboardToken) -> Result<Option<ClipboardToken>, String> {
            self.inner.promote_clipboard(text, ours)
        }
        fn restore_clipboard(&self, backup: &ClipboardContent, ours: ClipboardToken) -> Result<bool, String> {
            self.inner.restore_clipboard(backup, ours)
        }
        fn send_paste(&self) -> Result<(), String> { self.inner.send_paste() }
        fn held_modifiers(&self) -> Vec<u16> { self.inner.held_modifiers() }
        fn send_keys(&self, steps: &[KeyStep]) -> Result<(), String> { self.inner.send_keys(steps) }
        fn sleep(&self, d: Duration) { self.inner.sleep(d) }
        fn schedule_restore(&self, backup: ClipboardContent, ours: ClipboardToken, _delay: Duration) {
            self.pending.lock().unwrap().push((backup, ours));
        }
    }

    #[test]
    fn second_paste_before_background_restore_still_restores_the_users_original_clipboard() {
        let os = DeferredRestoreOs {
            inner: FakeOs::with(|s| {
                s.foreground = Some(7);
                s.clipboard = Some(ClipboardContent::Text("ursprünglich".into()));
            }),
            pending: Mutex::default(),
        };
        let inj = SafeInjector::new(os, true);
        let (first, second) = (long_text(), format!("Zweiter Text: {}", long_text()));
        inj.arm(Target::Window(7));
        inj.insert(&first).unwrap();
        inj.arm(Target::Window(7));
        inj.insert(&second).unwrap();
        assert_eq!(inj.os().inner.0.lock().unwrap().pastes, vec![first, second]);
        // Beide Hintergrund-Restores kommen erst jetzt dran: der erste ist überholt, der zweite muss den Ursprung zurückspielen.
        let pending = std::mem::take(&mut *inj.os().pending.lock().unwrap());
        assert_eq!(pending.len(), 2);
        for (backup, ours) in pending {
            let _ = inj.os().inner.restore_clipboard(&backup, ours);
        }
        assert_eq!(inj.os().inner.clipboard(), ClipboardContent::Text("ursprünglich".into()));
    }

    #[test]
    fn password_focus_switch_never_types_or_touches_the_clipboard() {
        let text = format!("{UMLAUTS} ").repeat(5);
        for restore in [false, true] {
            let os = FakeOs::with(|s| {
                s.foreground = Some(7);
                s.password_fields = vec![7];
                s.clipboard = Some(ClipboardContent::Text("meins".into()));
            });
            let inj = SafeInjector::new(os, restore);
            inj.arm(Target::Window(7));
            assert!(inj.insert(&text).is_ok());
            assert_eq!(inj.take_outcome(), Some(Outcome::PasswordField));
            let s = inj.os().0.lock().unwrap();
            assert!(s.typed.is_empty() && s.pastes.is_empty());
            assert_eq!(s.clipboard, Some(ClipboardContent::Text("meins".into())));
            assert_eq!(s.sequence, 0, "Zwischenablage bleibt unberührt");
            drop(s);
            assert!(inj.take_outcome().is_none());
            assert!(Outcome::PasswordField.notice().unwrap().contains("lokal gesichert"));
        }
    }

    #[test]
    fn user_copy_during_recognition_is_never_overwritten_and_direct_copy_is_offered() {
        let os = FakeOs::with(|s| {
            s.foreground = Some(5);
            s.clipboard = Some(ClipboardContent::Text("alt".into()));
        });
        let inj = SafeInjector::new(os, true);
        inj.remember_clipboard_sequence(0);
        inj.arm(Target::Window(7));
        // Während der Erkennung: Fokus wechselt und der Nutzer kopiert selbst.
        {
            let mut s = inj.os().0.lock().unwrap();
            s.foreground = Some(8);
            s.clipboard = Some(ClipboardContent::Text("vom Nutzer".into()));
            s.sequence = 1;
        }
        let err = inj.insert("Kurzer Diktattext").unwrap_err();
        assert!(err.to_string().contains("bleibt unverändert"), "{err}");
        assert_eq!(inj.os().clipboard(), ClipboardContent::Text("vom Nutzer".into()));
        assert_eq!(inj.os().0.lock().unwrap().sequence, 1, "kein keep_on_clipboard Überschreiben");
        assert!(NOTICE_HISTORY_ONLY.contains("Kopieren"));

        // Späteres direktes „Kopieren“ schreibt den Text, ohne fremden Inhalt zu verlieren.
        assert!(inj.copy_text("Kurzer Diktattext"));
        assert_eq!(inj.os().clipboard(), ClipboardContent::Text("Kurzer Diktattext".into()));
    }

    #[test]
    fn failed_later_typing_batch_is_reported_as_partly_inserted() {
        let text = "a".repeat(TYPE_BATCH * 2 + 7);
        let os = FakeOs::with(|s| {
            s.foreground = Some(7);
            s.fail_type_after = Some(1);
        });
        let (inj, r) = run(os, Target::Window(7), &text, true);
        assert!(r.is_ok());
        assert_eq!(inj.take_outcome(), Some(Outcome::Clipboard(Blocked::FocusLostMidway)));
        let notice = Outcome::Clipboard(Blocked::FocusLostMidway).notice().unwrap();
        assert!(notice.starts_with("Teilweise eingefügt") && notice.contains("ein Teil steht schon dort"), "{notice}");
        let s = inj.os().0.lock().unwrap();
        assert_eq!(s.typed.len(), 1);
        assert_eq!(s.clipboard, Some(ClipboardContent::Text(text)));
    }
}
