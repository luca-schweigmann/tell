//! Esc während genau einer Aufnahme. Alle Zeiten sind seit deren Beginn gemessen.
use std::time::Duration;

const THRESHOLD: Duration = Duration::from_secs(30);
pub const WINDOW: Duration = Duration::from_millis(2500);
pub const HINT: &str = "Nochmal Esc zum Abbrechen";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Escape {
    Down,
    Repeat,
    Up,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Action {
    Swallow,
    Arm,
    Cancel,
}

#[derive(Default)]
pub struct EscapeGuard {
    down: bool,
    first: Option<Duration>,
}

impl EscapeGuard {
    pub fn remaining(&self, elapsed: Duration) -> Option<Duration> {
        WINDOW.checked_sub(elapsed.checked_sub(self.first?)?)
    }

    pub fn feed(&mut self, edge: Escape, elapsed: Duration) -> Action {
        let held = self.down;
        self.down = edge != Escape::Up;
        if held || edge != Escape::Down {
            return Action::Swallow;
        }
        if elapsed < THRESHOLD || self.remaining(elapsed).is_some() {
            self.first = None;
            return Action::Cancel;
        }
        self.first = Some(elapsed);
        Action::Arm
    }
}
