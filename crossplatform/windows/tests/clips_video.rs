//! Loom-Videoclips headless: Aufnahme-Routen mit einer Fake-Laufzeit, Studio-Finish, MP4-Prüfung, `<video>`-Range über
//! den echten Loopback-Server und der `clip-worker`-Upload gegen einen Mitschreiber (kein Netz, keine Fenster).
use serde_json::{json, Value};
use std::io::{Read, Write};
use std::net::TcpStream;
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tell_win::clip_share::{
    self, tests_support::tiny_mp4, HttpBody, HttpRequest, HttpResponse, HttpTransport, ShareError, WorkerConfig,
};
use tell_win::clip_studio::{self, ClickEvent, StudioRenderer};
use tell_win::clips::{Clip, ClipPrivacy, ClipStore, PartialVideo, StudioStyle, VideoFinish, SEAL_FILE};
use tell_win::extensions::{ActiveVideoClip, ClipRuntime, ClipsExtension, VideoRecordRequest, VideoRecordStatus};
use tell_win::server::{parse_range, App, Extensions, Platform, Server};

// ---------------------------------------------------------------------------
// Fakes
// ---------------------------------------------------------------------------

struct NoPlatform;
impl Platform for NoPlatform {}

/// Schreibt jeden Request mit, antwortet wie `clip-worker`
#[derive(Default)]
struct Recorder {
    requests: Mutex<Vec<HttpRequest>>,
    fail_video: bool,
}

impl HttpTransport for Recorder {
    fn send(&self, r: &HttpRequest) -> Result<HttpResponse, String> {
        self.requests.lock().unwrap().push(r.clone());
        let id = r.url.split("/upload/").nth(1).unwrap_or("").split('?').next().unwrap_or("").to_string();
        let (status, body) = match (r.method.as_str(), r.url.contains("?teil=")) {
            ("DELETE", _) => (200, json!({"ok": true, "revoked": id})),
            ("PUT", false) if self.fail_video => (500, json!({"ok": false, "error": "boom"})),
            ("PUT", false) => (201, json!({"ok": true, "url": format!("https://clips.example.com/c/{id}"), "teil": "video"})),
            ("PUT", true) => (201, json!({"ok": true, "url": format!("https://clips.example.com/c/{id}")})),
            _ => (405, json!({"ok": false})),
        };
        Ok(HttpResponse { status, body: serde_json::to_vec(&body).unwrap() })
    }
}

struct FakeRec {
    store: ClipStore,
    partial: PartialVideo,
}

impl ActiveVideoClip for FakeRec {
    fn id(&self) -> &str {
        &self.partial.clip.id
    }
    fn status(&self) -> VideoRecordStatus {
        VideoRecordStatus { elapsed_sec: 1.5, mic: true, frames: 45, ..Default::default() }
    }
    fn stop(self: Box<Self>) -> Result<(Clip, Option<String>), String> {
        // wie der Windows-Recorder: Studio-Bild → PNG, MP4 im Entwurf, dann finalize
        let mut r = StudioRenderer::new(StudioStyle::Obsidian, 64, 36, 64, 36);
        let src = vec![200u8; 64 * 36 * 4];
        let mut out = vec![0u8; 64 * 36 * 4];
        r.render(&src, 64 * 4, 0.1, &[ClickEvent { t: 0., nx: 0.5, ny: 0.5 }], None, &mut out);
        std::fs::write(self.partial.video_path(), tiny_mp4()).map_err(|e| e.to_string())?;
        let finish = VideoFinish {
            duration_sec: 61.6,
            width: 1280,
            height: 720,
            transcript: "Hier sieht man den Fehler im Header.".into(),
            thumb_png: Some(clip_studio::encode_thumb_png(64, 36, &out).unwrap()),
        };
        let clip = self.store.finalize_video(&self.partial, finish).map_err(|e| e.to_string())?;
        Ok((clip, None))
    }
    fn cancel(self: Box<Self>) {
        let _ = self.store.discard_partial(&self.partial);
    }
}

struct FakeRuntime {
    transport: Arc<Recorder>,
    last_request: Mutex<Option<VideoRecordRequest>>,
}

