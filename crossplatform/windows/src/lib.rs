//! Tell für Windows 10/11 auf dem gemeinsamen Rust-Kern `tell-core`.
//!
//! Reine Logik (`paths`, `insert`, `session`, `hud`) baut und testet auf jedem System; alles mit Win32, WASAPI und Velopack
//! liegt in `win` und existiert nur unter Windows.

pub mod clips;
pub mod extensions;
pub mod feed;
pub mod feedback;
pub mod hud;
pub mod insert;
pub mod meetings;
pub mod paths;
pub mod server;
pub mod session;
pub mod sync;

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
