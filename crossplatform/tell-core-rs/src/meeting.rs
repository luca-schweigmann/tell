//! Shared wire states. The desktop stores the terminal notice with the transcript.
use serde::{Deserialize, Serialize};
use std::path::Path;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Phase {
    Recording,
    FinalizingAudio,
    Transcribing,
    Ready,
    PartialRecovery,
    FailedRetryable,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Lifecycle {
    pub phase: Phase,
    pub changed_at_ms: i64,
    pub notice_id: Option<String>,
}

impl Lifecycle {
    pub fn new(phase: Phase, changed_at_ms: i64) -> Self {
        let terminal = matches!(
            phase,
            Phase::Ready | Phase::PartialRecovery | Phase::FailedRetryable
        );
        Self {
            phase,
            changed_at_ms,
            notice_id: terminal.then(crate::fsutil::uuid_v4),
        }
    }
}

pub fn exportable(privacy: &str, profile: Option<&str>) -> bool {
    privacy == "standard" && matches!(profile, None | Some("privat" | "genai"))
}

// Re-open the authoritative record before every attempt, including process restart.
pub(crate) fn permits_delivery(home: &Path, id: &str) -> bool {
    #[derive(Deserialize)]
    struct Identity {
        id: String,
        privacy: String,
        sync_profile: Option<String>,
    }
    if !valid_id(id) {
        return false;
    }
    std::fs::read(home.join("data/meetings").join(format!("{id}.json")))
        .ok()
        .filter(|b| b.iter().find(|c| !c.is_ascii_whitespace()) == Some(&b'{'))
        .and_then(|b| serde_json::from_slice::<Identity>(&b).ok())
        .is_some_and(|m| m.id == id && exportable(&m.privacy, m.sync_profile.as_deref()))
}

// IDs are used as path components on Windows too (no alternate data streams or reserved device names).
pub fn valid_id(id: &str) -> bool {
    if id.is_empty()
        || id.len() > 128
        || !id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
    {
        return false;
    }
    let up = id.to_ascii_uppercase();
    !matches!(
        up.as_str(),
        "CON" | "PRN" | "AUX" | "NUL" | "CONIN" | "CONOUT"
    ) && !(up.len() == 4
        && (up.starts_with("COM") || up.starts_with("LPT"))
        && up.as_bytes()[3].is_ascii_digit())
}
