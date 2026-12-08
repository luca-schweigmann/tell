//! Platform-neutral RPC extension adapters for Meetings, TellSync, and Clips.
//! OS-specific capture, loopback, clipboard and WinHTTP transport are injected by `win::mod`
//! so every route, JSON contract, privacy rule and auth gate is tested headlessly on all OSes.

use crate::clips::{Clip, ClipStore};
use crate::meetings::{
    ConsentChannel, Meeting, MeetingPrivacy, MeetingSession, MeetingStore, RecordingConsent,
    Speaker,
};
use crate::server::{Extension, RpcError, RpcResult};
use crate::sync::{SyncKey, SyncPairing, SyncReport, DEFAULT_RELAY};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{SystemTime, UNIX_EPOCH};
use tell_core::fsutil::{ensure_private_dir, write_atomic};

fn epoch_sec() -> f64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs_f64()
}

fn privacy_str(p: MeetingPrivacy) -> &'static str {
    match p {
        MeetingPrivacy::Standard => "standard",
        MeetingPrivacy::Local => "local",
    }
}

fn speaker_str(s: Speaker) -> &'static str {
    match s {
        Speaker::Du => "you",
        Speaker::Gegenüber => "them",
    }
}

fn meeting_summary_json(m: &Meeting) -> Value {
    json!({
        "id": m.id,
        "title": m.title,
        "startedAt": m.started,
        "durationSec": m.duration_sec,
        "privacy": privacy_str(m.privacy),
        "segmentCount": m.segments.len(),
        "summary": "",
        "finished": m.finished,
    })
}

fn meeting_detail_json(m: &Meeting) -> Value {
    let segments: Vec<Value> = m
        .segments
        .iter()
        .map(|s| {
            json!({
                "ts": s.ts_sec,
                "speaker": speaker_str(s.speaker),
                "text": s.text,
            })
        })
        .collect();
    let markers: Vec<Value> = m
        .markers
        .iter()
        .map(|x| {
            json!({
                "ts": x.ts_sec,
                "text": x.text,
            })
        })
        .collect();
    json!({
        "id": m.id,
        "title": m.title,
        "startedAt": m.started,
        "durationSec": m.duration_sec,
        "privacy": privacy_str(m.privacy),
        "segmentCount": m.segments.len(),
        "summary": "",
        "finished": m.finished,
        "segments": segments,
        "markers": markers,
    })
}

// ============================================================================
// MEETINGS
// ============================================================================

pub trait ActiveMeetingHandle: Send {
    fn id(&self) -> &str;
    fn title(&self) -> &str;
    fn started(&self) -> f64;
    fn privacy(&self) -> MeetingPrivacy;
    fn levels(&self) -> (f32, f32, Option<String>);
    fn mark(&mut self, text: String) -> Result<(), String>;
    fn stop(self: Box<Self>) -> Result<(Meeting, Option<String>), String>;
}

pub trait MeetingLauncher: Send + Sync {
    fn start(&self, session: MeetingSession) -> Result<Box<dyn ActiveMeetingHandle>, String>;
}

pub struct MeetingsExtension {
    store: MeetingStore,
    launcher: Arc<dyn MeetingLauncher>,
    active: Mutex<Option<Box<dyn ActiveMeetingHandle>>>,
}

impl MeetingsExtension {
    pub fn new(home: &Path, launcher: Arc<dyn MeetingLauncher>) -> Self {
        Self {
            store: MeetingStore::new(home),
            launcher,
            active: Mutex::new(None),
        }
    }

    fn active_json(handle: &dyn ActiveMeetingHandle) -> Value {
        let (mic_level, sys_level, warning) = handle.levels();
        json!({
            "id": handle.id(),
            "title": handle.title(),
            "startedAt": handle.started(),
            "privacy": privacy_str(handle.privacy()),
            "micLevel": mic_level,
            "sysLevel": sys_level,
            "warning": warning,
            "segments": [],
        })
    }
}

