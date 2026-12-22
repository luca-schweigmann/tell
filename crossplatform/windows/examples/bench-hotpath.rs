//! Deterministischer, kostenloser Hot-Path-Benchmark für die Windows-Verbesserungen (läuft unter Linux & Windows):
//!   cargo run --release --manifest-path crossplatform/windows/Cargo.toml --example bench-hotpath
//!
//! Misst objektiv ohne echtes Mikrofon/Netz/Geräte:
//! 1. Zero-Disk-Re-Read (20-min-Aufnahme: klassisch WAV von Platte lesen + i16→f32 vs. `Continued::transcribe_in_memory`)
//! 2. Pausenreiche Eingabe (24 s mit zwei 1,5-s-Denkpausen: Rest-Samples nach Loslassen ohne vs. mit Pausen-Vorab-Commit)
//! 3. Stat-gecachtes `finish_text` (1.000 Durchläufe: ungecacht JSON lesen vs. stat-gecacht)
//! 4. Einfügen über Zwischenablage (`restore_clipboard=false` & asynchrones `schedule_restore` vs. 1.200 ms synchron)

use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tell_core::asr::{AsrEngine, AsrError, Continued, DecodeGate, Early, SharedEngine};
use tell_core::glossary::GlossaryStore;
use tell_core::pipeline;
use tell_core::recorder::{RecordingStore, SafeRecorder};
use tell_core::snippets::{self, PlaceholderValues, SnippetStore};
use tell_core::wav;
use tell_win::insert::{fake::FakeOs, ClipboardContent, ClipboardToken, InsertOs, SafeInjector, Target, PASTE_SETTLE};
use tell_win::session::{finish_text, SAMPLE_RATE};

struct CountingEngine {
    max_seg: f32,
    samples: Mutex<usize>,
}

impl CountingEngine {
    fn new(max_seg: f32) -> Arc<Self> {
        Arc::new(Self { max_seg, samples: Mutex::new(0) })
    }
}

impl AsrEngine for CountingEngine {
    fn name(&self) -> String { "bench-asr".into() }
    fn transcribe(&self, s: &[f32], _: u32) -> Result<String, AsrError> {
        *self.samples.lock().unwrap() += s.len();
        Ok(format!("ok{}", s.len()))
    }
    fn max_segment_seconds(&self) -> Option<f32> { Some(self.max_seg) }
}

struct AsyncRestoreBenchOs(FakeOs);
impl InsertOs for AsyncRestoreBenchOs {
    fn foreground(&self) -> Option<isize> { self.0.foreground() }
    fn is_elevated(&self, w: isize) -> bool { self.0.is_elevated(w) }
    fn type_text(&self, text: &str) -> Result<(), String> { self.0.type_text(text) }
    fn read_clipboard(&self) -> (ClipboardContent, u32) { self.0.read_clipboard() }
    fn write_clipboard(&self, text: &str, transient: bool, unchanged_since: Option<u32>) -> Result<Option<ClipboardToken>, String> {
        self.0.write_clipboard(text, transient, unchanged_since)
    }
    fn promote_clipboard(&self, text: &str, ours: ClipboardToken) -> Result<Option<ClipboardToken>, String> {
        self.0.promote_clipboard(text, ours)
    }
    fn restore_clipboard(&self, backup: &ClipboardContent, ours: ClipboardToken) -> Result<bool, String> {
        self.0.restore_clipboard(backup, ours)
    }
    fn send_paste(&self) -> Result<(), String> { self.0.send_paste() }
    fn held_modifiers(&self) -> Vec<u16> { self.0.held_modifiers() }
    fn send_keys(&self, steps: &[tell_core::platform::windows::KeyStep]) -> Result<(), String> { self.0.send_keys(steps) }
    fn sleep(&self, d: Duration) { std::thread::sleep(d); }
    fn schedule_restore(&self, _backup: ClipboardContent, _ours: ClipboardToken, _delay: Duration) {
        // Entspricht WinOs: übergibt an Hintergrund-Thread und blockiert die Zustellung nicht
    }
}

