//! Erststart-Download in der laufenden App: hält den [`ModelDownloader`], holt das Manifest und liefert den Zustand für
//! `GET /api/status` (`modelDownload`), `POST /api/model/download` und `POST /api/model/cancel`.
//!
//! Liegt beim Start schon ein vollständiges Modell vor (Offline-Paket, früherer Download, eigener `model-dir`), steht der
//! Zustand sofort auf `ready` und nichts wird geladen. Sonst holt [`ModelSetup::start`] im Hintergrund das Manifest von
//! [`manifest_url`] (fest [`DEFAULT_MANIFEST_URL`]; `TELL_MODEL_MANIFEST_URL` nur mit Feature `test-model-feed`), lädt die
//! Dateien daneben und meldet das Ende des Laufs genau einmal ([`RunEnd`]): bei `Ready` lädt `tell.exe` die Erkennung ohne
//! Neustart, bei `Failed` weist es darauf hin, dass das Modell noch fehlt.
//!
//! Ohne Netz beim Erststart: Scheitert das Manifest an einem vorübergehenden Fehler, versucht der Lauf es nach derselben
//! [`RetryPolicy`] wie bei den Modelldateien erneut. Sind deren Versuche verbraucht, meldet er einmal `Failed` und fragt im
//! Abstand `max_backoff` weiter, bis das Netz da ist oder jemand abbricht. In den Pausen steht der Zustand auf `failed` mit
//! dem Grund; ein erneuter [`ModelSetup::start`] („Erneut laden“) versucht es sofort. [`RetryPolicy::none`] heißt: gar nicht.
//!
//! Vertrauen (fail-closed): Ist ein SHA-256-Pin gesetzt, muss das geladene Manifest-JSON Byte für Byte dazu passen. Ein
//! Release-Build (ohne `test-model-feed`) lädt nur über `https://`, nur mit Pin ([`RELEASE_MANIFEST_SHA256`]) und nur Dateien
//! vom Ursprung des Manifests; ohne hinterlegten Pin meldet er „noch nicht freigeschaltet“, ohne das Netz zu berühren.
//!
//! Plattformneutral und auf jedem System getestet; `tell.exe` reicht den WinHTTP-Transport herein, Tests den TCP-Transport.

use crate::model_download::{FailReason, ModelDownloader, ModelManifest, ModelSource, RetryPolicy, State, Transport, PACKAGE_MARKER};
use serde_json::{json, Value};
use std::{
    io::Read,
    path::PathBuf,
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc, Condvar, Mutex, Weak,
    },
    time::Duration,
};

/// Umgebungsvariable für eine andere Manifest-Adresse (Test-Server); nur mit Feature `test-model-feed` wirksam
pub const MANIFEST_URL_ENV: &str = "TELL_MODEL_MANIFEST_URL";
/// SHA-256 des produktiven Manifests unter [`DEFAULT_MANIFEST_URL`] (Parakeet TDT 0.6B v3 INT8, fünf Dateien). `None`
/// hieße: ein Release-Build lädt nichts. Ein neues Manifest braucht einen neuen Pin, sonst schlägt der Download fehl.
pub const RELEASE_MANIFEST_SHA256: Option<&str> = Some("db9d51908805b7a2e89a01e776cfdc18b4c22a901bc8b3aa87ea688311878913");
/// Prüfbauten (Unit-Tests, `test-model-feed`) erlauben `http://`, eine andere Manifest-Adresse und ein Manifest ohne Pin
pub const TEST_FEED: bool = cfg!(any(test, feature = "test-model-feed"));
/// Adresse des produktiven Manifests. Tell lädt dort nur herunter; Bereitstellen ist ein eigener, manueller Schritt.
pub const DEFAULT_MANIFEST_URL: &str = "https://downloads.usetell.app/models/parakeet-tdt-0.6b-v3-int8/manifest.json";
/// Ein Manifest ist eine kleine JSON-Datei
const MAX_MANIFEST_BYTES: u64 = 1024 * 1024;

/// Manifest-Adresse: in Prüfbauten `TELL_MODEL_MANIFEST_URL`, wenn gesetzt, sonst immer [`DEFAULT_MANIFEST_URL`]
#[cfg(any(test, feature = "test-model-feed"))]
pub fn manifest_url(env: &dyn Fn(&str) -> Option<String>) -> String {
    env(MANIFEST_URL_ENV).map(|v| v.trim().to_string()).filter(|v| !v.is_empty()).unwrap_or_else(|| DEFAULT_MANIFEST_URL.to_string())
}

