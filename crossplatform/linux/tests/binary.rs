//! Die fertige Binärdatei `tell`: `tell ui` mit echtem Server, echtem Dienst und einem `xdg-open`, das nur mitschreibt, sowie
//! `tell mcp` über stdio. Kein Fenster, kein Browser.
//!
//! Agent-Routen als Modell (Zufallsläufe). Invarianten für `/v1` und `/mcp`:
//!   A1  Ohne gültiges Token immer 401, auch bei gesetzter Sperre.
//!   A2  Gesperrt oder Freigabedatei kaputt: immer 503, jede Route, jede Methode, und nichts vom Inhalt.
//!   A3  Sonst antworten sie wieder, sofort nach dem Entsperren.
//!   A4  Das Fenster (Sitzungs-Token) bleibt in jedem Zustand bedienbar.

mod support;

use serde_json::{json, Value};
use std::{
    fs,
    io::{BufRead, BufReader, Read, Write},
    net::TcpListener,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
};
use support::{eventually, http, recordings, Reply, Rng, Service, World};

const TELL: &str = env!("CARGO_BIN_EXE_tell");

struct Sandbox {
    tmp: tempfile::TempDir,
}

impl Sandbox {
    /// Eigener Benutzerordner und ein PATH nur mit den Attrappen aus `tools`
    fn new(tools: &[(&str, &str)]) -> Self {
        let tmp = tempfile::tempdir().unwrap();
        for dir in ["home", "tell", "run", "bin"] {
            fs::create_dir(tmp.path().join(dir)).unwrap();
        }
        fs::create_dir_all(recordings(&tmp.path().join("tell"))).unwrap();
        for (name, script) in tools {
            let path = tmp.path().join("bin").join(name);
            fs::write(&path, format!("#!/bin/sh\n{script}\n")).unwrap();
            fs::set_permissions(&path, fs::Permissions::from_mode(0o755)).unwrap();
        }
        Self { tmp }
    }
    fn path(&self, name: &str) -> PathBuf {
        self.tmp.path().join(name)
    }
    fn home(&self) -> PathBuf {
        self.path("tell")
    }
    fn tell(&self, args: &[&str]) -> Command {
        let mut c = Command::new(TELL);
        c.args(args)
            .env_clear()
            .env("HOME", self.path("home"))
            .env("TELL_HOME", self.home())
            .env("XDG_RUNTIME_DIR", self.path("run"))
            .env("WAYLAND_DISPLAY", "wayland-test")
            .env("OUT", self.path("out"))
            .env("PATH", self.path("bin"))
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        c
    }
    fn ui(&self, args: &[&str]) -> Ui {
        let mut all = vec!["ui", "--json"];
        all.extend(args);
        let mut child = self.tell(&all).spawn().unwrap();
        // Ein JSON-Objekt über mehrere Zeilen, danach läuft der Server weiter
        let mut out = BufReader::new(child.stdout.take().unwrap());
        let (mut text, mut info) = (String::new(), None);
        while info.is_none() && out.read_line(&mut text).unwrap() > 0 {
            info = serde_json::from_str::<Value>(&text).ok();
        }
        Ui { child, info: info.unwrap_or_else(|| panic!("keine Antwort: {text}")) }
    }
}

struct Ui {
    child: Child,
    info: Value,
}

impl Ui {
    fn port(&self) -> u16 {
        self.info["port"].as_u64().unwrap() as u16
    }
    fn token(&self) -> &str {
        self.info["token"].as_str().unwrap()
    }
    /// Anfrage des Fensters
    fn window(&self, method: &str, path: &str, body: Value) -> Reply {
        http(self.port(), method, path, &[("X-Tell-Token", self.token())], &body)
    }
    fn agent(&self, token: &str, method: &str, path: &str, body: &Value) -> Reply {
        http(self.port(), method, path, &[("Authorization", &format!("Bearer {token}"))], body)
    }
    fn end(mut self, signal: &str) -> Option<i32> {
        assert!(Command::new("kill").args([signal, &self.child.id().to_string()]).status().unwrap().success());
        self.child.wait().unwrap().code()
    }
}

