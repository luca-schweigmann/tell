//! Share-Link über den eigenen `clip-worker` (BYO Cloudflare R2) plus MP4-Prüfung. Plattformneutral; der echte
//! HTTPS-Weg (WinHTTP) steckt in `win::video_clip`, Tests nutzen einen Mitschreiber ohne Netz.
//!
//! Protokoll genau wie `clip-worker/src/worker.ts` und `ClipUploader.swift`:
//! - `PUT /upload/<id>`              Video, `Content-Type: video/mp4`, `X-Tell-Title` (prozentkodiert, ≤ 300),
//!   `X-Tell-Lang`, `X-Tell-Seconds`, `X-Tell-Recorded` (ISO 8601), `X-Tell-Width`, `X-Tell-Height`, `X-Tell-Privacy`
//! - `PUT /upload/<id>?teil=poster`  Vorschaubild (`image/png`)
//! - `PUT /upload/<id>?teil=meta`    `meta.json` (≤ 512 KiB)
//! - `DELETE /upload/<id>`           Widerruf
//! - immer `Authorization: Bearer <token>`, nur HTTPS, keine Weiterleitungen.
//!
//! Datenschutz schließt hart: `privacy != standard` oder eine `.local-seal`-Marke im Clip-Ordner beendet den Upload,
//! bevor ein Request gebaut wird, und wird vor jedem einzelnen Request frisch von der Platte geprüft.
use crate::clips::{Clip, ClipKind, ClipPrivacy, ClipStore};
use base64::Engine;
use serde_json::{json, Value};
use std::{
    fs,
    io::{self, Read, Seek, SeekFrom},
    path::{Path, PathBuf},
};
use tell_core::fsutil::{ensure_private_dir, write_atomic};
use thiserror::Error;

/// Grenze des Workers für `meta.json`
pub const MAX_META_BYTES: usize = 512 * 1024;

#[derive(Debug, Error, PartialEq)]
pub enum ShareError {
    #[error("{0} Es wird nichts hochgeladen.")]
    PrivacyBlocked(String),
    #[error("Kein Video-Server eingerichtet. Adresse und Zugangsschlüssel eintragen, dann erneut teilen.")]
    NotConfigured,
    #[error("Der Video-Server braucht eine https-Adresse.")]
    InsecureWorker,
    #[error("Video ist kein gültiges MP4: {0}")]
    InvalidMp4(String),
    #[error("Datei fehlt: {0}")]
    MissingFile(String),
    #[error("Nur Videos lassen sich als Link teilen.")]
    NotVideo,
    #[error("Der Zugangsschlüssel passt nicht zum Video-Server. Bitte prüfen und erneut versuchen.")]
    Unauthorized,
    #[error("Dieser Link wurde widerrufen. Bitte erneut teilen.")]
    Revoked,
    #[error("Der Video-Server nimmt so große Dateien nicht an.")]
    TooLarge,
    #[error("Der Video-Server meldet einen Fehler ({0}). Gleich noch einmal versuchen.")]
    Http(u16, String),
    #[error("Keine Verbindung zum Video-Server. Erneut versuchen, sobald du online bist.")]
    Transport(String),
    #[error("Video konnte nicht gespeichert werden: {0}")]
    Store(String),
}

impl From<io::Error> for ShareError {
    fn from(e: io::Error) -> Self {
        ShareError::Store(e.to_string())
    }
}

// ============================================================================
// Worker-Konfiguration
// ============================================================================

#[derive(Debug, Clone, PartialEq, serde::Serialize, serde::Deserialize)]
pub struct WorkerConfig {
    pub base_url: String,
    pub token: String,
}

