//! Modellbasierter Test für Rettungskarte, „Letztes Diktat einfügen“, Auto-Lernen, Inkognito und Passwortschutz.
//!
//! Echt sind: `App::route` (Verlaufs-, Rettungs-, Konfigurations- und Korrektur-Routen), `RescueStore`, `Session` mit
//! Aufnahme auf Platte, `deliver_with` mit `SafeInjector` über das Fake-Betriebssystem, `DictationContext::for_app`,
//! `secure_lock`, `LearnWatch` und `learn_from_correction` gegen das echte Glossar. Erfunden sind nur Mikrofon, Erkennung
//! (`MockAsr`) und das Einfügen ins Zielfenster (Plattform mit Schalter „klappt / klappt nicht“).
//!
//! Invarianten nach jedem Schritt:
//!   I1  Inkognito: Von einem Inkognito-Diktat liegt keine Datei im Verlauf, `/api/history` kennt es nicht, es kommt nie auf
//!       die Rettungskarte (weder `Report::rescue` noch `offer_rescue`), löst keinen Webhook aus, bringt kein „Wörtlich“ mit,
//!       und „Letztes Diktat einfügen“ liefert nie seinen Text.
//!   I2  Kein Lernen, solange Inkognito an ist oder das Feld ein Passwortfeld ist (Glossar bleibt Byte für Byte gleich).
//!   I3  Passwortschutz fail-closed: Jede Feldprobe mit Passwort, Geheimnis-Namen, sicherem Desktop, ausgeschlossener App
//!       oder unlesbarem Feld sperrt das Diktat; vor der Sperre entsteht keine Aufnahme.
//!   I4  Rettungskarte = Modell: nach erfolgreichem Einfügen, × oder Löschen des Verlaufseintrags ist sie weg; nach
//!       gescheitertem Einfügen oder Kopieren bleibt sie stehen. × und „Einfügen“ für eine andere Karte ändern nichts (409).
//!   I5  Keine hängende Warteschlange: Nach jedem Einfügen über die Route ist nichts mehr „in Arbeit“; ein abgebrochenes
//!       Einfügen gibt die Karte nach `INSERT_TIMEOUT_MS` wieder frei; „Einfügen läuft schon“ (409) nur, solange wirklich
//!       eingefügt wird; ein altes Ticket ändert nichts.
//!   I6  Volltext-Korrektur ändert den Zeitstempel des Eintrags nicht.
//!   I7  Webhook `dictation.created` genau einmal je normalem Diktat, nie inkognito und nie, wenn das Ziel sich erst beim
//!       Einfügen als Passwortfeld zeigt (`LatePassword`).
//!   I8  Einfügen-Ziel: „Einfügen“ im Verlauf geht ins ursprüngliche Fenster der Karte, das globale Strg+Alt+V und das Tray immer ins
//!       gerade aktive (kein erzwungenes altes Ziel).
//!   I9  Diktierprofil und „Wörtlich“: Das Profil der Ziel-App greift genau dann, wenn es existiert; „Wörtlich“ gibt es genau
//!       bei Snippet-Treffern, es stellt den gesprochenen Text wieder her und ist danach (auch nach Neuladen) verbraucht.
//!   I10 „Rückgängig“ mit Kennung nimmt genau den Lern-Vorgang zurück, zu dem sie gehört. Ist inzwischen etwas Neueres gelernt
//!       oder der Vorgang schon zurückgenommen, bleibt das Glossar Byte für Byte gleich.
//!
//! 100 Seeds × 80 Schritte, deterministisch.
//!
//! RED→GREEN-Mutationsbeweise (je eine Mutation in der echten Quelle, MBT rot mit Seed, danach unverändert grün):
//!   src/rescue.rs   `finish_insert` lässt die Karte nach erfolgreichem Einfügen stehen          → I4
//!   src/rescue.rs   `tick` gibt ein abgebrochenes Einfügen nie frei                            → I5
//!   src/rescue.rs   `finish_insert` prüft das Ticket nicht                                     → I5
//!   src/session.rs  `learn_from_correction` ohne Inkognito-Sperre                              → I2
//!   src/session.rs  `deliver_with` vergisst Inkognito-Diktate nicht                            → I1
//!   src/session.rs  `secure_lock`: unlesbares Feld gilt als frei                               → I3
//!   src/session.rs  `secure_lock`: Geheimnis-Feldnamen ohne Sperre                             → I3
//!   src/server.rs   Löschen des Verlaufseintrags lässt die Karte stehen                        → I4
//!   src/session.rs  `deliver_with` lässt die Rettungs-Ursache bei Inkognito stehen und
//!                   `offer_rescue` prüft Inkognito nicht                                       → I1
//!   src/session.rs  `webhook_allowed` ignoriert das spät erkannte Passwortfeld                  → I7
//!   src/server.rs   `insert_last` nimmt auch beim globalen Hotkey das alte Zielfenster          → I8
//!   src/server.rs   `/literal` lässt `literal` in den Metadaten stehen                          → I9
//!   src/session.rs  `undo_last_learned_if` ignoriert die Kennung                                → I10
//! Zusätzlich `ui_fixture` (ignoriert): echter Loopback-Server für `tests/ui_dictation_parity_e2e.mjs`.

#[path = "support/fixture_end.rs"]
mod fixture_end;

use serde_json::{json, Value};
use std::collections::BTreeSet;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::mpsc::Sender;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tell_core::asr::MockAsr;
use tell_core::recorder::{RecordingStore, SafeRecorder};
use tell_win::insert::fake::FakeOs;
use tell_win::insert::{SafeInjector, Target};
use tell_win::rescue::{now_ms, Begin, Rescue, RescueStore, Ticket, INSERT_TIMEOUT_MS};
use tell_win::server::{insert_last, App, Extensions, InsertVia, Platform, RpcError, Server};
use tell_win::session::{
    deliver_with, learn_from_correction, observe_dictation_created, offer_rescue, secure_lock, DictationContext, FieldProbe, LearnWatch,
    MicCapture, Released, Session, UiaField, UiaProbe, WatchStep, LEARN_PAUSE_MS, LEARN_WINDOW_MS, SAMPLE_RATE,
};

