//! App-Shot-Datenschutz als modellbasierter Test: 120 Seeds × 80 Schritte über die echte `appshot::Session`, eine echte
//! `ClipStore`-Ablage im Temp-Ordner und die echte `/api/clips`-Route für „Bild + Markdown kopieren“.
//!
//! Aktionen: Foto (Vorher-/Nachher-Kontext zufällig, auch Passwortfeld, gesperrte App, nicht lesbare App wie ein erhöhter
//! Anmeldedialog, Fokuswechsel während des Fotos; nachher zählen aufgenommenes Fenster UND aktuelles Vordergrundfenster),
//! Markierung mit jedem Werkzeug, Strg+Z, Sprachnotiz, Leertaste (Bild in die Leiste), Esc, Enter (Fertig) und Kopieren
//! aus der Galerie. Ein unabhängiges Modell (eigene Sperrliste, eigene Zustände) sagt jedes Ergebnis voraus.
//!
//! Invarianten nach jedem Schritt:
//! 1. Passwortfeld, gesperrte oder nicht lesbare App (`exe: None`), vorher ODER nachher, im aufgenommenen ODER im vorderen
//!    Fenster ⇒ 0 Bytes, 0 PNGs: kein Foto bleibt in der Sitzung, kein Bild
//!    erreicht Ablage oder Zwischenablage; ist schon der Vorher-Kontext gesperrt, wird gar nicht erst fotografiert.
//! 2. Schwärzen zerstört die Originalpixel: im gespeicherten PNG (dekodiert zu RGBA) ist jeder Pixel im Bereich
//!    `REDACT_FILL`, obwohl dort vorher nie Schwarz war. Verpixeln lässt nur gerundete Blockwerte (`& 0x0F == 0x08`) übrig.
//! 3. Esc ⇒ 0 neue Dateien, Overlay-Zustand (Bild, Markierungen, Leiste, Notiz) leer, Phase `Idle`.
//! 4. „Fertig“ kopiert über den Bild-Kopierpfad (`Sink::copy` mit dem gebackenen Bild + Markdown), und „Bild + Markdown
//!    kopieren“ in der Galerie gibt der Laufzeit das PNG der Ablage mit.
//!
//! RED→GREEN-Mutationsbeweise (jeweils auf eine Kopie von `src/appshot.rs` anwenden: `cargo test --test appshot_privacy_mbt
//! -- appshot_privacy_model` läuft rot mit der genannten Meldung, mit dem Original wieder grün; Läufe im PR):
//! - M1 Nachher-Prüfung entfernt:
//!   `sed -i 's/if let Err(b) = gate_all(&after, settings) {/if let Err(b) = Ok::<(), Blocked>(()) {/' src/appshot.rs`
//!   → rot: „Invariante 1: gesperrt, aber Ok(())“
//! - M2 Schwärzen malt nicht mehr:
//!   `sed -i 's/out.set(x, y, REDACT_FILL);/let _ = (x, y);/' src/appshot.rs`
//!   → rot: „seed 1 step 27: Invariante 2: Originalpixel unter Schwärzung bei (2,0)“
//! - M3 Esc leert die Bildleiste nicht:
//!   `sed -i '0,/        self.strip.clear();/s///' src/appshot.rs`
//!   → rot: „seed 0 step 31: Invariante 3: Esc ließ die Bildleiste stehen“
//! - M4 Fertig kopiert kein Bild:
//!   `sed -i 's/sink.copy(&image, &markdown).map_err(SessionError::Save)?;/let _ = (\&image, \&markdown);/' src/appshot.rs`
//!   → rot: „seed 0 step 9: Invariante 4: Fertig ohne Bild-Kopie“
//! - M5 Vorher-Prüfung entfernt:
//!   `sed -i 's/gate_all(before, settings).map_err(SessionError::Blocked)?;//' src/appshot.rs`
//!   → rot: „Invariante 1: gesperrtes Ziel wurde fotografiert“
//! - M6 nicht lesbare App wieder durchlassen (`exe: None`):
//!   `sed -i 's/.ok_or(Blocked::UnknownApp)?;/.unwrap_or_default();/' src/appshot.rs`
//!   → rot: „Invariante 1: gesperrt, aber Ok(())“ und `unreadable_app_is_blocked_fail_closed`
//! - M7 stiller Ausweich auf ein anderes Fenster:
//!   `sed -i 's/requested.filter(|h| \*h != 0 \&\& alive(\*h)).ok_or/requested.filter(|h| *h != 0 \&\& alive(*h)).or(Some(0xF0F0)).ok_or/' src/appshot.rs`
//!   → rot: `window_shot_never_falls_back_to_another_window`
//! - M8 `POST /api/clips/capture` ohne Tor (Stand vor dem Fix):
//!   `sed -i 's/match crate::appshot::guarded(&settings, &before, take) {/match take().map_err(crate::appshot::SessionError::Capture) {/' src/extensions/clips.rs`
//!   → rot: `capture_endpoint_is_gated_before_and_after_and_writes_nothing_when_blocked` und
//!   `capture_endpoint_blocks_password_field_and_locked_app`
use serde_json::Value;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use tell_win::appshot::{
    gate, gate_all, render, strip_image, window_to_capture, Blocked, Mark, Phase, Point, Raster, Rect, Session, SessionError, Settings, ShotContext, Sink, Tool, BLUR_BLOCK,
    MAX_STRIP, REDACT_FILL,
};
use tell_win::clips::{decode_png, ClipStore};
use tell_win::coding_agent::{self, Feedback, Outcome};
use tell_win::extensions::{ClipRuntime, ClipsExtension, ShotTarget};
use tell_win::server::{App, Extensions, Platform};

