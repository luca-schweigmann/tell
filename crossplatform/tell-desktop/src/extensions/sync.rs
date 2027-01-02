//! TellSync-Adapter: Kopplung, Status und Abgleich unter `/api/sync`.
//!
//! `pairing.json` enthält den Tresor-Schlüssel und liegt deshalb versiegelt auf der Platte (DPAPI unter Windows, siehe
//! `sync::dpapi`); eine alte Klartext-Datei wird beim ersten Lesen versiegelt. Ein Hintergrund-Thread gleicht alle
//! [`BACKGROUND_INTERVAL`] und kurz nach dem Aufwachen aus dem Energiesparmodus ab; er endet, sobald die Erweiterung
//! freigegeben wird. Eine unlesbare Kopplung (DPAPI-Fehler, beschädigte Datei) wird gemeldet und nie still überschrieben.

use crate::server::{Extension, RpcError, RpcResult};
use crate::sync::{
    forget_vault, has_quarantine, notify_stop, sleep_unless_stopped, wait_for_wake, wait_for_wake_or_stop, SyncKey, SyncPairing, SyncReport, BACKGROUND_INTERVAL,
    DEFAULT_RELAY, WAKE_DELAY,
};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, Weak};
use std::thread::JoinHandle;
use std::time::Duration;
use tell_core::connections::{sealer, unseal, write_secret, Opened, Sealer};

use super::epoch_sec;

/// Wort, das zum Leeren des Tresors eingetippt werden muss
pub const CLEAR_CONFIRMATION: &str = "LEEREN";

/// Was zu tun ist, wenn die gespeicherte Kopplung nicht lesbar ist
const UNREADABLE_HINT: &str = "Unter „Einstellungen › Geräte-Sync“ erneut prüfen oder neu einrichten.";

pub trait SyncRunner: Send + Sync {
    fn run_once(&self, home: &Path, pairing: &SyncPairing) -> Result<SyncReport, String>;
    /// Alle verschlüsselten Blobs des Tresors auf dem Relay löschen. Rückgabe: Anzahl.
    fn clear_vault(&self, _pairing: &SyncPairing) -> Result<usize, String> {
        Err("Tresor leeren braucht das Windows-Netz (WinHTTP).".into())
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct StoredSync {
    uri: String,
    #[serde(default)]
    last_sync: Option<f64>,
    #[serde(default)]
    last_summary: Option<String>,
    #[serde(default = "yes")]
    background: bool,
    #[serde(default)]
    last_error: Option<String>,
}
fn yes() -> bool {
    true
}
impl StoredSync {
    fn new(pairing: &SyncPairing, summary: &str) -> Self {
        Self { uri: pairing.uri(), last_sync: None, last_summary: Some(summary.into()), background: true, last_error: None }
    }
}

struct Shared {
    home: PathBuf,
    runner: Arc<dyn SyncRunner>,
    syncing: AtomicBool,
    io_lock: Mutex<()>,
    interval: Duration,
    /// `None`: Versiegelung des Prozesses ([`sealer`])
    sealer: Option<Arc<dyn Sealer>>,
}

/// Gibt die Sperre ausdrücklich frei: Ein gerade gestarteter Prozess erbt die Datei bis zu seinem `exec` und hielte sie sonst
/// über das Schließen hinaus gesperrt.
struct LockGuard(fs::File);
impl Drop for LockGuard {
    fn drop(&mut self) {
        let _ = self.0.unlock();
    }
}

/// Hält den Abgleich-Riegel (`syncing`) lokal und prozessübergreifend (`sync.lock`) und gibt beides beim Verlassen frei,
/// auch wenn der Runner in Panik gerät.
struct Busy<'a> {
    flag: &'a AtomicBool,
    _file: Option<LockGuard>,
}
impl Drop for Busy<'_> {
    fn drop(&mut self) {
        self._file.take();
        self.flag.store(false, Ordering::Release);
    }
}

pub struct SyncExtension {
    shared: Arc<Shared>,
    /// Nur für diese Instanz: beendet ihren Hintergrund-Thread
    stop: Arc<AtomicBool>,
    worker: Option<JoinHandle<()>>,
}

impl SyncExtension {
    pub fn new(home: &Path, runner: Arc<dyn SyncRunner>) -> Self {
        Self::with_interval(home, runner, BACKGROUND_INTERVAL)
    }

    /// Mit eigenem Takt für den Hintergrund-Sync. Der Thread endet, sobald die Erweiterung freigegeben ist.
    pub fn with_interval(home: &Path, runner: Arc<dyn SyncRunner>, interval: Duration) -> Self {
        Self::start(home, runner, None, interval)
    }

    /// Eigene Versiegelung nur für die Kopplung. Linux: Tokens und Webhook-Secrets liest auch der Dienst, sie dürfen nicht am
    /// Schlüsselbund der Sitzung hängen.
    pub fn with_sealer(home: &Path, runner: Arc<dyn SyncRunner>, sealer: Arc<dyn Sealer>, interval: Duration) -> Self {
        Self::start(home, runner, Some(sealer), interval)
    }

    fn start(home: &Path, runner: Arc<dyn SyncRunner>, sealer: Option<Arc<dyn Sealer>>, interval: Duration) -> Self {
        let shared = Arc::new(Shared {
            home: home.to_path_buf(),
            runner,
            syncing: AtomicBool::new(false),
            io_lock: Mutex::new(()),
            interval,
            sealer,
        });
        let weak = Arc::downgrade(&shared);
        let stop = Arc::new(AtomicBool::new(false));
        let worker = {
            let stop = stop.clone();
            std::thread::Builder::new().name("tell-sync-background".into()).spawn(move || background(weak, interval, &stop)).ok()
        };
        Self { shared, stop, worker }
    }
}

