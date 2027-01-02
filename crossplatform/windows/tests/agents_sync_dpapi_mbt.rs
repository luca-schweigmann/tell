//! Modellbasierter Test für Agent-Zugang, Sync und Versiegelung (Track E). Läuft gegen den echten Loopback-Server
//! (`Server::start`, TCP), die echten Agents- und Sync-Routen und einen Relay im Speicher (`RelayHttp`), nie gegen Attrappen
//! der Prüflogik.
//!
//! Invarianten (je Seed 80 zufällige Schritte, 100 Seeds):
//!   1. Ein widerrufenes, verändertes oder fehlendes Token bekommt immer 401.
//!   2. Ein gültiges Token ohne den Scope der Route oder des MCP-Tools bekommt immer 403 (MCP: JSON-RPC `-32003`);
//!      `tools/list` zeigt genau die Tools, deren Scope das Token trägt.
//!   3. Die Datenschutz-Sperre und eine kaputte Freigabedatei sperren `/v1` und `/mcp` (503), vor jeder Scope-Prüfung.
//!   4. diff3 verliert bei parallelen Änderungen verschiedener Absätze keine Zeile und besteht alle Vertragsvektoren;
//!      zwei Geräte, die verschiedene Notizzeilen desselben Meetings ändern, haben nach dem Sync beide Änderungen.
//!   5. Versiegelte Dateien (Tokens, Webhook-Secrets, Sync-Kopplung) beginnen mit `TELLSEAL1` und enthalten nie ein
//!      ausgegebenes Geheimnis im Klartext. „Tresor leeren“ und „Schlüssel wechseln“ lassen den alten Tresor leer zurück.
//!   6. `GET /api/agents` (Tell-Fenster) nennt nie ein ausgegebenes Geheimnis; der Pause-Schalter eines Webhooks steht
//!      danach genau so in der Liste.
//!   7. `resources/list` und `resources/read` über `/mcp` verlangen `read:meetings` (sonst 403/`-32003`), hinter Token,
//!      Sperre und `mcp` wie jedes Tool.
//!   8. Eine unlesbare Kopplung (`phase: "error"`) wird nie still überschrieben: Jede Aktion, die den Schlüssel braucht oder
//!      ersetzt, endet mit 409 und lässt die Datei Byte für Byte stehen. Hinaus führen nur die wieder heile Datei und
//!      bewusstes Trennen; danach klappt neu einrichten oder koppeln (eigener Lauf: 30 Seeds, 40 Schritte).
//!   9. Der Reparaturweg (`disable` mit `onlyIfUnreadable`) entfernt nie einen lesbaren Schlüssel, auch wenn dieser erst nach
//!      der letzten Abfrage der Oberfläche wieder lesbar wurde. Einen unlesbaren legt er Byte für Byte als
//!      `pairing.json.broken-<Zeit>` beiseite. Fehlermeldungen nennen weder Link noch Schlüssel.
//!  10. `GET /api/sync` nennt nie Kopplungs-Link, QR-Code oder die 12 Wörter. Nur `POST /api/sync/pairing` liefert den Link.
//!  11. Während eines laufenden Abgleichs endet `disable` in beiden Formen mit 409 und lässt die Kopplung stehen.
//!
//! `lock_set_while_the_body_arrives_still_wins` prüft das Zeitfenster zwischen Anmeldung und Body: wird die Sperre
//! gesetzt, während der Body noch unterwegs ist, antwortet Tell trotzdem 503.
//!
//! Jede verletzte Invariante meldet Seed, Schritt und die Spur bis dahin. Die Mutationsbeweise stehen im PR.
//!
//! `e2e_fixture_server` (ignoriert) startet denselben Aufbau für `tests/ui_agents_sync_e2e.mjs`.

#[path = "support/fixture_end.rs"]
mod fixture_end;

use serde_json::{json, Value};
use std::{
    collections::{BTreeMap, BTreeSet},
    io::{ErrorKind, Read, Write},
    net::TcpStream,
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
};
use tell_core::{
    connections::{sealer, write_secret, Scope, SEAL_MAGIC},
    sync::diff3,
};
use tell_win::{
    extensions::{SyncExtension, SyncRunner, CLEAR_CONFIRMATION},
    meeting_synthesis::NoteLine,
    meetings::{Meeting, MeetingPrivacy, MeetingStore},
    server::{App, Extensions, Platform, Server},
    sync::{sync_once, RelayClient, RelayHttp, SyncKey, SyncPairing, SyncReport},
};
use url::Url;

const SEEDS: u64 = 100;
const STEPS: usize = 80;

// MARK: Zufall

struct Rng(u64);
impl Rng {
    fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    }
    fn below(&mut self, n: usize) -> usize {
        (self.next() % n as u64) as usize
    }
    fn chance(&mut self, percent: u64) -> bool {
        self.next() % 100 < percent
    }
}

// MARK: Relay im Speicher (Protokoll wie `tell-relay-worker`)

#[derive(Default)]
struct RelayState {
    seq: u64,
    vaults: BTreeMap<String, Vec<(u64, String, Vec<u8>)>>,
}

#[derive(Clone, Default)]
struct MemRelay(Arc<Mutex<RelayState>>);

impl MemRelay {
    fn blobs(&self, key: &SyncKey) -> usize {
        self.0.lock().unwrap().vaults.get(&key.vault_id()).map_or(0, Vec::len)
    }
}

impl RelayHttp for MemRelay {
    fn request(&self, method: &str, url: &Url, _bearer: &str, _ty: Option<&str>, body: &[u8]) -> tell_win::sync::Result<(u32, Vec<u8>)> {
        let segs: Vec<String> = url.path_segments().map(|s| s.map(str::to_owned).collect()).unwrap_or_default();
        let mut state = self.0.lock().unwrap();
        let RelayState { seq, vaults } = &mut *state;
        let vault = vaults.entry(segs.get(2).cloned().unwrap_or_default()).or_default();
        let name = segs.get(4).cloned();
        let reply = |status: u32, v: Value| Ok((status, serde_json::to_vec(&v).unwrap()));
        match (method, segs.get(3).map(String::as_str), name) {
            ("PUT", Some("blobs"), Some(name)) => {
                if vault.iter().any(|(_, n, _)| *n == name) {
                    return Ok((200, vec![]));
                }
                *seq += 1;
                vault.push((*seq, name, body.to_vec()));
                Ok((201, vec![]))
            }
            ("GET", Some("blobs"), Some(name)) => match vault.iter().find(|(_, n, _)| *n == name) {
                Some((_, _, data)) => Ok((200, data.clone())),
                None => Ok((404, vec![])),
            },
            ("GET", Some("blobs"), None) => {
                let after: u64 = url.query_pairs().find(|(k, _)| k == "after").and_then(|(_, v)| v.parse().ok()).unwrap_or(0);
                let items: Vec<_> = vault.iter().filter(|(s, _, _)| *s > after).take(500).collect();
                let next = items.last().map_or(after, |(s, _, _)| *s);
                let more = vault.iter().filter(|(s, _, _)| *s > after).count() > items.len();
                reply(200, json!({"items": items.iter().map(|(s, n, d)| json!({"name": n, "size": d.len(), "seq": s.to_string()})).collect::<Vec<_>>(),
                    "next": next.to_string(), "more": more}))
            }
            ("DELETE", Some("blobs"), None) => {
                let names: Vec<String> = serde_json::from_slice::<Value>(body)?["names"]
                    .as_array()
                    .map(|a| a.iter().filter_map(|n| n.as_str().map(str::to_owned)).collect())
                    .unwrap_or_default();
                vault.retain(|(_, n, _)| !names.contains(n));
                reply(200, json!({"deleted": names.len()}))
            }
            ("GET", Some("usage"), None) => {
                let bytes: usize = vault.iter().map(|(_, _, d)| d.len()).sum();
                reply(200, json!({"bytes": bytes, "count": vault.len(), "quota": 1u64 << 30, "seq": seq.to_string()}))
            }
            _ => Ok((404, vec![])),
        }
    }
}

