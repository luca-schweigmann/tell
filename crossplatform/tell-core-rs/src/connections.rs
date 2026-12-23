//! Explicit projection of the desktop meeting journal for both Rust transports.
use crate::meeting::{self, Lifecycle, Phase};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    collections::HashSet,
    fs, io,
    path::{Path, PathBuf},
};

#[derive(Debug)]
pub struct RpcError(pub u16, pub String);
type RpcResult = Result<Value, RpcError>;
impl RpcError {
    fn bad(message: &str) -> Self {
        Self(400, message.into())
    }
}

#[derive(Deserialize)]
struct Grants {
    #[serde(rename = "sharedMeetings", alias = "shared_meetings")]
    meetings: Vec<String>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Attendee {
    pub name: String,
    pub email: Option<String>,
    pub company: Option<String>,
    pub role: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct AgentNote {
    pub id: String,
    pub agent_id: String,
    pub template_id: Option<String>,
    pub title: String,
    pub markdown: String,
    #[serde(default)]
    pub segment_refs: Vec<String>,
    pub updated_at: String,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct MeetingMetadata {
    pub attendees: Vec<Attendee>,
    pub calendar_event_title: Option<String>,
    pub calendar_event_id: Option<String>,
    pub recurring_series_id: Option<String>,
    pub folders: Vec<String>,
    pub tags: Vec<String>,
    pub agent_notes: Vec<AgentNote>,
    pub source: Option<String>,
    pub external_source_id: Option<String>,
}

#[derive(Deserialize)]
struct Record {
    #[serde(flatten)]
    metadata: MeetingMetadata,
    id: String,
    title: String,
    privacy: String,
    sync_profile: Option<String>,
    started: f64,
    #[serde(default)]
    duration_sec: f64,
    #[serde(default)]
    finished: bool,
    lifecycle: Option<Lifecycle>,
    #[serde(default)]
    segments: Vec<Segment>,
    #[serde(default)]
    markers: Vec<Marker>,
    #[serde(default)]
    notes: Vec<Note>,
}

#[derive(Deserialize, Serialize)]
struct Segment {
    segment_id: Option<String>,
    ts_sec: f64,
    end_sec: Option<f64>,
    speaker: String,
    text: String,
}
#[derive(Deserialize, Serialize)]
struct Marker {
    ts_sec: f64,
    text: String,
}
#[derive(Deserialize, Serialize)]
struct Note {
    id: String,
    text: String,
    anchor_sec: f64,
}

fn header(m: &Record) -> Value {
    json!({"id":m.id,"title":m.title,"source":m.metadata.source,"privacy":m.privacy,"folders":m.metadata.folders,"tags":m.metadata.tags,"started":m.started,"duration_sec":m.duration_sec,
        "finished":m.finished,"phase":m.lifecycle.as_ref().map(|s|s.phase),
        "ready_at_ms":m.lifecycle.as_ref().filter(|s|s.phase==Phase::Ready).map(|s|s.changed_at_ms)})
}

pub struct Connections<'a> {
    home: &'a Path,
}

impl<'a> Connections<'a> {
    pub fn new(home: &'a Path) -> Self {
        Self { home }
    }

    pub fn shared_ids(&self) -> Vec<String> {
        self.shared().into_iter().map(|m| m.id).collect()
    }

    fn shared(&self) -> Vec<Record> {
        let grants = fs::read(self.home.join("mcp-access.json"))
            .ok()
            .and_then(|b| serde_json::from_slice::<Value>(&b).ok())
            .filter(Value::is_object)
            .and_then(|v| serde_json::from_value::<Grants>(v).ok());
        let Some(grants) = grants else { return vec![] };
        let mut seen = HashSet::new();
        let mut records: Vec<Record> = grants
            .meetings
            .iter()
            .filter(|id| seen.insert(id.as_str()))
            .filter_map(|id| {
                if !meeting::valid_id(id) {
                    return None;
                }
                let bytes =
                    fs::read(self.home.join("data/meetings").join(format!("{id}.json"))).ok()?;
                if bytes.iter().find(|c| !c.is_ascii_whitespace()) != Some(&b'{') {
                    return None;
                }
                let mut m: Record = serde_json::from_slice(&bytes).ok()?;
                if m.metadata.source.is_none() {
                    let source = if m.metadata.external_source_id.is_some() {
                        "import"
                    } else {
                        "capture"
                    };
                    m.metadata.source = Some(source.into());
                }
                for (index, segment) in m.segments.iter_mut().enumerate() {
                    segment
                        .segment_id
                        .get_or_insert_with(|| format!("s{:03}", index + 1));
                }
                (m.id == *id && meeting::exportable(&m.privacy, m.sync_profile.as_deref()))
                    .then_some(m)
            })
            .collect();
        records.sort_by(|a, b| b.started.total_cmp(&a.started));
        records
    }

    fn add_marker(&self, id: &str, marker: Marker) -> RpcResult {
        let dir = self.home.join("data/meetings");
        let conflict = |_| RpcError(409, "Marker konnte nicht gespeichert werden.".into());
        let file = fs::OpenOptions::new()
            .create(true)
            .truncate(false)
            .write(true)
            .open(dir.join(".write.lock"))
            .map_err(conflict)?;
        file.lock().map_err(conflict)?;
        let m = self
            .shared()
            .into_iter()
            .find(|m| m.id == id)
            .ok_or_else(missing)?;
        if !m.finished {
            return Err(RpcError(409, "Meeting läuft noch.".into()));
        }
        if marker.ts_sec > m.duration_sec {
            return Err(RpcError::bad("Zeit liegt nach dem Meetingende."));
        }
        let path = dir.join(format!("{id}.json"));
        let mut record: Value =
            serde_json::from_slice(&fs::read(&path).map_err(conflict)?).map_err(|_| missing())?;
        if record.get("markers").is_none() {
            record["markers"] = json!([]);
        }
        let markers = record["markers"].as_array_mut().ok_or_else(missing)?;
        let value = json!(marker);
        if !markers.contains(&value) {
            markers.push(value);
            crate::fsutil::write_atomic(
                &path,
                &serde_json::to_vec_pretty(&record).map_err(|_| missing())?,
            )
            .map_err(conflict)?;
        }
        Ok(json!({"ok":true}))
    }
}

pub fn webhooks_enabled(home: &Path) -> bool {
    use crate::webhooks;
    webhooks::Config::load(home).is_some_and(|c| {
        c.endpoints.iter().any(|e| {
            e.enabled
                && !e.events.is_empty()
                && webhooks::parse_url(&e.url).is_ok()
                && webhooks::load_secret(home, &e.secret_ref).is_ok()
        })
    })
}

pub fn token_matches(expected: &str, presented: Option<&str>) -> bool {
    use subtle::ConstantTimeEq;
    presented.is_some_and(|token| bool::from(expected.as_bytes().ct_eq(token.as_bytes())))
}

// MARK: Versiegelte Geheimnisse (Windows: DPAPI)

/// Kopf jeder versiegelten Datei: `TELLSEAL1\n<verfahren>\n<bytes des verfahrens>`. Ohne diesen Kopf ist eine Datei ein
/// Altbestand im Klartext und wird beim ersten Lesen versiegelt (Migration ohne Datenverlust).
pub const SEAL_MAGIC: &[u8] = b"TELLSEAL1\n";

/// Schützt Geheimnisse auf der Platte. Windows setzt beim Start DPAPI (`CurrentUser`) ein, Linux behält `Plain` (0600).
pub trait Sealer: Send + Sync {
    /// Kurzer Name des Verfahrens im Dateikopf, z. B. `dpapi`. `plain` schreibt ohne Kopf.
    fn scheme(&self) -> &'static str;
    fn protect(&self, plain: &[u8]) -> io::Result<Vec<u8>>;
    fn unprotect(&self, sealed: &[u8]) -> io::Result<Vec<u8>>;
}

/// Kein Schutz über die Dateirechte hinaus (bisheriges Verhalten unter Linux)
pub struct Plain;
impl Sealer for Plain {
    fn scheme(&self) -> &'static str {
        "plain"
    }
    fn protect(&self, plain: &[u8]) -> io::Result<Vec<u8>> {
        Ok(plain.to_vec())
    }
    fn unprotect(&self, sealed: &[u8]) -> io::Result<Vec<u8>> {
        Ok(sealed.to_vec())
    }
}

static SEALER: std::sync::OnceLock<&'static dyn Sealer> = std::sync::OnceLock::new();

/// Einmal je Prozess, so früh wie möglich. Ein zweiter Aufruf ändert nichts.
pub fn install_sealer(sealer: &'static dyn Sealer) {
    let _ = SEALER.set(sealer);
}

pub fn sealer() -> &'static dyn Sealer {
    SEALER.get().copied().unwrap_or(&Plain)
}

