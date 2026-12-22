//! Modellbasierter Test der Pille: „Dinge hängen und gehen nicht weg“ darf es nicht geben.
//!
//! Zufallsfolgen (50 feste Seeds × 100 Übergänge) aus Aufnahme, Einrasten, Esc-Bestätigung, Audio, Zustell- und Nachhol-Guards,
//! Treffer, Hinweisen (auch mit Handlung und beliebiger, auch unendlicher Dauer), Vorschau, Klicken, Klick auf den Knopf der
//! Handlung, Maus über der Pille, Ziehen, verlorenem Loslassen, Fokus-/Capture-Verlust und vergehender Zeit treiben genau die
//! Übergänge, die `win::ui` aufruft (`hud::PillModel`, `hud::PillPresence`). Die Klebeschicht `World::frame` bildet
//! `ui::frame`, `end_drag` und den Win32-Takt nach: ein `change()` zeichnet sofort, sonst zeichnet nur der laufende Timer.
//!
//! Invarianten nach jedem Schritt:
//! - Sichtbare Pille ⇒ Takt läuft (sonst bliebe sie eingefroren stehen).
//! - Unsichtbare Pille ohne Takt ⇒ allein durch Zeit wird nichts sichtbar (sonst fehlte z. B. „Wandle um …“).
//! - Zähler = lebende Guards (Zustellung und Nachholen getrennt, symmetrisch).
//! - Während der Aufnahme zeigt die Pille die Aufnahme; „Wandle um …“ nur bei laufender Zustellung.
//! - Ein Klick ohne Ziehen schließt alles außer einer Aufnahme, auch mit Mauszittern unter der Zieh-Schwelle.
//! - Capture-Verlust ohne Loslassen (Alt+Tab, UAC) klickt nichts weg.
//! - Ein Hinweis mit Handlung steht nie länger als `NOTICE_MAX` (auch bei `ttl` = 999, ∞ oder NaN).
//! - Solange die Maus über der ruhenden Pille steht, läuft ein Hinweis nicht ab.
//! - Das Schloss steht genau dann, wenn die laufende Aufnahme eingerastet ist.
//! - Ein Klick auf den Knopf liefert genau die gezeigte Handlung, einmal, und schließt den Hinweis.
//! - Druck auf den Knopf und Loslassen sind zwei Schritte: es löst nur aus, wenn beim Loslassen über dem Knopf noch dieselbe
//!   Handlung steht wie beim Druck (ein neuer Hinweis dazwischen löst nichts aus und bleibt stehen).
//!
//! Lebendigkeit aus JEDEM erreichten Zustand: Aufnahme endet, die Maustaste ist oben (auch ohne `WM_LBUTTONUP`), die Maus
//! verlässt die Pille. Dann ist
//! die Pille nach `PILL_HIDE_DEADLINE` verschwunden, ihr Takt steht und kein Ziehen hängt, einmal mit noch lebenden Guards
//! (hängende Zustellung) und einmal nach dem Fallen aller Guards.
//!
//! Mutationsbeweis: `tests/pill_stuck_mbt_mutations.sh` baut gezielte Fehler ein und erwartet rot, danach wieder grün.

use tell_win::hud::{
    drag_threshold, DragGesture, DragOutcome, NoticeKind, PillAction, PillModel, PillPresence, PillStep, NOTICE_MAX, PILL_FRAME, PILL_HIDE_DEADLINE, PROCESSING_GATE,
    PROCESSING_MOVED_ON, PROCESSING_PILL_MAX,
};
use tell_win::hud_render::PillContent;

const SEEDS: u64 = 50;
const STEPS: usize = 100;
/// Im Lebendigkeitslauf darf der Takt gröber sein: Windows-Timer kommen ohnehin verspätet, die Zusage hängt nicht am Raster
const LIVENESS_FRAME: f64 = 0.25;
/// Zieh-Schwelle bei 100 % Skalierung und der Windows-Vorgabe `SM_CXDRAG` = 4 px
const THRESHOLD: f32 = 4.0;

/// SplitMix64: deterministisch, ohne Abhängigkeit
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
    fn unit(&mut self) -> f64 {
        (self.next() >> 11) as f64 / (1u64 << 53) as f64
    }
}