/// Relay und eine Sperre, mit der ein Test den laufenden Abgleich anhält
struct MemRunner(MemRelay, Arc<Mutex<()>>);
impl SyncRunner for MemRunner {
    fn run_once(&self, home: &Path, pairing: &SyncPairing) -> Result<SyncReport, String> {
        let relay = RelayClient::new(pairing, self.0.clone()).map_err(|e| e.to_string())?;
        let _go = self.1.lock().unwrap_or_else(|e| e.into_inner());
        sync_once(home, &relay).map_err(|e| e.to_string())
    }
    fn clear_vault(&self, pairing: &SyncPairing) -> Result<usize, String> {
        RelayClient::new(pairing, self.0.clone()).and_then(|r| r.clear_all()).map_err(|e| e.to_string())
    }
}

// MARK: Echter Server

struct Quiet;
impl Platform for Quiet {
    fn status(&self) -> Value {
        json!({"engineReady": true, "modelLoaded": true, "recording": false, "busy": false})
    }
}

struct Fixture {
    _dir: tempfile::TempDir,
    home: PathBuf,
    addr: String,
    session: String,
    relay: MemRelay,
    /// Solange gehalten, bleibt jeder Abgleich mitten im Lauf stehen
    hold: Arc<Mutex<()>>,
}

