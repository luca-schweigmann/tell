//! Platform-neutral RPC extension adapters for Meetings, TellSync, and Clips.
//! OS-specific capture, loopback, clipboard and WinHTTP transport are injected by `win::mod`
//! so every route, JSON contract, privacy rule and auth gate is tested headlessly on all OSes.

use crate::calls::{detect_call, CallWatcher, DetectedCall, WindowInfo};
use crate::clip_share::{HttpTransport, ShareError, WorkerConfig};
use crate::clips::{Clip, ClipKind, ClipPrivacy, ClipStore, PartialVideo, StudioStyle};
use crate::mcp::McpAccess;
use crate::meeting_synthesis::{EvidenceKind, EvidenceRef, MeetingSynthesis};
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

fn evidence_json(e: &EvidenceRef) -> Value {
    json!({
        "segmentIndex": e.segment_index,
        "tsSec": e.ts_sec,
        "speaker": e.speaker,
        "quote": e.quote,
    })
}

/// Belegte Notizen für die Oberfläche (camelCase). Gespeichert bleibt `meeting.json` in snake_case (Mac- und MCP-Parität).
pub fn synthesis_json(s: &MeetingSynthesis) -> Value {
    let enriched: Vec<Value> = s
        .enriched_notes
        .iter()
        .map(|n| {
            json!({
                "noteId": n.note_id,
                "noteText": n.note_text,
                "anchorSec": n.anchor_sec,
                "additions": n.additions.iter().map(|a| json!({
                    "kind": match a.kind {
                        EvidenceKind::Detail => "detail",
                        EvidenceKind::Decision => "decision",
                    },
                    "text": a.text,
                    "evidence": a.evidence.iter().map(evidence_json).collect::<Vec<_>>(),
                })).collect::<Vec<_>>(),
            })
        })
        .collect();
    let todos: Vec<Value> = s
        .todos
        .iter()
        .map(|t| {
            json!({
                "text": t.text,
                "owner": t.owner,
                "done": t.done,
                "evidence": t.evidence.as_ref().map(evidence_json),
            })
        })
        .collect();
    let missed: Vec<Value> = s
        .missed_points
        .iter()
        .map(|p| {
            json!({
                "heading": p.heading,
                "excerpt": p.excerpt,
                "evidence": evidence_json(&p.evidence),
            })
        })
        .collect();
    json!({
        "source": s.source,
        "titleSuggestion": s.title_suggestion,
        "enrichedNotes": enriched,
        "todos": todos,
        "missedPoints": missed,
        "omittedUnverifiedCount": s.omitted_unverified_count,
    })
}

