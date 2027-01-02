//! Sprachmodell beim ersten Start laden statt es in jedes Paket zu packen (Store-MSIX und Setup bleiben so bei ~20 MB).
//!
//! Zwei Teile, beide auf jedem System gebaut und getestet:
//!
//! * [`transition`]: reine Zustandsmaschine `Idle → Downloading → Verifying → Installing → Ready`, dazu `Failed(Grund)` und
//!   `Cancelled`. Jeder laufende Zustand hat einen Ausgang über `Cancel` und `Fail`; `Cancelled` geht nach dem Aufräumen
//!   zurück auf `Idle`. Unerlaubte Übergänge sind ein Fehler, kein stiller Sprung.
//! * [`ModelDownloader`]: lädt alle Dateien eines [`ModelManifest`] in einen versteckten Bereitstellungsordner neben dem Ziel
//!   (`<models>\.<name>.download\`, gleiches Laufwerk), setzt abgebrochene Dateien per `Range` fort, prüft jede Datei
//!   per SHA-256 gegen das Manifest und benennt den Ordner erst danach in einem Schritt nach `<models>\<name>` um. Eine
//!   Datei mit falschem Hash wird sofort gelöscht (fail-closed); im Zielordner liegt nie eine halbe oder falsche Datei.
//!
//! Hängen kann nichts: jede Verbindung hat Zeitgrenzen für Aufbau, Senden und jeden Lese-Schritt, der Abbruch wird zwischen
//! zwei Datenstücken und während der Wartezeit vor einem neuen Versuch geprüft, und ein Wächter setzt einen laufenden
//! Zustand beim Verlassen von [`ModelDownloader::install`] (auch per Panic) auf `Failed`.
//!
//! Die eingebaute [`HttpTransport`] spricht HTTP/1.1 über TCP (Loopback-Tests, Spiegel im LAN, HTTP-Proxy über
//! `HTTP_PROXY` oder [`HttpTransport::with_proxy`]). HTTPS mit Windows-Proxy (PAC, NTLM) und Zertifikatsspeicher liefert
//! unter Windows WinHTTP über das Trait [`Transport`].
//!
//! # Verdrahtung (Track 1/2, rund 20 Zeilen)
//!
//! ```ignore
//! // 1. Manifest fest in tell.exe (Hashes gepinnt; erzeugt von `packaging/fetch-model.ps1 -ManifestOut`):
//! static MANIFEST: &str = include_str!("../packaging/model-manifest.json");
//! let manifest = ModelManifest::parse(MANIFEST)?;
//! let models = layout.home.join("models");            // == paths::model_dir(..) ohne Einstellung und Paketmodell
//! // 2. Start (win/mod.rs): fehlt das Modell, im Hintergrund laden und danach die Erkennung neu laden
//! if !is_installed(&models, &manifest) && !bundled_model_exists {
//!     let dl = Arc::new(ModelDownloader::new(Arc::new(WinHttpTransport)) // fetch() aus win/winhttp.rs + `Range`-Kopf
//!         .with_listener(move |s: &State| ui_events.send(UiEvent::Model(s.to_json()))));
//!     let source = ModelSource { base_url: MODEL_BASE_URL.into(), manifest };
//!     let worker = dl.clone();
//!     std::thread::spawn(move || if worker.install(&source, &models) == State::Ready { reload_engine() });
//!     app.set_model_downloader(dl);                    // für die drei Routen unten
//! }
//! // 3. server.rs: GET /api/model/download -> dl.state().to_json()
//! //               POST /api/model/download/cancel -> dl.cancel()
//! //               POST /api/model/download/retry  -> neuer Thread mit worker.install(..) (läuft nie doppelt)
//! ```

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::{
    fs,
    io::{self, BufRead, BufReader, Read, Write},
    net::{TcpStream, ToSocketAddrs},
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc, Mutex,
    },
    time::{Duration, Instant},
};

/// Steht in jeder `tell.exe`, die [`ModelDownloader`] benutzt. `packaging/package*.ps1` packen ohne Modell nur eine
/// `tell.exe` mit dieser Kennung: ein schlankes Paket ohne Erststart-Download hätte nie ein Sprachmodell.
pub const PACKAGE_MARKER: &str = "tell-first-run-model-download/v1";

/// Name der Datei, die eine vollständige, geprüfte Installation kennzeichnet (Kopie des Manifests)
pub const INSTALLED_MARKER: &str = ".tell-model.json";
const CHUNK: usize = 64 * 1024;
const MAX_HEADER_BYTES: usize = 32 * 1024;
/// Längste Größenzeile eines `chunked`-Stücks (Hex-Größe plus Erweiterungen)
const MAX_CHUNK_LINE: usize = 1024;
/// Windows reserviert diese Namen in jedem Ordner, auch mit Endung (`con.txt`)
const WINDOWS_DEVICE_NAMES: [&str; 22] = [
    "con", "prn", "aux", "nul", "com1", "com2", "com3", "com4", "com5", "com6", "com7", "com8", "com9", "lpt1", "lpt2", "lpt3",
    "lpt4", "lpt5", "lpt6", "lpt7", "lpt8", "lpt9",
];
const MAX_REDIRECTS: usize = 5;

// ---------------------------------------------------------------------------------------------------------------------
// Manifest

/// Eine Datei des Modells: relativer Name, Größe in Bytes und SHA-256 (64 Hex-Zeichen, klein). `url` ist optional eine
/// absolute Download-Adresse statt `<Manifest-Ordner>/<path>`; [`ModelSource::check_origin`] erlaubt nur denselben Ursprung
/// wie das Manifest.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ModelFile {
    pub path: String,
    pub size: u64,
    pub sha256: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub url: Option<String>,
}

/// Was geladen wird. `name` ist der Ordnername unter `models\` (z. B. `parakeet-tdt-0.6b-v3-int8`).
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ModelManifest {
    pub name: String,
    pub files: Vec<ModelFile>,
}

impl ModelManifest {
    /// Liest und prüft ein Manifest. Abgelehnt werden leere Listen, doppelte Namen, Pfade mit `..`, `\`, `:` oder
    /// absolutem Anfang (sie schrieben sonst außerhalb des Modellordners), Windows-Gerätenamen, `.part`-Namen (die
    /// gehören dem Downloader), Hashes, die keine 64 Hex-Zeichen sind, und Gesamtgrößen jenseits von `u64`.
    pub fn parse(text: &str) -> Result<Self, FailReason> {
        let manifest: Self = serde_json::from_str(text).map_err(|e| FailReason::Manifest(format!("kein gültiges JSON ({e})")))?;
        manifest.validate()?;
        Ok(manifest)
    }

    pub fn validate(&self) -> Result<(), FailReason> {
        let bad = |why: String| Err(FailReason::Manifest(why));
        if !safe_segment(&self.name) {
            return bad(format!("unzulässiger Modellname {:?}", self.name));
        }
        if self.files.is_empty() {
            return bad("keine Dateien".into());
        }
        let mut seen = std::collections::HashSet::new();
        for f in &self.files {
            if f.path.is_empty() || f.path.starts_with('/') || !f.path.split('/').all(safe_segment) {
                return bad(format!("unzulässiger Dateiname {:?}", f.path));
            }
            if !seen.insert(f.path.to_ascii_lowercase()) {
                return bad(format!("Datei doppelt: {}", f.path));
            }
            if f.sha256.len() != 64 || !f.sha256.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b)) {
                return bad(format!("SHA-256 von {} ist keine 64 kleinen Hex-Zeichen", f.path));
            }
        }
        if self.files.iter().try_fold(0u64, |sum, f| sum.checked_add(f.size)).is_none() {
            return bad("Gesamtgröße zu groß".into());
        }
        Ok(())
    }

    /// Summe aller Dateigrößen; nach [`Self::validate`] ohne Überlauf, davor gesättigt
    pub fn total_bytes(&self) -> u64 {
        self.files.iter().fold(0u64, |sum, f| sum.saturating_add(f.size))
    }
}