impl Drop for SyncExtension {
    /// Hintergrund-Thread sofort wecken und auf sein Ende warten (ein laufender Abgleich darf zu Ende laufen)
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Release);
        notify_stop();
        if let Some(worker) = self.worker.take() {
            let _ = worker.join();
        }
    }
}

fn background(weak: Weak<Shared>, interval: Duration, stop: &AtomicBool) {
    let (mut seen, _) = wait_for_wake(0, Duration::ZERO);
    loop {
        let Some((now, woke)) = wait_for_wake_or_stop(seen, interval, stop) else { return };
        seen = now;
        if woke && !sleep_unless_stopped(WAKE_DELAY.min(interval), stop) {
            return;
        }
        match weak.upgrade() {
            // Eine Panik im Runner beendet nur diese Runde, nicht den Hintergrund-Sync
            Some(shared) => drop(std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| shared.background_round()))),
            None => return,
        }
    }
}

impl Shared {
    fn pairing_path(&self) -> PathBuf {
        self.home.join("data/sync/pairing.json")
    }

    fn sealer(&self) -> &dyn Sealer {
        self.sealer.as_deref().unwrap_or_else(|| sealer())
    }

    fn lock_io(&self) -> MutexGuard<'_, ()> {
        self.io_lock.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn load_stored(&self) -> Result<Option<StoredSync>, String> {
        self.load_locked(&self.lock_io())
    }

    /// `Ok(None)`: nicht eingerichtet. `Err`: Datei da, aber nicht entschlüsselbar oder beschädigt.
    /// Nur unter `io_lock`: Klartext wird hier versiegelt zurückgeschrieben und könnte sonst eine eben gelöschte Kopplung
    /// wieder anlegen oder eine neue überschreiben.
    fn load_locked(&self, _io: &MutexGuard<'_, ()>) -> Result<Option<StoredSync>, String> {
        read_stored(self.sealer(), &self.pairing_path())
    }

    /// Neue Kopplung darf eine vorhandene nur ersetzen, wenn diese lesbar ist (sonst bewusst erst „Trennen“)
    fn replaceable(&self, io: &MutexGuard<'_, ()>) -> Result<(), RpcError> {
        self.load_locked(io).map(drop).map_err(|e| RpcError(409, format!("{e} {UNREADABLE_HINT}")))
    }

    fn save_stored(&self, stored: &StoredSync) -> Result<(), RpcError> {
        let bytes = serde_json::to_vec_pretty(stored).map_err(|e| RpcError::failed(e.to_string()))?;
        write_secret(self.sealer(), &self.pairing_path(), &bytes).map_err(|e| RpcError::failed(e.to_string()))
    }

    fn update_stored(&self, f: impl FnOnce(&mut StoredSync)) {
        let io = self.lock_io();
        if let Ok(Some(mut stored)) = self.load_locked(&io) {
            f(&mut stored);
            let _ = self.save_stored(&stored);
        }
    }

    fn update_stored_checked(&self, f: impl FnOnce(&mut StoredSync)) -> Result<(), RpcError> {
        let io = self.lock_io();
        let mut stored = match self.load_locked(&io) {
            Ok(Some(stored)) => stored,
            Ok(None) => return Err(RpcError::bad("Geräte-Sync ist nicht eingerichtet.")),
            Err(e) => return Err(RpcError(409, format!("{e} {UNREADABLE_HINT}"))),
        };
        f(&mut stored);
        self.save_stored(&stored)
    }

    fn stored_pairing(&self) -> Result<(StoredSync, SyncPairing), RpcError> {
        let stored = match self.load_stored() {
            Ok(Some(stored)) => stored,
            Ok(None) => return Err(RpcError::bad("Geräte-Sync ist nicht eingerichtet.")),
            Err(e) => return Err(RpcError(409, format!("{e} {UNREADABLE_HINT}"))),
        };
        let pairing = SyncPairing::from_uri(&stored.uri).map_err(|e| RpcError::failed(e.to_string()))?;
        Ok((stored, pairing))
    }

    /// Stand ohne Geheimnisse: weder die 12 Wörter noch Kopplungs-Link oder QR-Code, die sie enthalten
    fn status_json(&self) -> RpcResult {
        let phase = if self.syncing.load(Ordering::Acquire) { "syncing" } else { "idle" };
        let interval_min = self.interval.as_secs() / 60;
        let stored = match self.load_stored() {
            Ok(Some(stored)) => stored,
            // Eingerichtet, aber unlesbar: als Fehler zeigen, damit niemand die Kopplung versehentlich neu anlegt
            Err(e) => {
                return Ok(json!({
                    "ok": true,
                    "available": true,
                    "enabled": true,
                    "phase": "error",
                    "relayUrl": Value::Null,
                    "lastSync": Value::Null,
                    "lastSummary": Value::Null,
                    "hasRecoveryKey": false,
                    "background": false,
                    "intervalMin": interval_min,
                    "lastError": e,
                }))
            }
            Ok(None) => return Ok(json!({
                "ok": true,
                "available": true,
                "enabled": false,
                "phase": "off",
                "relayUrl": DEFAULT_RELAY,
                "lastSync": Value::Null,
                "lastSummary": Value::Null,
                "hasRecoveryKey": false,
                "background": false,
                "intervalMin": interval_min,
                "lastError": Value::Null,
            })),
        };
        let pairing = SyncPairing::from_uri(&stored.uri).map_err(|e| RpcError::failed(e.to_string()))?;
        let relay_url = relay_of(&pairing);
        Ok(json!({
            "ok": true,
            "available": true,
            "enabled": true,
            "phase": phase,
            "relayUrl": relay_url,
            "lastSync": stored.last_sync,
            "lastSummary": stored.last_summary,
            "hasRecoveryKey": true,
            "background": stored.background,
            "intervalMin": interval_min,
            "lastError": stored.last_error,
        }))
    }

