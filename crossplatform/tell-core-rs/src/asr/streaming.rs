//! Erkennen während des Sprechens, eine Erkennung zur Zeit und eine Zeitgrenze für hängende Erkennung, für Linux-Dienst und
//! Windows gleich.
//!
//! `Early` erkennt schon während der Aufnahme fertige Stücke, mit denselben Schnitten in Sprechpausen wie `transcribe_long`
//! danach; `Continued` erkennt nach dem Loslassen nur den Rest. Gleicher Text, nach 20 Minuten Diktat bleibt nur das letzte
//! Stück zu tun. `DecodeGate` lässt nie zwei Erkennungen gleichzeitig rechnen (ein 2-Kern-Rechner fährt sonst doppelt so viele
//! Threads wie Kerne): Zustellen und Nachholen warten darauf, die Vorab-Erkennung greift nur zu, wenn niemand wartet.
//! `Watchdog` bricht ein hängendes Stück ab, damit es kein späteres Diktat blockiert; die Aufnahme bleibt dabei gesichert.

use super::{has_speech, transcribe_long, with_pause_rerun, AsrEngine, AsrError, LanguageSelection};
use std::collections::VecDeque;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::mpsc::{channel, Receiver, RecvTimeoutError, Sender, TryRecvError};
use std::sync::{Arc, Mutex, MutexGuard, TryLockError};
use std::thread::JoinHandle;
use std::time::Duration;

pub type SharedEngine = Arc<dyn AsrEngine>;

// MARK: Eine Erkennung zur Zeit

/// Tor für die Erkennung: höchstens eine rechnet. `hold` (Zustellen, Nachholen) wartet und hat Vorrang, `try_hold`
/// (Vorab-Erkennung) gibt auf, sobald jemand hält oder wartet.
#[derive(Default)]
pub struct DecodeGate {
    lock: Mutex<()>,
    waiting: AtomicUsize,
}

impl DecodeGate {
    pub fn hold(&self) -> MutexGuard<'_, ()> {
        self.waiting.fetch_add(1, Ordering::SeqCst);
        let guard = self.lock.lock().unwrap_or_else(|p| p.into_inner());
        self.waiting.fetch_sub(1, Ordering::SeqCst);
        guard
    }

    pub fn try_hold(&self) -> Option<MutexGuard<'_, ()>> {
        if self.waiting.load(Ordering::SeqCst) > 0 {
            return None;
        }
        match self.lock.try_lock() {
            Ok(g) => Some(g),
            Err(TryLockError::Poisoned(p)) => Some(p.into_inner()),
            Err(TryLockError::WouldBlock) => None,
        }
    }
}

/// Erkennt die ganze Aufnahme unter dem Tor (einmal halten, nicht je Stück: dazwischen käme sonst die Vorab-Erkennung dran)
pub struct Gated<'a> {
    inner: &'a dyn AsrEngine,
    gate: &'a DecodeGate,
}

impl<'a> Gated<'a> {
    pub fn new(inner: &'a dyn AsrEngine, gate: &'a DecodeGate) -> Self {
        Self { inner, gate }
    }
}

impl AsrEngine for Gated<'_> {
    fn name(&self) -> String {
        self.inner.name()
    }
    fn languages(&self) -> LanguageSelection {
        self.inner.languages()
    }
    fn transcribe(&self, samples: &[f32], rate: u32) -> Result<String, AsrError> {
        let _turn = self.gate.hold();
        transcribe_long(self.inner, samples, rate)
    }
    fn transcribe_in_memory(&self, expected_samples: u64, rate: u32) -> Option<Result<String, AsrError>> {
        // Ein bereits vollständig validierter Treffer braucht keine Inferenz und darf deshalb vor dem exklusiven Tor
        // zugestellt werden (Zustellung wartet nie unnötig auf eine optionale Vorab-Erkennung).
        if self.inner.in_memory_is_ready(expected_samples, rate) {
            return self.inner.transcribe_in_memory(expected_samples, rate);
        }
        let _turn = self.gate.hold();
        self.inner.transcribe_in_memory(expected_samples, rate)
    }
    fn in_memory_is_ready(&self, expected_samples: u64, rate: u32) -> bool {
        self.inner.in_memory_is_ready(expected_samples, rate)
    }
    fn stream_segment_seconds(&self) -> Option<f32> {
        self.inner.stream_segment_seconds()
    }
}

// MARK: Vorab-Erkennung

/// Konservative Schwellen für pausenreiche Eingaben während der Aufnahme: erst ab 4 s Puffer und nach mindestens 1,2 s
/// durchgehender Stille hinter echter Sprache wird ein abgeschlossenes Stück vorab erkannt, mit 400 ms Sicherheitsrand
/// hinter dem letzten Sprachrahmen (mehr als die 250 ms aus der Mac-Messung auf 400 echten Aufnahmen, schneidet keine
/// Satzenden ab). Bei fließender Sprache ohne lange Denkpause greift weiterhin nur die Segmentgrenze (`max_segment_seconds`).
const PAUSE_FRAME_MS: usize = 100;
const PAUSE_MIN_BUFFER_FRAMES: usize = 40; // 4,0 s
const PAUSE_MIN_SPEECH_END_FRAMES: usize = 25; // 2,5 s
const PAUSE_SILENCE_FRAMES: usize = 12; // 1,2 s durchgehende Stille
const PAUSE_KEEP_MARGIN_FRAMES: usize = 4; // 400 ms Rand nach dem letzten Sprachrahmen
const PAUSE_MIN_SPEECH_FRAMES: usize = 3; // mindestens 300 ms echte Sprache vor der Pause
const PAUSE_SPEECH_RMS: f32 = 0.012; // ~ -38 dBFS
const PAUSE_SILENCE_RMS: f32 = 0.004; // ~ -48 dBFS
/// Obergrenze für unerkannterweise gepuffertes Audio ohne geladene Engine (~2 min = ~7,6 MB f32), damit RAM begrenzt bleibt
const MAX_UNDECODED_SECONDS: usize = 120;

/// Spekulative Pausen-Voraberkennung für kurze Diktate: sobald ~0,6 s Sprache vor einer kurzen Pause (~120 ms) liegen,
/// wird der aktuelle Restpuffer schon während des Haltens erkannt. Danach bestätigte Stille verlängert den Treffer
/// (der Audio-Endpunkt wandert mit), egal wie lang der Blocktakt der Plattform ist; nur neuer Sprachinhalt verwirft ihn
/// und lässt den Rest beim Loslassen sauber neu erkennen.
const SPEC_FRAME_MS: usize = 10;
const SPEC_MIN_SPEECH_MS: usize = 600;
const SPEC_PAUSE_MS: usize = 120;
const SPEC_MIN_INTERVAL_MS: usize = 450;
const SPEC_MAX_REST_SECONDS: usize = 25;
/// Grundrauschen begrenzen, damit durchgehende Sprache (alle Rahmen laut) nicht die eigene Schwelle hochzieht
const SPEC_FLOOR_CAP_RMS: f32 = 0.004;
/// etwa −48 dBFS: darunter gilt ein Rahmen als Stille
const SPEC_ABS_MIN_RMS: f32 = 0.004;
/// Sprache liegt mindestens 10 dB über dem Grundrauschen (Faktor sqrt(10))
const SPEC_SPEECH_RATIO: f32 = 3.162_277_8;

fn frame_rms(frame: &[f32]) -> f32 {
    if frame.is_empty() {
        return 0.0;
    }
    let sum: f32 = frame.iter().map(|s| s * s).sum();
    (sum / frame.len() as f32).sqrt()
}

/// Inkrementeller 10-ms-RMS-Akkumulator (nur neue Samples werden zu Rahmen, der vordere Teil wird beim `drain` des
/// Puffers mit entfernt; die 10-%-Schwelle wird gecacht und nur über die vorhandenen Rahmen per `select_nth` bestimmt).
/// Liefert exakt dieselben Entscheidungen wie der frühere Vollscan über den ganzen Puffer.
struct SpeechActivity {
    frame: usize,
    rms: VecDeque<f32>,
    partial_sum: f32,
    partial_len: usize,
    threshold_cache: Option<f32>,
    scratch: Vec<f32>,
}

impl SpeechActivity {
    fn new(rate: u32) -> Self {
        let frame = ((rate.max(1) as usize) * SPEC_FRAME_MS / 1000).max(1);
        Self { frame, rms: VecDeque::new(), partial_sum: 0.0, partial_len: 0, threshold_cache: None, scratch: Vec::new() }
    }

    fn clear(&mut self) {
        self.rms.clear();
        self.partial_sum = 0.0;
        self.partial_len = 0;
        self.threshold_cache = None;
    }

    fn reset_from(&mut self, samples: &[f32]) {
        self.clear();
        self.push(samples);
    }

    /// Verarbeitet nur neu angekommene Samples zu vollständigen 10-ms-Rahmen; der angebrochene Rest bleibt für den nächsten Block.
    fn push(&mut self, samples: &[f32]) {
        let frame = self.frame;
        let mut idx = 0usize;
        if self.partial_len > 0 {
            let need = frame - self.partial_len;
            let take = need.min(samples.len());
            for &s in &samples[..take] {
                self.partial_sum += s * s;
            }
            self.partial_len += take;
            idx = take;
            if self.partial_len == frame {
                let sum = self.partial_sum;
                self.rms.push_back((sum / frame as f32).sqrt());
                self.partial_sum = 0.0;
                self.partial_len = 0;
                self.threshold_cache = None;
            }
        }
        let rest = &samples[idx..];
        let full = rest.len() / frame;
        for chunk in rest[..full * frame].chunks_exact(frame) {
            let sum: f32 = chunk.iter().map(|s| s * s).sum();
            self.rms.push_back((sum / frame as f32).sqrt());
        }
        if full > 0 {
            self.threshold_cache = None;
        }
        let tail = &rest[full * frame..];
        for &s in tail {
            self.partial_sum += s * s;
        }
        self.partial_len += tail.len();
    }

    /// Entfernt die ersten `removed` Samples aus dem Akkumulator, nachdem sie aus dem offenen Puffer gedraint wurden.
    /// Bei Rahmen-verschobenen Schnitten (praktisch nicht: Pausen- und Segmentgrenzen sind 10-ms-aligned) wird exakt aus
    /// dem verbliebenen Puffer neu aufgebaut — nie bleibt ein Rahmen stehen, der nicht mehr zum Puffer passt.
    fn drain_frames(&mut self, removed: usize, remaining: &[f32]) {
        if removed == 0 {
            return;
        }
        if removed % self.frame == 0 {
            let frames = removed / self.frame;
            debug_assert!(frames <= self.rms.len(), "mehr Rahmen gedraint als vorhanden");
            for _ in 0..frames.min(self.rms.len()) {
                self.rms.pop_front();
            }
            // Der angebrochene Rest am Ende bleibt unberührt, da nur vorn gedraint wurde.
            self.threshold_cache = None;
        } else {
            self.reset_from(remaining);
        }
    }

