//! Modellbasierter Test für das Zurückschreiben durch Agenten (`update_meeting`, `import_meeting`, Agent-Notizen). Läuft gegen
//! den echten Loopback-Server (`Server::start`, TCP) mit echter Meetings-Erweiterung, nur mit erfundenen Daten.
//!
//! Das Modell kennt nur die Regeln aus `contract/open-interfaces-v1.md` und sagt jede Antwort voraus. Invarianten je Schritt:
//!   W1  Reihenfolge 401 (Token) → 503 (Sperre) → 403 (Recht) → 404 (Sichtbarkeit) → 400 (Eingabe) → 403 (Besitz) → 409 (läuft).
//!       Lesen erteilt nie Schreiben, Schreiben nie Lesen, und beide Wege (REST, MCP) entscheiden gleich.
//!   W2  Fehlt, nicht freigegeben und lokal (POINT/Kunde) ergeben Byte für Byte dieselbe Antwort.
//!   W3  Eine abgelehnte Aktion und ein wiederholter Import ändern keine Datei unter `data/meetings`.
//!   W4  Ein Agent ändert nie Notizen, Synthese, Transkript, Marker oder Datenschutzprofil. Seine Notiz gehört seinem Token,
//!       auch nachdem die App das Meeting dazwischen selbst gespeichert hat.
//!   W5  Dieselbe `external_source_id` ergibt immer dieselbe ID und höchstens ein Meeting, auch nach einem Neustart. Ein Import
//!       ist erst nach der Freigabe durch den Menschen lesbar.
//!   W6  Weder Import noch Änderung legen ein Ereignis in den Webhook-Ausgang.
//!   W7  Der kurze Weg (`POST …/notes`, `tell_add_note`) kennt dieselben geschützten Wörter und Größen wie `PATCH`: keine
//!       gespeicherte Agent-Notiz nennt je ein geschütztes Wort oder überschreitet 16 KiB, alle zusammen 128 KiB.
//!
//! `examples/agent-notes-e2e.rs` startet denselben Aufbau (`support/agent_tell.rs`) für `tests/ui_agent_notes_e2e.mjs`.

#[path = "support/agent_tell.rs"]
mod agent_tell;

use serde_json::{json, Value};
use std::{
    collections::{BTreeMap, BTreeSet},
    io::{Read, Write},
    net::TcpStream,
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
};
use tell_core::connections::{sealer, set_privacy_lock, write_secret};
use tell_win::{
    meetings::{Meeting, MeetingPrivacy, MeetingSegment, MeetingStore, Speaker},
    sync::{sync_once, RelayClient, RelayHttp, SyncKey, SyncPairing},
};
use url::Url;

const SEEDS: u64 = 100;
const STEPS: usize = 90;

struct Rng(u64);
impl Rng {
    fn below(&mut self, n: usize) -> usize {
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        ((z ^ (z >> 31)) % n as u64) as usize
    }
    fn pick<'a, T>(&mut self, all: &'a [T]) -> &'a T {
        &all[self.below(all.len())]
    }
}

// MARK: Echter Server

struct Tell {
    home: PathBuf,
    addr: String,
    session: String,
}

/// Startet Tell über einem Datenordner. Ein zweiter Aufruf ist der Neustart: nichts als die Platte bleibt.
fn boot(home: &Path) -> Tell {
    let server = agent_tell::serve(home);
    Tell {
        home: home.to_path_buf(),
        addr: server.url.trim_start_matches("http://").to_owned(),
        session: server.ui_path.trim_start_matches("/session/").trim_end_matches('/').to_owned(),
    }
}

impl Tell {
    fn send(&self, method: &str, path: &str, auth: &str, body: &Value) -> (u16, String) {
        let body = if body.is_null() { String::new() } else { body.to_string() };
        let mut s = TcpStream::connect(&self.addr).unwrap();
        write!(s, "{method} {path} HTTP/1.1\r\nHost: {}\r\n{auth}\r\nContent-Length: {}\r\n\r\n{body}", self.addr, body.len()).unwrap();
        let mut raw = String::new();
        s.read_to_string(&mut raw).unwrap_or_else(|e| panic!("{method} {path}: {e}"));
        let (head, body) = raw.split_once("\r\n\r\n").unwrap_or((&raw, ""));
        (head.get(9..12).and_then(|c| c.parse().ok()).unwrap_or(0), body.to_owned())
    }
    /// Tell-Fenster (der Mensch)
    fn human(&self, method: &str, path: &str, body: Value) -> Value {
        let (code, text) = self.send(method, path, &format!("X-Tell-Token: {}", self.session), &body);
        assert_eq!(code, 200, "{method} {path}: {text}");
        serde_json::from_str(&text).unwrap()
    }
    fn agent(&self, token: &str, method: &str, path: &str, body: &Value) -> (u16, String) {
        self.send(method, path, &format!("Authorization: Bearer {token}"), body)
    }
    /// Tool-Aufruf über `/mcp`, Ergebnis auf die Statuscodes von REST abgebildet
    fn tool(&self, token: &str, name: &str, args: &Value) -> (u16, String) {
        let call = json!({"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": name, "arguments": args}});
        let (code, text) = self.agent(token, "POST", "/mcp", &call);
        let reply: Value = serde_json::from_str(&text).unwrap_or(Value::Null);
        let code = match (code, reply["error"]["code"].as_i64()) {
            (200, Some(-32002)) => 404,
            (200, Some(-32602)) => 400,
            (200, None) if reply["result"]["isError"] == true => if text.contains("not_found") { 404 } else { 409 },
            (200, Some(other)) => panic!("unerwarteter Fehler {other}: {text}"),
            _ => code,
        };
        (code, if code == 200 { reply["result"]["structuredContent"].to_string() } else { text })
    }
    fn token(&self, name: &str, scopes: &[&str], agent: Option<&str>) -> (String, String) {
        let v = self.human("POST", "/api/agents/tokens", json!({"name": name, "scopes": scopes, "agentId": agent}));
        (v["token"].as_str().unwrap().into(), v["entry"]["id"].as_str().unwrap().into())
    }
    /// Der kurze Weg für eine Notiz: REST oder MCP
    fn short_note(&self, token: &str, mcp: bool, id: &str, note: &Value) -> (u16, String) {
        if !mcp { return self.agent(token, "POST", &format!("/v1/meetings/{id}/notes"), note) }
        let mut args = note.clone();
        args["meeting_id"] = json!(id);
        self.tool(token, "tell_add_note", &args)
    }
    fn share(&self, id: &str, on: bool) {
        self.human("POST", "/api/mcp/access", json!({"meetingId": id, "shared": on}));
    }
    fn journal(&self, id: &str) -> Value {
        serde_json::from_slice(&std::fs::read(self.home.join(format!("data/meetings/{id}.json"))).unwrap()).unwrap()
    }
    /// Alle Journale, Byte für Byte
    fn disk(&self) -> BTreeMap<String, Vec<u8>> {
        let dir = std::fs::read_dir(self.home.join("data/meetings")).unwrap();
        dir.map(|e| e.unwrap().path())
            .filter(|p| p.extension().is_some_and(|e| e == "json"))
            .map(|p| (p.file_stem().unwrap().to_string_lossy().into_owned(), std::fs::read(&p).unwrap()))
            .collect()
    }
    fn events(&self) -> usize {
        let raw = std::fs::read(self.home.join("data/webhooks-outbox.json")).unwrap_or_default();
        String::from_utf8_lossy(&raw).matches("\"event_id\"").count()
    }
}