#[derive(Debug, Clone, Copy)]
enum Action {
    StartRecording,
    StopRecording,
    ArmCancel,
    PushAudio { loud: bool },
    BusyBegin,
    BusyEnd,
    RecoverBegin,
    RecoverEnd,
    DeliverHit,
    NotifyInfo { len: usize },
    NotifyWarn { len: usize },
    /// Hinweis mit Handlung und beliebiger Dauer (auch negativ, riesig, ∞ oder NaN)
    NotifyAction { ttl: f64 },
    /// Klick auf den Knopf der Handlung (kein Ziehen)
    ActionClick,
    /// Hinweis mit einer anderen Handlung („Erneut senden“), verdrängt den vorigen
    NotifyRetry { ttl: f64 },
    /// `WM_LBUTTONDOWN` auf dem Knopf: merkt die gezeigte Handlung
    ActionPress,
    /// `WM_LBUTTONUP` nach dem Druck, über dem Knopf oder daneben
    ActionRelease { over: bool },
    /// Druck, optional ein neuer Hinweis dazwischen, Loslassen
    PressSwapRelease { swap: bool, over: bool },
    /// Maus über die Pille oder weg
    Hover { on: bool },
    /// Aufnahme rastet freihändig ein oder aus
    Latch { on: bool },
    Preview,
    MouseDown,
    /// Maus steht `dist` px vom Startpunkt (unter oder über der Zieh-Schwelle)
    MouseMove { dist: i32 },
    MouseUp,
    /// Maustaste physisch oben, aber `WM_LBUTTONUP` geht verloren (Sperrbildschirm, UAC, Touch)
    LoseButtonUp,
    /// `WM_CAPTURECHANGED`: ein anderes Fenster nimmt die Maus (Fokusverlust, Alt+Tab, Kontextmenü)
    CaptureLost,
    /// Klick ohne Ziehen auf die Pille, mit `jitter` px Zittern (immer unter der Schwelle)
    Dismiss { jitter: i32 },
    AdvanceTime { dt: f64 },
}

const TTLS: [f64; 9] = [-1.0, 0.0, 2.0, NOTICE_MAX, 999.0, f64::INFINITY, f64::NAN, f64::NEG_INFINITY, 1e300];

fn random_action(rng: &mut Rng) -> Action {
    match rng.below(27) {
        23 => Action::NotifyRetry { ttl: TTLS[rng.below(TTLS.len() as u64) as usize] },
        24 => Action::ActionPress,
        25 => Action::ActionRelease { over: rng.below(4) > 0 },
        26 => Action::PressSwapRelease { swap: rng.below(2) == 0, over: rng.below(4) > 0 },
        19 => Action::NotifyAction { ttl: TTLS[rng.below(TTLS.len() as u64) as usize] },
        20 => Action::ActionClick,
        21 => Action::Hover { on: rng.below(2) == 0 },
        22 => Action::Latch { on: rng.below(3) > 0 },
        0 => Action::StartRecording,
        1 => Action::StopRecording,
        2 => Action::ArmCancel,
        3 => Action::PushAudio { loud: rng.below(3) > 0 },
        4 => Action::BusyBegin,
        5 => Action::BusyEnd,
        6 => Action::RecoverBegin,
        7 => Action::RecoverEnd,
        8 => Action::DeliverHit,
        9 => Action::NotifyInfo { len: 1 + rng.below(200) as usize },
        10 => Action::NotifyWarn { len: 1 + rng.below(200) as usize },
        11 => Action::Preview,
        12 => Action::MouseDown,
        13 => Action::MouseMove { dist: rng.below(12) as i32 },
        14 => Action::MouseUp,
        15 => Action::LoseButtonUp,
        16 => Action::CaptureLost,
        17 => Action::Dismiss { jitter: rng.below(THRESHOLD as u64) as i32 },
        _ => {
            // meist kurze Schritte im Bildtakt, manchmal lange Pausen bis über die Verarbeitungsgrenze hinaus
            let dt = match rng.below(6) {
                0 => PILL_FRAME * rng.unit(),
                1 | 2 => 0.05 + rng.unit() * 0.5,
                3 => 1.0 + rng.unit() * 4.0,
                4 => 5.0 + rng.unit() * 20.0,
                _ => PROCESSING_PILL_MAX * (0.5 + rng.unit()),
            };
            Action::AdvanceTime { dt }
        }
    }
}

#[derive(Debug, Clone)]
struct Drag {
    gesture: DragGesture,
}

