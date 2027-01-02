//! Spracherkennung hinter einem Trait. Die Standard-Engine ist `SherpaOnnxEngine` (Parakeet TDT 0.6B v3 INT8, Feature
//! `sherpa`); wahlweise `CohereOnnxEngine` (Cohere Transcribe 2.0 Nano, Feature `cohere-onnx`, Auswahl in `select`).
//! `MockAsr` ersetzt beide in Tests, ohne native Bibliotheken.

#[cfg(feature = "cohere-onnx")]
mod cohere;
#[cfg(any(target_os = "linux", windows))]
mod idle;
mod mock;
mod outcome;
mod select;
#[cfg(feature = "sherpa")]
mod sherpa;
pub mod streaming;
mod threads;

#[cfg(feature = "cohere-onnx")]
pub use cohere::{probe_runtime, runtime_candidates, runtime_file_name, CohereOnnxConfig, CohereOnnxEngine};
pub use mock::MockAsr;
pub use outcome::{pause_cuts, wants_rerun, with_pause_rerun, AsrOutcome, AsrStatus, LanguageSelection, LANGUAGE_AUTO, RERUN_MIN_CHARS_PER_SECOND, RERUN_MIN_SECONDS};
#[cfg(any(target_os = "linux", windows))]
pub use select::load_service_engine;
#[cfg(not(any(target_os = "linux", windows)))]
pub use select::load_engine as load_service_engine;
pub use select::{
    cohere_complete, cohere_files, load_engine, CohereMode, EngineSpec, Loaded, COHERE_BUILT, COHERE_FILES, COHERE_LANGUAGES, COHERE_MODEL_NAME, ENGINE_BUILT,
    ENGINE_COHERE, ENGINE_PARAKEET,
};
pub use streaming::{stuck_decoders, Continued, DecodeGate, Early, Gated, SharedEngine, Watchdog};
pub use threads::{auto_threads, physical_cores_from_cpuinfo, resolve_threads, MAX_AUTO_THREADS};
#[cfg(feature = "sherpa")]
pub use sherpa::{SherpaConfig, SherpaOnnxEngine};

use std::path::{Path, PathBuf};

/// Unter 0,1 s bei 16 kHz erkennt keine Engine etwas, und onnxruntime bricht bei so kurzem Audio mit `Ort::Exception` ab
/// (SIGABRT, kein Rust-Fehler): `transcribe` gibt dafür sofort leeren Text zurück.
pub const MIN_DECODE_SAMPLES: usize = 1600;

#[derive(Debug, thiserror::Error)]
pub enum AsrError {
    #[error("Modell fehlt oder unvollständig: {0}")]
    ModelMissing(String),
    #[error("Modell lädt nicht: {0}")]
    ModelLoad(String),
    #[error("Erkennung fehlgeschlagen: {0}")]
    Decode(String),
    #[error("Erkennung nicht verfügbar: {0}")]
    Unavailable(String),
    /// Die Erkennung hat ihre Zeitgrenze überschritten und läuft womöglich noch: die Engine gehört neu geladen
    #[error("Erkennung hängt: {0}")]
    Hung(String),
    /// Ein sprachhaltiger Abschnitt wurde abgeschnitten oder blieb trotz Nacherkennung leer: Audio und Teiltext bleiben gesichert
    #[error("Erkennung unvollständig: {reason}")]
    Incomplete { text: String, reason: String },
}

impl AsrError {
    /// Bereits erkannter Teiltext einer unvollständigen Erkennung (bleibt neben dem Audio erhalten)
    pub fn partial_text(&self) -> Option<&str> {
        match self {
            AsrError::Incomplete { text, .. } => Some(text),
            _ => None,
        }
    }
}

pub trait AsrEngine: Send + Sync {
    fn name(&self) -> String;

    /// Fordert das Modell bei Aufnahmebeginn an, ohne auf den Ladevorgang zu warten.
    fn prepare(&self) {}

    /// Ist das Modell im Speicher? Eine entladene Engine kann weiter Aufträge annehmen.
    fn model_loaded(&self) -> bool {
        true
    }

    /// Gewählte Diktiersprachen: welche Schrift im Ergebnis erlaubt ist (`AsrOutcome::judge`). Standard: keine Sperre.
    fn languages(&self) -> LanguageSelection {
        LanguageSelection::default()
    }

    /// Sprache ab der nächsten Erkennung (`auto` oder ein Code). Engines ohne Sprachwahl ignorieren das.
    fn use_language(&self, _language: &str) {}

    /// Mono-Samples in [-1, 1] erkennen. Gibt den rohen Text (ohne Nachbearbeitung) zurück.
    fn transcribe(&self, samples: &[f32], sample_rate: u32) -> Result<String, AsrError>;

    /// Längste Audiolänge in Sekunden, die die Engine auf einmal erkennen soll (None = unbegrenzt).
    /// Längere Aufnahmen schneidet `transcribe_long` stückweise, nichts wird still gekürzt.
    fn max_segment_seconds(&self) -> Option<f32> {
        None
    }

