//! Windows-Diktat-Taste Ende zu Ende ohne Fenster: physische Tastatur (Modell) → echter Hook-Baustein `TriggerKey`
//! (Tastenwiederholung, AltGr+Q-Abbruch, Kennungen, Abgleich verpasster `WM_KEYUP`) → `activation_input` + `TickClock`
//! (32-Bit-Tick mit Überlauf) → `ActivationEngine` → echte `Session` mit Test-Mikrofon auf Platte. Dieselbe Kette wie
//! `win::hotkey_thread`, nur ohne Win32-Aufrufe. Feste Seeds über auto, toggle und hold, für AltGr, `ctrl+alt+space` und
//! `mouse4`. Esc läuft über den echten `EscapeHook`: der Hook bindet synchron, der Aufnahme-Thread beendet und bindet nach.

use std::collections::BTreeSet;
use std::sync::mpsc::Sender;
use std::time::Duration;
use tell_core::activation::{Action, ActivationEngine, ActivationMode, CancelKind, Input, Phase, TickClock, AUTO_HOLD_THRESHOLD_MS, RECONCILE_GRACE_MS};
use tell_core::platform::chord::KeyEvent;
use tell_core::platform::windows::{activation_input, EscapeHook, TriggerKey, WindowsHotkeyEvent};
use tell_core::platform::{Chord, TriggerId};
use tell_core::recorder::{RecordingStore, SafeRecorder};
use tell_win::session::{MicCapture, RecordingBinding, Released, Session, SAMPLE_RATE};

const SEEDS: u64 = 64;
const STEPS: usize = 120;
const RELEASE_AFTER: [u32; 5] = [50, 250, 300, 500, 35_000];
/// Startzeit kurz vor dem Überlauf von `GetTickCount`
const T0: u32 = u32::MAX - 20_000;

/// Schreibt beim Start 0,5 s Ton; reicht für `Ready` und hält die Platte klein.
struct TestMic(Option<SafeRecorder>);

impl MicCapture for TestMic {
    fn start(&mut self, mut recorder: SafeRecorder, _tap: Option<Sender<Vec<i16>>>) -> Result<u64, (Option<SafeRecorder>, String)> {
        let block: Vec<i16> = (0..1600).map(|i| ((i as f32 * 0.2).sin() * 8000.0) as i16).collect();
        for _ in 0..(SAMPLE_RATE as usize / 2 / block.len()) {
            recorder.write_block(&block).unwrap();
        }
        self.0 = Some(recorder);
        Ok(0)
    }
    fn stop(&mut self) -> Option<(SafeRecorder, Option<String>)> {
        self.0.take().map(|r| (r, None))
    }
}

struct Rng(u64);

impl Rng {
    fn pick(&mut self, n: u64) -> u64 {
        self.0 = self.0.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
        (self.0 >> 33) % n
    }
}

#[derive(Debug, Clone, Copy)]
enum Op {
    Press,
    RepeatPress,
    Release(u32),
    ChordCancel,
    Escape,
    ExternalCancel,
    MissedKeyUpReconcile,
    Tick,
    ModeChange(ActivationMode),
    SwitchTrigger,
    Idle(u32),
}

fn op(rng: &mut Rng) -> Op {
    match rng.pick(20) {
        0..=4 => Op::Press,
        5..=6 => Op::RepeatPress,
        7..=10 => Op::Release(RELEASE_AFTER[rng.pick(5) as usize]),
        11 => Op::ChordCancel,
        12 => Op::Escape,
        13 => Op::ExternalCancel,
        14 => Op::MissedKeyUpReconcile,
        15 => Op::Tick,
        16 => Op::ModeChange(ActivationMode::ALL[rng.pick(3) as usize]),
        17 => Op::SwitchTrigger,
        _ => Op::Idle([10, 400, 2_500][rng.pick(3) as usize]),
    }
}

