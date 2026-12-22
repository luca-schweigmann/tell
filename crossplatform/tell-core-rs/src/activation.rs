//! Wie eine Diktat-Taste eine Aufnahme startet und beendet (`activation-mode`): reine Zustandsmaschine ohne Uhr, Hook oder
//! Fenster, darum auf jedem Betriebssystem prüfbar. Gegenstück zu `TriggerEngine` in Tell Mac.
//!
//! - `auto` (Standard): kurz antippen rastet die Aufnahme ein, nochmal antippen stoppt; lange halten ist Push-to-Talk.
//! - `toggle`: einmal drücken startet, nochmal drücken stoppt. Loslassen zählt nie.
//! - `hold`: halten, sprechen, loslassen.
//!
//! Eingaben tragen die Kennung des Drucks aus dem Hook (`id`, neu je echtem Drücken; Tastenwiederholung hat dieselbe oder
//! gar keine). Aktionen sind an die Kennung gebunden, mit der die Aufnahme begann: ein Stopp per zweitem Druck beendet die
//! Aufnahme des ersten. Ein verpasstes Loslassen (UAC, Admin-Fenster, Sperrbildschirm) holt `reconcile` aus dem physischen
//! Tastenzustand nach. Daraus entsteht nie ein Start.

use crate::platform::hotkey::TriggerId;

/// Grenze zwischen Tippen (einrasten) und Halten (Push-to-Talk) im Modus `auto`
pub const AUTO_HOLD_THRESHOLD_MS: u64 = 300;

/// So lange nach dem Drücken vertraut `reconcile` noch dem Hook: ein Loslassen kann gerade unterwegs sein.
pub const RECONCILE_GRACE_MS: u64 = 600;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum ActivationMode {
    #[default]
    Auto,
    Toggle,
    Hold,
}

impl ActivationMode {
    pub const ALL: [ActivationMode; 3] = [ActivationMode::Auto, ActivationMode::Toggle, ActivationMode::Hold];

    pub fn as_str(self) -> &'static str {
        match self {
            ActivationMode::Auto => "auto",
            ActivationMode::Toggle => "toggle",
            ActivationMode::Hold => "hold",
        }
    }

    /// Unbekannte oder leere Werte gelten als `auto`, damit eine alte oder kaputte Konfiguration nie die Taste lahmlegt.
    pub fn parse(s: &str) -> ActivationMode {
        Self::ALL.into_iter().find(|m| m.as_str() == s.trim().to_lowercase()).unwrap_or_default()
    }

    pub fn title(self) -> &'static str {
        match self {
            ActivationMode::Auto => "Antippen oder halten, beides geht.",
            ActivationMode::Toggle => "Einmal drücken startet, noch einmal drücken stoppt.",
            ActivationMode::Hold => "Halten, sprechen, loslassen.",
        }
    }
}

