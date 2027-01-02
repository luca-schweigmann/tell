//! Lokale Clips: App-Shots (`shot.png`) und Loom-Videoclips (`video.mp4` + `thumb.png`).
//!
//! Layout unter `data/clips/<id>/`:
//! - `clip.json`    Metadaten (alte App-Shot-Dateien lesen sich unverändert, alle neuen Felder haben `#[serde(default)]`)
//! - `shot.png`     App-Shot (nur `kind = shot`)
//! - `video.mp4`    Videoclip (nur `kind = video`)
//! - `thumb.png`    Vorschaubild des Videoclips
//! - `.local-seal`  Sperrmarke, solange `privacy != standard` (zweite Absicherung neben `clip.json`, wie `ClipProfileSeal`
//!   auf dem Mac): fehlt `clip.json` oder ist es manipuliert, bleibt der Clip trotzdem offline.
//! - `.partial/`    laufende Aufnahme: `pending.json` (Entwurf), `audio.wav` (wächst während der Aufnahme), `video.mp4`
//!   (vom Encoder). Ein Absturz verliert so nie die Stimme; `recover_partials` macht beim nächsten Start daraus einen Clip.
use serde::{Deserialize, Serialize};
use std::{
    fs, io,
    path::{Path, PathBuf},
};
use tell_core::fsutil::{ensure_private_dir, uuid_v4, write_atomic};

pub const SEAL_FILE: &str = ".local-seal";
pub const PARTIAL_DIR: &str = ".partial";
const PENDING_FILE: &str = "pending.json";

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ClipKind {
    #[default]
    Shot,
    Video,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum StudioStyle {
    Original,
    #[default]
    Obsidian,
}

/// Datenschutz-Profil eines Clips. Alles außer `Standard` verlässt den Rechner nie (kein Share-Link, kein Upload).
/// `point`/`kunde` (Profile vom Mac) lesen sich als `Confidential`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ClipPrivacy {
    #[default]
    Standard,
    Local,
    #[serde(alias = "point", alias = "kunde")]
    Confidential,
}

impl ClipPrivacy {
    pub fn as_str(self) -> &'static str {
        match self {
            ClipPrivacy::Standard => "standard",
            ClipPrivacy::Local => "local",
            ClipPrivacy::Confidential => "confidential",
        }
    }
    pub fn parse(s: &str) -> Option<Self> {
        match s.trim().to_ascii_lowercase().as_str() {
            "standard" => Some(Self::Standard),
            "local" | "lokal" => Some(Self::Local),
            "confidential" | "point" | "kunde" => Some(Self::Confidential),
            _ => None,
        }
    }
    pub fn is_offline(self) -> bool {
        self != ClipPrivacy::Standard
    }
}