/// Bytes für die Platte: mit Kopf und Verfahren, bei `plain` unverändert
pub fn seal(sealer: &dyn Sealer, plain: &[u8]) -> io::Result<Vec<u8>> {
    if sealer.scheme() == "plain" {
        return Ok(plain.to_vec());
    }
    let mut out = SEAL_MAGIC.to_vec();
    out.extend_from_slice(sealer.scheme().as_bytes());
    out.push(b'\n');
    out.extend(sealer.protect(plain)?);
    Ok(out)
}

/// Inhalt einer Datei von der Platte
#[derive(Debug, PartialEq, Eq)]
pub enum Opened {
    /// war versiegelt
    Sealed(Vec<u8>),
    /// Altbestand im Klartext
    Plain(Vec<u8>),
}

/// Fremdes Verfahren oder Entschlüsselung scheitert (anderes Konto, beschädigt): Fehler, nie die rohen Bytes
pub fn unseal(sealer: &dyn Sealer, bytes: &[u8]) -> io::Result<Opened> {
    let Some(rest) = bytes.strip_prefix(SEAL_MAGIC) else {
        return Ok(Opened::Plain(bytes.to_vec()));
    };
    let (scheme, body) = rest
        .iter()
        .position(|b| *b == b'\n')
        .map(|i| (&rest[..i], &rest[i + 1..]))
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, "Versiegelung beschädigt"))?;
    if scheme != sealer.scheme().as_bytes() {
        return Err(io::Error::new(io::ErrorKind::PermissionDenied, "Versiegelung dieses Systems fehlt"));
    }
    Ok(Opened::Sealed(sealer.unprotect(body)?))
}

/// Geheimnis lesen. Liegt es noch im Klartext und schützt dieses System, wird es sofort versiegelt zurückgeschrieben.
/// `Ok(None)`: Datei fehlt.
pub fn read_secret(sealer: &dyn Sealer, path: &Path) -> io::Result<Option<Vec<u8>>> {
    let bytes = match fs::read(path) {
        Ok(b) => b,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(e),
    };
    match unseal(sealer, &bytes)? {
        Opened::Sealed(plain) => Ok(Some(plain)),
        Opened::Plain(plain) => {
            if sealer.scheme() != "plain" {
                write_secret(sealer, path, &plain)?;
            }
            Ok(Some(plain))
        }
    }
}

/// Geheimnis atomar schreiben (0600 auf Unix), versiegelt, wenn dieses System schützt
pub fn write_secret(sealer: &dyn Sealer, path: &Path, plain: &[u8]) -> io::Result<()> {
    if let Some(dir) = path.parent() {
        crate::fsutil::ensure_private_dir(dir)?;
    }
    crate::fsutil::write_atomic(path, &seal(sealer, plain)?)
}

// MARK: Scopes und Tokens

/// Rechte eines Tokens (`contract/open-interfaces-v1.md`). `read:history`, `read:words` und `write:words` sind Aliase.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum Scope {
    ReadMeetings,
    WriteMeetings,
    WriteMarkers,
    ReadDictations,
    ReadVocabulary,
    WriteVocabulary,
    ReadClips,
    Mcp,
}

impl Scope {
    pub const ALL: [Scope; 8] = [
        Scope::ReadMeetings,
        Scope::WriteMeetings,
        Scope::WriteMarkers,
        Scope::ReadDictations,
        Scope::ReadVocabulary,
        Scope::WriteVocabulary,
        Scope::ReadClips,
        Scope::Mcp,
    ];

    pub fn as_str(self) -> &'static str {
        match self {
            Scope::ReadMeetings => "read:meetings",
            Scope::WriteMeetings => "write:meetings",
            Scope::WriteMarkers => "write:markers",
            Scope::ReadDictations => "read:dictations",
            Scope::ReadVocabulary => "read:vocabulary",
            Scope::WriteVocabulary => "write:vocabulary",
            Scope::ReadClips => "read:clips",
            Scope::Mcp => "mcp",
        }
    }

    pub fn parse(raw: &str) -> Option<Scope> {
        let name = match raw.trim() {
            "read:history" => "read:dictations",
            "read:words" => "read:vocabulary",
            "write:words" => "write:vocabulary",
            other => other,
        };
        Scope::ALL.into_iter().find(|s| s.as_str() == name)
    }
}

/// Angemeldetes Token. Trägt nie das Geheimnis.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Identity {
    pub token_id: String,
    pub agent_id: Option<String>,
    pub scopes: std::collections::BTreeSet<Scope>,
}