impl WorkerConfig {
    pub fn new(base_url: &str, token: &str) -> Result<Self, ShareError> {
        let url = url::Url::parse(base_url.trim()).map_err(|_| ShareError::InsecureWorker)?;
        if url.scheme() != "https" || url.host_str().is_none_or(str::is_empty) {
            return Err(ShareError::InsecureWorker);
        }
        let token = token.trim();
        if token.is_empty() || token.chars().any(|c| c.is_control() || c == ' ') {
            return Err(ShareError::NotConfigured);
        }
        let mut origin = url.origin().ascii_serialization();
        while origin.ends_with('/') {
            origin.pop();
        }
        Ok(Self { base_url: origin, token: token.to_string() })
    }
    fn path(home: &Path) -> PathBuf {
        home.join("data/clip-worker.json")
    }
    pub fn load(home: &Path) -> Option<Self> {
        let raw: WorkerConfig = serde_json::from_slice(&fs::read(Self::path(home)).ok()?).ok()?;
        Self::new(&raw.base_url, &raw.token).ok()
    }
    pub fn save(&self, home: &Path) -> io::Result<()> {
        let path = Self::path(home);
        if let Some(dir) = path.parent() {
            ensure_private_dir(dir)?;
        }
        write_atomic(&path, &serde_json::to_vec_pretty(self)?)
    }
    pub fn clear(home: &Path) -> io::Result<()> {
        match fs::remove_file(Self::path(home)) {
            Err(e) if e.kind() != io::ErrorKind::NotFound => Err(e),
            _ => Ok(()),
        }
    }
    /// Host ohne Token, für die Oberfläche
    pub fn display_host(&self) -> String {
        url::Url::parse(&self.base_url)
            .ok()
            .and_then(|u| u.host_str().map(|h| match u.port() {
                Some(p) => format!("{h}:{p}"),
                None => h.to_string(),
            }))
            .unwrap_or_default()
    }
    fn host(&self) -> String {
        url::Url::parse(&self.base_url)
            .ok()
            .and_then(|u| u.host_str().map(str::to_ascii_lowercase))
            .unwrap_or_default()
    }
}

// ============================================================================
// Transport
// ============================================================================

#[derive(Debug, Clone, PartialEq)]
pub enum HttpBody {
    None,
    Bytes(Vec<u8>),
    /// Datei wird gestreamt, nie ganz in den Speicher geladen
    File(PathBuf),
}

#[derive(Debug, Clone, PartialEq)]
pub struct HttpRequest {
    pub method: String,
    pub url: String,
    pub headers: Vec<(String, String)>,
    pub body: HttpBody,
}

