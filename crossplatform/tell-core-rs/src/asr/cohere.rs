//! Cohere Transcribe 2.0 Nano (Apache-2.0, Cohere Labs) als ONNX, reines Rust bis auf die ONNX Runtime selbst: Log-Mel-Frontend,
//! Stückelung an leisen Stellen und gieriger Decoder mit KV-Cache, nach `transcribe.py` aus
//! `whisperian/cohere-transcribe-2.0-nano-onnx` (entpacktes Bundle, `unpack.py`).
//!
//! Die ONNX Runtime wird zur Laufzeit geladen (`ort` mit `load-dynamic`): sherpa-onnx linkt seine eigene Runtime statisch ein,
//! eine zweite statisch gelinkte ließe sich nicht in dieselbe Binärdatei bauen, und der Rückfall auf Parakeet braucht beide.
//!
//! Bewusster Unterschied zum Referenzskript: kein Dither (1e-5, bei der Referenz torch-eigener Zufall).

use super::{cohere_files, AsrEngine, AsrError, CohereMode, MIN_DECODE_SAMPLES};
use ort::environment::Environment;
use ort::session::builder::GraphOptimizationLevel;
use ort::session::{Session, SessionInputValue};
use ort::value::{DynValue, Tensor};
use rustfft::{num_complex::Complex32, Fft, FftPlanner};
use serde::Deserialize;
use std::borrow::Cow;
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use tokenizers::Tokenizer;

/// Kürzestes Stück, das nach erreichter Token-Grenze noch einmal geteilt wird (Sekunden)
const MIN_SPLIT_SECONDS: usize = 5;

#[derive(Debug, Clone)]
pub struct CohereOnnxConfig {
    pub model_dir: PathBuf,
    pub threads: i32,
    /// `auto` oder ein ISO-Code aus den Prompts des Bundles
    pub language: String,
    pub mode: CohereMode,
    /// Zusätzlicher Suchort der ONNX-Runtime-Bibliothek (Reihenfolge: `runtime_candidates`)
    pub runtime: Option<PathBuf>,
}

impl CohereOnnxConfig {
    pub fn new(model_dir: impl Into<PathBuf>) -> Self {
        Self { model_dir: model_dir.into(), threads: super::DEFAULT_NUM_THREADS, language: "auto".into(), mode: CohereMode::Clean, runtime: None }
    }
}

/// Dateiname der ONNX Runtime auf diesem System
pub fn runtime_file_name() -> String {
    format!("{}onnxruntime{}", std::env::consts::DLL_PREFIX, std::env::consts::DLL_SUFFIX)
}

/// Wo die Runtime gesucht wird: `ORT_DYLIB_PATH`, neben der Binärdatei, `extra` (z. B. `<home>/runtime`), zuletzt unter Linux
/// und macOS der Systemlader. Unter Windows nie nur der Name: in System32 liegt eine alte `onnxruntime.dll` von Windows ML.
pub fn runtime_candidates(extra: Option<&Path>) -> Vec<PathBuf> {
    let name = runtime_file_name();
    let mut v = Vec::new();
    if let Some(p) = std::env::var_os("ORT_DYLIB_PATH").filter(|p| !p.is_empty()) {
        return vec![PathBuf::from(p)];
    }
    if let Some(dir) = std::env::current_exe().ok().and_then(|e| e.parent().map(Path::to_path_buf)) {
        v.push(dir.join(&name));
    }
    if let Some(p) = extra {
        v.push(p.to_path_buf());
    }
    v.retain(|p| p.is_file());
    if !cfg!(windows) {
        v.push(PathBuf::from(name));
    }
    v
}

/// Erste ladbare Runtime-Bibliothek. Das Laden gilt für den ganzen Prozess.
fn load_runtime(extra: Option<&Path>) -> Result<PathBuf, String> {
    let mut errors = Vec::new();
    for path in runtime_candidates(extra) {
        match ort::init_from(&path) {
            Ok(_) => return Ok(path),
            Err(e) => errors.push(e.to_string()),
        }
    }
    Err(format!(
        "ONNX Runtime ({}) nicht gefunden: neben tell, nach <home>/runtime/ legen oder ORT_DYLIB_PATH setzen{}",
        runtime_file_name(),
        errors.first().map(|e| format!(" ({e})")).unwrap_or_default()
    ))
}

