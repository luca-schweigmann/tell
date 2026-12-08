//! Einfügen unter einem echten Wayland-Compositor mit Data-Control (sway headless): `tell clipboard-serve` legt alle Formate so
//! zurück, wie `wl-paste` sie vorher las, und der echte `WtypeInjector` (`wl-copy --foreground`, `wtype`, Zurücklegen über
//! `SystemRunner::serve_formats`) fügt in ein echtes Terminal ein, ohne eine Kopie des Nutzers zu überschreiben. Ohne
//! `WAYLAND_DISPLAY`, `wl-paste`, `wtype` oder `foot` wird nichts geprüft (der Lauf sagt das); `linux/live-check.sh` startet alles,
//! nacheinander (`--test-threads=1`: es gibt nur eine Zwischenablage).
#![cfg(target_os = "linux")]

use std::io::{Read, Write};
use std::path::Path;
use std::process::{Command, Stdio};
use std::sync::Arc;
use std::time::{Duration, Instant};
use tell_core::platform::{clip_formats, CommandRunner, PasteChord, SystemRunner, TextInjector, WtypeInjector};

fn ready() -> bool {
    let ok = std::env::var_os("WAYLAND_DISPLAY").is_some() && Command::new("wl-paste").arg("--version").output().is_ok();
    if !ok {
        eprintln!("übersprungen: kein Wayland-Compositor oder kein wl-clipboard");
    }
    ok
}

fn has(program: &str) -> bool {
    let ok = tell_core::platform::runner::which(program);
    if !ok {
        eprintln!("übersprungen: {program} fehlt");
    }
    ok
}

fn tell() -> Command {
    Command::new(env!("CARGO_BIN_EXE_tell"))
}

/// Wie `SystemRunner::serve_formats`: Formate auf stdin, warten auf „ok“, dann bedient der Prozess allein weiter
fn serve(formats: &[(String, Vec<u8>)]) {
    let mut child = tell().arg("clipboard-serve").stdin(Stdio::piped()).stdout(Stdio::piped()).spawn().unwrap();
    child.stdin.take().unwrap().write_all(&clip_formats::encode(formats)).unwrap();
    let mut ok = [0u8; 3];
    child.stdout.take().unwrap().read_exact(&mut ok).unwrap();
    assert_eq!(&ok, b"ok\n");
    std::thread::spawn(move || child.wait());
}

fn paste(args: &[&str]) -> Vec<u8> {
    let out = Command::new("wl-paste").args(args).output().unwrap();
    assert!(out.status.success(), "wl-paste {args:?}: {}", String::from_utf8_lossy(&out.stderr));
    out.stdout
}

fn read_back(types: &[&str]) -> Vec<(String, Vec<u8>)> {
    types.iter().map(|t| (t.to_string(), paste(&["--no-newline", "--type", t]))).collect()
}

#[test]
fn every_format_survives_a_dictation_on_a_real_compositor() {
    if !ready() {
        return;
    }
    assert!(tell().args(["clipboard-serve", "--probe"]).status().unwrap().success(), "sway hat Data-Control");
    let png: Vec<u8> = [&b"\x89PNG\r\n\x1a\n"[..], &(0..=255u8).collect::<Vec<_>>()].concat();
    let original = vec![
        ("text/html".to_string(), b"<b>Gr\xc3\xb6\xc3\x9fe</b>".to_vec()),
        ("text/plain;charset=utf-8".to_string(), "Größe".as_bytes().to_vec()),
        ("image/png".to_string(), png),
    ];
    serve(&original); // was der Nutzer vorher kopiert hatte

    let listed = String::from_utf8(paste(&["--list-types"])).unwrap();
    let types: Vec<&str> = listed.lines().collect();
    for (mime, _) in &original {
        assert!(types.contains(&mime.as_str()), "{mime} fehlt in {types:?}");
    }
    let saved = read_back(&["text/html", "text/plain;charset=utf-8", "image/png"]);
    assert_eq!(saved, original, "Bytes unverändert gelesen");

    // das Diktat belegt die Zwischenablage, danach legt Tell alles zurück
    assert!(Command::new("wl-copy").arg("diktierter Text").status().unwrap().success());
    std::thread::sleep(std::time::Duration::from_millis(200));
    assert_eq!(paste(&["--no-newline"]), b"diktierter Text");
    serve(&saved);
    assert_eq!(read_back(&["text/html", "text/plain;charset=utf-8", "image/png"]), original, "alle Formate wieder da");
    let _ = Command::new("wl-copy").arg("--clear").status(); // der Anbieter endet damit
}

fn rich_original() -> Vec<(String, Vec<u8>)> {
    let png: Vec<u8> = [&b"\x89PNG\r\n\x1a\n"[..], &(0..=255u8).collect::<Vec<_>>()].concat();
    vec![
        ("text/html".to_string(), b"<i>vorher kopiert</i>".to_vec()),
        ("text/plain;charset=utf-8".to_string(), "vorher kopiert".as_bytes().to_vec()),
        ("image/png".to_string(), png),
    ]
}

