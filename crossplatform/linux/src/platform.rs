//! Linux hinter [`tell_desktop::server::Platform`]. Diktat, Rettungskarte und Einfügen gehören dem Dienst, diese Seite fragt ihn
//! über seinen Socket und meldet genau, was er sagt: abgelehnt ist 409, nicht erreichbar 503, nie ein Schein-Erfolg.

use serde_json::{json, Value};
use std::{
    io::{self, BufRead, BufReader, Write},
    os::unix::net::UnixStream,
    path::{Path, PathBuf},
    time::{Duration, Instant},
};
use tell_core::{
    cli::{self, Ctx},
    platform::Chord,
};
use tell_desktop::{
    rescue::{Rescue, RescueCause, RescueStore},
    server::{Capabilities, Platform, PlatformInfo, RpcError, RpcResult},
};

/// Zustand und Rettungskarte kommen sofort; ein hängender Dienst soll Verlauf und Status nicht mitnehmen
const QUICK: Duration = Duration::from_secs(2);
/// Einfügen wartet auf Tasten, Fokus und Zwischenablage
const INSERT: Duration = Duration::from_secs(30);

pub type Copy = Box<dyn Fn(&str) -> Result<(), String> + Send + Sync>;

pub struct LinuxPlatform {
    pub home: PathBuf,
    /// Befehls-Socket des Dienstes
    pub socket: PathBuf,
    /// Läuft Tell aus dem AppImage, dessen Pfad, sonst der dieser Binärdatei
    pub exe: PathBuf,
    /// `~/.local/bin`
    pub cli_dir: Option<PathBuf>,
    /// `$PATH`
    pub path: String,
    pub copy: Copy,
    pub open: fn(&str) -> bool,
}

impl LinuxPlatform {
    pub fn from_ctx(ctx: &Ctx) -> Self {
        let env = |k: &str| (ctx.env)(k).filter(|v| !v.is_empty());
        let home = ctx.home();
        Self {
            socket: tell_core::daemon::socket_path(env("XDG_RUNTIME_DIR").as_deref(), &home),
            home,
            exe: env("APPIMAGE").map_or_else(|| PathBuf::from(&ctx.tell_exe), PathBuf::from),
            cli_dir: env("HOME").map(|h| Path::new(&h).join(".local/bin")),
            path: env("PATH").unwrap_or_default(),
            copy: Box::new(|text| crate::clipboard::copy(text, &|k| std::env::var(k).ok())),
            open: cli::open_browser,
        }
    }

    /// Eine Anfrage an den Dienst. `Err`: nicht erreichbar oder keine Antwort in `patience`.
    fn ask(&self, body: Value, patience: Duration) -> io::Result<Value> {
        let stream = UnixStream::connect(&self.socket)?;
        stream.set_read_timeout(Some(patience))?;
        stream.set_write_timeout(Some(QUICK))?;
        let _ = writeln!(&stream, "{body}"); // bei zu vielen Verbindungen kommt die Antwort schon vorher
        let mut line = String::new();
        BufReader::new(&stream).read_line(&mut line)?;
        serde_json::from_str(&line).map_err(|_| io::Error::other("Verbindung ohne Antwort beendet"))
    }

    /// Wie `ask`, aber ein Nein des Dienstes ist ein Fehler
    fn command(&self, body: Value, patience: Duration) -> RpcResult {
        match self.ask(body, patience) {
            Ok(v) if v["ok"] == true => Ok(v),
            Ok(v) => Err(RpcError(409, v["error"]["message"].as_str().unwrap_or("Der Tell-Dienst hat abgelehnt.").into())),
            Err(e) => Err(RpcError(503, format!("Tell-Dienst nicht erreichbar: {e}"))),
        }
    }
}

/// Kein Dienst da (im Unterschied zu einem, der gerade nicht antwortet)
fn gone(e: &io::Error) -> bool {
    matches!(e.kind(), io::ErrorKind::NotFound | io::ErrorKind::ConnectionRefused)
}