impl Drop for Ui {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

/// Steht `needle` in den Argumenten irgendeines Prozesses auf diesem Rechner?
fn in_any_cmdline(needle: &str) -> bool {
    let me = std::process::id().to_string();
    fs::read_dir("/proc").unwrap().flatten().filter(|e| e.file_name().to_string_lossy() != me).any(|e| {
        fs::read(e.path().join("cmdline")).is_ok_and(|b| String::from_utf8_lossy(&b).contains(needle))
    })
}

#[test]
fn the_browser_starter_never_sees_the_session_token_and_its_link_works_once() {
    // Bleibt laufen wie ein echter Browser-Starter, damit `/proc/<pid>/cmdline` lesbar ist
    let b = Sandbox::new(&[("xdg-open", r#"printf '%s\n' "$@" > "$OUT.tmp"; /bin/mv "$OUT.tmp" "$OUT"; /bin/sleep 20 & echo $! > "$OUT.pid"; wait"#)]);
    let ui = b.ui(&["--port", "0"]);
    assert_eq!(ui.info["opened"], true);
    let token = ui.token().to_string();
    assert_eq!(ui.info["url"], format!("http://127.0.0.1:{}/session/{token}/", ui.port()));
    eventually("xdg-open gestartet", || b.path("out").exists());
    let argv = fs::read_to_string(b.path("out")).unwrap();
    let link = argv.trim_end().to_string();
    assert!(in_any_cmdline(&link), "die Prüfung sieht den laufenden Starter");
    assert!(!argv.contains(&token) && !argv.contains("/session/"), "Token in den Argumenten: {argv}");
    assert!(!in_any_cmdline(&token), "Token in /proc/*/cmdline");
    assert!(!fs::read_dir(b.path("run")).unwrap().flatten().any(|e| e.path().is_file()), "keine Datei mit Token bleibt liegen");

    let path = link.strip_prefix(&format!("http://127.0.0.1:{}", ui.port())).unwrap();
    // Falscher Code verbraucht den richtigen nicht
    assert_eq!(http(ui.port(), "GET", "/open/0000", &[], &Value::Null).code, 401);
    let first = http(ui.port(), "GET", path, &[], &Value::Null);
    assert_eq!((first.code, first.header("location")), (303, Some(format!("/session/{token}/").as_str())));
    assert_eq!((first.header("cache-control"), first.header("referrer-policy")), (Some("no-store"), Some("no-referrer")));
    let second = http(ui.port(), "GET", path, &[], &Value::Null);
    assert_eq!((second.code, second.head.contains(&token), second.body.contains(&token)), (401, false, false));
    let page = http(ui.port(), "GET", &format!("/session/{token}/"), &[], &Value::Null);
    assert!(page.code == 200 && page.body.contains("<html"));
    if let Ok(pid) = fs::read_to_string(b.path("out.pid")) {
        let _ = Command::new("kill").arg(pid.trim()).status();
    }
}

#[test]
fn without_xdg_open_the_address_is_printed_and_no_open_asks_nobody() {
    let b = Sandbox::new(&[]);
    assert_eq!(b.ui(&["--port", "0"]).info["opened"], false);
    let b = Sandbox::new(&[("xdg-open", r#"echo "$@" > "$OUT""#)]);
    let ui = b.ui(&["--port", "0", "--no-open"]);
    assert_eq!(ui.info["opened"], false);
    assert_eq!(ui.window("GET", "/api/status", Value::Null).code, 200);
    assert!(!b.path("out").exists());
}

#[test]
fn api_requires_exact_session_token() {
    let b = Sandbox::new(&[]);
    let ui = b.ui(&["--port", "0", "--no-open"]);
    let status = |headers: &[(&str, &str)]| http(ui.port(), "GET", "/api/status", headers, &Value::Null).code;
    assert_eq!(status(&[]), 401);
    for index in [0, 32, 63] {
        let mut bad = ui.token().to_string();
        bad.replace_range(index..=index, "x");
        assert_eq!(status(&[("X-Tell-Token", &bad)]), 401);
    }
    assert_eq!(status(&[("X-Tell-Token", ui.token())]), 200);
    assert_eq!(status(&[("X-Tell-Token", ui.token()), ("Origin", "https://evil.example")]), 403);
    assert_eq!(http(ui.port(), "GET", "/", &[], &Value::Null).code, 401, "die Seite gibt es nur unter der Sitzungsadresse");
}

#[test]
fn ports_are_exact_or_fall_back_and_the_port_file_ends_with_the_server() {
    let b = Sandbox::new(&[]);
    let file = b.home().join(tell_core::cli::API_PORT_FILE);
    let taken = TcpListener::bind(("127.0.0.1", 0)).unwrap();
    let port = taken.local_addr().unwrap().port().to_string();
    let out = b.tell(&["ui", "--json", "--no-open", "--port", &port]).output().unwrap();
    let v: Value = serde_json::from_slice(&out.stdout).unwrap();
    assert_eq!((out.status.code(), &v["error"]["code"]), (Some(1), &json!("ui_bind")), "genau dieser Port oder keiner");
    assert!(!file.exists());

    // Ohne Angabe: der feste Agent-Port, beim zweiten Mal (oder wenn er sonst belegt ist) ein freier
    let (one, two) = (b.ui(&["--no-open"]), b.ui(&["--no-open"]));
    assert_ne!(one.port(), two.port());
    assert_ne!(two.port(), tell_core::cli::API_PORT);
    assert_eq!(tell_core::cli::read_api_port(&b.home()), Some(two.port()));
    let api: Value = serde_json::from_slice(&b.tell(&["api", "--json"]).output().unwrap().stdout).unwrap();
    assert_eq!(api["port"], two.port());
    // Die erste räumt die Datei der zweiten nicht weg
    assert_eq!(one.end("-INT"), Some(0));
    assert!(file.exists());
    assert_eq!(two.end("-TERM"), Some(0));
    assert!(!file.exists(), "niemand hört mehr zu");
}

#[test]
fn copying_goes_through_the_session_tool_and_reports_its_failure() {
    let b = Sandbox::new(&[("wl-copy", r#"[ -e "$OUT.fail" ] && { /bin/cat >/dev/null; echo kaputt >&2; exit 1; }; /bin/cat > "$OUT"; echo "$#" > "$OUT.args""#)]);
    fs::write(recordings(&b.home()).join("rec-1.txt"), "Grüße „aus“ Köln").unwrap();
    let ui = b.ui(&["--port", "0", "--no-open"]);
    assert_eq!(ui.window("POST", "/api/history/rec-1/copy", Value::Null).code, 200);
    assert_eq!(fs::read_to_string(b.path("out")).unwrap(), "Grüße „aus“ Köln");
    assert_eq!(fs::read_to_string(b.path("out.args")).unwrap().trim(), "0", "der Text steht nie in den Argumenten");
    fs::write(b.path("out.fail"), "").unwrap();
    let failed = ui.window("POST", "/api/history/rec-1/copy", Value::Null);
    assert!(failed.code == 503 && failed.body.contains("kaputt"), "{} {}", failed.code, failed.body);
}

#[test]
fn a_dictation_that_did_not_arrive_is_offered_and_inserted_through_the_window() {
    let b = Sandbox::new(&[]);
    let world = World::default();
    let service = Service::start(&b.home(), &b.path("run/tell/tell.sock"), world.clone());
    let ui = b.ui(&["--port", "0", "--no-open"]);
    assert_eq!(ui.window("GET", "/api/status", Value::Null).json()["engineReady"], true);
    world.paste.store(support::PASTE_REFUSED, std::sync::atomic::Ordering::SeqCst);
    assert_eq!(service.dictate("Nicht verloren")["ok"], false);
    let history = ui.window("GET", "/api/history", Value::Null).json();
    assert_eq!((&history["rescue"]["text"], &history["items"][0]["text"]), (&json!("Nicht verloren"), &json!("Nicht verloren")));
    let id = history["rescue"]["cardId"].clone();
    let failed = ui.window("POST", "/api/history/last/insert", json!({"id": id}));
    assert_eq!((failed.code, &failed.json()["rescue"]["cardId"]), (409, &id), "die Antwort nennt die aktuelle Karte");
    let stale_copy = ui.window("POST", "/api/rescue/copy", json!({"id": "veraltete-karte"}));
    assert_eq!((stale_copy.code, &stale_copy.json()["rescue"]["cardId"]), (409, &id), "auch copy 409 liefert die aktuelle Karte");
    world.paste.store(support::PASTE_OK, std::sync::atomic::Ordering::SeqCst);
    assert_eq!(ui.window("POST", "/api/history/last/insert", Value::Null).json()["inserted"], "rescue");
    assert_eq!(*world.pasted.lock().unwrap(), ["Nicht verloren"]);
    assert_eq!(ui.window("GET", "/api/rescue", Value::Null).json()["rescue"], Value::Null);
    service.stop();
    assert_eq!(ui.window("POST", "/api/history/last/insert", Value::Null).code, 503);
}

// MARK: Agent-Routen

const SECRET: &str = "GEHEIMES-DIKTAT";

/// Alles, was ein Agent aufrufen kann, auch Unbekanntes und falsche Methoden
fn agent_calls() -> Vec<(&'static str, &'static str, Value)> {
    let rpc = |method: &str, params: Value| json!({"jsonrpc": "2.0", "id": 7, "method": method, "params": params});
    let call = |name: &str| rpc("tools/call", json!({"name": name, "arguments": {}}));
    let mut all: Vec<(&str, &str, Value)> = ["/v1/health", "/v1/dictations", "/v1/dictations?limit=5", "/v1/vocabulary", "/v1/snippets", "/v1/clips", "/v1/meetings", "/v1/meetings/x", "/v1/gibtsnicht", "/v1/", "/v1", "/v1?x=1"]
        .into_iter()
        .map(|p| ("GET", p, Value::Null))
        .collect();
    all.extend([
        ("POST", "/v1/meetings/x/markers", json!({"label": "x"})),
        ("DELETE", "/v1/vocabulary", Value::Null),
        ("POST", "/mcp", rpc("initialize", json!({"protocolVersion": "2025-06-18"}))),
        ("POST", "/mcp", rpc("ping", json!({}))),
        ("POST", "/mcp", rpc("tools/list", json!({}))),
        ("POST", "/mcp", rpc("resources/list", json!({}))),
        ("POST", "/mcp", rpc("resources/read", json!({"uri": "tell://meetings"}))),
        ("POST", "/mcp", call("tell_list_dictations")),
        ("POST", "/mcp", call("tell_list_glossary")),
        ("POST", "/mcp", json!({"jsonrpc": "2.0", "method": "notifications/initialized"})),
        ("GET", "/mcp", Value::Null),
        ("DELETE", "/mcp?x=1", Value::Null),
    ]);
    all
}

#[test]
fn mbt_a_locked_tell_answers_every_agent_route_with_503_and_no_content() {
    let b = Sandbox::new(&[]);
    fs::write(recordings(&b.home()).join("rec-1.txt"), SECRET).unwrap();
    let ui = b.ui(&["--port", "0", "--no-open"]);
    ui.window("POST", "/api/glossary", json!({"term": SECRET}));
    ui.window("POST", "/api/mcp/access", json!({"dictationsShared": true}));
    let scopes: Vec<Value> = ui.window("GET", "/api/agents", Value::Null).json()["scopes"].as_array().unwrap().iter().map(|s| s["id"].clone()).collect();
    let issue = || {
        let v = ui.window("POST", "/api/agents/tokens", json!({"name": "Test", "scopes": scopes})).json();
        (v["token"].as_str().unwrap().to_string(), v["entry"]["id"].as_str().unwrap().to_string())
    };
    let access = b.home().join("mcp-access.json");
    let good_access = fs::read(&access).unwrap();
    let calls = agent_calls();
    let mut rng = Rng::new(20261222);
    let (mut locked, mut broken, mut token, mut seen) = (false, false, issue(), [0usize; 3]);
    for step in 0..240 {
        match rng.below(8) {
            0 => {
                locked = !locked;
                assert_eq!(ui.window("POST", "/api/agents/lock", json!({"locked": locked})).code, 200, "A4");
            }
            1 => {
                broken = !broken;
                fs::write(&access, if broken { b"{kaputt".as_slice() } else { &good_access }).unwrap();
            }
            2 => {
                // Widerrufen, das alte Token gilt sofort nicht mehr
                assert_eq!(ui.window("DELETE", &format!("/api/agents/tokens/{}", token.1), Value::Null).code, 200, "A4");
                let old = std::mem::replace(&mut token, issue());
                assert_eq!(ui.agent(&old.0, "GET", "/v1/health", &Value::Null).code, 401, "A1");
            }
            _ => {}
        }
        let (method, path, body) = &calls[step % calls.len()];
        let at = format!("Schritt {step}: {method} {path} {body} gesperrt={locked} kaputt={broken}");
        let anonymous = http(ui.port(), method, path, &[], body);
        assert!(anonymous.code == 401 && !anonymous.body.contains(SECRET), "A1: {at}: {}", anonymous.code);
        assert_eq!(ui.agent("tell_falsch", method, path, body).code, 401, "A1: {at}");
        seen[0] += 1;
        let reply = ui.agent(&token.0, method, path, body);
        if locked || broken {
            assert_eq!(reply.code, 503, "A2: {at}: {}", reply.body);
            assert!(!reply.body.contains(SECRET) && !reply.body.contains("tell_list"), "A2: {at}: {}", reply.body);
            seen[1] += 1;
        } else {
            assert_ne!(reply.code, 503, "A3: {at}: {}", reply.body);
            seen[2] += 1;
        }
        assert_eq!(ui.window("GET", "/api/agents", Value::Null).json()["locked"], locked || broken, "A4: {at}");
    }
    assert!(seen.iter().all(|n| *n > 40), "alle Zustände kamen vor: {seen:?}");
    // Gegenprobe: offen liefern dieselben Routen den Inhalt wirklich
    fs::write(&access, &good_access).unwrap();
    ui.window("POST", "/api/agents/lock", json!({"locked": false}));
    let dictations = ui.agent(&token.0, "GET", "/v1/dictations", &Value::Null);
    assert!(dictations.code == 200 && dictations.body.contains(SECRET), "{}", dictations.body);
    assert_eq!(ui.agent(&token.0, "GET", "/v1/health", &Value::Null).json()["version"], tell_core::cli::VERSION);
}

fn stdio(b: &Sandbox, requests: &[Value]) -> Vec<Value> {
    let mut child = b.tell(&["mcp"]).stdin(Stdio::piped()).spawn().unwrap();
    let mut stdin = child.stdin.take().unwrap();
    for r in requests {
        writeln!(stdin, "{r}").unwrap();
    }
    drop(stdin);
    let mut out = String::new();
    child.stdout.take().unwrap().read_to_string(&mut out).unwrap();
    assert!(child.wait().unwrap().success());
    out.lines().map(|l| serde_json::from_str(l).unwrap()).collect()
}

#[test]
fn stdio_mcp_offers_the_core_and_the_desktop_tools_behind_the_same_lock_and_releases() {
    let b = Sandbox::new(&[]);
    fs::write(recordings(&b.home()).join("rec-1.txt"), SECRET).unwrap();
    let rpc = |id: i64, method: &str, params: Value| json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params});
    let requests = [
        rpc(1, "tools/list", json!({})),
        rpc(2, "tools/call", json!({"name": "status"})),
        rpc(3, "tools/call", json!({"name": "tell_list_dictations", "arguments": {}})),
        rpc(4, "tools/call", json!({"name": "gibtsnicht"})),
        rpc(5, "resources/list", json!({})),
        rpc(6, "ping", json!({})),
    ];
    let open = stdio(&b, &requests);
    let names: Vec<&str> = open[0]["result"]["tools"].as_array().unwrap().iter().map(|t| t["name"].as_str().unwrap()).collect();
    for name in ["status", "doctor", "dictionary_add", "list_meetings", "tell_list_dictations", "tell_list_snippets"] {
        assert_eq!(names.iter().filter(|n| **n == name).count(), 1, "{name} genau einmal: {names:?}");
    }
    assert_eq!(open[1]["result"]["isError"], false);
    assert_eq!(open[2]["result"]["structuredContent"]["enabled"], false, "Diktate nur mit Freigabe");
    assert_eq!(open[3]["error"]["code"], -32602);
    assert!(!json!(open).to_string().contains(SECRET));

    fs::write(b.home().join("mcp-access.json"), r#"{"dictations": true}"#).unwrap();
    assert!(stdio(&b, &requests)[2].to_string().contains(SECRET), "freigegeben: lesbar");

    tell_core::connections::set_privacy_lock(&b.home(), true).unwrap();
    let locked = stdio(&b, &requests);
    for reply in &locked[..5] {
        assert_eq!(reply["error"]["code"], -32004, "{reply}");
    }
    assert_eq!(locked[5]["result"], json!({}));
    assert!(!json!(locked).to_string().contains(SECRET));
}

/// `tell setup` nennt Funktionen und die Zahl der MCP-Werkzeuge: beides muss zur ausgelieferten Binärdatei passen
#[test]
fn setup_describes_what_this_binary_really_offers() {
    let b = Sandbox::new(&[]);
    let out = b.tell(&["setup", "--json"]).output().unwrap();
    assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
    let v: Value = serde_json::from_slice(&out.stdout).unwrap();
    let feature = |name: &str| v["features"].as_array().unwrap().iter().map(|f| f.as_str().unwrap()).find(|f| f.starts_with(name)).unwrap();

    let listed = stdio(&b, &[json!({"jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": {}})]);
    let count = listed[0]["result"]["tools"].as_array().unwrap().len();
    assert_eq!(count, 18);
    assert!(feature("Agent-Verbindung").contains(&format!("{count} Werkzeuge")));
    assert!(feature("Meetings").contains("tell ui") && feature("Meetings").contains("Clips gibt es dort noch nicht"));
    assert!(feature("Geräte-Sync").contains("tell ui") && !feature("Geräte-Sync").contains("noch nicht"));
}

#[test]
fn version_and_core_commands_are_those_of_the_core() {
    let b = Sandbox::new(&[]);
    let out = b.tell(&["--version"]).output().unwrap();
    assert_eq!(String::from_utf8(out.stdout).unwrap(), format!("tell {}\n", tell_core::cli::VERSION));
    let v: Value = serde_json::from_slice(&b.tell(&["config", "list", "--json"]).output().unwrap().stdout).unwrap();
    assert_eq!(v["ok"], true);
    assert_eq!(Path::new(v["path"].as_str().unwrap()), b.home().join("config.json"));
}

/// `release.sh` baut aus einer Liste von Ordnern. Bettet eine der Crates eine Datei von außerhalb ein, muss sie darin stehen,
/// sonst fällt es erst beim Release auf.
#[test]
fn release_archive_holds_every_file_the_crates_embed() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..").canonicalize().unwrap();
    let script = std::fs::read_to_string(root.join("crossplatform/linux/release.sh")).unwrap();
    let list = script.split_once("archive \"$commit\"").unwrap().1.split_once('|').unwrap().0;
    let listed: Vec<PathBuf> = list.split_whitespace().filter(|w| *w != "\\").map(|w| root.join(w)).collect();
    let mut open: Vec<PathBuf> = ["tell-core-rs", "tell-desktop", "linux"].iter().map(|c| root.join("crossplatform").join(c)).collect();
    let mut embedded = 0;
    while let Some(path) = open.pop() {
        if path.is_dir() {
            if !path.ends_with("target") {
                open.extend(std::fs::read_dir(&path).unwrap().flatten().map(|e| e.path()));
            }
            continue;
        }
        if path.extension().is_none_or(|e| e != "rs") {
            continue;
        }
        let source = std::fs::read_to_string(&path).unwrap();
        for file in source.split("include").skip(1).filter_map(|s| s.split_once("!(\"")).filter(|(kind, _)| matches!(*kind, "" | "_str" | "_bytes")) {
            let file = file.1.split('"').next().unwrap();
            let Ok(file) = path.parent().unwrap().join(file).canonicalize() else { continue };
            embedded += 1;
            assert!(listed.iter().any(|l| file.starts_with(l)), "{} fehlt im Archiv von release.sh (gebraucht von {})", file.display(), path.display());
        }
    }
    assert!(embedded >= 4, "nur {embedded} eingebettete Dateien gefunden");
}
