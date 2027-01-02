//! Zurückspielen der Zwischenablage nach dem Einfügen: Ist sie belegt, folgt genau ein zweiter Versuch. Reine Logik, läuft auf
//! jedem System; `win/os.rs` spielt damit zurück und protokolliert, was endgültig scheitert.

/// Meldung von `win/os.rs`, wenn eine andere App die Zwischenablage gerade offen hält
pub const BUSY: &str = "Die Zwischenablage ist von einer anderen App belegt.";

/// `restore` prüft selbst, ob dort noch Tells Text liegt (`Ok(false)`: inzwischen wurde etwas anderes kopiert). Nur `BUSY` wird
/// wiederholt: Bei jedem anderen Fehler ist die Zwischenablage womöglich schon geleert.
pub fn restore_with_retry(mut restore: impl FnMut() -> Result<bool, String>, wait: impl FnOnce()) -> Result<bool, String> {
    match restore() {
        Err(e) if e == BUSY => {
            wait();
            restore()
        }
        done => done,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Ergebnis, Zahl der Versuche, Zahl der Pausen
    fn run(answers: &[Result<bool, &str>]) -> (Result<bool, String>, usize, usize) {
        let (mut tries, mut waits) = (0, 0);
        let result = restore_with_retry(
            || {
                tries += 1;
                answers[tries - 1].map_err(String::from)
            },
            || waits += 1,
        );
        (result, tries, waits)
    }

    #[test]
    fn busy_clipboard_gets_exactly_one_more_try() {
        assert_eq!(run(&[Err(BUSY), Ok(true)]), (Ok(true), 2, 1));
        assert_eq!(run(&[Err(BUSY), Err(BUSY), Ok(true)]), (Err(BUSY.into()), 2, 1), "der Fehler kommt beim Aufrufer an");
    }

    #[test]
    fn everything_else_is_final() {
        assert_eq!(run(&[Ok(true)]), (Ok(true), 1, 0));
        assert_eq!(run(&[Ok(false)]), (Ok(false), 1, 0), "neue Kopie des Nutzers bleibt unangetastet");
        assert_eq!(run(&[Err("abgelehnt")]), (Err("abgelehnt".into()), 1, 0));
    }
}
