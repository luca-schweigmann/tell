//! Globale Tasten: Backend-Erkennung (Hyprland, generisches Wayland per Portal, X11, Windows) und die Bindung.
//!
//! - Hyprland: `hyprctl keyword bind/bindr … exec, tell trigger fire <name> press|release`; `tell` schickt das Ereignis über den
//!   Unix-Socket (`trigger_socket`) an den laufenden Prozess.
//! - Wayland generisch (GNOME, KDE): `org.freedesktop.portal.GlobalShortcuts` ist noch nicht angebunden; `hold_to_talk` sagt
//!   das ehrlich und nennt den Weg über ein Tastenkürzel auf `tell dictate toggle`.
//! - X11: `XGrabKey` über x11rb (`x11.rs`).
//! - Windows: `SetWindowsHookExW(WH_KEYBOARD_LL)` (`windows.rs`).
//!
//! Wo das Backend noch keine eigene Bindung hat, funktioniert der Weg über `tell trigger fire` trotzdem: die Taste im
//! Compositor/Fenstermanager auf diesen Befehl legen.

use super::chord::{Chord, ChordError};
use super::runner::{CommandRunner, RunOptions};
use serde::Serialize;
use std::sync::mpsc::Receiver;
use std::sync::Arc;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum TriggerId {
    Primary,
    Secondary,
    Appshot,
}

impl TriggerId {
    pub const ALL: [TriggerId; 3] = [TriggerId::Primary, TriggerId::Secondary, TriggerId::Appshot];