/// Ein Endpunkt für alle Meeting-Ereignisse. `.invalid` löst nie auf: selbst ein falsches Ereignis verließe den Rechner nicht.
fn webhook(home: &Path) {
    let events = ["meeting.started", "meeting.completed", "transcript.ready", "meeting.failed"];
    write_secret(sealer(), &home.join("webhook-secrets/wh"), b"synthetisches-geheimnis-0123456789").unwrap();
    let config = json!({"schema": 1, "source_device": "test", "endpoints": [{"id": "e", "url": "https://tell.invalid/hook",
        "events": events, "payload_mode": "id_only", "enabled": true, "secret_ref": "wh"}]});
    std::fs::write(home.join("webhooks.json"), config.to_string()).unwrap();
}

fn meeting(home: &Path, id: &str, privacy: MeetingPrivacy, finished: bool) {
    let mut m = Meeting::new(privacy, 1_700_000_000.);
    m.id = id.into();
    m.title = format!("Titel {id}");
    m.finished = finished;
    m.duration_sec = 20.;
    m.segments = vec![
        MeetingSegment::new(0., 4., Speaker::Du, "Wir planen den Ausflug.".into()),
        MeetingSegment::new(5., 9., Speaker::Gegenüber, "Der Bus kommt um neun.".into()),
    ];
    MeetingStore::new(home).save(&m).unwrap();
    if finished {
        MeetingStore::new(home).write_note(id, Some("n1"), "Meine eigene Zeile", 3.).unwrap();
    }
}

// MARK: Modell

/// Was der Mensch geschrieben hat oder was die Aufnahme ergab: für Agenten tabu
const PROTECTED: [&str; 7] = ["notes", "synthesis", "segments", "markers", "privacy", "finished", "external_source_id"];

struct Agent {
    name: &'static str,
    scopes: &'static [&'static str],
    bound: Option<&'static str>,
}
const AGENTS: [Agent; 5] = [
    Agent { name: "anna", scopes: &["write:meetings", "mcp"], bound: None },
    Agent { name: "otto", scopes: &["write:meetings", "read:meetings", "mcp"], bound: None },
    Agent { name: "ben", scopes: &["write:meetings", "mcp"], bound: Some("ben") },
    Agent { name: "leser", scopes: &["read:meetings", "write:markers", "mcp"], bound: None },
    Agent { name: "stumm", scopes: &["write:meetings"], bound: None },
];
/// Eingaben, die immer 400 ergeben, sobald das Ziel sichtbar ist
fn malformed(i: usize) -> Value {
    [
        json!({}),
        json!({"title": "  "}),
        json!({"title": "Notizen zu POINT"}),
        json!({"notes": [{"id": "n1", "text": "überschrieben"}]}),
        json!({"privacy": "standard"}),
        json!({"tags": vec!["x"; 33]}),
        json!({"title": true}),
        json!({"attendees": [{"email": "a@example.org"}]}),
        json!({"agent_notes": [{"agent_id": "anna", "markdown": "a", "owner_token": "fremd"}]}),
    ][i].clone()
}
const MALFORMED: usize = 9;

#[derive(Default)]
struct Model {
    locked: bool,
    import: bool,
    shared: BTreeSet<String>,
    /// vorhandene Meetings: (Standard?, fertig?)
    meetings: BTreeMap<String, (bool, bool)>,
    imported: BTreeMap<&'static str, String>,
    /// (Meeting, Agent-Kennung) → Token-ID
    owner: BTreeMap<(String, String), String>,
}

impl Model {
    fn gate(&self, agent: &Agent, revoked: bool, mcp: bool) -> Option<u16> {
        let has = |s| agent.scopes.contains(&s);
        match () {
            _ if revoked => Some(401),
            _ if self.locked => Some(503),
            _ if (mcp && !has("mcp")) || !has("write:meetings") => Some(403),
            _ => None,
        }
    }
    fn may_write_as(&self, agent: &Agent, token: &str, meeting: Option<&str>, name: &str) -> bool {
        let reserved = AGENTS.iter().any(|a| a.bound == Some(name));
        let named = agent.bound.map_or(!reserved, |b| b == name);
        named && meeting.is_none_or(|m| self.owner.get(&(m.into(), name.into())).is_none_or(|t| t == token))
    }
}