const SEEDS: u64 = 100;
const STEPS: usize = 80;

struct Rng(u64);

impl Rng {
    fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    }
    fn below(&mut self, n: u64) -> u64 {
        self.next() % n
    }
    fn chance(&mut self, percent: u64) -> bool {
        self.below(100) < percent
    }
    fn pick<'a, T>(&mut self, items: &'a [T]) -> &'a T {
        &items[self.below(items.len() as u64) as usize]
    }
}

/// Mikrofon, das sofort eine halbe Sekunde Ton schreibt
struct TestMic(Option<SafeRecorder>);

impl MicCapture for TestMic {
    fn start(&mut self, mut recorder: SafeRecorder, _tap: Option<Sender<Vec<i16>>>) -> Result<u64, (Option<SafeRecorder>, String)> {
        let block: Vec<i16> = (0..SAMPLE_RATE as usize / 2).map(|i| ((i as f32 * 0.2).sin() * 8000.0) as i16).collect();
        recorder.write_block(&block).unwrap();
        self.0 = Some(recorder);
        Ok(0)
    }
    fn stop(&mut self) -> Option<(SafeRecorder, Option<String>)> {
        self.0.take().map(|r| (r, None))
    }
}

/// Zielfenster für „Letztes Diktat einfügen“: klappt oder scheitert je nach Schalter
#[derive(Default)]
struct Target2 {
    fail: AtomicBool,
    inserted: Mutex<Vec<(String, Option<isize>)>>,
    clipboard: Mutex<String>,
    /// Hochgeladene Dateien (Name, Bytes); die Kopie wird wie vom Transkriptions-Job sofort weggeräumt
    imports: Mutex<Vec<(String, u64)>>,
    /// Aufträge „umwandeln“ aus dem Verlauf
    recovers: AtomicUsize,
}

impl Platform for Target2 {
    fn status(&self) -> Value {
        json!({"engineReady": true, "modelLoaded": true, "recording": false, "busy": false})
    }
    fn copy(&self, text: &str) -> Result<(), RpcError> {
        *self.clipboard.lock().unwrap() = text.into();
        Ok(())
    }
    fn insert_text(&self, text: &str, target: Option<isize>) -> Result<(), RpcError> {
        if self.fail.load(Ordering::SeqCst) {
            return Err(RpcError(409, "Zielfeld nicht erreichbar.".into()));
        }
        self.inserted.lock().unwrap().push((text.into(), target));
        Ok(())
    }
    fn recover(&self) -> Result<(), RpcError> {
        self.recovers.fetch_add(1, Ordering::SeqCst);
        Ok(())
    }
    fn transcribe_file(&self, path: &Path, name: &str) -> Result<Value, RpcError> {
        let size = std::fs::metadata(path).map(|m| m.len()).unwrap_or(0);
        let _ = std::fs::remove_file(path);
        self.imports.lock().unwrap().push((name.into(), size));
        Ok(json!({"ok": true, "queued": true}))
    }
}

/// Was die Erkennung „hört“, und wie der Nutzer es korrigiert
const PHRASES: [(&str, &str, &str); 5] = [
    ("das läuft auf super base", "super base", "Supabase"),
    ("wir deployen auf kuber netis", "kuber netis", "Kubernetes"),
    ("schick das an den team kanal", "team kanal", "Team-Kanal"),
    ("heute ist das wetter schön", "wetter", "Wetter"),
    // enthält den Snippet-Auslöser `SNIPPET_TRIGGER`: hier entsteht „Wörtlich“
    ("mein gruss an das team", "team", "Team"),
];
const SNIPPET_TRIGGER: &str = "mein gruss";

/// Feldnamen mit unabhängigem Etikett „geheim“ (Orakel, nicht aus `looks_like_secret` abgeleitet)
const FIELD_NAMES: [(&str, bool); 13] = [
    ("Suche", false),
    ("Nachricht", false),
    ("Kennwort", true),
    ("Passwort bestätigen", true),
    ("PIN", true),
    ("Spinne", false),
    ("Einmal-Code (OTP)", true),
    ("Betreff", false),
    ("OTP", true),
    ("2FA-Code", true),
    ("TAN", true),
    ("Tankstelle", false),
    ("Notizen", false),
];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Window {
    Normal,
    FocusChanged,
    Elevated,
    NoTarget,
    ClipboardBroken,
    LatePassword,
}

#[derive(Debug, Clone)]
struct Dictation {
    id: String,
    raw: String,
    text: String,
    /// gesprochener Text vor der Snippet-Ersetzung (Modell für „Wörtlich“)
    literal: Option<String>,
}

#[derive(Debug, Clone)]
struct ModelRescue {
    id: String,
    text: String,
    target: Option<isize>,
}

#[derive(Debug, Default)]
struct Coverage {
    locked: usize,
    rescued: usize,
    inserted_rescue: usize,
    inserted_latest: usize,
    learned: usize,
    released_hang: usize,
    stale_refused: usize,
    incognito: usize,
    corrected: usize,
    late_password: usize,
    incognito_rescue_refused: usize,
    hotkey_inserts: usize,
    profiled: usize,
    literal_restored: usize,
    non_edit_secret_names: usize,
    undone_by_id: usize,
    stale_undo: usize,
}

struct World {
    _dir: tempfile::TempDir,
    home: PathBuf,
    app: App,
    platform: Arc<Target2>,
    rescue: Arc<RescueStore>,
    store: RecordingStore,
    incognito: bool,
    history: Vec<Dictation>,
    incognito_ids: Vec<String>,
    card: Option<ModelRescue>,
    /// Diktierprofil für `notepad.exe`: (ID, Name)
    profile: Option<(String, String)>,
    /// Ein eingefügter, nie beendeter Vorgang (abgestürztes Einfügen): Ticket und Start
    hung: Option<(Ticket, Instant)>,
    stale: Vec<Ticket>,
    /// Kennungen aller Lern-Vorgänge und die eine, die noch rücknehmbar ist
    undo_ids: Vec<String>,
    undoable: Option<String>,
}