    /// Abgleich-Riegel nehmen (im Prozess und über `sync.lock` profilweit); `None`, wenn schon ein Abgleich oder eine
    /// exklusive Relay-Arbeit läuft (auch in einem zweiten `tell ui`-Fenster).
    fn begin(&self) -> Option<Busy<'_>> {
        if self.syncing.swap(true, Ordering::AcqRel) {
            return None;
        }
        let mut guard = Busy { flag: &self.syncing, _file: None };
        let _ = fs::create_dir_all(&self.home);
        let file = fs::File::options().create(true).truncate(false).write(true).open(self.home.join("sync.lock")).ok()?;
        file.try_lock().ok()?;
        guard._file = Some(LockGuard(file));
        Some(guard)
    }

    /// Abgleich, während der Aufrufer den Riegel hält; Ergebnis landet in der Kopplung
    fn sync_held(&self, pairing: &SyncPairing) -> Result<SyncReport, String> {
        let result = self.runner.run_once(&self.home, pairing);
        self.update_stored(|stored| match &result {
            Ok(report) => {
                stored.last_sync = Some(epoch_sec());
                let mut summary = format!("{} hochgeladen, {} empfangen", report.uploaded, report.downloaded);
                if report.quarantined > 0 {
                    summary.push_str(&format!(", {} noch nicht lesbar. Tell versucht es beim nächsten Abgleich erneut.", report.quarantined));
                }
                stored.last_summary = Some(summary);
                stored.last_error = None;
            }
            Err(e) => stored.last_error = Some(e.clone()),
        });
        result
    }

    fn background_round(&self) {
        let Some(_busy) = self.begin() else { return };
        let Some(stored) = self.load_stored().ok().flatten().filter(|s| s.background) else {
            return;
        };
        if let Ok(pairing) = SyncPairing::from_uri(&stored.uri) {
            let _ = self.sync_held(&pairing);
        }
    }

    /// Exklusiv gegen jeden Abgleich: Relay-Arbeit ohne parallelen Upload
    fn exclusive<T>(&self, f: impl FnOnce() -> Result<T, RpcError>) -> Result<T, RpcError> {
        let Some(_busy) = self.begin() else {
            return Err(RpcError(409, "Abgleich läuft gerade. Bitte gleich erneut versuchen.".into()));
        };
        f()
    }

    /// Neue Kopplung speichern und den ersten Abgleich machen, ohne dass ein Hintergrund-Abgleich dazwischenkommt
    fn install(&self, pairing: &SyncPairing, summary: &str) -> Result<(), RpcError> {
        self.exclusive(|| {
            {
                let io = self.lock_io();
                self.replaceable(&io)?;
                self.save_stored(&StoredSync::new(pairing, summary))?;
            }
            let _ = self.sync_held(pairing);
            Ok(())
        })
    }

    /// `false`: es war keine Kopplung da
    fn remove_pairing(&self) -> Result<bool, RpcError> {
        was_there(fs::remove_file(self.pairing_path()))
    }

    /// Unlesbare Kopplung als `pairing.json.broken-<Zeit>` beiseitelegen statt löschen: Nach einem DPAPI-Fehler kann sie
    /// wieder lesbar werden. Nur unter `io_lock`. `false`: es war keine da
    fn quarantine_pairing(&self) -> Result<bool, RpcError> {
        let path = self.pairing_path();
        // `rename` ersetzt vorhandene Dateien: zwei Reparaturen in einer Sekunde bekommen verschiedene Namen
        let mut stamp = epoch_sec() as u64;
        let mut aside = path.with_file_name(format!("pairing.json.broken-{stamp}"));
        while aside.exists() {
            stamp += 1;
            aside.set_file_name(format!("pairing.json.broken-{stamp}"));
        }
        was_there(fs::rename(&path, &aside))
    }
}

/// `false`: die Datei gab es nicht
fn was_there(done: std::io::Result<()>) -> Result<bool, RpcError> {
    match done {
        Ok(()) => Ok(true),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(false),
        Err(e) => Err(RpcError::failed(e.to_string())),
    }
}

fn read_stored(sealer: &dyn Sealer, path: &Path) -> Result<Option<StoredSync>, String> {
    let unreadable = |why: &str| format!("Die gespeicherte Sync-Kopplung ist nicht lesbar ({why}).");
    let bytes = match fs::read(path) {
        Ok(bytes) => bytes,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(unreadable(&e.to_string())),
    };
    let (bytes, legacy) = match unseal(sealer, &bytes).map_err(|e| unreadable(&e.to_string()))? {
        Opened::Sealed(plain) => (plain, false),
        Opened::Plain(plain) => (plain, sealer.scheme() != "plain"),
    };
    let stored: StoredSync = serde_json::from_slice(&bytes).map_err(|_| unreadable("Datei beschädigt"))?;
    SyncPairing::from_uri(&stored.uri).map_err(|_| unreadable("Schlüssel ungültig"))?;
    if legacy {
        // Scheitert das Versiegeln (Platte voll), gilt der Schlüssel trotzdem. Das nächste Lesen versucht es wieder.
        let _ = write_secret(sealer, path, &bytes);
    }
    Ok(Some(stored))
}