/// Die Pille samt Win32-Klebeschicht, mit virtueller Uhr
#[derive(Clone)]
struct World {
    t: f64,
    model: PillModel,
    presence: PillPresence<Drag>,
    /// `SetTimer` aktiv
    timer: bool,
    /// physische (primäre) Maustaste
    button: bool,
    capture: bool,
    busy_guards: usize,
    recovery_guards: usize,
    /// Der letzte Übergang war ein Klick ohne Ziehen, der die Pille getroffen hat
    clicked: bool,
    /// Der letzte Übergang war ein Capture-Verlust: davor gezeigter Inhalt (ohne Zeitfortschritt)
    capture_lost_before: Option<Option<PillContent>>,
    /// Maus über dem Fenster der Pille
    pointer_over: bool,
    /// erwartetes Einrasten der laufenden Aufnahme
    latched: bool,
    /// Der letzte Übergang war ein Klick auf den Knopf: gezeigte Handlung davor und was die Pille gemeldet hat
    action_click: Option<(Option<PillAction>, Option<PillAction>)>,
    /// Der letzte Übergang ließ Zeit vergehen, während die Maus über der ruhenden Pille mit Hinweis stand
    hover_hold: bool,
    /// `Pill::action_press`: Id der Handlung, auf deren Knopf die Maustaste gedrückt wurde
    action_pressed: Option<String>,
    /// Der letzte Übergang ließ den Knopf los: gedrückte Id, beim Loslassen gezeigte Handlung, über dem Knopf, gemeldet
    action_release: Option<(String, Option<PillAction>, bool, Option<PillAction>)>,
}

impl World {
    fn new() -> Self {
        Self {
            t: 1000.0,
            model: PillModel::default(),
            presence: PillPresence::default(),
            timer: false,
            button: false,
            capture: false,
            busy_guards: 0,
            recovery_guards: 0,
            clicked: false,
            capture_lost_before: None,
            pointer_over: false,
            latched: false,
            action_click: None,
            hover_hold: false,
            action_pressed: None,
            action_release: None,
        }
    }

    fn shown_action(&self) -> Option<PillAction> {
        match self.model.clone().desired(self.t) {
            Some(PillContent::Action { action, .. }) if self.presence.shown() && !self.presence.popping() => Some(action),
            _ => None,
        }
    }

    /// `ui::frame`: verlorenes Loslassen beenden, Inhalt holen, Schritt der Sichtbarkeit, Takt setzen oder töten
    fn frame(&mut self) {
        if self.presence.drag_orphaned(self.button) {
            self.end_drag(true);
            return;
        }
        // `ui::frame`: Druck auf den Knopf ohne Loslassen-Nachricht endet still (`release_action(false)`)
        if self.action_pressed.is_some() && !self.button {
            self.action_pressed = None;
            self.capture = false;
        }
        let content = self.model.desired(self.t);
        let step = self.presence.step(content, self.t, self.model.needs_clock(), || false);
        self.timer = step.clock();
        // `ui::frame`: Hover gilt nur über der ruhenden, sichtbaren Kapsel; beim Ausblenden ist er vorbei
        match step {
            PillStep::Draw { popping, .. } => self.model.set_hover(self.pointer_over && !popping, self.t),
            PillStep::Hidden { hide: true, .. } => {
                self.action_pressed = None;
                self.model.set_hover(false, self.t);
            }
            PillStep::Hidden { .. } => {}
        }
    }

    /// `ui::end_drag`: ein Klick ohne Ziehen schließt, was die Pille zeigt; Capture-Verlust ohne Loslassen verwirft still
    fn end_drag(&mut self, released: bool) {
        if let Some(d) = self.presence.take_drag() {
            if d.gesture.finish(released) == DragOutcome::Click {
                self.model.dismiss();
            }
        }
        self.capture = false;
        self.frame();
    }

    /// Zeit vergeht; gezeichnet wird nur, solange der Timer läuft
    fn advance(&mut self, dt: f64, frame: f64) {
        let end = self.t + dt;
        while self.timer && self.t + frame <= end {
            self.t += frame;
            self.frame();
        }
        self.t = end;
    }