impl ClipRuntime for FakeRuntime {
    fn shot_contexts(&self, _target: &tell_win::extensions::ShotTarget) -> Vec<tell_win::appshot::ShotContext> {
        vec![tell_win::appshot::ShotContext { exe: Some("code.exe".into()), ..Default::default() }]
    }
    fn capture(&self, _target: &tell_win::extensions::ShotTarget) -> Result<(String, Vec<u8>), String> {
        Ok(("Editor".into(), tell_win::clips::encode_png(1, 1, &[1, 2, 3, 255]).unwrap()))
    }
    fn copy_clip(&self, _markdown: &str, _png: &Path) -> Result<(), String> {
        Ok(())
    }
    fn start_video(
        &self,
        store: &ClipStore,
        partial: PartialVideo,
        request: &VideoRecordRequest,
    ) -> Result<Box<dyn ActiveVideoClip>, String> {
        *self.last_request.lock().unwrap() = Some(request.clone());
        Ok(Box::new(FakeRec { store: store.clone(), partial }))
    }
    fn share_transport(&self) -> Option<Arc<dyn HttpTransport>> {
        Some(self.transport.clone())
    }
}

fn app_for(home: &Path, transport: Arc<Recorder>) -> (App, Arc<FakeRuntime>) {
    let runtime = Arc::new(FakeRuntime { transport, last_request: Mutex::new(None) });
    let exts = Extensions { clips: Some(Arc::new(ClipsExtension::new(home, runtime.clone()))), ..Default::default() };
    (App::new(home, Arc::new(NoPlatform), exts), runtime)
}