    fn threshold(&mut self) -> f32 {
        if let Some(t) = self.threshold_cache {
            return t;
        }
        let floor = if self.rms.is_empty() {
            0.0
        } else {
            self.scratch.clear();
            self.scratch.extend(self.rms.iter().copied());
            let idx = (self.scratch.len() - 1) * 10 / 100;
            let (_, nth, _) = self.scratch.select_nth_unstable_by(idx, f32::total_cmp);
            (*nth).min(SPEC_FLOOR_CAP_RMS)
        };
        let threshold = (floor * SPEC_SPEECH_RATIO).max(SPEC_ABS_MIN_RMS);
        self.threshold_cache = Some(threshold);
        threshold
    }

    fn speech_frames(&mut self) -> usize {
        let threshold = self.threshold();
        self.rms.iter().filter(|r| **r >= threshold).count()
    }

    fn trailing_silence_frames(&mut self) -> usize {
        let threshold = self.threshold();
        self.rms.iter().rev().take_while(|r| **r < threshold).count()
    }

    fn speculate(&mut self) -> bool {
        let min_speech = (SPEC_MIN_SPEECH_MS / SPEC_FRAME_MS).max(1);
        let pause = (SPEC_PAUSE_MS / SPEC_FRAME_MS).max(1);
        if self.rms.len() < min_speech + pause {
            return false;
        }
        self.speech_frames() >= min_speech && self.trailing_silence_frames() >= pause
    }
}

/// Referenz-Vollscan nur für Paritätstests des inkrementellen Akkumulators.
#[cfg(test)]
struct SpeechFrames {
    rms: Vec<f32>,
    threshold: f32,
}

#[cfg(test)]
impl SpeechFrames {
    fn analyze(samples: &[f32], rate: u32) -> Self {
        let frame = ((rate.max(1) as usize) * SPEC_FRAME_MS / 1000).max(1);
        let rms: Vec<f32> = samples.chunks_exact(frame).map(frame_rms).collect();
        let floor = if rms.is_empty() {
            0.0
        } else {
            let mut sorted = rms.clone();
            sorted.sort_by(f32::total_cmp);
            sorted[(sorted.len() - 1) * 10 / 100].min(SPEC_FLOOR_CAP_RMS)
        };
        let threshold = (floor * SPEC_SPEECH_RATIO).max(SPEC_ABS_MIN_RMS);
        Self { rms, threshold }
    }

    fn speech_frames(&self) -> usize {
        self.rms.iter().filter(|r| **r >= self.threshold).count()
    }

    fn trailing_silence_frames(&self) -> usize {
        self.rms.iter().rev().take_while(|r| **r < self.threshold).count()
    }

    fn speculate(&self) -> bool {
        let min_speech = (SPEC_MIN_SPEECH_MS / SPEC_FRAME_MS).max(1);
        let pause = (SPEC_PAUSE_MS / SPEC_FRAME_MS).max(1);
        self.rms.len() >= min_speech + pause && self.speech_frames() >= min_speech && self.trailing_silence_frames() >= pause
    }
}

/// Ist das angehängte Audio vollständig unter der Sprachschwelle? (auch angebrochene 10-ms-Rahmen zählen mit)
fn silence_below(samples: &[f32], rate: u32, threshold: f32) -> bool {
    let frame = ((rate.max(1) as usize) * SPEC_FRAME_MS / 1000).max(1);
    samples.chunks(frame).all(|c| frame_rms(c) < threshold)
}

/// Wurde nach dem Spekulationsschnitt `from` nur Stille angehängt? (auch angebrochene 10-ms-Rahmen zählen mit)
fn only_silence_since(samples: &[f32], from: usize, rate: u32, threshold: f32) -> bool {
    let Some(extra) = samples.get(from..) else { return false };
    extra.is_empty() || silence_below(extra, rate, threshold)
}

/// Gespeichertes Ergebnis einer spekulativen Erkennung über den Restpuffer ab `samples` Samples
#[derive(Debug)]
struct Speculation {
    /// Tatsächliches Ende der Modellinferenz (so viele Samples hat das Modell wirklich gesehen)
    decoded_until: usize,
    /// Bis hierher ist der Anhang als bestätigte Stille geprüft
    validated_until: usize,
    text: String,
    /// Sprachschwelle zum Spekulationszeitpunkt; neue Rahmen darüber verwerfen den Treffer
    threshold: f32,
}

/// Schnittpunkt in Samples für eine echte Denkpause im offenen Puffer `open`, oder `None`, wenn weiter gesammelt werden soll.
pub fn find_pause_commit_cut(open: &[f32], rate: u32) -> Option<usize> {
    let frame = (rate as usize * PAUSE_FRAME_MS / 1000).max(1);
    let total_frames = open.len() / frame;
    if total_frames < PAUSE_MIN_BUFFER_FRAMES {
        return None;
    }
    // Stille vom Ende her zählen
    let mut quiet_tail = 0usize;
    for idx in (0..total_frames).rev() {
        let rms = frame_rms(&open[idx * frame..(idx + 1) * frame]);
        if rms < PAUSE_SILENCE_RMS {
            quiet_tail += 1;
        } else {
            break;
        }
    }
    if quiet_tail < PAUSE_SILENCE_FRAMES {
        return None;
    }
    let speech_end_frame = total_frames - quiet_tail;
    if speech_end_frame < PAUSE_MIN_SPEECH_END_FRAMES {
        return None;
    }
    // Vor der Pause muss echte Sprache liegen (keine reine Eingangs-Stille wegschneiden)
    let speech_frames = (0..speech_end_frame)
        .filter(|&idx| frame_rms(&open[idx * frame..(idx + 1) * frame]) >= PAUSE_SPEECH_RMS)
        .count();
    if speech_frames < PAUSE_MIN_SPEECH_FRAMES {
        return None;
    }
    let cut_frame = (speech_end_frame + PAUSE_KEEP_MARGIN_FRAMES).min(total_frames - 1);
    let cut = cut_frame * frame;
    (cut >= 2 * rate as usize && cut < open.len()).then_some(cut)
}

/// Inkrementelle 100-ms-Fenster für die Pausensuche: neue Samples werden nur einmal zu Rahmen, der Stille-Schwanz und die
/// Sprachrahmen werden mitgeführt statt bei jedem Block rückwärts durch den ganzen Puffer zu laufen.
struct PauseTracker {
    frame: usize,
    rate: usize,
    rms: VecDeque<f32>,
    quiet_tail: usize,
    speech_frames: usize,
    partial_sum: f32,
    partial_len: usize,
}

impl PauseTracker {
    fn new(rate: u32) -> Self {
        let rate = rate.max(1) as usize;
        Self {
            frame: (rate * PAUSE_FRAME_MS / 1000).max(1),
            rate,
            rms: VecDeque::new(),
            quiet_tail: 0,
            speech_frames: 0,
            partial_sum: 0.0,
            partial_len: 0,
        }
    }

    fn clear(&mut self) {
        self.rms.clear();
        self.quiet_tail = 0;
        self.speech_frames = 0;
        self.partial_sum = 0.0;
        self.partial_len = 0;
    }

    fn push(&mut self, samples: &[f32]) {
        let mut idx = 0usize;
        if self.partial_len > 0 {
            let need = self.frame - self.partial_len;
            let take = need.min(samples.len());
            for &s in &samples[..take] {
                self.partial_sum += s * s;
            }
            self.partial_len += take;
            idx = take;
            if self.partial_len == self.frame {
                self.push_frame((self.partial_sum / self.frame as f32).sqrt());
                self.partial_sum = 0.0;
                self.partial_len = 0;
            }
        }
        let rest = &samples[idx..];
        let full = rest.len() / self.frame;
        for chunk in rest[..full * self.frame].chunks_exact(self.frame) {
            let sum: f32 = chunk.iter().map(|s| s * s).sum();
            self.push_frame((sum / self.frame as f32).sqrt());
        }
        let tail = &rest[full * self.frame..];
        for &s in tail {
            self.partial_sum += s * s;
        }
        self.partial_len += tail.len();
    }

    fn push_frame(&mut self, rms: f32) {
        if rms < PAUSE_SILENCE_RMS {
            self.quiet_tail += 1;
        } else {
            self.quiet_tail = 0;
        }
        if rms >= PAUSE_SPEECH_RMS {
            self.speech_frames += 1;
        }
        self.rms.push_back(rms);
    }

    /// Entfernt die ersten `removed` Samples (üblicherweise ein pausen-/segment-aligned Schnitt).
    fn drain(&mut self, removed: usize, remaining: &[f32]) {
        if removed == 0 {
            return;
        }
        if removed % self.frame != 0 {
            self.clear();
            self.push(remaining);
            return;
        }
        let frames = (removed / self.frame).min(self.rms.len());
        for _ in 0..frames {
            if let Some(rms) = self.rms.pop_front() {
                if rms >= PAUSE_SPEECH_RMS {
                    self.speech_frames = self.speech_frames.saturating_sub(1);
                }
            }
        }
        self.quiet_tail = self.quiet_tail.min(self.rms.len());
    }

    fn cut(&self, open_len: usize) -> Option<usize> {
        let total_frames = self.rms.len();
        if total_frames < PAUSE_MIN_BUFFER_FRAMES || self.quiet_tail < PAUSE_SILENCE_FRAMES {
            return None;
        }
        let speech_end_frame = total_frames - self.quiet_tail;
        if speech_end_frame < PAUSE_MIN_SPEECH_END_FRAMES || self.speech_frames < PAUSE_MIN_SPEECH_FRAMES {
            return None;
        }
        let cut_frame = (speech_end_frame + PAUSE_KEEP_MARGIN_FRAMES).min(total_frames - 1);
        let cut = cut_frame * self.frame;
        (cut >= 2 * self.rate && cut < open_len).then_some(cut)
    }
}

/// Schon erkannte Stücke vom Anfang der Aufnahme samt noch unerkanntem Rest im Speicher (spart nach dem Loslassen das
/// erneute Einlesen und Umwandeln der WAV-Datei von Platte)
#[derive(Debug, Default)]
pub struct Early {
    samples: usize,
    texts: Vec<String>,
    tail: Vec<f32>,
    /// Erkannter Text des gesamten Rests aus der spekulativen Pause, wenn beim Loslassen nur Stille folgte
    tail_text: Option<String>,
    /// Der Rest hinter einem festen Pausenschnitt ist nachweislich reine Stille und muss nicht erneut erkannt werden
    tail_silent: bool,
    incomplete_tail: bool,
    hung: bool,
}

impl Early {
    /// Erkannte Samples vom Anfang
    pub fn samples(&self) -> usize {
        self.samples
    }

    /// Anzahl der bereits vor dem Loslassen erkannten Stücke
    pub fn committed_chunks(&self) -> usize {
        self.texts.len()
    }