impl StudioStyle {
    pub fn as_str(self) -> &'static str {
        match self {
            StudioStyle::Original => "original",
            StudioStyle::Obsidian => "obsidian",
        }
    }
    pub fn parse(s: &str) -> Option<Self> {
        match s.trim().to_ascii_lowercase().as_str() {
            "original" => Some(Self::Original),
            "obsidian" => Some(Self::Obsidian),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Clip {
    pub id: String,
    #[serde(default)]
    pub kind: ClipKind,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub window_title: String,
    #[serde(default)]
    pub note: String,
    #[serde(default)]
    pub created: f64,
    #[serde(default)]
    pub duration_sec: f64,
    #[serde(default)]
    pub width: u32,
    #[serde(default)]
    pub height: u32,
    #[serde(default)]
    pub studio_style: StudioStyle,
    #[serde(default)]
    pub privacy: ClipPrivacy,
    #[serde(default)]
    pub share_url: Option<String>,
    #[serde(default)]
    pub share_id: Option<String>,
    #[serde(default)]
    pub transcript: String,
    /// Zuschnitt in Sekunden (beide 0 = ganzes Video)
    #[serde(default)]
    pub trim_start: f64,
    #[serde(default)]
    pub trim_end: f64,
}

impl Clip {
    fn draft(kind: ClipKind, created: f64) -> Self {
        Clip {
            id: uuid_v4(),
            kind,
            title: String::new(),
            window_title: String::new(),
            note: String::new(),
            created,
            duration_sec: 0.,
            width: 0,
            height: 0,
            studio_style: StudioStyle::default(),
            privacy: ClipPrivacy::default(),
            share_url: None,
            share_id: None,
            transcript: String::new(),
            trim_start: 0.,
            trim_end: 0.,
        }
    }
    pub fn display_title(&self) -> &str {
        if !self.title.trim().is_empty() {
            &self.title
        } else if !self.window_title.trim().is_empty() {
            &self.window_title
        } else if self.kind == ClipKind::Video {
            "Video"
        } else {
            "App-Shot"
        }
    }
    pub fn to_markdown(&self) -> String {
        match self.kind {
            ClipKind::Shot => format!(
                "# App-Shot\n\n**Fenster:** {}\n\n{}\n",
                self.window_title.replace(['\r', '\n'], " "),
                self.note
            ),
            ClipKind::Video => {
                let mut md = format!("# {}\n\n", self.display_title().replace(['\r', '\n'], " "));
                if let Some(url) = &self.share_url {
                    md.push_str(&format!("**Link:** {url}\n\n"));
                }
                md.push_str(&format!("**Dauer:** {}\n", format_duration(self.duration_sec)));
                if !self.note.trim().is_empty() {
                    md.push_str(&format!("\n{}\n", self.note));
                }
                if !self.transcript.trim().is_empty() {
                    md.push_str(&format!("\n## Transkript\n\n{}\n", self.transcript.trim()));
                }
                md
            }
        }
    }
}

pub fn format_duration(sec: f64) -> String {
    let s = if sec.is_finite() { sec.max(0.).round() as u64 } else { 0 };
    format!("{}:{:02}", s / 60, s % 60)
}

/// Laufende Videoaufnahme: Entwurf + Verzeichnis, in das Encoder und Audio schreiben.
#[derive(Debug, Clone)]
pub struct PartialVideo {
    pub clip: Clip,
    pub dir: PathBuf,
}

impl PartialVideo {
    pub fn video_path(&self) -> PathBuf {
        self.dir.join("video.mp4")
    }
    pub fn audio_path(&self) -> PathBuf {
        self.dir.join("audio.wav")
    }
    pub fn thumb_path(&self) -> PathBuf {
        self.dir.join("thumb.png")
    }
}

/// Ergebnis der Aufnahme, das `finalize_video` in einen fertigen Clip übernimmt.
#[derive(Debug, Clone, Default)]
pub struct VideoFinish {
    pub duration_sec: f64,
    pub width: u32,
    pub height: u32,
    pub transcript: String,
    pub thumb_png: Option<Vec<u8>>,
}

/// Was `recover_partials` vorgefunden hat.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct RecoveryReport {
    /// zu fertigen Clips gemacht
    pub recovered: Vec<String>,
    /// kein gültiges Video, aber Audio liegt noch in `.partial/` (bleibt stehen, nichts gelöscht)
    pub audio_only: Vec<String>,
}

#[derive(Debug, Clone)]
pub struct ClipStore {
    root: PathBuf,
}

fn invalid(msg: &str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidInput, msg.to_string())
}

impl ClipStore {
    pub fn new(home: &Path) -> Self {
        Self {
            root: home.join("data/clips"),
        }
    }
    pub fn root(&self) -> &Path {
        &self.root
    }
    pub fn dir(&self, id: &str) -> io::Result<PathBuf> {
        if !crate::meetings::valid_id(id) {
            return Err(invalid("Ungültige Kennung"));
        }
        Ok(self.root.join(id))
    }

    /// Alter Name, bleibt für bestehende Aufrufer.
    pub fn create(
        &self,
        window_title: String,
        note: String,
        created: f64,
        png: &[u8],
    ) -> io::Result<Clip> {
        self.create_shot(window_title, note, created, png)
    }

    pub fn create_shot(
        &self,
        window_title: String,
        note: String,
        created: f64,
        png: &[u8],
    ) -> io::Result<Clip> {
        if !created.is_finite() || !png.starts_with(b"\x89PNG\r\n\x1a\n") {
            return Err(invalid("Ungültiges Bild"));
        }
        let mut clip = Clip::draft(ClipKind::Shot, created);
        clip.window_title = window_title;
        clip.note = note;
        if let Some((w, h)) = png_size(png) {
            clip.width = w;
            clip.height = h;
        }
        let dir = self.dir(&clip.id)?;
        ensure_private_dir(&dir)?;
        // The image is durable even if metadata persistence fails.
        write_atomic(&dir.join("shot.png"), png)?;
        self.save(&clip)?;
        Ok(clip)
    }