/// Terminal, das alles Eingefügte in `file` schreibt; sway gibt dem neuen Fenster den Fokus
fn terminal_writing_to(file: &Path) -> std::process::Child {
    let child = Command::new("foot").args(["sh", "-c", &format!("stty -icanon -echo; exec cat > '{}'", file.display())]).spawn().unwrap();
    let t = Instant::now();
    while !file.exists() && t.elapsed() < Duration::from_secs(10) {
        std::thread::sleep(Duration::from_millis(50));
    }
    assert!(file.exists(), "foot startet nicht");
    std::thread::sleep(Duration::from_millis(500)); // Fenster ist gezeigt und hat den Fokus
    child
}

fn wait_for_text(file: &Path, text: &str) -> String {
    let t = Instant::now();
    loop {
        let got = std::fs::read_to_string(file).unwrap_or_default().replace("\x1b[200~", "").replace("\x1b[201~", "");
        if got.contains(text) || t.elapsed() > Duration::from_secs(10) {
            return got;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
}

#[test]
fn the_real_injector_pastes_into_a_terminal_and_never_overwrites_a_copy_made_meanwhile() {
    if !ready() || !has("wtype") || !has("foot") {
        return;
    }
    std::env::set_var("TELL_CLIPBOARD_HELPER", env!("CARGO_BIN_EXE_tell"));
    let runner: Arc<dyn CommandRunner> = Arc::new(SystemRunner);
    assert!(runner.serves_formats(), "SystemRunner erkennt Data-Control über tell clipboard-serve --probe");
    let original = rich_original();
    serve(&original);
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("terminal.txt");
    let mut term = terminal_writing_to(&file);

    // Diktat: wl-copy --foreground hält den Text, wtype drückt Strg+Umschalt+V, danach kommen alle Formate zurück
    let mut inj = WtypeInjector::new(runner.clone());
    inj.paste_chord = PasteChord::CtrlShiftV;
    let text = "Diktat über Wayland: Größe, Maß und Fuß.";
    inj.insert(text).unwrap();
    assert_eq!(inj.take_warning(), None);
    assert_eq!(wait_for_text(&file, text), text, "genau einmal eingefügt");
    let types = ["text/html", "text/plain;charset=utf-8", "image/png"];
    assert_eq!(read_back(&types), original, "Bild, HTML und Text nach dem Diktat wieder da");

    // der Nutzer kopiert, während Tell noch auf das Einfügen wartet: seine Kopie bleibt
    let mut slow = WtypeInjector::new(runner.clone());
    slow.paste_chord = PasteChord::CtrlShiftV;
    slow.after_paste = Duration::from_millis(1500);
    let copier = std::thread::spawn(|| {
        std::thread::sleep(Duration::from_millis(700));
        assert!(Command::new("wl-copy").arg("vom Nutzer kopiert").status().unwrap().success());
    });
    slow.insert(" Zweites Diktat.").unwrap();
    copier.join().unwrap();
    std::thread::sleep(Duration::from_millis(300));
    assert_eq!(paste(&["--no-newline"]), b"vom Nutzer kopiert", "Tell legt nichts über eine neue Kopie");
    assert_eq!(slow.take_warning(), None);
    assert!(wait_for_text(&file, " Zweites Diktat.").ends_with(" Zweites Diktat."));
    let _ = term.kill();
    let _ = term.wait();
    let _ = Command::new("wl-copy").arg("--clear").status();
}

#[test]
fn plain_text_and_an_empty_clipboard_come_back_only_through_the_provider() {
    if !ready() || !has("wtype") || !has("foot") {
        return;
    }
    std::env::set_var("TELL_CLIPBOARD_HELPER", env!("CARGO_BIN_EXE_tell"));
    let runner: Arc<dyn CommandRunner> = Arc::new(SystemRunner);
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("terminal.txt");
    let mut term = terminal_writing_to(&file);
    let mut inj = WtypeInjector::new(runner);
    inj.paste_chord = PasteChord::CtrlShiftV;

    // reiner Text davor: kommt über `tell clipboard-serve` zurück (bedingt, kein `wl-copy` nach der Prüfung)
    assert!(Command::new("wl-copy").arg("alter Text").status().unwrap().success());
    inj.insert("Erstes Diktat.").unwrap();
    assert_eq!(inj.take_warning(), None);
    assert!(wait_for_text(&file, "Erstes Diktat.").contains("Erstes Diktat."));
    assert_eq!(paste(&["--no-newline"]), b"alter Text", "der alte Text ist zurück");

    // leer davor: danach wieder leer
    assert!(Command::new("wl-copy").arg("--clear").status().unwrap().success());
    std::thread::sleep(Duration::from_millis(200));
    inj.insert(" Zweites Diktat.").unwrap();
    assert_eq!(inj.take_warning(), None);
    assert!(wait_for_text(&file, " Zweites Diktat.").ends_with(" Zweites Diktat."));
    let out = Command::new("wl-paste").output().unwrap();
    assert!(!out.status.success(), "wieder leer, nicht das Diktat: {:?}", String::from_utf8_lossy(&out.stdout));
    let _ = term.kill();
    let _ = term.wait();
}
