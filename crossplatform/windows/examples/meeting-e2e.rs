//! Browser fixture for the production loopback UI. Only capture and speech recognition
//! are synthetic. Start one local and one standard meeting and type a note in each.
use serde_json::json;
use std::{
    fs,
    io::{BufRead, BufReader, Read, Write},
    net::{TcpListener, TcpStream},
    sync::{
        atomic::{AtomicUsize, Ordering},
        Arc,
    },
    time::{Duration, Instant},
};
use tell_core::asr::{AsrEngine, AsrError, SharedEngine};
use tell_win::{
    extensions::{ActiveMeetingHandle, MeetingLauncher, MeetingsExtension},
    mcp::{Area, McpAccess},
    meetings::{Meeting, MeetingPrivacy, MeetingSession, MeetingStore, Speaker},
    server::{App, Extensions, Platform, Server},
};

struct Fixture;
impl Platform for Fixture {}
impl AsrEngine for Fixture {
    fn name(&self) -> String {
        "synthetic".into()
    }
    fn transcribe(&self, pcm: &[f32], rate: u32) -> Result<String, AsrError> {
        assert_eq!(rate, 16000);
        assert!(pcm.iter().any(|x| x.abs() > 0.1));
        Ok("Synthetischer Test".into())
    }
}
struct Capture(MeetingSession, Arc<AtomicUsize>);
impl ActiveMeetingHandle for Capture {
    fn id(&self) -> &str {
        &self.0.meeting().id
    }
    fn title(&self) -> &str {
        &self.0.meeting().title
    }
    fn privacy(&self) -> MeetingPrivacy {
        self.0.meeting().privacy
    }
    fn started(&self) -> f64 {
        self.0.meeting().started
    }
    fn levels(&self) -> (f32, f32, Option<String>) {
        (0.5, 0., None)
    }
    fn mark(&mut self, text: String) -> Result<(), String> {
        self.0.mark(0., text).map_err(|e| e.to_string())
    }
    fn write_note(&mut self, _: &str, _: &str, _: f64) -> Result<(), String> {
        self.1.fetch_add(1, Ordering::SeqCst);
        Err("Test: Notiz konnte nicht gespeichert werden".into())
    }
    fn stop(self: Box<Self>) -> Result<(Meeting, Option<String>), String> {
        let warning = Some("Bluetooth getrennt · Systemton fehlt".to_string());
        let engine: SharedEngine = Arc::new(Fixture);
        let m = self
            .0
            .finish_with_warning(Some(&engine), warning.clone())
            .map_err(|e| e.to_string())?;
        Ok((m, warning))
    }
}
struct Launcher(Arc<AtomicUsize>);
impl MeetingLauncher for Launcher {
    fn start(&self, mut session: MeetingSession) -> Result<Box<dyn ActiveMeetingHandle>, String> {
        session
            .push(Speaker::Du, &[8000; 16000])
            .map_err(|e| e.to_string())?;
        Ok(Box::new(Capture(session, self.0.clone())))
    }
}
fn main() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path();
    let receiver = TcpListener::bind("127.0.0.1:0").unwrap();
    receiver.set_nonblocking(true).unwrap();
    fs::create_dir(home.join("webhook-secrets")).unwrap();
    tell_core::fsutil::write_atomic(&home.join("webhook-secrets/e2e"), b"0123456789abcdef")
        .unwrap();
    fs::write(home.join("webhooks.json"),json!({"schema":1,"endpoints":[{"id":"probe","url":format!("http://{}/probe",receiver.local_addr().unwrap()),"enabled":true,"secret_ref":"e2e","events":["meeting.started","meeting.completed","meeting.failed","transcript.ready"]}]}).to_string()).unwrap();
    // Der Bereich ist offen: Nur das Datenschutzprofil hält das lokale Meeting zurück
    McpAccess::set_area(home, Area::Meetings, true).unwrap();
    let attempts = Arc::new(AtomicUsize::new(0));
    let ext = MeetingsExtension::new(home, Arc::new(Launcher(attempts.clone())));
    let app = App::new(
        home,
        Arc::new(Fixture),
        Extensions {
            meetings: Some(Arc::new(ext)),
            ..Default::default()
        },
    );
    app.route(
        "POST",
        "/api/config",
        &json!({"onboardingDone":true,"meetingPrivacy":"local"}),
    )
    .unwrap();
    let server = Server::start(app).unwrap();
    println!("{}{}#/meetings/neu", server.url, server.ui_path);
    let store = MeetingStore::new(home);
    let deadline = Instant::now() + Duration::from_secs(600);
    let mut verified_local = false;
    let mut received = String::new();
    while Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(100));
        while let Ok((mut s, _)) = receiver.accept() {
            assert!(verified_local, "unexpected delivery while locked");
            s.set_read_timeout(Some(Duration::from_secs(1))).unwrap();
            let mut reader = BufReader::new(&s);
            let mut length = None;
            for line in reader.by_ref().lines() {
                let line = line.unwrap();
                if line.is_empty() {
                    break;
                }
                if let Some(n) = line.to_ascii_lowercase().strip_prefix("content-length:") {
                    length = Some(n.trim().parse::<usize>().unwrap());
                }
            }
            let mut body = vec![0; length.unwrap()];
            reader.read_exact(&mut body).unwrap();
            received.push_str(std::str::from_utf8(&body).unwrap());
            s.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                .unwrap();
        }
        let Some(m) = store
            .list()
            .unwrap()
            .into_iter()
            .find(|m| m.finished && !m.notes.is_empty() && m.exportable() == verified_local)
        else {
            continue;
        };
        assert_eq!(
            m.lifecycle.as_ref().unwrap().phase,
            tell_core::meeting::Phase::PartialRecovery
        );
        assert!(m.capture_warning.is_some() && m.notes.len() == 1 && m.segments.len() == 1);
        if !verified_local {
            assert!(tell_core::webhooks::log(home).is_empty() && received.is_empty());
            assert!(m.to_markdown().is_empty());
            assert!(attempts.swap(0, Ordering::SeqCst) > 0);
            println!("LOCAL PASS: failed live note rescued, partial, 0 connections, 0 bytes, empty outbox");
            verified_local = true;
        } else if ["meeting.started", "meeting.completed", "meeting.failed"]
            .iter()
            .all(|e| received.contains(e))
        {
            assert!(attempts.load(Ordering::SeqCst) > 0 && !received.contains("transcript.ready"));
            McpAccess::share_meeting(home, &m).unwrap();
            let key = "a".repeat(64);
            tell_core::fsutil::write_atomic(&home.join("agent-api.token"), key.as_bytes()).unwrap();
            let addr = server.url.trim_start_matches("http://");
            let mut socket = TcpStream::connect(addr).unwrap();
            let body = json!({"ts_sec":0.5,"text":"Probe"}).to_string();
            write!(socket,"POST /v1/meetings/{}/markers HTTP/1.1\r\nHost: {addr}\r\nAuthorization: Bearer {key}\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{body}",m.id,body.len()).unwrap();
            let mut response = String::new();
            socket.read_to_string(&mut response).unwrap();
            assert!(response.starts_with("HTTP/1.1 200"));
            assert_eq!(store.exportable().unwrap()[0].markers[0].text, "Probe");
            println!("STANDARD PASS: failed live note rescued, partial, marker 200 persisted, started/completed/failed received");
            return;
        }
    }
    panic!("Browser flow incomplete");
}
