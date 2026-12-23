//! Text in die Zwischenablage: `wl-copy` unter Wayland, `xclip` unter X11

use std::io::{Read, Write};
use std::process::{Command, Stdio};

type Candidate = (&'static str, &'static [&'static str]);

pub fn candidates(wayland: bool, x11: bool) -> &'static [Candidate] {
    const WL: Candidate = ("wl-copy", &[]);
    const XCLIP: Candidate = ("xclip", &["-selection", "clipboard", "-i"]);
    match (wayland, x11) {
        (true, false) => &[WL],
        (false, true) => &[XCLIP],
        _ => &[WL, XCLIP],
    }
}

/// Der Text geht über stdin, nie als Argument. Erfolg heißt: geschrieben und das Werkzeug endete mit 0.
pub fn copy(text: &str, env: &dyn Fn(&str) -> Option<String>) -> Result<(), String> {
    let set = |k: &str| env(k).is_some_and(|v| !v.trim().is_empty());
    let session = env("XDG_SESSION_TYPE").unwrap_or_default().to_ascii_lowercase();
    let mut last = "Weder wl-copy noch xclip gefunden".to_string();
    for (program, args) in candidates(set("WAYLAND_DISPLAY") || session == "wayland", set("DISPLAY") || session == "x11") {
        match run(program, args, text) {
            Ok(()) => return Ok(()),
            Err(e) => last = format!("{program}: {e}"),
        }
    }
    Err(last)
}

fn run(program: &str, args: &[&str], text: &str) -> Result<(), String> {
    let mut child = Command::new(program)
        .args(args)
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("nicht startbar: {e}"))?;
    // Danach ist stdin geschlossen, damit das Werkzeug fertig wird
    let written = child.stdin.take().map_or(Ok(()), |mut stdin| stdin.write_all(text.as_bytes()));
    if let Err(e) = written {
        let _ = child.kill();
        let _ = child.wait();
        return Err(format!("Schreiben fehlgeschlagen: {e}"));
    }
    let status = child.wait().map_err(|e| e.to_string())?;
    if status.success() {
        return Ok(());
    }
    let mut detail = String::new();
    if let Some(err) = child.stderr.take() {
        let _ = err.take(1024).read_to_string(&mut detail);
    }
    Err(format!("{status} {}", detail.trim()))
}