fn start() -> Fixture {
    tell_win::sync::dpapi::install();
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().to_path_buf();
    std::fs::create_dir_all(home.join("data/meetings")).unwrap();
    std::fs::write(home.join("data/glossary.json"), br#"{"terms":["Tell"],"aliases":{}}"#).unwrap();
    let relay = MemRelay::default();
    let hold = Arc::<Mutex<()>>::default();
    let sync = SyncExtension::new(&home, Arc::new(MemRunner(relay.clone(), hold.clone())));
    let app = App::new(&home, Arc::new(Quiet), Extensions { sync: Some(Arc::new(sync)), ..Default::default() });
    app.route("POST", "/api/config", &json!({"onboardingDone": true})).unwrap();
    let server = Server::start(app).unwrap();
    let addr = server.url.trim_start_matches("http://").to_owned();
    let session = server.ui_path.trim_start_matches("/session/").trim_end_matches('/').to_owned();
    Fixture { _dir: dir, home, addr, session, relay, hold }
}

impl Fixture {
    fn send(&self, method: &str, path: &str, headers: &str, body: Option<&Value>) -> (u16, Value) {
        let body = body.map(Value::to_string).unwrap_or_default();
        let mut s = TcpStream::connect(&self.addr).unwrap();
        let request = format!("{method} {path} HTTP/1.1\r\nHost: {}\r\n{headers}Content-Length: {}\r\n\r\n{body}", self.addr, body.len());
        // Lehnt der Server früh ab und schließt, bricht das Schreiben ab. Seine Antwort wird trotzdem gelesen und geprüft
        if let Err(e) = s.write_all(request.as_bytes()) {
            assert!(matches!(e.kind(), ErrorKind::BrokenPipe | ErrorKind::ConnectionReset), "{method} {path}: {e}");
        }
        let mut raw = String::new();
        s.read_to_string(&mut raw).unwrap_or_else(|e| panic!("{method} {path}: {e}"));
        let code = raw.get(9..12).and_then(|c| c.parse().ok()).unwrap_or(0);
        let json = raw.split_once("\r\n\r\n").and_then(|(_, b)| serde_json::from_str(b).ok()).unwrap_or(Value::Null);
        (code, json)
    }
    /// Tell-Fenster (Sitzungs-Token)
    fn owner(&self, method: &str, path: &str, body: Option<Value>) -> (u16, Value) {
        self.send(method, path, &format!("X-Tell-Token: {}\r\n", self.session), body.as_ref())
    }
    /// Agent mit Bearer-Token (oder ohne)
    fn agent(&self, method: &str, path: &str, bearer: Option<&str>, body: Option<Value>) -> (u16, Value) {
        let auth = bearer.map(|t| format!("Authorization: Bearer {t}\r\n")).unwrap_or_default();
        self.send(method, path, &auth, body.as_ref())
    }
}

// MARK: Modell

/// `/v1`-Routen mit dem Scope, den sie verlangen (`None`: jedes gültige Token)
const ROUTES: [(&str, &str, Option<Scope>); 10] = [
    ("GET", "/v1/health", None),
    ("GET", "/v1/meetings", Some(Scope::ReadMeetings)),
    ("GET", "/v1/status", Some(Scope::ReadMeetings)),
    ("GET", "/v1/dictations?limit=3", Some(Scope::ReadDictations)),
    ("GET", "/v1/vocabulary", Some(Scope::ReadVocabulary)),
    ("GET", "/v1/snippets", Some(Scope::ReadVocabulary)),
    ("GET", "/v1/clips", Some(Scope::ReadClips)),
    ("POST", "/v1/meetings/m1/markers", Some(Scope::WriteMarkers)),
    ("POST", "/v1/meetings/m1/notes", Some(Scope::WriteMeetings)),
    ("POST", "/v1/vocabulary", Some(Scope::WriteVocabulary)),
];

/// MCP-Tools mit ihrem Scope und gültigen Argumenten
fn tools() -> Vec<(&'static str, Scope, Value)> {
    vec![
        ("tell_list_meetings", Scope::ReadMeetings, json!({})),
        ("tell_search", Scope::ReadMeetings, json!({"query": "Budget"})),
        ("get_recording_status", Scope::ReadMeetings, json!({})),
        ("tell_list_history", Scope::ReadDictations, json!({"limit": 2})),
        ("tell_list_dictations", Scope::ReadDictations, json!({})),
        ("tell_list_glossary", Scope::ReadVocabulary, json!({})),
        ("tell_list_snippets", Scope::ReadVocabulary, json!({})),
        ("tell_list_clips", Scope::ReadClips, json!({})),
        ("add_meeting_marker", Scope::WriteMarkers, json!({"id": "m1", "ts_sec": 1, "text": "x"})),
        ("tell_add_note", Scope::WriteMeetings, json!({"meeting_id": "m1", "markdown": "x"})),
    ]
}

#[derive(Debug, Clone)]
struct Token {
    id: String,
    plain: String,
    scopes: BTreeSet<Scope>,
    revoked: bool,
}

#[derive(Default)]
struct Model {
    tokens: Vec<Token>,
    locked: bool,
    access_broken: bool,
    /// Webhook-ID und ob er aktiv ist
    webhooks: Vec<(String, bool)>,
    /// Jedes je ausgegebene Geheimnis: darf nie im Klartext auf der Platte stehen
    secrets: BTreeSet<String>,
    /// Kopplung aktiv (Sync eingerichtet)
    sync: Option<SyncKey>,
}

#[derive(Debug, PartialEq)]
enum Expect {
    Unauthorized,
    Locked,
    Forbidden,
    Allowed,
}

impl Model {
    fn expect(&self, token: Option<&Token>, need: Option<Scope>) -> Expect {
        match token {
            None => Expect::Unauthorized,
            Some(t) if t.revoked => Expect::Unauthorized,
            Some(_) if self.locked || self.access_broken => Expect::Locked,
            Some(t) if need.is_some_and(|s| !t.scopes.contains(&s)) => Expect::Forbidden,
            Some(_) => Expect::Allowed,
        }
    }
}

fn status_matches(expect: &Expect, code: u16) -> bool {
    match expect {
        Expect::Unauthorized => code == 401,
        Expect::Locked => code == 503,
        Expect::Forbidden => code == 403,
        Expect::Allowed => ![401, 403, 503].contains(&code) && code != 0,
    }
}

/// Bearer zu einem Modell-Token: echt, mit einem veränderten Zeichen oder frei erfunden
fn presented(rng: &mut Rng, model: &Model) -> (Option<String>, Option<Token>) {
    let pick = rng.below(10);
    if model.tokens.is_empty() || pick == 0 {
        return (None, None);
    }
    let t = model.tokens[rng.below(model.tokens.len())].clone();
    match pick {
        1 => {
            let mut forged = t.plain.clone();
            let last = forged.pop().unwrap();
            forged.push(if last == '0' { '1' } else { '0' });
            (Some(forged), None)
        }
        2 => (Some(format!("tell_{}.{}", "0".repeat(16), "f".repeat(64))), None),
        _ => (Some(t.plain.clone()), Some(t)),
    }
}

/// Invariante 5: versiegelte Dateien tragen den Kopf, keine Datei unter `home` enthält ein ausgegebenes Geheimnis
fn check_disk(home: &Path, model: &Model) -> Result<(), String> {
    let mut stack = vec![home.to_path_buf()];
    while let Some(dir) = stack.pop() {
        for entry in std::fs::read_dir(&dir).map_err(|e| e.to_string())?.flatten() {
            let path = entry.path();
            if path.is_dir() {
                stack.push(path);
                continue;
            }
            let bytes = std::fs::read(&path).unwrap_or_default();
            let rel = path.strip_prefix(home).unwrap().to_string_lossy().replace('\\', "/");
            let sealed = rel == "agent-api/tokens.json" || rel.starts_with("webhook-secrets/") || rel == "data/sync/pairing.json";
            if sealed && !bytes.starts_with(SEAL_MAGIC) {
                return Err(format!("{rel} ist nicht versiegelt"));
            }
            let text = String::from_utf8_lossy(&bytes);
            if let Some(s) = model.secrets.iter().find(|s| text.contains(s.as_str())) {
                return Err(format!("{rel} enthält ein Geheimnis im Klartext ({}…)", &s[..s.len().min(12)]));
            }
        }
    }
    Ok(())
}

/// Kopplungs-Link und QR-Code auf ausdrückliche Anfrage
fn shown_pairing(f: &Fixture) -> Result<SyncPairing, String> {
    let (code, r) = f.owner("POST", "/api/sync/pairing", None);
    let pairing = r["pairingUri"].as_str().and_then(|u| SyncPairing::from_uri(u).ok());
    pairing.filter(|_| code == 200 && r["qrSvg"].as_str().is_some_and(|s| s.starts_with("<svg"))).ok_or_else(|| format!("Kopplung zeigen: {code} {r}"))
}

#[test]
fn confirmed_reset_replaces_a_vault_with_a_permanently_unreadable_packet() {
    let f = start();
    assert_eq!(f.owner("POST", "/api/sync/create", None).0, 200);
    let old = shown_pairing(&f).unwrap().key;
    {
        let mut relay = f.relay.0.lock().unwrap();
        relay.seq += 1;
        let seq = relay.seq;
        relay.vaults.entry(old.vault_id()).or_default().push((seq, "00000000000000000000000000000001.tsb".into(), vec![0; 560]));
    }
    for _ in 0..2 {
        assert_eq!(f.owner("POST", "/api/sync/now", None).1["quarantined"], 1);
    }
    let (code, error) = f.owner("POST", "/api/sync/rotate-key", Some(json!({"confirm": true})));
    assert_eq!(code, 409);
    assert!(error.to_string().contains("Sync-Tresor leeren"));
    assert_eq!(f.owner("POST", "/api/sync/clear-vault", Some(json!({"confirm": true}))).0, 400);
    assert!(f.relay.blobs(&old) > 0);
    assert_eq!(f.owner("POST", "/api/sync/clear-vault", Some(json!({"confirm": CLEAR_CONFIRMATION}))).0, 200);
    assert_eq!(f.relay.blobs(&old), 0);
    assert!(!f.home.join("data/sync/pairing.json").exists());
    assert_eq!(f.owner("POST", "/api/sync/create", None).0, 200);
    let new = shown_pairing(&f).unwrap().key;
    assert_ne!(old.vault_id(), new.vault_id());
    assert!(f.relay.blobs(&new) > 0, "Das lokale Wörterbuch muss wieder hochgeladen werden");
    assert_eq!(f.relay.blobs(&old), 0);
}

fn scope_subset(rng: &mut Rng) -> Vec<Scope> {
    let mut out: Vec<Scope> = Scope::ALL.into_iter().filter(|_| rng.chance(40)).collect();
    if out.is_empty() {
        out.push(Scope::ALL[rng.below(Scope::ALL.len())]);
    }
    out
}

fn step(rng: &mut Rng, f: &Fixture, model: &mut Model, trace: &mut Vec<String>) -> Result<(), String> {
    let roll = rng.below(28);
    match roll {
        // Token anlegen
        0..=2 => {
            let scopes = scope_subset(rng);
            let names: Vec<&str> = scopes.iter().map(|s| s.as_str()).collect();
            let (code, r) = f.owner("POST", "/api/agents/tokens", Some(json!({"name": format!("Agent {}", model.tokens.len()), "scopes": names})));
            trace.push(format!("create {names:?} → {code}"));
            if code != 200 {
                return Err(format!("Token anlegen: {code} {r}"));
            }
            let plain = r["token"].as_str().unwrap().to_owned();
            let id = r["entry"]["id"].as_str().unwrap().to_owned();
            if r["entry"].to_string().contains(plain.split_once('.').unwrap().1) {
                return Err("Listeneintrag enthält das Geheimnis".into());
            }
            model.secrets.insert(plain.clone());
            model.secrets.insert(plain.split_once('.').unwrap().1.to_owned());
            model.tokens.push(Token { id, plain, scopes: scopes.into_iter().collect(), revoked: false });
        }
        // Token widerrufen (auch doppelt: dann 404)
        3 if !model.tokens.is_empty() => {
            let i = rng.below(model.tokens.len());
            let (code, _) = f.owner("DELETE", &format!("/api/agents/tokens/{}", model.tokens[i].id), None);
            trace.push(format!("revoke {} → {code}", model.tokens[i].id));
            let want = if model.tokens[i].revoked { 404 } else { 200 };
            if code != want {
                return Err(format!("Widerruf: {code}, erwartet {want}"));
            }
            model.tokens[i].revoked = true;
        }
        // Datenschutz-Sperre
        4 => {
            let on = !model.locked;
            let (code, r) = f.owner("POST", "/api/agents/lock", Some(json!({"locked": on})));
            trace.push(format!("lock {on} → {code}"));
            if code != 200 {
                return Err(format!("Sperre: {code} {r}"));
            }
            model.locked = on;
        }
        // Freigabedatei kaputt oder heil
        5 => {
            model.access_broken = !model.access_broken;
            let text = if model.access_broken { "{kaputt" } else { r#"{"sharedMeetings":[],"dictations":true}"# };
            std::fs::write(f.home.join("mcp-access.json"), text).unwrap();
            trace.push(format!("access broken={}", model.access_broken));
        }
        // REST-Route
        6..=12 => {
            let (method, path, need) = ROUTES[rng.below(ROUTES.len())];
            let (bearer, token) = presented(rng, model);
            let body = (method == "POST").then(|| if path.ends_with("notes") { json!({"markdown": "Agent"}) } else { json!({"ts_sec": 1, "text": "x"}) });
            let (code, r) = f.agent(method, path, bearer.as_deref(), body);
            let expect = model.expect(token.as_ref(), need);
            trace.push(format!("{method} {path} token={:?} → {code} (Modell {expect:?})", token.as_ref().map(|t| &t.id)));
            if !status_matches(&expect, code) {
                return Err(format!("{method} {path}: {code} {r}, Modell erwartet {expect:?}"));
            }
            if expect == Expect::Allowed && path == "/v1/health" && r["scopes"].as_array().map(Vec::len) != token.map(|t| t.scopes.len()) {
                return Err(format!("/v1/health nennt falsche Scopes: {r}"));
            }
        }
        // MCP tools/call
        13..=17 => {
            let all = tools();
            let (tool, scope, args) = &all[rng.below(all.len())];
            let (bearer, token) = presented(rng, model);
            let msg = json!({"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": tool, "arguments": args}});
            let (code, r) = f.agent("POST", "/mcp", bearer.as_deref(), Some(msg));
            let transport = model.expect(token.as_ref(), Some(Scope::Mcp));
            let expect = if transport == Expect::Allowed { model.expect(token.as_ref(), Some(*scope)) } else { transport };
            trace.push(format!("mcp {tool} token={:?} → {code} (Modell {expect:?})", token.as_ref().map(|t| &t.id)));
            if !status_matches(&expect, code) {
                return Err(format!("/mcp {tool}: {code} {r}, Modell erwartet {expect:?}"));
            }
            let tool_denied = r["error"]["code"] == -32003;
            if code == 403 && token.as_ref().is_some_and(|t| t.scopes.contains(&Scope::Mcp)) != tool_denied {
                return Err(format!("/mcp {tool}: 403 ohne passenden JSON-RPC-Fehler: {r}"));
            }
        }
        // MCP tools/list zeigt genau die erlaubten Tools
        18 | 19 => {
            let (bearer, token) = presented(rng, model);
            let (code, r) = f.agent("POST", "/mcp", bearer.as_deref(), Some(json!({"jsonrpc": "2.0", "id": 2, "method": "tools/list"})));
            let expect = model.expect(token.as_ref(), Some(Scope::Mcp));
            trace.push(format!("mcp tools/list → {code} (Modell {expect:?})"));
            if !status_matches(&expect, code) {
                return Err(format!("tools/list: {code}, Modell erwartet {expect:?}"));
            }
            if let (Expect::Allowed, Some(t)) = (expect, token) {
                let listed: BTreeSet<String> = r["result"]["tools"].as_array().unwrap().iter().map(|x| x["name"].as_str().unwrap().to_owned()).collect();
                for (tool, scope, _) in tools() {
                    if listed.contains(tool) != t.scopes.contains(&scope) {
                        return Err(format!("tools/list: {tool} sichtbar={} bei Scopes {:?}", listed.contains(tool), t.scopes));
                    }
                }
            }
        }
        // Webhook anlegen oder löschen
        20 => {
            if model.webhooks.is_empty() || rng.chance(60) {
                let (code, r) = f.owner("POST", "/api/agents/webhooks", Some(json!({"url": "https://hooks.example.com/tell", "events": ["meeting.started", "transcript.ready"]})));
                trace.push(format!("webhook add → {code}"));
                if code != 200 {
                    return Err(format!("Webhook anlegen: {code} {r}"));
                }
                model.secrets.insert(r["secret"].as_str().unwrap().to_owned());
                model.webhooks.push((r["endpoint"]["id"].as_str().unwrap().to_owned(), true));
            } else {
                let (id, _) = model.webhooks.remove(rng.below(model.webhooks.len()));
                let (code, _) = f.owner("DELETE", &format!("/api/agents/webhooks/{id}"), None);
                trace.push(format!("webhook delete {id} → {code}"));
                if code != 200 || f.home.join(format!("webhook-secrets/tell.webhook.{id}")).exists() {
                    return Err(format!("Webhook löschen: {code}, Secret-Datei bleibt"));
                }
            }
        }
        // Sync einrichten, Schlüssel wechseln, Tresor leeren (mit falscher und richtiger Bestätigung)
        21..=23 => match model.sync.clone() {
            None => {
                let (code, r) = f.owner("POST", "/api/sync/create", None);
                trace.push(format!("sync create → {code}"));
                if code != 200 {
                    return Err(format!("Sync einrichten: {code} {r}"));
                }
                let pairing = shown_pairing(f)?;
                model.secrets.insert(pairing.key.phrase());
                model.secrets.insert(pairing.uri());
                model.sync = Some(pairing.key);
            }
            Some(old) if rng.chance(50) => {
                let (code, r) = f.owner("POST", "/api/sync/rotate-key", Some(json!({"confirm": true})));
                trace.push(format!("sync rotate → {code}"));
                if code != 200 {
                    return Err(format!("Schlüssel wechseln: {code} {r}"));
                }
                if f.relay.blobs(&old) != 0 {
                    return Err(format!("alter Tresor nach dem Wechsel nicht leer: {} Blobs", f.relay.blobs(&old)));
                }
                let pairing = shown_pairing(f)?;
                if pairing.key == old || r["recovery_words"].as_array().map(Vec::len) != Some(12) {
                    return Err("Schlüsselwechsel ohne neuen Schlüssel oder ohne 12 Wörter".into());
                }
                model.secrets.insert(pairing.key.phrase());
                model.secrets.insert(pairing.uri());
                model.sync = Some(pairing.key);
            }
            Some(key) => {
                let (code, _) = f.owner("POST", "/api/sync/clear-vault", Some(json!({"confirm": "leeren"})));
                if code != 400 || !f.home.join("data/sync/pairing.json").exists() {
                    return Err(format!("Tresor leeren ohne exakte Bestätigung: {code}"));
                }
                let (code, r) = f.owner("POST", "/api/sync/clear-vault", Some(json!({"confirm": CLEAR_CONFIRMATION})));
                trace.push(format!("sync clear → {code}"));
                if code != 200 || f.relay.blobs(&key) != 0 || f.home.join("data/sync/pairing.json").exists() {
                    return Err(format!("Tresor leeren: {code} {r}, {} Blobs übrig", f.relay.blobs(&key)));
                }
                model.sync = None;
            }
        },
        // Tell-Fenster: Übersicht ohne Geheimnisse, Webhooks mit dem Zustand des Modells
        24 => {
            let (code, r) = f.owner("GET", "/api/agents", None);
            trace.push(format!("agents overview → {code}"));
            let text = r.to_string();
            if code != 200 {
                return Err(format!("GET /api/agents: {code} {r}"));
            }
            if let Some(s) = model.secrets.iter().find(|s| text.contains(s.as_str())) {
                return Err(format!("GET /api/agents nennt ein Geheimnis ({}…)", &s[..s.len().min(12)]));
            }
            let listed: Vec<(String, bool)> = r["webhooks"].as_array().unwrap().iter().map(|w| (w["id"].as_str().unwrap().to_owned(), w["enabled"] == true)).collect();
            if listed != model.webhooks || r["locked"] != json!(model.locked || model.access_broken) {
                return Err(format!("GET /api/agents: Webhooks {listed:?} / gesperrt {}, Modell {:?} / {}", r["locked"], model.webhooks, model.locked));
            }
        }
        // Webhook pausieren oder fortsetzen
        25 if !model.webhooks.is_empty() => {
            let i = rng.below(model.webhooks.len());
            let (id, on) = model.webhooks[i].clone();
            let (code, r) = f.owner("POST", &format!("/api/agents/webhooks/{id}"), Some(json!({"enabled": !on})));
            trace.push(format!("webhook {id} enabled={} → {code}", !on));
            if code != 200 || r["enabled"] != json!(!on) {
                return Err(format!("Webhook umschalten: {code} {r}"));
            }
            model.webhooks[i].1 = !on;
        }
        // MCP-Ressourcen: Liste und Lesen verlangen `read:meetings`
        26 | 27 => {
            let (bearer, token) = presented(rng, model);
            let msg = if roll == 26 {
                json!({"jsonrpc": "2.0", "id": 3, "method": "resources/list"})
            } else {
                json!({"jsonrpc": "2.0", "id": 4, "method": "resources/read", "params": {"uri": "tell://meetings"}})
            };
            let (code, r) = f.agent("POST", "/mcp", bearer.as_deref(), Some(msg.clone()));
            let transport = model.expect(token.as_ref(), Some(Scope::Mcp));
            let expect = if transport == Expect::Allowed { model.expect(token.as_ref(), Some(Scope::ReadMeetings)) } else { transport };
            trace.push(format!("mcp {} token={:?} → {code} (Modell {expect:?})", msg["method"], token.as_ref().map(|t| &t.id)));
            if !status_matches(&expect, code) {
                return Err(format!("{}: {code} {r}, Modell erwartet {expect:?}", msg["method"]));
            }
            match expect {
                Expect::Forbidden if token.as_ref().is_some_and(|t| t.scopes.contains(&Scope::Mcp)) && r["error"]["code"] != -32003 => {
                    return Err(format!("{}: 403 ohne JSON-RPC -32003: {r}", msg["method"]));
                }
                Expect::Allowed if r.get("result").is_none() => return Err(format!("{}: erlaubt, aber ohne Ergebnis: {r}", msg["method"])),
                _ if expect != Expect::Allowed && r.get("result").is_some() => return Err(format!("{}: abgelehnt, aber mit Ergebnis: {r}", msg["method"])),
                _ => {}
            }
        }
        _ => {}
    }
    check_disk(&f.home, model)
}

fn run_seed(seed: u64) -> Result<(), String> {
    let mut rng = Rng(seed.wrapping_mul(0x2545_F491_4F6C_DD1D) ^ 0x7E11);
    let f = start();
    let mut model = Model::default();
    let mut trace = vec![];
    for n in 0..STEPS {
        if let Err(e) = step(&mut rng, &f, &mut model, &mut trace) {
            let tail = trace.iter().rev().take(12).rev().cloned().collect::<Vec<_>>().join("\n    ");
            return Err(format!("Seed {seed} Schritt {n}: {e}\n    {tail}"));
        }
    }
    Ok(())
}

#[test]
fn agent_access_sync_and_sealing_hold_across_random_runs() {
    let failures: Vec<String> = (0..SEEDS).filter_map(|s| run_seed(s).err()).collect();
    assert!(failures.is_empty(), "{} von {SEEDS} Seeds rot:\n{}", failures.len(), failures.iter().take(5).cloned().collect::<Vec<_>>().join("\n"));
}

// MARK: Invariante 8: unlesbare Kopplung

enum Pairing {
    Off,
    On(SyncKey),
    /// Beschädigte Datei und, falls vorher gekoppelt, der heile Stand
    Broken { bytes: Vec<u8>, before: Option<(Vec<u8>, SyncKey)> },
}

/// Beschädigt die Kopplung auf eine von sechs Arten und gibt die geschriebenen Bytes zurück. Die letzten beiden enthalten
/// den echten Schlüssel, damit ihn eine geschwätzige Fehlermeldung verraten würde.
fn damage(path: &Path, kind: usize, uri: &str) -> Vec<u8> {
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    match kind {
        0 => std::fs::write(path, [SEAL_MAGIC, b"kein Umschlag"].concat()).unwrap(),
        1 => {
            write_secret(sealer(), path, br#"{"uri":"tell-sync://abgeschnitten"}"#).unwrap();
            let sealed = std::fs::read(path).unwrap();
            std::fs::write(path, &sealed[..sealed.len() / 2]).unwrap();
        }
        2 => write_secret(sealer(), path, b"{kaputt").unwrap(),
        3 => write_secret(sealer(), path, br#"{"uri":"tell-sync://kaputt"}"#).unwrap(),
        4 => write_secret(sealer(), path, json!({"uri": format!("{uri}-zuviel")}).to_string().as_bytes()).unwrap(),
        _ => std::fs::write(path, json!({"uri": null, (uri): 1}).to_string()).unwrap(),
    }
    std::fs::read(path).unwrap()
}

/// Status und Fehlermeldungen nennen weder Kopplungs-Link noch Schlüssel
fn check_silent(text: &str, keys: &[SyncKey]) -> Result<(), String> {
    let text = text.to_lowercase();
    let leak = text.contains("tell-sync:") || keys.iter().any(|k| text.contains(&k.phrase()) || text.contains(&k.phrase().replace(' ', "-")));
    if leak { Err(format!("Antwort verrät den Schlüssel: {text}")) } else { Ok(()) }
}

/// Inhalte aller beiseitegelegten Kopplungen, älteste zuerst
fn aside_files(path: &Path) -> Vec<Vec<u8>> {
    let mut files: Vec<PathBuf> = std::fs::read_dir(path.parent().unwrap()).into_iter().flatten().flatten().map(|e| e.path()).collect();
    files.retain(|p| p.file_name().unwrap().to_string_lossy().starts_with("pairing.json.broken-"));
    files.sort();
    files.iter().map(|p| std::fs::read(p).unwrap()).collect()
}

/// Hält einen echten Abgleich mitten im Lauf an und versucht zu trennen
fn disconnect_during_sync(f: &Fixture, path: &Path) -> Result<(), String> {
    let before = std::fs::read(path).unwrap();
    std::thread::scope(|scope| {
        let held = f.hold.lock().unwrap();
        let sync = scope.spawn(|| f.owner("POST", "/api/sync/now", None).0);
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
        while f.owner("GET", "/api/sync", None).1["phase"] != "syncing" {
            if std::time::Instant::now() > deadline {
                return Err("Abgleich startet nicht".into());
            }
        }
        let codes = [json!({}), json!({"onlyIfUnreadable": true})].map(|body| f.owner("POST", "/api/sync/disable", Some(body)).0);
        let kept = std::fs::read(path).ok().as_ref() == Some(&before);
        drop(held);
        let synced = sync.join().unwrap();
        if codes != [409, 409] || !kept || synced != 200 {
            return Err(format!("Trennen im Abgleich: {codes:?}, Kopplung unverändert: {kept}, Abgleich: {synced}"));
        }
        Ok(())
    })
}

fn check_pairing(f: &Fixture, path: &Path, state: &Pairing, aside: &[Vec<u8>], keys: &[SyncKey]) -> Result<(), String> {
    let (code, r) = f.owner("GET", "/api/sync", None);
    for answer in [&r, &f.owner("GET", "/api/sync/status", None).1] {
        check_silent(&answer.to_string(), keys)?;
        if answer.get("pairingUri").is_some() || answer.get("qrSvg").is_some() {
            return Err(format!("Status liefert Kopplungsdaten: {answer}"));
        }
    }
    if aside_files(path) != aside {
        return Err(format!("beiseitegelegt: {} Dateien, Modell {}", aside_files(path).len(), aside.len()));
    }
    let (_, app) = f.owner("GET", "/api/status", None);
    if app["syncPhase"] != r["phase"] || app["syncEnabled"] != r["enabled"] {
        return Err(format!("/api/status widerspricht /api/sync: {app} {r}"));
    }
    let seen = (code, r["phase"].as_str().unwrap_or(""), r["enabled"] == true);
    let ok = match state {
        Pairing::Off => seen == (200, "off", false) && !path.exists(),
        Pairing::On(key) => seen == (200, "idle", true) && shown_pairing(f)?.key == *key,
        Pairing::Broken { bytes, .. } => {
            if std::fs::read(path).ok().as_ref() != Some(bytes) {
                return Err("unlesbare Kopplung wurde still verändert".into());
            }
            seen == (200, "error", true) && r["lastError"].as_str().is_some_and(|e| e.contains("nicht lesbar"))
        }
    };
    ok.then_some(()).ok_or_else(|| format!("Status passt nicht zum Modell: {code} {r}"))
}

fn pairing_runs(seeds: impl Iterator<Item = u64>) -> BTreeMap<String, usize> {
    let mut seen: BTreeMap<String, usize> = BTreeMap::new();
    for seed in seeds {
        let mut rng = Rng(seed ^ 0xB20C);
        let f = start();
        let path = f.home.join("data/sync/pairing.json");
        let mut state = Pairing::Off;
        let mut aside: Vec<Vec<u8>> = vec![];
        let mut trace: Vec<String> = vec![];
        let mut keys: Vec<SyncKey> = (1..=3).map(|n| SyncKey::from_root([n; 16])).collect();
        for n in 0..40 {
            let known = SyncKey::from_root([rng.below(3) as u8 + 1; 16]);
            let actions = [
                ("create", json!({})),
                ("pair", json!({"input": known.phrase()})),
                ("now", json!({})),
                ("background", json!({"enabled": true})),
                ("recovery-words", json!({"confirm": true})),
                ("pairing", json!({})),
                ("rotate-key", json!({"confirm": true})),
                ("clear-vault", json!({"confirm": CLEAR_CONFIRMATION})),
                ("disable", json!({})),
                ("repair", json!({"onlyIfUnreadable": true})),
            ];
            let pick = rng.below(actions.len() + 5);
            let result = if let Some((name, body)) = actions.get(pick) {
                let route = if *name == "repair" { "disable" } else { name };
                let (code, r) = f.owner("POST", &format!("/api/sync/{route}"), Some(body.clone()));
                let broken = matches!(state, Pairing::Broken { .. });
                trace.push(format!("{name} → {code}"));
                *seen.entry(format!("{name}{}", if broken { " unlesbar" } else { "" })).or_default() += 1;
                let want = match (&state, *name) {
                    (_, "create" | "pair" | "disable" | "repair") if !broken => 200,
                    (Pairing::Broken { .. }, "disable" | "repair") | (Pairing::On(_), _) => 200,
                    (Pairing::Broken { .. }, _) => 409,
                    (Pairing::Off, _) => 400,
                };
                // Trennen löscht, was da ist. Der Reparaturweg legt nur Unlesbares beiseite.
                let removes = match *name {
                    "disable" => Some(!matches!(state, Pairing::Off)),
                    "repair" => Some(broken),
                    _ => None,
                };
                if let (200, "repair", Pairing::Broken { bytes, .. }) = (code, *name, &state) {
                    aside.push(bytes.clone());
                }
                if code == 200 {
                    state = match *name {
                        "repair" if !broken => state,
                        "create" | "rotate-key" => Pairing::On(shown_pairing(&f).unwrap().key),
                        "pair" => Pairing::On(known),
                        "disable" | "repair" | "clear-vault" => Pairing::Off,
                        _ => state,
                    };
                }
                if let Pairing::On(key) = &state {
                    keys.push(key.clone());
                }
                if code != want || removes.is_some_and(|gone| r["removed"] != gone) {
                    Err(format!("{name}: {code} {r}, Modell erwartet {want}, gelöscht: {removes:?}"))
                } else if code == 409 {
                    check_silent(&r.to_string(), &keys)
                } else {
                    Ok(())
                }
            } else if pick == actions.len() && matches!(state, Pairing::On(_)) {
                trace.push("Trennen im Abgleich".into());
                *seen.entry("Trennen im Abgleich".into()).or_default() += 1;
                disconnect_during_sync(&f, &path)
            } else if let Pairing::Broken { before: Some((bytes, key)), .. } = &state {
                // Die heile Datei ist zurück: derselbe Schlüssel gilt wieder
                std::fs::write(&path, bytes).unwrap();
                trace.push("Datei wieder heil".into());
                *seen.entry("wieder heil".into()).or_default() += 1;
                state = Pairing::On(key.clone());
                if rng.chance(50) {
                    // Die Oberfläche kennt noch „unlesbar“ (letzte Abfrage) und will jetzt löschen
                    let (code, r) = f.owner("POST", "/api/sync/disable", Some(json!({"onlyIfUnreadable": true})));
                    trace.push(format!("Reparaturweg direkt danach → {code} {r}"));
                    *seen.entry("wieder heil vor dem Löschen".into()).or_default() += 1;
                }
                Ok(())
            } else {
                let before = match &state {
                    Pairing::On(key) => Some((std::fs::read(&path).unwrap(), key.clone())),
                    _ => None,
                };
                let kind = rng.below(6);
                let uri = SyncPairing::new(keys.last().unwrap().clone(), None).unwrap().uri();
                state = Pairing::Broken { bytes: damage(&path, kind, &uri), before };
                trace.push(format!("beschädigt, Art {kind}"));
                *seen.entry(format!("Art {kind}")).or_default() += 1;
                Ok(())
            };
            if let Err(e) = result.and_then(|()| check_pairing(&f, &path, &state, &aside, &keys)) {
                panic!("Seed {seed} Schritt {n}: {e}\n    {}", trace.join("\n    "));
            }
        }
    }
    seen
}

#[test]
fn an_unreadable_pairing_is_never_overwritten_and_always_recoverable() {
    // Jeder Seed hat seinen eigenen Server und Ordner; zehn laufen gleichzeitig
    let mut seen: BTreeMap<String, usize> = BTreeMap::new();
    std::thread::scope(|scope| {
        let runs: Vec<_> = (0..10u64).map(|first| scope.spawn(move || pairing_runs((first..30).step_by(10)))).collect();
        for run in runs {
            for (what, n) in run.join().unwrap_or_else(|e| std::panic::resume_unwind(e)) {
                *seen.entry(what).or_default() += n;
            }
        }
    });
    for want in ["create unlesbar", "pair unlesbar", "rotate-key unlesbar", "clear-vault unlesbar", "disable unlesbar", "repair", "repair unlesbar", "pairing", "pairing unlesbar", "Trennen im Abgleich", "wieder heil", "wieder heil vor dem Löschen", "Art 0", "Art 1", "Art 2", "Art 3", "Art 4", "Art 5"] {
        assert!(seen.get(want).is_some_and(|n| *n >= 10), "„{want}“ kam zu selten vor: {seen:?}");
    }
}

// MARK: Invariante 4: diff3

#[test]
fn lock_set_while_the_body_arrives_still_wins() {
    let f = start();
    let (code, r) = f.owner("POST", "/api/agents/tokens", Some(json!({"name": "Langsam", "scopes": ["read:meetings", "mcp"]})));
    assert_eq!(code, 200, "{r}");
    let token = r["token"].as_str().unwrap().to_owned();
    for (path, body) in [("/mcp", json!({"jsonrpc": "2.0", "id": 1, "method": "tools/list"}).to_string()), ("/v1/meetings", "{}".to_owned())] {
        let method = if path == "/mcp" { "POST" } else { "GET" };
        let mut s = TcpStream::connect(&f.addr).unwrap();
        // Kopf mit Token zuerst: Tell meldet den Agenten an und wartet dann auf den Body
        write!(s, "{method} {path} HTTP/1.1\r\nHost: {}\r\nAuthorization: Bearer {token}\r\nContent-Length: {}\r\n\r\n", f.addr, body.len()).unwrap();
        s.flush().unwrap();
        std::thread::sleep(std::time::Duration::from_millis(150));
        let (code, _) = f.owner("POST", "/api/agents/lock", Some(json!({"locked": true})));
        assert_eq!(code, 200);
        write!(s, "{body}").unwrap();
        let mut raw = String::new();
        s.read_to_string(&mut raw).unwrap();
        assert!(raw.starts_with("HTTP/1.1 503"), "{path}: Sperre während des Bodys wurde übergangen: {}", raw.lines().next().unwrap_or(""));
        assert!(!raw.contains("\"tools\""), "{path}: Antwort enthält trotz Sperre Daten");
        f.owner("POST", "/api/agents/lock", Some(json!({"locked": false})));
    }
}

#[test]
fn diff3_passes_every_contract_vector() {
    let v: Value = serde_json::from_str(include_str!("../../../contract/diff3-vectors.json")).unwrap();
    let labels = ["a", "b"].map(|k| v["labels"][k].as_str().unwrap());
    let cases = v["cases"].as_array().unwrap();
    assert!(!cases.is_empty());
    for case in cases {
        let [base, a, b] = ["base", "a", "b"].map(|k| case[k].as_str().unwrap());
        let (text, conflicts) = diff3::merge(base, a, b, labels, [false; 2]).unwrap();
        assert_eq!(text, case["merged"], "{}", case["name"]);
        assert_eq!(conflicts as u64, case["conflicts"], "{}", case["name"]);
    }
}

/// Zwei Seiten ändern verschiedene, nicht benachbarte Absätze (ersetzen oder einen neuen dahinter einfügen). Das Ergebnis
/// ist genau beide Änderungen zusammen, ohne Konflikt und ohne verlorene Zeile.
#[test]
fn diff3_keeps_every_line_of_parallel_edits_to_different_paragraphs() {
    for seed in 0..SEEDS {
        let mut rng = Rng(seed ^ 0xD1FF3);
        for n in 0..STEPS {
            let len = 3 + rng.below(10);
            let base: Vec<String> = (0..len).map(|i| format!("Absatz {i} s{seed}n{n}")).collect();
            // Jede Seite bekommt eigene Absätze; zwischen Änderungen verschiedener Seiten bleibt einer unverändert
            let mut owner = vec![None; len];
            let mut last: Option<(usize, char)> = None;
            for (i, slot) in owner.iter_mut().enumerate() {
                if !rng.chance(45) {
                    continue;
                }
                let side = if rng.chance(50) { 'a' } else { 'b' };
                if last.is_some_and(|(j, s)| s != side && i - j < 2) {
                    continue;
                }
                *slot = Some(side);
                last = Some((i, side));
            }
            let edit = |side: char, rng: &mut Rng| -> (Vec<String>, Vec<String>) {
                let (mut out, mut added) = (vec![], vec![]);
                for (i, p) in base.iter().enumerate() {
                    if owner[i] != Some(side) {
                        out.push(p.clone());
                        continue;
                    }
                    if rng.chance(50) {
                        let changed = format!("{p} geändert von {side}");
                        added.push(changed.clone());
                        out.push(changed);
                    } else {
                        let new = format!("Neu nach {i} von {side}");
                        added.push(new.clone());
                        out.extend([p.clone(), new]);
                    }
                }
                (out, added)
            };
            let (a, added_a) = edit('a', &mut rng);
            let (b, added_b) = edit('b', &mut rng);
            let (merged, conflicts) = diff3::merge(&base.join("\n\n"), &a.join("\n\n"), &b.join("\n\n"), ["a", "b"], [false; 2]).unwrap();
            let lines: Vec<&str> = merged.split("\n\n").collect();
            assert_eq!(conflicts, 0, "Seed {seed} Schritt {n}: Konflikt\n{merged}");
            for line in added_a.iter().chain(&added_b) {
                assert!(lines.contains(&line.as_str()), "Seed {seed} Schritt {n}: „{line}“ verloren\n{merged}");
            }
            for (i, p) in base.iter().enumerate() {
                let replaced = added_a.iter().chain(&added_b).any(|l| l.starts_with(&format!("{p} geändert")));
                assert_eq!(lines.contains(&p.as_str()), !replaced, "Seed {seed} Schritt {n}: Absatz {i}\n{merged}");
            }
            assert_eq!(lines.len(), base.len() + added_a.iter().chain(&added_b).filter(|l| l.starts_with("Neu")).count());
        }
    }
}

/// Zwei Windows-Geräte, ein Tresor: jedes ändert eine andere Notizzeile desselben Meetings. Nach dem Abgleich haben beide
/// beide Änderungen, keine Zeile fehlt, kein Konfliktblock entsteht.
#[test]
fn two_devices_editing_different_note_lines_keep_both_after_sync() {
    for seed in 0..25u64 {
        let mut rng = Rng(seed ^ 0x5EED);
        let relay = MemRelay::default();
        let pairing = SyncPairing::new(SyncKey::from_root([seed as u8; 16]), None).unwrap();
        let client = || RelayClient::new(&pairing, relay.clone()).unwrap();
        let (a, b) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
        let len = 3 + rng.below(5);
        let mut m = Meeting::new(MeetingPrivacy::Standard, 1_800_000_000. + seed as f64);
        m.title = "Planung".into();
        m.finished = true;
        m.duration_sec = 600.;
        m.notes = (0..len).map(|i| NoteLine { id: format!("n{i}"), text: format!("Punkt {i}"), anchor_sec: i as f64 * 10. }).collect();
        MeetingStore::new(a.path()).save(&m).unwrap();
        sync_once(a.path(), &client()).unwrap();
        sync_once(b.path(), &client()).unwrap();
        let notes = |home: &Path| -> Vec<String> {
            MeetingStore::new(home).get_optional(&m.id).unwrap().map(|m| m.notes.into_iter().map(|n| n.text).collect()).unwrap_or_default()
        };
        assert_eq!(notes(b.path()).len(), len, "Seed {seed}: B hat die Notizen nicht");
        let i = rng.below(len);
        let j = (i + 2 + rng.below(len.saturating_sub(3).max(1))) % len;
        let edit = |home: &Path, k: usize, text: String| {
            let store = MeetingStore::new(home);
            let mut mm = store.get_optional(&m.id).unwrap().unwrap();
            mm.notes[k].text = text;
            store.save(&mm).unwrap();
        };
        edit(a.path(), i, format!("Punkt {i} von A"));
        if i != j {
            edit(b.path(), j, format!("Punkt {j} von B"));
        }
        for home in [a.path(), b.path(), a.path(), b.path()] {
            sync_once(home, &client()).unwrap();
        }
        for (side, home) in [("A", a.path()), ("B", b.path())] {
            let got = notes(home);
            let joined = got.join(" | ");
            assert!(!joined.contains("[Konflikt"), "Seed {seed} {side}: Konflikt {joined}");
            assert!(got.contains(&format!("Punkt {i} von A")), "Seed {seed} {side}: Änderung von A fehlt: {joined}");
            if i != j {
                assert!(got.contains(&format!("Punkt {j} von B")), "Seed {seed} {side}: Änderung von B fehlt: {joined}");
            }
            assert_eq!(got.len(), len, "Seed {seed} {side}: Zeilenzahl {joined}");
        }
    }
}

// MARK: Fixture für die Browser-E2E

/// `cargo test --test agents_sync_dpapi_mbt -- --ignored --exact e2e_fixture_server --nocapture`: echter Server mit
/// Sync über den Relay im Speicher. Druckt eine JSON-Zeile (`ui`, `api`, `home`, `cliDir`) und läuft bis stdin zu ist.
#[test]
#[ignore = "nur für tests/ui_agents_sync_e2e.mjs"]
fn e2e_fixture_server() {
    let f = start();
    let exe = std::env::current_exe().unwrap();
    println!(
        "{}",
        json!({"ui": format!("http://{}/session/{}/", f.addr, f.session), "api": format!("http://{}", f.addr),
            "home": f.home.display().to_string(), "cliDir": tell_core::cli::cli_bin_dir(&exe).display().to_string()})
    );
    std::io::stdout().flush().unwrap();
    let _ = std::io::stdin().read_to_end(&mut Vec::new());
    fixture_end::clean_up_test(f._dir, "e2e_fixture_server");
}

/// Das Fixture-Ende darf den Prozess nur ersetzen, wenn darin sicher kein anderer Test läuft
#[test]
fn fixture_end_replaces_only_a_lone_fixture_process() {
    let alone = |line: &str| fixture_end::runs_alone(line.split_whitespace().map(str::to_owned), "fx");
    assert!(alone("--ignored --exact fx --nocapture") && alone("--quiet --ignored fx --exact --nocapture"));
    for line in ["", "--ignored", "--include-ignored", "fx", "--ignored fx", "--exact fx other", "--exact --test-threads 1", "--ignored --exact --skip fx"] {
        assert!(!alone(line), "{line:?}");
    }
}