impl Extension for MeetingsExtension {
    fn handle(&self, method: &str, path: &str, body: &Value) -> RpcResult {
        match (method, path) {
            ("GET", "/api/meetings") => {
                let active_guard = self.active.lock().unwrap();
                let active_id = active_guard.as_ref().map(|a| a.id().to_string());
                let active = active_guard.as_deref().map(Self::active_json);
                drop(active_guard);

                let meetings = self
                    .store
                    .list()
                    .map_err(|e| RpcError::failed(e.to_string()))?;
                let items: Vec<Value> = meetings
                    .iter()
                    .filter(|m| active_id.as_deref() != Some(m.id.as_str()))
                    .map(meeting_summary_json)
                    .collect();
                Ok(json!({ "ok": true, "active": active, "items": items }))
            }
            ("POST", "/api/meetings/start") => {
                let mut guard = self.active.lock().unwrap();
                if guard.is_some() {
                    return Err(RpcError(409, "Es läuft schon ein Meeting.".into()));
                }
                let privacy = match body["privacy"].as_str().unwrap_or("standard") {
                    "local" => MeetingPrivacy::Local,
                    "standard" => MeetingPrivacy::Standard,
                    _ => return Err(RpcError::bad("Ungültiger Speicherort")),
                };
                let started = epoch_sec();
                let consent = RecordingConsent {
                    given_at: started,
                    by: ConsentChannel::Verbal,
                };
                let mut session =
                    MeetingSession::start(self.store.clone(), privacy, started, consent)
                        .map_err(|e| RpcError::failed(e.to_string()))?;
                if let Some(title) = body["title"].as_str().filter(|t| !t.trim().is_empty()) {
                    session
                        .set_title(title.to_string())
                        .map_err(|e| RpcError::failed(e.to_string()))?;
                }
                let handle = self
                    .launcher
                    .start(session)
                    .map_err(RpcError::failed)?;
                let active_val = Self::active_json(handle.as_ref());
                *guard = Some(handle);
                Ok(json!({ "ok": true, "active": active_val }))
            }
            ("POST", "/api/meetings/stop") => {
                let handle = self
                    .active
                    .lock()
                    .unwrap()
                    .take()
                    .ok_or_else(|| RpcError(409, "Kein Meeting aktiv.".into()))?;
                let (meeting, warning) = handle.stop().map_err(RpcError::failed)?;
                Ok(json!({
                    "ok": true,
                    "id": meeting.id,
                    "meeting": meeting_detail_json(&meeting),
                    "warning": warning,
                }))
            }
            _ => {
                let tail = path
                    .strip_prefix("/api/meetings/")
                    .ok_or_else(|| RpcError(404, "Unbekannte Meeting-Route".into()))?;
                if let ("POST", Some(id)) = (method, tail.strip_suffix("/marker")) {
                    let mut guard = self.active.lock().unwrap();
                    let active = guard
                        .as_mut()
                        .filter(|a| a.id() == id)
                        .ok_or_else(|| RpcError(404, "Meeting nicht aktiv.".into()))?;
                    let text = body["text"]
                        .as_str()
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .unwrap_or("Marker")
                        .to_string();
                    active.mark(text).map_err(RpcError::failed)?;
                    return Ok(json!({ "ok": true }));
                }
                if let ("POST", Some(id)) = (method, tail.strip_suffix("/privacy")) {
                    if self
                        .active
                        .lock()
                        .unwrap()
                        .as_ref()
                        .is_some_and(|a| a.id() == id)
                    {
                        return Err(RpcError(409, "Laufendes Meeting erst beenden.".into()));
                    }
                    let wanted = body["privacy"]
                        .as_str()
                        .ok_or_else(|| RpcError::bad("privacy fehlt"))?;
                    if wanted != "standard" {
                        return Err(RpcError::bad(
                            "Nur Freigabe von Lokal zu Standard ist möglich.",
                        ));
                    }
                    let meeting = self
                        .store
                        .promote_to_standard(id)
                        .map_err(|e| RpcError::bad(e.to_string()))?;
                    return Ok(json!({
                        "ok": true,
                        "meeting": meeting_detail_json(&meeting),
                    }));
                }
                if !tail.contains('/') {
                    match method {
                        "GET" => {
                            let meeting = self
                                .store
                                .get_optional(tail)
                                .map_err(|e| RpcError::bad(e.to_string()))?
                                .ok_or_else(|| {
                                    RpcError(404, "Meeting nicht gefunden.".into())
                                })?;
                            return Ok(json!({
                                "ok": true,
                                "meeting": meeting_detail_json(&meeting),
                            }));
                        }
                        "DELETE" => {
                            if self
                                .active
                                .lock()
                                .unwrap()
                                .as_ref()
                                .is_some_and(|a| a.id() == tail)
                            {
                                return Err(RpcError(
                                    409,
                                    "Laufendes Meeting erst beenden.".into(),
                                ));
                            }
                            let existed = self
                                .store
                                .delete(tail)
                                .map_err(|e| RpcError::bad(e.to_string()))?;
                            if !existed {
                                return Err(RpcError(404, "Meeting nicht gefunden.".into()));
                            }
                            return Ok(json!({ "ok": true }));
                        }
                        _ => {}
                    }
                }
                Err(RpcError(404, "Unbekannte Meeting-Route".into()))
            }
        }
    }
}