    fn apply(&mut self, a: Action) {
        let now = self.t;
        self.clicked = false;
        self.capture_lost_before = None;
        self.action_click = None;
        self.action_release = None;
        self.hover_hold = false;
        match a {
            Action::NotifyRetry { ttl } => {
                self.model.notify_action("Nicht gesendet", NoticeKind::Warning, PillAction { id: "retry".into(), label: "Erneut senden".into() }, ttl, now);
            }
            Action::ActionPress => {
                // `ui::begin_drag`: nur über dem Knopf der ruhenden Pille, nicht während eines laufenden Drucks
                let Some(shown) = self.shown_action().filter(|_| !self.capture) else { return };
                self.button = true;
                self.capture = true;
                self.action_pressed = Some(shown.id);
            }
            Action::ActionRelease { over } => {
                // `WM_LBUTTONUP` → `release_action(true)`, sonst wie ein gewöhnliches Loslassen
                let Some(pressed) = self.action_pressed.take() else { return self.apply(Action::MouseUp) };
                self.button = false;
                self.capture = false;
                let shown = self.shown_action();
                let fired = if over { self.model.take_pressed_action(&pressed, now) } else { None };
                self.action_release = Some((pressed, shown, over, fired));
            }
            Action::PressSwapRelease { swap, over } => {
                self.apply(Action::ActionPress);
                if swap {
                    self.apply(Action::NotifyRetry { ttl: 5.0 });
                }
                self.apply(Action::ActionRelease { over });
                return;
            }
            Action::StartRecording => {
                if !self.model.recording() {
                    self.latched = false;
                }
                self.model.set_recording(true, now);
            }
            Action::StopRecording => {
                self.latched = false;
                self.model.set_recording(false, now);
            }
            Action::Latch { on } => {
                self.latched = on && self.model.recording();
                self.model.set_latched(on);
            }
            Action::NotifyAction { ttl } => {
                self.model.notify_action("Eingefügt", NoticeKind::Info, PillAction { id: "undo".into(), label: "Rückgängig".into() }, ttl, now);
            }
            Action::ActionClick => {
                // `ui::end_drag`: Druck und Loslassen auf dem Knopf (nur über der ruhenden Pille erreichbar), kein Ziehen
                let shown = self.shown_action();
                let fired = if shown.is_some() { self.model.take_action(now) } else { None };
                self.action_click = Some((shown, fired));
            }
            Action::Hover { on } => self.pointer_over = on,
            Action::ArmCancel => self.model.arm_cancel(2.0, now),
            Action::PushAudio { loud } => {
                // Audio weckt niemanden: der Takt holt sich den Pegel selbst
                self.model.push_audio(if loud { 0.2 } else { 0.0 }, if loud { 6000 } else { 0 }, now);
                return;
            }
            Action::BusyBegin => {
                self.busy_guards += 1;
                self.model.busy_begin(now);
            }
            Action::BusyEnd => {
                if self.busy_guards == 0 {
                    return;
                }
                self.busy_guards -= 1;
                self.model.busy_end();
            }
            Action::RecoverBegin => {
                self.recovery_guards += 1;
                self.model.recover_begin();
            }
            Action::RecoverEnd => {
                if self.recovery_guards == 0 {
                    return;
                }
                self.recovery_guards -= 1;
                self.model.recover_end();
            }
            Action::DeliverHit => self.model.delivered("Eingefügt", now),
            Action::NotifyInfo { len } => self.model.notify(&"i".repeat(len), NoticeKind::Info, now),
            Action::NotifyWarn { len } => self.model.notify(&"w".repeat(len), NoticeKind::Warning, now),
            Action::Preview => self.model.preview(now),
            Action::MouseDown => {
                self.button = true;
                // Klicks erreichen die Pille nur über der ruhenden Kapsel (sonst `WS_EX_TRANSPARENT`)
                if self.presence.shown() && !self.presence.popping() && !self.capture && self.presence.begin_drag(Drag { gesture: DragGesture::new((0, 0), drag_threshold(1.0, THRESHOLD as i32)) }) {
                    self.capture = true;
                }
            }
            Action::MouseMove { dist } => match self.presence.drag_mut() {
                Some(d) => {
                    d.gesture.track(dist, 0);
                }
                None => return,
            },
            Action::MouseUp => {
                // `WM_LBUTTONUP` geht zuerst an `release_action`; ohne Position zählt es als „neben dem Knopf“
                if self.action_pressed.is_some() {
                    return self.apply(Action::ActionRelease { over: false });
                }
                self.button = false;
                if self.capture {
                    self.end_drag(true);
                    return;
                }
            }
            Action::LoseButtonUp => {
                self.button = false;
                return;
            }
            Action::CaptureLost => {
                // `release_action(false)`: ein Druck auf den Knopf endet still
                if self.action_pressed.take().is_some() {
                    self.capture = false;
                } else if self.capture {
                    let unmoved = self.presence.drag_mut().is_some_and(|d| !d.gesture.moved());
                    let before = self.model.clone().desired(self.t);
                    self.end_drag(false);
                    if unmoved {
                        self.capture_lost_before = Some(before);
                    }
                    return;
                }
            }
            Action::Dismiss { jitter } => {
                let held = self.capture;
                self.apply(Action::MouseDown);
                if jitter > 0 {
                    self.apply(Action::MouseMove { dist: jitter });
                }
                // Nur ein neuer Druck auf die Pille ist ein Klick; ein schon laufendes Ziehen endet als Andocken
                let hit = !held && self.capture;
                self.apply(Action::MouseUp);
                self.clicked = hit;
                return;
            }
            Action::AdvanceTime { dt } => {
                // Ein offener Druck (auch mit verlorenem Loslassen) endet im Takt als Klick und darf den Hinweis schließen
                let hold = self.pointer_over && self.presence.shown() && !self.presence.popping() && !self.presence.dragging() && self.model.notice().is_some();
                self.advance(dt, PILL_FRAME);
                self.hover_hold = hold;
                return;
            }
        }
        // `change()` → `WM_REFRESH` → `frame`
        self.frame();
    }

