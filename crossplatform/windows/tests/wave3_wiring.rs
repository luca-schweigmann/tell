//! Wave 3 verdrahtet: echte HTTP-Anfragen gegen den Loopback-Server für Strg+K-Suche, App-Icons, MCP-Freigaben,
//! Meeting-Notizen, Synthese, To-dos, Call-Hinweis, `theme` und Maustasten. Headless: keine Fenster, kein Netz.

use serde_json::{json, Value};
use std::{
    fs,
    io::{Read, Write},
    net::TcpStream,
    path::Path,
    sync::Arc,
};
use tell_core::home::Paths;
use tell_win::{
    app_icons::AppIconCache,
    calls::{CallWatcher, WindowInfo},
    extensions::{ActiveMeetingHandle, MeetingLauncher, MeetingsExtension},
    mcp::McpAccess,
    meetings::{Meeting, MeetingPrivacy, MeetingSegment, MeetingSession, MeetingStore, Speaker},
    server::{App, Extensions, Platform, Server},
};

struct Fake;
impl Platform for Fake {}

// MARK: Laufendes Meeting ohne Audio-Hardware

struct FakeActive {
    session: Option<MeetingSession>,
    barrier: Option<Arc<std::sync::Barrier>>,
    id: String,
    started: f64,
    privacy: MeetingPrivacy,
}
impl ActiveMeetingHandle for FakeActive {
    fn id(&self) -> &str {
        &self.id
    }
    fn title(&self) -> &str {
        "Live"
    }
    fn started(&self) -> f64 {
        self.started
    }
    fn privacy(&self) -> MeetingPrivacy {
        self.privacy
    }
    fn levels(&self) -> (f32, f32, Option<String>) {
        (0.1, 0.2, None)
    }
    fn mark(&mut self, text: String) -> Result<(), String> {
        self.session.as_mut().unwrap().mark(1., text).map_err(|e| e.to_string())
    }
    fn write_note(&mut self, note_id: &str, text: &str, anchor_sec: f64) -> Result<(), String> {
        let id = Some(note_id).filter(|n| !n.is_empty());
        self.session
            .as_mut()
            .unwrap()
            .write_note(id, text, anchor_sec)
            .map(|_| ())
            .map_err(|e| e.to_string())
    }
    fn stop(mut self: Box<Self>) -> Result<(Meeting, Option<String>), String> {
        if let Some(b) = self.barrier.take() {
            b.wait();
            b.wait();
        }
        let m = self.session.take().unwrap().finish(None).map_err(|e| e.to_string())?;
        Ok((m, None))
    }
}

struct FakeLauncher;
impl MeetingLauncher for FakeLauncher {
    fn start(&self, session: MeetingSession) -> Result<Box<dyn ActiveMeetingHandle>, String> {
        let m = session.meeting();
        let (id, started, privacy) = (m.id.clone(), m.started, m.privacy);
        Ok(Box::new(FakeActive {
            session: Some(session),
            barrier: None,
            id,
            started,
            privacy,
        }))
    }
}

// MARK: HTTP

struct Client {
    authority: String,
    token: String,
}

struct Reply {
    status: u16,
    content_type: String,
    body: Vec<u8>,
}
impl Reply {
    fn json(&self) -> Value {
        serde_json::from_slice(&self.body).unwrap_or_else(|_| panic!("kein JSON: {}", String::from_utf8_lossy(&self.body)))
    }
}

impl Client {
    fn start(app: App) -> Self {
        let server = Server::start(app).unwrap();
        let authority = server.url.strip_prefix("http://").unwrap().to_string();
        let mut c = Self { authority, token: String::new() };
        let root = String::from_utf8(c.raw("GET", &server.ui_path, None, false).body).unwrap();
        c.token = root
            .split("name=\"tell-token\" content=\"")
            .nth(1)
            .unwrap()
            .split('"')
            .next()
            .unwrap()
            .to_string();
        assert_eq!(c.token.len(), 64);
        c
    }

    fn raw(&self, method: &str, path: &str, body: Option<&Value>, auth: bool) -> Reply {
        let mut s = TcpStream::connect(&self.authority).unwrap();
        let body = body.map(|b| b.to_string()).unwrap_or_default();
        let token = if auth && path.starts_with("/v1/") {
            format!("Authorization: Bearer {}\r\n", "a".repeat(64))
        } else if auth { format!("X-Tell-Token: {}\r\n", self.token) } else { String::new() };
        write!(
            s,
            "{method} {path} HTTP/1.1\r\nHost: {}\r\n{token}Content-Type: application/json\r\nContent-Length: {}\r\n\r\n{body}",
            self.authority,
            body.len()
        )
        .unwrap();
        let mut buf = Vec::new();
        s.read_to_end(&mut buf).unwrap();
        let split = buf.windows(4).position(|w| w == b"\r\n\r\n").unwrap() + 4;
        let head = String::from_utf8_lossy(&buf[..split]).to_string();
        let status = head[9..12].parse().unwrap();
        let content_type = head
            .lines()
            .find_map(|l| l.strip_prefix("Content-Type: "))
            .unwrap_or("")
            .to_string();
        Reply {
            status,
            content_type,
            body: buf[split..].to_vec(),
        }
    }

    fn call(&self, method: &str, path: &str, body: Option<Value>) -> Reply {
        self.raw(method, path, body.as_ref(), true)
    }

    fn ok(&self, method: &str, path: &str, body: Option<Value>) -> Value {
        let r = self.call(method, path, body);
        assert_eq!(r.status, 200, "{method} {path}: {}", String::from_utf8_lossy(&r.body));
        r.json()
    }
}

fn app_with_meetings(home: &Path) -> (App, Arc<MeetingsExtension>) {
    let meetings = Arc::new(MeetingsExtension::new(home, Arc::new(FakeLauncher)));
    let ext = Extensions {
        meetings: Some(meetings.clone()),
        ..Extensions::default()
    };
    (App::new(home, Arc::new(Fake), ext), meetings)
}