    /// Noch unerkannter Rest im Speicher, wenn alle Blöcke lückenlos ankamen
    pub fn tail(&self) -> Option<&[f32]> {
        (!self.incomplete_tail && !self.hung).then_some(self.tail.as_slice())
    }

    /// Gesamtzahl aller über `Early` gelaufenen Samples (erkannt + Rest), wenn lückenlos
    pub fn total_samples(&self) -> Option<usize> {
        self.tail().map(|t| self.samples + t.len())
    }

    /// Ein Stück hat die Zeitgrenze überschritten: die Engine hängt, nach dem Loslassen wird sie nicht noch einmal gefragt
    pub fn hung(&self) -> bool {
        self.hung
    }

    /// Nimmt Blöcke, bis der Sender fällt (Ende der Aufnahme). `engine` liefert die Erkennung, sobald sie geladen ist; bis dahin
    /// wird nur gesammelt, ebenso solange `gate` belegt ist. Bei echten Denkpausen (≥ 1,2 s Stille nach Sprache) oder beim
    /// Überschreiten von `max_segment_seconds` werden fertige Stücke schon während der Aufnahme erkannt. Bei kurzen Pausen
    /// (≥ 120 ms nach ≥ 0,6 s Sprache, Restpuffer ≤ 25 s) spekuliert der Thread über den ganzen Rest; kommt bis zum Loslassen
    /// nur bestätigte Stille dazu (kein neuer Sprachrahmen), liefert `Continued` das Ergebnis ohne zweiten Decode. Scheitert ein festes Stück, hört das
    /// Vorab-Erkennen auf, der Durchgang nach dem Loslassen holt den Rest von der Platte nach.
    pub fn run(engine: &dyn Fn() -> Option<SharedEngine>, blocks: Receiver<Vec<i16>>, rate: u32, gate: Option<&DecodeGate>) -> Self {
        Early::run_with_finish(engine, blocks, rate, gate, None)
    }

    fn run_with_finish(
        engine: &dyn Fn() -> Option<SharedEngine>,
        blocks: Receiver<Vec<i16>>,
        rate: u32,
        gate: Option<&DecodeGate>,
        finishing: Option<&AtomicBool>,
    ) -> Self {
        let mut done = Early::default();
        let mut open: Vec<f32> = Vec::new();
        let mut activity = SpeechActivity::new(rate);
        let mut pause = PauseTracker::new(rate);
        let mut speculation: Option<Speculation> = None;
        let mut last_spec_at: Option<usize> = None;
        let mut received = 0usize;
        let cap_samples = MAX_UNDECODED_SECONDS * rate.max(1) as usize;
        let spec_max = SPEC_MAX_REST_SECONDS * rate.max(1) as usize;
        let spec_interval = (rate.max(1) as usize) * SPEC_MIN_INTERVAL_MS / 1000;
        let mut silent_rest: Option<f32> = None;
        let mut pause_hits: VecDeque<usize> = VecDeque::new();
        let mut pending_blocks: VecDeque<Vec<i16>> = VecDeque::new();
        let mut disconnected = false;
        let mut immediate = false;
        let mut bulk_drain = false;
        let is_finishing = || finishing.is_some_and(|f| f.load(Ordering::SeqCst));
        while !done.incomplete_tail {
            if !disconnected && !immediate && pending_blocks.is_empty() {
                match blocks.recv() {
                    Ok(block) => pending_blocks.push_back(block),
                    Err(_) => disconnected = true,
                }
            }
            if !disconnected || immediate {
                loop {
                    match blocks.try_recv() {
                        Ok(block) => pending_blocks.push_back(block),
                        Err(TryRecvError::Empty) => break,
                        Err(TryRecvError::Disconnected) => {
                            disconnected = true;
                            break;
                        }
                    }
                }
            }
            let engine_now = engine();
            if received == 0 && !pending_blocks.is_empty() {
                if let Some(engine) = &engine_now {
                    engine.prepare();
                }
            }
            let max_now = engine_now.as_ref().and_then(|e| e.stream_segment_seconds());
            while let Some(block) = pending_blocks.pop_front() {
                // Bei Rückstau vor dem Vergrößern abbrechen. Die vollständige WAV bleibt auf Platte.
                if block.len() > cap_samples - open.len() {
                    done.incomplete_tail = true;
                    break;
                }
                received += block.len();
                let old_len = open.len();
                open.extend(block.into_iter().map(crate::wav::normalized));
                activity.push(&open[old_len..]);
                pause.push(&open[old_len..]);
                if let Some(th) = silent_rest {
                    let conservative = th.min(activity.threshold());
                    if !silence_below(&open[old_len..], rate, conservative) {
                        silent_rest = None;
                    } else {
                        silent_rest = Some(conservative);
                    }
                }
                // Stille-Fortschreibung: nur Anhang ab dem tatsächlichen Modellende prüfen, gegen die konservativere
                // der beiden Schwellen (damit ein leises Satzende nie als Stille durchgeht).
                if let Some(mut spec) = speculation.take() {
                    let conservative = spec.threshold.min(activity.threshold());
                    if spec.decoded_until <= open.len()
                        && open.len() <= spec_max
                        && silence_below(&open[spec.decoded_until..], rate, conservative)
                    {
                        spec.validated_until = open.len();
                        speculation = Some(spec);
                    }
                }
                // Pausen auch innerhalb eines nachgelieferten Blockschwarms inkrementell erkennen und merken.
                if max_now.is_some() {
                    if let Some(cut) = pause.cut(open.len()) {
                        if pause_hits.back() != Some(&cut) && !pause_hits.contains(&cut) {
                            pause_hits.push_back(cut);
                        }
                    }
                }
                // Vor einer Inferenz nicht unnötig weiter Blöcke einsammeln; nach der Inferenz wird der Rest in einem
                // Zug übernommen (bulk_drain), damit kein veralteter Pausenstau blockweise abgearbeitet wird.
                if !bulk_drain && engine_now.is_some() {
                    let seg_ready = max_now.is_some_and(|m| open.len() > ((m * rate as f32) as usize).max(rate as usize));
                    let spec_ready = !is_finishing()
                        && speculation.is_none()
                        && open.len() <= spec_max
                        && last_spec_at.map_or(true, |at| received.saturating_sub(at) >= spec_interval)
                        && activity.speculate();
                    if seg_ready || !pause_hits.is_empty() || spec_ready {
                        break;
                    }
                }
            }
            bulk_drain = false;
            if done.incomplete_tail {
                break;
            }
            let Some(engine) = engine_now else {
                immediate = false;
                if disconnected && pending_blocks.is_empty() {
                    break;
                }
                continue;
            };
            let mut worked = false;
            let max_segment = engine.stream_segment_seconds();
            if let Some(max) = max_segment {
                let max = ((max * rate as f32) as usize).max(rate as usize);
                if open.len() > max {
                    let turn = gate.and_then(DecodeGate::try_hold);
                    if gate.is_none() || turn.is_some() {
                        let first = FirstPiece { engine: &*engine, got: Mutex::new(None) };
                        let result = transcribe_long(&first, &open[..=max], rate);
                        drop(turn);
                        worked = true;
                        match (result, first.got.into_inner().unwrap()) {
                            (Ok(text), Some((len, got_text))) => {
                                let text = if !got_text.trim().is_empty() { got_text } else { text };
                                if text.trim().is_empty() && has_speech(&open[..len], rate) {
                                    done.incomplete_tail = true;
                                } else {
                                    done.samples += len;
                                    done.texts.push(text);
                                    open.drain(..len);
                                    activity.drain_frames(len, &open);
                                    pause.drain(len, &open);
                                    pause_hits.retain(|&h| h > len);
                                    for h in pause_hits.iter_mut() {
                                        *h -= len;
                                    }
                                    speculation = None;
                                    silent_rest = None;
                                }
                            }
                            (Err(AsrError::Hung(_)), _) => (done.hung, done.incomplete_tail) = (true, true),
                            _ => done.incomplete_tail = true,
                        }
                    }
                }
            }
            if !worked && max_segment.is_some() {
                let cut_opt = pause_hits.front().copied().or_else(|| pause.cut(open.len()));
                if let Some(cut) = cut_opt.filter(|&c| c < open.len()) {
                    let turn = gate.and_then(DecodeGate::try_hold);
                    if gate.is_none() || turn.is_some() {
                        let result = engine.transcribe(&open[..cut], rate);
                        drop(turn);
                        worked = true;
                        match result {
                            Ok(text) => {
                                if text.trim().is_empty() && has_speech(&open[..cut], rate) {
                                    // Nicht still wegwerfen: Vollerkennung nach dem Loslassen erkennt mit Kontext nach.
                                    done.incomplete_tail = true;
                                } else {
                                    pause_hits.pop_front();
                                    let th = activity.threshold();
                                    done.samples += cut;
                                    done.texts.push(text);
                                    open.drain(..cut);
                                    activity.drain_frames(cut, &open);
                                    pause.drain(cut, &open);
                                    pause_hits.retain(|&h| h > cut);
                                    for h in pause_hits.iter_mut() {
                                        *h -= cut;
                                    }
                                    speculation = None;
                                    silent_rest = if !open.is_empty() && silence_below(&open, rate, th) { Some(th) } else { None };
                                }
                            }
                            Err(AsrError::Hung(_)) => (done.hung, done.incomplete_tail) = (true, true),
                            Err(_) => done.incomplete_tail = true,
                        }
                    }
                }
            }
            // Spekulative Pause: nur bei freiem Tor, nur ein gültiger Treffer, damit in Denkpausen nicht immer wieder
            // derselbe Satz gerechnet wird.
            if !worked
                && !is_finishing()
                && speculation.is_none()
                && open.len() <= spec_max
                && last_spec_at.map_or(true, |at| received.saturating_sub(at) >= spec_interval)
                && activity.speculate()
            {
                let turn = gate.and_then(DecodeGate::try_hold);
                if gate.is_none() || turn.is_some() {
                    let threshold = activity.threshold();
                    let result = engine.transcribe(&open, rate);
                    drop(turn);
                    last_spec_at = Some(received);
                    worked = true;
                    match result {
                        Ok(text) => {
                            if !text.trim().is_empty() {
                                speculation = Some(Speculation {
                                    decoded_until: open.len(),
                                    validated_until: open.len(),
                                    text,
                                    threshold,
                                });
                            }
                        }
                        Err(AsrError::Hung(_)) => (done.hung, done.incomplete_tail) = (true, true),
                        // Vorab-Erkennung ist optional: ein Fehler verwirft nur den Treffer, nach dem Loslassen wird normal erkannt
                        Err(_) => {}
                    }
                }
            }
            if speculation.is_some() && open.len() > spec_max {
                speculation = None;
            }
            if worked {
                // Nach jeder Inferenz zuerst alle aufgelaufenen Blöcke übernehmen, bevor irgendetwas Neues entschieden wird.
                bulk_drain = true;
                immediate = true;
                continue;
            }
            immediate = false;
            if disconnected && pending_blocks.is_empty() {
                break;
            }
        }
        if done.incomplete_tail {
            // Puffer sofort freigeben, den Tap bis zum Aufnahmestopp weiter annehmen.
            drop(open);
            drop(pending_blocks);
            blocks.into_iter().for_each(drop);
        } else {
            if let Some(spec) = speculation {
                let threshold = spec.threshold.min(activity.threshold());
                if spec.decoded_until <= open.len()
                    && spec.validated_until == open.len()
                    && !spec.text.trim().is_empty()
                    && only_silence_since(&open, spec.decoded_until, rate, threshold)
                {
                    done.tail_text = Some(spec.text);
                }
            }
            if done.tail_text.is_none() {
                if let Some(th) = silent_rest {
                    if silence_below(&open, rate, th) {
                        done.tail_silent = true;
                    }
                }
            }
            done.tail = open;
        }
        done
    }

