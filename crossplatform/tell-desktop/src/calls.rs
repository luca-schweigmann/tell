//! Call-Hinweis, OS-neutraler Teil: was ein erkannter Call ist und was die Plattform dafür liefert. Fensterabfrage,
//! Erkennung und Kapsel liegen bei der Plattform (Windows: `win/calls.rs`, `win/meeting_hint.rs`).

use crate::meetings::ConsentChannel;
use serde::{Deserialize, Serialize};
use std::sync::Arc;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum CallProvider {
    Zoom,
    Teams,
    GoogleMeet,
    SlackHuddle,
    Discord,
    Webex,
    Whereby,
    Jitsi,
}

impl CallProvider {
    pub fn display_name(self) -> &'static str {
        match self {
            Self::Zoom => "Zoom",
            Self::Teams => "Microsoft Teams",
            Self::GoogleMeet => "Google Meet",
            Self::SlackHuddle => "Slack Huddle",
            Self::Discord => "Discord",
            Self::Webex => "Webex",
            Self::Whereby => "Whereby",
            Self::Jitsi => "Jitsi Meet",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DetectedCall {
    /// Anzeigename der App, in der das Gespräch läuft (`Zoom`, `Google Chrome`, …)
    pub app_name: String,
    pub window_title: String,
    pub provider: CallProvider,
    /// EXE-Pfad, damit der Hinweis das echte App-Icon zeigen kann
    #[serde(default)]
    pub process_path: String,
}

/// Entprellte Call-Erkennung der Plattform über einer Liste sichtbarer Fenster
pub trait CallDetector {
    type Window;
    /// Läuft in diesen Fenstern gerade ein Call? Ohne Gedächtnis.
    fn detect(windows: &[Self::Window]) -> Option<DetectedCall>;
    /// Eine Abfrage; `Some` genau dann, wenn jetzt ein Call-Hinweis gezeigt werden soll.
    fn poll(&mut self, windows: &[Self::Window]) -> Option<DetectedCall>;
    /// Alles Gesehene vergessen (während einer Meeting-Aufnahme)
    fn reset(&mut self);
}

/// Startet das Meeting nach ausdrücklicher Bestätigung in der Kapsel.
pub type HintStart = Arc<dyn Fn(ConsentChannel) -> Result<(), String> + Send + Sync>;
/// Liefert den Hinweistext für die Zwischenablage (eine Quelle mit der Oberfläche).
pub type HintNotice = Arc<dyn Fn() -> String + Send + Sync>;

/// Native Call-Kapsel über dem Desktop
pub trait CallHint: Send + Sync {
    /// Neuer Stand der Erkennung (`None`: kein Call) und ob gerade ein Meeting aufgenommen wird
    fn update(&self, call: Option<&DetectedCall>, meeting_active: bool);
}
