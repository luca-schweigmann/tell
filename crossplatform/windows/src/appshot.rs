//! App-Shot unter Windows: Overlay und Ablauf der Taste. Datenmodell, Datenschutz-Tor, Schwärzen und Sitzung liegen
//! OS-neutral in `tell_desktop::appshot`.

pub use tell_desktop::appshot::*;

#[cfg(windows)]
#[path = "win/appshot_overlay.rs"]
pub mod overlay;

#[cfg(windows)]
pub use self::live::{context, foreground_context, is_open, press, voice, voice_token};

#[cfg(windows)]
mod live {
    use super::*;
    use crate::win::{os, ui};
    use std::collections::VecDeque;
    use std::path::{Path, PathBuf};
    use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
    use std::sync::mpsc::{channel, Receiver, Sender};
    use std::sync::{Mutex, OnceLock};
    use std::time::Duration;

    enum Cmd {
        Shot(Option<isize>),
        /// Sprachnotiz mit der Sitzungsmarke von ihrem Start
        Voice(u64, String),
    }

    struct Worker {
        tx: Sender<Cmd>,
    }

    fn worker(home: &Path) -> &'static Mutex<Option<Worker>> {
        static W: OnceLock<Mutex<Option<Worker>>> = OnceLock::new();
        let w = W.get_or_init(Default::default);
        let mut guard = w.lock().unwrap_or_else(|e| e.into_inner());
        if guard.is_none() {
            let (tx, rx) = channel();
            let home = home.to_path_buf();
            let _ = std::thread::Builder::new().name("tell-appshot".into()).spawn(move || run(home, rx));
            *guard = Some(Worker { tx });
        }
        drop(guard);
        w
    }

    static OPEN: AtomicBool = AtomicBool::new(false);
    /// Marke der laufenden App-Shot-Sitzung; wechselt, sobald die Sitzung endet (verworfen, fertig, verfallen)
    static GENERATION: AtomicU64 = AtomicU64::new(1);

    /// Overlay offen? Dann ist die App-Shot-Taste Sprechtaste für die Notiz.
    pub fn is_open() -> bool {
        OPEN.load(Ordering::SeqCst)
    }

    /// Marke für eine Sprachnotiz, die jetzt beginnt (nur bei offenem Overlay)
    pub fn voice_token() -> Option<u64> {
        is_open().then(|| GENERATION.load(Ordering::SeqCst))
    }

    /// App-Shot-Taste gedrückt (kein Overlay offen): nächstes Bild aufnehmen
    pub fn press(home: &Path, foreground: Option<isize>) {
        if let Some(w) = worker(home).lock().unwrap_or_else(|e| e.into_inner()).as_ref() {
            let _ = w.tx.send(Cmd::Shot(foreground));
        }
    }

    /// Erkannte Sprachnotiz für den App-Shot, zu dem `token` gehört
    pub fn voice(home: &Path, token: u64, text: String) {
        if let Some(w) = worker(home).lock().unwrap_or_else(|e| e.into_inner()).as_ref() {
            let _ = w.tx.send(Cmd::Voice(token, text));
        }
    }

    /// Was über ein Fenster bekannt ist. Passwortfeld zählt doppelt: Fensterklasse/Stil (`os`) und, unabhängig davon, das
    /// fokussierte UI-Automation-Element, wenn dieses Fenster vorne ist. Ein geschlossenes Fenster hat keine EXE und
    /// fällt darum durch [`gate`].
    pub fn context(h: isize) -> ShotContext {
        use crate::insert::InsertOs;
        if h == 0 {
            return ShotContext::default();
        }
        let title = unsafe {
            use windows_sys::Win32::UI::WindowsAndMessaging::{GetWindowTextLengthW, GetWindowTextW};
            let n = GetWindowTextLengthW(h as _).max(0) + 1;
            let mut buf = vec![0u16; n as usize];
            let len = GetWindowTextW(h as _, buf.as_mut_ptr(), n).max(0) as usize;
            String::from_utf16_lossy(&buf[..len])
        };
        let foreground = unsafe { windows_sys::Win32::UI::WindowsAndMessaging::GetForegroundWindow() } as isize;
        let password_field = os::WinOs.is_password_field(h) || (foreground == h && crate::capture::focused_is_password());
        ShotContext { exe: os::window_exe(h), window_title: title, password_field }
    }

    /// Kontext des aktuellen Vordergrundfensters (kein Fenster vorne ⇒ leer, also gesperrt)
    pub fn foreground_context() -> ShotContext {
        let f = unsafe { windows_sys::Win32::UI::WindowsAndMessaging::GetForegroundWindow() } as isize;
        context(f)
    }

    struct StoreSink {
        store: crate::clips::ClipStore,
    }

    impl Sink for StoreSink {
        fn save(&mut self, title: &str, note: &str, png: &[u8]) -> Result<PathBuf, String> {
            let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs_f64()).unwrap_or(0.);
            let clip = self.store.create_shot(title.to_string(), note.to_string(), now, png).map_err(|e| e.to_string())?;
            self.store.image(&clip.id).map_err(|e| e.to_string())
        }
        fn copy(&mut self, image: &Raster, markdown: &str) -> Result<(), String> {
            crate::capture::copy_image_and_text(image.width(), image.height(), &image.to_bgra(), markdown).map_err(|e| e.to_string())
        }
    }

    /// Bildleiste ohne weitere Aufnahme verfällt nach dieser Zeit (verworfen, nichts gespeichert)
    const STRIP_TTL: Duration = Duration::from_secs(300);

    /// Sitzung beendet: neue Marke, damit verspätete Notizen sie nicht mehr erreichen
    fn end_generation() {
        GENERATION.fetch_add(1, Ordering::SeqCst);
    }

    fn run(home: PathBuf, rx: Receiver<Cmd>) {
        let mut session = Session::new(Settings::load(&home));
        let mut sink = StoreSink { store: crate::clips::ClipStore::new(&home) };
        // Was während des Overlays an Aufnahme-Wünschen kam, wird danach abgearbeitet statt verschluckt
        let mut deferred: VecDeque<Cmd> = VecDeque::new();
        loop {
            let wait = if session.phase() == Phase::Strip { STRIP_TTL } else { Duration::from_secs(3600) };
            let next = match deferred.pop_front() {
                Some(c) => Ok(c),
                None => rx.recv_timeout(wait),
            };
            let cmd = match next {
                Ok(c) => c,
                Err(std::sync::mpsc::RecvTimeoutError::Timeout) => {
                    if session.phase() == Phase::Strip {
                        session.cancel();
                        end_generation();
                        ui::notify("Bildleiste verworfen: zu lange kein weiteres Bild.", false);
                    }
                    continue;
                }
                Err(_) => return,
            };
            let requested = match cmd {
                Cmd::Voice(token, text) => {
                    if voice_belongs(token, GENERATION.load(Ordering::SeqCst)) {
                        session.voice(&text);
                    }
                    continue;
                }
                Cmd::Shot(h) => h,
            };
            // Genau das Fenster vom Tastendruck, nie ersatzweise ein anderes
            let hwnd = match window_to_capture(requested, |h| unsafe { windows_sys::Win32::UI::WindowsAndMessaging::IsWindow(h as _) } != 0) {
                Ok(h) => h,
                Err(b) => {
                    ui::warn(&b.notice(), false);
                    continue;
                }
            };
            session.set_settings(Settings::load(&home));
            let probe = || vec![context(hwnd), foreground_context()];
            let taken = session.capture(&probe(), || {
                let shot = crate::capture::capture_window(hwnd as _).map_err(|e| e.to_string())?;
                let raster = shot.into_raster().ok_or("Ungültige Bildgröße")?;
                // Danach noch einmal, aufgenommenes Fenster und was jetzt vorne ist: Fokus kann während des Fotos ins
                // Passwortfeld oder in einen Anmeldedialog gesprungen sein
                Ok((raster, probe()))
            });
            if let Err(e) = taken {
                match &e {
                    SessionError::Blocked(b) => ui::warn(&b.notice(), false),
                    other => ui::notify(&other.notice(), false),
                }
                continue;
            }
            OPEN.store(true, Ordering::SeqCst);
            // Während das Overlay offen ist: Notizen dieser Sitzung annehmen, fremde verwerfen, alles andere aufheben
            let pending = std::cell::RefCell::new(&mut deferred);
            let poll_voice = || loop {
                match rx.try_recv() {
                    Ok(Cmd::Voice(token, text)) if voice_belongs(token, GENERATION.load(Ordering::SeqCst)) => return Some(text),
                    Ok(Cmd::Voice(..)) => {}
                    Ok(other) => pending.borrow_mut().push_back(other),
                    Err(_) => return None,
                }
            };
            let verdict = overlay::edit(&mut session, &poll_voice, Some(hwnd));
            OPEN.store(false, Ordering::SeqCst);
            match verdict {
                overlay::Verdict::Cancel => {
                    session.cancel();
                    end_generation();
                    ui::notify("App-Shot verworfen.", false);
                }
                overlay::Verdict::Keep => match session.keep() {
                    Ok(()) => ui::notify(&format!("Bild {} in der Leiste. App-Shot-Taste für das nächste Bild.", session.strip_len()), false),
                    Err(e) => ui::notify(&e.notice(), false),
                },
                overlay::Verdict::Done => {
                    let finished = session.finish(&mut sink);
                    end_generation();
                    match finished {
                        Ok(done) => {
                            let settings = Settings::load(&home);
                            let outcome = crate::coding_agent::deliver(&done, &settings, Some(hwnd));
                            // Kein `ui::delivered` davor: der Treffer trüge denselben Text und verdeckte „Ansehen“
                            ui::feedback(&crate::coding_agent::feedback(&outcome));
                        }
                        Err(e) => ui::warn(&e.notice(), true),
                    }
                }
            }
        }
    }
}
