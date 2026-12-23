//! Rettungskarte (wie `DictationRescue.swift`): Ein Diktat, das nicht im Zielfeld ankam, bleibt oben im Verlauf mit
//! „Kopieren“, „Einfügen“ und „×“ stehen, bis es eingefügt oder verworfen ist.
//!
//! Zustände: `Empty` → `Holding` (angeboten) → `Inserting` (ein Einfügen läuft, mit Ticket) → `Empty` (eingefügt) oder
//! zurück nach `Holding` (Einfügen scheiterte). Verwerfen führt aus jedem Zustand nach `Empty`. Ein Einfügen, das nie
//! zurückmeldet, fällt nach `INSERT_TIMEOUT_MS` von selbst nach `Holding` zurück: die Karte hängt nie.

use crate::insert::{Blocked, Outcome};
use serde::Serialize;
use std::sync::Mutex;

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

impl Rescue {
    /// Eindeutiger Name dieser Karte. Die Aufnahme-ID allein genügt nicht: bei Inkognito ist sie leer.
    pub fn card_id(&self) -> String {
        format!("{}-{}", self.at_ms, self.id)
    }
}

/// Ausweis eines laufenden Einfügens; nur das jüngste darf es abschließen
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Ticket(u64);

#[derive(Debug, Clone, PartialEq, Eq)]
enum State {
    Empty,
    Holding(Rescue),
    Inserting { rescue: Rescue, ticket: Ticket, since_ms: u64 },
}

impl State {
    fn card(&self) -> Option<&Rescue> {
        match self {
            State::Empty => None,
            State::Holding(r) | State::Inserting { rescue: r, .. } => Some(r),
        }
    }
}

/// Was die Oberfläche sieht
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RescueView {
    /// [`Rescue::card_id`]: „×“ und „Einfügen“ schicken ihn zurück, damit sie nie eine andere Karte treffen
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
        self.with(|s, _| *s = State::Holding(rescue));
    }

    pub fn view(&self, now_ms: u64) -> Option<RescueView> {
        self.tick(now_ms);
        self.with(|s, _| match s {
            State::Empty => None,
            State::Holding(r) => Some(RescueView { card_id: r.card_id(), detail: r.cause.detail(), rescue: r.clone(), inserting: false }),
            State::Inserting { rescue, .. } => Some(RescueView { card_id: rescue.card_id(), detail: rescue.cause.detail(), rescue: rescue.clone(), inserting: true }),
        })
    }

    /// Text für „Kopieren“; die Karte bleibt stehen
    pub fn text(&self) -> Option<String> {
        self.with(|s, _| match s {
            State::Empty => None,
            State::Holding(r) | State::Inserting { rescue: r, .. } => Some(r.text.clone()),
        })
    }

    pub fn begin_insert(&self, now_ms: u64) -> Begin {
        self.begin_insert_of(None, now_ms)
    }

    /// Wie `begin_insert`; mit `only` ([`Rescue::card_id`]) startet nur genau diese Karte
    pub fn begin_insert_of(&self, only: Option<&str>, now_ms: u64) -> Begin {
        self.tick(now_ms);
        self.with(|s, next| match std::mem::replace(s, State::Empty) {
            other if only.is_some_and(|id| other.card().map(Rescue::card_id).as_deref() != Some(id)) => {
                *s = other;
                Begin::Changed
            }
            State::Empty => Begin::Empty,
            busy @ State::Inserting { .. } => {
                *s = busy;
                Begin::Busy
            }
            State::Holding(rescue) => {
                *next += 1;
                let ticket = Ticket(*next);
                *s = State::Inserting { rescue: rescue.clone(), ticket, since_ms: now_ms };
                Begin::Go(ticket, rescue)
            }
        })
    }

    /// Einfügen abschließen: eingefügt → Karte weg, gescheitert → Karte wieder bereit. Ein veraltetes Ticket ändert nichts.
    pub fn finish_insert(&self, ticket: Ticket, inserted: bool) -> bool {
        self.with(|s, _| match s {
            State::Inserting { ticket: t, rescue, .. } if *t == ticket => {
                *s = if inserted { State::Empty } else { State::Holding(rescue.clone()) };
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
            let hit = s.card().is_some_and(|r| r.card_id() == card_id);
            if hit {
                *s = State::Empty;
            }
            hit
        })
    }

    /// Die Aufnahme wurde aus dem Verlauf gelöscht: ihre Karte verschwindet mit
    pub fn forget(&self, id: &str) -> bool {
        self.with(|s, _| {
            let hit = match s {
                State::Holding(r) | State::Inserting { rescue: r, .. } => r.id == id && !id.is_empty(),
                State::Empty => false,
            };
            if hit {
                *s = State::Empty;
            }
            hit
        })
    }

    /// Ein Einfügen ohne Rückmeldung nach `INSERT_TIMEOUT_MS` zurück nach `Holding`
    pub fn tick(&self, now_ms: u64) {
        self.with(|s, _| {
            if let State::Inserting { rescue, since_ms, .. } = s {
                if now_ms.saturating_sub(*since_ms) >= INSERT_TIMEOUT_MS {
                    *s = State::Holding(rescue.clone());
                }
            }
        })
    }

    /// Läuft gerade ein Einfügen (für Invarianten-Prüfungen)?
    pub fn inserting_since(&self) -> Option<u64> {
        self.with(|s, _| match s {
            State::Inserting { since_ms, .. } => Some(*since_ms),
            _ => None,
        })
    }
}

