//! Wave 3 Backend: belegte Meeting-Notizen, Strg+K-Suche (1.000 Diktate), Call-Erkennung, Icon-Cache und `tell-mcp`
//! mit Freigabe-Gate. Alles headless, ohne Fenster, Netz oder Subprozess.

use serde_json::{json, Value};
use std::{fs, path::Path, time::Instant};
use tell_win::{
    app_icons::{sanitize_key, AppIconCache},
    calls::{detect_call, CallProvider, WindowInfo},
    clips::{encode_png, ClipStore},
    mcp::{McpAccess, McpServer, MAX_FRAME_BYTES},
    meeting_synthesis::{enforce_evidence, verify_ref, EvidenceKind, MeetingSynthesis, SOURCE_LOCAL_LLM},
    meetings::{Meeting, MeetingPrivacy, MeetingSegment, MeetingStore, Speaker},
    search::{search_all, SearchIndex},
};
use tell_core::{glossary::GlossaryStore, home::Paths, snippets::SnippetStore};

fn seg(ts: f64, speaker: Speaker, text: &str) -> MeetingSegment {
    MeetingSegment::new(ts, ts + 12., speaker, text.into())
}

fn meeting(privacy: MeetingPrivacy, title: &str, started: f64) -> Meeting {
    let mut m = Meeting::new(privacy, started);
    m.title = title.into();
    m.finished = true;
    m.duration_sec = 600.;
    m.segments = vec![
        seg(5., Speaker::Gegenüber, "Willkommen, heute geht es um den Relaunch der Webseite und das Budget."),
        seg(40., Speaker::Gegenüber, "Das Budget für den Relaunch liegt bei 12.000 Euro. Wir haben beschlossen, im März live zu gehen."),
        seg(70., Speaker::Du, "Ich kümmere mich um das Angebot der Agentur bis Freitag."),
        seg(300., Speaker::Gegenüber, "Ein anderes Thema: die Newsletter-Anmeldung funktioniert auf Mobilgeräten nicht zuverlässig und verliert Kontakte."),
    ];
    m.upsert_note(None, "Budget Relaunch", 55.);
    m.upsert_note(None, "todo Angebot Agentur", 80.);
    m
}

fn history(home: &Path, n: usize) {
    let dir = Paths::new(home).recordings();
    fs::create_dir_all(&dir).unwrap();
    for i in 0..n {
        let text = match i % 4 {
            0 => format!("Diktat {i}: Bitte das Angebot für Projekt Nord prüfen und an Sam schicken."),
            1 => format!("Diktat {i}: Notizen zum Café-Termin mit René am Donnerstag."),
            2 => format!("Diktat {i}: Rechnung für Kunde Meier ausstellen."),
            _ => format!("Diktat {i}: Einkaufsliste Milch, Brot und Äpfel."),
        };
        fs::write(dir.join(format!("rec-{i:04}.txt")), text).unwrap();
    }
}

// MARK: Synthese

