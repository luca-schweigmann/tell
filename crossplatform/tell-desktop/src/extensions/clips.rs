//! Videos und App-Shots unter `/api/clips`: Bildschirmfotos, Videoaufnahmen, Zuschnitt, Export und Freigabe-Links.
//! Die Video-Taste und `tell://video` laufen über [`toggle_video`] in dieselbe Aufnahme wie der Knopf in der Oberfläche.

use crate::clip_share::{HttpTransport, ShareError, WorkerConfig};
use crate::clips::{Clip, ClipKind, ClipPrivacy, ClipStore, PartialVideo, StudioStyle};
use crate::server::{Extension, RpcError, RpcResult};
use serde_json::{json, Value};
use std::collections::HashSet;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard};

use super::epoch_sec;

/// Sperre auch nach einer Panik weiter benutzen: sonst wären alle Videos bis zum Neustart unerreichbar
fn lock<T: ?Sized>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

/// Optionen einer Videoaufnahme (aus `POST /api/clips/record/start`)
#[derive(Debug, Clone, PartialEq)]
pub struct VideoRecordRequest {
    /// `screen`, `window` (Vordergrundfenster beim Start) oder `region`
    pub mode: String,
    /// Bildschirmbereich (x, y, Breite, Höhe) für `region`
    pub region: Option<(i32, i32, i32, i32)>,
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

/// Aufnahmen, die noch niemand löschen oder als unterbrochen anbieten darf. Eine Sperre für beide Felder: Beim Stopp wechselt
/// die Aufnahme ohne Lücke von `active` nach `finalizing`.
#[derive(Default)]
struct Recordings {
    active: Option<Box<dyn ActiveVideoClip>>,
    /// Gestoppt, aber noch nicht fertig zusammengefügt, transkribiert und gesichert
    finalizing: HashSet<String>,
}

impl Recordings {
    fn busy(&self, id: &str) -> bool {
        self.finalizing.contains(id) || self.active.as_ref().is_some_and(|r| r.id() == id)
    }
}

/// Hält die Aufnahme in `finalizing`, auch wenn der Abschluss scheitert oder mit einer Panik endet
struct Finalizing {
    recordings: Arc<Mutex<Recordings>>,
    id: String,
}

impl Drop for Finalizing {
    fn drop(&mut self) {
        lock(&self.recordings).finalizing.remove(&self.id);
    }
}

/// Laufende Aufnahme zum Stoppen oder Abbrechen herausnehmen. Der Wächter muss bis zum Ende davon leben.
fn take_active(recordings: &Arc<Mutex<Recordings>>) -> Option<(Box<dyn ActiveVideoClip>, Finalizing)> {
    let mut all = lock(recordings);
    let rec = all.active.take()?;
    let id = rec.id().to_string();
    all.finalizing.insert(id.clone());
    Some((rec, Finalizing { recordings: recordings.clone(), id }))
}

/// Ziel eines Fotos, einmal festgelegt: genau dieses Ziel wird geprüft und aufgenommen
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ShotTarget {
    Screen,
    /// Fenster-Handle, beim Festlegen das Vordergrundfenster
    Window(isize),
    /// Bereich (x, y, Breite, Höhe) in Bildschirmkoordinaten
    Region(i32, i32, i32, i32),
}

pub trait ClipRuntime: Send + Sync {
    /// Kann diese Plattform die Video-Taste global belegen? Standard: Windows-Regel (`RegisterHotKey`).
    fn video_key_ok(&self, chord: &tell_core::platform::Chord) -> bool {
        tell_core::platform::windows::chord_vks(chord).and_then(|vks| crate::clips::hotkey_parts(&vks)).is_some()
    }
    /// Ziel für `POST /api/clips/capture` festlegen (`window` braucht die Plattform, `region` lässt aufziehen)
    fn shot_target(&self, mode: &str) -> Result<ShotTarget, String> {
        match mode {
            "region" => self.choose_region().map(|(x, y, w, h)| ShotTarget::Region(x, y, w, h)),
            "window" => Err("Fensterfotos sind auf diesem System nicht verfügbar.".into()),
            _ => Ok(ShotTarget::Screen),
        }
    }
    /// Was das Datenschutz-Tor ([`crate::appshot::gate_all`]) prüft: bei `Window` das Zielfenster, immer das aktuelle
    /// Vordergrundfenster samt fokussiertem Passwortfeld. Leer ⇒ gesperrt.
    fn shot_contexts(&self, target: &ShotTarget) -> Vec<crate::appshot::ShotContext>;
    /// Foto des Ziels als PNG mit Titel. Läuft nur, wenn das Tor vorher offen war; danach wird noch einmal geprüft.
    fn capture(&self, target: &ShotTarget) -> Result<(String, Vec<u8>), String>;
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
    /// HTTPS-Weg zum Video-Server (None = Teilen nicht verfügbar)
    fn share_transport(&self) -> Option<Arc<dyn HttpTransport>> {
        None
    }
    /// Bereich auf dem Bildschirm aufziehen lassen (None = abgebrochen oder nicht verfügbar)
    fn pick_region(&self) -> Option<(i32, i32, i32, i32)> {
        None
    }
    /// Wie [`pick_region`](Self::pick_region), aber mit Grund: fehlt das Werkzeug, soll das nicht „nicht gewählt“ heißen.
    fn choose_region(&self) -> Result<(i32, i32, i32, i32), String> {
        self.pick_region().ok_or_else(|| "Kein Bereich gewählt.".into())
    }
    /// Video nach `dst` schreiben; mit `trim` nur den Abschnitt (Sekunden). Ohne Zuschnitt reicht eine Kopie.
    fn export_video(&self, src: &Path, dst: &Path, trim: Option<(f64, f64)>) -> Result<(), String> {
        match trim {
            None => fs::copy(src, dst).map(|_| ()).map_err(|e| e.to_string()),
            Some(_) => Err("Zuschneiden ist auf diesem System nicht verfügbar.".into()),
        }
    }
}

/// Ergebnis von Video-Taste oder `tell://video`
#[derive(Debug, Clone, PartialEq)]
pub enum VideoToggle {
    Started,
    Stopped { title: String, warning: Option<String> },
}

/// Gemeinsamer Stand für Oberfläche und Video-Taste
#[derive(Clone)]
struct VideoControl {
    home: PathBuf,
    store: ClipStore,
    runtime: Arc<dyn ClipRuntime>,
    recordings: Arc<Mutex<Recordings>>,
}

static VIDEO: Mutex<Option<VideoControl>> = Mutex::new(None);

/// Video-Taste/Deep-Link: läuft eine Aufnahme, wird sie beendet und gesichert, sonst startet eine neue
/// (Art aus den App-Shot-Einstellungen, Mikrofon an, Kamera aus).
pub fn toggle_video() -> Result<VideoToggle, String> {
    let control = lock(&VIDEO).clone().ok_or("Tell ist noch nicht bereit.")?;
    control.toggle()
}

impl VideoControl {
    fn toggle(&self) -> Result<VideoToggle, String> {
        if let Some((rec, _finalizing)) = take_active(&self.recordings) {
            let (clip, warning) = rec
                .stop()
                .map_err(|e| format!("{e} Die Aufnahme bleibt gesichert und wird beim nächsten Start wiederhergestellt."))?;
            return Ok(VideoToggle::Stopped { title: clip.display_title().to_string(), warning });
        }
        let mode = crate::appshot::Settings::load(&self.home).normalized().video_mode;
        let request = VideoRecordRequest {
            mode,
            region: None,
            title: String::new(),
            privacy: default_privacy(&self.home),
            studio_style: StudioStyle::Obsidian,
            camera: false,
            mic: true,
        };
        self.start(request).map(|_| VideoToggle::Started).map_err(|e| e.1)
    }

