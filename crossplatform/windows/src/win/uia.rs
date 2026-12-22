//! UI Automation in eigenen MTA-Threads. Jeder Aufruf wartet mit Zeitlimit auf die Antwort: hängt eine App (UIA ruft
//! sie über Prozessgrenzen), sieht der Aufrufer nur `None` und entscheidet fail-closed; Hotkey- und Fenster-Thread warten
//! nie auf UIA.
//!
//! Zwei getrennte Arbeiter: `tell-uia-focus` beantwortet nur die sicherheitskritische Fokus-Abfrage (Passwortfeld?) und
//! wird nie von langsamen Bildschirm-Lesungen ausgehungert; `tell-uia-read` liest Bildschirm-Begriffe und Feldtext. Beide
//! Warteschlangen sind begrenzt (`sync_channel`): ist eine voll, wird die neue Anfrage verworfen (Aufrufer sieht `None`),
//! und eine Lese-Anfrage, deren Aufrufer längst aufgegeben hat, wird übersprungen statt bearbeitet. Ein Panic in einer
//! Anfrage beendet nur diese Anfrage; stirbt ein Arbeiter trotzdem, startet die nächste Anfrage ihn neu.

use crate::session::UiaField;
use std::sync::mpsc::{channel, sync_channel, Receiver, Sender, SyncSender, TrySendError};
use std::sync::Mutex;
use std::time::{Duration, Instant};
use windows::Win32::Foundation::HWND;
use windows::Win32::System::Com::{CoCreateInstance, CoInitializeEx, CLSCTX_INPROC_SERVER, COINIT_MULTITHREADED};
use windows::Win32::UI::Accessibility::{
    CUIAutomation, IUIAutomation, IUIAutomationElement, IUIAutomationTextPattern, IUIAutomationValuePattern, UIA_DocumentControlTypeId,
    UIA_EditControlTypeId, UIA_TextPatternId, UIA_ValuePatternId,
};

/// Höchstens so viele Elemente je Bildschirm-Lesung, und höchstens so lange
const SCREEN_ELEMENTS: usize = 600;
const SCREEN_BUDGET: Duration = Duration::from_millis(250);
/// Feldtext für das Auto-Lernen: genug für jede Nachricht, nie ganze Dokumente
const FIELD_TEXT_LIMIT: i32 = 20_000;
/// Plätze in den Warteschlangen: Fokus-Abfragen kommen höchstens je Tastendruck, Lese-Anfragen nie gestaut
const FOCUS_QUEUE: usize = 4;
const READ_QUEUE: usize = 2;

/// Fokus-Abfrage beim Diktatstart
pub const FOCUS_TIMEOUT: Duration = Duration::from_millis(700);

enum Req {
    Focus(Sender<Option<UiaField>>),
    ScreenTexts { hwnd: isize, deadline: Instant, reply: Sender<Vec<String>> },
    /// Feldtext nur, wenn das fokussierte Element ein Eingabefeld, kein Passwortfeld und (mit `pid`) im erwarteten Prozess ist
    FieldText { pid: Option<u32>, deadline: Instant, reply: Sender<Option<String>> },
}

impl Req {
    /// Hat der Aufrufer schon aufgegeben? Dann lohnt keine Antwort mehr.
    fn stale(&self) -> bool {
        match self {
            Req::Focus(_) => false,
            Req::ScreenTexts { deadline, .. } | Req::FieldText { deadline, .. } => Instant::now() > *deadline,
        }
    }
}

struct Worker {
    name: &'static str,
    capacity: usize,
    tx: Mutex<Option<SyncSender<Req>>>,
}

static FOCUS: Worker = Worker { name: "tell-uia-focus", capacity: FOCUS_QUEUE, tx: Mutex::new(None) };
static READ: Worker = Worker { name: "tell-uia-read", capacity: READ_QUEUE, tx: Mutex::new(None) };

impl Worker {
    fn spawn(&self) -> Option<SyncSender<Req>> {
        let (tx, rx) = sync_channel::<Req>(self.capacity);
        std::thread::Builder::new().name(self.name.into()).spawn(move || serve(rx)).ok()?;
        Some(tx)
    }