    pub fn as_str(self) -> &'static str {
        match self {
            TriggerId::Primary => "primary",
            TriggerId::Secondary => "secondary",
            TriggerId::Appshot => "appshot",
        }
    }

    pub fn parse(s: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|t| t.as_str() == s)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CancelReason {
    Chord,
    Escape,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct HotkeyEvent {
    pub trigger: TriggerId,
    pub pressed: bool,
    /// Die Taste wurde Teil einer Kombination (z. B. AltGr+Q): die Aufnahme ist abzubrechen statt zuzustellen.
    pub cancelled: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum HotkeyBackend {
    Hyprland,
    WaylandPortal,
    X11,
    Windows,
    Unsupported,
}

impl HotkeyBackend {
    pub fn as_str(&self) -> &'static str {
        match self {
            HotkeyBackend::Hyprland => "hyprland",
            HotkeyBackend::WaylandPortal => "wayland_portal",
            HotkeyBackend::X11 => "x11",
            HotkeyBackend::Windows => "windows",
            HotkeyBackend::Unsupported => "unsupported",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct BackendDetection {
    pub backend: HotkeyBackend,
    /// `wayland`, `x11`, `windows` oder `unknown`
    pub session_type: String,
    /// z. B. `hyprland`, `gnome`, `kde` (aus `XDG_CURRENT_DESKTOP`)
    pub compositor: Option<String>,
    pub reason: String,
}

/// Backend wählen. `env` liefert Umgebungsvariablen (in Tests ein Fake), `os` ist `linux`, `windows`, …
pub fn detect_backend(env: &dyn Fn(&str) -> Option<String>, os: &str) -> BackendDetection {
    let get = |k: &str| env(k).filter(|v| !v.is_empty());
    let desktop = get("XDG_CURRENT_DESKTOP").map(|d| d.to_lowercase());
    let det = |backend, session: &str, compositor: Option<String>, reason: &str| BackendDetection {
        backend,
        session_type: session.into(),
        compositor,
        reason: reason.into(),
    };
    if os == "windows" {
        return det(HotkeyBackend::Windows, "windows", None, "Windows: WH_KEYBOARD_LL");
    }
    if os != "linux" {
        return det(HotkeyBackend::Unsupported, "unknown", None, &format!("Betriebssystem {os} wird nicht unterstützt"));
    }
    if get("HYPRLAND_INSTANCE_SIGNATURE").is_some() {
        return det(HotkeyBackend::Hyprland, "wayland", Some("hyprland".into()), "HYPRLAND_INSTANCE_SIGNATURE gesetzt: hyprctl keyword bind + Unix-Socket");
    }
    let wayland = get("XDG_SESSION_TYPE").map(|s| s == "wayland").unwrap_or(false) || get("WAYLAND_DISPLAY").is_some();
    if wayland {
        return det(HotkeyBackend::WaylandPortal, "wayland", desktop, "Wayland: org.freedesktop.portal.GlobalShortcuts");
    }
    if get("DISPLAY").is_some() || get("XDG_SESSION_TYPE").map(|s| s == "x11").unwrap_or(false) {
        return det(HotkeyBackend::X11, "x11", desktop, "X11: XGrabKey");
    }
    det(HotkeyBackend::Unsupported, "unknown", desktop, "weder Wayland noch X11 erkannt (WAYLAND_DISPLAY/DISPLAY fehlen)")
}

#[derive(Debug, thiserror::Error)]
pub enum HotkeyError {
    #[error("ungültige Tastenkombination: {0}")]
    Chord(#[from] ChordError),
    #[error("{backend}: eigene Bindung noch nicht umgesetzt. {hint}")]
    NotImplemented { backend: &'static str, hint: String },
    #[error("{program} schlug fehl: {detail}")]
    Command { program: String, detail: String },
    #[error("Socket-Fehler: {0}")]
    Socket(String),
}

/// Kann Tell auf diesem Desktop selbst „halten zum Sprechen“? (bereit, Erklärung mit dem nächsten Schritt). `has` prüft, ob
/// ein Programm installiert ist. Grundlage für `tell doctor`: dort steht nie „ok“, wo die Taste nicht funktionieren kann.
/// `x11` fragt nur unter X11 den echten Zustand ab (Meldung des Dienstes oder Probegriff): `Ok(wie)` oder `Err(warum nicht)`.
pub fn hold_to_talk(d: &BackendDetection, has: &dyn Fn(&str) -> bool, x11: &dyn Fn() -> Result<String, String>) -> (bool, String) {
    let desktop = d.compositor.clone().unwrap_or_else(|| "dieser Desktop".into());
    match d.backend {
        HotkeyBackend::Hyprland if has("hyprctl") => (true, "Hyprland: Halten zum Sprechen über hyprctl bind/bindr".into()),
        HotkeyBackend::Hyprland => (false, "Hyprland erkannt, aber hyprctl fehlt: ohne hyprctl kann Tell keine Taste binden".into()),
        HotkeyBackend::X11 => match x11() {
            Ok(how) => (true, format!("X11: Halten zum Sprechen über XGrabKey, {how}")),
            Err(why) => (false, format!("X11: Diktat-Taste nicht belegt ({why}). Andere Taste wählen (tell config set trigger.primary …) oder `tell dictate toggle` nutzen")),
        },
        HotkeyBackend::Windows => (true, "Windows: Halten zum Sprechen über WH_KEYBOARD_LL".into()),
        HotkeyBackend::WaylandPortal => (
            false,
            format!(
                "{desktop} unter Wayland: Halten zum Sprechen kann Tell hier noch nicht selbst einrichten (GlobalShortcuts-Portal nicht angebunden). \
                 Lege in den Systemeinstellungen ein Tastenkürzel auf `tell dictate toggle` (einmal drücken startet, nochmal drücken fügt ein) \
                 oder melde dich mit einer X11-Sitzung an"
            ),
        ),
        _ => (false, d.reason.clone()),
    }
}

pub trait GlobalHotkey: Send {
    fn backend(&self) -> HotkeyBackend;
    fn register(&mut self, trigger: TriggerId, chord: &Chord) -> Result<(), HotkeyError>;
    fn unregister(&mut self, trigger: TriggerId, chord: &Chord) -> Result<(), HotkeyError>;
    /// Ereignisse (gedrückt/losgelassen). Nur einmal abholbar.
    fn events(&mut self) -> Option<Receiver<HotkeyEvent>>;
}

/// Hyprland: die Kombination per `hyprctl keyword bind`/`bindr` auf `tell trigger fire` legen
pub struct HyprlandHotkey {
    runner: Arc<dyn CommandRunner>,
    /// Pfad der `tell`-Binärdatei, wie Hyprland sie ausführen soll (ohne Komma)
    tell_exe: String,
    events: Option<Receiver<HotkeyEvent>>,
}

impl HyprlandHotkey {
    pub fn new(runner: Arc<dyn CommandRunner>, tell_exe: &str, events: Option<Receiver<HotkeyEvent>>) -> Self {
        Self { runner, tell_exe: tell_exe.to_string(), events }
    }

    /// Die zwei `hyprctl`-Argumentlisten (Drücken, Loslassen) für eine Kombination
    pub fn bind_commands(&self, trigger: TriggerId, chord: &Chord) -> Result<[Vec<String>; 2], HotkeyError> {
        if self.tell_exe.contains(',') {
            return Err(HotkeyError::Command { program: "hyprctl".into(), detail: "Pfad der tell-Datei darf kein Komma enthalten".into() });
        }
        let (mods, key) = chord.to_hyprland()?;
        let mk = |keyword: &str, edge: &str| {
            vec!["keyword".to_string(), keyword.to_string(), format!("{mods},{key},exec,{} trigger fire {} {edge}", self.tell_exe, trigger.as_str())]
        };
        Ok([mk("bind", "press"), mk("bindr", "release")])
    }

    fn hyprctl(&self, args: &[String]) -> Result<(), HotkeyError> {
        let refs: Vec<&str> = args.iter().map(String::as_str).collect();
        let out = self
            .runner
            .run("hyprctl", &refs, &RunOptions::default())
            .map_err(|e| HotkeyError::Command { program: "hyprctl".into(), detail: e.to_string() })?;
        // hyprctl meldet Fehler im Text („error“), nicht immer im Exit-Status
        let text = out.stdout_str();
        if !out.success() || text.to_lowercase().contains("error") {
            return Err(HotkeyError::Command { program: "hyprctl".into(), detail: format!("{} {}", text.trim(), String::from_utf8_lossy(&out.stderr).trim()).trim().to_string() });
        }
        Ok(())
    }
}

impl GlobalHotkey for HyprlandHotkey {
    fn backend(&self) -> HotkeyBackend {
        HotkeyBackend::Hyprland
    }

    fn register(&mut self, trigger: TriggerId, chord: &Chord) -> Result<(), HotkeyError> {
        let [press, release] = self.bind_commands(trigger, chord)?;
        self.hyprctl(&press)?;
        if let Err(e) = self.hyprctl(&release) {
            // Unvollständige Bindung nie stehen lassen: sonst käme „Drücken“ ohne „Loslassen“ an und die Aufnahme bliebe offen.
            let (mods, key) = chord.to_hyprland()?;
            let _ = self.hyprctl(&["keyword".into(), "unbind".into(), format!("{mods},{key}")]);
            return Err(e);
        }
        Ok(())
    }

    fn unregister(&mut self, _trigger: TriggerId, chord: &Chord) -> Result<(), HotkeyError> {
        let (mods, key) = chord.to_hyprland()?;
        self.hyprctl(&["keyword".into(), "unbind".into(), format!("{mods},{key}")])
    }

    fn events(&mut self) -> Option<Receiver<HotkeyEvent>> {
        self.events.take()
    }
}

/// Backends ohne eigene Bindung (Wayland-Portal, X11): melden klar, was fehlt und wie es trotzdem geht
pub struct UnboundHotkey {
    backend: HotkeyBackend,
    events: Option<Receiver<HotkeyEvent>>,
}

impl UnboundHotkey {
    pub fn new(backend: HotkeyBackend, events: Option<Receiver<HotkeyEvent>>) -> Self {
        Self { backend, events }
    }

    fn error(&self) -> HotkeyError {
        let (name, need) = match self.backend {
            HotkeyBackend::WaylandPortal => ("wayland_portal", "braucht eine D-Bus-Anbindung (org.freedesktop.portal.GlobalShortcuts)"),
            HotkeyBackend::X11 => ("x11", "läuft im Dienst über XGrabKey, nicht über diesen Weg"),
            _ => ("unsupported", "kein Backend erkannt"),
        };
        HotkeyError::NotImplemented {
            backend: name,
            hint: format!("{need}. Bis dahin: die Taste im Compositor/Fenstermanager auf `tell trigger fire <primary|secondary|appshot> press` (und `release`) legen."),
        }
    }
}

impl GlobalHotkey for UnboundHotkey {
    fn backend(&self) -> HotkeyBackend {
        self.backend.clone()
    }
    fn register(&mut self, _t: TriggerId, _c: &Chord) -> Result<(), HotkeyError> {
        Err(self.error())
    }
    fn unregister(&mut self, _t: TriggerId, _c: &Chord) -> Result<(), HotkeyError> {
        Err(self.error())
    }
    fn events(&mut self) -> Option<Receiver<HotkeyEvent>> {
        self.events.take()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::platform::runner::{CmdOutput, ScriptedRunner};
    use std::collections::HashMap;

    fn env(pairs: &[(&str, &str)]) -> impl Fn(&str) -> Option<String> {
        let m: HashMap<String, String> = pairs.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect();
        move |k| m.get(k).cloned()
    }

    #[test]
    fn backend_selection() {
        let d = detect_backend(&env(&[("HYPRLAND_INSTANCE_SIGNATURE", "abc"), ("WAYLAND_DISPLAY", "wayland-1"), ("DISPLAY", ":0")]), "linux");
        assert_eq!((d.backend, d.compositor.as_deref(), d.session_type.as_str()), (HotkeyBackend::Hyprland, Some("hyprland"), "wayland"));
        let d = detect_backend(&env(&[("XDG_SESSION_TYPE", "wayland"), ("XDG_CURRENT_DESKTOP", "GNOME"), ("DISPLAY", ":0")]), "linux");
        assert_eq!((d.backend, d.compositor.as_deref()), (HotkeyBackend::WaylandPortal, Some("gnome")));
        let d = detect_backend(&env(&[("WAYLAND_DISPLAY", "wayland-0")]), "linux");
        assert_eq!(d.backend, HotkeyBackend::WaylandPortal);
        let d = detect_backend(&env(&[("DISPLAY", ":0")]), "linux");
        assert_eq!((d.backend, d.session_type.as_str()), (HotkeyBackend::X11, "x11"));
        assert_eq!(detect_backend(&env(&[("HYPRLAND_INSTANCE_SIGNATURE", "")]), "linux").backend, HotkeyBackend::Unsupported);
        assert_eq!(detect_backend(&env(&[]), "windows").backend, HotkeyBackend::Windows);
        assert_eq!(detect_backend(&env(&[]), "freebsd").backend, HotkeyBackend::Unsupported);
    }

    #[test]
    fn hyprland_bind_and_unbind_commands() {
        let r = Arc::new(ScriptedRunner::new(&["hyprctl"], |_| Ok(CmdOutput::ok("ok"))));
        let mut h = HyprlandHotkey::new(r.clone(), "/usr/bin/tell", None);
        h.register(TriggerId::Primary, &Chord::parse("super+shift+d").unwrap()).unwrap();
        h.unregister(TriggerId::Primary, &Chord::parse("super+shift+d").unwrap()).unwrap();
        assert_eq!(
            r.lines(),
            vec![
                "hyprctl keyword bind SHIFT_SUPER,d,exec,/usr/bin/tell trigger fire primary press",
                "hyprctl keyword bindr SHIFT_SUPER,d,exec,/usr/bin/tell trigger fire primary release",
                "hyprctl keyword unbind SHIFT_SUPER,d",
            ]
        );
    }

    #[test]
    fn hyprland_release_bind_failure_rolls_back_the_press_binding() {
        use std::sync::atomic::{AtomicUsize, Ordering};
        let n = Arc::new(AtomicUsize::new(0));
        let c = n.clone();
        let r = Arc::new(ScriptedRunner::new(&["hyprctl"], move |_| {
            let i = c.fetch_add(1, Ordering::SeqCst);
            Ok(if i == 1 { CmdOutput::ok("error: bindr failed") } else { CmdOutput::ok("ok") })
        }));
        let mut h = HyprlandHotkey::new(r.clone(), "/usr/bin/tell", None);
        assert!(h.register(TriggerId::Primary, &Chord::parse("super+shift+d").unwrap()).is_err());
        let lines = r.lines();
        assert_eq!(lines.len(), 3, "{lines:?}");
        assert!(lines[2].starts_with("hyprctl keyword unbind SHIFT_SUPER,d"), "Rückrollung: {lines:?}");
    }

    #[test]
    fn hyprland_error_text_is_an_error() {
        let r = Arc::new(ScriptedRunner::new(&["hyprctl"], |_| Ok(CmdOutput::ok("error: invalid dispatcher"))));
        let mut h = HyprlandHotkey::new(r, "tell", None);
        assert!(matches!(h.register(TriggerId::Appshot, &Chord::parse("f9").unwrap()), Err(HotkeyError::Command { .. })));
    }

    #[test]
    fn unbound_backends_explain_the_fallback() {
        let mut u = UnboundHotkey::new(HotkeyBackend::X11, None);
        let e = u.register(TriggerId::Primary, &Chord::parse("f9").unwrap()).unwrap_err();
        assert!(e.to_string().contains("tell trigger fire"), "{e}");
    }

    #[test]
    fn hold_to_talk_is_only_ok_where_tell_can_really_bind_the_key() {
        let all = |_: &str| true;
        let none = |_: &str| false;
        let grabbed = || Ok::<String, String>("Probegriff gelungen".into());
        let taken = || Err::<String, String>("BadAccess: ein anderes Programm hält die Taste".into());
        let hold_to_talk = |d: &BackendDetection, has: &dyn Fn(&str) -> bool| super::hold_to_talk(d, has, &grabbed);
        let hypr = detect_backend(&env(&[("HYPRLAND_INSTANCE_SIGNATURE", "x"), ("WAYLAND_DISPLAY", "w")]), "linux");
        assert!(hold_to_talk(&hypr, &all).0);
        assert!(!hold_to_talk(&hypr, &none).0);
        let gnome = detect_backend(&env(&[("XDG_SESSION_TYPE", "wayland"), ("XDG_CURRENT_DESKTOP", "GNOME")]), "linux");
        let (ok, hint) = hold_to_talk(&gnome, &all);
        assert!(!ok, "GNOME-Wayland: kein falsches „ok“");
        assert!(hint.contains("gnome") && hint.contains("tell dictate toggle") && hint.contains("X11"), "{hint}");
        assert!(!hold_to_talk(&detect_backend(&env(&[("WAYLAND_DISPLAY", "w"), ("XDG_CURRENT_DESKTOP", "KDE")]), "linux"), &all).0);
        assert!(hold_to_talk(&detect_backend(&env(&[("DISPLAY", ":0")]), "linux"), &none).0);
        assert!(hold_to_talk(&detect_backend(&env(&[]), "windows"), &none).0);
        assert!(!hold_to_talk(&detect_backend(&env(&[]), "linux"), &all).0);
        // X11 nur „ok“, wenn die Taste wirklich belegt ist
        let (ok, hint) = super::hold_to_talk(&detect_backend(&env(&[("DISPLAY", ":0")]), "linux"), &all, &taken);
        assert!(!ok, "{hint}");
        assert!(hint.contains("BadAccess") && hint.contains("tell dictate toggle"), "{hint}");
    }

    #[test]
    fn trigger_ids() {
        assert_eq!(TriggerId::parse("appshot"), Some(TriggerId::Appshot));
        assert_eq!(TriggerId::parse("send"), None);
    }
}