    fn check_invariants(&self) -> Result<(), String> {
        if self.presence.shown() && !self.timer {
            return Err("Pille sichtbar, aber ihr Takt steht: sie bliebe eingefroren stehen".into());
        }
        if self.model.busy_count() != self.busy_guards {
            return Err(format!("Zustell-Zähler {} ≠ lebende Guards {}", self.model.busy_count(), self.busy_guards));
        }
        if self.model.recovering_count() != self.recovery_guards {
            return Err(format!("Nachhol-Zähler {} ≠ lebende Guards {}", self.model.recovering_count(), self.recovery_guards));
        }
        if self.model.is_busy() != (self.busy_guards + self.recovery_guards > 0) {
            return Err("Tray-Busy passt nicht zu den Guards".into());
        }
        let mut probe = self.model.clone();
        let now = probe.desired(self.t);
        if self.model.recording() && !matches!(now, Some(PillContent::Recording { .. })) {
            return Err("Aufnahme läuft, die Pille zeigt sie nicht".into());
        }
        if matches!(now, Some(PillContent::Processing { .. })) && self.busy_guards == 0 {
            return Err("„Wandle um …“ ohne laufende Zustellung".into());
        }
        if self.clicked && !self.model.recording() && now.is_some() {
            return Err(format!("Klick auf die Pille, aber {now:?} bleibt stehen"));
        }
        if let Some(before) = &self.capture_lost_before {
            if before.is_some() && !self.model.recording() && now.is_none() {
                return Err(format!("Capture-Verlust ohne Loslassen hat {before:?} weggeklickt"));
            }
        }
        if let Some(n) = self.model.notice() {
            if n.until.is_nan() || n.until - self.t > NOTICE_MAX + 1e-9 {
                return Err(format!("Hinweis steht noch {} s (mehr als NOTICE_MAX)", n.until - self.t));
            }
        }
        if self.hover_hold && self.model.notice().is_none() {
            return Err("Maus über der Pille, trotzdem ist der Hinweis abgelaufen".into());
        }
        let locked = matches!(now, Some(PillContent::Recording { locked: true, .. }));
        if matches!(now, Some(PillContent::Recording { .. })) && locked != self.latched {
            return Err(format!("Schloss {locked}, eingerastet {}", self.latched));
        }
        if let Some((shown, fired)) = &self.action_click {
            if shown != fired {
                return Err(format!("Knopf gedrückt: gezeigt {shown:?}, gemeldet {fired:?}"));
            }
            if fired.is_some() && (self.model.notice().is_some() || matches!(now, Some(PillContent::Action { .. }))) {
                return Err("Handlung ausgelöst, der Hinweis bleibt stehen".into());
            }
        }
        if let Some((pressed, shown, over, fired)) = &self.action_release {
            let expected = shown.clone().filter(|a| *over && a.id == *pressed);
            if *fired != expected {
                return Err(format!("Knopf {pressed} losgelassen (über dem Knopf: {over}): gezeigt {shown:?}, gemeldet {fired:?}"));
            }
            if fired.is_some() && (self.model.notice().is_some() || matches!(now, Some(PillContent::Action { .. }))) {
                return Err("Handlung beim Loslassen ausgelöst, der Hinweis bleibt stehen".into());
            }
            if fired.is_none() && shown.is_some() && self.model.notice().is_none() {
                return Err(format!("Loslassen ohne Auslösen hat {shown:?} geschlossen"));
            }
        }
        if !self.presence.shown() && !self.timer {
            for later in [PROCESSING_GATE + 0.01, 1.0, 10.0] {
                let mut probe = self.model.clone();
                if let Some(c) = probe.desired(self.t + later) {
                    return Err(format!("unsichtbar ohne Takt, aber nach {later} s wäre {c:?} fällig: niemand weckt die Pille"));
                }
            }
        }
        Ok(())
    }