impl Identity {
    pub fn allows(&self, scope: Scope) -> bool {
        self.scopes.contains(&scope)
    }
    pub fn scope_names(&self) -> Vec<&'static str> {
        self.scopes.iter().map(|s| s.as_str()).collect()
    }
}

/// Gespeicherter Eintrag: nur Prüfwert (HMAC mit dem Token-Geheimnis als Schlüssel), nie das Token
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct TokenEntry {
    pub id: String,
    pub name: String,
    pub prefix: String,
    pub scopes: Vec<String>,
    #[serde(default)]
    pub agent_id: Option<String>,
    pub created: u64,
    verifier: String,
}

impl TokenEntry {
    /// Für die Oberfläche: Metadaten und Präfix, nie Geheimnis oder Prüfwert
    pub fn public(&self) -> Value {
        json!({"id":self.id,"name":self.name,"prefix":self.prefix,"scopes":self.scopes,"agentId":self.agent_id,"created":self.created})
    }
    fn scope_set(&self) -> Option<std::collections::BTreeSet<Scope>> {
        let set: Option<std::collections::BTreeSet<Scope>> = self.scopes.iter().map(|s| Scope::parse(s)).collect();
        set.filter(|s| !s.is_empty())
    }
}

#[derive(Default, Serialize, Deserialize)]
struct TokenFile {
    schema: u32,
    tokens: Vec<TokenEntry>,
}

#[derive(Debug, PartialEq, Eq)]
pub enum TokenError {
    Invalid(&'static str),
    Missing,
    Io(String),
}

impl std::fmt::Display for TokenError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            TokenError::Invalid(m) => f.write_str(m),
            TokenError::Missing => f.write_str("Token nicht gefunden."),
            TokenError::Io(m) => f.write_str(m),
        }
    }
}

pub const TOKEN_DIR: &str = "agent-api";
pub const TOKEN_FILE: &str = "tokens.json";
/// Alte Einzel-Token-Datei (Klartext). Wird beim ersten Laden in den Speicher übernommen und dann entfernt.
pub const LEGACY_TOKEN_FILE: &str = "agent-api.token";
pub const PRIVACY_LOCK_FILE: &str = "privacy-lock";
const LEGACY_ID: &str = "legacy";
const MAX_TOKENS: usize = 64;

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn verifier_message(id: &str, scopes: &std::collections::BTreeSet<Scope>, agent_id: Option<&str>) -> Vec<u8> {
    let mut m = std::iter::once(id.to_string()).chain(scopes.iter().map(|s| s.as_str().to_string())).collect::<Vec<_>>().join(",");
    if let Some(a) = agent_id {
        m.push('\0');
        m.push_str(a);
    }
    m.into_bytes()
}

fn verifier(secret: &str, id: &str, scopes: &std::collections::BTreeSet<Scope>, agent_id: Option<&str>) -> String {
    hex(&crate::webhooks::hmac_sha256(secret.as_bytes(), &verifier_message(id, scopes, agent_id)))
}

/// Mehrere Tokens mit Scopes unter `<home>/agent-api/tokens.json`, versiegelt mit [`sealer`]. Jede Anfrage liest frisch:
/// ein Widerruf gilt sofort.
pub struct TokenStore<'a> {
    home: &'a Path,
    sealer: &'a dyn Sealer,
}

impl<'a> TokenStore<'a> {
    pub fn new(home: &'a Path) -> Self {
        Self { home, sealer: sealer() }
    }
    pub fn with_sealer(home: &'a Path, sealer: &'a dyn Sealer) -> Self {
        Self { home, sealer }
    }
    pub fn path(&self) -> PathBuf {
        self.home.join(TOKEN_DIR).join(TOKEN_FILE)
    }

    /// Fehlt der Speicher: leer. Kaputt oder nicht entschlüsselbar: Fehler (nie ein leerer Speicher, der Daten überschreibt).
    fn load(&self) -> Result<TokenFile, TokenError> {
        let io = |e: io::Error| TokenError::Io(e.to_string());
        let mut file = match read_secret(self.sealer, &self.path()).map_err(io)? {
            Some(bytes) => serde_json::from_slice::<TokenFile>(&bytes).map_err(|_| TokenError::Io("Token-Speicher ist beschädigt.".into()))?,
            None => TokenFile { schema: 1, tokens: vec![] },
        };
        // Altes Einzel-Token übernehmen: gleiche Rechte wie bisher (Meetings lesen, Marker setzen), Klartext danach entfernen
        let legacy = self.home.join(LEGACY_TOKEN_FILE);
        if let Some(token) = legacy_token(&legacy) {
            if !file.tokens.iter().any(|t| t.id == LEGACY_ID) {
                let scopes = [Scope::ReadMeetings, Scope::WriteMarkers].into_iter().collect();
                file.tokens.push(TokenEntry {
                    id: LEGACY_ID.into(),
                    name: "Bisheriges API-Token".into(),
                    prefix: format!("{}…", &token[..6]),
                    scopes: [Scope::ReadMeetings, Scope::WriteMarkers].iter().map(|s| s.as_str().to_string()).collect(),
                    agent_id: None,
                    created: now_secs(),
                    verifier: verifier(&token, LEGACY_ID, &scopes, None),
                });
            }
            self.save(&file)?;
            fs::remove_file(&legacy).map_err(io)?;
        }
        Ok(file)
    }

    fn save(&self, file: &TokenFile) -> Result<(), TokenError> {
        let bytes = serde_json::to_vec(file).map_err(|e| TokenError::Io(e.to_string()))?;
        write_secret(self.sealer, &self.path(), &bytes).map_err(|e| TokenError::Io(e.to_string()))
    }

    /// Neues Token. `id` (8 Byte) und `secret` (32 Byte) kommen aus dem Zufall des Aufrufers. Rückgabe: Klartext-Token,
    /// genau einmal, und der öffentliche Eintrag.
    pub fn create(&self, name: &str, scopes: &[Scope], agent_id: Option<&str>, id: [u8; 8], secret: [u8; 32]) -> Result<(String, TokenEntry), TokenError> {
        let name = name.trim();
        if name.is_empty() || name.chars().count() > 64 || name.chars().any(char::is_control) {
            return Err(TokenError::Invalid("Name: 1 bis 64 Zeichen."));
        }
        let scopes: std::collections::BTreeSet<Scope> = scopes.iter().copied().collect();
        if scopes.is_empty() {
            return Err(TokenError::Invalid("Mindestens ein Scope ist nötig."));
        }
        let agent_id = agent_id.map(str::trim).filter(|a| !a.is_empty());
        if agent_id.is_some_and(|a| a.len() > 128 || a.chars().any(char::is_control)) {
            return Err(TokenError::Invalid("Agent-Kennung ungültig."));
        }
        let mut file = self.load()?;
        if file.tokens.len() >= MAX_TOKENS {
            return Err(TokenError::Invalid("Zu viele Tokens. Widerrufe zuerst ein altes."));
        }
        let id = hex(&id);
        if file.tokens.iter().any(|t| t.id == id) {
            return Err(TokenError::Invalid("Token-ID schon vergeben."));
        }
        let secret = hex(&secret);
        let token = format!("tell_{id}.{secret}");
        let entry = TokenEntry {
            id: id.clone(),
            name: name.into(),
            prefix: format!("tell_{}…", &id[..8]),
            scopes: scopes.iter().map(|s| s.as_str().to_string()).collect(),
            agent_id: agent_id.map(str::to_string),
            created: now_secs(),
            verifier: verifier(&secret, &id, &scopes, agent_id),
        };
        file.schema = 1;
        file.tokens.push(entry.clone());
        self.save(&file)?;
        Ok((token, entry))
    }

