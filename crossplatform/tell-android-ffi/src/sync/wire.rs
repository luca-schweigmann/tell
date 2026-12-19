use super::tsb1;
use crate::{
    meetings::{self, Marker, Meeting, Profile, Segment, Status},
    Result,
};
use base64::{engine::general_purpose::STANDARD, Engine};
use serde::{de::DeserializeOwned, Deserialize, Serialize};
use serde_json::json;
use tell_core::glossary::{heard_key, valid_term};

pub(super) fn sorted_json(data: &impl Serialize) -> Result<Vec<u8>> {
    let value = serde_json::to_value(data).map_err(|_| "record")?;
    serde_json::to_vec(&value).map_err(|_| "record")
}

pub(super) fn encode(data: &impl Serialize) -> Result<String> {
    Ok(STANDARD.encode(sorted_json(data)?))
}
pub(super) fn decode<T: DeserializeOwned>(data: &str) -> Result<T> {
    serde_json::from_slice(&STANDARD.decode(data).map_err(|_| "record")?).map_err(|_| "record")
}
pub(super) fn word(data: &str) -> Result<String> {
    String::from_utf8(STANDARD.decode(data).map_err(|_| "record")?).map_err(|_| "record")
}

#[derive(Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub(super) enum SharedProfile {
    Privat,
    Genai,
}

#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) enum Kind {
    Document,
    GlossaryAlias,
    GlossaryTerm,
    Meeting,
    MeetingNote,
    Snippet,
}

impl Kind {
    pub fn merges_text(self) -> bool {
        matches!(self, Self::MeetingNote | Self::Document)
    }
}

#[derive(Clone, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct RecordKey {
    pub kind: Kind,
    pub id: String,
}

impl RecordKey {
    pub fn new(kind: Kind, id: impl Into<String>) -> Self {
        Self {
            kind,
            id: id.into(),
        }
    }
    pub fn meeting_id(&self) -> Option<&str> {
        match self.kind {
            Kind::Meeting => Some(&self.id),
            Kind::MeetingNote => self.id.split_once('/').map(|(id, _)| id),
            _ => None,
        }
    }

    fn valid(&self) -> bool {
        if self.id.is_empty() || self.id.len() > 1024 {
            return false;
        }
        match self.kind {
            Kind::Meeting => meetings::valid_id(&self.id),
            Kind::MeetingNote => self
                .id
                .split_once('/')
                .is_some_and(|(m, n)| meetings::valid_id(m) && !n.is_empty()),
            Kind::GlossaryTerm | Kind::GlossaryAlias => valid_term(&self.id),
            _ => true,
        }
    }
}

#[derive(Clone, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Version {
    pub counter: u64,
    pub device: String,
}

impl Version {
    fn valid(&self) -> bool {
        self.counter < u64::MAX - 1 && !self.device.is_empty() && self.device.len() <= 512
    }
}
#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Base {
    pub version: Version,
    pub text: String,
}

