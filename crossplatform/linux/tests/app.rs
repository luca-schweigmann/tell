//! Linux hinter dem gemeinsamen App-Server: Status, Verlauf, Wörterbuch und Einstellungen aus echten Dateien, Diktat und
//! Rettungskarte über einen echten Dienst.
//!
//! Rettungskarte als Modell gegen den echten Dienst (Zufallsläufe). Invarianten:
//!   I1  Die Oberfläche zeigt genau die Karte des Modells (Text und Grund), nach jedem Schritt.
//!   I2  „Einfügen“ setzt den Text der Karte ein, sonst das jüngste Diktat: genau einmal, und nur ein Erfolg nimmt sie weg.
//!   I3  Ein Inkognito-Text steht nie auf der Platte und verschwindet mit dem nächsten Diktat oder dem Dienst.
//!   I4  Ohne Dienst gibt es 503 und keinen Schein-Erfolg.
//!   I5  Ein Klick auf eine frühere Karte ändert nichts: 409, solange es eine neuere gibt, und der Dienst lehnt ihn auch selbst ab.
//!   I6  Kein Kartenname kommt zweimal vor.
//!
//! RED→GREEN-Mutationsbeweise (je eine Mutation in der echten Quelle, danach wieder grün):
//!   tell-core-rs/src/daemon.rs   `dismiss_rescue` und `insert_last` prüfen `at_ms` nicht                    → I5
//!   tell-desktop/src/server.rs   `/api/rescue/dismiss` verwirft die aktuelle statt der genannten Karte      → I5
//!   linux/src/platform.rs        `ok: false` leert die Karte              → `a_busy_service_does_not_take_the_card_away`

mod support;

use serde_json::{json, Value};
use std::{
    fs,
    io::{BufRead, BufReader, Write},
    path::{Path, PathBuf},
    sync::{atomic::Ordering::SeqCst, Arc, Mutex},
};
use support::{recordings, Rng, Service, World, PASTE_FOCUS_GONE, PASTE_OK, PASTE_REFUSED};
use tell_core::{config::Config, daemon::request_json, home::Paths};
use tell_desktop::{
    server::{App, Extensions, Platform, RpcError},
    INDEX_HTML,
};
use tell_linux::{adopt_old_shell, clipboard::candidates, platform::LinuxPlatform};

struct Fix {
    tmp: tempfile::TempDir,
    copied: Arc<Mutex<Vec<String>>>,
    app: App,
}

fn platform(root: &Path, copied: Arc<Mutex<Vec<String>>>) -> LinuxPlatform {
    LinuxPlatform {
        home: root.join("tell"),
        socket: root.join("run/tell.sock"),
        exe: root.join("tell-exe"),
        cli_dir: Some(root.join("bin")),
        path: String::new(),
        copy: Box::new(move |t| {
            copied.lock().unwrap().push(t.into());
            Ok(())
        }),
        open: |_| true,
    }
}

impl Fix {
    fn new() -> Self {
        let tmp = tempfile::tempdir().unwrap();
        let copied = Arc::new(Mutex::new(vec![]));
        fs::create_dir_all(recordings(&tmp.path().join("tell"))).unwrap();
        let app = App::new(&tmp.path().join("tell"), Arc::new(platform(tmp.path(), copied.clone())), Extensions::default());
        Self { tmp, copied, app }
    }
    fn home(&self) -> PathBuf {
        self.tmp.path().join("tell")
    }
    fn socket(&self) -> PathBuf {
        self.tmp.path().join("run/tell.sock")
    }
    fn try_call(&self, method: &str, path: &str, body: Value) -> Result<Value, (u16, String)> {
        self.app.route(method, path, &body).map_err(|RpcError(code, m)| (code, m))
    }
    fn call(&self, method: &str, path: &str, body: Value) -> Value {
        self.try_call(method, path, body).unwrap_or_else(|(code, m)| panic!("{method} {path} → {code}: {m}"))
    }
    fn get(&self, path: &str) -> Value {
        self.call("GET", path, Value::Null)
    }
    fn write(&self, name: &str, text: &str) {
        fs::write(recordings(&self.home()).join(name), text).unwrap();
    }
}

#[test]
fn linux_status_advertises_platform_capabilities() {
    let f = Fix::new();
    let st = f.get("/api/status");
    assert_eq!((&st["platform"], &st["version"], &st["mode"]), (&json!("linux"), &json!(tell_core::cli::VERSION), &json!("installed")));
    assert_eq!(st["onboardingDone"], true, "Einrichten macht `tell setup`");
    assert_eq!((&st["daemon"], &st["state"], &st["engineReady"]), (&json!(false), &json!("off"), &json!(false)));
    let c = &st["capabilities"];
    assert_eq!(c["platform"], "linux");
    assert_eq!(c["meetings"], true);
    for key in ["mics", "autostart", "updates", "feedback", "pill"] {
        assert_eq!(c[key], false, "Linux kann {key} in `tell ui` nicht");
    }
    assert_eq!((&c["sync"], &c["clips"]), (&json!(true), &json!(true)));
}