fn run(seed: u64, seen: &mut BTreeMap<String, usize>) {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path();
    webhook(home);
    let mut tell = boot(home);
    let mut model = Model::default();
    for (id, privacy, finished) in [
        ("m1", MeetingPrivacy::Standard, true),
        ("m2", MeetingPrivacy::Standard, true),
        ("laeuft", MeetingPrivacy::Standard, false),
        ("lokal", MeetingPrivacy::Local, true),
    ] {
        meeting(home, id, privacy, finished);
        model.meetings.insert(id.into(), (privacy == MeetingPrivacy::Standard, finished));
    }
    // Eine veraltete Freigabe macht ein lokales Meeting nie sichtbar
    std::fs::write(home.join("mcp-access.json"), r#"{"sharedMeetings":["lokal"]}"#).unwrap();
    let mut tokens: Vec<_> = AGENTS.iter().map(|a| tell.token(a.name, a.scopes, a.bound)).collect();
    let mut rng = Rng(seed);
    let mut trace = vec![];
    for step in 0..STEPS {
        let who = rng.below(AGENTS.len());
        let agent = &AGENTS[who];
        let fail = |trace: &[String], what: &str| -> ! { panic!("Seed {seed}, Schritt {step}: {what}\n  {}", trace.join("\n  ")) };
        let ids: Vec<String> = ["m1", "m2", "m1", "m2", "laeuft", "lokal", "fehlt"].iter().map(|s| s.to_string()).chain(model.imported.values().cloned()).collect();
        let id = rng.pick(&ids).clone();
        match rng.below(20) {
            // Gesperrt wird selten, entsperrt oft: sonst endete die Hälfte aller Schritte bei 503
            n if n == 0 || (model.locked && n % 3 == 0) => {
                model.locked = !model.locked;
                set_privacy_lock(home, model.locked).unwrap();
                trace.push(format!("Sperre {}", model.locked));
            }
            1 => {
                model.import = !model.import;
                tell.human("POST", "/api/mcp/access", json!({"meetingImport": model.import}));
                trace.push(format!("Import {}", model.import));
            }
            2..=5 => {
                if model.meetings.get(&id).is_some_and(|m| m.0) {
                    let on = rng.below(4) != 0;
                    tell.share(&id, on);
                    if on { model.shared.insert(id.clone()); } else { model.shared.remove(&id); }
                    trace.push(format!("Freigabe {id} {on}"));
                }
            }
            6 => {
                // Der Mensch schreibt: die App speichert das ganze Meeting neu, Besitz der Agent-Notizen inklusive
                if model.meetings.get(&id).is_some_and(|m| m.1) {
                    let before = tell.journal(&id)["agent_notes"].clone();
                    tell.human("PUT", &format!("/api/meetings/{id}/notes"), json!({"noteId": "n1", "text": format!("Zeile {step}"), "anchorSec": 3}));
                    assert_eq!(tell.journal(&id)["agent_notes"], before, "W4: die App verliert keine Agent-Notiz");
                    trace.push(format!("Mensch notiert in {id}"));
                }
            }
            7 => {
                if let Some((key, gone)) = model.imported.iter().next().map(|(k, v)| (*k, v.clone())) {
                    tell.human("DELETE", &format!("/api/meetings/{gone}"), Value::Null);
                    model.imported.remove(key);
                    model.meetings.remove(&gone);
                    model.shared.remove(&gone);
                    model.owner.retain(|(m, _), _| *m != gone);
                    trace.push(format!("gelöscht {gone}"));
                }
            }
            8 => {
                tell = boot(home);
                trace.push("Neustart".into());
            }
            9 => {
                // Widerrufen und neu anlegen: das alte Token gilt sofort nicht mehr, das neue erbt keine Notiz
                let old = std::mem::replace(&mut tokens[who], (String::new(), String::new()));
                tell.human("DELETE", &format!("/api/agents/tokens/{}", old.1), Value::Null);
                let before = tell.disk();
                let (code, _) = tell.agent(&old.0, "PATCH", "/v1/meetings/m1", &json!({"title": "Zu spät"}));
                let want = model.gate(agent, true, false).unwrap();
                if code != want || tell.disk() != before { fail(&trace, &format!("W1: widerrufen → {code}")) }
                tokens[who] = tell.token(agent.name, agent.scopes, agent.bound);
                trace.push(format!("Token {} neu", agent.name));
            }
            14..=15 => {
                let mcp = rng.below(2) == 0;
                let (token, token_id) = &tokens[who];
                let name = *rng.pick(&["anna", "ben", agent.name]);
                let visible = model.shared.contains(&id) && model.meetings.get(&id).is_some_and(|m| m.0);
                let (label, large) = (rng.below(4) == 0, rng.below(4) == 0);
                // Anführungszeichen belegen im JSON zwei Byte: roh unter 16 KiB, gespeichert darüber
                let text = if large { "\"".repeat(9 * 1024) } else { format!("Kurz {step}") };
                let mut body = json!({"agent_id": name, "template_id": "kurz", "title": "Kurzfassung", "markdown": text});
                if label { body[*rng.pick(&["title", "markdown", "template_id"])] = json!("Stand für POINT") }
                let want = match model.gate(agent, false, mcp) {
                    Some(code) => code,
                    None if label => 400,
                    None if !model.may_write_as(agent, token_id, None, name) => 403,
                    None if !visible => 404,
                    None if !model.meetings[&id].1 => 409,
                    None if !model.may_write_as(agent, token_id, Some(&id), name) => 403,
                    None if large => 400,
                    None => 200,
                };
                let before = tell.disk();
                let (code, text) = tell.short_note(token, mcp, &id, &body);
                trace.push(format!("{} notiert kurz in {id} (mcp {mcp}, Wort {label}, groß {large}) → {code}", agent.name));
                *seen.entry(format!("kurz {want}")).or_default() += 1;
                if code != want { fail(&trace, &format!("W7: erwartet {want}, bekam {code}: {text}")) }
                let after = tell.disk();
                if code != 200 {
                    if after != before { fail(&trace, "W3: abgelehnt, aber geschrieben") }
                    continue;
                }
                let (old, new): (Value, Value) = (serde_json::from_slice(&before[&id]).unwrap(), serde_json::from_slice(&after[&id]).unwrap());
                if let Some(field) = PROTECTED.iter().find(|f| old[**f] != new[**f]) { fail(&trace, &format!("W4: {field} verändert")) }
                if new["agent_notes"].as_array().unwrap().iter().filter(|n| n["agent_id"] == name && n["template_id"] == "kurz").count() != 1 { fail(&trace, "W7: beide Wege treffen dieselbe Notiz") }
                model.owner.insert((id, name.into()), token_id.clone());
            }
            10..=13 => {
                let mcp = rng.below(2) == 0;
                let (token, token_id) = &tokens[who];
                let name = *rng.pick(&["anna", "ben", agent.name]);
                let visible = model.shared.contains(&id) && model.meetings.get(&id).is_some_and(|m| m.0);
                let (body, note, bad) = match rng.below(6) {
                    0 => (malformed(rng.below(MALFORMED)), false, true),
                    1 => (json!({"title": format!("Agent {step}"), "tags": [" Q1 ", "q1", "Bus"], "folders": ["Reise"], "attendees": [{"name": "Kim", "role": "Planung"}]}), false, false),
                    n => {
                        // Beleg ins Leere oder zu lang: fällt erst auf, wenn Rechte und Zustand stimmen (400 zuletzt)
                        let long = n == 2 && rng.below(2) == 0;
                        let refs = if n == 2 && !long { json!(["s001", "gibtsnicht"]) } else { json!(["s002"]) };
                        let text = if long { "x".repeat(17 * 1024) } else { format!("Stand {step}") };
                        (json!({"agent_notes": [{"agent_id": name, "template_id": "kurz", "title": "Kurzfassung", "markdown": text, "segment_refs": refs}]}), true, n == 2)
                    }
                };
                let want = match model.gate(agent, false, mcp) {
                    Some(code) => code,
                    None if !visible => 404,
                    None if bad && !note => 400,
                    None if note && !model.may_write_as(agent, token_id, None, name) => 403,
                    None if !model.meetings[&id].1 => 409,
                    None if note && !model.may_write_as(agent, token_id, Some(&id), name) => 403,
                    None if bad => 400,
                    None => 200,
                };
                let before = tell.disk();
                let (code, text) = if mcp {
                    let mut args = body.clone();
                    args["id"] = json!(id);
                    tell.tool(token, "update_meeting", &args)
                } else {
                    tell.agent(token, "PATCH", &format!("/v1/meetings/{id}"), &body)
                };
                trace.push(format!("{} ändert {id} (mcp {mcp}) {} → {code}", agent.name, body.to_string().chars().take(120).collect::<String>()));
                *seen.entry(format!("ändern {want}")).or_default() += 1;
                if code != want { fail(&trace, &format!("W1: erwartet {want}, bekam {code}: {text}")) }
                let after = tell.disk();
                if code != 200 {
                    if after != before { fail(&trace, "W3: abgelehnt, aber geschrieben") }
                    if code == 404 {
                        let missing = if mcp { tell.tool(token, "update_meeting", &json!({"id": "gab-es-nie", "title": "x"})) } else { tell.agent(token, "PATCH", "/v1/meetings/gab-es-nie", &json!({"title": "x"})) };
                        if (code, text) != missing { fail(&trace, "W2: 404 verrät den Grund") }
                    }
                    continue;
                }
                let (old, new): (Value, Value) = (serde_json::from_slice(&before[&id]).unwrap(), serde_json::from_slice(&after[&id]).unwrap());
                if let Some(field) = PROTECTED.iter().find(|f| old[**f] != new[**f]) { fail(&trace, &format!("W4: {field} verändert")) }
                if note {
                    model.owner.insert((id.clone(), name.into()), token_id.clone());
                    let mine = new["agent_notes"].as_array().unwrap().iter().find(|n| n["agent_id"] == name).unwrap();
                    assert_eq!((&mine["owner_token"], &mine["segment_refs"]), (&json!(token_id), &json!(["s002"])), "W4");
                    let foreign = |v: &Value| v["agent_notes"].as_array().into_iter().flatten().filter(|n| n["agent_id"] != name).cloned().collect::<Vec<_>>();
                    if foreign(&old) != foreign(&new) { fail(&trace, "W4: fremde Notiz verändert") }
                } else {
                    assert_eq!((&new["title"], &new["tags"]), (&json!(format!("Agent {step}")), &json!(["Q1", "Bus"])));
                }
            }
            _ => {
                let mcp = rng.below(2) == 0;
                let key = *rng.pick(&["granola-1", "granola-2", "notion-1"]);
                let (token, token_id) = &tokens[who];
                let name = *rng.pick(&["anna", "ben", agent.name]);
                let bad = rng.below(5) == 0;
                let mut body = json!({"external_source_id": key, "title": format!("Import {step}"),
                    "segments": [{"ts_sec": 0, "end_sec": 3, "speaker": "Kim", "text": "Hallo zusammen."}, {"ts_sec": 3, "end_sec": 8, "text": "Der Zug fährt um acht."}],
                    "agent_notes": [{"agent_id": name, "markdown": "Aus der Quelle", "segment_refs": ["s002"]}]});
                if bad { body["shared"] = json!(true) }
                let want = match model.gate(agent, false, mcp) {
                    Some(code) => code,
                    None if !model.import => 404,
                    None if bad => 400,
                    None if !model.may_write_as(agent, token_id, None, name) => 403,
                    None => 200,
                };
                let before = tell.disk();
                let (code, text) = if mcp { tell.tool(token, "import_meeting", &body) } else { tell.agent(token, "POST", "/v1/meetings/import", &body) };
                trace.push(format!("{} importiert {key} (mcp {mcp}, kaputt {bad}) → {code}", agent.name));
                *seen.entry(format!("importieren {want}")).or_default() += 1;
                if code != want { fail(&trace, &format!("W1: erwartet {want}, bekam {code}: {text}")) }
                let after = tell.disk();
                if code != 200 {
                    if after != before { fail(&trace, "W3: abgelehnt, aber geschrieben") }
                    continue;
                }
                let new_id = serde_json::from_str::<Value>(&text).unwrap()["id"].as_str().unwrap().to_owned();
                if let Some(known) = model.imported.get(key) {
                    *seen.entry("importieren wiederholt".into()).or_default() += 1;
                    if *known != new_id || after != before { fail(&trace, "W5: wiederholter Import schreibt oder wechselt die ID") }
                    continue;
                }
                if after.len() != before.len() + 1 { fail(&trace, "W5: genau ein neues Meeting") }
                let reader = tell.agent(&tokens[1].0, "GET", &format!("/v1/meetings/{new_id}"), &Value::Null).0;
                if reader != 404 { fail(&trace, &format!("W5: ohne Freigabe lesbar ({reader})")) }
                model.imported.insert(key, new_id.clone());
                model.meetings.insert(new_id.clone(), (true, true));
                model.owner.insert((new_id, name.into()), token_id.clone());
            }
        }
        if tell.events() != 0 { fail(&trace, "W6: Ereignis im Ausgang") }
        for id in model.meetings.keys() {
            let notes = tell.journal(id)["agent_notes"].clone();
            let each = notes.as_array().into_iter().flatten().all(|n| n.to_string().len() <= 16 * 1024);
            if !each || notes.to_string().len() > 128 * 1024 || notes.to_string().contains("POINT") { fail(&trace, "W7: unerlaubte Notiz gespeichert") }
        }
    }
}

#[test]
fn mbt_agents_write_only_what_the_contract_allows() {
    let (seen, next) = (Mutex::new(BTreeMap::new()), std::sync::atomic::AtomicU64::new(1));
    std::thread::scope(|s| {
        for _ in 0..4 {
            s.spawn(|| loop {
                let seed = next.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                if seed > SEEDS { return }
                let mut own = BTreeMap::new();
                run(seed, &mut own);
                for (k, n) in own { *seen.lock().unwrap().entry(k).or_insert(0) += n }
            });
        }
    });
    let seen = seen.into_inner().unwrap();
    println!("{seen:?}");
    // Jeder Ausgang kam wirklich vor, sonst belegt der Lauf nichts
    for what in ["ändern 200", "ändern 400", "ändern 403", "ändern 404", "ändern 409", "ändern 503", "kurz 200", "kurz 400", "kurz 403", "kurz 404", "kurz 409", "kurz 503", "importieren 200", "importieren 400", "importieren 403", "importieren 404", "importieren 503", "importieren wiederholt"] {
        assert!(seen.get(what).is_some_and(|n| *n >= 5), "zu selten: {what} in {seen:?}");
    }
}

/// Der Weg eines Nutzers: importieren, freigeben, Notiz mit Beleg, Anzeige im Fenster, Neustart
#[test]
fn an_import_becomes_a_cited_agent_note_next_to_untouched_own_notes() {
    let dir = tempfile::tempdir().unwrap();
    webhook(dir.path());
    let tell = boot(dir.path());
    let (token, _) = tell.token("Ben", &["read:meetings", "write:meetings", "mcp"], Some("ben"));
    let import = json!({"external_source_id": "granola-42", "title": "Ausflug", "started": 1_700_000_000, "duration_sec": 60,
        "calendar_event_title": "Ausflug planen", "tags": ["Reise"], "segments": [
            {"segment_id": "zeile-a", "ts_sec": 0, "end_sec": 4, "speaker": "Kim", "text": "Wohin fahren wir?"},
            {"segment_id": "zeile-b", "ts_sec": 5, "end_sec": 9, "speaker": "Ich", "text": "An den See, am Freitag."}]});
    assert_eq!(tell.agent(&token, "POST", "/v1/meetings/import", &import).0, 404, "ohne Einschalten durch den Menschen");
    tell.human("POST", "/api/mcp/access", json!({"meetingImport": true}));
    let (code, text) = tell.agent(&token, "POST", "/v1/meetings/import", &import);
    assert_eq!(code, 200, "{text}");
    let id = serde_json::from_str::<Value>(&text).unwrap()["id"].as_str().unwrap().to_owned();
    // Schreibrecht gibt kein Leserecht: erst die Freigabe öffnet das Meeting
    let path = format!("/v1/meetings/{id}");
    assert_eq!(tell.agent(&token, "GET", &path, &Value::Null).0, 404);
    tell.share(&id, true);
    let seen: Value = serde_json::from_str(&tell.agent(&token, "GET", &path, &Value::Null).1).unwrap();
    assert_eq!((&seen["source"], &seen["segments"][0]["speaker"], &seen["segments"][1]["segment_id"]), (&json!("import"), &json!("Kim"), &json!("zeile-b")));

    tell.human("PUT", &format!("/api/meetings/{id}/notes"), json!({"noteId": "eigene", "text": "Badesachen!", "anchorSec": 6}));
    let html = "Am **Freitag** an den See. <img src=x onerror=alert(1)>";
    let note = json!({"agent_notes": [{"agent_id": "ben", "template_id": "beschluesse", "title": "Beschlüsse", "markdown": html, "segment_refs": ["zeile-b"]}]});
    assert_eq!(tell.agent(&token, "PATCH", &path, &note).0, 200);
    let written = tell.disk();
    assert_eq!(tell.agent(&token, "PATCH", &path, &note).0, 200);
    assert_eq!(tell.disk(), written, "dieselbe Notiz noch einmal schreibt nicht");

    let tell = boot(dir.path());
    assert_eq!(tell.agent(&token, "POST", "/v1/meetings/import", &import), (200, text), "nach dem Neustart dieselbe ID");
    assert_eq!(tell.disk(), written, "nach dem Neustart unverändert");
    assert_eq!(tell.events(), 0, "kein Ereignis");
    let m = tell.human("GET", &format!("/api/meetings/{id}"), Value::Null)["meeting"].clone();
    assert_eq!(m["notes"][0]["text"], "Badesachen!");
    assert_eq!(m["segments"][0]["speaker"], "Kim");
    let shown = &m["agentNotes"][0];
    assert_eq!((&shown["agentId"], &shown["markdown"], &shown["missingEvidence"]), (&json!("ben"), &json!(html), &json!(0)));
    assert_eq!(shown["evidence"], json!([{"segmentId": "zeile-b", "segmentIndex": 1, "tsSec": 5.0, "speaker": "Ich", "quote": "An den See, am Freitag."}]));
    // Der Besitzer bleibt intern
    let read = tell.agent(&token, "GET", &path, &Value::Null).1;
    assert!(read.contains("\"agent_notes\"") && !read.contains("owner_token"), "{read}");
    assert!(!m.to_string().contains("owner_token") && !m.to_string().contains("ownerToken"));
    // Gegenprobe zu „kein Ereignis“: derselbe Ausgang füllt sich bei einem echten Meeting-Ereignis
    tell_core::webhooks::meeting_event(&tell.home, &id, tell_core::webhooks::MeetingEvent::Ready);
    assert_eq!(tell.events(), 1);
}

/// Geschützte Wörter sperren ein Standard-Meeting auf jedem Weg, egal ob sie in Titel, Notiz oder Transkript stehen und ob der
/// Bereich offen oder das Meeting einzeln freigegeben ist.
#[test]
fn protected_labels_hide_a_standard_meeting_on_every_route() {
    for shared_only in [false, true] {
        let dir = tempfile::tempdir().unwrap();
        let home = dir.path();
        webhook(home);
        let tell = boot(home);
        let (token, _) = tell.token("Leser", &["read:meetings", "write:meetings", "write:markers", "mcp"], None);
        let store = MeetingStore::new(home);
        let mut hidden = vec![];
        for (i, words) in ["Kunde Müller", "Termin bei POINT", "Projekt Eule"].into_iter().enumerate() {
            for field in ["titel", "notiz", "transkript", "getrennt"] {
                let id = format!("{field}-{i}");
                meeting(home, &id, MeetingPrivacy::Standard, true);
                let mut m = store.get_optional(&id).unwrap().unwrap();
                match field {
                    "titel" => m.title = words.into(),
                    "transkript" => m.segments[1].text = format!("Es geht um {words}."),
                    // Ein Label kann über zwei Absätze laufen
                    "getrennt" => {
                        let (first, second) = words.split_once(' ').unwrap();
                        m.segments[0].text = format!("Heute {first}");
                        m.segments[1].text = format!("{second} zuerst.");
                    }
                    _ => {}
                }
                store.save(&m).unwrap();
                if field == "notiz" {
                    store.write_note(&id, Some("n2"), words, 4.).unwrap();
                }
                hidden.push(id);
            }
        }
        meeting(home, "offen", MeetingPrivacy::Standard, true);
        let mut access = if shared_only {
            json!({"sharedMeetings": hidden.iter().map(|s| s.as_str()).chain(["offen"]).collect::<Vec<_>>()})
        } else {
            json!({"areas": {"meetings": "on"}})
        };
        access["protectedLabels"] = json!(["Projekt Eule"]);
        std::fs::write(home.join("mcp-access.json"), access.to_string()).unwrap();
        let _ = std::fs::remove_file(home.join("data/webhooks-outbox.json"));
        let get = |path: &str| tell.agent(&token, "GET", path, &Value::Null);
        let lists = || [get("/v1/meetings").1, get("/v1/search?q=bus").1, tell.tool(&token, "tell_list_meetings", &json!({})).1, tell.tool(&token, "tell_search", &json!({"query": "Ausflug"})).1];
        let seen = lists();
        for (at, list) in seen.iter().enumerate() {
            assert!(at == 1 || list.contains("offen"), "Gegenprobe Liste {at}: {list}");
        }
        let mut leaks = vec![];
        for id in &hidden {
            let args = json!({"id": id});
            for (route, code) in [
                ("GET /v1", get(&format!("/v1/meetings/{id}")).0),
                ("GET /v1 Transkript", get(&format!("/v1/meetings/{id}/transcript")).0),
                ("tell_get_meeting", tell.tool(&token, "tell_get_meeting", &args).0),
                ("PATCH /v1", tell.agent(&token, "PATCH", &format!("/v1/meetings/{id}"), &json!({"tags": ["neu"]})).0),
            ] {
                if code != 404 { leaks.push(format!("{id}: {route} {code}")); }
            }
            for (at, list) in seen.iter().enumerate() {
                if list.contains(&format!("\"{id}\"")) { leaks.push(format!("{id}: Liste {at}")); }
            }
            tell_core::webhooks::meeting_event(home, id, tell_core::webhooks::MeetingEvent::Ready);
            if tell.events() != 0 { leaks.push(format!("{id}: Webhook")); let _ = std::fs::remove_file(home.join("data/webhooks-outbox.json")); }
        }
        assert!(leaks.is_empty(), "{access}\n{}", leaks.join("\n"));
        assert_eq!(get("/v1/meetings/offen").0, 200);
        assert_eq!(tell.tool(&token, "tell_get_meeting", &json!({"id": "offen"})).0, 200);
        tell_core::webhooks::meeting_event(home, "offen", tell_core::webhooks::MeetingEvent::Ready);
        assert_eq!(tell.events(), 1, "Gegenprobe Webhook");
        // Das Fenster zeigt den wirklichen Stand und verspricht keine Freigabe, die nicht gilt
        assert_eq!(tell.human("GET", "/api/meetings/titel-0", Value::Null)["meeting"]["sharedWithMcp"], false);
        let (code, text) = tell.send("POST", "/api/mcp/access", &format!("X-Tell-Token: {}", tell.session), &json!({"meetingId": "titel-0", "shared": true}));
        assert_eq!(code, 403, "{text}");
    }
}

/// Ein Meeting nennt erst nach der Prüfung ein geschütztes Wort: Agents bekommen den geprüften Stand oder nichts, nie den neuen.
/// Die Pipe liefert dem ersten Lesen den offenen Stand und liegt danach als Datei mit dem geschützten Stand da.
#[cfg(unix)]
#[test]
fn a_meeting_that_turns_protected_during_the_call_never_reaches_mcp() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path();
    meeting(home, "m1", MeetingPrivacy::Standard, true);
    std::fs::write(home.join("mcp-access.json"), r#"{"areas":{"meetings":"on"}}"#).unwrap();
    let (path, next) = (home.join("data/meetings/m1.json"), home.join("m1.next"));
    let open = std::fs::read(&path).unwrap();
    let mut protected: Value = serde_json::from_slice(&open).unwrap();
    protected["title"] = json!("Termin bei POINT");
    protected["segments"][1]["text"] = json!("Der Bus von POINT kommt um neun.");

    let tool = |name: &str, args: Value| ("tools/call", json!({"name": name, "arguments": args}));
    let mut leaks = vec![];
    for (method, params) in [
        tool("tell_list_meetings", json!({})),
        tool("tell_get_meeting", json!({"id": "m1"})),
        tool("tell_search", json!({"query": "bus"})),
        tool("list_meetings", json!({})),
        tool("get_meeting", json!({"id": "m1"})),
        tool("get_transcript", json!({"id": "m1"})),
        tool("search_meetings", json!({"q": "bus"})),
        ("resources/read", json!({"uri": "tell://meetings/m1/transcript"})),
    ] {
        let ask = || tell_win::mcp::McpServer::new(home).handle_message(&json!({"jsonrpc": "2.0", "id": 1, "method": method, "params": params})).unwrap().to_string();
        std::fs::remove_file(&path).unwrap();
        assert!(std::process::Command::new("mkfifo").arg(&path).status().unwrap().success());
        std::fs::write(&next, protected.to_string()).unwrap();
        let during = std::thread::scope(|s| {
            s.spawn(|| {
                let mut pipe = std::fs::OpenOptions::new().write(true).open(&path).unwrap();
                pipe.write_all(&open).unwrap();
                std::fs::rename(&next, &path).unwrap();
            });
            ask()
        });
        assert!(during.contains("m1"), "Gegenprobe {params}: {during}");
        for (when, reply) in [("während", during), ("danach", ask())] {
            if reply.contains("POINT") { leaks.push(format!("{when}: {params}")); }
        }
    }
    assert!(leaks.is_empty(), "Geschützter Stand ausgeliefert:\n{}", leaks.join("\n"));
}

/// Eine abgelehnte Anfrage ändert nichts: Scheitert die Einzelfreigabe, bleiben auch alle Bereiche derselben Anfrage, wie sie waren
#[test]
fn a_rejected_access_request_changes_nothing() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path();
    let tell = boot(home);
    for id in ["offen", "kunde", "point", "eigenes"] {
        meeting(home, id, MeetingPrivacy::Standard, true);
    }
    meeting(home, "lokal", MeetingPrivacy::Local, true);
    let store = MeetingStore::new(home);
    let mut titled = store.get_optional("kunde").unwrap().unwrap();
    titled.title = "Kunde Müller".into();
    store.save(&titled).unwrap();
    let mut spoken = store.get_optional("point").unwrap().unwrap();
    spoken.segments[1].text = "Der Bus von POINT kommt um neun.".into();
    store.save(&spoken).unwrap();
    store.write_note("eigenes", Some("n2"), "Projekt Eule", 4.).unwrap();

    let file = home.join("mcp-access.json");
    let before = br#"{"protectedLabels":["Projekt Eule"],"areas":{"meetings":"off","clips":"off","words":"off"}}"#;
    std::fs::write(&file, before).unwrap();
    let window = tell.human("GET", "/api/mcp/access", Value::Null);
    let send = |area: &str, more: Value| {
        let mut body = json!({area: true});
        body.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
        tell.send("POST", "/api/mcp/access", &format!("X-Tell-Token: {}", tell.session), &body).0
    };
    let areas = ["meetings", "clips", "words", "dictationsShared", "meetingImport"];
    let mut opened = vec![];
    for area in areas {
        for (more, code) in [
            (json!({"shareMeetingId": "lokal"}), 403),
            (json!({"shareMeetingId": "kunde"}), 403),
            (json!({"shareMeetingId": "point"}), 403),
            (json!({"shareMeetingId": "eigenes"}), 403),
            (json!({"meetingId": "kunde", "shared": true}), 403),
            (json!({"shareMeetingId": "fehlt"}), 404),
            (json!({"zzz": true}), 400),
        ] {
            assert_eq!(send(area, more.clone()), code, "{area} {more}");
            if std::fs::read(&file).unwrap() != before || tell.human("GET", "/api/mcp/access", Value::Null) != window {
                opened.push(format!("{area} mit {more}"));
                std::fs::write(&file, before).unwrap();
            }
        }
    }
    assert!(opened.is_empty(), "Abgelehnt und trotzdem gespeichert:\n{}", opened.join("\n"));
    // Gegenprobe: dieselbe Anfrage mit einem offenen Meeting gilt ganz
    for area in areas {
        assert_eq!(send(area, json!({"shareMeetingId": "offen"})), 200);
    }
    let now = tell.human("GET", "/api/mcp/access", Value::Null);
    assert_eq!((&now["meetings"], &now["clips"], &now["words"]), (&json!("on"), &json!("on"), &json!("on")));
    assert_eq!((&now["dictationsShared"], &now["meetingImport"], &now["sharedMeetings"]), (&json!(true), &json!(true), &json!(["offen"])));
}

