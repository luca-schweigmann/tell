//! Rettungskarte (wie `DictationRescue.swift`): Ein Diktat, das nicht im Zielfeld ankam, bleibt oben im Verlauf mit
//! „Kopieren“, „Einfügen“ und „×“ stehen, bis es eingefügt oder verworfen ist.
//!
//! Zustände: `Empty` → `Holding` (angeboten) → `Inserting` (ein Einfügen läuft, mit Ticket) → `Empty` (eingefügt) oder
//! zurück nach `Holding` (Einfügen scheiterte). Verwerfen führt aus jedem Zustand nach `Empty`. Ein Einfügen, das nie
//! zurückmeldet, fällt nach `INSERT_TIMEOUT_MS` von selbst nach `Holding` zurück: die Karte hängt nie. Die Frist läuft auf der
//! monotonen Uhr (`Instant`), ein Zeitabgleich des Rechners verkürzt oder verlängert sie nicht.

use crate::insert::{Blocked, Outcome};
use serde::Serialize;
use std::sync::Mutex;
use std::time::{Duration, Instant};

/// Längste Zeit, die ein Einfügen den Zustand `Inserting` halten darf
pub const INSERT_TIMEOUT_MS: u64 = 10_000;

/// Warum das Diktat nicht im Feld ankam (kurze Zeile auf der Karte)
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum RescueCause {
    Elevated,
    FocusChanged,
    NoTarget,
    InputRejected,
    FocusLostMidway,
    /// Weder Fenster noch Zwischenablage erreichbar
    NotDelivered,
    /// Teilaufnahme: Text wurde bewusst nicht blind getippt
    Partial,
}

impl RescueCause {
    /// Ursache aus dem Ausgang der Zustellung; `None`, wenn der Text angekommen ist oder bewusst nicht angeboten wird
    /// (Passwortfeld, nur abgelegt)
    pub fn from_outcome(o: Outcome) -> Option<Self> {
        match o {
            Outcome::Clipboard(b) => Some(match b {
                Blocked::Elevated => Self::Elevated,
                Blocked::FocusChanged => Self::FocusChanged,
                Blocked::NoTarget => Self::NoTarget,
                Blocked::InputRejected => Self::InputRejected,
                Blocked::FocusLostMidway => Self::FocusLostMidway,
            }),
            Outcome::Typed | Outcome::Pasted | Outcome::Stored { .. } | Outcome::PasswordField => None,
        }
    }

    pub fn detail(self) -> &'static str {
        match self {
            Self::Elevated => "Adminfenster",
            Self::FocusChanged => "Fenster gewechselt",
            Self::NoTarget => "Kein Textfeld",
            Self::InputRejected => "Eingabe blockiert",
            Self::FocusLostMidway => "Teilweise eingefügt",
            Self::NotDelivered => "Nicht eingefügt",
            Self::Partial => "Teilaufnahme",
        }
    }
}

/// Ein gerettetes Diktat
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Rescue {
    /// Aufnahme-ID (`rec-…`), leer bei Inkognito
    pub id: String,
    pub text: String,
    pub cause: RescueCause,
    pub at_ms: u64,
    /// Zielfenster der ursprünglichen Zustellung (für „Einfügen“ aus dem Verlauf)
    #[serde(skip)]
    pub target: Option<isize>,
}

/// Ausweis eines laufenden Einfügens; nur das jüngste darf es abschließen
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Ticket(u64);

/// Eine angebotene Karte mit ihrer laufenden Nummer
#[derive(Debug, Clone, PartialEq, Eq)]
struct Card {
    rescue: Rescue,
    nr: u64,
}