/// Track C und D: ohne Erweiterung sagt jeder schreibende Weg nein, und Lesen zeigt „aus“ statt leerer Versprechen
#[test]
fn sync_meetings_and_clips_are_honestly_off() {
    let f = Fix::new();
    assert_eq!(f.get("/api/sync"), json!({"ok": true, "available": false, "enabled": false, "phase": "off"}));
    assert_eq!(f.get("/api/meetings")["active"], Value::Null);
    for (method, path) in [
        ("POST", "/api/sync/pairing"), ("POST", "/api/sync/enable"), ("POST", "/api/sync/now"), ("POST", "/api/meetings/start"),
        ("POST", "/api/meetings/stop"), ("GET", "/api/meetings/x"), ("POST", "/api/clips/shot"), ("POST", "/api/clips/record/start"),
        ("POST", "/api/update/check"), ("POST", "/api/feedback"), ("POST", "/api/hud/preview"), ("POST", "/api/model/download"),
    ] {
        let (code, message) = f.try_call(method, path, json!({})).expect_err(path);
        assert!(matches!(code, 400 | 404 | 503) && !message.is_empty(), "{path}: {code} {message}");
    }
    assert_eq!(f.try_call("POST", "/api/config", json!({"autostart": true})).unwrap_err().0, 503);
    assert_eq!(f.call("POST", "/api/config", json!({"autostart": false}))["autostart"], false);
}

#[test]
fn history_is_paginated_with_default_50_and_cursor() {
    let f = Fix::new();
    for i in 1..=60 {
        f.write(&format!("rec-0000{i:02}.txt"), &format!("Text {i}"));
    }
    assert_eq!(f.get("/api/history")["items"].as_array().unwrap().len(), 60, "ohne Angabe alles, wie Tell für Windows");
    let first = f.get("/api/history?limit=50");
    assert_eq!(first["items"].as_array().unwrap().len(), 50);
    assert_eq!(first["total"].as_u64(), Some(60));
    assert_eq!(first["hasMore"].as_bool(), Some(true));
    let cursor = first["nextCursor"].as_str().expect("Cursor");
    // Ein neues Diktat verschiebt die nächste Seite nicht
    f.write("rec-000099.txt", "Neu");
    let second = f.get(&format!("/api/history?cursor={cursor}"));
    assert_eq!(second["items"].as_array().unwrap().len(), 10);
    assert_eq!(second["hasMore"].as_bool(), Some(false));
    assert!(second["nextCursor"].is_null());
    assert_eq!(first["items"][0]["text"], "Text 60");
    assert_eq!(second["items"][9]["text"], "Text 1");
    for bad in ["limit=0", "limit=501", "limit=x", "cursor=rec-weg"] {
        assert_eq!(f.try_call("GET", &format!("/api/history?{bad}"), Value::Null).unwrap_err().0, 400, "{bad}");
    }
}

#[test]
fn style_is_read_and_written_from_the_single_config_source() {
    let f = Fix::new();
    let v = f.call("POST", "/api/config", json!({"style": "raw"}));
    assert_eq!(v["style"], "raw");
    assert_eq!(f.get("/api/config")["style"], "raw");
    assert_eq!(Config::load(&Paths::new(f.home()).config()).string("style"), "raw");
    let shell = fs::read_to_string(tell_desktop::theme::shell_path(&f.home())).unwrap_or_default();
    assert!(!shell.contains("\"style\""), "Stil liegt nur in config.json: {shell}");
}