/// Ein Pfadteil, der unter Windows und Unix im eigenen Ordner bleibt und kein Gerät oder Download-Rest ist
fn safe_segment(s: &str) -> bool {
    let lower = s.to_ascii_lowercase();
    let stem = lower.split('.').next().unwrap_or("");
    !s.is_empty()
        && s.len() <= 128
        && s != "."
        && s != ".."
        && !s.ends_with('.')
        && !lower.ends_with(".part")
        && !WINDOWS_DEVICE_NAMES.contains(&stem)
        && s.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '_'))
}

/// Woher geladen wird: `file.url`, sonst `base_url` + `/` + `file.path`
#[derive(Clone, Debug)]
pub struct ModelSource {
    pub base_url: String,
    pub manifest: ModelManifest,
}

impl ModelSource {
    pub fn url(&self, file: &ModelFile) -> String {
        match &file.url {
            Some(url) => url.clone(),
            None => format!("{}/{}", self.base_url.trim_end_matches('/'), file.path),
        }
    }

    /// Jede Datei-Adresse muss denselben Ursprung (Schema, Host, Port) wie `origin` haben; ohne `allow_http` nur `https`.
    /// Ein Manifest kann so keine Dateien von einem fremden Server unterschieben.
    pub fn check_origin(&self, origin: &url::Url, allow_http: bool) -> Result<(), FailReason> {
        for file in &self.manifest.files {
            let raw = self.url(file);
            let url = url::Url::parse(&raw).map_err(|e| FailReason::Manifest(format!("Adresse von {}: {e}", file.path)))?;
            if url.scheme() != "https" && !(allow_http && url.scheme() == "http") {
                return Err(FailReason::Unsupported(format!("{}:// für {} (nur https)", url.scheme(), file.path)));
            }
            if url.origin() != origin.origin() {
                return Err(FailReason::Manifest(format!("{} liegt auf einem anderen Server als das Manifest", file.path)));
            }
        }
        Ok(())
    }
}

// ---------------------------------------------------------------------------------------------------------------------
// Zustandsmaschine

/// Warum ein Lauf gescheitert ist. `retryable` entscheidet, ob ein neuer Versuch Sinn hat.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum FailReason {
    /// Keine Verbindung, Verbindung abgebrochen, Name nicht auflösbar
    Network(String),
    /// Zeitgrenze für Aufbau oder einen Lese-Schritt überschritten
    Timeout,
    /// Unerwarteter HTTP-Status
    Http(u16),
    /// SHA-256 einer Datei passt nicht zum Manifest; die Datei ist schon gelöscht
    Checksum { file: String },
    /// Der Server liefert mehr oder weniger Bytes als das Manifest nennt
    Size { file: String, expected: u64, got: u64 },
    /// Schreiben, Umbenennen oder Löschen auf der Platte
    Disk(String),
    /// Manifest unbrauchbar
    Manifest(String),
    /// Adresse nicht unterstützt (z. B. `https` ohne Plattform-Transport)
    Unsupported(String),
    /// Der Lauf endete, ohne einen Endzustand zu setzen (Panic): nie stehen bleiben
    Interrupted,
    /// Dieser Build lädt kein Modell nach (kein gepinntes Release-Manifest hinterlegt)
    Disabled,
}

impl FailReason {
    pub fn retryable(&self) -> bool {
        match self {
            Self::Network(_) | Self::Timeout | Self::Checksum { .. } | Self::Size { .. } | Self::Interrupted => true,
            Self::Http(code) => *code >= 500 || *code == 408 || *code == 429,
            Self::Disk(_) | Self::Manifest(_) | Self::Unsupported(_) | Self::Disabled => false,
        }
    }

    /// Kurzer deutscher Satz für die Oberfläche
    pub fn message(&self) -> String {
        match self {
            Self::Network(e) => format!("Keine Verbindung zum Download-Server ({e})"),
            Self::Timeout => "Der Download-Server antwortet nicht mehr".into(),
            Self::Http(code) => format!("Der Download-Server meldet HTTP {code}"),
            Self::Checksum { file } => format!("{file} ist beschädigt angekommen und wurde verworfen"),
            Self::Size { file, expected, got } => format!("{file} hat {got} statt {expected} Bytes und wurde verworfen"),
            Self::Disk(e) => format!("Das Sprachmodell lässt sich nicht speichern ({e})"),
            Self::Manifest(e) => format!("Die Modellbeschreibung ist ungültig ({e})"),
            Self::Unsupported(e) => format!("Download-Adresse nicht unterstützt ({e})"),
            Self::Interrupted => "Der Download wurde unterbrochen".into(),
            Self::Disabled => "Sprachmodell-Download ist für diese Vorschau noch nicht freigeschaltet.".into(),
        }
    }