#[test]
fn synthesis_every_claim_has_verbatim_segment_evidence() {
    let tmp = tempfile::tempdir().unwrap();
    let store = MeetingStore::new(tmp.path());
    // POINT/Kunde-Profil (lokal): volle Notizen, ohne Netz
    let m = meeting(MeetingPrivacy::Local, "Relaunch", 1_700_000_000.);
    store.save(&m).unwrap();
    let saved = store.synthesize(&m.id).unwrap();
    let s = saved.synthesis.as_ref().unwrap();
    assert_eq!(s.source, "local");
    assert_eq!(s.omitted_unverified_count, 0);
    assert_eq!(s.enriched_notes.len(), 2);
    assert_eq!(s.enriched_notes[0].note_text, "Budget Relaunch");
    assert_eq!(s.enriched_notes[0].anchor_sec, 55.);

    let mut refs = vec![];
    for n in &s.enriched_notes {
        for a in &n.additions {
            assert!(!a.evidence.is_empty(), "jede Ergänzung belegt: {a:?}");
            refs.extend(a.evidence.iter().cloned());
        }
    }
    refs.extend(s.todos.iter().filter_map(|t| t.evidence.clone()));
    refs.extend(s.missed_points.iter().map(|p| p.evidence.clone()));
    assert!(refs.len() >= 4);
    for r in &refs {
        assert!(verify_ref(r, &saved.segments), "{r:?}");
        let segment = &saved.segments[r.segment_index];
        assert!(segment.text.contains(&r.quote));
        assert_eq!(segment.ts_sec, r.ts_sec);
    }
    let additions: Vec<_> = s.enriched_notes[0].additions.iter().collect();
    assert!(additions.iter().any(|a| a.kind == EvidenceKind::Detail && a.text.contains("12.000 Euro")));
    assert!(additions.iter().any(|a| a.kind == EvidenceKind::Decision && a.text.contains("beschlossen")));
    let todo = s.todos.iter().find(|t| t.text == "todo Angebot Agentur").unwrap();
    assert_eq!(todo.owner.as_deref(), Some("Ich"));
    assert_eq!(todo.evidence.as_ref().unwrap().segment_index, 2);
    assert!(s.missed_points.iter().any(|p| p.excerpt.contains("Newsletter")));

    // Erledigt-Häkchen überleben eine neue Synthese
    store.set_todo_done(&m.id, 0, true).unwrap();
    let again = store.synthesize(&m.id).unwrap();
    assert!(again.synthesis.unwrap().todos[0].done);

    // Vorschlag eines lokalen Modells: Erfundenes fällt heraus und wird gezählt
    let mut forged: MeetingSynthesis = s.clone();
    forged.source = SOURCE_LOCAL_LLM.into();
    forged.enriched_notes[0].additions[0].text = "Budget 99.000 Euro".into();
    forged.enriched_notes[0].note_text = "umgeschrieben".into();
    forged.missed_points[0].evidence.speaker = "Du".into();
    let kept = enforce_evidence(forged, &saved);
    assert_eq!(kept.enriched_notes[0].note_text, "Budget Relaunch");
    assert_eq!(kept.omitted_unverified_count, 2);
    let stored = store.store_synthesis(&m.id, kept).unwrap();
    assert_eq!(stored.synthesis.unwrap().source, "local-llm");

    // alte meeting.json ohne neue Felder bleibt lesbar, neue Felder fehlen in alten Dateien nicht
    let old = Meeting::new(MeetingPrivacy::Standard, 1.);
    store.save(&old).unwrap();
    let raw = fs::read_to_string(tmp.path().join(format!("data/meetings/{}.json", old.id))).unwrap();
    assert!(!raw.contains("\"notes\"") && !raw.contains("\"synthesis\""));
}

// MARK: Suche

