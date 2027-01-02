//! Browser-Fixture für `tests/ui_model_mode_e2e.mjs`: der echte Loopback-Server (`Server::start` mit `App`) samt echtem
//! Erststart-Download (`ModelSetup`, `ModelDownloader`, TCP-Transport) gegen einen echten HTTP-Modellserver auf 127.0.0.1.
//! Synthetisch sind nur die Modelldateien und das Laden der Erkennung (`engineReady` wird nach `ready` wahr).
//!
//!   cargo run --features test-model-feed --example model-ui-e2e -- [--installed]
//!
//! Schreibt eine Zeile `{"ui": "<Sitzungsadresse>", "ctl": "<Steueradresse des Modellservers>", "home": "<Datenordner>"}`
//! und läuft, bis stdin endet; danach räumt es den Datenordner auf.

#[path = "../tests/support/model_server.rs"]
mod model_server;
#[path = "../tests/support/fixture_end.rs"]
mod fixture_end;

use model_server::{ModelServer, MODEL_NAME};
use serde_json::{json, Value};
use std::{
    io::Read,
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc,
    },
    time::Duration,
};
use tell_win::{
    model_download::{HttpTransport, RetryPolicy},
    model_setup::{ModelSetup, ModelSetupOptions, RunEnd},
    server::{App, Extensions, Platform, Server},
};

struct Fixture {
    engine_ready: Arc<AtomicBool>,
}

impl Platform for Fixture {
    fn status(&self) -> Value {
        let ready = self.engine_ready.load(Ordering::SeqCst);
        let mut status = json!({"engineReady": ready, "modelLoaded": ready, "recording": false, "busy": false});
        if !ready {
            // Wie unter Windows: Ohne Modell scheitert das Laden beim Start, der Fehler steht auch während des Downloads da
            status["modelError"] = json!("Sprachmodell fehlt");
        }
        status
    }
}

fn main() {
    let installed = std::env::args().any(|a| a == "--installed");
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path();
    let server = ModelServer::start(MODEL_NAME, 3 * 1024 * 1024);
    let engine_ready = Arc::new(AtomicBool::new(installed));
    let loaded = engine_ready.clone();
    let setup = ModelSetup::new(
        ModelSetupOptions {
            transport: Arc::new(HttpTransport::new().with_timeouts(Duration::from_secs(3), Duration::from_secs(5))),
            manifest_url: server.manifest_url(),
            models_root: home.join("models"),
            model_name: MODEL_NAME.into(),
            installed,
            retry: RetryPolicy::none(),
            expected_manifest_sha256: None,
        },
        move |end| loaded.store(end == RunEnd::Ready, Ordering::SeqCst),
    );
    let app = App::new(home, Arc::new(Fixture { engine_ready }), Extensions::default()).with_model_setup(setup);
    app.route("POST", "/api/config", &json!({"onboardingDone": true})).unwrap();
    let rpc = Server::start(app).unwrap();
    println!("{}", json!({"ui": format!("{}{}", rpc.url, rpc.ui_path), "ctl": format!("http://{}/__ctl", server.addr), "home": home.display().to_string()}));
    // Läuft, bis der Aufrufer stdin schließt (oder den Prozess beendet)
    let _ = std::io::stdin().read_to_end(&mut Vec::new());
    fixture_end::clean_up(dir);
}
