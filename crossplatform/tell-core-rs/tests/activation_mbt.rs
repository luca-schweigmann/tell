//! Modellbasierter Test der `ActivationEngine` (auto/toggle/hold) über feste Seeds. Ein Tastatur-Modell erzeugt die
//! Hook-Eingaben (neue Kennung je echtem Drücken, Wiederholung mit derselben, verlorenes Loslassen), eine Sitzungs-Attrappe
//! führt die Aktionen aus. Geprüft werden Nutzer-Invarianten, nicht der Code nachgebaut.
//!
//! RED→GREEN-Mutationsbeweis (im PR dokumentiert): `held >= AUTO_HOLD_THRESHOLD_MS` → `>` in `release` macht
//! `seeded_sequences_keep_every_invariant` rot (300-ms-Halten rastet ein statt zu stoppen); Abgleich in `reconcile`
//! auskommentiert macht ihn ebenfalls rot (verpasstes Loslassen im Halten-Modus hängt). Zurückgesetzt: grün.

use tell_core::activation::{Action, ActivationEngine, ActivationMode, Binding, CancelKind, Input, Phase, AUTO_HOLD_THRESHOLD_MS, RECONCILE_GRACE_MS};
use tell_core::platform::TriggerId;

const RELEASE_AFTER: [u64; 5] = [50, 250, 300, 500, 35_000];
const SEEDS: u64 = 64;
const STEPS: usize = 160;

struct Rng(u64);

impl Rng {
    fn next(&mut self) -> u64 {
        // SplitMix64: deterministisch je Seed
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    }
    fn pick(&mut self, n: u64) -> u64 {
        self.next() % n
    }
}

#[derive(Debug, Clone, Copy)]
enum Op {
    Press,
    RepeatPress,
    Release(u64),
    ChordCancel,
    Escape,
    ExternalCancel,
    MissedKeyUp,
    Reconcile,
    ModeChange(ActivationMode),
    SwitchTrigger,
    AppshotPress,
    Idle(u64),
}

fn op(rng: &mut Rng) -> Op {
    match rng.pick(20) {
        0..=4 => Op::Press,
        5..=6 => Op::RepeatPress,
        7..=10 => Op::Release(RELEASE_AFTER[rng.pick(5) as usize]),
        11 => Op::ChordCancel,
        12 => Op::Escape,
        13 => Op::ExternalCancel,
        14 => Op::MissedKeyUp,
        15 => Op::Reconcile,
        16 => Op::ModeChange(ActivationMode::ALL[rng.pick(3) as usize]),
        17 => Op::SwitchTrigger,
        18 => Op::AppshotPress,
        _ => Op::Idle([10, 400, 2_000][rng.pick(3) as usize]),
    }
}

/// Physische Taste je Auslöser (0 = primär, 1 = zweiter) und was der Hook davon gemeldet hat
#[derive(Default, Clone, Copy)]
struct Key {
    down: Option<(u64, u64)>, // (Kennung, gedrückt seit)
}

struct World {
    engine: ActivationEngine,
    now: u64,
    next_id: u64,
    keys: [Key; 2],
    current: usize,
    /// Sitzungs-Attrappe: laufende Aufnahme und der Modus, in dem sie begann
    session: Option<(Binding, ActivationMode)>,
    starts: usize,
    log: Vec<String>,
}

fn trig(i: usize) -> TriggerId {
    [TriggerId::Primary, TriggerId::Secondary][i]
}

impl World {
    fn new(mode: ActivationMode) -> Self {
        Self { engine: ActivationEngine::new(mode), now: 1_000, next_id: 0, keys: [Key::default(); 2], current: 0, session: None, starts: 0, log: vec![] }
    }

    fn fail(&self, why: &str) -> ! {
        panic!("{why}\nVerlauf:\n  {}", self.log.join("\n  "));
    }

