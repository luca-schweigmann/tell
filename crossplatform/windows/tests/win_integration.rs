//! Integration der drei Windows-Tracks über den echten Loopback-Server (`Server::start`, echtes HTTP mit Sitzungs-Token):
//!
//! * `activationMode` (`auto` / `toggle` / `hold`) über `GET`/`POST /api/config`: strikte Prüfung (400), Ablage in der
//!   Kern-Einstellung `activation-mode`, die `win/mod.rs` bei jeder Änderung live übernimmt.
//! * Erststart-Download über `/api/status` (`modelDownload`), `POST /api/model/download` und `POST /api/model/cancel`
//!   gegen einen echten HTTP-Modellserver auf 127.0.0.1 (echter `ModelDownloader`, echter TCP-Transport). Diese Wege
//!   brauchen `--features test-model-feed` (`http://` und Test-Manifeste); ohne das Feature prüft
//!   `release_build_never_fetches_an_unpinned_manifest`, dass der Release-Build nichts ungepinnt lädt.

#[path = "support/model_server.rs"]
mod model_server;

use model_server::{ModelServer, MODEL_NAME};
use serde_json::{json, Value};
use std::{
    io::{Read, Write},
    net::TcpStream,
    path::Path,
    sync::{atomic::Ordering, Arc},
    time::{Duration, Instant},
};
use tell_core::{activation::ActivationMode, config::Config, home::Paths};
use tell_win::{
    model_download::{HttpTransport, RetryPolicy},
    model_setup::{ModelSetup, ModelSetupOptions},
    server::{App, Extensions, Platform, Server},
};

struct NoPlatform;
impl Platform for NoPlatform {}

struct Client {
    authority: String,
    token: String,
}

impl Client {
    fn start(app: App) -> Self {
        let server = Server::start(app).unwrap();
        let authority = server.url.strip_prefix("http://").unwrap().to_string();
        let mut c = Self { authority, token: String::new() };
        let (_, page) = c.raw("GET", &server.ui_path, None);
        c.token = page.split("name=\"tell-token\" content=\"").nth(1).unwrap().split('"').next().unwrap().to_string();
        assert_eq!(c.token.len(), 64);
        c
    }

    fn raw(&self, method: &str, path: &str, body: Option<&Value>) -> (u16, String) {
        let mut s = TcpStream::connect(&self.authority).unwrap();
        s.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
        let body = body.map(Value::to_string).unwrap_or_default();
        let token = if self.token.is_empty() { String::new() } else { format!("X-Tell-Token: {}\r\n", self.token) };
        // In einem Stück senden wie ein Browser. Mit `write!` direkt auf den Socket kam der Body stückweise nach: antwortete der
        // Server schon mit 401, trafen die Reste auf eine geschlossene Verbindung (RST statt Antwort).
        let request = format!(
            "{method} {path} HTTP/1.1\r\nHost: {}\r\n{token}Content-Type: application/json\r\nContent-Length: {}\r\n\r\n{body}",
            self.authority,
            body.len()
        );
        s.write_all(request.as_bytes()).unwrap();
        let mut raw = Vec::new();
        s.read_to_end(&mut raw).unwrap();
        let text = String::from_utf8_lossy(&raw).into_owned();
        let status = text.split_whitespace().nth(1).unwrap().parse().unwrap();
        (status, text.split_once("\r\n\r\n").map(|(_, b)| b.to_string()).unwrap_or_default())
    }

    fn json(&self, method: &str, path: &str, body: Option<&Value>) -> (u16, Value) {
        let (code, text) = self.raw(method, path, body);
        (code, serde_json::from_str(&text).unwrap_or(Value::Null))
    }

    fn ok(&self, method: &str, path: &str, body: Option<&Value>) -> Value {
        let (code, v) = self.json(method, path, body);
        assert_eq!(code, 200, "{method} {path}: {v}");
        v
    }

    fn download(&self) -> Value {
        self.ok("GET", "/api/status", None)["modelDownload"].clone()
    }

    /// Wartet, bis `modelDownload` die Bedingung erfüllt (Status-Abfragen wie die Oberfläche)
    fn until(&self, what: &str, ms: u64, cond: impl Fn(&Value) -> bool) -> Value {
        let end = Instant::now() + Duration::from_millis(ms);
        loop {
            let d = self.download();
            if cond(&d) {
                return d;
            }
            assert!(Instant::now() < end, "Zeitgrenze: {what}; zuletzt {d}");
            std::thread::sleep(Duration::from_millis(15));
        }
    }
}