/// `ort` erlaubt genau eine Environment je Prozess. Sie bleibt bis zum Ende, damit eine neu geladene Engine (nach einer
/// hängenden Erkennung) dieselbe benutzt.
fn environment(extra: Option<&Path>) -> Result<Environment, AsrError> {
    static ENVIRONMENT: Mutex<Option<Environment>> = Mutex::new(None);
    let mut slot = ENVIRONMENT.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(env) = slot.as_ref() {
        return Ok(env.clone());
    }
    load_runtime(extra).map_err(AsrError::Unavailable)?;
    let env = ort::environment::init().with_name("tell").with_telemetry(false).build().map_err(load_err)?;
    *slot = Some(env.clone());
    Ok(env)
}

/// Prüft nur, ob sich eine passende Runtime laden lässt (für `status` und `doctor`)
pub fn probe_runtime(extra: Option<&Path>) -> Result<PathBuf, String> {
    load_runtime(extra)
}

fn load_err(e: impl std::fmt::Display) -> AsrError {
    AsrError::ModelLoad(e.to_string())
}

fn decode_err(e: impl std::fmt::Display) -> AsrError {
    AsrError::Decode(e.to_string())
}

/// Abschnitt `onnx_bundle` aus `config.json`
#[derive(Debug, Clone, Deserialize)]
struct Bundle {
    sample_rate: u32,
    feature_bins: usize,
    fft_size: usize,
    window_size: usize,
    hop_size: usize,
    preemphasis: f32,
    max_chunk_samples: usize,
    boundary_search_samples: usize,
    energy_window_samples: usize,
    eos_token_id: i64,
    max_length: usize,
    prompts: HashMap<String, HashMap<String, Vec<i64>>>,
}

#[derive(Deserialize)]
struct ConfigFile {
    onnx_bundle: Bundle,
}

impl Bundle {
    fn read(dir: &Path) -> Result<Bundle, AsrError> {
        let bytes = std::fs::read(dir.join("config.json")).map_err(load_err)?;
        let b = serde_json::from_slice::<ConfigFile>(&bytes).map_err(|e| AsrError::ModelLoad(format!("config.json: {e}")))?.onnx_bundle;
        let sane = b.sample_rate == 16_000
            && b.feature_bins > 0
            && b.window_size > 0
            && b.window_size <= b.fft_size
            && b.hop_size > 0
            && b.energy_window_samples > 0
            && b.max_chunk_samples > b.boundary_search_samples
            && b.max_chunk_samples >= 2 * b.hop_size;
        if !sane {
            return Err(AsrError::ModelLoad("config.json: unbrauchbare Werte in onnx_bundle".into()));
        }
        Ok(b)
    }
}

// MARK: Frontend

/// Log-Mel-Merkmale wie `features()` in `transcribe.py` (torch.stft mit `center=True`, Auffüllen mit Nullen)
struct Frontend {
    /// Hann-Fenster, mittig in `n_fft` Werte eingesetzt
    window: Vec<f32>,
    /// Je Mel-Band: erstes Frequenzfach und die Gewichte bis zum letzten Wert ungleich 0
    mel: Vec<(usize, Vec<f32>)>,
    n_fft: usize,
    hop: usize,
    preemphasis: f32,
    fft: Arc<dyn Fft<f32>>,
}

/// `values` zeilenweise `[frames, bins]`; die ersten `valid` Rahmen zählen, der Rest ist 0
struct Features {
    values: Vec<f32>,
    frames: usize,
    bins: usize,
    valid: usize,
}