fn glossary_bytes(home: &Path) -> Option<Vec<u8>> {
    std::fs::read(home.join("data").join("glossary.json")).ok()
}

fn err_code(r: &Result<Value, RpcError>) -> Option<u16> {
    r.as_ref().err().map(|e| e.0)
}

impl World {
    fn new() -> Self {
        let dir = tempfile::tempdir().unwrap();
        let home = dir.path().to_path_buf();
        let platform = Arc::new(Target2::default());
        let rescue = Arc::new(RescueStore::new());
        let app = App::new(&home, platform.clone(), Extensions::default()).with_rescue(rescue.clone());
        app.route("POST", "/api/config", &json!({"autoLearn": true, "incognito": false, "onboardingDone": true})).unwrap();
        app.route("POST", "/api/snippets", &json!({"trigger": SNIPPET_TRIGGER, "text": "Viele Grüße aus Berlin"})).unwrap();
        let store = RecordingStore::new(home.join("data").join("recordings"));
        Self {
            _dir: dir,
            home,
            app,
            platform,
            rescue,
            store,
            incognito: false,
            history: Vec::new(),
            incognito_ids: Vec::new(),
            card: None,
            profile: None,
            hung: None,
            stale: Vec::new(),
            undo_ids: Vec::new(),
            undoable: None,
        }
    }

    fn remember_undo(&mut self, id: Option<&str>) {
        if let Some(id) = id {
            self.undo_ids.push(id.into());
            self.undoable = Some(id.into());
        }
    }

    fn hang_window_open(&self) -> bool {
        self.hung.is_some_and(|(_, since)| since.elapsed() + Duration::from_secs(1) < Duration::from_millis(INSERT_TIMEOUT_MS))
    }

    fn step(&mut self, rng: &mut Rng, cov: &mut Coverage) -> Result<String, String> {
        match rng.below(100) {
            0..=29 => self.dictate(rng, cov),
            30..=41 => self.insert_last(rng, cov),
            42..=46 => self.dismiss(),
            47..=50 => self.copy(),
            51..=54 => self.delete_entry(rng),
            55..=60 => self.hang(),
            61..=65 => self.time_passes(cov),
            66..=69 => self.late_finish(rng),
            70..=73 => self.stale_finish(rng, cov),
            74..=79 => self.toggle_incognito(),
            80..=86 => self.correct(rng, cov),
            87..=92 => self.watch(rng, cov),
            93..=94 => self.toggle_profile(),
            95..=97 => self.restore_literal(rng, cov),
            _ => self.undo(rng, cov),
        }
    }