    /// Anfrage einreihen, ohne zu blockieren. `false`: verworfen (Warteschlange voll oder Arbeiter nicht startbar); der
    /// Antwortkanal fällt dann sofort, der Aufrufer sieht `None`.
    fn submit(&self, req: Req) -> bool {
        let mut tx = self.tx.lock().unwrap_or_else(|e| e.into_inner());
        let mut req = req;
        for _ in 0..2 {
            if tx.is_none() {
                *tx = self.spawn();
            }
            let Some(sender) = tx.as_ref() else { return false };
            match sender.try_send(req) {
                Ok(()) => return true,
                Err(TrySendError::Full(_)) => return false,
                // Arbeiter ist weg: einmal neu starten
                Err(TrySendError::Disconnected(r)) => {
                    *tx = None;
                    req = r;
                }
            }
        }
        false
    }
}

/// Worker vorab starten (COM und `CUIAutomation` kosten beim ersten Mal ~50 ms)
pub fn warm_up() {
    let (tx, _rx) = channel();
    FOCUS.submit(Req::Focus(tx));
    let (tx, _rx) = channel();
    READ.submit(Req::FieldText { pid: Some(0), deadline: Instant::now() + Duration::from_secs(1), reply: tx });
}

fn automation() -> Option<IUIAutomation> {
    // SAFETY: eigener Thread, lebt bis Prozessende; MTA, damit Aufrufe keine Nachrichtenschleife brauchen.
    let com = unsafe { CoInitializeEx(None, COINIT_MULTITHREADED) }.is_ok();
    // SAFETY: COM ist initialisiert; das Objekt bleibt in diesem Thread.
    com.then(|| unsafe { CoCreateInstance(&CUIAutomation, None, CLSCTX_INPROC_SERVER) }.ok()).flatten()
}

fn serve(rx: Receiver<Req>) {
    let automation = automation();
    for req in rx {
        if req.stale() {
            continue; // Antwortkanal fällt mit der Anfrage
        }
        // Ein Panic (etwa in einem COM-Wrapper) beendet nur diese Anfrage, nie den Arbeiter
        let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| handle(automation.as_ref(), req)));
    }
}

fn handle(automation: Option<&IUIAutomation>, req: Req) {
    match req {
        Req::Focus(reply) => {
            let _ = reply.send(automation.and_then(focus));
        }
        Req::ScreenTexts { hwnd, reply, .. } => {
            let _ = reply.send(automation.map(|a| screen_texts(a, hwnd)).unwrap_or_default());
        }
        Req::FieldText { pid, reply, .. } => {
            let _ = reply.send(automation.and_then(|a| field_text(a, pid)));
        }
    }
}

fn is_edit(el: &IUIAutomationElement) -> bool {
    // SAFETY: COM-Aufruf auf gültigem Element.
    unsafe { el.CurrentControlType() }.is_ok_and(|t| t == UIA_EditControlTypeId || t == UIA_DocumentControlTypeId)
}

fn is_password(el: &IUIAutomationElement) -> Option<bool> {
    // SAFETY: COM-Aufruf auf gültigem Element.
    unsafe { el.CurrentIsPassword() }.ok().map(|b| b.as_bool())
}

fn focus(a: &IUIAutomation) -> Option<UiaField> {
    // SAFETY: alle Aufrufe auf gültigen COM-Objekten dieses Threads; Fehler werden zu `None`.
    unsafe {
        let el = a.GetFocusedElement().ok()?;
        Some(UiaField {
            // Unbeantwortbar zählt als Passwortfeld (fail-closed)
            is_password: is_password(&el).unwrap_or(true),
            is_edit: is_edit(&el),
            name: el.CurrentName().map(|s| s.to_string()).unwrap_or_default(),
            automation_id: el.CurrentAutomationId().map(|s| s.to_string()).unwrap_or_default(),
            class_name: el.CurrentClassName().map(|s| s.to_string()).unwrap_or_default(),
        })
    }
}