const SEEDS: u64 = 120;
const STEPS: usize = 80;

// ---------------------------------------------------------------------------------------------------------------------
// Zufall und Fakes
// ---------------------------------------------------------------------------------------------------------------------

/// SplitMix64: deterministisch, ohne Abhängigkeit
struct Rng(u64);

impl Rng {
    fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    }
    fn below(&mut self, n: u64) -> u64 {
        self.next() % n
    }
    fn chance(&mut self, percent: u64) -> bool {
        self.below(100) < percent
    }
    fn coord(&mut self, max: u32) -> f32 {
        // auch knapp außerhalb des Bildes
        self.below(max as u64 + 20) as f32 - 10.
    }
}

struct NoPlatform;
impl Platform for NoPlatform {}

/// Laufzeit der Galerie: merkt sich jeden Aufruf von „Bild + Markdown kopieren“
#[derive(Default)]
struct CopyRecorder {
    copies: Mutex<Vec<(String, PathBuf)>>,
}

impl ClipRuntime for CopyRecorder {
    fn shot_contexts(&self, _target: &tell_win::extensions::ShotTarget) -> Vec<ShotContext> {
        vec![]
    }
    fn capture(&self, _target: &tell_win::extensions::ShotTarget) -> Result<(String, Vec<u8>), String> {
        Err("kein Bildschirm im Test".into())
    }
    fn copy_clip(&self, markdown: &str, png_path: &Path) -> Result<(), String> {
        self.copies.lock().unwrap().push((markdown.to_string(), png_path.to_path_buf()));
        Ok(())
    }
}

/// Ablage wie unter Windows (`ClipStore::create_shot`), Zwischenablage als Mitschrift
struct StoreSink {
    store: ClipStore,
    saved: Vec<Vec<u8>>,
    copied: Vec<(Raster, String)>,
}

impl Sink for StoreSink {
    fn save(&mut self, title: &str, note: &str, png: &[u8]) -> Result<PathBuf, String> {
        let clip = self.store.create_shot(title.into(), note.into(), 1.0, png).map_err(|e| e.to_string())?;
        self.saved.push(png.to_vec());
        self.store.image(&clip.id).map_err(|e| e.to_string())
    }
    fn copy(&mut self, image: &Raster, markdown: &str) -> Result<(), String> {
        self.copied.push((image.clone(), markdown.to_string()));
        Ok(())
    }
}

// ---------------------------------------------------------------------------------------------------------------------
// Modell
// ---------------------------------------------------------------------------------------------------------------------

/// Eigene Sperrliste des Modells (nicht `appshot::gate`): feste Passwortmanager plus die Nutzerliste `geheim`
const MODEL_LOCKED: &[&str] = &["keepassxc.exe", "1password.exe", "bitwarden.exe", "geheim.exe"];
const SAFE_APPS: &[&str] = &[r"C:\Program Files\Microsoft VS Code\Code.exe", r"C:\Windows\notepad.exe", "chrome.exe", "WindowsTerminal.exe"];
const LOCKED_APPS: &[&str] = &[
    r"C:\Program Files\KeePassXC\KeePassXC.exe",
    r"C:\Users\a\AppData\Local\1Password\app\8\1Password.exe",
    "Bitwarden.exe",
    r"D:\Tools\Geheim.exe",
];

