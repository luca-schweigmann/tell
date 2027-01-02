//! Tastengriff unter einem echten X-Server (Xvfb) mit echten XTEST-Tastendrücken über `xdotool`. Ohne `DISPLAY` oder
//! `xdotool` wird nichts geprüft (der Lauf sagt das); `linux/live-check.sh` startet beides.
#![cfg(target_os = "linux")]

use std::process::Command;
use std::sync::mpsc::{channel, Receiver};
use std::time::Duration;
use std::sync::Arc;
use tell_core::platform::x11::X11Hotkey;
use tell_core::platform::{Chord, HotkeyEvent, SystemRunner, TextInjector, TriggerId, XdotoolInjector};

fn ready() -> bool {
    let ok = std::env::var_os("DISPLAY").is_some() && Command::new("xdotool").arg("version").output().is_ok_and(|o| o.status.success());
    if !ok {
        eprintln!("übersprungen: kein X-Server oder kein xdotool");
    }
    ok
}

fn xdotool(args: &[&str]) {
    assert!(Command::new("xdotool").args(args).status().unwrap().success(), "xdotool {args:?}");
    std::thread::sleep(Duration::from_millis(120));
}

#[track_caller]
fn next(rx: &Receiver<HotkeyEvent>) -> HotkeyEvent {
    rx.recv_timeout(Duration::from_secs(3)).expect("kein Ereignis vom X-Server")
}

fn grab(chord: &str) -> Receiver<HotkeyEvent> {
    let mut h = X11Hotkey::connect().unwrap();
    h.register(TriggerId::Primary, &Chord::parse(chord).unwrap()).unwrap();
    let (tx, rx) = channel();
    std::thread::spawn(move || h.run(tx));
    std::thread::sleep(Duration::from_millis(200));
    rx
}

#[test]
fn x11_hold_to_talk_and_altgr_style_cancel_on_a_real_server() {
    if !ready() {
        return;
    }
    // Kombination: Drücken und Loslassen, auch mit NumLock-Varianten gegriffen (nie Strg+Alt+F-Taste: die nimmt XKB selbst
    // für den Konsolenwechsel)
    let rx = grab("ctrl+alt+space");
    xdotool(&["keydown", "ctrl+alt+space"]);
    assert_eq!(next(&rx), HotkeyEvent { trigger: TriggerId::Primary, pressed: true, cancelled: false });
    std::thread::sleep(Duration::from_millis(400));
    assert!(rx.try_recv().is_err(), "gehalten: kein Loslassen und keine Wiederholung");
    xdotool(&["keyup", "space"]);
    xdotool(&["keyup", "ctrl+alt"]);
    assert_eq!(next(&rx), HotkeyEvent { trigger: TriggerId::Primary, pressed: false, cancelled: false });

    // Modifier allein (rechte Strg): halten zum Sprechen, eine zweite Taste dazu bricht ab
    let rx = grab("rightctrl");
    xdotool(&["keydown", "Control_R"]);
    assert!(next(&rx).pressed);
    xdotool(&["keyup", "Control_R"]);
    assert_eq!(next(&rx), HotkeyEvent { trigger: TriggerId::Primary, pressed: false, cancelled: false });
    xdotool(&["keydown", "Control_R"]);
    assert!(next(&rx).pressed);
    xdotool(&["keydown", "q"]);
    assert_eq!(next(&rx), HotkeyEvent { trigger: TriggerId::Primary, pressed: false, cancelled: true });
    xdotool(&["keyup", "q"]);
    xdotool(&["keyup", "Control_R"]);
    assert!(rx.recv_timeout(Duration::from_millis(500)).is_err(), "nach dem Abbruch kein zweites Loslassen");
}

#[test]
fn x11_reports_a_key_taken_by_another_program() {
    if !ready() {
        return;
    }
    let _first = grab("super+shift+d");
    let mut second = X11Hotkey::connect().unwrap();
    let err = second.register(TriggerId::Primary, &Chord::parse("super+shift+d").unwrap()).unwrap_err();
    assert!(err.contains("belegt"), "{err}");
}

#[test]
fn x11_types_a_long_dictation_in_pieces_into_a_real_window() {
    if !ready() || !tell_core::platform::runner::which("xterm") {
        eprintln!("übersprungen: kein xterm");
        return;
    }
    // Deutsche Belegung wie bei den Nutzern: ö, ü und ß liegen dann auf Tasten. Unter US-Belegung legt xdotool solche Zeichen
    // kurz auf eine freie Taste, und dabei geht gelegentlich eines verloren (Grenze im README)
    assert!(Command::new("setxkbmap").arg("de").status().is_ok_and(|s| s.success()), "setxkbmap de (Paket x11-xkb-utils)");
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("getippt.txt");
    let ready = dir.path().join("bereit");
    let script = format!("stty -icanon -echo; : > '{}'; exec cat > '{}'", ready.display(), file.display());
    let mut term = Command::new("xterm").env("LC_ALL", "C.UTF-8").args(["-u8", "-geometry", "200x60+0+0", "-e", "sh", "-c", &script]).spawn().unwrap();
    let t = std::time::Instant::now();
    while !ready.exists() && t.elapsed() < Duration::from_secs(10) {
        std::thread::sleep(Duration::from_millis(50));
    }
    // ohne Fenstermanager: Fokus ausdrücklich setzen, Zeiger ins Fenster
    xdotool(&["search", "--sync", "--class", "xterm", "windowfocus"]);
    xdotool(&["mousemove", "200", "200"]);
    let id = Command::new("xdotool").args(["search", "--class", "xterm"]).output().unwrap().stdout;
    let classes: Vec<_> = String::from_utf8(id).unwrap().lines().filter_map(|w| tell_core::platform::x11::window_class(w.parse().unwrap())).collect();
    assert!(classes.iter().any(|c| c.eq_ignore_ascii_case("xterm")), "{classes:?}");
    let text: String = (1..).map(|i| format!("Satz {i}: Tell tippt lange Diktate in Stücken, Größe und Maß bleiben. ")).take_while({
        let mut n = 0;
        move |s: &String| {
            n += s.chars().count();
            n <= 2400
        }
    }).collect();
    assert!(text.chars().count() > 2000, "{}", text.chars().count());
    // Mit `xclip`: Markierung und Zwischenablage sind belegt, im Fenster darf trotzdem nur das Diktat ankommen.
    for selection in ["primary", "clipboard"] {
        let _ = Command::new("sh").args(["-c", &format!("command -v xclip >/dev/null && printf Markiert | xclip -selection {selection} -i >/dev/null 2>&1")]).status();
    }
    XdotoolInjector::new(Arc::new(SystemRunner)).insert(&text).unwrap();
    let t = std::time::Instant::now();
    let mut got = String::new();
    while t.elapsed() < Duration::from_secs(60) {
        got = std::fs::read_to_string(&file).unwrap_or_default();
        if got.chars().count() >= text.chars().count() {
            break;
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    let _ = term.kill();
    let _ = term.wait();
    let _ = Command::new("setxkbmap").arg("us").status();
    let first = got.chars().zip(text.chars()).position(|(a, b)| a != b).unwrap_or(got.chars().count().min(text.chars().count()));
    let around = |s: &str| s.chars().skip(first.saturating_sub(20)).take(60).collect::<String>();
    assert_eq!(got, text, "erste Abweichung bei Zeichen {first}: getippt {:?}, erwartet {:?}", around(&got), around(&text));
}
