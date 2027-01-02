//! Shared wire states. The desktop stores the terminal notice with the transcript.
use serde::{Deserialize, Serialize};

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

/// Aufnahme pausiert oder fortgesetzt. Die Namen sind die des Mac (`TimelineMarker.Kind`), dort steht dazu dasselbe Wort als `detail`.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum PauseMark {
    #[serde(rename = "trackStopped")]
    Paused,
    #[serde(rename = "trackStarted")]
    Resumed,
}

impl PauseMark {
    pub fn label(self) -> &'static str {
        match self {
            Self::Paused => "Pausiert",
            Self::Resumed => "Fortgesetzt",
        }
    }
    /// Der Mac nutzt beide Arten auch für Gerätewechsel, deshalb zählt das Wort mit.
    pub fn from_wire(kind: &str, detail: &str) -> Option<Self> {
        serde_json::from_value::<Self>(kind.into()).ok().filter(|mark| mark.label() == detail)
    }
}

/// Pausen eines Meetings (wie `MeetingPauses` auf dem Mac). Die Zeitachse ist die Uhrzeit seit dem Start und läuft in der
/// Pause weiter; aufgenommen ist nur, was außerhalb der Pausen liegt. Einzige Quelle sind die Marken im Meeting.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Pauses(Vec<(f64, Option<f64>)>);

impl Pauses {
    pub fn new(marks: impl IntoIterator<Item = (f64, PauseMark)>) -> Self {
        let mut marks: Vec<_> = marks.into_iter().collect();
        marks.sort_by(|a, b| a.0.total_cmp(&b.0));
        let mut pauses: Vec<(f64, Option<f64>)> = vec![];
        for (t, mark) in marks {
            let open = pauses.last_mut().filter(|p| p.1.is_none());
            match (mark, open) {
                (PauseMark::Paused, None) => pauses.push((t, None)),
                (PauseMark::Resumed, Some(pause)) => pause.1 = Some(t),
                _ => {}
            }
        }
        Self(pauses)
    }
    /// Beginn jeder Pause auf der Zeitachse
    pub fn starts(&self) -> impl Iterator<Item = f64> + '_ {
        self.0.iter().map(|p| p.0)
    }
    /// So viele Sekunden sind bis zur Stelle `t` der Zeitachse aufgenommen.
    pub fn recorded(&self, t: f64) -> f64 {
        self.0.iter().fold(t, |left, (start, end)| left - (end.unwrap_or(t).min(t) - start).max(0.)).max(0.)
    }
    /// Stelle der aufgenommenen Sekunde `recorded` auf der Zeitachse. Das Ende des Meetings liefert [`Pauses::end`].
    pub fn on_axis(&self, recorded: f64) -> f64 {
        recorded + self.offset(recorded)
    }
    /// Ende des Meetings auf der Zeitachse. Wer in der Pause stoppt, hört nach dem letzten Ton auf: Dann gilt `stopped`, und
    /// ohne diese Angabe (Absturz) die letzte Notiz oder Marke (`anchors`).
    pub fn end(&self, duration: f64, stopped: Option<f64>, anchors: impl IntoIterator<Item = f64>) -> f64 {
        let end = self.on_axis(duration);
        if self.0.last().is_some_and(|p| p.1.is_none()) { anchors.into_iter().chain(stopped).fold(end, f64::max) } else { end }
    }
    /// So lange war bis zur aufgenommenen Sekunde `recorded` pausiert.
    pub fn offset(&self, recorded: f64) -> f64 {
        // Halbe Probe Spielraum gegen Rundung: Was genau an der Pause beginnt, gehört hinter sie.
        const HALF_SAMPLE: f64 = 0.5 / 16_000.;
        let closed = self.0.iter().filter_map(|(start, end)| Some((*start, (*end)?)));
        closed.fold(0., |paused, (start, end)| if start - paused <= recorded + HALF_SAMPLE { paused + (end - start) } else { paused })
    }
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

#[cfg(test)]
mod tests {
    use super::*;
    use PauseMark::{Paused, Resumed};

    #[test]
    fn pauses_split_the_time_axis_from_the_recorded_time() {
        let p = Pauses::new([(30., Resumed), (10., Paused), (10., Paused), (50., Paused), (55., Resumed), (60., Paused)]);
        assert_eq!(p.starts().collect::<Vec<_>>(), [10., 50., 60.]);
        // Zeitachse → aufgenommen: steht in der Pause, auch in der offenen am Ende
        for (t, recorded) in [(0., 0.), (10., 10.), (20., 10.), (30., 10.), (50., 30.), (53., 30.), (60., 35.), (99., 35.)] {
            assert_eq!(p.recorded(t), recorded, "{t}");
        }
        // aufgenommen → Zeitachse: genau an der Grenze beginnt das Neue nach der Pause
        for (recorded, offset) in [(0., 0.), (9.9, 0.), (10., 20.), (29.9, 20.), (30., 25.), (35., 25.)] {
            assert_eq!(p.offset(recorded), offset, "{recorded}");
        }
        assert_eq!(Pauses::new([(5., Resumed)]), Pauses::default());
        // Ende: nach der letzten geschlossenen Pause, sonst der Stopp in der offenen, nach einem Absturz die letzte Notiz
        for (stopped, anchors, end) in [(None, vec![], 60.), (Some(90.), vec![70.], 90.), (None, vec![70., 3.], 70.), (Some(50.), vec![], 60.)] {
            assert_eq!(p.end(35., stopped, anchors), end);
        }
        assert_eq!(Pauses::new([(10., Paused), (30., Resumed)]).end(20., Some(90.), [70.]), 40., "ohne offene Pause zählt nur der Ton");
    }

    #[test]
    fn only_the_macs_exact_pause_markers_count_as_pauses() {
        assert_eq!(PauseMark::from_wire("trackStopped", "Pausiert"), Some(Paused));
        assert_eq!(PauseMark::from_wire("trackStarted", "Fortgesetzt"), Some(Resumed));
        for (kind, detail) in [("trackStopped", "Mikrofon"), ("highlight", "Pausiert"), ("trackStarted", "Pausiert")] {
            assert_eq!(PauseMark::from_wire(kind, detail), None, "{kind} {detail}");
        }
        assert_eq!(serde_json::to_value(Paused).unwrap(), "trackStopped");
    }
}