/// Eine geschützte Aufzeichnung unter der ID eines Imports und eine verwaiste Freigabe bleiben unsichtbar und unberührt
#[test]
fn import_never_reveals_or_replaces_what_is_already_there() {
    let dir = tempfile::tempdir().unwrap();
    let tell = boot(dir.path());
    let (token, _) = tell.token("Import", &["write:meetings"], None);
    tell.human("POST", "/api/mcp/access", json!({"meetingImport": true}));
    let import = |key: &str| tell.agent(&token, "POST", "/v1/meetings/import", &json!({"external_source_id": key, "title": "T"}));
    let id = serde_json::from_str::<Value>(&import("x-1").1).unwrap()["id"].as_str().unwrap().to_owned();
    let path = tell.home.join(format!("data/meetings/{id}.json"));
    let original = tell.journal(&id);
    for (field, value) in [("privacy", json!("local")), ("sync_profile", json!("point")), ("sync_profile", json!("kunde")), ("external_source_id", json!("x-2")), ("external_source_id", Value::Null)] {
        let mut other = original.clone();
        other[field] = value;
        std::fs::write(&path, other.to_string()).unwrap();
        let before = tell.disk();
        assert_eq!(import("x-1").0, 404, "{field}");
        assert_eq!(tell.disk(), before, "{field}");
    }
    std::fs::write(&path, "{kaputt").unwrap();
    assert_eq!(import("x-1").0, 404);
    assert_eq!(std::fs::read(&path).unwrap(), b"{kaputt");
    // Freigabe ohne Datei: ein neuer Import wäre sonst sofort lesbar
    std::fs::remove_file(&path).unwrap();
    std::fs::write(tell.home.join("mcp-access.json"), json!({"sharedMeetings": [id], "meetingImport": true}).to_string()).unwrap();
    assert_eq!(import("x-1").0, 404);
    assert!(!path.exists());
}