    /// Segmentlänge für die Vorab-Erkennung während der Aufnahme (`Early`). Standard ist die Offline-Grenze aus
    /// `max_segment_seconds`; Engines, die intern stückeln (Cohere), dürfen hier trotzdem eine Streaming-Grenze nennen,
    /// ohne den Offline-Pfad `transcribe_long` zu verändern. `None` heißt: keine Vorab-Segmentierung.
    fn stream_segment_seconds(&self) -> Option<f32> {
        self.max_segment_seconds()
    }

    /// Optionaler Direktweg ohne erneutes Einlesen der WAV-Datei von Platte: liefert `Some(result)`, wenn die Engine
    /// den kompletten noch unerkannten Rest der Aufnahme bereits im Speicher hält (`expected_samples` stimmt exakt).
    /// Die WAV-Datei liegt da bereits abgeschlossen auf der Platte; bei Abweichung liefert `None` den normalen Plattenweg.
    fn transcribe_in_memory(&self, _expected_samples: u64, _sample_rate: u32) -> Option<Result<String, AsrError>> {
        None
    }

    /// Kommt `transcribe_in_memory` mit exakt diesen Samples ohne weitere Inferenz aus? (z. B. validierter
    /// Spekulationstreffer). Zustellung darf dann am `DecodeGate` vorbeigehen.
    fn in_memory_is_ready(&self, _expected_samples: u64, _sample_rate: u32) -> bool {
        false
    }
}

/// Aufnahme beliebiger Länge erkennen: passt sie in ein Stück, ein Aufruf; sonst Stücke bis `max_segment_seconds`, geschnitten
/// an der leisesten 100-ms-Stelle der letzten fünf Sekunden vor der Grenze, Texte mit Leerzeichen verbunden.
/// Gemessen 29.11. (Parakeet v3, 10 Clips): 2-s-Suchfenster schnitt im 103-s-Clip mitten ins Wort (WER 9,4 %), 5 s = 5,7 %.
pub fn transcribe_long(asr: &dyn AsrEngine, samples: &[f32], sample_rate: u32) -> Result<String, AsrError> {
    let rate = sample_rate.max(1) as usize;
    let Some(max) = asr.max_segment_seconds() else {
        let first = asr.transcribe(samples, sample_rate)?;
        if !first.trim().is_empty() || !has_speech(samples, sample_rate) {
            return Ok(first);
        }
        // Sprachhaltig, aber leer: einmal mit demselben (vollständigen) Kontext nacherkennen.
        let retry = asr.transcribe(samples, sample_rate)?;
        return Ok(if retry.trim().is_empty() { String::new() } else { retry });
    };
    let max_len = ((max * rate as f32) as usize).max(rate);
    let window = rate / 10; // 100 ms
    let search = (5 * rate).min(max_len / 2);
    let mut parts: Vec<String> = Vec::new();
    let mut start = 0usize;
    while start < samples.len() {
        let remaining = samples.len() - start;
        let end = if remaining <= max_len { samples.len() } else { quietest_cut(samples, start + max_len - search, start + max_len, window) };
        let piece = &samples[start..end];
        let mut text = asr.transcribe(piece, sample_rate)?.trim().to_string();
        if text.is_empty() && has_speech(piece, sample_rate) {
            // Sprachhaltiger Abschnitt, aber das Modell lieferte keinen Text: einmal mit Kontext (bis zu 2 s davor,
            // innerhalb der Segmentgrenze) nach erkennen, statt das Stück still zu verwerfen.
            let context_room = max_len.saturating_sub(piece.len()).min(2 * rate);
            let ctx_start = start.saturating_sub(context_room);
            let retry = asr.transcribe(&samples[ctx_start..end], sample_rate)?.trim().to_string();
            if retry.is_empty() {
                let partial = parts.join(" ");
                if partial.is_empty() {
                    // Kein bereits erkannter Teiltext: der Aufrufer meldet „nichts erkannt“ und behält das Audio.
                    return Ok(String::new());
                }
                return Err(AsrError::Incomplete { text: partial, reason: "ein sprachhaltiger Abschnitt blieb leer".into() });
            }
            text = retry;
        }
        if !text.is_empty() {
            parts.push(text);
        }
        start = end;
    }
    Ok(parts.join(" "))
}

/// Enthält der Abschnitt überhaupt Sprache? (10-ms-Rahmen mit RMS über der Stille-Grenze; reine Stille bleibt erlaubt leer)
pub(crate) fn has_speech(samples: &[f32], sample_rate: u32) -> bool {
    let frame = ((sample_rate.max(1) as usize) * 10 / 1000).max(1);
    samples.chunks(frame).any(|chunk| {
        let sum: f32 = chunk.iter().map(|s| s * s).sum();
        (sum / chunk.len().max(1) as f32).sqrt() >= 0.004
    })
}

/// Schnittpunkt im Bereich [from, to): Anfang des leisesten 100-ms-Fensters
fn quietest_cut(samples: &[f32], from: usize, to: usize, window: usize) -> usize {
    let window = window.max(1);
    let mut best = (f32::MAX, to);
    let mut p = from;
    while p + window <= to {
        let energy: f32 = samples[p..p + window].iter().map(|s| s * s).sum();
        if energy <= best.0 { // Gleichstand: so spät wie möglich (lange Stücke)
            best = (energy, p + window / 2);
        }
        p += window / 2;
    }
    best.1.clamp(from.max(1), to)
}