impl Card {
    /// Eindeutiger Name dieser Karte. Aufnahme-ID und Zeit allein genügen nicht: Bei Inkognito ist die ID leer, und zwei
    /// Karten können in dieselbe Millisekunde fallen.
    fn name(&self) -> String {
        format!("{}-{}-{}", self.rescue.at_ms, self.nr, self.rescue.id)
    }
    fn view(&self, inserting: bool) -> RescueView {
        RescueView { card_id: self.name(), detail: self.rescue.cause.detail(), rescue: self.rescue.clone(), inserting }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum State {
    Empty,
    Holding(Card),
    Inserting { card: Card, ticket: Ticket, since: Instant },
}

impl State {
    fn card(&self) -> Option<&Card> {
        match self {
            State::Empty => None,
            State::Holding(card) | State::Inserting { card, .. } => Some(card),
        }
    }
}

/// Was die Oberfläche sieht
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RescueView {
    /// Name der Karte, eindeutig je Angebot: „×“ und „Einfügen“ schicken ihn zurück, damit sie nie eine andere Karte treffen
    pub card_id: String,
    #[serde(flatten)]
    pub rescue: Rescue,
    pub detail: &'static str,
    pub inserting: bool,
}

/// Ausgang von `begin_insert`
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Begin {
    /// Einfügen darf starten; mit `finish_insert(ticket, …)` abschließen
    Go(Ticket, Rescue),
    /// Ein Einfügen läuft schon (Doppelklick, Taste und Knopf zugleich)
    Busy,
    /// Keine Karte
    Empty,
    /// Verlangt war eine andere Karte als die aktuelle
    Changed,
}

#[derive(Debug)]
pub struct RescueStore {
    /// Zustand und letzte vergebene Nummer (Karten und Tickets teilen sich den Zähler)
    inner: Mutex<(State, u64)>,
}

impl Default for RescueStore {
    fn default() -> Self {
        Self::new()
    }
}

impl RescueStore {
    pub fn new() -> Self {
        Self { inner: Mutex::new((State::Empty, 0)) }
    }

    fn with<T>(&self, f: impl FnOnce(&mut State, &mut u64) -> T) -> T {
        let mut g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let (state, next) = &mut *g;
        f(state, next)
    }

    /// Neues Rettungsdiktat anbieten; ersetzt ein älteres (auch ein laufendes Einfügen verliert sein Ticket)
    pub fn offer(&self, rescue: Rescue) {
        if rescue.text.trim().is_empty() {
            return;
        }
        self.with(|s, next| {
            *next += 1;
            *s = State::Holding(Card { rescue, nr: *next });
        });
    }

    pub fn view(&self, now: Instant) -> Option<RescueView> {
        self.tick(now);
        self.with(|s, _| s.card().map(|card| card.view(matches!(s, State::Inserting { .. }))))
    }

    /// Text für „Kopieren“; die Karte bleibt stehen
    pub fn text(&self) -> Option<String> {
        self.with(|s, _| s.card().map(|card| card.rescue.text.clone()))
    }

    pub fn begin_insert(&self, now: Instant) -> Begin {
        self.begin_insert_of(None, now)
    }

    /// Wie `begin_insert`; mit `only` ([`RescueView::card_id`]) startet nur genau diese Karte
    pub fn begin_insert_of(&self, only: Option<&str>, now: Instant) -> Begin {
        self.tick(now);
        self.with(|s, next| match std::mem::replace(s, State::Empty) {
            other if only.is_some_and(|id| other.card().map(Card::name).as_deref() != Some(id)) => {
                *s = other;
                Begin::Changed
            }
            State::Empty => Begin::Empty,
            busy @ State::Inserting { .. } => {
                *s = busy;
                Begin::Busy
            }
            State::Holding(card) => {
                *next += 1;
                let ticket = Ticket(*next);
                let rescue = card.rescue.clone();
                *s = State::Inserting { card, ticket, since: now };
                Begin::Go(ticket, rescue)
            }
        })
    }

    /// Einfügen abschließen: eingefügt → Karte weg, gescheitert → Karte wieder bereit. Ein veraltetes Ticket ändert nichts.
    pub fn finish_insert(&self, ticket: Ticket, inserted: bool) -> bool {
        self.with(|s, _| match s {
            State::Inserting { ticket: t, card, .. } if *t == ticket => {
                *s = if inserted { State::Empty } else { State::Holding(card.clone()) };
                true
            }
            _ => false,
        })
    }

    /// „×“: Karte weg, egal in welchem Zustand. true = es gab eine.
    pub fn dismiss(&self) -> bool {
        self.with(|s, _| !matches!(std::mem::replace(s, State::Empty), State::Empty))
    }

    /// „×“ auf genau dieser Karte; eine inzwischen neuere bleibt. true = sie war noch da.
    pub fn dismiss_card(&self, card_id: &str) -> bool {
        self.with(|s, _| {
            let hit = s.card().is_some_and(|card| card.name() == card_id);
            if hit {
                *s = State::Empty;
            }
            hit
        })
    }

    /// Die Aufnahme wurde aus dem Verlauf gelöscht: ihre Karte verschwindet mit
    pub fn forget(&self, id: &str) -> bool {
        self.with(|s, _| {
            let hit = !id.is_empty() && s.card().is_some_and(|card| card.rescue.id == id);
            if hit {
                *s = State::Empty;
            }
            hit
        })
    }

    /// Ein Einfügen ohne Rückmeldung nach `INSERT_TIMEOUT_MS` zurück nach `Holding`
    pub fn tick(&self, now: Instant) {
        self.with(|s, _| {
            if let State::Inserting { card, since, .. } = s {
                if now.saturating_duration_since(*since) >= Duration::from_millis(INSERT_TIMEOUT_MS) {
                    *s = State::Holding(card.clone());
                }
            }
        })
    }

    /// Läuft gerade ein Einfügen (für Invarianten-Prüfungen)?
    pub fn inserting_since(&self) -> Option<Instant> {
        self.with(|s, _| match s {
            State::Inserting { since, .. } => Some(*since),
            _ => None,
        })
    }
}

/// Uhrzeit, nur als Zeitstempel. Dauern nie daraus rechnen: Der Zeitabgleich stellt sie vor und zurück.
pub fn now_ms() -> u64 {
    let ms = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_millis() as u64).unwrap_or(0);
    #[cfg(test)]
    let ms = ms.saturating_add_signed(WALL_CLOCK_SKEW.get());
    ms
}

#[cfg(test)]
thread_local! {
    static WALL_CLOCK_SKEW: std::cell::Cell<i64> = const { std::cell::Cell::new(0) };
}

/// Für Tests: Rechneruhr dieses Threads verstellen
#[cfg(test)]
pub(crate) fn set_wall_clock_skew(ms: i64) {
    WALL_CLOCK_SKEW.set(ms);
}

#[cfg(test)]
mod tests {
    use super::*;