fn card(v: &Value) -> Option<Rescue> {
    Some(Rescue {
        id: v["id"].as_str()?.into(),
        text: v["text"].as_str()?.into(),
        cause: match v["cause"].as_str()? {
            "partial" => RescueCause::Partial,
            "focus_changed" => RescueCause::FocusChanged,
            "focus_lost_midway" => RescueCause::FocusLostMidway,
            _ => RescueCause::NotDelivered,
        },
        at_ms: v["at_ms"].as_u64()?,
        target: None,
    })
}

impl Platform for LinuxPlatform {
    fn info(&self) -> PlatformInfo {
        PlatformInfo {
            name: "linux",
            version: cli::VERSION,
            // Mikrofonwahl, Autostart, Updates und Pille haben unter Linux eigene Wege (`tell mic`, systemd, `tell update`)
            capabilities: Capabilities { meetings: true, clips: true, sync: true, mics: false, autostart: false, updates: false, feedback: false, pill: false },
            onboarding: false,
            mirror_style: false,
        }
    }

    fn agent_exe(&self) -> PathBuf {
        // Der Verweis überlebt Updates, der Pfad der laufenden Fassung nicht
        let installed = self.home.join("current/bin/tell");
        if installed.is_file() { installed } else { self.exe.clone() }
    }

    fn cli_status(&self) -> Value {
        let Some(dir) = &self.cli_dir else { return json!({"dir": "", "installed": false, "onPath": false}) };
        let installed = std::fs::canonicalize(dir.join("tell")).is_ok_and(|p| std::fs::canonicalize(self.agent_exe()).is_ok_and(|exe| p == exe));
        json!({"dir": dir.display().to_string(), "installed": installed, "onPath": std::env::split_paths(&self.path).any(|p| p == *dir)})
    }

    /// `~/.local/bin/tell` als Verweis, wie `install.sh`. Ein fremdes `tell` bleibt unangetastet.
    fn install_cli(&self) -> RpcResult {
        let dir = self.cli_dir.as_ref().ok_or_else(|| RpcError(503, "Kein Benutzerordner ($HOME).".into()))?;
        let link = dir.join("tell");
        let fail = |e: io::Error| RpcError::failed(format!("Kommandozeile nicht eingerichtet: {e}"));
        match std::fs::symlink_metadata(&link) {
            Ok(m) if !m.is_symlink() => return Err(RpcError(409, format!("{} gehört nicht zu Tell und bleibt unverändert.", link.display()))),
            Err(e) if e.kind() != io::ErrorKind::NotFound => return Err(fail(e)),
            Ok(_) if self.cli_status()["installed"] != true && link.exists() => {
                return Err(RpcError(409, format!("{} zeigt auf ein anderes Programm und bleibt unverändert.", link.display())));
            }
            _ => {}
        }
        std::fs::create_dir_all(dir).map_err(fail)?;
        // Erst daneben anlegen, dann umbenennen: es gibt nie einen Moment ohne `tell`
        let fresh = dir.join(format!(".tell-{}", tell_core::fsutil::short_id()));
        std::os::unix::fs::symlink(self.agent_exe(), &fresh).map_err(fail)?;
        std::fs::rename(&fresh, &link).map_err(|e| {
            let _ = std::fs::remove_file(&fresh);
            fail(e)
        })?;
        let status = self.cli_status();
        Ok(json!({"ok": true, "dir": status["dir"], "pathAdded": false, "installed": true, "onPath": status["onPath"]}))
    }

    fn check_hotkey(&self, _: &Chord) -> Result<(), String> {
        // Was `Chord::parse` annimmt, darf in die Einstellungen; ob die Taste frei ist, meldet der Dienst (`hotkey_detail`)
        Ok(())
    }

    fn status(&self) -> Value {
        let live = self.ask(json!({"cmd": "status"}), QUICK).ok().filter(|v| v["ok"] == true);
        let v = live.as_ref().unwrap_or(&Value::Null);
        let (state, model) = (v["state"].as_str().unwrap_or("off"), v["model"].as_str().unwrap_or("off"));
        let hotkey = &v["hotkey"];
        json!({
            "daemon": live.is_some(), "state": state, "model": model,
            "model_error": v["model_error"], "modelError": v["model_error"],
            // Im Leerlauf entlädt der Dienst das Modell; diktieren geht trotzdem (`engineReady`)
            "modelLoaded": v["model_loaded"].as_bool().unwrap_or(model == "ready"), "engineReady": model == "ready",
            "recording": state == "recording", "busy": state == "transcribing",
            "hotkey_ok": hotkey["ok"], "hotkey_detail": hotkey["detail"],
            "daemon_hotkey": if hotkey.is_object() { json!({"ok": hotkey["ok"], "detail": hotkey["detail"]}) } else { Value::Null },
        })
    }

