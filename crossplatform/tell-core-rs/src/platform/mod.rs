//! Plattform-Schicht: Traits für globale Tasten, Text-Einfügen und Mikrofone, dazu die Implementierungen für Linux
//! (Wayland/Hyprland, X11) und Windows. Alle externen Programme laufen über den injizierbaren `CommandRunner`, damit Tests
//! headless bleiben: keine echten Tasten, keine Zwischenablage, keine Fenster.

pub mod chord;
pub mod clip_formats;
pub mod hotkey;
pub mod injector;
#[cfg(unix)]
pub mod linux;
pub mod mic;
pub mod runner;
pub mod trigger_socket;
#[cfg(target_os = "linux")]
pub mod wl_serve;
pub mod windows;
#[cfg(target_os = "linux")]
pub mod x11;

pub use chord::{Chord, ChordError, ChordMatcher, KeyEvent};
pub use hotkey::{detect_backend, hold_to_talk, BackendDetection, GlobalHotkey, HotkeyBackend, HotkeyError, HotkeyEvent, HyprlandHotkey, TriggerId, UnboundHotkey};
pub use injector::{InjectError, PasteChord, TextInjector, WtypeInjector, XdotoolInjector};
pub use mic::{choose_mic, parec_args, ChoiceCache, MicDevice, MicError, MicSource, PactlMicSource, ParecCapture};
pub use runner::{CmdOutput, CommandRunner, RunOptions, ScriptedRunner, SystemRunner};

/// Betriebssystem der Laufzeit (nicht des Builds auf einem Fremd-Target)
pub fn os_name() -> &'static str {
    std::env::consts::OS
}