fn relay_of(pairing: &SyncPairing) -> String {
    pairing.relay.as_ref().map(|u| u.as_str().trim_end_matches('/').to_string()).unwrap_or_else(|| DEFAULT_RELAY.to_string())
}

impl Extension for SyncExtension {
    fn handle(&self, method: &str, path: &str, body: &Value) -> RpcResult {
        let s = &*self.shared;
        match (method, path) {
            ("GET", "/api/sync") | ("GET", "/api/sync/status") => s.status_json(),
            ("POST", "/api/sync/create") => {
                let key = SyncKey::random().map_err(|e| RpcError::failed(e.to_string()))?;
                let relay = body["relayUrl"].as_str().map(str::trim).filter(|s| !s.is_empty());
                let pairing = SyncPairing::new(key, relay).map_err(|e| RpcError::bad(e.to_string()))?;
                s.install(&pairing, "Eingerichtet")?;
                // Nur diese direkte Create-Antwort enthält die 12 Wörter einmalig zur Sicherung.
                // `status_json()` und `GET /api/sync` bleiben strikt ohne Klartext-Wörter, auch ohne Kopplungs-Link.
                let mut status = s.status_json()?;
                status["recovery_words"] = json!(pairing.key.words());
                Ok(status)
            }
            ("POST", "/api/sync/recovery-words") => {
                if body["confirm"].as_bool() != Some(true) {
                    return Err(RpcError::bad("Bestätigung fehlt: confirm muss true sein."));
                }
                let (_, pairing) = s.stored_pairing()?;
                Ok(json!({ "ok": true, "recovery_words": pairing.key.words() }))
            }
            // Kopplungs-Link und QR-Code enthalten die 12 Wörter: nur auf Klick, nie im Status
            ("POST", "/api/sync/pairing") => {
                let (_, pairing) = s.stored_pairing()?;
                Ok(json!({ "ok": true, "pairingUri": pairing.uri(), "qrSvg": pairing.qr_svg().ok() }))
            }
            ("POST", "/api/sync/pair") => {
                let raw = body["input"]
                    .as_str()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .ok_or_else(|| RpcError::bad("Kopplungs-Link oder 12 Wörter fehlen."))?;
                let pairing = if raw.to_ascii_lowercase().starts_with("tell-sync://") {
                    SyncPairing::from_uri(raw).map_err(|_| RpcError::bad("Der Kopplungs-Link ist ungültig."))?
                } else {
                    let key = SyncKey::from_phrase(raw).map_err(|_| RpcError::bad("Die 12 Wiederherstellungs-Wörter sind ungültig."))?;
                    SyncPairing::new(key, None).map_err(|e| RpcError::bad(e.to_string()))?
                };
                s.install(&pairing, "Gekoppelt")?;
                s.status_json()
            }
            ("POST", "/api/sync/now") => {
                let report = s.exclusive(|| {
                    let (_, pairing) = s.stored_pairing()?;
                    s.sync_held(&pairing).map_err(|e| RpcError(503, e))
                })?;
                Ok(json!({
                    "ok": true,
                    "uploaded": report.uploaded,
                    "downloaded": report.downloaded,
                    "quarantined": report.quarantined,
                }))
            }
            ("POST", "/api/sync/background") => {
                let on = body["enabled"].as_bool().ok_or_else(|| RpcError::bad("enabled (true/false) fehlt."))?;
                s.exclusive(|| s.update_stored_checked(|stored| stored.background = on))?;
                s.status_json()
            }
            // Neuer Schlüssel: alter Tresor wird geleert, dieses Gerät lädt alles neu hoch, andere Geräte koppeln mit
            // den neuen 12 Wörtern (genau einmal in dieser Antwort).
            ("POST", "/api/sync/rotate-key") => {
                if body["confirm"].as_bool() != Some(true) {
                    return Err(RpcError::bad("Bestätigung fehlt: confirm muss true sein."));
                }
                let next = s.exclusive(|| {
                    let (before, old) = s.stored_pairing()?;
                    if has_quarantine(&s.home, &old.key).map_err(|e| RpcError::failed(e.to_string()))? {
                        return Err(RpcError(409, "Schlüssel unverändert. Pakete sind noch unlesbar. Bei Geräteverlust „Sync-Tresor leeren“ und dann „Neuen Sync starten“. Nur auf dem Relay gespeicherte Daten gehen dabei verloren.".into()));
                    }
                    let key = SyncKey::random().map_err(|e| RpcError::failed(e.to_string()))?;
                    let next = SyncPairing::new(key, Some(&relay_of(&old))).map_err(|e| RpcError::bad(e.to_string()))?;
                    s.runner.clear_vault(&old).map_err(|e| RpcError(503, format!("Alter Tresor konnte nicht geleert werden: {e}")))?;
                    forget_vault(&s.home, &old.key).map_err(|e| RpcError::failed(e.to_string()))?;
                    {
                        let io = s.lock_io();
                        // Während der Netzarbeit getrennt oder unlesbar geworden? Dann nichts anlegen oder überschreiben.
                        if !matches!(s.load_locked(&io), Ok(Some(now)) if now.uri == before.uri) {
                            return Err(RpcError(409, "Schlüssel nicht gewechselt: Der Geräte-Sync auf diesem Gerät hat sich währenddessen geändert. Der alte Tresor ist schon geleert.".into()));
                        }
                        s.save_stored(&StoredSync::new(&next, "Schlüssel erneuert"))?;
                    }
                    // Erster Upload mit dem neuen Schlüssel noch unter demselben Riegel
                    let _ = s.sync_held(&next);
                    Ok(next)
                })?;
                let mut status = s.status_json()?;
                status["recovery_words"] = json!(next.key.words());
                Ok(status)
            }
            // Alle verschlüsselten Daten im Tresor löschen und dieses Gerät trennen. Lokale Daten bleiben.
            ("POST", "/api/sync/clear-vault") => {
                if body["confirm"].as_str() != Some(CLEAR_CONFIRMATION) {
                    return Err(RpcError::bad(format!("Zum Leeren „{CLEAR_CONFIRMATION}“ eintippen.")));
                }
                let deleted = s.exclusive(|| {
                    let (_, pairing) = s.stored_pairing()?;
                    let n = s.runner.clear_vault(&pairing).map_err(|e| RpcError(503, format!("Tresor konnte nicht geleert werden: {e}")))?;
                    forget_vault(&s.home, &pairing.key).map_err(|e| RpcError::failed(e.to_string()))?;
                    let _io = s.lock_io();
                    s.remove_pairing()?;
                    Ok(n)
                })?;
                Ok(json!({ "ok": true, "deleted": deleted, "enabled": false }))
            }
            // Trennen, nie während eines Abgleichs. Mit `onlyIfUnreadable` (Reparatur) fällt die Entscheidung hier unter
            // `io_lock`: Ein lesbarer Schlüssel bleibt, auch wenn die Oberfläche ihn eben noch als unlesbar kannte, ein
            // unlesbarer wird beiseitegelegt. `removed` sagt, ob die Kopplung weg ist.
            ("POST", "/api/sync/disable") => {
                let repair = !matches!(body["onlyIfUnreadable"], Value::Null | Value::Bool(false));
                let removed = s.exclusive(|| {
                    let io = s.lock_io();
                    if !repair {
                        s.remove_pairing()
                    } else if s.load_locked(&io).is_err() {
                        s.quarantine_pairing()
                    } else {
                        Ok(false)
                    }
                })?;
                Ok(json!({ "ok": true, "removed": removed }))
            }
            _ => Err(RpcError(404, "Unbekannte Sync-Route".into())),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn test_sealer() {
        tell_core::connections::install_sealer(&crate::test_envelope::TestEnvelope);
    }

    struct Offline;
    impl SyncRunner for Offline {
        fn run_once(&self, _: &Path, _: &SyncPairing) -> Result<SyncReport, String> {
            Err("offline".into())
        }
        fn clear_vault(&self, _: &SyncPairing) -> Result<usize, String> {
            Ok(0)
        }
    }

    /// Erster Aufruf gerät in Panik, danach klappt jeder Abgleich
    struct PanicsOnce(AtomicBool);
    impl SyncRunner for PanicsOnce {
        fn run_once(&self, _: &Path, _: &SyncPairing) -> Result<SyncReport, String> {
            if !self.0.swap(true, Ordering::SeqCst) {
                panic!("Runner-Absturz");
            }
            Ok(SyncReport::default())
        }
    }

    #[test]
    fn a_panicking_sync_releases_the_lock() {
        test_sealer();
        let dir = tempfile::tempdir().unwrap();
        let ext = SyncExtension::new(dir.path(), Arc::new(PanicsOnce(AtomicBool::new(false))));
        let created = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| ext.handle("POST", "/api/sync/create", &Value::Null)));
        assert!(created.is_err(), "erster Abgleich sollte in Panik geraten");
        assert!(!ext.shared.syncing.load(Ordering::Acquire), "Riegel blieb nach der Panik gesetzt");
        assert_eq!(ext.handle("GET", "/api/sync", &Value::Null).unwrap()["phase"], "idle");
        assert_eq!(ext.handle("POST", "/api/sync/now", &Value::Null).unwrap()["ok"], true);
    }