fn mode_on_disk(home: &Path) -> (ActivationMode, Value) {
    let c = Config::load(&Paths::new(home).config());
    (c.activation_mode(), c.get("activation-mode").unwrap().value)
}

#[test]
fn activation_mode_roundtrip_is_strict_and_persistent() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path();
    let c = Client::start(App::new(home, Arc::new(NoPlatform), Extensions::default()));
    assert_eq!(c.ok("GET", "/api/config", None)["activationMode"], "auto", "Standard ohne Einstellung");

    for (mode, want) in [("toggle", ActivationMode::Toggle), ("hold", ActivationMode::Hold), ("auto", ActivationMode::Auto), ("toggle", ActivationMode::Toggle)] {
        let saved = c.ok("POST", "/api/config", Some(&json!({"activationMode": mode})));
        assert_eq!(saved["activationMode"], mode, "Antwort zeigt den gespeicherten Wert");
        assert_eq!(mode_on_disk(home), (want, json!(mode)), "Kern-Einstellung, die win/mod.rs live liest");
    }

    // Unbekannte Werte, andere Schreibweisen und falsche Typen: 400, nichts geändert (auch nicht die übrigen Felder)
    for bad in [json!("push"), json!("Hold"), json!(" toggle"), json!(""), json!(2), json!(null), json!(true)] {
        let (code, body) = c.json("POST", "/api/config", Some(&json!({"activationMode": bad, "preRollMs": 500})));
        assert_eq!(code, 400, "{bad} muss abgelehnt werden: {body}");
        assert!(body["error"].as_str().is_some_and(|e| !e.is_empty()), "lesbarer Fehler: {body}");
        assert_eq!(mode_on_disk(home).0, ActivationMode::Toggle, "{bad}");
        assert_eq!(c.ok("GET", "/api/config", None)["preRollMs"], 300, "kein Teil-Speichern bei {bad}");
    }

    // Neuer Server auf demselben Datenordner (App-Neustart): der Wert bleibt
    let again = Client::start(App::new(home, Arc::new(NoPlatform), Extensions::default()));
    assert_eq!(again.ok("GET", "/api/config", None)["activationMode"], "toggle");
    // Ohne Token: 401, auch für die Einstellung
    let anon = Client { authority: again.authority.clone(), token: String::new() };
    assert_eq!(anon.json("POST", "/api/config", Some(&json!({"activationMode": "hold"}))).0, 401);
    assert_eq!(mode_on_disk(home).0, ActivationMode::Toggle);
}

/// Release-Feature-Set (ohne `test-model-feed`): kein Pin heißt kein Netz, `http://` auch mit Pin nie
#[cfg(not(feature = "test-model-feed"))]
#[test]
fn release_build_never_fetches_an_unpinned_manifest() {
    let server = ModelServer::start(MODEL_NAME, 64 * 1024);
    for (pin, reason) in [(None, "disabled"), (Some(server.manifest_sha256()), "unsupported")] {
        let dir = tempfile::tempdir().unwrap();
        let setup = ModelSetup::new(
            ModelSetupOptions {
                transport: Arc::new(HttpTransport::new().with_timeouts(Duration::from_secs(2), Duration::from_secs(2))),
                manifest_url: server.manifest_url(),
                models_root: dir.path().join("models"),
                model_name: MODEL_NAME.into(),
                installed: false,
                retry: RetryPolicy::none(),
                expected_manifest_sha256: pin,
            },
            |_| {},
        );
        let c = Client::start(App::new(dir.path(), Arc::new(NoPlatform), Extensions::default()).with_model_setup(setup));
        c.ok("POST", "/api/model/download", None);
        let failed = c.until("failed", 5_000, |d| d["state"] == "failed");
        assert_eq!(failed["reason"], reason, "{failed}");
        assert_eq!(failed["retryable"], false);
        if reason == "disabled" {
            assert_eq!(failed["message"], "Sprachmodell-Download ist für diese Vorschau noch nicht freigeschaltet.");
        }
    }
    // Die feste Adresse zählt, nicht die Umgebung
    let env = |k: &str| (k == tell_win::model_setup::MANIFEST_URL_ENV).then(|| "http://127.0.0.1:9/m.json".to_string());
    assert_eq!(tell_win::model_setup::manifest_url(&env), tell_win::model_setup::DEFAULT_MANIFEST_URL);
    std::thread::sleep(Duration::from_millis(100));
    assert_eq!(server.hits.load(Ordering::SeqCst), 0, "Release-Build berührt das Netz ohne Pin und ohne https nicht");
}