    /// Legt die Aufnahme an, bevor das erste Bild entsteht. Sperrmarke und Entwurf liegen sofort auf der Platte.
    pub fn begin_video(
        &self,
        title: String,
        window_title: String,
        privacy: ClipPrivacy,
        studio_style: StudioStyle,
        created: f64,
    ) -> io::Result<PartialVideo> {
        if !created.is_finite() {
            return Err(invalid("Ungültige Startzeit"));
        }
        let mut clip = Clip::draft(ClipKind::Video, created);
        clip.title = title;
        clip.window_title = window_title;
        clip.privacy = privacy;
        clip.studio_style = studio_style;
        let dir = self.dir(&clip.id)?;
        let partial = dir.join(PARTIAL_DIR);
        ensure_private_dir(&partial)?;
        self.write_seal(&dir, privacy)?;
        write_atomic(&partial.join(PENDING_FILE), &serde_json::to_vec_pretty(&clip)?)?;
        Ok(PartialVideo { clip, dir: partial })
    }

    /// Prüft das MP4, schiebt es atomar an seinen Platz, schreibt Vorschaubild und Metadaten, räumt `.partial/` weg.
    /// Schlägt etwas fehl, bleibt `.partial/` unangetastet (Audio + Video wiederherstellbar).
    pub fn finalize_video(&self, partial: &PartialVideo, finish: VideoFinish) -> io::Result<Clip> {
        let dir = self.dir(&partial.clip.id)?;
        if partial.dir != dir.join(PARTIAL_DIR) {
            return Err(invalid("Aufnahme gehört nicht zu diesem Video"));
        }
        let src = partial.video_path();
        crate::clip_share::validate_mp4_file(&src)
            .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e.to_string()))?;
        let mut clip = partial.clip.clone();
        // Profil von der Platte: wurde es während der Aufnahme verschärft, gilt das strengere
        if let Ok(bytes) = fs::read(partial.dir.join(PENDING_FILE)) {
            if let Ok(disk) = serde_json::from_slice::<Clip>(&bytes) {
                if disk.id == clip.id && disk.privacy.is_offline() {
                    clip.privacy = disk.privacy;
                }
            }
        }
        clip.duration_sec = if finish.duration_sec.is_finite() { finish.duration_sec.max(0.) } else { 0. };
        clip.width = finish.width;
        clip.height = finish.height;
        clip.transcript = finish.transcript;
        if let Some(png) = finish.thumb_png.as_deref() {
            if png.starts_with(b"\x89PNG\r\n\x1a\n") {
                write_atomic(&dir.join("thumb.png"), png)?;
            }
        } else if partial.thumb_path().is_file() {
            fs::rename(partial.thumb_path(), dir.join("thumb.png"))?;
        }
        fs::rename(&src, dir.join("video.mp4"))?;
        self.write_seal(&dir, clip.privacy)?;
        self.save(&clip)?;
        // Audio bleibt erhalten, bis der Clip vollständig steht; danach ist es im MP4 (AAC) und im Transkript.
        let _ = fs::remove_dir_all(&partial.dir);
        Ok(clip)
    }

    /// Bricht eine Aufnahme ab und löscht alles, was zu ihr gehört. Nur aufrufen, solange niemand sie abschließen kann.
    pub fn discard_partial(&self, partial: &PartialVideo) -> io::Result<()> {
        let dir = self.dir(&partial.clip.id)?;
        if dir.join("clip.json").is_file() {
            return Err(invalid("Video ist schon fertig"));
        }
        match fs::remove_dir_all(&dir) {
            Err(e) if e.kind() != io::ErrorKind::NotFound => Err(e),
            _ => Ok(()),
        }
    }

    /// Nach einem Absturz: jede liegengebliebene Aufnahme mit gültigem MP4 wird ein Clip. Ohne gültiges MP4 bleibt
    /// `.partial/` mit `audio.wav` stehen (nie still gelöscht).
    pub fn recover_partials(&self) -> io::Result<RecoveryReport> {
        let mut report = RecoveryReport::default();
        let entries = match fs::read_dir(&self.root) {
            Ok(e) => e,
            Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(report),
            Err(e) => return Err(e),
        };
        for e in entries.flatten() {
            let partial_dir = e.path().join(PARTIAL_DIR);
            let Some(clip) = self.pending(&e.path()) else { continue };
            let partial = PartialVideo { clip, dir: partial_dir };
            if crate::clip_share::validate_mp4_file(&partial.video_path()).is_ok() {
                let finish = VideoFinish {
                    duration_sec: wav_seconds(&partial.audio_path()).unwrap_or(0.),
                    ..VideoFinish::default()
                };
                if let Ok(c) = self.finalize_video(&partial, finish) {
                    report.recovered.push(c.id);
                    continue;
                }
            }
            if partial.audio_path().is_file() {
                report.audio_only.push(partial.clip.id.clone());
            }
        }
        Ok(report)
    }

    /// Entwurf einer liegengebliebenen Aufnahme in `dir`; `None`, wenn dort keine liegt oder der Clip schon fertig ist.
    /// Ist `pending.json` zerstört, aber Ton oder Bild da, gibt es einen Ersatz-Entwurf: nichts bleibt unsichtbar liegen.
    /// Sein Profil ist nie lockerer als vorher, denn das alte ist nicht mehr lesbar.
    fn pending(&self, dir: &Path) -> Option<Clip> {
        let id = dir.file_name()?.to_str().filter(|id| crate::meetings::valid_id(id))?;
        let partial = dir.join(PARTIAL_DIR);
        if dir.join("clip.json").is_file() || !partial.is_dir() {
            return None;
        }
        let read = fs::read(partial.join(PENDING_FILE)).ok().and_then(|b| serde_json::from_slice::<Clip>(&b).ok());
        if let Some(clip) = read.filter(|c| c.id == id) {
            return Some(clip);
        }
        let media = ["audio.wav", "video.mp4", "screen.mkv"].iter().find_map(|f| fs::metadata(partial.join(f)).ok())?;
        let created = media.modified().ok().and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok());
        let mut clip = Clip::draft(ClipKind::Video, created.map_or(0., |d| d.as_secs_f64()));
        clip.id = id.to_string();
        clip.privacy = self.sealed_as(dir).unwrap_or(ClipPrivacy::Local);
        Some(clip)
    }

    /// Profil laut Sperrmarke; eine unlesbare Marke zählt als `Local`
    fn sealed_as(&self, dir: &Path) -> Option<ClipPrivacy> {
        let seal = dir.join(SEAL_FILE);
        seal.exists().then(|| match fs::read_to_string(&seal).ok().and_then(|s| ClipPrivacy::parse(&s)) {
            Some(p) if p.is_offline() => p,
            _ => ClipPrivacy::Local,
        })
    }

    /// Aufnahmen ohne fertigen Clip (z. B. nach Absturz mit kaputtem MP4): Entwurf + Sekunden Audio, nichts wird gelöscht.
    pub fn list_partials(&self) -> io::Result<Vec<(Clip, f64)>> {
        let entries = match fs::read_dir(&self.root) {
            Ok(e) => e,
            Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(vec![]),
            Err(e) => return Err(e),
        };
        let mut out = vec![];
        for e in entries.flatten() {
            let Some(clip) = self.pending(&e.path()) else { continue };
            let sec = wav_seconds(&e.path().join(PARTIAL_DIR).join("audio.wav")).unwrap_or(0.);
            out.push((clip, sec));
        }
        out.sort_by(|a, b| b.0.created.total_cmp(&a.0.created));
        Ok(out)
    }

    /// Liegengebliebene Aufnahme `id`; `None`, wenn sie schon ein fertiger Clip oder weg ist
    pub fn partial(&self, id: &str) -> io::Result<Option<PartialVideo>> {
        let dir = self.dir(id)?;
        Ok(self.pending(&dir).map(|clip| PartialVideo { clip, dir: dir.join(PARTIAL_DIR) }))
    }

    /// Pfad des gesicherten Audios einer liegengebliebenen Aufnahme
    pub fn partial_audio_path(&self, id: &str) -> io::Result<PathBuf> {
        Ok(self.dir(id)?.join(PARTIAL_DIR).join("audio.wav"))
    }

    fn write_seal(&self, dir: &Path, privacy: ClipPrivacy) -> io::Result<()> {
        let seal = dir.join(SEAL_FILE);
        if privacy.is_offline() {
            write_atomic(&seal, privacy.as_str().as_bytes())
        } else {
            match fs::remove_file(&seal) {
                Err(e) if e.kind() != io::ErrorKind::NotFound => Err(e),
                _ => Ok(()),
            }
        }
    }

    pub fn is_sealed(&self, id: &str) -> bool {
        // Ungültige ID: so behandeln, als wäre der Clip versiegelt (fail closed)
        self.dir(id).map(|d| d.join(SEAL_FILE).exists()).unwrap_or(true)
    }

    pub fn save(&self, clip: &Clip) -> io::Result<()> {
        let dir = self.dir(&clip.id)?;
        let payload = match clip.kind {
            ClipKind::Shot => "shot.png",
            ClipKind::Video => "video.mp4",
        };
        if !dir.join(payload).is_file() {
            return Err(io::Error::new(io::ErrorKind::NotFound, "Videodatei fehlt"));
        }
        // Sperrmarke darf nie fehlen, solange das Profil offline ist
        if clip.privacy.is_offline() && !dir.join(SEAL_FILE).exists() {
            self.write_seal(&dir, clip.privacy)?;
        }
        write_atomic(&dir.join("clip.json"), &serde_json::to_vec_pretty(clip)?)
    }

    pub fn get(&self, id: &str) -> io::Result<Clip> {
        let dir = self.dir(id)?;
        let mut clip: Clip = serde_json::from_slice(&fs::read(dir.join("clip.json"))?)?;
        if clip.id != id {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "Kennung stimmt nicht",
            ));
        }
        // Sperrmarke ohne passendes Profil: die Marke gewinnt (nie lockerer als die Platte)
        if let Some(p) = self.sealed_as(&dir).filter(|_| !clip.privacy.is_offline()) {
            clip.privacy = p;
        }
        Ok(clip)
    }

    /// Profil ändern. Der Share-Link gilt danach nicht mehr (`share_url` weg); `share_id` bleibt, damit der Link beim
    /// Worker noch widerrufen werden kann.
    pub fn set_privacy(&self, id: &str, privacy: ClipPrivacy) -> io::Result<Clip> {
        let mut clip = self.get(id)?;
        let dir = self.dir(id)?;
        clip.privacy = privacy;
        clip.share_url = None;
        // Sperrmarke zuerst setzen (strenger), beim Lockern erst nach den Metadaten entfernen
        if privacy.is_offline() {
            self.write_seal(&dir, privacy)?;
            self.save(&clip)?;
        } else {
            self.save(&clip)?;
            self.write_seal(&dir, privacy)?;
        }
        Ok(clip)
    }

    pub fn set_share(&self, id: &str, share_id: Option<String>, share_url: Option<String>) -> io::Result<Clip> {
        let mut clip = self.get(id)?;
        if share_url.is_some() && (clip.privacy.is_offline() || self.is_sealed(id)) {
            return Err(io::Error::new(io::ErrorKind::PermissionDenied, "Video bleibt auf diesem Gerät"));
        }
        clip.share_id = share_id;
        clip.share_url = share_url;
        self.save(&clip)?;
        Ok(clip)
    }

    /// Alter Name für das App-Shot-Bild.
    pub fn image(&self, id: &str) -> io::Result<PathBuf> {
        Ok(self.dir(id)?.join("shot.png"))
    }
    pub fn video_path(&self, id: &str) -> io::Result<PathBuf> {
        Ok(self.dir(id)?.join("video.mp4"))
    }
    /// Vorschaubild: `thumb.png` (Video) oder `shot.png` (App-Shot)
    pub fn thumb_path(&self, id: &str) -> io::Result<PathBuf> {
        let dir = self.dir(id)?;
        let thumb = dir.join("thumb.png");
        Ok(if thumb.is_file() { thumb } else { dir.join("shot.png") })
    }
    pub fn delete(&self, id: &str) -> io::Result<bool> {
        let dir = self.dir(id)?;
        match fs::remove_dir_all(&dir) {
            Ok(()) => Ok(true),
            Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(false),
            Err(e) => Err(e),
        }
    }
    /// Alle lesbaren Clips, neueste zuerst. Ein kaputter Clip fällt einzeln heraus (und bleibt auf der Platte), statt
    /// Galerie, Suche und Agents mitzureißen.
    pub fn list(&self) -> io::Result<Vec<Clip>> {
        let entries = match fs::read_dir(&self.root) {
            Ok(e) => e,
            Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(vec![]),
            Err(e) => return Err(e),
        };
        let mut clips: Vec<Clip> = entries.flatten().filter_map(|e| self.get(&e.file_name().to_string_lossy()).ok()).collect();
        clips.sort_by(|a, b| b.created.total_cmp(&a.created));
        Ok(clips)
    }
}