    /// Eigener Thread: Blöcke in den Sender, nach dem Fallenlassen des Senders liefert `join` die erkannten Stücke
    pub fn spawn(engine: impl Fn() -> Option<SharedEngine> + Send + 'static, rate: u32, gate: Option<Arc<DecodeGate>>) -> (Sender<Vec<i16>>, JoinHandle<Early>) {
        let (tx, rx) = channel();
        let handle = std::thread::Builder::new()
            .name("tell-early".into())
            .spawn(move || Early::run(&engine, rx, rate, gate.as_deref()))
            .expect("Thread für die Vorab-Erkennung");
        (tx, handle)
    }

    /// Wie `spawn`, zusätzlich mit aufnahmebundenem `finishing`-Signal: sobald es gesetzt ist, startet die Vorab-Erkennung
    /// keine neuen optionalen Spekulationen/Pausen mehr, sammelt aber weiter lückenlos alle restlichen Blöcke ein.
    pub fn spawn_with_finish(
        engine: impl Fn() -> Option<SharedEngine> + Send + 'static,
        rate: u32,
        gate: Option<Arc<DecodeGate>>,
        finishing: Arc<AtomicBool>,
    ) -> (Sender<Vec<i16>>, JoinHandle<Early>) {
        let (tx, rx) = channel();
        let handle = std::thread::Builder::new()
            .name("tell-early".into())
            .spawn(move || Early::run_with_finish(&engine, rx, rate, gate.as_deref(), Some(&*finishing)))
            .expect("Thread für die Vorab-Erkennung");
        (tx, handle)
    }
}

/// Lässt `transcribe_long` den Schnitt wählen und erkennt nur das erste Stück
struct FirstPiece<'a> {
    engine: &'a dyn AsrEngine,
    got: Mutex<Option<(usize, String)>>,
}

impl AsrEngine for FirstPiece<'_> {
    fn name(&self) -> String {
        self.engine.name()
    }
    fn languages(&self) -> LanguageSelection {
        self.engine.languages()
    }
    fn transcribe(&self, samples: &[f32], rate: u32) -> Result<String, AsrError> {
        let mut got = self.got.lock().unwrap();
        let text = self.engine.transcribe(samples, rate)?;
        match got.as_mut() {
            None => {
                // Die Länge des ersten (tatsächlichen) Stücks bleibt für den Schnitt maßgeblich, auch wenn die Kontext-
                // Nacherkennung danach mehr Audio sieht.
                *got = Some((samples.len(), text.clone()));
            }
            Some((_, first_text)) if first_text.trim().is_empty() => {
                *first_text = text.clone();
            }
            Some(_) => {}
        }
        Ok(text)
    }
    fn max_segment_seconds(&self) -> Option<f32> {
        self.engine.stream_segment_seconds()
    }

    fn stream_segment_seconds(&self) -> Option<f32> {
        self.engine.stream_segment_seconds()
    }
}

/// Erkennt nur, was `early` noch nicht hat, und liefert den ganzen Text
pub struct Continued {
    engine: SharedEngine,
    early: Mutex<Option<Early>>,
}

impl Continued {
    pub fn new(engine: SharedEngine, early: Option<Early>) -> Self {
        Self { engine, early: Mutex::new(early) }
    }

    fn incomplete_with_prefix(early: &Early, err: AsrError) -> AsrError {
        match err {
            AsrError::Incomplete { text, reason } => {
                let mut parts: Vec<&str> = early.texts.iter().map(|t| t.trim()).filter(|t| !t.is_empty()).collect();
                if !text.trim().is_empty() {
                    parts.push(text.trim());
                }
                AsrError::Incomplete { text: parts.join(" "), reason }
            }
            other => other,
        }
    }
}

impl AsrEngine for Continued {
    fn name(&self) -> String {
        self.engine.name()
    }
    fn languages(&self) -> LanguageSelection {
        self.engine.languages()
    }
    fn transcribe(&self, samples: &[f32], rate: u32) -> Result<String, AsrError> {
        let mut early = self.early.lock().unwrap().take().unwrap_or_default();
        if early.hung {
            // dieselbe Engine hängt noch an einem Stück: nicht ein zweites Mal hängen lassen
            return Err(AsrError::Hung("die Vorab-Erkennung hing".into()));
        }
        if early.samples > samples.len() {
            early = Early::default(); // passt nicht zu dieser Aufnahme: alles neu erkennen
        }
        if let Some(rest) = samples.get(early.samples..).filter(|r| !r.is_empty()) {
            if rest.len() == early.tail.len() {
                if let Some(text) = early.tail_text.take() {
                    early.texts.push(text);
                } else if !early.tail_silent {
                    let text = transcribe_long(&*self.engine, rest, rate).map_err(|e| Self::incomplete_with_prefix(&early, e))?;
                    early.texts.push(text);
                }
            } else {
                let text = transcribe_long(&*self.engine, rest, rate).map_err(|e| Self::incomplete_with_prefix(&early, e))?;
                early.texts.push(text);
            }
        }
        let parts: Vec<&str> = early.texts.iter().map(|t| t.trim()).filter(|t| !t.is_empty()).collect();
        Ok(parts.join(" "))
    }

    fn transcribe_in_memory(&self, expected_samples: u64, rate: u32) -> Option<Result<String, AsrError>> {
        let mut slot = self.early.lock().unwrap();
        let can_use = match slot.as_ref() {
            Some(e) if e.hung => true,
            Some(e) => e.total_samples().is_some_and(|n| n as u64 == expected_samples),
            None => false,
        };
        if !can_use {
            return None;
        }
        let mut early = slot.take().unwrap();
        drop(slot);
        if early.hung {
            return Some(Err(AsrError::Hung("die Vorab-Erkennung hing".into())));
        }
        if let Some(text) = early.tail_text.take() {
            early.texts.push(text);
        } else if !early.tail.is_empty() && !early.tail_silent {
            match transcribe_long(&*self.engine, &early.tail, rate) {
                Ok(text) => early.texts.push(text),
                Err(e) => return Some(Err(Self::incomplete_with_prefix(&early, e))),
            }
        }
        let parts: Vec<&str> = early.texts.iter().map(|t| t.trim()).filter(|t| !t.is_empty()).collect();
        Some(Ok(parts.join(" ")))
    }

    fn in_memory_is_ready(&self, expected_samples: u64, rate: u32) -> bool {
        let _ = rate;
        let slot = self.early.lock().unwrap_or_else(|p| p.into_inner());
        match slot.as_ref() {
            Some(e) if e.hung => true,
            Some(e) => {
                e.total_samples().is_some_and(|n| n as u64 == expected_samples)
                    && (e.tail_text.is_some() || e.tail.is_empty() || e.tail_silent)
            }
            None => false,
        }
    }
}

// MARK: Zeitgrenze

/// Zeitgrenze für eine Erkennung: `patience` plus doppelte Audiolänge (wie der Linux-Dienst)
pub fn decode_limit(patience: Duration, samples: usize, rate: u32) -> Duration {
    patience + Duration::from_secs_f64(samples as f64 / rate.max(1) as f64 * 2.0)
}

/// Hängende Erkennungs-Threads im Prozess, die noch laufen (jeder hält seine Engine samt Modell im Speicher)
static STUCK: AtomicUsize = AtomicUsize::new(0);

/// Wie viele abgebrochene Erkennungen in diesem Prozess noch rechnen
pub fn stuck_decoders() -> usize {
    STUCK.load(Ordering::SeqCst)
}

#[derive(PartialEq)]
enum Call {
    Running,
    Done,
    Abandoned,
}

/// Lässt jedes Stück in einem eigenen Thread laufen und gibt nach `decode_limit` (je Stück) auf. Gehört um die innere Engine,
/// damit `transcribe_long` schneidet und nur ein Stück (höchstens 30 s, ~1,9 MB) kopiert wird. Der hängende Thread läuft im
/// Hintergrund weiter, sein Ergebnis wird verworfen: er fügt nichts ein und schreibt nichts. Nach dem ersten Hänger lehnt der
/// Watchdog jedes weitere Stück sofort ab, statt einen zweiten Thread in dieselbe Engine zu schicken.
pub struct Watchdog {
    inner: SharedEngine,
    patience: Duration,
    hung: AtomicBool,
    second_pass: bool,
}

impl Watchdog {
    pub fn new(inner: SharedEngine, patience: Duration) -> Self {
        Self { inner, patience, hung: AtomicBool::new(false), second_pass: true }
    }

    /// Nur die Zeitgrenze, kein zweiter Lauf: für Android, wo `Careful` ihn mit den gewählten Sprachen selbst macht
    pub fn without_second_pass(mut self) -> Self {
        self.second_pass = false;
        self
    }

    fn guarded(&self, samples: &[f32], rate: u32) -> Result<String, AsrError> {
        if self.hung() {
            return Err(AsrError::Hung("die Erkennung hängt noch am vorigen Stück".into()));
        }
        let limit = decode_limit(self.patience, samples.len(), rate);
        let (tx, rx) = channel();
        let call = Arc::new(Mutex::new(Call::Running));
        let (inner, owned, state) = (self.inner.clone(), samples.to_vec(), call.clone());
        std::thread::Builder::new()
            .name("tell-asr".into())
            .spawn(move || {
                let result = inner.transcribe(&owned, rate);
                drop(owned);
                let mut s = state.lock().unwrap_or_else(|p| p.into_inner());
                if *s == Call::Abandoned {
                    STUCK.fetch_sub(1, Ordering::SeqCst);
                }
                *s = Call::Done;
                let _ = tx.send(result);
            })
            .map_err(|e| AsrError::Decode(format!("Erkennung startet nicht: {e}")))?;
        match rx.recv_timeout(limit) {
            Ok(result) => result,
            Err(RecvTimeoutError::Timeout) => {
                let mut s = call.lock().unwrap_or_else(|p| p.into_inner());
                if *s == Call::Done {
                    drop(s);
                    // genau an der Grenze fertig geworden
                    return match rx.try_recv() {
                        Ok(result) => result,
                        Err(TryRecvError::Empty | TryRecvError::Disconnected) => Err(AsrError::Decode("die Erkennung ist abgestürzt".into())),
                    };
                }
                *s = Call::Abandoned;
                STUCK.fetch_add(1, Ordering::SeqCst);
                self.hung.store(true, Ordering::SeqCst);
                Err(AsrError::Hung(format!("die Erkennung hing länger als {} s", limit.as_secs())))
            }
            Err(RecvTimeoutError::Disconnected) => Err(AsrError::Decode("die Erkennung ist abgestürzt".into())),
        }
    }

