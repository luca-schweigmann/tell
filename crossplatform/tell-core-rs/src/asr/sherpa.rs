//! sherpa-onnx (k2-fsa, Crate `sherpa-onnx`) mit Parakeet TDT 0.6B v3 (INT8 oder FP32, erkannt am Ordnerinhalt): `nemo_transducer`, greedy decoding.

use super::{model_files, model_variant, AsrEngine, AsrError, ModelVariant, DEFAULT_NUM_THREADS, MIN_DECODE_SAMPLES};
use sherpa_onnx::{OfflineRecognizer, OfflineRecognizerConfig, OfflineTransducerModelConfig};
use std::path::{Path, PathBuf};

#[derive(Debug, Clone)]
pub struct SherpaConfig {
    pub model_dir: PathBuf,
    pub num_threads: i32,
}

impl SherpaConfig {
    pub fn new(model_dir: impl Into<PathBuf>) -> Self {
        Self { model_dir: model_dir.into(), num_threads: DEFAULT_NUM_THREADS }
    }
}

pub struct SherpaOnnxEngine {
    recognizer: OfflineRecognizer,
    threads: i32,
    variant: ModelVariant,
}

impl SherpaOnnxEngine {
    pub fn new(cfg: &SherpaConfig) -> Result<Self, AsrError> {
        let Some(variant) = model_variant(&cfg.model_dir) else {
            let missing: Vec<String> = model_files(&cfg.model_dir).into_iter().filter(|(_, ok)| !ok).map(|(p, _)| p.display().to_string()).collect();
            return Err(AsrError::ModelMissing(missing.join(", ")));
        };
        let path = |f: &str| Some(Path::new(&cfg.model_dir).join(f).to_string_lossy().to_string());
        let q = if variant == ModelVariant::Int8 { ".int8" } else { "" };
        let mut c = OfflineRecognizerConfig::default();
        c.model_config.transducer = OfflineTransducerModelConfig {
            encoder: path(&format!("encoder{q}.onnx")),
            decoder: path(&format!("decoder{q}.onnx")),
            joiner: path(&format!("joiner{q}.onnx")),
        };
        c.model_config.tokens = path("tokens.txt");
        c.model_config.model_type = Some("nemo_transducer".into());
        c.model_config.num_threads = cfg.num_threads.max(1);
        c.decoding_method = Some("greedy_search".into());
        let recognizer = OfflineRecognizer::create(&c).ok_or_else(|| AsrError::ModelLoad(cfg.model_dir.display().to_string()))?;
        Ok(Self { recognizer, threads: c.model_config.num_threads, variant })
    }
}

impl AsrEngine for SherpaOnnxEngine {
    fn name(&self) -> String {
        format!("sherpa-onnx parakeet-tdt-0.6b-v3-{} ({} Threads)", self.variant.as_str(), self.threads)
    }

    fn transcribe(&self, samples: &[f32], sample_rate: u32) -> Result<String, AsrError> {
        // Poison-Pill: ein paar Samples bringen onnxruntime zum Absturz (SIGABRT), und der Dienst startet an derselben Aufnahme endlos neu
        if samples.len() < MIN_DECODE_SAMPLES {
            return Ok(String::new());
        }
        let stream = self.recognizer.create_stream();
        stream.accept_waveform(sample_rate as i32, samples);
        self.recognizer.decode(&stream);
        let result = stream.get_result().ok_or_else(|| AsrError::Decode("kein Ergebnis".into()))?;
        Ok(result.text.trim().to_string())
    }

    /// Parakeet wird stückweise gefüttert (Speicher und Latenz); `transcribe_long` schneidet an leisen Stellen
    fn max_segment_seconds(&self) -> Option<f32> {
        Some(30.0)
    }
}
