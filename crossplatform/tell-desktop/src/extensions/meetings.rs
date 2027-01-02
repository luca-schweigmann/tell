//! Meetings-Adapter: Routen unter `/api/meetings`, Call-Erkennung, Notizen und belegte Zusammenfassung.

use crate::calls::{CallDetector, CallHint, DetectedCall, HintNotice, HintStart};
use crate::mcp::McpAccess;
use crate::meeting_synthesis::{EvidenceKind, EvidenceRef, MeetingSynthesis};
use crate::meetings::{
    consent_notice, is_room, call_only, merge_warnings, paragraphs, pauses, speaker_code, ConsentChannel, LiveShared, LiveView, Meeting, MeetingMarker, MeetingPrivacy, MeetingSegment, MeetingSession, MeetingStore,
    RecordingConsent, RecordingMode,
};
use crate::server::{Extension, RpcError, RpcResult};
use serde_json::{json, Value};
use std::ops::Deref;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock, PoisonError, Weak};

use super::epoch_sec;

fn privacy_str(p: MeetingPrivacy) -> &'static str {
    match p {
        MeetingPrivacy::Standard => "standard",
        MeetingPrivacy::Local => "local",
    }
}

fn meeting_summary_json(m: &Meeting) -> Value {
    json!({
        "id": m.id,
        "title": m.title,
        "startedAt": m.started,
        "durationSec": m.duration_sec,
        "privacy": if m.exportable() { "standard" } else { "local" },
        "segmentCount": m.segments.len(),
        "summary": "",
        "finished": m.finished,
        "lifecycle": m.lifecycle,
        "pendingNotices": m.pending_notices,
        "captureWarning": m.capture_warning,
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
    let room = is_room(&m.segments);
    let imported = m.metadata.external_source_id.is_some();
    let segments: Vec<Value> = m
        .segments
        .iter()
        .map(|s| {
            json!({
                "ts": s.ts_sec,
                "speaker": if imported { m.speaker_of(s) } else { speaker_code(s.speaker, room) },
                "text": s.text,
            })
        })
        .collect();
    let markers: Vec<Value> = m
        .markers
        .iter()
        .map(marker_json)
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
        "endSec": m.end_sec(),
        "privacy": if m.exportable() { "standard" } else { "local" },
        "segmentCount": m.segments.len(),
        "summary": "",
        "finished": m.finished,
        "lifecycle": m.lifecycle,
        "pendingNotices": m.pending_notices,
        "captureWarning": m.capture_warning,
        "segments": segments,
        "markers": markers,
        "notes": notes,
        "synthesis": m.synthesis.as_ref().map(synthesis_json),
        "agentNotes": agent_notes_json(m),
        "sharedWithMcp": shared_with_mcp,
    })
}

/// Notizen verbundener Agenten, getrennt von den eigenen. Ein Beleg nennt die Stelle im Transkript; zeigt er ins Leere (das
/// Transkript kam neu vom anderen Gerät), zählt `missingEvidence` ihn, statt eine falsche Stelle zu öffnen.
fn agent_notes_json(m: &Meeting) -> Vec<Value> {
    let segment = |id: &str| {
        m.segments
            .iter()
            .enumerate()
            .find(|(i, s)| s.segment_id.as_deref().map_or_else(|| format!("s{:03}", i + 1) == id, |known| known == id))
    };
    m.metadata
        .agent_notes
        .iter()
        .map(|n| {
            let evidence: Vec<Value> = n
                .segment_refs
                .iter()
                .filter_map(|id| segment(id).map(|(i, s)| (id, i, s)))
                .map(|(id, i, s)| json!({"segmentId": id, "segmentIndex": i, "tsSec": s.ts_sec, "speaker": m.speaker_of(s), "quote": s.text}))
                .collect();
            json!({
                "id": n.id,
                "agentId": n.agent_id,
                "title": n.title,
                "markdown": n.markdown,
                "updatedAt": n.updated_at,
                "missingEvidence": n.segment_refs.len() - evidence.len(),
                "evidence": evidence,
            })
        })
        .collect()
}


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
    /// Mikrofon und Systemton schließen, das Meeting bleibt offen. Erst `Ok`, wenn beide wirklich zu sind.
    fn pause(&mut self) -> Result<(), String> {
        Err("Pausieren ist in diesem Meeting nicht verfügbar.".into())
    }
    fn resume(&mut self) -> Result<(), String> {
        Err("Fortsetzen ist in diesem Meeting nicht verfügbar.".into())
    }
    fn stop(self: Box<Self>) -> Result<(Meeting, Option<String>), String>;
}