    /// Taste gedrückt: Feldprobe, bei Freigabe Aufnahme, Zustellung, Rettungskarte (wie `win/mod.rs`, Job::Deliver)
    fn dictate(&mut self, rng: &mut Rng, cov: &mut Coverage) -> Result<String, String> {
        let secure_desktop = *rng.pick(&[Some(false), Some(false), Some(false), Some(false), Some(true), None]);
        let excluded = rng.chance(8);
        let win32_password = rng.chance(8);
        let (name, secret_name) = *rng.pick(&FIELD_NAMES);
        let uia_password = rng.chance(10);
        // Kein Eingabefeld (Schaltfläche, Liste): Geheimnis-Namen sperren dort nicht, `IsPassword` schon
        let is_edit = !rng.chance(15);
        let uia = match rng.below(10) {
            0 => UiaProbe::Failed,
            _ => UiaProbe::Field(UiaField { is_password: uia_password, is_edit, name: name.into(), automation_id: String::new(), class_name: "Edit".into() }),
        };
        let readable = !matches!(uia, UiaProbe::Failed);
        let safe = secure_desktop == Some(false) && !excluded && !win32_password && readable && !uia_password && !(secret_name && is_edit);
        if secret_name && !is_edit && safe {
            cov.non_edit_secret_names += 1;
        }
        let probe = FieldProbe { secure_desktop, excluded, win32_password, uia };
        let before: BTreeSet<String> = self.files();
        let lock = secure_lock(&probe);
        if lock.is_some() != !safe {
            return Err(format!("I3 Feldprobe {probe:?}: Sperre {lock:?}, erwartet gesperrt = {}", !safe));
        }
        if lock.is_some() {
            cov.locked += 1;
            if self.files() != before {
                return Err("I3 gesperrtes Diktat hat Dateien angelegt".into());
            }
            return Ok(format!("gesperrt ({name})"));
        }

        let (raw, _, _) = *rng.pick(&PHRASES);
        let window = *rng.pick(&[Window::Normal, Window::Normal, Window::FocusChanged, Window::Elevated, Window::NoTarget, Window::ClipboardBroken, Window::LatePassword]);
        let mut session = Session::new(RecordingStore::new(self.store.dir()), TestMic(None));
        session.press().map_err(|e| format!("Aufnahme startet nicht: {e}"))?;
        let Released::Ready(rec) = session.release() else { return Err("Aufnahme nicht fertig".into()) };
        let (os, target) = match window {
            Window::Normal => (FakeOs::with(|s| s.foreground = Some(5)), Target::Window(5)),
            Window::FocusChanged => (FakeOs::with(|s| s.foreground = Some(2)), Target::Window(1)),
            Window::Elevated => (
                FakeOs::with(|s| {
                    s.foreground = Some(9);
                    s.elevated = vec![9];
                }),
                Target::Window(9),
            ),
            Window::NoTarget => (FakeOs::with(|s| s.foreground = None), Target::Window(1)),
            Window::ClipboardBroken => (
                FakeOs::with(|s| {
                    s.foreground = None;
                    s.fail_clipboard_write = true;
                }),
                Target::Window(1),
            ),
            Window::LatePassword => (
                FakeOs::with(|s| {
                    s.foreground = Some(5);
                    s.password_fields = vec![5];
                }),
                Target::Window(5),
            ),
        };
        let injector = SafeInjector::new(os, true);
        let ctx = DictationContext::for_app(&self.home, Some("notepad.exe"), vec!["Supabase".into()]);
        if ctx.incognito != self.incognito {
            return Err(format!("Kontext liest Inkognito = {}, eingestellt ist {}", ctx.incognito, self.incognito));
        }
        let expected_profile = self.profile.as_ref().map(|(_, n)| n.clone());
        if ctx.profile != expected_profile || DictationContext::for_app(&self.home, Some("slack.exe"), Vec::new()).profile.is_some() {
            return Err(format!("I9 Profil {:?}, erwartet {expected_profile:?} (nur für notepad.exe)", ctx.profile));
        }
        cov.profiled += usize::from(ctx.profile.is_some());
        let (report, hooks) =
            observe_dictation_created(|| deliver_with(&self.store, &self.home, &rec, &MockAsr::text(raw), &injector, target, &ctx));
        let Some(text) = report.text.clone() else { return Err(format!("kein Text: {report:?}")) };
        // I7: genau ein Webhook je normalem Diktat, keiner inkognito oder beim spät erkannten Passwortfeld
        let hook_expected = !self.incognito && window != Window::LatePassword;
        if hooks != if hook_expected { vec![rec.id.clone()] } else { Vec::new() } {
            return Err(format!("I7 Webhook {hooks:?} bei {window:?}, inkognito = {}", self.incognito));
        }
        cov.late_password += usize::from(window == Window::LatePassword);
        if self.incognito && (report.rescue.is_some() || report.literal.is_some()) {
            return Err(format!("I1 Inkognito-Diktat bringt Rettungskarte oder „Wörtlich“ mit: {report:?}"));
        }
        // I9: „Wörtlich“ genau bei Snippet-Treffern (außer inkognito)
        if !self.incognito && report.literal.is_some() != raw.contains(SNIPPET_TRIGGER) {
            return Err(format!("I9 „Wörtlich“ = {:?} für {raw:?}", report.literal));
        }
        {
            let os = injector.os().0.lock().unwrap();
            match window {
                Window::Normal if report.rescue.is_some() || os.typed.concat() != text => return Err(format!("normales Feld: {report:?}")),
                Window::LatePassword if report.rescue.is_some() || !os.typed.is_empty() || !os.pastes.is_empty() || os.sequence != 0 => {
                    return Err(format!("Passwortfeld bekam Text oder Karte: {report:?}"))
                }
                Window::FocusChanged | Window::Elevated | Window::NoTarget | Window::ClipboardBroken if report.rescue.is_none() && !self.incognito => {
                    return Err(format!("{window:?}: keine Rettungskarte: {report:?}"))
                }
                _ => {}
            }
        }
        // Wie `win/mod.rs` (Job::Deliver): Karte über die echte `offer_rescue`, Metadaten nur ohne Inkognito/Passwortfeld
        let wants_card = report.rescue.is_some() && !text.trim().is_empty();
        // Was ohne Inkognito auf der Karte gelandet wäre
        if self.incognito && matches!(window, Window::FocusChanged | Window::Elevated | Window::NoTarget | Window::ClipboardBroken) {
            cov.incognito_rescue_refused += 1;
        }
        let offered = offer_rescue(&self.rescue, &report, &rec.id, target, ctx.incognito);
        if offered != (wants_card && !self.incognito) {
            return Err(format!("I1 Rettungskarte angeboten = {offered}, inkognito = {}: {report:?}", self.incognito));
        }
        if offered {
            let target = match target {
                Target::Window(w) => Some(w as isize),
                _ => None,
            };
            // Neue Karte ersetzt eine hängende: deren Ticket ist alt
            if let Some((t, _)) = self.hung.take() {
                self.stale.push(t);
            }
            self.card = Some(ModelRescue { id: rec.id.clone(), text: text.clone(), target });
            cov.rescued += 1;
        }
        if self.incognito {
            cov.incognito += 1;
            self.incognito_ids.push(rec.id.clone());
        } else {
            let literal = report.literal.clone().filter(|_| window != Window::LatePassword);
            if let Some(l) = &literal {
                let meta = self.store.dir().join(format!("{}.meta.json", rec.id));
                std::fs::write(meta, json!({"literal": l}).to_string()).unwrap();
            }
            self.history.push(Dictation { id: rec.id.clone(), raw: raw.into(), text, literal });
        }
        Ok(format!("diktiert {window:?}{}", if self.incognito { " inkognito" } else { "" }))
    }

    fn insert_last(&mut self, rng: &mut Rng, cov: &mut Coverage) -> Result<String, String> {
        let fail = rng.chance(30);
        let via = if rng.chance(60) { InsertVia::HistoryButton } else if rng.chance(50) { InsertVia::GlobalHotkey } else { InsertVia::Tray };
        self.platform.fail.store(fail, Ordering::SeqCst);
        let before = self.platform.inserted.lock().unwrap().len();
        let r = match via {
            InsertVia::HistoryButton => self.app.route("POST", "/api/history/last/insert", &Value::Null),
            // Globales Strg+Alt+V und Tray (wie `win/mod.rs`, paste_last)
            InsertVia::GlobalHotkey | InsertVia::Tray => insert_last(&self.rescue, self.store.dir(), via, &|text, target| self.platform.insert_text(text, target)),
        };
        let after = self.platform.inserted.lock().unwrap().clone();
        if self.hung.is_some() {
            if self.hang_window_open() && err_code(&r) != Some(409) {
                return Err(format!("I5 Einfügen während eines laufenden Einfügens: {r:?}"));
            }
            return Ok("Einfügen läuft schon".into());
        }
        if self.rescue.inserting_since().is_some() {
            return Err("I5 nach dem Einfügen über die Route hängt ein Vorgang".into());
        }
        if let Some(card) = self.card.clone() {
            if fail {
                if r.is_ok() || after.len() != before {
                    return Err(format!("gescheitertes Einfügen meldet Erfolg: {r:?}"));
                }
                return Ok("Karte einfügen scheitert, Karte bleibt".into());
            }
            // I8: Verlauf → ursprüngliches Fenster, Strg+Alt+V und Tray → aktives Fenster (kein Ziel)
            let expected_target = if via == InsertVia::HistoryButton { card.target } else { None };
            if r.as_ref().map(|v| v["inserted"].clone()).ok() != Some(json!("rescue")) || after.last() != Some(&(card.text.clone(), expected_target)) {
                return Err(format!("I4/I8 Karte nicht wie erwartet eingefügt ({via:?}): {r:?}, zuletzt {:?}", after.last()));
            }
            self.card = None;
            cov.inserted_rescue += 1;
            cov.hotkey_inserts += usize::from(via != InsertVia::HistoryButton && card.target.is_some());
            return Ok("Karte eingefügt".into());
        }
        if self.history.is_empty() {
            // Inkognito-Diktate existieren nicht mehr: ohne normale Diktate gibt es nichts einzufügen
            return match err_code(&r) {
                Some(404) => Ok("kein Diktat".into()),
                _ => Err(format!("I1 ohne Verlauf trotzdem eingefügt: {r:?} {:?}", after.last())),
            };
        }
        if fail {
            return if r.is_err() && after.len() == before { Ok("letztes Diktat scheitert".into()) } else { Err(format!("{r:?}")) };
        }
        let Some((text, None)) = after.last().cloned().filter(|_| after.len() == before + 1) else {
            return Err(format!("letztes Diktat nicht eingefügt: {r:?}"));
        };
        let newest = self.store.dictation_text(None).map(|(_, _, t)| t);
        if newest.as_deref() != Some(text.as_str()) || !self.history.iter().any(|d| d.text == text) {
            return Err(format!("I1 eingefügt wurde {text:?}, neuestes Diktat ist {newest:?}"));
        }
        cov.inserted_latest += 1;
        Ok("letztes Diktat eingefügt".into())
    }