impl HttpRequest {
    pub fn header(&self, name: &str) -> Option<&str> {
        self.headers
            .iter()
            .find(|(k, _)| k.eq_ignore_ascii_case(name))
            .map(|(_, v)| v.as_str())
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct HttpResponse {
    pub status: u16,
    pub body: Vec<u8>,
}

/// Austauschbarer HTTPS-Weg. Produktiv WinHTTP (keine Cookies, keine Weiterleitungen), in Tests ein Mitschreiber.
pub trait HttpTransport: Send + Sync {
    fn send(&self, request: &HttpRequest) -> Result<HttpResponse, String>;
}

// ============================================================================
// IDs und Kodierung
// ============================================================================

/// 6–64 Zeichen aus `[a-zA-Z0-9_-]`, wie `ID_PATTERN` im Worker; `revoked` ist reserviert.
pub fn valid_share_id(id: &str) -> bool {
    (6..=64).contains(&id.len())
        && id != "revoked"
        && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
}

/// 128 bit Zufall, base64url ohne Auffüllung (22 Zeichen). Bewusst nicht die lokale Clip-ID.
pub fn make_share_id() -> String {
    let mut bytes = [0u8; 16];
    if getrandom::fill(&mut bytes).is_err() {
        // Notweg: zwei UUIDs mischen (nie leer, nie vorhersagbar genug für einen Angreifer ohne Zugriff auf den Rechner)
        let u = tell_core::fsutil::uuid_v4().replace('-', "");
        for (i, b) in bytes.iter_mut().enumerate() {
            *b = u8::from_str_radix(&u[i * 2..i * 2 + 2], 16).unwrap_or(0);
        }
    }
    base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(bytes)
}

/// Nur RFC-3986-unreservierte Zeichen bleiben stehen: passt zu `decodeURIComponent` im Worker.
pub fn percent_encode(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for b in s.bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'.' | b'_' | b'~') {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}

fn iso8601(epoch_sec: f64) -> String {
    let secs = if epoch_sec.is_finite() { epoch_sec.floor() as i64 } else { 0 };
    chrono::DateTime::from_timestamp(secs, 0)
        .unwrap_or_default()
        .to_rfc3339_opts(chrono::SecondsFormat::Secs, true)
}

// ============================================================================
// Requests
// ============================================================================

fn base_request(method: &str, config: &WorkerConfig, share_id: &str, teil: Option<&str>) -> HttpRequest {
    let mut url = format!("{}/upload/{share_id}", config.base_url);
    if let Some(teil) = teil {
        url.push_str("?teil=");
        url.push_str(teil);
    }
    HttpRequest {
        method: method.into(),
        url,
        headers: vec![("Authorization".into(), format!("Bearer {}", config.token))],
        body: HttpBody::None,
    }
}

/// `PUT /upload/<id>` mit allen X-Tell-Headern
pub fn video_request(config: &WorkerConfig, share_id: &str, clip: &Clip, video: &Path, lang: &str) -> HttpRequest {
    let mut r = base_request("PUT", config, share_id, None);
    let title: String = clip.display_title().chars().take(300).collect();
    let seconds = if clip.duration_sec.is_finite() { clip.duration_sec.max(0.).round() as u64 } else { 0 };
    r.headers.extend([
        ("Content-Type".into(), "video/mp4".into()),
        ("X-Tell-Title".into(), percent_encode(&title)),
        ("X-Tell-Lang".into(), lang.into()),
        ("X-Tell-Seconds".into(), seconds.to_string()),
        ("X-Tell-Recorded".into(), iso8601(clip.created)),
        ("X-Tell-Width".into(), clip.width.to_string()),
        ("X-Tell-Height".into(), clip.height.to_string()),
        ("X-Tell-Privacy".into(), clip.privacy.as_str().into()),
    ]);
    r.body = HttpBody::File(video.to_path_buf());
    r
}

/// `PUT /upload/<id>?teil=poster`
pub fn poster_request(config: &WorkerConfig, share_id: &str, clip: &Clip, png: Vec<u8>) -> HttpRequest {
    let mut r = base_request("PUT", config, share_id, Some("poster"));
    r.headers.extend([
        ("Content-Type".into(), "image/png".into()),
        ("X-Tell-Privacy".into(), clip.privacy.as_str().into()),
    ]);
    r.body = HttpBody::Bytes(png);
    r
}

/// `PUT /upload/<id>?teil=meta`
pub fn meta_request(config: &WorkerConfig, share_id: &str, clip: &Clip, meta: Vec<u8>) -> HttpRequest {
    let mut r = base_request("PUT", config, share_id, Some("meta"));
    r.headers.extend([
        ("Content-Type".into(), "application/json".into()),
        ("X-Tell-Privacy".into(), clip.privacy.as_str().into()),
    ]);
    r.body = HttpBody::Bytes(meta);
    r
}

/// `DELETE /upload/<id>`. Braucht keine Freigabe: schickt nichts vom Clip, nimmt nur einen Link aus dem Netz.
pub fn revoke_request(config: &WorkerConfig, share_id: &str) -> HttpRequest {
    base_request("DELETE", config, share_id, None)
}

/// `meta.json` wie der Viewer sie liest. Das Transkript wird in Zeilen ≤ 2000 Zeichen geteilt, Zeiten anteilig über die
/// Dauer verteilt. Wird es zu groß, fallen Zeilen am Ende weg (`truncated: true`), der Clip selbst bleibt vollständig.
pub fn worker_meta(clip: &Clip, lang: &str) -> Vec<u8> {
    let text = clip.transcript.trim();
    let mut lines: Vec<String> = vec![];
    let mut current = String::new();
    for word in text.split_whitespace() {
        if !current.is_empty() && current.chars().count() + 1 + word.chars().count() > 2000 {
            lines.push(std::mem::take(&mut current));
        }
        if !current.is_empty() {
            current.push(' ');
        }
        current.extend(word.chars().take(2000));
        if current.ends_with(['.', '!', '?']) && current.chars().count() > 160 {
            lines.push(std::mem::take(&mut current));
        }
    }
    if !current.is_empty() {
        lines.push(current);
    }
    let total: usize = lines.iter().map(|l| l.chars().count()).sum::<usize>().max(1);
    let duration = if clip.duration_sec.is_finite() { clip.duration_sec.max(0.) } else { 0. };
    let mut seen = 0usize;
    let entries: Vec<Value> = lines
        .iter()
        .map(|l| {
            let t = ((duration * seen as f64 / total as f64) * 10.).round() / 10.;
            seen += l.chars().count();
            json!({ "t": t, "text": l })
        })
        .collect();
    let title: String = clip.display_title().chars().take(300).collect();
    let make = |n: usize, truncated: bool| {
        let mut v = json!({
            "title": title,
            "lang": lang,
            "privacy": clip.privacy.as_str(),
            "chapters": [],
            "transcript": entries[..n],
        });
        if truncated {
            v["truncated"] = true.into();
        }
        serde_json::to_vec(&v).unwrap_or_default()
    };
    let full = make(entries.len(), false);
    if full.len() <= MAX_META_BYTES {
        return full;
    }
    let (mut lo, mut hi) = (0, entries.len());
    while lo < hi {
        let mid = (lo + hi).div_ceil(2);
        if make(mid, true).len() <= MAX_META_BYTES {
            lo = mid;
        } else {
            hi = mid - 1;
        }
    }
    make(lo, true)
}

// ============================================================================
// Ablauf
// ============================================================================

/// Harte Sperre: `privacy != standard` (aus `clip.json` oder `.local-seal`) beendet alles, bevor Netz entsteht.
pub fn privacy_gate(store: &ClipStore, id: &str) -> Result<Clip, ShareError> {
    let clip = store.get(id).map_err(|e| ShareError::Store(e.to_string()))?;
    if clip.privacy != ClipPrivacy::Standard {
        return Err(ShareError::PrivacyBlocked(match clip.privacy {
            ClipPrivacy::Confidential => "Vertraulich bleibt auf diesem Rechner.".into(),
            _ => "Lokal bleibt auf diesem Rechner.".into(),
        }));
    }
    if store.is_sealed(id) {
        return Err(ShareError::PrivacyBlocked("Video ist lokal versiegelt.".into()));
    }
    Ok(clip)
}

fn check(response: HttpResponse) -> Result<HttpResponse, ShareError> {
    let detail = || {
        serde_json::from_slice::<Value>(&response.body)
            .ok()
            .and_then(|v| v["error"].as_str().map(str::to_string))
            .unwrap_or_default()
    };
    match response.status {
        200..=299 => Ok(response),
        401 => Err(ShareError::Unauthorized),
        403 if detail() == "privacy_local_only" => {
            Err(ShareError::PrivacyBlocked("Der Video-Server lehnt dieses Video ab (Schutzprofil).".into()))
        }
        410 => Err(ShareError::Revoked),
        413 => Err(ShareError::TooLarge),
        s => Err(ShareError::Http(s, detail())),
    }
}

fn send(transport: &dyn HttpTransport, request: &HttpRequest) -> Result<HttpResponse, ShareError> {
    check(transport.send(request).map_err(ShareError::Transport)?)
}

/// `{"ok":true,"url":"https://…/c/<id>"}`: nur https auf dem eigenen Worker-Host wird übernommen
fn clip_url(body: &[u8], config: &WorkerConfig, share_id: &str) -> String {
    serde_json::from_slice::<Value>(body)
        .ok()
        .and_then(|v| v["url"].as_str().map(str::to_string))
        .and_then(|s| url::Url::parse(&s).ok())
        .filter(|u| u.scheme() == "https" && u.host_str().map(str::to_ascii_lowercase) == Some(config.host()))
        .map(|u| u.to_string())
        .unwrap_or_else(|| format!("{}/c/{share_id}", config.base_url))
}

/// Video, Poster und `meta.json` hochladen. Die ID steht auf der Platte, bevor ein Byte rausgeht (sonst wäre ein halber
/// Upload nicht widerrufbar). Scheitert ein Schritt, wird der Upload beim Worker zurückgebaut.
pub fn upload_clip(
    store: &ClipStore,
    id: &str,
    config: Option<&WorkerConfig>,
    transport: &dyn HttpTransport,
    lang: &str,
) -> Result<Clip, ShareError> {
    // 1. Profil zuerst: vor Konfiguration, Dateien und jedem Request
    let clip = privacy_gate(store, id)?;
    let config = config.ok_or(ShareError::NotConfigured)?;
    if !config.base_url.starts_with("https://") {
        return Err(ShareError::InsecureWorker);
    }
    if clip.kind != ClipKind::Video {
        return Err(ShareError::NotVideo);
    }
    // 2. Lokal alles prüfen, was ohne Netz scheitern kann
    let video = store.video_path(id)?;
    if !video.is_file() {
        return Err(ShareError::MissingFile("video.mp4".into()));
    }
    validate_mp4_file(&video).map_err(|e| ShareError::InvalidMp4(e.to_string()))?;
    let poster = fs::read(store.thumb_path(id)?).ok().filter(|b| b.starts_with(b"\x89PNG\r\n\x1a\n"));
    let meta = worker_meta(&clip, lang);
    let share_id = clip.share_id.clone().filter(|s| valid_share_id(s)).unwrap_or_else(make_share_id);
    store.set_share(id, Some(share_id.clone()), None)?;

    // 3. Netz: vor jedem Request Profil und Sperrmarke frisch von der Platte
    let result = (|| -> Result<String, ShareError> {
        let fresh = privacy_gate(store, id)?;
        let res = send(transport, &video_request(config, &share_id, &fresh, &video, lang))?;
        let url = clip_url(&res.body, config, &share_id);
        if let Some(png) = poster {
            let fresh = privacy_gate(store, id)?;
            send(transport, &poster_request(config, &share_id, &fresh, png))?;
        }
        let fresh = privacy_gate(store, id)?;
        send(transport, &meta_request(config, &share_id, &fresh, meta))?;
        privacy_gate(store, id)?;
        Ok(url)
    })();
    match result {
        Ok(url) => match store.set_share(id, Some(share_id.clone()), Some(url)) {
            Ok(c) => Ok(c),
            Err(e) => {
                // online, aber nicht gespeichert: sofort wieder herunter
                roll_back(store, id, config, transport, &share_id);
                Err(ShareError::Store(e.to_string()))
            }
        },
        Err(e) => {
            roll_back(store, id, config, transport, &share_id);
            Err(e)
        }
    }
}

fn roll_back(store: &ClipStore, id: &str, config: &WorkerConfig, transport: &dyn HttpTransport, share_id: &str) {
    if send(transport, &revoke_request(config, share_id)).is_ok() {
        // Die ID ist beim Worker verbrannt (`revoked/<id>`): nächster Versuch bekommt eine neue
        let _ = clear_share(store, id);
    }
}

fn clear_share(store: &ClipStore, id: &str) -> Result<Clip, ShareError> {
    let mut clip = store.get(id)?;
    clip.share_id = None;
    clip.share_url = None;
    store.save(&clip)?;
    Ok(clip)
}

/// Link widerrufen: `DELETE /upload/<id>`. Fehler lassen die ID stehen (erneut versuchen).
pub fn delete_share(
    store: &ClipStore,
    id: &str,
    config: Option<&WorkerConfig>,
    transport: &dyn HttpTransport,
) -> Result<Clip, ShareError> {
    let clip = store.get(id)?;
    let Some(share_id) = clip.share_id.clone().filter(|s| valid_share_id(s)) else {
        return clear_share(store, id);
    };
    let config = config.ok_or(ShareError::NotConfigured)?;
    send(transport, &revoke_request(config, &share_id))?;
    clear_share(store, id)
}

// ============================================================================
// MP4 (ISO-BMFF)
// ============================================================================

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Mp4Info {
    pub major_brand: String,
    pub moov_bytes: u64,
    pub mdat_payload: u64,
    pub tracks: u32,
}

#[derive(Debug, Error, PartialEq, Eq)]
pub enum Mp4Error {
    #[error("Datei zu kurz")]
    TooShort,
    #[error("erste Box ist nicht ftyp")]
    NoFtyp,
    #[error("Box '{0}' ist abgeschnitten")]
    Truncated(String),
    #[error("moov fehlt")]
    NoMoov,
    #[error("moov ohne mvhd oder Spur")]
    EmptyMoov,
    #[error("mdat fehlt oder ist leer")]
    NoMdat,
    #[error("Lesefehler: {0}")]
    Io(String),
}

fn fourcc(b: &[u8]) -> String {
    b.iter().map(|&c| if c.is_ascii_graphic() { c as char } else { '?' }).collect()
}

/// Liest Box-Köpfe ab `start` bis `end`; ruft `f(typ, payload_start, payload_len)` je Box.
fn walk_boxes<R: Read + Seek>(
    r: &mut R,
    start: u64,
    end: u64,
    mut f: impl FnMut(&mut R, [u8; 4], u64, u64) -> Result<(), Mp4Error>,
) -> Result<usize, Mp4Error> {
    let io = |e: io::Error| Mp4Error::Io(e.to_string());
    let mut off = start;
    let mut count = 0;
    while off < end {
        if end - off < 8 {
            return Err(Mp4Error::Truncated("?".into()));
        }
        r.seek(SeekFrom::Start(off)).map_err(io)?;
        let mut head = [0u8; 8];
        r.read_exact(&mut head).map_err(io)?;
        let size32 = u32::from_be_bytes(head[0..4].try_into().unwrap()) as u64;
        let typ: [u8; 4] = head[4..8].try_into().unwrap();
        let (size, header) = match size32 {
            0 => (end - off, 8),
            1 => {
                let mut big = [0u8; 8];
                r.read_exact(&mut big).map_err(io)?;
                (u64::from_be_bytes(big), 16)
            }
            s => (s, 8),
        };
        if size < header || size > end - off {
            return Err(Mp4Error::Truncated(fourcc(&typ)));
        }
        f(r, typ, off + header, size - header)?;
        count += 1;
        off += size;
    }
    Ok(count)
}

fn validate_mp4<R: Read + Seek>(r: &mut R, len: u64) -> Result<Mp4Info, Mp4Error> {
    if len < 16 {
        return Err(Mp4Error::TooShort);
    }
    let mut info = Mp4Info { major_brand: String::new(), moov_bytes: 0, mdat_payload: 0, tracks: 0 };
    let mut first = true;
    let (mut moov, mut mvhd) = (false, false);
    walk_boxes(r, 0, len, |r, typ, start, size| {
        if first {
            first = false;
            if &typ != b"ftyp" || size < 8 {
                return Err(Mp4Error::NoFtyp);
            }
            let mut brand = [0u8; 4];
            r.seek(SeekFrom::Start(start)).map_err(|e| Mp4Error::Io(e.to_string()))?;
            r.read_exact(&mut brand).map_err(|e| Mp4Error::Io(e.to_string()))?;
            info.major_brand = fourcc(&brand);
            return Ok(());
        }
        match &typ {
            b"moov" => {
                moov = true;
                info.moov_bytes = size;
                walk_boxes(r, start, start + size, |_, child, _, _| {
                    match &child {
                        b"mvhd" => mvhd = true,
                        b"trak" => info.tracks += 1,
                        _ => {}
                    }
                    Ok(())
                })?;
            }
            b"mdat" => info.mdat_payload += size,
            _ => {}
        }
        Ok(())
    })?;
    if first {
        return Err(Mp4Error::NoFtyp);
    }
    if !moov {
        return Err(Mp4Error::NoMoov);
    }
    if !mvhd || info.tracks == 0 {
        return Err(Mp4Error::EmptyMoov);
    }
    if info.mdat_payload == 0 {
        return Err(Mp4Error::NoMdat);
    }
    Ok(info)
}

/// Prüft ein MP4 im Speicher: `ftyp` zuerst, `moov` mit `mvhd` und mindestens einer Spur, `mdat` mit Nutzdaten.
pub fn validate_mp4_bytes(bytes: &[u8]) -> Result<Mp4Info, Mp4Error> {
    validate_mp4(&mut io::Cursor::new(bytes), bytes.len() as u64)
}

/// Wie `validate_mp4_bytes`, liest aber nur die Box-Köpfe (auch 20-Minuten-Clips ohne Speicherspitze).
pub fn validate_mp4_file(path: &Path) -> Result<Mp4Info, Mp4Error> {
    let mut f = fs::File::open(path).map_err(|e| Mp4Error::Io(e.to_string()))?;
    let len = f.metadata().map_err(|e| Mp4Error::Io(e.to_string()))?.len();
    validate_mp4(&mut io::BufReader::new(&mut f), len)
}

/// Bausteine für Tests (auch Integrationstests unter `tests/`).
#[doc(hidden)]
pub mod tests_support {
    fn boxed(typ: &[u8; 4], payload: &[u8]) -> Vec<u8> {
        let mut v = ((payload.len() + 8) as u32).to_be_bytes().to_vec();
        v.extend_from_slice(typ);
        v.extend_from_slice(payload);
        v
    }
    /// Kleinstes strukturell gültiges MP4: ftyp, moov(mvhd, trak(tkhd)), mdat
    pub fn tiny_mp4() -> Vec<u8> {
        let mut ftyp = b"isom".to_vec();
        ftyp.extend_from_slice(&0x200u32.to_be_bytes());
        ftyp.extend_from_slice(b"isomiso2avc1mp41");
        let mvhd = boxed(b"mvhd", &[0u8; 100]);
        let trak = boxed(b"trak", &boxed(b"tkhd", &[0u8; 84]));
        let mut moov_payload = mvhd;
        moov_payload.extend(trak);
        let mut out = boxed(b"ftyp", &ftyp);
        out.extend(boxed(b"moov", &moov_payload));
        out.extend(boxed(b"mdat", &[0x42u8; 64]));
        out
    }
}

#[cfg(test)]
mod tests {
    use super::tests_support::tiny_mp4;
    use super::*;

    #[test]
    fn mp4_validator_accepts_valid_and_rejects_broken() {
        let ok = tiny_mp4();
        let info = validate_mp4_bytes(&ok).unwrap();
        assert_eq!(info.major_brand, "isom");
        assert_eq!(info.tracks, 1);
        assert_eq!(info.mdat_payload, 64);
        assert_eq!(validate_mp4_bytes(b"short"), Err(Mp4Error::TooShort));
        assert_eq!(validate_mp4_bytes(&ok[..ok.len() - 10]), Err(Mp4Error::Truncated("mdat".into())));
        let mut no_ftyp = ok.clone();
        no_ftyp[4..8].copy_from_slice(b"free");
        assert_eq!(validate_mp4_bytes(&no_ftyp), Err(Mp4Error::NoFtyp));
        // moov fehlt
        let ftyp_len = u32::from_be_bytes(ok[0..4].try_into().unwrap()) as usize;
        let moov_len = u32::from_be_bytes(ok[ftyp_len..ftyp_len + 4].try_into().unwrap()) as usize;
        let mut no_moov = ok[..ftyp_len].to_vec();
        no_moov.extend_from_slice(&ok[ftyp_len + moov_len..]);
        assert_eq!(validate_mp4_bytes(&no_moov), Err(Mp4Error::NoMoov));
        // leeres mdat
        let mut empty = ok[..ftyp_len + moov_len].to_vec();
        empty.extend_from_slice(&8u32.to_be_bytes());
        empty.extend_from_slice(b"mdat");
        assert_eq!(validate_mp4_bytes(&empty), Err(Mp4Error::NoMdat));
        // 64-bit-Größe und size=0 (bis Dateiende)
        let mut big = ok[..ftyp_len + moov_len].to_vec();
        big.extend_from_slice(&1u32.to_be_bytes());
        big.extend_from_slice(b"mdat");
        big.extend_from_slice(&(16u64 + 4).to_be_bytes());
        big.extend_from_slice(&[1, 2, 3, 4]);
        assert_eq!(validate_mp4_bytes(&big).unwrap().mdat_payload, 4);
        let mut open = ok[..ftyp_len + moov_len].to_vec();
        open.extend_from_slice(&0u32.to_be_bytes());
        open.extend_from_slice(b"mdat");
        open.extend_from_slice(&[9; 7]);
        assert_eq!(validate_mp4_bytes(&open).unwrap().mdat_payload, 7);
    }

    #[test]
    fn percent_encoding_matches_decode_uri_component() {
        assert_eq!(percent_encode("Bug: Header ü/1"), "Bug%3A%20Header%20%C3%BC%2F1");
        assert_eq!(percent_encode("a-b.c_d~e"), "a-b.c_d~e");
    }

    #[test]
    fn share_ids_match_worker_pattern() {
        for _ in 0..50 {
            let id = make_share_id();
            assert_eq!(id.len(), 22);
            assert!(valid_share_id(&id));
        }
        assert!(!valid_share_id("revoked"));
        assert!(!valid_share_id("abc"));
        assert!(!valid_share_id("abc/../def"));
    }

    #[test]
    fn config_requires_https_and_token() {
        assert_eq!(WorkerConfig::new("http://clips.example.com", "t"), Err(ShareError::InsecureWorker));
        assert_eq!(WorkerConfig::new("https://clips.example.com", " "), Err(ShareError::NotConfigured));
        let c = WorkerConfig::new("https://Clips.Example.com:8443/irrelevant/", "tok").unwrap();
        assert_eq!(c.base_url, "https://clips.example.com:8443");
        assert_eq!(c.display_host(), "clips.example.com:8443");
    }

    #[test]
    fn meta_is_bounded() {
        let mut clip: Clip = serde_json::from_value(json!({"id":"x","kind":"video","title":"T","duration_sec":100.0})).unwrap();
        clip.transcript = "Wort. ".repeat(200_000);
        let meta = worker_meta(&clip, "de");
        assert!(meta.len() <= MAX_META_BYTES);
        let v: Value = serde_json::from_slice(&meta).unwrap();
        assert_eq!(v["truncated"], true);
        assert_eq!(v["privacy"], "standard");
        assert!(v["transcript"].as_array().unwrap().len() > 10);
    }
}