/// Modelldateien von Parakeet TDT 0.6B v3 INT8 (sherpa-onnx, `nemo_transducer`)
pub const PARAKEET_FILES: [&str; 4] = ["encoder.int8.onnx", "decoder.int8.onnx", "joiner.int8.onnx", "tokens.txt"];
/// FP32-Export (`csukuangfj/sherpa-onnx-nemo-parakeet-tdt-0.6b-v3`): auf x86 ohne VNNI (Zen 2) schneller UND genauer als INT8
pub const PARAKEET_FP32_FILES: [&str; 5] = ["encoder.onnx", "encoder.weights", "decoder.onnx", "joiner.onnx", "tokens.txt"];
pub const PARAKEET_MODEL_NAME: &str = "parakeet-tdt-0.6b-v3-int8";
/// Rückfall, wenn niemand die Threads setzt (= physische Kerne des Ryzen 5 3600, Messung 29.11.: 6 > 8 > 12, SMT-Threads
/// bremsen). Die Dienste nehmen `resolve_threads` (Einstellung `num-threads`, 0 = physische Kerne).
pub const DEFAULT_NUM_THREADS: i32 = 6;

/// Welche Quantisierung im Modellordner liegt (FP32 gewinnt, wenn beide vollständig sind)
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ModelVariant {
    Int8,
    Fp32,
}

impl ModelVariant {
    pub fn files(self) -> &'static [&'static str] {
        match self {
            ModelVariant::Int8 => &PARAKEET_FILES,
            ModelVariant::Fp32 => &PARAKEET_FP32_FILES,
        }
    }
    pub fn as_str(self) -> &'static str {
        match self {
            ModelVariant::Int8 => "int8",
            ModelVariant::Fp32 => "fp32",
        }
    }
}

fn complete(dir: &Path, files: &[&str]) -> bool {
    files.iter().all(|f| dir.join(f).is_file())
}

pub fn model_variant(dir: &Path) -> Option<ModelVariant> {
    [ModelVariant::Fp32, ModelVariant::Int8].into_iter().find(|v| complete(dir, v.files()))
}

/// (Datei, vorhanden) für ein Modellverzeichnis: die vorhandene Variante, sonst die INT8-Liste (Standard-Download)
pub fn model_files(dir: &Path) -> Vec<(PathBuf, bool)> {
    let v = model_variant(dir).unwrap_or(ModelVariant::Int8);
    v.files().iter().map(|f| (dir.join(f), dir.join(f).is_file())).collect()
}

pub fn model_complete(dir: &Path) -> bool {
    model_variant(dir).is_some()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Mutex;

    struct Chunks(Mutex<Vec<usize>>);
    impl AsrEngine for Chunks {
        fn name(&self) -> String {
            "chunks".into()
        }
        fn transcribe(&self, samples: &[f32], _rate: u32) -> Result<String, AsrError> {
            let mut v = self.0.lock().unwrap();
            v.push(samples.len());
            Ok(format!("teil{}", v.len()))
        }
        fn max_segment_seconds(&self) -> Option<f32> {
            Some(10.0)
        }
    }

    #[test]
    fn long_audio_is_cut_in_pieces_and_nothing_is_dropped() {
        let rate = 16_000usize;
        let samples = vec![0.1f32; 25 * rate];
        let asr = Chunks(Mutex::new(vec![]));
        let text = transcribe_long(&asr, &samples, rate as u32).unwrap();
        let lens = asr.0.lock().unwrap().clone();
        assert_eq!(lens.iter().sum::<usize>(), samples.len(), "jedes Sample genau einmal");
        assert!(lens.iter().all(|l| *l <= 10 * rate));
        assert_eq!(text, "teil1 teil2 teil3");
    }

    #[test]
    fn model_variant_detects_int8_fp32_and_prefers_fp32() {
        let d = std::env::temp_dir().join(format!("tell-variant-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        assert_eq!(model_variant(&d), None);
        assert!(!model_complete(&d));
        for f in PARAKEET_FILES { std::fs::write(d.join(f), b"x").unwrap(); }
        assert_eq!(model_variant(&d), Some(ModelVariant::Int8));
        for f in PARAKEET_FP32_FILES { std::fs::write(d.join(f), b"x").unwrap(); }
        assert_eq!(model_variant(&d), Some(ModelVariant::Fp32));
        assert_eq!(model_files(&d).len(), 5);
        std::fs::remove_dir_all(&d).unwrap();
    }

    #[test]
    fn cut_lands_in_the_quiet_spot() {
        let rate = 16_000usize;
        let mut samples = vec![0.5f32; 15 * rate];
        for s in &mut samples[9 * rate + 800..9 * rate + 3200] {
            *s = 0.0;
        }
        let cut = quietest_cut(&samples, 8 * rate, 10 * rate, rate / 10);
        assert!((9 * rate + 800..=9 * rate + 3200).contains(&cut), "{cut}");
    }
}