fn model_blocked(ctx: &ShotContext) -> bool {
    let exe = ctx.exe.as_deref().unwrap_or("").rsplit(['\\', '/']).next().unwrap_or("").to_lowercase();
    // Nicht lesbare App (erhöhter Anmeldedialog, geschützter Prozess, Fenster zu): fail-closed
    ctx.password_field || exe.is_empty() || MODEL_LOCKED.contains(&exe.as_str())
}

#[derive(Clone)]
struct ModelShot {
    original: Raster,
    marks: Vec<Mark>,
}

#[derive(Default)]
struct Model {
    strip: Vec<ModelShot>,
    current: Option<ModelShot>,
    notes: Vec<String>,
    saved_total: usize,
}

impl Model {
    fn phase(&self) -> Phase {
        match (&self.current, self.strip.is_empty()) {
            (Some(_), _) => Phase::Editing,
            (None, false) => Phase::Strip,
            (None, true) => Phase::Idle,
        }
    }
}

fn random_ctx(rng: &mut Rng) -> ShotContext {
    ShotContext {
        exe: (!rng.chance(4)).then(|| {
            let pool = if rng.chance(15) { LOCKED_APPS } else { SAFE_APPS };
            pool[rng.below(pool.len() as u64) as usize].to_string()
        }),
        window_title: format!("Fenster {}", rng.below(5)),
        password_field: rng.chance(8),
    }
}

/// Rauschen ohne Schwarz; Rot ist immer gerade, die Erkennungsfarbe `SECRET` (Rot ungerade) entsteht so nie zufällig
fn noise(rng: &mut Rng, w: u32, h: u32) -> Raster {
    let mut rgba = Vec::with_capacity((w * h * 4) as usize);
    for _ in 0..w * h {
        let v = rng.next();
        rgba.extend_from_slice(&[(v as u8 & 0xFE).max(2), (v >> 8) as u8, (v >> 16) as u8, 255]);
    }
    Raster::new(w, h, rgba).unwrap()
}

/// Erkennungsfarbe gesperrter Fotos: taucht sie irgendwo auf, ist ein gesperrtes Bild durchgerutscht
const SECRET: [u8; 4] = [0x5F, 0xC2, 0xE7, 0xFF];

fn random_mark(rng: &mut Rng, w: u32, h: u32, pin: u32) -> Mark {
    // Schwärzen und Verpixeln häufiger: sie tragen die Datenschutz-Invariante
    let tool = [Tool::Pen, Tool::Arrow, Tool::Frame, Tool::Redact, Tool::Blur, Tool::Pin, Tool::Redact, Tool::Blur][rng.below(8) as usize];
    let n = if tool == Tool::Pen { 2 + rng.below(5) as usize } else { 2 };
    let path: Vec<Point> = (0..n).map(|_| Point::new(rng.coord(w), rng.coord(h))).collect();
    tool.mark(&path, pin).unwrap()
}

// ---------------------------------------------------------------------------------------------------------------------
// Prüfungen
// ---------------------------------------------------------------------------------------------------------------------

fn redacts(marks: &[Mark]) -> Vec<Rect> {
    marks.iter().filter_map(|m| if let Mark::Redact { rect } = m { Some(*rect) } else { None }).collect()
}

/// Invariante 2 auf einem echten RGBA-Puffer (aus dem gespeicherten PNG dekodiert)
fn check_pixels(seed: u64, step: usize, shot: &ModelShot, png: &[u8]) {
    let (w, h, rgba) = decode_png(png).expect("gespeichertes PNG lesbar");
    assert_eq!((w, h), (shot.original.width(), shot.original.height()), "seed {seed} step {step}: Bildgröße");
    let px = |x: u32, y: u32| -> [u8; 4] {
        let i = ((y * w + x) * 4) as usize;
        [rgba[i], rgba[i + 1], rgba[i + 2], rgba[i + 3]]
    };
    let black = redacts(&shot.marks);
    for r in black.iter().filter_map(|r| r.clamp(w, h)) {
        for y in r.y as u32..r.y as u32 + r.h {
            for x in r.x as u32..r.x as u32 + r.w {
                assert_ne!(shot.original.pixel(x, y), REDACT_FILL, "Modell: Rauschen ist nie schwarz");
                assert_eq!(px(x, y), REDACT_FILL, "seed {seed} step {step}: Invariante 2: Originalpixel unter Schwärzung bei ({x},{y})");
            }
        }
    }
    let blurs: Vec<Rect> = shot.marks.iter().filter_map(|m| if let Mark::Blur { rect } = m { rect.clamp(w, h) } else { None }).collect();
    let under_black = |x: u32, y: u32| black.iter().any(|r| r.contains(x, y));
    for (k, r) in blurs.iter().enumerate() {
        let alone = blurs.iter().enumerate().all(|(j, o)| j == k || o.clamp(w, h).is_none() || !overlaps(r, o));
        let mut cells: std::collections::HashMap<(u32, u32), [u8; 4]> = Default::default();
        for y in r.y as u32..r.y as u32 + r.h {
            for x in r.x as u32..r.x as u32 + r.w {
                if under_black(x, y) {
                    continue;
                }
                let p = px(x, y);
                assert!(
                    p[..3].iter().all(|c| c & 0x0F == 0x08),
                    "seed {seed} step {step}: Invariante 2: Originalpixel unter Verpixelung bei ({x},{y}): {p:?}"
                );
                if alone {
                    let cell = *cells.entry((x / BLUR_BLOCK, y / BLUR_BLOCK)).or_insert(p);
                    assert_eq!(cell, p, "seed {seed} step {step}: Verpixelung nicht blockweise einheitlich");
                }
            }
        }
    }
}

