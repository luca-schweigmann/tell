//! Geräte-Sync unter Windows: DPAPI-Versiegelung und WinHTTP-Transport. Protokoll, Umschläge und Abgleich liegen
//! OS-neutral in `tell_desktop::sync`.

pub use tell_desktop::sync::*;

/// Versiegelung lokaler Geheimnisse (DPAPI unter Windows). Liegt bei `win/`, wird aber auch unter Linux getestet.
#[path = "win/dpapi.rs"]
pub mod dpapi;

#[cfg(windows)]
#[path = "win/relay_http.rs"]
mod relay_http;
#[cfg(windows)]
pub use relay_http::WinHttp;
