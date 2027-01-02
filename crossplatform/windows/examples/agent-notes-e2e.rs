//! Browser-Fixture für `tests/ui_agent_notes_e2e.mjs`: der echte Loopback-Server mit echter Meetings-Erweiterung über einem
//! frischen, leeren Datenordner. Nimmt nie auf.
//!
//!   cargo run --example agent-notes-e2e
//!
//! Schreibt eine JSON-Zeile (`ui`, `api`, `token`, `home`) und läuft, bis stdin endet; danach räumt es den Datenordner auf.

#[path = "../tests/support/agent_tell.rs"]
mod agent_tell;
#[path = "../tests/support/fixture_end.rs"]
mod fixture_end;

use serde_json::json;
use std::io::Read;

fn main() {
    let dir = tempfile::tempdir().unwrap();
    let server = agent_tell::serve(dir.path());
    let token = server.ui_path.trim_start_matches("/session/").trim_end_matches('/');
    println!("{}", json!({"ui": format!("{}{}", server.url, server.ui_path), "api": server.url, "token": token, "home": dir.path().display().to_string()}));
    let _ = std::io::stdin().read_to_end(&mut Vec::new());
    fixture_end::clean_up(dir);
}