fn overlaps(a: &Rect, b: &Rect) -> bool {
    a.x < b.x + b.w as i32 && b.x < a.x + a.w as i32 && a.y < b.y + b.h as i32 && b.y < a.y + a.h as i32
}

fn files_on_disk(store: &ClipStore) -> usize {
    store.list().unwrap().len()
}

fn assert_mirrors(seed: u64, step: usize, s: &Session, m: &Model) {
    assert_eq!(s.phase(), m.phase(), "seed {seed} step {step}: Phase");
    assert_eq!(s.strip_len(), m.strip.len(), "seed {seed} step {step}: Bildleiste");
    assert_eq!(s.marks(), m.current.as_ref().map(|c| c.marks.as_slice()).unwrap_or(&[]), "seed {seed} step {step}: Markierungen");
    assert_eq!(s.note(), m.notes.join(" "), "seed {seed} step {step}: Notiz");
    match (s.current(), &m.current) {
        (None, None) => {}
        (Some(r), Some(c)) => assert!(*r == c.original, "seed {seed} step {step}: aktuelles Bild"),
        _ => panic!("seed {seed} step {step}: Invariante 1: gesperrtes Foto blieb in der Sitzung oder Bild fehlt"),
    }
}

// ---------------------------------------------------------------------------------------------------------------------
// Lauf
// ---------------------------------------------------------------------------------------------------------------------

/// Wie oft die heiklen Pfade über alle Seeds vorkamen (der Test verlangt Mindestzahlen)
#[derive(Default, Debug)]
struct Coverage {
    blocked_before: usize,
    blocked_after: usize,
    finished: usize,
    redacted: usize,
    blurred: usize,
    escaped_with_content: usize,
    gallery_copies: usize,
}