#[test]
fn search_groups_highlights_and_stays_fast_on_1000_dictations() {
    let tmp = tempfile::tempdir().unwrap();
    let home = tmp.path();
    history(home, 1000);
    let store = MeetingStore::new(home);
    let mut long = meeting(MeetingPrivacy::Standard, "Budget-Runde", 1_700_000_000.);
    for i in 0..50 {
        long.segments.push(seg(400. + i as f64 * 15., Speaker::Du, "Noch ein Satz zum Budget."));
    }
    store.save(&long).unwrap();
    store.save(&meeting(MeetingPrivacy::Local, "Kundentermin Budget", 1_700_100_000.)).unwrap();
    let g = GlossaryStore::new(Paths::new(home).glossary());
    g.add_term("Projekt Nord");
    g.set_alias("projekt nort", "Projekt Nord");
    let snippets = SnippetStore::at_home(home);
    snippets.upsert("signatur", "Viele Grüße aus dem Projekt Nord Team", 1.);
    let clip = ClipStore::new(home)
        .create("Editor".into(), "Notiz zum Header-Abstand im Projekt Nord".into(), 1_700_200_000., &encode_png(1, 1, &[0, 0, 0, 255]).unwrap())
        .unwrap();

    let r = search_all(home, "projekt nord");
    assert_eq!(r.clips.len(), 1, "Strg+K findet auch Videos und Fotos");
    assert_eq!(r.clips[0].route, "clips");
    assert_eq!(r.clips[0].target_id, clip.id);
    assert_eq!(r.clips[0].place.as_deref(), Some("Foto"));
    assert_eq!(r.history.len(), 5, "höchstens 5 je Gruppe");
    assert!(r.history.iter().all(|h| h.route == "history" && h.text.contains("Projekt Nord")));
    assert_eq!(r.history[0].target_id, "rec-0996", "neueste zuerst");
    let h = &r.history[0];
    let (a, b) = h.match_range.unwrap();
    assert_eq!(&h.text[a..b], "Projekt");
    assert_eq!(h.match_utf16.unwrap().1 - h.match_utf16.unwrap().0, 7);
    assert_eq!(r.words.len(), 2);
    assert!(r.words.iter().any(|w| w.route == "glossary" && w.text == "Projekt Nord"));
    let snip = r.words.iter().find(|w| w.route == "snippets").unwrap();
    assert_eq!(snip.place.as_deref(), Some("signatur"), "Treffer nur im Text: Auslöser wandert nach rechts");

    // Akzente und Groß/Klein egal, Highlight zeigt das Original
    let r = search_all(home, "cafe rene");
    let (a, b) = r.history[0].match_range.unwrap();
    assert_eq!(&r.history[0].text[a..b], "Café");

    // Meetings: höchstens 2 Treffer je Meeting, lokale Meetings sieht der Mensch
    let r = search_all(home, "budget");
    assert!(r.meetings.len() <= 5);
    let mut per: std::collections::HashMap<&str, usize> = Default::default();
    for m in &r.meetings {
        *per.entry(m.target_id.as_str()).or_default() += 1;
        assert!(m.t_sec.is_some() || m.place.as_deref() == Some("Meeting"));
    }
    assert!(per.values().all(|n| *n <= 2), "{per:?}");
    assert_eq!(per.len(), 2);
    assert!(search_all(home, "   ").is_empty());

    // Latenz: Index einmal bauen, dann tippen
    let index = SearchIndex::load(home);
    let mut best_query = f64::MAX;
    let mut best_full = f64::MAX;
    for (q, hits) in [("angebot", 5), ("äpfel brot", 5), ("nicht vorhanden xyz", 0)] {
        let t = Instant::now();
        let r = index.search(q);
        best_query = best_query.min(t.elapsed().as_secs_f64() * 1000.);
        assert_eq!(r.history.len(), hits, "{q}");
        assert!(r.took_ms >= 0. && r.took_ms <= t.elapsed().as_secs_f64() * 1000.);
        let t = Instant::now();
        let cached = search_all(home, q);
        best_full = best_full.min(t.elapsed().as_secs_f64() * 1000.);
        assert_eq!(cached.history, r.history, "{q}");
    }
    println!("Strg+K: Suche {best_query:.2} ms, Laden+Suche {best_full:.2} ms (1.000 Diktate)");
    assert!(best_query < 50., "Suche {best_query} ms");
    assert!(best_full < 150., "Laden + Suche {best_full} ms");
}

// MARK: Call-Erkennung

#[test]
fn call_detector_true_and_false_positives() {
    let live = [
        WindowInfo::new(r"C:\Program Files\Zoom\bin\Zoom.exe", "Zoom Meeting"),
        WindowInfo::new("ms-teams.exe", "Meeting with Sam | Microsoft Teams"),
        WindowInfo::new("chrome.exe", "Meet – xyz-abcd-efg - Google Chrome"),
        WindowInfo::new("slack.exe", "Huddle with Alex - Slack"),
        WindowInfo::new("webex.exe", "Webex Meeting"),
    ];
    let expected = [CallProvider::Zoom, CallProvider::Teams, CallProvider::GoogleMeet, CallProvider::SlackHuddle, CallProvider::Webex];
    for (w, p) in live.iter().zip(expected) {
        assert_eq!(detect_call(std::slice::from_ref(w)).map(|c| c.provider), Some(p), "{w:?}");
    }
    let desktop = [
        WindowInfo::new("zoom.exe", "Zoom Workplace"),
        WindowInfo::new("ms-teams.exe", "Chat | Microsoft Teams"),
        WindowInfo::new("chrome.exe", "Google Meet - Google Chrome"),
        WindowInfo::new("slack.exe", "Slack | general | Acme"),
        WindowInfo::new("explorer.exe", "Meeting"),
    ];
    assert_eq!(detect_call(&desktop), None);
    let call = detect_call(&[desktop.to_vec(), vec![live[0].clone()]].concat()).unwrap();
    assert_eq!(call.app_name, "Zoom");
    assert!(call.process_path.ends_with("Zoom.exe"));
}