    /// Die Kopie teilt sich die Sperre mit dem Original, genau wie ein Kindprozess zwischen `fork` und `exec`
    #[cfg(unix)]
    #[test]
    fn the_lock_is_free_at_once_even_if_a_forked_child_still_has_the_file() {
        let dir = tempfile::tempdir().unwrap();
        let ext = SyncExtension::new(dir.path(), Arc::new(Offline));
        let mut inherited = vec![];
        for round in 0..10 {
            let busy = ext.shared.begin().unwrap_or_else(|| panic!("Runde {round}: Sperre hängt am Kindprozess"));
            inherited.push(busy._file.as_ref().unwrap().0.try_clone().unwrap());
            let other = fs::File::open(dir.path().join("sync.lock")).unwrap();
            assert!(other.try_lock().is_err(), "Runde {round}: während des Abgleichs nicht gesperrt");
        }
    }

    #[test]
    fn setup_and_key_rotation_refuse_while_a_sync_holds_the_lock() {
        test_sealer();
        let dir = tempfile::tempdir().unwrap();
        let ext = SyncExtension::new(dir.path(), Arc::new(Offline));
        let busy = ext.shared.begin().unwrap();
        for route in ["/api/sync/create", "/api/sync/pair"] {
            let body = json!({"input": "abandon ".repeat(11) + "about"});
            assert_eq!(ext.handle("POST", route, &body).unwrap_err().0, 409, "{route}");
        }
        assert!(!dir.path().join("data/sync/pairing.json").exists(), "Kopplung trotz laufendem Abgleich gespeichert");
        drop(busy);
        assert_eq!(ext.handle("POST", "/api/sync/create", &Value::Null).unwrap()["enabled"], true);
        let busy = ext.shared.begin().unwrap();
        assert_eq!(ext.handle("POST", "/api/sync/rotate-key", &json!({"confirm": true})).unwrap_err().0, 409);
        drop(busy);
    }