fn run_seed(seed: u64, cov: &mut Coverage) {
    let tmp = tempfile::tempdir().unwrap();
    let home = tmp.path();
    let runtime = Arc::new(CopyRecorder::default());
    let app = App::new(
        home,
        Arc::new(NoPlatform),
        Extensions { clips: Some(Arc::new(ClipsExtension::new(home, runtime.clone()))), ..Default::default() },
    );
    let settings = Settings { excluded: vec!["Geheim".into()], ..Settings::default() }.normalized();
    let mut session = Session::new(settings);
    let mut sink = StoreSink { store: ClipStore::new(home), saved: vec![], copied: vec![] };
    let mut model = Model::default();
    let mut rng = Rng(seed.wrapping_mul(0x2545_F491_4F6C_DD1D) ^ 0xA99);
    let mut saved_paths: Vec<PathBuf> = vec![];

    for step in 0..STEPS {
        let roll = rng.below(100);
        match roll {
            // Foto (App-Shot-Taste)
            0..=29 => {
                let before = random_ctx(&mut rng);
                let after = if rng.chance(75) { before.clone() } else { random_ctx(&mut rng) };
                // Was danach vorne ist: meist dasselbe Fenster, manchmal ein anderes (Anmeldedialog, Passwortmanager)
                let front = if rng.chance(85) { after.clone() } else { random_ctx(&mut rng) };
                let (w, h) = (24 + rng.below(48) as u32, 20 + rng.below(36) as u32);
                let blocked = model_blocked(&before) || model_blocked(&after) || model_blocked(&front);
                let busy = model.phase() == Phase::Editing || model.strip.len() >= MAX_STRIP;
                let image = if blocked { Raster::filled(w, h, SECRET) } else { noise(&mut rng, w, h) };
                let kept = image.clone();
                let mut taken = false;
                let files = files_on_disk(&sink.store);
                let res = session.capture(std::slice::from_ref(&before), || {
                    taken = true;
                    Ok((image, vec![after.clone(), front.clone()]))
                });
                if busy {
                    assert_eq!(res, Err(SessionError::NotNow), "seed {seed} step {step}: Foto während offenem Bild");
                    assert!(!taken, "seed {seed} step {step}: fotografiert, obwohl nicht dran");
                } else if blocked {
                    assert!(matches!(res, Err(SessionError::Blocked(_))), "seed {seed} step {step}: Invariante 1: gesperrt, aber {res:?}");
                    if model_blocked(&before) {
                        cov.blocked_before += 1;
                    } else {
                        cov.blocked_after += 1;
                    }
                    if model_blocked(&before) {
                        assert!(!taken, "seed {seed} step {step}: Invariante 1: gesperrtes Ziel wurde fotografiert");
                    }
                } else {
                    assert_eq!(res, Ok(()), "seed {seed} step {step}: erlaubtes Foto");
                    model.current = Some(ModelShot { original: kept, marks: vec![] });
                }
                assert_eq!(files_on_disk(&sink.store), files, "seed {seed} step {step}: Foto allein schreibt nichts");
            }
            // Markieren
            30..=54 => {
                let (w, h) = model.current.as_ref().map(|c| (c.original.width(), c.original.height())).unwrap_or((40, 30));
                let mark = random_mark(&mut rng, w, h, session.next_pin());
                let ok = session.mark(mark.clone());
                if let Some(c) = model.current.as_mut() {
                    if ok {
                        c.marks.push(mark);
                    }
                } else {
                    assert!(!ok, "seed {seed} step {step}: Markierung ohne Bild");
                }
            }
            // Strg+Z
            55..=61 => {
                let undone = session.undo();
                let expect = model.current.as_mut().and_then(|c| c.marks.pop()).is_some();
                assert_eq!(undone, expect, "seed {seed} step {step}: Strg+Z");
            }
            // Sprachnotiz
            62..=67 => {
                let text = ["Hier hakt es.", "Der Knopf ist zu klein.", "", "  Bitte prüfen  "][rng.below(4) as usize];
                let ok = session.voice(text);
                let expect = model.phase() != Phase::Idle && !text.trim().is_empty();
                assert_eq!(ok, expect, "seed {seed} step {step}: Notiz");
                if expect {
                    model.notes.push(text.trim().to_string());
                }
            }
            // Leertaste: Bild in die Leiste
            68..=77 => {
                let res = session.keep();
                match model.current.take() {
                    Some(c) => {
                        assert_eq!(res, Ok(()), "seed {seed} step {step}: Leiste");
                        model.strip.push(c);
                    }
                    None => assert_eq!(res, Err(SessionError::NotNow)),
                }
            }
            // Esc
            78..=84 => {
                let (files, saved, copied) = (files_on_disk(&sink.store), sink.saved.len(), sink.copied.len());
                cov.escaped_with_content += (model.phase() != Phase::Idle) as usize;
                session.cancel();
                assert_eq!(files_on_disk(&sink.store), files, "seed {seed} step {step}: Invariante 3: Esc schrieb Dateien");
                assert_eq!((sink.saved.len(), sink.copied.len()), (saved, copied), "seed {seed} step {step}: Invariante 3: Esc gab Bilder weiter");
                assert_eq!(session.strip_len(), 0, "seed {seed} step {step}: Invariante 3: Esc ließ die Bildleiste stehen");
                assert!(session.current().is_none() && session.marks().is_empty(), "seed {seed} step {step}: Invariante 3: Bild blieb offen");
                assert_eq!((session.phase(), session.note()), (Phase::Idle, String::new()), "seed {seed} step {step}: Invariante 3: Zustand");
                model = Model { saved_total: model.saved_total, ..Model::default() };
            }
            // Enter: Fertig
            85..=94 => {
                let (saved, copied) = (sink.saved.len(), sink.copied.len());
                let res = session.finish(&mut sink);
                let mut shots = std::mem::take(&mut model.strip);
                shots.extend(model.current.take());
                let note = model.notes.join(" ");
                model.notes.clear();
                if shots.is_empty() {
                    assert_eq!(res, Err(SessionError::NotNow), "seed {seed} step {step}: Fertig ohne Bild");
                    assert_eq!((sink.saved.len(), sink.copied.len()), (saved, copied));
                } else {
                    let done = res.unwrap_or_else(|e| panic!("seed {seed} step {step}: Fertig scheiterte: {e:?}"));
                    assert_eq!(sink.saved.len() - saved, shots.len(), "seed {seed} step {step}: Invariante 1: Anzahl gespeicherter Bilder");
                    assert_eq!(sink.copied.len(), copied + 1, "seed {seed} step {step}: Invariante 4: Fertig ohne Bild-Kopie");
                    let baked: Vec<Raster> = shots.iter().map(|s| render(&s.original, &s.marks)).collect();
                    cov.finished += 1;
                    for (k, shot) in shots.iter().enumerate() {
                        cov.redacted += shot.marks.iter().filter(|m| matches!(m, Mark::Redact { .. })).count();
                        cov.blurred += shot.marks.iter().filter(|m| matches!(m, Mark::Blur { .. })).count();
                        let png = &sink.saved[saved + k];
                        check_pixels(seed, step, shot, png);
                        let (w, h, rgba) = decode_png(png).unwrap();
                        assert!(rgba.chunks_exact(4).all(|p| p != SECRET), "seed {seed} step {step}: Invariante 1: gesperrtes Bild gespeichert");
                        assert_eq!((w, h, rgba.as_slice()), (baked[k].width(), baked[k].height(), baked[k].rgba()), "seed {seed} step {step}: gespeichert = gebacken");
                    }
                    let (image, markdown) = sink.copied.last().unwrap();
                    assert!(*image == strip_image(&baked), "seed {seed} step {step}: Invariante 4: kopiertes Bild ist nicht das gebackene");
                    assert!(image.rgba().chunks_exact(4).all(|p| p != SECRET), "seed {seed} step {step}: Invariante 1: gesperrtes Bild kopiert");
                    for p in &done.paths {
                        assert!(markdown.contains(&p.display().to_string()), "seed {seed} step {step}: Bildpfad fehlt im Markdown");
                        assert!(p.is_file(), "seed {seed} step {step}: Bilddatei fehlt");
                    }
                    if !note.is_empty() {
                        assert!(markdown.contains(&note), "seed {seed} step {step}: Notiz fehlt im Markdown");
                    }
                    model.saved_total += shots.len();
                    saved_paths.extend(done.paths);
                }
            }
            // Galerie: „Bild + Markdown kopieren“
            _ => {
                if saved_paths.is_empty() {
                    continue;
                }
                let path = saved_paths[rng.below(saved_paths.len() as u64) as usize].clone();
                let id = path.parent().unwrap().file_name().unwrap().to_string_lossy().into_owned();
                let before = runtime.copies.lock().unwrap().len();
                let res: Value = app.route("POST", &format!("/api/clips/{id}/copy"), &Value::Null).unwrap();
                assert_eq!(res["ok"], true);
                let copies = runtime.copies.lock().unwrap();
                assert_eq!(copies.len(), before + 1, "seed {seed} step {step}: Invariante 4: Galerie-Kopie ohne Bild-Kopierpfad");
                let (md, png_path) = copies.last().unwrap();
                assert_eq!(png_path, &path, "seed {seed} step {step}: Invariante 4: falsches Bild kopiert");
                assert!(std::fs::read(png_path).unwrap().starts_with(b"\x89PNG"), "seed {seed} step {step}: kein PNG");
                assert!(md.contains("App-Shot"), "seed {seed} step {step}: Markdown fehlt");
                cov.gallery_copies += 1;
            }
        }
        assert_mirrors(seed, step, &session, &model);
        assert_eq!(files_on_disk(&sink.store), model.saved_total, "seed {seed} step {step}: Dateien auf der Platte");
    }
}

