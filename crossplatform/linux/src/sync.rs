//! Geräte-Sync unter Linux: der Abgleich aus `tell_desktop::extensions` mit Schlüsselbund ([`crate::sealer`]) und Relay über
//! HTTPS ([`crate::relay_http`]). Dazu kommt nur, was die Oberfläche hier zusätzlich wissen muss: wo der Schlüssel liegt.

use crate::{
    relay_http::CurlHttp,
    sealer::{storage, LinuxSealer, Storage},
};
use serde_json::{json, Value};
use std::{
    fs, io,
    path::{Path, PathBuf},
    sync::{Arc, Once},
    time::{Duration, Instant, SystemTime},
};
use tell_core::connections::privacy_locked;
use tell_desktop::{
    extensions::{SyncExtension, SyncRunner},
    server::{Extension, RpcResult},
    sync::{request_wake, sync_once, RelayClient, RelayHttp, SyncError, SyncPairing, SyncReport, BACKGROUND_INTERVAL},
};
use url::Url;

pub const FILE_WARNING: &str = "Kein Schlüsselbund gefunden: Der Sync-Schlüssel liegt als Datei auf diesem Gerät, geschützt nur durch die Dateirechte (0600). Richte GNOME Keyring, KWallet oder KeePassXC ein, dann zieht er beim nächsten Abgleich um.";
pub const FILE_NOTICE: &str = "Kein Schlüsselbund gefunden: Der Sync-Schlüssel käme als Datei auf dieses Gerät, geschützt nur durch die Dateirechte (0600). Mit GNOME Keyring, KWallet oder KeePassXC liegt er sicherer.";

/// Darf dieser PC gerade abgleichen? Fail-closed: Datenschutzsperre, Inkognito oder unlesbare/kaputte `config.json`
/// blockieren jeden Upload (0 Bytes ans Relay).
pub fn sync_blocked(home: &Path) -> Option<&'static str> {
    if privacy_locked(home) {
        return Some("Geräte-Sync pausiert: Datenschutzsperre ist aktiv.");
    }
    let cfg_path = home.join("config.json");
    match fs::read(&cfg_path) {
        Err(e) if e.kind() == io::ErrorKind::NotFound => None,
        Err(_) => Some("Geräte-Sync pausiert: Einstellungen nicht lesbar."),
        Ok(bytes) => match serde_json::from_slice::<Value>(&bytes) {
            Ok(Value::Object(obj)) => match obj.get("incognito") {
                None | Some(Value::Bool(false)) => None,
                Some(Value::Bool(true)) => Some("Geräte-Sync pausiert: Inkognito ist aktiv."),
                Some(_) => Some("Geräte-Sync pausiert: Einstellungen beschädigt."),
            },
            _ => Some("Geräte-Sync pausiert: Einstellungen beschädigt."),
        },
    }
}

/// Prüft die Upload-Sperre noch einmal unmittelbar vor jeder einzelnen Relay-Anfrage (fängt Umschalten mitten im Abgleich ab).
struct GuardedHttp {
    inner: CurlHttp,
    home: PathBuf,
}

impl RelayHttp for GuardedHttp {
    fn request(&self, method: &str, url: &Url, bearer: &str, content_type: Option<&str>, body: &[u8]) -> tell_desktop::sync::Result<(u32, Vec<u8>)> {
        if let Some(reason) = sync_blocked(&self.home) {
            return Err(SyncError::Io(io::Error::new(io::ErrorKind::PermissionDenied, reason)));
        }
        self.inner.request(method, url, bearer, content_type, body)
    }
}

/// Jede Anfrage über `curl`, profilgebunden gegen Datenschutzsperre und Inkognito abgesichert
pub struct CurlRunner {
    pub home: PathBuf,
    pub http: CurlHttp,
}

impl CurlRunner {
    pub fn new(home: &Path, http: CurlHttp) -> Self {
        Self { home: home.to_path_buf(), http }
    }
}

impl SyncRunner for CurlRunner {
    fn run_once(&self, home: &Path, pairing: &SyncPairing) -> Result<SyncReport, String> {
        if let Some(reason) = sync_blocked(home) {
            return Err(reason.into());
        }
        let http = GuardedHttp { inner: self.http.clone(), home: home.to_path_buf() };
        let relay = RelayClient::new(pairing, http).map_err(|e| e.to_string())?;
        sync_once(home, &relay).map_err(|e| e.to_string())
    }
    fn clear_vault(&self, pairing: &SyncPairing) -> Result<usize, String> {
        if let Some(reason) = sync_blocked(&self.home) {
            return Err(reason.into());
        }
        let http = GuardedHttp { inner: self.http.clone(), home: self.home.clone() };
        RelayClient::new(pairing, http).and_then(|relay| relay.clear_all()).map_err(|e| e.to_string())
    }
}