/// Über stdio gibt es kein Token, also auch keinen Besitzer: die Tools fehlen dort
#[test]
fn stdio_neither_lists_nor_runs_the_write_tools() {
    let dir = tempfile::tempdir().unwrap();
    meeting(dir.path(), "m1", MeetingPrivacy::Standard, true);
    std::fs::write(dir.path().join("mcp-access.json"), r#"{"sharedMeetings":["m1"],"meetingImport":true}"#).unwrap();
    let before = std::fs::read(dir.path().join("data/meetings/m1.json")).unwrap();
    let stdio = tell_win::mcp::McpServer::new(dir.path());
    let ask = |method: &str, params: Value| stdio.handle_message(&json!({"jsonrpc": "2.0", "id": 1, "method": method, "params": params})).unwrap();
    let list = ask("tools/list", json!({})).to_string();
    for (tool, args) in [("update_meeting", json!({"id": "m1", "title": "Neu"})), ("import_meeting", json!({"external_source_id": "x", "title": "Neu"}))] {
        assert!(!list.contains(tool));
        assert_eq!(ask("tools/call", json!({"name": tool, "arguments": args}))["error"]["code"], -32602);
    }
    assert_eq!(std::fs::read(dir.path().join("data/meetings/m1.json")).unwrap(), before);
    assert_eq!(std::fs::read_dir(dir.path().join("data/meetings")).unwrap().filter(|e| e.as_ref().unwrap().path().extension().is_some_and(|e| e == "json")).count(), 1);
}

/// Das Fenster und der Server lesen dieselbe Freigabedatei: Was das Fenster als aus zeigt, ist aus, und umgekehrt. Ein fehlendes
/// Feld heißt „nichts freigegeben“, ein kaputtes schließt alles.
#[test]
fn window_and_server_agree_on_every_access_profile() {
    let profiles = [
        (r#"{"meetingImport":true}"#, true),
        (r#"{"meeting_import":true}"#, true),
        (r#"{"meetingImport":true,"dictations":false}"#, true),
        (r#"{"meetingImport":true,"sharedMeetings":[]}"#, true),
        (r#"{"meetingImport":true,"sharedMeetings":["m1"]}"#, true),
        (r#"{"meetingImport":true,"shared_meetings":["m1"]}"#, true),
        (r#"{"meetingImport":true,"kommt-später":{"x":1}}"#, true),
        (r#"{}"#, false),
        (r#"{"sharedMeetings":["m1"]}"#, false),
        (r#"{"meetingImport":false,"sharedMeetings":["m1"]}"#, false),
        (r#"{"meetingImport":null,"sharedMeetings":["m1"]}"#, false),
        (r#"{"meetingImport":"true","sharedMeetings":["m1"]}"#, false),
        (r#"{"meetingImport":true,"sharedMeetings":null}"#, false),
        (r#"{"meetingImport":true,"sharedMeetings":"m1"}"#, false),
        (r#"{"meetingImport":true,"sharedMeetings":["m1"],"sharedClips":"c"}"#, false),
        (r#"{"meetingImport":true,"sharedMeetings":["m1"],"protectedApps":7}"#, false),
        (r#"{"meetingImport":true,"sharedMeetings":["m1"],"protectedLabels":"Kunde"}"#, false),
        (r#"{"meetingImport":true,"sharedMeetings":["m1"],"dictations":"nein"}"#, false),
    ];
    let mut wrong = vec![];
    for (i, (profile, open)) in profiles.iter().enumerate() {
        let dir = tempfile::tempdir().unwrap();
        meeting(dir.path(), "m1", MeetingPrivacy::Standard, true);
        let file = dir.path().join("mcp-access.json");
        let tell = boot(dir.path());
        let (writer, reader) = (tell.token("S", &["write:meetings"], None).0, tell.token("L", &["read:meetings"], None).0);
        std::fs::write(&file, profile).unwrap();
        let tell = boot(dir.path());
        let window = tell.human("GET", "/api/mcp/access", Value::Null);
        let list = |token: &str| -> Value { serde_json::from_str(&tell.agent(token, "GET", "/v1/meetings", &Value::Null).1).unwrap() };
        let visible = |v: Value| v["meetings"].as_array().unwrap().iter().map(|m| m["id"].clone()).collect::<Vec<_>>();
        let seen = visible(list(&reader));
        let code = tell.agent(&writer, "POST", "/v1/meetings/import", &json!({"external_source_id": format!("p-{i}"), "title": "T"})).0;
        let want = (*open, if *open { 200 } else { 404 });
        if (window["meetingImport"].as_bool().unwrap(), code) != want || window["sharedMeetings"] != json!(seen) {
            wrong.push(format!("{profile}: Fenster {} {}, Server {code} {}", window["meetingImport"], window["sharedMeetings"], json!(seen)));
        }
        assert_eq!(std::fs::read_to_string(&file).unwrap(), *profile, "Lesen und Import schreiben keine Freigabe");
        if visible(list(&reader)) != seen { wrong.push(format!("{profile}: der Import wurde von selbst lesbar")) }
        // Der Mensch schaltet um: Es kommt keine Freigabe dazu, und beide Seiten folgen
        for on in [false, true] {
            let window = tell.human("POST", "/api/mcp/access", json!({"meetingImport": on}));
            let code = tell.agent(&writer, "POST", "/v1/meetings/import", &json!({"external_source_id": format!("p-{i}"), "title": "T"})).0;
            if window["meetingImport"] != on || code != if on { 200 } else { 404 } || visible(list(&reader)) != seen { wrong.push(format!("{profile}: nach dem Umschalten auf {on}: {code}")) }
        }
    }
    assert!(wrong.is_empty(), "Fenster und Server uneins:\n  {}", wrong.join("\n  "));
}

/// Alle Wege für eine Agent-Notiz, auf dieselbe Form gebracht
const ROUTES: [&str; 4] = ["POST notes", "tell_add_note", "PATCH", "update_meeting"];
fn write_note(tell: &Tell, token: &str, route: &str, note: &Value) -> (u16, String) {
    let full = json!({"agent_notes": [note]});
    match route {
        "PATCH" => tell.agent(token, "PATCH", "/v1/meetings/m1", &full),
        "update_meeting" => tell.tool(token, route, &json!({"id": "m1", "agent_notes": [note]})),
        _ => tell.short_note(token, route == "tell_add_note", "m1", note),
    }
}
fn with_shared_meeting(home: &Path) -> Tell {
    meeting(home, "m1", MeetingPrivacy::Standard, true);
    std::fs::write(home.join("mcp-access.json"), r#"{"sharedMeetings":["m1"],"protectedLabels":["Projekt Eule"]}"#).unwrap();
    boot(home)
}

/// Geschützte Wörter und die Größe je Notiz gelten auf jedem Weg, vor und nach einem Neustart
#[test]
fn every_note_route_refuses_the_same_words_and_sizes() {
    let dir = tempfile::tempdir().unwrap();
    let mut tell = with_shared_meeting(dir.path());
    let (token, _) = tell.token("Frei", &["write:meetings", "mcp"], None);
    let (bound, _) = tell.token("Gebunden", &["write:meetings", "mcp"], Some("kunde"));
    let base = json!({"agent_id": "anna", "template_id": "kurz", "title": "Titel", "markdown": "Text"});
    let mut wrong = vec![];
    for restarted in [false, true] {
        if restarted { tell = boot(dir.path()) }
        for route in ROUTES {
            assert_eq!(write_note(&tell, &token, route, &base).0, 200, "{route}: Gegenprobe");
            let before = tell.disk();
            for (field, value) in [
                ("title", "Stand für POINT".to_owned()), ("markdown", "Der Kunde ruft an".into()), ("template_id", "kunde".into()), ("agent_id", "point-bot".into()),
                ("markdown", "zu Projekt Eule".into()), ("markdown", "\"".repeat(9 * 1024)), ("markdown", "x".repeat(16 * 1024)), ("markdown", "x".repeat(17 * 1024)),
            ] {
                let mut note = base.clone();
                note[field] = json!(value);
                let code = write_note(&tell, &token, route, &note).0;
                if code != 400 || tell.disk() != before { wrong.push(format!("{route}, {field} = {}… (Neustart {restarted}): {code}", value.chars().take(20).collect::<String>())) }
                for (path, bytes) in &before { std::fs::write(tell.home.join(format!("data/meetings/{path}.json")), bytes).unwrap() }
            }
            // Eine fest vergebene Kennung, die selbst ein geschütztes Wort ist, umgeht die Regel auch ungenannt nicht
            let mut note = base.clone();
            if route.contains("note") && route != "update_meeting" { note.as_object_mut().unwrap().remove("agent_id"); } else { note["agent_id"] = json!("kunde") }
            let code = write_note(&tell, &bound, route, &note).0;
            if code != 400 { wrong.push(format!("{route}, gebundene Kennung „kunde“: {code}")) }
            for (path, bytes) in &before { std::fs::write(tell.home.join(format!("data/meetings/{path}.json")), bytes).unwrap() }
        }
    }
    assert!(wrong.is_empty(), "angenommen statt abgelehnt:\n  {}", wrong.join("\n  "));
}

/// Viele Notizen auf wechselnden Wegen: die Summe bleibt unter 128 KiB, und was erlaubt war, sperrt spätere Änderungen nie
#[test]
fn a_full_meeting_stays_editable_on_every_route() {
    let dir = tempfile::tempdir().unwrap();
    let mut tell = with_shared_meeting(dir.path());
    let (token, _) = tell.token("Frei", &["write:meetings", "mcp"], None);
    let note = |i: usize, len: usize| json!({"agent_id": "anna", "template_id": format!("v{i}"), "title": "T", "markdown": "x".repeat(len)});
    let mut refused = 0;
    for i in 0..12 {
        let before = tell.disk();
        let (code, text) = write_note(&tell, &token, ROUTES[i % 4], &note(i, 15 * 1024));
        if code != 200 { assert_eq!((code, tell.disk() == before), (400, true), "{text}"); refused += 1; }
        if i % 3 == 0 { tell = boot(dir.path()) }
    }
    assert!(tell.journal("m1")["agent_notes"].to_string().len() <= 128 * 1024, "über 128 KiB gespeichert, abgelehnt: {refused}");
    assert_eq!(refused, 4);
    for (i, route) in ROUTES.iter().enumerate() {
        assert_eq!(write_note(&tell, &token, route, &note(i, 15 * 1024)).0, 200, "{route}: Wiederholung");
        assert_eq!(write_note(&tell, &token, route, &note(i, 10)).0, 200, "{route}: kürzen");
    }
    assert_eq!(write_note(&tell, &token, "PATCH", &note(9, 15 * 1024)).0, 200, "wieder Platz");
    assert_eq!(tell.journal("m1")["notes"][0]["text"], "Meine eigene Zeile");
}

/// Ältere Fassungen speicherten über den kurzen Weg mehr als 128 KiB. Kürzen und Wiederholen muss dann gehen, Wachsen nicht.
#[test]
fn an_overfull_journal_from_before_the_limit_can_shrink_but_not_grow() {
    let dir = tempfile::tempdir().unwrap();
    let tell = with_shared_meeting(dir.path());
    let (token, owner) = tell.token("Frei", &["write:meetings", "mcp"], None);
    let mut m = tell.journal("m1");
    m["agent_notes"] = (0..12).map(|i| json!({"id": format!("anna:v{i}"), "agent_id": "anna", "template_id": format!("v{i}"), "title": "T",
        "markdown": "x".repeat(15 * 1024), "segment_refs": [], "updated_at": "2026-12-20T12:00:00Z", "owner_token": owner})).collect();
    std::fs::write(dir.path().join("data/meetings/m1.json"), m.to_string()).unwrap();
    let tell = boot(dir.path());
    let note = |i: usize, len: usize| json!({"agent_id": "anna", "template_id": format!("v{i}"), "title": "T", "markdown": "x".repeat(len)});
    for (i, route) in ROUTES.iter().enumerate() {
        let before = tell.disk();
        assert_eq!(write_note(&tell, &token, route, &note(i, 15 * 1024)).0, 200, "{route}: Wiederholung");
        assert_eq!(write_note(&tell, &token, route, &note(20 + i, 10)).0, 400, "{route}: neue Notiz");
        assert_eq!(write_note(&tell, &token, route, &note(i, 15 * 1024 + 1)).0, 400, "{route}: wachsen");
        assert_eq!(tell.disk(), before, "{route}");
        assert_eq!(write_note(&tell, &token, route, &note(i, 100)).0, 200, "{route}: kürzen");
    }
    assert_eq!(tell.journal("m1")["agent_notes"].as_array().unwrap().len(), 12);
}

/// `a` + `b:c` und `a:b` + `c` ergeben auf dem kurzen Weg dieselbe ID. Das darf einen anderen Agenten nicht aussperren.
#[test]
fn a_colliding_short_id_never_locks_out_another_agent() {
    let dir = tempfile::tempdir().unwrap();
    let tell = with_shared_meeting(dir.path());
    let (one, two) = (tell.token("Eins", &["write:meetings", "mcp"], None).0, tell.token("Zwei", &["write:meetings", "mcp"], None).0);
    for mcp in [false, true] {
        assert_eq!(tell.short_note(&one, mcp, "m1", &json!({"agent_id": "a", "template_id": "b:c", "markdown": "Eins"})).0, 200);
        for _ in 0..2 { assert_eq!(tell.short_note(&two, mcp, "m1", &json!({"agent_id": "a:b", "template_id": "c", "markdown": "Zwei"})).0, 200) }
    }
    let notes = tell.journal("m1")["agent_notes"].clone();
    assert_eq!(notes.as_array().unwrap().iter().map(|n| n["markdown"].as_str().unwrap()).collect::<Vec<_>>(), ["Eins", "Zwei"]);
}

// MARK: Geräte-Sync

/// Relay im Speicher, nur was ein Abgleich braucht: ablegen, auflisten, holen
#[derive(Clone, Default)]
struct MemRelay(Arc<Mutex<Vec<(String, Vec<u8>)>>>);
impl RelayHttp for MemRelay {
    fn request(&self, method: &str, url: &Url, _: &str, _: Option<&str>, body: &[u8]) -> tell_win::sync::Result<(u32, Vec<u8>)> {
        let mut blobs = self.0.lock().unwrap();
        let name = url.path_segments().and_then(|mut s| s.nth(4)).map(str::to_owned);
        Ok(match (method, name) {
            ("PUT", Some(name)) => {
                if !blobs.iter().any(|(n, _)| *n == name) { blobs.push((name, body.to_vec())) }
                (201, vec![])
            }
            ("GET", Some(name)) => blobs.iter().find(|(n, _)| *n == name).map_or((404, vec![]), |(_, d)| (200, d.clone())),
            ("GET", None) => {
                let after: usize = url.query_pairs().find(|(k, _)| k == "after").and_then(|(_, v)| v.parse().ok()).unwrap_or(0);
                let items: Vec<Value> = blobs.iter().enumerate().skip(after).map(|(i, (n, d))| json!({"name": n, "size": d.len(), "seq": (i + 1).to_string()})).collect();
                (200, json!({"items": items, "next": blobs.len().to_string(), "more": false}).to_string().into_bytes())
            }
            _ => (404, vec![]),
        })
    }
}

/// Ein Import mit eigenen Segment-IDs geht als normales Meeting zum zweiten Gerät. Kommt von dort ein neuer Titel zurück, zeigen
/// die Belege weiter auf dieselbe Stelle, und die Agent-Notiz bleibt auf dem Gerät, auf dem sie entstand.
#[test]
fn citations_survive_a_sync_round_trip() {
    let (a, b) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let tell = boot(a.path());
    let (token, _) = tell.token("Import", &["write:meetings"], None);
    tell.human("POST", "/api/mcp/access", json!({"meetingImport": true}));
    let (code, text) = tell.agent(&token, "POST", "/v1/meetings/import", &json!({"external_source_id": "x-1", "title": "Alt",
        "segments": [{"segment_id": "eigen-7", "ts_sec": 0, "end_sec": 2, "speaker": "Kim", "text": "Erster Satz."}],
        "agent_notes": [{"agent_id": "anna", "markdown": "Kurz", "segment_refs": ["eigen-7"]}]}));
    assert_eq!(code, 200, "{text}");
    let id = serde_json::from_str::<Value>(&text).unwrap()["id"].as_str().unwrap().to_owned();

    let relay = MemRelay::default();
    let pairing = SyncPairing::new(SyncKey::from_root([7; 16]), Some("https://relay.invalid")).unwrap();
    let sync = |home: &Path| { sync_once(home, &RelayClient::new(&pairing, relay.clone()).unwrap()).unwrap(); };
    sync(a.path());
    sync(b.path());
    let there = MeetingStore::new(b.path()).get_optional(&id).unwrap().expect("Import kommt an");
    assert!(there.metadata.agent_notes.is_empty());
    let mut renamed = there;
    renamed.title = "Neu".into();
    MeetingStore::new(b.path()).save(&renamed).unwrap();
    sync(b.path());
    sync(a.path());
    let m = tell.human("GET", &format!("/api/meetings/{id}"), Value::Null)["meeting"].clone();
    assert_eq!((&m["title"], &m["segments"][0]["speaker"]), (&json!("Neu"), &json!("Kim")));
    assert_eq!((&m["agentNotes"][0]["missingEvidence"], &m["agentNotes"][0]["evidence"][0]["segmentId"]), (&json!(0), &json!("eigen-7")));
}