impl Frontend {
    fn new(tables: &[u8], b: &Bundle) -> Result<Frontend, AsrError> {
        let freqs = b.fft_size / 2 + 1;
        let want = (b.window_size + b.feature_bins * freqs) * 4;
        if tables.len() != want {
            return Err(AsrError::ModelLoad(format!("frontend.f32: {} Bytes statt {want}", tables.len())));
        }
        let floats: Vec<f32> = tables.chunks_exact(4).map(|c| f32::from_le_bytes([c[0], c[1], c[2], c[3]])).collect();
        let (hann, filters) = floats.split_at(b.window_size);
        let mut window = vec![0.0f32; b.fft_size];
        let left = (b.fft_size - b.window_size) / 2;
        window[left..left + b.window_size].copy_from_slice(hann);
        let mel = filters
            .chunks_exact(freqs)
            .map(|row| match (row.iter().position(|w| *w != 0.0), row.iter().rposition(|w| *w != 0.0)) {
                (Some(a), Some(z)) => (a, row[a..=z].to_vec()),
                _ => (0, Vec::new()),
            })
            .collect();
        Ok(Frontend { window, mel, n_fft: b.fft_size, hop: b.hop_size, preemphasis: b.preemphasis, fft: FftPlanner::new().plan_fft_forward(b.fft_size) })
    }

    fn features(&self, audio: &[f32]) -> Features {
        let bins = self.mel.len();
        let valid = audio.len() / self.hop;
        let frames = 1 + valid;
        let mut signal = Vec::with_capacity(audio.len());
        signal.extend(audio.first());
        signal.extend(audio.windows(2).map(|w| w[1] - self.preemphasis * w[0]));
        let half = self.n_fft / 2;
        let mut values = vec![0.0f32; frames * bins];
        let mut buf = vec![Complex32::default(); self.n_fft];
        let mut scratch = vec![Complex32::default(); self.fft.get_inplace_scratch_len()];
        let mut power = vec![0.0f32; half + 1];
        for (t, row) in values.chunks_exact_mut(bins).enumerate() {
            let start = t * self.hop;
            for (k, (slot, w)) in buf.iter_mut().zip(&self.window).enumerate() {
                let sample = (start + k).checked_sub(half).and_then(|i| signal.get(i)).copied().unwrap_or(0.0);
                *slot = Complex32::new(sample * w, 0.0);
            }
            self.fft.process_with_scratch(&mut buf, &mut scratch);
            for (p, c) in power.iter_mut().zip(&buf) {
                *p = c.norm_sqr();
            }
            for (out, (first, weights)) in row.iter_mut().zip(&self.mel) {
                let energy: f32 = weights.iter().zip(&power[*first..]).map(|(w, p)| w * p).sum();
                *out = (energy + (-24f32).exp2()).ln();
            }
        }
        // je Merkmal Mittelwert und Standardabweichung über die gültigen Rahmen, der Rest wird 0
        for m in 0..bins {
            let column = || values.iter().skip(m).step_by(bins).take(valid);
            let mean = column().map(|v| f64::from(*v)).sum::<f64>() / valid.max(1) as f64;
            let variance = column().map(|v| (f64::from(*v) - mean).powi(2)).sum::<f64>() / valid.saturating_sub(1).max(1) as f64;
            let scale = variance.sqrt() + 1e-5;
            for (t, v) in values.iter_mut().skip(m).step_by(bins).enumerate() {
                *v = if t < valid { ((f64::from(*v) - mean) / scale) as f32 } else { 0.0 };
            }
        }
        Features { values, frames, bins, valid }
    }
}

// MARK: Stückelung

fn mean_square(samples: &[f32]) -> f32 {
    samples.iter().map(|s| s * s).sum::<f32>() / samples.len().max(1) as f32
}

/// Anfang des leisesten Fensters im Raster ab `from`, Fensteranfänge unter `to`; bei Gleichstand das erste
fn quietest_offset(samples: &[f32], from: usize, to: usize, window: usize) -> Option<usize> {
    (from..to).step_by(window).map(|o| (o, mean_square(&samples[o..(o + window).min(samples.len())]))).min_by(|a, b| a.1.total_cmp(&b.1)).map(|(o, _)| o)
}