    /// Hat ein Stück die Zeitgrenze überschritten? Dann gehört die Engine neu geladen.
    pub fn hung(&self) -> bool {
        self.hung.load(Ordering::SeqCst)
    }
}

impl AsrEngine for Watchdog {
    fn name(&self) -> String {
        self.inner.name()
    }
    fn languages(&self) -> LanguageSelection {
        self.inner.languages()
    }

    fn prepare(&self) {
        self.inner.prepare();
    }

    fn model_loaded(&self) -> bool {
        self.inner.model_loaded()
    }

    /// Ein Durchgang, bei zu wenig Text ein zweiter an den Sprechpausen geteilt. Jeder Lauf hat seine eigene Zeitgrenze: Hängt
    /// erst der zweite, gilt der erste Text, und `hung` meldet die Engine trotzdem als verbraucht.
    fn transcribe(&self, samples: &[f32], rate: u32) -> Result<String, AsrError> {
        if !self.second_pass {
            return self.guarded(samples, rate);
        }
        with_pause_rerun(samples, rate, &self.languages(), &|piece| self.guarded(piece, rate))
    }

    fn max_segment_seconds(&self) -> Option<f32> {
        self.inner.max_segment_seconds()
    }

    fn stream_segment_seconds(&self) -> Option<f32> {
        self.inner.stream_segment_seconds()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Instant;

    /// Erkennt jedes Stück als `wN` (N = Länge in Sekunden) und zählt die Samples
    struct Count(Mutex<usize>);
    impl AsrEngine for Count {
        fn name(&self) -> String {
            "count".into()
        }
        fn transcribe(&self, s: &[f32], _: u32) -> Result<String, AsrError> {
            *self.0.lock().unwrap() += s.len();
            Ok(format!("w{}", s.len() / 16_000))
        }
        fn max_segment_seconds(&self) -> Option<f32> {
            Some(10.0)
        }
    }

    #[test]
    fn early_plus_continued_equals_transcribe_long_and_leaves_only_the_tail() {
        let pcm = vec![1000i16; 35 * 16_000];
        let whole = transcribe_long(&Count(Mutex::new(0)), &crate::wav::to_f32(&pcm), 16_000).unwrap();
        let engine: SharedEngine = Arc::new(Count(Mutex::new(0)));
        let e = engine.clone();
        let (tx, handle) = Early::spawn(move || Some(e.clone()), 16_000, None);
        for block in pcm.chunks(1600) {
            tx.send(block.to_vec()).unwrap();
        }
        drop(tx);
        let early = handle.join().unwrap();
        assert!(early.samples() >= 20 * 16_000, "schon während der Aufnahme erkannt: {}", early.samples());
        let tail = Arc::new(Count(Mutex::new(0)));
        let rest = Continued::new(tail.clone(), Some(early));
        assert_eq!(rest.transcribe(&crate::wav::to_f32(&pcm), 16_000).unwrap(), whole);
        assert!(*tail.0.lock().unwrap() <= 15 * 16_000, "nach dem Loslassen nur der Rest: {}", tail.0.lock().unwrap());
    }

    #[test]
    fn without_a_loaded_engine_nothing_is_lost() {
        let (tx, handle) = Early::spawn(|| None, 16_000, None);
        tx.send(vec![0; 40 * 16_000]).unwrap();
        drop(tx);
        let early = handle.join().unwrap();
        assert_eq!(early.samples(), 0);
        let c = Continued::new(Arc::new(Count(Mutex::new(0))), Some(early));
        let whole = transcribe_long(&Count(Mutex::new(0)), &vec![0.0; 25 * 16_000], 16_000).unwrap();
        assert_eq!(c.transcribe(&vec![0.0; 25 * 16_000], 16_000).unwrap(), whole);
    }

    #[test]
    fn backlog_keeps_the_exact_limit_and_falls_back_to_disk_above_it() {
        let rate = 1_000;
        let limit = MAX_UNDECODED_SECONDS * rate as usize;
        for overflow in [false, true] {
            let (tx, handle) = Early::spawn(|| None, rate, None);
            tx.send(vec![i16::MIN; limit]).unwrap();
            if overflow {
                tx.send(vec![42]).unwrap();
                tx.send(vec![0; 100]).unwrap();
            }
            drop(tx);
            let early = handle.join().unwrap();
            assert!(!early.hung());
            if !overflow {
                assert_eq!(early.total_samples(), Some(limit));
                assert!(early.tail().unwrap().iter().all(|&v| v == -1.0));
            } else {
                assert_eq!(early.total_samples(), None);
                assert_eq!(early.tail(), None);
            }
        }
    }

    struct Hang;
    impl AsrEngine for Hang {
        fn name(&self) -> String {
            "hängt".into()
        }
        fn transcribe(&self, _: &[f32], _: u32) -> Result<String, AsrError> {
            std::thread::sleep(Duration::from_secs(30));
            Ok("zu spät".into())
        }
    }

    #[test]
    fn watchdog_gives_up_in_time_and_flags_the_engine() {
        let _serial = serial();
        let w = Watchdog::new(Arc::new(Hang), Duration::from_millis(200));
        let t = Instant::now();
        let err = w.transcribe(&vec![0.0; 1600], 16_000).unwrap_err();
        assert!(t.elapsed() < Duration::from_secs(2), "{:?}", t.elapsed());
        assert!(matches!(err, AsrError::Hung(_)) && err.to_string().contains("hing"), "{err}");
        assert!(w.hung());
        let t = Instant::now();
        assert!(matches!(w.transcribe(&vec![0.0; 1600], 16_000), Err(AsrError::Hung(_))), "kein zweiter Thread in dieselbe Engine");
        assert!(t.elapsed() < Duration::from_millis(50));
        let ok = Watchdog::new(Arc::new(Count(Mutex::new(0))), Duration::from_millis(200));
        assert_eq!(ok.transcribe(&vec![0.0; 32_000], 16_000).unwrap(), "w2");
        assert!(!ok.hung());
        assert_eq!(decode_limit(Duration::from_secs(120), 20 * 60 * 16_000, 16_000), Duration::from_secs(120 + 2400));
    }

    #[test]
    fn watchdog_leaves_the_second_pass_to_the_caller_when_told() {
        let tone = |level: f32, samples: usize| (0..samples).map(move |i| if i % 2 == 0 { level } else { -level });
        let clip: Vec<f32> = tone(0.1, 48_000).chain(tone(0.0, 9_600)).chain(tone(0.1, 48_000)).collect();
        for (own, passes) in [(true, 2), (false, 1)] {
            let engine = Arc::new(Count(Mutex::new(0)));
            let dog = Watchdog::new(engine.clone(), Duration::from_secs(5));
            let dog = if own { dog } else { dog.without_second_pass() };
            dog.transcribe(&clip, 16_000).unwrap();
            assert_eq!(*engine.0.lock().unwrap(), passes * clip.len(), "eigener zweiter Lauf: {own}");
        }
    }

    #[test]
    fn watchdog_survives_a_panicking_engine() {
        struct Boom;
        impl AsrEngine for Boom {
            fn name(&self) -> String {
                "boom".into()
            }
            fn transcribe(&self, _: &[f32], _: u32) -> Result<String, AsrError> {
                panic!("native Bibliothek")
            }
        }
        let w = Watchdog::new(Arc::new(Boom), Duration::from_secs(5));
        assert!(w.transcribe(&[0.0; 10], 16_000).unwrap_err().to_string().contains("abgestürzt"));
    }

    /// Zählt gleichzeitige Erkennungen und die längste Stücklänge
    struct Busy {
        now: AtomicUsize,
        max_parallel: AtomicUsize,
        longest: AtomicUsize,
        took: Duration,
    }
    impl Busy {
        fn new(took: Duration) -> Arc<Self> {
            Arc::new(Self { now: AtomicUsize::new(0), max_parallel: AtomicUsize::new(0), longest: AtomicUsize::new(0), took })
        }
    }
    impl AsrEngine for Busy {
        fn name(&self) -> String {
            "busy".into()
        }
        fn transcribe(&self, s: &[f32], _: u32) -> Result<String, AsrError> {
            let n = self.now.fetch_add(1, Ordering::SeqCst) + 1;
            self.max_parallel.fetch_max(n, Ordering::SeqCst);
            self.longest.fetch_max(s.len(), Ordering::SeqCst);
            std::thread::sleep(self.took);
            self.now.fetch_sub(1, Ordering::SeqCst);
            Ok(format!("w{}", s.len() / 16_000))
        }
        fn max_segment_seconds(&self) -> Option<f32> {
            Some(10.0)
        }
    }

    #[test]
    fn watchdog_around_the_inner_engine_copies_one_piece_and_limits_each_piece() {
        let busy = Busy::new(Duration::ZERO);
        let guarded: SharedEngine = Arc::new(Watchdog::new(busy.clone(), Duration::from_secs(5)));
        let pcm = vec![0.1f32; 95 * 16_000];
        let text = Continued::new(guarded, None).transcribe(&pcm, 16_000).unwrap();
        assert_eq!(text, transcribe_long(&*Busy::new(Duration::ZERO), &pcm, 16_000).unwrap());
        assert!(busy.longest.load(Ordering::SeqCst) <= 10 * 16_000 + 1, "je Stück höchstens die Segmentlänge: {}", busy.longest.load(Ordering::SeqCst));
    }

    #[test]
    fn a_hung_early_piece_is_reported_and_never_asked_twice() {
        let _serial = serial();
        let before = stuck_decoders();
        let hang: SharedEngine = Arc::new(Watchdog::new(Arc::new(HangSegments), Duration::from_millis(100)));
        let (tx, handle) = Early::spawn(move || Some(hang.clone()), 16_000, None);
        tx.send(vec![1000; 12 * 16_000]).unwrap();
        drop(tx);
        let early = handle.join().unwrap();
        assert!(early.hung(), "Zeitgrenze im Vorab-Durchgang");
        assert!(stuck_decoders() > before, "der hängende Thread ist gezählt");
        let tail = Busy::new(Duration::ZERO);
        let err = Continued::new(tail.clone(), Some(early)).transcribe(&vec![0.0; 12 * 16_000], 16_000).unwrap_err();
        assert!(matches!(err, AsrError::Hung(_)), "{err}");
        assert_eq!(tail.longest.load(Ordering::SeqCst), 0, "nach dem Hänger keine zweite Erkennung");
    }

    #[test]
    fn pause_commit_decodes_finished_phrase_during_thinking_pause_and_keeps_margin() {
        let rate = 16_000usize;
        // 4 s Sprache (Amplitude 4000 → RMS ~0,086) + 1,5 s Stille + 3 s Sprache
        let speech_block = |secs: usize| -> Vec<i16> {
            (0..secs * rate).map(|i| ((i as f32 * 0.15).sin() * 4000.0) as i16).collect()
        };
        let silence_block = |secs_tenths: usize| -> Vec<i16> { vec![0i16; secs_tenths * (rate / 10)] };

        let mut pcm = Vec::new();
        pcm.extend(speech_block(4));
        pcm.extend(silence_block(15)); // 1,5 s Denkpause
        pcm.extend(speech_block(3));

        let engine: SharedEngine = Arc::new(Count(Mutex::new(0)));
        let e = engine.clone();
        let (tx, handle) = Early::spawn(move || Some(e.clone()), rate as u32, None);
        for block in pcm.chunks(1600) {
            tx.send(block.to_vec()).unwrap();
        }
        drop(tx);
        let early = handle.join().unwrap();
        assert_eq!(early.committed_chunks(), 1, "erster Satz wurde in der Denkpause vorab erkannt");
        // Schnitt liegt bei 4,0 s + 0,4 s Sicherheitsrand = 4,4 s
        assert_eq!(early.samples(), 44 * (rate / 10));
        assert_eq!(early.total_samples(), Some(pcm.len()));

        let tail_engine = Arc::new(Count(Mutex::new(0)));
        let cont = Continued::new(tail_engine.clone(), Some(early));
        let text = cont.transcribe_in_memory(pcm.len() as u64, rate as u32).unwrap().unwrap();
        assert!(text.contains("w4"), "vorab erkanntes Stück fehlt: {text}");
        let tail_decoded = *tail_engine.0.lock().unwrap();
        assert_eq!(tail_decoded, pcm.len() - 44 * (rate / 10), "nach dem Loslassen nur der Rest hinter der Pause");
    }

    #[test]
    fn provably_silent_rest_after_pause_commit_is_not_sent_to_onnx_again() {
        let rate = 16_000usize;
        let mut pcm: Vec<i16> = (0..4 * rate).map(|i| ((i as f32 * 0.15).sin() * 4000.0) as i16).collect();
        pcm.extend(vec![0i16; 22 * (rate / 10)]); // 2,2 s reine Stille nach dem Satz
        let early_engine = Arc::new(Count(Mutex::new(0)));
        let e: SharedEngine = early_engine.clone();
        let (tx, handle) = Early::spawn(move || Some(e.clone()), rate as u32, None);
        for block in pcm.chunks(1600) {
            tx.send(block.to_vec()).unwrap();
        }
        drop(tx);
        let early = handle.join().unwrap();
        assert_eq!(early.committed_chunks(), 1);
        assert_eq!(early.samples(), 44 * (rate / 10), "Schnitt 4,4 s inklusive Sicherheitsrand");
        assert_eq!(early.total_samples(), Some(pcm.len()));
        let tail_engine = Arc::new(Count(Mutex::new(0)));
        let cont = Continued::new(tail_engine.clone(), Some(early));
        assert_eq!(cont.transcribe_in_memory(pcm.len() as u64, rate as u32).unwrap().unwrap(), "w4");
        assert_eq!(*tail_engine.0.lock().unwrap(), 0, "nachweislich stiller Rest geht nicht erneut durch ONNX");
    }

    #[test]
    fn pause_commit_ignores_continuous_speech_short_gaps_and_leading_silence() {
        let rate = 16_000usize;
        let speech = |secs_tenths: usize| -> Vec<f32> {
            (0..secs_tenths * (rate / 10)).map(|i| (i as f32 * 0.15).sin() * 0.15).collect()
        };
        // 1) 8 s durchgehende Sprache ohne Pause: kein Schnitt
        assert_eq!(find_pause_commit_cut(&speech(80), rate as u32), None);
        // 2) Kurze Wortpause (0,6 s < 1,2 s): kein Schnitt
        let mut short_gap = speech(40);
        short_gap.extend(vec![0.0f32; 6 * (rate / 10)]);
        assert_eq!(find_pause_commit_cut(&short_gap, rate as u32), None);
        // 3) Reine Stille (6 s) ohne Sprache davor: kein Schnitt
        assert_eq!(find_pause_commit_cut(&vec![0.0f32; 60 * (rate / 10)], rate as u32), None);
        // 4) Kurze Sprache (< 2,5 s) + 1,5 s Stille: noch kein Schnitt
        let mut too_short = speech(20);
        too_short.extend(vec![0.0f32; 15 * (rate / 10)]);
        assert_eq!(find_pause_commit_cut(&too_short, rate as u32), None);
    }

    #[test]
    fn in_memory_delivery_falls_back_on_sample_mismatch() {
        let pcm = vec![1000i16; 3 * 16_000];
        let engine: SharedEngine = Arc::new(Count(Mutex::new(0)));
        let e = engine.clone();
        let (tx, handle) = Early::spawn(move || Some(e.clone()), 16_000, None);
        tx.send(pcm.clone()).unwrap();
        drop(tx);
        let early = handle.join().unwrap();
        let cont = Continued::new(Arc::new(Count(Mutex::new(0))), Some(early));
        assert!(cont.transcribe_in_memory(999, 16_000).is_none(), "abweichende Länge fällt auf WAV zurück");
        assert_eq!(cont.transcribe_in_memory(pcm.len() as u64, 16_000).unwrap().unwrap(), "w3");
    }

    struct HangSegments;
    impl AsrEngine for HangSegments {
        fn name(&self) -> String {
            "hängt".into()
        }
        fn transcribe(&self, _: &[f32], _: u32) -> Result<String, AsrError> {
            std::thread::sleep(Duration::from_secs(3));
            Ok("zu spät".into())
        }
        fn max_segment_seconds(&self) -> Option<f32> {
            Some(1.0) // Grenze je Stück: 0,1 s plus doppelte Länge, also gut 2 s
        }
    }

    /// Tests, die hängende Threads erzeugen, nacheinander: `stuck_decoders` zählt für den ganzen Prozess
    fn serial() -> MutexGuard<'static, ()> {
        static SERIAL: Mutex<()> = Mutex::new(());
        SERIAL.lock().unwrap_or_else(|p| p.into_inner())
    }