    fn dismiss(&mut self) -> Result<String, String> {
        let shown = self.rescue.view(Instant::now()).map(|v| v.card_id);
        if shown.is_some() {
            for path in ["/api/rescue/dismiss", "/api/history/last/insert"] {
                let r = self.app.route("POST", path, &json!({"id": "0-frühere-karte"}));
                if err_code(&r) != Some(409) || self.rescue.view(Instant::now()).map(|v| v.card_id) != shown {
                    return Err(format!("I4 {path} für eine fremde Karte: {r:?}"));
                }
            }
        }
        let id = shown.unwrap_or_else(|| "0-".into());
        let r = self.app.route("POST", "/api/rescue/dismiss", &json!({"id": id})).map_err(|e| format!("{e:?}"))?;
        let expected = self.card.is_some();
        if r["dismissed"] != json!(expected) {
            return Err(format!("I4 × meldet {r}, Karte im Modell: {expected}"));
        }
        if let Some((t, _)) = self.hung.take() {
            self.stale.push(t);
        }
        self.card = None;
        Ok("×".into())
    }

    fn copy(&mut self) -> Result<String, String> {
        let r = self.app.route("POST", "/api/rescue/copy", &Value::Null);
        match &self.card {
            Some(card) if r.is_ok() && *self.platform.clipboard.lock().unwrap() == card.text => Ok("kopiert".into()),
            None if err_code(&r) == Some(404) => Ok("nichts zu kopieren".into()),
            _ => Err(format!("Kopieren: {r:?}")),
        }
    }

    fn delete_entry(&mut self, rng: &mut Rng) -> Result<String, String> {
        // Bevorzugt den Eintrag der Karte, sonst irgendeinen
        let id = match (&self.card, rng.chance(60)) {
            (Some(c), true) if self.history.iter().any(|d| d.id == c.id) => c.id.clone(),
            _ if !self.history.is_empty() => self.history[rng.below(self.history.len() as u64) as usize].id.clone(),
            _ => return Ok("nichts zu löschen".into()),
        };
        match self.app.route("DELETE", &format!("/api/history/{id}"), &Value::Null) {
            Ok(_) => {}
            // Offene (nicht zugestellte) Aufnahmen löscht der Verlauf nicht: Karte und Eintrag bleiben
            Err(RpcError(409, _)) if self.store.pending().iter().any(|p| p.id == id) => return Ok(format!("offen, nicht gelöscht {id}")),
            Err(e) => return Err(format!("Löschen: {e:?}")),
        }
        self.history.retain(|d| d.id != id);
        if self.card.as_ref().is_some_and(|c| c.id == id) {
            self.card = None;
            if let Some((t, _)) = self.hung.take() {
                self.stale.push(t);
            }
        }
        Ok(format!("gelöscht {id}"))
    }

    /// Einfügen beginnt und stirbt (Fenster hängt, Prozess abgeschossen): nie beendet
    fn hang(&mut self) -> Result<String, String> {
        let now = Instant::now();
        match (self.rescue.begin_insert(now), &self.card, self.hung) {
            (Begin::Go(t, r), Some(card), None) if r.text == card.text => {
                self.hung = Some((t, now));
                Ok("Einfügen hängt".into())
            }
            (Begin::Busy, Some(_), Some(_)) | (Begin::Empty, None, None) => Ok("kein neuer Vorgang".into()),
            (b, card, hung) => Err(format!("I5 begin_insert = {b:?}, Modell: Karte {card:?}, hängt {hung:?}")),
        }
    }

    fn time_passes(&mut self, cov: &mut Coverage) -> Result<String, String> {
        let Some((t, since)) = self.hung.take() else { return Ok("Zeit vergeht".into()) };
        self.rescue.tick(since + Duration::from_millis(INSERT_TIMEOUT_MS));
        if self.rescue.inserting_since().is_some() {
            return Err("I5 Einfügen hängt nach INSERT_TIMEOUT_MS weiter".into());
        }
        self.stale.push(t);
        cov.released_hang += 1;
        Ok("Zeitgrenze gibt Karte frei".into())
    }

    /// Ein hängendes Einfügen meldet sich doch noch zurück
    fn late_finish(&mut self, rng: &mut Rng) -> Result<String, String> {
        let Some((t, _)) = self.hung.take() else { return Ok("nichts zu beenden".into()) };
        let ok = rng.chance(50);
        if !self.rescue.finish_insert(t, ok) {
            return Err("laufendes Ticket abgelehnt".into());
        }
        self.stale.push(t);
        if ok {
            self.card = None;
        }
        Ok(format!("spät beendet, eingefügt = {ok}"))
    }