fn png_size(png: &[u8]) -> Option<(u32, u32)> {
    if png.len() < 24 || &png[12..16] != b"IHDR" {
        return None;
    }
    let w = u32::from_be_bytes(png[16..20].try_into().ok()?);
    let h = u32::from_be_bytes(png[20..24].try_into().ok()?);
    Some((w, h))
}

fn wav_seconds(path: &Path) -> Option<f64> {
    let info = tell_core::wav::read_info(path).ok()??;
    let len = fs::metadata(path).ok()?.len().saturating_sub(tell_core::wav::HEADER_LEN);
    let per_sec = info.sample_rate as u64 * info.channels.max(1) as u64 * 2;
    (per_sec > 0).then(|| len as f64 / per_sec as f64)
}

/// PNG → (Breite, Höhe, RGBA 8 Bit); Graustufen, RGB und Paletten werden zu RGBA
pub fn decode_png(bytes: &[u8]) -> io::Result<(u32, u32, Vec<u8>)> {
    let mut decoder = png::Decoder::new(bytes);
    decoder.set_transformations(png::Transformations::EXPAND | png::Transformations::STRIP_16);
    let mut reader = decoder.read_info().map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e.to_string()))?;
    let (w, h) = (reader.info().width, reader.info().height);
    if w == 0 || h == 0 || w as u64 * h as u64 > 100_000_000 {
        return Err(invalid("Ungültige Bildgröße"));
    }
    let mut buf = vec![0; reader.output_buffer_size()];
    let frame = reader.next_frame(&mut buf).map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e.to_string()))?;
    buf.truncate(frame.buffer_size());
    let px = w as usize * h as usize;
    let rgba = match frame.color_type {
        png::ColorType::Rgba => buf,
        png::ColorType::Rgb => buf.chunks_exact(3).flat_map(|p| [p[0], p[1], p[2], 255]).collect(),
        png::ColorType::GrayscaleAlpha => buf.chunks_exact(2).flat_map(|p| [p[0], p[0], p[0], p[1]]).collect(),
        png::ColorType::Grayscale => buf.iter().flat_map(|&g| [g, g, g, 255]).collect(),
        png::ColorType::Indexed => return Err(invalid("Palettenbild nicht unterstützt")),
    };
    if rgba.len() != px * 4 {
        return Err(invalid("Bild unvollständig"));
    }
    Ok((w, h, rgba))
}