fn meeting_detail_json(m: &Meeting, shared_with_mcp: bool) -> Value {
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
    let notes: Vec<Value> = m
        .notes
        .iter()
        .map(|n| {
            json!({
                "id": n.id,
                "noteId": n.id,
                "text": n.text,
                "anchorSec": n.anchor_sec,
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
        "notes": notes,
        "synthesis": m.synthesis.as_ref().map(synthesis_json),
        "sharedWithMcp": shared_with_mcp,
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
    /// Notizzeile im laufenden Meeting. Die Sitzung speichert sie selbst (`MeetingSession::write_note`); leere `note_id` = neu.
    fn write_note(&mut self, _note_id: &str, _text: &str, _anchor_sec: f64) -> Result<(), String> {
        Err("Notizen sind in diesem Meeting nicht verfügbar.".into())
    }
    fn stop(self: Box<Self>) -> Result<(Meeting, Option<String>), String>;
}

pub trait MeetingLauncher: Send + Sync {
    fn start(&self, session: MeetingSession) -> Result<Box<dyn ActiveMeetingHandle>, String>;
}

/// Gerade erkannter Call (Zoom, Teams, Meet …) für den leisen Hinweis in der Oberfläche
pub type DetectedCallSlot = Arc<Mutex<Option<DetectedCall>>>;

pub struct MeetingsExtension {
    home: PathBuf,
    store: MeetingStore,
    launcher: Arc<dyn MeetingLauncher>,
    active: Mutex<Option<Box<dyn ActiveMeetingHandle>>>,
    detected_call: DetectedCallSlot,
}

fn detected_call_json(c: &DetectedCall) -> Value {
    json!({
        "appName": c.app_name,
        "windowTitle": c.window_title,
        "provider": c.provider,
        "providerName": c.provider.display_name(),
        "iconKey": crate::app_icons::sanitize_key(&c.process_path),
    })
}

impl MeetingsExtension {
    pub fn new(home: &Path, launcher: Arc<dyn MeetingLauncher>) -> Self {
        Self {
            home: home.to_path_buf(),
            store: MeetingStore::new(home),
            launcher,
            active: Mutex::new(None),
            detected_call: Arc::default(),
        }
    }

    /// Läuft gerade eine Meeting-Aufnahme?
    pub fn is_active(&self) -> bool {
        self.active.lock().unwrap().is_some()
    }

    /// Slot des Call-Hinweises (der Windows-Abfrage-Thread schreibt, `GET /api/meetings` liest)
    pub fn detected_call(&self) -> DetectedCallSlot {
        self.detected_call.clone()
    }

    /// Eine Abfrage des Call-Hinweises über eine Fensterliste. Läuft ein Meeting, ruht die Erkennung und der Hinweis
    /// verschwindet. Entprellt über `CallWatcher`; endet der Call, verschwindet der Hinweis. Kein Fokus, kein Fenster.
    pub fn poll_calls(&self, watcher: &mut CallWatcher, windows: &[WindowInfo]) -> Option<DetectedCall> {
        if self.is_active() {
            *self.detected_call.lock().unwrap() = None;
            *watcher = CallWatcher::new(watcher.confirm_polls, watcher.release_polls);
            return None;
        }
        let announced = watcher.poll(windows);
        let mut slot = self.detected_call.lock().unwrap();
        if let Some(call) = &announced {
            *slot = Some(call.clone());
        } else if detect_call(windows).is_none() {
            *slot = None;
        }
        slot.clone()
    }

    fn shared_with_mcp(&self, id: &str) -> bool {
        McpAccess::load(&self.home).shared_meetings.iter().any(|m| m == id)
    }

    fn detail(&self, m: &Meeting) -> Value {
        meeting_detail_json(m, self.shared_with_mcp(&m.id))
    }

    fn detail_response(&self, m: &Meeting) -> RpcResult {
        Ok(json!({ "ok": true, "meeting": self.detail(m) }))
    }

    fn existing(&self, id: &str) -> Result<Meeting, RpcError> {
        self.store
            .get_optional(id)
            .map_err(|e| RpcError::bad(e.to_string()))?
            .ok_or_else(|| RpcError(404, "Meeting nicht gefunden.".into()))
    }

    fn active_is(&self, id: &str) -> bool {
        self.active
            .lock()
            .unwrap()
            .as_ref()
            .is_some_and(|a| a.id() == id)
    }

    /// `PUT /api/meetings/{id}/notes`: laufend über die Sitzung, sonst direkt im Speicher
    fn write_note(&self, id: &str, body: &Value) -> RpcResult {
        let text = body["text"]
            .as_str()
            .ok_or_else(|| RpcError::bad("text fehlt"))?;
        if text.len() > 16 * 1024 {
            return Err(RpcError::bad("Notiz zu lang"));
        }
        let note_id = match &body["noteId"] {
            Value::Null => "",
            Value::String(s) => s.as_str(),
            _ => return Err(RpcError::bad("noteId ungültig")),
        };
        let anchor_sec = match &body["anchorSec"] {
            Value::Null => 0.,
            v => v
                .as_f64()
                .filter(|a| a.is_finite() && *a >= 0.)
                .ok_or_else(|| RpcError::bad("anchorSec ungültig"))?,
        };
        {
            let mut guard = self.active.lock().unwrap();
            if let Some(active) = guard.as_mut().filter(|a| a.id() == id) {
                active
                    .write_note(note_id, text, anchor_sec)
                    .map_err(RpcError::failed)?;
                drop(guard);
                return self.detail_response(&self.existing(id)?);
            }
        }
        self.existing(id)?;
        let note_id = Some(note_id).filter(|n| !n.is_empty());
        let meeting = self
            .store
            .write_note(id, note_id, text, anchor_sec)
            .map_err(|e| RpcError::failed(e.to_string()))?;
        self.detail_response(&meeting)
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
                let detected_call = self
                    .detected_call
                    .lock()
                    .unwrap()
                    .as_ref()
                    .map(detected_call_json);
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
                let detected_call = if active.is_some() { None } else { detected_call };
                Ok(json!({ "ok": true, "active": active, "items": items, "detectedCall": detected_call }))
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
                *self.detected_call.lock().unwrap() = None;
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
                // Belegte Notizen gleich erzeugen; scheitert das, bleibt das gespeicherte Meeting unverändert erhalten.
                let meeting = self.store.synthesize(&meeting.id).unwrap_or(meeting);
                Ok(json!({
                    "ok": true,
                    "id": meeting.id,
                    "meeting": self.detail(&meeting),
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
                    return self.detail_response(&meeting);
                }
                if let ("PUT", Some(id)) = (method, tail.strip_suffix("/notes")) {
                    return self.write_note(id, body);
                }
                if let ("POST", Some(id)) = (method, tail.strip_suffix("/title")) {
                    let title: String = body["title"]
                        .as_str()
                        .ok_or_else(|| RpcError::bad("title fehlt"))?
                        .trim()
                        .chars()
                        .take(200)
                        .collect();
                    let mut meeting = self.existing(id)?;
                    meeting.title = title;
                    self.store
                        .save(&meeting)
                        .map_err(|e| RpcError::failed(e.to_string()))?;
                    return self.detail_response(&meeting);
                }
                if let ("POST", Some(id)) = (method, tail.strip_suffix("/synthesize")) {
                    if self.active_is(id) {
                        return Err(RpcError(409, "Laufendes Meeting erst beenden.".into()));
                    }
                    self.existing(id)?;
                    let meeting = self
                        .store
                        .synthesize(id)
                        .map_err(|e| RpcError::failed(e.to_string()))?;
                    return self.detail_response(&meeting);
                }
                if let (Some((id, idx)), "PATCH") = (tail.split_once("/todos/"), method) {
                    let index: usize = idx
                        .parse()
                        .map_err(|_| RpcError::bad("Ungültiger To-do-Index"))?;
                    let done = body["done"]
                        .as_bool()
                        .ok_or_else(|| RpcError::bad("done fehlt"))?;
                    if self.active_is(id) {
                        return Err(RpcError(409, "Laufendes Meeting erst beenden.".into()));
                    }
                    let meeting = self.existing(id)?;
                    if meeting.synthesis.as_ref().is_none_or(|s| index >= s.todos.len()) {
                        return Err(RpcError(404, "To-do nicht gefunden.".into()));
                    }
                    let meeting = self
                        .store
                        .set_todo_done(id, index, done)
                        .map_err(|e| RpcError::failed(e.to_string()))?;
                    return self.detail_response(&meeting);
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
                            return self.detail_response(&meeting);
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
                            // Eine Agent-Freigabe auf ein gelöschtes Meeting hat keinen Sinn mehr
                            if self.shared_with_mcp(tail) {
                                let _ = McpAccess::revoke_meeting(&self.home, tail);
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
                "hasRecoveryKey": false,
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
            "hasRecoveryKey": true,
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
            ("GET", "/api/sync") | ("GET", "/api/sync/status") => self.status_json(),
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
                // Nur diese direkte Create-Antwort enthält die 12 Wörter einmalig zur Sicherung.
                // `status_json()` und `GET /api/sync` bleiben strikt ohne Klartext-Wörter.
                let mut status = self.status_json()?;
                status["recovery_words"] = json!(pairing.key.words());
                Ok(status)
            }
            ("POST", "/api/sync/recovery-words") => {
                if body["confirm"].as_bool() != Some(true) {
                    return Err(RpcError::bad("Bestätigung fehlt: confirm muss true sein."));
                }
                let stored = self.load_stored().ok_or_else(|| RpcError::bad("Geräte-Sync ist nicht eingerichtet."))?;
                let pairing = SyncPairing::from_uri(&stored.uri)
                    .map_err(|e| RpcError::failed(e.to_string()))?;
                Ok(json!({ "ok": true, "recovery_words": pairing.key.words() }))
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

/// Optionen einer Videoaufnahme (aus `POST /api/clips/record/start`)
#[derive(Debug, Clone, PartialEq)]
pub struct VideoRecordRequest {
    /// `screen` oder `window` (Vordergrundfenster beim Start)
    pub mode: String,
    pub title: String,
    pub privacy: ClipPrivacy,
    pub studio_style: StudioStyle,
    pub camera: bool,
    pub mic: bool,
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct VideoRecordStatus {
    pub elapsed_sec: f64,
    pub mic_level: f32,
    pub mic: bool,
    pub camera: bool,
    pub frames: u64,
    pub warning: Option<String>,
}

/// Laufende Videoaufnahme. `stop` liefert den fertigen Clip; scheitert es, bleibt `.partial/` wiederherstellbar.
pub trait ActiveVideoClip: Send {
    fn id(&self) -> &str;
    fn status(&self) -> VideoRecordStatus;
    fn stop(self: Box<Self>) -> Result<(Clip, Option<String>), String>;
    fn cancel(self: Box<Self>);
}

pub trait ClipRuntime: Send + Sync {
    fn capture(&self, mode: &str) -> Result<(String, Vec<u8>), String>;
    fn copy_clip(&self, markdown: &str, png_path: &Path) -> Result<(), String>;
    /// Startet eine Videoaufnahme in einen schon angelegten Entwurf (`ClipStore::begin_video`).
    fn start_video(
        &self,
        _store: &ClipStore,
        _partial: PartialVideo,
        _request: &VideoRecordRequest,
    ) -> Result<Box<dyn ActiveVideoClip>, String> {
        Err("Videoclips sind auf diesem System nicht verfügbar.".into())
    }
    /// HTTPS-Weg zum `clip-worker` (None = Teilen nicht verfügbar)
    fn share_transport(&self) -> Option<Arc<dyn HttpTransport>> {
        None
    }
}

#[derive(Debug, Clone, PartialEq)]
enum ShareJob {
    Uploading,
    Failed(String, u16),
}

pub struct ClipsExtension {
    home: PathBuf,
    store: ClipStore,
    runtime: Arc<dyn ClipRuntime>,
    active: Mutex<Option<Box<dyn ActiveVideoClip>>>,
    shares: Arc<Mutex<std::collections::HashMap<String, ShareJob>>>,
    lang: String,
}

fn share_status(e: &ShareError) -> u16 {
    match e {
        ShareError::PrivacyBlocked(_) => 403,
        ShareError::NotConfigured | ShareError::InsecureWorker => 409,
        ShareError::NotVideo | ShareError::InvalidMp4(_) => 400,
        ShareError::MissingFile(_) => 404,
        ShareError::Unauthorized
        | ShareError::Revoked
        | ShareError::TooLarge
        | ShareError::Http(..)
        | ShareError::Transport(_) => 502,
        ShareError::Store(_) => 500,
    }
}

fn share_error(e: ShareError) -> RpcError {
    RpcError(share_status(&e), e.to_string())
}

impl ClipsExtension {
    pub fn new(home: &Path, runtime: Arc<dyn ClipRuntime>) -> Self {
        let store = ClipStore::new(home);
        // Liegengebliebene Aufnahmen (Absturz) werden beim Start zu Clips; ohne gültiges Video bleibt das Audio liegen.
        let _ = store.recover_partials();
        Self {
            home: home.to_path_buf(),
            store,
            runtime,
            active: Mutex::new(None),
            shares: Arc::default(),
            lang: "de".into(),
        }
    }

    fn share_job(&self, id: &str) -> Option<ShareJob> {
        self.shares.lock().unwrap().get(id).cloned()
    }

    fn clip_json(&self, c: &Clip) -> Value {
        self.clip_json_with(c, self.share_job(&c.id))
    }

    /// Clip samt Upload-Stand lesen. Der Auftrag kommt zuerst: wird der Upload zwischen beiden Blicken fertig, heißt es noch
    /// einmal „uploading“ statt „none“ (Clip ohne Link gelesen, Auftrag schon weg).
    fn get_with_job(&self, id: &str) -> Result<(Clip, Option<ShareJob>), RpcError> {
        let job = self.share_job(id);
        Ok((self.get(id)?, job))
    }

    fn clip_json_with(&self, c: &Clip, job: Option<ShareJob>) -> Value {
        let mut v = json!({
            "id": c.id,
            "kind": match c.kind { ClipKind::Shot => "shot", ClipKind::Video => "video" },
            "timestamp": c.created,
            "title": c.display_title(),
            "windowTitle": c.window_title,
            "note": c.note,
            "markdown": c.to_markdown(),
            "imageUrl": format!("/api/clips/{}/image", c.id),
            "durationSec": c.duration_sec,
            "width": c.width,
            "height": c.height,
            "studioStyle": c.studio_style.as_str(),
            "privacy": c.privacy.as_str(),
            "shareUrl": c.share_url,
            "transcript": c.transcript,
        });
        if c.kind == ClipKind::Video {
            v["videoUrl"] = format!("/api/clips/{}/video", c.id).into();
        }
        v["shareState"] = match (&job, &c.share_url) {
            (Some(ShareJob::Uploading), _) => "uploading".into(),
            (Some(ShareJob::Failed(e, _)), _) => {
                v["shareError"] = e.clone().into();
                "error".into()
            }
            (None, Some(_)) => "shared".into(),
            (None, None) => "none".into(),
        };
        v
    }

    fn get(&self, id: &str) -> Result<Clip, RpcError> {
        self.store
            .get(id)
            .map_err(|_| RpcError(404, "Video nicht gefunden.".into()))
    }

    fn recording_json(rec: &dyn ActiveVideoClip) -> Value {
        let st = rec.status();
        json!({
            "id": rec.id(),
            "elapsedSec": st.elapsed_sec,
            "micLevel": st.mic_level,
            "mic": st.mic,
            "camera": st.camera,
            "frames": st.frames,
            "warning": st.warning,
        })
    }

    fn start_recording(&self, body: &Value) -> RpcResult {
        let mut active = self.active.lock().unwrap();
        if active.is_some() {
            return Err(RpcError(409, "Es läuft schon eine Aufnahme.".into()));
        }
        let mode = body["mode"].as_str().unwrap_or("screen");
        if !matches!(mode, "screen" | "window") {
            return Err(RpcError::bad("Ungültiger Modus"));
        }
        let privacy = match body["privacy"].as_str() {
            None => ClipPrivacy::Standard,
            Some(p) => ClipPrivacy::parse(p).ok_or_else(|| RpcError::bad("Ungültiges Profil"))?,
        };
        let studio_style = match body["studioStyle"].as_str() {
            None => StudioStyle::Obsidian,
            Some(s) => StudioStyle::parse(s).ok_or_else(|| RpcError::bad("Ungültiger Stil"))?,
        };
        let request = VideoRecordRequest {
            mode: mode.into(),
            title: body["title"].as_str().map(str::trim).unwrap_or("").chars().take(300).collect(),
            privacy,
            studio_style,
            camera: body["camera"].as_bool().unwrap_or(false),
            mic: body["mic"].as_bool().unwrap_or(true),
        };
        let partial = self
            .store
            .begin_video(request.title.clone(), String::new(), privacy, studio_style, epoch_sec())
            .map_err(|e| RpcError::failed(e.to_string()))?;
        let rec = match self.runtime.start_video(&self.store, partial.clone(), &request) {
            Ok(rec) => rec,
            Err(e) => {
                // Nichts aufgenommen: Entwurf wieder weg
                let _ = self.store.discard_partial(&partial);
                return Err(RpcError(503, e));
            }
        };
        let json = Self::recording_json(rec.as_ref());
        *active = Some(rec);
        Ok(json!({ "ok": true, "recording": json }))
    }

    fn start_share(&self, id: &str) -> RpcResult {
        // Profil zuerst, synchron: 403 bevor irgendetwas anderes passiert
        crate::clip_share::privacy_gate(&self.store, id).map_err(share_error)?;
        let config = WorkerConfig::load(&self.home).ok_or_else(|| share_error(ShareError::NotConfigured))?;
        let transport = self
            .runtime
            .share_transport()
            .ok_or_else(|| RpcError(503, "Teilen ist auf diesem System nicht verfügbar.".into()))?;
        {
            let mut shares = self.shares.lock().unwrap();
            if shares.get(id) == Some(&ShareJob::Uploading) {
                return Err(RpcError(409, "Upload läuft schon.".into()));
            }
            shares.insert(id.to_string(), ShareJob::Uploading);
        }
        // Upload im Hintergrund: der RPC-Server ist seriell und soll während eines 20-Minuten-Uploads antworten
        let (store, shares, id_owned, lang) = (self.store.clone(), self.shares.clone(), id.to_string(), self.lang.clone());
        let spawned = std::thread::Builder::new().name("tell-clip-share".into()).spawn(move || {
            let result = crate::clip_share::upload_clip(&store, &id_owned, Some(&config), transport.as_ref(), &lang);
            let mut shares = shares.lock().unwrap();
            match result {
                Ok(_) => {
                    shares.remove(&id_owned);
                }
                Err(e) => {
                    let code = share_status(&e);
                    shares.insert(id_owned, ShareJob::Failed(e.to_string(), code));
                }
            }
        });
        if let Err(e) = spawned {
            self.shares.lock().unwrap().remove(id);
            return Err(RpcError::failed(e.to_string()));
        }
        Ok(json!({ "ok": true, "state": "uploading" }))
    }

    fn revoke_share(&self, id: &str) -> Result<Clip, RpcError> {
        let clip = self.get(id)?;
        if clip.share_id.is_none() {
            return Ok(clip);
        }
        let config = WorkerConfig::load(&self.home);
        let transport = self
            .runtime
            .share_transport()
            .ok_or_else(|| RpcError(503, "Teilen ist auf diesem System nicht verfügbar.".into()))?;
        crate::clip_share::delete_share(&self.store, id, config.as_ref(), transport.as_ref()).map_err(share_error)
    }
}

impl Extension for ClipsExtension {
    fn handle(&self, method: &str, path: &str, body: &Value) -> RpcResult {
        match (method, path) {
            ("GET", "/api/clips") => {
                // Aufträge vor den Clips lesen, siehe `get_with_job`
                let jobs = self.shares.lock().unwrap().clone();
                let items: Vec<Value> = self
                    .store
                    .list()
                    .map_err(|e| RpcError::failed(e.to_string()))?
                    .iter()
                    .map(|c| self.clip_json_with(c, jobs.get(&c.id).cloned()))
                    .collect();
                // Liegengebliebene Aufnahmen (Absturz, Encoder-Fehler): Audio ist gesichert, die UI kann sie anbieten
                let active = self.active.lock().unwrap().as_ref().map(|r| r.id().to_string());
                let recoverable: Vec<Value> = self
                    .store
                    .list_partials()
                    .unwrap_or_default()
                    .into_iter()
                    .filter(|(c, _)| Some(&c.id) != active.as_ref())
                    .map(|(c, sec)| json!({ "id": c.id, "title": c.display_title(), "timestamp": c.created, "audioSec": sec }))
                    .collect();
                Ok(json!({ "ok": true, "items": items, "recoverable": recoverable }))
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
                    .create_shot(title, note, epoch_sec(), &png)
                    .map_err(|e| RpcError::failed(e.to_string()))?;
                Ok(json!({ "ok": true, "item": self.clip_json(&clip) }))
            }
            ("POST", "/api/clips/record/start") => self.start_recording(body),
            ("GET", "/api/clips/record/status") => {
                let active = self.active.lock().unwrap();
                Ok(json!({
                    "ok": true,
                    "recording": active.as_deref().map(Self::recording_json),
                }))
            }
            ("POST", "/api/clips/record/stop") => {
                let rec = self
                    .active
                    .lock()
                    .unwrap()
                    .take()
                    .ok_or_else(|| RpcError(409, "Keine Aufnahme aktiv.".into()))?;
                let (clip, warning) = rec.stop().map_err(|e| {
                    RpcError::failed(format!("{e} Die Aufnahme bleibt gesichert und wird beim nächsten Start wiederhergestellt."))
                })?;
                Ok(json!({ "ok": true, "item": self.clip_json(&clip), "warning": warning }))
            }
            ("POST", "/api/clips/record/cancel") => {
                let rec = self
                    .active
                    .lock()
                    .unwrap()
                    .take()
                    .ok_or_else(|| RpcError(409, "Keine Aufnahme aktiv.".into()))?;
                rec.cancel();
                Ok(json!({ "ok": true }))
            }
            ("GET", "/api/clips/worker") => {
                let config = WorkerConfig::load(&self.home);
                Ok(json!({
                    "ok": true,
                    "configured": config.is_some(),
                    "host": config.map(|c| c.display_host()),
                }))
            }
            ("POST", "/api/clips/worker") => {
                let config = WorkerConfig::new(
                    body["url"].as_str().unwrap_or(""),
                    body["token"].as_str().unwrap_or(""),
                )
                .map_err(|e| RpcError::bad(e.to_string()))?;
                config.save(&self.home).map_err(|e| RpcError::failed(e.to_string()))?;
                Ok(json!({ "ok": true, "configured": true, "host": config.display_host() }))
            }
            ("DELETE", "/api/clips/worker") => {
                WorkerConfig::clear(&self.home).map_err(|e| RpcError::failed(e.to_string()))?;
                Ok(json!({ "ok": true, "configured": false }))
            }
            _ => {
                let tail = path
                    .strip_prefix("/api/clips/")
                    .ok_or_else(|| RpcError(404, "Unbekannte Video-Route".into()))?;
                let (id, action) = tail.split_once('/').unwrap_or((tail, ""));
                if id.is_empty() || action.contains('/') {
                    return Err(RpcError(404, "Unbekannte Video-Route".into()));
                }
                match (method, action) {
                    ("GET", "") => {
                        let (clip, job) = self.get_with_job(id)?;
                        Ok(json!({ "ok": true, "item": self.clip_json_with(&clip, job) }))
                    }
                    ("POST" | "PATCH", "") => {
                        let mut clip = self.get(id)?;
                        if let Some(t) = body["title"].as_str() {
                            clip.title = t.trim().chars().take(300).collect();
                        }
                        if let Some(n) = body["note"].as_str() {
                            clip.note = n.trim().chars().take(10_000).collect();
                        }
                        self.store
                            .save(&clip)
                            .map_err(|e| RpcError::failed(e.to_string()))?;
                        Ok(json!({ "ok": true, "item": self.clip_json(&clip) }))
                    }
                    ("POST", "copy") => {
                        let clip = self.get(id)?;
                        let img = self
                            .store
                            .thumb_path(id)
                            .map_err(|e| RpcError::failed(e.to_string()))?;
                        self.runtime
                            .copy_clip(&clip.to_markdown(), &img)
                            .map_err(RpcError::failed)?;
                        Ok(json!({ "ok": true }))
                    }
                    ("POST", "share") => {
                        self.get(id)?;
                        self.start_share(id)
                    }
                    ("GET", "share") => {
                        let (clip, job) = self.get_with_job(id)?;
                        let item = self.clip_json_with(&clip, job);
                        Ok(json!({
                            "ok": true,
                            "state": item["shareState"],
                            "url": clip.share_url,
                            "error": item["shareError"],
                        }))
                    }
                    ("DELETE", "share") => {
                        let clip = self.revoke_share(id)?;
                        self.shares.lock().unwrap().remove(id);
                        Ok(json!({ "ok": true, "item": self.clip_json(&clip) }))
                    }
                    ("POST", "privacy") => {
                        let privacy = body["privacy"]
                            .as_str()
                            .and_then(ClipPrivacy::parse)
                            .ok_or_else(|| RpcError::bad("Ungültiges Profil"))?;
                        self.get(id)?;
                        // Ein laufender Upload prüft das Siegel vor jedem Request frisch und baut sich dann selbst zurück.
                        let mut clip = self
                            .store
                            .set_privacy(id, privacy)
                            .map_err(|e| RpcError::failed(e.to_string()))?;
                        let mut warning = None;
                        if privacy.is_offline() && clip.share_id.is_some() {
                            match self.revoke_share(id) {
                                Ok(c) => clip = c,
                                Err(e) => warning = Some(format!("Link konnte noch nicht widerrufen werden: {}", e.1)),
                            }
                        }
                        Ok(json!({ "ok": true, "item": self.clip_json(&clip), "warning": warning }))
                    }
                    ("DELETE", "") => {
                        if self.active.lock().unwrap().as_ref().is_some_and(|r| r.id() == id) {
                            return Err(RpcError(409, "Aufnahme läuft noch. Erst stoppen oder abbrechen.".into()));
                        }
                        let clip = match self.store.get(id) {
                            Ok(c) => Some(c),
                            Err(e) if e.kind() == std::io::ErrorKind::InvalidInput => {
                                return Err(RpcError::bad(e.to_string()))
                            }
                            Err(_) => None,
                        };
                        // Geteilter Clip: Link zuerst widerrufen, sonst bliebe er ohne lokale ID im Netz
                        if clip.as_ref().is_some_and(|c| c.share_id.is_some()) && body["force"].as_bool() != Some(true) {
                            self.revoke_share(id).map_err(|e| {
                                RpcError(e.0, format!("{} Video bleibt, bis der Link widerrufen ist.", e.1))
                            })?;
                        }
                        let existed = self
                            .store
                            .delete(id)
                            .map_err(|e| RpcError::bad(e.to_string()))?;
                        if !existed {
                            return Err(RpcError(404, "Video nicht gefunden.".into()));
                        }
                        self.shares.lock().unwrap().remove(id);
                        Ok(json!({ "ok": true }))
                    }
                    _ => Err(RpcError(404, "Unbekannte Video-Route".into())),
                }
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
            .thumb_path(id)
            .and_then(fs::read)
            .map(|bytes| ("image/png".to_string(), bytes))
            .map_err(|_| RpcError(404, "Video-Bild nicht gefunden.".into()));
        Some(res)
    }

    fn handle_media(&self, method: &str, path: &str) -> Option<Result<(String, PathBuf), RpcError>> {
        if method != "GET" {
            return None;
        }
        let id = path.strip_prefix("/api/clips/")?.strip_suffix("/video")?;
        if id.contains('/') {
            return None;
        }
        let res = self
            .store
            .video_path(id)
            .ok()
            .filter(|p| p.is_file())
            .map(|p| ("video/mp4".to_string(), p))
            .ok_or_else(|| RpcError(404, "Video nicht gefunden.".into()));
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

        // 2. Sync: create -> QR + status flag (never the mnemonic words) -> sync now -> disable -> pair back
        let s0 = app.route("GET", "/api/sync", &Value::Null).unwrap();
        assert_eq!(s0["enabled"], false);
        assert_eq!(s0["hasRecoveryKey"], false);
        assert!(s0.get("words").is_none());
        let s1 = app
            .route("POST", "/api/sync/create", &json!({}))
            .unwrap();
        assert_eq!(s1["enabled"], true);
        assert!(s1["qrSvg"].as_str().unwrap().starts_with("<svg"));
        assert_eq!(s1["hasRecoveryKey"], true);
        assert!(s1.get("words").is_none(), "status_json darf die 12 Wörter nie ausgeben");
        let recovery: Vec<&str> = s1["recovery_words"]
            .as_array()
            .expect("Create-Antwort liefert die 12 Wörter einmalig")
            .iter()
            .map(|w| w.as_str().unwrap())
            .collect();
        assert_eq!(recovery.len(), 12);
        let uri = s1["pairingUri"].as_str().unwrap();
        let phrase = uri
            .trim_start_matches("tell-sync://v1/")
            .split('-')
            .collect::<Vec<_>>()
            .join(" ");
        assert_eq!(recovery.join(" "), phrase);
        let status = app.route("GET", "/api/sync", &Value::Null).unwrap();
        assert_eq!(status["hasRecoveryKey"], true);
        assert!(status.get("words").is_none(), "auch der Statusabruf enthält keine Wörter");
        assert!(status.get("recovery_words").is_none());
        assert!(!status.to_string().contains("\"words\""));
        assert!(!status.to_string().contains("\"recovery_words\""));
        let alias = app.route("GET", "/api/sync/status", &Value::Null).unwrap();
        assert_eq!(alias["hasRecoveryKey"], true);
        assert!(!alias.to_string().contains("\"recovery_words\""));
        assert!(
            app.route("POST", "/api/sync/recovery-words", &json!({})).is_err(),
            "ohne ausdrückliche Bestätigung keine Wörter"
        );
        assert!(app
            .route("POST", "/api/sync/recovery-words", &json!({"confirm": false}))
            .is_err());
        let revealed = app
            .route("POST", "/api/sync/recovery-words", &json!({"confirm": true}))
            .unwrap();
        assert_eq!(revealed["recovery_words"].as_array().unwrap().len(), 12);
        assert_eq!(
            revealed["recovery_words"].as_array().unwrap().iter().map(|w| w.as_str().unwrap()).collect::<Vec<_>>(),
            recovery
        );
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