pub trait MeetingLauncher: Send + Sync {
    fn start(&self, session: MeetingSession) -> Result<Box<dyn ActiveMeetingHandle>, String>;
    /// Native Call-Kapsel anlegen. `None`: diese Plattform hat keine, die Oberfläche zeigt den Hinweis als Karte.
    fn call_hint(&self, _start: HintStart, _notice: HintNotice) -> Option<Box<dyn CallHint>> {
        None
    }
}

/// Gerade erkannter Call (Zoom, Teams, Meet …) für den leisen Hinweis in der Oberfläche
pub type DetectedCallSlot = Arc<Mutex<Option<DetectedCall>>>;

/// Geteilter Zustand, damit auch die Call-Kapsel (eigener Thread) ein Meeting starten kann.
pub struct MeetingsState {
    home: PathBuf,
    store: MeetingStore,
    launcher: Arc<dyn MeetingLauncher>,
    active: Mutex<Option<Box<dyn ActiveMeetingHandle>>>,
    /// Live-Ansicht und Titelbefehl der laufenden Sitzung
    live: Mutex<Option<Arc<LiveShared>>>,
    detected_call: DetectedCallSlot,
    finalizing: Mutex<Option<String>>,
    hint: OnceLock<Option<Box<dyn CallHint>>>,
    me: Weak<MeetingsState>,
}

pub struct MeetingsExtension {
    state: Arc<MeetingsState>,
}

impl Deref for MeetingsExtension {
    type Target = MeetingsState;
    fn deref(&self) -> &MeetingsState {
        &self.state
    }
}

/// Startwunsch nach § 201 StGB: Modus und Einwilligung sind immer ausdrücklich gewählt.
struct StartRequest {
    privacy: MeetingPrivacy,
    mode: RecordingMode,
    title: Option<String>,
    consent: ConsentChannel,
}

/// Ohne Angabe gilt der gespeicherte Standard: die Oberfläche lässt den Speicherort weg, solange niemand ihn gewählt hat.
fn parse_privacy(value: &Value, home: &Path) -> Result<MeetingPrivacy, RpcError> {
    match value {
        Value::Null => Ok(default_privacy(home)),
        Value::String(s) if s == "local" => Ok(MeetingPrivacy::Local),
        Value::String(s) if s == "standard" => Ok(MeetingPrivacy::Standard),
        _ => Err(RpcError::bad("Ungültiger Speicherort")),
    }
}

fn parse_mode(value: &Value) -> Result<RecordingMode, RpcError> {
    value
        .as_str()
        .and_then(RecordingMode::parse)
        .ok_or_else(|| RpcError::bad("Bitte wähle zuerst: Nur Text oder Mit lokalem Audio."))
}

impl StartRequest {
    fn parse(body: &Value, home: &Path) -> Result<Self, RpcError> {
        let mode = parse_mode(&body["mode"])?;
        let privacy = parse_privacy(&body["privacy"], home)?;
        if body["consent"]["confirmed"] != Value::Bool(true) {
            return Err(RpcError::bad(
                "Ohne Einverständnis aller im Gespräch startet Tell nicht (§ 201 StGB). Bitte erst fragen und bestätigen.",
            ));
        }
        let consent = body["consent"]["by"]
            .as_str()
            .and_then(ConsentChannel::parse)
            .ok_or_else(|| RpcError::bad("Bitte angeben, wie alle zugestimmt haben: mündlich, im Chat oder in der Einladung."))?;
        let title = body["title"].as_str().map(str::trim).filter(|t| !t.is_empty()).map(str::to_string);
        Ok(Self { privacy, mode, title, consent })
    }
}

fn consent_str(c: ConsentChannel) -> &'static str {
    match c {
        ConsentChannel::Verbal => "verbal",
        ConsentChannel::Chat => "chat",
        ConsentChannel::Invitation => "invitation",
    }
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
            state: Arc::new_cyclic(|me| MeetingsState {
                me: me.clone(),
                home: home.to_path_buf(),
                store: MeetingStore::new(home),
                launcher,
                active: Mutex::new(None),
                live: Mutex::new(None),
                detected_call: Arc::default(),
                finalizing: Mutex::new(None),
                hint: OnceLock::new(),
            }),
        }
    }
}

