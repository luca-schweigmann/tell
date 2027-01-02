//! Tell mit echter Meetings-Erweiterung und echtem Loopback-Server über einem Wegwerf-Ordner, ohne Aufnahme. Genutzt von
//! `tests/agent_writeback_mbt.rs` und `examples/agent-notes-e2e.rs`.

use serde_json::{json, Value};
use std::{path::Path, sync::Arc};
use tell_win::{
    extensions::{ActiveMeetingHandle, MeetingLauncher, MeetingsExtension},
    meetings::MeetingSession,
    server::{App, Extensions, Platform, Server},
};

struct Quiet;
impl Platform for Quiet {
    fn status(&self) -> Value {
        json!({"engineReady": true, "modelLoaded": true, "recording": false, "busy": false})
    }
}
struct NoCapture;
impl MeetingLauncher for NoCapture {
    fn start(&self, _: MeetingSession) -> Result<Box<dyn ActiveMeetingHandle>, String> {
        Err("Dieser Test nimmt nie auf.".into())
    }
}

pub fn serve(home: &Path) -> Server {
    tell_win::sync::dpapi::install();
    let meetings = MeetingsExtension::new(home, Arc::new(NoCapture));
    let app = App::new(home, Arc::new(Quiet), Extensions { meetings: Some(Arc::new(meetings)), ..Default::default() });
    app.route("POST", "/api/config", &json!({"onboardingDone": true})).unwrap();
    Server::start(app).unwrap()
}
