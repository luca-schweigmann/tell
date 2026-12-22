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

// MARK: Paketprüfung vor dem Einspielen

/// Wie streng die Authenticode-Signatur eines geladenen Pakets geprüft wird
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SignaturePolicy {
    /// Release: nur gültig signierte Pakete werden eingespielt
    Require,
    /// Interner Prüfbau, selbst unsigniert: unsignierte Pakete sind erlaubt und werden so gemeldet. Eine vorhandene, aber
    /// ungültige Signatur wird nie eingespielt.
    AllowUnsignedInternal,
}

impl SignaturePolicy {
    /// Ein signiertes Tell verlangt immer signierte Updates. `TELL_UPDATE_SIGNATURE=require` macht auch einen Prüfbau
    /// streng; kein Wert lockert die Regel für ein signiertes Tell.
    pub fn for_build(running_signed: bool, setting: Option<&str>) -> Self {
        if running_signed || setting.is_some_and(|s| s.trim().eq_ignore_ascii_case("require")) {
            Self::Require
        } else {
            Self::AllowUnsignedInternal
        }
    }

    /// Regel nach der Signatur der laufenden Programmdatei. Nur ein nachweislich unsigniertes Tell ist ein Prüfbau: eine
    /// vorhandene, aber gerade nicht prüfbare Signatur (Sperrliste offline, Proxy) oder eine unlesbare Programmdatei
    /// (`None`) bleibt streng.
    pub fn for_running(current: Option<&Signature>, setting: Option<&str>) -> Self {
        Self::for_build(running_signed(current), setting)
    }
}

fn running_signed(current: Option<&Signature>) -> bool {
    !matches!(current, Some(Signature::Unsigned))
}

/// Ergebnis von `WinVerifyTrust` für die Programmdatei im Paket
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Signature {
    Valid,
    Unsigned,
    Invalid(String),
}

/// Zip-Eintrag, den Velopack als Programmdatei `main` einspielt. Velopack entfernt beim Entpacken den ersten Treffer von
/// `lib[\\/][^\\/]*[\\/]` (also `lib/app/`), löst `.` und `..` auf und überspringt Ordner, `Squirrel.exe` und alte
/// Stubs. Genau ein Eintrag darf dort landen, und er darf kein Symlink sein: sonst könnte eine zweite, ungeprüfte Datei
/// die geprüfte beim Einspielen überschreiben.
pub fn package_main_entry<'a>(names: impl IntoIterator<Item = &'a str>, main: &str) -> Result<usize, String> {
    let want = normalized(main).filter(|m| !m.is_empty()).ok_or("Programmname im Paket ungültig")?;
    let mut found = None;
    for (index, name) in names.into_iter().enumerate() {
        if name.ends_with(['/', '\\']) || name.ends_with("Squirrel.exe") || name.ends_with("_ExecutionStub.exe") {
            continue;
        }
        let Some(installed) = strip_lib_dir(name) else { continue };
        let (installed, symlink) = match installed.strip_suffix(".__symlink") {
            Some(target) => (target.to_owned(), true),
            None => (installed, false),
        };
        if normalized(&installed).as_ref() != Some(&want) {
            continue;
        }
        if symlink || found.replace(index).is_some() {
            return Err("Programmdatei im Paket mehrdeutig".into());
        }
    }
    found.ok_or_else(|| "Programmdatei fehlt im Paket".into())
}

/// `key` ohne den ersten Treffer von `lib[\\/][^\\/]*[\\/]`; `None`, wenn es keinen gibt (Velopack spielt ihn nicht ein)
fn strip_lib_dir(key: &str) -> Option<String> {
    let bytes = key.as_bytes();
    (0..bytes.len()).find_map(|i| {
        if !bytes[i..].starts_with(b"lib") || !matches!(bytes.get(i + 3), Some(b'/' | b'\\')) {
            return None;
        }
        let rest = &key[i + 4..];
        rest.find(['/', '\\']).map(|end| format!("{}{}", &key[..i], &rest[end + 1..]))
    })
}

/// Pfad wie unter Windows: `/` und `\\` gleich, `.` und `..` aufgelöst, ohne Groß-/Kleinschreibung. `None`: verlässt den Ordner.
fn normalized(path: &str) -> Option<String> {
    let mut parts: Vec<String> = vec![];
    for part in path.split(['/', '\\']) {
        match part {
            "" | "." => {}
            ".." => {
                parts.pop()?;
            }
            p => parts.push(p.to_lowercase()),
        }
    }
    Some(parts.join("/"))
}

/// Geprüftes Paket: signiertes Release oder ausdrücklich erlaubter, unsignierter Prüfbau
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Verdict {
    Release,
    UnsignedInternal,
}

/// Versionstext für „geladen“: ein unsignierter Prüfbau sagt das immer dazu
pub fn downloaded_label(version: &str, verdict: Verdict) -> String {
    match verdict {
        Verdict::Release => version.to_string(),
        Verdict::UnsignedInternal => format!("{version} (interner Prüfbau, unsigniert)"),
    }
}

pub fn sha256_file(path: &std::path::Path) -> std::io::Result<String> {
    use sha2::{Digest, Sha256};
    let mut file = std::fs::File::open(path)?;
    let mut hasher = Sha256::new();
    std::io::copy(&mut file, &mut hasher)?;
    Ok(hasher.finalize().iter().map(|b| format!("{b:02x}")).collect())
}

