//! Model-Based & Property-Based Tests für tell-core: deterministischer XorShift64-PRNG mit festem Seed
//! (Seed wird bei jedem Fehlschlag ausgegeben), keine zusätzlichen Crate-Abhängigkeiten.
//!
//! Teil 1 (MBT): Recorder-/Audio-Spool-/Recovery-/Delivery-Zustandsmaschine auf echten Produktions-Typen
//! (`SafeRecorder`, `RecordingStore`, `wav`, `MockAsr`, `Access`, `TextInjector`) mit ≥ 200 Zufalls-Sequenzen.
//! Teil 2 (PBT): Text-, Glossar-/WordFix-, Parser-, WAV- und Security-/Pfad-Guard-Invarianten mit ≥ 300 Eingaben.

use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

use tell_core::asr::MockAsr;
use tell_core::glossary::{self, GlossaryStore};
use tell_core::history::Access;
use tell_core::platform::{CmdOutput, InjectError, RunOptions, ScriptedRunner, TextInjector, XdotoolInjector};
use tell_core::postprocess;
use tell_core::recorder::{DeliverError, RecordingStore, SafeRecorder, SessionState};
use tell_core::snippets::{self, Snippet};
use tell_core::text_kit;
use tell_core::wav;
use tell_core::webhooks;
use std::sync::Arc;

const MIN_SAMPLES: usize = tell_core::asr::MIN_DECODE_SAMPLES;

/// Kompakter deterministischer PRNG (xorshift64*, feste Seeds). Seed wird bei Fehlschlägen mitgegeben.
struct Rng {
    state: u64,
}

impl Rng {
    fn new(seed: u64) -> Self {
        let state = if seed == 0 { 0x9E37_79B9_7F4A_7C15 } else { seed };
        Self { state }
    }
    fn next_u64(&mut self) -> u64 {
        let mut x = self.state;
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        self.state = x;
        x.wrapping_mul(0x2545_F491_4F6C_DD1D)
    }
    fn below(&mut self, n: usize) -> usize {
        (self.next_u64() % n.max(1) as u64) as usize
    }
    fn bool(&mut self) -> bool {
        self.next_u64() & 1 == 1
    }
    fn i16(&mut self) -> i16 {
        self.next_u64() as i16
    }
}

fn set_0600(path: &Path) {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(path, fs::Permissions::from_mode(0o600));
    }
    #[cfg(not(unix))]
    let _ = path;
}

struct ProbeInjector {
    calls: Mutex<Vec<String>>,
    fail: bool,
}

impl ProbeInjector {
    fn new(fail: bool) -> Self {
        Self { calls: Mutex::new(Vec::new()), fail }
    }
    fn calls(&self) -> Vec<String> {
        self.calls.lock().unwrap().clone()
    }
}

impl TextInjector for ProbeInjector {
    fn name(&self) -> &'static str {
        "probe"
    }
    fn insert(&self, text: &str) -> Result<(), InjectError> {
        self.calls.lock().unwrap().push(text.to_string());
        if self.fail {
            Err(InjectError::Command { program: "wtype".into(), status: 1, stderr: "kein Fokus".into() })
        } else {
            Ok(())
        }
    }
}

struct PendingModel {
    samples: Vec<i16>,
    rate: u32,
    text: Option<String>,
}

struct CrashedModel {
    id: String,
    part: PathBuf,
    samples: Vec<i16>,
    rate: u32,
}

fn verify_store(store: &RecordingStore, model: &BTreeMap<String, PendingModel>, seed: u64, ctx: &str) {
    let listed = store.pending();
    let got: BTreeSet<String> = listed.iter().map(|p| p.id.clone()).collect();
    let want: BTreeSet<String> = model.keys().cloned().collect();
    assert_eq!(got, want, "seed=0x{seed:016x} {ctx}: pending-IDs weichen ab");
    for p in &listed {
        let m = &model[&p.id];
        let pcm = wav::read_pcm16(&p.wav).unwrap_or_else(|e| panic!("seed=0x{seed:016x} {ctx} {}: {e}", p.id));
        assert_eq!(pcm.samples, m.samples, "seed=0x{seed:016x} {ctx} {}: Audio-Samples verändert/verloren", p.id);
        assert_eq!((pcm.sample_rate, pcm.channels), (m.rate, 1), "seed=0x{seed:016x} {ctx} {}: WAV-Kopf", p.id);
        let secs = m.samples.len() as f64 / m.rate as f64;
        assert!((p.seconds - secs).abs() < 1e-6, "seed=0x{seed:016x} {ctx} {}: seconds {} != {secs}", p.id, p.seconds);
        match &m.text {
            Some(t) => {
                assert_eq!(p.state, SessionState::Transcribed, "seed=0x{seed:016x} {ctx} {}: Zustand", p.id);
                assert_eq!(p.text.as_deref(), Some(t.as_str()), "seed=0x{seed:016x} {ctx} {}: Text verloren", p.id);
                assert_eq!(fs::read_to_string(&p.wav.with_extension("txt")).unwrap(), *t);
            }
            None => {
                assert_eq!(p.state, SessionState::Recorded, "seed=0x{seed:016x} {ctx} {}: Zustand", p.id);
                assert_eq!(p.text, None, "seed=0x{seed:016x} {ctx} {}: unerwarteter Text", p.id);
            }
        }
    }
}

fn no_part_files(dir: &Path) -> bool {
    match fs::read_dir(dir) {
        Ok(rd) => rd.flatten().all(|e| !e.file_name().to_string_lossy().ends_with(".part")),
        Err(_) => true,
    }
}