    /// Aktionen auf die Sitzung anwenden und die Grund-Invarianten prüfen
    fn apply(&mut self, input: Option<Input>, actions: Vec<Action>) {
        for a in &actions {
            match *a {
                Action::Start(b) => {
                    if self.session.is_some() {
                        self.fail(&format!("I1 doppelter Start {b:?} ohne Stopp"));
                    }
                    if !matches!(input, Some(Input::Press { .. })) {
                        self.fail(&format!("I2 Start aus {input:?}: nur ein echtes Drücken startet"));
                    }
                    self.session = Some((b, self.engine.mode()));
                    self.starts += 1;
                }
                Action::Stop { binding, .. } | Action::Cancel { binding, .. } => match self.session {
                    Some((b, _)) if b == binding => self.session = None,
                    other => self.fail(&format!("I3 Stopp/Abbruch {a:?} trifft nicht die laufende Aufnahme {other:?}")),
                },
            }
        }
        if self.engine.recording() != self.session.map(|(b, _)| b) {
            self.fail(&format!("I4 Maschine {:?} ≠ Sitzung {:?}", self.engine.recording(), self.session));
        }
        if self.engine.pending_mode().is_some() && !self.engine.is_recording() {
            self.fail("I5 Moduswechsel hängt in Ruhe");
        }
    }

    fn feed(&mut self, input: Input) -> Vec<Action> {
        let out = self.engine.handle(input);
        self.log.push(format!("t={} {input:?} -> {out:?}", self.now));
        self.apply(Some(input), out.clone());
        out
    }

    fn reconcile(&mut self) -> Vec<Action> {
        let phys = [self.keys[0].down.is_some(), self.keys[1].down.is_some()];
        let out = self.engine.reconcile(self.now, &|t| phys[if t == TriggerId::Primary { 0 } else { 1 }]);
        self.log.push(format!("t={} reconcile {phys:?} -> {out:?}", self.now));
        self.apply(None, out.clone());
        out
    }