    #[test]
    fn stuck_threads_are_released_when_they_finally_finish() {
        struct Slow;
        impl AsrEngine for Slow {
            fn name(&self) -> String {
                "langsam".into()
            }
            fn transcribe(&self, _: &[f32], _: u32) -> Result<String, AsrError> {
                std::thread::sleep(Duration::from_millis(400));
                Ok("x".into())
            }
        }
        let _serial = serial();
        let w = Watchdog::new(Arc::new(Slow), Duration::from_millis(50));
        let before = stuck_decoders();
        assert!(matches!(w.transcribe(&[0.0; 160], 16_000), Err(AsrError::Hung(_))));
        assert!(stuck_decoders() > before);
        let t = Instant::now();
        while stuck_decoders() > before && t.elapsed() < Duration::from_secs(3) {
            std::thread::sleep(Duration::from_millis(20));
        }
        assert!(stuck_decoders() <= before, "fertig gewordener Thread zählt nicht mehr");
    }

    #[test]
    fn deliver_and_early_never_decode_at_the_same_time_and_deliver_goes_first() {
        let busy = Busy::new(Duration::from_millis(60));
        let gate = Arc::new(DecodeGate::default());
        // die nächste Aufnahme läuft schon und erkennt vorab, während die vorige zugestellt wird
        let e: SharedEngine = busy.clone();
        let (tx, handle) = Early::spawn(move || Some(e.clone()), 16_000, Some(gate.clone()));
        let (deliver_gate, deliver_engine) = (gate.clone(), busy.clone());
        let deliver = std::thread::spawn(move || {
            for _ in 0..3 {
                Gated::new(&*deliver_engine, &deliver_gate).transcribe(&vec![0.0; 25 * 16_000], 16_000).unwrap();
            }
        });
        for block in vec![500i16; 30 * 16_000].chunks(1600) {
            tx.send(block.to_vec()).unwrap();
            std::thread::sleep(Duration::from_millis(2));
        }
        deliver.join().unwrap();
        for block in vec![500i16; 30 * 16_000].chunks(1600) {
            tx.send(block.to_vec()).unwrap();
        }
        drop(tx);
        let early = handle.join().unwrap();
        assert_eq!(busy.max_parallel.load(Ordering::SeqCst), 1, "2-Kern-Rechner: nie zwei Erkennungen zugleich");
        assert!(early.samples() > 0, "die Vorab-Erkennung kam zwischen den Zustellungen trotzdem voran");

        // solange die Zustellung hält, wartet die Vorab-Erkennung (sammelt nur)
        let held = gate.hold();
        let e: SharedEngine = Busy::new(Duration::ZERO);
        let (tx, handle) = Early::spawn(move || Some(e.clone()), 16_000, Some(gate.clone()));
        tx.send(vec![500; 25 * 16_000]).unwrap();
        drop(tx);
        assert_eq!(handle.join().unwrap().samples(), 0);
        drop(held);
    }

    fn spec_speech(ms: usize) -> Vec<i16> {
        let rate = 16_000usize;
        (0..ms * rate / 1000).map(|i| ((i as f32 * 0.15).sin() * 4000.0) as i16).collect()
    }

    fn spec_silence(ms: usize) -> Vec<i16> {
        vec![0i16; ms * 16_000 / 1000]
    }

    fn feed_10ms(pcm: &[i16], tx: &Sender<Vec<i16>>) {
        for block in pcm.chunks(160) {
            tx.send(block.to_vec()).unwrap();
        }
    }

    #[test]
    fn speculative_pause_hit_delivers_without_second_decode() {
        let mut pcm = spec_speech(3000);
        pcm.extend(spec_silence(200)); // Spekulation bei 120 ms Pause, danach 80 ms Stille bis zum Loslassen
        let spec_engine = Arc::new(Count(Mutex::new(0)));
        let e = spec_engine.clone();
        let (tx, handle) = Early::spawn(move || Some(e.clone()), 16_000, None);
        feed_10ms(&pcm, &tx);
        drop(tx);
        let early = handle.join().unwrap();
        assert_eq!(early.samples(), 0, "nichts fest zugestellt, der restliche Puffer ist ein Treffer");
        assert_eq!(early.total_samples(), Some(pcm.len()));
        let spec_samples = *spec_engine.0.lock().unwrap();
        assert_eq!(spec_samples, 3_120 * 16, "genau ein spekulativer Lauf über den Restpuffer bei 120 ms Pause");

        let tail_engine = Arc::new(Count(Mutex::new(0)));
        let cont = Continued::new(tail_engine.clone(), Some(early));
        let text = cont.transcribe_in_memory(pcm.len() as u64, 16_000).unwrap().unwrap();
        assert_eq!(text, "w3");
        assert_eq!(*tail_engine.0.lock().unwrap(), 0, "Loslassen nach reiner Stille: kein zweiter Decode");
    }