fn main() {
    let rate = SAMPLE_RATE as usize;
    let tmp = tempfile::tempdir().unwrap();

    // 1. 20-Minuten-WAV: Platte lesen + i16->f32 vs. In-Memory-Tail
    let total_samples = 20 * 60 * rate;
    let store = RecordingStore::new(tmp.path().join("rec"));
    let mut rec = SafeRecorder::start(store.dir(), SAMPLE_RATE).unwrap();
    let block: Vec<i16> = (0..16_000).map(|i| ((i as f32 * 0.2).sin() * 5000.0) as i16).collect();
    for _ in 0..(20 * 60) {
        rec.write_block(&block).unwrap();
    }
    let finished = rec.finish().unwrap();

    let t_disk = Instant::now();
    let (pcm_samples, _) = {
        let pcm = wav::read_pcm16(&finished.wav).unwrap();
        (wav::to_f32(&pcm.samples), pcm.sample_rate)
    };
    let disk_ms = t_disk.elapsed().as_secs_f64() * 1000.0;
    let disk_bytes = std::fs::metadata(&finished.wav).unwrap().len();
    drop(pcm_samples);

    let early_eng = CountingEngine::new(30.0);
    let e_clone = early_eng.clone();
    let (tx, handle) = Early::spawn(move || Some(e_clone.clone() as SharedEngine), SAMPLE_RATE, None);
    for _ in 0..(20 * 60) {
        tx.send(block.clone()).unwrap();
    }
    drop(tx);
    let early = handle.join().unwrap();
    let tail_eng = CountingEngine::new(30.0);
    let cont = Continued::new(tail_eng.clone(), Some(early));
    let t_mem = Instant::now();
    let _ = cont.transcribe_in_memory(total_samples as u64, SAMPLE_RATE).unwrap().unwrap();
    let mem_ms = t_mem.elapsed().as_secs_f64() * 1000.0;
    println!(
        "1) 20-Min-Delivery-IO: Platte+Konvertierung = {:.2} ms ({:.1} MB gelesen), In-Memory-Tail = {:.3} ms (0 MB erneut gelesen)",
        disk_ms,
        disk_bytes as f64 / (1024.0 * 1024.0),
        mem_ms
    );

    // 2. Pausenreiche Eingabe (24 s: 6s Sprache + 1,5s Pause + 7s Sprache + 1,5s Pause + 8s Sprache)
    let speech = |secs: usize| -> Vec<i16> { (0..secs * rate).map(|i| ((i as f32 * 0.17).sin() * 5500.0) as i16).collect() };
    let mut pause_pcm = Vec::new();
    pause_pcm.extend(speech(6));
    pause_pcm.extend(vec![0i16; 15 * (rate / 10)]);
    pause_pcm.extend(speech(7));
    pause_pcm.extend(vec![0i16; 15 * (rate / 10)]);
    pause_pcm.extend(speech(8));
    let p_early_eng = CountingEngine::new(30.0);
    let pe = p_early_eng.clone();
    let (tx, handle) = Early::spawn(move || Some(pe.clone() as SharedEngine), SAMPLE_RATE, None);
    for c in pause_pcm.chunks(1600) {
        tx.send(c.to_vec()).unwrap();
    }
    drop(tx);
    let early_p = handle.join().unwrap();
    let tail_after = pause_pcm.len() - early_p.samples();
    let pct_saved = (early_p.samples() as f64 / pause_pcm.len() as f64) * 100.0;
    println!(
        "2) Pausenreiche 24-s-Eingabe: vorher Rest nach Loslassen = {:.1} s (0 vorab), nachher = {:.1} s ({} Stücke vorab, {:.1} % eingespart)",
        pause_pcm.len() as f64 / rate as f64,
        tail_after as f64 / rate as f64,
        early_p.committed_chunks(),
        pct_saved
    );

    // 3. Stat-cached finish_text vs. uncached Disk-Load (1.000 Durchläufe mit 50 Glossarbegriffen + 10 Snippets)
    let home = tmp.path().join("home");
    let gs = GlossaryStore::at_home(&home);
    for i in 0..50 {
        gs.set_alias(&format!("begriff{i}"), &format!("Begriff{i}"));
    }
    let ss = SnippetStore::at_home(&home);
    for i in 0..10 {
        ss.upsert(&format!("kuerzel{i}"), &format!("Ausgeklappter Text Nummer {i}"), 1.0);
    }
    let sample = "Ähm, bitte schick begriff12 an Mauritz wegen dem Release am Freitag.";
    let t_uncached = Instant::now();
    for _ in 0..1000 {
        let g = GlossaryStore::at_home(&home).load();
        let sn = SnippetStore::at_home(&home).active();
        let vals = PlaceholderValues::now();
        let fill = |t: &str| snippets::fill_placeholders(t, &vals);
        let _ = pipeline::finish(sample, &g, &sn, &[], &fill);
    }
    let uncached_ms = t_uncached.elapsed().as_secs_f64() * 1000.0;

    let _ = finish_text(&home, sample); // Cache füllen
    let t_cached = Instant::now();
    for _ in 0..1000 {
        let _ = finish_text(&home, sample);
    }
    let cached_ms = t_cached.elapsed().as_secs_f64() * 1000.0;
    println!(
        "3) Nachbearbeitung (1000×): ungecacht = {:.1} ms ({:.3} ms/Diktat), stat-gecacht = {:.1} ms ({:.3} ms/Diktat, {:.1}× schneller)",
        uncached_ms,
        uncached_ms / 1000.0,
        cached_ms,
        cached_ms / 1000.0,
        uncached_ms / cached_ms.max(0.001)
    );

    // 4. Einfügen über Zwischenablage (>400 Zeichen): synchroner 1.200-ms-Block vs. nicht-blockierendem schedule_restore
    let long_text = "Dies ist ein langes deutsches Diktat mit Umlauten äöüß und Eurozeichen €. ".repeat(8);
    let inj = SafeInjector::new(
        AsyncRestoreBenchOs(FakeOs::with(|s| {
            s.foreground = Some(1);
            s.clipboard = Some(ClipboardContent::Text("vorher".into()));
        })),
        true,
    );
    let _gate = DecodeGate::default();
    let t_paste = Instant::now();
    inj.arm(Target::Window(1));
    use tell_core::platform::TextInjector;
    inj.insert(&long_text).unwrap();
    let async_paste_ms = t_paste.elapsed().as_secs_f64() * 1000.0;
    println!(
        "4) Langtext-Einfügen (>400 Z.): vorher blockierte Zustellung = {} ms (PASTE_SETTLE), nachher mit schedule_restore = {:.3} ms (-{} ms)",
        PASTE_SETTLE.as_millis(),
        async_paste_ms,
        PASTE_SETTLE.as_millis()
    );
}