/// Grenzen der Stücke wie `chunks()` in `transcribe.py`: höchstens `max` Samples, geschnitten am leisesten Fenster der letzten
/// `search` Samples. Die Stücke decken die Aufnahme lückenlos ab.
fn chunk_ranges(audio: &[f32], max: usize, search: usize, window: usize) -> Vec<(usize, usize)> {
    let mut ranges = Vec::new();
    let mut start = 0;
    while start < audio.len() {
        let mut end = (start + max).min(audio.len());
        if end < audio.len() {
            let from = start.max(end.saturating_sub(search));
            let cut = quietest_offset(audio, from, end.saturating_sub(window), window).unwrap_or((from + end) / 2);
            if cut > start {
                end = cut;
            }
        }
        ranges.push((start, end));
        start = end;
    }
    ranges
}

// MARK: Engine

struct Sessions {
    encoder: Session,
    cache_init: Session,
    decoder: Session,
}

pub struct CohereOnnxEngine {
    sessions: Mutex<Sessions>,
    frontend: Frontend,
    tokenizer: Tokenizer,
    bundle: Bundle,
    prompt: Vec<i64>,
    threads: i32,
    language: String,
    mode: CohereMode,
}

/// Einstellungen wie in `transcribe.py`: alle Graph-Optimierungen, Speicher-Arena (und Muster) nur beim Decoder
fn session(env: &Environment, path: &Path, threads: usize, arena: bool) -> Result<Session, AsrError> {
    Session::builder(env)
        .map_err(load_err)?
        // `All` ist ORT_ENABLE_ALL wie im Referenzskript (`Level3` wäre in `ort` nur ORT_ENABLE_LAYOUT)
        .with_optimization_level(GraphOptimizationLevel::All)
        .map_err(load_err)?
        .with_intra_threads(threads)
        .map_err(load_err)?
        .with_inter_threads(1)
        .map_err(load_err)?
        .with_memory_pattern(arena)
        .map_err(load_err)?
        .with_execution_providers([ort::ep::CPU::default().with_arena_allocator(arena).build()])
        .map_err(load_err)?
        .commit_from_file(path)
        .map_err(|e| AsrError::ModelLoad(format!("{}: {e}", path.display())))
}

/// Die Exporte nennen manche Ein- und Ausgänge `input.x` bzw. `output.x`
fn canonical(name: &str) -> &str {
    let name = name.strip_prefix("input.").unwrap_or(name);
    name.strip_prefix("output.").unwrap_or(name)
}

/// Die Eingänge eines Graphen aus Werten nach kanonischem Namen zusammenstellen
fn bind<'a>(session: &Session, values: &'a HashMap<String, DynValue>) -> Result<Vec<(Cow<'static, str>, SessionInputValue<'a>)>, AsrError> {
    session
        .inputs()
        .iter()
        .map(|i| {
            let v = values.get(canonical(i.name())).ok_or_else(|| AsrError::Decode(format!("unbekannter Eingang {}", i.name())))?;
            Ok((Cow::Owned(i.name().to_string()), SessionInputValue::from(v)))
        })
        .collect()
}

fn run(session: &mut Session, values: &HashMap<String, DynValue>) -> Result<Vec<(String, DynValue)>, AsrError> {
    let inputs = bind(session, values)?;
    let names: Vec<String> = session.outputs().iter().map(|o| o.name().to_string()).collect();
    let mut outputs = session.run(inputs).map_err(decode_err)?;
    names.into_iter().map(|n| outputs.remove(&n).map(|v| (canonical(&n).to_string(), v)).ok_or_else(|| AsrError::Decode(format!("Ausgang {n} fehlt")))).collect()
}

fn tensor<T: ort::value::PrimitiveTensorElementType + std::fmt::Debug + Clone + 'static>(shape: Vec<usize>, data: Vec<T>) -> Result<DynValue, AsrError> {
    Tensor::from_array((shape, data)).map(Tensor::upcast).map(Into::into).map_err(decode_err)
}

/// Aufmerksamkeitsmaske des Encoders (int32 laut Bundle; andere Ganzzahl- oder Bool-Exporte gehen auch)
fn mask_flags(v: &DynValue) -> Result<Vec<bool>, AsrError> {
    if let Ok((_, d)) = v.try_extract_tensor::<i32>() {
        return Ok(d.iter().map(|x| *x != 0).collect());
    }
    if let Ok((_, d)) = v.try_extract_tensor::<i64>() {
        return Ok(d.iter().map(|x| *x != 0).collect());
    }
    v.try_extract_tensor::<bool>().map(|(_, d)| d.to_vec()).map_err(decode_err)
}