    pub fn list(&self) -> Result<Vec<TokenEntry>, TokenError> {
        Ok(self.load()?.tokens)
    }

    pub fn revoke(&self, id: &str) -> Result<(), TokenError> {
        let mut file = self.load()?;
        let before = file.tokens.len();
        file.tokens.retain(|t| t.id != id);
        if file.tokens.len() == before {
            return Err(TokenError::Missing);
        }
        self.save(&file)
    }

    /// `Bearer`-Wert prüfen. Unbekannt, widerrufen, beschädigter Speicher oder fremde Versiegelung: `None` (401).
    pub fn authenticate(&self, presented: Option<&str>) -> Option<Identity> {
        use subtle::ConstantTimeEq;
        let presented = presented?.trim();
        if presented.len() > 256 || !presented.is_ascii() {
            return None;
        }
        let (id, secret) = match presented.strip_prefix("tell_").and_then(|t| t.split_once('.')) {
            Some((id, secret)) => (id, secret),
            None if presented.len() == 64 && presented.bytes().all(|b| b.is_ascii_hexdigit()) => (LEGACY_ID, presented),
            None => return None,
        };
        let file = self.load().ok()?;
        let entry = file.tokens.iter().find(|t| t.id == id)?;
        let scopes = entry.scope_set()?;
        let expected = verifier(secret, id, &scopes, entry.agent_id.as_deref());
        bool::from(expected.as_bytes().ct_eq(entry.verifier.as_bytes())).then(|| Identity {
            token_id: entry.id.clone(),
            agent_id: entry.agent_id.clone(),
            scopes,
        })
    }

    /// Gibt es überhaupt ein Token (für die Anzeige „API an“)?
    pub fn any(&self) -> bool {
        self.load().is_ok_and(|f| !f.tokens.is_empty())
    }
}

fn legacy_token(path: &Path) -> Option<String> {
    let meta = path.symlink_metadata().ok()?;
    if !meta.is_file() || meta.len() > 68 {
        return None;
    }
    let raw = fs::read_to_string(path).ok()?;
    let token = raw.trim();
    (token.len() == 64 && token.bytes().all(|b| b.is_ascii_hexdigit())).then(|| token.to_owned())
}

/// UTC-Zeitstempel `2026-12-20T12:00:00Z` ohne Zusatz-Crate
fn chrono_now() -> String {
    let secs = now_secs() as i64;
    let (days, rem) = (secs.div_euclid(86_400), secs.rem_euclid(86_400));
    // Tage seit 1970 in ein gregorianisches Datum (Howard Hinnant, `civil_from_days`)
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let y = yoe + era * 400 + i64::from(m <= 2);
    format!("{y:04}-{m:02}-{d:02}T{:02}:{:02}:{:02}Z", rem / 3600, rem % 3600 / 60, rem % 60)
}

fn now_secs() -> u64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
}

// MARK: Datenschutz-Sperre

/// Agent-Zugriff gesperrt? Fail-closed: gesetzte Sperre, unlesbarer Sperrzustand oder eine vorhandene, aber kaputte
/// Freigabedatei (`mcp-access.json`) sperren `/v1` und `/mcp` (HTTP 503).
pub fn privacy_locked(home: &Path) -> bool {
    if lock_set(home) {
        return true;
    }
    match fs::read(home.join("mcp-access.json")) {
        Ok(bytes) => !serde_json::from_slice::<Value>(&bytes).is_ok_and(|v| v.is_object()),
        Err(e) => e.kind() != io::ErrorKind::NotFound,
    }
}

/// Nur der Schalter „Agent-Zugriff sperren“ (auch für den stdio-Server, dessen Freigaben eine kaputte Datei schon
/// selbst schließt). Unlesbarer Zustand zählt als gesperrt.
pub fn lock_set(home: &Path) -> bool {
    match home.join(TOKEN_DIR).join(PRIVACY_LOCK_FILE).symlink_metadata() {
        Ok(_) => true,
        Err(e) => e.kind() != io::ErrorKind::NotFound,
    }
}

/// `work` nur ausführen, wenn nicht gesperrt ist, und das Ergebnis verwerfen, wenn die Sperre währenddessen kam (gesetzt von
/// einem zweiten Prozess, nicht nur unter dem Schreib-Tor der Oberfläche). `None`: gesperrt, nichts verlässt Tell.
pub fn sealed<T>(locked: impl Fn() -> bool, work: impl FnOnce() -> T) -> Option<T> {
    if locked() {
        return None;
    }
    let result = work();
    (!locked()).then_some(result)
}

/// Sperre setzen oder lösen (Oberfläche: „Agent-Zugriff sofort sperren“)
pub fn set_privacy_lock(home: &Path, locked: bool) -> io::Result<()> {
    let path = home.join(TOKEN_DIR).join(PRIVACY_LOCK_FILE);
    if locked {
        crate::fsutil::ensure_private_dir(&home.join(TOKEN_DIR))?;
        crate::fsutil::write_atomic(&path, b"locked\n")
    } else {
        match fs::remove_file(&path) {
            Err(e) if e.kind() != io::ErrorKind::NotFound => Err(e),
            _ => Ok(()),
        }
    }
}