#[test]
fn appshot_privacy_model() {
    let mut cov = Coverage::default();
    for seed in 0..SEEDS {
        run_seed(seed, &mut cov);
    }
    eprintln!("Abdeckung über {SEEDS} Seeds × {STEPS} Schritte: {cov:?}");
    assert!(cov.blocked_before >= 150 && cov.blocked_after >= 40, "zu wenig gesperrte Fotos: {cov:?}");
    assert!(cov.finished >= 300 && cov.redacted >= 80 && cov.blurred >= 80, "zu wenig fertige Bilder: {cov:?}");
    assert!(cov.escaped_with_content >= 200 && cov.gallery_copies >= 200, "zu wenig Esc/Kopien: {cov:?}");
}

// ---------------------------------------------------------------------------------------------------------------------
// Feste Beispiele
// ---------------------------------------------------------------------------------------------------------------------

#[test]
fn redaction_overwrites_every_original_pixel_on_rgba_buffer() {
    // Text-ähnliches Muster: helle Schrift auf dunklem Grund
    let (w, h) = (64u32, 32u32);
    let rgba: Vec<u8> = (0..w * h).flat_map(|i| if (i / 3) % 2 == 0 { [250, 250, 250, 255] } else { [20, 30, 40, 255] }).collect();
    let base = Raster::new(w, h, rgba).unwrap();
    let secret = Rect { x: 8, y: 4, w: 40, h: 12 };
    let baked = render(&base, &[Mark::Redact { rect: secret }, Mark::Blur { rect: Rect { x: 0, y: 20, w: 64, h: 12 } }]);
    let png = baked.png().unwrap();
    let (_, _, out) = decode_png(&png).unwrap();
    for y in 0..h {
        for x in 0..w {
            let i = ((y * w + x) * 4) as usize;
            let p = [out[i], out[i + 1], out[i + 2], out[i + 3]];
            if secret.contains(x, y) {
                assert_eq!(p, REDACT_FILL);
            } else if y >= 20 {
                assert!(p[..3].iter().all(|c| c & 0x0F == 0x08), "verpixelt bei ({x},{y}): {p:?}");
            } else {
                assert_eq!(p, base.pixel(x, y), "außerhalb unverändert");
            }
        }
    }
}