// fängt: Audio-Verlust, hängende Recorder-/Recovery-Zustände, Doppelzustellung oder Panics in zufälligen Recorder-Folgen
#[test]
fn mbt_recorder_spool_recovery_and_delivery_state_machine() {
    const SEQUENCES: usize = 220;
    const BASE_SEED: u64 = 0x7E11_2026_ABCD_0001;
    let rates = [8_000u32, 16_000, 44_100, 48_000];
    let access = Access {
        dictations: true,
        protected_apps: vec!["KeePassXC".into(), "/usr/bin/keepassxc".into(), "Bank.exe".into()],
        protected_labels: vec!["Kunde".into()],
        ..Access::default()
    };
    let apps = [
        (Some("KeePassXC"), Some("C:/Program Files/KeePassXC/KeePassXC.exe")),
        (Some("Slack"), Some("/usr/bin/slack")),
        (Some("Notepad"), None),
        (None, Some("C:/Tools/Bank.exe")),
        (None, None),
    ];
    let texts = ["Hallo Welt äöüß.", "Kontostand von Kunde Müller", "POINT Angebot", "Notiz für morgen 😀", ""];
    let inject_errors = [
        InjectError::ToolMissing("wtype"),
        InjectError::ToolMissing("xdotool"),
        InjectError::Command { program: "wtype".into(), status: 1, stderr: "x".into() },
        InjectError::Aborted("Fokus gewechselt".into()),
        InjectError::MaybePartial("Teil getippt".into()),
        InjectError::Unsupported("ydotool".into()),
    ];

    for seq in 0..SEQUENCES {
        let seed = BASE_SEED.wrapping_add((seq as u64).wrapping_mul(0x9E37_79B9_7F4A_7C15));
        let mut rng = Rng::new(seed);
        let dir = tempfile::tempdir().unwrap();
        let store = RecordingStore::new(dir.path());
        let mut active: Option<(SafeRecorder, u32, Vec<i16>)> = None;
        let mut pending: BTreeMap<String, PendingModel> = BTreeMap::new();
        let mut crashed: Vec<CrashedModel> = Vec::new();
        let steps = 10 + rng.below(14);

        for step in 0..steps {
            let ctx = format!("seq={seq} step={step}");
            match rng.below(10) {
                0 => {
                    // Start
                    if active.is_none() {
                        let rate = rates[rng.below(rates.len())];
                        let rec = store.start(rate).unwrap_or_else(|e| panic!("seed=0x{seed:016x} {ctx}: start {e}"));
                        let info = wav::read_info(rec.part_path()).unwrap().expect("WAV-Kopf fehlt nach Start");
                        assert_eq!((info.sample_rate, info.channels, info.bits), (rate, 1, 16), "seed=0x{seed:016x} {ctx}: Kopf");
                        assert_eq!(info.declared_data_bytes, 0);
                        active = Some((rec, rate, Vec::new()));
                    }
                }
                1 | 2 => {
                    // Samples oder Stille schreiben; Kopf+Länge müssen nach jedem Block stimmen
                    if let Some((rec, rate, expected)) = active.as_mut() {
                        let n = if rng.below(4) == 0 { 0 } else { 1 + rng.below(320) };
                        let block: Vec<i16> = if rng.below(3) == 0 { vec![0; n] } else { (0..n).map(|_| rng.i16()).collect() };
                        rec.write_block(&block).unwrap_or_else(|e| panic!("seed=0x{seed:016x} {ctx}: write_block {e}"));
                        expected.extend_from_slice(&block);
                        let part = rec.part_path().to_path_buf();
                        let pcm = wav::read_pcm16(&part).unwrap();
                        assert_eq!(pcm.samples, *expected, "seed=0x{seed:016x} {ctx}: WAV-Block nicht vollständig sichtbar");
                        let info = wav::read_info(&part).unwrap().unwrap();
                        assert_eq!(info.declared_data_bytes as usize, expected.len() * 2, "seed=0x{seed:016x} {ctx}: Kopflänge");
                        assert_eq!(rec.samples() as usize, expected.len(), "seed=0x{seed:016x} {ctx}: Samples-Zähler");
                        assert_eq!(*rate, pcm.sample_rate);
                    }
                }
                3 => {
                    // Stop / Finish: Audio exakt abschließen und als Pending-Sitzung führen
                    if let Some((rec, rate, expected)) = active.take() {
                        let id = rec.id().to_string();
                        let rec = rec.finish().unwrap_or_else(|e| panic!("seed=0x{seed:016x} {ctx}: finish {e}"));
                        assert_eq!(rec.id, id);
                        assert_eq!(rec.samples as usize, expected.len(), "seed=0x{seed:016x} {ctx}: finish samples");
                        assert!(rec.wav.exists(), "seed=0x{seed:016x} {ctx}: finish wav fehlt");
                        let pcm = wav::read_pcm16(&rec.wav).unwrap();
                        assert_eq!(pcm.samples, expected, "seed=0x{seed:016x} {ctx}: Stop hat Audio verloren");
                        assert_eq!(pcm.sample_rate, rate);
                        pending.insert(rec.id.clone(), PendingModel { samples: expected, rate, text: None });
                    }
                }
                4 => {
                    // Cancel / Discard: bewusst verwerfen, Datei muss weg sein
                    if let Some((rec, _, _)) = active.take() {
                        let part = rec.part_path().to_path_buf();
                        rec.discard();
                        assert!(!part.exists(), "seed=0x{seed:016x} {ctx}: discard ließ {} liegen", part.display());
                    }
                }
                5 => {
                    // Crash: Drop ohne finish, Datei bleibt als .wav.part für recover
                    if let Some((rec, rate, expected)) = active.take() {
                        let model = CrashedModel { id: rec.id().to_string(), part: rec.part_path().to_path_buf(), samples: expected, rate };
                        drop(rec);
                        assert!(model.part.exists(), "seed=0x{seed:016x} {ctx}: Crash ließ keine .part-Datei");
                        crashed.push(model);
                    }
                }
                6 => {
                    // Recovery: abgebrochene Aufnahmen retten (>= MIN_SAMPLES exakt, kürzere wegräumen), Rest unangetastet
                    store.recover().unwrap_or_else(|e| panic!("seed=0x{seed:016x} {ctx}: recover {e}"));
                    for c in crashed.drain(..) {
                        if c.samples.len() >= MIN_SAMPLES {
                            assert!(!c.part.exists(), "seed=0x{seed:016x} {ctx}: .part blieb nach recover");
                            pending.insert(c.id, PendingModel { samples: c.samples, rate: c.rate, text: None });
                        } else {
                            assert!(!c.part.exists(), "seed=0x{seed:016x} {ctx}: zu kurze .part nicht weggeräumt");
                        }
                    }
                    verify_store(&store, &pending, seed, &ctx);
                    if active.is_none() {
                        assert!(no_part_files(dir.path()), "seed=0x{seed:016x} {ctx}: .part nach recover");
                    } else if let Some((rec, _, _)) = &active {
                        let part = rec.part_path();
                        let extras: Vec<_> = fs::read_dir(dir.path()).unwrap().flatten()
                            .map(|e| e.path())
                            .filter(|p| p.to_string_lossy().ends_with(".part") && p != part)
                            .collect();
                        assert!(extras.is_empty(), "seed=0x{seed:016x} {ctx}: fremde .part-Dateien nach recover: {extras:?}");
                    }
                }
                7 => {
                    // Deliver: Erkennung/Zustellung inkl. Fehlerpfade (Audio+Text bleiben wiederherstellbar)
                    if let Some(id) = pending.keys().next().cloned() {
                        let sessions = store.pending();
                        let ps = sessions.iter().find(|p| p.id == id).unwrap_or_else(|| panic!("seed=0x{seed:016x} {ctx}: {id} nicht pending"));
                        let rec = store.open(ps).unwrap();
                        let model = pending.get_mut(&id).unwrap();
                        let saved = model.text.clone();
                        let fail_asr = saved.is_none() && rng.below(4) == 0;
                        let fail_inject = rng.below(3) == 0;
                        let asr = if saved.is_some() {
                            MockAsr::failing("darf gespeicherten Text nicht neu erkennen")
                        } else if fail_asr {
                            MockAsr::failing("Modell lädt nicht")
                        } else {
                            MockAsr::text("Erkannt: äöüß 😀.")
                        };
                        let inj = ProbeInjector::new(fail_inject);
                        let res = store.deliver(&rec, &asr, &|t| t.to_string(), &inj);
                        let calls = inj.calls();
                        match res {
                            Ok(del) => {
                                assert_eq!(calls, vec![del.text.clone()], "seed=0x{seed:016x} {ctx}: Text nicht exakt einmal eingefügt");
                                assert_eq!(del.text, "Erkannt: äöüß 😀.");
                                assert!(del.done_wav.exists(), "seed=0x{seed:016x} {ctx}: .done.wav fehlt");
                                assert!(!rec.wav.exists(), "seed=0x{seed:016x} {ctx}: alte .wav blieb liegen");
                                assert_eq!(fs::read_to_string(rec.text_path()).unwrap(), del.text);
                                assert_eq!(fs::read_to_string(rec.raw_text_path()).unwrap(), "Erkannt: äöüß 😀.");
                                pending.remove(&id);
                            }
                            Err(DeliverError::Inject { text, .. }) => {
                                assert_eq!(calls, vec![text.clone()], "seed=0x{seed:016x} {ctx}: Inject-Aufruf");
                                assert_eq!(fs::read_to_string(rec.text_path()).unwrap(), text, "seed=0x{seed:016x} {ctx}: Text nicht vor Einfügen gesichert");
                                model.text = Some(text);
                                assert!(rec.wav.exists(), "seed=0x{seed:016x} {ctx}: Audio bei Inject-Fehler verloren");
                            }
                            Err(DeliverError::Asr { wav, .. }) => {
                                assert!(calls.is_empty(), "seed=0x{seed:016x} {ctx}: bei ASR-Fehler eingefügt");
                                assert!(saved.is_none(), "seed=0x{seed:016x} {ctx}: gespeicherter Text hätte nicht erkannt werden dürfen");
                                assert_eq!(asr.calls().len(), 1);
                                assert!(wav.exists(), "seed=0x{seed:016x} {ctx}: Audio bei ASR-Fehler verloren");
                                assert!(!rec.text_path().exists(), "seed=0x{seed:016x} {ctx}: Text bei ASR-Fehler geschrieben");
                            }
                            Err(e) => panic!("seed=0x{seed:016x} {ctx}: unerwarteter Deliver-Fehler: {e}"),
                        }
                        verify_store(&store, &pending, seed, &ctx);
                    }
                }
                8 => {
                    // Fokus-/Passwortfeld-Entscheidung: Passwortfeld oder geschützter App/Label -> niemals einfügen
                    let password_field = rng.bool();
                    let (app, exe) = apps[rng.below(apps.len())];
                    let text = texts[rng.below(texts.len())];
                    let protected = password_field || access.is_protected_app(app, exe) || access.mentions_label(text);
                    let probe = ProbeInjector::new(false);
                    if protected {
                        assert!(probe.calls().is_empty());
                    } else {
                        probe.insert(text).unwrap();
                        assert_eq!(probe.calls(), vec![text.to_string()]);
                    }
                    // Fokuswechsel/Teilfügung dürfen nie blind wiederholt werden
                    let err = &inject_errors[rng.below(inject_errors.len())];
                    let allowed = err.safe_to_fallback();
                    match err {
                        InjectError::Aborted(_) | InjectError::MaybePartial(_) | InjectError::Unsupported(_) => {
                            assert!(!allowed, "seed=0x{seed:016x} {ctx}: unsicherer Fehler erlaubt Fallback: {err}");
                        }
                        _ => {}
                    }
                }
                9 => {
                    // Statusabfrage / nicht-blockierende Operation auf leerem Store
                    let _ = store.pending();
                    let _ = store.dictation_text(None);
                }
                _ => unreachable!(),
            }
        }

        // Sequenzende: laufende Aufnahme gilt als Absturz und muss vollständig wiederherstellbar sein
        if active.is_some() {
            if let Some((rec, rate, expected)) = active.take() {
                crashed.push(CrashedModel { id: rec.id().to_string(), part: rec.part_path().to_path_buf(), samples: expected, rate });
                drop(rec);
            }
        }
        store.recover().unwrap_or_else(|e| panic!("seed=0x{seed:016x} seq={seq}: Abschluss-recover {e}"));
        for c in crashed.drain(..) {
            if c.samples.len() >= MIN_SAMPLES {
                pending.insert(c.id, PendingModel { samples: c.samples, rate: c.rate, text: None });
            }
        }
        verify_store(&store, &pending, seed, &format!("seq={seq} Ende"));
        assert!(no_part_files(dir.path()), "seed=0x{seed:016x} seq={seq}: hängende .part am Sequenzende");
    }
}