    /// Aus diesem Zustand: Aufnahme endet, Maustaste ist oben (ohne Nachricht), optional fallen alle Guards. Danach muss die
    /// Pille spätestens nach `PILL_HIDE_DEADLINE` verschwunden sein und ihr Takt stehen.
    fn check_liveness(&self, drop_guards: bool) -> Result<(), String> {
        let mut w = self.clone();
        w.button = false;
        w.pointer_over = false;
        if w.model.recording() {
            w.apply(Action::StopRecording);
        }
        if drop_guards {
            while w.busy_guards > 0 {
                w.apply(Action::BusyEnd);
            }
            while w.recovery_guards > 0 {
                w.apply(Action::RecoverEnd);
            }
        }
        w.advance(PILL_HIDE_DEADLINE, LIVENESS_FRAME);
        if w.presence.shown() || w.timer || w.presence.dragging() {
            return Err(format!(
                "nach {PILL_HIDE_DEADLINE:.1} s (Guards {}): sichtbar={} Takt={} zieht={} Inhalt={:?}",
                if drop_guards { "gefallen" } else { "leben noch" },
                w.presence.shown(),
                w.timer,
                w.presence.dragging(),
                w.model.clone().desired(w.t)
            ));
        }
        Ok(())
    }
}

fn run_seed(seed: u64) -> Result<(), String> {
    let mut rng = Rng(seed.wrapping_mul(0x2545_F491_4F6C_DD1D) ^ 0xA5A5);
    let mut w = World::new();
    let mut trace: Vec<Action> = Vec::with_capacity(STEPS);
    for _ in 0..STEPS {
        let a = random_action(&mut rng);
        trace.push(a);
        w.apply(a);
        let verdict = w.check_invariants().and_then(|_| w.check_liveness(false)).and_then(|_| w.check_liveness(true));
        if let Err(e) = verdict {
            let tail: Vec<String> = trace.iter().rev().take(12).rev().map(|a| format!("{a:?}")).collect();
            return Err(format!("Seed {seed}, Schritt {}: {e}\n  letzte Übergänge: {}", trace.len(), tail.join(" → ")));
        }
    }
    Ok(())
}

#[test]
fn pill_never_sticks_across_50_seeds_x_100_transitions() {
    let failures: Vec<String> = (0..SEEDS).filter_map(|s| run_seed(s).err()).collect();
    assert!(failures.is_empty(), "{} von {SEEDS} Seeds rot:\n{}", failures.len(), failures.join("\n"));
}

// MARK: Gezielte Fälle aus dem Audit (gleiche Klebeschicht, feste Folge)

fn settle(w: &mut World) {
    w.advance(PILL_HIDE_DEADLINE, PILL_FRAME);
}

#[test]
fn lost_button_up_during_drag_does_not_pin_the_pill() {
    let mut w = World::new();
    w.apply(Action::NotifyInfo { len: 20 });
    w.apply(Action::AdvanceTime { dt: 0.5 });
    w.apply(Action::MouseDown);
    w.apply(Action::MouseMove { dist: 20 });
    assert!(w.presence.dragging());
    // Sperrbildschirm: kein WM_LBUTTONUP, kein WM_CAPTURECHANGED
    w.apply(Action::LoseButtonUp);
    w.apply(Action::AdvanceTime { dt: 1.0 });
    assert!(!w.presence.dragging(), "Ziehen endet am physischen Tastenzustand");
    settle(&mut w);
    assert!(!w.presence.shown() && !w.timer);
}

#[test]
fn hung_delivery_leaves_the_pill_after_the_cap_but_keeps_the_tray_busy() {
    let mut w = World::new();
    w.apply(Action::BusyBegin);
    w.apply(Action::AdvanceTime { dt: 2.0 });
    assert!(matches!(w.model.clone().desired(w.t), Some(PillContent::Processing { label: Some(_), .. })));
    w.apply(Action::AdvanceTime { dt: PROCESSING_PILL_MAX });
    assert_eq!(w.model.notice().map(|n| n.text.as_str()), Some(PROCESSING_MOVED_ON), "sagt, dass es weiterläuft");
    settle(&mut w);
    assert!(!w.presence.shown() && !w.timer, "kein ewiges „Wandle um …“");
    assert!(w.model.is_busy(), "Tray zeigt weiter die laufende Erkennung");
    // Das Ende der Zustellung bringt den Treffer wie gewohnt
    w.apply(Action::BusyEnd);
    w.apply(Action::DeliverHit);
    assert!(w.presence.shown());
    settle(&mut w);
    assert!(!w.presence.shown() && !w.timer);
}

