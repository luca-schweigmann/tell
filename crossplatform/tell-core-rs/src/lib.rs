//! Tell-Kern für Linux und Windows: Nachbearbeitung (Port von `TellCore`), Glossar/Snippets im Tell-macOS-Format,
//! `SafeRecorder` (Audio-Sicherheit), Plattform-Traits und der Agent-CLI-Vertrag (`tell`).

pub mod activation;
pub mod asr;
pub mod cli;
pub mod config;
pub mod connections;
pub mod context;
#[cfg(unix)]
pub mod daemon;
pub mod escape;
pub mod fingerprint;
pub mod fsutil;
pub mod glossary;
pub mod history;
pub mod home;
pub mod learning;
pub mod pipeline;
pub mod platform;
pub mod postprocess;
pub mod preroll;
pub mod recorder;
pub mod snippets;
pub mod swift_json;
/// Geräte-Sync, den Windows, Linux und Android teilen (`sync/diff3.rs`)
pub mod sync {
    pub mod diff3;
}
pub mod term_snapper;
pub mod text_kit;
#[cfg(unix)]
pub mod ui_server;
#[cfg(unix)]
pub mod updater;
pub mod wav;
pub mod webhooks;
pub mod wordlists;
pub mod meeting;