    #[test]
    fn dropping_the_extension_ends_its_background_thread_at_once() {
        let dir = tempfile::tempdir().unwrap();
        let ext = SyncExtension::new(dir.path(), Arc::new(Offline));
        let stop = ext.stop.clone();
        let started = std::time::Instant::now();
        drop(ext);
        assert!(started.elapsed() < Duration::from_secs(5), "Drop wartete {:?}", started.elapsed());
        assert_eq!(Arc::strong_count(&stop), 1, "Hintergrund-Thread läuft noch");
    }

    const PAIRING: &str = "data/sync/pairing.json";

    #[test]
    fn key_rotation_keeps_the_vault_while_a_packet_is_quarantined() {
        test_sealer();
        let dir = tempfile::tempdir().unwrap();
        let ext = SyncExtension::new(dir.path(), Arc::new(Offline));
        let key = SyncKey::from_root([7; 16]);
        let uri = SyncPairing::new(key.clone(), None).unwrap().uri();
        ext.handle("POST", "/api/sync/pair", &json!({"input": uri})).unwrap();
        let file = dir.path().join("data/sync").join(key.vault_id()).join("replica.json");
        fs::create_dir_all(file.parent().unwrap()).unwrap();
        let mut replica = json!({
            "device":"test", "counter":0, "cursor":"1", "records":[], "baseline":[], "pending":[],
            "quarantine":["00000000000000000000000000000000.tsb"]
        });
        fs::write(&file, replica.to_string()).unwrap();
        let rotate = || ext.handle("POST", "/api/sync/rotate-key", &json!({"confirm":true}));
        assert_eq!(rotate().unwrap_err().0, 409);
        assert_eq!(ext.shared.stored_pairing().unwrap().1.uri(), uri);
        replica.as_object_mut().unwrap().remove("quarantine");
        fs::write(file, replica.to_string()).unwrap();
        rotate().unwrap();
        assert_ne!(ext.shared.stored_pairing().unwrap().1.uri(), uri);
    }

    #[test]
    fn only_the_explicit_request_returns_the_pairing_link() {
        test_sealer();
        let dir = tempfile::tempdir().unwrap();
        let ext = SyncExtension::new(dir.path(), Arc::new(Offline));
        assert_eq!(ext.handle("POST", "/api/sync/pairing", &Value::Null).unwrap_err().0, 400, "nicht eingerichtet");
        let key = SyncKey::from_root([7; 16]);
        let uri = SyncPairing::new(key.clone(), None).unwrap().uri();
        let paired = ext.handle("POST", "/api/sync/pair", &json!({"input": uri})).unwrap();
        let background = ext.handle("POST", "/api/sync/background", &json!({"enabled": false})).unwrap();
        let [status, alias] = ["/api/sync", "/api/sync/status"].map(|path| ext.handle("GET", path, &Value::Null).unwrap());
        for answer in [paired, background, status, alias] {
            assert!(answer.get("pairingUri").is_none() && answer.get("qrSvg").is_none(), "{answer}");
            let text = answer.to_string();
            assert!(!text.contains(&uri) && !text.contains(&key.phrase()) && !text.contains(&key.phrase().replace(' ', "-")), "{text}");
        }
        let shown = ext.handle("POST", "/api/sync/pairing", &Value::Null).unwrap();
        assert_eq!(shown["pairingUri"], uri);
        assert!(shown["qrSvg"].as_str().unwrap().starts_with("<svg"));
        fs::write(dir.path().join(PAIRING), [tell_core::connections::SEAL_MAGIC, b"kaputt"].concat()).unwrap();
        assert_eq!(ext.handle("POST", "/api/sync/pairing", &Value::Null).unwrap_err().0, 409, "unlesbar");
    }

    #[test]
    fn repair_moves_unreadable_pairings_aside_and_keeps_readable_ones() {
        test_sealer();
        let dir = tempfile::tempdir().unwrap();
        let ext = SyncExtension::new(dir.path(), Arc::new(Offline));
        let path = dir.path().join(PAIRING);
        let repair = || ext.handle("POST", "/api/sync/disable", &json!({"onlyIfUnreadable": true})).unwrap()["removed"].clone();
        assert_eq!(repair(), false, "nichts da");
        ext.handle("POST", "/api/sync/create", &Value::Null).unwrap();
        let intact = fs::read(&path).unwrap();
        assert_eq!(repair(), false);
        assert_eq!(fs::read(&path).unwrap(), intact, "lesbare Kopplung angefasst");
        let broken: Vec<Vec<u8>> = (0..3u8).map(|n| [tell_core::connections::SEAL_MAGIC, b"kaputt ", &[b'0' + n]].concat()).collect();
        for bytes in &broken {
            fs::write(&path, bytes).unwrap();
            assert_eq!(repair(), true);
            assert!(!path.exists());
        }
        let mut aside: Vec<PathBuf> = fs::read_dir(path.parent().unwrap()).unwrap().map(|e| e.unwrap().path()).collect();
        aside.retain(|p| p.file_name().unwrap().to_str().unwrap().strip_prefix("pairing.json.broken-").is_some_and(|s| s.parse::<u64>().is_ok()));
        aside.sort();
        assert_eq!(aside.iter().map(|p| fs::read(p).unwrap()).collect::<Vec<_>>(), broken, "jede unlesbare Kopplung bleibt als eigene Datei");
    }