    /// Aufnahme starten. Ein Bereich wird vorher (ohne Sperre) gewählt; Abbruch dort ⇒ 409, nichts angelegt.
    fn start(&self, mut request: VideoRecordRequest) -> Result<Value, RpcError> {
        let busy = || RpcError(409, "Es läuft schon eine Aufnahme.".into());
        if lock(&self.recordings).active.is_some() {
            return Err(busy());
        }
        if request.mode == "region" && request.region.is_none() {
            request.region = Some(
                self.runtime
                    .choose_region()
                    .map_err(|e| RpcError(409, format!("{e} Nichts aufgenommen.")))?,
            );
        }
        let mut recordings = lock(&self.recordings);
        if recordings.active.is_some() {
            return Err(busy());
        }
        let (privacy, studio_style) = (request.privacy, request.studio_style);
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
        let json = ClipsExtension::recording_json(rec.as_ref());
        recordings.active = Some(rec);
        Ok(json)
    }
}

/// Speicherort neuer Videos aus den Einstellungen (`videoPrivacy`): gilt für Knopf, Video-Taste und `tell://video`
pub fn default_privacy(home: &Path) -> ClipPrivacy {
    let shell: Value = fs::read(crate::theme::shell_path(home)).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or(Value::Null);
    if shell["videoPrivacy"] == "local" { ClipPrivacy::Local } else { ClipPrivacy::Standard }
}

fn region_from(v: &Value) -> Option<(i32, i32, i32, i32)> {
    let n = |k: &str| v[k].as_i64().and_then(|n| i32::try_from(n).ok());
    let (x, y, w, h) = (n("x")?, n("y")?, n("w")?, n("h")?);
    (w >= 16 && h >= 16).then_some((x, y, w, h))
}

/// Dateiname für einen Export: lesbarer Titel ohne Pfadzeichen, nie leer
fn export_name(title: &str, trimmed: bool) -> String {
    let clean = title
        .chars()
        .map(|c| if c.is_alphanumeric() || matches!(c, ' ' | '-' | '_' | '.') { c } else { ' ' })
        .collect::<String>()
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .chars()
        .take(80)
        .collect::<String>()
        // Windows: kein Punkt oder Leerzeichen am Anfang oder Ende
        .trim_matches(['.', ' '])
        .to_string();
    // reservierte Gerätenamen (CON, NUL, COM1 …) gehen unter Windows nicht als Dateiname
    let reserved = matches!(clean.to_ascii_lowercase().as_str(), "con" | "prn" | "aux" | "nul")
        || (clean.len() == 4 && ["com", "lpt"].iter().any(|p| clean.to_ascii_lowercase().starts_with(p)) && clean.ends_with(|c: char| c.is_ascii_digit()));
    let base = if clean.is_empty() { "Video".to_string() } else if reserved { format!("Video {clean}") } else { clean };
    if trimmed { format!("{base} (Zuschnitt)") } else { base }
}

/// Exportordner: unter Windows „Videos\Tell“ im Benutzerordner, sonst `exports/` im Datenordner
fn export_dir(home: &Path) -> PathBuf {
    if cfg!(windows) {
        if let Some(profile) = std::env::var_os("USERPROFILE") {
            return PathBuf::from(profile).join("Videos").join("Tell");
        }
    }
    home.join("exports")
}

fn free_path(dir: &Path, base: &str) -> PathBuf {
    (1..1000)
        .map(|n| dir.join(if n == 1 { format!("{base}.mp4") } else { format!("{base} {n}.mp4") }))
        .find(|p| !p.exists())
        .unwrap_or_else(|| dir.join(format!("{base} {}.mp4", epoch_sec() as u64)))
}

#[derive(Debug, Clone, PartialEq)]
enum ShareJob {
    Uploading,
    Failed(String, u16),
}

pub struct ClipsExtension {
    home: PathBuf,
    store: ClipStore,
    export_dir: PathBuf,
    runtime: Arc<dyn ClipRuntime>,
    recordings: Arc<Mutex<Recordings>>,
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

fn busy_recording() -> RpcError {
    RpcError(409, "Diese Aufnahme läuft noch oder wird gerade gesichert.".into())
}

fn share_error(e: ShareError) -> RpcError {
    RpcError(share_status(&e), e.to_string())
}

impl ClipsExtension {
    pub fn new(home: &Path, runtime: Arc<dyn ClipRuntime>) -> Self {
        // Liegengebliebene Aufnahmen (Absturz) werden beim Start zu Clips; ohne gültiges Video bleibt das Audio liegen.
        let _ = ClipStore::new(home).recover_partials();
        Self::without_recovery(home, runtime)
    }