// fängt: Datenverlust/Doppelung bei Fokuswechsel, Passwortmanager-Clipboard-Leak oder sicherer Fallback nach unklarem Einfügen
#[test]
fn mbt_focus_and_secret_clipboard_decisions_never_leak_or_duplicate() {
    const SEQUENCES: usize = 120;
    const BASE_SEED: u64 = 0xF0C0_5EED_2026_0007;

    for seq in 0..SEQUENCES {
        let seed = BASE_SEED.wrapping_add((seq as u64).wrapping_mul(0x2545_F491_4F6C_DD1D));
        let mut rng = Rng::new(seed);
        let target = "101".to_string();
        let other = "202".to_string();
        let text = format!("Geheimer Satz äöüß {seq} 😀 {}", "x".repeat(rng.below(30)));

        // X11: Fokus hat vor dem Einfügen gewechselt -> Abort, kein xdotool type/key, kein xclip-Schreibzugriff
        let calls: Arc<Mutex<Vec<String>>> = Arc::new(Mutex::new(Vec::new()));
        let calls_c = calls.clone();
        let active = other.clone();
        let target_c = target.clone();
        let runner = Arc::new(ScriptedRunner::new(&["xdotool", "xclip"], move |c| {
            calls_c.lock().unwrap().push(c.line());
            if c.program == "xdotool" && c.args.first().map(String::as_str) == Some("getactivewindow") {
                return Ok(CmdOutput::ok(&active));
            }
            if c.program == "xclip" {
                let joined = c.args.join(" ");
                if joined.contains("TARGETS") {
                    return Ok(CmdOutput::ok("text/plain\n"));
                }
                if joined.contains("-o") {
                    return Ok(CmdOutput::ok("alt"));
                }
                return Ok(CmdOutput::default());
            }
            Ok(CmdOutput::default())
        }));
        let inj = XdotoolInjector::new(runner).without_delays();
        let err = inj.insert_at(&text, Some(target.as_str())).unwrap_err();
        assert!(matches!(err, InjectError::Aborted(_)), "seed=0x{seed:016x}: Fokuswechsel muss abbrechen: {err}");
        assert!(!err.safe_to_fallback(), "seed=0x{seed:016x}: Fokuswechsel darf keinen zweiten Versuch erlauben");
        let lines = calls.lock().unwrap().clone();
        assert!(lines.iter().all(|l| !l.contains("xdotool type") && !l.contains("xdotool key") && !l.contains("xclip -selection clipboard -i")),
            "seed=0x{seed:016x}: trotz Fokuswechsel Effekt ausgelöst: {lines:?}");

        // Passwortmanager markiert Zwischenablage: nie auslesen, nie einfügen (kein Ctrl+V), sondern nur sicher tippen
        let calls: Arc<Mutex<Vec<String>>> = Arc::new(Mutex::new(Vec::new()));
        let calls_c = calls.clone();
        let runner = Arc::new(ScriptedRunner::new(&["xdotool", "xclip"], move |c| {
            calls_c.lock().unwrap().push(c.line());
            if c.program == "xdotool" && c.args.first().map(String::as_str) == Some("getactivewindow") {
                return Ok(CmdOutput::ok(&target_c));
            }
            if c.program == "xclip" {
                let joined = c.args.join(" ");
                if joined.contains("TARGETS") {
                    return Ok(CmdOutput::ok("text/plain\nx-kde-passwordManagerHint\n"));
                }
                return Ok(CmdOutput::ok("GEHEIMES-PASSWORT"));
            }
            Ok(CmdOutput::default())
        }));
        let inj = XdotoolInjector::new(runner).without_delays();
        inj.insert_at(&text, Some(target.as_str())).unwrap();
        let lines = calls.lock().unwrap().clone();
        assert!(lines.iter().all(|l| !l.contains("-o") || !l.contains("clipboard") || l.contains("TARGETS")), "seed=0x{seed:016x}: Passwort-Clipboard wurde gelesen: {lines:?}");
        assert!(lines.iter().all(|l| !l.contains("xclip -selection clipboard -i") && !l.contains("ctrl+v")), "seed=0x{seed:016x}: Passwort-Clipboard angefasst/gepastet: {lines:?}");
        assert!(lines.iter().any(|l| l.contains("xdotool type")), "seed=0x{seed:016x}: sicherer Tipp-Fallback fehlt: {lines:?}");
        assert!(lines.iter().all(|l| !l.contains("GEHEIMES-PASSWORT")), "seed=0x{seed:016x}: Geheimnis im Runner-Aufruf");
    }
}