/// Manifest-Adresse: im Release-Build immer [`DEFAULT_MANIFEST_URL`], die Umgebung zählt nicht
#[cfg(not(any(test, feature = "test-model-feed")))]
pub fn manifest_url(_env: &dyn Fn(&str) -> Option<String>) -> String {
    DEFAULT_MANIFEST_URL.to_string()
}

/// Prüft Adresse und Pin vor jedem Netzzugriff. Ohne `test_feed` nur `https://` und nur mit Pin.
fn preflight(url: &str, pin: Option<&str>, test_feed: bool) -> Result<url::Url, FailReason> {
    if !test_feed && pin.is_none() {
        return Err(FailReason::Disabled);
    }
    let url = url::Url::parse(url).map_err(|e| FailReason::Unsupported(format!("Manifest-Adresse: {e}")))?;
    match url.scheme() {
        "https" => {}
        "http" if test_feed => {}
        other => return Err(FailReason::Unsupported(format!("{other}:// (nur https)"))),
    }
    if let Some(pin) = pin {
        if pin.len() != 64 || !pin.bytes().all(|b| b.is_ascii_hexdigit()) {
            return Err(FailReason::Manifest("hinterlegter SHA-256-Pin ist keine 64 Hex-Zeichen".into()));
        }
    }
    Ok(url)
}

fn sha256_hex(bytes: &[u8]) -> String {
    use sha2::{Digest, Sha256};
    Sha256::digest(bytes).iter().map(|b| format!("{b:02x}")).collect()
}

/// So endete ein Download-Lauf. `Failed` kommt auch, wenn das Manifest nach allen regulären Versuchen fehlt und der Lauf in
/// großen Abständen weiter fragt; danach folgt noch sein wirkliches Ende.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RunEnd {
    Ready,
    Failed,
    Cancelled,
}

pub struct ModelSetupOptions {
    pub transport: Arc<dyn Transport>,
    pub manifest_url: String,
    /// `<home>\models`; das Modell landet in `<models_root>\<model_name>`
    pub models_root: PathBuf,
    /// Ordnername, den die Erkennung erwartet (Einstellung `model`); ein Manifest mit anderem Namen wird abgelehnt
    pub model_name: String,
    /// Liegt schon ein vollständiges Modell vor?
    pub installed: bool,
    pub retry: RetryPolicy,
    /// SHA-256 (Hex) des erwarteten Manifest-JSONs. Gesetzt: jede Abweichung bricht ab. Release-Builds brauchen ihn.
    pub expected_manifest_sha256: Option<String>,
}

/// Was außerhalb des Downloaders zum Zustand gehört
#[derive(Default)]
struct Extra {
    /// Hintergrund-Lauf aktiv (Manifest holen oder laden)
    busy: bool,
    /// Manifest wird geholt; der Downloader läuft noch nicht. Mit `busy` und ohne `preparing` wartet der Lauf nach
    /// `fetch_error` auf den nächsten Versuch.
    preparing: bool,
    /// Abbruch erbeten; gilt bis zum nächsten Start. Mit `busy` zusammen ist das der Zustand `cancelling`.
    cancel_requested: bool,
    /// Der letzte Lauf endete durch Abbruch
    cancelled: bool,
    /// Manifest nicht ladbar oder unbrauchbar
    fetch_error: Option<FailReason>,
}

pub struct ModelSetup {
    downloader: ModelDownloader,
    transport: Arc<dyn Transport>,
    manifest_url: String,
    expected_manifest_sha256: Option<String>,
    models_root: PathBuf,
    model_name: String,
    installed: AtomicBool,
    retry: RetryPolicy,
    extra: Mutex<Extra>,
    /// Beendet die Pause vor dem nächsten Manifest-Versuch (Abbruch oder erneuter Start)
    wake: Condvar,
    /// Zustände des letzten Laufs in Reihenfolge (`downloading`, `verifying`, …), für Diagnose und Tests
    trail: Mutex<Vec<&'static str>>,
    on_end: Box<dyn Fn(RunEnd) + Send + Sync>,
}