    /// Für Plattformen mit mehreren Tell-Prozessen je Datenordner: Sie retten selbst, unter ihrer Aufnahme-Sperre.
    pub fn without_recovery(home: &Path, runtime: Arc<dyn ClipRuntime>) -> Self {
        let ext = Self {
            home: home.to_path_buf(),
            store: ClipStore::new(home),
            export_dir: export_dir(home),
            runtime,
            recordings: Arc::default(),
            shares: Arc::default(),
            lang: "de".into(),
        };
        *lock(&VIDEO) = Some(ext.control());
        ext
    }

    fn control(&self) -> VideoControl {
        VideoControl {
            home: self.home.clone(),
            store: self.store.clone(),
            runtime: self.runtime.clone(),
            recordings: self.recordings.clone(),
        }
    }

    fn trim_of(c: &Clip) -> Option<(f64, f64)> {
        crate::clip_studio::normalize_trim(c.trim_start, c.trim_end, c.duration_sec)
    }

    fn settings_json(&self) -> Value {
        let s = crate::appshot::Settings::load(&self.home).normalized();
        json!({
            "ok": true,
            "settings": s,
            "lockedApps": crate::appshot::DEFAULT_EXCLUDED,
        })
    }

    fn save_settings(&self, body: &Value) -> RpcResult {
        let mut s = crate::appshot::Settings::load(&self.home);
        if let Some(list) = body["excluded"].as_array() {
            s.excluded = list.iter().filter_map(|v| v.as_str().map(String::from)).collect();
        }
        if let Some(k) = body["videoKey"].as_str() {
            let k = k.trim();
            let ok = k.is_empty()
                || tell_core::platform::Chord::parse(k).is_ok_and(|c| self.runtime.video_key_ok(&c));
            if !ok {
                return Err(RpcError::bad("Diese Kombination geht nicht als Video-Taste. Bitte eine Taste mit Strg, Alt oder Umschalt wählen."));
            }
            s.video_key = k.into();
        }
        if let Some(m) = body["videoMode"].as_str() {
            if !matches!(m, "screen" | "window" | "region") {
                return Err(RpcError::bad("Ungültige Auswahl"));
            }
            s.video_mode = m.into();
        }
        if let Some(b) = body["deliverToAgent"].as_bool() {
            s.deliver_to_agent = b;
        }
        if let Some(t) = body["t3Thread"].as_str() {
            s.t3_thread = t.into();
        }
        s.normalized().save(&self.home).map_err(|e| RpcError::failed(e.to_string()))?;
        Ok(self.settings_json())
    }