#[cfg(feature = "test-model-feed")]
mod model {
    use super::*;
    use std::sync::Mutex;
    use tell_win::model_download::PACKAGE_MARKER;
    use tell_win::model_setup::RunEnd;

    struct Fixture {
        _dir: tempfile::TempDir,
        home: std::path::PathBuf,
        server: ModelServer,
        setup: Arc<ModelSetup>,
        ends: Arc<Mutex<Vec<RunEnd>>>,
        client: Client,
    }

    fn fixture(manifest_name: &str, installed: bool) -> Fixture {
        fixture_with(ModelServer::start(manifest_name, 600 * 1024), installed, None)
    }

    fn fixture_with(server: ModelServer, installed: bool, pin: Option<String>) -> Fixture {
        let dir = tempfile::tempdir().unwrap();
        let home = dir.path().to_path_buf();
        let ends = Arc::new(Mutex::new(vec![]));
        let seen = ends.clone();
        let setup = ModelSetup::new(
            ModelSetupOptions {
                transport: Arc::new(HttpTransport::new().with_timeouts(Duration::from_secs(3), Duration::from_secs(3))),
                manifest_url: server.manifest_url(),
                models_root: home.join("models"),
                model_name: MODEL_NAME.into(),
                installed,
                retry: RetryPolicy::none(),
                expected_manifest_sha256: pin,
            },
            move |end| seen.lock().unwrap().push(end),
        );
        let client = Client::start(App::new(&home, Arc::new(NoPlatform), Extensions::default()).with_model_setup(setup.clone()));
        Fixture { _dir: dir, home, server, setup, ends, client }
    }

    impl Fixture {
        /// Jeder Lauf meldet sein Ende genau einmal; die Meldung kommt kurz nach dem Zustand
        fn expect_ends(&self, want: &[RunEnd]) {
            let end = Instant::now() + Duration::from_secs(2);
            while self.ends.lock().unwrap().len() < want.len() && Instant::now() < end {
                std::thread::sleep(Duration::from_millis(5));
            }
            assert_eq!(*self.ends.lock().unwrap(), want);
        }
    }

    #[test]
    fn model_download_flow_idle_downloading_verifying_ready() {
        let f = fixture(MODEL_NAME, false);
        let c = &f.client;
        let st = c.ok("GET", "/api/status", None);
        assert_eq!(st["modelDownload"]["state"], "idle");
        assert_eq!(st["modelInstalled"], false);
        assert_eq!(f.server.hits.load(Ordering::SeqCst), 0, "kein Netz ohne Start");

        f.server.drip_ms.store(8, Ordering::SeqCst);
        let started = c.ok("POST", "/api/model/download", Some(&json!({})));
        assert_eq!(started["state"], "downloading");
        let mid = c.until("Fortschritt mitten im Download", 15_000, |d| d["state"] == "downloading" && d["done"].as_u64().is_some_and(|n| n > 0 && n < f.server.total_bytes));
        assert_eq!(mid["total"].as_u64(), Some(f.server.total_bytes));
        assert!(mid["percent"].as_u64().is_some_and(|p| p < 100));
        // Ein zweiter Start während des Laufs startet nichts doppelt
        assert_eq!(c.ok("POST", "/api/model/download", None)["state"], "downloading");
        f.server.drip_ms.store(0, Ordering::SeqCst);

        let done = c.until("ready", 20_000, |d| d["state"] == "ready");
        assert_eq!(done["installed"], true);
        assert_eq!(f.setup.trail(), ["idle", "downloading", "verifying", "installing", "ready"], "Zustandsfolge des Laufs");
        f.expect_ends(&[RunEnd::Ready]);
        let dir = f.home.join("models").join(MODEL_NAME);
        assert!(tell_core::asr::model_complete(&dir), "Parakeet-Dateien liegen fertig im Modellordner");
        assert_eq!(c.ok("GET", "/api/status", None)["modelInstalled"], true);
        // Nach `ready` lädt ein weiterer Start nichts mehr
        let hits = f.server.hits.load(Ordering::SeqCst);
        assert_eq!(c.ok("POST", "/api/model/download", None)["state"], "ready");
        std::thread::sleep(Duration::from_millis(100));
        assert_eq!(f.server.hits.load(Ordering::SeqCst), hits);
    }