/// Deep-Link für die Videoaufnahme (`tell://video`, auch mit Schrägstrich am Ende)
pub fn is_video_link(arg: &str) -> bool {
    let a = arg.trim().to_ascii_lowercase();
    a == "tell://video" || a == "tell://video/" || a == "tell:video"
}

/// Anfrage-Marke für `tell://video`: die laufende Instanz startet oder stoppt die Aufnahme und löscht die Marke
pub fn video_request_path(home: &Path) -> PathBuf {
    home.join("video-request")
}

/// Windows-Tasten einer Kombination (`chord_vks`) → (`MOD_*`-Bits, Haupttaste) für `RegisterHotKey`.
/// Genau eine Nicht-Modifikator-Taste; Maustasten gehen nicht.
pub fn hotkey_parts(vks: &[u16]) -> Option<(u32, u32)> {
    const MOD_ALT: u32 = 0x1;
    const MOD_CONTROL: u32 = 0x2;
    const MOD_SHIFT: u32 = 0x4;
    const MOD_WIN: u32 = 0x8;
    let (mut mods, mut key) = (0u32, None);
    for &vk in vks {
        match vk {
            0x10 | 0xA0 | 0xA1 => mods |= MOD_SHIFT,
            0x11 | 0xA2 | 0xA3 => mods |= MOD_CONTROL,
            0x12 | 0xA4 | 0xA5 => mods |= MOD_ALT,
            0x5B | 0x5C => mods |= MOD_WIN,
            0x01..=0x06 => return None,
            v if key.is_none() => key = Some(v as u32),
            _ => return None,
        }
    }
    key.map(|k| (mods, k))
}