    fn stale_finish(&mut self, rng: &mut Rng, cov: &mut Coverage) -> Result<String, String> {
        if self.stale.is_empty() {
            return Ok("kein altes Ticket".into());
        }
        let t = self.stale[rng.below(self.stale.len() as u64) as usize];
        let before = (self.rescue.text(), self.rescue.inserting_since());
        if self.rescue.finish_insert(t, rng.chance(50)) {
            return Err("I5 altes Ticket wurde angenommen".into());
        }
        if (self.rescue.text(), self.rescue.inserting_since()) != before {
            return Err("I5 altes Ticket hat die Karte verändert".into());
        }
        cov.stale_refused += 1;
        Ok("altes Ticket abgelehnt".into())
    }

    fn toggle_incognito(&mut self) -> Result<String, String> {
        self.incognito = !self.incognito;
        let c = self.app.route("POST", "/api/config", &json!({"incognito": self.incognito})).map_err(|e| format!("{e:?}"))?;
        if c["incognito"] != json!(self.incognito) {
            return Err(format!("Inkognito nicht gespeichert: {c}"));
        }
        Ok(format!("Inkognito {}", self.incognito))
    }

    /// Volltext-Korrektur im Verlauf mit „Korrigieren und merken“
    fn correct(&mut self, rng: &mut Rng, cov: &mut Coverage) -> Result<String, String> {
        if self.history.is_empty() {
            return Ok("nichts zu korrigieren".into());
        }
        let i = rng.below(self.history.len() as u64) as usize;
        let d = self.history[i].clone();
        let (_, heard, fixed) = PHRASES.iter().find(|p| p.0 == d.raw).copied().unwrap();
        let corrected = if d.text.contains(heard) { d.text.replace(heard, fixed) } else { format!("{} Danke.", d.text.trim_end_matches('.')) };
        let stamp = |w: &World| -> Option<Value> {
            let h = w.app.route("GET", "/api/history", &Value::Null).ok()?;
            h["items"].as_array()?.iter().find(|it| it["id"] == json!(d.id)).map(|it| it["timestamp"].clone())
        };
        let ts_before = stamp(self);
        let g_before = glossary_bytes(&self.home);
        let r = self
            .app
            .route("POST", &format!("/api/history/{}/text", d.id), &json!({"text": corrected, "learn": true}))
            .map_err(|e| format!("Korrektur: {e:?}"))?;
        if r["text"] != json!(corrected) {
            return Err(format!("Korrektur nicht gespeichert: {r}"));
        }
        let ts_after = stamp(self);
        if ts_before.is_none() || ts_before != ts_after {
            return Err(format!("I6 Zeitstempel springt: {ts_before:?} → {ts_after:?}"));
        }
        if self.incognito && glossary_bytes(&self.home) != g_before {
            return Err(format!("I2 Korrektur unter Inkognito hat gelernt: {r}"));
        }
        if r["learned"].as_array().is_some_and(|l| !l.is_empty()) {
            cov.learned += 1;
            self.remember_undo(r["learnedUndo"].as_str());
        }
        cov.corrected += 1;
        self.history[i].text = corrected;
        Ok(format!("korrigiert {}", d.id))
    }

    /// Beobachtung nach dem Einfügen: Nutzer ändert das Diktat im Feld. Im Passwortfeld liefert UI Automation keinen Text.
    fn watch(&mut self, rng: &mut Rng, cov: &mut Coverage) -> Result<String, String> {
        let Some(d) = self.history.last().cloned() else { return Ok("nichts zu beobachten".into()) };
        let (_, heard, fixed) = PHRASES.iter().find(|p| p.0 == d.raw).copied().unwrap();
        let password = rng.chance(35);
        let read = |s: &str| if password { None } else { Some(s.to_string()) };
        let field = format!("Hallo Team, {} Grüße", d.text);
        let edited = field.replace(heard, fixed);
        let g_before = glossary_bytes(&self.home);
        let mut w = LearnWatch::new(&d.text, 0);
        let mut t = 0;
        let mut out = WatchStep::Watch;
        for seen in [read(&field), read(&edited), read(&edited), read(&edited)] {
            out = w.observe(seen.as_deref(), t);
            if out != WatchStep::Watch {
                break;
            }
            t += LEARN_PAUSE_MS / 2 + 100;
        }
        if out == WatchStep::Watch {
            // Ohne Änderung endet die Beobachtung spätestens mit dem Zeitfenster
            out = w.observe(read(&edited).as_deref(), LEARN_WINDOW_MS);
        }
        let corrected = match out {
            WatchStep::Done(Some(c)) => c,
            WatchStep::Done(None) => return if password || !d.text.contains(heard) { Ok("nichts gelernt".into()) } else { Err(format!("Korrektur übersehen: {d:?}")) },
            WatchStep::Watch => return Err("Beobachtung endet nie".into()),
        };
        if password {
            return Err(format!("I2 Passwortfeld lieferte eine Korrektur: {corrected:?}"));
        }
        let event = learn_from_correction(&self.home, &d.raw, &d.text, &corrected);
        self.remember_undo(event.id.as_deref());
        let learned = event.pairs;
        if self.incognito && (glossary_bytes(&self.home) != g_before || !learned.is_empty()) {
            return Err(format!("I2 Auto-Lernen unter Inkognito: {learned:?}"));
        }
        cov.learned += usize::from(!learned.is_empty());
        Ok(format!("beobachtet, gelernt {}", learned.len()))
    }

