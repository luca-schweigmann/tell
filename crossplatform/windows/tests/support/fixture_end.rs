//! Ende der Browser-Fixtures: löscht den Datenordner erst, wenn kein Thread mehr hineinschreiben kann. Die offene Seite
//! fragt bis zuletzt weiter, und jede Anfrage legt eine gerade gelöschte `device-id` samt Ordner neu an: `TempDir` ließ ihn
//! so gelegentlich still liegen.

#![allow(dead_code)]

use tempfile::TempDir;

/// Beendet den ganzen Prozess, nur für eigenständige Fixture-Programme. `exec` beendet alle Threads, bevor `rm` läuft;
/// Prozessnummer und Ende bleiben für den Aufrufer dieselben.
#[cfg(unix)]
pub fn clean_up(dir: TempDir) {
    use std::os::unix::process::CommandExt;
    panic!("rm: {}", std::process::Command::new("rm").arg("-rf").arg(dir.keep()).exec());
}
#[cfg(not(unix))]
pub fn clean_up(_dir: TempDir) {}

/// Wie [`clean_up`] für ein Fixture, das als ignorierter Test `name` läuft. Laufen im selben Prozess womöglich andere Tests
/// (`cargo test -- --ignored`), räumt nur `TempDir` auf: `exec` bräche sie sonst still mit Exit 0 ab.
pub fn clean_up_test(dir: TempDir, name: &str) {
    if runs_alone(std::env::args().skip(1), name) {
        clean_up(dir);
    }
}

/// Nur der Aufruf der Browser-Tests zählt: `--exact` mit genau diesem Namen. Jedes unbekannte Argument heißt nein.
pub fn runs_alone(args: impl Iterator<Item = String>, name: &str) -> bool {
    let args: Vec<String> = args.collect();
    let has = |wanted: &str| args.iter().any(|a| a == wanted);
    has("--exact") && has(name) && args.iter().all(|a| a == name || ["--exact", "--ignored", "--nocapture", "--quiet"].contains(&a.as_str()))
}