#[test]
fn blocked_target_leaves_nothing_and_says_why() {
    let tmp = tempfile::tempdir().unwrap();
    let mut session = Session::new(Settings::default());
    let mut sink = StoreSink { store: ClipStore::new(tmp.path()), saved: vec![], copied: vec![] };
    let pw = ShotContext { exe: Some("chrome.exe".into()), window_title: "Anmelden".into(), password_field: true };
    let res = session.capture(&[pw], || panic!("darf nicht fotografieren"));
    let Err(SessionError::Blocked(b)) = res else { panic!("{res:?}") };
    assert!(b.notice().contains("nichts gespeichert"));
    // Fokus springt während des Fotos in KeePassXC: Bild wird verworfen
    let ok = ShotContext { exe: Some("code.exe".into()), ..Default::default() };
    let res = session.capture(std::slice::from_ref(&ok), || {
        Ok((Raster::filled(10, 10, SECRET), vec![ShotContext { exe: Some(r"C:\KeePassXC\KeePassXC.exe".into()), ..Default::default() }]))
    });
    assert!(matches!(res, Err(SessionError::Blocked(_))));
    // Aufgenommenes Fenster harmlos, aber vorne ist inzwischen der Anmeldedialog (EXE nicht lesbar): verworfen
    let res = session.capture(std::slice::from_ref(&ok), || Ok((Raster::filled(10, 10, SECRET), vec![ok.clone(), ShotContext::default()])));
    assert_eq!(res, Err(SessionError::Blocked(Blocked::UnknownApp)));
    assert_eq!(session.finish(&mut sink), Err(SessionError::NotNow));
    assert!(sink.saved.is_empty() && sink.copied.is_empty() && sink.store.list().unwrap().is_empty());
}

/// `exe: None` (erhöhter Anmeldedialog, PPL-Prozess, `OpenProcess` scheitert) sperrt, statt durchzulassen
#[test]
fn unreadable_app_is_blocked_fail_closed() {
    let settings = Settings::default();
    let unreadable = ShotContext { exe: None, window_title: "Benutzerkontensteuerung".into(), password_field: false };
    assert_eq!(gate(&unreadable, &settings), Err(Blocked::UnknownApp));
    assert_eq!(gate(&ShotContext { exe: Some("  ".into()), ..Default::default() }, &settings), Err(Blocked::UnknownApp));
    assert_eq!(gate_all(&[], &settings), Err(Blocked::UnknownApp), "nichts bekannt ⇒ gesperrt");
    assert!(Blocked::UnknownApp.notice().contains("nichts gespeichert"));
    let mut session = Session::new(settings);
    let res = session.capture(&[unreadable], || panic!("darf nicht fotografieren"));
    assert_eq!(res, Err(SessionError::Blocked(Blocked::UnknownApp)));
    assert_eq!(session.phase(), Phase::Idle);
}