    fn step(&mut self, op: Op) {
        self.now += 1;
        let i = self.current;
        let t = trig(i);
        match op {
            Op::Press => {
                if self.keys[i].down.is_some() {
                    return; // physisch schon unten: Wiederholung deckt `RepeatPress` ab
                }
                self.next_id += 1;
                let id = self.next_id;
                self.keys[i].down = Some((id, self.now));
                let latched = matches!(self.engine.phase(), Phase::Latched { .. });
                let out = self.feed(Input::Press { trigger: t, id, at_ms: self.now });
                // Eingerastet (auto/toggle): jeder Diktier-Auslöser stoppt; sein Loslassen startet nichts (I6)
                if latched && !matches!(out.as_slice(), [Action::Stop { .. }]) {
                    self.fail("I17 Druck auf eingerastete Aufnahme stoppte nicht");
                }
            }
            Op::RepeatPress => {
                let Some((id, _)) = self.keys[i].down else { return };
                let out = self.feed(Input::Press { trigger: t, id, at_ms: self.now });
                if !out.is_empty() {
                    self.fail("I7 Tastenwiederholung startete oder stoppte");
                }
            }
            Op::Release(after) => {
                let Some((id, since)) = self.keys[i].down.take() else { return };
                self.now = self.now.max(since + after);
                let held = self.now - since;
                let before = self.session;
                let phase = self.engine.phase();
                let out = self.feed(Input::Release { trigger: t, id, at_ms: self.now });
                if out.iter().any(|a| matches!(a, Action::Start(_))) {
                    self.fail("I6 Loslassen startete eine Aufnahme");
                }
                // Modus-Orakel nur für die Aufnahme genau dieses Drucks
                if let Some((b, mode)) = before.filter(|(b, _)| *b == Binding { trigger: t, id }) {
                    let stopped = out.iter().any(|a| matches!(a, Action::Stop { binding, .. } if *binding == b));
                    let expect_stop = match mode {
                        ActivationMode::Hold => true,
                        ActivationMode::Toggle => false,
                        ActivationMode::Auto => matches!(phase, Phase::AutoPressed { .. }) && held >= AUTO_HOLD_THRESHOLD_MS,
                    };
                    if stopped != expect_stop {
                        self.fail(&format!("I8 {mode:?}: Loslassen nach {held} ms stoppte={stopped}, erwartet {expect_stop}"));
                    }
                    if mode == ActivationMode::Auto && matches!(phase, Phase::AutoPressed { .. }) && held < AUTO_HOLD_THRESHOLD_MS && !matches!(self.engine.phase(), Phase::Latched { .. }) {
                        self.fail(&format!("I9 auto: Tippen nach {held} ms rastete nicht ein"));
                    }
                }
            }
            Op::ChordCancel => {
                let Some((id, _)) = self.keys[i].down else { return };
                let rec = self.session.map(|(b, _)| b);
                self.feed(Input::Cancel { trigger: t, id, kind: CancelKind::Chord });
                if rec == Some(Binding { trigger: t, id }) && self.session.is_some() {
                    self.fail("I10 Kombinations-Abbruch ließ die Aufnahme laufen");
                }
                if rec == Some(Binding { trigger: t, id }) {
                    // Gleich danach loslassen: darf nie einrasten oder stoppen
                    self.keys[i].down = None;
                    self.now += 40;
                    let after = self.feed(Input::Release { trigger: t, id, at_ms: self.now });
                    if !after.is_empty() || self.engine.is_recording() {
                        self.fail("I11 nach AltGr+Q rastete die Aufnahme ein");
                    }
                }
            }
            Op::Escape => {
                let Some((b, _)) = self.session else { return };
                self.feed(Input::Cancel { trigger: b.trigger, id: b.id, kind: CancelKind::Escape });
                if self.engine.is_recording() {
                    self.fail("I12 Esc ließ die Maschine aktiv");
                }
            }
            Op::ExternalCancel => {
                let out = self.engine.abort();
                self.log.push(format!("t={} abort -> {out:?}", self.now));
                self.apply(None, out.into_iter().collect());
            }
            Op::MissedKeyUp => {
                // Taste über einem Admin-Fenster losgelassen: physisch oben, der Hook meldet nichts
                if self.keys[i].down.take().is_some() {
                    self.log.push(format!("t={} {t:?} oben, WM_KEYUP verloren", self.now));
                }
            }
            Op::Reconcile => {
                self.reconcile();
            }
            Op::ModeChange(m) => {
                self.engine.set_mode(m);
                self.log.push(format!("t={} mode {m:?}", self.now));
                if !self.engine.is_recording() && self.engine.mode() != m {
                    self.fail("I13 Moduswechsel in Ruhe nicht sofort wirksam");
                }
                self.apply(None, vec![]);
            }
            Op::SwitchTrigger => self.current = 1 - self.current,
            Op::AppshotPress => {
                let out = self.feed(Input::Press { trigger: TriggerId::Appshot, id: 9_999, at_ms: self.now });
                if !out.is_empty() {
                    self.fail("I14 App-Shot griff ins Diktat");
                }
            }
            Op::Idle(ms) => self.now += ms,
        }
    }

    /// Kein ewiger Hänger: alle Tasten physisch oben, Abgleich nach der Schonfrist, höchstens ein sauberer Tipp, dann
    /// Ruhe; und die Taste startet danach wieder.
    fn assert_live(&mut self) {
        for key in &mut self.keys {
            key.down = None;
        }
        self.now += RECONCILE_GRACE_MS + 1;
        self.reconcile();
        if let Some((b, mode)) = self.session {
            if mode == ActivationMode::Hold {
                self.fail(&format!("I15 hold: verpasstes Loslassen hängt nach Abgleich ({b:?})"));
            }
            if !matches!(self.engine.phase(), Phase::Latched { .. }) {
                self.fail(&format!("I15 nach Abgleich weder Ruhe noch eingerastet: {:?}", self.engine.phase()));
            }
            self.next_id += 1;
            let id = self.next_id;
            self.feed(Input::Press { trigger: TriggerId::Primary, id, at_ms: self.now });
            self.now += 50;
            self.feed(Input::Release { trigger: TriggerId::Primary, id, at_ms: self.now });
        }
        if self.engine.is_recording() || self.engine.is_down(TriggerId::Primary) || self.engine.is_down(TriggerId::Secondary) {
            self.fail("I15 kein Ruhezustand nach Abgleich und Stopp-Tipp");
        }
        self.next_id += 1;
        let id = self.next_id;
        let out = self.feed(Input::Press { trigger: TriggerId::Primary, id, at_ms: self.now + 1_000 });
        if !matches!(out.as_slice(), [Action::Start(_)]) {
            self.fail("I16 Taste nach Abgleich tot");
        }
    }
}

