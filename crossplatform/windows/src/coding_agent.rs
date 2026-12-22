//! Zustellung eines App-Shots an den zuletzt aktiven Coding-Agent (VS Code, Cursor, Windsurf, Zed, Terminal, T3 Code …).
//!
//! „Zuletzt aktiv“ liest Windows selbst mit: die Z-Reihenfolge der Fenster folgt der Aktivierung. Das oberste sichtbare
//! Fenster einer bekannten Agent-App ist damit das zuletzt benutzte, ohne eigenen Hook oder Takt.
//!
//! Ablauf: Bild + Markdown liegen schon in der Zwischenablage (`appshot::Session::finish`). Ist „Direkt an T3“
//! eingerichtet, geht die Notiz über die T3-CLI. Sonst kommt der Agent nach vorn und bekommt Strg+V. Kommt er nicht nach
//! vorn, wird nichts ins Leere eingefügt: die Pille sagt, dass alles in der Zwischenablage liegt.

use crate::hud::{NoticeKind, PillAction};
use crate::hud_render::PillContent;
pub use tell_desktop::appshot::{name_for_exe, KNOWN};

pub fn is_t3(exe: &str) -> bool {
    name_for_exe(exe) == Some("T3 Code")
}

/// Erstes Agent-Fenster in Z-Reihenfolge (oben zuerst). `windows`: (Fenster, EXE-Pfad)
pub fn pick(windows: &[(isize, Option<String>)]) -> Option<(isize, &'static str)> {
    windows.iter().find_map(|(w, exe)| exe.as_deref().and_then(name_for_exe).map(|n| (*w, n)))
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Outcome {
    /// Strg+V im Agent ausgelöst
    Pasted(String),
    /// über die T3-CLI in den eingerichteten Chat gesendet
    SentToT3,
    /// kein Agent offen oder Zustellung aus: Bild + Markdown liegen in der Zwischenablage
    ClipboardOnly,
    /// Agent kam nicht nach vorn; nichts eingefügt
    NotFrontmost(String),
}

#[derive(Debug, Clone, PartialEq)]
pub struct Feedback {
    pub text: String,
    pub kind: NoticeKind,
    pub action: Option<PillAction>,
}

impl Feedback {
    /// So zeigt die Pille die Rückmeldung (mit Handlung als `PillContent::Action`)
    pub fn content(&self) -> PillContent {
        match &self.action {
            Some(action) => PillContent::Action { glyph: self.kind, text: self.text.clone(), action: action.clone() },
            None if self.kind == NoticeKind::Warning => PillContent::Warning { text: self.text.clone() },
            None => PillContent::Info { text: self.text.clone() },
        }
    }
}

/// Pillen-Handlung „Ansehen“: öffnet die App-Shots in Tell
pub const OPEN_ACTION: &str = "appshot-open";

pub fn feedback(outcome: &Outcome) -> Feedback {
    let open = Some(PillAction { id: OPEN_ACTION.into(), label: "Ansehen".into() });
    match outcome {
        Outcome::Pasted(name) => Feedback { text: format!("An {name} gegeben"), kind: NoticeKind::Info, action: open },
        Outcome::SentToT3 => Feedback { text: "An T3 gesendet".into(), kind: NoticeKind::Info, action: open },
        Outcome::ClipboardOnly => Feedback { text: "Bild und Notiz kopiert. Mit Strg+V einfügen.".into(), kind: NoticeKind::Info, action: open },
        Outcome::NotFrontmost(name) => Feedback {
            text: format!("{name} kam nicht nach vorn. Bild und Notiz liegen in der Zwischenablage."),
            kind: NoticeKind::Warning,
            action: open,
        },
    }
}

#[cfg(windows)]
pub use self::win::{deliver, z_order};

#[cfg(windows)]
mod win {
    use super::*;
    use crate::appshot::{Finished, Settings};
    use crate::insert::{wait_for_free_modifiers, InsertOs};
    use crate::win::os;
    use std::time::{Duration, Instant};
    use windows_sys::Win32::Foundation::HWND;
    use windows_sys::Win32::Graphics::Dwm::{DwmGetWindowAttribute, DWMWA_CLOAKED};
    use windows_sys::Win32::System::Threading::{AttachThreadInput, GetCurrentProcessId, GetCurrentThreadId};
    use windows_sys::Win32::UI::WindowsAndMessaging::{
        BringWindowToTop, GetForegroundWindow, GetTopWindow, GetWindow, GetWindowLongPtrW, GetWindowThreadProcessId, IsIconic, IsWindowVisible,
        SetForegroundWindow, ShowWindow, GWL_EXSTYLE, GW_HWNDNEXT, SW_RESTORE, WS_EX_TOOLWINDOW,
    };

    /// Sichtbare Hauptfenster anderer Programme, oben zuerst (höchstens 400)
    pub fn z_order() -> Vec<(isize, Option<String>)> {
        let mut out = vec![];
        // SAFETY: reine Abfragen über Fenster-Handles; ein inzwischen geschlossenes Fenster liefert nur Fehler/0.
        unsafe {
            let me = GetCurrentProcessId();
            let mut h = GetTopWindow(std::ptr::null_mut());
            // Obergrenze auch für übersprungene Fenster: ändert sich die Z-Reihenfolge während des Laufs, kann die Kette
            // im Kreis laufen
            let mut visited = 0u32;
            while !h.is_null() && out.len() < 400 && visited < 4096 {
                visited += 1;
                let mut pid = 0u32;
                GetWindowThreadProcessId(h, &mut pid);
                let mut cloaked = 0u32;
                let is_cloaked = DwmGetWindowAttribute(h, DWMWA_CLOAKED as u32, (&mut cloaked as *mut u32).cast(), 4) == 0 && cloaked != 0;
                let tool = GetWindowLongPtrW(h, GWL_EXSTYLE) as u32 & WS_EX_TOOLWINDOW != 0;
                if pid != me && IsWindowVisible(h) != 0 && !is_cloaked && !tool {
                    out.push((h as isize, os::window_exe(h as isize)));
                }
                h = GetWindow(h, GW_HWNDNEXT);
            }
        }
        out
    }

    /// Fenster nach vorn holen. Windows erlaubt das nur dem Vordergrund-Thread: kurz an dessen Eingabe anhängen.
    fn bring_to_front(hwnd: HWND) -> bool {
        // SAFETY: Fenster-Handles werden nur übergeben; AttachThreadInput wird immer wieder gelöst.
        unsafe {
            if IsIconic(hwnd) != 0 {
                ShowWindow(hwnd, SW_RESTORE);
            }
            let fg = GetForegroundWindow();
            let fg_thread = GetWindowThreadProcessId(fg, std::ptr::null_mut());
            let me = GetCurrentThreadId();
            let attached = fg_thread != 0 && fg_thread != me && AttachThreadInput(me, fg_thread, 1) != 0;
            BringWindowToTop(hwnd);
            SetForegroundWindow(hwnd);
            if attached {
                AttachThreadInput(me, fg_thread, 0);
            }
            let end = Instant::now() + Duration::from_millis(800);
            while Instant::now() < end {
                if GetForegroundWindow() == hwnd {
                    return true;
                }
                std::thread::sleep(Duration::from_millis(15));
            }
            GetForegroundWindow() == hwnd
        }
    }

    pub fn deliver(done: &Finished, settings: &Settings, _shot: Option<isize>) -> Outcome {
        if !settings.t3_thread.is_empty() {
            if let Some(cli) = crate::t3_bridge::cli_path(&crate::t3_bridge::user_home()) {
                let message = crate::t3_bridge::message(&done.markdown);
                if crate::t3_bridge::send(&cli, &settings.t3_thread, &message, Duration::from_secs(15)).is_ok() {
                    return Outcome::SentToT3;
                }
            }
        }
        if !settings.deliver_to_agent {
            return Outcome::ClipboardOnly;
        }
        let Some((hwnd, name)) = pick(&z_order()) else { return Outcome::ClipboardOnly };
        if !bring_to_front(hwnd as HWND) {
            return Outcome::NotFrontmost(name.to_string());
        }
        // Kurz warten, bis der Composer den Fokus übernommen hat, dann Strg+V (Bild und Text liegen schon bereit)
        std::thread::sleep(Duration::from_millis(120));
        let free = wait_for_free_modifiers(&os::WinOs);
        // SAFETY: reine Abfrage.
        if !free || unsafe { GetForegroundWindow() } as isize != hwnd {
            return Outcome::NotFrontmost(name.to_string());
        }
        match os::WinOs.send_paste() {
            Ok(()) => Outcome::Pasted(name.to_string()),
            Err(_) => Outcome::NotFrontmost(name.to_string()),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn known_agents_by_exe_and_most_recent_wins() {
        assert_eq!(name_for_exe(r"C:\Users\a\AppData\Local\Programs\cursor\Cursor.exe"), Some("Cursor"));
        assert_eq!(name_for_exe(r"C:\Program Files\Microsoft VS Code\Code.exe"), Some("VS Code"));
        assert_eq!(name_for_exe("msedge.exe"), None);
        assert!(is_t3(r"C:\x\T3 Code.exe"));
        let z = vec![(1, Some("explorer.exe".to_string())), (2, None), (3, Some("Zed.exe".into())), (4, Some("Code.exe".into()))];
        assert_eq!(pick(&z), Some((3, "Zed")));
        assert_eq!(pick(&[(1, Some("chrome.exe".into()))]), None);
    }

    #[test]
    fn every_outcome_reports_in_the_pill_with_an_action() {
        for o in [Outcome::Pasted("Cursor".into()), Outcome::SentToT3, Outcome::ClipboardOnly, Outcome::NotFrontmost("Zed".into())] {
            let fb = feedback(&o);
            assert!(matches!(fb.content(), PillContent::Action { .. }), "{o:?}");
            assert!(!fb.text.contains("Clip"));
        }
        assert_eq!(feedback(&Outcome::NotFrontmost("Zed".into())).kind, NoticeKind::Warning);
    }
}