    /// Diktierprofil für notepad.exe anlegen oder entfernen
    fn toggle_profile(&mut self) -> Result<String, String> {
        match self.profile.take() {
            Some((id, _)) => {
                self.app.route("DELETE", "/api/profiles", &json!({"id": id})).map_err(|e| format!("Profil löschen: {e:?}"))?;
                Ok("Profil entfernt".into())
            }
            None => {
                let p = self
                    .app
                    .route("POST", "/api/profiles", &json!({"name": "Notizen", "apps": ["Notepad.exe"], "style": "auto", "form": "notes"}))
                    .map_err(|e| format!("Profil anlegen: {e:?}"))?;
                let id = p["profile"]["id"].as_str().or_else(|| p["id"].as_str()).ok_or(format!("Profil ohne ID: {p}"))?.to_string();
                self.profile = Some((id, "Notizen".into()));
                Ok("Profil angelegt".into())
            }
        }
    }

    /// „Wörtlich“ im Verlauf: gesprochenen Text vor dem Snippet zurückholen, danach ist der Knopf weg
    fn restore_literal(&mut self, rng: &mut Rng, cov: &mut Coverage) -> Result<String, String> {
        if self.history.is_empty() {
            return Ok("nichts für Wörtlich".into());
        }
        let with: Vec<usize> = (0..self.history.len()).filter(|i| self.history[*i].literal.is_some()).collect();
        let i = if !with.is_empty() && rng.chance(70) { with[rng.below(with.len() as u64) as usize] } else { rng.below(self.history.len() as u64) as usize };
        let d = self.history[i].clone();
        let has = |w: &World| -> Result<bool, String> {
            let h = w.app.route("GET", "/api/history", &Value::Null).map_err(|e| format!("{e:?}"))?;
            let item = h["items"].as_array().and_then(|a| a.iter().find(|it| it["id"] == json!(d.id)).cloned()).ok_or("Eintrag fehlt")?;
            Ok(item["hasLiteral"] == json!(true))
        };
        if has(self)? != d.literal.is_some() {
            return Err(format!("I9 hasLiteral weicht vom Modell ab: {d:?}"));
        }
        let r = self.app.route("POST", &format!("/api/history/{}/literal", d.id), &Value::Null);
        match &d.literal {
            None if err_code(&r) == Some(404) => Ok("kein Wörtlich".into()),
            None => Err(format!("I9 Wörtlich ohne Snippet: {r:?}")),
            Some(l) => {
                let v = r.map_err(|e| format!("I9 Wörtlich scheitert: {e:?}"))?;
                if v["text"] != json!(l) {
                    return Err(format!("I9 Wörtlich liefert {v}, erwartet {l:?}"));
                }
                if has(self)? {
                    return Err("I9 „Wörtlich“ bleibt nach dem Einlösen stehen".into());
                }
                self.history[i].text = l.clone();
                self.history[i].literal = None;
                cov.literal_restored += 1;
                Ok(format!("wörtlich {}", d.id))
            }
        }
    }

    fn undo(&mut self, rng: &mut Rng, cov: &mut Coverage) -> Result<String, String> {
        let undo = |body: &Value| self.app.route("DELETE", "/api/history/learned", body).map(|r| r["undone"].as_u64().unwrap()).map_err(|e| format!("{e:?}"));
        if self.undo_ids.is_empty() || rng.chance(20) {
            undo(&Value::Null)?;
            self.undoable = None;
            return Ok("Rückgängig".into());
        }
        // Die jüngsten Kennungen: mal die gültige, mal ein Knopf aus einem älteren Hinweis
        let recent = &self.undo_ids[self.undo_ids.len().saturating_sub(3)..];
        let id = recent[rng.below(recent.len() as u64) as usize].clone();
        let current = self.undoable.as_ref() == Some(&id);
        let before = glossary_bytes(&self.home);
        let undone = undo(&json!({ "id": id }))?;
        if (undone > 0) != current {
            return Err(format!("I10 Rückgängig {id}: {undone} zurückgenommen, gültig ist {:?}", self.undoable));
        }
        if current {
            self.undoable = None;
            cov.undone_by_id += 1;
        } else if glossary_bytes(&self.home) != before {
            return Err(format!("I10 veraltetes Rückgängig {id} ändert das Glossar"));
        } else {
            cov.stale_undo += 1;
        }
        Ok(format!("Rückgängig {id} ({undone})"))
    }

    fn files(&self) -> BTreeSet<String> {
        std::fs::read_dir(self.store.dir()).map(|d| d.flatten().map(|e| e.file_name().to_string_lossy().into_owned()).collect()).unwrap_or_default()
    }

    /// I1, I4, I5 nach jedem Schritt
    fn check(&self) -> Result<(), String> {
        let files = self.files();
        for id in &self.incognito_ids {
            if let Some(f) = files.iter().find(|f| f.starts_with(&format!("{id}."))) {
                return Err(format!("I1 Inkognito-Diktat liegt auf der Platte: {f}"));
            }
        }
        let h = self.app.route("GET", "/api/history", &Value::Null).map_err(|e| format!("{e:?}"))?;
        let ids: BTreeSet<String> = h["items"].as_array().unwrap().iter().filter_map(|it| it["id"].as_str().map(String::from)).collect();
        if let Some(id) = self.incognito_ids.iter().find(|id| ids.contains(*id)) {
            return Err(format!("I1 Inkognito-Diktat im Verlauf: {id}"));
        }
        for d in &self.history {
            if !ids.contains(&d.id) {
                return Err(format!("Diktat fehlt im Verlauf: {}", d.id));
            }
        }
        let card = &h["rescue"];
        match (&self.card, card.is_null()) {
            (None, true) => {}
            (Some(m), false) if card["text"] == json!(m.text) && card["id"] == json!(m.id) => {
                if card["inserting"] != json!(self.hung.is_some()) && self.hang_window_open() {
                    return Err(format!("I5 Karte „in Arbeit“ = {}, Modell hängt = {}", card["inserting"], self.hung.is_some()));
                }
            }
            (m, _) => return Err(format!("I4 Rettungskarte {card} weicht vom Modell {m:?} ab")),
        }
        if self.hung.is_none() && self.rescue.inserting_since().is_some() {
            return Err("I5 Einfügen hängt ohne laufenden Vorgang".into());
        }
        Ok(())
    }
}