#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Record {
    pub key: RecordKey,
    pub version: Version,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub payload: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub profile: Option<SharedProfile>,
    pub op: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub at: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub base: Option<Base>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub ancestry: Vec<Version>,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Snapshot {
    pub covers: Vec<String>,
    pub parts: Vec<String>,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Bundle {
    pub id: String,
    pub device: String,
    pub records: Vec<Record>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub snapshot: Option<Snapshot>,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct WireSnippet {
    pub id: String,
    pub trigger: String,
    pub text: String,
    pub updated: f64,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct WireText {
    pub id: String,
    #[serde(rename = "meetingID", skip_serializing_if = "Option::is_none")]
    pub meeting_id: Option<String>,
    pub title: String,
    pub text: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub profile: Option<SharedProfile>,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct WireMeeting {
    pub id: String,
    pub title: String,
    pub started: f64,
    pub profile: SharedProfile,
    pub segments: Vec<Segment>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub meta: Option<String>,
}

// Decode only the fields needed for Android. The complete original JSON is
// retained so an edit on another device keeps its attribution and anchors.
#[derive(Default, Deserialize)]
#[serde(default, rename_all = "camelCase")]
struct MeetingMetadata {
    ended_at: Option<f64>,
    markers: Vec<Marker>,
    #[serde(alias = "local_only")]
    local_only: bool,
    #[serde(alias = "privacyProfile", alias = "privacy_profile")]
    profile: Option<SharedProfile>,
}

impl WireMeeting {
    pub fn from_local(m: Meeting) -> Result<Self> {
        if m.protected() || m.status != Status::Complete {
            return Err("privacy");
        }
        let profile = match m.privacy_profile {
            Profile::Privat => SharedProfile::Privat,
            Profile::Genai => SharedProfile::Genai,
            _ => return Err("privacy"),
        };
        let meta = if let Some(consent) = m.consent {
            let details = (1..=m.segments.len())
                .map(|i| {
                    json!({
                        "id": format!("s{i:03}"), "source": {"room": {}},
                        "attribution": {
                            "speakerId": "room", "label": "Raum",
                            "status": "unknown", "evidence": "Android"
                        },
                        "confidence": 1.0, "flags": []
                    })
                })
                .collect::<Vec<_>>();
            let metadata = json!({
                "schemaVersion": 1, "endedAt": m.started + m.duration_sec,
                "consent": {"mode": "consentAudio", "givenAt": m.started, "by": consent},
                "owner": {"name": "Ich"}, "attendees": [], "markers": m.markers,
                "segments": details, "notes": []
            });
            Some(metadata.to_string())
        } else {
            m.imported_meta
        };
        Ok(Self {
            id: m.id,
            title: m.title,
            started: m.started,
            profile,
            segments: m.segments,
            meta,
        })
    }

    fn metadata(&self) -> Result<MeetingMetadata> {
        let Some(meta) = &self.meta else {
            return Ok(MeetingMetadata::default());
        };
        let m: MeetingMetadata = serde_json::from_str(meta).map_err(|_| "record")?;
        if m.local_only || m.profile.is_some_and(|p| p != self.profile) {
            return Err("privacy");
        }
        if m.markers.iter().any(|marker| marker.t < 0.)
            || m.ended_at
                .is_some_and(|end| !(end - self.started).is_finite())
        {
            return Err("record");
        }
        Ok(m)
    }

    pub fn into_local(self) -> Result<Meeting> {
        let meta = self.metadata()?;
        let markers = meta.markers;
        let end = meta.ended_at.unwrap_or(self.started);
        let duration_sec = self
            .segments
            .iter()
            .map(|s| s.end)
            .chain(markers.iter().map(|m| m.t))
            .fold(0f64.max(end - self.started), f64::max);
        let privacy_profile = match self.profile {
            SharedProfile::Privat => Profile::Privat,
            SharedProfile::Genai => Profile::Genai,
        };
        Ok(Meeting {
            id: self.id,
            title: self.title,
            started: self.started,
            privacy_profile,
            local_only: false,
            status: Status::Complete,
            duration_sec,
            segments: self.segments,
            markers,
            consent: None,
            decoded_samples: 0,
            partial_text: None,
            imported_meta: self.meta,
        })
    }
}

impl Record {
    // Compare canonical payloads, even when peers escape slashes or emit whole
    // seconds as JSON integers. Otherwise an import would become a local edit.
    pub fn validate(&mut self) -> Result<()> {
        if !self.key.valid()
            || !self.version.valid()
            || self.op.is_empty()
            || self.ancestry.iter().any(|v| !v.valid())
            || self.base.as_ref().is_some_and(|b| !b.version.valid())
            || (!self.key.kind.merges_text() && (self.base.is_some() || !self.ancestry.is_empty()))
        {
            return Err("record");
        }
        let Some(data) = self.payload.as_mut() else {
            return Ok(());
        };
        match self.key.kind {
            Kind::Meeting => {
                let m: WireMeeting = decode(data)?;
                if m.id != self.key.id || Some(m.profile) != self.profile {
                    return Err("privacy");
                }
                m.metadata()?;
                if m.segments.iter().any(|s| s.start < 0. || s.end < s.start) {
                    return Err("record");
                }
                *data = encode(&m)?;
            }
            Kind::MeetingNote | Kind::Document => {
                let t: WireText = decode(data)?;
                if t.id != self.key.id
                    || t.profile != self.profile
                    || t.meeting_id.as_deref() != self.key.meeting_id()
                    || (self.key.kind == Kind::MeetingNote && self.profile.is_none())
                {
                    return Err("privacy");
                }
                *data = encode(&t)?;
            }
            Kind::Snippet => {
                let s: WireSnippet = decode(data)?;
                if s.id != self.key.id || s.trigger.trim().is_empty() {
                    return Err("record");
                }
                *data = encode(&s)?;
            }
            Kind::GlossaryAlias | Kind::GlossaryTerm => {
                let text = word(data)?;
                if !valid_term(&text)
                    || (self.key.kind == Kind::GlossaryTerm && heard_key(&text) != self.key.id)
                {
                    return Err("record");
                }
            }
        }
        Ok(())
    }
}

impl Bundle {
    pub fn open(key: &tsb1::Key, blob: &[u8]) -> Result<Self> {
        let mut b: Self = serde_json::from_slice(&key.open(blob)?).map_err(|_| "bundle")?;
        if b.id.is_empty()
            || b.device.is_empty()
            || b.snapshot.as_ref().is_some_and(|s| {
                s.parts
                    .iter()
                    .chain(&s.covers)
                    .any(|n| !tsb1::valid_name(n))
            })
        {
            return Err("bundle");
        }
        b.records.iter_mut().try_for_each(Record::validate)?;
        Ok(b)
    }
}