#[test]
fn click_dismisses_notice_hit_preview_and_processing_but_never_a_recording() {
    for setup in [Action::NotifyWarn { len: 150 }, Action::DeliverHit, Action::Preview, Action::BusyBegin] {
        let mut w = World::new();
        w.apply(setup);
        // Treffer steht nur kurz (`HIT_HOLD`), der Rest lange genug für einen ruhigen Klick nach dem Auftauchen
        w.apply(Action::AdvanceTime { dt: if matches!(setup, Action::DeliverHit) { 0.3 } else { 1.5 } });
        assert!(w.presence.shown(), "{setup:?} sichtbar");
        w.apply(Action::Dismiss { jitter: 0 });
        w.apply(Action::AdvanceTime { dt: 1.0 });
        assert!(!w.presence.shown() && !w.timer, "{setup:?} per Klick weg");
    }
    let mut w = World::new();
    w.apply(Action::StartRecording);
    w.apply(Action::AdvanceTime { dt: 1.0 });
    w.apply(Action::Dismiss { jitter: 0 });
    w.apply(Action::AdvanceTime { dt: 1.0 });
    assert!(w.presence.shown() && w.model.recording(), "Aufnahme verwirft nur das ×");
}

#[test]
fn nested_recovery_guards_drop_symmetrically() {
    let mut m = PillModel::default();
    m.recover_begin();
    m.recover_begin();
    m.recover_end();
    assert!(m.is_busy(), "zweiter Nachhol-Lauf läuft noch");
    m.recover_end();
    m.recover_end();
    m.busy_end();
    assert!(!m.is_busy());
    assert_eq!((m.busy_count(), m.recovering_count()), (0, 0), "überzähliges Fallen läuft nie unter null");
}

#[test]
fn hidden_pill_keeps_its_clock_only_until_processing_appears() {
    let mut w = World::new();
    w.apply(Action::BusyBegin);
    assert!(!w.presence.shown() && w.timer, "unter 250 ms unsichtbar, Takt läuft für das Erscheinen");
    w.apply(Action::AdvanceTime { dt: PROCESSING_GATE + 0.1 });
    assert!(w.presence.shown());
    let mut p = PillPresence::<()>::default();
    assert_eq!(p.step(None, 0.0, false, || false), PillStep::Hidden { clock: false, hide: false });
}

#[test]
fn jitter_below_the_drag_threshold_stays_a_click_and_a_real_drag_docks() {
    let t = drag_threshold(1.0, 4);
    let mut g = DragGesture::new((100, 100), t);
    for (x, y) in [(101, 100), (102, 101), (103, 102), (101, 99)] {
        assert!(!g.track(x, y), "Zittern ({x}, {y}) ist kein Ziehen");
    }
    assert_eq!(g.finish(true), DragOutcome::Click, "1–3 px Zittern bleibt ein Klick");
    assert_eq!(g.finish(false), DragOutcome::Discard, "Capture-Verlust ohne Ziehen klickt nichts weg");
    assert!(g.track(104, 100), "ab der Schwelle wird gezogen");
    assert!(g.track(100, 100), "zurück zum Start bleibt Ziehen");
    assert_eq!(g.finish(true), DragOutcome::Dock);
    assert_eq!(g.finish(false), DragOutcome::Dock, "echtes Ziehen dockt auch bei Capture-Verlust an");
    // 150 % Skalierung: 4 dp = 6 px liegen über der Systemschwelle
    assert_eq!(drag_threshold(1.5, 4), 6.0);
    assert_eq!(drag_threshold(1.0, 10), 10.0);

    // In der Klebeschicht: Klick mit Zittern schließt den Hinweis, ein Zug darüber nicht
    let mut w = World::new();
    w.apply(Action::NotifyWarn { len: 150 });
    w.apply(Action::AdvanceTime { dt: 1.5 });
    w.apply(Action::Dismiss { jitter: 3 });
    w.apply(Action::AdvanceTime { dt: 1.0 });
    assert!(!w.presence.shown(), "Klick mit 3 px Zittern schließt die Warnung");
    let mut w = World::new();
    w.apply(Action::NotifyWarn { len: 150 });
    w.apply(Action::AdvanceTime { dt: 1.5 });
    w.apply(Action::MouseDown);
    w.apply(Action::MouseMove { dist: 4 });
    w.apply(Action::MouseUp);
    assert!(w.model.notice().is_some(), "Ziehen über die Schwelle dockt an und lässt die Warnung stehen");
}

#[test]
fn capture_lost_without_release_never_dismisses() {
    let mut w = World::new();
    w.apply(Action::NotifyWarn { len: 150 });
    w.apply(Action::AdvanceTime { dt: 1.5 });
    w.apply(Action::MouseDown);
    w.apply(Action::CaptureLost);
    assert!(!w.presence.dragging());
    assert!(w.model.notice().is_some(), "Alt+Tab während des Drucks schließt die Warnung nicht");
}