type Keys = [(TriggerId, &'static str); 2];

/// Primär `rightalt` (AltGr, Abbruch bei Fremdtaste), zweiter Auslöser `f9`
const KEYS: Keys = [(TriggerId::Primary, "rightalt"), (TriggerId::Secondary, "f9")];
/// Kombination mit Haupttaste und Daumentaste der Maus
const COMBO_KEYS: Keys = [(TriggerId::Primary, "ctrl+alt+space"), (TriggerId::Secondary, "f9")];
const MOUSE_KEYS: Keys = [(TriggerId::Primary, "mouse4"), (TriggerId::Secondary, "f9")];

/// Hook-Namen der physischen Tasten eines Auslösers, Modifier zuerst (`ctrl` kommt als `leftctrl` an)
fn hook_names(chord: &str) -> Vec<String> {
    Chord::parse(chord)
        .unwrap()
        .tokens()
        .iter()
        .map(|t| match t.as_str() {
            "ctrl" | "alt" | "shift" | "super" => format!("left{t}"),
            other => other.to_string(),
        })
        .collect()
}

struct Rig {
    _dir: tempfile::TempDir,
    keys: Keys,
    hook: Vec<TriggerKey>,
    esc: EscapeHook,
    /// Spiegelt `WindowsHotkey::bind_escape` nach gelungenem Start in `hotkey_thread` (aus = Stand vor der Korrektur)
    bind_after_start: bool,
    next_id: u64,
    phys: BTreeSet<String>,
    pressed_at: [u32; 2],
    tick: u32,
    clock: TickClock,
    engine: ActivationEngine,
    session: Session<TestMic>,
    current: usize,
    starts: usize,
    delivered: usize,
    log: Vec<String>,
}

impl Rig {
    fn new(mode: ActivationMode) -> Self {
        Self::with_keys(mode, KEYS)
    }

    fn with_keys(mode: ActivationMode, keys: Keys) -> Self {
        let dir = tempfile::tempdir().unwrap();
        let session = Session::new(RecordingStore::new(dir.path().join("recordings")), TestMic(None));
        Self {
            _dir: dir,
            keys,
            hook: keys.iter().map(|(t, k)| TriggerKey::new(*t, Chord::parse(k).unwrap())).collect(),
            esc: EscapeHook::default(),
            bind_after_start: true,
            next_id: 0,
            phys: BTreeSet::new(),
            pressed_at: [0; 2],
            tick: T0,
            clock: TickClock::default(),
            engine: ActivationEngine::new(mode),
            session,
            current: 0,
            starts: 0,
            delivered: 0,
            log: vec![],
        }
    }

    fn fail(&self, why: &str) -> ! {
        let tail = self.log.len().saturating_sub(40);
        panic!("{why}\nVerlauf (Ende):\n  {}", self.log[tail..].join("\n  "));
    }

    /// Was `hotkey_thread` mit einer Aktion tut, gegen die echte Sitzung. `press` ist das Drücken, aus dem `input` kam.
    fn run(&mut self, press: Option<&WindowsHotkeyEvent>, input: Option<Input>, actions: Vec<Action>) {
        self.log.push(format!("tick={} {input:?} -> {actions:?}", self.tick));
        let mut started = false;
        for a in actions {
            match a {
                Action::Start(b) => {
                    if self.session.is_recording() {
                        self.fail("I1 Start, obwohl die Sitzung schon aufnimmt");
                    }
                    if !matches!(input, Some(Input::Press { .. })) {
                        self.fail("I2 Start ohne echtes Drücken (Loslassen/Abgleich startet nie)");
                    }
                    let Some(ev) = press.filter(|e| e.recording_id == b.id) else { self.fail("I2 Start ohne zugehöriges Drücken") };
                    self.session.press_bound(RecordingBinding::new(b.trigger, b.id)).unwrap();
                    if self.bind_after_start {
                        self.esc.bind(ev);
                    }
                    started = true;
                    self.starts += 1;
                }
                Action::Stop { binding, held_ms } => {
                    let r = self.session.release_bound_at(RecordingBinding::new(binding.trigger, binding.id), Some(Duration::from_millis(held_ms)));
                    match r {
                        Released::Ready(_) => self.delivered += 1,
                        Released::TooShort if held_ms < 300 => {}
                        other => self.fail(&format!("I3 Stopp {binding:?} nach {held_ms} ms ergab {other:?}")),
                    }
                    self.esc.end(binding.id);
                }
                Action::Cancel { binding, kind } => {
                    let rb = RecordingBinding::new(binding.trigger, binding.id);
                    if self.session.active_binding() != Some(rb) {
                        self.fail(&format!("I3 Abbruch {binding:?} trifft nicht die laufende Aufnahme"));
                    }
                    if kind == CancelKind::Escape {
                        self.session.escape_bound(rb, false).unwrap();
                    } else {
                        self.session.cancel_bound(rb);
                    }
                    self.esc.end(binding.id);
                }
            }
        }
        // Ein Druck ohne Aufnahme (Stopp-Tipp, zweiter Auslöser) gibt Esc sofort wieder frei
        if let Some(ev) = press.filter(|e| e.pressed && !started) {
            if self.session.active_binding().map(|b| b.recording_id) != Some(ev.recording_id) {
                self.esc.end(ev.recording_id);
            }
        }
        let engine = self.engine.recording().map(|b| RecordingBinding::new(b.trigger, b.id));
        if engine != self.session.active_binding() || self.engine.is_recording() != self.session.is_recording() {
            self.fail(&format!("I4 Maschine {engine:?} ≠ Sitzung {:?}", self.session.active_binding()));
        }
    }

    /// Der Hook: jedes Ereignis geht synchron an `EscapeHook::trigger`, erst danach in die Warteschlange zum Aufnahme-Thread
    fn hook_events(&mut self, ev: KeyEvent) -> Vec<WindowsHotkeyEvent> {
        let mut next = self.next_id;
        let out: Vec<WindowsHotkeyEvent> = self.hook.iter_mut().filter_map(|k| k.feed(&ev, self.tick, &mut next, None)).collect();
        self.next_id = next;
        for e in &out {
            self.esc.trigger(e);
        }
        out
    }

    /// Alle physischen Tasten eines Auslösers drücken (Modifier zuerst) oder loslassen (Haupttaste zuerst)
    fn chord_events(&mut self, i: usize, down: bool) -> Vec<WindowsHotkeyEvent> {
        let mut names = hook_names(self.keys[i].1);
        if !down {
            names.reverse();
        }
        let mut out = vec![];
        for name in names {
            if down {
                self.phys.insert(name.clone());
            } else {
                self.phys.remove(&name);
            }
            out.extend(self.hook_events(if down { KeyEvent::down(&name) } else { KeyEvent::up(&name) }));
        }
        out
    }

    fn held(&self, i: usize) -> bool {
        hook_names(self.keys[i].1).iter().all(|n| self.phys.contains(n))
    }

    fn deliver(&mut self, events: Vec<WindowsHotkeyEvent>) -> Vec<Action> {
        let mut all = vec![];
        for ev in events {
            if let Some(input) = activation_input(&ev, self.clock.at(ev.time_ms)) {
                let out = self.engine.handle(input);
                all.extend(out.clone());
                self.run(Some(&ev).filter(|e| e.pressed), Some(input), out);
            }
        }
        all
    }

    /// Nach jeder vollständig abgeholten Warteschlange: Esc gehört genau der laufenden Aufnahme, sonst niemandem
    fn check_escape(&self) {
        let session = self.session.active_binding().map(|b| (b.trigger_id, b.recording_id));
        if self.esc.bound() != session {
            self.fail(&format!("I16 Esc gebunden an {:?}, Sitzung nimmt {session:?} auf", self.esc.bound()));
        }
    }

    /// Esc wie ein Nutzer: drücken, loslassen; eine Bestätigung (lange Aufnahme) mit einem zweiten Druck
    fn press_escape(&mut self) {
        let rec = self.engine.recording();
        for _ in 0..2 {
            self.tick = self.tick.wrapping_add(1);
            let (swallow, down) = self.esc.key(true, self.tick);
            if rec.is_some() && !swallow {
                self.fail("I17 Esc während der Aufnahme ging an die App");
            }
            self.tick = self.tick.wrapping_add(30);
            let (_, up) = self.esc.key(false, self.tick);
            let evs: Vec<WindowsHotkeyEvent> = down.into_iter().chain(up).collect();
            if evs.iter().any(|e| rec.is_none_or(|r| (r.trigger, r.id) != e.binding())) {
                self.fail(&format!("I17 Esc traf nicht die laufende Aufnahme {rec:?}: {evs:?}"));
            }
            self.deliver(evs);
            if !self.engine.is_recording() {
                break;
            }
        }
        if rec.is_some() && self.engine.is_recording() {
            self.fail("I17 Esc ließ die Aufnahme laufen");
        }
    }

    /// Der 500-ms-Takt: erst den Hook mit dem physischen Zustand abgleichen, dann die Maschine
    fn reconcile(&mut self) {
        let phys = self.phys.clone();
        let mut healed = vec![];
        for k in self.hook.iter_mut() {
            healed.extend(k.reconcile(&|name| phys.contains(name), self.tick));
        }
        if healed.iter().any(|e| e.pressed) {
            self.fail("I5 Abgleich erfand ein Drücken");
        }
        self.deliver(healed);
        let now = self.clock.at(self.tick);
        let down = [self.held(0), self.held(1)];
        let out = self.engine.reconcile(now, &|t| down[if t == TriggerId::Primary { 0 } else { 1 }]);
        self.run(None, None, out);
    }

    fn step(&mut self, op: Op) {
        self.step_inner(op);
        self.check_escape();
    }

    fn step_inner(&mut self, op: Op) {
        self.tick = self.tick.wrapping_add(1);
        let i = self.current;
        let trigger = self.keys[i].0;
        let main = hook_names(self.keys[i].1).pop().unwrap();
        match op {
            Op::Press => {
                if self.held(i) {
                    return;
                }
                self.pressed_at[i] = self.tick;
                let latched = matches!(self.engine.phase(), Phase::Latched { .. });
                let evs = self.chord_events(i, true);
                // Meldet der Hook ein Drücken (exakter Abgleich: F9 bei gehaltenem AltGr ist keins), stoppt es die
                // eingerastete Aufnahme.
                let pressed = evs.iter().any(|e| e.pressed && e.trigger == trigger);
                let out = self.deliver(evs);
                if latched && pressed && !out.iter().any(|a| matches!(a, Action::Stop { .. })) {
                    self.fail("I6 Druck auf eingerastete Aufnahme stoppte nicht");
                }
            }
            Op::RepeatPress => {
                if !self.held(i) || main.starts_with("mouse") {
                    return; // Maustasten wiederholen nicht
                }
                // Für den eigenen Auslöser ist Wiederholung nichts. Für den anderen ist sie eine Fremdtaste (AltGr+F9 bricht ab).
                let evs = self.hook_events(KeyEvent::down(&main));
                if evs.iter().any(|e| e.trigger == trigger) {
                    self.fail(&format!("I7 Tastenwiederholung erzeugte Ereignisse für die eigene Taste {evs:?}"));
                }
                self.deliver(evs);
            }
            Op::Release(after) => {
                if !self.held(i) {
                    return;
                }
                let target = self.pressed_at[i].wrapping_add(after);
                if (target.wrapping_sub(self.tick) as i32) > 0 {
                    self.tick = target;
                }
                let held = self.tick.wrapping_sub(self.pressed_at[i]) as u64;
                let phase = self.engine.phase();
                let evs = self.chord_events(i, false);
                let out = self.deliver(evs);
                if out.iter().any(|a| matches!(a, Action::Start(_))) {
                    self.fail("I8 Loslassen startete eine Aufnahme");
                }
                if let Phase::AutoPressed { rec, .. } = phase {
                    if rec.trigger == trigger {
                        let stopped = out.iter().any(|a| matches!(a, Action::Stop { .. }));
                        if stopped != (held >= AUTO_HOLD_THRESHOLD_MS) {
                            self.fail(&format!("I9 auto: Loslassen nach {held} ms stoppte={stopped}"));
                        }
                    }
                }
                if let Phase::Holding { rec, .. } = phase {
                    if rec.trigger == trigger && self.engine.is_recording() {
                        self.fail("I10 hold: Loslassen stoppte nicht");
                    }
                }
            }
            Op::ChordCancel => {
                // AltGr+Q für „@“: Fremdtaste kurz nach dem Drücken der Diktat-Taste
                if !self.held(0) || self.phys.contains("q") {
                    return;
                }
                let rec = self.engine.recording();
                let evs = self.hook_events(KeyEvent::down("q"));
                let cancelled_rec = evs.iter().any(|e| e.cancel.is_some() && rec.is_some_and(|r| r.trigger == e.trigger && r.id == e.recording_id));
                self.deliver(evs);
                if cancelled_rec && self.engine.is_recording() {
                    self.fail("I11 AltGr+Q ließ die Aufnahme laufen");
                }
                let evs = self.hook_events(KeyEvent::up("q"));
                self.deliver(evs);
                if cancelled_rec {
                    // AltGr kurz danach los: darf nie einrasten
                    self.tick = self.tick.wrapping_add(40);
                    let evs = self.chord_events(0, false);
                    let out = self.deliver(evs);
                    if !out.is_empty() || self.engine.is_recording() {
                        self.fail("I12 nach AltGr+Q rastete die Aufnahme ein");
                    }
                }
            }
            // Über den echten Hook: Esc ist an die Kennung des startenden Drucks gebunden
            Op::Escape => self.press_escape(),
            Op::ExternalCancel => {
                let out = self.engine.abort();
                self.run(None, None, out.into_iter().collect());
            }
            Op::MissedKeyUpReconcile => {
                // Loslassen über einem Admin-Fenster: physisch oben, kein WM_KEYUP. Danach Takte bis nach der Schonfrist.
                if !self.held(i) {
                    return;
                }
                for name in hook_names(self.keys[i].1) {
                    self.phys.remove(&name);
                }
                let was_holding = matches!(self.engine.phase(), Phase::Holding { rec, .. } if rec.trigger == trigger);
                for _ in 0..3 {
                    self.tick = self.tick.wrapping_add(RECONCILE_GRACE_MS as u32 / 2);
                    self.reconcile();
                }
                if was_holding && self.engine.is_recording() {
                    self.fail("I13 hold: verpasstes WM_KEYUP hängt trotz Abgleich");
                }
                if self.engine.is_down(trigger) {
                    self.fail("I13 Maschine hält die physisch freie Taste für gedrückt");
                }
            }
            Op::Tick => {
                self.tick = self.tick.wrapping_add(500);
                self.reconcile();
            }
            Op::ModeChange(m) => {
                self.engine.set_mode(m);
                self.log.push(format!("mode {m:?}"));
            }
            Op::SwitchTrigger => self.current = 1 - self.current,
            Op::Idle(ms) => self.tick = self.tick.wrapping_add(ms),
        }
    }

    /// Kein ewiger Hänger, keine tote Taste: alles physisch los (WM_KEYUP verloren), Takt nach der Schonfrist, höchstens
    /// ein Stopp-Tipp, dann startet die Taste über den echten Hook wieder.
    fn assert_live(&mut self) {
        self.phys.clear();
        self.tick = self.tick.wrapping_add(RECONCILE_GRACE_MS as u32 + 1);
        self.reconcile();
        if self.engine.is_recording() {
            if !matches!(self.engine.phase(), Phase::Latched { .. }) {
                self.fail(&format!("I14 hängt nach Abgleich: {:?}", self.engine.phase()));
            }
            self.current = 0;
            self.step(Op::Press);
            self.step(Op::Release(50));
        }
        if self.engine.is_recording() || self.session.is_recording() {
            self.fail("I14 kein Ruhezustand");
        }
        self.tick = self.tick.wrapping_add(3_000);
        self.current = 0;
        self.step(Op::Press);
        if !self.session.is_recording() {
            self.fail("I15 Diktat-Taste nach Abgleich tot (Hook glaubt, sie sei noch gedrückt)");
        }
        self.step(Op::Release(1_000));
    }
}

#[test]
fn seeded_windows_trigger_sequences_keep_every_invariant() {
    for keys in [KEYS, COMBO_KEYS, MOUSE_KEYS] {
        let (mut starts, mut delivered) = (0, 0);
        for seed in 0..SEEDS {
            for mode in ActivationMode::ALL {
                let mut rng = Rng(seed ^ ((mode as u64) << 40));
                let mut rig = Rig::with_keys(mode, keys);
                for _ in 0..STEPS {
                    let o = op(&mut rng);
                    rig.step(o);
                }
                rig.assert_live();
                starts += rig.starts;
                delivered += rig.delivered;
            }
        }
        assert!(starts > SEEDS as usize * 3 * 5 && delivered > SEEDS as usize, "{keys:?} Abdeckung: {starts} Starts, {delivered} zugestellt");
    }
}

impl Rig {
    /// Nur der Hook sieht die Taste; der Aufnahme-Thread holt die Ereignisse erst später ab (`deliver`)
    fn hook_only(&mut self, i: usize, down: bool) -> Vec<WindowsHotkeyEvent> {
        self.tick = self.tick.wrapping_add(30);
        self.chord_events(i, down)
    }

    fn recording(&self) -> Option<(TriggerId, u64)> {
        self.session.active_binding().map(|b| (b.trigger_id, b.recording_id))
    }
}

/// Schnelles Stopp→Start in auto und toggle: Stopp-Tipp und neuer Startdruck liegen schon im Hook, bevor der Aufnahme-Thread
/// den Stopp verarbeitet hat. Esc muss danach die neue Aufnahme abbrechen, nicht ins Leere gehen.
fn fast_stop_then_start(mode: ActivationMode, keys: Keys, bind_after_start: bool) -> Result<(), String> {
    let mut rig = Rig::with_keys(mode, keys);
    rig.bind_after_start = bind_after_start;
    rig.step(Op::Press);
    rig.step(Op::Release(50));
    let first = rig.recording().ok_or("erste Aufnahme läuft nicht")?;
    rig.step(Op::Idle(2_000));
    let mut queued = rig.hook_only(0, true);
    queued.extend(rig.hook_only(0, false));
    queued.extend(rig.hook_only(0, true));
    rig.deliver(queued);
    let second = rig.recording().ok_or("zweite Aufnahme läuft nicht")?;
    if second == first || rig.delivered != 1 {
        return Err(format!("{mode:?}: erwartet Stopp von {first:?} und neue Aufnahme, habe {second:?}"));
    }
    if rig.esc.bound() != Some(second) {
        return Err(format!("{mode:?} {keys:?}: Esc gebunden an {:?}, Aufnahme {second:?}", rig.esc.bound()));
    }
    rig.step(Op::Escape);
    if rig.session.is_recording() {
        return Err(format!("{mode:?}: Esc brach die neue Aufnahme nicht ab"));
    }
    Ok(())
}

#[test]
fn fast_stop_then_start_never_loses_the_escape_binding() {
    for keys in [KEYS, COMBO_KEYS, MOUSE_KEYS] {
        for mode in [ActivationMode::Auto, ActivationMode::Toggle] {
            fast_stop_then_start(mode, keys, true).unwrap();
        }
    }
}

#[test]
fn red_without_binding_after_start_fast_stop_then_start_loses_escape() {
    // Mutationsbeweis: ohne `bind_escape` nach dem Start (Stand vor der Korrektur) ist Esc für die neue Aufnahme tot.
    for mode in [ActivationMode::Auto, ActivationMode::Toggle] {
        let err = fast_stop_then_start(mode, KEYS, false).unwrap_err();
        assert!(err.contains("Esc gebunden an None"), "{err}");
    }
}

#[test]
fn altgr_q_then_immediate_start_binds_escape_to_the_new_recording() {
    for mode in ActivationMode::ALL {
        for bind_after_start in [true, false] {
            let mut rig = Rig::new(mode);
            // Auch ohne Nachbinden durch den Thread: der Hook gibt Esc beim Abbruch selbst frei.
            rig.bind_after_start = bind_after_start;
            rig.step(Op::Press);
            let first = rig.recording().unwrap();
            rig.tick = rig.tick.wrapping_add(20);
            let mut queued = rig.hook_events(KeyEvent::down("q"));
            assert!(queued.iter().any(|e| e.cancel.is_some() && e.binding() == first));
            queued.extend(rig.hook_events(KeyEvent::up("q")));
            queued.extend(rig.hook_only(0, false));
            queued.extend(rig.hook_only(0, true));
            assert_ne!(rig.esc.bound(), Some(first), "{mode:?}: Abbruch gibt Esc schon im Hook frei");
            rig.deliver(queued);
            let second = rig.recording().expect("nach AltGr+Q startet der nächste Druck sofort");
            assert_ne!(second, first);
            assert_eq!(rig.esc.bound(), Some(second), "{mode:?} bind={bind_after_start}");
            rig.step(Op::Escape);
            assert!(!rig.session.is_recording(), "{mode:?}: Esc bricht die neue Aufnahme ab");
        }
    }
}

#[test]
fn combo_and_mouse_triggers_start_latch_and_stop_through_the_real_hook() {
    for keys in [COMBO_KEYS, MOUSE_KEYS] {
        let mut rig = Rig::with_keys(ActivationMode::Auto, keys);
        rig.step(Op::Press);
        assert!(rig.session.is_recording(), "{keys:?}");
        rig.step(Op::Release(120));
        assert!(rig.session.is_recording(), "{keys:?}: Antippen rastet ein");
        rig.step(Op::Idle(3_000));
        rig.step(Op::Press);
        assert!(!rig.session.is_recording(), "{keys:?}: zweiter Druck stoppt");
        rig.step(Op::Release(80));
        let mut rig = Rig::with_keys(ActivationMode::Hold, keys);
        rig.step(Op::Press);
        rig.step(Op::Idle(400));
        rig.step(Op::MissedKeyUpReconcile);
        assert!(!rig.session.is_recording(), "{keys:?}: verpasstes Loslassen hängt nicht");
        rig.step(Op::Press);
        assert!(rig.session.is_recording(), "{keys:?}: Taste lebt nach dem Abgleich");
        assert_eq!((rig.starts, rig.delivered), (2, 1));
    }
}

#[test]
fn reconcile_treats_a_press_stamped_one_tick_ahead_as_fresh() {
    // Hook-Zeitstempel und `GetTickCount` laufen leicht versetzt: ein Abgleich 1 ms „vor“ dem Druck darf nicht als
    // 49 Tage alt gelten und ein noch gehaltenes Diktat beenden.
    for at in [1_000u32, 0, T0] {
        let mut key = TriggerKey::new(TriggerId::Primary, Chord::parse("f9").unwrap());
        let mut next = 0;
        key.feed(&KeyEvent::down("f9"), at, &mut next, None).unwrap();
        assert_eq!(key.reconcile(&|_| false, at.wrapping_sub(1)), vec![], "Druck bei {at}");
        assert_eq!(key.reconcile(&|_| false, at.wrapping_add(RECONCILE_GRACE_MS as u32 - 1)), vec![]);
        let healed = key.reconcile(&|_| false, at.wrapping_add(RECONCILE_GRACE_MS as u32));
        assert!(healed.len() == 1 && !healed[0].pressed && healed[0].recording_id == 1, "{healed:?}");
    }
}

#[test]
fn auto_is_the_default_and_tap_then_tap_delivers_once() {
    let mut rig = Rig::new(ActivationMode::default());
    assert_eq!(rig.engine.mode(), ActivationMode::Auto);
    rig.step(Op::Press);
    rig.step(Op::RepeatPress);
    rig.step(Op::Release(120));
    assert!(rig.session.is_recording(), "Antippen rastet ein: Hände frei");
    rig.step(Op::Idle(4_000));
    rig.step(Op::Tick);
    assert!(rig.session.is_recording(), "eingerastet: Abgleich stoppt nichts");
    rig.step(Op::Press);
    assert!(!rig.session.is_recording());
    rig.step(Op::Release(80));
    assert!(!rig.session.is_recording(), "Loslassen des Stopp-Tipps startet nichts");
    assert_eq!((rig.starts, rig.delivered), (1, 1));
}

#[test]
fn hold_over_an_elevated_window_never_hangs_and_the_next_press_works() {
    for after in [10u32, 400, 2_000] {
        let mut rig = Rig::new(ActivationMode::Hold);
        rig.step(Op::Press);
        rig.step(Op::Idle(after));
        rig.step(Op::MissedKeyUpReconcile);
        assert!(!rig.session.is_recording(), "nach {after} ms: Hänger");
        rig.step(Op::Idle(100));
        rig.step(Op::Press);
        assert!(rig.session.is_recording(), "nächster Druck startet sofort");
        rig.step(Op::Release(500));
        assert!(!rig.session.is_recording());
    }
}