// ============================================================================
// SYNC
// ============================================================================

pub trait SyncRunner: Send + Sync {
    fn run_once(&self, home: &Path, pairing: &SyncPairing) -> Result<SyncReport, String>;
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct StoredSync {
    uri: String,
    #[serde(default)]
    last_sync: Option<f64>,
    #[serde(default)]
    last_summary: Option<String>,
}

pub struct SyncExtension {
    home: PathBuf,
    runner: Arc<dyn SyncRunner>,
    syncing: AtomicBool,
    io_lock: Mutex<()>,
}

impl SyncExtension {
    pub fn new(home: &Path, runner: Arc<dyn SyncRunner>) -> Self {
        Self {
            home: home.to_path_buf(),
            runner,
            syncing: AtomicBool::new(false),
            io_lock: Mutex::new(()),
        }
    }

    fn pairing_path(&self) -> PathBuf {
        self.home.join("data/sync/pairing.json")
    }

    fn load_stored(&self) -> Option<StoredSync> {
        let bytes = fs::read(self.pairing_path()).ok()?;
        serde_json::from_slice(&bytes).ok()
    }

    fn save_stored(&self, stored: &StoredSync) -> Result<(), RpcError> {
        let path = self.pairing_path();
        if let Some(parent) = path.parent() {
            ensure_private_dir(parent).map_err(|e| RpcError::failed(e.to_string()))?;
        }
        let bytes =
            serde_json::to_vec_pretty(stored).map_err(|e| RpcError::failed(e.to_string()))?;
        write_atomic(&path, &bytes).map_err(|e| RpcError::failed(e.to_string()))
    }

    fn status_json(&self) -> RpcResult {
        let phase = if self.syncing.load(Ordering::Acquire) {
            "syncing"
        } else {
            "idle"
        };
        let Some(stored) = self.load_stored() else {
            return Ok(json!({
                "ok": true,
                "available": true,
                "enabled": false,
                "phase": "off",
                "relayUrl": DEFAULT_RELAY,
                "lastSync": Value::Null,
                "lastSummary": Value::Null,
                "pairingUri": Value::Null,
                "qrSvg": Value::Null,
                "words": Value::Null,
            }));
        };
        let pairing = SyncPairing::from_uri(&stored.uri)
            .map_err(|e| RpcError::failed(e.to_string()))?;
        let qr_svg = pairing.qr_svg().ok();
        let relay_url = pairing
            .relay
            .as_ref()
            .map(|u| u.as_str().trim_end_matches('/').to_string())
            .unwrap_or_else(|| DEFAULT_RELAY.to_string());
        Ok(json!({
            "ok": true,
            "available": true,
            "enabled": true,
            "phase": phase,
            "relayUrl": relay_url,
            "lastSync": stored.last_sync,
            "lastSummary": stored.last_summary,
            "pairingUri": pairing.uri(),
            "qrSvg": qr_svg,
            "words": pairing.key.words(),
        }))
    }