    /// Foto fail-closed, wie der App-Shot ([`crate::appshot::guarded`]): Passwortfeld, gesperrte oder nicht lesbare App
    /// vorher oder nachher ⇒ kein Bild, nichts gespeichert, ein klarer Hinweis zurück
    fn guarded_capture(&self, mode: &str) -> Result<(String, Vec<u8>), RpcError> {
        let target = self.runtime.shot_target(mode).map_err(RpcError::failed)?;
        let settings = crate::appshot::Settings::load(&self.home);
        let before = self.runtime.shot_contexts(&target);
        let take = || Ok((self.runtime.capture(&target)?, self.runtime.shot_contexts(&target)));
        match crate::appshot::guarded(&settings, &before, take) {
            Ok((shot, _)) => Ok(shot),
            Err(crate::appshot::SessionError::Blocked(b)) => Err(RpcError(403, b.notice())),
            Err(crate::appshot::SessionError::Capture(e)) => Err(RpcError::failed(e)),
            Err(other) => Err(RpcError::failed(other.notice())),
        }
    }

    fn trim(&self, id: &str, body: &Value) -> RpcResult {
        let mut clip = self.get(id)?;
        if clip.kind != ClipKind::Video {
            return Err(RpcError::bad("Nur Videos lassen sich zuschneiden."));
        }
        let (start, end) = (body["start"].as_f64().unwrap_or(0.), body["end"].as_f64().unwrap_or(0.));
        (clip.trim_start, clip.trim_end) =
            crate::clip_studio::normalize_trim(start, end, clip.duration_sec).unwrap_or((0., 0.));
        self.store.save(&clip).map_err(|e| RpcError::failed(e.to_string()))?;
        Ok(json!({ "ok": true, "item": self.clip_json(&clip) }))
    }

    fn export(&self, id: &str, body: &Value) -> RpcResult {
        let clip = self.get(id)?;
        if clip.kind != ClipKind::Video {
            return Err(RpcError::bad("Nur Videos lassen sich exportieren."));
        }
        let src = self.store.video_path(id).ok().filter(|p| p.is_file()).ok_or_else(|| RpcError(404, "Video nicht gefunden.".into()))?;
        let trim = if body["whole"].as_bool() == Some(true) { None } else { Self::trim_of(&clip) };
        let dir = &self.export_dir;
        fs::create_dir_all(dir).map_err(|e| RpcError::failed(format!("Exportordner fehlt: {e}")))?;
        let dst = free_path(dir, &export_name(&clip.display_title(), trim.is_some()));
        if let Err(e) = self.runtime.export_video(&src, &dst, trim) {
            let _ = fs::remove_file(&dst);
            return Err(RpcError::failed(format!("Export hat nicht geklappt: {e}")));
        }
        Ok(json!({
            "ok": true,
            "name": dst.file_name().map(|n| n.to_string_lossy().into_owned()),
            "folder": dir.to_string_lossy(),
            "trimmed": trim.is_some(),
        }))
    }