#[test]
fn seeded_sequences_keep_every_invariant() {
    let mut total_starts = 0;
    for seed in 0..SEEDS {
        for mode in ActivationMode::ALL {
            let mut rng = Rng(seed.wrapping_mul(0x5851_F42D_4C95_7F2D) ^ mode as u64);
            let mut w = World::new(mode);
            for _ in 0..STEPS {
                let o = op(&mut rng);
                w.step(o);
            }
            w.assert_live();
            total_starts += w.starts;
        }
    }
    assert!(total_starts > (SEEDS as usize) * 3 * 10, "Abdeckung: zu wenige Aufnahmen ({total_starts})");
}

#[test]
fn toggle_stop_release_never_restarts() {
    for seed in 0..SEEDS {
        let mut w = World::new(ActivationMode::Toggle);
        let mut rng = Rng(seed);
        for _ in 0..20 {
            w.step(Op::Press);
            w.step(Op::Release(RELEASE_AFTER[rng.pick(5) as usize]));
            assert!(w.engine.is_recording(), "toggle: Loslassen stoppt nie");
            w.step(Op::Idle(rng.pick(3_000)));
            w.step(Op::Press);
            assert!(!w.engine.is_recording(), "zweiter Druck stoppt");
            w.step(Op::RepeatPress);
            w.step(Op::Release(RELEASE_AFTER[rng.pick(5) as usize]));
            assert!(!w.engine.is_recording(), "Loslassen nach dem Stopp startet nichts");
        }
        assert_eq!(w.starts, 20);
    }
}

#[test]
fn auto_threshold_holds_for_every_release_delay() {
    for after in RELEASE_AFTER {
        let mut w = World::new(ActivationMode::Auto);
        w.step(Op::Press);
        w.step(Op::RepeatPress);
        w.step(Op::Release(after));
        assert_eq!(w.engine.is_recording(), after < AUTO_HOLD_THRESHOLD_MS, "{after} ms");
        if w.engine.is_recording() {
            w.step(Op::Idle(5_000));
            w.step(Op::Press);
            w.step(Op::Release(50));
            assert!(!w.engine.is_recording(), "zweiter Tipp stoppt die eingerastete Aufnahme");
        }
    }
}

#[test]
fn missed_key_up_in_hold_is_always_resolved_by_reconcile() {
    for seed in 0..SEEDS {
        let mut rng = Rng(seed);
        let mut w = World::new(ActivationMode::Hold);
        w.current = rng.pick(2) as usize;
        w.step(Op::Press);
        w.step(Op::Idle(rng.pick(RECONCILE_GRACE_MS * 3)));
        w.step(Op::MissedKeyUp);
        // so lange abgleichen, bis die Schonfrist vorbei ist: spätestens dann Ruhe
        for _ in 0..4 {
            w.step(Op::Idle(RECONCILE_GRACE_MS / 2));
            w.step(Op::Reconcile);
        }
        assert!(!w.engine.is_recording() && !w.engine.is_down(trig(w.current)), "seed {seed}: Hänger");
    }
}

#[test]
fn escape_and_pill_cancel_leave_no_zombie_stop() {
    for mode in ActivationMode::ALL {
        for cancel in [Op::Escape, Op::ExternalCancel] {
            let mut w = World::new(mode);
            w.step(Op::Press);
            w.step(cancel);
            assert!(!w.engine.is_recording());
            w.step(Op::Release(500));
            assert!(!w.engine.is_recording(), "{mode:?} {cancel:?}: Loslassen nach Abbruch");
            w.step(Op::Press);
            assert!(w.engine.is_recording(), "{mode:?}: nächster Druck startet sauber");
        }
    }
}