/// Welcher Scope schützt diese `/v1`-Route? `None`: jedes gültige Token (nur `/v1/health`). Unbekannte Routen verlangen
/// `read:meetings` und enden danach in 404, damit ein Token ohne Rechte nie lernt, welche Pfade es gibt.
pub fn required_scope(method: &str, target: &str) -> Option<Scope> {
    let path = target.split_once('?').map_or(target, |(p, _)| p);
    Some(match (method, path) {
        ("GET", "/v1/health") => return None,
        ("GET", "/v1/dictations") => Scope::ReadDictations,
        ("GET", "/v1/vocabulary" | "/v1/snippets") => Scope::ReadVocabulary,
        ("POST", "/v1/vocabulary") => Scope::WriteVocabulary,
        ("GET", p) if p == "/v1/clips" || p.starts_with("/v1/clips/") => Scope::ReadClips,
        ("POST", p) if p.starts_with("/v1/meetings/") && p.ends_with("/markers") => Scope::WriteMarkers,
        ("POST", p) if p.starts_with("/v1/meetings/") && p.ends_with("/notes") => Scope::WriteMeetings,
        _ => Scope::ReadMeetings,
    })
}

/// Agent-API eingerichtet und nutzbar (Anzeige in den Einstellungen)
pub fn api_enabled(home: &Path) -> bool {
    TokenStore::new(home).any()
}

/// Für Adapter ohne Scope-Prüfung je Route (Linux-Oberfläche): nur Tokens mit genau den Rechten des alten Einzel-Tokens
/// (Meetings lesen, Marker setzen) kommen durch; alles mit weniger Rechten bleibt draußen (fail-closed).
pub fn authorized(home: &Path, presented: Option<&str>) -> bool {
    TokenStore::new(home)
        .authenticate(presented)
        .is_some_and(|id| id.allows(Scope::ReadMeetings) && id.allows(Scope::WriteMarkers))
}

/// Veraltet: gibt kein Token mehr heraus. `Some` heißt nur „mindestens ein Token ist eingerichtet“.
pub fn api_token(home: &Path) -> Option<String> {
    api_enabled(home).then(String::new)
}

fn decode(s: &str) -> Result<String, RpcError> {
    let mut out = Vec::new();
    let mut bytes = s.bytes();
    while let Some(b) = bytes.next() {
        out.push(match b {
            b'+' => b' ',
            b'%' => {
                let a = bytes.next().and_then(|b| (b as char).to_digit(16));
                let b = bytes.next().and_then(|b| (b as char).to_digit(16));
                match (a, b) {
                    (Some(a), Some(b)) => (a * 16 + b) as u8,
                    _ => return Err(RpcError::bad("Ungültige Prozent-Kodierung.")),
                }
            }
            b => b,
        });
    }
    String::from_utf8(out).map_err(|_| RpcError::bad("Ungültiges UTF-8."))
}

pub fn tools() -> Vec<Value> {
    let id = json!({"type":"string","minLength":1});
    [
        ("list_meetings", "Freigegebene Meetings", json!({"folder":id,"tag":id})),
        ("get_meeting", "Meeting mit Notizen und Markern", json!({"id":id})),
        ("get_transcript", "Transkript mit Zeitankern", json!({"id":id})),
        ("search_meetings", "Freigegebene Meetings durchsuchen", json!({"q":{"type":"string","minLength":1}})),
        ("get_recording_status", "Aufnahme und Verarbeitung freigegebener Meetings", json!({})),
        ("add_meeting_marker", "Markierung in einem fertigen Meeting speichern",
            json!({"id":id,"ts_sec":{"type":"number","minimum":0},"text":{"type":"string","minLength":1,"maxLength":500}})),
    ].into_iter().map(|(name, description, properties)| {
        let required = properties.as_object().unwrap().keys().filter(|_| name != "list_meetings").collect::<Vec<_>>();
        json!({"name":name, "description":description, "inputSchema":{"type":"object","properties":properties,
            "required":required,"additionalProperties":false}, "annotations":{"readOnlyHint":name!="add_meeting_marker",
            "destructiveHint":false,"idempotentHint":true,"openWorldHint":false}})
    }).collect()
}

fn missing() -> RpcError {
    RpcError(404, "Nicht gefunden.".into())
}