fn run_seed(seed: u64, cov: &mut Coverage) -> Result<(), String> {
    let mut rng = Rng(seed.wrapping_mul(0x2545_F491_4F6C_DD1D) ^ 0x5EED);
    let mut world = World::new();
    let mut trace: Vec<String> = Vec::new();
    for step in 0..STEPS {
        let r = world.step(&mut rng, cov).and_then(|what| {
            trace.push(what);
            world.check()
        });
        if let Err(e) = r {
            let tail: Vec<_> = trace.iter().rev().take(6).rev().cloned().collect();
            return Err(format!("Seed {seed}, Schritt {step}: {e}\n  letzte Schritte: {}", tail.join(" → ")));
        }
    }
    Ok(())
}

#[test]
fn rescue_insert_learning_incognito_and_password_hold_across_100_seeds_x_80_steps() {
    let mut cov = Coverage::default();
    let failures: Vec<String> = (0..SEEDS).filter_map(|s| run_seed(s, &mut cov).err()).collect();
    eprintln!("Abdeckung: {cov:?}");
    assert!(failures.is_empty(), "{} von {SEEDS} Seeds verletzen Invarianten:\n{}", failures.len(), failures.iter().take(5).cloned().collect::<Vec<_>>().join("\n"));
    // Kein leerer Beweis: jeder Weg kam wirklich vor
    for (what, n) in [
        ("gesperrte Felder", cov.locked),
        ("Rettungskarten", cov.rescued),
        ("eingefügte Karten", cov.inserted_rescue),
        ("eingefügte letzte Diktate", cov.inserted_latest),
        ("Lernvorgänge", cov.learned),
        ("freigegebene Hänger", cov.released_hang),
        ("abgelehnte alte Tickets", cov.stale_refused),
        ("Inkognito-Diktate", cov.incognito),
        ("Volltext-Korrekturen", cov.corrected),
        ("spät erkannte Passwortfelder", cov.late_password),
        ("abgewiesene Inkognito-Karten", cov.incognito_rescue_refused),
        ("Strg+Alt+V mit altem Zielfenster", cov.hotkey_inserts),
        ("Diktate mit Profil", cov.profiled),
        ("eingelöste „Wörtlich“", cov.literal_restored),
        ("Rückgängig mit gültiger Kennung", cov.undone_by_id),
        ("Rückgängig mit veralteter Kennung", cov.stale_undo),
        ("Geheimnis-Namen außerhalb von Eingabefeldern", cov.non_edit_secret_names),
    ] {
        assert!(n > 0, "Abdeckung: keine {what}");
    }
}

/// Browser-Fixture für `tests/ui_dictation_parity_e2e.mjs`: echter Loopback-Server mit Verlauf, Rettungskarte, Wörterbuch
/// und Snippets. Schreibt `{"ui": …, "home": …}` und läuft, bis stdin endet. Steuerung über stdin: `rescue` legt die
/// Rettungskarte erneut an, `state` meldet Zwischenablage, Eingefügtes und hochgeladene Dateien der Plattform.
#[test]
#[ignore = "nur für tests/ui_dictation_parity_e2e.mjs"]
fn ui_fixture() {
    use std::io::BufRead;
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path();
    let platform = Arc::new(Target2::default());
    let rescue = Arc::new(RescueStore::new());
    let app = App::new(home, platform.clone(), Extensions::default()).with_rescue(rescue.clone());
    app.route("POST", "/api/config", &json!({"onboardingDone": true, "autoLearn": true})).unwrap();
    let rec = home.join("data").join("recordings");
    std::fs::create_dir_all(&rec).unwrap();
    for (id, raw, text) in [
        ("rec-20261221-094200-cd34", "termin morgen um neun bestätigt", "Termin morgen um neun bestätigt."),
        ("rec-20261221-101500-ab12", "das läuft auf super base", "Das läuft auf super base."),
        ("rec-20261221-103000-ef56", "bitte schick mir die folien", "Bitte schick mir die Folien."),
    ] {
        std::fs::write(rec.join(format!("{id}.raw.txt")), raw).unwrap();
        std::fs::write(rec.join(format!("{id}.txt")), text).unwrap();
    }
    std::fs::write(rec.join("rec-20261221-094200-cd34.meta.json"), r#"{"literal":"termin morgen um neun bestätigt"}"#).unwrap();
    // Zwei offene Aufnahmen: eine kam in fremder Schrift zurück, eine wartet noch auf die Erkennung
    for id in ["rec-20261221-091500-gh78", "rec-20261221-091000-ij90"] {
        std::fs::write(rec.join(format!("{id}.wav")), [&tell_core::wav::header(32_000, 16_000, 1)[..], &[0; 32_000]].concat()).unwrap();
    }
    std::fs::write(rec.join("rec-20261221-091500-gh78.raw.txt"), "Спасибо за внимание").unwrap();
    app.route("POST", "/api/glossary", &json!({"term": "Kubernetes", "aliases": ["kuber netis", "kuba netes"]})).unwrap();
    app.route("POST", "/api/snippets", &json!({"trigger": "mein gruss", "text": "Viele Grüße aus dem Tell-Team"})).unwrap();
    let offer = || {
        rescue.offer(Rescue {
            id: "rec-20261221-103000-ef56".into(),
            text: "Bitte schick mir die Folien.".into(),
            cause: tell_win::rescue::RescueCause::FocusChanged,
            at_ms: now_ms(),
            target: None,
        })
    };
    offer();
    let rpc = Server::start(app).unwrap();
    println!("{}", json!({"ui": format!("{}{}", rpc.url, rpc.ui_path), "home": home.display().to_string()}));
    for line in std::io::stdin().lock().lines() {
        match line.as_deref().map(str::trim) {
            Ok("rescue") => {
                offer();
                println!("rescue-ok");
            }
            Ok("state") => {
                let inserted = platform.inserted.lock().unwrap().clone();
                let imports = platform.imports.lock().unwrap().clone();
                println!("state:{}", json!({"clipboard": *platform.clipboard.lock().unwrap(), "inserted": inserted, "imports": imports, "recovers": platform.recovers.load(Ordering::SeqCst)}));
            }
            Ok(_) => {}
            Err(_) => break,
        }
    }
    fixture_end::clean_up_test(dir, "ui_fixture");
}