    fn run_sync(&self, pairing: &SyncPairing) -> Result<SyncReport, String> {
        if self.syncing.swap(true, Ordering::AcqRel) {
            return Err("Abgleich läuft bereits.".into());
        }
        let result = self.runner.run_once(&self.home, pairing);
        self.syncing.store(false, Ordering::Release);
        if let Ok(ref report) = result {
            let _g = self.io_lock.lock().unwrap();
            if let Some(mut stored) = self.load_stored() {
                stored.last_sync = Some(epoch_sec());
                stored.last_summary = Some(format!(
                    "{} hochgeladen, {} empfangen",
                    report.uploaded, report.downloaded
                ));
                let _ = self.save_stored(&stored);
            }
        }
        result
    }
}

impl Extension for SyncExtension {
    fn handle(&self, method: &str, path: &str, body: &Value) -> RpcResult {
        match (method, path) {
            ("GET", "/api/sync") => self.status_json(),
            ("POST", "/api/sync/create") => {
                let key = SyncKey::random().map_err(|e| RpcError::failed(e.to_string()))?;
                let relay = body["relayUrl"]
                    .as_str()
                    .map(str::trim)
                    .filter(|s| !s.is_empty());
                let pairing =
                    SyncPairing::new(key, relay).map_err(|e| RpcError::bad(e.to_string()))?;
                {
                    let _g = self.io_lock.lock().unwrap();
                    self.save_stored(&StoredSync {
                        uri: pairing.uri(),
                        last_sync: None,
                        last_summary: Some("Eingerichtet".into()),
                    })?;
                }
                let _ = self.run_sync(&pairing);
                self.status_json()
            }
            ("POST", "/api/sync/pair") => {
                let raw = body["input"]
                    .as_str()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .ok_or_else(|| RpcError::bad("Kopplungs-Link oder 12 Wörter fehlen."))?;
                let pairing = if raw.to_ascii_lowercase().starts_with("tell-sync://") {
                    SyncPairing::from_uri(raw)
                        .map_err(|_| RpcError::bad("Der Kopplungs-Link ist ungültig."))?
                } else {
                    let key = SyncKey::from_phrase(raw)
                        .map_err(|_| RpcError::bad("Die 12 Wiederherstellungs-Wörter sind ungültig."))?;
                    SyncPairing::new(key, None).map_err(|e| RpcError::bad(e.to_string()))?
                };
                {
                    let _g = self.io_lock.lock().unwrap();
                    self.save_stored(&StoredSync {
                        uri: pairing.uri(),
                        last_sync: None,
                        last_summary: Some("Gekoppelt".into()),
                    })?;
                }
                let _ = self.run_sync(&pairing);
                self.status_json()
            }
            ("POST", "/api/sync/now") => {
                let stored = self
                    .load_stored()
                    .ok_or_else(|| RpcError::bad("Geräte-Sync ist nicht eingerichtet."))?;
                let pairing = SyncPairing::from_uri(&stored.uri)
                    .map_err(|e| RpcError::failed(e.to_string()))?;
                let report = self
                    .run_sync(&pairing)
                    .map_err(|e| RpcError(503, e))?;
                Ok(json!({
                    "ok": true,
                    "uploaded": report.uploaded,
                    "downloaded": report.downloaded,
                }))
            }
            ("POST", "/api/sync/disable") => {
                let _g = self.io_lock.lock().unwrap();
                match fs::remove_file(self.pairing_path()) {
                    Ok(()) => {}
                    Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
                    Err(e) => return Err(RpcError::failed(e.to_string())),
                }
                Ok(json!({ "ok": true }))
            }
            _ => Err(RpcError(404, "Unbekannte Sync-Route".into())),
        }
    }
}

// ============================================================================
// CLIPS
// ============================================================================

pub trait ClipRuntime: Send + Sync {
    fn capture(&self, mode: &str) -> Result<(String, Vec<u8>), String>;
    fn copy_clip(&self, markdown: &str, png_path: &Path) -> Result<(), String>;
}

pub struct ClipsExtension {
    store: ClipStore,
    runtime: Arc<dyn ClipRuntime>,
}

impl ClipsExtension {
    pub fn new(home: &Path, runtime: Arc<dyn ClipRuntime>) -> Self {
        Self {
            store: ClipStore::new(home),
            runtime,
        }
    }