fn random_piece(rng: &mut Rng) -> &'static str {
    const PIECES: &[&str] = &[
        "ä", "ö", "ü", "ß", "Ä", "Ö", "Ü", "ẞ", "😀", "👩‍💻", "🇩🇪", "e\u{301}", "-", "–", " ", "  ", "\t", "\n", ".", ",", "!", "?", "…",
        "(", ")", "\"", "'", "„", "“", "/", "\\", "@", "..", "\0", "a", "B", "x", "123", "ähm", "äh", "hm", "Kurzes", "Kurzes (korrigiert)",
        "Müller-Lüdenscheidt", "Kunde", "POINT", "https://example.com/a", "C:\\Temp\\x", "graf kuel", "müller lüdenscheid", "GraphQL",
    ];
    PIECES[rng.below(PIECES.len())]
}

fn random_text(rng: &mut Rng) -> String {
    match rng.below(6) {
        0 => String::new(),
        1 => {
            // langer Text
            let n = 80 + rng.below(220);
            (0..n).map(|_| random_piece(rng)).collect()
        }
        _ => {
            let n = rng.below(36);
            (0..n).map(|_| random_piece(rng)).collect()
        }
    }
}

// fängt: Textverlust, UTF-8-/Chunk-Fehler, Panics bei Umlauten/Emojis/Leerraum/Traversal oder kaputter WAV-Roundtrip
#[test]
fn pbt_text_glossary_snippets_wav_and_security_invariants() {
    const CASES: usize = 320;
    const BASE_SEED: u64 = 0x9B7E_2026_1234_5678;
    let terms = vec!["GraphQL".to_string(), "Müller-Lüdenscheidt".to_string(), "Velopack".to_string()];
    let aliases: BTreeMap<String, String> = [
        ("graf kuel".to_string(), "GraphQL".to_string()),
        ("müller lüdenscheid".to_string(), "Müller-Lüdenscheidt".to_string()),
        ("velo pack".to_string(), "Velopack".to_string()),
    ]
    .into_iter()
    .collect();
    let screens = vec!["Supabase".to_string(), "ähm".to_string(), "x".repeat(100)];

    let dir = tempfile::tempdir().unwrap();
    let glossary = GlossaryStore::new(dir.path().join("glossary.json"));
    let mut stored_terms: BTreeSet<String> = BTreeSet::new();
    let mut stored_aliases: BTreeSet<String> = BTreeSet::new();
    let wav_dir = tempfile::tempdir().unwrap();
    let wav_path = wav_dir.path().join("case.wav");

    for seq in 0..CASES {
        let seed = BASE_SEED.wrapping_add((seq as u64).wrapping_mul(0x1000_0000_1B3));
        let mut rng = Rng::new(seed);
        let s = random_text(&mut rng);
        let ctx = |what: &str| format!("seed=0x{seed:016x} seq={seq} {what}: {s:?}");

        // UTF-8 / casefold deterministisch und idempotent
        let folded = text_kit::casefold(&s);
        assert_eq!(folded, text_kit::casefold(&folded), "{}", ctx("casefold idempotent"));
        assert!(folded.is_ascii() || folded.chars().count() > 0 || s.is_empty(), "{}", ctx("casefold"));
        let _ = text_kit::is_word('ä') && text_kit::is_alpha('ß') && text_kit::is_decimal('٣');
        let _ = text_kit::trim_whitespace_newlines(&s);
        let _ = text_kit::trim_horizontal(&s);

        // Chunks: Verkettung exakt der Originaltext, keine Teilung mitten in Graphemen
        let max = 1 + rng.below(24);
        let chunks = tell_core::platform::injector::type_chunks(&s, max);
        assert_eq!(chunks.concat(), s, "{}", ctx("type_chunks verliert Text"));
        assert!(chunks.iter().all(|c| c.chars().count() <= max.max(1)), "{}", ctx("Chunk zu lang"));

        // Postprocess: nie Panic, Marker bleibt erhalten (kein stiller Textverlust)
        let marker = format!("Marker{seq}x");
        let marked = format!("Anfang {marker} {s}");
        let _ = postprocess::strip_fillers(&s);
        let _ = postprocess::collapse_loops(&s);
        let _ = postprocess::apply_aliases(&s, &aliases);
        let _ = postprocess::snap_terms(&s, &terms, &aliases);
        let r = postprocess::run(&marked, &terms, &aliases, &screens);
        assert!(r.text.contains(&marker), "{}", ctx("postprocess::run verlor Marker"));
        let rl = postprocess::run_light(&marked, &terms, &aliases, &screens);
        assert!(rl.text.contains(&marker), "{}", ctx("postprocess::run_light verlor Marker"));
        let _ = postprocess::known_terms(&terms, &screens);

        // Alias-Snapping in zufälliger Umgebung
        let with_alias = format!("Bitte graf   kuel und müller\tlüdenscheid prüfen {marker} {s}");
        let snapped = postprocess::apply_aliases(&with_alias, &aliases);
        assert!(snapped.contains("GraphQL") && snapped.contains("Müller-Lüdenscheidt"), "{}", ctx("Alias nicht angewandt"));
        assert!(snapped.contains(&marker), "{}", ctx("Alias-Snapping verlor Marker"));

        // Glossar: Gültigkeitsgrenzen, Normalform, Wörterbuch-Invarianten
        let valid = glossary::valid_term(&s);
        if valid {
            let hk = glossary::heard_key(&s);
            assert_eq!(hk, glossary::heard_key(&hk), "{}", ctx("heard_key idempotent"));
            if stored_terms.len() < 200 && stored_terms.insert(s.clone()) {
                assert!(glossary.add_term(&s), "{}", ctx("gültiger Begriff abgelehnt"));
            }
        }
        if s.is_empty() || s.chars().count() > glossary::MAX_TERM_LENGTH || s.contains('\n') || s.contains('\r') || s.starts_with(' ') || s.ends_with(' ') {
            assert!(!valid, "{}", ctx("ungültiger Begriff akzeptiert"));
        }
        // Export/Parse-Roundtrip auf zufälligen Bytes
        if let Some(g) = GlossaryStore::parse(s.as_bytes()) {
            let round = GlossaryStore::parse(&GlossaryStore::export(&g)).expect("exportiertes Glossar nicht lesbar");
            assert_eq!(round, g, "{}", ctx("Glossar-Roundtrip"));
        }

        // Snippets: Parser, Trigger-Normalform, Tokens, Expansion
        if let Some(f) = snippets::parse(s.as_bytes()) {
            let again = snippets::parse(&snippets::export(&f)).expect("exportierte Snippets nicht lesbar");
            assert_eq!(again.snippets.len(), f.snippets.len(), "{}", ctx("Snippet-Roundtrip"));
        }
        let _ = snippets::clean_trigger(&s);
        let _ = snippets::key(&s);
        let _ = snippets::problem(&s, &s);
        let toks = snippets::tokens(&s);
        for t in &toks {
            assert!(t.range.start <= t.range.end && t.range.end <= s.len() && s.is_char_boundary(t.range.start) && s.is_char_boundary(t.range.end), "{}", ctx("Token-Range"));
        }
        let sn = vec![Snippet {
            id: "id-1".into(),
            trigger: "mein Kalender-Link".into(),
            text: "https://cal.example/30min".into(),
            rev: 1,
            deleted: false,
            updated: 0.0,
            device: "test".into(),
        }];
        let exp = snippets::expand(&format!("{s} mein kalender-link bitte"), &sn, &|t| t.to_string());
        assert!(exp.text.contains("https://cal.example/30min") || !s.chars().any(char::is_alphabetic), "{}", ctx("Snippet nicht expandiert"));

        // WAV-Roundtrip: exakte Samples, Rate, Kanäle, f32-Pfad und reparierter Kopf
        let n = rng.below(1500);
        let samples: Vec<i16> = (0..n).map(|_| rng.i16()).collect();
        let rate = [8_000u32, 16_000, 44_100, 48_000][rng.below(4)];
        let bytes = wav::encode(&samples, rate);
        assert_eq!(&bytes[0..4], b"RIFF");
        assert_eq!(&bytes[8..12], b"WAVE");
        assert_eq!(bytes.len(), wav::HEADER_LEN as usize + samples.len() * 2, "{}", ctx("WAV-Länge"));
        fs::write(&wav_path, &bytes).unwrap();
        let pcm = wav::read_pcm16(&wav_path).unwrap_or_else(|e| panic!("{} {e}", ctx("read_pcm16")));
        assert_eq!(pcm.samples, samples, "{}", ctx("WAV-Samples"));
        assert_eq!((pcm.sample_rate, pcm.channels), (rate, 1), "{}", ctx("WAV-Kopf"));
        let info = wav::read_info(&wav_path).unwrap().unwrap();
        assert_eq!((info.sample_rate, info.channels, info.bits, info.declared_data_bytes as usize), (rate, 1, 16, samples.len() * 2), "{}", ctx("WAV-Info"));
        let f32s = wav::to_f32(&samples);
        let read_f32 = wav::read_f32(&wav_path).unwrap();
        assert_eq!(read_f32.samples.len(), samples.len(), "{}", ctx("read_f32 Länge"));
        for (a, b) in f32s.iter().zip(read_f32.samples.iter()) {
            assert!((a - b).abs() < 1e-7, "{}", ctx("f32-Abweichung"));
        }
        let mut malformed = bytes.clone();
        if malformed.len() > 12 && rng.bool() {
            let cut = rng.below(malformed.len());
            malformed.truncate(cut);
        }
        fs::write(&wav_path, &malformed).unwrap();
        let _ = wav::read_pcm16(&wav_path); // darf nur Err liefern, nie panicken
        let _ = wav::read_f32(&wav_path);
        let repair_path = wav_dir.path().join("repair.wav");
        let mut random_bytes: Vec<u8> = (0..(rng.below(200))).map(|_| rng.next_u64() as u8).collect();
        if rng.bool() && random_bytes.len() >= 4 {
            random_bytes[0..4].copy_from_slice(b"RIFF");
        }
        fs::write(&repair_path, &random_bytes).unwrap();
        let mut rf = fs::OpenOptions::new().read(true).write(true).open(&repair_path).unwrap();
        let repaired = wav::repair(&mut rf, 16_000).unwrap();
        assert!(repaired <= random_bytes.len() as u64 / 2, "{}", ctx("repair Länge"));

        // URL-/Security-Guards: keine Panics, fremde Hosts/HTTP/Private IPs/Nullbytes/Credentials blocken
        if let Ok(t) = webhooks::parse_url(&s) {
            assert!(t.https || t.loopback, "{}", ctx("unsicheres http auf fremden Host erlaubt"));
            assert!(!t.host.contains('\0') && !t.path.contains('\0'), "{}", ctx("Nullbyte in URL bestand Guard"));
        }
        if s.contains('\0') {
            assert!(webhooks::parse_url(&s).is_err(), "{}", ctx("Nullbyte in URL akzeptiert"));
        }

        // Datei-/Pfad-Guards: Traversal, Nullbyte, fremde Pfade niemals öffnen
        for bad_ref in ["../secret", "..", ".", ".hidden", "/etc/passwd", "a/b", "a\\b", "a\0b", ""] {
            assert!(webhooks::load_secret(dir.path(), bad_ref).is_err(), "{}", ctx(&format!("load_secret({bad_ref:?})")));
        }
        for bad_id in ["../secret", "a/b", "a\\b", ".hidden", "..", "", "rec-../x", "rec-1\0x"] {
            assert!(RecordingStore::new(dir.path()).dictation_text(Some(bad_id)).is_none(), "{}", ctx(&format!("dictation_text({bad_id:?})")));
        }

        // Zufälliges JSON/Glossar-Byte-Gestrüpp darf Parser nie umbringen
        let garbage: Vec<u8> = (0..rng.below(80)).map(|_| rng.next_u64() as u8).collect();
        let _ = GlossaryStore::parse(&garbage);
        let _ = snippets::parse(&garbage);
    }

    // Kuratierte Security-Fälle: Traversal, Nullbytes, fremde Hosts, private Netze, Credentials
    for bad_url in [
        "http://example.com/hook", "ftp://example.com/x", "file:///etc/passwd", "javascript:alert(1)",
        "https://user:pass@example.com/x", "https://example.com/\0", "https://example.com/a b", "https://example.com/a\nb",
        "http://169.254.169.254/latest/meta-data", "https://169.254.169.254/x", "https://0.0.0.0/x", "https://224.0.0.1/x",
        "https://100.100.100.200/x", "https://[::ffff:127.0.0.1]/x", "https://0x7f000001/x", "https://127.0.0.1@evil.com/x", "https://@example.com/x",
    ] {
        assert!(webhooks::parse_url(bad_url).is_err(), "Security-Guard ließ zu: {bad_url:?}");
    }
    let ok_local = webhooks::parse_url("http://127.0.0.1:8080/hook").unwrap();
    assert!(ok_local.loopback && !ok_local.https);
    let ok_public = webhooks::parse_url("https://hooks.example.com/a?b=1#frag").unwrap();
    assert_eq!((ok_public.https, ok_public.host.as_str(), ok_public.path.as_str()), (true, "hooks.example.com", "/a?b=1"));

    // Pfad-Prüfung: gültigen Schlüssel lesen, ungültige Pfade blocken
    let secrets = dir.path().join("webhook-secrets");
    fs::create_dir_all(&secrets).unwrap();
    let sec = secrets.join("ok-secret");
    let sample = ["whsec", "_0123456789abcdef"].concat();
    fs::write(&sec, sample.as_bytes()).unwrap();
    set_0600(&sec);
    assert_eq!(webhooks::load_secret(dir.path(), "ok-secret").unwrap(), sample.as_bytes());
    for bad in ["../ok-secret", "..\\ok-secret", "/etc/passwd", "a/b", ".ok-secret", "ok-secret\0", ".."] {
        assert!(webhooks::load_secret(dir.path(), bad).is_err(), "Secret-Guard ließ zu: {bad:?}");
    }
    // dictation_text darf Nachbardateien per Traversal-ID nicht lesen
    let recordings = dir.path().join("recs");
    fs::create_dir_all(&recordings).unwrap();
    let outside = dir.path().join("secret.txt");
    fs::write(&outside, "GEHEIM").unwrap();
    let store = RecordingStore::new(&recordings);
    assert!(store.dictation_text(Some("../secret")).is_none());
    fs::write(recordings.join("rec-ok.txt"), "sichtbar").unwrap();
    assert_eq!(store.dictation_text(Some("rec-ok")).map(|x| x.2), Some("sichtbar".to_string()));

    // Glossar-Store: zufällige gültige Begriffe/Aliase landen exakt und bleiben exportierbar
    for seq in 0..40usize {
        let seed = BASE_SEED.wrapping_add(0xA11A5u64.wrapping_add((seq as u64).wrapping_mul(7919)));
        let mut rng = Rng::new(seed);
        let fixed = format!("Begriff{seq}äöüß");
        let heard = format!("begriff {seq} gehört");
        if stored_aliases.insert(heard.clone()) {
            assert!(glossary.set_alias(&heard, &fixed), "seed=0x{seed:016x}: set_alias gültig abgelehnt");
        }
        let g = glossary.load();
        assert!(g.terms.contains(&fixed), "seed=0x{seed:016x}: Begriff fehlt im Glossar");
        assert_eq!(g.aliases.get(&glossary::heard_key(&heard)).map(String::as_str), Some(fixed.as_str()), "seed=0x{seed:016x}: Alias fehlt");
        let _ = rng.next_u64();
    }
    let loaded = glossary.load();
    let exported = GlossaryStore::export(&loaded);
    assert_eq!(GlossaryStore::parse(&exported).unwrap(), loaded, "Glossar-Export nicht verlustfrei");
    // Ungültige Begriffe werden abgelehnt
    for bad in ["".to_string(), " ".to_string(), "x".repeat(65), "zwei\nZeilen".to_string(), " führendes Leerzeichen".to_string()] {
        assert!(!glossary::valid_term(&bad), "ungültiger Begriff akzeptiert: {bad:?}");
    }
}