    #[test]
    fn disconnecting_is_refused_while_a_sync_holds_the_lock() {
        test_sealer();
        let dir = tempfile::tempdir().unwrap();
        let ext = SyncExtension::new(dir.path(), Arc::new(Offline));
        ext.handle("POST", "/api/sync/create", &Value::Null).unwrap();
        let path = dir.path().join(PAIRING);
        for bytes in [fs::read(&path).unwrap(), [tell_core::connections::SEAL_MAGIC, b"kaputt"].concat()] {
            fs::write(&path, &bytes).unwrap();
            let busy = ext.shared.begin().unwrap();
            for body in [Value::Null, json!({"onlyIfUnreadable": true})] {
                assert_eq!(ext.handle("POST", "/api/sync/disable", &body).unwrap_err().0, 409, "{body}");
                assert_eq!(fs::read(&path).unwrap(), bytes, "{body}: Kopplung trotz laufendem Abgleich weg");
            }
            drop(busy);
        }
        assert_eq!(ext.handle("POST", "/api/sync/disable", &Value::Null).unwrap()["removed"], true);
    }

    /// Kopplung im Klartext wie vor der Versiegelung. Rückgabe: Pfad und Bytes
    fn legacy_pairing(home: &Path) -> (PathBuf, Vec<u8>) {
        let pairing = SyncPairing::new(SyncKey::from_root([7; 16]), None).unwrap();
        let bytes = serde_json::to_vec(&json!({ "uri": pairing.uri(), "background": false })).unwrap();
        let path = home.join(PAIRING);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(&path, &bytes).unwrap();
        (path, bytes)
    }

    #[test]
    fn sealing_an_old_pairing_waits_for_the_lock_and_never_revives_a_deleted_one() {
        test_sealer();
        let dir = tempfile::tempdir().unwrap();
        let ext = SyncExtension::new(dir.path(), Arc::new(Offline));
        let (path, plain) = legacy_pairing(dir.path());
        std::thread::scope(|scope| {
            let io = ext.shared.lock_io();
            let reader = scope.spawn(|| ext.handle("GET", "/api/sync", &Value::Null).unwrap());
            std::thread::sleep(Duration::from_millis(200));
            assert_eq!(fs::read(&path).unwrap(), plain, "ohne Sperre versiegelt");
            ext.shared.remove_pairing().unwrap();
            drop(io);
            assert_eq!(reader.join().unwrap()["phase"], "off");
        });
        assert!(!path.exists(), "gelöschte Kopplung ist wieder da");
    }