fn finished_meeting(privacy: MeetingPrivacy, title: &str) -> Meeting {
    let seg = |ts: f64, speaker, text: &str| MeetingSegment::new(ts, ts + 12., speaker, text.into());
    let mut m = Meeting::new(privacy, 1_700_000_000.);
    m.title = title.into();
    m.finished = true;
    m.duration_sec = 600.;
    m.segments = vec![
        seg(5., Speaker::Gegenüber, "Willkommen, heute geht es um den Relaunch der Webseite und das Budget."),
        seg(40., Speaker::Gegenüber, "Das Budget für den Relaunch liegt bei 12.000 Euro. Wir haben beschlossen, im März live zu gehen."),
        seg(70., Speaker::Du, "Ich kümmere mich um das Angebot der Agentur bis Freitag."),
        seg(300., Speaker::Gegenüber, "Ein anderes Thema: die Newsletter-Anmeldung funktioniert auf Mobilgeräten nicht zuverlässig und verliert Kontakte."),
    ];
    m
}

// MARK: Tests

#[test]
fn search_route_decodes_umlauts_percent20_and_plus() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = Paths::new(tmp.path()).recordings();
    fs::create_dir_all(&dir).unwrap();
    fs::write(dir.join("rec-0001.txt"), "Notizen zum Café-Termin mit René am Donnerstag.").unwrap();
    fs::write(dir.join("rec-0002.txt"), "Einkaufsliste Milch und Brot.").unwrap();
    let c = Client::start(App::new(tmp.path(), Arc::new(Fake), Extensions::default()));

    for path in [
        "/api/search?q=caf%C3%A9+ren%C3%A9",
        "/api/search?q=Caf%C3%A9%20Ren%C3%A9",
        "/api/search?q=cafe%20rene",
    ] {
        let v = c.ok("GET", path, None);
        assert_eq!(v["ok"], true);
        let hits = v["history"].as_array().unwrap();
        assert_eq!(hits.len(), 1, "{path}: {v}");
        assert!(hits[0]["text"].as_str().unwrap().contains("René"));
        assert!(v["meetings"].is_array() && v["words"].is_array());
    }
    assert_eq!(c.ok("GET", "/api/search?q=caf%C3%A9", None)["query"], "café");
    assert_eq!(c.ok("GET", "/api/search?q=", None)["history"], json!([]));
    assert_eq!(c.call("GET", "/api/search?q=%ZZ", None).status, 400);
    assert_eq!(c.call("GET", "/api/search?q=%C3", None).status, 400);
    // ohne Token kein Zugriff
    assert_eq!(c.raw("GET", "/api/search?q=cafe", None, false).status, 401);
}

#[test]
fn history_carries_app_and_icon_key_and_icons_route_serves_png() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = Paths::new(tmp.path()).recordings();
    fs::create_dir_all(&dir).unwrap();
    fs::write(dir.join("rec-0001.txt"), "Hallo Team").unwrap();
    fs::write(
        dir.join("rec-0001.meta.json"),
        json!({"app": "Slack", "exe": "C:\\Users\\L\\AppData\\Local\\slack\\slack.exe"}).to_string(),
    )
    .unwrap();
    fs::write(dir.join("rec-0002.txt"), "Code ohne Icon").unwrap();
    fs::write(dir.join("rec-0002.meta.json"), json!({"app": "Code", "exe": "C:\\VS Code\\Code.exe"}).to_string()).unwrap();
    fs::write(dir.join("rec-0003.txt"), "ohne App").unwrap();
    let icons = AppIconCache::new(tmp.path());
    icons.put_rgba("slack", 2, 2, &[255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 255, 255, 255, 255]).unwrap();

    let c = Client::start(App::new(tmp.path(), Arc::new(Fake), Extensions::default()));
    let items = c.ok("GET", "/api/history", None)["items"].as_array().unwrap().clone();
    let by_id = |id: &str| items.iter().find(|i| i["id"] == id).unwrap().clone();
    assert_eq!(by_id("rec-0001")["app"], "Slack");
    assert_eq!(by_id("rec-0001")["iconKey"], "slack");
    assert_eq!(by_id("rec-0002")["app"], "Code");
    assert!(by_id("rec-0002").get("iconKey").is_none(), "kein Icon im Cache, kein Schlüssel");
    assert!(by_id("rec-0003").get("app").is_none());

    // Header-Token
    let png = c.call("GET", "/api/icons/slack", None);
    assert_eq!(png.status, 200);
    assert_eq!(png.content_type, "image/png");
    assert!(png.body.starts_with(b"\x89PNG\r\n\x1a\n"));
    // ?token= für <img src>
    let via_query = c.raw("GET", &format!("/api/icons/slack?token={}", c.token), None, false);
    assert_eq!(via_query.status, 200);
    assert_eq!(via_query.body, png.body);
    assert_eq!(c.raw("GET", "/api/icons/slack?token=falsch", None, false).status, 401);
    assert_eq!(c.raw("GET", "/api/icons/slack", None, false).status, 401);
    // unbekannt oder Ausbruchsversuch: 404, nie eine Datei außerhalb des Cache
    assert_eq!(c.call("GET", "/api/icons/code", None).status, 404);
    assert_eq!(c.call("GET", "/api/icons/..%2F..%2Fconfig", None).status, 404);
    assert_eq!(c.call("GET", "/api/icons/../../config.toml", None).status, 404);
    assert_eq!(c.call("GET", "/api/icons/con", None).status, 404);

    // Löschen nimmt die App-Angabe mit
    c.ok("DELETE", "/api/history/rec-0001", None);
    assert!(!dir.join("rec-0001.meta.json").exists());
}

