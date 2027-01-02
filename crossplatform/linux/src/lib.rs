//! Tell für Linux: hängt den gemeinsamen App-Server `tell-desktop` in die CLI des Kerns ein. `tell ui` zeigt damit dieselbe
//! Oberfläche und bedient dieselben Routen (`/api`, `/v1`, `/mcp`) wie Tell für Windows; `tell mcp` bekommt seine Werkzeuge dazu.
//!
//! Aufnehmen, Erkennen und Einfügen bleibt Sache des Dienstes (`tell daemon`), die Oberfläche fragt ihn über seinen Socket
//! ([`platform::LinuxPlatform`]). Ohne Dienst sagt sie das und zeigt weiter Verlauf, Wörterbuch und Einstellungen.
//!
//! Geräte-Sync ([`sync`]) läuft wie unter Windows, mit dem Schlüsselbund der Sitzung und `curl`.
//! Meetings nimmt die Oberfläche selbst auf ([`meetings`], [`linux_capture`]), nur nach bestätigtem Einverständnis.
//!
//! Videos und App-Shots ([`clips`], [`clip_video`]) macht sie mit den Werkzeugen des Desktops (`grim`, `wf-recorder`, `ffmpeg` …);
//! fehlt eins, nennt die Antwort es beim Namen.
#![cfg(unix)]

pub mod clip_http;
pub mod clip_video;
pub mod clipboard;
pub mod clips;
pub mod dbus;
pub mod linux_capture;
pub mod meetings;
pub mod platform;
pub mod relay_http;
pub mod sealer;
pub mod sync;

use platform::LinuxPlatform;
use serde_json::Value;
use std::{io, path::Path, sync::Arc};
use tell_core::cli::{Ctx, Desktop, RunningUi};
use tell_desktop::{
    mcp::McpServer,
    server::{App, Extensions, Port, Server},
};

/// Umgebung der echten Binärdatei
pub fn ctx() -> Ctx {
    Ctx { desktop: Some(Arc::new(LinuxDesktop)), ..Ctx::system() }
}

pub struct LinuxDesktop;

impl Desktop for LinuxDesktop {
    fn start_ui(&self, ctx: &Ctx, port: Option<u16>) -> io::Result<RunningUi> {
        let home = ctx.home();
        adopt_old_shell(&home)?;
        let runner = sync::CurlRunner::new(&home, relay_http::CurlHttp::new(&home));
        let sync = sync::LinuxSync::new(&home, sealer::LinuxSealer::new(&home, &*ctx.env), Arc::new(runner));
        sync::watch_resume();
        let extensions = Extensions {
            meetings: Some(Arc::new(meetings::extension(ctx))),
            sync: Some(Arc::new(sync)),
            clips: Some(Arc::new(clips::extension(ctx))),
        };
        let app = App::new(&home, Arc::new(LinuxPlatform::from_ctx(ctx)), extensions);
        let server = Server::start_on(app, port.map_or(Port::Preferred, Port::Exact))?;
        Ok(RunningUi {
            url: format!("{}{}", server.url, server.ui_path),
            port: server.port,
            token: server.token().to_string(),
            one_time_url: Box::new(move || server.one_time_url()),
        })
    }

    fn mcp(&self, home: &Path, request: &Value) -> Option<Value> {
        McpServer::new(home).handle_message(request)
    }
}

/// Bis 0.2.2 lagen Erscheinungsbild und Meeting-Profil in `ui-shell.json`. Einmal in die gemeinsame Datei übernehmen; die alte
/// bleibt für eine Rückkehr zur vorigen Fassung liegen.
pub fn adopt_old_shell(home: &Path) -> io::Result<()> {
    let new = tell_desktop::theme::shell_path(home);
    if new.exists() {
        return Ok(());
    }
    let old = std::fs::read(home.join("ui-shell.json")).ok().and_then(|b| serde_json::from_slice::<Value>(&b).ok());
    let Some(Value::Object(mut old)) = old else { return Ok(()) };
    // Der Stil steht nur in `config.json`
    old.retain(|key, _| matches!(key.as_str(), "theme" | "meetingPrivacy"));
    tell_core::fsutil::write_atomic(&new, Value::Object(old).to_string().as_bytes())
}