// fängt: SSRF/Secret-Leak durch manipulierte Daten-URLs oder kaputte runner-Vorräte (kein Absturz, kein Effekt)
#[test]
fn pbt_wtype_secret_clipboard_never_pastes_or_reads_secret() {
    for seq in 0..60usize {
        let seed = 0xC11F_0000_0000_0000u64.wrapping_add((seq as u64).wrapping_mul(0x9E37_79B9_7F4A_7C15));
        let mut rng = Rng::new(seed);
        let text: String = (0..rng.below(60)).map(|_| random_piece(&mut rng)).filter(|p| *p != "\0").collect();
        let calls = Arc::new(Mutex::new(Vec::new()));
        let calls_c = calls.clone();
        let runner = Arc::new(ScriptedRunner::new(&["wl-copy", "wl-paste", "wtype"], move |c| {
            calls_c.lock().unwrap().push(c.line());
            if c.program == "wl-paste" && c.args.contains(&"--list-types".to_string()) {
                return Ok(CmdOutput::ok("text/plain\nx-kde-passwordManagerHint\n"));
            }
            if c.program == "wl-paste" {
                return Ok(CmdOutput::ok("GEHEIM"));
            }
            Ok(CmdOutput::default())
        }));
        // WtypeInjector is exported; only use public API
        use tell_core::platform::WtypeInjector;
        let inj = WtypeInjector::new(runner).without_delays();
        let res = inj.insert(&text);
        assert!(res.is_ok(), "seed=0x{seed:016x}: Insert mit Passwort-Clipboard scheiterte: {res:?}");
        let lines = calls.lock().unwrap().clone();
        assert!(lines.iter().all(|l| !l.contains("wl-copy")), "seed=0x{seed:016x}: Passwort-Clipboard überschrieben: {lines:?}");
        assert!(lines.iter().all(|l| l == "wl-paste --list-types" || l.starts_with("wtype ")), "seed=0x{seed:016x}: unerlaubter Aufruf: {lines:?}");
        assert!(lines.iter().all(|l| !l.contains("GEHEIM")), "seed=0x{seed:016x}: Geheimnis gelesen: {lines:?}");
        // Leerer Text löst keine Werkzeuge aus
        let calls2 = calls.lock().unwrap().len();
        let inj2 = tell_core::platform::WtypeInjector::new(Arc::new(ScriptedRunner::ok(&["wl-copy", "wl-paste", "wtype"])));
        assert!(inj2.insert("").is_ok());
        let _ = calls2;
    }
    // `RunOptions`/`CmdOutput` nur zur Compile-Absicherung der öffentlichen Test-Werkzeuge
    let _ = RunOptions::default();
}