    #[test]
    fn model_download_cancel_then_retry_resumes() {
        let f = fixture(MODEL_NAME, false);
        let c = &f.client;
        f.server.drip_ms.store(25, Ordering::SeqCst);
        c.ok("POST", "/api/model/download", None);
        c.until("lädt", 15_000, |d| d["state"] == "downloading" && d["done"].as_u64().is_some_and(|n| n > 0));
        f.expect_ends(&[]);
        let t = Instant::now();
        let cancel = c.ok("POST", "/api/model/cancel", Some(&json!({})));
        assert_eq!(cancel["state"], "cancelling", "Zwischenzustand, bis der Lauf sauber endet: {cancel}");
        c.until("cancelled", 5_000, |d| d["state"] == "cancelled");
        assert!(t.elapsed() < Duration::from_secs(4), "Abbruch hängt nicht");
        assert_eq!(f.setup.trail().last(), Some(&"idle"), "Abbruch räumt auf: {:?}", f.setup.trail());
        assert!(f.setup.trail().contains(&"cancelled"));
        f.expect_ends(&[RunEnd::Cancelled]);
        assert!(!tell_core::asr::model_complete(&f.home.join("models").join(MODEL_NAME)));
        // Der angefangene Teil bleibt liegen; der Server-Thread des abgebrochenen Laufs ist danach still
        let part = tell_win::model_download::staging_dir(&f.home.join("models"), MODEL_NAME).join("encoder.int8.onnx.part");
        let kept = std::fs::metadata(&part).map(|m| m.len()).unwrap_or(0);
        assert!(kept > 0, "Teil-Datei nach Abbruch fehlt");
        std::thread::sleep(Duration::from_millis(300));
        let sent_before = f.server.bytes_sent.load(Ordering::SeqCst);
        assert_eq!(f.server.range_hits.load(Ordering::SeqCst), 0);

        f.server.drip_ms.store(0, Ordering::SeqCst);
        c.ok("POST", "/api/model/download", None);
        c.until("ready nach erneutem Start", 20_000, |d| d["state"] == "ready");
        f.expect_ends(&[RunEnd::Cancelled, RunEnd::Ready]);
        // Echte Fortsetzung: `Range` ab dem Rest, nur die fehlenden Bytes kommen noch einmal
        let total = f.server.total_bytes;
        let sent_after = f.server.bytes_sent.load(Ordering::SeqCst);
        assert!(f.server.range_hits.load(Ordering::SeqCst) > 0, "kein `Range`-Abruf beim zweiten Versuch");
        assert!(sent_after < 2 * total, "{sent_after} Bytes gesendet: Neustart statt Fortsetzung");
        assert_eq!(sent_after - sent_before, total - kept, "zweiter Lauf lädt genau den Rest ({kept} Bytes lagen schon da)");
    }

    #[test]
    fn model_download_cancel_while_fetching_manifest() {
        let f = fixture(MODEL_NAME, false);
        let c = &f.client;
        // Der Server hält das Manifest zurück: der Abbruch trifft sicher die Phase vor dem Downloader
        f.server.manifest_delay_ms.store(1_200, Ordering::SeqCst);
        c.ok("POST", "/api/model/download", None);
        c.until("Manifest wird geholt", 2_000, |d| d["preparing"] == true);
        let end = Instant::now() + Duration::from_secs(2);
        while f.server.hits.load(Ordering::SeqCst) == 0 {
            assert!(Instant::now() < end, "Manifest-Anfrage kommt nicht an");
            std::thread::sleep(Duration::from_millis(5));
        }
        let cancel = c.ok("POST", "/api/model/cancel", None);
        assert_eq!(cancel["state"], "cancelling", "{cancel}");
        assert_eq!(c.download()["state"], "cancelling", "bleibt sichtbar, solange das Manifest noch unterwegs ist");
        c.until("cancelled", 5_000, |d| d["state"] == "cancelled");
        std::thread::sleep(Duration::from_millis(100));
        assert_eq!(f.server.hits.load(Ordering::SeqCst), 1, "nach dem Abbruch keine Datei mehr angefragt");
        assert_eq!(f.server.bytes_sent.load(Ordering::SeqCst), 0);
        assert!(!tell_core::asr::model_complete(&f.home.join("models").join(MODEL_NAME)));
        f.expect_ends(&[RunEnd::Cancelled]);
    }

