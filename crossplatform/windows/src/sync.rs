//! Tell Relay v1 and TSB1 (contract/tsb1.md). The relay sees only sealed bundles.
use crate::meetings::{Meeting, MeetingPrivacy, MeetingSegment, MeetingStore, Speaker};
use aes_gcm::{
    aead::{Aead, Payload},
    Aes256Gcm, KeyInit, Nonce,
};
use base64::{engine::general_purpose::STANDARD, Engine};
use hkdf::Hkdf;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs, io,
    path::Path,
};
use tell_core::{
    fsutil::{uuid_v4, write_atomic},
    glossary::heard_key,
    snippets::{Snippet, SnippetFile},
};
use unicode_normalization::UnicodeNormalization;
use url::Url;

pub const DEFAULT_RELAY: &str = "https://sync.usetell.app";
pub const MAX_BLOB: usize = 8 * 1024 * 1024;
const WORDS: &str = include_str!("../../../contract/bip39-english.txt");
pub type Result<T> = std::result::Result<T, SyncError>;

#[derive(Debug, thiserror::Error)]
pub enum SyncError {
    #[error("Ungültiger Pairing-Code")]
    Pairing,
    #[error("Ungültige Prüfsumme")]
    Checksum,
    #[error("Zufallsquelle nicht verfügbar")]
    Random,
    #[error("Ungültiger oder manipulierter TSB1-Umschlag")]
    Envelope,
    #[error("Geschützter oder ungültiger Sync-Eintrag")]
    Record,
    #[error("Sync-Blob zu groß")]
    TooLarge,
    #[error("Relay HTTP {0}")]
    Http(u32),
    #[error("Ungültige Relay-Antwort")]
    Response,
    #[error("Lokale Daten wurden während der Sync-Runde verändert; erneut synchronisieren")]
    LocalChange,
    #[error(transparent)]
    Io(#[from] io::Error),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error(transparent)]
    Meeting(#[from] crate::meetings::MeetingError),
}

fn random<const N: usize>() -> Result<[u8; N]> {
    let mut bytes = [0; N];
    getrandom::fill(&mut bytes).map_err(|_| SyncError::Random)?;
    Ok(bytes)
}
fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

// Deliberately no Debug/Serialize: the root is never logged or sent to the relay.
#[derive(Clone, PartialEq, Eq)]
pub struct SyncKey([u8; 16]);
impl SyncKey {
    pub fn from_root(root: [u8; 16]) -> Self {
        Self(root)
    }
    pub fn random() -> Result<Self> {
        Ok(Self(random()?))
    }
    pub fn root_data(&self) -> [u8; 16] {
        self.0
    }
    fn derive<const N: usize>(&self, label: &str) -> [u8; N] {
        let mut out = [0; N];
        Hkdf::<Sha256>::new(Some(b"tell-sync/v2"), &self.0)
            .expand(label.as_bytes(), &mut out)
            .expect("fixed HKDF length");
        out
    }
    pub fn vault_id(&self) -> String {
        hex(&self.derive::<16>("vault-id"))
    }
    pub fn relay_token(&self) -> String {
        hex(&self.derive::<32>("relay-token"))
    }
    pub fn relay_token_sha256(&self) -> String {
        hex(&Sha256::digest(self.relay_token().as_bytes()))
    }
    pub fn words(&self) -> Vec<&'static str> {
        let list: Vec<_> = WORDS.lines().collect();
        let checksum = Sha256::digest(self.0)[0];
        let bit = |i: usize| {
            if i < 128 {
                (self.0[i / 8] >> (7 - i % 8)) & 1
            } else {
                (checksum >> (7 - (i - 128))) & 1
            }
        };
        (0..12)
            .map(|w| list[(0..11).fold(0, |acc, i| (acc << 1) | bit(w * 11 + i) as usize)])
            .collect()
    }
    pub fn phrase(&self) -> String {
        self.words().join(" ")
    }
    pub fn from_phrase(phrase: &str) -> Result<Self> {
        let normalized: String = phrase.nfkc().collect::<String>().to_lowercase();
        let parts: Vec<_> = normalized
            .split(|c: char| c.is_whitespace() || c == '-' || c == ',')
            .filter(|p| !p.is_empty())
            .collect();
        if parts.len() != 12 {
            return Err(SyncError::Pairing);
        }
        let list: Vec<_> = WORDS.lines().collect();
        let mut bits = [0u8; 17];
        for (w, part) in parts.iter().enumerate() {
            let index = list
                .iter()
                .position(|s| s == part || (part.len() >= 4 && s.starts_with(part)))
                .ok_or(SyncError::Pairing)?;
            for i in 0..11 {
                let n = w * 11 + i;
                bits[n / 8] |= (((index >> (10 - i)) & 1) as u8) << (7 - n % 8);
            }
        }
        let root: [u8; 16] = bits[..16].try_into().unwrap();
        if bits[16] >> 4 != Sha256::digest(root)[0] >> 4 {
            return Err(SyncError::Checksum);
        }
        Ok(Self(root))
    }
}
fn relay_url(url: &str) -> Result<Url> {
    let u = Url::parse(url).map_err(|_| SyncError::Pairing)?;
    if u.scheme() != "https"
        || u.host_str().is_none()
        || !u.username().is_empty()
        || u.password().is_some()
        || u.query().is_some()
        || u.fragment().is_some()
    {
        return Err(SyncError::Pairing);
    }
    Ok(u)
}
#[derive(Clone, PartialEq, Eq)]
pub struct SyncPairing {
    pub key: SyncKey,
    pub relay: Option<Url>,
}
impl SyncPairing {
    pub fn new(key: SyncKey, relay: Option<&str>) -> Result<Self> {
        Ok(Self {
            key,
            relay: relay.map(relay_url).transpose()?,
        })
    }
    pub fn from_uri(uri: &str) -> Result<Self> {
        let u = Url::parse(uri.trim()).map_err(|_| SyncError::Pairing)?;
        if u.scheme() != "tell-sync"
            || u.host_str() != Some("v1")
            || u.port().is_some()
            || !u.username().is_empty()
            || u.password().is_some()
        {
            return Err(SyncError::Pairing);
        }
        let key = SyncKey::from_phrase(u.path().trim_start_matches('/'))?;
        let query_url =
            Url::parse(&uri.trim().replace('+', "%2B")).map_err(|_| SyncError::Pairing)?;
        let relay = query_url
            .query_pairs()
            .find(|(k, _)| k == "relay")
            .map(|(_, v)| relay_url(&v))
            .transpose()?;
        Ok(Self { key, relay })
    }
    pub fn uri(&self) -> String {
        let mut uri = format!("tell-sync://v1/{}", self.key.words().join("-"));
        if let Some(relay) = &self.relay {
            // URLComponents query items leave URI delimiters such as : and / intact, but escape
            // separators (&, =) and percent signs in the nested URL.
            uri.push_str("?relay=");
            for b in relay.as_str().bytes() {
                if b.is_ascii_alphanumeric() || b"-._~!$'()*+,;:@/?".contains(&b) {
                    uri.push(b as char);
                } else {
                    uri.push_str(&format!("%{b:02X}"));
                }
            }
        }
        uri
    }
    pub fn qr_svg(&self) -> Result<String> {
        let qr = qrcode::QrCode::new(self.uri().as_bytes()).map_err(|_| SyncError::Pairing)?;
        let n = qr.width() + 8;
        let mut path = String::new();
        for y in 0..qr.width() {
            for x in 0..qr.width() {
                if qr[(x, y)] == qrcode::Color::Dark {
                    path.push_str(&format!("M{} {}h1v1h-1z", x + 4, y + 4));
                }
            }
        }
        Ok(format!("<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 {n} {n}\" shape-rendering=\"crispEdges\"><path fill=\"white\" d=\"M0 0h{n}v{n}H0z\"/><path fill=\"black\" d=\"{path}\"/></svg>"))
    }
}

pub struct SyncEnvelope;
impl SyncEnvelope {
    pub fn padded_length(len: usize) -> usize {
        let n = len.saturating_add(4);
        if n <= 65536 {
            n.max(512).next_power_of_two()
        } else {
            n.saturating_add(65535) / 65536 * 65536
        }
    }
    pub fn has_sealed_shape(data: &[u8]) -> bool {
        data.len() >= 560 && data.len() <= MAX_BLOB && data.starts_with(b"TSB1") && {
            let p = data.len() - 48;
            if p <= 65536 {
                p.is_power_of_two()
            } else {
                p % 65536 == 0
            }
        }
    }
    pub fn seal_payload(payload: &[u8], key: &SyncKey) -> Result<Vec<u8>> {
        Self::seal_with(payload, key, random()?, random()?)
    }
    fn seal_with(payload: &[u8], key: &SyncKey, id: [u8; 16], nonce: [u8; 12]) -> Result<Vec<u8>> {
        let padded = Self::padded_length(payload.len());
        if padded > MAX_BLOB - 48 {
            return Err(SyncError::TooLarge);
        }
        let mut plain = Vec::with_capacity(padded);
        plain.extend_from_slice(&(payload.len() as u32).to_be_bytes());
        plain.extend_from_slice(payload);
        plain.resize(padded, 0);
        let mut head = b"TSB1".to_vec();
        head.extend(id);
        let mut aad = head.clone();
        aad.extend_from_slice(key.vault_id().as_bytes());
        let cipher =
            Aes256Gcm::new_from_slice(&key.derive::<32>("bundle-key")).expect("fixed AES length");
        let encrypted = cipher
            .encrypt(
                Nonce::from_slice(&nonce),
                Payload {
                    msg: &plain,
                    aad: &aad,
                },
            )
            .map_err(|_| SyncError::Envelope)?;
        head.extend(nonce);
        head.extend(encrypted);
        Ok(head)
    }
    pub fn open_payload(blob: &[u8], key: &SyncKey) -> Result<Vec<u8>> {
        if !Self::has_sealed_shape(blob) {
            return Err(SyncError::Envelope);
        }
        let mut aad = blob[..20].to_vec();
        aad.extend_from_slice(key.vault_id().as_bytes());
        let cipher =
            Aes256Gcm::new_from_slice(&key.derive::<32>("bundle-key")).expect("fixed AES length");
        let plain = cipher
            .decrypt(
                Nonce::from_slice(&blob[20..32]),
                Payload {
                    msg: &blob[32..],
                    aad: &aad,
                },
            )
            .map_err(|_| SyncError::Envelope)?;
        let n = u32::from_be_bytes(plain[..4].try_into().unwrap()) as usize;
        if n > plain.len() - 4
            || Self::padded_length(n) != plain.len()
            || plain[4 + n..].iter().any(|b| *b != 0)
        {
            return Err(SyncError::Envelope);
        }
        Ok(plain[4..4 + n].to_vec())
    }
    pub fn seal(bundle: &ChangeBundle, key: &SyncKey) -> Result<Vec<u8>> {
        bundle.validate()?;
        Self::seal_payload(&serde_json::to_vec(bundle)?, key)
    }
    pub fn open(blob: &[u8], key: &SyncKey) -> Result<ChangeBundle> {
        let bundle: ChangeBundle = serde_json::from_slice(&Self::open_payload(blob, key)?)?;
        bundle.validate()?;
        Ok(bundle)
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, PartialOrd, Ord)]
#[serde(rename_all = "camelCase")]
pub enum Kind {
    MeetingNote,
    GlossaryTerm,
    GlossaryAlias,
    Snippet,
    Document,
    Meeting,
}
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, PartialOrd, Ord)]
pub struct RecordKey {
    pub kind: Kind,
    pub id: String,
}
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, PartialOrd, Ord)]
pub struct Version {
    pub counter: u64,
    pub device: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SyncRecord {
    pub key: RecordKey,
    pub version: Version,
    #[serde(default, skip_serializing_if = "Option::is_none", with = "data_b64")]
    pub payload: Option<Vec<u8>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub profile: Option<String>,
    pub op: String,
    #[serde(flatten)]
    pub extensions: BTreeMap<String, Value>,
}
mod data_b64 {
    use super::*;
    pub fn serialize<S: serde::Serializer>(
        data: &Option<Vec<u8>>,
        s: S,
    ) -> std::result::Result<S::Ok, S::Error> {
        data.as_ref().map(|b| STANDARD.encode(b)).serialize(s)
    }
    pub fn deserialize<'de, D: serde::Deserializer<'de>>(
        d: D,
    ) -> std::result::Result<Option<Vec<u8>>, D::Error> {
        Option::<String>::deserialize(d)?
            .map(|s| STANDARD.decode(s).map_err(serde::de::Error::custom))
            .transpose()
    }
}
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ChangeBundle {
    pub id: String,
    pub device: String,
    pub records: Vec<SyncRecord>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub snapshot: Option<Snapshot>,
}
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct Snapshot {
    pub covers: Vec<String>,
    pub parts: Vec<String>,
}

fn open_profile(p: &str) -> bool {
    matches!(p, "privat" | "genai")
}
impl SyncRecord {
    fn validate(&self) -> Result<()> {
        if self.profile.as_deref().is_some_and(|p| !open_profile(p)) {
            return Err(SyncError::Record);
        }
        if self.version.counter >= u64::MAX - 1 {
            return Err(SyncError::Record);
        }
        let Some(bytes) = &self.payload else {
            return Ok(());
        };
        if matches!(self.key.kind, Kind::Meeting | Kind::MeetingNote) && self.profile.is_none() {
            return Err(SyncError::Record);
        }
        match self.key.kind {
            Kind::Meeting => {
                let m: WireMeeting = serde_json::from_slice(bytes)?;
                if !crate::meetings::valid_id(&m.id)
                    || m.id != self.key.id
                    || Some(m.profile.as_str()) != self.profile.as_deref()
                {
                    return Err(SyncError::Record);
                }
            }
            Kind::MeetingNote | Kind::Document => {
                let v: Value = serde_json::from_slice(bytes)?;
                if v.get("profile").and_then(Value::as_str) != self.profile.as_deref() {
                    return Err(SyncError::Record);
                }
            }
            Kind::Snippet => {
                let s: WireSnippet = serde_json::from_slice(bytes)?;
                if s.id != self.key.id {
                    return Err(SyncError::Record);
                }
            }
            Kind::GlossaryTerm | Kind::GlossaryAlias => {
                let text = std::str::from_utf8(bytes).map_err(|_| SyncError::Record)?;
                if self.key.kind == Kind::GlossaryTerm && heard_key(text) != self.key.id {
                    return Err(SyncError::Record);
                }
            }
        }
        Ok(())
    }
}
impl ChangeBundle {
    fn validate(&self) -> Result<()> {
        self.records.iter().try_for_each(SyncRecord::validate)
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct WireSnippet {
    id: String,
    trigger: String,
    text: String,
    updated: f64,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
struct WireSegment {
    index: usize,
    start: f64,
    end: f64,
    speaker: Option<String>,
    text: String,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
struct WireMeeting {
    id: String,
    title: String,
    started: f64,
    profile: String,
    segments: Vec<WireSegment>,
    meta: Option<String>,
}
impl WireMeeting {
    fn from_local(m: &Meeting) -> Result<Self> {
        if m.privacy != MeetingPrivacy::Standard || !m.finished {
            return Err(SyncError::Record);
        }
        let profile = m.sync_profile.clone().unwrap_or_else(|| "privat".into());
        if !open_profile(&profile) {
            return Err(SyncError::Record);
        }
        Ok(Self {
            id: m.id.clone(),
            title: m.title.clone(),
            started: m.started,
            profile,
            segments: m
                .segments
                .iter()
                .enumerate()
                .map(|(index, s)| WireSegment {
                    index: s.wire_index.unwrap_or(index),
                    start: s.ts_sec,
                    end: s.end_sec.unwrap_or(s.ts_sec),
                    speaker: if s.wire_index.is_some() {
                        s.wire_speaker.clone()
                    } else {
                        Some(format!("{:?}", s.speaker))
                    },
                    text: s.text.clone(),
                })
                .collect(),
            meta: Self::meta(m)?,
        })
    }
    fn meta(m: &Meeting) -> Result<Option<String>> {
        // Imported metadata stays opaque unless we generated it locally. It contains source and attribution
        // details that cannot be reconstructed from the two Windows speaker labels.
        if m.sync_profile.is_some() {
            return Ok(m.sync_meta.clone());
        }
        let consent = if let Some(c) = &m.consent {
            json!({"mode":"consentAudio","givenAt":c.given_at,"by":c.by})
        } else {
            json!({"mode":"memoryOnlyTranscript","by":"none"})
        };
        let markers: Vec<_> = m
            .markers
            .iter()
            .map(|k| json!({"kind":"highlight","t":k.ts_sec,"detail":k.text}))
            .collect();
        let details: Vec<_> = m.segments.iter().enumerate().map(|(i,s)| {
            let mic = s.speaker == Speaker::Du;
            let label = format!("{:?}",s.speaker);
            json!({"id":format!("s{:03}",i+1),"source":if mic {json!({"microphone":{}})} else {json!({"system":{}})},
                "attribution":{"speakerId":label,"label":label,"status":if mic {"ownerAssumed"} else {"unknown"},"evidence":"WASAPI"},
                "confidence":1.0,"flags":[]})
        }).collect();
        Ok(Some(serde_json::to_string(
            &json!({"schemaVersion":1,"endedAt":m.started+m.duration_sec,"consent":consent,
            "owner":{"name":"Du"},"attendees":[{"name":"Du"}],"markers":markers,"segments":details,"notes":[]}),
        )?))
    }
    fn into_local(self) -> Result<Meeting> {
        self.into_local_merging(None)
    }
    /// Baut das lokale Meeting aus dem Wire-Format und bewahrt lokal-only Felder (Notizen, Synthese, Einwilligung)
    /// eines bestehenden Meetings, wenn ein anderes Gerät z. B. nur den Titel geändert hat.
    fn into_local_merging(self, existing: Option<Meeting>) -> Result<Meeting> {
        if !open_profile(&self.profile) {
            return Err(SyncError::Record);
        }
        let mut m = existing
            .filter(|old| old.id == self.id && old.privacy == MeetingPrivacy::Standard)
            .unwrap_or_else(|| Meeting::new(MeetingPrivacy::Standard, self.started));
        m.id = self.id;
        m.title = self.title;
        m.started = self.started;
        m.privacy = MeetingPrivacy::Standard;
        m.finished = true;
        m.sync_profile = Some(self.profile);
        m.sync_meta = self.meta;
        m.segments = self
            .segments
            .into_iter()
            .map(|s| MeetingSegment {
                ts_sec: s.start,
                end_sec: Some(s.end),
                wire_index: Some(s.index),
                wire_speaker: s.speaker.clone(),
                speaker: if matches!(s.speaker.as_deref(), Some("Du" | "owner" | "Ich")) {
                    Speaker::Du
                } else {
                    Speaker::Gegenüber
                },
                text: s.text,
            })
            .collect();
        m.duration_sec = m
            .segments
            .iter()
            .filter_map(|s| s.end_sec)
            .fold(0., f64::max);
        if let Some(meta) = m
            .sync_meta
            .as_ref()
            .and_then(|s| serde_json::from_str::<Value>(s).ok())
        {
            if let Some(end) = meta.get("endedAt").and_then(Value::as_f64) {
                m.duration_sec = m.duration_sec.max(end - m.started);
            }
            if let Some(markers) = meta.get("markers").and_then(Value::as_array) {
                m.markers = markers
                    .iter()
                    .filter_map(|v| {
                        Some(crate::meetings::MeetingMarker {
                            ts_sec: v.get("t")?.as_f64()?,
                            text: v.get("detail")?.as_str()?.into(),
                        })
                    })
                    .collect();
            }
        }
        Ok(m)
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
struct Entry {
    key: RecordKey,
    payload: Vec<u8>,
    profile: Option<String>,
}
type Entries = BTreeMap<RecordKey, Entry>;
fn entry(kind: Kind, id: String, payload: Vec<u8>, profile: Option<String>) -> Entry {
    Entry {
        key: RecordKey { kind, id },
        payload,
        profile,
    }
}
fn read_json<T: serde::de::DeserializeOwned + Default>(path: &Path) -> Result<T> {
    match fs::read(path) {
        Ok(b) => Ok(serde_json::from_slice(&b)?),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(T::default()),
        Err(e) => Err(e.into()),
    }
}
fn snapshot(home: &Path) -> Result<(Entries, BTreeSet<String>)> {
    let mut entries = Entries::new();
    let mut add = |e: Entry| {
        entries.insert(e.key.clone(), e);
    };
    let glossary: Value = read_json(&home.join("data/glossary.json"))?;
    if !glossary.is_null() && !glossary.is_object() {
        return Err(SyncError::Record);
    }
    if glossary.get("terms").is_some_and(|t| !t.is_array())
        || glossary.get("aliases").is_some_and(|t| !t.is_object())
    {
        return Err(SyncError::Record);
    }
    if let Some(terms) = glossary.get("terms").and_then(Value::as_array) {
        for term in terms {
            let t = term.as_str().ok_or(SyncError::Record)?;
            add(entry(
                Kind::GlossaryTerm,
                heard_key(t),
                t.as_bytes().to_vec(),
                None,
            ));
        }
    }
    if let Some(aliases) = glossary.get("aliases").and_then(Value::as_object) {
        for (id, val) in aliases {
            add(entry(
                Kind::GlossaryAlias,
                id.clone(),
                val.as_str().ok_or(SyncError::Record)?.as_bytes().to_vec(),
                None,
            ));
        }
    }
    let snippets: SnippetFile = read_json(&home.join("data/snippets.json"))?;
    if snippets.format != tell_core::snippets::FORMAT_NAME {
        return Err(SyncError::Record);
    }
    for s in snippets.snippets.into_iter().filter(|s| !s.deleted) {
        add(entry(
            Kind::Snippet,
            s.id.clone(),
            serde_json::to_vec(&WireSnippet {
                id: s.id,
                trigger: s.trigger,
                text: s.text,
                updated: s.updated,
            })?,
            None,
        ));
    }
    let mut blocked = BTreeSet::new();
    for m in MeetingStore::new(home).list()? {
        if m.privacy != MeetingPrivacy::Standard || !m.finished {
            blocked.insert(m.id);
            continue;
        }
        let wire = WireMeeting::from_local(&m)?;
        add(entry(
            Kind::Meeting,
            wire.id.clone(),
            serde_json::to_vec(&wire)?,
            Some(wire.profile),
        ));
    }
    Ok((entries, blocked))
}

// No unsealed payloads or credentials leave this narrow HTTP interface.
pub trait RelayHttp {
    fn request(
        &self,
        method: &str,
        url: &Url,
        bearer: &str,
        content_type: Option<&str>,
        body: &[u8],
    ) -> Result<(u32, Vec<u8>)>;
}
pub struct RelayClient<H> {
    base: Url,
    key: SyncKey,
    http: H,
}
#[derive(Debug, Deserialize)]
pub struct BlobMeta {
    pub name: String,
    pub size: usize,
    pub seq: String,
}
#[derive(Debug, Deserialize)]
pub struct Page {
    pub items: Vec<BlobMeta>,
    pub next: String,
    pub more: bool,
}
#[derive(Debug, Deserialize)]
pub struct Usage {
    pub bytes: u64,
    pub count: u64,
    pub quota: u64,
    pub seq: String,
}
fn random_blob_name() -> Result<String> {
    Ok(format!("{}.tsb", hex(&random::<16>()?)))
}
fn valid_name(name: &str) -> bool {
    name.len() == 36
        && name.ends_with(".tsb")
        && name.as_bytes()[..32]
            .iter()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(b))
}
fn cursor(s: &str) -> Result<u64> {
    s.parse().map_err(|_| SyncError::Response)
}
impl<H: RelayHttp> RelayClient<H> {
    pub fn new(pairing: &SyncPairing, http: H) -> Result<Self> {
        let base = relay_url(
            pairing
                .relay
                .as_ref()
                .map(Url::as_str)
                .unwrap_or(DEFAULT_RELAY),
        )?;
        Ok(Self {
            base,
            key: pairing.key.clone(),
            http,
        })
    }
    fn request(
        &self,
        method: &str,
        path: &str,
        body: &[u8],
        ty: Option<&str>,
        ok: &[u32],
    ) -> Result<Vec<u8>> {
        let u = Url::parse(&format!(
            "{}/v1/vault/{}/{}",
            self.base.as_str().trim_end_matches('/'),
            self.key.vault_id(),
            path
        ))
        .map_err(|_| SyncError::Pairing)?;
        // X-Tell-Token-Hash is INTERNAL to the relay worker. Client sends the bearer (TOFU on first request).
        let (status, data) = self
            .http
            .request(method, &u, &self.key.relay_token(), ty, body)?;
        if !ok.contains(&status) {
            return Err(SyncError::Http(status));
        }
        if data.len() > MAX_BLOB {
            return Err(SyncError::TooLarge);
        }
        Ok(data)
    }
    pub fn list(&self, after: &str) -> Result<Page> {
        let previous = cursor(after)?;
        let page: Page = serde_json::from_slice(&self.request(
            "GET",
            &format!("blobs?after={previous}&limit=500"),
            &[],
            None,
            &[200],
        )?)?;
        let mut last = previous;
        for item in &page.items {
            let seq = cursor(&item.seq)?;
            if !valid_name(&item.name) || item.size > MAX_BLOB || seq <= last {
                return Err(SyncError::Response);
            }
            last = seq;
        }
        if cursor(&page.next)? != last || (page.more && last == previous) || page.items.len() > 500
        {
            return Err(SyncError::Response);
        }
        Ok(page)
    }
    pub fn download(&self, name: &str) -> Result<ChangeBundle> {
        if !valid_name(name) {
            return Err(SyncError::Response);
        }
        let blob = self.request("GET", &format!("blobs/{name}"), &[], None, &[200])?;
        SyncEnvelope::open(&blob, &self.key)
    }
    pub fn upload(&self, bundle: &ChangeBundle) -> Result<String> {
        let blob = SyncEnvelope::seal(bundle, &self.key)?;
        let name = random_blob_name()?;
        self.request(
            "PUT",
            &format!("blobs/{name}"),
            &blob,
            Some("application/octet-stream"),
            &[200, 201],
        )?;
        Ok(name)
    }
    pub fn delete(&self, names: &[String]) -> Result<()> {
        if names.iter().any(|n| !valid_name(n)) {
            return Err(SyncError::Response);
        }
        for chunk in names.chunks(1000) {
            self.request(
                "DELETE",
                "blobs",
                &serde_json::to_vec(&json!({"names":chunk}))?,
                Some("application/json"),
                &[200],
            )?;
        }
        Ok(())
    }
    pub fn usage(&self) -> Result<Usage> {
        Ok(serde_json::from_slice(&self.request(
            "GET",
            "usage",
            &[],
            None,
            &[200],
        )?)?)
    }
}

#[cfg(windows)]
mod winhttp {
    use super::*;
    use std::{
        ffi::c_void,
        ptr::{null, null_mut},
    };
    use windows_sys::Win32::Networking::WinHttp::*;
    struct Handle(*mut c_void);
    impl Handle {
        fn new(h: *mut c_void) -> Result<Self> {
            if h.is_null() {
                Err(io::Error::last_os_error().into())
            } else {
                Ok(Self(h))
            }
        }
    }
    impl Drop for Handle {
        fn drop(&mut self) {
            unsafe {
                WinHttpCloseHandle(self.0);
            }
        }
    }
    fn check(ok: i32) -> Result<()> {
        if ok == 0 {
            Err(io::Error::last_os_error().into())
        } else {
            Ok(())
        }
    }
    fn wide(s: &str) -> Vec<u16> {
        s.encode_utf16().chain([0]).collect()
    }
    pub struct WinHttp;
    impl RelayHttp for WinHttp {
        fn request(
            &self,
            method: &str,
            url: &Url,
            bearer: &str,
            content_type: Option<&str>,
            body: &[u8],
        ) -> Result<(u32, Vec<u8>)> {
            if url.scheme() != "https" || body.len() > MAX_BLOB {
                return Err(SyncError::Response);
            }
            // WinHTTP provides Windows certificate validation and TLS without OpenSSL or a native Rust TLS build dependency.
            unsafe {
                let session = Handle::new(WinHttpOpen(
                    wide("Tell Windows").as_ptr(),
                    WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY,
                    null(),
                    null(),
                    0,
                ))?;
                check(WinHttpSetTimeouts(
                    session.0, 10_000, 10_000, 30_000, 30_000,
                ))?;
                let server = Handle::new(WinHttpConnect(
                    session.0,
                    wide(url.host_str().ok_or(SyncError::Response)?).as_ptr(),
                    url.port_or_known_default().ok_or(SyncError::Response)?,
                    0,
                ))?;
                let path = format!(
                    "{}{}",
                    url.path(),
                    url.query().map(|q| format!("?{q}")).unwrap_or_default()
                );
                let request = Handle::new(WinHttpOpenRequest(
                    server.0,
                    wide(method).as_ptr(),
                    wide(&path).as_ptr(),
                    null(),
                    null(),
                    null(),
                    WINHTTP_FLAG_SECURE,
                ))?;
                let policy = WINHTTP_OPTION_REDIRECT_POLICY_NEVER;
                check(WinHttpSetOption(
                    request.0,
                    WINHTTP_OPTION_REDIRECT_POLICY,
                    (&policy as *const u32).cast(),
                    4,
                ))?;
                let mut headers = format!("Authorization: Bearer {bearer}\r\n");
                if let Some(ty) = content_type {
                    headers.push_str(&format!("Content-Type: {ty}\r\n"));
                }
                check(WinHttpSendRequest(
                    request.0,
                    wide(&headers).as_ptr(),
                    u32::MAX,
                    body.as_ptr().cast(),
                    body.len() as u32,
                    body.len() as u32,
                    0,
                ))?;
                check(WinHttpReceiveResponse(request.0, null_mut()))?;
                let mut code = 0u32;
                let mut size = 4;
                check(WinHttpQueryHeaders(
                    request.0,
                    WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER,
                    null(),
                    (&mut code as *mut u32).cast(),
                    &mut size,
                    null_mut(),
                ))?;
                let mut out = vec![];
                let mut buf = [0u8; 16384];
                loop {
                    let mut count = 0;
                    check(WinHttpReadData(
                        request.0,
                        buf.as_mut_ptr().cast(),
                        buf.len() as u32,
                        &mut count,
                    ))?;
                    if count == 0 {
                        break;
                    }
                    if out.len() + count as usize > MAX_BLOB {
                        return Err(SyncError::TooLarge);
                    }
                    out.extend_from_slice(&buf[..count as usize]);
                }
                Ok((code, out))
            }
        }
    }
}
#[cfg(windows)]
pub use winhttp::WinHttp;

#[derive(Serialize, Deserialize)]
struct Pending {
    name: String,
    bundle: ChangeBundle,
    #[serde(with = "data_b64")]
    blob: Option<Vec<u8>>,
}
#[derive(Default, Serialize, Deserialize)]
struct Replica {
    device: String,
    counter: u64,
    cursor: String,
    records: Vec<SyncRecord>,
    baseline: Vec<Entry>,
    pending: Vec<Pending>,
    // Durable apply journal. On restart, apply only where the current local value still matches the pre-apply value.
    applying: Option<Vec<Entry>>,
}
impl Replica {
    fn merge(&mut self, r: SyncRecord) {
        self.counter = self.counter.max(r.version.counter);
        match self.records.iter_mut().find(|e| e.key == r.key) {
            Some(old) if old.version < r.version => *old = r,
            Some(_) => {}
            None => self.records.push(r),
        }
    }
    fn save(&self, path: &Path) -> Result<()> {
        write_atomic(path, &serde_json::to_vec(self)?)?;
        Ok(())
    }
}
fn supported(kind: &Kind) -> bool {
    matches!(
        kind,
        Kind::Meeting | Kind::Snippet | Kind::GlossaryTerm | Kind::GlossaryAlias
    )
}
fn blocked_key(k: &RecordKey, blocked: &BTreeSet<String>) -> bool {
    (k.kind == Kind::Meeting && blocked.contains(&k.id))
        || (k.kind == Kind::MeetingNote
            && k.id
                .split('/')
                .next()
                .is_some_and(|id| blocked.contains(id)))
}
fn map_entries(v: &[Entry]) -> Entries {
    v.iter().cloned().map(|e| (e.key.clone(), e)).collect()
}
fn projected(r: &SyncRecord) -> Result<Option<Entry>> {
    let Some(data) = &r.payload else {
        return Ok(None);
    };
    let payload = match r.key.kind {
        Kind::Meeting => serde_json::to_vec(&WireMeeting::from_local(
            &serde_json::from_slice::<WireMeeting>(data)?.into_local()?,
        )?)?,
        Kind::Snippet => serde_json::to_vec(&serde_json::from_slice::<WireSnippet>(data)?)?,
        _ => data.clone(),
    };
    Ok(Some(Entry {
        key: r.key.clone(),
        payload,
        profile: r.profile.clone(),
    }))
}

/// Materialize one record without touching unrelated data or protected meetings.
fn apply_record(home: &Path, r: &SyncRecord) -> Result<()> {
    let dir = home.join("data");
    match r.key.kind {
        Kind::GlossaryTerm | Kind::GlossaryAlias => {
            let path = dir.join("glossary.json");
            let mut value: Value = read_json(&path)?;
            if value.is_null() {
                value = json!({});
            }
            let obj = value.as_object_mut().ok_or(SyncError::Record)?;
            let text = r
                .payload
                .as_ref()
                .map(|b| String::from_utf8(b.clone()).map_err(|_| SyncError::Record))
                .transpose()?;
            if r.key.kind == Kind::GlossaryTerm {
                let terms = obj
                    .entry("terms")
                    .or_insert_with(|| json!([]))
                    .as_array_mut()
                    .ok_or(SyncError::Record)?;
                terms.retain(|t| t.as_str().is_none_or(|s| heard_key(s) != r.key.id));
                if let Some(t) = text {
                    terms.push(json!(t));
                }
            } else {
                let aliases = obj
                    .entry("aliases")
                    .or_insert_with(|| json!({}))
                    .as_object_mut()
                    .ok_or(SyncError::Record)?;
                if let Some(t) = text {
                    aliases.insert(r.key.id.clone(), json!(t));
                } else {
                    aliases.remove(&r.key.id);
                }
            }
            write_atomic(&path, &serde_json::to_vec_pretty(&value)?)?;
        }
        Kind::Snippet => {
            let path = dir.join("snippets.json");
            let mut file: SnippetFile = read_json(&path)?;
            let old = file.snippets.iter().find(|s| s.id == r.key.id).cloned();
            file.snippets.retain(|s| s.id != r.key.id);
            if let Some(data) = &r.payload {
                let sn: WireSnippet = serde_json::from_slice(data)?;
                file.snippets.push(Snippet {
                    id: sn.id,
                    trigger: sn.trigger,
                    text: sn.text,
                    updated: sn.updated,
                    rev: old.as_ref().map(|s| s.rev.saturating_add(1)).unwrap_or(1),
                    device: r.version.device.clone(),
                    deleted: false,
                });
            } else if let Some(mut s) = old {
                s.rev = s.rev.saturating_add(1);
                s.deleted = true;
                s.device = r.version.device.clone();
                file.snippets.push(s);
            }
            write_atomic(&path, &serde_json::to_vec_pretty(&file)?)?;
        }
        Kind::Meeting => {
            let store = MeetingStore::new(home);
            if store
                .get_optional(&r.key.id)?
                .is_some_and(|m| m.privacy == MeetingPrivacy::Local || !m.finished)
            {
                return Ok(());
            }
            if let Some(data) = &r.payload {
                let wire: WireMeeting = serde_json::from_slice(data)?;
                let existing = store.get_optional(&wire.id)?;
                store.save(&wire.into_local_merging(existing)?)?;
            } else {
                store.delete_standard(&r.key.id)?;
            }
        }
        _ => {}
    }
    Ok(())
}

fn finish_apply(home: &Path, replica: &mut Replica, state: &Path) -> Result<()> {
    let Some(before) = replica.applying.as_ref() else {
        return Ok(());
    };
    let before = map_entries(before);
    let (mut current, blocked) = snapshot(home)?;
    let mut target = Entries::new();
    for r in replica
        .records
        .iter()
        .filter(|r| supported(&r.key.kind) && !blocked_key(&r.key, &blocked))
    {
        let desired = projected(r)?;
        // Journal replay is idempotent, and a concurrently edited item remains local for the next round.
        if current.get(&r.key) == before.get(&r.key) && current.get(&r.key) != desired.as_ref() {
            apply_record(home, r)?;
            if let Some(e) = &desired {
                current.insert(r.key.clone(), e.clone());
            } else {
                current.remove(&r.key);
            }
        }
        if let Some(e) = desired {
            target.insert(r.key.clone(), e);
        }
    }
    replica.baseline = target.into_values().collect();
    replica.applying = None;
    replica.save(state)
}

#[derive(Debug, Default, PartialEq, Eq)]
pub struct SyncReport {
    pub uploaded: usize,
    pub downloaded: usize,
}

/// One blocking sync round. Call from a worker with serialized access to the local stores.
/// Pairing/key persistence belongs to the host (e.g. Windows Credential Manager).
/// The per-vault replica retains the Lamport clock, cursor and retryable sealed outbox.
pub fn sync_once<H: RelayHttp>(home: &Path, relay: &RelayClient<H>) -> Result<SyncReport> {
    static SYNC_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());
    let _lock = SYNC_LOCK.lock().map_err(|_| SyncError::LocalChange)?;
    let state = home
        .join("data/sync")
        .join(relay.key.vault_id())
        .join("replica.json");
    let mut replica: Replica = read_json(&state)?;
    if replica.device.is_empty() {
        replica.device = uuid_v4();
        replica.cursor = "0".into();
    }
    finish_apply(home, &mut replica, &state)?;
    let (local, blocked) = snapshot(home)?;
    // Never retain a protected meeting in the staging area, even if an earlier incarnation was standard.
    replica.records.retain(|r| !blocked_key(&r.key, &blocked));
    replica.baseline.retain(|e| !blocked_key(&e.key, &blocked));
    for p in &mut replica.pending {
        let previous = p.bundle.records.len();
        p.bundle.records.retain(|r| !blocked_key(&r.key, &blocked));
        if p.bundle.records.len() != previous {
            p.name = random_blob_name()?;
            p.blob = None;
        }
    }
    replica.pending.retain(|p| !p.bundle.records.is_empty());
    let baseline = map_entries(&replica.baseline);
    let keys: BTreeSet<_> = local.keys().chain(baseline.keys()).cloned().collect();
    let mut staged = vec![];
    for key in keys {
        let now = local.get(&key);
        let old = baseline.get(&key);
        if now == old {
            continue;
        }
        replica.counter = replica.counter.checked_add(1).ok_or(SyncError::Record)?;
        let r = SyncRecord {
            key,
            version: Version {
                counter: replica.counter,
                device: replica.device.clone(),
            },
            payload: now.map(|e| e.payload.clone()),
            profile: now.or(old).and_then(|e| e.profile.clone()),
            op: format!("{}:{}", replica.device, replica.counter),
            extensions: BTreeMap::from([(
                "at".into(),
                json!(chrono::Utc::now().timestamp_millis() as f64 / 1000.),
            )]),
        };
        r.validate()?;
        replica.merge(r.clone());
        staged.push(r);
    }
    // Split into bounded bundles based on encoded size, without losing oversized individual records.
    let mut batch = vec![];
    let mut size = 0;
    let flush = |records: &mut Vec<SyncRecord>, replica: &mut Replica| -> Result<()> {
        if records.is_empty() {
            return Ok(());
        }
        let bundle = ChangeBundle {
            id: uuid_v4(),
            device: replica.device.clone(),
            records: std::mem::take(records),
            snapshot: None,
        };
        let blob = SyncEnvelope::seal(&bundle, &relay.key)?;
        replica.pending.push(Pending {
            name: random_blob_name()?,
            bundle,
            blob: Some(blob),
        });
        Ok(())
    };
    for r in staged {
        let n = serde_json::to_vec(&r)?.len() + 1;
        if size + n > 4 * 1024 * 1024 {
            flush(&mut batch, &mut replica)?;
            size = 0;
        }
        size += n;
        batch.push(r);
    }
    flush(&mut batch, &mut replica)?;
    replica.baseline = local.values().cloned().collect();
    replica.save(&state)?;
    let mut report = SyncReport::default();
    while !replica.pending.is_empty() {
        // Recheck privacy immediately before the network call, also on crash recovery.
        let (current, blocked_now) = snapshot(home)?;
        if current != local || blocked_now != blocked {
            return Err(SyncError::LocalChange);
        }
        let p = &mut replica.pending[0];
        if p.blob.is_none() {
            p.blob = Some(SyncEnvelope::seal(&p.bundle, &relay.key)?);
            replica.save(&state)?;
        }
        let blob = replica.pending[0].blob.as_ref().unwrap();
        // Verify persisted bytes against the staged bundle before sending them.
        let bundle = SyncEnvelope::open(blob, &relay.key)?;
        if bundle != replica.pending[0].bundle {
            return Err(SyncError::Record);
        }
        let name = &replica.pending[0].name;
        if !valid_name(name) {
            return Err(SyncError::Record);
        }
        relay.request(
            "PUT",
            &format!("blobs/{name}"),
            blob,
            Some("application/octet-stream"),
            &[200, 201],
        )?;
        replica.pending.remove(0);
        replica.save(&state)?;
        report.uploaded += 1;
    }
    loop {
        let page = relay.list(&replica.cursor)?;
        for item in page.items {
            let bundle = relay.download(&item.name)?;
            for r in bundle.records {
                replica.counter = replica.counter.max(r.version.counter);
                // Keep unsupported kinds on Mac/iOS; do not interpret, delete or re-upload them.
                if supported(&r.key.kind) && !blocked_key(&r.key, &blocked) {
                    replica.merge(r);
                }
            }
            report.downloaded += 1;
        }
        replica.cursor = page.next;
        if !page.more {
            break;
        }
    }
    replica.applying = Some(local.into_values().collect());
    replica.save(&state)?;
    finish_apply(home, &mut replica, &state)?;
    Ok(report)
}

#[cfg(test)]
mod tests {
    use super::*;
    fn decode_hex(s: &str) -> Vec<u8> {
        (0..s.len())
            .step_by(2)
            .map(|i| u8::from_str_radix(&s[i..i + 2], 16).unwrap())
            .collect()
    }
    #[test]
    fn swift_contract_vectors() {
        let v: Value =
            serde_json::from_str(include_str!("../../../contract/tsb1-vectors.json")).unwrap();
        let s = |v: &Value, k: &str| v[k].as_str().unwrap().to_owned();
        assert_eq!(
            hex(&Sha256::digest(WORDS.as_bytes())),
            s(&v, "bip39_wordlist_sha256")
        );
        for k in v["keys"].as_array().unwrap() {
            let key = SyncKey::from_root(decode_hex(&s(k, "root")).try_into().unwrap());
            assert_eq!(json!(key.words()), k["words"]);
            assert!(SyncKey::from_phrase(&key.phrase().to_uppercase()).unwrap() == key);
            let prefixes = key
                .words()
                .iter()
                .map(|w| &w[..w.len().min(4)])
                .collect::<Vec<_>>()
                .join("-");
            assert!(SyncKey::from_phrase(&prefixes).unwrap() == key);
            assert_eq!(key.vault_id(), s(k, "vault_id"));
            assert_eq!(key.relay_token(), s(k, "relay_token"));
            assert_eq!(key.relay_token_sha256(), s(k, "relay_token_sha256"));
            for (label, field) in [
                ("bundle-key", "bundle_key"),
                ("peer-auth", "peer_auth"),
                ("replica", "replica_key"),
            ] {
                assert_eq!(hex(&key.derive::<32>(label)), s(k, field));
            }
            let pair = SyncPairing::new(key.clone(), None).unwrap();
            assert_eq!(pair.uri(), s(k, "pairing_uri"));
            assert!(SyncPairing::from_uri(&pair.uri()).unwrap() == pair);
        }
        assert!(SyncKey::from_phrase(&["abandon"; 12].join(" ")).is_err());
        for b in v["blobs"].as_array().unwrap() {
            let key = SyncKey::from_root(decode_hex(&s(b, "root")).try_into().unwrap());
            let payload = s(b, "payload");
            let actual = SyncEnvelope::seal_with(
                payload.as_bytes(),
                &key,
                decode_hex(&s(b, "blob_id")).try_into().unwrap(),
                decode_hex(&s(b, "nonce")).try_into().unwrap(),
            )
            .unwrap();
            assert_eq!(actual, decode_hex(&s(b, "blob")));
            assert_eq!(
                SyncEnvelope::open_payload(&actual, &key).unwrap(),
                payload.as_bytes()
            );
            let mut bad = actual;
            bad[33] ^= 1;
            assert!(SyncEnvelope::open_payload(&bad, &key).is_err());
        }
    }
    #[test]
    fn pairing_custom_relay_and_qr() {
        let p = SyncPairing::new(
            SyncKey::random().unwrap(),
            Some("https://example.org/custom"),
        )
        .unwrap();
        assert!(SyncPairing::from_uri(&p.uri()).unwrap() == p);
        assert!(p
            .qr_svg()
            .unwrap()
            .contains("shape-rendering=\"crispEdges\""));
        assert!(SyncPairing::new(p.key, None).is_ok());
    }
    #[derive(Default)]
    struct MockRelay(std::sync::Mutex<Vec<(String, Vec<u8>)>>);
    impl RelayHttp for &MockRelay {
        fn request(
            &self,
            method: &str,
            url: &Url,
            bearer: &str,
            content_type: Option<&str>,
            body: &[u8],
        ) -> Result<(u32, Vec<u8>)> {
            assert_eq!(bearer, SyncKey::from_root([0; 16]).relay_token());
            assert!(url
                .path()
                .starts_with("/v1/vault/02bf146bf4f2055c7314c5c80e7129a2/blobs"));
            let mut blobs = self.0.lock().unwrap();
            if method == "PUT" {
                assert_eq!(content_type, Some("application/octet-stream"));
                assert!(SyncEnvelope::has_sealed_shape(body));
                let name = url.path_segments().unwrap().next_back().unwrap().to_owned();
                assert_ne!(
                    name,
                    format!("{}.tsb", hex(&body[4..20])),
                    "blob name is independent from envelope ID"
                );
                if let Some((_, old)) = blobs.iter().find(|(n, _)| n == &name) {
                    assert_eq!(old, body);
                    return Ok((200, vec![]));
                }
                blobs.push((name, body.to_vec()));
                return Ok((201, vec![]));
            }
            if let Some((name, data)) = blobs.iter().find(|(n, _)| url.path().ends_with(n)) {
                assert!(valid_name(name));
                return Ok((200, data.clone()));
            }
            let after: usize = url
                .query_pairs()
                .find(|(k, _)| k == "after")
                .unwrap()
                .1
                .parse()
                .unwrap();
            let items: Vec<_> = blobs
                .iter()
                .enumerate()
                .skip(after)
                .take(1)
                .map(|(i, (name, b))| json!({"name":name,"size":b.len(),"seq":(i+1).to_string()}))
                .collect();
            let next = after + items.len();
            Ok((
                200,
                serde_json::to_vec(
                    &json!({"items":items,"next":next.to_string(),"more":next<blobs.len()}),
                )?,
            ))
        }
    }
    #[test]
    fn delete_route_chunks_and_rejects_bad_names() {
        #[derive(Default)]
        struct Probe(std::sync::Mutex<Vec<usize>>);
        impl RelayHttp for &Probe {
            fn request(
                &self,
                method: &str,
                url: &Url,
                bearer: &str,
                content_type: Option<&str>,
                body: &[u8],
            ) -> Result<(u32, Vec<u8>)> {
                assert_eq!(method, "DELETE");
                assert_eq!(
                    url.path(),
                    "/v1/vault/02bf146bf4f2055c7314c5c80e7129a2/blobs"
                );
                assert_eq!(bearer, SyncKey::from_root([0; 16]).relay_token());
                assert_eq!(content_type, Some("application/json"));
                let body: Value = serde_json::from_slice(body)?;
                self.0
                    .lock()
                    .unwrap()
                    .push(body["names"].as_array().unwrap().len());
                Ok((200, vec![]))
            }
        }
        let probe = Probe::default();
        let pair = SyncPairing::new(SyncKey::from_root([0; 16]), None).unwrap();
        let relay = RelayClient::new(&pair, &probe).unwrap();
        assert!(relay.delete(&["../bad".into()]).is_err());
        let names: Vec<_> = (0..1001).map(|i| format!("{i:032x}.tsb")).collect();
        relay.delete(&names).unwrap();
        assert_eq!(*probe.0.lock().unwrap(), vec![1000, 1]);
    }

    #[test]
    fn lost_upload_response_retries_identical_blob() {
        struct LostReply<'a> {
            inner: &'a MockRelay,
            fail: std::sync::atomic::AtomicBool,
        }
        impl RelayHttp for LostReply<'_> {
            fn request(
                &self,
                method: &str,
                url: &Url,
                bearer: &str,
                content_type: Option<&str>,
                body: &[u8],
            ) -> Result<(u32, Vec<u8>)> {
                let response = self
                    .inner
                    .request(method, url, bearer, content_type, body)?;
                if method == "PUT" && self.fail.swap(false, std::sync::atomic::Ordering::Relaxed) {
                    return Err(SyncError::Io(io::ErrorKind::ConnectionReset.into()));
                }
                Ok(response)
            }
        }
        let tmp = tempfile::tempdir().unwrap();
        write_atomic(
            &tmp.path().join("data/glossary.json"),
            br#"{"terms":["Tell"]}"#,
        )
        .unwrap();
        let http = MockRelay::default();
        let p = SyncPairing::new(SyncKey::from_root([0; 16]), None).unwrap();
        let relay = RelayClient::new(
            &p,
            LostReply {
                inner: &http,
                fail: true.into(),
            },
        )
        .unwrap();
        assert!(sync_once(tmp.path(), &relay).is_err());
        assert_eq!(http.0.lock().unwrap().len(), 1);
        assert_eq!(sync_once(tmp.path(), &relay).unwrap().uploaded, 1);
        assert_eq!(
            http.0.lock().unwrap().len(),
            1,
            "same sealed bytes and name reused"
        );
        assert_eq!(
            sync_once(tmp.path(), &relay).unwrap(),
            SyncReport::default()
        );
    }

    #[test]
    fn forged_profile_and_colliding_local_id_cannot_replace_local_meeting() {
        let tmp = tempfile::tempdir().unwrap();
        let store = MeetingStore::new(tmp.path());
        let mut local = Meeting::new(MeetingPrivacy::Local, 1.);
        local.title = "Lokal".into();
        local.finished = true;
        store.save(&local).unwrap();
        let mut standard = Meeting::new(MeetingPrivacy::Standard, 1.);
        standard.id = local.id.clone();
        standard.title = "Remote".into();
        standard.finished = true;
        let wire = WireMeeting::from_local(&standard).unwrap();
        let mut record = SyncRecord {
            key: RecordKey {
                kind: Kind::Meeting,
                id: local.id.clone(),
            },
            version: Version {
                counter: 5,
                device: "remote".into(),
            },
            payload: Some(serde_json::to_vec(&wire).unwrap()),
            profile: Some("point".into()),
            op: "remote:5".into(),
            extensions: BTreeMap::new(),
        };
        let pair = SyncPairing::new(SyncKey::from_root([0; 16]), None).unwrap();
        let http = MockRelay::default();
        let relay = RelayClient::new(&pair, &http).unwrap();
        let bundle = |r| ChangeBundle {
            id: "bundle".into(),
            device: "remote".into(),
            records: vec![r],
            snapshot: None,
        };
        assert!(relay.upload(&bundle(record.clone())).is_err());
        assert!(http.0.lock().unwrap().is_empty());
        record.profile = Some("privat".into());
        relay.upload(&bundle(record)).unwrap();
        assert_eq!(sync_once(tmp.path(), &relay).unwrap().uploaded, 0);
        assert_eq!(store.get_optional(&local.id).unwrap().unwrap(), local);
        let state = fs::read(
            tmp.path()
                .join("data/sync")
                .join(pair.key.vault_id())
                .join("replica.json"),
        )
        .unwrap();
        assert!(!String::from_utf8_lossy(&state).contains(&local.id));
    }

    #[test]
    fn remote_title_change_keeps_local_notes_and_fields() {
        let tmp = tempfile::tempdir().unwrap();
        let store = MeetingStore::new(tmp.path());
        let mut local = Meeting::new(MeetingPrivacy::Standard, 10.);
        local.title = "Alt".into();
        local.finished = true;
        local.duration_sec = 5.;
        local
            .segments
            .push(MeetingSegment::new(0., 2., Speaker::Du, "Hallo".into()));
        local.consent = Some(crate::meetings::RecordingConsent {
            given_at: 9.,
            by: crate::meetings::ConsentChannel::Verbal,
        });
        store.save(&local).unwrap();
        let with_note = store.write_note(&local.id, None, "Wichtige Notiz", 2.).unwrap();
        let with_synthesis = store.synthesize(&local.id).unwrap();
        assert_eq!(with_synthesis.notes, with_note.notes);

        let mut remote = Meeting::new(MeetingPrivacy::Standard, 10.);
        remote.id = local.id.clone();
        remote.title = "Neuer Titel".into();
        remote.finished = true;
        remote.duration_sec = 5.;
        remote.segments = local.segments.clone();
        let wire = WireMeeting::from_local(&remote).unwrap();
        let rec = SyncRecord {
            key: RecordKey {
                kind: Kind::Meeting,
                id: local.id.clone(),
            },
            version: Version {
                counter: 2,
                device: "remote".into(),
            },
            payload: Some(serde_json::to_vec(&wire).unwrap()),
            profile: Some("privat".into()),
            op: "remote:2".into(),
            extensions: BTreeMap::new(),
        };
        apply_record(tmp.path(), &rec).unwrap();
        let merged = store.get_optional(&local.id).unwrap().unwrap();
        assert_eq!(merged.title, "Neuer Titel");
        assert_eq!(merged.notes, with_synthesis.notes, "lokale Notizen bleiben erhalten");
        assert_eq!(merged.synthesis, with_synthesis.synthesis, "lokale Synthese bleibt erhalten");
        assert_eq!(merged.consent, local.consent, "Einwilligung bleibt erhalten");
        assert_eq!(merged.segments.len(), 1);
        assert_eq!(merged.segments[0].text, "Hallo");
    }

    #[test]
    fn removing_one_of_many_glossary_terms_syncs_only_that_deletion() {
        let a = tempfile::tempdir().unwrap();
        let b = tempfile::tempdir().unwrap();
        let terms: Vec<String> = (0..550).map(|i| format!("Begriff{i}")).collect();
        write_atomic(
            &a.path().join("data/glossary.json"),
            &serde_json::to_vec(&json!({"terms": terms})).unwrap(),
        )
        .unwrap();
        let http = MockRelay::default();
        let p = SyncPairing::new(SyncKey::from_root([0; 16]), None).unwrap();
        let relay = RelayClient::new(&p, &http).unwrap();
        assert_eq!(sync_once(a.path(), &relay).unwrap().uploaded, 1);
        assert!(tell_core::glossary::GlossaryStore::at_home(a.path()).remove_term("Begriff0"));
        assert_eq!(
            sync_once(a.path(), &relay).unwrap().uploaded,
            1,
            "nur die eine Löschung geht hoch, keine Löschmarker für Begriffe ab 501"
        );
        assert_eq!(sync_once(b.path(), &relay).unwrap().uploaded, 0);
        let g = tell_core::glossary::GlossaryStore::at_home(b.path()).load();
        assert_eq!(g.terms.len(), 549);
        assert!(!g.terms.iter().any(|t| t == "Begriff0"));
        assert!(g.terms.iter().any(|t| t == "Begriff549"));
        assert_eq!(sync_once(a.path(), &relay).unwrap(), SyncReport::default());
    }

    #[test]
    fn sync_roundtrip_and_local_zero_leak() {
        let a = tempfile::tempdir().unwrap();
        let b = tempfile::tempdir().unwrap();
        let store = MeetingStore::new(a.path());
        let mut local = Meeting::new(MeetingPrivacy::Local, 1.);
        local.title = "NEVER LEAK".into();
        local.finished = true;
        store.save(&local).unwrap();
        let mut standard = Meeting::new(MeetingPrivacy::Standard, 2.);
        standard.title = "Share me".into();
        standard.finished = true;
        standard.duration_sec = 5.;
        standard.markers.push(crate::meetings::MeetingMarker {
            ts_sec: 1.,
            text: "Entscheidung".into(),
        });
        standard
            .segments
            .push(MeetingSegment::new(0., 2., Speaker::Du, "Hallo".into()));
        store.save(&standard).unwrap();
        write_atomic(
            &a.path().join("data/glossary.json"),
            br#"{"terms":["Tell"],"aliases":{"tel":"Tell"},"pending":{"private":1}}"#,
        )
        .unwrap();
        let sn = SnippetFile {
            snippets: vec![Snippet {
                id: "sn1".into(),
                trigger: "hallo".into(),
                text: "Hallo".into(),
                updated: 1.,
                rev: 1,
                device: "a".into(),
                deleted: false,
            }],
            ..Default::default()
        };
        write_atomic(
            &a.path().join("data/snippets.json"),
            &serde_json::to_vec(&sn).unwrap(),
        )
        .unwrap();
        let http = MockRelay::default();
        let p = SyncPairing::new(SyncKey::from_root([0; 16]), None).unwrap();
        let relay = RelayClient::new(&p, &http).unwrap();
        assert_eq!(sync_once(a.path(), &relay).unwrap().uploaded, 1);
        for (_, blob) in http.0.lock().unwrap().iter() {
            let plain = SyncEnvelope::open_payload(blob, &p.key).unwrap();
            assert!(!String::from_utf8_lossy(&plain).contains(&local.id));
            let bundle = SyncEnvelope::open(blob, &p.key).unwrap();
            assert_eq!(bundle.records.len(), 4);
            assert!(bundle.records.iter().all(|r| r.key.id != local.id
                && !String::from_utf8_lossy(r.payload.as_ref().unwrap()).contains("NEVER LEAK")));
        }
        assert_eq!(sync_once(b.path(), &relay).unwrap().uploaded, 0);
        let imported = MeetingStore::new(b.path()).list().unwrap().remove(0);
        assert_eq!(imported.title, "Share me");
        assert_eq!(imported.markers, standard.markers);
        assert_eq!(imported.duration_sec, 5.);
        assert_eq!(imported.segments[0].speaker, Speaker::Du);
        assert_eq!(sync_once(b.path(), &relay).unwrap(), SyncReport::default());
        let (entries, _) = snapshot(b.path()).unwrap();
        assert_eq!(entries.len(), 4);
        assert_eq!(sync_once(a.path(), &relay).unwrap(), SyncReport::default());
    }
}
