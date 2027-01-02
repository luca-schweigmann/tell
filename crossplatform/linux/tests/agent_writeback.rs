//! Zurückschreiben durch Agenten an der fertigen Binärdatei `tell ui`: importieren, freigeben, Notiz mit Beleg, Prozess hart
//! beenden, neu starten. Nur erfundene Daten in einem Wegwerf-Ordner. Die Zufallsläufe dazu stehen in
//! `windows/tests/agent_writeback_mbt.rs` (derselbe Server-Code).

mod support;

use serde_json::{json, Value};
use std::{
    io::{BufRead, BufReader},
    path::Path,
    process::{Child, Command, Stdio},
};
use support::{http, Reply};

struct Ui {
    child: Child,
    port: u16,
    session: String,
}

impl Ui {
    fn start(dir: &Path) -> Self {
        let mut child = Command::new(env!("CARGO_BIN_EXE_tell"))
            .args(["ui", "--json", "--port", "0", "--no-open"])
            .env_clear()
            .env("HOME", dir)
            .env("TELL_HOME", dir.join("tell"))
            .env("XDG_RUNTIME_DIR", dir)
            .env("PATH", dir)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        let mut out = BufReader::new(child.stdout.take().unwrap());
        let mut text = String::new();
        let info: Value = loop {
            assert!(out.read_line(&mut text).unwrap() > 0, "keine Antwort: {text}");
            if let Ok(v) = serde_json::from_str(&text) { break v }
        };
        Self { child, port: info["port"].as_u64().unwrap() as u16, session: info["token"].as_str().unwrap().into() }
    }
    fn human(&self, method: &str, path: &str, body: Value) -> Value {
        let r = http(self.port, method, path, &[("X-Tell-Token", &self.session)], &body);
        assert_eq!(r.code, 200, "{method} {path}: {}", r.body);
        r.json()
    }
    fn agent(&self, token: &str, method: &str, path: &str, body: &Value) -> Reply {
        http(self.port, method, path, &[("Authorization", &format!("Bearer {token}"))], body)
    }
}

impl Drop for Ui {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

#[test]
fn the_linux_binary_imports_cites_and_stays_idempotent_across_a_kill() {
    let dir = tempfile::tempdir().unwrap();
    let ui = Ui::start(dir.path());
    let token = |scopes: Value| ui.human("POST", "/api/agents/tokens", json!({"name": "Test", "scopes": scopes}))["token"].as_str().unwrap().to_owned();
    let (reader, writer) = (token(json!(["read:meetings", "write:markers", "mcp"])), token(json!(["write:meetings", "mcp"])));
    let import = json!({"external_source_id": "granola-42", "title": "Ausflug", "segments": [{"ts_sec": 0, "end_sec": 4, "speaker": "Kim", "text": "Am Freitag an den See."}]});
    let call = |ui: &Ui, token: &str| ui.agent(token, "POST", "/v1/meetings/import", &import);

    assert_eq!(call(&ui, &writer).code, 404, "Import ist aus, bis der Mensch ihn einschaltet");
    ui.human("POST", "/api/mcp/access", json!({"meetingImport": true}));
    assert_eq!(call(&ui, &reader).code, 403, "Lesen erteilt kein Schreiben");
    let done = call(&ui, &writer);
    assert_eq!(done.code, 200, "{}", done.body);
    let id = done.json()["id"].as_str().unwrap().to_owned();
    let path = format!("/v1/meetings/{id}");
    assert_eq!((ui.agent(&reader, "GET", &path, &Value::Null).code, ui.agent(&writer, "GET", &path, &Value::Null).code), (404, 403), "nicht freigegeben, und Schreiben erteilt kein Lesen");

    let note = json!({"agent_notes": [{"agent_id": "anna", "title": "Kurz", "markdown": "Freitag, See.", "segment_refs": ["s001"]}]});
    assert_eq!(ui.agent(&writer, "PATCH", &path, &note).code, 404, "ohne Freigabe auch keine Notiz");
    ui.human("POST", "/api/mcp/access", json!({"meetingId": id, "shared": true}));
    assert_eq!(ui.agent(&reader, "PATCH", &path, &note).code, 403);
    let tool = json!({"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "update_meeting", "arguments": {"id": id, "agent_notes": note["agent_notes"]}}});
    assert_eq!(ui.agent(&reader, "POST", "/mcp", &tool).code, 403);
    assert_eq!(ui.agent(&writer, "POST", "/mcp", &tool).json()["result"]["structuredContent"], json!({"ok": true, "id": id}));
    ui.human("PUT", &format!("/api/meetings/{id}/notes"), json!({"noteId": "eigene", "text": "Badesachen!", "anchorSec": 1}));
    let file = dir.path().join(format!("tell/data/meetings/{id}.json"));
    let before = std::fs::read(&file).unwrap();
    drop(ui); // SIGKILL

    let ui = Ui::start(dir.path());
    assert_eq!(call(&ui, &writer).json()["id"], json!(id));
    assert_eq!(ui.agent(&writer, "PATCH", &path, &note).code, 200);
    assert_eq!(std::fs::read(&file).unwrap(), before, "Wiederholung nach dem Neustart schreibt nicht");
    // Der kurze Weg kennt nach dem Neustart dieselben Grenzen: geschütztes Wort, zu groß als gespeichertes JSON
    for text in ["Notiz zu POINT".to_owned(), "\"".repeat(9 * 1024)] {
        let short = json!({"agent_id": "anna", "markdown": text});
        assert_eq!(ui.agent(&writer, "POST", &format!("{path}/notes"), &short).code, 400);
    }
    assert_eq!(std::fs::read(&file).unwrap(), before, "abgelehnt heißt unverändert");
    let m = ui.human("GET", &format!("/api/meetings/{id}"), Value::Null)["meeting"].clone();
    assert_eq!((&m["notes"][0]["text"], &m["agentNotes"][0]["markdown"]), (&json!("Badesachen!"), &json!("Freitag, See.")));
    assert_eq!(m["agentNotes"][0]["evidence"][0]["quote"], "Am Freitag an den See.");
}
