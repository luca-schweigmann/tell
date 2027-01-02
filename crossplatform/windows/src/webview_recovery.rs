//! Was das Tell-Fenster nach einem WebView2-Absturz tut. Reine Entscheidung, läuft auf jedem System; `win/app_window.rs`
//! hängt sie an `ProcessFailed` und `NavigationCompleted`.
//!
//! Ein Absturz bekommt höchstens einen automatischen Versuch. Der nächste ist erst frei, wenn die Seite danach wieder geladen
//! hat und `RETRY_WINDOW` vorbei ist: Eine Seite, die lädt und gleich wieder abstürzt, liefe sonst endlos im Kreis.

use std::time::{Duration, Instant};

pub const RETRY_WINDOW: Duration = Duration::from_secs(60);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Failure {
    /// Der ganze Browser-Prozess ist weg, der Controller ist unbrauchbar
    Browser,
    /// Der Prozess der Seite ist weg, das Fenster bliebe leer
    Renderer,
    /// Hilfsprozesse (GPU, Ton, Netz) startet WebView2 selbst neu; eine nur langsame Seite ist nicht abgestürzt
    Other,
}

impl Failure {
    /// Werte von `COREWEBVIEW2_PROCESS_FAILED_KIND`
    pub fn from_kind(kind: i32) -> Self {
        match kind {
            0 => Failure::Browser,
            1 => Failure::Renderer,
            _ => Failure::Other,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Action {
    Ignore,
    /// Seite im selben Fenster neu laden
    Reload,
    /// Fenster und Controller verwerfen und gleich neu aufbauen
    Rebuild,
    /// Nur verwerfen: Das nächste Öffnen baut neu auf, statt ein leeres Fenster zu zeigen
    Discard,
}

#[derive(Debug, Default)]
pub struct Recovery {
    attempt: Option<Instant>,
    loaded: bool,
}

impl Recovery {
    pub const fn new() -> Self {
        Recovery { attempt: None, loaded: false }
    }

    /// `showing`: Das Fenster ist gerade zu sehen. Ein geschlossenes springt nach einem Absturz nicht von selbst auf.
    pub fn failed(&mut self, failure: Failure, showing: bool, now: Instant) -> Action {
        let action = match failure {
            Failure::Other => return Action::Ignore,
            // Unsichtbar: nichts zu retten, und der eine Versuch bleibt für den Absturz, den jemand sieht
            Failure::Browser | Failure::Renderer if !showing => return Action::Discard,
            Failure::Browser => Action::Rebuild,
            Failure::Renderer => Action::Reload,
        };
        if self.attempt.is_some_and(|at| !self.loaded || now.saturating_duration_since(at) < RETRY_WINDOW) {
            return Action::Discard;
        }
        self.attempt = Some(now);
        self.loaded = false;
        action
    }

    /// Die Seite hat erfolgreich geladen
    pub fn loaded(&mut self) {
        self.loaded = true;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const LATER: Duration = Duration::from_secs(61);

    #[test]
    fn renderer_crash_reloads_once_then_stops() {
        let (mut r, t) = (Recovery::new(), Instant::now());
        r.loaded();
        assert_eq!(r.failed(Failure::Renderer, true, t), Action::Reload);
        assert_eq!(r.failed(Failure::Renderer, true, t + Duration::from_secs(1)), Action::Discard, "zweiter Absturz: keine Schleife");
        assert_eq!(r.failed(Failure::Renderer, true, t + LATER), Action::Discard, "ohne geladene Seite hilft auch Warten nicht");
    }

    #[test]
    fn browser_crash_rebuilds_a_visible_window_once() {
        let (mut r, t) = (Recovery::new(), Instant::now());
        assert_eq!(r.failed(Failure::Browser, true, t), Action::Rebuild);
        assert_eq!(r.failed(Failure::Browser, true, t), Action::Discard);
        assert_eq!(r.failed(Failure::Renderer, true, t), Action::Discard, "beide Arten teilen sich den einen Versuch");
    }

    #[test]
    fn hidden_window_is_discarded_and_keeps_the_attempt() {
        let (mut r, t) = (Recovery::new(), Instant::now());
        assert_eq!(r.failed(Failure::Browser, false, t), Action::Discard);
        assert_eq!(r.failed(Failure::Renderer, false, t), Action::Discard, "unsichtbar: nichts neu laden");
        assert_eq!(r.failed(Failure::Renderer, true, t), Action::Reload, "der Versuch ist noch frei, sobald das Fenster zu sehen ist");
    }

    #[test]
    fn successful_load_frees_the_attempt_after_the_window() {
        let (mut r, t) = (Recovery::new(), Instant::now());
        assert_eq!(r.failed(Failure::Renderer, true, t), Action::Reload);
        r.loaded();
        assert_eq!(r.failed(Failure::Renderer, true, t + LATER), Action::Reload, "nach erfolgreichem Laden wieder frei");
        assert_eq!(r.failed(Failure::Renderer, true, t + LATER * 2), Action::Discard, "der neue Versuch zählt wieder");
    }

    #[test]
    fn page_that_loads_and_crashes_again_does_not_loop() {
        let (mut r, t) = (Recovery::new(), Instant::now());
        let mut reloads = 0;
        for i in 0..50 {
            reloads += u32::from(r.failed(Failure::Renderer, true, t + Duration::from_secs(i)) == Action::Reload);
            r.loaded();
        }
        assert_eq!(reloads, 1);
    }

    #[test]
    fn only_dead_browser_and_page_count_as_crash() {
        assert_eq!(Failure::from_kind(0), Failure::Browser);
        assert_eq!(Failure::from_kind(1), Failure::Renderer);
        for kind in [-1, 2, 3, 4, 5, 6, 7, 8, 9, 10] {
            assert_eq!(Failure::from_kind(kind), Failure::Other, "{kind}");
        }
        let (mut r, t) = (Recovery::new(), Instant::now());
        assert_eq!(r.failed(Failure::Other, true, t), Action::Ignore);
        assert_eq!(r.failed(Failure::Renderer, true, t), Action::Reload, "Hilfsprozesse verbrauchen den Versuch nicht");
    }
}