/// Speicherort, den Luca in den Einstellungen als Standard gewählt hat (wie `meetingPrivacy` der Oberfläche)
fn default_privacy(home: &Path) -> MeetingPrivacy {
    let shell: Value = std::fs::read(crate::theme::shell_path(home))
        .ok()
        .and_then(|b| serde_json::from_slice(&b).ok())
        .unwrap_or(Value::Null);
    if shell["meetingPrivacy"] == "local" { MeetingPrivacy::Local } else { MeetingPrivacy::Standard }
}

impl MeetingsState {

    /// Läuft gerade eine Meeting-Aufnahme?
    pub fn is_active(&self) -> bool {
        if self.finalizing.lock().unwrap_or_else(std::sync::PoisonError::into_inner).is_some() { return true; }
        self.active.lock().unwrap_or_else(std::sync::PoisonError::into_inner).is_some()
    }

    /// Slot des Call-Hinweises (der Windows-Abfrage-Thread schreibt, `GET /api/meetings` liest)
    pub fn detected_call(&self) -> DetectedCallSlot {
        self.detected_call.clone()
    }

    /// Eine Abfrage des Call-Hinweises über eine Fensterliste. Läuft ein Meeting, ruht die Erkennung und der Hinweis
    /// verschwindet. Entprellt über den [`CallDetector`]; endet der Call, verschwindet der Hinweis. Kein Fokus, kein Fenster.
    pub fn poll_calls<D: CallDetector>(&self, watcher: &mut D, windows: &[D::Window]) -> Option<DetectedCall> {
        if self.is_active() {
            *self.detected_call.lock().unwrap_or_else(std::sync::PoisonError::into_inner) = None;
            watcher.reset();
            self.update_hint(None, true);
            return None;
        }
        let announced = watcher.poll(windows);
        let mut slot = self.detected_call.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        if let Some(call) = &announced {
            *slot = Some(call.clone());
        } else if D::detect(windows).is_none() {
            *slot = None;
        }
        let current = slot.clone();
        drop(slot);
        self.update_hint(current.as_ref(), false);
        current
    }

    /// Kapsel erst beim ersten erkannten Call anlegen (eigener Fenster-Thread, nur unter Windows).
    fn update_hint(&self, call: Option<&DetectedCall>, meeting_active: bool) {
        let hint = match self.hint.get() {
            Some(hint) => hint.as_ref(),
            None if call.is_none() => return,
            None => self.hint.get_or_init(|| self.spawn_hint()).as_ref(),
        };
        if let Some(hint) = hint {
            hint.update(call, meeting_active);
        }
    }

    fn spawn_hint(&self) -> Option<Box<dyn CallHint>> {
        let state = self.me.clone();
        let home = self.home.clone();
        let notice = Arc::new(move || consent_notice(RecordingMode::default(), default_privacy(&home)));
        let start = Arc::new(move |by: ConsentChannel| -> Result<(), String> {
            let state = state.upgrade().ok_or("Tell wird beendet.")?;
            let request = StartRequest {
                privacy: default_privacy(&state.home),
                mode: RecordingMode::default(),
                title: None,
                consent: by,
            };
            state.start_from_hint(request).map(|_| ()).map_err(|e| e.1)
        });
        self.launcher.call_hint(start, notice)
    }