#[test]
fn word_correction_route_updates_history_text_and_glossary_and_survives_auto_learn_off() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = Paths::new(tmp.path()).recordings();
    fs::create_dir_all(&dir).unwrap();
    fs::write(dir.join("rec-0001.txt"), "Hallo Moritz, wie geht es dir?").unwrap();
    fs::write(dir.join("rec-0001.raw.txt"), "hallo moritz wie geht es dir").unwrap();
    let c = Client::start(App::new(tmp.path(), Arc::new(Fake), Extensions::default()));

    let v = c.ok(
        "POST",
        "/api/history/rec-0001/text",
        Some(json!({"text": "Hallo Mauritz, wie geht es dir?"})),
    );
    assert_eq!(v["ok"], true);
    assert_eq!(fs::read_to_string(dir.join("rec-0001.txt")).unwrap(), "Hallo Mauritz, wie geht es dir?");
    let items = c.ok("GET", "/api/history", None)["items"].as_array().unwrap().clone();
    assert_eq!(items[0]["text"], "Hallo Mauritz, wie geht es dir?");
    assert_eq!(c.call("POST", "/api/history/rec-0001/text", Some(json!({"text": " "}))).status, 400);
    assert_eq!(c.call("POST", "/api/history/rec-0404/text", Some(json!({"text": "Text"}))).status, 404);
    assert_eq!(c.call("POST", "/api/history/../text", Some(json!({"text": "Text"}))).status, 400);

    // „Korrigieren und merken“ über den bestehenden Glossar-Endpunkt
    c.ok("POST", "/api/glossary", Some(json!({"heard": "Moritz", "fixed": "Mauritz"})));
    let g = c.ok("GET", "/api/glossary", None);
    assert!(g["terms"].as_array().unwrap().iter().any(|t| t["term"] == "Mauritz" && t["aliases"] == json!(["moritz"])));

    // Lernen aus, Gelerntes bleibt sichtbar und löschbar
    assert_eq!(c.ok("POST", "/api/config", Some(json!({"autoLearn": false})))["autoLearn"], false);
    let removed = c.ok("DELETE", "/api/glossary", Some(json!({"heard": "moritz"})));
    assert!(removed["terms"].as_array().unwrap().iter().any(|t| t["term"] == "Mauritz" && t["aliases"] == json!([])));
}

#[test]
fn shared_ui_copy_and_word_correction_wiring_on_windows() {
    let html = tell_desktop::INDEX_HTML;
    for needle in [
        "Wie schreibt man das Wort?",
        "Korrigieren und merken",
        "Nur diesmal ändern",
        "Auf diesem Gerät eingerichtet",
        "Weiteres Gerät koppeln",
        "Gerät hinzufügen",
        "Dein erstes Diktat.",
        "Noch keine Meetings",
        "Wie heißt jemand, den du oft erwähnst?",
        "Ein Wort für einen ganzen Text.",
        "Was hast du gesagt?",
        "/api/history/${encodeURIComponent(it.id)}/text",
    ] {
        assert!(html.contains(needle), "Oberfläche fehlt: {needle}");
    }
    assert!(!html.contains("Geräte verbunden"));
    assert!(!html.contains("Supabase") && !html.contains("Figma"));
}

#[test]
fn xplat_video_qa_polish_wiring() {
    let html = tell_desktop::INDEX_HTML;

    // P1: Wortkorrektur-Dialog breit genug, Footer darf umbrechen
    assert!(html.contains(".corr-dialog{width:min(520px,calc(100vw - 40px))}"));
    assert!(html.contains(".dlg-f{display:flex;justify-content:flex-end;align-items:center;gap:8px;padding:16px 20px 18px;flex-wrap:wrap}"));

    // P2: Stimmband auch im Meeting-Zweig der Statusanzeige
    let meet_start = html.find("else if (st.meetingActive) {").expect("meetingActive-Zweig fehlt");
    let meet_end = html[meet_start..].find("else if (!st.engineReady").expect("Ende des meetingActive-Zweigs fehlt");
    let meet_branch = &html[meet_start..meet_start + meet_end];
    assert!(
        meet_branch.contains("mark = el(\"span\", { class: \"voice-band\", \"aria-hidden\": \"true\" }, el(\"i\"), el(\"i\"), el(\"i\"), el(\"i\"));"),
        "voice-band fehlt im meetingActive-Zweig: {meet_branch}"
    );

    // P2: just-fixed markiert Einzel- und Mehrwort-Korrekturen und pulst sichtbar (550ms, reduced-motion-Fallback)
    assert!(html.contains("function markFixedWords(corrected, markFixed)"));
    assert!(html.contains("if (parts.length <= 1)"));
    assert!(html.contains("if (!parts.every(p => wordsInText.has(p))) return;"));
    assert!(html.contains("if (markFixed) markFixedWords(it.text, markFixed);"));
    // Vermilion bleibt fürs Aufnehmen: die Korrektur pulst in der neutralen Auswahltönung
    assert!(html.contains(".h-text .hit-word.just-fixed{background:var(--select-bg);"));
    assert!(html.contains("animation:wordFixed .55s var(--ease)"));
    assert!(html.contains("@keyframes wordFixed{0%{background:var(--select-bg);"));
    let red = html.lines().filter(|l| l.contains("hit-word") || l.contains("@keyframes wordFixed")).find(|l| l.contains("rgba(214,58,36") || l.contains("--signal"));
    assert!(red.is_none(), "Vermilion im Verlauf: {red:?}");
    assert!(html.contains(".voice-band i,.proc-arrow,.h-text .hit-word.just-fixed{animation:none!important}"));
}