fn wait_share(app: &App, id: &str) -> Value {
    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        let s = app.route("GET", &format!("/api/clips/{id}/share"), &Value::Null).unwrap();
        if s["state"] != "uploading" || Instant::now() > deadline {
            return s;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
}

/// Fragt die Oberfläche genau dann nach, wenn der Upload fertig wird, darf kein „none“ herauskommen (Detail und Liste).
#[test]
fn finishing_upload_never_reads_as_not_shared() {
    let tmp = tempfile::tempdir().unwrap();
    let (app, _) = app_for(tmp.path(), Arc::new(Recorder::default()));
    let id = record_clip(&app, json!({"title": "Wettlauf"}));
    app.route("POST", "/api/clips/worker", &json!({"url": "https://clips.example.com", "token": "geheim"})).unwrap();
    for round in 0..200 {
        app.route("POST", &format!("/api/clips/{id}/share"), &Value::Null).unwrap();
        loop {
            let s = app.route("GET", &format!("/api/clips/{id}/share"), &Value::Null).unwrap();
            let listed = app.route("GET", "/api/clips", &Value::Null).unwrap()["items"][0]["shareState"].clone();
            assert!(s["state"] == "uploading" || s["state"] == "shared", "Runde {round}: {s}");
            assert!(listed == "uploading" || listed == "shared", "Runde {round}, Liste: {listed}");
            if s["state"] == "shared" && listed == "shared" {
                break;
            }
        }
        app.route("DELETE", &format!("/api/clips/{id}/share"), &Value::Null).unwrap();
    }
}

fn record_clip(app: &App, body: Value) -> String {
    let started = app.route("POST", "/api/clips/record/start", &body).unwrap();
    let id = started["recording"]["id"].as_str().unwrap().to_string();
    let stopped = app.route("POST", "/api/clips/record/stop", &Value::Null).unwrap();
    assert_eq!(stopped["item"]["id"], id);
    id
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

#[test]
fn record_list_share_revoke_over_routes() {
    let tmp = tempfile::tempdir().unwrap();
    let transport = Arc::new(Recorder::default());
    let (app, runtime) = app_for(tmp.path(), transport.clone());

    // Aufnahme: start → status → zweiter Start abgelehnt → stop
    let started = app
        .route("POST", "/api/clips/record/start", &json!({"mode": "window", "title": "Bug: Header ü/1", "camera": true}))
        .unwrap();
    let id = started["recording"]["id"].as_str().unwrap().to_string();
    assert_eq!(started["recording"]["frames"], 45);
    let req = runtime.last_request.lock().unwrap().clone().unwrap();
    assert_eq!((req.mode.as_str(), req.camera, req.mic, req.studio_style), ("window", true, true, StudioStyle::Obsidian));
    let status = app.route("GET", "/api/clips/record/status", &Value::Null).unwrap();
    assert_eq!(status["recording"]["id"], id);
    let busy = app.route("POST", "/api/clips/record/start", &json!({})).unwrap_err();
    assert_eq!(busy.0, 409);
    // Laufende Aufnahme lässt sich nicht löschen und taucht nicht als wiederherstellbar auf
    assert_eq!(app.route("DELETE", &format!("/api/clips/{id}"), &Value::Null).unwrap_err().0, 409);
    assert!(app.route("GET", "/api/clips", &Value::Null).unwrap()["recoverable"].as_array().unwrap().is_empty());
    let stopped = app.route("POST", "/api/clips/record/stop", &Value::Null).unwrap();
    let item = &stopped["item"];
    assert_eq!(item["kind"], "video");
    assert_eq!(item["privacy"], "standard");
    assert_eq!(item["videoUrl"], format!("/api/clips/{id}/video"));
    assert_eq!(item["shareState"], "none");
    assert!(app.route("GET", "/api/clips/record/status", &Value::Null).unwrap()["recording"].is_null());
    assert_eq!(app.route("GET", "/api/clips", &Value::Null).unwrap()["items"].as_array().unwrap().len(), 1);

    // Ohne Worker: 409, ohne Request
    assert_eq!(app.route("POST", &format!("/api/clips/{id}/share"), &Value::Null).unwrap_err().0, 409);
    assert!(transport.requests.lock().unwrap().is_empty());
    // Worker einrichten (nur https)
    assert_eq!(app.route("POST", "/api/clips/worker", &json!({"url": "http://clips.example.com", "token": "t"})).unwrap_err().0, 400);
    let w = app.route("POST", "/api/clips/worker", &json!({"url": "https://clips.example.com/", "token": "geheim"})).unwrap();
    assert_eq!(w["host"], "clips.example.com");
    assert!(!serde_json::to_string(&app.route("GET", "/api/clips/worker", &Value::Null).unwrap()).unwrap().contains("geheim"));

    // Teilen: Video, Poster, meta.json mit genau den Headern des Workers
    app.route("POST", &format!("/api/clips/{id}/share"), &Value::Null).unwrap();
    let s = wait_share(&app, &id);
    assert_eq!(s["state"], "shared", "{s}");
    let url = s["url"].as_str().unwrap().to_string();
    let reqs = transport.requests.lock().unwrap().clone();
    assert_eq!(reqs.len(), 3);
    let share_id = reqs[0].url.strip_prefix("https://clips.example.com/upload/").unwrap().to_string();
    assert!(clip_share::valid_share_id(&share_id) && share_id.len() == 22);
    assert_ne!(share_id, id, "Link verrät die lokale ID nicht");
    assert_eq!(url, format!("https://clips.example.com/c/{share_id}"));
    let v = &reqs[0];
    assert_eq!(v.method, "PUT");
    assert_eq!(v.header("Authorization"), Some("Bearer geheim"));
    assert_eq!(v.header("Content-Type"), Some("video/mp4"));
    assert_eq!(v.header("X-Tell-Title"), Some("Bug%3A%20Header%20%C3%BC%2F1"));
    assert_eq!(v.header("X-Tell-Lang"), Some("de"));
    assert_eq!(v.header("X-Tell-Seconds"), Some("62"));
    assert_eq!(v.header("X-Tell-Width"), Some("1280"));
    assert_eq!(v.header("X-Tell-Height"), Some("720"));
    assert_eq!(v.header("X-Tell-Privacy"), Some("standard"));
    assert!(v.header("X-Tell-Recorded").unwrap().ends_with('Z'));
    assert!(matches!(&v.body, HttpBody::File(p) if p.ends_with("video.mp4")));
    assert_eq!(reqs[1].url, format!("https://clips.example.com/upload/{share_id}?teil=poster"));
    assert_eq!(reqs[1].header("Content-Type"), Some("image/png"));
    assert!(matches!(&reqs[1].body, HttpBody::Bytes(b) if b.starts_with(b"\x89PNG")));
    assert_eq!(reqs[2].url, format!("https://clips.example.com/upload/{share_id}?teil=meta"));
    let HttpBody::Bytes(meta) = &reqs[2].body else { panic!("meta ohne Body") };
    let meta: Value = serde_json::from_slice(meta).unwrap();
    assert_eq!(meta["title"], "Bug: Header ü/1");
    assert_eq!(meta["transcript"][0]["text"], "Hier sieht man den Fehler im Header.");
    assert_eq!(app.route("GET", "/api/clips", &Value::Null).unwrap()["items"][0]["shareUrl"], url);

    // Profil auf lokal: Link wird beim Worker widerrufen, Siegel liegt
    let local = app.route("POST", &format!("/api/clips/{id}/privacy"), &json!({"privacy": "local"})).unwrap();
    assert_eq!(local["item"]["privacy"], "local");
    assert!(local["item"]["shareUrl"].is_null());
    let reqs = transport.requests.lock().unwrap().clone();
    assert_eq!(reqs.len(), 4);
    assert_eq!((reqs[3].method.as_str(), reqs[3].url.as_str()), ("DELETE", format!("https://clips.example.com/upload/{share_id}").as_str()));
    assert!(tmp.path().join("data/clips").join(&id).join(SEAL_FILE).is_file());
    // Lokal: 403, kein weiterer Request
    let denied = app.route("POST", &format!("/api/clips/{id}/share"), &Value::Null).unwrap_err();
    assert_eq!(denied.0, 403);
    assert_eq!(transport.requests.lock().unwrap().len(), 4);

    // Zurück auf Standard, erneut teilen (neue ID, die alte ist beim Worker verbrannt), dann widerrufen
    app.route("POST", &format!("/api/clips/{id}/privacy"), &json!({"privacy": "standard"})).unwrap();
    app.route("POST", &format!("/api/clips/{id}/share"), &Value::Null).unwrap();
    assert_eq!(wait_share(&app, &id)["state"], "shared");
    let reqs = transport.requests.lock().unwrap().clone();
    assert_eq!(reqs.len(), 7);
    assert!(!reqs[4].url.contains(&share_id));
    let revoked = app.route("DELETE", &format!("/api/clips/{id}/share"), &Value::Null).unwrap();
    assert_eq!(revoked["item"]["shareState"], "none");
    assert_eq!(transport.requests.lock().unwrap().last().unwrap().method, "DELETE");

    // Löschen
    app.route("DELETE", &format!("/api/clips/{id}"), &Value::Null).unwrap();
    assert!(app.route("GET", "/api/clips", &Value::Null).unwrap()["items"].as_array().unwrap().is_empty());
}

#[test]
fn confidential_and_sealed_clips_never_touch_the_network() {
    let tmp = tempfile::tempdir().unwrap();
    let transport = Arc::new(Recorder::default());
    let (app, _) = app_for(tmp.path(), transport.clone());
    app.route("POST", "/api/clips/worker", &json!({"url": "https://clips.example.com", "token": "geheim"})).unwrap();
    let id = record_clip(&app, json!({"privacy": "kunde"}));
    let item = app.route("GET", &format!("/api/clips/{id}"), &Value::Null).unwrap();
    assert_eq!(item["item"]["privacy"], "confidential");
    assert_eq!(app.route("POST", &format!("/api/clips/{id}/share"), &Value::Null).unwrap_err().0, 403);

    // Nur die Sperrmarke (clip.json sagt standard): trotzdem gesperrt
    let store = ClipStore::new(tmp.path());
    let id2 = record_clip(&app, json!({}));
    std::fs::write(store.dir(&id2).unwrap().join(SEAL_FILE), b"local").unwrap();
    let config = WorkerConfig::new("https://clips.example.com", "geheim").unwrap();
    let err = clip_share::upload_clip(&store, &id2, Some(&config), transport.as_ref(), "de").unwrap_err();
    assert!(matches!(err, ShareError::PrivacyBlocked(_)));
    assert_eq!(app.route("POST", &format!("/api/clips/{id2}/share"), &Value::Null).unwrap_err().0, 403);
    assert!(transport.requests.lock().unwrap().is_empty(), "kein einziger Request");
}

#[test]
fn failed_upload_is_rolled_back_and_cancel_discards() {
    let tmp = tempfile::tempdir().unwrap();
    let transport = Arc::new(Recorder { fail_video: true, ..Default::default() });
    let (app, _) = app_for(tmp.path(), transport.clone());
    app.route("POST", "/api/clips/worker", &json!({"url": "https://clips.example.com", "token": "geheim"})).unwrap();
    let id = record_clip(&app, json!({"studioStyle": "original"}));
    app.route("POST", &format!("/api/clips/{id}/share"), &Value::Null).unwrap();
    let s = wait_share(&app, &id);
    assert_eq!(s["state"], "error");
    assert!(s["error"].as_str().unwrap().contains("500"));
    let reqs = transport.requests.lock().unwrap().clone();
    assert_eq!(reqs.iter().map(|r| r.method.as_str()).collect::<Vec<_>>(), ["PUT", "DELETE"]);
    let clip = ClipStore::new(tmp.path()).get(&id).unwrap();
    assert_eq!((clip.share_id, clip.share_url, clip.studio_style), (None, None, StudioStyle::Original));

    // Abbrechen: nichts bleibt liegen
    let started = app.route("POST", "/api/clips/record/start", &json!({})).unwrap();
    let cid = started["recording"]["id"].as_str().unwrap().to_string();
    app.route("POST", "/api/clips/record/cancel", &Value::Null).unwrap();
    assert!(!tmp.path().join("data/clips").join(cid).exists());
    assert_eq!(app.route("POST", "/api/clips/record/stop", &Value::Null).unwrap_err().0, 409);
}

#[test]
fn video_is_served_with_range_and_query_token() {
    let tmp = tempfile::tempdir().unwrap();
    let (app, _) = app_for(tmp.path(), Arc::default());
    let id = record_clip(&app, json!({}));
    // App-Shot daneben bleibt unverändert nutzbar
    let shot = app.route("POST", "/api/clips/capture", &json!({"mode": "screen", "note": "n"})).unwrap();
    let sid = shot["item"]["id"].as_str().unwrap().to_string();
    assert_eq!(shot["item"]["kind"], "shot");

    let server = Server::start(app).unwrap();
    let authority = server.url.strip_prefix("http://").unwrap().to_string();
    let raw = |path: &str, extra: &str| -> Vec<u8> {
        let mut s = TcpStream::connect(&authority).unwrap();
        write!(s, "GET {path} HTTP/1.1\r\nHost: {authority}\r\n{extra}\r\n").unwrap();
        let mut buf = Vec::new();
        s.read_to_end(&mut buf).unwrap();
        buf
    };
    let html = String::from_utf8(raw(&server.ui_path, "")).unwrap();
    let token = html.split("name=\"tell-token\" content=\"").nth(1).unwrap().split('"').next().unwrap().to_string();
    let split = |r: &[u8]| -> (String, Vec<u8>) {
        let i = r.windows(4).position(|w| w == b"\r\n\r\n").unwrap() + 4;
        (String::from_utf8(r[..i].to_vec()).unwrap(), r[i..].to_vec())
    };
    let mp4 = tiny_mp4();

    assert!(raw(&format!("/api/clips/{id}/video"), "").starts_with(b"HTTP/1.1 401"));
    let (head, body) = split(&raw(&format!("/api/clips/{id}/video?token={token}"), ""));
    assert!(head.starts_with("HTTP/1.1 200"), "{head}");
    assert!(head.contains("Content-Type: video/mp4") && head.contains("Accept-Ranges: bytes"));
    assert_eq!(body, mp4);
    clip_share::validate_mp4_bytes(&body).unwrap();

    let (head, body) = split(&raw(&format!("/api/clips/{id}/video?token={token}"), "Range: bytes=8-23\r\n"));
    assert!(head.starts_with("HTTP/1.1 206"), "{head}");
    assert!(head.contains(&format!("Content-Range: bytes 8-23/{}", mp4.len())));
    assert_eq!(body, &mp4[8..24]);
    let (head, body) = split(&raw(&format!("/api/clips/{id}/video?token={token}"), "Range: bytes=-10\r\n"));
    assert!(head.starts_with("HTTP/1.1 206"));
    assert_eq!(body, &mp4[mp4.len() - 10..]);
    let (head, _) = split(&raw(&format!("/api/clips/{id}/video?token={token}"), &format!("Range: bytes={}-\r\n", mp4.len())));
    assert!(head.starts_with("HTTP/1.1 416"), "{head}");
    assert!(head.contains(&format!("Content-Range: bytes */{}", mp4.len())));

    // Vorschaubild über die alte /image-Route, App-Shot wie bisher
    let (head, body) = split(&raw(&format!("/api/clips/{id}/image?token={token}"), ""));
    assert!(head.starts_with("HTTP/1.1 200") && body.starts_with(b"\x89PNG"));
    let (head, body) = split(&raw(&format!("/api/clips/{sid}/image?token={token}"), ""));
    assert!(head.starts_with("HTTP/1.1 200") && body.starts_with(b"\x89PNG"));
    assert!(raw(&format!("/api/clips/{sid}/video?token={token}"), "").starts_with(b"HTTP/1.1 404"));
}

#[test]
fn range_parser_matches_clip_worker() {
    assert_eq!(parse_range(None, 100), None);
    assert_eq!(parse_range(Some("bytes=0-"), 100), Some(Ok((0, 100))));
    assert_eq!(parse_range(Some("bytes=10-19"), 100), Some(Ok((10, 10))));
    assert_eq!(parse_range(Some("bytes=90-500"), 100), Some(Ok((90, 10))));
    assert_eq!(parse_range(Some("bytes=-30"), 100), Some(Ok((70, 30))));
    assert_eq!(parse_range(Some("bytes=-300"), 100), Some(Ok((0, 100))));
    assert_eq!(parse_range(Some("bytes=100-"), 100), Some(Err(())));
    assert_eq!(parse_range(Some("bytes=-0"), 100), Some(Err(())));
    assert_eq!(parse_range(Some("bytes=20-10"), 100), None);
    assert_eq!(parse_range(Some("bytes=0-1,5-6"), 100), None);
    assert_eq!(parse_range(Some("items=0-1"), 100), None);
}

#[test]
fn recovery_after_crash_finalizes_or_keeps_audio() {
    let tmp = tempfile::tempdir().unwrap();
    let store = ClipStore::new(tmp.path());
    let p = store.begin_video("Absturz".into(), String::new(), ClipPrivacy::Standard, StudioStyle::Obsidian, 3.).unwrap();
    std::fs::write(p.video_path(), tiny_mp4()).unwrap();
    std::fs::write(p.audio_path(), tell_core::wav::encode(&vec![0i16; 96_000], 48_000)).unwrap();
    // Neustart: die Extension holt liegengebliebene Aufnahmen zurück
    let (app, _) = app_for(tmp.path(), Arc::default());
    let items = app.route("GET", "/api/clips", &Value::Null).unwrap();
    assert_eq!(items["items"][0]["id"], p.clip.id);
    assert_eq!(items["items"][0]["durationSec"], 2.0);

    // Nur Audio (MP4 kaputt): bleibt liegen und wird als wiederherstellbar gemeldet
    let q = store.begin_video("Nur Ton".into(), String::new(), ClipPrivacy::Standard, StudioStyle::Obsidian, 4.).unwrap();
    std::fs::write(q.video_path(), b"halb").unwrap();
    std::fs::write(q.audio_path(), tell_core::wav::encode(&vec![0i16; 48_000], 48_000)).unwrap();
    let (restarted, _) = app_for(tmp.path(), Arc::default());
    let items = restarted.route("GET", "/api/clips", &Value::Null).unwrap();
    assert_eq!(items["items"].as_array().unwrap().len(), 1);
    assert_eq!(items["recoverable"][0]["id"], q.clip.id);
    assert_eq!(items["recoverable"][0]["audioSec"], 1.0);
    assert!(store.partial_audio_path(&q.clip.id).unwrap().is_file());
}