pub fn encode_png(width: u32, height: u32, rgba: &[u8]) -> io::Result<Vec<u8>> {
    let mut bytes = vec![];
    {
        let mut enc = png::Encoder::new(&mut bytes, width, height);
        enc.set_color(png::ColorType::Rgba);
        enc.set_depth(png::BitDepth::Eight);
        enc.write_header()?.write_image_data(rgba)?;
    }
    Ok(bytes)
}

/// Zeitbasis beim Zuschnitt (Remux ab dem Schlüsselbild vor dem Anfang). Die Basis setzt das erste Video-Sample, also das
/// H.264-Schlüsselbild nach dem Sprung: Audio davor fällt weg, und kein Audio-Zeitstempel kann je ein Video-Sample (zuerst
/// das Schlüsselbild) verdrängen; Video vor der Basis wird auf 0 gesetzt statt verworfen. Ohne Videospur setzt das erste
/// Sample die Basis. `None` = Sample auslassen, sonst der neue Zeitstempel.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct TrimClock {
    zero: Option<i64>,
}

impl TrimClock {
    pub fn place(&mut self, ts: i64, is_video: bool, has_video: bool) -> Option<i64> {
        let zero = match self.zero {
            Some(z) => z,
            None if is_video || !has_video => *self.zero.insert(ts),
            None => return None,
        };
        match ts - zero {
            d if d >= 0 => Some(d),
            _ if is_video => Some(0),
            _ => None,
        }
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn trim_clock_never_drops_the_first_video_keyframe() {
        use super::TrimClock;
        // Nach dem Sprung kommt Audio (900) vor dem Schlüsselbild (1000); danach noch ein älteres Audio (950)
        let mut c = TrimClock::default();
        assert_eq!(c.place(900, false, true), None, "Audio vor dem ersten Bild fällt weg");
        assert_eq!(c.place(1000, true, true), Some(0), "Schlüsselbild ist Zeit 0");
        assert_eq!(c.place(950, false, true), None);
        assert_eq!(c.place(1020, false, true), Some(20));
        assert_eq!(c.place(990, true, true), Some(0), "Video vor der Basis wird geklemmt, nie verworfen");
        assert_eq!(c.place(1033, true, true), Some(33));
        // Nur Audio: erstes Sample ist die Basis
        let mut a = TrimClock::default();
        assert_eq!(a.place(500, false, false), Some(0));
        assert_eq!(a.place(400, false, false), None);
    }

    use super::*;
    use crate::clip_share::tests_support::tiny_mp4;

    #[test]
    fn png_roundtrip_video_link_and_hotkey_parts() {
        let rgba: Vec<u8> = (0..4 * 3 * 4).map(|i| (i * 7) as u8).collect();
        let png = encode_png(4, 3, &rgba).unwrap();
        assert_eq!(decode_png(&png).unwrap(), (4, 3, rgba));
        assert!(decode_png(b"kein png").is_err());
        assert!(is_video_link("tell://video") && is_video_link("TELL://Video/") && !is_video_link("tell://meetings"));
        // Strg+Umschalt+V, Alt+F9, nur Modifikatoren, Maustaste, zwei Haupttasten
        assert_eq!(hotkey_parts(&[0xA2, 0xA0, 0x56]), Some((0x2 | 0x4, 0x56)));
        assert_eq!(hotkey_parts(&[0x12, 0x78]), Some((0x1, 0x78)));
        assert_eq!(hotkey_parts(&[0xA2]), None);
        assert_eq!(hotkey_parts(&[0x05]), None);
        assert_eq!(hotkey_parts(&[0x41, 0x42]), None);
        let mut c = Clip::draft(ClipKind::Video, 1.);
        assert_eq!(c.display_title(), "Video");
        c.kind = ClipKind::Shot;
        assert_eq!(c.display_title(), "App-Shot");
    }

    #[test]
    fn shot_roundtrip() {
        let tmp = tempfile::tempdir().unwrap();
        let store = ClipStore::new(tmp.path());
        let png = encode_png(1, 1, &[1, 2, 3, 255]).unwrap();
        let mut clip = store
            .create("Editor".into(), "Notiz".into(), 1., &png)
            .unwrap();
        assert_eq!(fs::read(store.image(&clip.id).unwrap()).unwrap(), png);
        let mut reader = png::Decoder::new(png.as_slice()).read_info().unwrap();
        let mut pixels = vec![0; reader.output_buffer_size()];
        reader.next_frame(&mut pixels).unwrap();
        assert_eq!(pixels, [1, 2, 3, 255]);
        assert_eq!(
            clip.to_markdown(),
            "# App-Shot\n\n**Fenster:** Editor\n\nNotiz\n"
        );
        assert_eq!((clip.width, clip.height), (1, 1));
        clip.note = "Neu".into();
        store.save(&clip).unwrap();
        assert_eq!(store.list().unwrap(), vec![clip]);
        assert!(store.get("../outside").is_err());
    }

    #[test]
    fn legacy_clip_json_still_reads() {
        let tmp = tempfile::tempdir().unwrap();
        let store = ClipStore::new(tmp.path());
        let id = "0f1e2d3c-aaaa-4bbb-8ccc-000000000001";
        let dir = tmp.path().join("data/clips").join(id);
        fs::create_dir_all(&dir).unwrap();
        fs::write(dir.join("shot.png"), encode_png(1, 1, &[0, 0, 0, 255]).unwrap()).unwrap();
        fs::write(
            dir.join("clip.json"),
            format!(r#"{{"id":"{id}","window_title":"Alt","note":"n","created":5.0}}"#),
        )
        .unwrap();
        let c = store.get(id).unwrap();
        assert_eq!(c.kind, ClipKind::Shot);
        assert_eq!(c.privacy, ClipPrivacy::Standard);
        assert_eq!(c.studio_style, StudioStyle::Obsidian);
        assert_eq!(c.share_url, None);
        assert_eq!(store.thumb_path(id).unwrap(), dir.join("shot.png"));
    }

    #[test]
    fn video_lifecycle_seal_and_share() {
        let tmp = tempfile::tempdir().unwrap();
        let store = ClipStore::new(tmp.path());
        let p = store
            .begin_video("Demo".into(), "Editor".into(), ClipPrivacy::Standard, StudioStyle::Obsidian, 10.)
            .unwrap();
        assert!(p.dir.join(PENDING_FILE).is_file());
        assert!(store.list().unwrap().is_empty(), "laufende Aufnahme taucht nicht in der Liste auf");
        // ohne gültiges MP4 kein Clip, Entwurf bleibt
        fs::write(p.video_path(), b"kaputt").unwrap();
        assert!(store.finalize_video(&p, VideoFinish::default()).is_err());
        assert!(p.dir.is_dir());
        fs::write(p.video_path(), tiny_mp4()).unwrap();
        let thumb = encode_png(2, 1, &[0; 8]).unwrap();
        let c = store
            .finalize_video(
                &p,
                VideoFinish { duration_sec: 61.4, width: 1280, height: 720, transcript: "Hallo".into(), thumb_png: Some(thumb) },
            )
            .unwrap();
        assert!(!p.dir.exists());
        assert_eq!(c.kind, ClipKind::Video);
        assert!(store.video_path(&c.id).unwrap().is_file());
        assert!(store.thumb_path(&c.id).unwrap().ends_with("thumb.png"));
        assert!(c.to_markdown().contains("**Dauer:** 1:01"));
        let shared = store.set_share(&c.id, Some("abcdefABCDEF123".into()), Some("https://x/c/abcdefABCDEF123".into())).unwrap();
        assert!(shared.share_url.is_some());
        let local = store.set_privacy(&c.id, ClipPrivacy::Local).unwrap();
        assert_eq!(local.share_url, None);
        assert_eq!(local.share_id.as_deref(), Some("abcdefABCDEF123"));
        assert!(store.is_sealed(&c.id));
        assert!(store.set_share(&c.id, Some("x".into()), Some("https://x".into())).is_err());
        // Manipuliertes clip.json (privacy entfernt): Sperrmarke gewinnt
        let path = store.dir(&c.id).unwrap().join("clip.json");
        let mut raw: serde_json::Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
        raw["privacy"] = "standard".into();
        fs::write(&path, serde_json::to_vec(&raw).unwrap()).unwrap();
        assert_eq!(store.get(&c.id).unwrap().privacy, ClipPrivacy::Local);
        let back = store.set_privacy(&c.id, ClipPrivacy::Standard).unwrap();
        assert_eq!(back.privacy, ClipPrivacy::Standard);
        assert!(!store.is_sealed(&c.id));
        assert!(store.delete(&c.id).unwrap());
    }

    #[test]
    fn crashed_recording_is_recovered_or_kept() {
        let tmp = tempfile::tempdir().unwrap();
        let store = ClipStore::new(tmp.path());
        let ok = store.begin_video("A".into(), String::new(), ClipPrivacy::Confidential, StudioStyle::Original, 1.).unwrap();
        fs::write(ok.video_path(), tiny_mp4()).unwrap();
        fs::write(ok.audio_path(), tell_core::wav::encode(&[0i16; 48000], 48000)).unwrap();
        let audio = store.begin_video("B".into(), String::new(), ClipPrivacy::Standard, StudioStyle::Obsidian, 2.).unwrap();
        fs::write(audio.audio_path(), tell_core::wav::encode(&[0i16; 160], 16000)).unwrap();
        let report = store.recover_partials().unwrap();
        assert_eq!(report.recovered, vec![ok.clip.id.clone()]);
        assert_eq!(report.audio_only, vec![audio.clip.id.clone()]);
        let c = store.get(&ok.clip.id).unwrap();
        assert_eq!(c.privacy, ClipPrivacy::Confidential);
        assert!((c.duration_sec - 1.).abs() < 1e-6);
        assert!(store.is_sealed(&c.id));
        assert!(audio.audio_path().is_file(), "Audio ohne Video wird nie gelöscht");
        let left = store.list_partials().unwrap();
        assert_eq!(left.len(), 1);
        assert_eq!(left[0].0.id, audio.clip.id);
        assert!((left[0].1 - 0.01).abs() < 1e-6);
    }
}