    fn clip_json(c: &Clip) -> Value {
        json!({
            "id": c.id,
            "timestamp": c.created,
            "windowTitle": c.window_title,
            "note": c.note,
            "markdown": c.to_markdown(),
            "imageUrl": format!("/api/clips/{}/image", c.id),
        })
    }
}

impl Extension for ClipsExtension {
    fn handle(&self, method: &str, path: &str, body: &Value) -> RpcResult {
        match (method, path) {
            ("GET", "/api/clips") => {
                let items: Vec<Value> = self
                    .store
                    .list()
                    .map_err(|e| RpcError::failed(e.to_string()))?
                    .iter()
                    .map(Self::clip_json)
                    .collect();
                Ok(json!({ "ok": true, "items": items }))
            }
            ("POST", "/api/clips/capture") => {
                let mode = body["mode"].as_str().unwrap_or("screen");
                if !matches!(mode, "screen" | "window") {
                    return Err(RpcError::bad("Ungültiger Modus"));
                }
                let note = body["note"]
                    .as_str()
                    .map(str::trim)
                    .unwrap_or("")
                    .to_string();
                let (title, png) = self.runtime.capture(mode).map_err(RpcError::failed)?;
                let clip = self
                    .store
                    .create(title, note, epoch_sec(), &png)
                    .map_err(|e| RpcError::failed(e.to_string()))?;
                Ok(json!({ "ok": true, "item": Self::clip_json(&clip) }))
            }
            _ => {
                let tail = path
                    .strip_prefix("/api/clips/")
                    .ok_or_else(|| RpcError(404, "Unbekannte Clip-Route".into()))?;
                if let ("POST", Some(id)) = (method, tail.strip_suffix("/copy")) {
                    let clip = self
                        .store
                        .get(id)
                        .map_err(|_| RpcError(404, "Clip nicht gefunden.".into()))?;
                    let img = self
                        .store
                        .image(id)
                        .map_err(|e| RpcError::failed(e.to_string()))?;
                    self.runtime
                        .copy_clip(&clip.to_markdown(), &img)
                        .map_err(RpcError::failed)?;
                    return Ok(json!({ "ok": true }));
                }
                if method == "DELETE" && !tail.contains('/') {
                    let existed = self
                        .store
                        .delete(tail)
                        .map_err(|e| RpcError::bad(e.to_string()))?;
                    if !existed {
                        return Err(RpcError(404, "Clip nicht gefunden.".into()));
                    }
                    return Ok(json!({ "ok": true }));
                }
                Err(RpcError(404, "Unbekannte Clip-Route".into()))
            }
        }
    }

