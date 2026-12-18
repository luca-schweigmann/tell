//! Zustand der Update-Suche, unabhängig von Windows. Die Suche (bis zu drei HTTPS-Anfragen und ein Paket von einigen hundert
//! MB) läuft in einem eigenen Thread; `POST /api/update/check` stößt sie nur an und antwortet sofort, die Oberfläche fragt
//! `GET /api/update/status` ab. So blockiert sie nie den seriellen RPC-Thread (Mikrofonpegel, Verlauf, Einstellungen).
//! Höchstens ein Lauf zur Zeit, egal ob Menüpunkt, Tages-Timer oder Oberfläche ihn anstößt.

use serde_json::{json, Value};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::sync::{Arc, Mutex, MutexGuard};

/// Ergebnis einer Suche
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Checked {
    /// Tell läuft nicht aus einem Velopack-Paket (z. B. direkt aus `target\`)
    NotPackaged,
    /// Aus dem Microsoft Store: dort kommen die Updates her, Tell lädt nie selbst eines
    Store,
    UpToDate(String),
    /// Diese Version liegt bereit und wird beim nächsten Start eingespielt
    Downloaded(String),
}

#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub enum State {
    #[default]
    Idle,
    Checking,
    Downloading { version: String, progress: u8 },
    Downloaded(String),
    UpToDate(String),
    NotPackaged,
    Store,
    /// Kurzer, bereinigter Hinweis für die Oberfläche (siehe `sanitize_detail`)
    Error(String),
}

impl State {
    pub fn busy(&self) -> bool {
        matches!(self, State::Checking | State::Downloading { .. })
    }
    pub fn json(&self) -> Value {
        match self {
            State::Idle => json!({"state": "idle"}),
            State::Checking => json!({"state": "checking"}),
            State::Downloading { version, progress } => json!({"state": "downloading", "version": version, "progress": progress}),
            State::Downloaded(v) => json!({"state": "downloaded", "version": v}),
            State::UpToDate(v) => json!({"state": "upToDate", "version": v}),
            State::NotPackaged => json!({"state": "notPackaged"}),
            State::Store => json!({"state": "store"}),
            State::Error(detail) => json!({"state": "error", "detail": detail}),
        }
    }
}

type Shared = Arc<Mutex<State>>;

fn lock(state: &Shared) -> MutexGuard<'_, State> {
    state.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// Meldet den Fortschritt eines laufenden Laufs; `none()` für Aufrufe ohne Oberfläche (`win-update`)
#[derive(Clone, Default)]
pub struct Reporter(Option<Shared>);

impl Reporter {
    pub fn none() -> Self {
        Self(None)
    }
    /// Das Paket wird jetzt geladen (Fortschritt 0 %)
    pub fn downloading(&self, version: &str) {
        if let Some(s) = &self.0 {
            *lock(s) = State::Downloading { version: version.to_string(), progress: 0 };
        }
    }
    /// Fortschritt in Prozent (Velopack meldet `i16`)
    pub fn progress(&self, percent: i16) {
        if let Some(s) = &self.0 {
            if let State::Downloading { progress, .. } = &mut *lock(s) {
                *progress = percent.clamp(0, 100) as u8;
            }
        }
    }
}

#[derive(Clone, Default)]
pub struct UpdateJob {
    state: Shared,
}

impl UpdateJob {
    pub fn new() -> Self {
        Self::default()
    }
    /// Fassung aus dem Microsoft Store: der Stand steht ohne Suche fest
    pub fn store() -> Self {
        Self { state: std::sync::Arc::new(std::sync::Mutex::new(State::Store)) }
    }
    pub fn state(&self) -> State {
        lock(&self.state).clone()
    }
    pub fn snapshot(&self) -> Value {
        self.state().json()
    }
    /// Startet `run` im Hintergrund, wenn gerade kein Lauf aktiv ist. `true` = gestartet, `false` = es läuft schon einer.
    /// Prüfung und Umschalten auf `Checking` geschehen unter derselben Sperre: zwei gleichzeitige Klicks starten nur einen Lauf.
    pub fn start<F>(&self, run: F) -> bool
    where
        F: FnOnce(&Reporter) -> Result<Checked, String> + Send + 'static,
    {
        {
            let mut state = lock(&self.state);
            if state.busy() {
                return false;
            }
            *state = State::Checking;
        }
        let shared = self.state.clone();
        let spawned = std::thread::Builder::new().name("tell-update".into()).spawn(move || {
            let reporter = Reporter(Some(shared.clone()));
            let outcome = catch_unwind(AssertUnwindSafe(|| run(&reporter))).unwrap_or_else(|_| Err("Interner Fehler bei der Update-Suche".into()));
            *lock(&shared) = match outcome {
                Ok(Checked::NotPackaged) => State::NotPackaged,
                Ok(Checked::Store) => State::Store,
                Ok(Checked::UpToDate(v)) => State::UpToDate(v),
                Ok(Checked::Downloaded(v)) => State::Downloaded(v),
                Err(e) => State::Error(sanitize_detail(&e)),
            };
        });
        if spawned.is_err() {
            *lock(&self.state) = State::Error("Die Update-Suche konnte nicht gestartet werden".into());
        }
        true
    }
}