struct Decoded {
    tokens: Vec<u32>,
    /// Die Token-Grenze war vor dem Textende erreicht
    truncated: bool,
}

impl CohereOnnxEngine {
    pub fn new(cfg: &CohereOnnxConfig) -> Result<Self, AsrError> {
        let missing: Vec<String> = cohere_files(&cfg.model_dir).into_iter().filter(|(_, ok)| !ok).map(|(p, _)| p.display().to_string()).collect();
        if !missing.is_empty() {
            return Err(AsrError::ModelMissing(missing.join(", ")));
        }
        let bundle = Bundle::read(&cfg.model_dir)?;
        let language = cfg.language.trim().to_lowercase();
        let prompt = bundle
            .prompts
            .get(&language)
            .and_then(|m| m.get(cfg.mode.as_str()))
            .filter(|p| !p.is_empty() && p.len() < bundle.max_length)
            .cloned()
            .ok_or_else(|| AsrError::ModelLoad(format!("kein Prompt für Sprache {language} / {}", cfg.mode.as_str())))?;
        let frontend = Frontend::new(&std::fs::read(cfg.model_dir.join("frontend.f32")).map_err(load_err)?, &bundle)?;
        let tokenizer = Tokenizer::from_file(cfg.model_dir.join("tokenizer.json")).map_err(|e| AsrError::ModelLoad(format!("tokenizer.json: {e}")))?;
        let env = environment(cfg.runtime.as_deref())?;
        let threads = cfg.threads.max(1);
        let open = |graph: &str, arena: bool| session(&env, &cfg.model_dir.join(graph), threads as usize, arena);
        let sessions = Sessions { encoder: open("encoder/model.onnx", false)?, cache_init: open("cache_init/model.onnx", false)?, decoder: open("decoder/model.onnx", true)? };
        if !sessions.decoder.inputs().iter().any(|i| i.name() == "position_ids") {
            return Err(AsrError::ModelLoad("Decoder ohne position_ids: dieses Bundle wird nicht unterstützt".into()));
        }
        Ok(Self { sessions: Mutex::new(sessions), frontend, tokenizer, bundle, prompt, threads, language, mode: cfg.mode })
    }

    /// Ein Stück (höchstens `max_chunk_samples`) durch Encoder, Cache-Aufbau und Decoder
    fn decode_tokens(&self, s: &mut Sessions, audio: &[f32]) -> Result<Decoded, AsrError> {
        let f = self.frontend.features(audio);
        let mask: Vec<bool> = (0..f.frames).map(|t| t < f.valid).collect();
        let inputs = HashMap::from([
            ("input_features".to_string(), tensor(vec![1, f.frames, f.bins], f.values)?),
            ("attention_mask".to_string(), tensor(vec![1, f.frames], mask)?),
        ]);
        let encoded = run(&mut s.encoder, &inputs)?;
        drop(inputs);
        let encoded: HashMap<String, DynValue> = encoded.into_iter().map(|(n, v)| (format!("encoder_outputs.{n}"), v)).collect();
        let flags = mask_flags(encoded.get("encoder_outputs.attention_mask").ok_or_else(|| AsrError::Decode("Encoder ohne Maske".into()))?)?;
        let mut values: HashMap<String, DynValue> = run(&mut s.cache_init, &encoded)?.into_iter().collect();
        drop(encoded);
        let bias: Vec<f32> = flags.iter().map(|on| if *on { 0.0 } else { -1e4 }).collect();
        values.insert("cross_bias".into(), tensor(vec![1, 1, 1, flags.len()], bias)?);
        for input in s.decoder.inputs() {
            if !input.name().starts_with("past_key_values.") {
                continue;
            }
            let dims = input.dtype().tensor_shape().filter(|d| d.len() == 4 && d[1] > 0 && d[3] > 0);
            let dims = dims.ok_or_else(|| AsrError::Decode(format!("{}: Form unbekannt", input.name())))?;
            let (heads, size) = (dims[1] as usize, dims[3] as usize);
            values.insert(input.name().to_string(), tensor::<f32>(vec![1, heads, 0, size], Vec::new())?);
        }

        let mut next = self.prompt.clone();
        let mut position = 0i64;
        let mut tokens = Vec::new();
        for _ in 0..self.bundle.max_length - self.prompt.len() {
            let len = next.len();
            values.insert("input_ids".into(), tensor(vec![1, len], next)?);
            values.insert("position_ids".into(), tensor(vec![1, len], (position..position + len as i64).collect::<Vec<i64>>())?);
            let outputs = run(&mut s.decoder, &values)?;
            let mut token = None;
            for (name, value) in outputs {
                if name == "logits" {
                    let (shape, data) = value.try_extract_tensor::<f32>().map_err(decode_err)?;
                    let vocab = shape.last().copied().unwrap_or(0).max(0) as usize;
                    let row = data.len().checked_sub(vocab).filter(|_| vocab > 0).map(|from| &data[from..]);
                    // wie numpy: bei Gleichstand das erste Maximum
                    token = row.map(|r| r.iter().enumerate().fold(0, |best, (i, x)| if *x > r[best] { i } else { best }));
                } else if let Some(past) = name.strip_prefix("present.") {
                    values.insert(format!("past_key_values.{past}"), value);
                }
            }
            let token = token.ok_or_else(|| AsrError::Decode("Decoder ohne Logits".into()))? as i64;
            if token == self.bundle.eos_token_id {
                return Ok(Decoded { tokens, truncated: false });
            }
            tokens.push(token as u32);
            position += len as i64;
            next = vec![token];
        }
        Ok(Decoded { tokens, truncated: true })
    }

