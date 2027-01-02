//! Agent-CLI-Vertrag (D-014): Parsing, JSON-Schlüssel, Fehlerpfade, Roundtrips. Läuft ohne System: Umgebung, Befehle
//! (`pactl`, `hyprctl` …) und Dateiprüfungen sind gefälscht, alle Daten liegen in einem temporären `TELL_HOME`.

use serde_json::{json as j, Value};
use std::io::{self, BufRead, Cursor, Write};
use std::collections::HashMap;
use std::path::Path;
use std::sync::{Arc, Mutex};
use tell_core::cli::{run, Ctx, Outcome, Probe};
use tell_core::platform::runner::{CmdOutput, ScriptedRunner};
use tell_core::platform::{Chord, TriggerId};

struct FakeProbe {
    uinput: bool,
    /// Ergebnis eines X11-Probegriffs
    x11: Result<(), String>,
    /// Was der laufende Dienst über seine Diktat-Taste meldet
    daemon: Option<(bool, String)>,
    terminal: bool,
    input: Option<String>,
    output: Arc<Mutex<Vec<u8>>>,
}
impl Default for FakeProbe {
    fn default() -> Self {
        Self { uinput: true, x11: Ok(()), daemon: None, terminal: false, input: None, output: Arc::new(Mutex::new(vec![])) }
    }
}
struct TestWriter(Arc<Mutex<Vec<u8>>>);
impl Write for TestWriter {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        self.0.lock().unwrap().write(bytes)
    }
    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}
impl Probe for FakeProbe {
    fn is_terminal(&self) -> bool {
        self.terminal
    }
    fn stdio(&self) -> Option<(Box<dyn BufRead>, Box<dyn Write>)> {
        Some((Box::new(Cursor::new(self.input.clone()?.into_bytes())), Box::new(TestWriter(self.output.clone()))))
    }
    fn daemon_hotkey(&self, _socket: &Path) -> Option<(bool, String)> {
        self.daemon.clone()
    }
    fn x11_grab(&self, chords: &[(TriggerId, Chord)]) -> Result<(), String> {
        assert!(!chords.is_empty(), "geprüft werden die eingestellten Tasten");
        self.x11.clone()
    }
    fn exists(&self, p: &str) -> bool {
        p == "/dev/uinput" && self.uinput
    }
    fn writable(&self, p: &str) -> bool {
        p == "/dev/uinput" && self.uinput
    }
    fn socket_alive(&self, _p: &Path) -> bool {
        false
    }
}

const PACTL: &str = "Source #51\n\tName: alsa_input.pci-0000_00_1f.3.analog-stereo\n\tDescription: Built-in Audio Analog Stereo\n\tMonitor of Sink: n/a\n\nSource #77\n\tName: bluez_input.AA_BB.0\n\tDescription: WH-1000XM5\n\tMonitor of Sink: n/a\n\tProperties:\n\t\tdevice.bus = \"bluetooth\"\n";

/// Mit `pw-record` als Aufnahmeprogramm, wie auf jedem PipeWire-System
fn pactl_runner(installed: &[&str]) -> Arc<ScriptedRunner> {
    let mut installed = installed.to_vec();
    installed.push("pw-record");
    tools_runner(&installed)
}

fn tools_runner(installed: &[&str]) -> Arc<ScriptedRunner> {
    Arc::new(ScriptedRunner::new(installed, |c| {
        Ok(match (c.program.as_str(), c.args.first().map(String::as_str)) {
            ("pactl", Some("list")) => CmdOutput::ok(PACTL),
            ("pactl", Some("get-default-source")) => CmdOutput::ok("bluez_input.AA_BB.0\n"),
            ("pw-record", Some("--help")) => CmdOutput::ok("  --raw  rohe Samples\n"),
            _ => CmdOutput::default(),
        })
    }))
}

fn ctx_with(home: &Path, os: &str, env: &[(&str, &str)], runner: Arc<ScriptedRunner>) -> Ctx {
    let mut m: HashMap<String, String> = env.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect();
    m.insert("TELL_HOME".into(), home.display().to_string());
    Ctx {
        env: Box::new(move |k| m.get(k).cloned()),
        os: os.into(),
        arch: "x86_64".into(),
        runner,
        probe: Box::new(FakeProbe::default()),
        tell_exe: "/usr/bin/tell".into(),
        bundle_dir: None,
        #[cfg(unix)]
        desktop: None,
    }
}

fn linux_ctx(home: &Path) -> Ctx {
    ctx_with(home, "linux", &[("HYPRLAND_INSTANCE_SIGNATURE", "x"), ("WAYLAND_DISPLAY", "wayland-1")], pactl_runner(&["wtype", "wl-copy", "wl-paste", "hyprctl", "pactl"]))
}

fn tell(ctx: &Ctx, args: &[&str]) -> Outcome {
    let mut v = vec!["tell".to_string()];
    v.extend(args.iter().map(|s| s.to_string()));
    run(&v, ctx)
}

fn json(o: &Outcome) -> Value {
    serde_json::from_str(&o.stdout).unwrap_or_else(|e| panic!("kein JSON ({e}): {:?}\nstderr: {}", o.stdout, o.stderr))
}

fn ok_json(ctx: &Ctx, args: &[&str]) -> Value {
    let o = tell(ctx, args);
    assert_eq!(o.code, 0, "{args:?}: {} {}", o.stdout, o.stderr);
    let v = json(&o);
    assert_eq!(v["ok"], true, "{args:?}");
    v
}

fn err_json(ctx: &Ctx, args: &[&str], exit: i32, code: &str) -> Value {
    let o = tell(ctx, args);
    assert_eq!(o.code, exit, "{args:?}: {} {}", o.stdout, o.stderr);
    let v = json(&o);
    assert_eq!(v["ok"], false, "{args:?}");
    assert_eq!(v["error"]["code"], code, "{args:?}: {v}");
    assert!(v["error"]["message"].as_str().map(|m| !m.is_empty()).unwrap_or(false));
    v
}

fn keys(v: &Value) -> Vec<&str> {
    let mut k: Vec<&str> = v.as_object().expect("Objekt").keys().map(String::as_str).collect();
    k.sort();
    k
}

// MARK: Parsing und Hilfe

#[test]
fn every_subcommand_has_help_and_json() {
    let home = tempfile::tempdir().unwrap();
    let ctx = linux_ctx(home.path());
    let leaves: Vec<Vec<&str>> = vec![
        vec!["status"], vec!["doctor"], vec!["setup"], vec!["onboard"], vec!["mcp-config"], vec!["mcp"], vec!["config", "list"], vec!["config", "get"], vec!["config", "set"], vec!["trigger", "list"],
        vec!["trigger", "set"], vec!["mic", "list"], vec!["mic", "set"], vec!["dictionary", "list"], vec!["dictionary", "add"],
        vec!["dictionary", "remove"], vec!["snippet", "list"], vec!["snippet", "add"], vec!["snippet", "remove"], vec!["postprocess"],
        vec!["transcribe"], vec!["recover"], vec!["history"],
    ];
    for leaf in leaves {
        let mut args = leaf.clone();
        args.push("--help");
        let o = tell(&ctx, &args);
        assert_eq!(o.code, 0, "{leaf:?}: {}", o.stderr);
        assert!(o.stdout.contains("--json"), "{leaf:?} zeigt --json nicht:\n{}", o.stdout);
        assert!(o.stdout.contains("Usage:"), "{leaf:?}");
    }
    let o = tell(&ctx, &["--help"]);
    assert!(o.stdout.contains("Exit-Codes"));
    assert_eq!(tell(&ctx, &["--version"]).code, 0);
}

#[test]
fn usage_errors_exit_2_with_json_error_when_asked() {
    let home = tempfile::tempdir().unwrap();
    let ctx = linux_ctx(home.path());
    err_json(&ctx, &["bogus", "--json"], 2, "usage");
    err_json(&ctx, &["config", "set", "only-key", "--json"], 2, "usage");
    let o = tell(&ctx, &["postprocess"]);
    assert_eq!(o.code, 2);
    assert!(o.stdout.is_empty() && o.stderr.contains("--text"), "{}", o.stderr);
}

// MARK: Onboarding / MCP