pub fn now_ms() -> u64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_millis() as u64).unwrap_or(0)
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
        let s = RescueStore::new();
        let card = |at_ms| Rescue { id: String::new(), at_ms, ..r("Hallo") };
        s.offer(card(1));
        let old = s.view(1).unwrap().card_id;
        s.offer(card(2));
        let new = s.view(2).unwrap().card_id;
        assert_ne!(old, new);
        assert!(!s.dismiss_card(&old));
        assert_eq!(s.begin_insert_of(Some(&old), 2), Begin::Changed);
        assert_eq!(s.view(2).map(|v| (v.card_id, v.inserting)), Some((new.clone(), false)));
        assert!(matches!(s.begin_insert_of(Some(&new), 2), Begin::Go(..)));
        assert!(!s.dismiss_card(&old), "auch nicht während des Einfügens");
        assert!(s.dismiss_card(&new) && s.view(2).is_none());
        assert_eq!(s.begin_insert_of(Some(&new), 2), Begin::Changed, "verschwunden ist nicht dasselbe wie nie da");
    }

    #[test]
    fn lifecycle_insert_dismiss_and_timeout() {
        let s = RescueStore::new();
        assert_eq!(s.begin_insert(0), Begin::Empty);
        s.offer(r("Hallo"));
        assert_eq!(s.view(0).unwrap().detail, "Kein Textfeld");
        let Begin::Go(t, _) = s.begin_insert(0) else { panic!("muss starten") };
        assert_eq!(s.begin_insert(1), Begin::Busy, "kein zweites Einfügen gleichzeitig");
        assert!(s.finish_insert(t, false));
        assert!(s.view(2).is_some_and(|v| !v.inserting), "gescheitert: Karte bleibt");
        let Begin::Go(t2, _) = s.begin_insert(3) else { panic!() };
        assert!(!s.finish_insert(t, true), "altes Ticket zählt nicht");
        assert!(s.finish_insert(t2, true));
        assert!(s.view(4).is_none(), "eingefügt: Karte weg");
        s.offer(r("Zwei"));
        let Begin::Go(..) = s.begin_insert(10) else { panic!() };
        assert!(s.view(10 + INSERT_TIMEOUT_MS).is_some_and(|v| !v.inserting), "hängt nie");
        assert!(s.dismiss());
        assert!(s.view(0).is_none() && !s.dismiss());
        s.offer(r("   "));
        assert!(s.view(0).is_none(), "leerer Text wird nie angeboten");
    }
}