// MARK: Icon-Cache

#[test]
fn icon_cache_rejects_traversal_and_writes_only_inside_its_folder() {
    let tmp = tempfile::tempdir().unwrap();
    let cache = AppIconCache::new(tmp.path());
    let red = vec![[200u8, 0, 0, 255]; 48 * 48].concat();
    // Pfade schrumpfen auf ihren Dateinamen; was kein sicherer Name ist, wird abgewiesen
    for evil in ["", "..", "con", "NUL.exe", "€€", r"C:\x\..\"] {
        assert!(sanitize_key(evil).is_none(), "{evil}");
        assert!(cache.get_or_extract(evil, || Some((48, 48, red.clone()))).is_none(), "{evil}");
    }
    for path_like in ["../../evil", r"..\..\evil.exe", "a/../b"] {
        cache.get_or_extract(path_like, || Some((48, 48, red.clone()))).unwrap();
    }
    let png = cache.get_or_extract(r"C:\Program Files\Microsoft Office\root\Office16\WINWORD.EXE", || Some((48, 48, red.clone()))).unwrap();
    assert!(png.starts_with(b"\x89PNG"));
    let top: Vec<_> = fs::read_dir(tmp.path()).unwrap().map(|e| e.unwrap().file_name().into_string().unwrap()).collect();
    assert_eq!(top, ["cache"], "nichts außerhalb des Cache-Ordners");
    assert!(!tmp.path().parent().unwrap().join("evil.png").exists());
    let mut files: Vec<_> = fs::read_dir(cache.dir()).unwrap().map(|e| e.unwrap().file_name().into_string().unwrap()).collect();
    files.sort();
    assert_eq!(files, ["b.png", "evil.png", "winword.png"]);
}

// MARK: MCP

fn rpc(server: &McpServer, msg: Value) -> Value {
    serde_json::from_str(&server.handle_json_line(&msg.to_string()).expect("Antwort")).unwrap()
}

fn call(server: &McpServer, name: &str, args: Value) -> Value {
    rpc(server, json!({"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": name, "arguments": args}}))
}

struct Fixture {
    _tmp: tempfile::TempDir,
    home: std::path::PathBuf,
    shared: Meeting,
    private: Meeting,
    local: Meeting,
}

fn fixture() -> Fixture {
    let tmp = tempfile::tempdir().unwrap();
    let home = tmp.path().to_path_buf();
    let store = MeetingStore::new(&home);
    let shared = meeting(MeetingPrivacy::Standard, "Relaunch Webseite", 1_700_000_000.);
    let private = meeting(MeetingPrivacy::Standard, "Privat Budget", 1_700_050_000.);
    let local = meeting(MeetingPrivacy::Local, "Kunde Budget", 1_700_100_000.);
    for m in [&shared, &private, &local] {
        store.save(m).unwrap();
    }
    McpAccess::share_meeting(&home, &shared).unwrap();
    assert!(McpAccess::share_meeting(&home, &local).is_err(), "POINT/Kunde nicht freigebbar");
    // von Hand eingetragen: bleibt gesperrt
    let mut a = McpAccess::load(&home);
    a.shared_meetings.push(local.id.clone());
    a.shared_meetings.push(shared.id.clone());
    a.save(&home).unwrap();
    Fixture { _tmp: tmp, home, shared, private, local }
}

