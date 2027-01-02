//! OS-neutraler Teil der Desktop-App: lokaler App-Server, Sitzung, Einfügen, Meetings, Clips, Sync und MCP auf dem Rust-Kern
//! `tell-core`. Kein Win32, kein eigenes Fenster.
//!
//! Die Plattform hängt sich über Traits ein: [`server::Platform`] (Aktionen des Betriebssystems), [`insert::InsertOs`]
//! (Einfügen), [`extensions::MeetingLauncher`], [`extensions::ClipRuntime`] und [`extensions::SyncRunner`] sowie
//! [`calls::CallDetector`] (Call-Hinweis). Geheimnisse versiegelt der `Sealer`, den die Plattform beim Start mit
//! `tell_core::connections::install_sealer` einsetzt. Windows: `crossplatform/windows`, Linux: `crossplatform/linux`.

/// App-Version in Status, `/v1/health` und User-Agent
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

/// Eingebettete Oberfläche aus `crossplatform/windows/ui` (`build.rs`)
pub const INDEX_HTML: &str = include_str!(concat!(env!("OUT_DIR"), "/index.html"));

pub mod app_icons;
pub mod appshot;
pub mod bootstrap;
pub mod calls;
pub mod clip_share;
pub mod clip_studio;
pub mod clips;
pub mod extensions;
pub mod insert;
pub mod mcp;
pub mod meeting_audio;
pub mod meeting_synthesis;
pub mod meetings;
pub mod model_download;
pub mod model_setup;
pub mod rescue;
pub mod search;
pub mod server;
pub mod session;
pub mod shell;
pub mod sync;
pub mod test_envelope;
pub mod theme;
pub mod updater;