impl Connections<'_> {
    /// REST mit angemeldetem Token: Agent-Notizen schreiben (`POST /v1/meetings/{id}/notes`, Scope `write:meetings`, den
    /// der Aufrufer vorher prüft), alles andere wie [`Connections::api`].
    pub fn api_with(&self, who: &Identity, method: &str, target: &str, body: &Value) -> RpcResult {
        let path = target.split_once('?').map_or(target, |(p, _)| p);
        if method == "POST" {
            if let Some(id) = path.strip_prefix("/v1/meetings/").and_then(|t| t.strip_suffix("/notes")) {
                return self.add_agent_note(id, who, body);
            }
        }
        self.api(method, target, body)
    }

    /// Agent-Notiz in einem freigegebenen, fertigen Meeting anlegen oder ersetzen. Nur das Token, das sie angelegt hat,
    /// darf sie ersetzen (403); ein an eine Agent-Kennung gebundenes Token schreibt nur unter dieser Kennung.
    pub fn add_agent_note(&self, id: &str, who: &Identity, body: &Value) -> RpcResult {
        let obj = body.as_object().ok_or_else(|| RpcError::bad("Objekt erwartet."))?;
        if let Some(k) = obj.keys().find(|k| !["agent_id", "template_id", "title", "markdown"].contains(&k.as_str())) {
            return Err(RpcError::bad(&format!("Unbekanntes Feld: {k}")));
        }
        let text = |k: &str, max: usize| -> Result<Option<String>, RpcError> {
            match obj.get(k) {
                None | Some(Value::Null) => Ok(None),
                Some(Value::String(s)) if s.len() <= max && !s.contains('\0') => Ok(Some(s.trim().to_string()).filter(|s| !s.is_empty())),
                _ => Err(RpcError::bad(&format!("{k} ungültig"))),
            }
        };
        let markdown = text("markdown", 16 * 1024)?.ok_or_else(|| RpcError::bad("markdown fehlt"))?;
        let title = text("title", 200)?.unwrap_or_else(|| "Agent-Notiz".into());
        let template = text("template_id", 128)?;
        let agent = match (who.agent_id.as_deref(), text("agent_id", 128)?) {
            (Some(bound), Some(asked)) if bound != asked => return Err(RpcError(403, "Token ist an eine andere Agent-Kennung gebunden.".into())),
            (Some(bound), _) => bound.to_string(),
            (None, Some(asked)) => asked,
            (None, None) => "agent".into(),
        };
        let note_id = format!("{agent}:{}", template.as_deref().unwrap_or("note"));
        let dir = self.home.join("data/meetings");
        let conflict = |_| RpcError(409, "Notiz konnte nicht gespeichert werden.".into());
        let lock = fs::OpenOptions::new().create(true).truncate(false).write(true).open(dir.join(".write.lock")).map_err(conflict)?;
        lock.lock().map_err(conflict)?;
        let m = self.shared().into_iter().find(|m| m.id == id).ok_or_else(missing)?;
        if !m.finished {
            return Err(RpcError(409, "Meeting läuft noch.".into()));
        }
        let path = dir.join(format!("{id}.json"));
        let mut record: Value = serde_json::from_slice(&fs::read(&path).map_err(conflict)?).map_err(|_| missing())?;
        let notes = record
            .as_object_mut()
            .ok_or_else(missing)?
            .entry("agent_notes")
            .or_insert_with(|| json!([]))
            .as_array_mut()
            .ok_or_else(missing)?;
        let entry = json!({"id":note_id,"agent_id":agent,"template_id":template,"title":title,"markdown":markdown,
            "segment_refs":[],"updated_at":chrono_now(),"owner_token":who.token_id});
        let full = notes.len() >= 32;
        match notes.iter_mut().find(|n| n["id"] == note_id) {
            Some(old) if old["owner_token"].as_str() != Some(who.token_id.as_str()) => {
                return Err(RpcError(403, "Diese Notiz gehört einem anderen Token.".into()))
            }
            Some(old) => *old = entry,
            None if full => return Err(RpcError::bad("Höchstens 32 Agent-Notizen je Meeting.")),
            None => notes.push(entry),
        }
        crate::fsutil::write_atomic(&path, &serde_json::to_vec_pretty(&record).map_err(|_| missing())?).map_err(conflict)?;
        Ok(json!({"ok":true,"id":note_id}))
    }

    pub fn api(&self, method: &str, target: &str, body: &Value) -> RpcResult {
        let (path, query) = target.split_once('?').unwrap_or((target, ""));
        match (method, path) {
            ("GET", "/v1/health") => Ok(json!({"ok":true})),
            ("GET", "/v1/status") => self.operation("get_recording_status", &json!({})),
            ("GET", "/v1/meetings") => {
                let mut fields = json!({});
                for pair in query.split('&').filter(|p| !p.is_empty()) {
                    let (key, value) = pair
                        .split_once('=')
                        .ok_or_else(|| RpcError::bad("Filter"))?;
                    if fields.get(key).is_some() {
                        return Err(RpcError::bad("Filter"));
                    }
                    fields[key] = json!(decode(value)?);
                }
                self.operation("list_meetings", &fields)
            }
            ("GET", "/v1/meetings/search") => {
                let q = query
                    .strip_prefix("q=")
                    .filter(|q| !q.contains('&'))
                    .ok_or_else(|| RpcError::bad("q fehlt"))?;
                self.operation("search_meetings", &json!({"q":decode(q)?}))
            }
            _ => {
                let tail = path.strip_prefix("/v1/meetings/").ok_or_else(missing)?;
                let (id, suffix) = tail.split_once('/').unwrap_or((tail, ""));
                match (method, suffix) {
                    ("GET", "") => self.operation("get_meeting", &json!({"id":id})),
                    ("GET", "transcript") => self.operation("get_transcript", &json!({"id":id})),
                    ("POST", "markers") => {
                        let mut args = body
                            .as_object()
                            .cloned()
                            .ok_or_else(|| RpcError::bad("Marker fehlt"))?;
                        if args.insert("id".into(), json!(id)).is_some() {
                            return Err(RpcError::bad("Unerwartete ID"));
                        }
                        self.operation("add_meeting_marker", &Value::Object(args))
                    }
                    _ => Err(missing()),
                }
            }
        }
    }

    pub fn operation(&self, name: &str, args: &Value) -> RpcResult {
        let invalid = || RpcError::bad("Ungültige Parameter.");
        let args = args.as_object().ok_or_else(invalid)?;

        match (name, args.len()) {
            ("list_meetings", _) => {
                let mut all = self.shared();
                for (key, value) in args {
                    let filter = value
                        .as_str()
                        .filter(|s| !s.is_empty())
                        .ok_or_else(invalid)?
                        .to_lowercase();
                    match key.as_str() {
                        "folder" => all.retain(|m| {
                            m.metadata
                                .folders
                                .iter()
                                .any(|s| s.to_lowercase() == filter)
                        }),
                        "tag" => all
                            .retain(|m| m.metadata.tags.iter().any(|s| s.to_lowercase() == filter)),
                        _ => return Err(invalid()),
                    }
                }
                Ok(json!({"meetings":all.iter().map(header).collect::<Vec<_>>()}))
            }
            ("get_recording_status", 0) => {
                let all = self.shared();
                let mut phases = all
                    .iter()
                    .filter_map(|m| m.lifecycle.as_ref().map(|s| s.phase));
                Ok(
                    json!({"recording":phases.clone().any(|p| p == Phase::Recording),
                    "processing":phases.any(|p| matches!(p, Phase::FinalizingAudio | Phase::Transcribing))}),
                )
            }
            ("search_meetings", 1) => {
                let q = args
                    .get("q")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .ok_or_else(invalid)?;
                let terms = q.to_lowercase();
                let mut hits = vec![];
                'meetings: for m in self.shared() {
                    let fields = std::iter::once(("title", 0., &m.title))
                        .chain(m.segments.iter().map(|s| ("transcript", s.ts_sec, &s.text)))
                        .chain(m.notes.iter().map(|s| ("note", s.anchor_sec, &s.text)))
                        .chain(m.markers.iter().map(|s| ("marker", s.ts_sec, &s.text)));
                    for (field, ts, text) in fields {
                        let folded = text.to_lowercase();
                        if terms.split_whitespace().all(|word| folded.contains(word)) {
                            hits.push(
                                json!({"meeting_id":m.id,"field":field,"ts_sec":ts,"quote":text}),
                            );
                            if hits.len() == 50 {
                                break 'meetings;
                            }
                        }
                    }
                }
                Ok(json!({"count":hits.len(),"hits":hits}))
            }
            ("get_meeting" | "get_transcript", 1) | ("add_meeting_marker", 3) => {
                let id = args.get("id").and_then(Value::as_str).ok_or_else(invalid)?;
                let m = self
                    .shared()
                    .into_iter()
                    .find(|m| m.id == id)
                    .ok_or_else(missing)?;
                match name {
                    "get_meeting" => {
                        let mut v = header(&m);
                        if let (Some(target), Value::Object(fields)) =
                            (v.as_object_mut(), json!(m.metadata))
                        {
                            target.extend(fields);
                        }
                        v["segments"] = json!(m.segments);
                        v["notes"] = json!(m.notes);
                        v["markers"] = json!(m.markers);
                        Ok(v)
                    }
                    "get_transcript" => Ok(json!({"id":id,"segments":m.segments})),
                    _ => {
                        let ts_sec = args
                            .get("ts_sec")
                            .and_then(Value::as_f64)
                            .filter(|v| *v >= 0.)
                            .ok_or_else(invalid)?;
                        let text = args
                            .get("text")
                            .and_then(Value::as_str)
                            .map(str::trim)
                            .filter(|s| {
                                !s.is_empty() && s.chars().count() <= 500 && !s.contains('\0')
                            })
                            .ok_or_else(invalid)?;
                        if !m.finished {
                            return Err(RpcError(409, "Meeting läuft noch.".into()));
                        }
                        self.add_marker(
                            id,
                            Marker {
                                ts_sec,
                                text: text.into(),
                            },
                        )
                    }
                }
            }
            _ => Err(invalid()),
        }
    }

    pub fn resources(&self) -> Value {
        let mut resources =
            vec![json!({"uri":"tell://meetings","name":"Meetings","mimeType":"application/json"})];
        for m in self.shared() {
            for suffix in ["", "/transcript"] {
                let uri = format!("tell://meetings/{}{suffix}", m.id);
                resources.push(json!({"uri":uri,"name":uri,"mimeType":"application/json"}));
            }
        }
        json!({"resources":resources})
    }

    pub fn resource(&self, uri: &str) -> RpcResult {
        let path = uri
            .strip_prefix("tell://meetings")
            .filter(|s| !s.contains('?'))
            .ok_or_else(missing)?;
        let result = if path.is_empty() {
            self.operation("list_meetings", &json!({}))
        } else {
            let tail = path.strip_prefix('/').ok_or_else(missing)?;
            let (id, tool) = tail
                .strip_suffix("/transcript")
                .map_or((tail, "get_meeting"), |id| (id, "get_transcript"));
            self.operation(tool, &json!({"id":id}))
        }
        .map_err(|_| missing())?;
        Ok(
            json!({"contents":[{"uri":uri,"mimeType":"application/json","text":result.to_string()}]}),
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Versiegelung für Tests: kehrt die Bytes um und kippt jedes Bit, damit kein Klartext auf der Platte steht
    struct Flip;
    impl Sealer for Flip {
        fn scheme(&self) -> &'static str {
            "flip"
        }
        fn protect(&self, plain: &[u8]) -> io::Result<Vec<u8>> {
            Ok(plain.iter().rev().map(|b| !b).collect())
        }
        fn unprotect(&self, sealed: &[u8]) -> io::Result<Vec<u8>> {
            self.protect(sealed)
        }
    }
    struct Other;
    impl Sealer for Other {
        fn scheme(&self) -> &'static str {
            "other"
        }
        fn protect(&self, plain: &[u8]) -> io::Result<Vec<u8>> {
            Ok(plain.to_vec())
        }
        fn unprotect(&self, sealed: &[u8]) -> io::Result<Vec<u8>> {
            Ok(sealed.to_vec())
        }
    }

    #[test]
    fn sealed_drops_the_answer_when_the_lock_arrives_during_the_work() {
        let home = tempfile::tempdir().unwrap();
        let locked = || privacy_locked(home.path());
        assert_eq!(sealed(locked, || "offen"), Some("offen"));
        assert_eq!(sealed(locked, || { set_privacy_lock(home.path(), true).unwrap(); "geheim" }), None);
        assert_eq!(sealed(locked, || -> &str { panic!("gesperrt darf nicht arbeiten") }), None);
        set_privacy_lock(home.path(), false).unwrap();
        assert_eq!(sealed(locked, || "wieder offen"), Some("wieder offen"));
    }

    fn contains(hay: &[u8], needle: &[u8]) -> bool {
        hay.windows(needle.len()).any(|w| w == needle)
    }

    #[test]
    fn tokens_carry_scopes_list_only_prefixes_and_revoke_at_once() {
        let temp = tempfile::tempdir().unwrap();
        let store = TokenStore::with_sealer(temp.path(), &Flip);
        let (token, entry) = store.create("Claude Code", &[Scope::ReadMeetings, Scope::Mcp], None, [1; 8], [7; 32]).unwrap();
        let (other, _) = store.create("Nur Diktate", &[Scope::ReadDictations], Some("ben"), [2; 8], [9; 32]).unwrap();
        assert!(token.starts_with("tell_0101010101010101."));
        assert_eq!(entry.prefix, "tell_01010101…");

        let who = store.authenticate(Some(&token)).unwrap();
        assert!(who.allows(Scope::Mcp) && !who.allows(Scope::WriteMeetings));
        assert_eq!(store.authenticate(Some(&other)).unwrap().agent_id.as_deref(), Some("ben"));
        let mut wrong = token.clone();
        wrong.pop();
        wrong.push('0');
        assert!(store.authenticate(Some(&wrong)).is_none());
        assert!(store.authenticate(None).is_none());

        let listed = Value::Array(store.list().unwrap().iter().map(TokenEntry::public).collect()).to_string();
        let secret = token.split_once('.').unwrap().1;
        assert!(!listed.contains(secret) && !listed.contains("verifier"));
        let disk = fs::read(store.path()).unwrap();
        assert!(disk.starts_with(SEAL_MAGIC) && !contains(&disk, secret.as_bytes()) && !contains(&disk, b"Claude Code"));

        store.revoke(&entry.id).unwrap();
        assert!(store.authenticate(Some(&token)).is_none());
        assert!(store.authenticate(Some(&other)).is_some());
        assert!(matches!(store.revoke(&entry.id), Err(TokenError::Missing)));
        assert!(matches!(store.create("x", &[], None, [3; 8], [3; 32]), Err(TokenError::Invalid(_))));
    }

    #[test]
    fn legacy_plaintext_token_and_secrets_migrate_sealed_without_loss() {
        let temp = tempfile::tempdir().unwrap();
        let legacy = "ab".repeat(32);
        fs::write(temp.path().join(LEGACY_TOKEN_FILE), format!("{legacy}\n")).unwrap();
        let store = TokenStore::with_sealer(temp.path(), &Flip);
        let who = store.authenticate(Some(&legacy)).unwrap();
        assert!(who.allows(Scope::ReadMeetings) && who.allows(Scope::WriteMarkers) && !who.allows(Scope::Mcp));
        assert!(!temp.path().join(LEGACY_TOKEN_FILE).exists());
        assert!(!contains(&fs::read(store.path()).unwrap(), legacy.as_bytes()));
        assert!(store.authenticate(Some(&legacy)).is_some());

        let secret = temp.path().join("pairing.json");
        fs::write(&secret, b"tell-sync://key=geheim").unwrap();
        assert_eq!(read_secret(&Flip, &secret).unwrap().unwrap(), b"tell-sync://key=geheim");
        assert!(!contains(&fs::read(&secret).unwrap(), b"geheim"));
        assert_eq!(read_secret(&Flip, &secret).unwrap().unwrap(), b"tell-sync://key=geheim");
        // Fremde Versiegelung: Fehler statt roher Bytes, und der Token-Speicher meldet niemanden an
        assert_eq!(read_secret(&Other, &secret).unwrap_err().kind(), io::ErrorKind::PermissionDenied);
        assert!(TokenStore::with_sealer(temp.path(), &Other).authenticate(Some(&legacy)).is_none());
    }

    #[test]
    fn privacy_lock_fails_closed_and_routes_name_their_scope() {
        let temp = tempfile::tempdir().unwrap();
        let home = temp.path();
        assert!(!privacy_locked(home));
        set_privacy_lock(home, true).unwrap();
        assert!(privacy_locked(home));
        set_privacy_lock(home, false).unwrap();
        set_privacy_lock(home, false).unwrap();
        assert!(!privacy_locked(home));
        fs::write(home.join("mcp-access.json"), "{kaputt").unwrap();
        assert!(privacy_locked(home));
        fs::write(home.join("mcp-access.json"), "{}").unwrap();
        assert!(!privacy_locked(home));

        assert_eq!(required_scope("GET", "/v1/health"), None);
        assert_eq!(required_scope("GET", "/v1/meetings?tag=x"), Some(Scope::ReadMeetings));
        assert_eq!(required_scope("POST", "/v1/meetings/a/markers"), Some(Scope::WriteMarkers));
        assert_eq!(required_scope("POST", "/v1/meetings/a/notes"), Some(Scope::WriteMeetings));
        assert_eq!(required_scope("GET", "/v1/dictations"), Some(Scope::ReadDictations));
        assert_eq!(required_scope("GET", "/v1/clips/c1"), Some(Scope::ReadClips));
        assert_eq!(required_scope("DELETE", "/v1/unbekannt"), Some(Scope::ReadMeetings));
        assert_eq!(Scope::parse("read:history"), Some(Scope::ReadDictations));
        assert_eq!(Scope::parse("root"), None);
    }

    #[test]
    fn agent_notes_belong_to_the_token_that_wrote_them() {
        let temp = tempfile::tempdir().unwrap();
        let home = temp.path();
        let dir = home.join("data/meetings");
        fs::create_dir_all(&dir).unwrap();
        fs::write(home.join("mcp-access.json"), r#"{"sharedMeetings":["m1"]}"#).unwrap();
        fs::write(dir.join("m1.json"), r#"{"id":"m1","privacy":"standard","started":1,"finished":true,"title":"T","segments":[]}"#).unwrap();
        let who = |token: &str, agent: Option<&str>| Identity {
            token_id: token.into(),
            agent_id: agent.map(str::to_string),
            scopes: [Scope::WriteMeetings].into_iter().collect(),
        };
        let api = Connections::new(home);
        let note = json!({"agent_id":"ben","template_id":"brief","markdown":"Kurz"});
        assert_eq!(api.api_with(&who("t1", None), "POST", "/v1/meetings/m1/notes", &note).unwrap()["id"], "ben:brief");
        assert_eq!(api.add_agent_note("m1", &who("t2", None), &note).unwrap_err().0, 403);
        assert_eq!(api.add_agent_note("m1", &who("t1", Some("eve")), &note).unwrap_err().0, 403);
        assert_eq!(api.add_agent_note("m1", &who("t1", None), &json!({"markdown":"x","root":1})).unwrap_err().0, 400);
        assert_eq!(api.add_agent_note("fremd", &who("t1", None), &note).unwrap_err().0, 404);
        api.add_agent_note("m1", &who("t1", None), &json!({"agent_id":"ben","template_id":"brief","markdown":"Neu"})).unwrap();
        let notes = api.api("GET", "/v1/meetings/m1", &Value::Null).unwrap()["agent_notes"].clone();
        assert_eq!(notes.as_array().unwrap().len(), 1);
        assert_eq!(notes[0]["markdown"], "Neu");
    }

    #[test]
    fn meeting_fields_survive_projection_and_filters() {
        let temp = tempfile::tempdir().unwrap();
        let home = temp.path();
        let dir = home.join("data/meetings");
        fs::create_dir_all(&dir).unwrap();
        fs::write(
            home.join("mcp-access.json"),
            r#"{"sharedMeetings":["new","old","locked"]}"#,
        )
        .unwrap();
        let mut record = json!({
            "id":"new", "privacy":"standard", "started":100, "title":"Planning",
            "calendar_event_id":"event", "recurring_series_id":"series", "folders":["Work"], "tags":["Brief"],
            "attendees":[{"name":"Sam","email":"sam@example.org","company":"Studio","role":"Design"}],
            "agent_notes":[{"id":"note","agent_id":"ben","title":"Brief","markdown":"Summary",
                "segment_refs":["quote"],"updated_at":"2026-12-20T12:00:00Z"}],
            "segments":[{"segment_id":"quote","speaker":"Sam","ts_sec":0,"text":"Hello"}]
        });
        fs::write(dir.join("new.json"), record.to_string()).unwrap();
        record["id"] = json!("locked");
        record["privacy"] = json!("point");
        fs::write(dir.join("locked.json"), record.to_string()).unwrap();
        fs::write(dir.join("old.json"), r#"{"id":"old","privacy":"standard","external_source_id":"demo","started":99,"title":"Old","segments":[{"speaker":"Sam","ts_sec":0,"text":"Hello"}]}"#).unwrap();

        let api = Connections::new(home);
        let get = |path| api.api("GET", path, &Value::Null).unwrap();
        assert_eq!(
            get("/v1/meetings?folder=work&tag=brief")["meetings"]
                .as_array()
                .unwrap()
                .len(),
            1
        );
        assert_eq!(
            api.operation("list_meetings", &json!({"tag":"none"}))
                .unwrap()["meetings"],
            json!([])
        );
        let list = get("/v1/meetings?folder=work&tag=brief");
        assert_eq!(list["meetings"][0]["source"], "capture");
        assert_eq!(list["meetings"][0]["privacy"], "standard");
        assert_eq!(get("/v1/meetings")["meetings"][1]["source"], "import");
        let projected = get("/v1/meetings/new");
        assert_eq!(projected["source"], "capture");
        assert_eq!(projected["attendees"][0]["company"], "Studio");
        assert_eq!(projected["recurring_series_id"], "series");
        assert_eq!(
            projected["agent_notes"][0]["segment_refs"][0],
            projected["segments"][0]["segment_id"]
        );
        assert_eq!(
            get("/v1/meetings/old/transcript")["segments"][0]["segment_id"],
            "s001"
        );
        assert_eq!(
            api.api("GET", "/v1/meetings/locked", &Value::Null)
                .unwrap_err()
                .0,
            404
        );
    }
}