pub struct LinuxSync {
    inner: SyncExtension,
    sealer: Arc<LinuxSealer>,
}

impl LinuxSync {
    pub fn new(home: &Path, sealer: LinuxSealer, runner: Arc<dyn SyncRunner>) -> Self {
        Self::with_interval(home, sealer, runner, BACKGROUND_INTERVAL)
    }

    pub fn with_interval(home: &Path, sealer: LinuxSealer, runner: Arc<dyn SyncRunner>, interval: Duration) -> Self {
        let sealer = Arc::new(sealer);
        Self { inner: SyncExtension::with_sealer(home, runner, sealer.clone(), interval), sealer }
    }

    /// `keyStorage` (`keyring`, `file` oder `null`) und, wenn der Schlüssel nicht im Schlüsselbund liegt, `warning`
    fn add_storage(&self, status: &mut Value) {
        let (place, warning) = match storage(&self.sealer.pairing) {
            Ok(Some(Storage::Keyring)) => (json!("keyring"), None),
            Ok(Some(Storage::File)) => (json!("file"), Some(FILE_WARNING)),
            Ok(None) => (Value::Null, self.sealer.absent().then_some(FILE_NOTICE)),
            Err(_) => (Value::Null, None), // unlesbar: das meldet schon `phase: "error"`
        };
        status["keyStorage"] = place;
        status["warning"] = json!(warning);
    }
}

impl Extension for LinuxSync {
    fn handle(&self, method: &str, path: &str, body: &Value) -> RpcResult {
        let mut answer = self.inner.handle(method, path, body)?;
        // Nur der Stand selbst (auch als Antwort auf Einrichten, Koppeln, Wechseln) trägt `phase`
        if answer.get("phase").is_some() {
            self.add_storage(&mut answer);
        }
        Ok(answer)
    }
}

/// Nach dem Aufwachen bald abgleichen, wie unter Windows. Die Uhr läuft im Schlaf weiter, `Instant` unter Linux nicht. Wird die
/// Uhr nur gestellt, kostet das einen Abgleich zu viel.
pub fn watch_resume() {
    const TICK: Duration = Duration::from_secs(20);
    static ONCE: Once = Once::new();
    ONCE.call_once(|| {
        let watch = || loop {
            let (clock, awake) = (SystemTime::now(), Instant::now());
            std::thread::sleep(TICK);
            if slept(clock.elapsed().unwrap_or_default(), awake.elapsed()) {
                request_wake();
            }
        };
        let _ = std::thread::Builder::new().name("tell-sync-resume".into()).spawn(watch);
    });
}

fn slept(clock: Duration, awake: Duration) -> bool {
    clock > awake + Duration::from_secs(30)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_a_real_gap_counts_as_sleep() {
        let s = Duration::from_secs;
        assert!(slept(s(3600), s(20)));
        assert!(!slept(s(21), s(20)) && !slept(s(0), s(20)), "normaler Takt oder zurückgestellte Uhr");
    }

    #[test]
    fn sync_blocked_is_fail_closed_on_lock_incognito_and_bad_config() {
        let dir = tempfile::tempdir().unwrap();
        assert_eq!(sync_blocked(dir.path()), None);
        fs::write(dir.path().join("config.json"), br#"{"incognito": "yes"}"#).unwrap();
        assert!(sync_blocked(dir.path()).is_some());
        fs::write(dir.path().join("config.json"), br#"{"incognito": false}"#).unwrap();
        assert_eq!(sync_blocked(dir.path()), None);
        let guarded = GuardedHttp { inner: CurlHttp { program: dir.path().join("no-curl"), ..CurlHttp::new(dir.path()) }, home: dir.path().to_path_buf() };
        tell_core::connections::set_privacy_lock(dir.path(), true).unwrap();
        let err = guarded.request("PUT", &Url::parse("https://localhost/v1/vault/x/blobs/a").unwrap(), "t", None, b"x").unwrap_err();
        assert!(err.to_string().contains("Datenschutzsperre"), "{err}");
    }
}