    fn sync_rescue(&self, store: &RescueStore) {
        match self.ask(json!({"cmd": "rescue"}), QUICK) {
            Ok(v) if v["ok"] == true => match card(&v["rescue"]) {
                Some(new) => {
                    if store.view(Instant::now()).map(|shown| shown.rescue).as_ref() != Some(&new) {
                        store.offer(new);
                    }
                }
                // Eingefügt, verworfen oder gelöscht
                None => _ = store.dismiss(),
            },
            // Mit dem Dienst endet auch ein Inkognito-Text; alles andere steht im Verlauf
            Err(e) if gone(&e) => _ = store.dismiss(),
            // Zu viele Verbindungen oder keine Antwort: das sagt nichts über die Karte, die gezeigte bleibt stehen
            Ok(_) | Err(_) => {}
        }
    }

    fn rescue_dismissed(&self, card: &Rescue) -> Result<(), RpcError> {
        match self.ask(json!({"cmd": "rescue_dismiss", "at_ms": card.at_ms}), QUICK) {
            Err(e) if gone(&e) => Ok(()),
            // Der Dienst vergleicht selbst noch einmal: zwischen Abgleich und Auftrag kann ein neues Diktat liegen
            Ok(v) if v["ok"] == true && v["dismissed"] == false => Err(RpcError::card_changed()),
            Ok(v) if v["ok"] == true => Ok(()),
            _ => Err(RpcError(503, "Der Tell-Dienst antwortet nicht. Die Karte bleibt stehen.".into())),
        }
    }

    fn insert_last(&self, only: Option<&Rescue>) -> Option<RpcResult> {
        Some(self.command(json!({"cmd": "insert_last", "at_ms": only.map(|card| card.at_ms)}), INSERT).map(|v| json!({"ok": true, "inserted": if v["rescued"] == true { "rescue" } else { "latest" }})))
    }

    fn copy(&self, text: &str) -> Result<(), RpcError> {
        (self.copy)(text).map_err(|e| RpcError(503, format!("Zwischenablage nicht verfügbar: {e}")))
    }

    fn recover(&self) -> Result<(), RpcError> {
        let v = self.command(json!({"cmd": "recover", "queued": true}), QUICK)?;
        // Erst bestätigen, wenn der Dienst den Auftrag wirklich angenommen hat
        if v["queued"] == true { Ok(()) } else { Err(RpcError(409, "Wiederherstellung wurde nicht angenommen.".into())) }
    }

    fn delete_open(&self, _: &str, delete: &dyn Fn() -> Result<(), RpcError>) -> Result<(), RpcError> {
        match self.ask(json!({"cmd": "status"}), QUICK) {
            Ok(v) if v["ok"] == true && v["recovering"].as_u64().unwrap_or(0) == 0 => delete(),
            Ok(v) if v["ok"] == true => Err(RpcError::still_converting()),
            // Ohne Dienst wandelt niemand um
            Err(e) if gone(&e) => delete(),
            _ => Err(RpcError(503, "Der Tell-Dienst antwortet nicht. Die Aufnahme bleibt erhalten.".into())),
        }
    }

    fn set_autostart(&self, on: bool) -> Result<(), RpcError> {
        if on { Err(RpcError(503, "Autostart unter Linux: systemctl --user enable tell".into())) } else { Ok(()) }
    }

    fn open_url(&self, url: &str) -> Result<(), RpcError> {
        if !(url.starts_with("https://") || url.starts_with("http://")) {
            return Err(RpcError::bad("Nur Web-Adressen."));
        }
        if (self.open)(url) { Ok(()) } else { Err(RpcError(503, "Browser nicht verfügbar (xdg-open fehlt).".into())) }
    }

    fn open_mic_settings(&self) -> Result<(), RpcError> {
        Err(RpcError(503, "Mikrofon unter Linux wählen: tell mic list, dann tell mic set <Name>".into()))
    }
}