    fn shared_with_mcp(&self, id: &str) -> bool {
        tell_core::connections::Connections::new(&self.home).is_shared(id)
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
            .unwrap_or_else(std::sync::PoisonError::into_inner)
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
            let mut guard = self.active.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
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

    fn active_json(handle: &dyn ActiveMeetingHandle, live: Option<&LiveView>) -> Value {
        let (mic_level, sys_level, warning) = handle.levels();
        let mut out = json!({
            "id": handle.id(),
            "title": handle.title(),
            "startedAt": handle.started(),
            "privacy": privacy_str(handle.privacy()),
            "micLevel": mic_level,
            "sysLevel": sys_level,
            "warning": warning,
            "segments": [],
            "paragraphs": [],
            "markers": [],
        });
        let Some(v) = live else { return out };
        // Ohne hörbaren Call-Ton ist es ein Gespräch im Raum: das Mikrofon hört alle.
        let room = !v.system_heard;
        let track = |t: &crate::meetings::TrackView| json!({"level": t.level, "health": t.health, "hasData": t.has_data, "live": t.live});
        out["title"] = json!(v.title);
        out["mode"] = json!(v.mode.as_str());
        out["modeLabel"] = json!(v.mode.label());
        out["segments"] = v.segments.iter().map(|s| live_segment_json(s, room)).collect();
        out["paragraphs"] = paragraphs(&v.segments, &pauses(&v.markers))
            .iter()
            .map(|p| json!({"ts": p.ts_sec, "end": p.end_sec, "speaker": speaker_code(p.speaker, room), "text": p.text}))
            .collect();
        out["markers"] = v.markers.iter().map(marker_json).collect();
        out["paused"] = json!(v.paused);
        out["elapsedSec"] = json!(v.elapsed_sec);
        out["savedThroughSec"] = json!(v.saved_through_sec);
        out["backlogSec"] = json!(v.backlog_sec);
        out["status"] = json!(v.status(handle.started()));
        out["tracks"] = json!({"mic": track(&v.tracks[0]), "system": track(&v.tracks[1])});
        let warning = merge_warnings(warning, Some(v));
        out["warningCalm"] = json!(warning.as_deref().is_some_and(call_only));
        out["warning"] = json!(warning);
        out
    }

    fn active_live(&self, id: &str) -> Option<Arc<LiveShared>> {
        if !self.active_is(id) {
            return None;
        }
        self.live.lock().unwrap_or_else(PoisonError::into_inner).clone()
    }

    /// Start aus der Call-Kapsel: dieselben Sperren wie eine HTTP-Route (erst `finalizing`, dann `active`).
    fn start_from_hint(&self, request: StartRequest) -> RpcResult {
        let finalizing = self.finalizing.lock().unwrap_or_else(PoisonError::into_inner);
        if finalizing.is_some() {
            return Err(RpcError(409, "Meeting wird noch verarbeitet.".into()));
        }
        let result = self.start_meeting(request);
        drop(finalizing);
        result
    }

    fn start_meeting(&self, request: StartRequest) -> RpcResult {
        let mut guard = self.active.lock().unwrap_or_else(PoisonError::into_inner);
        if guard.is_some() {
            return Err(RpcError(409, "Es läuft schon ein Meeting.".into()));
        }
        let started = epoch_sec();
        let consent = RecordingConsent { given_at: started, by: request.consent };
        let mut session = MeetingSession::start(self.store.clone(), request.privacy, request.mode, started, consent)
            .map_err(|e| RpcError::failed(e.to_string()))?;
        if let Some(title) = request.title {
            session.set_title(title).map_err(|e| RpcError::failed(e.to_string()))?;
        }
        let id = session.meeting().id.clone();
        let live = session.live();
        let handle = self.launcher.start(session).map_err(|error| {
            let _ = self.store.failed(&id);
            RpcError::failed(error)
        })?;
        tell_core::webhooks::meeting_event(&self.home, &id, tell_core::webhooks::MeetingEvent::Started);
        let mut active_val = Self::active_json(handle.as_ref(), Some(&live.view()));
        active_val["consent"] = json!(consent_str(request.consent));
        *guard = Some(handle);
        *self.live.lock().unwrap_or_else(PoisonError::into_inner) = Some(live);
        drop(guard);
        *self.detected_call.lock().unwrap_or_else(PoisonError::into_inner) = None;
        self.update_hint(None, true);
        Ok(json!({ "ok": true, "active": active_val }))
    }
}

/// `kind` haben nur Pausen: `trackStopped` („Pausiert“) und `trackStarted` („Fortgesetzt“), Namen wie auf dem Mac.
fn marker_json(m: &MeetingMarker) -> Value {
    json!({"ts": m.ts_sec, "text": m.text, "kind": m.kind})
}

fn live_segment_json(s: &MeetingSegment, room: bool) -> Value {
    json!({"ts": s.ts_sec, "end": s.end_sec, "speaker": speaker_code(s.speaker, room), "text": s.text})
}

struct Finalizing<'a>(&'a Mutex<Option<String>>);

impl Drop for Finalizing<'_> {
    fn drop(&mut self) {
        *self.0.lock().unwrap_or_else(std::sync::PoisonError::into_inner) = None;
    }
}

impl Extension for MeetingsExtension {
    fn handle(&self, method: &str, path: &str, body: &Value) -> RpcResult {
        self.state.route(method, path, body)
    }
}

