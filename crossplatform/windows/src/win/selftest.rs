//! `tell.exe win-selftest [--json]`: prüft auf einem echten Windows ohne Fenster, Tasten oder Mikrofon, was sich headless
//! prüfen lässt: Schreibort, Rechte, Zwischenablage samt Wiederherstellung, den Ablege-Weg des Injektors, Taste, Geräte,
//! Modell und Paketstand. Exit-Code 1, sobald eine nötige Prüfung scheitert oder nicht laufen konnte.

use super::audio::list_mics;
use super::os::{own_integrity, WinOs, HIGH_INTEGRITY};
use super::update;
use crate::insert::{Blocked, ClipboardContent, InsertOs, Outcome, SafeInjector, Target};
use crate::paths::{self, Layout};
use serde_json::{json, Value};
use tell_core::config::Config;
use tell_core::home::Paths;
use tell_core::platform::windows::chord_vks;
use tell_core::platform::{Chord, TextInjector};

const SAMPLE: &str = "Tell Selbsttest: Größe 5 €, Maß, äöüß ÄÖÜ 😀";

#[derive(Clone, Copy, PartialEq, Eq)]
enum Status {
    Ok,
    Failed,
    /// Nicht geprüft. Bei einer nötigen Prüfung ist das kein Bestehen.
    Skipped,
}

struct Check {
    name: &'static str,
    status: Status,
    required: bool,
    detail: String,
}

struct Verdict(Status, String);

impl From<Result<String, String>> for Verdict {
    fn from(r: Result<String, String>) -> Self {
        match r {
            Ok(detail) => Verdict(Status::Ok, detail),
            Err(detail) => Verdict(Status::Failed, detail),
        }
    }
}

fn push(checks: &mut Vec<Check>, name: &'static str, required: bool, Verdict(status, detail): Verdict) {
    checks.push(Check { name, status, required, detail });
}

fn add(checks: &mut Vec<Check>, name: &'static str, required: bool, result: Result<String, String>) {
    push(checks, name, required, result.into());
}

/// Erkennung nach den Einstellungen: Modellordner wie in der App, Cohere unter `models/`, ONNX Runtime neben `tell.exe`
/// oder in `<home>/runtime`
pub(super) fn engine_spec(layout: &Layout, config: &Config) -> tell_core::asr::EngineSpec {
    use tell_core::asr::{CohereMode, EngineSpec, COHERE_MODEL_NAME};
    let exists = |p: &std::path::Path| p.exists();
    EngineSpec {
        engine: config.string("asr-engine"),
        parakeet_dir: paths::model_dir(layout, &config.string("model-dir"), &config.string("model"), &exists),
        cohere_dir: paths::model_dir(layout, "", COHERE_MODEL_NAME, &exists),
        runtime: layout.home.join("runtime").join("onnxruntime.dll"),
        threads: tell_core::asr::auto_threads(config.int("num-threads")),
        language: config.string("cohere-language"),
        config: Some(Paths::new(&layout.home).config()),
        mode: CohereMode::parse(&config.string("cohere-mode")),
    }
}

fn home_writable(layout: &Layout) -> Result<String, String> {
    std::fs::create_dir_all(&layout.home).map_err(|e| format!("{}: {e}", layout.home.display()))?;
    let probe = layout.home.join(".tell-selftest");
    std::fs::write(&probe, SAMPLE).map_err(|e| e.to_string())?;
    let back = std::fs::read_to_string(&probe).map_err(|e| e.to_string())?;
    std::fs::remove_file(&probe).map_err(|e| e.to_string())?;
    (back == SAMPLE).then(|| layout.home.display().to_string()).ok_or_else(|| "Inhalt stimmt nicht".into())
}

