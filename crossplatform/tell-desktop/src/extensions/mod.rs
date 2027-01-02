//! Platform-neutral RPC extension adapters for Meetings, TellSync, and Clips.
//! OS-specific capture, loopback, clipboard and WinHTTP transport are injected by `win::mod`
//! so every route, JSON contract, privacy rule and auth gate is tested headlessly on all OSes.
//!
//! Aufteilung nach Zonen: `meetings.rs` (Meetings), `sync.rs` (TellSync), `clips.rs` (Clips und Videos). Hier liegen nur
//! gemeinsame Helfer; die Routen verteilt [`crate::server`] über [`Extension`](crate::server::Extension).

pub(crate) mod clips;
mod meetings;
mod sync;

pub use clips::*;
pub use meetings::*;
pub use sync::*;

use std::time::{SystemTime, UNIX_EPOCH};

fn epoch_sec() -> f64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs_f64()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::clips::encode_png;
    use crate::meetings::{Meeting, MeetingPrivacy, MeetingSession, Speaker};
    use crate::server::{App, Extensions, Platform, Server};
    use crate::sync::{SyncPairing, SyncReport};
    use serde_json::{json, Value};
    use std::io::{Read, Write};
    use std::net::TcpStream;
    use std::path::Path;
    use std::sync::{Arc, Mutex};

    struct FakePlatform;
    impl Platform for FakePlatform {}

    struct FakeActive {
        session: Option<MeetingSession>,
        id: String,
        title: String,
        started: f64,
        privacy: MeetingPrivacy,
    }
    impl ActiveMeetingHandle for FakeActive {
        fn id(&self) -> &str {
            &self.id
        }
        fn title(&self) -> &str {
            &self.title
        }
        fn started(&self) -> f64 {
            self.started
        }
        fn privacy(&self) -> MeetingPrivacy {
            self.privacy
        }
        fn levels(&self) -> (f32, f32, Option<String>) {
            (0.42, 0.25, None)
        }
        fn mark(&mut self, text: String) -> Result<(), String> {
            self.session
                .as_mut()
                .unwrap()
                .mark(1.5, text)
                .map_err(|e| e.to_string())
        }
        fn stop(mut self: Box<Self>) -> Result<(Meeting, Option<String>), String> {
            struct FakeAsr;
            impl tell_core::asr::AsrEngine for FakeAsr {
                fn name(&self) -> String {
                    "fake".into()
                }
                fn transcribe(
                    &self,
                    samples: &[f32],
                    _rate: u32,
                ) -> std::result::Result<String, tell_core::asr::AsrError> {
                    if samples.iter().any(|&s| s.abs() > 0.01) {
                        Ok("Hallo vom Windows-Meeting".into())
                    } else {
                        Ok(String::new())
                    }
                }
            }
            let engine: tell_core::asr::SharedEngine = Arc::new(FakeAsr);
            let m = self
                .session
                .take()
                .unwrap()
                .finish(Some(&engine))
                .map_err(|e| e.to_string())?;
            Ok((m, None))
        }
    }

    struct FakeLauncher;
    impl MeetingLauncher for FakeLauncher {
        fn start(&self, mut session: MeetingSession) -> Result<Box<dyn ActiveMeetingHandle>, String> {
            session
                .push(Speaker::Du, &[1000i16; 1600])
                .map_err(|e| e.to_string())?;
            let id = session.meeting().id.clone();
            let title = session.meeting().title.clone();
            let started = session.meeting().started;
            let privacy = session.meeting().privacy;
            Ok(Box::new(FakeActive {
                session: Some(session),
                id,
                title,
                started,
                privacy,
            }))
        }
    }

    struct FakeSyncRunner;
    impl SyncRunner for FakeSyncRunner {
        fn run_once(&self, _home: &Path, _pairing: &SyncPairing) -> Result<SyncReport, String> {
            Ok(SyncReport {
                uploaded: 2,
                downloaded: 1,
                quarantined: 0,
            })
        }
    }

    struct FakeClipRuntime {
        copied: Mutex<String>,
    }
    impl ClipRuntime for FakeClipRuntime {
        fn shot_target(&self, mode: &str) -> Result<ShotTarget, String> {
            Ok(if mode == "window" { ShotTarget::Window(7) } else { ShotTarget::Screen })
        }
        fn shot_contexts(&self, _target: &ShotTarget) -> Vec<crate::appshot::ShotContext> {
            vec![crate::appshot::ShotContext { exe: Some("code.exe".into()), ..Default::default() }]
        }
        fn capture(&self, target: &ShotTarget) -> Result<(String, Vec<u8>), String> {
            let png = encode_png(2, 2, &[255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 255, 255, 255, 255])
                .map_err(|e| e.to_string())?;
            let mode = if matches!(target, ShotTarget::Window(_)) { "window" } else { "screen" };
            Ok((format!("Fenster ({mode})"), png))
        }
        fn copy_clip(&self, markdown: &str, _png_path: &Path) -> Result<(), String> {
            *self.copied.lock().unwrap() = markdown.to_string();
            Ok(())
        }
    }

    #[test]
    fn full_w1_w2_w3_end_to_end_http_and_extensions() {
        let tmp = tempfile::tempdir().unwrap();
        let copied = Arc::new(FakeClipRuntime {
            copied: Mutex::new(String::new()),
        });
        let exts = Extensions {
            meetings: Some(Arc::new(MeetingsExtension::new(
                tmp.path(),
                Arc::new(FakeLauncher),
            ))),
            sync: Some(Arc::new(SyncExtension::new(
                tmp.path(),
                Arc::new(FakeSyncRunner),
            ))),
            clips: Some(Arc::new(ClipsExtension::new(tmp.path(), copied.clone()))),
        };
        let app = App::new(tmp.path(), Arc::new(FakePlatform), exts);

        // 1. Meetings: start local -> live status -> marker -> stop -> promote -> delete
        let started = app
            .route(
                "POST",
                "/api/meetings/start",
                &json!({"privacy": "local", "mode": "audio", "consent": {"confirmed": true, "by": "verbal"}, "title": "Kundencall"}),
            )
            .unwrap();
        let mid = started["active"]["id"].as_str().unwrap().to_string();
        assert_eq!(
            app.route("GET", "/api/status", &Value::Null).unwrap()["meetingActive"],
            true
        );
        app.route(
            "POST",
            &format!("/api/meetings/{mid}/marker"),
            &json!({"text": "Beschluss"}),
        )
        .unwrap();
        let stopped = app.route("POST", "/api/meetings/stop", &Value::Null).unwrap();
        assert_eq!(stopped["meeting"]["id"], mid);
        assert_eq!(stopped["meeting"]["privacy"], "local");
        assert_eq!(stopped["meeting"]["markers"][0]["text"], "Beschluss");
        assert_eq!(
            app.route("GET", "/api/status", &Value::Null).unwrap()["meetingActive"],
            false
        );

        assert_eq!(app.route(
            "POST",
            &format!("/api/meetings/{mid}/privacy"),
            &json!({"privacy": "standard"}),
        ).unwrap_err().0, 403);
        assert_eq!(
            app.route("GET", &format!("/api/meetings/{mid}"), &Value::Null)
                .unwrap()["meeting"]["privacy"],
            "local"
        );
        assert!(app
            .route(
                "POST",
                &format!("/api/meetings/{mid}/privacy"),
                &json!({"privacy": "local"})
            )
            .is_err());
        app.route("DELETE", &format!("/api/meetings/{mid}"), &Value::Null)
            .unwrap();

        // 2. Sync: create -> QR + status flag (never the mnemonic words) -> sync now -> disable -> pair back
        let s0 = app.route("GET", "/api/sync", &Value::Null).unwrap();
        assert_eq!(s0["enabled"], false);
        assert_eq!(s0["hasRecoveryKey"], false);
        assert!(s0.get("words").is_none());
        let s1 = app
            .route("POST", "/api/sync/create", &json!({}))
            .unwrap();
        assert_eq!(s1["enabled"], true);
        let shown = app.route("POST", "/api/sync/pairing", &Value::Null).unwrap();
        assert!(shown["qrSvg"].as_str().unwrap().starts_with("<svg"));
        assert_eq!(s1["hasRecoveryKey"], true);
        assert!(s1.get("words").is_none(), "status_json darf die 12 Wörter nie ausgeben");
        let recovery: Vec<&str> = s1["recovery_words"]
            .as_array()
            .expect("Create-Antwort liefert die 12 Wörter einmalig")
            .iter()
            .map(|w| w.as_str().unwrap())
            .collect();
        assert_eq!(recovery.len(), 12);
        let uri = shown["pairingUri"].as_str().unwrap();
        let phrase = uri
            .trim_start_matches("tell-sync://v1/")
            .split('-')
            .collect::<Vec<_>>()
            .join(" ");
        assert_eq!(recovery.join(" "), phrase);
        let status = app.route("GET", "/api/sync", &Value::Null).unwrap();
        assert_eq!(status["hasRecoveryKey"], true);
        assert!(status.get("words").is_none(), "auch der Statusabruf enthält keine Wörter");
        assert!(status.get("recovery_words").is_none());
        assert!(status.get("pairingUri").is_none() && status.get("qrSvg").is_none(), "der Link enthält die Wörter");
        assert!(!status.to_string().contains("\"words\""));
        assert!(!status.to_string().contains("\"recovery_words\""));
        let alias = app.route("GET", "/api/sync/status", &Value::Null).unwrap();
        assert_eq!(alias["hasRecoveryKey"], true);
        assert!(!alias.to_string().contains("\"recovery_words\""));
        assert!(
            app.route("POST", "/api/sync/recovery-words", &json!({})).is_err(),
            "ohne ausdrückliche Bestätigung keine Wörter"
        );
        assert!(app
            .route("POST", "/api/sync/recovery-words", &json!({"confirm": false}))
            .is_err());
        let revealed = app
            .route("POST", "/api/sync/recovery-words", &json!({"confirm": true}))
            .unwrap();
        assert_eq!(revealed["recovery_words"].as_array().unwrap().len(), 12);
        assert_eq!(
            revealed["recovery_words"].as_array().unwrap().iter().map(|w| w.as_str().unwrap()).collect::<Vec<_>>(),
            recovery
        );
        assert_eq!(
            app.route("GET", "/api/status", &Value::Null).unwrap()["syncEnabled"],
            true
        );
        let synced = app.route("POST", "/api/sync/now", &Value::Null).unwrap();
        assert_eq!(synced["uploaded"], 2);
        app.route("POST", "/api/sync/disable", &Value::Null).unwrap();
        assert_eq!(
            app.route("GET", "/api/status", &Value::Null).unwrap()["syncEnabled"],
            false
        );
        let s2 = app
            .route("POST", "/api/sync/pair", &json!({"input": phrase}))
            .unwrap();
        assert_eq!(s2["enabled"], true);
        assert_eq!(app.route("POST", "/api/sync/pairing", &Value::Null).unwrap()["pairingUri"], shown["pairingUri"]);

        // 3. Clips: capture -> list -> copy -> authenticated PNG over real HTTP server -> delete
        let cap = app
            .route(
                "POST",
                "/api/clips/capture",
                &json!({"mode": "window", "note": "Header-Bug"}),
            )
            .unwrap();
        let cid = cap["item"]["id"].as_str().unwrap().to_string();
        app.route("POST", &format!("/api/clips/{cid}/copy"), &Value::Null)
            .unwrap();
        assert!(copied.copied.lock().unwrap().contains("Header-Bug"));

        let server = Server::start(app).unwrap();
        let authority = server.url.strip_prefix("http://").unwrap().to_string();
        let get_raw = |path: &str| -> Vec<u8> {
            let mut s = TcpStream::connect(&authority).unwrap();
            write!(s, "GET {path} HTTP/1.1\r\nHost: {authority}\r\n\r\n").unwrap();
            let mut buf = Vec::new();
            s.read_to_end(&mut buf).unwrap();
            buf
        };
        let root_str = String::from_utf8(get_raw(&server.ui_path)).unwrap();
        assert!(root_str.starts_with("HTTP/1.1 200"));
        assert!(!root_str.contains("__TELL_TOKEN__"));
        let token = root_str
            .split("name=\"tell-token\" content=\"")
            .nth(1)
            .unwrap()
            .split('"')
            .next()
            .unwrap();
        assert_eq!(token.len(), 64);

        // Clip image without token -> 401
        let unauth = get_raw(&format!("/api/clips/{cid}/image"));
        assert!(unauth.starts_with(b"HTTP/1.1 401"));
        // Clip image with ?token= -> 200 image/png with valid PNG signature
        let auth_img = get_raw(&format!("/api/clips/{cid}/image?token={token}"));
        assert!(auth_img.starts_with(b"HTTP/1.1 200"));
        let split = auth_img
            .windows(4)
            .position(|w| w == b"\r\n\r\n")
            .unwrap()
            + 4;
        assert!(auth_img[split..].starts_with(b"\x89PNG\r\n\x1a\n"));
    }
}