/// Sichtbare Namen im Fenster (Breitensuche über die Control-Ansicht). Nie Werte von Eingabefeldern, nie Passwortfelder.
fn screen_texts(a: &IUIAutomation, hwnd: isize) -> Vec<String> {
    let started = Instant::now();
    let mut out = Vec::new();
    // SAFETY: COM-Aufrufe auf gültigen Objekten; das Fenster-Handle wird nur an UIA weitergereicht.
    unsafe {
        let Ok(root) = a.ElementFromHandle(HWND(hwnd as *mut _)) else { return out };
        let Ok(walker) = a.ControlViewWalker() else { return out };
        let mut queue = std::collections::VecDeque::from([root]);
        let mut seen = 0usize;
        while let Some(el) = queue.pop_front() {
            if seen >= SCREEN_ELEMENTS || started.elapsed() > SCREEN_BUDGET {
                break;
            }
            seen += 1;
            if is_password(&el) != Some(false) {
                continue;
            }
            if el.CurrentIsOffscreen().is_ok_and(|b| b.as_bool()) {
                continue;
            }
            if !is_edit(&el) {
                if let Ok(name) = el.CurrentName() {
                    let name = name.to_string();
                    if !name.trim().is_empty() && name.len() < 400 {
                        out.push(name);
                    }
                }
            }
            // Auch beim Einsammeln der Geschwister gelten Element- und Zeitgrenze (breite Listen mit Tausenden Zeilen)
            let mut child = walker.GetFirstChildElement(&el).ok();
            while let Some(c) = child {
                if seen + queue.len() >= SCREEN_ELEMENTS || started.elapsed() > SCREEN_BUDGET {
                    break;
                }
                child = walker.GetNextSiblingElement(&c).ok();
                queue.push_back(c);
            }
        }
    }
    out
}

/// Text des fokussierten Eingabefelds (Value-, sonst Text-Pattern), in einem Zug mit allen Prüfungen am selben Element:
/// `None` bei Passwortfeldern, Nicht-Eingabefeldern und (mit `pid`) Feldern eines anderen Prozesses.
fn field_text(a: &IUIAutomation, pid: Option<u32>) -> Option<String> {
    // SAFETY: COM-Aufrufe auf gültigen Objekten dieses Threads.
    unsafe {
        let el = a.GetFocusedElement().ok()?;
        if is_password(&el) != Some(false) || !is_edit(&el) {
            return None;
        }
        if let Some(pid) = pid {
            if el.CurrentProcessId().ok().and_then(|p| u32::try_from(p).ok()) != Some(pid) {
                return None;
            }
        }
        if let Ok(v) = el.GetCurrentPatternAs::<IUIAutomationValuePattern>(UIA_ValuePatternId) {
            if let Ok(text) = v.CurrentValue() {
                let text = text.to_string();
                if text.len() <= FIELD_TEXT_LIMIT as usize * 4 {
                    return Some(text);
                }
                return None;
            }
        }
        let t = el.GetCurrentPatternAs::<IUIAutomationTextPattern>(UIA_TextPatternId).ok()?;
        Some(t.DocumentRange().ok()?.GetText(FIELD_TEXT_LIMIT).ok()?.to_string())
    }
}

/// Fokus-Abfrage ohne Warten: die Antwort kommt über den Empfänger (Hotkey-Thread prüft sie in seiner Schleife)
pub fn focus_async() -> Receiver<Option<UiaField>> {
    let (tx, rx) = channel();
    FOCUS.submit(Req::Focus(tx));
    rx
}

/// Fokussiertes Feld mit Zeitlimit (`None` = Abfrage gescheitert, verworfen oder zu langsam)
pub fn focused(timeout: Duration) -> Option<UiaField> {
    focus_async().recv_timeout(timeout).ok().flatten()
}

/// Namen sichtbarer Elemente im Fenster `hwnd`, ohne Warten (beim Diktatstart angestoßen, bei der Zustellung abgeholt).
/// Nach `SCREEN_STALE` lohnt die Lesung nicht mehr; der Arbeiter überspringt sie dann.
pub fn screen_texts_async(hwnd: isize) -> Receiver<Vec<String>> {
    const SCREEN_STALE: Duration = Duration::from_secs(30);
    let (tx, rx) = channel();
    READ.submit(Req::ScreenTexts { hwnd, deadline: Instant::now() + SCREEN_STALE, reply: tx });
    rx
}

/// Inhalt des fokussierten Eingabefelds im Prozess `pid` (nie Passwortfelder, nie andere Apps)
pub fn focused_text_in(pid: Option<u32>, timeout: Duration) -> Option<String> {
    let (tx, rx) = channel();
    READ.submit(Req::FieldText { pid, deadline: Instant::now() + timeout, reply: tx });
    rx.recv_timeout(timeout).ok().flatten()
}