/// Geladenes Paket prüfen, bevor es beim nächsten Start eingespielt wird: SHA-256 aus dem Feed ist Pflicht (Velopack
/// prüft sonst nur SHA-1 und überspringt bereits vorhandene Dateien ganz), danach Authenticode nach `policy`.
/// `signature` wird nur bei passender Prüfsumme aufgerufen. Jeder Fehler heißt: Paket nicht einspielen.
pub fn verify_package(package: &std::path::Path, expected_sha256: &str, policy: SignaturePolicy, signature: impl FnOnce() -> Signature) -> Result<Verdict, String> {
    let expected = expected_sha256.trim();
    if expected.len() != 64 || !expected.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Err("Update abgelehnt: der Feed nennt keine SHA-256-Prüfsumme.".into());
    }
    let actual = sha256_file(package).map_err(|e| format!("Update abgelehnt: Paket nicht lesbar ({e})."))?;
    if !actual.eq_ignore_ascii_case(expected) {
        return Err("Update abgelehnt: SHA-256-Prüfsumme stimmt nicht.".into());
    }
    match (signature(), policy) {
        (Signature::Valid, _) => Ok(Verdict::Release),
        (Signature::Unsigned, SignaturePolicy::AllowUnsignedInternal) => Ok(Verdict::UnsignedInternal),
        (Signature::Unsigned, SignaturePolicy::Require) => Err("Update abgelehnt: das Paket ist nicht signiert.".into()),
        (Signature::Invalid(why), _) => Err(format!("Update abgelehnt: Signatur ungültig ({why}).")),
    }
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

    #[test]
    fn only_the_file_velopack_installs_as_the_program_counts() {
        let pick = |names: &[&str]| package_main_entry(names.iter().copied(), "tell.exe");
        assert_eq!(pick(&["tell.nuspec", "lib/app/Tell.dll", "lib/app/tell.exe"]), Ok(2));
        assert_eq!(pick(&["lib\\app\\TELL.EXE"]), Ok(0));
        assert_eq!(pick(&["lib/app/sub/../tell.exe"]), Ok(0));
        // Gleicher Dateiname anderswo: wird nie als Programm eingespielt, zählt also nicht
        assert_eq!(pick(&["tools/tell.exe", "lib/app/tools/tell.exe", "lib/app/tell.exe"]), Ok(2));
        assert!(pick(&["tools/tell.exe", "lib/app/tools/tell.exe"]).is_err());
        // Zweite Kopie, die dieselbe Datei überschreiben würde, oder ein Symlink an ihrer Stelle: abgelehnt
        assert!(pick(&["lib/app/tell.exe", "lib/net/tell.exe"]).is_err());
        assert!(pick(&["lib/app/tell.exe", "lib/app/x/../TELL.exe"]).is_err());
        assert!(pick(&["lib/app/tell.exe.__symlink"]).is_err());
        assert!(pick(&["lib/app/tell.exe/", "lib/app/../../tell.exe"]).is_err());
        assert!(package_main_entry(["lib/app/tell.exe"], "..").is_err());
    }

    #[test]
    fn a_signed_tell_stays_strict_when_its_own_signature_cannot_be_checked() {
        let offline = Signature::Invalid("WinVerifyTrust 0x80092013".into());
        assert_eq!(SignaturePolicy::for_running(Some(&offline), None), SignaturePolicy::Require);
        assert_eq!(SignaturePolicy::for_running(Some(&offline), Some("allow-unsigned")), SignaturePolicy::Require);
        assert_eq!(SignaturePolicy::for_running(None, None), SignaturePolicy::Require);
        assert_eq!(SignaturePolicy::for_running(Some(&Signature::Valid), None), SignaturePolicy::Require);
        assert_eq!(SignaturePolicy::for_running(Some(&Signature::Unsigned), None), SignaturePolicy::AllowUnsignedInternal);
        assert_eq!(SignaturePolicy::for_running(Some(&Signature::Unsigned), Some("require")), SignaturePolicy::Require);
    }

    #[test]
    fn packages_need_the_feed_sha256_and_a_signature_unless_internal() {
        let dir = tempfile::tempdir().unwrap();
        let pkg = dir.path().join("tell-1.0.0-full.nupkg");
        std::fs::write(&pkg, b"paket").unwrap();
        let sha = sha256_file(&pkg).unwrap();
        let strict = SignaturePolicy::for_build(true, Some("allow-unsigned"));
        let internal = SignaturePolicy::for_build(false, None);
        assert_eq!(strict, SignaturePolicy::Require);
        assert_eq!(SignaturePolicy::for_build(false, Some(" REQUIRE ")), SignaturePolicy::Require);

        assert_eq!(verify_package(&pkg, &sha, strict, || Signature::Valid), Ok(Verdict::Release));
        assert!(verify_package(&pkg, &sha, strict, || Signature::Unsigned).is_err());
        assert_eq!(verify_package(&pkg, &sha.to_uppercase(), internal, || Signature::Unsigned), Ok(Verdict::UnsignedInternal));
        assert!(verify_package(&pkg, &sha, internal, || Signature::Invalid("Zertifikat widerrufen".into())).is_err());
        let mut called = false;
        assert!(verify_package(&pkg, "", internal, || { called = true; Signature::Valid }).is_err());
        assert!(verify_package(&pkg, &"0".repeat(64), internal, || { called = true; Signature::Valid }).is_err());
        assert!(!called, "ohne passende Prüfsumme wird nie weiter geprüft");
        assert_eq!(downloaded_label("2.0.0", Verdict::UnsignedInternal), "2.0.0 (interner Prüfbau, unsigniert)");
    }

}