    #[test]
    fn speculative_hit_survives_400ms_silence_in_100ms_blocks() {
        // Windows liefert 100-ms-Blöcke: nach 3,0 s Sprache + 200 ms Stille wird spekuliert, danach folgen weitere
        // 200 ms reine Stille (insgesamt 400 ms). Der Treffer muss ohne zweiten Decode gültig bleiben.
        let mut pcm = spec_speech(3000);
        pcm.extend(spec_silence(400));
        let spec_engine = Arc::new(Count(Mutex::new(0)));
        let e = spec_engine.clone();
        let (tx, handle) = Early::spawn(move || Some(e.clone()), 16_000, None);
        for block in pcm.chunks(1600) {
            tx.send(block.to_vec()).unwrap();
        }
        drop(tx);
        let early = handle.join().unwrap();
        assert_eq!(early.samples(), 0, "nichts fest zugestellt, der Rest ist ein Treffer");
        assert_eq!(early.total_samples(), Some(pcm.len()));
        assert_eq!(
            *spec_engine.0.lock().unwrap(),
            3_200 * 16,
            "genau ein spekulativer Lauf nach der 200-ms-Pause im 100-ms-Blocktakt"
        );

        let tail_engine = Arc::new(Count(Mutex::new(0)));
        let cont = Continued::new(tail_engine.clone(), Some(early));
        let text = cont.transcribe_in_memory(pcm.len() as u64, 16_000).unwrap().unwrap();
        assert_eq!(text, "w3");
        assert_eq!(
            *tail_engine.0.lock().unwrap(),
            0,
            "400 ms bestätigte Stille: kein zweiter Decode beim Loslassen"
        );
    }

    #[test]
    fn speech_after_speculation_is_decoded_again_from_the_tail() {
        let mut pcm = spec_speech(3000);
        pcm.extend(spec_silence(200)); // hier spekuliert Early
        pcm.extend(spec_speech(1000)); // danach neue Sprache, kein Pausen-Treffer mehr
        let spec_engine = Arc::new(Count(Mutex::new(0)));
        let e = spec_engine.clone();
        let (tx, handle) = Early::spawn(move || Some(e.clone()), 16_000, None);
        feed_10ms(&pcm, &tx);
        drop(tx);
        let early = handle.join().unwrap();
        assert_eq!(early.total_samples(), Some(pcm.len()));

        let tail_engine = Arc::new(Count(Mutex::new(0)));
        let cont = Continued::new(tail_engine.clone(), Some(early));
        let text = cont.transcribe_in_memory(pcm.len() as u64, 16_000).unwrap().unwrap();
        assert_eq!(text, "w4");
        assert_eq!(*tail_engine.0.lock().unwrap(), pcm.len(), "stale Spekulation wird verworfen, Rest sauber neu erkannt");
    }

    #[test]
    fn decode_gate_blocks_speculation_but_never_waits_for_it() {
        let mut pcm = spec_speech(3000);
        pcm.extend(spec_silence(200));
        let gate = Arc::new(DecodeGate::default());
        let held = gate.hold();
        let spec_engine = Arc::new(Count(Mutex::new(0)));
        let e = spec_engine.clone();
        let (tx, handle) = Early::spawn(move || Some(e.clone()), 16_000, Some(gate.clone()));
        feed_10ms(&pcm, &tx);
        drop(tx);
        // join muss trotz gehaltenem Tor sofort zurückkommen: try_hold wartet nie
        let early = handle.join().unwrap();
        assert_eq!(*spec_engine.0.lock().unwrap(), 0, "keine Erkennung, solange die Zustellung das Tor hält");
        assert_eq!(early.total_samples(), Some(pcm.len()));
        drop(held);

        let tail_engine = Arc::new(Count(Mutex::new(0)));
        let cont = Continued::new(tail_engine.clone(), Some(early));
        let text = cont.transcribe(&crate::wav::to_f32(&pcm), 16_000).unwrap();
        assert_eq!(text, "w3");
        assert_eq!(*tail_engine.0.lock().unwrap(), pcm.len(), "nach dem Loslassen wird der volle Puffer erkannt");
    }

    /// Engine wie Cohere: offline `max_segment_seconds` bleibt `None` (eigene Stückelung), streaming nennt `Some(30 s)`.
    struct StreamOnly {
        calls: Mutex<Vec<usize>>,
    }

    impl StreamOnly {
        fn new() -> Self {
            Self { calls: Mutex::new(Vec::new()) }
        }
    }

    impl AsrEngine for StreamOnly {
        fn name(&self) -> String {
            "stream-only".into()
        }
        fn transcribe(&self, samples: &[f32], _: u32) -> Result<String, AsrError> {
            self.calls.lock().unwrap().push(samples.len());
            Ok(format!("p{}", samples.len() / 16_000))
        }
        fn max_segment_seconds(&self) -> Option<f32> {
            None
        }
        fn stream_segment_seconds(&self) -> Option<f32> {
            Some(30.0)
        }
    }

    #[test]
    fn stream_only_engine_commits_pauses_even_though_offline_max_is_none() {
        let rate = 16_000usize;
        let speech_block = |secs: usize| -> Vec<i16> {
            (0..secs * rate).map(|i| ((i as f32 * 0.15).sin() * 4000.0) as i16).collect()
        };
        let silence_block = |secs_tenths: usize| -> Vec<i16> { vec![0i16; secs_tenths * (rate / 10)] };

        let mut pcm = Vec::new();
        pcm.extend(speech_block(4));
        pcm.extend(silence_block(15));
        pcm.extend(speech_block(3));

        let engine: SharedEngine = Arc::new(StreamOnly::new());
        let e = engine.clone();
        let (tx, handle) = Early::spawn(move || Some(e.clone()), rate as u32, None);
        for block in pcm.chunks(1600) {
            tx.send(block.to_vec()).unwrap();
        }
        drop(tx);
        let early = handle.join().unwrap();
        assert_eq!(early.committed_chunks(), 1, "Pause-Commit mit max_segment_seconds() == None");
        assert_eq!(early.samples(), 44 * (rate / 10));
        assert_eq!(early.total_samples(), Some(pcm.len()));

        let tail_engine = Arc::new(StreamOnly::new());
        let cont = Continued::new(tail_engine.clone(), Some(early));
        let text = cont.transcribe_in_memory(pcm.len() as u64, rate as u32).unwrap().unwrap();
        assert!(text.contains("p4"), "{text}");
        let tail_calls = tail_engine.calls.lock().unwrap().clone();
        assert_eq!(tail_calls, vec![pcm.len() - 44 * (rate / 10)], "nach dem Loslassen nur der Rest");
    }

    #[test]
    fn stream_only_engine_commits_during_a_60s_monologue_through_watchdog() {
        let rate = 16_000usize;
        let pcm: Vec<i16> = (0..60 * rate).map(|i| ((i as f32 * 0.15).sin() * 4000.0) as i16).collect();
        let tracker = Arc::new(StreamOnly::new());
        let inner: SharedEngine = tracker.clone();
        let guarded: SharedEngine = Arc::new(Watchdog::new(inner, Duration::from_secs(10)));
        let e = guarded.clone();
        let (tx, handle) = Early::spawn(move || Some(e.clone()), rate as u32, None);
        for block in pcm.chunks(1600) {
            tx.send(block.to_vec()).unwrap();
        }
        drop(tx);
        let early = handle.join().unwrap();
        assert!(early.committed_chunks() >= 1, "durchgehender 60-s-Monolog wird während der Aufnahme gestückelt");
        assert!(early.samples() >= 29 * rate, "schon während des Sprechens erkannt: {}", early.samples());
        let tail = early.tail().expect("lückenlos").to_vec();
        assert!(tail.len() <= 30 * rate + 1, "Rest nach dem Loslassen höchstens ein Segment: {}", tail.len());
        assert_eq!(early.samples() + tail.len(), pcm.len());
        let calls = tracker.calls.lock().unwrap().clone();
        assert!(!calls.is_empty());
        assert!(calls.iter().all(|&n| n <= 30 * rate), "kein Stück über der Streaming-Grenze: {calls:?}");

        let tail_engine = Arc::new(StreamOnly::new());
        let cont = Continued::new(tail_engine.clone(), Some(early));
        let text = cont.transcribe_in_memory(pcm.len() as u64, rate as u32).unwrap().unwrap();
        assert!(!text.is_empty());
        let rest_calls = tail_engine.calls.lock().unwrap().clone();
        assert_eq!(rest_calls, vec![tail.len()], "Loslassen erkennt nur noch den kurzen Rest");
        assert!(rest_calls[0] <= 30 * rate + 1);
    }

    fn assert_speech_parity(activity: &mut SpeechActivity, open: &[f32], rate: u32) {
        let reference = SpeechFrames::analyze(open, rate);
        assert_eq!(activity.rms.len(), reference.rms.len(), "Rahmenanzahl");
        for (a, b) in activity.rms.iter().zip(&reference.rms) {
            assert_eq!(a.to_bits(), b.to_bits(), "RMS-Rahmen");
        }
        assert_eq!(activity.threshold().to_bits(), reference.threshold.to_bits(), "Schwelle");
        assert_eq!(activity.speech_frames(), reference.speech_frames(), "Sprachrahmen");
        assert_eq!(activity.trailing_silence_frames(), reference.trailing_silence_frames(), "Stille am Ende");
        assert_eq!(activity.speculate(), reference.speculate(), "Spekulationsentscheidung");
    }