#[test]
fn mcp_access_route_shares_standard_and_rejects_local_meetings() {
    let tmp = tempfile::tempdir().unwrap();
    let store = MeetingStore::new(tmp.path());
    let standard = finished_meeting(MeetingPrivacy::Standard, "Relaunch");
    let local = finished_meeting(MeetingPrivacy::Local, "Kunde Meier");
    store.save(&standard).unwrap();
    store.save(&local).unwrap();
    let (app, _) = app_with_meetings(tmp.path());
    let c = Client::start(app);

    let a = c.ok("GET", "/api/mcp/access", None);
    assert_eq!(a["ok"], true);
    assert_eq!(a["dictationsShared"], false);
    assert_eq!(a["sharedMeetings"], json!([]));
    assert!(a["mcpCommand"].as_str().unwrap().ends_with(" mcp"));

    let a = c.ok("POST", "/api/mcp/access", Some(json!({"dictationsShared": true, "shareMeetingId": standard.id})));
    assert_eq!(a["dictationsShared"], true);
    assert_eq!(a["sharedMeetings"], json!([standard.id]));
    let on_disk = McpAccess::load(tmp.path());
    assert!(on_disk.dictations && on_disk.shared_meetings == [standard.id.clone()]);
    assert_eq!(
        c.ok("GET", &format!("/api/meetings/{}", standard.id), None)["meeting"]["sharedWithMcp"],
        true
    );

    // POINT/Kunde (lokal) bleibt lokal: 403, nichts geschrieben, auch nicht die Diktat-Freigabe derselben Anfrage
    let denied = c.call("POST", "/api/mcp/access", Some(json!({"dictationsShared": false, "shareMeetingId": local.id})));
    assert_eq!(denied.status, 403);
    assert_eq!(McpAccess::load(tmp.path()).shared_meetings, [standard.id.clone()]);
    assert!(McpAccess::load(tmp.path()).dictations);
    assert_eq!(c.ok("GET", &format!("/api/meetings/{}", local.id), None)["meeting"]["sharedWithMcp"], false);

    assert_eq!(c.call("POST", "/api/mcp/access", Some(json!({"shareMeetingId": "gibt-es-nicht"}))).status, 404);
    assert_eq!(c.call("POST", "/api/mcp/access", Some(json!({"dictationsShared": "ja"}))).status, 400);
    assert_eq!(c.call("POST", "/api/mcp/access", Some(json!({"unbekannt": 1}))).status, 400);

    let a = c.ok("POST", "/api/mcp/access", Some(json!({"revokeMeetingId": standard.id, "dictationsShared": false})));
    assert_eq!(a["sharedMeetings"], json!([]));
    assert_eq!(a["dictationsShared"], false);
    assert_eq!(
        c.ok("GET", &format!("/api/meetings/{}", standard.id), None)["meeting"]["sharedWithMcp"],
        false
    );
}