#[test]
fn the_old_shell_file_is_adopted_once_and_never_brings_a_style() {
    let f = Fix::new();
    let old = f.home().join("ui-shell.json");
    fs::write(&old, r#"{"theme":"dark","meetingPrivacy":"local","style":"raw","onboardingDone":false}"#).unwrap();
    adopt_old_shell(&f.home()).unwrap();
    let c = f.get("/api/config");
    assert_eq!((&c["theme"], &c["meetingPrivacy"], &c["style"], &c["onboardingDone"]), (&json!("dark"), &json!("local"), &json!("auto"), &json!(true)));
    f.call("POST", "/api/config", json!({"theme": "light"}));
    adopt_old_shell(&f.home()).unwrap();
    assert_eq!(f.get("/api/config")["theme"], "light", "die neue Datei gewinnt");
    assert!(old.exists(), "für eine Rückkehr zur alten Fassung");
}

fn status_with_reply(answer: Value) -> Value {
    let f = Fix::new();
    fs::create_dir_all(f.socket().parent().unwrap()).unwrap();
    let listener = std::os::unix::net::UnixListener::bind(f.socket()).unwrap();
    std::thread::spawn(move || {
        if let Ok((stream, _)) = listener.accept() {
            let mut line = String::new();
            let _ = BufReader::new(&stream).read_line(&mut line);
            assert_eq!(serde_json::from_str::<Value>(&line).unwrap(), json!({"cmd": "status"}));
            let _ = writeln!(&stream, "{answer}");
        }
    });
    f.get("/api/status")
}

#[test]
fn ready_service_with_unloaded_model_can_still_take_dictation() {
    let cold = status_with_reply(json!({"ok": true, "state": "idle", "model": "ready", "model_loaded": false}));
    assert_eq!(cold["modelLoaded"], false);
    assert_eq!(cold["engineReady"], true);
    let previous = status_with_reply(json!({"ok": true, "state": "idle", "model": "ready"}));
    assert_eq!(previous["modelLoaded"], true);
}

#[test]
fn status_passes_through_hotkey_detail_and_model_error() {
    let st = status_with_reply(json!({"ok": true, "state": "idle", "model": "failed", "model_error": "modell kaputt",
                                     "hotkey": {"ok": false, "detail": "Taste belegt"}}));
    assert_eq!(st["model_error"], "modell kaputt");
    assert_eq!(st["modelError"], "modell kaputt");
    assert_eq!(st["hotkey_ok"], false);
    assert_eq!(st["hotkey_detail"], "Taste belegt");
    assert_eq!(st["daemon_hotkey"]["ok"], false);
    // bestehende Clients lesen weiterhin den Tastennamen als String
    assert_eq!(st["hotkey"], "rightalt");
    for (state, recording, busy) in [("recording", true, false), ("transcribing", false, true), ("idle", false, false)] {
        let st = status_with_reply(json!({"ok": true, "state": state, "model": "ready"}));
        assert_eq!((&st["state"], &st["recording"], &st["busy"]), (&json!(state), &json!(recording), &json!(busy)));
    }
}

#[test]
fn copy_command_follows_the_session_type() {
    assert_eq!(candidates(true, true)[0].0, "wl-copy");
    assert_eq!(candidates(true, false), &[("wl-copy", &[][..])]);
    assert_eq!(candidates(false, true)[0].0, "xclip");
    assert_eq!(candidates(false, false).len(), 2);
}

#[test]
fn word_correction_persists_history_text_and_learns_glossary() {
    let f = Fix::new();
    f.write("rec-1.txt", "Hallo Moritz, wie geht es dir?");
    let saved = || fs::read_to_string(recordings(&f.home()).join("rec-1.txt")).unwrap();
    let v = f.call("POST", "/api/history/rec-1/text", json!({"text": "Hallo Mauritz, wie geht es dir?"}));
    assert_eq!(v["ok"], true);
    assert_eq!(saved(), "Hallo Mauritz, wie geht es dir?");
    assert_eq!(f.get("/api/history")["items"][0]["text"], "Hallo Mauritz, wie geht es dir?");
    // „Korrigieren und merken“ nutzt den bestehenden Glossar-Endpunkt
    f.call("POST", "/api/glossary", json!({"heard": "Moritz", "fixed": "Mauritz"}));
    let g = f.get("/api/glossary");
    let term = g["terms"].as_array().unwrap().iter().find(|t| t["term"] == "Mauritz").expect("Begriff gelernt");
    assert_eq!(term["aliases"], json!(["moritz"]));
    // Nur bestehende Texte, nie leer oder mit ungültiger ID
    assert!(f.try_call("POST", "/api/history/rec-1/text", json!({"text": "   "})).is_err());
    assert!(f.try_call("POST", "/api/history/rec-404/text", json!({"text": "Text"})).is_err());
    assert!(f.try_call("POST", "/api/history/../text", json!({"text": "Text"})).is_err());
    assert_eq!(saved(), "Hallo Mauritz, wie geht es dir?");
}

#[test]
fn auto_learn_can_be_disabled_while_glossary_stays_viewable_and_deletable() {
    let f = Fix::new();
    assert_eq!(f.call("POST", "/api/config", json!({"autoLearn": false}))["autoLearn"], false);
    assert_eq!(f.get("/api/config")["autoLearn"], false);
    f.call("POST", "/api/glossary", json!({"heard": "Moritz", "fixed": "Mauritz"}));
    let g = f.get("/api/glossary");
    let term = g["terms"].as_array().unwrap().iter().find(|t| t["term"] == "Mauritz").expect("Gelerntes bleibt sichtbar");
    assert_eq!(term["aliases"], json!(["moritz"]));
    let removed = f.call("DELETE", "/api/glossary", json!({"heard": "moritz"}));
    let term = removed["terms"].as_array().unwrap().iter().find(|t| t["term"] == "Mauritz").unwrap();
    assert_eq!(term["aliases"], json!([]));
}

/// Profile, Inkognito und Tastenmodi schreiben dieselbe `config.json`, die der Dienst bei jedem Diktat liest
#[test]
fn profiles_incognito_and_key_modes_reach_the_files_of_the_service() {
    let f = Fix::new();
    let config = || Config::load(&Paths::new(f.home()).config());
    for mode in ["auto", "toggle", "hold"] {
        assert_eq!(f.call("POST", "/api/config", json!({"activationMode": mode}))["activationMode"], mode);
        assert_eq!(config().string("activation-mode"), mode);
    }
    assert_eq!(f.try_call("POST", "/api/config", json!({"activationMode": "Hold"})).unwrap_err().0, 400);
    assert_eq!(f.call("POST", "/api/config", json!({"incognito": true}))["incognito"], true);
    assert_eq!(config().get("incognito").unwrap().value, true);
    let saved = f.call("POST", "/api/profiles", json!({"id": "", "name": "Mail", "apps": ["thunderbird"], "style": "light"}))["profile"].clone();
    assert_eq!(f.get("/api/profiles")["items"], json!([saved]));
    let stored = tell_core::config::profiles::ProfileStore::new(&f.home()).list();
    assert_eq!((stored.len(), stored[0].name.as_str()), (1, "Mail"));
    f.call("DELETE", "/api/profiles", json!({"id": saved["id"]}));
    assert_eq!(f.get("/api/profiles")["items"], json!([]));
}

/// Unter Linux gilt, was `Chord::parse` annimmt, auch Tasten, die Windows nicht belegen kann
#[test]
fn linux_hotkey_rules_apply() {
    let f = Fix::new();
    for key in ["rightalt", "f9", "ctrl+alt+d", "super+space", "f24"] {
        assert_eq!(f.call("POST", "/api/config", json!({"hotkey": key}))["hotkey"], key);
    }
    let (code, message) = f.try_call("POST", "/api/config", json!({"hotkey": "gibtsnicht"})).unwrap_err();
    assert_eq!(code, 400);
    assert!(!message.contains("Windows"), "{message}");
    assert_eq!(f.get("/api/config")["hotkey"], "f24", "ein Fehler ändert nichts");
}

#[test]
fn installing_the_cli_links_the_stable_path_and_never_replaces_a_foreign_program() {
    let f = Fix::new();
    let link = f.tmp.path().join("bin/tell");
    let install = || f.try_call("POST", "/api/agents/cli/install", Value::Null);
    fs::write(f.tmp.path().join("tell-exe"), "exe").unwrap();
    // Ohne Installation der Pfad dieser Binärdatei
    assert_eq!(install().unwrap()["installed"], true);
    assert_eq!(fs::read_link(&link).unwrap(), f.tmp.path().join("tell-exe"));
    assert_eq!(f.get("/api/agents")["cli"]["installed"], true);
    fs::remove_file(&link).unwrap();
    // Mit Installation der Verweis `current`, der Updates überlebt
    let versions = f.home().join("versions/1/bin");
    fs::create_dir_all(&versions).unwrap();
    fs::write(versions.join("tell"), "v1").unwrap();
    std::os::unix::fs::symlink("versions/1", f.home().join("current")).unwrap();
    let stable = f.home().join("current/bin/tell");
    let v = install().unwrap();
    assert_eq!((&v["pathAdded"], &v["onPath"]), (&json!(false), &json!(false)), "sagt, dass der Ordner nicht im PATH steht");
    assert_eq!(fs::read_link(&link).unwrap(), stable);
    assert!(install().is_ok(), "noch einmal ändert nichts");
    // Ein toter Verweis (alte Fassung gelöscht) wird ersetzt
    fs::remove_file(&link).unwrap();
    std::os::unix::fs::symlink("/gibt/es/nicht", &link).unwrap();
    install().unwrap();
    assert_eq!(fs::read_link(&link).unwrap(), stable);
    // Fremde Datei, fremder Verweis: bleibt
    for foreign in [false, true] {
        fs::remove_file(&link).unwrap();
        if foreign {
            std::os::unix::fs::symlink("/bin/sh", &link).unwrap();
        } else {
            fs::write(&link, "fremd").unwrap();
        }
        assert_eq!(install().unwrap_err().0, 409);
        assert_eq!(f.get("/api/agents")["cli"]["installed"], false);
        assert_eq!(foreign, fs::read_link(&link).is_ok_and(|p| p == Path::new("/bin/sh")));
    }
    assert_eq!(fs::read_dir(link.parent().unwrap()).unwrap().count(), 1, "keine Reste");
}

#[test]
fn only_web_addresses_reach_the_browser() {
    let f = Fix::new();
    let p = platform(f.tmp.path(), Arc::default());
    assert!(p.open_url("https://usetell.app/datenschutz").is_ok());
    for bad in ["file:///etc/passwd", "--help", "ms-settings:privacy-microphone", "javascript:1"] {
        assert_eq!(p.open_url(bad).unwrap_err().0, 400, "{bad}");
    }
    assert_eq!(p.open_mic_settings().unwrap_err().0, 503);
}

#[test]
fn shared_ui_matches_design_copy_reduced_motion_hidden_qr_and_word_correction() {
    for needle in [
        "Wie schreibt man das Wort?",
        "Korrigieren und merken",
        "Nur diesmal ändern",
        "Gehört als",
        "Auf diesem Gerät eingerichtet",
        "Weiteres Gerät koppeln",
        "Gerät hinzufügen",
        "Dein erstes Diktat.",
        "${readyHint(st.hotkey, S.config?.activationMode)}. Deine Diktate findest du hier wieder.",
        "Noch keine Meetings",
        "Nimm ein Gespräch auf und finde später jede wichtige Stelle wieder.",
        "Wie heißt jemand, den du oft erwähnst?",
        "Bring Tell die richtige Schreibweise bei.",
        "Ein Wort für einen ganzen Text.",
        "Sage „Meine Adresse“ und Tell setzt sie ein.",
        "Was hast du gesagt?",
        "Finde Wörter, Nachrichten und Gesprächsstellen wieder.",
        "Letztes Diktat hier einfügen",
        "/api/history/last/insert",
        "@media (prefers-reduced-motion:reduce)",
        "--signal:#D63A24",
        "--signal-live:#FF5232",
        "--ok:",
        "Automatisch aus Korrekturen lernen",
        "/text`",
    ] {
        assert!(INDEX_HTML.contains(needle), "gemeinsame Oberfläche fehlt: {needle}");
    }
    assert!(!INDEX_HTML.contains("Geräte verbunden"));
    assert!(!INDEX_HTML.contains("Supabase") && !INDEX_HTML.contains("Figma"));
    // QR und Kopplungs-Link werden erst im Klick-Handler geladen, nie aus dem Status gezeichnet
    assert!(INDEX_HTML.contains("addToggle.onclick = async () => {"));
    assert_eq!(INDEX_HTML.matches("showQr(").count(), 2, "nur Definition und Klick");
    assert!(INDEX_HTML.contains("showQr(await POST(\"/api/sync/pairing\"))"));
    assert!(!INDEX_HTML.contains("sy.qrSvg") && !INDEX_HTML.contains("sy.pairingUri"));
    assert!(INDEX_HTML.contains("body.replaceChildren(status, addCard, advCard);"));
}

#[test]
fn tell_pill_keeps_signal_tokens_gate_and_redraw_dedup() {
    let pill = include_str!("../tell-pill");
    for needle in [
        "--self-test",
        "SIGNAL = (1.0, 0.322, 0.196)",
        "ACTION = (0.839, 0.227, 0.141)",
        "PROCESSING_GATE = 0.25",
        "def waiting_for(held, state):",
        "def bar_heights(levels, waiting=False):",
        "def bar_color(level):",
        "def process_phase(held):",
        "if draw_key != self._draw_key:",
        "self._phase = phase or 0",
    ] {
        assert!(pill.contains(needle), "tell-pill fehlt: {needle}");
    }
    assert!(pill.lines().count() < 260, "tell-pill bleibt eine schlanke 32-px-Pille");
}

#[test]
fn ui_cache_hits_and_invalidates_immediately_on_every_mutation() {
    let f = Fix::new();
    let dir = recordings(&f.home());
    let pending = || f.get("/api/status")["pending"].clone();
    let items = || f.get("/api/history")["items"].clone();
    f.write("rec-1.txt", "Erster Text");
    f.write("rec-1.raw.txt", "Roh eins");
    f.write("rec-1.meta.json", r#"{"app":"Notizen"}"#);
    let first = items();
    assert_eq!(first, items(), "unverändert: gleiche Antwort");
    assert_eq!((&first[0]["text"], &first[0]["rawText"], &first[0]["app"]), (&json!("Erster Text"), &json!("Roh eins"), &json!("Notizen")));

    // Inhalt ändern: sofort sichtbar, kein alter Cache
    f.write("rec-1.txt", "Geänderter Text");
    assert_eq!(items()[0]["text"], "Geänderter Text");

    // Neue offene Aufnahme: sofort in Verlauf und Status-pending
    fs::write(dir.join("rec-2.wav"), tell_core::wav::header(0, 16_000, 1)).unwrap();
    f.write("rec-2.txt", "Offener Text");
    assert_eq!(pending(), 1);
    let both = items();
    assert_eq!(both.as_array().unwrap().len(), 2);
    assert_eq!((&both[0]["id"], &both[0]["status"]), (&json!("rec-2"), &json!("pending")));

    // Zustellung und Löschen wirken sofort auf Verlauf und pending
    fs::rename(dir.join("rec-2.wav"), dir.join("rec-2.done.wav")).unwrap();
    assert_eq!(pending(), 0);
    assert_eq!(items()[0]["status"], "done");
    f.call("DELETE", "/api/history/rec-1", Value::Null);
    f.call("DELETE", "/api/history/rec-2", Value::Null);
    assert_eq!(items(), json!([]));

    // Konfiguration: Standard, POST, externe Änderung, jeweils sofort im Status
    assert_eq!(f.get("/api/status")["hotkey"], "rightalt");
    f.call("POST", "/api/config", json!({"hotkey": "f9"}));
    assert_eq!(f.get("/api/status")["hotkey"], "f9");
    let mut c = Config::load(&Paths::new(f.home()).config());
    c.set("trigger.primary", "f10").unwrap();
    assert_eq!(f.get("/api/status")["hotkey"], "f10");
}

// MARK: Dienst

#[test]
fn recover_and_insert_only_succeed_when_the_service_accepts() {
    let f = Fix::new();
    for path in ["/api/history/recover", "/api/history/last/insert"] {
        let (code, message) = f.try_call("POST", path, Value::Null).unwrap_err();
        assert!(code == 503 && message.contains("Tell-Dienst nicht erreichbar"), "{path}: {code} {message}");
    }
    let s = Service::start(&f.home(), &f.socket(), World::default());
    assert_eq!(f.call("POST", "/api/history/recover", Value::Null)["queued"], true);
    assert_eq!(f.try_call("POST", "/api/history/last/insert", Value::Null).unwrap_err().0, 409, "noch kein Diktat");
    let st = f.get("/api/status");
    assert_eq!((&st["daemon"], &st["state"], &st["engineReady"]), (&json!(true), &json!("idle"), &json!(true)));
    s.stop();
}

/// Nicht Verstandenes lässt sich löschen, aber nie, während der Dienst nachholt oder nicht sagt, ob er es tut
#[test]
fn a_dictation_that_was_not_understood_is_deletable_unless_the_service_is_recovering() {
    let f = Fix::new();
    let wav = recordings(&f.home()).join("rec-1.wav");
    f.write("rec-1.raw.txt", "Спасибо за внимание");
    fs::write(&wav, tell_core::wav::header(0, 16_000, 1)).unwrap();
    assert_eq!(f.get("/api/history")["items"][0]["notUnderstood"], true);

    fs::create_dir_all(f.socket().parent().unwrap()).unwrap();
    let listener = std::os::unix::net::UnixListener::bind(f.socket()).unwrap();
    let answers = [json!({"ok": true, "state": "idle", "recovering": 1}), json!({"ok": false, "error": {"code": "busy", "message": "Zu viele Verbindungen zu Tell"}})];
    let service = std::thread::spawn(move || {
        for answer in answers {
            let (stream, _) = listener.accept().unwrap();
            let _ = BufReader::new(&stream).read_line(&mut String::new());
            writeln!(&stream, "{answer}").unwrap();
        }
    });
    for code in [409, 503] {
        assert_eq!(f.try_call("DELETE", "/api/history/rec-1", Value::Null).unwrap_err().0, code);
        assert!(wav.exists());
    }
    service.join().unwrap();
    // Dienst beendet: niemand wandelt um
    f.call("DELETE", "/api/history/rec-1", Value::Null);
    assert!(!wav.exists() && f.get("/api/history")["items"] == json!([]));
}

fn on_disk(dir: &Path, needle: &str) -> bool {
    fs::read_dir(dir).into_iter().flatten().flatten().any(|e| {
        let p = e.path();
        if p.is_dir() { on_disk(&p, needle) } else { fs::read(&p).is_ok_and(|b| String::from_utf8_lossy(&b).contains(needle)) }
    })
}

#[derive(Clone, Debug, PartialEq)]
struct Card {
    text: String,
    detail: &'static str,
    incognito: bool,
}

#[test]
fn mbt_the_rescue_card_follows_the_service_across_random_runs() {
    std::thread::scope(|scope| {
        for seed in 1..=8u64 {
            scope.spawn(move || rescue_run(seed));
        }
    });
}

fn rescue_run(seed: u64) {
    let f = Fix::new();
    let world = World::default();
    let mut service = Some(Service::start(&f.home(), &f.socket(), world.clone()));
    // Modell
    let (mut card, mut pasted, mut latest) = (None::<Card>, Vec::<String>::new(), None::<String>);
    // Jede je gezeigte Karte: „×“ und „Einfügen“ können einer gelten, die längst ersetzt ist
    let mut shown_ids = Vec::<String>::new();
    let mut rng = Rng::new(seed);
    for step in 0..50 {
        let ev = rng.below(12);
        let at = format!("Seed {seed}, Schritt {step}, Ereignis {ev}");
        match (ev, &service) {
            // Diktat: 0 und 1 kommen an, 2 und 3 nicht, 4 Inkognito und nicht angekommen
            (0..=4, Some(s)) => {
                let text = format!("Text {seed} {step}");
                let (paste, detail) = match ev {
                    0 | 1 => (PASTE_OK, ""),
                    2 | 4 => (PASTE_REFUSED, "Nicht eingefügt"),
                    _ => (PASTE_FOCUS_GONE, "Fenster gewechselt"),
                };
                f.call("POST", "/api/config", json!({"incognito": ev == 4}));
                world.paste.store(paste, SeqCst);
                let v = s.dictate(&text);
                assert_eq!(v["ok"] == true, paste == PASTE_OK, "{at}: {v}");
                // Jeder Beginn vergisst einen Inkognito-Text
                card.take_if(|c| c.incognito);
                if paste == PASTE_OK {
                    pasted.push(text.clone());
                } else {
                    card = Some(Card { text: text.clone(), detail, incognito: ev == 4 });
                }
                if ev == 4 {
                    assert!(!on_disk(&f.home(), &text), "I3: {at}");
                } else {
                    // Die Reihenfolge im Verlauf hat Sekunden-Auflösung: das jüngste Diktat nennt der Speicher selbst
                    latest = tell_core::recorder::RecordingStore::new(recordings(&f.home())).dictation_text(None).map(|t| t.2);
                }
            }
            (5 | 6, Some(_)) => {
                let works = ev == 5;
                world.paste.store(if works { PASTE_OK } else { PASTE_REFUSED }, SeqCst);
                let want = card.as_ref().map(|c| c.text.clone()).or(latest.clone());
                let got = f.try_call("POST", "/api/history/last/insert", Value::Null);
                match (want, works) {
                    (Some(text), true) => {
                        assert_eq!(got.unwrap()["inserted"], if card.is_some() { "rescue" } else { "latest" }, "I2: {at}");
                        pasted.push(text);
                        card = None;
                    }
                    _ => assert_eq!(got.unwrap_err().0, 409, "I2: {at}"),
                }
            }
            (7, _) => {
                let had = card.take().is_some();
                let id = if had { shown_ids.last().unwrap().as_str() } else { "0-" };
                assert_eq!(f.call("POST", "/api/rescue/dismiss", json!({"id": id}))["dismissed"], had, "{at}");
            }
            (10 | 11, _) => {
                let old = shown_ids.len() - usize::from(card.is_some());
                if old > 0 {
                    let id = shown_ids[rng.below(old)].clone();
                    world.paste.store(PASTE_OK, SeqCst);
                    let dismissed = f.try_call("POST", "/api/rescue/dismiss", json!({"id": id}));
                    match &card {
                        Some(_) => assert_eq!(dismissed.unwrap_err().0, 409, "I5: {at}"),
                        None => assert_eq!(dismissed.unwrap()["dismissed"], false, "I5: {at}"),
                    }
                    assert_eq!(f.try_call("POST", "/api/history/last/insert", json!({"id": id})).unwrap_err().0, 409, "I5: {at}");
                    // Derselbe Klick, wenn das neue Diktat erst nach der Prüfung des Servers kam
                    if service.is_some() {
                        let at_ms: u64 = id.split('-').next().unwrap().parse().unwrap();
                        let ask = |cmd: &str| request_json(&f.socket(), &json!({"cmd": cmd, "at_ms": at_ms})).unwrap();
                        assert_eq!(ask("rescue_dismiss")["dismissed"], false, "I5: {at}");
                        assert_eq!(ask("insert_last")["error"]["code"], "rescue_changed", "I5: {at}");
                    }
                }
            }
            (8, _) => match &card {
                Some(c) => {
                    f.call("POST", "/api/rescue/copy", Value::Null);
                    assert_eq!(f.copied.lock().unwrap().last(), Some(&c.text), "{at}");
                }
                None => assert_eq!(f.try_call("POST", "/api/rescue/copy", Value::Null).unwrap_err().0, 404, "{at}"),
            },
            (9, Some(_)) => {
                service.take().unwrap().stop();
                card = None;
            }
            (9, None) => service = Some(Service::start(&f.home(), &f.socket(), world.clone())),
            (_, None) => {
                assert_eq!(f.try_call("POST", "/api/history/last/insert", Value::Null).unwrap_err().0, 503, "I4: {at}");
            }
            _ => unreachable!(),
        }
        let shown = f.get("/api/rescue")["rescue"].clone();
        if let Some(id) = shown["cardId"].as_str().filter(|id| shown_ids.last().map(String::as_str) != Some(id)) {
            assert!(!shown_ids.iter().any(|old| old == id), "I6: {at}: {id}");
            shown_ids.push(id.into());
        }
        let shown = (!shown.is_null()).then(|| (shown["text"].as_str().unwrap().to_string(), shown["detail"].as_str().unwrap().to_string(), shown["id"] == ""));
        assert_eq!(shown, card.as_ref().map(|c| (c.text.clone(), c.detail.to_string(), c.incognito)), "I1: {at}");
        assert_eq!(*world.pasted.lock().unwrap(), pasted, "I2: {at}");
        if let (Some(s), Some(c)) = (&service, &card) {
            assert!(!s.ask("status").to_string().contains(&c.text), "der Text steht nie im Zustand: {at}");
        }
    }
    if let Some(s) = service {
        s.stop();
    }
}

/// Karte A angezeigt → neues Inkognito-Diktat B → „×“ und „Einfügen“ für A kommen an → B bleibt unversehrt.
/// B steht nur im Arbeitsspeicher: wäre er mit verworfen, wäre er für immer weg.
#[test]
fn a_late_click_on_card_a_never_loses_the_incognito_text_of_card_b() {
    let f = Fix::new();
    let world = World::default();
    let s = Service::start(&f.home(), &f.socket(), world.clone());
    f.call("POST", "/api/config", json!({"incognito": true}));
    world.paste.store(PASTE_REFUSED, SeqCst);
    let card = |text: &str| {
        assert_eq!(s.dictate(text)["ok"], false);
        let card = f.get("/api/rescue")["rescue"].clone();
        assert_eq!((&card["text"], &card["id"]), (&json!(text), &json!("")));
        card["cardId"].as_str().unwrap().to_string()
    };
    let a = card("Text A");
    // Die Oberfläche zeigt noch A, der Dienst hat schon B
    assert_eq!(s.dictate("Text B")["ok"], false);
    world.paste.store(PASTE_OK, SeqCst);
    for path in ["/api/rescue/dismiss", "/api/rescue/copy", "/api/history/last/insert"] {
        assert_eq!(f.try_call("POST", path, json!({"id": a})).unwrap_err().0, 409, "{path}");
        assert_eq!(f.get("/api/rescue")["rescue"]["text"], "Text B", "{path}");
    }
    assert!(world.pasted.lock().unwrap().is_empty());
    assert!(f.copied.lock().unwrap().is_empty(), "überholtes Kopieren kopiert keinen veralteten Text A");
    // B selbst lässt sich danach ganz normal einfügen
    let b = f.get("/api/rescue")["rescue"]["cardId"].clone();
    assert_eq!(f.call("POST", "/api/history/last/insert", json!({"id": b}))["inserted"], "rescue");
    assert_eq!(*world.pasted.lock().unwrap(), ["Text B"]);
    assert_eq!(f.get("/api/rescue")["rescue"], Value::Null);
    s.stop();
}

/// `busy` (zu viele Verbindungen) sagt nichts über die Karte: sie bleibt stehen, erst ein ausdrückliches „keine“ nimmt sie weg
#[test]
fn a_busy_service_does_not_take_the_card_away() {
    let f = Fix::new();
    fs::create_dir_all(f.socket().parent().unwrap()).unwrap();
    let listener = std::os::unix::net::UnixListener::bind(f.socket()).unwrap();
    let busy = json!({"ok": false, "error": {"code": "busy", "message": "Zu viele Verbindungen zu Tell"}});
    let answers = [json!({"ok": true, "rescue": {"id": "", "text": "Noch da", "cause": "not_delivered", "at_ms": 7}}), busy.clone(), busy, json!({"ok": true, "rescue": null})];
    let service = std::thread::spawn(move || {
        for answer in answers {
            let (stream, _) = listener.accept().unwrap();
            let _ = BufReader::new(&stream).read_line(&mut String::new());
            writeln!(&stream, "{answer}").unwrap();
        }
    });
    for want in [json!("Noch da"), json!("Noch da"), json!("Noch da"), Value::Null] {
        assert_eq!(f.get("/api/rescue")["rescue"]["text"], want);
    }
    service.join().unwrap();
}

/// Ein Dienst, der die Verbindung annimmt und schweigt, hält weder Verlauf noch Karte auf und erfindet keinen Zustand
#[test]
fn a_hanging_service_neither_blocks_the_history_nor_fakes_a_state() {
    let f = Fix::new();
    f.write("rec-1.txt", "Bleibt lesbar");
    fs::create_dir_all(f.socket().parent().unwrap()).unwrap();
    let _silent = std::os::unix::net::UnixListener::bind(f.socket()).unwrap();
    let start = std::time::Instant::now();
    assert_eq!(f.get("/api/history")["items"][0]["text"], "Bleibt lesbar");
    assert_eq!(f.get("/api/status")["daemon"], false);
    assert!(start.elapsed() < std::time::Duration::from_secs(10));
}