    #[test]
    fn incremental_speech_activity_matches_full_scan_across_blocks_and_drains() {
        let rate = 16_000usize;
        let frame = rate / 100;
        let total = rate * 9;
        let signal: Vec<f32> = (0..total)
            .map(|k| {
                let t = k as f32 / rate as f32;
                let amp = if (1.0..2.5).contains(&t) || (4.2..6.3).contains(&t) { 0.15 } else { 0.0005 };
                (k as f32 * 0.15).sin() * amp + (k as f32 * 0.7).sin() * 0.0002
            })
            .collect();
        let schedule = [160usize, 37, 1600, 13, 100, 4800];
        let mut open: Vec<f32> = Vec::new();
        let mut activity = SpeechActivity::new(rate as u32);
        let mut pos = 0usize;
        let mut step = 0usize;
        while pos < signal.len() {
            let n = schedule[step % schedule.len()].min(signal.len() - pos);
            open.extend_from_slice(&signal[pos..pos + n]);
            activity.push(&signal[pos..pos + n]);
            pos += n;
            assert_speech_parity(&mut activity, &open, rate as u32);

            if step == 5 && open.len() > rate {
                let cut = rate; // 10-ms-aligned drain
                open.drain(..cut);
                activity.drain_frames(cut, &open);
                assert_speech_parity(&mut activity, &open, rate as u32);
            }
            if step == 11 && open.len() > rate + frame {
                // bewusst nicht 10-ms-aligned: der Akkumulator baut exakt aus dem Rest neu auf
                let cut = rate / 2 + frame / 2 + 1;
                open.drain(..cut);
                activity.drain_frames(cut, &open);
                assert_speech_parity(&mut activity, &open, rate as u32);
            }
            step += 1;
        }

        // sehr lautes Dauersignal: Grundrauschen wird auf SPEC_FLOOR_CAP_RMS begrenzt
        let loud = vec![0.5f32; 3 * rate];
        let mut loud_activity = SpeechActivity::new(rate as u32);
        loud_activity.push(&loud);
        let mut loud_open = loud;
        assert_speech_parity(&mut loud_activity, &loud_open, rate as u32);
        loud_open.drain(..rate);
        loud_activity.drain_frames(rate, &loud_open);
        assert_speech_parity(&mut loud_activity, &loud_open, rate as u32);
    }

    #[test]
    fn quiet_sentence_ending_after_speculation_is_not_cut_off() {
        struct ByLen(Mutex<Vec<usize>>);
        impl AsrEngine for ByLen {
            fn name(&self) -> String {
                "bylen".into()
            }
            fn transcribe(&self, samples: &[f32], _: u32) -> Result<String, AsrError> {
                self.0.lock().unwrap().push(samples.len());
                Ok(format!("len={}", samples.len()))
            }
            fn max_segment_seconds(&self) -> Option<f32> {
                Some(30.0)
            }
        }
        let mut pcm = spec_speech(1000); // 1 s laut
        pcm.extend(vec![0i16; 200]); // 200 ms Pause -> Spekulation bei 1,12 s
        // leises Satzende (~0,0065 RMS): unter der Spekulationsschwelle, aber nicht Stille
        let quiet: Vec<i16> = (0..1600).map(|i| ((i as f32 * 0.15).sin() * 300.0) as i16).collect();
        pcm.extend(quiet);
        let spec_engine: SharedEngine = Arc::new(ByLen(Mutex::new(Vec::new())));
        let e = spec_engine.clone();
        let (tx, handle) = Early::spawn(move || Some(e.clone()), 16_000, None);
        feed_10ms(&pcm, &tx);
        drop(tx);
        let early = handle.join().unwrap();
        let tail_engine = Arc::new(ByLen(Mutex::new(Vec::new())));
        let cont = Continued::new(tail_engine.clone(), Some(early));
        let text = cont.transcribe_in_memory(pcm.len() as u64, 16_000).unwrap().unwrap();
        assert_eq!(text, format!("len={}", pcm.len()), "leises Satzende bleibt im finalen Text erhalten");
        assert!(!tail_engine.0.lock().unwrap().is_empty(), "leises Satzende wird nach dem Loslassen wirklich erkannt");
    }

    struct Counting {
        calls: AtomicUsize,
        block_first: bool,
        gate: (Mutex<(bool, bool)>, std::sync::Condvar),
    }

    impl Counting {
        fn new() -> Arc<Self> {
            Arc::new(Self { calls: AtomicUsize::new(0), block_first: false, gate: (Mutex::new((false, false)), std::sync::Condvar::new()) })
        }
        fn waiting() -> Arc<Self> {
            Arc::new(Self { calls: AtomicUsize::new(0), block_first: true, gate: (Mutex::new((false, false)), std::sync::Condvar::new()) })
        }
        fn wait_started(&self) {
            let (lock, cv) = &self.gate;
            let mut g = lock.lock().unwrap();
            while !g.0 {
                g = cv.wait(g).unwrap();
            }
        }
        fn release(&self) {
            let (lock, cv) = &self.gate;
            let mut g = lock.lock().unwrap();
            g.1 = true;
            cv.notify_all();
        }
    }

    impl AsrEngine for Counting {
        fn name(&self) -> String {
            "counting".into()
        }
        fn transcribe(&self, samples: &[f32], _: u32) -> Result<String, AsrError> {
            let n = self.calls.fetch_add(1, Ordering::SeqCst);
            if self.block_first && n == 0 {
                let (lock, cv) = &self.gate;
                let mut g = lock.lock().unwrap();
                g.0 = true;
                cv.notify_all();
                while !g.1 {
                    g = cv.wait(g).unwrap();
                }
            }
            Ok(format!("s{}", samples.len() / 16_000))
        }
    }

    #[test]
    fn one_second_speech_and_five_seconds_silence_is_decoded_once() {
        let mut pcm = spec_speech(1000);
        pcm.extend(spec_silence(5000));
        let engine = Counting::new(); // 10-ms-Blöcke, aber kein blockierender Gate-Eingriff nötig
        let e: SharedEngine = engine.clone();
        let (tx, handle) = Early::spawn(move || Some(e.clone()), 16_000, None);
        feed_10ms(&pcm, &tx);
        drop(tx);
        let early = handle.join().unwrap();
        assert_eq!(engine.calls.load(Ordering::SeqCst), 1, "Denkpause rechnet den Satz nicht 11×");
        let tail_engine = Arc::new(Count(Mutex::new(0)));
        let cont = Continued::new(tail_engine.clone(), Some(early));
        assert_eq!(cont.transcribe_in_memory(pcm.len() as u64, 16_000).unwrap().unwrap(), "s1");
        assert_eq!(*tail_engine.0.lock().unwrap(), 0);
    }

    #[test]
    fn finishing_signal_prevents_new_speculation_and_keeps_every_sample() {
        let engine = Counting::waiting();
        // Der erste Lauf blockiert, bis wir `finishing` gesetzt und alle restlichen 20 Paare geschickt haben.
        let e: SharedEngine = engine.clone();
        let finishing = Arc::new(AtomicBool::new(false));
        let (tx, handle) = Early::spawn_with_finish(move || Some(e.clone()), 16_000, None, finishing.clone());
        let first: Vec<i16> = spec_speech(800).into_iter().chain(spec_silence(200)).collect();
        for block in first.chunks(1600) {
            tx.send(block.to_vec()).unwrap();
        }
        engine.wait_started();
        let mut rest = Vec::new();
        for _ in 0..19 {
            rest.extend(spec_speech(800));
            rest.extend(spec_silence(200));
        }
        for block in rest.chunks(1600) {
            tx.send(block.to_vec()).unwrap();
        }
        finishing.store(true, Ordering::SeqCst);
        engine.release();
        drop(tx);
        let early = handle.join().unwrap();
        assert_eq!(engine.calls.load(Ordering::SeqCst), 1, "nach finishing keine neuen Spekulationen");
        assert_eq!(early.total_samples(), Some(first.len() + rest.len()), "kein Audiosample verloren");
    }

    #[test]
    fn empty_speech_piece_is_retried_once_with_context_and_partial_text_is_marked() {
        use crate::asr::MockAsr;
        let speech = crate::wav::to_f32(&spec_speech(1500));
        let retry = MockAsr::scripted(vec![Ok("".into()), Ok("Hallo Kontext".into())]).with_max_segment(10.0);
        assert_eq!(transcribe_long(&retry, &speech, 16_000).unwrap(), "Hallo Kontext");
        assert_eq!(retry.calls().len(), 2, "genau eine Nacherkennung mit Kontext");

        let still_empty = MockAsr::scripted(vec![Ok("".into()), Ok("".into())]).with_max_segment(10.0);
        assert_eq!(transcribe_long(&still_empty, &speech, 16_000).unwrap(), "");
        assert_eq!(still_empty.calls().len(), 2, "kein endloser Wiederholungsversuch");

        let long = crate::wav::to_f32(&spec_speech(5000));
        let partial = MockAsr::scripted(vec![Ok("Teil".into()), Ok("".into()), Ok("".into())]).with_max_segment(2.0);
        let err = transcribe_long(&partial, &long, 16_000).unwrap_err();
        assert_eq!(err.partial_text(), Some("Teil"), "Teiltext bleibt erhalten und wird als unvollständig gekennzeichnet: {err}");
    }

    #[test]
    fn validated_tail_hit_goes_directly_before_the_decode_gate() {
        let mut pcm = spec_speech(3000);
        pcm.extend(spec_silence(200));
        let spec_engine: SharedEngine = Arc::new(Count(Mutex::new(0)));
        let e = spec_engine.clone();
        let (tx, handle) = Early::spawn(move || Some(e.clone()), 16_000, None);
        feed_10ms(&pcm, &tx);
        drop(tx);
        let early = handle.join().unwrap();
        let gate = Arc::new(DecodeGate::default());
        let held = gate.hold(); // Tor absichtlich belegt: der Direktweg darf nicht warten
        let tail = Arc::new(Count(Mutex::new(0)));
        let cont = Continued::new(tail.clone(), Some(early));
        let gated = Gated::new(&cont, &gate);
        assert_eq!(gated.transcribe_in_memory(pcm.len() as u64, 16_000).unwrap().unwrap(), "w3");
        assert_eq!(*tail.0.lock().unwrap(), 0, "vollständig validierter Treffer braucht keine Inferenz");
        drop(held);
    }

    #[test]
    fn incremental_pause_tracker_matches_full_pause_scan_across_blocks_and_drains() {
        let rate = 16_000usize;
        let frame = rate / 10;
        let mut open: Vec<f32> = Vec::new();
        let mut tracker = PauseTracker::new(rate as u32);
        let schedule = [160usize, 1600, 320, 1600, 80, 1600];
        let mut pos = 0usize;
        let mut step = 0usize;
        while pos < rate * 10 {
            let n = schedule[step % schedule.len()].min(rate * 10 - pos);
            let t = pos as f32 / rate as f32;
            let amp = if (1.0..2.0).contains(&t) || (5.0..7.0).contains(&t) { 0.15 } else { 0.0 };
            let block: Vec<f32> = (0..n).map(|j| ((pos + j) as f32 * 0.15).sin() * amp).collect();
            open.extend_from_slice(&block);
            tracker.push(&block);
            pos += n;
            assert_eq!(tracker.cut(open.len()), find_pause_commit_cut(&open, rate as u32), "step {step}");
            if step == 20 && open.len() > 4 * rate {
                let cut = (open.len() / frame) * frame;
                open.drain(..cut);
                tracker.drain(cut, &open);
                assert_eq!(tracker.cut(open.len()), find_pause_commit_cut(&open, rate as u32));
            }
            step += 1;
        }
    }
}