#[test]
fn setup_learns_mauritz_and_persists_swift_compatible_glossary_and_config() {
    let home = tempfile::tempdir().unwrap();
    let ctx = linux_ctx(home.path());
    // Andere Einstellungen und bestehende Begriffe bleiben erhalten.
    ok_json(&ctx, &["config", "set", "num-threads", "4", "--json"]);
    ok_json(&ctx, &["dictionary", "add", "Supabase", "--json"]);
    let args = ["setup", "--word", "Mauritz", "--alias", "Moritz", "--hotkey", "f9", "--json"];
    let first = ok_json(&ctx, &args);
    assert_eq!(keys(&first), vec!["config", "doctor_ok", "features", "learned", "mcp_command", "ok"]);
    assert_eq!(first["learned"], j!({"term": "Mauritz", "aliases": ["moritz"]}));
    assert_eq!(first["config"], j!({"trigger.primary": "f9", "style": "auto", "avoid-bluetooth-mic": true}));
    assert_eq!(first["doctor_ok"], false, "Modell fehlt im Test");
    assert_eq!(first["features"].as_array().unwrap().len(), 5);
    assert_eq!(first["mcp_command"], "tell mcp-config --json");

    let path = home.path().join("data/glossary.json");
    let text = std::fs::read_to_string(&path).unwrap();
    assert_eq!(serde_json::from_str::<Value>(&text).unwrap(), j!({"terms": ["Supabase", "Mauritz"], "aliases": {"moritz": "Mauritz"}}));
    assert!(text.starts_with("{\n  \"aliases\" : {\n    \"moritz\" : \"Mauritz\"\n  }"));
    let config = std::fs::read_to_string(home.path().join("config.json")).unwrap();
    assert_eq!(serde_json::from_str::<Value>(&config).unwrap(), j!({"num-threads": 4, "trigger.primary": "f9"}));
    assert_eq!(ok_json(&ctx, &args), first);
    assert_eq!(std::fs::read_to_string(&path).unwrap(), text);
    assert_eq!(std::fs::read_to_string(home.path().join("config.json")).unwrap(), config);
    assert_eq!(ok_json(&ctx, &["postprocess", "--text", "ich heiße Moritz", "--json"])["text"], "ich heiße Mauritz");

    let second = ok_json(&ctx, &["onboard", "--name", "Luca", "--style", "raw", "--json"]);
    assert_eq!(second["config"]["style"], "raw");
    assert_eq!(ok_json(&ctx, &["config", "get", "style", "--json"])["value"], "raw");
    assert_eq!(second["learned"]["aliases"], j!([]));
}

#[test]
fn setup_summary_does_not_mutate_or_read_stdin_and_invalid_args_are_rejected() {
    let home = tempfile::tempdir().unwrap();
    let ctx = linux_ctx(home.path());
    let summary = tell(&ctx, &["setup"]);
    assert_eq!(summary.code, 0);
    assert!(summary.stdout.contains("Schritt 1"));
    assert!(summary.stdout.contains("Wie heißt du"));
    assert!(summary.stdout.contains("Schritt 3"));
    assert!(summary.stdout.contains("Bluetooth-Schutz"));
    assert!(summary.stdout.contains("Meetings & Clips"));
    for current in ["Unter Linux in tell ui über PipeWire", "Clips gibt es dort noch nicht", "Ende-zu-Ende verschlüsselt", "18 Werkzeuge", "gilt ab dem nächsten Diktat"] {
        assert!(summary.stdout.contains(current), "{current} fehlt: {}", summary.stdout);
    }
    for outdated in ["noch nicht im Linux/Rust-Kern", "ohne Laufzeitwirkung"] {
        assert!(!summary.stdout.contains(outdated), "veraltet: {outdated}");
    }
    let json_summary = ok_json(&ctx, &["setup", "--json"]);
    assert_eq!(json_summary["learned"], j!({"term": null, "aliases": []}));
    err_json(&ctx, &["setup", "--word", "Mauritz", "--alias", "", "--hotkey", "f9", "--json"], 2, "invalid_alias");
    err_json(&ctx, &["setup", "--word", "Mauritz", "--hotkey", "none", "--json"], 2, "invalid_value");
    err_json(&ctx, &["setup", "--word", "Mauritz", "--style", "falsch", "--json"], 2, "usage");
    err_json(&ctx, &["setup", "--alias", "Moritz", "--json"], 2, "usage");
    assert!(!home.path().join("config.json").exists());
    assert!(!home.path().join("data/glossary.json").exists());

    ok_json(&ctx, &["trigger", "set", "secondary", "f9", "--json"]);
    err_json(&ctx, &["setup", "--word", "Mauritz", "--hotkey", "f9", "--json"], 2, "chord_in_use");
    assert!(!home.path().join("data/glossary.json").exists());
}

#[test]
fn setup_interactive_wizard_and_json_bypass() {
    let home = tempfile::tempdir().unwrap();
    let mut ctx = linux_ctx(home.path());
    let output = Arc::new(Mutex::new(vec![]));
    ctx.probe = Box::new(FakeProbe {
        terminal: true, input: Some("f9\nlight\nMauritz\nMoritz\n".into()), output: output.clone(), ..Default::default()
    });
    let summary = ok_json(&ctx, &["setup", "--json"]);
    assert_eq!(summary["learned"]["term"], Value::Null);
    assert!(output.lock().unwrap().is_empty(), "JSON enthält keine Prompts");
    let wizard = tell(&ctx, &["onboard"]);
    assert_eq!(wizard.code, 0, "{}", wizard.stderr);
    let prompts = String::from_utf8(output.lock().unwrap().clone()).unwrap();
    assert!(prompts.contains("Schritt 1"));
    assert!(prompts.contains("Wie heißt du"));
    assert!(prompts.contains("Gehört als"));
    assert!(prompts.contains("gilt ab dem nächsten Diktat") && !prompts.contains("ohne Laufzeitwirkung"));
    assert!(wizard.stdout.contains("Gemerkt — weitere Wörter jederzeit"));
    assert!(wizard.stdout.contains("Schritt 3"));
    assert_eq!(ok_json(&ctx, &["config", "get", "style", "--json"])["value"], "light");
    assert_eq!(ok_json(&ctx, &["dictionary", "list", "--json"])["aliases"], j!([{"heard": "moritz", "fixed": "Mauritz"}]));

    let before = std::fs::read(home.path().join("config.json")).unwrap();
    ctx.probe = Box::new(FakeProbe { terminal: true, input: Some("f10\n".into()), ..Default::default() });
    let eof = tell(&ctx, &["setup"]);
    assert_eq!(eof.code, 1);
    assert_eq!(std::fs::read(home.path().join("config.json")).unwrap(), before);
}

#[test]
fn mcp_config_returns_launchable_stdio_config_and_cli_overview() {
    let home = tempfile::tempdir().unwrap();
    let ctx = linux_ctx(home.path());
    let v = ok_json(&ctx, &["mcp-config", "--json"]);
    assert_eq!(v["mcpServers"]["tell"]["command"], "/usr/bin/tell");
    assert_eq!(v["mcpServers"]["tell"]["args"], j!(["mcp"]));
    assert_eq!(v["mcpServers"]["tell"]["env"]["TELL_HOME"], home.path().display().to_string());
    assert_eq!(v["cli"].as_array().unwrap().len(), 8);
    assert!(v["cli"].as_array().unwrap().contains(&j!("tell setup --json")));
    let human = tell(&ctx, &["mcp-config"]);
    assert_eq!(human.code, 0);
    assert!(human.stdout.contains("[mcp_servers.tell]"));
    assert!(human.stdout.contains("Antigravity"));
    assert!(!home.path().join("config.json").exists());
    let metadata = ok_json(&ctx, &["mcp", "--json"]);
    assert_eq!(metadata["transport"], "stdio");
    assert_eq!(metadata["tools"].as_array().unwrap().len(), 11);
}