impl MeetingsState {
    fn route(&self, method: &str, path: &str, body: &Value) -> RpcResult {
        // Reserve only the journal that is being finalized. Never hold a lock across ASR.
        let transition = (method != "GET").then(|| self.finalizing.lock().unwrap_or_else(std::sync::PoisonError::into_inner));
        if let Some(id) = transition.as_deref().and_then(Option::as_deref) {
            let target = path.strip_prefix("/api/meetings/").and_then(|tail| tail.split('/').next());
            if matches!(target, Some("start" | "pause" | "resume" | "stop")) || target == Some(id) {
                return Err(RpcError(409, "Meeting wird noch verarbeitet.".into()));
            }
        }
        match (method, path) {
            ("GET", "/api/meetings") => {
                let detected_call = self
                    .detected_call
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .as_ref()
                    .map(detected_call_json);
                let active_guard = self.active.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
                let active_id = active_guard.as_ref().map(|a| a.id().to_string());
                let live = self.live.lock().unwrap_or_else(PoisonError::into_inner).as_ref().map(|l| l.view());
                let active = active_guard.as_deref().map(|h| Self::active_json(h, live.as_ref()));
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
            ("POST", "/api/meetings/start") => self.start_meeting(StartRequest::parse(body, &self.home)?),
            ("POST", "/api/meetings/notice") => {
                let mode = parse_mode(&body["mode"])?;
                let privacy = parse_privacy(&body["privacy"], &self.home)?;
                Ok(json!({ "ok": true, "text": consent_notice(mode, privacy) }))
            }
            ("POST", "/api/meetings/pause" | "/api/meetings/resume") => {
                let mut guard = self.active.lock().unwrap_or_else(PoisonError::into_inner);
                let active = guard.as_mut().ok_or_else(|| RpcError(409, "Kein Meeting aktiv.".into()))?;
                if path.ends_with("/pause") { active.pause() } else { active.resume() }.map_err(RpcError::failed)?;
                let live = self.live.lock().unwrap_or_else(PoisonError::into_inner).as_ref().map(|l| l.view());
                Ok(json!({ "ok": true, "active": Self::active_json(active.as_ref(), live.as_ref()) }))
            }
            ("POST", "/api/meetings/stop") => {
                let handle = self
                    .active
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .take()
                    .ok_or_else(|| RpcError(409, "Kein Meeting aktiv.".into()))?;
                self.live.lock().unwrap_or_else(PoisonError::into_inner).take();
                let id = handle.id().to_owned();
                if let Some(mut reservation) = transition {
                    *reservation = Some(id.clone());
                }
                let _reservation = Finalizing(&self.finalizing);
                let (meeting, mut warning) = handle.stop().map_err(|error| {
                    let _ = self.store.failed(&id);
                    RpcError::failed(error)
                })?;
                // Belegte Notizen gleich erzeugen; scheitert das, bleibt das gespeicherte Meeting unverändert erhalten.
                let meeting = self.store.synthesize(&meeting.id).unwrap_or_else(|_| {
                    let message = "Ergänzte Notizen konnten nicht gespeichert werden.";
                    warning = Some(match warning.take() {
                        Some(track) => format!("{track} {message}"),
                        None => message.into(),
                    });
                    meeting
                });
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
                if let ("POST", Some(id)) = (method, tail.strip_suffix("/acknowledge")) {
                    let notice = body["noticeId"].as_str().ok_or_else(|| RpcError::bad("Meldung fehlt."))?;
                    self.store.acknowledge(id, notice).map_err(|e| RpcError::failed(e.to_string()))?;
                    return Ok(json!({"ok":true}));
                }
                if let ("POST", Some(id)) = (method, tail.strip_suffix("/marker")) {
                    let mut guard = self.active.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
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
                        .unwrap_or_else(std::sync::PoisonError::into_inner)
                        .as_ref()
                        .is_some_and(|a| a.id() == id)
                    {
                        return Err(RpcError(409, "Laufendes Meeting erst beenden.".into()));
                    }
                    return Err(RpcError(403, "Lokale Meetings bleiben lokal.".into()));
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
                    // Läuft das Meeting, geht der Titel als Befehl an die Sitzung, sonst überschriebe der Stopp ihn.
                    if let Some(live) = self.active_live(id) {
                        let title = live.request_title(&title).map_err(|_| RpcError::bad("Titel darf nicht leer sein."))?;
                        let mut meeting = self.existing(id)?;
                        meeting.title = title;
                        return self.detail_response(&meeting);
                    }
                    self.existing(id)?;
                    let meeting = self.store.update(id, |m| { m.title = title; Ok(()) })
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
                                .unwrap_or_else(std::sync::PoisonError::into_inner)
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
                            if McpAccess::load(&self.home).shared_meetings.iter().any(|m| m == tail) {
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
