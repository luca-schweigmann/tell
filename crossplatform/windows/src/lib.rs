//! Tell für Windows 10/11 auf dem gemeinsamen Rust-Kern `tell-core`.
//!
//! App-Server, Sitzung, Einfügen, Meetings, Clips, Sync und MCP liegen OS-neutral in `tell-desktop` und behalten hier ihre
//! Pfade (`tell_win::server`, …). Reine Windows-Logik (`paths`, `hud`, `power`) baut und testet auf jedem System; alles mit
//! Win32, WASAPI und Velopack liegt in `win` und existiert nur unter Windows.

pub use tell_desktop::{
    clip_share, clip_studio, clips, extensions, insert, mcp, meeting_synthesis, meetings, model_download, model_setup, rescue, search, server, session,
    theme, updater,
};

/// Beide Crates melden dieselbe Version (Status, `/v1/health`, PE-Metadaten, Updates).
const _: () = assert!(same(tell_desktop::VERSION, env!("CARGO_PKG_VERSION")), "Version in tell-desktop/Cargo.toml und windows/Cargo.toml muss gleich sein");
const fn same(a: &str, b: &str) -> bool {
    let (a, b) = (a.as_bytes(), b.as_bytes());
    let mut i = 0;
    while i < a.len() && i < b.len() && a[i] == b[i] {
        i += 1;
    }
    i == a.len() && i == b.len()
}

pub mod appshot;
pub mod audio_queue;
pub mod clipboard_restore;
pub mod coding_agent;
pub mod feed;
pub mod feedback;
pub mod hud;
pub mod hud_render;
pub mod ico;
pub mod paths;
pub mod power;
pub mod sync;
pub mod t3_bridge;
pub mod webview_recovery;

#[cfg(windows)]
pub mod win;

#[cfg(all(test, not(windows)))]
#[path = "win/autostart.rs"]
mod autostart_tests;

#[cfg(windows)]
#[path = "win/loopback.rs"]
pub mod loopback;
#[cfg(windows)]
#[path = "win/capture.rs"]
pub mod capture;

// Wave 3: reine Erkennungs- und Cache-Logik testet auf jedem System, Win32-Teile sind darin `#[cfg(windows)]`.
#[path = "win/calls.rs"]
pub mod calls;
#[path = "win/app_icons.rs"]
pub mod app_icons;