/// Aufnahme-Bindung: Auslöser und Kennung des Drucks, der sie gestartet hat
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct Binding {
    pub trigger: TriggerId,
    pub id: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CancelKind {
    /// Die Taste war Teil einer Kombination (AltGr+Q): verwerfen
    Chord,
    /// Esc (sofort oder bestätigt): Aufnahme sichern, nichts einfügen
    Escape,
    /// Von außen: × der Pille, Start gescheitert, Neustart
    External,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Input {
    Press { trigger: TriggerId, id: u64, at_ms: u64 },
    Release { trigger: TriggerId, id: u64, at_ms: u64 },
    /// Abbruch aus dem Hook, gebunden an die Kennung eines Drucks
    Cancel { trigger: TriggerId, id: u64, kind: CancelKind },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Action {
    Start(Binding),
    /// Aufnahme beenden und zustellen. `held_ms`: Zeit seit dem startenden Druck (für die Kurztipp-Regel der Sitzung).
    Stop { binding: Binding, held_ms: u64 },
    Cancel { binding: Binding, kind: CancelKind },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Phase {
    Idle,
    /// Taste gedrückt, Aufnahme läuft, Loslassen stoppt (`hold`)
    Holding { rec: Binding, since_ms: u64 },
    /// Taste gedrückt, Aufnahme läuft; Loslassen vor der Schwelle rastet ein, danach stoppt es (`auto`)
    AutoPressed { rec: Binding, since_ms: u64 },
    /// Freihändig (`auto` eingerastet oder `toggle`): der nächste Druck eines Diktier-Auslösers stoppt
    Latched { rec: Binding, since_ms: u64 },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Down {
    id: u64,
    since_ms: u64,
}

/// Primär- und Zweit-Auslöser teilen sich eine Aufnahme. App-Shot gehört nicht hierher und wird ignoriert.
#[derive(Debug, Clone)]
pub struct ActivationEngine {
    mode: ActivationMode,
    pending_mode: Option<ActivationMode>,
    phase: Phase,
    down: [Option<Down>; 2],
}

fn slot(t: TriggerId) -> Option<usize> {
    match t {
        TriggerId::Primary => Some(0),
        TriggerId::Secondary => Some(1),
        TriggerId::Appshot => None,
    }
}

const DICTATION: [TriggerId; 2] = [TriggerId::Primary, TriggerId::Secondary];

impl Default for ActivationEngine {
    fn default() -> Self {
        Self::new(ActivationMode::default())
    }
}

impl ActivationEngine {
    pub fn new(mode: ActivationMode) -> Self {
        Self { mode, pending_mode: None, phase: Phase::Idle, down: [None; 2] }
    }

    pub fn mode(&self) -> ActivationMode {
        self.mode
    }

    pub fn pending_mode(&self) -> Option<ActivationMode> {
        self.pending_mode
    }

    pub fn phase(&self) -> Phase {
        self.phase
    }

    pub fn is_recording(&self) -> bool {
        self.phase != Phase::Idle
    }

    pub fn recording(&self) -> Option<Binding> {
        match self.phase {
            Phase::Idle => None,
            Phase::Holding { rec, .. } | Phase::AutoPressed { rec, .. } | Phase::Latched { rec, .. } => Some(rec),
        }
    }

    /// Hält die Maschine diesen Auslöser für gedrückt?
    pub fn is_down(&self, trigger: TriggerId) -> bool {
        slot(trigger).is_some_and(|i| self.down[i].is_some())
    }

    /// Neuer Modus aus der Konfiguration. Während einer Aufnahme erst danach (sonst bräuchte der Stopp plötzlich eine
    /// andere Geste); in Ruhe sofort.
    pub fn set_mode(&mut self, mode: ActivationMode) {
        if self.is_recording() {
            self.pending_mode = (mode != self.mode).then_some(mode);
            return;
        }
        self.pending_mode = None;
        self.mode = mode;
    }

    /// Aufnahme von außen beendet (× der Pille, Start gescheitert, Esc außerhalb des Hooks). Gedrückte Tasten bleiben
    /// gemerkt, damit ihr späteres Loslassen keinen Zombie-Stopp und keinen Start auslöst.
    pub fn abort(&mut self) -> Option<Action> {
        let rec = self.recording()?;
        self.go_idle();
        Some(Action::Cancel { binding: rec, kind: CancelKind::External })
    }

    pub fn handle(&mut self, input: Input) -> Vec<Action> {
        match input {
            Input::Press { trigger, id, at_ms } => self.press(trigger, id, at_ms),
            Input::Release { trigger, id, at_ms } => self.release(trigger, id, at_ms),
            Input::Cancel { trigger, id, kind } => self.cancel(trigger, id, kind),
        }
    }

    /// Verpasstes Loslassen nachholen: `physically_down` fragt den echten Zustand ab (Windows: `GetAsyncKeyState`). Nur
    /// Drücke älter als `RECONCILE_GRACE_MS` zählen, ein frisches Loslassen kann noch in der Warteschlange stehen.
    pub fn reconcile(&mut self, now_ms: u64, physically_down: &dyn Fn(TriggerId) -> bool) -> Vec<Action> {
        let mut out = Vec::new();
        for t in DICTATION {
            let Some(d) = self.down[slot(t).unwrap()] else { continue };
            if physically_down(t) || now_ms.saturating_sub(d.since_ms) < RECONCILE_GRACE_MS {
                continue;
            }
            out.extend(self.release(t, d.id, now_ms));
        }
        out
    }

    fn press(&mut self, trigger: TriggerId, id: u64, at_ms: u64) -> Vec<Action> {
        let Some(i) = slot(trigger) else { return vec![] };
        if let Some(d) = self.down[i] {
            if d.id == id {
                return vec![]; // Tastenwiederholung
            }
            // Neuer echter Druck, obwohl die Taste noch als gehalten gilt: das Loslassen dazwischen ging verloren. Erst
            // nachholen; hat das eine Aufnahme beendet, gehört dieser Druck dazu und startet nichts Neues.
            let healed = self.release(trigger, d.id, at_ms);
            if !healed.is_empty() {
                self.down[i] = Some(Down { id, since_ms: at_ms });
                return healed;
            }
        }
        self.down[i] = Some(Down { id, since_ms: at_ms });
        match self.phase {
            Phase::Idle => {
                let rec = Binding { trigger, id };
                self.phase = match self.mode {
                    ActivationMode::Hold => Phase::Holding { rec, since_ms: at_ms },
                    ActivationMode::Auto => Phase::AutoPressed { rec, since_ms: at_ms },
                    ActivationMode::Toggle => Phase::Latched { rec, since_ms: at_ms },
                };
                vec![Action::Start(rec)]
            }
            Phase::Latched { rec, since_ms } => {
                self.go_idle();
                vec![Action::Stop { binding: rec, held_ms: at_ms.saturating_sub(since_ms) }]
            }
            // Ein zweiter Auslöser während Halten ändert nichts
            Phase::Holding { .. } | Phase::AutoPressed { .. } => vec![],
        }
    }

    fn release(&mut self, trigger: TriggerId, id: u64, at_ms: u64) -> Vec<Action> {
        let Some(i) = slot(trigger) else { return vec![] };
        match self.down[i] {
            Some(d) if d.id == id => self.down[i] = None,
            // Verspätetes Loslassen eines älteren Drucks: nichts tun
            _ => return vec![],
        }
        match self.phase {
            Phase::Holding { rec, since_ms } if rec.trigger == trigger => {
                self.go_idle();
                vec![Action::Stop { binding: rec, held_ms: at_ms.saturating_sub(since_ms) }]
            }
            Phase::AutoPressed { rec, since_ms } if rec.trigger == trigger => {
                let held = at_ms.saturating_sub(since_ms);
                if held >= AUTO_HOLD_THRESHOLD_MS {
                    self.go_idle();
                    return vec![Action::Stop { binding: rec, held_ms: held }];
                }
                self.phase = Phase::Latched { rec, since_ms };
                vec![]
            }
            _ => vec![],
        }
    }

    fn cancel(&mut self, trigger: TriggerId, id: u64, kind: CancelKind) -> Vec<Action> {
        // Nur die laufende Aufnahme; die Taste bleibt gedrückt gemerkt, bis ihr Loslassen kommt.
        let Some(rec) = self.recording().filter(|r| *r == Binding { trigger, id }) else { return vec![] };
        self.go_idle();
        vec![Action::Cancel { binding: rec, kind }]
    }

    fn go_idle(&mut self) {
        self.phase = Phase::Idle;
        if let Some(m) = self.pending_mode.take() {
            self.mode = m;
        }
    }
}

/// Macht aus dem 32-Bit-Tick des Hooks (`KBDLLHOOKSTRUCT.time`, `GetTickCount`, läuft nach ~49 Tagen über) eine monotone
/// Millisekunden-Uhr. Leicht voreilende oder alte Zeitstempel lassen die Uhr stehen, statt sie zurückzudrehen.
#[derive(Debug, Clone, Default)]
pub struct TickClock {
    last: Option<u32>,
    now: u64,
}

impl TickClock {
    pub fn at(&mut self, tick: u32) -> u64 {
        if let Some(last) = self.last {
            let delta = tick.wrapping_sub(last) as i32;
            if delta > 0 {
                self.now += delta as u64;
                self.last = Some(tick);
            }
        } else {
            self.last = Some(tick);
        }
        self.now
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use TriggerId::{Appshot, Primary, Secondary};

    fn press(t: TriggerId, id: u64, at_ms: u64) -> Input {
        Input::Press { trigger: t, id, at_ms }
    }
    fn release(t: TriggerId, id: u64, at_ms: u64) -> Input {
        Input::Release { trigger: t, id, at_ms }
    }
    fn b(t: TriggerId, id: u64) -> Binding {
        Binding { trigger: t, id }
    }

    #[test]
    fn auto_tap_latches_until_the_next_tap_and_its_release_starts_nothing() {
        let mut e = ActivationEngine::default();
        assert_eq!(e.handle(press(Primary, 1, 0)), vec![Action::Start(b(Primary, 1))]);
        assert_eq!(e.handle(release(Primary, 1, 120)), vec![]);
        assert!(matches!(e.phase(), Phase::Latched { .. }), "Hände frei");
        assert_eq!(e.reconcile(60_000, &|_| false), vec![], "eingerastet: Taste oben ist normal, kein Zombie-Stopp");
        assert_eq!(e.handle(press(Primary, 2, 8_000)), vec![Action::Stop { binding: b(Primary, 1), held_ms: 8_000 }]);
        assert_eq!(e.handle(press(Primary, 2, 8_030)), vec![], "Tastenwiederholung");
        assert_eq!(e.handle(release(Primary, 2, 8_100)), vec![]);
        assert!(!e.is_recording());
    }

    #[test]
    fn auto_hold_is_push_to_talk_and_the_threshold_is_exact() {
        for (held, latched) in [(50, true), (250, true), (299, true), (300, false), (500, false), (35_000, false)] {
            let mut e = ActivationEngine::new(ActivationMode::Auto);
            e.handle(press(Primary, 1, 1_000));
            let out = e.handle(release(Primary, 1, 1_000 + held));
            assert_eq!(e.is_recording(), latched, "{held} ms");
            if !latched {
                assert_eq!(out, vec![Action::Stop { binding: b(Primary, 1), held_ms: held }]);
            }
        }
    }

    #[test]
    fn toggle_ignores_release_and_repeat() {
        let mut e = ActivationEngine::new(ActivationMode::Toggle);
        assert_eq!(e.handle(press(Primary, 1, 0)), vec![Action::Start(b(Primary, 1))]);
        assert_eq!(e.handle(press(Primary, 1, 500)), vec![]);
        assert_eq!(e.handle(release(Primary, 1, 2_000)), vec![]);
        assert!(e.is_recording());
        assert_eq!(e.handle(press(Primary, 2, 3_000)), vec![Action::Stop { binding: b(Primary, 1), held_ms: 3_000 }]);
        assert_eq!(e.handle(release(Primary, 2, 3_100)), vec![]);
        assert!(!e.is_recording());
    }

    #[test]
    fn hold_stops_on_release_and_reconcile_heals_a_missed_key_up() {
        let mut e = ActivationEngine::new(ActivationMode::Hold);
        e.handle(press(Primary, 1, 0));
        assert_eq!(e.handle(release(Primary, 1, 50)), vec![Action::Stop { binding: b(Primary, 1), held_ms: 50 }]);
        e.handle(press(Primary, 2, 1_000));
        // Loslassen verpasst (Fokus auf UAC). Frisch gedrückt vertraut die Maschine noch dem Hook.
        assert_eq!(e.reconcile(1_100, &|_| false), vec![]);
        assert_eq!(e.reconcile(1_700, &|_| true), vec![], "physisch noch gedrückt");
        assert_eq!(e.reconcile(1_700, &|_| false), vec![Action::Stop { binding: b(Primary, 2), held_ms: 700 }]);
        assert!(!e.is_down(Primary));
        assert_eq!(e.handle(release(Primary, 2, 1_800)), vec![], "spätes echtes Loslassen ist harmlos");
    }

    #[test]
    fn a_new_press_over_a_missed_key_up_stops_and_is_consumed() {
        let mut e = ActivationEngine::new(ActivationMode::Hold);
        e.handle(press(Primary, 1, 0));
        assert_eq!(e.handle(press(Primary, 2, 5_000)), vec![Action::Stop { binding: b(Primary, 1), held_ms: 5_000 }]);
        assert!(!e.is_recording(), "der heilende Druck startet nichts");
        assert_eq!(e.handle(release(Primary, 2, 5_100)), vec![]);
        assert_eq!(e.handle(press(Primary, 3, 6_000)), vec![Action::Start(b(Primary, 3))]);
    }

    #[test]
    fn chord_cancel_never_latches_and_escape_resets_cleanly() {
        let mut e = ActivationEngine::new(ActivationMode::Auto);
        e.handle(press(Primary, 1, 0));
        let c = e.handle(Input::Cancel { trigger: Primary, id: 1, kind: CancelKind::Chord });
        assert_eq!(c, vec![Action::Cancel { binding: b(Primary, 1), kind: CancelKind::Chord }]);
        assert_eq!(e.handle(release(Primary, 1, 100)), vec![], "kurz losgelassen nach AltGr+Q rastet nicht ein");
        assert!(!e.is_recording());

        e.handle(press(Primary, 2, 1_000));
        e.handle(release(Primary, 2, 1_100));
        let c = e.handle(Input::Cancel { trigger: Primary, id: 2, kind: CancelKind::Escape });
        assert_eq!(c, vec![Action::Cancel { binding: b(Primary, 2), kind: CancelKind::Escape }]);
        assert_eq!(e.handle(Input::Cancel { trigger: Primary, id: 2, kind: CancelKind::Escape }), vec![], "doppelt ist harmlos");

        e.handle(press(Primary, 3, 2_000));
        assert_eq!(e.abort(), Some(Action::Cancel { binding: b(Primary, 3), kind: CancelKind::External }));
        assert_eq!(e.handle(release(Primary, 3, 9_000)), vec![], "× der Pille: späteres Loslassen ist kein Zombie-Stopp");
        assert_eq!(e.abort(), None);
    }

    #[test]
    fn secondary_shares_the_recording_and_appshot_is_never_dictation() {
        let mut e = ActivationEngine::new(ActivationMode::Toggle);
        assert_eq!(e.handle(press(Appshot, 1, 0)), vec![]);
        assert_eq!(e.handle(press(Secondary, 2, 0)), vec![Action::Start(b(Secondary, 2))]);
        e.handle(release(Secondary, 2, 50));
        assert_eq!(e.handle(press(Appshot, 3, 100)), vec![]);
        assert_eq!(e.handle(press(Primary, 4, 900)), vec![Action::Stop { binding: b(Secondary, 2), held_ms: 900 }]);

        let mut e = ActivationEngine::new(ActivationMode::Hold);
        e.handle(press(Primary, 1, 0));
        assert_eq!(e.handle(press(Secondary, 2, 100)), vec![]);
        assert_eq!(e.handle(release(Secondary, 2, 200)), vec![], "fremder Auslöser beendet kein Halten");
        assert_eq!(e.handle(release(Primary, 1, 900)), vec![Action::Stop { binding: b(Primary, 1), held_ms: 900 }]);
    }

    #[test]
    fn mode_change_waits_for_idle() {
        let mut e = ActivationEngine::new(ActivationMode::Toggle);
        e.handle(press(Primary, 1, 0));
        e.set_mode(ActivationMode::Hold);
        assert_eq!((e.mode(), e.pending_mode()), (ActivationMode::Toggle, Some(ActivationMode::Hold)));
        e.handle(release(Primary, 1, 50));
        assert!(e.is_recording(), "laufende Aufnahme behält ihre Geste");
        e.handle(press(Primary, 2, 1_000));
        assert_eq!((e.mode(), e.pending_mode(), e.is_recording()), (ActivationMode::Hold, None, false));
        e.set_mode(ActivationMode::Auto);
        assert_eq!(e.mode(), ActivationMode::Auto);
    }

    #[test]
    fn modes_parse_with_auto_as_safe_default() {
        assert_eq!(ActivationMode::parse("toggle"), ActivationMode::Toggle);
        assert_eq!(ActivationMode::parse(" Hold "), ActivationMode::Hold);
        assert_eq!(ActivationMode::parse(""), ActivationMode::Auto);
        assert_eq!(ActivationMode::parse("push"), ActivationMode::Auto);
    }

    #[test]
    fn tick_clock_survives_wraparound_and_jitter() {
        let mut c = TickClock::default();
        assert_eq!(c.at(u32::MAX - 10), 0);
        assert_eq!(c.at(5), 16);
        assert_eq!(c.at(4), 16, "voreilend/alt: steht");
        assert_eq!(c.at(305), 316);
    }
}