impl ModelSetup {
    pub fn new(options: ModelSetupOptions, on_end: impl Fn(RunEnd) + Send + Sync + 'static) -> Arc<Self> {
        Arc::new_cyclic(|me: &Weak<Self>| {
            let me = me.clone();
            let downloader = ModelDownloader::new(options.transport.clone()).with_retry(options.retry.clone()).with_listener(move |state| {
                if let Some(me) = me.upgrade() {
                    me.on_state(state);
                }
            });
            Self {
                downloader,
                transport: options.transport,
                manifest_url: options.manifest_url,
                expected_manifest_sha256: options.expected_manifest_sha256,
                models_root: options.models_root,
                model_name: options.model_name,
                installed: AtomicBool::new(options.installed),
                retry: options.retry,
                extra: Mutex::new(Extra::default()),
                wake: Condvar::new(),
                trail: Mutex::default(),
                on_end: Box::new(on_end),
            }
        })
    }

    fn extra(&self) -> std::sync::MutexGuard<'_, Extra> {
        self.extra.lock().unwrap_or_else(|e| e.into_inner())
    }

    pub fn is_installed(&self) -> bool {
        self.installed.load(Ordering::SeqCst)
    }

    /// Ein Abbruch kurz vor dem Start des Downloaders ginge sonst verloren: der erste Zustand des Laufs holt ihn nach.
    fn on_state(&self, state: &State) {
        if state.is_running() && self.extra().cancel_requested {
            self.downloader.cancel();
        }
        let name = state_name(state);
        let mut trail = self.trail.lock().unwrap_or_else(|e| e.into_inner());
        if trail.last() != Some(&name) {
            trail.push(name);
        }
    }

    /// Zustände des letzten Laufs in Reihenfolge, ohne Wiederholungen
    pub fn trail(&self) -> Vec<&'static str> {
        self.trail.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }

    /// `modelDownload` für `/api/status`: `state` ist `idle`, `downloading` (`done`, `total`, `percent`), `verifying`,
    /// `installing`, `ready`, `failed` (`message`, `retryable`), `cancelling` (Abbruch erbeten, der Lauf endet gerade) oder
    /// `cancelled`. `installed` sagt, ob ein Modell bereitliegt.
    pub fn status(&self) -> Value {
        let extra = self.extra();
        self.status_with(&extra)
    }

    fn status_with(&self, extra: &Extra) -> Value {
        let mut out = if self.is_installed() {
            json!({"state": "ready", "percent": 100})
        } else if extra.busy && extra.cancel_requested {
            json!({"state": "cancelling"})
        } else if extra.preparing {
            json!({"state": "downloading", "done": 0, "total": 0, "percent": 0, "preparing": true})
        } else if let Some(reason) = &extra.fetch_error {
            State::Failed(reason.clone()).to_json()
        } else {
            match self.downloader.state() {
                State::Idle if extra.cancelled => json!({"state": "cancelled"}),
                // Fertig geladen, aber der Lauf-Thread hat `installed` noch nicht gesetzt
                State::Ready => json!({"state": "installing"}),
                state => state.to_json(),
            }
        };
        out["installed"] = json!(self.is_installed());
        // Hält die Kennung für `packaging/package*.ps1` im gelinkten `tell.exe` und zeigt sie der Diagnose
        out["downloader"] = json!(std::hint::black_box(PACKAGE_MARKER));
        out
    }

    /// Startet den Download (auch als neuer Versuch). Läuft schon einer oder liegt das Modell schon da, passiert nichts;
    /// wartet der Lauf gerade auf den nächsten Manifest-Versuch, kommt dieser sofort.
    pub fn start(self: &Arc<Self>) -> Value {
        {
            let mut extra = self.extra();
            if self.is_installed() || extra.busy {
                if extra.busy && !extra.cancel_requested && extra.fetch_error.take().is_some() {
                    extra.preparing = true;
                    self.wake.notify_all();
                }
                return self.status_with(&extra);
            }
            *extra = Extra { busy: true, preparing: true, ..Extra::default() };
            *self.trail.lock().unwrap_or_else(|e| e.into_inner()) = vec!["idle"];
        }
        let me = self.clone();
        let spawned = std::thread::Builder::new().name("tell-model-download".into()).spawn(move || {
            let end = me.run();
            (me.on_end)(end);
        });
        if spawned.is_err() {
            *self.extra() = Extra { fetch_error: Some(FailReason::Interrupted), ..Extra::default() };
            (self.on_end)(RunEnd::Failed);
        }
        self.status()
    }

    /// Bricht Manifest-Abruf oder Download ab. Bis der Lauf sauber beendet ist, meldet der Zustand `cancelling`, danach
    /// `cancelled`. Die Antwort entsteht unter derselben Sperre wie das Setzen des Abbruchs: läuft gerade etwas, ist sie
    /// immer `cancelling`.
    pub fn cancel(&self) -> Value {
        let out = {
            let mut extra = self.extra();
            if extra.busy {
                extra.cancel_requested = true;
                self.wake.notify_all();
            }
            self.status_with(&extra)
        };
        self.downloader.cancel();
        out
    }

    fn run(&self) -> RunEnd {
        let manifest = self.fetch_manifest_with_retry();
        let source = {
            let mut extra = self.extra();
            extra.preparing = false;
            if extra.cancel_requested {
                *extra = Extra { cancelled: true, ..Extra::default() };
                return RunEnd::Cancelled;
            }
            match manifest {
                Ok(source) => source,
                Err(reason) => {
                    *extra = Extra { fetch_error: Some(reason), ..Extra::default() };
                    return RunEnd::Failed;
                }
            }
        };
        let end = match self.downloader.install(&source, &self.models_root) {
            State::Ready => RunEnd::Ready,
            State::Idle => RunEnd::Cancelled,
            _ => RunEnd::Failed,
        };
        if end == RunEnd::Ready {
            self.installed.store(true, Ordering::SeqCst);
        }
        *self.extra() = Extra { cancelled: end == RunEnd::Cancelled, ..Extra::default() };
        end
    }

    fn fetch_manifest_with_retry(&self) -> Result<ModelSource, FailReason> {
        let mut attempt = 1;
        loop {
            let reason = match self.fetch_manifest() {
                Err(reason) if reason.retryable() && self.retry.attempts > 1 => reason,
                done => return done,
            };
            if attempt == self.retry.attempts {
                (self.on_end)(RunEnd::Failed);
            }
            if !self.wait_for_retry(&reason, self.retry.wait_after(attempt)) {
                return Err(reason);
            }
            attempt = attempt.saturating_add(1);
        }
    }

    /// Zeigt `reason` als Zustand und wartet. `false` nach einem Abbruch, sonst ist der nächste Versuch dran.
    fn wait_for_retry(&self, reason: &FailReason, wait: Duration) -> bool {
        let mut extra = self.extra();
        extra.preparing = false;
        extra.fetch_error = Some(reason.clone());
        let (mut extra, _) =
            self.wake.wait_timeout_while(extra, wait, |e| !e.cancel_requested && !e.preparing).unwrap_or_else(|e| e.into_inner());
        extra.preparing = true;
        extra.fetch_error = None;
        !extra.cancel_requested
    }

    fn fetch_manifest(&self) -> Result<ModelSource, FailReason> {
        let pin = self.expected_manifest_sha256.as_deref();
        let url = preflight(&self.manifest_url, pin, TEST_FEED)?;
        let response = self.transport.get(url.as_str(), 0)?;
        if response.status != 200 {
            return Err(FailReason::Http(response.status));
        }
        if response.length.is_some_and(|n| n > MAX_MANIFEST_BYTES) {
            return Err(FailReason::Manifest("zu groß".into()));
        }
        let mut text = String::new();
        response.body.take(MAX_MANIFEST_BYTES + 1).read_to_string(&mut text).map_err(|e| match e.kind() {
            std::io::ErrorKind::TimedOut | std::io::ErrorKind::WouldBlock => FailReason::Timeout,
            std::io::ErrorKind::InvalidData => FailReason::Manifest("kein UTF-8".into()),
            kind => FailReason::Network(format!("{kind:?}")),
        })?;
        if text.len() as u64 > MAX_MANIFEST_BYTES {
            return Err(FailReason::Manifest("zu groß".into()));
        }
        if let Some(pin) = pin {
            if !sha256_hex(text.as_bytes()).eq_ignore_ascii_case(pin) {
                return Err(FailReason::Manifest("SHA-256 des Manifests passt nicht zum hinterlegten Wert".into()));
            }
        }
        let manifest = ModelManifest::parse(&text)?;
        if manifest.name != self.model_name {
            return Err(FailReason::Manifest(format!("Modell {:?} statt {:?}", manifest.name, self.model_name)));
        }
        // Die Dateien liegen neben dem Manifest
        let base = url.join(".").map_err(|e| FailReason::Unsupported(format!("Manifest-Adresse: {e}")))?;
        let source = ModelSource { base_url: base.as_str().trim_end_matches('/').to_string(), manifest };
        source.check_origin(&url, TEST_FEED)?;
        Ok(source)
    }
}