#[test]
fn processing_cap_never_overwrites_an_active_warning() {
    let mut m = PillModel::default();
    m.busy_begin(0.0);
    m.notify("Passwortfeld: nicht gespeichert", NoticeKind::Warning, PROCESSING_PILL_MAX - 1.0);
    let shown = m.desired(PROCESSING_PILL_MAX);
    assert!(matches!(shown, Some(PillContent::Warning { ref text }) if text == "Passwortfeld: nicht gespeichert"), "{shown:?}");
    assert!(!m.needs_clock(), "Verarbeitung ist trotzdem aus der Pille genommen");
    // Ohne stehenden Hinweis kommt die Info wie gewohnt
    let mut m = PillModel::default();
    m.busy_begin(0.0);
    assert!(matches!(m.desired(PROCESSING_PILL_MAX), Some(PillContent::Info { ref text }) if text == PROCESSING_MOVED_ON));
}

#[test]
fn endless_action_ttl_is_clamped_and_the_pill_still_leaves() {
    for ttl in [999.0, f64::INFINITY, f64::NAN] {
        let mut w = World::new();
        w.apply(Action::NotifyAction { ttl });
        w.check_invariants().unwrap();
        settle(&mut w);
        assert!(!w.presence.shown() && !w.timer, "ttl {ttl}: Pille bleibt nicht ewig stehen");
    }
}

#[test]
fn hover_holds_an_action_notice_and_the_button_fires_once() {
    let mut w = World::new();
    w.apply(Action::NotifyAction { ttl: 2.0 });
    w.apply(Action::AdvanceTime { dt: 0.5 });
    w.apply(Action::Hover { on: true });
    w.apply(Action::AdvanceTime { dt: 30.0 });
    assert!(w.presence.shown(), "Maus über der Pille: der Hinweis wartet");
    w.check_invariants().unwrap();
    w.apply(Action::ActionClick);
    w.check_invariants().unwrap();
    assert_eq!(w.action_click.clone().and_then(|(_, fired)| fired).map(|a| a.id).as_deref(), Some("undo"));
    w.apply(Action::ActionClick);
    assert_eq!(w.action_click.clone().map(|(_, fired)| fired), Some(None), "zweiter Klick löst nichts mehr aus");
    w.apply(Action::AdvanceTime { dt: 1.0 });
    assert!(!w.presence.shown());
    // Maus geht weg: nach der Nachfrist verschwindet der Hinweis von selbst
    let mut w = World::new();
    w.apply(Action::NotifyAction { ttl: 2.0 });
    w.apply(Action::AdvanceTime { dt: 0.5 });
    w.apply(Action::Hover { on: true });
    w.apply(Action::AdvanceTime { dt: 10.0 });
    w.apply(Action::Hover { on: false });
    w.apply(Action::AdvanceTime { dt: 2.0 });
    assert!(!w.presence.shown() && !w.timer);
}

#[test]
fn press_then_new_notice_then_release_fires_nothing_and_keeps_the_new_notice() {
    let mut w = World::new();
    w.apply(Action::NotifyAction { ttl: 5.0 });
    w.apply(Action::AdvanceTime { dt: 0.5 });
    w.apply(Action::ActionPress);
    assert_eq!(w.action_pressed.as_deref(), Some("undo"));
    // Während die Taste unten ist, verdrängt ein neuer Hinweis den gedrückten
    w.apply(Action::NotifyRetry { ttl: 5.0 });
    w.apply(Action::AdvanceTime { dt: 0.3 });
    w.apply(Action::ActionRelease { over: true });
    w.check_invariants().unwrap();
    let (_, shown, _, fired) = w.action_release.clone().expect("Loslassen aufgezeichnet");
    assert_eq!(shown.map(|a| a.id).as_deref(), Some("retry"));
    assert_eq!(fired, None, "„Erneut senden“ wurde nie gedrückt");
    assert!(w.model.notice().is_some(), "der neue Hinweis bleibt stehen");

    // Ohne Wechsel löst dasselbe Loslassen genau einmal aus
    let mut w = World::new();
    w.apply(Action::NotifyAction { ttl: 5.0 });
    w.apply(Action::AdvanceTime { dt: 0.5 });
    w.apply(Action::PressSwapRelease { swap: false, over: true });
    w.check_invariants().unwrap();
    assert_eq!(w.action_release.clone().and_then(|(_, _, _, f)| f).map(|a| a.id).as_deref(), Some("undo"));
    // Daneben losgelassen: nichts, der Hinweis bleibt
    let mut w = World::new();
    w.apply(Action::NotifyAction { ttl: 5.0 });
    w.apply(Action::AdvanceTime { dt: 0.5 });
    w.apply(Action::PressSwapRelease { swap: false, over: false });
    w.check_invariants().unwrap();
    assert!(w.model.notice().is_some());
}