    #[test]
    fn model_download_manifest_pin_accepts_exact_bytes_only() {
        // Passender Pin: läuft durch
        let server = ModelServer::start(MODEL_NAME, 64 * 1024);
        let pin = server.manifest_sha256();
        let f = fixture_with(server, false, Some(pin.to_ascii_uppercase()));
        f.client.ok("POST", "/api/model/download", None);
        f.client.until("ready mit passendem Pin", 20_000, |d| d["state"] == "ready");
        f.expect_ends(&[RunEnd::Ready]);

        // Manifest nach dem Pinnen verändert (gültiges JSON, gleicher Name, nur ein Leerzeichen mehr): fail-closed
        let server = ModelServer::start(MODEL_NAME, 64 * 1024);
        let pin = server.manifest_sha256();
        let mut tampered = serde_json::to_vec(&server.manifest_json()).unwrap();
        tampered.push(b' ');
        server.set_manifest(tampered);
        assert_ne!(server.manifest_sha256(), pin);
        let f = fixture_with(server, false, Some(pin));
        f.client.ok("POST", "/api/model/download", None);
        let failed = f.client.until("failed bei falschem Manifest-Hash", 10_000, |d| d["state"] == "failed");
        assert_eq!(failed["reason"], "manifest", "{failed}");
        assert_eq!(failed["retryable"], false);
        assert!(failed["message"].as_str().is_some_and(|m| m.contains("SHA-256 des Manifests")), "{failed}");
        std::thread::sleep(Duration::from_millis(100));
        assert_eq!(f.server.hits.load(Ordering::SeqCst), 1, "keine Datei nach falschem Manifest");
        f.expect_ends(&[RunEnd::Failed]);
        assert!(!f.home.join("models").join(MODEL_NAME).exists());
    }

    #[test]
    fn model_download_rejects_file_urls_on_another_origin() {
        // Ein zweiter, echter Server liefert dieselben Bytes: ohne Prüfung käme die Datei von dort und alles wäre „ready“
        let foreign = ModelServer::start(MODEL_NAME, 64 * 1024);
        let server = ModelServer::start(MODEL_NAME, 64 * 1024);
        let mut manifest = server.manifest_json();
        manifest["files"][0]["url"] = json!(format!("http://{}/m/encoder.int8.onnx", foreign.addr));
        server.set_manifest(serde_json::to_vec(&manifest).unwrap());
        let f = fixture_with(server, false, None);
        f.client.ok("POST", "/api/model/download", None);
        let failed = f.client.until("failed bei fremdem Ursprung", 10_000, |d| d["state"] == "failed");
        assert_eq!(failed["reason"], "manifest", "{failed}");
        assert!(failed["message"].as_str().is_some_and(|m| m.contains("anderen Server")), "{failed}");
        std::thread::sleep(Duration::from_millis(100));
        assert_eq!(foreign.hits.load(Ordering::SeqCst), 0, "fremder Server nie kontaktiert");
        assert_eq!(f.server.hits.load(Ordering::SeqCst), 1, "nur das Manifest geladen");
        f.expect_ends(&[RunEnd::Failed]);

        // Gleicher Ursprung mit absoluter Adresse bleibt erlaubt
        let server = ModelServer::start(MODEL_NAME, 64 * 1024);
        let mut manifest = server.manifest_json();
        manifest["files"][0]["url"] = json!(format!("http://{}/m/encoder.int8.onnx", server.addr));
        server.set_manifest(serde_json::to_vec(&manifest).unwrap());
        let f = fixture_with(server, false, None);
        f.client.ok("POST", "/api/model/download", None);
        f.client.until("ready bei gleichem Ursprung", 20_000, |d| d["state"] == "ready");
    }

    #[test]
    fn model_download_failed_then_retry() {
        let f = fixture(MODEL_NAME, false);
        let c = &f.client;
        f.server.fail.store(503, Ordering::SeqCst);
        c.ok("POST", "/api/model/download", None);
        let failed = c.until("failed", 10_000, |d| d["state"] == "failed");
        assert_eq!(failed["retryable"], true);
        assert!(failed["message"].as_str().is_some_and(|m| m.contains("HTTP 503")), "lesbare deutsche Meldung: {failed}");
        assert_eq!(failed["installed"], false);

        f.server.fail.store(0, Ordering::SeqCst);
        c.ok("POST", "/api/model/download", None);
        c.until("ready nach Wiederholen", 20_000, |d| d["state"] == "ready");
        f.expect_ends(&[RunEnd::Failed, RunEnd::Ready]);
    }