    /// Liest wie dieses System, kann aber nichts Neues versiegeln
    struct CannotSeal;
    impl Sealer for CannotSeal {
        fn scheme(&self) -> &'static str {
            "kaputt"
        }
        fn protect(&self, _: &[u8]) -> std::io::Result<Vec<u8>> {
            Err(std::io::Error::other("Versiegeln scheitert"))
        }
        fn unprotect(&self, sealed: &[u8]) -> std::io::Result<Vec<u8>> {
            Ok(sealed.to_vec())
        }
    }

    /// Sonst gälte ein gültiger Schlüssel als unlesbar, und der Reparaturweg löschte ihn
    #[test]
    fn a_valid_old_pairing_stays_readable_when_sealing_fails() {
        let dir = tempfile::tempdir().unwrap();
        let (path, plain) = legacy_pairing(dir.path());
        assert!(read_stored(&CannotSeal, &path).unwrap().is_some());
        assert_eq!(fs::read(&path).unwrap(), plain);
    }

    /// Hält das Leeren des Tresors an, bis der Test weitermacht
    struct Paused(std::sync::Barrier);
    impl SyncRunner for Paused {
        fn run_once(&self, _: &Path, _: &SyncPairing) -> Result<SyncReport, String> {
            Ok(SyncReport::default())
        }
        fn clear_vault(&self, _: &SyncPairing) -> Result<usize, String> {
            self.0.wait();
            self.0.wait();
            Ok(0)
        }
    }

    #[test]
    fn key_rotation_keeps_whatever_happened_to_the_pairing_during_its_network_call() {
        test_sealer();
        for broken in [None, Some([tell_core::connections::SEAL_MAGIC, b"kein Umschlag"].concat())] {
            let dir = tempfile::tempdir().unwrap();
            let runner = Arc::new(Paused(std::sync::Barrier::new(2)));
            let ext = SyncExtension::new(dir.path(), runner.clone());
            let path = dir.path().join(PAIRING);
            ext.handle("POST", "/api/sync/create", &Value::Null).unwrap();
            let (err, disabled) = std::thread::scope(|scope| {
                let rotate = scope.spawn(|| ext.handle("POST", "/api/sync/rotate-key", &json!({"confirm": true})));
                runner.0.wait();
                let disabled = ext.handle("POST", "/api/sync/disable", &Value::Null);
                match &broken {
                    None => drop(fs::remove_file(&path)),
                    Some(bytes) => fs::write(&path, bytes).unwrap(),
                }
                runner.0.wait();
                (rotate.join().unwrap(), disabled)
            });
            assert_eq!(disabled.unwrap_err().0, 409, "Trennen mitten im Wechsel");
            assert_eq!(fs::read(&path).ok(), broken, "Schlüsselwechsel hat die Kopplung überschrieben");
            assert_eq!(err.unwrap_err().0, 409);
        }
    }

    #[test]
    fn an_unreadable_pairing_is_reported_and_never_overwritten() {
        test_sealer();
        let dir = tempfile::tempdir().unwrap();
        let ext = SyncExtension::new(dir.path(), Arc::new(Offline));
        let path = dir.path().join("data/sync/pairing.json");
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        let mut broken = tell_core::connections::SEAL_MAGIC.to_vec();
        broken.extend_from_slice(b"kein gueltiger Umschlag");
        fs::write(&path, &broken).unwrap();
        for (route, body) in [("/api/sync/create", Value::Null), ("/api/sync/pair", json!({"input": "abandon ".repeat(11) + "about"}))] {
            let err = ext.handle("POST", route, &body).unwrap_err();
            assert_eq!(err.0, 409, "{route}: {}", err.1);
            assert_eq!(fs::read(&path).unwrap(), broken, "{route} hat die Kopplung überschrieben");
        }
        let status = ext.handle("GET", "/api/sync", &Value::Null).unwrap();
        assert_eq!((status["phase"].as_str(), status["enabled"].as_bool()), (Some("error"), Some(true)), "{status}");
        assert!(status["lastError"].as_str().is_some_and(|e| e.contains("nicht lesbar")), "{status}");
        assert!(ext.handle("POST", "/api/sync/now", &Value::Null).is_err());
        assert!(ext.handle("POST", "/api/sync/disable", &Value::Null).is_ok());
        assert!(!path.exists());
        assert_eq!(ext.handle("GET", "/api/sync", &Value::Null).unwrap()["phase"], "off");
    }

    struct Counted(std::sync::atomic::AtomicUsize);
    impl SyncRunner for Counted {
        fn run_once(&self, _: &Path, _: &SyncPairing) -> Result<SyncReport, String> {
            self.0.fetch_add(1, Ordering::SeqCst);
            Ok(SyncReport::default())
        }
    }

    #[test]
    fn sync_never_runs_with_a_pairing_that_was_disabled_while_waiting_for_the_lock() {
        test_sealer();
        let dir = tempfile::tempdir().unwrap();
        let runner = Arc::new(Counted(std::sync::atomic::AtomicUsize::new(0)));
        let ext = SyncExtension::with_interval(dir.path(), runner.clone(), Duration::from_secs(3600));
        ext.handle("POST", "/api/sync/create", &Value::Null).unwrap();
        let before = runner.0.load(Ordering::SeqCst);
        let busy = ext.shared.begin().unwrap();
        assert_eq!(ext.handle("POST", "/api/sync/now", &Value::Null).unwrap_err().0, 409);
        ext.shared.background_round();
        assert_eq!(runner.0.load(Ordering::SeqCst), before, "Abgleich lief trotz Riegel");
        drop(busy);
        assert_eq!(ext.handle("POST", "/api/sync/disable", &Value::Null).unwrap()["removed"], true);
        assert_eq!(ext.handle("POST", "/api/sync/now", &Value::Null).unwrap_err().0, 400);
        ext.shared.background_round();
        assert_eq!(runner.0.load(Ordering::SeqCst), before, "Abgleich lief nach dem Trennen");
    }

    #[test]
    fn two_instances_on_the_same_home_serialize_sync_and_disable() {
        test_sealer();
        let dir = tempfile::tempdir().unwrap();
        let runner_a = Arc::new(Counted(std::sync::atomic::AtomicUsize::new(0)));
        let runner_b = Arc::new(Counted(std::sync::atomic::AtomicUsize::new(0)));
        let ext_a = SyncExtension::with_interval(dir.path(), runner_a.clone(), Duration::from_secs(3600));
        let ext_b = SyncExtension::with_interval(dir.path(), runner_b.clone(), Duration::from_secs(3600));
        ext_a.handle("POST", "/api/sync/create", &Value::Null).unwrap();
        let calls_a = runner_a.0.load(Ordering::SeqCst);
        let calls_b = runner_b.0.load(Ordering::SeqCst);

        // Solange Instanz A den Profil-Riegel hält, darf Instanz B weder trennen noch abgleichen noch umstellen
        let busy = ext_a.shared.begin().unwrap();
        assert_eq!(ext_b.handle("POST", "/api/sync/disable", &Value::Null).unwrap_err().0, 409);
        assert_eq!(ext_b.handle("POST", "/api/sync/now", &Value::Null).unwrap_err().0, 409);
        assert_eq!(ext_b.handle("POST", "/api/sync/background", &json!({"enabled": false})).unwrap_err().0, 409);
        ext_b.shared.background_round();
        assert_eq!(runner_b.0.load(Ordering::SeqCst), calls_b);
        drop(busy);

        // Nach dem Trennen in Instanz B darf Instanz A weder manuell noch im Hintergrund noch per Umstellen neu schreiben
        assert_eq!(ext_b.handle("POST", "/api/sync/disable", &Value::Null).unwrap()["removed"], true);
        assert_eq!(ext_a.handle("POST", "/api/sync/now", &Value::Null).unwrap_err().0, 400);
        assert_eq!(ext_a.handle("POST", "/api/sync/background", &json!({"enabled": false})).unwrap_err().0, 400);
        assert!(!dir.path().join(PAIRING).exists(), "gelöschte Kopplung wurde zurückgeschrieben");
        ext_a.shared.background_round();
        assert_eq!(runner_a.0.load(Ordering::SeqCst), calls_a);
    }

    #[test]
    fn toggling_background_fails_loudly_when_saving_fails() {
        let dir = tempfile::tempdir().unwrap();
        let (path, plain) = legacy_pairing(dir.path());
        // `legacy_pairing` hat `background: false`; `CannotSeal` kann es lesen, aber nicht speichern
        let ext = SyncExtension::with_sealer(dir.path(), Arc::new(Offline), Arc::new(CannotSeal), Duration::from_secs(3600));
        let err = ext.handle("POST", "/api/sync/background", &json!({"enabled": true})).unwrap_err();
        assert_eq!(err.0, 500, "Speicherfehler still verschluckt: {err:?}");
        assert_eq!(fs::read(&path).unwrap(), plain);
        assert_eq!(ext.handle("GET", "/api/sync", &Value::Null).unwrap()["background"], false);
    }
}
