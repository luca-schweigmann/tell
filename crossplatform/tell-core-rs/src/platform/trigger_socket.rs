//! Auslöser-Socket: `tell trigger fire <name> press|release` (vom Compositor ausgeführt) schickt eine Zeile
//! `press primary\n` an den laufenden Tell-Prozess, der sie als `HotkeyEvent` weitergibt. Unix-Domain-Socket, nur Besitzer (0600).

use super::hotkey::{HotkeyError, HotkeyEvent, TriggerId};
use std::path::{Path, PathBuf};

/// `$XDG_RUNTIME_DIR/tell/trigger.sock`, sonst `<home>/trigger.sock`
pub fn socket_path(runtime_dir: Option<&str>, home: &Path) -> PathBuf {
    match runtime_dir.filter(|d| !d.is_empty()) {
        Some(d) => Path::new(d).join("tell").join("trigger.sock"),
        None => home.join("trigger.sock"),
    }
}

/// Eine Zeile `press primary` / `release secondary` lesen
pub fn parse_line(line: &str) -> Option<HotkeyEvent> {
    let mut it = line.split_whitespace();
    let pressed = match it.next()? {
        "press" => true,
        "release" => false,
        _ => return None,
    };
    let trigger = TriggerId::parse(it.next()?)?;
    it.next().is_none().then_some(HotkeyEvent { trigger, pressed, cancelled: false })
}

pub fn format_line(trigger: TriggerId, pressed: bool) -> String {
    format!("{} {}\n", if pressed { "press" } else { "release" }, trigger.as_str())
}

#[cfg(unix)]
mod imp {
    use super::*;
    use std::io::{BufRead, BufReader, Read, Write};
    use std::time::Duration;

    const CLIENT_READ_TIMEOUT: Duration = Duration::from_secs(1);
    const MAX_CLIENT_BYTES: u64 = 4096;
    use std::os::unix::net::{UnixListener, UnixStream};
    use std::sync::mpsc::{channel, Receiver};

    /// Auf dem Socket lauschen; Ereignisse kommen über den Kanal. Ein alter, toter Socket wird ersetzt.
    pub fn listen(path: &Path) -> Result<Receiver<HotkeyEvent>, HotkeyError> {
        let err = |e: std::io::Error| HotkeyError::Socket(format!("{}: {e}", path.display()));
        if let Some(dir) = path.parent() {
            crate::fsutil::ensure_private_dir(dir).map_err(err)?;
        }
        if path.exists() {
            if UnixStream::connect(path).is_ok() {
                return Err(HotkeyError::Socket(format!("{}: läuft schon (anderer Tell-Prozess)", path.display())));
            }
            let _ = std::fs::remove_file(path);
        }
        let listener = UnixListener::bind(path).map_err(err)?;
        crate::fsutil::set_mode(path, 0o600);
        let (tx, rx) = channel();
        std::thread::spawn(move || {
            for stream in listener.incoming().flatten() {
                // Ein hängender Client (verbindet, schickt nichts) darf die Tasten nicht blockieren: kurze Lesefrist, und höchstens
                // `MAX_CLIENT_BYTES` je Verbindung. Ein echter Client schickt seine Zeile sofort; die Reihenfolge von Drücken und
                // Loslassen bleibt, weil die Verbindungen nacheinander drankommen.
                let _ = stream.set_read_timeout(Some(CLIENT_READ_TIMEOUT));
                for line in BufReader::new(stream.take(MAX_CLIENT_BYTES)).lines().map_while(Result::ok) {
                    if let Some(ev) = parse_line(&line) {
                        if tx.send(ev).is_err() {
                            return;
                        }
                    }
                }
            }
        });
        Ok(rx)
    }

    /// Ein Ereignis an den laufenden Prozess schicken
    pub fn send(path: &Path, trigger: TriggerId, pressed: bool) -> Result<(), HotkeyError> {
        let err = |e: std::io::Error| HotkeyError::Socket(format!("{}: {e}", path.display()));
        let mut s = UnixStream::connect(path).map_err(err)?;
        s.write_all(format_line(trigger, pressed).as_bytes()).map_err(err)
    }
}

#[cfg(unix)]
pub use imp::{listen, send};

#[cfg(not(unix))]
pub fn listen(_path: &Path) -> Result<std::sync::mpsc::Receiver<HotkeyEvent>, HotkeyError> {
    Err(HotkeyError::Socket("Unix-Socket nur auf Linux/macOS (Windows nutzt den Tastatur-Hook)".into()))
}

#[cfg(not(unix))]
pub fn send(_path: &Path, _trigger: TriggerId, _pressed: bool) -> Result<(), HotkeyError> {
    Err(HotkeyError::Socket("Unix-Socket nur auf Linux/macOS (Windows nutzt den Tastatur-Hook)".into()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn line_format_roundtrip() {
        for t in TriggerId::ALL {
            for p in [true, false] {
                assert_eq!(parse_line(&format_line(t, p)), Some(HotkeyEvent { trigger: t, pressed: p, cancelled: false }));
            }
        }
        assert_eq!(parse_line("press nope"), None);
        assert_eq!(parse_line("tap primary"), None);
        assert_eq!(parse_line("press primary extra"), None);
    }

    #[test]
    fn socket_path_prefers_runtime_dir() {
        assert_eq!(socket_path(Some("/run/user/1000"), Path::new("/h")), Path::new("/run/user/1000/tell/trigger.sock"));
        assert_eq!(socket_path(None, Path::new("/h")), Path::new("/h/trigger.sock"));
    }

    #[cfg(unix)]
    #[test]
    fn events_arrive_over_the_socket() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("t.sock");
        let rx = listen(&path).unwrap();
        send(&path, TriggerId::Primary, true).unwrap();
        send(&path, TriggerId::Primary, false).unwrap();
        let t = std::time::Duration::from_secs(2);
        assert_eq!(rx.recv_timeout(t).unwrap(), HotkeyEvent { trigger: TriggerId::Primary, pressed: true, cancelled: false });
        assert_eq!(rx.recv_timeout(t).unwrap(), HotkeyEvent { trigger: TriggerId::Primary, pressed: false, cancelled: false });
        // zweiter Prozess auf demselben Socket wird abgewiesen
        assert!(listen(&path).is_err());
    }

    #[cfg(unix)]
    #[test]
    fn a_stalled_client_cannot_block_the_hotkeys() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("t.sock");
        let rx = listen(&path).unwrap();
        // verbindet und schickt nichts (und lässt die Verbindung offen)
        let _stalled = std::os::unix::net::UnixStream::connect(&path).unwrap();
        send(&path, TriggerId::Secondary, true).unwrap();
        let ev = rx.recv_timeout(std::time::Duration::from_secs(4)).expect("die Taste kommt nach der Lesefrist an");
        assert_eq!(ev, HotkeyEvent { trigger: TriggerId::Secondary, pressed: true, cancelled: false });
    }

    #[cfg(unix)]
    #[test]
    fn an_endless_line_is_cut_off() {
        use std::io::Write;
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("t.sock");
        let rx = listen(&path).unwrap();
        let mut flood = std::os::unix::net::UnixStream::connect(&path).unwrap();
        let _ = flood.write_all(&vec![b'x'; 64 * 1024]);
        drop(flood);
        send(&path, TriggerId::Primary, true).unwrap();
        let ev = rx.recv_timeout(std::time::Duration::from_secs(4)).unwrap();
        assert_eq!(ev.trigger, TriggerId::Primary);
    }
}