fn state_name(state: &State) -> &'static str {
    match state {
        State::Idle => "idle",
        State::Downloading { .. } => "downloading",
        State::Verifying => "verifying",
        State::Installing => "installing",
        State::Ready => "ready",
        State::Failed(_) => "failed",
        State::Cancelled => "cancelled",
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn manifest_url_prefers_env_and_ignores_blank() {
        assert_eq!(manifest_url(&|_| None), DEFAULT_MANIFEST_URL);
        assert_eq!(manifest_url(&|_| Some("  ".into())), DEFAULT_MANIFEST_URL);
        assert_eq!(manifest_url(&|k| (k == MANIFEST_URL_ENV).then(|| " http://127.0.0.1:9/m.json ".into())), "http://127.0.0.1:9/m.json");
        assert!(DEFAULT_MANIFEST_URL.starts_with("https://") && DEFAULT_MANIFEST_URL.ends_with("/manifest.json"));
    }

    #[test]
    fn release_preflight_is_fail_closed() {
        let pin = "ab".repeat(32);
        // Release (ohne Prüf-Feature): kein Pin heißt kein Netz, `http://` nie, `https://` mit Pin ja
        assert_eq!(preflight(DEFAULT_MANIFEST_URL, None, false), Err(FailReason::Disabled));
        assert_eq!(FailReason::Disabled.message(), "Sprachmodell-Download ist für diese Vorschau noch nicht freigeschaltet.");
        assert!(!FailReason::Disabled.retryable());
        assert!(matches!(preflight("http://downloads.usetell.app/m.json", Some(&pin), false), Err(FailReason::Unsupported(_))));
        assert!(matches!(preflight("ftp://downloads.usetell.app/m.json", Some(&pin), true), Err(FailReason::Unsupported(_))));
        assert!(preflight(DEFAULT_MANIFEST_URL, Some(&pin), false).is_ok());
        assert!(matches!(preflight(DEFAULT_MANIFEST_URL, Some("abc"), false), Err(FailReason::Manifest(_))));
        // Prüfbau: `http://` und ohne Pin erlaubt
        assert!(preflight("http://127.0.0.1:9/m.json", None, true).is_ok());
    }

    #[test]
    fn release_manifest_pin_is_armed() {
        let pin = RELEASE_MANIFEST_SHA256.expect("Release-Pin für das veröffentlichte Manifest fehlt");
        assert_eq!(pin.len(), 64);
        assert!(pin.bytes().all(|b| b.is_ascii_hexdigit()), "Pin ist kein Hex: {pin}");
        let url = preflight(DEFAULT_MANIFEST_URL, RELEASE_MANIFEST_SHA256, false).expect("Release-Preflight mit Pin");
        assert_eq!(url.as_str(), DEFAULT_MANIFEST_URL);
    }

    #[test]
    fn file_urls_must_share_the_manifest_origin() {
        use crate::model_download::ModelFile;
        let manifest_url = url::Url::parse("https://downloads.usetell.app/models/x/manifest.json").unwrap();
        let file = |url: Option<&str>| ModelFile { path: "a.onnx".into(), size: 1, sha256: "a".repeat(64), url: url.map(Into::into) };
        let source = |f: ModelFile| ModelSource { base_url: "https://downloads.usetell.app/models/x".into(), manifest: ModelManifest { name: "x".into(), files: vec![f] } };
        assert!(source(file(None)).check_origin(&manifest_url, false).is_ok());
        assert!(source(file(Some("https://downloads.usetell.app/other/a.onnx"))).check_origin(&manifest_url, false).is_ok());
        for bad in ["https://evil.example/a.onnx", "https://downloads.usetell.app:8443/a.onnx", "http://downloads.usetell.app/a.onnx", "not a url"] {
            assert!(source(file(Some(bad))).check_origin(&manifest_url, false).is_err(), "{bad} muss abgelehnt werden");
        }
    }

    /// Netz für den Erststart: das Manifest scheitert `manifest_errors`-mal, danach kommen Manifest und Datei an
    struct FlakyNet {
        manifest_errors: Mutex<u32>,
        manifest_hits: std::sync::atomic::AtomicU32,
    }

    const FILE: &[u8] = b"synthetisches Modell";

    impl Transport for FlakyNet {
        fn get(&self, url: &str, _offset: u64) -> Result<crate::model_download::Response, FailReason> {
            let body = if url.ends_with("/manifest.json") {
                self.manifest_hits.fetch_add(1, Ordering::SeqCst);
                let mut left = self.manifest_errors.lock().unwrap();
                if *left > 0 {
                    *left -= 1;
                    return Err(FailReason::Network("kein Netz".into()));
                }
                json!({"name": "m", "files": [{"path": "a.onnx", "size": FILE.len(), "sha256": sha256_hex(FILE)}]}).to_string().into_bytes()
            } else {
                FILE.to_vec()
            };
            Ok(crate::model_download::Response { status: 200, length: Some(body.len() as u64), range_start: None, body: Box::new(std::io::Cursor::new(body)) })
        }
    }

    type Ends = Arc<Mutex<Vec<RunEnd>>>;

    fn offline_setup(errors: u32, attempts: u32, wait: Duration) -> (tempfile::TempDir, Arc<FlakyNet>, Arc<ModelSetup>, Ends) {
        let dir = tempfile::tempdir().unwrap();
        let net = Arc::new(FlakyNet { manifest_errors: Mutex::new(errors), manifest_hits: Default::default() });
        let ends = Ends::default();
        let seen = ends.clone();
        let options = ModelSetupOptions {
            transport: net.clone(),
            manifest_url: "https://test.invalid/m/manifest.json".into(),
            models_root: dir.path().join("models"),
            model_name: "m".into(),
            installed: false,
            retry: RetryPolicy { attempts, backoff: wait, max_backoff: wait },
            expected_manifest_sha256: None,
        };
        let setup = ModelSetup::new(options, move |end| seen.lock().unwrap().push(end));
        (dir, net, setup, ends)
    }

    fn until(what: &str, ok: impl Fn() -> bool) {
        let end = std::time::Instant::now() + Duration::from_secs(10);
        while !ok() {
            assert!(std::time::Instant::now() < end, "Zeitgrenze: {what}");
            std::thread::sleep(Duration::from_millis(2));
        }
    }

    #[test]
    fn manifest_retry_loads_the_model_once_the_network_is_back() {
        // Innerhalb der regulären Versuche, und danach (2 Versuche, 5 Fehler): beides endet ohne Zutun mit dem Modell
        for (errors, attempts, want) in [(2, 4, vec![RunEnd::Ready]), (5, 2, vec![RunEnd::Failed, RunEnd::Ready])] {
            let (dir, net, setup, ends) = offline_setup(errors, attempts, Duration::from_millis(5));
            setup.start();
            until("Lauf zu Ende", || ends.lock().unwrap().len() == want.len());
            assert_eq!(*ends.lock().unwrap(), want, "{errors} Netzfehler: {}", setup.status());
            assert_eq!(setup.status()["state"], "ready");
            assert_eq!(net.manifest_hits.load(Ordering::SeqCst), errors + 1);
            assert_eq!(std::fs::read(dir.path().join("models/m/a.onnx")).unwrap(), FILE);
        }
    }

    #[test]
    fn manifest_retry_wait_shows_the_error_and_can_be_cancelled_or_skipped() {
        let (_dir, net, setup, ends) = offline_setup(2, 4, Duration::from_secs(3600));
        let hits = || net.manifest_hits.load(Ordering::SeqCst);
        setup.start();
        until("erste Pause", || setup.status()["state"] == "failed");
        assert_eq!((setup.status()["reason"].clone(), hits()), (json!("network"), 1), "die Pause zeigt den Grund");
        // Abbruch während der Wartezeit: sofort zu Ende, kein weiterer Versuch
        assert_eq!(setup.cancel()["state"], "cancelling");
        until("abgebrochen", || !ends.lock().unwrap().is_empty());
        assert_eq!(*ends.lock().unwrap(), [RunEnd::Cancelled]);
        assert_eq!((setup.status()["state"].clone(), hits()), (json!("cancelled"), 1));
        // „Erneut laden“ während der Wartezeit versucht es sofort
        setup.start();
        until("zweite Pause", || setup.status()["state"] == "failed");
        assert_eq!(setup.start()["preparing"], true);
        until("Modell da", || ends.lock().unwrap().len() == 2);
        assert_eq!(*ends.lock().unwrap(), [RunEnd::Cancelled, RunEnd::Ready]);
        assert_eq!(hits(), 3);
    }
}