/// Die vier Bereiche der Seite „KI-Agents“: an öffnet den ganzen Bereich, aus schließt ihn samt Einzelfreigaben, und
/// Lokales, Kunde und Importe bleiben in jeder Stellung draußen. Geprüft auf allen Wegen: MCP, `/v1` und Ressourcen.
#[test]
fn agent_areas_open_and_close_every_path_and_never_reach_local_content() {
    use tell_core::connections::{Connections, Identity, Scope};
    use tell_win::{clips::{encode_png, ClipPrivacy, ClipStore}, mcp::{v1, McpServer}};
    let tmp = tempfile::tempdir().unwrap();
    let home = tmp.path();
    let store = MeetingStore::new(home);
    let (one, two, local) = (
        finished_meeting(MeetingPrivacy::Standard, "Relaunch"),
        finished_meeting(MeetingPrivacy::Standard, "Planung"),
        finished_meeting(MeetingPrivacy::Local, "Kunde Meier"),
    );
    for m in [&one, &two, &local] {
        store.save(m).unwrap();
    }
    let mut import = serde_json::to_value(finished_meeting(MeetingPrivacy::Standard, "Import")).unwrap();
    import["id"] = json!("import-1");
    import["external_source_id"] = json!("kalender-1");
    fs::write(home.join("data/meetings/import-1.json"), import.to_string()).unwrap();
    let clips = ClipStore::new(home);
    let png = encode_png(1, 1, &[0, 0, 0, 255]).unwrap();
    let open = clips.create("Editor".into(), "Kopfzeile".into(), 1., &png).unwrap();
    clips.create("CRM".into(), "Kunde Meier".into(), 2., &png).unwrap();
    let sealed = clips.create("Editor".into(), "lokal".into(), 3., &png).unwrap();
    clips.set_privacy(&sealed.id, ClipPrivacy::Local).unwrap();
    tell_core::glossary::GlossaryStore::new(Paths::new(home).glossary()).add_term("Relaunch");

    let (app, _) = app_with_meetings(home);
    let c = Client::start(app);
    let who = Identity { token_id: "t".into(), agent_id: None, scopes: Scope::ALL.into_iter().collect() };
    let tool = |name: &str| {
        let r = McpServer::new(home).handle_message(&json!({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":name,"arguments":{}}})).unwrap();
        r["result"]["structuredContent"].clone()
    };
    let meetings = || {
        let ids = |v: &Value| { let mut i: Vec<String> = v.as_array().unwrap().iter().map(|m| m["id"].as_str().unwrap().to_string()).collect(); i.sort(); i };
        let mcp = ids(&tool("tell_list_meetings")["meetings"]);
        let mut core = Connections::new(home).shared_ids();
        core.sort();
        assert_eq!(mcp, core, "MCP und /v1 sehen dasselbe");
        assert_eq!(Connections::new(home).resources()["resources"].as_array().unwrap().len(), 1 + 2 * mcp.len(), "Liste plus Notiz und Transkript je Meeting");
        mcp
    };
    let clip_ids = || {
        let mcp = tool("tell_list_clips");
        assert_eq!(mcp, v1(home, "1", &who, "GET", "/v1/clips", &Value::Null).unwrap());
        mcp["clips"].as_array().unwrap().iter().map(|x| x["id"].as_str().unwrap().to_string()).collect::<Vec<_>>()
    };
    let words = || v1(home, "1", &who, "GET", "/v1/vocabulary", &Value::Null).unwrap()["terms"].as_array().unwrap().len();
    let sorted = |ids: &[&str]| { let mut v: Vec<String> = ids.iter().map(|s| s.to_string()).collect(); v.sort(); v };
    let set = |body: Value| c.ok("POST", "/api/mcp/access", Some(body));

    // Stand von vor den Bereichen: nichts freigegeben, Wörter lesbar
    let a = c.ok("GET", "/api/mcp/access", None);
    assert_eq!((&a["meetings"], &a["clips"], &a["words"], &a["locked"]), (&json!("off"), &json!("off"), &json!("on"), &json!(false)));
    assert_eq!((meetings(), clip_ids(), words()), (vec![], vec![], 1));

    // Eine Einzelfreigabe bleibt eine
    assert_eq!(set(json!({"shareMeetingId": one.id}))["meetings"], "selected");
    assert_eq!(meetings(), sorted(&[&one.id]));

    // An: alles im Bereich, aber nie Lokales, nie Kunde, kein Import ohne eigene Freigabe
    let a = set(json!({"meetings": true, "clips": true}));
    assert_eq!((&a["meetings"], &a["clips"]), (&json!("on"), &json!("on")));
    assert_eq!(meetings(), sorted(&[&one.id, &two.id]));
    assert_eq!(clip_ids(), [open.id.clone()]);
    let shared = |id: &str| c.ok("GET", &format!("/api/meetings/{id}"), None)["meeting"]["sharedWithMcp"].clone();
    assert_eq!((shared(&two.id), shared(&local.id)), (json!(true), json!(false)));
    // Einzeln zurücknehmen und wieder freigeben geht auch bei offenem Bereich
    set(json!({"revokeMeetingId": two.id}));
    assert_eq!((meetings(), shared(&two.id)), (sorted(&[&one.id]), json!(false)));
    set(json!({"shareMeetingId": two.id}));
    set(json!({"shareMeetingId": "import-1"}));
    assert_eq!(meetings(), sorted(&[&one.id, &two.id, "import-1"]));

    // Aus: zu auf allen Wegen, auch die Einzelfreigaben sind beendet
    let a = set(json!({"meetings": false, "clips": false, "words": false}));
    assert_eq!((&a["meetings"], &a["clips"], &a["words"], &a["sharedMeetings"]), (&json!("off"), &json!("off"), &json!("off"), &json!([])));
    assert_eq!((meetings(), clip_ids(), words()), (vec![], vec![], 0));
    assert_eq!(tool("tell_list_snippets")["enabled"], false);
    // Danach öffnet eine Einzelfreigabe nur dieses eine Meeting
    set(json!({"shareMeetingId": two.id}));
    assert_eq!(meetings(), sorted(&[&two.id]));

    // Unbekannter oder kaputter Bereich: alles zu
    for broken in [r#"{"areas":{"meetings":"alles"},"sharedMeetings":["X"]}"#, r#"{"areas":true}"#, "{kaputt"] {
        fs::write(McpAccess::path(home), broken.replace('X', &one.id)).unwrap();
        assert_eq!((meetings(), tool("tell_list_clips")["count"].clone()), (vec![], json!(0)), "{broken}");
        assert_eq!(tool("tell_list_glossary")["enabled"], false, "{broken}");
    }
    assert_eq!(c.call("POST", "/api/mcp/access", Some(json!({"words": "on"}))).status, 400);
}

#[test]
fn meeting_notes_live_and_finished_synthesis_and_todos_over_http() {
    let tmp = tempfile::tempdir().unwrap();
    let (app, _) = app_with_meetings(tmp.path());
    let c = Client::start(app);

    // Live: Notiz läuft über die Sitzung (sonst überschriebe sie die Änderung beim Beenden)
    let started = c.ok("POST", "/api/meetings/start", Some(json!({"privacy": "standard", "mode": "audio", "consent": {"confirmed": true, "by": "verbal"}, "title": "Relaunch"})));
    let live = started["active"]["id"].as_str().unwrap().to_string();
    let m = c.ok("PUT", &format!("/api/meetings/{live}/notes"), Some(json!({"noteId": "n1", "text": "Budget Relaunch", "anchorSec": 55.0})))["meeting"].clone();
    assert_eq!(m["notes"], json!([{"id": "n1", "noteId": "n1", "text": "Budget Relaunch", "anchorSec": 55.0}]));
    // Bearbeiten ändert den Text, nie den Anker
    let m = c.ok("PUT", &format!("/api/meetings/{live}/notes"), Some(json!({"noteId": "n1", "text": "Budget Relaunch 12k", "anchorSec": 99.0})))["meeting"].clone();
    assert_eq!(m["notes"][0]["text"], "Budget Relaunch 12k");
    assert_eq!(m["notes"][0]["anchorSec"], 55.0);
    assert_eq!(c.call("POST", &format!("/api/meetings/{live}/synthesize"), None).status, 409);
    assert_eq!(
        c.call("PUT", &format!("/api/meetings/{live}/notes"), Some(json!({"noteId": "n2", "text": "x", "anchorSec": -1}))).status,
        400
    );
    let stopped = c.ok("POST", "/api/meetings/stop", None);
    // Notiz übersteht das Beenden; Synthese läuft automatisch (ohne Transkript bleibt die Notiz unverändert drin)
    assert_eq!(stopped["meeting"]["notes"][0]["text"], "Budget Relaunch 12k");
    let syn = &stopped["meeting"]["synthesis"];
    assert!(syn.is_object(), "{stopped}");
    assert_eq!(syn["enrichedNotes"][0]["noteText"], "Budget Relaunch 12k");
    assert_eq!(stopped["meeting"]["sharedWithMcp"], false);

    // Beendet, mit Transkript: Notizen über den Speicher, dann belegte Synthese
    let store = MeetingStore::new(tmp.path());
    let done = finished_meeting(MeetingPrivacy::Standard, "Relaunch");
    store.save(&done).unwrap();
    let id = done.id.clone();
    c.ok("PUT", &format!("/api/meetings/{id}/notes"), Some(json!({"noteId": "a", "text": "Budget Relaunch", "anchorSec": 55})));
    let m = c.ok("PUT", &format!("/api/meetings/{id}/notes"), Some(json!({"noteId": "b", "text": "todo Angebot Agentur", "anchorSec": 80})))["meeting"].clone();
    assert_eq!(m["notes"].as_array().unwrap().len(), 2);
    assert!(m["synthesis"].is_null());

    let m = c.ok("POST", &format!("/api/meetings/{id}/synthesize"), None)["meeting"].clone();
    let s = &m["synthesis"];
    assert_eq!(s["source"], "local");
    assert!(s["titleSuggestion"].is_string());
    assert_eq!(s["omittedUnverifiedCount"], 0);
    assert_eq!(s["enrichedNotes"][0]["noteText"], "Budget Relaunch");
    assert_eq!(s["enrichedNotes"][0]["anchorSec"], 55.0);
    let addition = &s["enrichedNotes"][0]["additions"][0];
    assert!(matches!(addition["kind"].as_str(), Some("detail" | "decision")), "{addition}");
    let ev = &addition["evidence"][0];
    for k in ["segmentIndex", "tsSec", "speaker", "quote"] {
        assert!(!ev[k].is_null(), "Beleg ohne {k}: {ev}");
    }
    let quote = ev["quote"].as_str().unwrap();
    let seg = ev["segmentIndex"].as_u64().unwrap() as usize;
    assert!(done.segments[seg].text.contains(quote), "Zitat wörtlich aus dem Segment");
    let todos = s["todos"].as_array().unwrap();
    assert!(!todos.is_empty(), "{s}");
    assert!(todos.iter().all(|t| t["done"] == false && t.get("owner").is_some() && t.get("evidence").is_some()));
    assert!(s["missedPoints"].is_array());
    for p in s["missedPoints"].as_array().unwrap() {
        assert!(p["heading"].is_string() && p["excerpt"].is_string() && p["evidence"]["quote"].is_string());
    }

    // To-do abhaken, erneute Synthese behält das Häkchen
    let m = c.ok("PATCH", &format!("/api/meetings/{id}/todos/0"), Some(json!({"done": true})))["meeting"].clone();
    assert_eq!(m["synthesis"]["todos"][0]["done"], true);
    let m = c.ok("POST", &format!("/api/meetings/{id}/synthesize"), None)["meeting"].clone();
    assert_eq!(m["synthesis"]["todos"][0]["done"], true);
    assert_eq!(c.call("PATCH", &format!("/api/meetings/{id}/todos/999"), Some(json!({"done": true}))).status, 404);
    assert_eq!(c.call("PATCH", &format!("/api/meetings/{id}/todos/x"), Some(json!({"done": true}))).status, 400);
    assert_eq!(c.call("PATCH", &format!("/api/meetings/{id}/todos/0"), Some(json!({}))).status, 400);
    assert_eq!(c.call("PUT", "/api/meetings/gibt-es-nicht/notes", Some(json!({"text": "x"}))).status, 404);
    assert_eq!(c.call("POST", "/api/meetings/gibt-es-nicht/synthesize", None).status, 404);

    // Gelöscht: Agent-Freigabe verschwindet mit
    McpAccess::share_meeting(tmp.path(), &store.get_optional(&id).unwrap().unwrap()).unwrap();
    c.ok("DELETE", &format!("/api/meetings/{id}"), None);
    assert!(McpAccess::load(tmp.path()).shared_meetings.is_empty());
}

#[test]
fn detected_call_appears_debounced_and_hides_during_meeting() {
    let tmp = tempfile::tempdir().unwrap();
    let (app, meetings) = app_with_meetings(tmp.path());
    let c = Client::start(app);
    assert_eq!(c.ok("GET", "/api/meetings", None)["detectedCall"], Value::Null);

    let zoom = vec![
        WindowInfo::new("C:\\Program Files\\Zoom\\bin\\Zoom.exe", "Zoom Meeting"),
        WindowInfo::new("C:\\Windows\\explorer.exe", "Dokumente"),
    ];
    let mut watcher = CallWatcher::default();
    // erst nach zwei gleichen Abfragen (entprellt)
    assert!(meetings.poll_calls(&mut watcher, &zoom).is_none());
    assert_eq!(c.ok("GET", "/api/meetings", None)["detectedCall"], Value::Null);
    assert!(meetings.poll_calls(&mut watcher, &zoom).is_some());
    let call = c.ok("GET", "/api/meetings", None)["detectedCall"].clone();
    assert_eq!(call["appName"], "Zoom");
    assert_eq!(call["provider"], "zoom");
    assert!(call["windowTitle"].as_str().unwrap().contains("Zoom"));
    // Auch der Status trägt den Call: die Oberfläche vergisst ein Ausblenden auf jeder Seite, sobald er endet
    assert_eq!(c.ok("GET", "/api/status", None)["detectedCall"], call);
    // bleibt stehen, solange der Call läuft
    meetings.poll_calls(&mut watcher, &zoom);
    assert_eq!(c.ok("GET", "/api/meetings", None)["detectedCall"]["provider"], "zoom");

    // Meeting startet: Hinweis weg, Erkennung ruht
    c.ok("POST", "/api/meetings/start", Some(json!({"privacy": "standard", "mode": "audio", "consent": {"confirmed": true, "by": "verbal"}})));
    assert_eq!(c.ok("GET", "/api/meetings", None)["detectedCall"], Value::Null);
    assert!(meetings.poll_calls(&mut watcher, &zoom).is_none());
    assert_eq!(c.ok("GET", "/api/meetings", None)["detectedCall"], Value::Null);
    c.ok("POST", "/api/meetings/stop", None);

    // Call endet: Hinweis verschwindet
    meetings.poll_calls(&mut watcher, &zoom);
    meetings.poll_calls(&mut watcher, &zoom);
    assert!(!c.ok("GET", "/api/meetings", None)["detectedCall"].is_null());
    meetings.poll_calls(&mut watcher, &[]);
    assert_eq!(c.ok("GET", "/api/meetings", None)["detectedCall"], Value::Null);
    assert_eq!(c.ok("GET", "/api/status", None)["detectedCall"], Value::Null);
}

#[test]
fn theme_hud_anchor_pill_style_and_mouse_triggers_over_http() {
    let tmp = tempfile::tempdir().unwrap();
    let c = Client::start(App::new(tmp.path(), Arc::new(Fake), Extensions::default()));
    let cfg = c.ok("GET", "/api/config", None);
    assert_eq!(cfg["theme"], "system");
    for theme in ["dark", "light", "system"] {
        assert_eq!(c.ok("POST", "/api/config", Some(json!({"theme": theme})))["theme"], theme);
    }
    assert_eq!(c.call("POST", "/api/config", Some(json!({"theme": "pink"}))).status, 400);
    assert_eq!(c.call("POST", "/api/config", Some(json!({"theme": 1}))).status, 400);
    c.ok("POST", "/api/config", Some(json!({"theme": "dark"})));
    let shell: Value = serde_json::from_slice(&fs::read(Paths::new(tmp.path()).config().with_file_name("windows-shell.json")).unwrap()).unwrap();
    assert_eq!(shell["theme"], "dark");

    for style in ["compact", "sculpted", "ambient"] {
        assert_eq!(c.ok("POST", "/api/config", Some(json!({"pillStyle": style})))["pillStyle"], style);
    }
    assert_eq!(c.ok("POST", "/api/config", Some(json!({"hudAnchor": "bottom-right"})))["hudAnchor"], "bottomRight");
    for (input, canonical) in [("mouse3", "mouse3"), ("mouse4", "mouse4"), ("mouse5", "mouse5"), ("ctrl+mouse4", "ctrl+mouse4"), ("XButton2", "mouse5")] {
        assert_eq!(c.ok("POST", "/api/config", Some(json!({"hotkey": input})))["hotkey"], canonical, "{input}");
    }
    assert_eq!(c.call("POST", "/api/config", Some(json!({"hotkey": "mouse9"}))).status, 400);
    // das Theme blieb über alle anderen Speichervorgänge erhalten
    assert_eq!(c.ok("GET", "/api/config", None)["theme"], "dark");
}

struct RecordingUrlPlatform(std::sync::Mutex<Vec<String>>);
impl Platform for RecordingUrlPlatform {
    fn open_url(&self, url: &str) -> Result<(), tell_win::server::RpcError> {
        self.0.lock().unwrap().push(url.to_string());
        Ok(())
    }
}

#[test]
fn store_mcp_command_uses_alias_and_mic_settings_and_style_sync_to_config() {
    assert_eq!(
        tell_win::server::mcp_command_for(Path::new(r"C:\Program Files\WindowsApps\LucaSchweigmann.Tell_1.4.3.0_x64__abc\tell.exe")),
        "tell.exe mcp"
    );
    assert_eq!(
        tell_win::server::mcp_command_for(Path::new(r"C:\Users\Luca\AppData\Local\Tell\current\tell.exe")),
        r"C:\Users\Luca\AppData\Local\Tell\current\tell.exe mcp"
    );
    assert_eq!(
        tell_win::server::mcp_command_for(Path::new(r"C:\Program Files\Tell\tell.exe")),
        "\"C:\\Program Files\\Tell\\tell.exe\" mcp"
    );

    let tmp = tempfile::tempdir().unwrap();
    let plat = Arc::new(RecordingUrlPlatform(std::sync::Mutex::default()));
    let c = Client::start(App::new(tmp.path(), plat.clone(), Extensions::default()));

    // 1-Klick Windows-Mikrofon-Einstellungen: streng auf ms-settings:privacy-microphone beschränkt
    c.ok("POST", "/api/system/open-mic-settings", None);
    assert_eq!(*plat.0.lock().unwrap(), vec![tell_win::server::MIC_SETTINGS_URL.to_string()]);

    // Stil über HTTP setzen landet kanonisch in config.json und wirkt in finish_text
    assert_eq!(c.ok("POST", "/api/config", Some(json!({"style": "light"})))["style"], "light");
    assert_eq!(tell_core::config::Config::load(&Paths::new(tmp.path()).config()).string("style"), "light");
    assert_eq!(c.call("POST", "/api/config", Some(json!({"style": "fantasy"}))).status, 400);
}

#[test]
fn wave_r1_onboarding_real_dictation_and_support_card_wiring() {
    let html = tell_desktop::INDEX_HTML;

    // 1. Onboarding Schritt 3: „Sitzt.“ nur nach echtem Diktat, reines Tippen bekommt den ruhigen Hinweis
    let try_start = html.find("function stepTry(b) {").expect("stepTry fehlt");
    let try_end = html[try_start..].find("function stepReady(b) {").expect("Ende stepTry fehlt");
    let try_fn = &html[try_start..try_start + try_end];
    assert!(try_fn.contains("let sawRecording = false, sawBusy = false, historyNew = false, historyBaseline;"), "{try_fn}");
    assert!(try_fn.contains("const latestHistoryId = async () =>"), "Verlauf wird nicht geprüft");
    assert!(try_fn.contains("const dictated = () => sawRecording || sawBusy || historyNew;"), "Diktat-Bedingung fehlt");
    assert!(try_fn.contains("ok.classList.toggle(\"yes\", has && dict);"), "Erfolg darf nicht allein am Feldinhalt hängen");
    assert!(try_fn.contains("`Probier es mit deiner Taste (${hk}) — genau so tippt Tell in jeder App.`"), "Tipp-Hinweis fehlt");
    assert!(try_fn.contains("`Sitzt. Und „${word.saved}“ stimmt auf Anhieb.`"), "Glossar-Erfolg fehlt");
    assert!(try_fn.contains("\"Sitzt. So einfach geht das.\""), "Erfolgstext fehlt");
    assert!(try_fn.contains("if (st.recording) sawRecording = true;"), "Recording wird nicht getrackt");
    // kein vorschnelles „Sitzt.“ mehr bei input ohne Diktat-Prüfung
    assert!(!try_fn.contains("ok.classList.toggle(\"yes\", has)"), "reines Tippen darf kein Häkchen setzen");

    // 2. Onboarding Schritt 1: natürlicher Beispielsatz + Signal-Vermilion für aktive Pegel
    let mic_start = html.find("function stepMic(b) {").expect("stepMic fehlt");
    let mic_fn = &html[mic_start..mic_start + try_start - mic_start];
    assert!(mic_fn.contains("Sag kurz zum Test: ‚Ich bringe die Unterlagen morgen mit.‘"), "Beispielsatz fehlt in stepMic");
    assert!(mic_fn.contains("x.classList.toggle(\"hot\", v > .35)"), "Pegel-Balken reagieren nicht auf Stimme");
    assert!(html.contains(".wave i.hot{background:var(--signal-live);opacity:1}"), "aktive Welle nicht in Signal-Vermilion");

    // 4. Onboarding Schritt 4: kostenlos/lokal/Open Source ohne Betteln oder Zahlungslink
    let ready_start = html.find("function stepReady(b) {").expect("stepReady fehlt");
    let ready_end = html[ready_start..].find("function render(dir) {").expect("Ende stepReady fehlt");
    let ready_fn = &html[ready_start..ready_start + ready_end];
    assert!(ready_fn.contains("Tell ist kostenlos, lokal und Open Source"), "Open-Source-Satz fehlt in stepReady");
    assert!(!ready_fn.contains("usetell.app/support"), "kein Zahlungs-/Support-Link im Onboarding");
    assert!(!ready_fn.contains("Kaffee"), "kein Betteln im Onboarding");

    // 3. Einstellungen: ruhige, echt erreichbare Open-Source-Karte direkt nach „Start und Updates“ (kein toter Anker)
    let set_start = html.find("function tabGeneral(mics) {").expect("tabGeneral fehlt");
    let set_end = html[set_start..].find("const CODE_NAMES =").expect("Ende tabGeneral fehlt");
    let set_fn = &html[set_start..set_start + set_end];
    assert!(set_fn.contains("row(\"Open Source & kostenlos\", \"Tell läuft komplett lokal auf deinem Gerät — ohne Abo, ohne Konto und ohne Werbung.\""), "Open-Source-Karte fehlt");
    assert!(set_fn.contains("href: \"https://github.com/luca-schweigmann/tell\""), "GitHub-Link fehlt");
    assert!(set_fn.contains("href: \"https://usetell.app/support#unterstuetzen\""), "Unterstützen-Link fehlt");
    assert!(set_fn.contains("Kaffee spendieren ↗"), "Unterstützen-Linktext fehlt");
    assert!(set_fn.contains("target: \"_blank\""), "Link öffnet nicht im neuen Tab");
    assert!(set_fn.contains("rel: \"noopener noreferrer\""), "rel-Schutz fehlt");
    assert!(set_fn.contains("GitHub öffnen ↗"), "Linktext fehlt");
    let sys_pos = set_fn.find("\"Start und Updates\"), sysCard").expect("Start-und-Updates-Karte fehlt");
    let sup_pos = set_fn.find("\"Open Source\"), supportCard").expect("Open-Source-Sektion fehlt");
    assert!(sup_pos > sys_pos, "Support-Karte muss nach „Start und Updates“ stehen");
    assert!(!set_fn.contains("window.open(\"https://usetell.app/support"), "kein Popup im Hintergrund");
}

#[test]
fn stop_excludes_restart_and_late_notes() {
    struct PausingLauncher(Arc<std::sync::Barrier>);
    impl MeetingLauncher for PausingLauncher {
        fn start(&self, session: MeetingSession) -> Result<Box<dyn ActiveMeetingHandle>, String> {
            let m = session.meeting();
            Ok(Box::new(FakeActive {
                id: m.id.clone(),
                started: m.started,
                privacy: m.privacy,
                session: Some(session),
                barrier: Some(self.0.clone()),
            }))
        }
    }

    let tmp = tempfile::tempdir().unwrap();
    tell_core::fsutil::write_atomic(&tmp.path().join("agent-api.token"), "a".repeat(64).as_bytes()).unwrap();
    let mut other = Meeting::new(MeetingPrivacy::Standard, 1.);
    other.finished = true;
    MeetingStore::new(tmp.path()).save(&other).unwrap();
    let barrier = Arc::new(std::sync::Barrier::new(2));
    let meetings = Arc::new(MeetingsExtension::new(tmp.path(), Arc::new(PausingLauncher(barrier.clone()))));
    let ext = Extensions { meetings: Some(meetings.clone()), ..Extensions::default() };
    let client = Client::start(App::new(tmp.path(), Arc::new(Fake), ext));
    let started = client.ok("POST", "/api/meetings/start", Some(json!({"privacy":"local","mode":"audio","consent":{"confirmed":true,"by":"verbal"}})));
    let id = started["active"]["id"].as_str().unwrap();
    std::thread::scope(|scope| {
        let stopping = scope.spawn(|| client.call("POST", "/api/meetings/stop", None));
        barrier.wait();
        let meetings = &meetings;
        let (tx, rx) = std::sync::mpsc::channel();
        let client = &client;
        scope.spawn(move || {
            let active = meetings.is_active();
            let list = client.call("GET", "/api/meetings", None);
            let status = client.call("GET", "/api/status", None);
            let detail = client.call("GET", &format!("/api/meetings/{}", other.id), None);
            let api = client.call("GET", "/v1/status", None);
            let note = client.call("PUT", &format!("/api/meetings/{id}/notes"), Some(json!({"noteId":"n","text":"late","anchorSec":0})));
            let restart = client.call("POST", "/api/meetings/start", Some(json!({"privacy":"standard"})));
            tx.send((active, list.status, status.status, detail.status, api.status, note.status, restart.status)).unwrap();
        });
        let mutations = rx.recv_timeout(std::time::Duration::from_secs(2));
        barrier.wait();
        let stopped = stopping.join().unwrap();
        assert_eq!(stopped.status, 200);
        assert_eq!(mutations.unwrap(), (true, 200, 200, 200, 200, 409, 409));
        assert!(!meetings.is_active());
        assert_eq!(stopped.json()["meeting"]["notes"], json!([]));
    });
}