/// Die Zwischenablage-Prüfungen ersetzen den Inhalt kurz und spielen ihn zurück. Das geht verlustfrei nur mit reinem Text
/// oder leerer Zwischenablage; sonst wird nicht geprüft und das auch so gemeldet.
fn testable(before: &ClipboardContent) -> Result<(), Verdict> {
    match before {
        ClipboardContent::Empty | ClipboardContent::Text(_) => Ok(()),
        ClipboardContent::Other => Err(Verdict(
            Status::Skipped,
            "nicht geprüft: in der Zwischenablage liegt mehr als reiner Text (Bild, Dateien, formatierter Text), den der Test nicht zurückspielen könnte. Bitte ein Wort als reinen Text kopieren und den Selbsttest wiederholen.".into(),
        )),
        ClipboardContent::Unavailable => Err(Verdict(Status::Skipped, "nicht geprüft: die Zwischenablage ließ sich nicht öffnen (von einer anderen App belegt oder in dieser Sitzung nicht verfügbar).".into())),
    }
}

/// Umlaute durch die echte Zwischenablage und zurück; danach liegt wieder der alte Inhalt dort. Das Zurückspielen läuft
/// über denselben Weg wie nach einem Strg+V (nur solange dort noch Tells eigener Text liegt).
fn clipboard_roundtrip() -> Verdict {
    let os = WinOs;
    let (before, seen) = os.read_clipboard();
    if let Err(skip) = testable(&before) {
        return skip;
    }
    let result: Result<String, String> = (|| {
        let ours = os.write_clipboard(SAMPLE, true, Some(seen))?.ok_or("die Zwischenablage hat sich während des Tests geändert")?;
        let got = os.read_clipboard().0;
        let restored = os.restore_clipboard(&before, ours);
        if got != ClipboardContent::Text(SAMPLE.into()) {
            return Err(format!("gelesen: {got:?}"));
        }
        if !restored? {
            return Err("Tells eigener Text wurde beim Zurückspielen nicht wiedererkannt".into());
        }
        (os.read_clipboard().0 == before).then(|| "Umlaute, € und Emoji unverändert; alter Inhalt wiederhergestellt".into()).ok_or_else(|| "alter Inhalt kam nicht zurück".into())
    })();
    result.into()
}

/// Der Ablege-Weg mit echtem Windows: ein Zielfenster, das es nicht gibt, darf nichts tippen und muss den Text ablegen.
fn blocked_target_keeps_text() -> Verdict {
    let os = WinOs;
    let (before, seen) = os.read_clipboard();
    if let Err(skip) = testable(&before) {
        return skip;
    }
    let injector = SafeInjector::new(WinOs, true);
    // Sicherung und Schreibbedingung stammen aus demselben Schnappschuss (`seen`).
    injector.arm_with_clipboard_sequence(Target::Window(-1), seen);
    let result = injector.insert(SAMPLE).map_err(|e| e.to_string());
    let outcome = injector.take_outcome();
    let token = injector.take_clipboard_token();
    let on_clipboard = os.read_clipboard().0;
    let restored = match token {
        Some(ours) => os.restore_clipboard(&before, ours),
        None => Ok(true), // nichts geschrieben, also nichts zurückzubauen
    };
    let result: Result<String, String> = (|| {
        result?;
        if !restored? {
            return Err("Tells eigener Text wurde beim Zurückspielen nicht wiedererkannt".into());
        }
        match outcome {
            Some(Outcome::Clipboard(Blocked::FocusChanged | Blocked::NoTarget)) if on_clipboard == ClipboardContent::Text(SAMPLE.into()) => {
                Ok("nichts getippt, Text lag in der Zwischenablage".into())
            }
            other => Err(format!("Ergebnis {other:?}, Zwischenablage {on_clipboard:?}")),
        }
    })();
    result.into()
}