    #[test]
    fn model_download_rejects_foreign_manifest_and_offline_server() {
        let f = fixture("anderes-modell", false);
        f.client.ok("POST", "/api/model/download", None);
        let failed = f.client.until("failed", 10_000, |d| d["state"] == "failed");
        assert_eq!(failed["reason"], "manifest", "{failed}");
        assert_eq!(failed["retryable"], false);
        assert!(!f.home.join("models").join("anderes-modell").exists(), "nichts unter fremdem Namen abgelegt");

        // Server weg (Port geschlossen): sauber `failed`, kein Hängen
        let dir = tempfile::tempdir().unwrap();
        let closed = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap();
        let setup = ModelSetup::new(
            ModelSetupOptions {
                transport: Arc::new(HttpTransport::new().with_timeouts(Duration::from_secs(2), Duration::from_secs(2))),
                manifest_url: format!("http://{closed}/m/manifest.json"),
                models_root: dir.path().join("models"),
                model_name: MODEL_NAME.into(),
                installed: false,
                retry: RetryPolicy::none(),
                expected_manifest_sha256: None,
            },
            |_| {},
        );
        let c = Client::start(App::new(dir.path(), Arc::new(NoPlatform), Extensions::default()).with_model_setup(setup));
        c.ok("POST", "/api/model/download", None);
        let offline = c.until("offline -> failed", 8_000, |d| d["state"] == "failed");
        assert!(["network", "timeout"].contains(&offline["reason"].as_str().unwrap()), "{offline}");
        assert_eq!(offline["retryable"], true);
    }

    #[test]
    fn installed_model_is_ready_at_once_and_marker_stays_linked() {
        let f = fixture(MODEL_NAME, true);
        let st = f.client.ok("GET", "/api/status", None);
        assert_eq!(st["modelDownload"]["state"], "ready");
        assert_eq!(st["modelInstalled"], true);
        assert_eq!(f.client.ok("POST", "/api/model/download", None)["state"], "ready");
        assert_eq!(f.client.ok("POST", "/api/model/cancel", None)["state"], "ready");
        std::thread::sleep(Duration::from_millis(100));
        assert_eq!(f.server.hits.load(Ordering::SeqCst), 0, "kein Download, wenn das Modell schon da ist");

        // Die Kennung, nach der `packaging/package*.ps1` sucht, steht im Status und im gelinkten Programm
        assert_eq!(st["modelDownload"]["downloader"], PACKAGE_MARKER);
        assert_eq!(PACKAGE_MARKER, "tell-first-run-model-download/v1", "muss zu packaging/package*.ps1 passen");
        let exe = std::fs::read(std::env::current_exe().unwrap()).unwrap();
        assert!(exe.windows(PACKAGE_MARKER.len()).any(|w| w == PACKAGE_MARKER.as_bytes()), "Kennung fehlt im gelinkten Programm");
        for script in ["packaging/package.ps1", "packaging/package-msix.ps1"] {
            let text = std::fs::read_to_string(Path::new(env!("CARGO_MANIFEST_DIR")).join(script)).unwrap();
            assert!(text.contains(PACKAGE_MARKER), "{script} prüft eine andere Kennung");
        }
    }

    #[test]
    fn model_routes_need_token_and_platform() {
        let f = fixture(MODEL_NAME, false);
        let anon = Client { authority: f.client.authority.clone(), token: String::new() };
        assert_eq!(anon.json("POST", "/api/model/download", None).0, 401);
        assert_eq!(anon.json("POST", "/api/model/cancel", None).0, 401);
        std::thread::sleep(Duration::from_millis(100));
        assert_eq!(f.server.hits.load(Ordering::SeqCst), 0, "ohne Token startet nichts");
        // GET auf die schreibenden Routen startet nichts (ein <img> kann nur GET)
        assert_ne!(f.client.json("GET", "/api/model/download", None).0, 200);
        assert_eq!(f.server.hits.load(Ordering::SeqCst), 0);

        // Ohne Erststart-Download (andere Plattform): 503, kein `modelDownload` im Status
        let dir = tempfile::tempdir().unwrap();
        let c = Client::start(App::new(dir.path(), Arc::new(NoPlatform), Extensions::default()));
        assert_eq!(c.json("POST", "/api/model/download", None).0, 503);
        assert!(c.ok("GET", "/api/status", None).get("modelDownload").is_none());
    }
}