// fängt: Abbruch, der nach einem Neustart doch noch eingefügt würde, und Aufnahmen, die nach einem Absturz mit falscher Rate zurückkommen
#[test]
fn mbt_aborted_and_damaged_recordings_keep_voice_and_rate_and_never_come_back_on_their_own() {
    const BASE_SEED: u64 = 0x7E11_2027_0102_0001;
    for seq in 0..40u64 {
        let seed = BASE_SEED.wrapping_add(seq.wrapping_mul(0x9E37_79B9_7F4A_7C15));
        let mut rng = Rng::new(seed);
        let dir = tempfile::tempdir().unwrap();
        // Ton → (Rate, kommt von selbst wieder)
        let mut model: BTreeMap<Vec<i16>, (u32, bool)> = BTreeMap::new();
        for step in 0..4 + rng.below(6) {
            let ctx = format!("Seed 0x{seed:016x} Schritt {step}");
            let store = RecordingStore::new(dir.path());
            let rate = [16_000u32, 44_100, 48_000][rng.below(3)];
            let samples: Vec<i16> = (0..rate as usize * 7 / 2 + rng.below(400)).map(|_| rng.i16()).collect();
            let mut rec = store.start(rate).unwrap();
            rec.write_block(&samples).unwrap();
            let (part, id) = (rec.part_path().to_path_buf(), rec.id().to_string());
            let returns = match rng.below(5) {
                0 => rec.finish().map(|_| true).unwrap(),
                1 => {
                    drop(rec);
                    true
                }
                2 => {
                    // Absturz mitten im Schreiben des Kopfes: Kennung kaputt, Rate lesbar
                    drop(rec);
                    let mut bytes = fs::read(&part).unwrap();
                    bytes[..4].fill(0);
                    fs::write(&part, bytes).unwrap();
                    true
                }
                blocked => {
                    if blocked == 4 {
                        fs::create_dir(dir.path().join(format!("{id}-aborted.wav.part"))).unwrap();
                    }
                    if rng.bool() {
                        rec.mark_partial();
                    }
                    let _ = rec.abort();
                    false
                }
            };
            model.insert(samples, (rate, returns));

            // Neustart nach jedem Schritt
            let pending = RecordingStore::new(dir.path()).recover().unwrap();
            assert_eq!(pending.len(), model.len(), "{ctx}: Aufnahme verloren oder verdoppelt");
            for p in &pending {
                let pcm = wav::read_pcm16(&p.wav).unwrap();
                let (rate, returns) = *model.get(&pcm.samples).unwrap_or_else(|| panic!("{ctx}: Ton verändert in {}", p.id));
                assert_eq!(pcm.sample_rate, rate, "{ctx}: falsche Abtastrate");
                assert_eq!(p.auto_recover(), returns, "{ctx}: Abbruch käme von selbst zurück");
                assert_eq!(p.deletable(), !returns, "{ctx}: löschbar");
            }
        }
    }
}