    fn share_job(&self, id: &str) -> Option<ShareJob> {
        lock(&self.shares).get(id).cloned()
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
            let (s, e) = Self::trim_of(c).unwrap_or((0., c.duration_sec));
            v["trimStart"] = s.into();
            v["trimEnd"] = e.into();
            v["trimmed"] = Self::trim_of(c).is_some().into();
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
        let mode = body["mode"].as_str().unwrap_or("screen");
        if !matches!(mode, "screen" | "window" | "region") {
            return Err(RpcError::bad("Ungültiger Modus"));
        }
        let privacy = match body["privacy"].as_str() {
            None => default_privacy(&self.home),
            Some(p) => ClipPrivacy::parse(p).ok_or_else(|| RpcError::bad("Ungültiges Profil"))?,
        };
        let studio_style = match body["studioStyle"].as_str() {
            None => StudioStyle::Obsidian,
            Some(s) => StudioStyle::parse(s).ok_or_else(|| RpcError::bad("Ungültiger Stil"))?,
        };
        let request = VideoRecordRequest {
            mode: mode.into(),
            region: if mode == "region" { region_from(&body["region"]) } else { None },
            title: body["title"].as_str().map(str::trim).unwrap_or("").chars().take(300).collect(),
            privacy,
            studio_style,
            camera: body["camera"].as_bool().unwrap_or(false),
            mic: body["mic"].as_bool().unwrap_or(true),
        };
        let json = self.control().start(request)?;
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
            let mut shares = lock(&self.shares);
            if shares.get(id) == Some(&ShareJob::Uploading) {
                return Err(RpcError(409, "Das Video wird schon geteilt.".into()));
            }
            shares.insert(id.to_string(), ShareJob::Uploading);
        }
        // Upload im Hintergrund: der RPC-Server ist seriell und soll während eines 20-Minuten-Uploads antworten
        let (store, shares, id_owned, lang) = (self.store.clone(), self.shares.clone(), id.to_string(), self.lang.clone());
        let spawned = std::thread::Builder::new().name("tell-clip-share".into()).spawn(move || {
            let result = crate::clip_share::upload_clip(&store, &id_owned, Some(&config), transport.as_ref(), &lang);
            let mut shares = lock(&shares);
            match result {
                Ok(_) => {
                    shares.remove(&id_owned);
                }
                // Inzwischen nur noch lokal: der Abbruch ist gewollt, kein Fehler
                Err(_) if crate::clip_share::privacy_gate(&store, &id_owned).is_err() => {
                    shares.remove(&id_owned);
                }
                Err(e) => {
                    let code = share_status(&e);
                    shares.insert(id_owned, ShareJob::Failed(e.to_string(), code));
                }
            }
        });
        if let Err(e) = spawned {
            lock(&self.shares).remove(id);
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
                let jobs = lock(&self.shares).clone();
                let items: Vec<Value> = self
                    .store
                    .list()
                    .map_err(|e| RpcError::failed(e.to_string()))?
                    .iter()
                    .map(|c| self.clip_json_with(c, jobs.get(&c.id).cloned()))
                    .collect();
                // Liegengebliebene Aufnahmen (Absturz, Encoder-Fehler): Audio ist gesichert, die UI kann sie anbieten
                // Sperre beim Lesen halten: Sonst endete ein Abschluss zwischen Liste und Filter und stünde als unterbrochen da
                let recordings = lock(&self.recordings);
                let recoverable: Vec<Value> = self
                    .store
                    .list_partials()
                    .unwrap_or_default()
                    .into_iter()
                    .filter(|(c, _)| !recordings.busy(&c.id))
                    .map(|(c, sec)| json!({ "id": c.id, "title": c.display_title(), "timestamp": c.created, "audioSec": sec }))
                    .collect();
                Ok(json!({ "ok": true, "items": items, "recoverable": recoverable }))
            }
            ("GET", "/api/clips/settings") => Ok(self.settings_json()),
            ("POST", "/api/clips/settings") => self.save_settings(body),
            ("POST", "/api/clips/capture") => {
                let mode = body["mode"].as_str().unwrap_or("screen");
                if !matches!(mode, "screen" | "window" | "region") {
                    return Err(RpcError::bad("Ungültiger Modus"));
                }
                let note = body["note"]
                    .as_str()
                    .map(str::trim)
                    .unwrap_or("")
                    .to_string();
                let (title, png) = self.guarded_capture(mode)?;
                let clip = self
                    .store
                    .create_shot(title, note, epoch_sec(), &png)
                    .map_err(|e| RpcError::failed(e.to_string()))?;
                Ok(json!({ "ok": true, "item": self.clip_json(&clip) }))
            }
            ("POST", "/api/clips/record/start") => self.start_recording(body),
            ("GET", "/api/clips/record/status") => {
                let recordings = lock(&self.recordings);
                Ok(json!({
                    "ok": true,
                    "recording": recordings.active.as_deref().map(Self::recording_json),
                }))
            }
            ("POST", "/api/clips/record/stop") => {
                let (rec, _finalizing) =
                    take_active(&self.recordings).ok_or_else(|| RpcError(409, "Keine Aufnahme aktiv.".into()))?;
                let (clip, warning) = rec.stop().map_err(|e| {
                    RpcError::failed(format!("{e} Die Aufnahme bleibt gesichert und wird beim nächsten Start wiederhergestellt."))
                })?;
                Ok(json!({ "ok": true, "item": self.clip_json(&clip), "warning": warning }))
            }
            ("POST", "/api/clips/record/cancel") => {
                let (rec, _finalizing) =
                    take_active(&self.recordings).ok_or_else(|| RpcError(409, "Keine Aufnahme aktiv.".into()))?;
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
                    .ok_or_else(|| RpcError(404, "Diese Anfrage kennt Tell nicht.".into()))?;
                let (id, action) = tail.split_once('/').unwrap_or((tail, ""));
                if id.is_empty() || action.contains('/') {
                    return Err(RpcError(404, "Diese Anfrage kennt Tell nicht.".into()));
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
                    ("POST", "trim") => self.trim(id, body),
                    ("POST", "export") => self.export(id, body),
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
                        lock(&self.shares).remove(id);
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
                        // Ein alter Fehlschlag sagt bei einem lokalen Video nichts mehr.
                        if privacy.is_offline() {
                            let mut shares = lock(&self.shares);
                            if matches!(shares.get(id), Some(ShareJob::Failed(..))) {
                                shares.remove(id);
                            }
                        }
                        let mut warning = None;
                        if privacy.is_offline() && clip.share_id.is_some() {
                            match self.revoke_share(id) {
                                Ok(c) => clip = c,
                                Err(e) => warning = Some(format!("Link konnte noch nicht widerrufen werden: {}", e.1)),
                            }
                        }
                        Ok(json!({ "ok": true, "item": self.clip_json(&clip), "warning": warning }))
                    }
                    ("DELETE", "partial") => {
                        // Sperre bis nach dem Löschen halten: Sonst begänne dazwischen ein Abschluss
                        let recordings = lock(&self.recordings);
                        if recordings.busy(id) {
                            return Err(busy_recording());
                        }
                        let partial = self
                            .store
                            .partial(id)
                            .map_err(|e| RpcError::bad(e.to_string()))?
                            .ok_or_else(|| RpcError(409, "Diese Aufnahme ist schon gesichert oder verworfen.".into()))?;
                        self.store.discard_partial(&partial).map_err(|e| RpcError::failed(e.to_string()))?;
                        Ok(json!({ "ok": true }))
                    }
                    ("DELETE", "") => {
                        if lock(&self.recordings).busy(id) {
                            return Err(busy_recording());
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
                        lock(&self.shares).remove(id);
                        Ok(json!({ "ok": true }))
                    }
                    _ => Err(RpcError(404, "Diese Anfrage kennt Tell nicht.".into())),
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
            .map_err(|_| RpcError(404, "Bild nicht gefunden.".into()));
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
    use crate::clip_share::tests_support::tiny_mp4;
    use crate::clips::VideoFinish;

    struct Rec {
        store: ClipStore,
        partial: PartialVideo,
    }

    impl ActiveVideoClip for Rec {
        fn id(&self) -> &str {
            &self.partial.clip.id
        }
        fn status(&self) -> VideoRecordStatus {
            VideoRecordStatus::default()
        }
        fn stop(self: Box<Self>) -> Result<(Clip, Option<String>), String> {
            fs::write(self.partial.video_path(), tiny_mp4()).unwrap();
            let finish = VideoFinish { duration_sec: 10., width: 64, height: 48, transcript: String::new(), thumb_png: None };
            self.store.finalize_video(&self.partial, finish).map(|c| (c, None)).map_err(|e| e.to_string())
        }
        fn cancel(self: Box<Self>) {}
    }

    #[derive(Default)]
    struct Fake {
        region: Option<(i32, i32, i32, i32)>,
        requests: Mutex<Vec<VideoRecordRequest>>,
        exports: Mutex<Vec<Option<(f64, f64)>>>,
        /// Antworten von `shot_contexts` der Reihe nach (die letzte gilt danach weiter)
        probes: Mutex<Vec<Vec<crate::appshot::ShotContext>>>,
        captures: Mutex<u32>,
    }

    impl ClipRuntime for Fake {
        fn shot_contexts(&self, _target: &ShotTarget) -> Vec<crate::appshot::ShotContext> {
            let mut probes = self.probes.lock().unwrap();
            if probes.len() > 1 { probes.remove(0) } else { probes.first().cloned().unwrap_or_default() }
        }
        fn capture(&self, _target: &ShotTarget) -> Result<(String, Vec<u8>), String> {
            *self.captures.lock().unwrap() += 1;
            Ok(("Fenster".into(), crate::clips::encode_png(1, 1, &[9, 9, 9, 255]).unwrap()))
        }
        fn copy_clip(&self, _markdown: &str, _png_path: &Path) -> Result<(), String> {
            Ok(())
        }
        fn start_video(&self, store: &ClipStore, partial: PartialVideo, request: &VideoRecordRequest) -> Result<Box<dyn ActiveVideoClip>, String> {
            self.requests.lock().unwrap().push(request.clone());
            Ok(Box::new(Rec { store: store.clone(), partial }))
        }
        fn pick_region(&self) -> Option<(i32, i32, i32, i32)> {
            self.region
        }
        fn export_video(&self, src: &Path, dst: &Path, trim: Option<(f64, f64)>) -> Result<(), String> {
            self.exports.lock().unwrap().push(trim);
            fs::copy(src, dst).map(|_| ()).map_err(|e| e.to_string())
        }
    }

    fn app(exe: &str) -> crate::appshot::ShotContext {
        crate::appshot::ShotContext { exe: Some(exe.into()), window_title: "Fenster".into(), password_field: false }
    }

    fn files_in(dir: &Path) -> usize {
        fs::read_dir(dir).map(|d| d.flatten().filter(|e| e.path().is_file()).count()).unwrap_or(0)
    }

    /// `POST /api/clips/capture` geht durch dasselbe Datenschutz-Tor wie der App-Shot, vorher und nachher
    #[test]
    fn capture_endpoint_is_gated_before_and_after_and_writes_nothing_when_blocked() {
        let tmp = tempfile::tempdir().unwrap();
        let fake = Arc::new(Fake::default());
        let ext = ClipsExtension::new(tmp.path(), fake.clone());
        let shoot = |probes: Vec<Vec<crate::appshot::ShotContext>>| {
            *fake.probes.lock().unwrap() = probes;
            ext.handle("POST", "/api/clips/capture", &json!({"mode": "screen"}))
        };
        let pw = crate::appshot::ShotContext { password_field: true, ..app("chrome.exe") };
        let unknown = crate::appshot::ShotContext { exe: None, ..app("") };
        let cases: Vec<(&str, Vec<Vec<crate::appshot::ShotContext>>, u32)> = vec![
            ("Passwortfeld vorher", vec![vec![pw.clone()]], 0),
            ("gesperrte App vorher", vec![vec![app(r"C:\KeePassXC\KeePassXC.exe")]], 0),
            ("App nicht lesbar (Anmeldedialog)", vec![vec![unknown.clone()]], 0),
            ("kein Fenster bekannt", vec![vec![]], 0),
            ("Passwortfeld erst danach", vec![vec![app("code.exe")], vec![app("code.exe"), pw.clone()]], 1),
            ("gesperrte App erst danach vorne", vec![vec![app("code.exe")], vec![app("code.exe"), app("1Password.exe")]], 1),
        ];
        let mut shots = 0;
        for (what, probes, took) in cases {
            let err = shoot(probes).expect_err(what);
            assert_eq!(err.0, 403, "{what}: {}", err.1);
            assert!(err.1.contains("nichts gespeichert") || err.1.contains("Nichts gespeichert"), "{what}: {}", err.1);
            shots += took;
            assert_eq!(*fake.captures.lock().unwrap(), shots, "{what}: Foto lief trotz Sperre vorher");
            assert!(ext.store.list().unwrap_or_default().is_empty(), "{what}: Clip gespeichert");
        }
        assert_eq!(files_in(&tmp.path().join("data/clips")), 0, "gesperrt: kein Byte auf der Platte");
        let ok = shoot(vec![vec![app("code.exe")]]).unwrap();
        assert_eq!(ok["ok"], true);
        assert_eq!(ext.store.list().unwrap().len(), 1);
    }

    fn video(ext: &ClipsExtension) -> String {
        ext.handle("POST", "/api/clips/record/start", &json!({})).unwrap();
        let stopped = ext.handle("POST", "/api/clips/record/stop", &Value::Null).unwrap();
        stopped["item"]["id"].as_str().unwrap().to_string()
    }

    #[test]
    fn region_is_picked_first_and_cancel_records_nothing() {
        let tmp = tempfile::tempdir().unwrap();
        let fake = Arc::new(Fake { region: None, ..Default::default() });
        let ext = ClipsExtension::new(tmp.path(), fake.clone());
        let err = ext.handle("POST", "/api/clips/record/start", &json!({"mode": "region"})).unwrap_err();
        assert_eq!(err.0, 409);
        assert!(fake.requests.lock().unwrap().is_empty() && ext.store.list_partials().unwrap().is_empty());
        // Bereich aus der Oberfläche
        ext.handle("POST", "/api/clips/record/start", &json!({"mode": "region", "region": {"x": -1200, "y": 40, "w": 800, "h": 600}})).unwrap();
        assert_eq!(fake.requests.lock().unwrap()[0].region, Some((-1200, 40, 800, 600)));
        ext.handle("POST", "/api/clips/record/cancel", &Value::Null).unwrap();
        // Bereich aufziehen lassen
        let tmp2 = tempfile::tempdir().unwrap();
        let fake = Arc::new(Fake { region: Some((10, 20, 300, 200)), ..Default::default() });
        let ext = ClipsExtension::new(tmp2.path(), fake.clone());
        ext.handle("POST", "/api/clips/record/start", &json!({"mode": "region"})).unwrap();
        assert_eq!(fake.requests.lock().unwrap()[0].region, Some((10, 20, 300, 200)));
    }

    #[test]
    fn trim_is_stored_and_export_uses_it_unless_whole() {
        let tmp = tempfile::tempdir().unwrap();
        let fake = Arc::new(Fake::default());
        let mut ext = ClipsExtension::new(tmp.path(), fake.clone());
        // Sonst landet das Testvideo unter Windows im echten Ordner „Videos\Tell“
        ext.export_dir = tmp.path().join("exports");
        let id = video(&ext);
        let item = ext.handle("POST", &format!("/api/clips/{id}/trim"), &json!({"start": 2.0, "end": 7.5})).unwrap();
        assert_eq!((item["item"]["trimStart"].as_f64(), item["item"]["trimEnd"].as_f64()), (Some(2.0), Some(7.5)));
        assert_eq!(item["item"]["trimmed"], true);
        let out = ext.handle("POST", &format!("/api/clips/{id}/export"), &json!({})).unwrap();
        assert_eq!(out["trimmed"], true);
        let name = out["name"].as_str().unwrap();
        assert!(name.ends_with("(Zuschnitt).mp4") && !name.contains('/'), "{name}");
        assert!(tmp.path().join("exports").join(name).is_file());
        ext.handle("POST", &format!("/api/clips/{id}/export"), &json!({"whole": true})).unwrap();
        assert_eq!(*fake.exports.lock().unwrap(), vec![Some((2.0, 7.5)), None]);
        // ganzes Video: kein Zuschnitt mehr
        let item = ext.handle("POST", &format!("/api/clips/{id}/trim"), &json!({"start": 0, "end": 10})).unwrap();
        assert_eq!(item["item"]["trimmed"], false);
        // App-Shots lassen sich nicht zuschneiden
        let png = crate::clips::encode_png(1, 1, &[1, 2, 3, 255]).unwrap();
        let shot = ext.store.create_shot("Bild".into(), String::new(), 1., &png).unwrap();
        assert_eq!(ext.handle("POST", &format!("/api/clips/{}/trim", shot.id), &json!({"start": 1})).unwrap_err().0, 400);
        assert_eq!(export_name("a/b\\c:..", false), "a b c");
        assert_eq!(export_name("", true), "Video (Zuschnitt)");
        assert_eq!(export_name("nul", false), "Video nul");
        assert_eq!(export_name("COM3", false), "Video COM3");
    }

    #[test]
    fn settings_roundtrip_and_reject_bad_video_key() {
        let tmp = tempfile::tempdir().unwrap();
        let ext = ClipsExtension::new(tmp.path(), Arc::new(Fake::default()));
        let s = ext.handle("GET", "/api/clips/settings", &Value::Null).unwrap();
        assert_eq!(s["settings"]["videoMode"], "screen");
        assert!(s["lockedApps"].as_array().unwrap().iter().any(|a| a == "keepassxc.exe"));
        let s = ext
            .handle("POST", "/api/clips/settings", &json!({"excluded": ["Signal", "signal.exe", ""], "videoMode": "region", "deliverToAgent": false, "videoKey": "ctrl+shift+f9"}))
            .unwrap();
        assert_eq!(s["settings"]["excluded"], json!(["signal.exe"]));
        assert_eq!((s["settings"]["videoMode"].as_str(), s["settings"]["deliverToAgent"].as_bool()), (Some("region"), Some(false)));
        assert_eq!(crate::appshot::Settings::load(tmp.path()).video_key, "ctrl+shift+f9");
        assert_eq!(ext.handle("POST", "/api/clips/settings", &json!({"videoKey": "ctrl"})).unwrap_err().0, 400);
        assert_eq!(ext.handle("POST", "/api/clips/settings", &json!({"videoMode": "kamera"})).unwrap_err().0, 400);
    }

    #[test]
    fn new_videos_take_the_default_privacy_from_the_settings() {
        let tmp = tempfile::tempdir().unwrap();
        let fake = Arc::new(Fake::default());
        let ext = ClipsExtension::new(tmp.path(), fake.clone());
        let last = || fake.requests.lock().unwrap().last().unwrap().privacy;
        let shell = crate::theme::shell_path(tmp.path());
        fs::create_dir_all(shell.parent().unwrap()).unwrap();
        for (raw, want) in [(None, ClipPrivacy::Standard), (Some("local"), ClipPrivacy::Local), (Some("standard"), ClipPrivacy::Standard)] {
            if let Some(v) = raw {
                fs::write(&shell, json!({"videoPrivacy": v}).to_string()).unwrap();
            }
            // Knopf ohne eigene Angabe
            ext.handle("POST", "/api/clips/record/start", &json!({})).unwrap();
            assert_eq!(last(), want, "Knopf {raw:?}");
            ext.handle("POST", "/api/clips/record/cancel", &Value::Null).unwrap();
            // Video-Taste und tell://video
            assert_eq!(ext.control().toggle(), Ok(VideoToggle::Started));
            assert_eq!(last(), want, "Taste {raw:?}");
            ext.handle("POST", "/api/clips/record/cancel", &Value::Null).unwrap();
        }
        // Was im Dialog gewählt ist, geht vor
        ext.handle("POST", "/api/clips/record/start", &json!({"privacy": "confidential"})).unwrap();
        assert_eq!(last(), ClipPrivacy::Confidential);
    }

    #[test]
    fn video_key_toggles_the_same_recording_as_the_button() {
        let tmp = tempfile::tempdir().unwrap();
        let fake = Arc::new(Fake::default());
        let ext = ClipsExtension::new(tmp.path(), fake.clone());
        let control = ext.control();
        assert_eq!(control.toggle(), Ok(VideoToggle::Started));
        // Knopf in der Oberfläche sieht dieselbe Aufnahme
        assert_eq!(ext.handle("POST", "/api/clips/record/start", &json!({})).unwrap_err().0, 409);
        assert!(ext.handle("GET", "/api/clips/record/status", &Value::Null).unwrap()["recording"].is_object());
        assert!(matches!(control.toggle(), Ok(VideoToggle::Stopped { .. })));
        assert_eq!(ext.store.list().unwrap().len(), 1);
        assert_eq!(fake.requests.lock().unwrap()[0].mode, "screen");
    }
}