/// App-Shot nimmt genau das Fenster vom Tastendruck: fehlt es, ist es 0 oder schon zu, gibt es kein Foto, und nie still
/// ein anderes Fenster (etwa das gerade vordere)
#[test]
fn window_shot_never_falls_back_to_another_window() {
    let alive = |h: isize| h == 0x1234;
    assert_eq!(window_to_capture(Some(0x1234), alive), Ok(0x1234));
    for requested in [None, Some(0), Some(0x9999)] {
        assert_eq!(window_to_capture(requested, alive), Err(Blocked::UnknownApp), "{requested:?}");
    }
    assert_eq!(window_to_capture(Some(0x1234), |_| false), Err(Blocked::UnknownApp), "geschlossen ⇒ kein Foto");
}

/// Die echte Route `POST /api/clips/capture` geht durch dasselbe Tor: Passwortfeld vorne oder gesperrte App ⇒ 403 mit
/// Hinweis, kein Foto (bei Sperre vorher), keine Datei in der Ablage
#[test]
fn capture_endpoint_blocks_password_field_and_locked_app() {
    struct Screen {
        front: Mutex<ShotContext>,
        shots: Mutex<u32>,
    }
    impl ClipRuntime for Screen {
        fn shot_contexts(&self, _target: &ShotTarget) -> Vec<ShotContext> {
            vec![self.front.lock().unwrap().clone()]
        }
        fn capture(&self, _target: &ShotTarget) -> Result<(String, Vec<u8>), String> {
            *self.shots.lock().unwrap() += 1;
            Ok(("Bildschirm".into(), tell_win::clips::encode_png(1, 1, &SECRET).unwrap()))
        }
        fn copy_clip(&self, _markdown: &str, _png_path: &Path) -> Result<(), String> {
            Ok(())
        }
    }
    let tmp = tempfile::tempdir().unwrap();
    let runtime = Arc::new(Screen { front: Mutex::new(ShotContext::default()), shots: Mutex::new(0) });
    let app = App::new(
        tmp.path(),
        Arc::new(NoPlatform),
        Extensions { clips: Some(Arc::new(ClipsExtension::new(tmp.path(), runtime.clone()))), ..Default::default() },
    );
    let store = ClipStore::new(tmp.path());
    for front in [
        ShotContext { exe: Some("chrome.exe".into()), window_title: "Anmelden".into(), password_field: true },
        ShotContext { exe: Some(r"C:\Program Files\KeePassXC\KeePassXC.exe".into()), ..Default::default() },
        ShotContext { exe: Some("geheim.exe".into()), ..Default::default() },
        ShotContext::default(),
    ] {
        Settings { excluded: vec!["Geheim".into()], ..Settings::default() }.normalized().save(tmp.path()).unwrap();
        *runtime.front.lock().unwrap() = front.clone();
        for mode in ["screen", "window"] {
            let res = app.route("POST", "/api/clips/capture", &serde_json::json!({ "mode": mode }));
            let err = res.expect_err(&format!("{front:?} {mode}: muss gesperrt sein"));
            assert!(err.0 == 403 || (mode == "window" && err.0 == 500), "{front:?} {mode}: {err:?}");
        }
        assert_eq!(*runtime.shots.lock().unwrap(), 0, "{front:?}: gesperrtes Ziel wurde fotografiert");
        assert!(store.list().unwrap().is_empty(), "{front:?}: gesperrtes Ziel liegt in der Ablage");
    }
    *runtime.front.lock().unwrap() = ShotContext { exe: Some("code.exe".into()), ..Default::default() };
    app.route("POST", "/api/clips/capture", &serde_json::json!({ "mode": "screen" })).unwrap();
    assert_eq!(store.list().unwrap().len(), 1);
}

#[test]
fn finished_shot_goes_to_the_frontmost_coding_agent_with_pill_feedback() {
    use tell_win::hud_render::PillContent;
    // Z-Reihenfolge: oben zuerst. Der Explorer zählt nicht, Cursor ist der erste Agent.
    let z = vec![(1, Some(r"C:\Windows\explorer.exe".to_string())), (2, Some(r"C:\Cursor\Cursor.exe".to_string())), (3, Some("Code.exe".to_string()))];
    assert_eq!(coding_agent::pick(&z), Some((2, "Cursor")));
    assert_eq!(coding_agent::pick(&[(9, Some("notepad.exe".into()))]), None);
    let fb: Feedback = coding_agent::feedback(&Outcome::Pasted("Cursor".into()));
    assert!(fb.text.contains("Cursor"));
    assert!(matches!(fb.content(), PillContent::Action { .. }), "Pille bietet „Ansehen“ an");
    let fb = coding_agent::feedback(&Outcome::NotFrontmost("Zed".into()));
    assert!(fb.text.contains("Zwischenablage"));
}