    fn code(&self) -> &'static str {
        match self {
            Self::Network(_) => "network",
            Self::Timeout => "timeout",
            Self::Http(_) => "http",
            Self::Checksum { .. } => "checksum",
            Self::Size { .. } => "size",
            Self::Disk(_) => "disk",
            Self::Manifest(_) => "manifest",
            Self::Unsupported(_) => "unsupported",
            Self::Interrupted => "interrupted",
            Self::Disabled => "disabled",
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum State {
    Idle,
    Downloading { done: u64, total: u64 },
    Verifying,
    Installing,
    Ready,
    Failed(FailReason),
    Cancelled,
}

impl State {
    /// Läuft gerade etwas, das einen Ausgang braucht?
    pub fn is_running(&self) -> bool {
        matches!(self, Self::Downloading { .. } | Self::Verifying | Self::Installing)
    }

    /// Für `GET /api/model/download`: `{"state","done","total","percent","reason","message","retryable"}`
    pub fn to_json(&self) -> Value {
        match self {
            Self::Idle => json!({"state": "idle"}),
            Self::Downloading { done, total } => {
                let percent = if *total == 0 { 0 } else { (done.saturating_mul(100) / total).min(100) };
                json!({"state": "downloading", "done": done, "total": total, "percent": percent})
            }
            Self::Verifying => json!({"state": "verifying"}),
            Self::Installing => json!({"state": "installing"}),
            Self::Ready => json!({"state": "ready", "percent": 100}),
            Self::Failed(r) => json!({"state": "failed", "reason": r.code(), "message": r.message(), "retryable": r.retryable()}),
            Self::Cancelled => json!({"state": "cancelled"}),
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Event {
    /// Lauf beginnt (auch als neuer Versuch nach `Failed` oder aus `Ready` für eine Reparatur)
    Start { total: u64 },
    Progress { done: u64 },
    /// Alle Bytes da
    Downloaded,
    /// Alle Hashes stimmen
    Verified,
    /// Ordner liegt am Ziel
    Installed,
    Fail(FailReason),
    Cancel,
    /// Nach `Cancelled` ist aufgeräumt
    Settled,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct InvalidTransition {
    pub from: State,
    pub event: Event,
}

/// Reine Übergangsfunktion; [`ModelDownloader`] setzt Zustände nur über sie.
pub fn transition(state: &State, event: &Event) -> Result<State, InvalidTransition> {
    use Event as E;
    use State as S;
    let next = match (state, event) {
        (S::Idle | S::Failed(_) | S::Ready, E::Start { total }) => Some(S::Downloading { done: 0, total: *total }),
        // Fortschritt nur vorwärts und nie über die Gesamtgröße
        (S::Downloading { done, total }, E::Progress { done: now }) if now >= done && now <= total => {
            Some(S::Downloading { done: *now, total: *total })
        }
        (S::Downloading { .. }, E::Downloaded) => Some(S::Verifying),
        (S::Verifying, E::Verified) => Some(S::Installing),
        (S::Installing, E::Installed) => Some(S::Ready),
        (s, E::Fail(r)) if s.is_running() => Some(S::Failed(r.clone())),
        (s, E::Cancel) if s.is_running() => Some(S::Cancelled),
        (S::Cancelled, E::Settled) => Some(S::Idle),
        _ => None,
    };
    next.ok_or_else(|| InvalidTransition { from: state.clone(), event: event.clone() })
}

// ---------------------------------------------------------------------------------------------------------------------
// Transport

/// Antwort auf einen GET. `status` ist 200 (ganze Datei) oder 206 (ab `offset`).
pub struct Response {
    pub status: u16,
    /// Content-Length dieser Antwort, falls bekannt
    pub length: Option<u64>,
    /// Bei 206: erster Byte-Index aus `Content-Range`
    pub range_start: Option<u64>,
    pub body: Box<dyn Read + Send>,
}

/// Lädt eine Adresse ab Byte `offset` (`Range: bytes=<offset>-` wenn `offset > 0`). Fehler, Zeitgrenzen und
/// Verbindungsabbrüche gibt die Implementierung als [`FailReason`] zurück; `body.read` liefert sie als `io::Error`
/// (`TimedOut`/`WouldBlock` für Zeitgrenzen).
pub trait Transport: Send + Sync {
    fn get(&self, url: &str, offset: u64) -> Result<Response, FailReason>;
}

/// HTTP/1.1 über TCP mit festen Zeitgrenzen, Weiterleitungen (nur `http`), `Content-Length`, `chunked` und Proxy
#[derive(Clone, Debug)]
pub struct HttpTransport {
    pub connect_timeout: Duration,
    /// Zeitgrenze je Lese- und Schreibschritt: ein stiller Server führt nach dieser Zeit zu `Timeout`
    pub io_timeout: Duration,
    /// `host:port` eines HTTP-Proxys (Anfragen in absoluter Form)
    pub proxy: Option<String>,
    pub user_agent: String,
}

impl Default for HttpTransport {
    fn default() -> Self {
        Self {
            connect_timeout: Duration::from_secs(15),
            io_timeout: Duration::from_secs(20),
            proxy: None,
            user_agent: format!("Tell-Model-Downloader/{}", crate::VERSION),
        }
    }
}

impl HttpTransport {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn with_timeouts(mut self, connect: Duration, io: Duration) -> Self {
        self.connect_timeout = connect;
        self.io_timeout = io;
        self
    }

    pub fn with_proxy(mut self, proxy: impl Into<String>) -> Self {
        let p = proxy.into();
        let p = p.trim().trim_start_matches("http://").trim_end_matches('/').to_string();
        self.proxy = (!p.is_empty()).then_some(p);
        self
    }

    /// Proxy aus `HTTP_PROXY`/`http_proxy` (über `env`, damit testbar)
    pub fn with_env_proxy(self, env: &dyn Fn(&str) -> Option<String>) -> Self {
        match env("HTTP_PROXY").or_else(|| env("http_proxy")).filter(|v| !v.trim().is_empty()) {
            Some(p) => self.with_proxy(p),
            None => self,
        }
    }

    fn connect(&self, host: &str, port: u16) -> Result<TcpStream, FailReason> {
        let addrs: Vec<_> = (host, port).to_socket_addrs().map_err(|e| FailReason::Network(format!("{host}: {}", io_kind(&e))))?.collect();
        let mut last = FailReason::Network(format!("{host}: keine Adresse"));
        for addr in addrs {
            match TcpStream::connect_timeout(&addr, self.connect_timeout) {
                Ok(s) => {
                    s.set_read_timeout(Some(self.io_timeout)).map_err(|e| FailReason::Network(io_kind(&e)))?;
                    s.set_write_timeout(Some(self.io_timeout)).map_err(|e| FailReason::Network(io_kind(&e)))?;
                    let _ = s.set_nodelay(true);
                    return Ok(s);
                }
                Err(e) => last = net_error(&e),
            }
        }
        Err(last)
    }

    fn get_once(&self, url: &url::Url, offset: u64) -> Result<Head, FailReason> {
        if url.scheme() != "http" {
            return Err(FailReason::Unsupported(format!("{}:// braucht den Plattform-Transport (WinHTTP)", url.scheme())));
        }
        let host = url.host_str().ok_or_else(|| FailReason::Unsupported("Adresse ohne Host".into()))?;
        let port = url.port_or_known_default().unwrap_or(80);
        let via_proxy = self.proxy.as_deref();
        let mut stream = match via_proxy {
            Some(proxy) => {
                let (ph, pp) = proxy.rsplit_once(':').ok_or_else(|| FailReason::Unsupported(format!("Proxy ohne Port: {proxy}")))?;
                let pp: u16 = pp.parse().map_err(|_| FailReason::Unsupported(format!("Proxy-Port: {proxy}")))?;
                self.connect(ph.trim_start_matches('[').trim_end_matches(']'), pp)?
            }
            None => self.connect(host, port)?,
        };
        let target = match via_proxy {
            Some(_) => url.as_str().to_string(),
            None => match url.query() {
                Some(q) => format!("{}?{q}", url.path()),
                None => url.path().to_string(),
            },
        };
        let host_header = match url.port() {
            Some(p) => format!("{host}:{p}"),
            None => host.to_string(),
        };
        let mut request = format!(
            "GET {target} HTTP/1.1\r\nHost: {host_header}\r\nUser-Agent: {}\r\nAccept-Encoding: identity\r\nConnection: close\r\n",
            self.user_agent
        );
        if offset > 0 {
            request.push_str(&format!("Range: bytes={offset}-\r\n"));
        }
        request.push_str("\r\n");
        stream.write_all(request.as_bytes()).map_err(|e| net_error(&e))?;
        read_head(stream)
    }
}

impl Transport for HttpTransport {
    fn get(&self, url: &str, offset: u64) -> Result<Response, FailReason> {
        let mut current = url::Url::parse(url).map_err(|e| FailReason::Unsupported(format!("{url}: {e}")))?;
        for _ in 0..=MAX_REDIRECTS {
            let head = self.get_once(&current, offset)?;
            match head.status {
                301 | 302 | 303 | 307 | 308 => {
                    let location = head.header("location").ok_or(FailReason::Http(head.status))?;
                    current = current.join(location).map_err(|e| FailReason::Unsupported(format!("Weiterleitung {location}: {e}")))?;
                }
                200 | 206 => {
                    let length = head.header("content-length").and_then(|v| v.trim().parse().ok());
                    let range_start = head.header("content-range").and_then(content_range_start);
                    let chunked = head.header("transfer-encoding").is_some_and(|v| v.to_ascii_lowercase().contains("chunked"));
                    let body: Box<dyn Read + Send> = if chunked {
                        Box::new(Chunked { inner: head.reader, left: 0, done: false })
                    } else if let Some(n) = length {
                        Box::new(head.reader.take(n))
                    } else {
                        Box::new(head.reader)
                    };
                    return Ok(Response { status: head.status, length: if chunked { None } else { length }, range_start, body });
                }
                code => return Err(FailReason::Http(code)),
            }
        }
        Err(FailReason::Network(format!("mehr als {MAX_REDIRECTS} Weiterleitungen")))
    }
}

struct Head {
    status: u16,
    headers: Vec<(String, String)>,
    reader: BufReader<TcpStream>,
}

impl Head {
    fn header(&self, name: &str) -> Option<&str> {
        self.headers.iter().find(|(k, _)| k.eq_ignore_ascii_case(name)).map(|(_, v)| v.as_str())
    }
}

/// Liest eine Zeile bis einschließlich `\n`, aber nie mehr als `limit` Bytes: eine endlose Zeile ohne `\n` wird zum
/// Fehler `InvalidData`, bevor sie den Speicher füllt. Am Ende des Datenstroms kommt die bis dahin gelesene Zeile zurück.
fn read_line_bounded<R: BufRead>(reader: &mut R, limit: usize) -> io::Result<Vec<u8>> {
    let mut line = Vec::new();
    loop {
        let buf = match reader.fill_buf() {
            Ok(buf) => buf,
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(e) => return Err(e),
        };
        if buf.is_empty() {
            return Ok(line);
        }
        let (take, complete) = match buf.iter().position(|&b| b == b'\n') {
            Some(i) => (i + 1, true),
            None => (buf.len(), false),
        };
        if line.len() + take > limit {
            return Err(io::Error::new(io::ErrorKind::InvalidData, "Zeile zu lang"));
        }
        line.extend_from_slice(&buf[..take]);
        reader.consume(take);
        if complete {
            return Ok(line);
        }
    }
}

fn read_head(stream: TcpStream) -> Result<Head, FailReason> {
    let mut reader = BufReader::new(stream);
    let mut line = String::new();
    let mut read = 0usize;
    let mut next_line = |reader: &mut BufReader<TcpStream>, line: &mut String| -> Result<(), FailReason> {
        let bytes = read_line_bounded(reader, MAX_HEADER_BYTES - read).map_err(|e| match e.kind() {
            io::ErrorKind::InvalidData => FailReason::Network("Antwortkopf zu groß".into()),
            _ => net_error(&e),
        })?;
        if bytes.is_empty() {
            return Err(FailReason::Network("Verbindung vor der Antwort geschlossen".into()));
        }
        read += bytes.len();
        *line = String::from_utf8_lossy(&bytes).into_owned();
        Ok(())
    };
    next_line(&mut reader, &mut line)?;
    let status = line
        .split_whitespace()
        .nth(1)
        .and_then(|s| s.parse::<u16>().ok())
        .filter(|_| line.starts_with("HTTP/1."))
        .ok_or_else(|| FailReason::Network(format!("keine HTTP-Antwort: {:?}", line.trim_end())))?;
    let mut headers = Vec::new();
    loop {
        next_line(&mut reader, &mut line)?;
        let l = line.trim_end_matches(['\r', '\n']);
        if l.is_empty() {
            break;
        }
        if let Some((k, v)) = l.split_once(':') {
            headers.push((k.trim().to_string(), v.trim().to_string()));
        }
    }
    Ok(Head { status, headers, reader })
}

/// `Transfer-Encoding: chunked` (manche Proxys liefern so)
struct Chunked<R> {
    inner: R,
    left: u64,
    done: bool,
}

impl<R: BufRead> Read for Chunked<R> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        if self.done || buf.is_empty() {
            return Ok(0);
        }
        if self.left == 0 {
            let mut line = read_line_bounded(&mut self.inner, MAX_CHUNK_LINE)?;
            if line.trim_ascii().is_empty() {
                // CRLF hinter dem vorigen Stück
                line = read_line_bounded(&mut self.inner, MAX_CHUNK_LINE)?;
            }
            let line = String::from_utf8_lossy(&line);
            let size = line.trim().split(';').next().unwrap_or("").trim();
            self.left = u64::from_str_radix(size, 16).map_err(|_| io::Error::new(io::ErrorKind::InvalidData, "chunked: Größe"))?;
            if self.left == 0 {
                self.done = true;
                return Ok(0);
            }
        }
        let want = buf.len().min(self.left as usize);
        let n = self.inner.read(&mut buf[..want])?;
        if n == 0 {
            return Err(io::Error::new(io::ErrorKind::UnexpectedEof, "chunked: Verbindung mitten im Stück geschlossen"));
        }
        self.left -= n as u64;
        Ok(n)
    }
}

/// Erster Byte-Index aus `Content-Range: bytes <start>-<end>/<total>` (Einheit ohne Rücksicht auf Groß-/Kleinschreibung)
pub fn content_range_start(value: &str) -> Option<u64> {
    let (unit, range) = value.trim().split_once(' ')?;
    if !unit.eq_ignore_ascii_case("bytes") {
        return None;
    }
    range.split('-').next()?.trim().parse().ok()
}

/// WinHTTP-Fehlercode (`GetLastError` nach `WinHttp*`) als [`FailReason`]: Zeitgrenze, Namensauflösung, Verbindung, TLS
/// und Abbruch. Plattformneutral, damit die Zuordnung auf jedem System getestet ist.
pub fn winhttp_fail_reason(code: u32) -> FailReason {
    match code {
        12002 => FailReason::Timeout,
        12007 => FailReason::Network("Server nicht gefunden (DNS oder Proxy)".into()),
        12029..=12031 => FailReason::Network("Netzwerk, Firewall oder Proxy".into()),
        12037 | 12038 | 12044 | 12045 | 12055 | 12057 | 12169 | 12170 | 12175 => {
            FailReason::Network(format!("sichere Verbindung fehlgeschlagen, Zertifikat oder TLS (Windows-Fehler {code})"))
        }
        12017 => FailReason::Network("Verbindung abgebrochen".into()),
        12005 | 12006 => FailReason::Unsupported("ungültige Adresse".into()),
        12156 | 12157 => FailReason::Network("unzulässige Weiterleitung".into()),
        _ => FailReason::Network(format!("Windows-Fehler {code}")),
    }
}

fn io_kind(e: &io::Error) -> String {
    format!("{:?}", e.kind())
}

fn net_error(e: &io::Error) -> FailReason {
    match e.kind() {
        io::ErrorKind::TimedOut | io::ErrorKind::WouldBlock => FailReason::Timeout,
        _ => FailReason::Network(io_kind(e)),
    }
}

// ---------------------------------------------------------------------------------------------------------------------
// Neue Versuche

/// Automatische neue Versuche für vorübergehende Fehler ([`FailReason::retryable`])
#[derive(Clone, Debug)]
pub struct RetryPolicy {
    /// Versuche insgesamt (1 = keiner extra)
    pub attempts: u32,
    /// Wartezeit vor dem 2. Versuch, verdoppelt sich je Versuch
    pub backoff: Duration,
    pub max_backoff: Duration,
}

impl Default for RetryPolicy {
    fn default() -> Self {
        Self { attempts: 4, backoff: Duration::from_secs(2), max_backoff: Duration::from_secs(30) }
    }
}

impl RetryPolicy {
    pub fn none() -> Self {
        Self { attempts: 1, backoff: Duration::ZERO, max_backoff: Duration::ZERO }
    }

    /// Wartezeit nach dem `attempt`-ten Versuch (ab 1)
    pub(crate) fn wait_after(&self, attempt: u32) -> Duration {
        self.backoff.saturating_mul(1 << (attempt - 1).min(16)).min(self.max_backoff)
    }
}

// ---------------------------------------------------------------------------------------------------------------------
// Download-Engine

type Listener = dyn Fn(&State) + Send + Sync;

/// Lädt, prüft und installiert ein Modell. Teilbar über `Arc`: `install` in einem Thread, `cancel`/`state` aus der UI.
pub struct ModelDownloader {
    transport: Arc<dyn Transport>,
    retry: RetryPolicy,
    state: Mutex<State>,
    cancel: AtomicBool,
    running: AtomicBool,
    listener: Option<Box<Listener>>,
}

/// Unterscheidet Abbruch von Fehler innerhalb eines Laufs
enum Stop {
    Cancelled,
    Fail(FailReason),
}

impl From<FailReason> for Stop {
    fn from(r: FailReason) -> Self {
        Stop::Fail(r)
    }
}

impl ModelDownloader {
    pub fn new(transport: Arc<dyn Transport>) -> Self {
        // Hält die Kennung im gelinkten Programm, sobald der Downloader benutzt wird (siehe PACKAGE_MARKER)
        std::hint::black_box(PACKAGE_MARKER);
        Self {
            transport,
            retry: RetryPolicy::default(),
            state: Mutex::new(State::Idle),
            cancel: AtomicBool::new(false),
            running: AtomicBool::new(false),
            listener: None,
        }
    }

    pub fn with_retry(mut self, retry: RetryPolicy) -> Self {
        self.retry = retry;
        self
    }

    /// Wird bei jedem Zustandswechsel aufgerufen (aus dem Download-Thread; kurz halten, z. B. in einen Kanal senden)
    pub fn with_listener(mut self, listener: impl Fn(&State) + Send + Sync + 'static) -> Self {
        self.listener = Some(Box::new(listener));
        self
    }

    pub fn state(&self) -> State {
        self.state.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }

    pub fn is_running(&self) -> bool {
        self.running.load(Ordering::SeqCst)
    }

    /// Bricht einen laufenden Download ab. `install` endet danach spätestens nach einem Lese-Schritt (`io_timeout`).
    pub fn cancel(&self) {
        // Unter derselben Sperre wie der Start in `install`: ein Abbruch geht nie zwischen Start und Zurücksetzen verloren
        let _state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        if self.is_running() {
            self.cancel.store(true, Ordering::SeqCst);
        }
    }

    fn apply(&self, event: Event) {
        let next = {
            let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
            match transition(&state, &event) {
                Ok(next) => {
                    *state = next.clone();
                    next
                }
                // Programmierfehler: im Test laut, im Betrieb fail-closed statt in einem laufenden Zustand zu bleiben
                Err(bad) => {
                    debug_assert!(false, "Modell-Download: unerlaubter Übergang {bad:?}");
                    let failed = State::Failed(FailReason::Interrupted);
                    *state = failed.clone();
                    failed
                }
            }
        };
        if let Some(listener) = &self.listener {
            listener(&next);
        }
    }

    /// Lädt `source` nach `<models_root>/<name>` und gibt den Endzustand zurück: `Ready`, `Failed(..)` oder `Idle` (nach
    /// Abbruch). Läuft schon ein Download, kommt sofort der aktuelle Zustand zurück, ohne einen zweiten zu starten.
    pub fn install(&self, source: &ModelSource, models_root: &Path) -> State {
        {
            // Prüfen, Abbruch zurücksetzen und als laufend markieren in einem Schritt (siehe `cancel`)
            let state = self.state.lock().unwrap_or_else(|e| e.into_inner());
            if self.running.load(Ordering::SeqCst) {
                return state.clone();
            }
            self.cancel.store(false, Ordering::SeqCst);
            self.running.store(true, Ordering::SeqCst);
        }
        // Wächter: egal wie dieser Block endet, es bleibt kein laufender Zustand stehen
        struct Guard<'a>(&'a ModelDownloader);
        impl Drop for Guard<'_> {
            fn drop(&mut self) {
                if self.0.state().is_running() {
                    self.0.apply(Event::Fail(FailReason::Interrupted));
                }
                self.0.running.store(false, Ordering::SeqCst);
            }
        }
        let _guard = Guard(self);

        if let Err(reason) = source.manifest.validate() {
            self.apply(Event::Start { total: 0 });
            self.apply(Event::Fail(reason));
            return self.state();
        }
        let mut attempt = 1;
        loop {
            self.apply(Event::Start { total: source.manifest.total_bytes() });
            match self.run_once(source, models_root) {
                Ok(()) => return self.state(),
                Err(Stop::Cancelled) => {
                    self.apply(Event::Cancel);
                    self.apply(Event::Settled);
                    return self.state();
                }
                Err(Stop::Fail(reason)) => {
                    let again = reason.retryable() && attempt < self.retry.attempts;
                    self.apply(Event::Fail(reason));
                    if !again {
                        return self.state();
                    }
                }
            }
            let wait = self.retry.wait_after(attempt);
            attempt += 1;
            if self.sleep_unless_cancelled(wait) {
                // Abbruch während der Wartezeit: der letzte Fehler bleibt sichtbar, kein neuer Versuch
                return self.state();
            }
        }
    }

    /// `true`, wenn während des Wartens abgebrochen wurde
    fn sleep_unless_cancelled(&self, wait: Duration) -> bool {
        let end = Instant::now() + wait;
        while Instant::now() < end {
            if self.cancel.load(Ordering::SeqCst) {
                return true;
            }
            std::thread::sleep((end - Instant::now()).min(Duration::from_millis(25)));
        }
        self.cancel.load(Ordering::SeqCst)
    }

    fn check_cancel(&self) -> Result<(), Stop> {
        if self.cancel.load(Ordering::SeqCst) {
            Err(Stop::Cancelled)
        } else {
            Ok(())
        }
    }

    fn run_once(&self, source: &ModelSource, models_root: &Path) -> Result<(), Stop> {
        let manifest = &source.manifest;
        let staging = staging_dir(models_root, &manifest.name);
        fs::create_dir_all(&staging).map_err(|e| FailReason::Disk(io_kind(&e)))?;
        // Schon vollständig daliegende Dateien zählen sofort als geladen (Wiederaufnahme nach Abbruch oder Fehler)
        let mut done_before = 0u64;
        for file in &manifest.files {
            self.check_cancel()?;
            let target = staging.join(&file.path);
            let part = part_path(&target);
            let have = fs::metadata(&target).map(|m| m.len()).ok();
            if have == Some(file.size) {
                done_before += file.size;
                self.apply(Event::Progress { done: done_before });
                continue;
            }
            if have.is_some() {
                let _ = fs::remove_file(&target);
            }
            if let Some(parent) = part.parent() {
                fs::create_dir_all(parent).map_err(|e| FailReason::Disk(io_kind(&e)))?;
            }
            self.download_file(source, file, &part, done_before)?;
            rename_with_retry(&part, &target).map_err(|e| FailReason::Disk(io_kind(&e)))?;
            done_before += file.size;
        }
        // Auch wenn die letzte Datei schon vollständig als `.part` dalag: die Anzeige endet bei 100 %
        self.apply(Event::Progress { done: manifest.total_bytes() });
        self.apply(Event::Downloaded);

        // Jede Datei gegen das Manifest; falsche sofort löschen, damit ein neuer Versuch sie neu lädt
        for file in &manifest.files {
            self.check_cancel()?;
            let target = staging.join(&file.path);
            if sha256_file(&target, &self.cancel)? != file.sha256 {
                let _ = fs::remove_file(&target);
                return Err(FailReason::Checksum { file: file.path.clone() }.into());
            }
        }
        self.apply(Event::Verified);
        self.check_cancel()?;

        let manifest_json = serde_json::to_vec_pretty(manifest).map_err(|e| FailReason::Disk(e.to_string()))?;
        fs::write(staging.join(INSTALLED_MARKER), manifest_json).map_err(|e| FailReason::Disk(io_kind(&e)))?;
        swap_into_place(&staging, &models_root.join(&manifest.name))?;
        self.apply(Event::Installed);
        Ok(())
    }

    fn download_file(&self, source: &ModelSource, file: &ModelFile, part: &Path, done_before: u64) -> Result<(), Stop> {
        let mut offset = fs::metadata(part).map(|m| m.len()).unwrap_or(0);
        if offset > file.size {
            fs::remove_file(part).map_err(|e| FailReason::Disk(io_kind(&e)))?;
            offset = 0;
        }
        if offset == file.size {
            return Ok(());
        }
        let url = source.url(file);
        let mut response = match self.transport.get(&url, offset) {
            // Der Server kennt den Anfang nicht (Datei auf dem Server getauscht, Rest kaputt): Rest verwerfen
            Err(FailReason::Http(416)) if offset > 0 => None,
            other => Some(other?),
        };
        // 206 mit anderem Anfang als erbeten passt nicht an den Rest
        if offset > 0 && response.as_ref().is_some_and(|r| r.status == 206 && r.range_start != Some(offset)) {
            response = None;
        }
        let response = match response {
            Some(r) => r,
            None => {
                // Einmal sauber ab Byte 0
                match fs::remove_file(part) {
                    Err(e) if e.kind() != io::ErrorKind::NotFound => return Err(FailReason::Disk(io_kind(&e)).into()),
                    _ => {}
                }
                offset = 0;
                self.transport.get(&url, 0)?
            }
        };
        // 206 nur als Fortsetzung eines vorhandenen Rests; 200 (Server ohne Range-Unterstützung) lädt von vorn
        let resumed = match response.status {
            206 if offset > 0 => true,
            200 => false,
            code => return Err(FailReason::Http(code).into()),
        };
        let mut out = if resumed {
            fs::OpenOptions::new().append(true).open(part)
        } else {
            offset = 0;
            fs::File::create(part)
        }
        .map_err(|e| FailReason::Disk(io_kind(&e)))?;
        let size_error = |got: Option<u64>| FailReason::Size { file: file.path.clone(), expected: file.size, got: got.unwrap_or(u64::MAX) };
        if let Some(len) = response.length {
            let end = offset.checked_add(len);
            if end != Some(file.size) {
                drop(out);
                let _ = fs::remove_file(part);
                return Err(size_error(end).into());
            }
        }
        let mut body = response.body;
        let mut buf = vec![0u8; CHUNK];
        let mut have = offset;
        self.apply(Event::Progress { done: done_before + have });
        loop {
            self.check_cancel()?;
            let n = match body.read(&mut buf) {
                Ok(0) => break,
                Ok(n) => n,
                Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                Err(e) => {
                    // Teil bleibt liegen: der nächste Versuch setzt dort fort
                    let _ = out.flush();
                    return Err(net_error(&e).into());
                }
            };
            let next = have.checked_add(n as u64).filter(|&next| next <= file.size);
            let Some(next) = next else {
                drop(out);
                let _ = fs::remove_file(part);
                return Err(size_error(have.checked_add(n as u64)).into());
            };
            out.write_all(&buf[..n]).map_err(|e| FailReason::Disk(io_kind(&e)))?;
            have = next;
            self.apply(Event::Progress { done: done_before + have });
        }
        out.flush().map_err(|e| FailReason::Disk(io_kind(&e)))?;
        out.sync_all().map_err(|e| FailReason::Disk(io_kind(&e)))?;
        if have != file.size {
            return Err(FailReason::Network(format!("{} endete nach {have} von {} Bytes", file.path, file.size)).into());
        }
        Ok(())
    }
}

/// Verwirft angefangene Downloads (z. B. „Download verwerfen“ in den Einstellungen). Läuft gerade einer, erst `cancel`.
pub fn discard_partial(models_root: &Path, name: &str) -> io::Result<()> {
    match fs::remove_dir_all(staging_dir(models_root, name)) {
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(()),
        other => other,
    }
}

/// Schnelle Prüfung beim Start: Markierung vorhanden, gleiches Manifest, jede Datei in der richtigen Größe.
pub fn is_installed(models_root: &Path, manifest: &ModelManifest) -> bool {
    let dir = models_root.join(&manifest.name);
    let Ok(text) = fs::read_to_string(dir.join(INSTALLED_MARKER)) else { return false };
    let Ok(stored) = serde_json::from_str::<ModelManifest>(&text) else { return false };
    stored == *manifest && manifest.files.iter().all(|f| fs::metadata(dir.join(&f.path)).is_ok_and(|m| m.is_file() && m.len() == f.size))
}

/// Gründliche Prüfung (Hash jeder Datei), z. B. für den Selbsttest. Gibt die erste falsche Datei zurück.
pub fn verify_installed(models_root: &Path, manifest: &ModelManifest) -> Result<(), FailReason> {
    let dir = models_root.join(&manifest.name);
    let never = AtomicBool::new(false);
    for f in &manifest.files {
        let hash = sha256_file(&dir.join(&f.path), &never).map_err(|s| match s {
            Stop::Fail(r) => r,
            Stop::Cancelled => FailReason::Interrupted,
        })?;
        if hash != f.sha256 {
            return Err(FailReason::Checksum { file: f.path.clone() });
        }
    }
    Ok(())
}

pub fn staging_dir(models_root: &Path, name: &str) -> PathBuf {
    models_root.join(format!(".{name}.download"))
}

fn part_path(target: &Path) -> PathBuf {
    let mut name = target.file_name().map(|n| n.to_os_string()).unwrap_or_default();
    name.push(".part");
    target.with_file_name(name)
}

fn sha256_file(path: &Path, cancel: &AtomicBool) -> Result<String, Stop> {
    let mut file = fs::File::open(path).map_err(|e| FailReason::Disk(io_kind(&e)))?;
    let mut hasher = Sha256::new();
    let mut buf = vec![0u8; CHUNK * 4];
    loop {
        if cancel.load(Ordering::SeqCst) {
            return Err(Stop::Cancelled);
        }
        let n = file.read(&mut buf).map_err(|e| FailReason::Disk(io_kind(&e)))?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    Ok(hasher.finalize().iter().map(|b| format!("{b:02x}")).collect())
}

/// Umbenennen mit kurzen neuen Versuchen: Virenscanner (Windows Defender) und Indexdienst halten frisch geschriebene
/// Dateien oft für einige Millisekunden offen, dann scheitert `rename` mit `PermissionDenied`.
fn rename_with_retry(from: &Path, to: &Path) -> io::Result<()> {
    let mut wait = Duration::from_millis(50);
    for _ in 0..5 {
        match fs::rename(from, to) {
            Err(e) if e.kind() == io::ErrorKind::PermissionDenied => {
                std::thread::sleep(wait);
                wait *= 2;
            }
            other => return other,
        }
    }
    fs::rename(from, to)
}

/// Löscht `.part`-Reste in `dir` und allen Unterordnern
fn remove_part_files(dir: &Path) -> Result<(), FailReason> {
    for entry in fs::read_dir(dir).map_err(|e| FailReason::Disk(io_kind(&e)))?.flatten() {
        let Ok(kind) = entry.file_type() else { continue };
        if kind.is_dir() {
            remove_part_files(&entry.path())?;
        } else if entry.file_name().to_string_lossy().to_ascii_lowercase().ends_with(".part") {
            let _ = fs::remove_file(entry.path());
        }
    }
    Ok(())
}

/// Bereitstellung → Ziel in einem Umbenennen. Ein altes Ziel (unvollständig oder ältere Fassung) wird vorher beiseite
/// gelegt und erst nach Erfolg gelöscht; scheitert das Umbenennen, kommt es zurück.
fn swap_into_place(staging: &Path, target: &Path) -> Result<(), FailReason> {
    // Nur die Dateien des Manifests und die Markierung wandern mit; liegengebliebene `.part`-Reste nicht
    remove_part_files(staging)?;
    let old = target.with_file_name(format!(
        ".{}.old-{}",
        target.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default(),
        std::process::id()
    ));
    // Auch ein kaputter Verweis an dieser Stelle zählt als altes Ziel und wird beiseitegelegt
    let had_old = fs::symlink_metadata(target).is_ok();
    if had_old {
        let _ = fs::remove_dir_all(&old);
        rename_with_retry(target, &old).map_err(|e| FailReason::Disk(format!("altes Modell: {}", io_kind(&e))))?;
    }
    if let Err(e) = rename_with_retry(staging, target) {
        if had_old {
            let _ = rename_with_retry(&old, target);
        }
        return Err(FailReason::Disk(format!("Umbenennen: {}", io_kind(&e))));
    }
    if had_old {
        let _ = fs::remove_dir_all(&old);
    }
    Ok(())
}

// ---------------------------------------------------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;

    fn file(path: &str) -> ModelFile {
        ModelFile { path: path.into(), size: 1, sha256: "a".repeat(64), url: None }
    }

    #[test]
    fn manifest_rejects_paths_outside_the_model_folder() {
        for bad in ["../evil.onnx", "a/../../b", "C:evil", "a\\b", "/abs", "", ".", "x.", "CON", "nul.txt", "sub/Com1.onnx", "lpt9", "encoder.onnx.part", "x.PART"] {
            let m = ModelManifest { name: "m".into(), files: vec![file(bad)] };
            assert!(matches!(m.validate(), Err(FailReason::Manifest(_))), "{bad:?} muss abgelehnt werden");
        }
        let ok = ModelManifest { name: "parakeet-tdt-0.6b-v3-int8".into(), files: vec![file("encoder.int8.onnx"), file("test_wavs/de.wav")] };
        assert!(ok.validate().is_ok());
        let dup = ModelManifest { name: "m".into(), files: vec![file("a"), file("A")] };
        assert!(dup.validate().is_err());
        let hash = ModelManifest { name: "m".into(), files: vec![ModelFile { sha256: "A".repeat(64), ..file("a") }] };
        assert!(hash.validate().is_err());
        assert!(ModelManifest::parse("{}").is_err());
        assert!(ModelManifest { name: "..".into(), files: vec![file("a")] }.validate().is_err());
        assert!(ModelManifest { name: "aux".into(), files: vec![file("a")] }.validate().is_err());
        // Ähnliche, aber erlaubte Namen
        let near = ModelManifest { name: "m".into(), files: vec![file("console.txt"), file("com10"), file("parts.txt")] };
        assert!(near.validate().is_ok());
        // Gesamtgröße über u64 wird abgelehnt statt überzulaufen
        let huge = ModelManifest {
            name: "m".into(),
            files: vec![ModelFile { size: u64::MAX, ..file("a") }, ModelFile { size: 1, ..file("b") }],
        };
        assert!(huge.validate().is_err());
        assert_eq!(huge.total_bytes(), u64::MAX);
    }

    #[test]
    fn bounded_lines_stop_before_memory_fills() {
        let mut ok = io::Cursor::new(b"abc\r\nrest".to_vec());
        assert_eq!(read_line_bounded(&mut ok, 5).unwrap(), b"abc\r\n");
        assert_eq!(read_line_bounded(&mut ok, 5).unwrap(), b"rest");
        assert_eq!(read_line_bounded(&mut ok, 5).unwrap(), b"");
        let mut long = io::BufReader::with_capacity(4, io::repeat(b'a'));
        assert_eq!(read_line_bounded(&mut long, 100).unwrap_err().kind(), io::ErrorKind::InvalidData);
        let mut chunked = Chunked { inner: io::BufReader::new(io::repeat(b'0')), left: 0, done: false };
        assert_eq!(chunked.read(&mut [0u8; 16]).unwrap_err().kind(), io::ErrorKind::InvalidData);
    }

    #[test]
    fn env_proxy_is_picked_up() {
        let t = HttpTransport::new().with_env_proxy(&|k| (k == "http_proxy").then(|| "http://10.0.0.1:3128/".to_string()));
        assert_eq!(t.proxy.as_deref(), Some("10.0.0.1:3128"));
        assert!(HttpTransport::new().with_env_proxy(&|_| Some("  ".into())).proxy.is_none());
    }

    #[test]
    fn https_needs_the_platform_transport() {
        let r = HttpTransport::new().get("https://usetell.app/models/x", 0);
        assert!(matches!(r, Err(FailReason::Unsupported(_))));
    }

    #[test]
    fn state_json_for_the_ui() {
        assert_eq!(State::Downloading { done: 50, total: 200 }.to_json()["percent"], 25);
        assert_eq!(State::Failed(FailReason::Timeout).to_json()["retryable"], true);
        assert_eq!(State::Failed(FailReason::Http(404)).to_json()["retryable"], false);
        assert_eq!(State::Idle.to_json()["state"], "idle");
    }

    // --- Modellbasierte Prüfung der Zustandsmaschine ------------------------------------------------------------------

    /// Kleiner deterministischer Zufall (xorshift64*), damit jeder Lauf dieselben Folgen prüft
    struct Rng(u64);
    impl Rng {
        fn next(&mut self) -> u64 {
            self.0 ^= self.0 >> 12;
            self.0 ^= self.0 << 25;
            self.0 ^= self.0 >> 27;
            self.0.wrapping_mul(0x2545_F491_4F6C_DD1D)
        }
        fn below(&mut self, n: u64) -> u64 {
            self.next() % n
        }
    }

    fn random_event(rng: &mut Rng, state: &State) -> Event {
        let total = 1000;
        let done = match state {
            State::Downloading { done, .. } => *done,
            _ => 0,
        };
        match rng.below(9) {
            0 => Event::Start { total },
            // Auch Rückschritte und Überläufe anbieten: die Maschine muss sie ablehnen
            1 => Event::Progress { done: done.saturating_add(rng.below(400)).saturating_sub(rng.below(100)) },
            2 => Event::Downloaded,
            3 => Event::Verified,
            4 => Event::Installed,
            5 => Event::Fail(FailReason::Timeout),
            6 => Event::Cancel,
            7 => Event::Settled,
            _ => Event::Progress { done: total + 1 },
        }
    }

    /// Invarianten über eine Folge von Zuständen. Gibt die erste Verletzung zurück.
    fn check_invariants(t: fn(&State, &Event) -> Result<State, InvalidTransition>, seed: u64, steps: usize) -> Result<(), String> {
        let mut rng = Rng(seed);
        let mut state = State::Idle;
        let mut prev = State::Idle;
        let mut verified_since_start = false;
        for step in 0..steps {
            let event = random_event(&mut rng, &state);
            let Ok(next) = t(&state, &event) else { continue };
            // I1: Fortschritt nie rückwärts innerhalb eines Laufs und nie über die Gesamtgröße
            if let State::Downloading { done, total } = next {
                if done > total {
                    return Err(format!("Schritt {step}: done {done} > total {total}"));
                }
                if let State::Downloading { done: before, .. } = state {
                    if done < before {
                        return Err(format!("Schritt {step}: Fortschritt rückwärts {before} → {done}"));
                    }
                }
            }
            if matches!(next, State::Downloading { done: 0, .. }) && !matches!(state, State::Downloading { .. }) {
                verified_since_start = false;
            }
            if next == State::Installing {
                verified_since_start = true;
            }
            // I2: Installiert wird nur, was vorher geprüft wurde (Ready nur über Verifying → Installing)
            if next == State::Ready && state != State::Ready && !(state == State::Installing && verified_since_start) {
                return Err(format!("Schritt {step}: Ready ohne Prüfung aus {state:?}"));
            }
            if next == State::Installing && state != State::Verifying {
                return Err(format!("Schritt {step}: Installing aus {state:?} statt aus Verifying"));
            }
            // I3: Cancelled ist nur ein Durchgang: einziger Ausgang ist Settled → Idle
            if prev == State::Cancelled && state == State::Cancelled && next != State::Idle {
                return Err(format!("Schritt {step}: Cancelled → {next:?}"));
            }
            prev = state;
            state = next;
        }
        Ok(())
    }

    /// I4: kein laufender Zustand ohne Ausgang; Cancel und Fail führen aus jedem laufenden Zustand heraus
    fn every_running_state_can_leave(t: fn(&State, &Event) -> Result<State, InvalidTransition>) -> Result<(), String> {
        for s in [State::Downloading { done: 3, total: 9 }, State::Verifying, State::Installing] {
            if !matches!(t(&s, &Event::Cancel), Ok(State::Cancelled)) {
                return Err(format!("{s:?} hat keinen Abbruch"));
            }
            if !matches!(t(&s, &Event::Fail(FailReason::Timeout)), Ok(State::Failed(_))) {
                return Err(format!("{s:?} kann nicht scheitern"));
            }
        }
        if t(&State::Cancelled, &Event::Settled) != Ok(State::Idle) {
            return Err("Cancelled kehrt nicht nach Idle zurück".into());
        }
        Ok(())
    }

    #[test]
    fn mbt_invariants_hold_for_the_real_machine() {
        for seed in 1..=400u64 {
            check_invariants(transition, seed * 0x9E37_79B9, 300).unwrap();
        }
        every_running_state_can_leave(transition).unwrap();
        // Der glückliche Weg ist erreichbar
        let mut s = State::Idle;
        for e in [Event::Start { total: 10 }, Event::Progress { done: 10 }, Event::Downloaded, Event::Verified, Event::Installed] {
            s = transition(&s, &e).unwrap();
        }
        assert_eq!(s, State::Ready);
    }

    /// RED→GREEN-Mutationsbeweis: dieselben Prüfungen finden eingebaute Fehler. Ohne diese Erkennung wären die Invarianten
    /// oben nur Dekoration.
    #[test]
    fn mbt_catches_mutants() {
        // Mutant A: installiert direkt nach dem Download, ohne Prüfung
        fn skip_verify(s: &State, e: &Event) -> Result<State, InvalidTransition> {
            if matches!((s, e), (State::Downloading { .. }, Event::Downloaded)) {
                return Ok(State::Installing);
            }
            transition(s, e)
        }
        // Mutant B: Verifying kann nicht abgebrochen werden (hängender Zustand)
        fn stuck_verify(s: &State, e: &Event) -> Result<State, InvalidTransition> {
            if *s == State::Verifying && *e == Event::Cancel {
                return Err(InvalidTransition { from: s.clone(), event: e.clone() });
            }
            transition(s, e)
        }
        // Mutant C: Fortschritt ohne Grenze
        fn unbounded_progress(s: &State, e: &Event) -> Result<State, InvalidTransition> {
            if let (State::Downloading { total, .. }, Event::Progress { done }) = (s, e) {
                return Ok(State::Downloading { done: *done, total: *total });
            }
            transition(s, e)
        }
        let found = |t: fn(&State, &Event) -> Result<State, InvalidTransition>| {
            every_running_state_can_leave(t).is_err() || (1..=400u64).any(|seed| check_invariants(t, seed * 0x9E37_79B9, 300).is_err())
        };
        assert!(found(skip_verify), "Mutant A (ohne Prüfung) wurde nicht erkannt");
        assert!(found(stuck_verify), "Mutant B (hängt in Verifying) wurde nicht erkannt");
        assert!(found(unbounded_progress), "Mutant C (Fortschritt > 100 %) wurde nicht erkannt");
        assert!(!found(transition), "die echte Maschine darf nicht auffallen");
    }

    #[test]
    fn invalid_transitions_are_rejected() {
        assert!(transition(&State::Idle, &Event::Installed).is_err());
        assert!(transition(&State::Idle, &Event::Cancel).is_err());
        assert!(transition(&State::Verifying, &Event::Start { total: 1 }).is_err());
        assert!(transition(&State::Downloading { done: 5, total: 9 }, &Event::Progress { done: 4 }).is_err());
        assert!(transition(&State::Cancelled, &Event::Start { total: 1 }).is_err());
    }

    #[test]
    fn winhttp_errors_map_to_retry_decisions_and_german_text() {
        assert_eq!(winhttp_fail_reason(12002), FailReason::Timeout);
        for code in [12007, 12029, 12030, 12031, 12017, 12175, 12999] {
            assert!(winhttp_fail_reason(code).retryable(), "{code} soll erneut versucht werden");
        }
        assert!(!winhttp_fail_reason(12005).retryable(), "ungültige Adresse bleibt ungültig");
        assert!(winhttp_fail_reason(12175).message().contains("Zertifikat"));
        assert!(winhttp_fail_reason(12999).message().contains("Windows-Fehler 12999"));
        assert_eq!(content_range_start(" bytes 1024-2047/4096"), Some(1024));
        assert_eq!(content_range_start("bytes */4096"), None);
        assert_eq!(content_range_start("Bytes 1024-2047/4096"), Some(1024), "Einheit ist nicht groß-/kleinschreibungsabhängig");
        assert_eq!(content_range_start("BYTES  2048-4095/4096"), Some(2048));
        assert_eq!(content_range_start("items 1024-2047/4096"), None);
        assert_eq!(content_range_start("bytes1024-2047/4096"), None);
    }
}