    fn handle_binary(&self, method: &str, path: &str) -> Option<Result<(String, Vec<u8>), RpcError>> {
        if method != "GET" {
            return None;
        }
        let id = path.strip_prefix("/api/clips/")?.strip_suffix("/image")?;
        if id.contains('/') {
            return None;
        }
        let res = self
            .store
            .image(id)
            .and_then(fs::read)
            .map(|bytes| ("image/png".to_string(), bytes))
            .map_err(|_| RpcError(404, "Clip-Bild nicht gefunden.".into()));
        Some(res)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::clips::encode_png;
    use crate::server::{App, Extensions, Platform, Server};
    use std::io::{Read, Write};
    use std::net::TcpStream;

    struct FakePlatform;
    impl Platform for FakePlatform {}

    struct FakeActive {
        session: Option<MeetingSession>,
        id: String,
        title: String,
        started: f64,
        privacy: MeetingPrivacy,
    }
    impl ActiveMeetingHandle for FakeActive {
        fn id(&self) -> &str {
            &self.id
        }
        fn title(&self) -> &str {
            &self.title
        }
        fn started(&self) -> f64 {
            self.started
        }
        fn privacy(&self) -> MeetingPrivacy {
            self.privacy
        }
        fn levels(&self) -> (f32, f32, Option<String>) {
            (0.42, 0.25, None)
        }
        fn mark(&mut self, text: String) -> Result<(), String> {
            self.session
                .as_mut()
                .unwrap()
                .mark(1.5, text)
                .map_err(|e| e.to_string())
        }
        fn stop(mut self: Box<Self>) -> Result<(Meeting, Option<String>), String> {
            struct FakeAsr;
            impl tell_core::asr::AsrEngine for FakeAsr {
                fn name(&self) -> String {
                    "fake".into()
                }
                fn transcribe(
                    &self,
                    samples: &[f32],
                    _rate: u32,
                ) -> std::result::Result<String, tell_core::asr::AsrError> {
                    if samples.iter().any(|&s| s.abs() > 0.01) {
                        Ok("Hallo vom Windows-Meeting".into())
                    } else {
                        Ok(String::new())
                    }
                }
            }
            let engine: tell_core::asr::SharedEngine = Arc::new(FakeAsr);
            let m = self
                .session
                .take()
                .unwrap()
                .finish(Some(&engine))
                .map_err(|e| e.to_string())?;
            Ok((m, None))
        }
    }

    struct FakeLauncher;
    impl MeetingLauncher for FakeLauncher {
        fn start(&self, mut session: MeetingSession) -> Result<Box<dyn ActiveMeetingHandle>, String> {
            session
                .push(Speaker::Du, &[1000i16; 1600])
                .map_err(|e| e.to_string())?;
            let id = session.meeting().id.clone();
            let title = session.meeting().title.clone();
            let started = session.meeting().started;
            let privacy = session.meeting().privacy;
            Ok(Box::new(FakeActive {
                session: Some(session),
                id,
                title,
                started,
                privacy,
            }))
        }
    }

    struct FakeSyncRunner;
    impl SyncRunner for FakeSyncRunner {
        fn run_once(&self, _home: &Path, _pairing: &SyncPairing) -> Result<SyncReport, String> {
            Ok(SyncReport {
                uploaded: 2,
                downloaded: 1,
            })
        }
    }

    struct FakeClipRuntime {
        copied: Mutex<String>,
    }
    impl ClipRuntime for FakeClipRuntime {
        fn capture(&self, mode: &str) -> Result<(String, Vec<u8>), String> {
            let png = encode_png(2, 2, &[255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 255, 255, 255, 255])
                .map_err(|e| e.to_string())?;
            Ok((format!("Fenster ({mode})"), png))
        }
        fn copy_clip(&self, markdown: &str, _png_path: &Path) -> Result<(), String> {
            *self.copied.lock().unwrap() = markdown.to_string();
            Ok(())
        }
    }

    #[test]
    fn full_w1_w2_w3_end_to_end_http_and_extensions() {
        let tmp = tempfile::tempdir().unwrap();
        let copied = Arc::new(FakeClipRuntime {
            copied: Mutex::new(String::new()),
        });
        let exts = Extensions {
            meetings: Some(Arc::new(MeetingsExtension::new(
                tmp.path(),
                Arc::new(FakeLauncher),
            ))),
            sync: Some(Arc::new(SyncExtension::new(
                tmp.path(),
                Arc::new(FakeSyncRunner),
            ))),
            clips: Some(Arc::new(ClipsExtension::new(tmp.path(), copied.clone()))),
        };
        let app = App::new(tmp.path(), Arc::new(FakePlatform), exts);

        // 1. Meetings: start local -> live status -> marker -> stop -> promote -> delete
        let started = app
            .route(
                "POST",
                "/api/meetings/start",
                &json!({"privacy": "local", "title": "Kundencall"}),
            )
            .unwrap();
        let mid = started["active"]["id"].as_str().unwrap().to_string();
        assert_eq!(
            app.route("GET", "/api/status", &Value::Null).unwrap()["meetingActive"],
            true
        );
        app.route(
            "POST",
            &format!("/api/meetings/{mid}/marker"),
            &json!({"text": "Beschluss"}),
        )
        .unwrap();
        let stopped = app.route("POST", "/api/meetings/stop", &Value::Null).unwrap();
        assert_eq!(stopped["meeting"]["id"], mid);
        assert_eq!(stopped["meeting"]["privacy"], "local");
        assert_eq!(stopped["meeting"]["markers"][0]["text"], "Beschluss");
        assert_eq!(
            app.route("GET", "/api/status", &Value::Null).unwrap()["meetingActive"],
            false
        );

        // Promote Local -> Standard explicitly works; Standard -> Local is rejected
        app.route(
            "POST",
            &format!("/api/meetings/{mid}/privacy"),
            &json!({"privacy": "standard"}),
        )
        .unwrap();
        assert_eq!(
            app.route("GET", &format!("/api/meetings/{mid}"), &Value::Null)
                .unwrap()["meeting"]["privacy"],
            "standard"
        );
        assert!(app
            .route(
                "POST",
                &format!("/api/meetings/{mid}/privacy"),
                &json!({"privacy": "local"})
            )
            .is_err());
        app.route("DELETE", &format!("/api/meetings/{mid}"), &Value::Null)
            .unwrap();

        // 2. Sync: create -> QR + 12 words -> sync now -> disable -> pair back with 12 words
        let s0 = app.route("GET", "/api/sync", &Value::Null).unwrap();
        assert_eq!(s0["enabled"], false);
        let s1 = app
            .route("POST", "/api/sync/create", &json!({}))
            .unwrap();
        assert_eq!(s1["enabled"], true);
        assert!(s1["qrSvg"].as_str().unwrap().starts_with("<svg"));
        assert_eq!(s1["words"].as_array().unwrap().len(), 12);
        let words: Vec<&str> = s1["words"]
            .as_array()
            .unwrap()
            .iter()
            .map(|w| w.as_str().unwrap())
            .collect();
        let phrase = words.join(" ");
        assert_eq!(
            app.route("GET", "/api/status", &Value::Null).unwrap()["syncEnabled"],
            true
        );
        let synced = app.route("POST", "/api/sync/now", &Value::Null).unwrap();
        assert_eq!(synced["uploaded"], 2);
        app.route("POST", "/api/sync/disable", &Value::Null).unwrap();
        assert_eq!(
            app.route("GET", "/api/status", &Value::Null).unwrap()["syncEnabled"],
            false
        );
        let s2 = app
            .route("POST", "/api/sync/pair", &json!({"input": phrase}))
            .unwrap();
        assert_eq!(s2["enabled"], true);
        assert_eq!(s2["pairingUri"], s1["pairingUri"]);

        // 3. Clips: capture -> list -> copy -> authenticated PNG over real HTTP server -> delete
        let cap = app
            .route(
                "POST",
                "/api/clips/capture",
                &json!({"mode": "window", "note": "Header-Bug"}),
            )
            .unwrap();
        let cid = cap["item"]["id"].as_str().unwrap().to_string();
        app.route("POST", &format!("/api/clips/{cid}/copy"), &Value::Null)
            .unwrap();
        assert!(copied.copied.lock().unwrap().contains("Header-Bug"));

        let server = Server::start(app).unwrap();
        let authority = server.url.strip_prefix("http://").unwrap().to_string();
        let get_raw = |path: &str| -> Vec<u8> {
            let mut s = TcpStream::connect(&authority).unwrap();
            write!(s, "GET {path} HTTP/1.1\r\nHost: {authority}\r\n\r\n").unwrap();
            let mut buf = Vec::new();
            s.read_to_end(&mut buf).unwrap();
            buf
        };
        let root_str = String::from_utf8(get_raw("/")).unwrap();
        assert!(root_str.starts_with("HTTP/1.1 200"));
        assert!(!root_str.contains("__TELL_TOKEN__"));
        let token = root_str
            .split("name=\"tell-token\" content=\"")
            .nth(1)
            .unwrap()
            .split('"')
            .next()
            .unwrap();
        assert_eq!(token.len(), 64);

        // Clip image without token -> 401
        let unauth = get_raw(&format!("/api/clips/{cid}/image"));
        assert!(unauth.starts_with(b"HTTP/1.1 401"));
        // Clip image with ?token= -> 200 image/png with valid PNG signature
        let auth_img = get_raw(&format!("/api/clips/{cid}/image?token={token}"));
        assert!(auth_img.starts_with(b"HTTP/1.1 200"));
        let split = auth_img
            .windows(4)
            .position(|w| w == b"\r\n\r\n")
            .unwrap()
            + 4;
        assert!(auth_img[split..].starts_with(b"\x89PNG\r\n\x1a\n"));
    }
}
