//! Tell für Windows 10/11 auf dem gemeinsamen Rust-Kern `tell-core`.
//!
//! Reine Logik (`paths`, `insert`, `session`, `hud`) baut und testet auf jedem System; alles mit Win32, WASAPI und Velopack
//! liegt in `win` und existiert nur unter Windows.

pub mod audio_queue;
pub mod clip_share;
pub mod clip_studio;
pub mod clips;
pub mod extensions;
pub mod feed;
pub mod feedback;
pub mod hud;
pub mod hud_render;
pub mod ico;
pub mod insert;
pub mod mcp;
pub mod meeting_synthesis;
pub mod meetings;
pub mod paths;
pub mod power;
pub mod search;
pub mod server;
pub mod session;
pub mod sync;
pub mod theme;
pub mod updater;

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