    /// Text eines Stücks. Erreicht der Decoder die Token-Grenze, wird an der leisesten Stelle der Mitte geteilt und neu erkannt,
    /// damit hinten nichts still fehlt.
    fn decode_chunk(&self, s: &mut Sessions, audio: &[f32], texts: &mut Vec<String>) -> Result<(), AsrError> {
        // weniger als zwei Rahmen: der Encoder kann damit nicht rechnen, und gesprochen ist darin nichts
        if audio.len() < 2 * self.bundle.hop_size {
            return Ok(());
        }
        let d = self.decode_tokens(s, audio)?;
        if d.truncated {
            if audio.len() >= MIN_SPLIT_SECONDS * self.bundle.sample_rate as usize {
                let (n, window) = (audio.len(), self.bundle.energy_window_samples);
                let cut = quietest_offset(audio, n / 4, 3 * n / 4, window).unwrap_or(n / 2);
                self.decode_chunk(s, &audio[..cut], texts)?;
                return self.decode_chunk(s, &audio[cut..], texts);
            }
            eprintln!("tell: Cohere erreichte die Token-Grenze ohne Textende; die Aufnahme bleibt gespeichert");
        }
        let text = self.tokenizer.decode(&d.tokens, true).map_err(decode_err)?;
        let text = text.trim();
        if !text.is_empty() {
            texts.push(text.to_string());
        }
        Ok(())
    }
}

impl AsrEngine for CohereOnnxEngine {
    fn name(&self) -> String {
        format!("onnxruntime cohere-transcribe-2.0-nano ({} Threads, {}, {})", self.threads, self.language, self.mode.as_str())
    }