/// Macht eine Fehlermeldung für die Oberfläche sicher: nur die erste Zeile, keine Pfade oder Adressen, keine langen
/// Zeichenfolgen, die wie Schlüssel oder Tokens aussehen, höchstens 160 Zeichen. Die ungekürzte Meldung steht in `tell.log`.
pub fn sanitize_detail(raw: &str) -> String {
    let line = raw.lines().next().unwrap_or("");
    let kept: Vec<&str> = line
        .split_whitespace()
        .filter(|word| {
            let w = word.trim_matches(|c: char| matches!(c, '"' | '\'' | '(' | ')' | '[' | ']' | '<' | '>' | ',' | ';'));
            let drive = w.len() >= 2 && w.as_bytes()[0].is_ascii_alphabetic() && w.as_bytes()[1] == b':';
            let token_like = w.len() >= 24 && w.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '+' | '=' | '%'));
            !(w.contains(['\\', '/']) || drive || token_like || w.contains("://") || (w.contains('?') && w.contains('=')))
        })
        .collect();
    let text = kept.join(" ");
    let text = text.trim().trim_end_matches([':', ' ']);
    if text.is_empty() {
        return "Unbekannter Fehler".into();
    }
    text.chars().take(160).collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::mpsc::{channel, Receiver, Sender};
    use std::time::{Duration, Instant};

    fn wait_until(job: &UpdateJob, done: impl Fn(&State) -> bool) -> State {
        let end = Instant::now() + Duration::from_secs(5);
        loop {
            let s = job.state();
            if done(&s) {
                return s;
            }
            assert!(Instant::now() < end, "Zeitüberschreitung im Test, Zustand: {s:?}");
            std::thread::sleep(Duration::from_millis(2));
        }
    }

    /// Lauf, der erst weitermacht, wenn der Test es erlaubt
    fn gated(result: Result<Checked, String>, with_download: bool) -> (Sender<()>, Receiver<()>, impl FnOnce(&Reporter) -> Result<Checked, String> + Send + 'static) {
        let (go_tx, go_rx) = channel::<()>();
        let (reached_tx, reached_rx) = channel::<()>();
        let run = move |r: &Reporter| {
            if with_download {
                r.downloading("9.9.9");
                r.progress(40);
                let _ = reached_tx.send(());
            }
            let _ = go_rx.recv();
            result
        };
        (go_tx, reached_rx, run)
    }

    #[test]
    fn idle_until_started_and_start_returns_at_once() {
        let job = UpdateJob::new();
        assert_eq!(job.snapshot(), json!({"state": "idle"}));
        let (go, _reached, run) = gated(Ok(Checked::UpToDate("5.5.6".into())), false);
        let t = Instant::now();
        assert!(job.start(run));
        assert!(t.elapsed() < Duration::from_millis(500), "start darf nicht auf die Suche warten");
        assert_eq!(job.snapshot(), json!({"state": "checking"}));
        go.send(()).unwrap();
        wait_until(&job, |s| !s.busy());
        assert_eq!(job.snapshot(), json!({"state": "upToDate", "version": "5.5.6"}));
    }

    #[test]
    fn checking_then_downloading_with_progress_then_downloaded() {
        let job = UpdateJob::new();
        let (go, reached, run) = gated(Ok(Checked::Downloaded("9.9.9".into())), true);
        assert!(job.start(run));
        reached.recv_timeout(Duration::from_secs(5)).unwrap();
        assert_eq!(job.snapshot(), json!({"state": "downloading", "version": "9.9.9", "progress": 40}));
        go.send(()).unwrap();
        wait_until(&job, |s| !s.busy());
        assert_eq!(job.snapshot(), json!({"state": "downloaded", "version": "9.9.9"}));
    }

    #[test]
    fn a_second_start_while_busy_does_not_start_another_run() {
        let job = UpdateJob::new();
        let (go, _reached, run) = gated(Ok(Checked::UpToDate("1.0.0".into())), false);
        assert!(job.start(run));
        let second_ran = Arc::new(Mutex::new(false));
        let flag = second_ran.clone();
        assert!(!job.start(move |_| {
            *flag.lock().unwrap() = true;
            Ok(Checked::NotPackaged)
        }));
        go.send(()).unwrap();
        wait_until(&job, |s| !s.busy());
        assert!(!*second_ran.lock().unwrap());
        assert_eq!(job.state(), State::UpToDate("1.0.0".into()));
        // nach dem Ende ist ein neuer Lauf wieder möglich
        assert!(job.start(|_| Ok(Checked::NotPackaged)));
        wait_until(&job, |s| *s == State::NotPackaged);
    }

    #[test]
    fn concurrent_clicks_start_exactly_one_run() {
        let job = UpdateJob::new();
        let runs = Arc::new(Mutex::new(0u32));
        let (go_tx, go_rx) = channel::<()>();
        let go_rx = Arc::new(Mutex::new(go_rx));
        let started: Vec<bool> = std::thread::scope(|scope| {
            let handles: Vec<_> = (0..16)
                .map(|_| {
                    let (job, runs, go_rx) = (job.clone(), runs.clone(), go_rx.clone());
                    scope.spawn(move || {
                        job.start(move |_| {
                            *runs.lock().unwrap() += 1;
                            let _ = go_rx.lock().unwrap().recv();
                            Ok(Checked::UpToDate("1.0.0".into()))
                        })
                    })
                })
                .collect();
            handles.into_iter().map(|h| h.join().unwrap()).collect()
        });
        assert_eq!(started.iter().filter(|s| **s).count(), 1);
        go_tx.send(()).unwrap();
        wait_until(&job, |s| !s.busy());
        assert_eq!(*runs.lock().unwrap(), 1);
    }

    #[test]
    fn not_packaged_and_errors_end_in_their_own_state() {
        let job = UpdateJob::new();
        assert!(job.start(|_| Ok(Checked::NotPackaged)));
        wait_until(&job, |s| *s == State::NotPackaged);
        assert_eq!(job.snapshot(), json!({"state": "notPackaged"}));
        assert!(job.start(|_| Err("Zeitüberschreitung: der Update-Server hat nicht rechtzeitig geantwortet".into())));
        wait_until(&job, |s| matches!(s, State::Error(_)));
        assert_eq!(job.snapshot(), json!({"state": "error", "detail": "Zeitüberschreitung: der Update-Server hat nicht rechtzeitig geantwortet"}));
    }

    #[test]
    fn a_panicking_run_ends_in_error_and_does_not_block_later_runs() {
        let job = UpdateJob::new();
        assert!(job.start(|_| -> Result<Checked, String> { panic!("kaputt") }));
        wait_until(&job, |s| matches!(s, State::Error(_)));
        assert!(job.start(|_| Ok(Checked::UpToDate("2.0.0".into()))));
        wait_until(&job, |s| *s == State::UpToDate("2.0.0".into()));
    }

    #[test]
    fn progress_is_clamped_and_only_counts_while_downloading() {
        let job = UpdateJob::new();
        let (go, reached, run) = gated(Ok(Checked::Downloaded("3.0.0".into())), true);
        let reporter = Reporter(Some(job.state.clone()));
        reporter.progress(50); // Idle: ignoriert
        assert_eq!(job.state(), State::Idle);
        assert!(job.start(run));
        reached.recv_timeout(Duration::from_secs(5)).unwrap();
        reporter.progress(250);
        assert_eq!(job.snapshot()["progress"], 100);
        reporter.progress(-5);
        assert_eq!(job.snapshot()["progress"], 0);
        Reporter::none().progress(10);
        go.send(()).unwrap();
        wait_until(&job, |s| !s.busy());
    }

    #[test]
    fn error_details_hide_paths_urls_tokens_and_extra_lines() {
        assert_eq!(sanitize_detail("Der Update-Feed wurde nicht gefunden (HTTP 404)"), "Der Update-Feed wurde nicht gefunden (HTTP 404)");
        let d = sanitize_detail("IO error: Das System kann die Datei nicht finden: C:\\Users\\jemand\\AppData\\Local\\Tell\\packages\\Tell-1.0.0-full.nupkg");
        assert!(!d.contains("Users") && !d.contains('\\') && d.starts_with("IO error"), "{d}");
        let d = sanitize_detail("Network error: Http error: https://usetell.app/updates/win-x64/releases.win.json?stagingId=abc failed");
        assert!(!d.contains("usetell") && !d.contains("stagingId") && d.ends_with("failed"), "{d}");
        let synthetic_tok = format!("{}_live_ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789", "sk");
        let d = sanitize_detail(&format!("Fehler mit /home/x/secret und {synthetic_tok} Ende"));
        assert_eq!(d, "Fehler mit und Ende");
        assert_eq!(sanitize_detail("erste Zeile\nzweite Zeile mit C:\\geheim"), "erste Zeile");
        assert_eq!(sanitize_detail("C:\\nur\\ein\\Pfad"), "Unbekannter Fehler");
        assert_eq!(sanitize_detail(""), "Unbekannter Fehler");
        assert_eq!(sanitize_detail(&"ä ".repeat(300)).chars().count(), 160);
    }
}