#[test]
fn mcp_stdio_handshake_calls_errors_and_privacy() {
    let home = tempfile::tempdir().unwrap();
    let mut ctx = linux_ctx(home.path());
    ok_json(&ctx, &["snippet", "add", "Signatur", "PRIVATE_SNIPPET_CONTENT", "--json"]);
    let messages = [
        j!({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-03-26"}}),
        j!({"jsonrpc": "2.0", "method": "notifications/initialized"}),
        j!({"jsonrpc": "2.0", "id": "list", "method": "tools/list"}),
        j!({"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "dictionary_add", "arguments": {"term": "Mauritz", "heard": "Moritz"}}}),
        j!({"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "dictionary_list"}}),
        j!({"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "snippets_list"}}),
        j!({"jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": {"name": "status"}}),
        j!({"jsonrpc": "2.0", "id": 6, "method": "tools/call", "params": {"name": "doctor"}}),
        j!({"jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": {"name": "dictionary_add", "arguments": {"term": ""}}}),
        j!({"jsonrpc": "2.0", "id": 8, "method": "tools/call", "params": {"name": "recover"}}),
        j!({"jsonrpc": "2.0", "id": 9, "method": "tools/call", "params": {"name": "dictionary_add", "arguments": {"term": 123}}}),
        j!({"jsonrpc": "2.0", "method": "tools/call", "params": {"name": "dictionary_add", "arguments": {"term": "Notification"}}}),
        j!({"jsonrpc": "2.0", "id": 10, "method": "ping"}),
    ];
    let input = messages.iter().map(Value::to_string).collect::<Vec<_>>().join("\n") + "\ninvalid json\n";
    let output = Arc::new(Mutex::new(vec![]));
    ctx.probe = Box::new(FakeProbe { input: Some(input), output: output.clone(), ..Default::default() });
    let result = tell(&ctx, &["mcp"]);
    assert_eq!(result.code, 0, "{}", result.stderr);
    assert!(result.stdout.is_empty() && result.stderr.is_empty());
    let text = String::from_utf8(output.lock().unwrap().clone()).unwrap();
    assert!(!text.contains("PRIVATE_SNIPPET_CONTENT"));
    let responses: Vec<Value> = text.lines().map(|line| serde_json::from_str(line).unwrap()).collect();
    assert_eq!(responses.len(), 12);
    let by_id = |id: Value| responses.iter().find(|r| r["id"] == id).unwrap_or_else(|| panic!("ID {id} fehlt"));
    let payload = |id: i32| -> Value {
        serde_json::from_str(by_id(j!(id))["result"]["content"][0]["text"].as_str().unwrap()).unwrap()
    };
    assert_eq!(by_id(j!(1))["result"]["protocolVersion"], "2025-03-26");
    assert_eq!(by_id(j!("list"))["result"]["tools"].as_array().unwrap().len(), 11);
    assert_eq!(payload(2)["ok"], true);
    assert_eq!(payload(3)["terms"], j!(["Mauritz"]));
    assert_eq!(payload(3)["aliases"], j!([{"heard": "moritz", "fixed": "Mauritz"}]));
    assert_eq!(payload(4)["count"], 1);
    assert!(payload(4)["triggers"].as_array().unwrap()[0].as_str().unwrap().eq_ignore_ascii_case("signatur"));
    assert_eq!(payload(5)["ok"], true);
    assert_eq!(payload(6)["ok"], false, "Modell fehlt");
    assert_eq!(by_id(j!(6))["result"]["isError"], true);
    assert_eq!(payload(7)["error"]["code"], "invalid_term");
    assert_eq!(by_id(j!(8))["error"]["code"], -32602);
    assert_eq!(by_id(j!(9))["error"]["code"], -32602);
    assert_eq!(by_id(j!(10))["result"], j!({}));
    assert_eq!(by_id(Value::Null)["error"]["code"], -32700);
    assert_eq!(ok_json(&ctx, &["dictionary", "list", "--json"])["terms"], j!(["Mauritz"]));
}

#[test]
fn mcp_stdio_answers_only_the_lock_while_privacy_is_locked() {
    let home = tempfile::tempdir().unwrap();
    let mut ctx = linux_ctx(home.path());
    ok_json(&ctx, &["snippet", "add", "Signatur", "PRIVATE_SNIPPET_CONTENT", "--json"]);
    tell_core::connections::set_privacy_lock(home.path(), true).unwrap();
    let input = ["snippets_list", "dictionary_list", "status"].iter().enumerate()
        .map(|(id, name)| j!({"jsonrpc": "2.0", "id": id, "method": "tools/call", "params": {"name": name}}).to_string() + "\n").collect::<String>()
        + &j!({"jsonrpc": "2.0", "id": 9, "method": "tools/call", "params": {"name": "dictionary_add", "arguments": {"term": "Gesperrt"}}}).to_string() + "\n";
    let output = Arc::new(Mutex::new(vec![]));
    ctx.probe = Box::new(FakeProbe { input: Some(input), output: output.clone(), ..Default::default() });
    assert_eq!(tell(&ctx, &["mcp"]).code, 0);
    let text = String::from_utf8(output.lock().unwrap().clone()).unwrap();
    let answers: Vec<Value> = text.lines().map(|l| serde_json::from_str(l).unwrap()).collect();
    assert_eq!(answers.len(), 4);
    assert!(answers.iter().all(|a| a["error"]["code"] == -32004 && a["result"].is_null()), "{text}");
    assert!(!text.to_lowercase().contains("signatur"), "{text}");
    assert_eq!(ok_json(&ctx, &["dictionary", "list", "--json"])["terms"], j!([]), "gesperrt heißt auch: nichts geschrieben");
}

#[test]
fn mcp_words_follow_their_area_but_the_terminal_stays_the_users_own() {
    let home = tempfile::tempdir().unwrap();
    let mut ctx = linux_ctx(home.path());
    ok_json(&ctx, &["dictionary", "add", "Mauritz", "--json"]);
    ok_json(&ctx, &["snippet", "add", "Signatur", "PRIVATE_SNIPPET_CONTENT", "--json"]);
    let mut ask = |access: &str| {
        std::fs::write(home.path().join("mcp-access.json"), access).unwrap();
        let call = |id: u32, name: &str, args: Value| j!({"jsonrpc": "2.0", "id": id, "method": "tools/call", "params": {"name": name, "arguments": args}}).to_string() + "\n";
        let input = call(1, "dictionary_list", j!({})) + &call(2, "snippets_list", j!({})) + &call(3, "dictionary_add", j!({"term": "Nachtrag"}));
        let output = Arc::new(Mutex::new(vec![]));
        ctx.probe = Box::new(FakeProbe { input: Some(input), output: output.clone(), ..Default::default() });
        assert_eq!(tell(&ctx, &["mcp"]).code, 0);
        let text = String::from_utf8(output.lock().unwrap().clone()).unwrap();
        let errors: Vec<bool> = text.lines().map(|l| serde_json::from_str::<Value>(l).unwrap()["result"]["isError"].as_bool().unwrap()).collect();
        (errors, text, ok_json(&ctx, &["dictionary", "list", "--json"])["terms"].clone())
    };
    for closed in [r#"{"areas":{"words":"off"}}"#, r#"{"areas":{"words":"selected"}}"#, "{kaputt"] {
        let (errors, text, terms) = ask(closed);
        assert_eq!(errors, [true; 3], "{closed}: {text}");
        assert!(!text.contains("Mauritz") && !text.contains("Signatur"), "{closed}: {text}");
        assert_eq!(terms, j!(["Mauritz"]), "{closed}: nichts geschrieben, im Terminal weiter lesbar");
    }
    let (errors, _, terms) = ask("{}");
    assert_eq!((errors, terms), (vec![false; 3], j!(["Mauritz", "Nachtrag"])), "ohne Bereichseintrag wie bisher");
}

#[cfg(unix)]
#[test]
fn core_alone_has_no_window_and_says_so() {
    let home = tempfile::tempdir().unwrap();
    err_json(&linux_ctx(home.path()), &["ui", "--json"], 1, "ui_unavailable");
}

// MARK: config

#[test]
fn config_defaults_and_set_get_roundtrip() {
    let home = tempfile::tempdir().unwrap();
    let ctx = linux_ctx(home.path());
    let list = ok_json(&ctx, &["config", "list", "--json"]);
    assert_eq!(keys(&list), vec!["entries", "ok", "path"]);
    let entries = list["entries"].as_array().unwrap();
    let get = |k: &str| entries.iter().find(|e| e["key"] == k).unwrap_or_else(|| panic!("{k} fehlt"));
    assert_eq!(get("avoid-bluetooth-mic")["value"], true);
    assert_eq!(get("avoid-bluetooth-mic")["type"], "bool");
    assert_eq!(get("num-threads")["value"], 0, "0 = automatisch");
    assert_eq!(get("paste-restore-delay")["value"], 650);
    assert_eq!(get("pre-roll")["type"], "int");
    assert_eq!(get("auto-learn")["value"], true);
    assert_eq!(get("hud-anchor")["type"], "enum");
    assert!(get("hud-anchor")["values"].as_array().unwrap().iter().any(|v| v == "bottomRight"));
    assert!(entries.iter().any(|e| e["key"] == "model"));
    for e in entries {
        assert_eq!(keys(e).iter().filter(|k| ["key", "value", "default", "type", "is_default", "description"].contains(k)).count(), 6, "{e}");
    }

    for (key, value, expected) in [
        ("num-threads", "4", serde_json::json!(4)),
        ("avoid-bluetooth-mic", "false", serde_json::json!(false)),
        ("pre-roll", "0", serde_json::json!(0)),
        ("auto-learn", "off", serde_json::json!(false)),
        ("hud-anchor", "bottom-left", serde_json::json!("bottomLeft")),
        ("model", "mein-modell", serde_json::json!("mein-modell")),
    ] {
        let set = ok_json(&ctx, &["config", "set", key, value, "--json"]);
        assert_eq!(set["value"], expected, "{key}");
        let got = ok_json(&ctx, &["config", "get", key, "--json"]);
        assert_eq!(got["value"], expected, "{key}");
        assert_eq!(got["is_default"], false);
    }
    // ohne --json: kurze menschliche Ausgabe
    let o = tell(&ctx, &["config", "get", "num-threads"]);
    assert_eq!((o.code, o.stdout.as_str()), (0, "4\n"));
    assert!(tell(&ctx, &["config", "list"]).stdout.contains("hud-anchor = bottomLeft"));
}

#[test]
fn config_error_paths() {
    let home = tempfile::tempdir().unwrap();
    let ctx = linux_ctx(home.path());
    err_json(&ctx, &["config", "get", "gibt-es-nicht", "--json"], 2, "unknown_key");
    err_json(&ctx, &["config", "set", "gibt-es-nicht", "1", "--json"], 2, "unknown_key");
    err_json(&ctx, &["config", "set", "num-threads", "65", "--json"], 2, "invalid_value");
    err_json(&ctx, &["config", "set", "num-threads", "abc", "--json"], 2, "invalid_value");
    err_json(&ctx, &["config", "set", "avoid-bluetooth-mic", "vielleicht", "--json"], 2, "invalid_value");
    err_json(&ctx, &["config", "set", "hud-anchor", "mitte", "--json"], 2, "invalid_value");
    let o = tell(&ctx, &["config", "set", "nope", "1"]);
    assert_eq!(o.code, 2);
    assert!(o.stdout.is_empty() && o.stderr.starts_with("Fehler:"), "{}", o.stderr);
    assert!(!home.path().join("config.json").exists(), "abgelehnte Werte schreiben nichts");
}

// MARK: trigger

#[test]
fn trigger_list_set_and_conflicts() {
    let home = tempfile::tempdir().unwrap();
    let ctx = linux_ctx(home.path());
    let l = ok_json(&ctx, &["trigger", "list", "--json"]);
    let t = l["triggers"].as_array().unwrap();
    assert_eq!(t.iter().map(|x| x["name"].as_str().unwrap()).collect::<Vec<_>>(), vec!["primary", "secondary", "appshot"]);
    assert_eq!(t[0]["chord"], "rightalt");
    assert_eq!(t[1]["chord"], Value::Null);
    let s = ok_json(&ctx, &["trigger", "set", "secondary", "Ctrl+Alt+Space", "--json"]);
    assert_eq!(s["chord"], "ctrl+alt+space");
    assert_eq!(ok_json(&ctx, &["config", "get", "trigger.secondary", "--json"])["value"], "ctrl+alt+space");
    err_json(&ctx, &["trigger", "set", "appshot", "ctrl+alt+space", "--json"], 2, "chord_in_use");
    err_json(&ctx, &["trigger", "set", "send", "f9", "--json"], 2, "unknown_trigger");
    err_json(&ctx, &["trigger", "set", "primary", "ctrl+blub", "--json"], 2, "invalid_value");
    err_json(&ctx, &["trigger", "set", "primary", "none", "--json"], 2, "invalid_value");
    assert_eq!(ok_json(&ctx, &["trigger", "set", "secondary", "none", "--json"])["chord"], Value::Null);
    // ohne laufenden Tell-Prozess: klarer Fehler statt Absturz
    err_json(&ctx, &["trigger", "fire", "primary", "press", "--json"], 1, "not_running");
}

// MARK: mic

#[test]
fn mic_list_set_and_bluetooth_rule() {
    let home = tempfile::tempdir().unwrap();
    let ctx = linux_ctx(home.path());
    let l = ok_json(&ctx, &["mic", "list", "--json"]);
    assert_eq!(keys(&l), vec!["auto_choice", "auto_error", "avoid_bluetooth", "devices", "ok", "selected"]);
    let d = l["devices"].as_array().unwrap();
    assert_eq!(d.len(), 2);
    assert_eq!(keys(&d[0]), vec!["auto_choice", "bluetooth", "default", "id", "name", "selected"]);
    let bt = d.iter().find(|x| x["bluetooth"] == true).unwrap();
    assert_eq!(bt["default"], true, "Standard ist das BT-Headset ...");
    assert_eq!(bt["auto_choice"], false, "... wird aber nicht automatisch gewählt");
    assert_eq!(l["auto_choice"], "alsa_input.pci-0000_00_1f.3.analog-stereo");

    // avoid-bluetooth-mic aus: das Standardgerät gilt
    ok_json(&ctx, &["config", "set", "avoid-bluetooth-mic", "false", "--json"]);
    assert_eq!(ok_json(&ctx, &["mic", "list", "--json"])["auto_choice"], "bluez_input.AA_BB.0");
    ok_json(&ctx, &["config", "set", "avoid-bluetooth-mic", "true", "--json"]);

    let s = ok_json(&ctx, &["mic", "set", "bluez_input.AA_BB.0", "--json"]);
    assert_eq!(s["bluetooth"], true);
    assert!(s["warning"].as_str().unwrap().contains("ausdrücklich"));
    assert_eq!(ok_json(&ctx, &["config", "get", "mic", "--json"])["value"], "bluez_input.AA_BB.0");
    assert_eq!(ok_json(&ctx, &["mic", "set", "auto", "--json"])["selected"], Value::Null);
    err_json(&ctx, &["mic", "set", "gibt-es-nicht", "--json"], 2, "unknown_mic");
}

#[test]
fn mic_windows_is_a_clear_stub() {
    let home = tempfile::tempdir().unwrap();
    let ctx = ctx_with(home.path(), "windows", &[], Arc::new(ScriptedRunner::ok(&[])));
    let v = err_json(&ctx, &["mic", "list", "--json"], 1, "unsupported_platform");
    assert!(v["error"]["message"].as_str().unwrap().contains("Windows"));
    err_json(&ctx, &["mic", "set", "x", "--json"], 1, "unsupported_platform");
}

#[test]
fn mic_without_pactl_names_the_missing_tool() {
    let home = tempfile::tempdir().unwrap();
    let ctx = ctx_with(home.path(), "linux", &[], Arc::new(ScriptedRunner::ok(&[])));
    let v = err_json(&ctx, &["mic", "list", "--json"], 1, "tool_missing");
    assert!(v["error"]["message"].as_str().unwrap().contains("pactl"));
}

// MARK: dictionary

#[test]
fn dictionary_add_list_remove_in_tell_macos_format() {
    let home = tempfile::tempdir().unwrap();
    let ctx = linux_ctx(home.path());
    assert_eq!(ok_json(&ctx, &["dictionary", "list", "--json"])["terms"], serde_json::json!([]));
    assert_eq!(ok_json(&ctx, &["dictionary", "add", "Supabase", "--json"])["added"], true);
    assert_eq!(ok_json(&ctx, &["dictionary", "add", "Supabase", "--json"])["added"], false, "doppelt ist kein Fehler");
    ok_json(&ctx, &["dictionary", "add", "Gemma 4", "--heard", "Gemma Vier", "--json"]);
    let l = ok_json(&ctx, &["dictionary", "list", "--json"]);
    assert_eq!(keys(&l), vec!["aliases", "ok", "path", "terms"]);
    assert_eq!(l["terms"], serde_json::json!(["Supabase", "Gemma 4"]));
    assert_eq!(l["aliases"], serde_json::json!([{"heard": "gemma vier", "fixed": "Gemma 4"}]));
    // die Datei hat exakt das Tell-macOS-Format (sortierte Schlüssel, `"key" : value`)
    let text = std::fs::read_to_string(home.path().join("data/glossary.json")).unwrap();
    assert!(text.contains("\"aliases\" : {\n    \"gemma vier\" : \"Gemma 4\"\n  }"), "{text}");
    assert!(text.starts_with("{\n  \"aliases\" : {"));
    // das Glossar wirkt im Nachbearbeiten
    assert_eq!(ok_json(&ctx, &["postprocess", "--text", "wir nutzen gemma vier lokal", "--json"])["text"], "wir nutzen Gemma 4 lokal");
    assert_eq!(ok_json(&ctx, &["dictionary", "remove", "--alias", "gemma vier", "--json"])["removed"], "gemma vier");
    assert_eq!(ok_json(&ctx, &["dictionary", "remove", "Supabase", "--json"])["removed"], "Supabase");
    err_json(&ctx, &["dictionary", "remove", "Supabase", "--json"], 1, "not_found");
    err_json(&ctx, &["dictionary", "add", "", "--json"], 2, "invalid_term");
    assert_eq!(ok_json(&ctx, &["dictionary", "list", "--json"])["terms"], serde_json::json!(["Gemma 4"]));
}

// MARK: snippet

#[test]
fn snippet_add_list_remove_and_expansion() {
    let home = tempfile::tempdir().unwrap();
    let ctx = linux_ctx(home.path());
    let added = ok_json(&ctx, &["snippet", "add", "Kalender-Link", "https://cal.example/luca", "--json"]);
    assert_eq!(added["result"], "added");
    assert_eq!(keys(&added["snippet"]), vec!["device", "id", "rev", "text", "trigger", "updated"]);
    let id = added["snippet"]["id"].as_str().unwrap().to_string();
    assert_eq!(ok_json(&ctx, &["snippet", "add", "kalender link", "https://neu.example", "--json"])["result"], "updated");
    let l = ok_json(&ctx, &["snippet", "list", "--json"]);
    assert_eq!((l["count"].as_i64(), l["snippets"][0]["rev"].as_i64()), (Some(1), Some(2)));
    assert_eq!(ok_json(&ctx, &["postprocess", "--text", "schick ihm meinen kalender link bitte", "--json"])["text"], "schick ihm meinen https://neu.example bitte");
    let alone = ok_json(&ctx, &["postprocess", "--text", "Kalender Link.", "--json"]);
    assert_eq!(alone["text"], "https://neu.example");
    assert_eq!(alone["snippets"][0]["alone"], true);
    assert_eq!(ok_json(&ctx, &["postprocess", "--text", "Kalender Link.", "--no-snippets", "--json"])["text"], "Kalender Link.");
    err_json(&ctx, &["snippet", "add", "heute", "x", "--json"], 2, "invalid_snippet");
    // Datei: 0600 und Löschmarker statt Löschen
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = std::fs::metadata(home.path().join("data/snippets.json")).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);
    }
    assert_eq!(ok_json(&ctx, &["snippet", "remove", &id, "--json"])["removed"], id);
    assert_eq!(ok_json(&ctx, &["snippet", "list", "--json"])["count"], 0);
    let file = std::fs::read_to_string(home.path().join("data/snippets.json")).unwrap();
    assert!(file.contains("\"deleted\" : true") && file.contains("\"rev\" : 3"), "{file}");
    err_json(&ctx, &["snippet", "remove", "Kalender-Link", "--json"], 1, "not_found");
}

// MARK: postprocess

#[test]
fn postprocess_contract() {
    let home = tempfile::tempdir().unwrap();
    let ctx = linux_ctx(home.path());
    let v = ok_json(&ctx, &["postprocess", "--text", "Ähm Cloud Code und Cloud Opus testen", "--json"]);
    assert_eq!(keys(&v), vec!["input", "loops", "ok", "snapped", "snippets", "text"]);
    assert_eq!(v["text"], "Claude Code und Claude Opus testen");
    assert_eq!(v["snapped"], serde_json::json!(["Claude"]));
    assert_eq!(v["loops"], 0);
    assert_eq!(ok_json(&ctx, &["postprocess", "--text", "Bitte. Bitte. Bitte. Bitte", "--json"])["loops"], 1);
    let o = tell(&ctx, &["postprocess", "--text", "Ähm hallo  Welt ."]);
    assert_eq!((o.code, o.stdout.as_str()), (0, "Hallo Welt.\n"));
}

// MARK: transcribe, recover

#[cfg(not(any(feature = "sherpa", feature = "cohere-onnx")))]
#[test]
fn transcribe_without_feature_is_a_clear_error() {
    let home = tempfile::tempdir().unwrap();
    let ctx = linux_ctx(home.path());
    let v = err_json(&ctx, &["transcribe", "x.wav", "--threads", "4", "--json"], 1, "feature_disabled");
    assert!(v["error"]["message"].as_str().unwrap().contains("sherpa"));
}

#[test]
fn recover_lists_rescued_sessions() {
    let home = tempfile::tempdir().unwrap();
    let ctx = linux_ctx(home.path());
    assert_eq!(ok_json(&ctx, &["recover", "--json"])["count"], 0);
    let store = tell_core::recorder::RecordingStore::new(home.path().join("data/recordings"));
    let mut rec = store.start(16_000).unwrap();
    rec.write_block(&vec![100i16; 16_000]).unwrap();
    assert_eq!(ok_json(&ctx, &["recover", "--json"])["count"], 0, "läuft noch");
    drop(rec); // ohne finish
    let v = ok_json(&ctx, &["recover", "--json"]);
    assert_eq!(v["count"], 1);
    assert_eq!(v["sessions"][0]["state"], "recorded");
    assert!((v["sessions"][0]["seconds"].as_f64().unwrap() - 1.0).abs() < 1e-6);
    assert_eq!(ok_json(&ctx, &["status", "--json"])["pending_sessions"], 1);
}

// MARK: status und doctor

#[test]
fn status_schema() {
    let home = tempfile::tempdir().unwrap();
    let ctx = linux_ctx(home.path());
    let v = ok_json(&ctx, &["status", "--json"]);
    assert_eq!(
        keys(&v),
        vec![
            "active_engine",
            "arch",
            "asr_engine",
            "backend",
            "cohere",
            "glossary",
            "home",
            "listener",
            "mic",
            "model",
            "ok",
            "os",
            "pending_sessions",
            "snippets",
            "triggers",
            "version",
        ]
    );
    assert_eq!(v["backend"]["kind"], "hyprland");
    assert_eq!(v["model"]["present"], false);
    assert_eq!(v["triggers"]["primary"], "rightalt");
    let human = tell(&ctx, &["status"]).stdout;
    assert!(human.contains("hyprland") && human.contains("Datenordner:") && !human.contains("Home:"), "{human}");
}

fn install_model(home: &Path) {
    let dir = home.join("models").join(tell_core::asr::PARAKEET_MODEL_NAME);
    std::fs::create_dir_all(&dir).unwrap();
    for f in tell_core::asr::PARAKEET_FILES {
        std::fs::write(dir.join(f), b"x").unwrap();
    }
}

#[test]
fn doctor_reports_environment_and_exit_code() {
    let home = tempfile::tempdir().unwrap();
    let ctx = linux_ctx(home.path());
    // Modell fehlt: nicht bereit, Exit 1, aber vollständiges JSON
    let o = tell(&ctx, &["doctor", "--json"]);
    assert_eq!(o.code, 1);
    let v = json(&o);
    assert_eq!(v["ok"], false);
    assert!(v["problems"].as_array().unwrap().iter().any(|p| p.as_str().unwrap().starts_with("model:")));
    for k in ["os", "arch", "backend", "model", "mic", "triggers", "tools", "uinput", "injector", "checks", "problems", "home"] {
        assert!(v.get(k).is_some(), "{k} fehlt: {v}");
    }
    assert_eq!(v["backend"]["kind"], "hyprland");
    assert_eq!(v["backend"]["compositor"], "hyprland");
    for t in ["wtype", "wl-copy", "wl-paste", "xdotool", "hyprctl", "pactl", "parec"] {
        assert!(v["tools"].get(t).is_some(), "Werkzeug {t}");
    }
    assert_eq!(v["tools"]["wtype"], true);
    assert_eq!(v["tools"]["xdotool"], false);
    assert_eq!(v["model"]["present"], false);
    assert_eq!(v["model"]["files"].as_array().unwrap().len(), 4);
    assert_eq!(v["uinput"], serde_json::json!({"present": true, "writable": true}));
    assert_eq!(v["mic"]["chosen"], "alsa_input.pci-0000_00_1f.3.analog-stereo", "BT-Standard wird übersprungen");

    install_model(home.path());
    let o = tell(&ctx, &["doctor", "--json"]);
    assert_eq!(o.code, 0, "{}", o.stdout);
    let v = json(&o);
    assert_eq!((v["ok"].clone(), v["model"]["present"].clone()), (Value::Bool(true), Value::Bool(true)));
    assert!(v["checks"].as_array().unwrap().iter().all(|c| ["id", "ok", "required", "detail"].iter().all(|k| c.get(k).is_some())));
    let human = tell(&ctx, &["doctor"]).stdout;
    assert!(human.contains("Alles bereit") && human.contains("[ok] Diktat-Taste: ") && human.contains("[ok] Aufnahme: "), "{human}");
    assert!(!human.contains('–') && !human.contains('—') && !human.contains("] hotkey"), "deutsche Namen, kein Gedankenstrich: {human}");
}

#[test]
fn doctor_requires_a_capture_program() {
    let home = tempfile::tempdir().unwrap();
    install_model(home.path());
    let env = [("HYPRLAND_INSTANCE_SIGNATURE", "x"), ("WAYLAND_DISPLAY", "wayland-1")];
    let ctx = ctx_with(home.path(), "linux", &env, tools_runner(&["wtype", "wl-copy", "wl-paste", "hyprctl", "pactl"]));
    let o = tell(&ctx, &["doctor", "--json"]);
    assert_eq!(o.code, 1, "{}", o.stdout);
    let v = json(&o);
    assert!(v["problems"].as_array().unwrap().iter().any(|p| p.as_str().unwrap().starts_with("capture:") && p.as_str().unwrap().contains("arecord")), "{v}");
    for tool in ["arecord", "pw-record"] {
        let ctx = ctx_with(home.path(), "linux", &env, tools_runner(&["wtype", "wl-copy", "wl-paste", "hyprctl", "pactl", tool]));
        assert_eq!(tell(&ctx, &["doctor", "--json"]).code, 0, "{tool} reicht");
    }
}

#[test]
fn doctor_names_ydotool_honestly_and_needs_a_writable_uinput_for_it() {
    let home = tempfile::tempdir().unwrap();
    install_model(home.path());
    let env = [("HYPRLAND_INSTANCE_SIGNATURE", "x"), ("WAYLAND_DISPLAY", "wayland-1")];
    let runner = || pactl_runner(&["ydotool", "wl-copy", "wl-paste", "hyprctl", "pactl"]);
    let v = json(&tell(&ctx_with(home.path(), "linux", &env, runner()), &["doctor", "--json"]));
    assert_eq!((v["ok"].clone(), v["injector"]["kind"].clone()), (Value::Bool(true), Value::from("wl-copy+ydotool")), "{v}");
    let mut ctx = ctx_with(home.path(), "linux", &env, runner());
    ctx.probe = Box::new(FakeProbe { uinput: false, ..Default::default() });
    let o = tell(&ctx, &["doctor", "--json"]);
    assert_eq!(o.code, 1);
    let v = json(&o);
    assert!(v["injector"]["missing"].as_array().unwrap().iter().any(|m| m.as_str().unwrap().contains("/dev/uinput")), "{v}");
    let uinput = v["checks"].as_array().unwrap().iter().find(|c| c["id"] == "uinput").unwrap().clone();
    assert_eq!((uinput["ok"].clone(), uinput["required"].clone()), (Value::Bool(false), Value::Bool(true)));
    // mit wtype bleibt uinput nur ein Hinweis
    let mut ctx = linux_ctx(home.path());
    ctx.probe = Box::new(FakeProbe { uinput: false, ..Default::default() });
    assert_eq!(tell(&ctx, &["doctor", "--json"]).code, 0);
}

#[test]
fn doctor_finds_the_model_shipped_next_to_the_binary() {
    let (home, bundle) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    install_model(bundle.path());
    let mut ctx = ctx_with(home.path(), "windows", &[], Arc::new(ScriptedRunner::ok(&[])));
    ctx.bundle_dir = Some(bundle.path().to_path_buf());
    let v = json(&tell(&ctx, &["doctor", "--json"]));
    assert_eq!(v["model"]["present"], true, "{v}");
    assert!(v["model"]["dir"].as_str().unwrap().starts_with(&bundle.path().display().to_string()));
    // ein Modell im Datenordner geht vor
    install_model(home.path());
    let v = json(&tell(&ctx, &["doctor", "--json"]));
    assert!(v["model"]["dir"].as_str().unwrap().starts_with(&home.path().display().to_string()), "{v}");
}

#[test]
fn selfcheck_reports_engine_and_recordings() {
    let home = tempfile::tempdir().unwrap();
    let v = ok_json(&linux_ctx(home.path()), &["selfcheck", "--json"]);
    assert_eq!(v["recordings_writable"], true);
    assert_eq!(v["engine_built"], cfg!(any(feature = "sherpa", feature = "cohere-onnx")));
    // Release-Bauten ohne Erkennung bestehen nicht; das prüft die Startprüfung der gebauten Binärdatei (Updater-Tests, e2e.sh)
}

#[test]
fn doctor_flags_missing_tools_per_backend() {
    let home = tempfile::tempdir().unwrap();
    install_model(home.path());
    // Wayland ohne wtype
    let runner = pactl_runner(&["wl-copy", "wl-paste", "pactl"]);
    let ctx = ctx_with(home.path(), "linux", &[("WAYLAND_DISPLAY", "wayland-0"), ("XDG_CURRENT_DESKTOP", "GNOME")], runner);
    let o = tell(&ctx, &["doctor", "--json"]);
    assert_eq!(o.code, 1);
    let v = json(&o);
    assert_eq!(v["backend"]["kind"], "wayland_portal");
    assert_eq!(v["injector"]["missing"], serde_json::json!(["wtype"]));
    // X11 mit xdotool
    let ctx = ctx_with(home.path(), "linux", &[("DISPLAY", ":0")], pactl_runner(&["xdotool", "pactl"]));
    let o = tell(&ctx, &["doctor", "--json"]);
    assert_eq!(o.code, 0, "{}", o.stdout);
    assert_eq!(json(&o)["backend"]["kind"], "x11");
    // Windows: Mikrofon nur Hinweis, nicht blockierend, und ohne veraltete Ankündigung
    let ctx = ctx_with(home.path(), "windows", &[], Arc::new(ScriptedRunner::ok(&[])));
    let o = tell(&ctx, &["doctor", "--json"]);
    assert_eq!(o.code, 0, "{}", o.stdout);
    let v = json(&o);
    assert_eq!((v["backend"]["kind"].clone(), v["injector"]["kind"].clone()), (Value::from("windows"), Value::from("SendInput")));
    assert!(!o.stdout.contains("kommt mit") && !o.stdout.contains("noch nicht umgesetzt"), "{}", o.stdout);
}

#[test]
fn doctor_only_calls_the_hotkey_ready_where_tell_really_gets_the_key() {
    let home = tempfile::tempdir().unwrap();
    install_model(home.path());
    let hotkey = |v: &Value| v["checks"].as_array().unwrap().iter().find(|c| c["id"] == "hotkey").cloned().unwrap();
    // GNOME unter Wayland mit allen Werkzeugen: das Portal ist nicht angebunden, also nicht bereit, mit Ausweg
    let ctx = ctx_with(home.path(), "linux", &[("WAYLAND_DISPLAY", "wayland-0"), ("XDG_CURRENT_DESKTOP", "GNOME")], pactl_runner(&["wtype", "wl-copy", "wl-paste", "pactl"]));
    let o = tell(&ctx, &["doctor", "--json"]);
    assert_eq!(o.code, 1, "{}", o.stdout);
    let h = hotkey(&json(&o));
    assert_eq!(h["ok"], false);
    assert!(h["detail"].as_str().unwrap().contains("tell dictate toggle"), "{h}");
    // X11: ok nur, wenn sich die eingestellten Tasten wirklich greifen lassen
    let x11 = |probe: FakeProbe| {
        let mut ctx = ctx_with(home.path(), "linux", &[("DISPLAY", ":0")], pactl_runner(&["xdotool", "pactl"]));
        ctx.probe = Box::new(probe);
        json(&tell(&ctx, &["doctor", "--json"]))
    };
    assert_eq!(hotkey(&x11(FakeProbe::default()))["ok"], true);
    let v = x11(FakeProbe { x11: Err("X11: BadAccess".into()), ..Default::default() });
    assert_eq!((v["ok"].clone(), hotkey(&v)["ok"].clone()), (Value::Bool(false), Value::Bool(false)));
    assert!(hotkey(&v)["detail"].as_str().unwrap().contains("BadAccess"));
    // läuft der Dienst, zählt seine Meldung (sein eigener Griff würde den Probegriff blockieren)
    let v = x11(FakeProbe { x11: Err("belegt".into()), daemon: Some((true, "2 Taste(n) belegt".into())), ..Default::default() });
    assert_eq!(hotkey(&v)["ok"], true, "{v}");
    let v = x11(FakeProbe { daemon: Some((false, "Tastengriff beendet: X-Server weg".into())), ..Default::default() });
    assert_eq!(hotkey(&v)["ok"], false);
    assert!(hotkey(&v)["detail"].as_str().unwrap().contains("X-Server weg"), "{v}");
    // Hyprland ohne hyprctl: die Bindung lässt sich nicht setzen
    let ctx = ctx_with(home.path(), "linux", &[("WAYLAND_DISPLAY", "wayland-1"), ("HYPRLAND_INSTANCE_SIGNATURE", "x")], pactl_runner(&["wtype", "wl-copy", "wl-paste", "pactl"]));
    assert_eq!(hotkey(&json(&tell(&ctx, &["doctor", "--json"])))["ok"], false);
}

#[test]
fn correct_learns_only_with_auto_learn() {
    let home = tempfile::tempdir().unwrap();
    let ctx = linux_ctx(home.path());
    let rec = home.path().join("data/recordings");
    std::fs::create_dir_all(&rec).unwrap();
    std::fs::write(rec.join("rec-20261204-100000-aaaa.done.wav"), b"RIFF").unwrap();
    std::fs::write(rec.join("rec-20261204-100000-aaaa.raw.txt"), "das läuft auf super base").unwrap();
    std::fs::write(rec.join("rec-20261204-100000-aaaa.txt"), "Das läuft auf super base.").unwrap();
    // aus: nur festgehalten, das Glossar bleibt leer
    ok_json(&ctx, &["config", "set", "auto-learn", "false", "--json"]);
    let v = ok_json(&ctx, &["correct", "Das läuft auf Supabase.", "--json"]);
    assert_eq!((v["auto_learn"].clone(), v["learned"].as_array().unwrap().len()), (Value::Bool(false), 0));
    assert!(ok_json(&ctx, &["dictionary", "list", "--json"])["terms"].as_array().unwrap().is_empty());
    // an: der Begriff landet im Glossar
    ok_json(&ctx, &["config", "set", "auto-learn", "true", "--json"]);
    let v = ok_json(&ctx, &["correct", "Das läuft auf Supabase.", "--json"]);
    assert_eq!(v["id"], "rec-20261204-100000-aaaa");
    assert!(v["learned"].as_array().unwrap().iter().any(|l| l["canonical"] == "Supabase"), "{v}");
    // nichts zu korrigieren, unbekanntes Diktat
    assert_eq!(tell(&ctx, &["correct", "Das läuft auf super base.", "--json"]).code, 2);
    assert_eq!(tell(&ctx, &["correct", "x", "--id", "../etc", "--json"]).code, 1);
}

// MARK: history (Diktatverlauf für Agents)

/// Diktat in `data/recordings` ablegen; `age` = Sekunden vor jetzt
fn dictation(home: &Path, id: &str, text: &str, age: u64, meta: Option<&str>) {
    let dir = home.join("data/recordings");
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join(format!("{id}.txt"));
    std::fs::write(&path, text).unwrap();
    if let Some(m) = meta {
        std::fs::write(dir.join(format!("{id}.meta.json")), m).unwrap();
    }
    let now = std::time::SystemTime::now();
    std::fs::File::options().write(true).open(&path).unwrap().set_modified(now - std::time::Duration::from_secs(age)).unwrap();
}

fn dictation_texts(v: &Value) -> Vec<String> {
    v["dictations"].as_array().unwrap().iter().map(|d| d["text"].as_str().unwrap().to_string()).collect()
}

#[test]
fn history_is_off_by_default_and_never_touches_the_disk() {
    let home = tempfile::tempdir().unwrap();
    let ctx = linux_ctx(home.path());
    for access in [None, Some("{kaputt"), Some(r#"{"dictations": false}"#), Some(r#"{"dictations": "ja"}"#)] {
        if let Some(a) = access {
            std::fs::write(home.path().join("mcp-access.json"), a).unwrap();
        }
        let v = ok_json(&ctx, &["history", "--json"]);
        assert_eq!(keys(&v), vec!["count", "dictations", "enabled", "hint", "ok"]);
        assert_eq!((v["enabled"].clone(), v["count"].clone(), v["dictations"].clone()), (j!(false), j!(0), j!([])));
        assert!(v["hint"].as_str().unwrap().contains("mcp-access.json"));
        let human = tell(&ctx, &["history"]);
        assert_eq!(human.code, 0);
        assert!(human.stdout.contains("Diktatverlauf für Agents ist aus"), "{}", human.stdout);
    }
    // auch mit passender Suche und Zeit: nichts davon wird gelesen, nichts angelegt
    dictation(home.path(), "rec-1", "Streng geheim", 5, None);
    let v = ok_json(&ctx, &["history", "--query", "geheim", "--since", "1h", "--limit", "5", "--json"]);
    assert_eq!(v["enabled"], false);
    assert!(!v.to_string().contains("geheim"));
    let fresh = tempfile::tempdir().unwrap();
    let ctx = linux_ctx(fresh.path());
    ok_json(&ctx, &["history", "--json"]);
    assert_eq!(std::fs::read_dir(fresh.path()).unwrap().count(), 0, "history legt nie Dateien oder Ordner an");
}

#[test]
fn history_validates_input_with_exit_2_and_never_echoes_values() {
    let home = tempfile::tempdir().unwrap();
    let ctx = linux_ctx(home.path());
    // gilt vor der Freigabe: auch ohne Opt-in wird eine falsche Eingabe nicht verschluckt
    for _ in 0..2 {
        for bad in ["0", "51", "-1", "1.5", "abc", "", " ", "10x", "99999999999999999999"] {
            err_json(&ctx, &["history", "--limit", bad, "--json"], 2, "invalid_limit");
        }
        for bad in ["", "  "] {
            err_json(&ctx, &["history", "--query", bad, "--json"], 2, "invalid_query");
        }
        for (flag, param) in [("--since", "--since"), ("--until", "--until")] {
            for bad in ["geheim-42", "", "0d", "24 h", "2026-02-30", "2026-12-09T09:00:00", "100000d", "1.5h", "morgen"] {
                let v = err_json(&ctx, &["history", flag, bad, "--json"], 2, "invalid_date");
                let message = v["error"]["message"].as_str().unwrap();
                assert!(message.contains(param), "{message}");
                if !bad.is_empty() {
                    assert!(!message.contains(bad), "Wert wird nicht zurückgespiegelt: {message}");
                }
            }
        }
        // ohne --json: Fehler auf stderr, stdout leer
        let o = tell(&ctx, &["history", "--limit", "0"]);
        assert_eq!((o.code, o.stdout.as_str()), (2, ""));
        assert!(o.stderr.contains("--limit"), "{}", o.stderr);
        // unbekannte Option oder Argument: clap, ebenfalls Exit 2
        assert_eq!(tell(&ctx, &["history", "--foo", "--json"]).code, 2);
        assert_eq!(tell(&ctx, &["history", "extra", "--json"]).code, 2);
        std::fs::write(home.path().join("mcp-access.json"), r#"{"dictations": true}"#).unwrap();
    }
    // gültige Grenzen
    for good in ["1", "10", "50", " 7 "] {
        ok_json(&ctx, &["history", "--limit", good, "--json"]);
    }
    for good in ["30m", "24h", "7d", "2w", "2026-12-09", "2026-12-09T08:00:00Z", "2026-12-09T08:00:00+02:00", "2026-12-09 08:00:00Z"] {
        ok_json(&ctx, &["history", "--since", good, "--until", good, "--json"]);
    }
}

#[test]
fn history_filters_orders_and_respects_protection() {
    let home = tempfile::tempdir().unwrap();
    let ctx = linux_ctx(home.path());
    std::fs::write(
        home.path().join("mcp-access.json"),
        r#"{"dictations": true, "protectedApps": ["Banking"], "protectedLabels": ["Projekt-Nord"], "sharedMeetings": ["x"]}"#,
    )
    .unwrap();
    // leerer Verlauf ohne Aufnahmeordner: leer und nichts angelegt
    let v = ok_json(&ctx, &["history", "--json"]);
    assert_eq!((v["enabled"].clone(), v["count"].clone()), (j!(true), j!(0)));
    assert!(v.get("hint").is_none());
    assert!(!home.path().join("data").exists());

    dictation(home.path(), "rec-a", "Erste Notiz zum Café", 7200, Some(r#"{"app":"Notizen"}"#));
    dictation(home.path(), "rec-b", "Zweite Notiz", 3600, None);
    dictation(home.path(), "rec-c", "Der Kunde Meier will Rabatt", 1800, None);
    dictation(home.path(), "rec-d", "Überweisung vorbereiten", 900, Some(r#"{"app":"Banking"}"#));
    dictation(home.path(), "rec-e", "Das Projekt Nord startet", 600, None);
    dictation(home.path(), "rec-f", "Dritte Notiz zum POINT Termin", 120, None);
    dictation(home.path(), "rec-g", "Vierte Notiz", 60, Some(r#"{"app":"Code","exe":"C:\\Code\\Code.exe"}"#));
    let all = ok_json(&ctx, &["history", "--json"]);
    assert_eq!(keys(&all), vec!["count", "dictations", "enabled", "ok"]);
    assert_eq!(dictation_texts(&all), ["Vierte Notiz", "Zweite Notiz", "Erste Notiz zum Café"]);
    assert_eq!(all["dictations"][0]["app"], "Code");
    assert_eq!(all["dictations"][0]["id"], "rec-g");
    let at = all["dictations"][0]["at"].as_str().unwrap();
    assert!(at.len() == 20 && at.ends_with('Z') && at.as_bytes()[10] == b'T', "{at}");
    // Suche ohne Akzent, alle Wörter
    assert_eq!(dictation_texts(&ok_json(&ctx, &["history", "--query", "notiz CAFE", "--json"])), ["Erste Notiz zum Café"]);
    let q = ok_json(&ctx, &["history", "--query", "  notiz  ", "--json"]);
    assert_eq!(q["query"], "notiz");
    assert_eq!(q["count"], 3);
    // geschützte Inhalte tauchen nie auf, auch nicht bei gezielter Suche
    for probe in ["kunde", "rabatt", "überweisung", "projekt nord", "point", "termin"] {
        assert_eq!(ok_json(&ctx, &["history", "--query", probe, "--json"])["count"], 0, "{probe}");
    }
    // limit
    assert_eq!(dictation_texts(&ok_json(&ctx, &["history", "--limit", "1", "--json"])), ["Vierte Notiz"]);
    // Zeitfenster, relativ und ISO
    let v = ok_json(&ctx, &["history", "--since", "90m", "--until", "45m", "--json"]);
    assert_eq!(dictation_texts(&v), ["Zweite Notiz"]);
    assert_eq!(ok_json(&ctx, &["history", "--since", "40m", "--until", "5m", "--json"])["count"], 0, "nur geschützte Diktate liegen im Fenster");
    assert!(v["since"].as_str().unwrap().ends_with('Z') && v["until"].as_str().unwrap().ends_with('Z'));
    assert_eq!(dictation_texts(&ok_json(&ctx, &["history", "--since", "30m", "--json"])), ["Vierte Notiz"]);
    assert_eq!(dictation_texts(&ok_json(&ctx, &["history", "--until", "90m", "--json"])), ["Erste Notiz zum Café"]);
    assert_eq!(ok_json(&ctx, &["history", "--until", "150m", "--json"])["count"], 0);
    assert_eq!(ok_json(&ctx, &["history", "--since", "2030-01-01", "--json"])["count"], 0);
    assert_eq!(ok_json(&ctx, &["history", "--until", "2000-01-01", "--json"])["count"], 0);
    assert_eq!(ok_json(&ctx, &["history", "--since", "2000-01-01", "--until", "2999-12-31", "--json"])["count"], 3);
    // Widerruf gilt sofort
    std::fs::write(home.path().join("mcp-access.json"), r#"{"dictations": false}"#).unwrap();
    assert_eq!(ok_json(&ctx, &["history", "--json"])["enabled"], false);
    // Lesen verändert nichts
    assert_eq!(std::fs::read_dir(home.path().join("data/recordings")).unwrap().count(), 10, "7 Texte und 3 Meta-Dateien, unverändert");
}

#[test]
fn history_human_output_lists_id_time_app_and_text() {
    let home = tempfile::tempdir().unwrap();
    let ctx = linux_ctx(home.path());
    std::fs::write(home.path().join("mcp-access.json"), r#"{"dictations": true}"#).unwrap();
    let none = tell(&ctx, &["history"]);
    assert_eq!((none.code, none.stdout.as_str()), (0, "Keine Diktate gefunden\n"));
    dictation(home.path(), "rec-1", "Hallo Welt", 10, Some(r#"{"app":"Notizen"}"#));
    dictation(home.path(), "rec-2", "Noch eins", 5, None);
    let o = tell(&ctx, &["history"]);
    assert_eq!(o.code, 0);
    let blocks: Vec<&str> = o.stdout.trim_end().split("\n\n").collect();
    assert_eq!(blocks.len(), 2, "{}", o.stdout);
    assert!(blocks[0].starts_with("#rec-2 ") && blocks[0].contains(" UTC\nNoch eins"), "{}", blocks[0]);
    assert!(blocks[1].starts_with("#rec-1 ") && blocks[1].contains(" UTC (Notizen)\nHallo Welt"), "{}", blocks[1]);
}

#[test]
fn real_binary_history_exit_codes() {
    let home = tempfile::tempdir().unwrap();
    let bin = env!("CARGO_BIN_EXE_tell");
    let run = |args: &[&str]| std::process::Command::new(bin).args(args).env("TELL_HOME", home.path()).output().expect("tell starten");
    let o = run(&["history", "--json"]);
    assert_eq!(o.status.code(), Some(0));
    let v: Value = serde_json::from_slice(&o.stdout).unwrap();
    assert_eq!((v["ok"].clone(), v["enabled"].clone(), v["count"].clone()), (j!(true), j!(false), j!(0)));
    assert_eq!(run(&["history", "--since", "gestern", "--json"]).status.code(), Some(2));
    assert_eq!(run(&["history", "--limit", "51"]).status.code(), Some(2));
    assert_eq!(std::fs::read_dir(home.path()).unwrap().count(), 0);
}

// MARK: echte Binärdatei

#[test]
fn real_binary_follows_the_contract() {
    let home = tempfile::tempdir().unwrap();
    let bin = env!("CARGO_BIN_EXE_tell");
    let run = |args: &[&str]| std::process::Command::new(bin).args(args).env("TELL_HOME", home.path()).output().expect("tell starten");
    let o = run(&["config", "set", "num-threads", "3", "--json"]);
    assert_eq!(o.status.code(), Some(0));
    let o = run(&["config", "get", "num-threads", "--json"]);
    let v: Value = serde_json::from_slice(&o.stdout).unwrap();
    assert_eq!((v["ok"].clone(), v["value"].clone()), (Value::Bool(true), Value::from(3)));
    let o = run(&["config", "get", "nope", "--json"]);
    assert_eq!(o.status.code(), Some(2));
    let v: Value = serde_json::from_slice(&o.stdout).unwrap();
    assert_eq!(v["error"]["code"], "unknown_key");
    let o = run(&["--help"]);
    assert_eq!(o.status.code(), Some(0));
    let o = run(&["postprocess", "--text", "Ähm hallo", "--json"]);
    assert_eq!(serde_json::from_slice::<Value>(&o.stdout).unwrap()["text"], "Hallo");
}

#[test]
fn stdio_reads_only_granted_standard_meeting_resources() {
    use std::process::{Command, Stdio};
    use std::io::Write;
    let home = tempfile::tempdir().unwrap();
    let dir = home.path().join("data/meetings");
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(home.path().join("mcp-access.json"), br#"{"sharedMeetings":["open","locked","unknown","open"]}"#).unwrap();
    for (id, privacy) in [("open", "standard"), ("locked", "local"), ("unknown","new"), ("hidden","standard")] {
        let m = j!({"id":id,"privacy":privacy,"title":format!("Fixture-{id}"),"started":1.0,
            "segments":[{"ts_sec":1,"speaker":"Me","text":format!("Text-{id}")}]});
        std::fs::write(dir.join(format!("{id}.json")), m.to_string()).unwrap();
    }
    let mut child = Command::new(env!("CARGO_BIN_EXE_tell")).arg("mcp").env("TELL_HOME",home.path())
        .stdin(Stdio::piped()).stdout(Stdio::piped()).spawn().unwrap();
    let mut stdin = child.stdin.take().unwrap();
    for (id, method, params) in [
        (1,"resources/list", j!({})),
        (2,"resources/read",j!({"uri":"tell://meetings/open/transcript"})),
        (3,"tools/call",j!({"name":"list_meetings","arguments":{}})),
        (4,"resources/read",j!({"uri":"tell://meetings/locked"})),
    ] {
        writeln!(stdin,"{}",j!({"jsonrpc":"2.0","id":id,"method":method,"params":params})).unwrap();
    }
    drop(stdin);
    let output = child.wait_with_output().unwrap();
    assert!(output.status.success());
    let text = String::from_utf8(output.stdout).unwrap();
    for id in ["locked","unknown","hidden"] { assert!(!text.contains(id)); }
    let lines: Vec<Value> = text.lines().map(|line|serde_json::from_str(line).unwrap()).collect();
    assert_eq!(lines[0]["result"]["resources"].as_array().unwrap().len(),3);
    assert!(lines[1]["result"]["contents"][0]["text"].as_str().unwrap().contains("Text-open"));
    assert_eq!(lines[2]["result"]["structuredContent"]["meetings"].as_array().unwrap().len(), 1);
    assert_eq!(lines[2]["result"]["structuredContent"]["meetings"][0]["title"],"Fixture-open");
    assert_eq!(lines[3]["error"]["code"],-32002);
}