    /// Beliebig lange Aufnahmen: die Stückelung macht die Engine selbst, deshalb bleibt `max_segment_seconds` bei `None`
    fn transcribe(&self, samples: &[f32], sample_rate: u32) -> Result<String, AsrError> {
        if samples.len() < MIN_DECODE_SAMPLES {
            return Ok(String::new());
        }
        if sample_rate != self.bundle.sample_rate {
            return Err(AsrError::Decode(format!("{sample_rate} Hz statt {} Hz", self.bundle.sample_rate)));
        }
        if samples.iter().any(|s| !s.is_finite()) {
            return Err(AsrError::Decode("Audio enthält ungültige Werte".into()));
        }
        // nach einer Panik in einem früheren Aufruf sind die Sitzungen selbst unversehrt
        let mut s = self.sessions.lock().unwrap_or_else(|e| e.into_inner());
        let mut texts = Vec::new();
        let b = &self.bundle;
        for (start, end) in chunk_ranges(samples, b.max_chunk_samples, b.boundary_search_samples, b.energy_window_samples) {
            self.decode_chunk(&mut s, &samples[start..end], &mut texts)?;
        }
        Ok(texts.join(" "))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Echter Lauf mit Modell und ONNX Runtime:
    /// `TELL_COHERE_DIR=… TELL_COHERE_WAV=… ORT_DYLIB_PATH=… cargo test --features cohere-onnx --lib -- --ignored`
    #[test]
    #[ignore = "braucht entpacktes Modell und ONNX Runtime"]
    fn a_reloaded_engine_in_the_same_process_still_works() {
        let cfg = CohereOnnxConfig::new(std::env::var("TELL_COHERE_DIR").expect("TELL_COHERE_DIR"));
        let pcm = crate::wav::read_pcm16(Path::new(&std::env::var("TELL_COHERE_WAV").expect("TELL_COHERE_WAV"))).unwrap();
        let samples = crate::wav::to_f32(&pcm.samples);
        probe_runtime(None).unwrap();
        let first = CohereOnnxEngine::new(&cfg).unwrap();
        let text = first.transcribe(&samples, 16_000).unwrap();
        assert!(!text.is_empty());
        drop(first);
        let second = CohereOnnxEngine::new(&cfg).unwrap();
        assert_eq!(second.transcribe(&samples, 16_000).unwrap(), text);
    }

    #[test]
    fn chunks_cover_everything_and_cut_in_the_quiet_spot() {
        let rate = 16_000;
        let mut audio = vec![0.5f32; 20 * 60 * rate];
        audio[33 * rate..33 * rate + 3200].fill(0.0);
        let ranges = chunk_ranges(&audio, 560_000, 80_000, 1600);
        assert_eq!(ranges[0], (0, 33 * rate), "Schnitt am Anfang der Stille");
        assert_eq!(ranges.first().unwrap().0, 0);
        assert_eq!(ranges.last().unwrap().1, audio.len());
        assert!(ranges.windows(2).all(|w| w[0].1 == w[1].0), "lückenlos");
        assert!(ranges.iter().all(|(a, z)| z > a && z - a <= 560_000));
        assert_eq!(chunk_ranges(&audio[..rate], 560_000, 80_000, 1600), vec![(0, rate)]);
    }

    #[test]
    fn features_have_zero_mean_unit_variance_and_masked_tail() {
        let b = Bundle {
            sample_rate: 16_000,
            feature_bins: 2,
            fft_size: 512,
            window_size: 400,
            hop_size: 160,
            preemphasis: 0.97,
            max_chunk_samples: 560_000,
            boundary_search_samples: 80_000,
            energy_window_samples: 1600,
            eos_token_id: 3,
            max_length: 512,
            prompts: HashMap::new(),
        };
        let mut tables = vec![1.0f32; 400];
        for band in [10..40, 60..120] {
            tables.extend((0..257).map(|f| if band.contains(&f) { 1.0 } else { 0.0 }));
        }
        let bytes: Vec<u8> = tables.iter().flat_map(|f| f.to_le_bytes()).collect();
        let front = Frontend::new(&bytes, &b).unwrap();
        let audio: Vec<f32> = (0..16_000).map(|i| ((i * i) as f32 * 0.001).sin() * (i as f32 / 16_000.0)).collect();
        let f = front.features(&audio);
        assert_eq!((f.frames, f.valid, f.bins), (101, 100, 2));
        assert_eq!(&f.values[200..], &[0.0, 0.0], "Rahmen nach den gültigen sind 0");
        for m in 0..2 {
            let col: Vec<f32> = f.values.iter().skip(m).step_by(2).take(100).copied().collect();
            let mean = col.iter().sum::<f32>() / 100.0;
            let var = col.iter().map(|v| (v - mean).powi(2)).sum::<f32>() / 99.0;
            assert!(mean.abs() < 1e-4 && (var - 1.0).abs() < 1e-3, "{mean} {var}");
        }
        assert!(Frontend::new(&bytes[4..], &b).is_err());
    }
}