#[test]
fn mcp_jsonrpc_protocol_and_error_codes() {
    let f = fixture();
    let s = McpServer::new(&f.home);
    let init = rpc(&s, json!({"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}}));
    assert_eq!(init["result"]["protocolVersion"], "2025-06-18");
    assert_eq!(init["result"]["serverInfo"]["name"], "tell-mcp");
    assert!(init["result"]["capabilities"]["tools"].is_object());
    let unknown = rpc(&s, json!({"jsonrpc": "2.0", "id": "x", "method": "initialize", "params": {"protocolVersion": "1999-01-01"}}));
    assert_eq!(unknown["result"]["protocolVersion"], "2025-11-25");
    assert_eq!(unknown["id"], "x");
    assert_eq!(s.handle_json_line(r#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#), None);
    assert_eq!(s.handle_json_line(r#"{"jsonrpc":"2.0","id":9,"result":{}}"#), None, "Antwort des Clients");
    assert_eq!(s.handle_json_line("   "), None);
    assert_eq!(rpc(&s, json!({"jsonrpc": "2.0", "id": 2, "method": "ping"}))["result"], json!({}));

    let tools = rpc(&s, json!({"jsonrpc": "2.0", "id": 3, "method": "tools/list"}));
    let names: Vec<&str> = tools["result"]["tools"].as_array().unwrap().iter().map(|t| t["name"].as_str().unwrap()).collect();
    assert_eq!(
        names,
        ["tell_list_meetings", "tell_get_meeting", "tell_search", "tell_list_clips", "tell_list_snippets", "tell_list_glossary", "tell_list_dictations",
        "list_meetings", "get_meeting", "get_transcript", "search_meetings", "get_recording_status", "add_meeting_marker"]
    );
    for t in tools["result"]["tools"].as_array().unwrap() {
        assert_eq!(t["annotations"]["readOnlyHint"], t["name"] != "add_meeting_marker");
        assert_eq!(t["inputSchema"]["additionalProperties"], false);
    }

    let code = |v: Value| v["error"]["code"].as_i64().unwrap();
    assert_eq!(code(serde_json::from_str(&s.handle_json_line("{kaputt").unwrap()).unwrap()), -32700);
    let parse: Value = serde_json::from_str(&s.handle_json_line("{kaputt").unwrap()).unwrap();
    assert_eq!(parse["id"], Value::Null);
    assert_eq!(code(rpc(&s, json!({"id": 4, "method": "ping"}))), -32600, "ohne jsonrpc");
    assert_eq!(code(rpc(&s, json!([1, 2]))), -32600, "keine Batches");
    assert_eq!(code(rpc(&s, json!({"jsonrpc": "2.0", "id": {"x": 1}, "method": "ping"}))), -32600);
    assert_eq!(code(rpc(&s, json!({"jsonrpc": "2.0", "id": 5, "method": "resources/unknown"}))), -32601);
    assert_eq!(code(call(&s, "tell_delete_everything", json!({}))), -32602);
    assert_eq!(code(call(&s, "tell_get_meeting", json!({}))), -32602, "id fehlt");
    assert_eq!(code(call(&s, "tell_get_meeting", json!({"id": 7}))), -32602, "falscher Typ");
    assert_eq!(code(call(&s, "tell_list_meetings", json!({"limit": "viele"}))), -32602);
    assert_eq!(code(call(&s, "tell_list_meetings", json!({"include_protected": true}))), -32602, "Agent kann das Flag nicht setzen");
    assert_eq!(code(call(&s, "tell_search", json!({"query": "x", "fields": ["audio"]}))), -32602);
    assert_eq!(
        code(rpc(&s, json!({"jsonrpc": "2.0", "id": 6, "method": "tools/call", "params": {"name": "tell_list_glossary", "arguments": [1]}}))),
        -32602
    );
    // Notification mit Fehler: keine Antwort
    assert_eq!(s.handle_json_line(r#"{"jsonrpc":"2.0","method":"tools/call","params":{}}"#), None);
    // Mac-Namen funktionieren als Alias
    assert_eq!(call(&s, "tell_get_glossary", json!({}))["result"]["isError"], false);

    // stdio-Schleife: zu große Nachricht wird verworfen, die nächste normal beantwortet
    let mut input = Vec::new();
    input.extend(std::iter::repeat_n(b'x', MAX_FRAME_BYTES + 10));
    input.extend(b"\n{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}\r\n\n{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}\n");
    let mut out = Vec::new();
    s.serve(input.as_slice(), &mut out).unwrap();
    let lines: Vec<Value> = String::from_utf8(out).unwrap().lines().map(|l| serde_json::from_str(l).unwrap()).collect();
    assert_eq!(lines.len(), 2);
    assert_eq!(lines[0]["error"]["code"], -32600);
    assert_eq!(lines[1]["result"], json!({}));
}

#[test]
fn mcp_privacy_gate_for_meetings_clips_snippets_and_dictations() {
    let f = fixture();
    let s = McpServer::new(&f.home);

    // Meetings: nur freigegeben, lokal nie ohne Startflag
    let list = call(&s, "tell_list_meetings", json!({}));
    let r = &list["result"]["structuredContent"];
    assert_eq!(r["total"], 1);
    assert_eq!(r["meetings"][0]["id"], f.shared.id.as_str());
    for hidden in [&f.private.id, &f.local.id, &"../x".to_string()] {
        let g = call(&s, "tell_get_meeting", json!({"id": hidden}));
        assert_eq!(g["result"]["isError"], true);
        assert_eq!(g["result"]["structuredContent"]["error"], "not_found");
    }
    let got = call(&s, "tell_get_meeting", json!({"id": f.shared.id}));
    let m = &got["result"]["structuredContent"];
    assert_eq!(m["notes"][0]["text"], "Budget Relaunch");
    let transcript = m["transcript"].as_array().unwrap();
    for e in m["synthesis"]["enriched_notes"][0]["additions"].as_array().unwrap() {
        let ev = &e["evidence"][0];
        let seg = &transcript[ev["segment_index"].as_u64().unwrap() as usize];
        assert!(seg["text"].as_str().unwrap().contains(ev["quote"].as_str().unwrap()));
        assert_eq!(seg["ts_sec"], ev["ts_sec"]);
    }
    let short = call(&s, "tell_get_meeting", json!({"id": f.shared.id, "include_transcript": false}));
    assert!(short["result"]["structuredContent"]["transcript"].is_null());

    let hits = call(&s, "tell_search", json!({"query": "budget"}));
    let hits = hits["result"]["structuredContent"]["hits"].as_array().unwrap().clone();
    assert!(!hits.is_empty());
    assert!(hits.iter().all(|h| h["meeting_id"] == f.shared.id.as_str()), "nur freigegebene Meetings in der Suche");
    let seg_hit = hits.iter().find(|h| h["field"] == "transcript").unwrap();
    assert!(seg_hit["segment_index"].is_u64() && seg_hit["speaker"].is_string());
    let only_titles = call(&s, "tell_search_meetings", json!({"query": "relaunch", "fields": ["title"]}));
    assert_eq!(only_titles["result"]["structuredContent"]["count"], 1);

    // Auch das alte Startflag darf das Profil nicht öffnen
    let wide = McpServer::new(&f.home).with_include_protected(true);
    let ids: Vec<String> = call(&wide, "tell_list_meetings", json!({}))["result"]["structuredContent"]["meetings"]
        .as_array()
        .unwrap()
        .iter()
        .map(|m| m["id"].as_str().unwrap().to_string())
        .collect();
    assert!(!ids.contains(&f.local.id) && ids.contains(&f.shared.id) && !ids.contains(&f.private.id));

    // Widerruf gilt sofort
    McpAccess::revoke_meeting(&f.home, &f.shared.id).unwrap();
    assert_eq!(call(&s, "tell_get_meeting", json!({"id": f.shared.id}))["result"]["isError"], true);
    assert_eq!(call(&s, "tell_list_meetings", json!({}))["result"]["structuredContent"]["total"], 0);

    // Clips: nur freigegeben, nie mit Lokal-Label, nie mit Pfad
    let clips = ClipStore::new(&f.home);
    let png = encode_png(1, 1, &[0, 0, 0, 255]).unwrap();
    let open = clips.create("Figma – Entwurf".into(), "Header neu".into(), 10., &png).unwrap();
    let kunde = clips.create("CRM".into(), "Kunde Meier Vertrag".into(), 11., &png).unwrap();
    let unshared = clips.create("Editor".into(), "privat".into(), 12., &png).unwrap();
    let mut a = McpAccess::load(&f.home);
    a.shared_clips = vec![open.id.clone(), kunde.id.clone()];
    a.save(&f.home).unwrap();
    let listed = call(&s, "tell_list_clips", json!({}));
    let c = &listed["result"]["structuredContent"];
    assert_eq!(c["count"], 1);
    assert_eq!(c["clips"][0]["id"], open.id.as_str());
    let text = listed.to_string();
    assert!(!text.contains(&unshared.id) && !text.contains(".png") && !text.contains("Meier"));

    // Textbausteine: Geheimnisse nie, nur ihre Zahl
    let sn = SnippetStore::at_home(&f.home);
    sn.upsert("gruß", "Viele Grüße, Luca", 1.);
    sn.upsert("wlan", "Das WLAN-Passwort ist Sommer2024", 2.);
    sn.upsert("schlüssel", "sk-live-abcdef", 3.);
    let r = call(&s, "tell_list_snippets", json!({}));
    let r = &r["result"]["structuredContent"];
    assert_eq!((r["count"].as_u64(), r["withheld"].as_u64()), (Some(1), Some(2)));
    assert!(!r.to_string().contains("Sommer2024"));

    // Wörterbuch
    GlossaryStore::new(Paths::new(&f.home).glossary()).add_term("Relaunch");
    assert_eq!(call(&s, "tell_list_glossary", json!({}))["result"]["structuredContent"]["terms"], json!(["Relaunch"]));

    // Diktate: standardmäßig gesperrt
    history(&f.home, 20);
    let rec = Paths::new(&f.home).recordings();
    fs::write(rec.join("rec-0005.meta.json"), r#"{"app":"Outlook","exe":"C:\\Office\\OUTLOOK.EXE"}"#).unwrap();
    let off = call(&s, "tell_list_dictations", json!({"query": "angebot"}));
    let off = &off["result"]["structuredContent"];
    assert_eq!(off["enabled"], false);
    assert_eq!(off["dictations"], json!([]));
    let mut a = McpAccess::load(&f.home);
    a.dictations = true;
    a.protected_apps = vec!["outlook.exe".into()];
    a.protected_labels = vec!["Projekt-Nord".into()];
    a.save(&f.home).unwrap();
    let all = call(&s, "tell_list_dictations", json!({"limit": 50}));
    let all = &all["result"]["structuredContent"];
    assert_eq!(all["enabled"], true);
    let texts: Vec<&str> = all["dictations"].as_array().unwrap().iter().map(|d| d["text"].as_str().unwrap()).collect();
    assert!(!texts.is_empty());
    assert!(texts.iter().all(|t| !t.contains("Kunde") && !t.contains("Projekt Nord")), "Labels schützen: {texts:?}");
    let ids: Vec<&str> = all["dictations"].as_array().unwrap().iter().map(|d| d["id"].as_str().unwrap()).collect();
    assert!(!ids.contains(&"rec-0005"), "geschützte App");
    let q = call(&s, "tell_list_dictations", json!({"query": "café", "limit": 2}));
    let q = &q["result"]["structuredContent"];
    assert_eq!(q["count"], 2);
    assert!(q["dictations"][0]["text"].as_str().unwrap().contains("Café"));
    // Opt-in wieder aus: sofort gesperrt
    McpAccess::set_dictations(&f.home, false).unwrap();
    assert_eq!(call(&s, "tell_search_dictations", json!({}))["result"]["structuredContent"]["enabled"], false);
}