pub fn run(layout: &Layout, json_out: bool) -> (i32, String) {
    let mut checks = Vec::new();

    add(&mut checks, "home_writable", true, home_writable(layout));
    let integrity = own_integrity();
    let elevated = integrity.map(|i| i >= HIGH_INTEGRITY).unwrap_or(false);
    add(&mut checks, "integrity_level", true, integrity.map(|i| format!("0x{i:04X}")).ok_or_else(|| "Token nicht lesbar".into()));
    push(&mut checks, "clipboard_roundtrip", true, clipboard_roundtrip());
    push(&mut checks, "blocked_target_keeps_text", true, blocked_target_keeps_text());

    let config = Config::load(&Paths::new(&layout.home).config());
    let chord = config.string("trigger.primary");
    add(
        &mut checks,
        "hotkey",
        true,
        Chord::parse(&chord).map_err(|e| e.to_string()).and_then(|c| chord_vks(&c).map(|v| format!("{chord} → {v:02X?}")).ok_or_else(|| format!("{chord}: kein Windows-Tastencode"))),
    );
    add(
        &mut checks,
        "microphones",
        false,
        list_mics().and_then(|m| if m.is_empty() { Err("kein Mikrofon".into()) } else { Ok(m.iter().map(|d| format!("{}{}", d.name, if d.bluetooth { " (Bluetooth)" } else { "" })).collect::<Vec<_>>().join("; ")) }),
    );
    let model_dir = paths::model_dir(layout, &config.string("model-dir"), &config.string("model"), &|p| p.exists());
    let model_label = std::fs::read_to_string(model_dir.join("NOTICE.txt"))
        .ok()
        .filter(|t| t.contains("Parakeet Ultra"))
        .map(|_| "Parakeet Ultra")
        .unwrap_or("Parakeet");
    add(
        &mut checks,
        "model",
        false,
        if tell_core::asr::model_complete(&model_dir) {
            Ok(format!("{model_label} ({})", model_dir.display()))
        } else {
            Err(format!("fehlt oder unvollständig: {}", model_dir.display()))
        },
    );
    add(&mut checks, "speech_engine", false, if cfg!(feature = "sherpa") { Ok("sherpa-onnx".into()) } else { Err("dieser Build enthält keine Spracherkennung (Feature sherpa)".into()) });
    let spec = engine_spec(layout, &config);
    if spec.wants_cohere() {
        add(&mut checks, "cohere", false, spec.cohere_problem().map_or_else(|| Ok(spec.cohere_dir.display().to_string()), |why| Err(format!("Rückfall auf Parakeet: {why}"))));
    }
    let pkg = if super::autostart::store_package() {
        Ok(format!("Microsoft Store (MSIX) {}", env!("CARGO_PKG_VERSION")))
    } else if let Some(v) = update::installed_version() {
        Ok(format!("Velopack-Paket {v}"))
    } else {
        Err("läuft nicht aus einem Store- oder Velopack-Paket".into())
    };
    add(&mut checks, "package", false, pkg);

    // Eine übersprungene nötige Prüfung ist nicht bestanden: der Selbsttest ist dann nicht grün.
    let ok = checks.iter().all(|c| c.status == Status::Ok || !c.required);
    let text = if json_out {
        let items: Vec<Value> = checks.iter().map(|c| json!({"name": c.name, "ok": c.status == Status::Ok, "skipped": c.status == Status::Skipped, "required": c.required, "detail": c.detail})).collect();
        json!({
            "ok": ok,
            "version": env!("CARGO_PKG_VERSION"),
            "mode": layout.mode.as_str(),
            "home": layout.home.display().to_string(),
            "exe_dir": layout.exe_dir.display().to_string(),
            "elevated": elevated,
            "update_feed": update::feed(),
            "checks": items,
        })
        .to_string()
    } else {
        let mut lines = vec![format!("Tell {} · {} · {}", env!("CARGO_PKG_VERSION"), layout.mode.as_str(), layout.home.display())];
        let label = |c: &Check| match (c.status, c.required) {
            (Status::Ok, _) => "[ok]",
            (Status::Skipped, true) => "[offen]",
            (Status::Failed, true) => "[FEHLT]",
            (_, false) => "[Hinweis]",
        };
        lines.extend(checks.iter().map(|c| format!("{:<9} {:<26} {}", label(c), c.name, c.detail)));
        if !ok {
            let skipped = checks.iter().filter(|c| c.required && c.status == Status::Skipped).count();
            let failed = checks.iter().filter(|c| c.required && c.status == Status::Failed).count();
            lines.push(format!("Nicht bestanden: {failed} fehlgeschlagen, {skipped} nicht geprüft."));
        }
        lines.join("\n")
    };
    (if ok { 0 } else { 1 }, text + "\n")
}