    fn r(text: &str) -> Rescue {
        Rescue { id: "rec-1".into(), text: text.into(), cause: RescueCause::NoTarget, at_ms: 1, target: None }
    }

    /// Zwei Inkognito-Karten: beide ohne Aufnahme-ID, sogar mit gleichem Text
    #[test]
    fn a_click_on_an_old_card_never_touches_the_newer_one() {
        let (s, t0) = (RescueStore::new(), Instant::now());
        let at = |ms: u64| t0 + Duration::from_millis(ms);
        let card = |at_ms| Rescue { id: String::new(), at_ms, ..r("Hallo") };
        s.offer(card(1));
        let old = s.view(at(1)).unwrap().card_id;
        s.offer(card(2));
        let new = s.view(at(2)).unwrap().card_id;
        assert_ne!(old, new);
        assert!(!s.dismiss_card(&old));
        assert_eq!(s.begin_insert_of(Some(&old), at(2)), Begin::Changed);
        assert_eq!(s.view(at(2)).map(|v| (v.card_id, v.inserting)), Some((new.clone(), false)));
        assert!(matches!(s.begin_insert_of(Some(&new), at(2)), Begin::Go(..)));
        assert!(!s.dismiss_card(&old), "auch nicht während des Einfügens");
        assert!(s.dismiss_card(&new) && s.view(at(2)).is_none());
        assert_eq!(s.begin_insert_of(Some(&new), at(2)), Begin::Changed, "verschwunden ist nicht dasselbe wie nie da");
    }

    /// Beide in derselben Millisekunde, ohne Aufnahme-ID, mit gleichem Text: trotzdem zwei Karten
    #[test]
    fn cards_of_the_same_millisecond_have_different_names() {
        let (s, t0) = (RescueStore::new(), Instant::now());
        let at = |ms: u64| t0 + Duration::from_millis(ms);
        let card = Rescue { id: String::new(), at_ms: 7, ..r("Hallo") };
        s.offer(card.clone());
        let old = s.view(at(1)).unwrap().card_id;
        assert_eq!(s.view(at(1)).unwrap().card_id, old, "eine Karte behält ihren Namen");
        s.offer(card);
        assert_ne!(s.view(at(1)).unwrap().card_id, old);
        assert!(!s.dismiss_card(&old), "das × der alten trifft die neue nicht");
        assert_eq!(s.begin_insert_of(Some(&old), at(1)), Begin::Changed);
    }

    #[test]
    fn lifecycle_insert_dismiss_and_timeout() {
        let (s, t0) = (RescueStore::new(), Instant::now());
        let at = |ms: u64| t0 + Duration::from_millis(ms);
        assert_eq!(s.begin_insert(at(0)), Begin::Empty);
        s.offer(r("Hallo"));
        assert_eq!(s.view(at(0)).unwrap().detail, "Kein Textfeld");
        let Begin::Go(t, _) = s.begin_insert(at(0)) else { panic!("muss starten") };
        assert_eq!(s.begin_insert(at(1)), Begin::Busy, "kein zweites Einfügen gleichzeitig");
        assert!(s.finish_insert(t, false));
        assert!(s.view(at(2)).is_some_and(|v| !v.inserting), "gescheitert: Karte bleibt");
        let Begin::Go(t2, _) = s.begin_insert(at(3)) else { panic!() };
        assert!(!s.finish_insert(t, true), "altes Ticket zählt nicht");
        assert!(s.finish_insert(t2, true));
        assert!(s.view(at(4)).is_none(), "eingefügt: Karte weg");
        s.offer(r("Zwei"));
        let Begin::Go(..) = s.begin_insert(at(10)) else { panic!() };
        assert!(s.view(at(10 + INSERT_TIMEOUT_MS)).is_some_and(|v| !v.inserting), "hängt nie");
        assert!(s.dismiss());
        assert!(s.view(at(0)).is_none() && !s.dismiss());
        s.offer(r("   "));
        assert!(s.view(at(0)).is_none(), "leerer Text wird nie angeboten");
    }
}
