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
use ort::memory::{AllocationDevice, AllocatorType, MemoryInfo, MemoryType};
use ort::session::builder::GraphOptimizationLevel;
use ort::session::{IoBinding, Session, SessionInputValue, SessionInputs};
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
    fn prompt(&self, language: &str, mode: CohereMode) -> Option<&Vec<i64>> {
        self.prompts.get(language)?.get(mode.as_str()).filter(|p| !p.is_empty() && p.len() < self.max_length)
    }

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

    /// Unnormalisierte Log-Mel-Werte `[frames, bins]` (Rahmen `valid..` bleiben 0).
    fn log_mel(&self, audio: &[f32]) -> (Vec<f32>, usize, usize, usize) {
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
        (values, frames, bins, valid)
    }

    fn features(&self, audio: &[f32]) -> Features {
        let (mut values, frames, bins, valid) = self.log_mel(audio);
        normalize_row_major(&mut values, bins, valid);
        Features { values, frames, bins, valid }
    }
}

/// Je Merkmal Mittelwert und Standardabweichung über die gültigen Rahmen, der Rest bleibt 0.
/// Row-Major: Summen in einem linearen Durchlauf über die Rahmen sammeln (cachefreundlich), dann normalisieren.
fn normalize_row_major(values: &mut [f32], bins: usize, valid: usize) {
    let mut sums = vec![0.0f64; bins];
    let mut sum_squares = vec![0.0f64; bins];
    for row in values[..valid * bins].chunks_exact(bins) {
        for m in 0..bins {
            let v = f64::from(row[m]);
            sums[m] += v;
            sum_squares[m] += v * v;
        }
    }
    let denom = valid.max(1) as f64;
    let var_denom = valid.saturating_sub(1).max(1) as f64;
    let mut means = vec![0.0f64; bins];
    let mut scales = vec![0.0f64; bins];
    for m in 0..bins {
        let mean = sums[m] / denom;
        let variance = ((sum_squares[m] - sums[m] * mean) / var_denom).max(0.0);
        means[m] = mean;
        scales[m] = variance.sqrt() + 1e-5;
    }
    for row in values[..valid * bins].chunks_exact_mut(bins) {
        for m in 0..bins {
            row[m] = ((f64::from(row[m]) - means[m]) / scales[m]) as f32;
        }
    }
    values[valid * bins..].fill(0.0);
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

#[derive(Debug, Clone, PartialEq, Eq)]
enum DecoderInputKind {
    InputIds,
    PositionIds,
    /// Eigener KV-Cache-Slot; `heads` und `size` kommen einmalig aus den Session-Metadaten.
    Past { heads: usize, size: usize },
    /// Unveränderlicher Decoder-Eingang (Cross-Attention-Cache aus `cache_init` oder `cross_bias`).
    Static,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum DecoderOutputTarget {
    Logits,
    /// `present.*` gehört zu diesem decodereigenen `past_key_values.*`-Eingang.
    Past(usize),
    Ignore,
}

/// Einmalig beim Session-Öffnen aufgelöst: keine `HashMap`-/`String`-/`Vec<String>`-Allokationen je Token mehr.
#[derive(Debug, Clone, PartialEq, Eq)]
struct DecoderLayout {
    input_names: Vec<String>,
    input_canonical: Vec<String>,
    input_kinds: Vec<DecoderInputKind>,
    output_targets: Vec<DecoderOutputTarget>,
    logits_output: Option<usize>,
}

/// Reine Aufbau-Logik der Decoder-Verdrahtung, ohne ONNX Runtime (dadurch direkt testbar).
fn build_decoder_layout(
    inputs: impl IntoIterator<Item = (String, Vec<i64>)>,
    outputs: impl IntoIterator<Item = String>,
) -> Result<DecoderLayout, AsrError> {
    let input_specs: Vec<(String, Vec<i64>)> = inputs.into_iter().collect();
    let output_names: Vec<String> = outputs.into_iter().collect();
    let mut input_names = Vec::with_capacity(input_specs.len());
    let mut input_canonical = Vec::with_capacity(input_specs.len());
    let mut input_kinds = Vec::with_capacity(input_specs.len());
    for (name, shape) in input_specs {
        let canon = canonical(&name).to_string();
        let kind = match canon.as_str() {
            "input_ids" => DecoderInputKind::InputIds,
            "position_ids" => DecoderInputKind::PositionIds,
            _ if canon.starts_with("past_key_values.") => {
                let dims = (shape.len() == 4 && shape[1] > 0 && shape[3] > 0).then_some(shape);
                let dims = dims.ok_or_else(|| AsrError::Decode(format!("{name}: Form unbekannt")))?;
                DecoderInputKind::Past { heads: dims[1] as usize, size: dims[3] as usize }
            }
            _ => DecoderInputKind::Static,
        };
        input_names.push(name);
        input_canonical.push(canon);
        input_kinds.push(kind);
    }
    let mut output_targets = Vec::with_capacity(output_names.len());
    let mut logits_output = None;
    for (i, raw) in output_names.iter().enumerate() {
        let canon = canonical(raw);
        if canon == "logits" {
            logits_output = Some(i);
            output_targets.push(DecoderOutputTarget::Logits);
        } else if let Some(suffix) = canon.strip_prefix("present.") {
            let wanted = format!("past_key_values.{suffix}");
            let target = input_canonical
                .iter()
                .position(|name| name == &wanted)
                .map(DecoderOutputTarget::Past)
                .unwrap_or(DecoderOutputTarget::Ignore);
            output_targets.push(target);
        } else {
            output_targets.push(DecoderOutputTarget::Ignore);
        }
    }
    Ok(DecoderLayout { input_names, input_canonical, input_kinds, output_targets, logits_output })
}

struct Sessions {
    encoder: Session,
    cache_init: Session,
    decoder: Session,
    layout: DecoderLayout,
    provider: Provider,
    /// IoBinding ist für diese Sitzung dauerhaft gescheitert: künftige Läufe direkt ohne erneuten Fehlversuch
    binding_unsupported: bool,
}

/// Aktiver Ausführungs-Anbieter der ONNX Runtime; erscheint in `AsrEngine::name()` und im Protokoll
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[allow(dead_code)] // DirectMl wird nur unter Windows konstruiert, der Name bleibt überall sichtbar
enum Provider {
    Cpu,
    DirectMl,
}

impl Provider {
    fn as_str(self) -> &'static str {
        match self {
            Provider::Cpu => "cpu",
            Provider::DirectMl => "directml",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ProviderChoice {
    Auto,
    Cpu,
    DirectMl,
}

/// `TELL_COHERE_EP=auto|cpu|directml` (auch `dml`/`gpu` bzw. `0`/`1`), Standard ist Auto:
/// unter Windows DirectML wenn verfügbar, sonst überall CPU.
fn requested_provider() -> ProviderChoice {
    let raw = std::env::var("TELL_COHERE_EP").unwrap_or_default().trim().to_ascii_lowercase();
    match raw.as_str() {
        "cpu" | "0" | "off" | "false" | "no" => ProviderChoice::Cpu,
        "directml" | "dml" | "gpu" | "1" | "on" | "true" | "yes" => ProviderChoice::DirectMl,
        _ => ProviderChoice::Auto,
    }
}

#[cfg(target_os = "windows")]
fn directml_available() -> bool {
    use ort::ep::ExecutionProvider;
    ort::ep::DirectML::is_available().unwrap_or(false)
}

struct EngineState {
    sessions: Sessions,
    provider: Provider,
}

pub struct CohereOnnxEngine {
    state: Mutex<EngineState>,
    frontend: Frontend,
    tokenizer: Tokenizer,
    bundle: Bundle,
    threads: i32,
    /// Sprache der nächsten Erkennung, immer mit einem Prompt im Modell
    language: Mutex<String>,
    mode: CohereMode,
    env: Environment,
    model_dir: PathBuf,
}

/// Einstellungen wie in `transcribe.py`: alle Graph-Optimierungen, Speicher-Arena (und Muster) nur beim Decoder.
/// DirectML bekommt keine Speicher-Muster und keine Arena; schlägt die Registrierung/der Aufbau fehl, baut der Aufrufer
/// dieselben Sitzungen schlicht mit CPU neu.
fn session(env: &Environment, path: &Path, threads: usize, arena: bool, provider: Provider) -> Result<Session, AsrError> {
    let mut builder = Session::builder(env)
        .map_err(load_err)?
        // `All` ist ORT_ENABLE_ALL wie im Referenzskript (`Level3` wäre in `ort` nur ORT_ENABLE_LAYOUT)
        .with_optimization_level(GraphOptimizationLevel::All)
        .map_err(load_err)?
        .with_intra_threads(threads)
        .map_err(load_err)?
        .with_inter_threads(1)
        .map_err(load_err)?;
    builder = builder
        .with_memory_pattern(arena && provider == Provider::Cpu)
        .map_err(load_err)?;
    builder = match provider {
        Provider::Cpu => builder
            .with_execution_providers([ort::ep::CPU::default().with_arena_allocator(arena).build()])
            .map_err(load_err)?,
        Provider::DirectMl => {
            #[cfg(target_os = "windows")]
            {
                builder
                    .with_execution_providers([
                        // Ohne `error_on_failure` würde ort eine gescheiterte DirectML-Registrierung still verschlucken und
                        // scheinbar erfolgreich mit CPU weiterlaufen. Hier soll der Fehler sichtbar den CPU-Rückfall im
                        // Aufrufer auslösen.
                        ort::ep::DirectML::default().build().error_on_failure(),
                        ort::ep::CPU::default().with_arena_allocator(false).build(),
                    ])
                    .map_err(|e| AsrError::ModelLoad(format!("DirectML-Provider: {e}")))?
            }
            #[cfg(not(target_os = "windows"))]
            {
                return Err(AsrError::ModelLoad("DirectML ist nur unter Windows verfügbar".into()));
            }
        }
    };
    builder.commit_from_file(path).map_err(|e| AsrError::ModelLoad(format!("{}: {e}", path.display())))
}

/// Führt einen Erkennungslauf mit den aktuellen Sitzungen aus. Scheitert ein DirectML-Lauf zur Laufzeit (Gerät weg,
/// Treiberfehler, nicht unterstützter Knoten), werden die Sitzungen einmal frisch auf CPU gebaut und derselbe Lauf dort
/// wiederholt; ein CPU-Fehler wird nicht erneut versucht.
fn run_with_cpu_fallback<T>(
    provider: &mut Provider,
    sessions: &mut T,
    mut attempt: impl FnMut(&mut T) -> Result<String, AsrError>,
    mut rebuild_cpu: impl FnMut() -> Result<T, AsrError>,
) -> Result<String, AsrError> {
    let result = if *provider == Provider::DirectMl {
        // Ein Panic aus einem DirectML-Lauf soll die Zustellung nicht abbrechen, sondern wie ein Run-Fehler sauber auf
        // frische CPU-Sitzungen zurückfallen.
        std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| attempt(sessions)))
            .unwrap_or_else(|_| Err(AsrError::Decode("DirectML-Lauf unerwartet abgebrochen".into())))
    } else {
        attempt(sessions)
    };
    match result {
        Ok(text) => Ok(text),
        Err(first) => {
            // Eine abgeschnittene/unvollständige Erkennung ist kein Provider-Fehler: nicht auf CPU wiederholen.
            if matches!(first, AsrError::Incomplete { .. }) {
                return Err(first);
            }
            if *provider != Provider::DirectMl {
                return Err(first);
            }
            eprintln!("tell: Cohere DirectML-Lauf fehlgeschlagen ({first}), Rückfall auf CPU");
            let cpu = rebuild_cpu()?;
            *sessions = cpu;
            *provider = Provider::Cpu;
            attempt(sessions)
        }
    }
}

fn open_sessions(env: &Environment, dir: &Path, threads: usize, choice: ProviderChoice) -> Result<(Sessions, Provider), AsrError> {
    let open = |provider: Provider| -> Result<Sessions, AsrError> {
        let open_one = |graph: &str, arena: bool| session(env, &dir.join(graph), threads, arena, provider);
        let encoder = open_one("encoder/model.onnx", false)?;
        let cache_init = open_one("cache_init/model.onnx", false)?;
        let decoder = open_one("decoder/model.onnx", true)?;
        if !decoder.inputs().iter().any(|i| i.name() == "position_ids") {
            return Err(AsrError::ModelLoad("Decoder ohne position_ids: dieses Bundle wird nicht unterstützt".into()));
        }
        let layout = build_decoder_layout(
            decoder
                .inputs()
                .iter()
                .map(|i| (i.name().to_string(), i.dtype().tensor_shape().map(|s| s.to_vec()).unwrap_or_default())),
            decoder.outputs().iter().map(|o| o.name().to_string()),
        )?;
        Ok(Sessions { encoder, cache_init, decoder, layout, provider, binding_unsupported: false })
    };
    let want_directml = match choice {
        ProviderChoice::Cpu => false,
        ProviderChoice::DirectMl => true,
        ProviderChoice::Auto => cfg!(target_os = "windows"),
    };
    if want_directml {
        #[cfg(target_os = "windows")]
        {
            if directml_available() {
                match open(Provider::DirectMl) {
                    Ok(sessions) => {
                        eprintln!("tell: Cohere nutzt DirectML (GPU)");
                        return Ok((sessions, Provider::DirectMl));
                    }
                    Err(e) => eprintln!("tell: Cohere DirectML nicht nutzbar ({e}), Rückfall auf CPU"),
                }
            } else {
                eprintln!("tell: Cohere DirectML-Provider nicht verfügbar, Rückfall auf CPU");
            }
        }
        #[cfg(not(target_os = "windows"))]
        {
            if choice == ProviderChoice::DirectMl {
                eprintln!("tell: Cohere DirectML ist nur unter Windows verfügbar, Rückfall auf CPU");
            }
        }
    }
    Ok((open(Provider::Cpu)?, Provider::Cpu))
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

/// IoBinding-Pfad zuerst; jeder Fehler dort (Provider-Unterstützung, Gerät, Bindungsfehler) fällt einmal sauber auf den
/// direkten Decoder-Pfad zurück. Fehler des direkten Pfads gehen unverändert an den DirectML→CPU-Rückfall weiter.
#[cfg_attr(not(test), allow(dead_code))]
fn decode_with_fallback_memory<T>(
    binding_unsupported: &mut bool,
    binding: impl FnOnce() -> Result<T, AsrError>,
    direct: impl FnOnce() -> Result<T, AsrError>,
) -> Result<T, AsrError> {
    if *binding_unsupported {
        return direct();
    }
    match binding() {
        Ok(value) => Ok(value),
        Err(e) => {
            eprintln!("tell: Cohere IoBinding-Decoder nicht nutzbar ({e}), Rückfall auf direkten Pfad");
            *binding_unsupported = true;
            direct()
        }
    }
}

#[cfg_attr(not(test), allow(dead_code))]
fn decode_with_fallback<T>(
    binding: Result<T, AsrError>,
    mut direct: impl FnMut() -> Result<T, AsrError>,
) -> Result<T, AsrError> {
    let mut forgotten = false;
    decode_with_fallback_memory(&mut forgotten, || binding, || direct())
}

/// Wiederverwendbare Eingabe-Tensoren für `input_ids` / `position_ids`: der Prompt ist der erste Lauf, danach wird
/// der einzelne neue Token in denselben Puffer geschrieben (keine Daten-Allokation je Token).
struct TokenInputs {
    first_ids: Tensor<i64>,
    first_positions: Tensor<i64>,
    next_id: Tensor<i64>,
    next_position: Tensor<i64>,
    first_len: usize,
    at_start: bool,
}

impl TokenInputs {
    fn new(prompt: &[i64]) -> Result<Self, AsrError> {
        let len = prompt.len();
        let first_ids = Tensor::from_array(([1usize, len], prompt.to_vec())).map_err(decode_err)?;
        let first_positions = Tensor::from_array(([1usize, len], (0..len as i64).collect::<Vec<_>>())).map_err(decode_err)?;
        let next_id = Tensor::from_array(([1usize, 1usize], vec![0i64])).map_err(decode_err)?;
        let next_position = Tensor::from_array(([1usize, 1usize], vec![0i64])).map_err(decode_err)?;
        Ok(Self { first_ids, first_positions, next_id, next_position, first_len: len, at_start: true })
    }

    fn current_len(&self) -> usize {
        if self.at_start { self.first_len } else { 1 }
    }

    fn current(&self) -> (&Tensor<i64>, &Tensor<i64>) {
        if self.at_start {
            (&self.first_ids, &self.first_positions)
        } else {
            (&self.next_id, &self.next_position)
        }
    }

    fn advance(&mut self, token: i64, position: i64) -> Result<(), AsrError> {
        self.at_start = false;
        let (_, ids) = self.next_id.try_extract_tensor_mut::<i64>().map_err(decode_err)?;
        ids[0] = token;
        let (_, pos) = self.next_position.try_extract_tensor_mut::<i64>().map_err(decode_err)?;
        pos[0] = position;
        Ok(())
    }
}

impl CohereOnnxEngine {
    pub fn new(cfg: &CohereOnnxConfig) -> Result<Self, AsrError> {
        let missing: Vec<String> = cohere_files(&cfg.model_dir).into_iter().filter(|(_, ok)| !ok).map(|(p, _)| p.display().to_string()).collect();
        if !missing.is_empty() {
            return Err(AsrError::ModelMissing(missing.join(", ")));
        }
        let bundle = Bundle::read(&cfg.model_dir)?;
        let language = cfg.language.trim().to_lowercase();
        if bundle.prompt(&language, cfg.mode).is_none() {
            return Err(AsrError::ModelLoad(format!("kein Prompt für Sprache {language} / {}", cfg.mode.as_str())));
        }
        let frontend = Frontend::new(&std::fs::read(cfg.model_dir.join("frontend.f32")).map_err(load_err)?, &bundle)?;
        let tokenizer = Tokenizer::from_file(cfg.model_dir.join("tokenizer.json")).map_err(|e| AsrError::ModelLoad(format!("tokenizer.json: {e}")))?;
        let env = environment(cfg.runtime.as_deref())?;
        let threads = cfg.threads.max(1);
        let (sessions, provider) = open_sessions(&env, &cfg.model_dir, threads as usize, requested_provider())?;
        Ok(Self {
            state: Mutex::new(EngineState { sessions, provider }),
            frontend,
            tokenizer,
            bundle,
            threads,
            language: Mutex::new(language),
            mode: cfg.mode,
            env,
            model_dir: cfg.model_dir.clone(),
        })
    }

    fn prompt(&self) -> Result<Vec<i64>, AsrError> {
        let language = self.language.lock().unwrap_or_else(|e| e.into_inner());
        self.bundle.prompt(&language, self.mode).cloned().ok_or_else(|| AsrError::Decode(format!("kein Prompt für Sprache {language}")))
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
        let mut static_values: HashMap<String, DynValue> = run(&mut s.cache_init, &encoded)?.into_iter().collect();
        drop(encoded);
        let bias: Vec<f32> = flags.iter().map(|on| if *on { 0.0 } else { -1e4 }).collect();
        static_values.insert("cross_bias".into(), tensor(vec![1, 1, 1, flags.len()], bias)?);

        // IoBinding hält die KV-Caches (auf DirectML im GPU-VRAM) zwischen den Tokens; scheitert es (Provider
        // unterstützt es nicht, Gerät weg), wird derselbe Decode-Lauf direkt wiederholt, ohne Daten zu verlieren.
        // Ein dauerhaft fehlschlagendes IoBinding wird für diese Sitzung gemerkt und nicht bei jedem Stück erneut probiert.
        if s.binding_unsupported {
            return self.decode_loop_direct(s, &mut static_values);
        }
        match self.decode_loop_binding(s, &static_values) {
            Ok(decoded) => Ok(decoded),
            Err(e) => {
                eprintln!("tell: Cohere IoBinding-Decoder nicht nutzbar ({e}), Rückfall auf direkten Pfad");
                s.binding_unsupported = true;
                self.decode_loop_direct(s, &mut static_values)
            }
        }
    }

    fn initial_past_values(layout: &DecoderLayout) -> Result<Vec<Option<DynValue>>, AsrError> {
        let mut values: Vec<Option<DynValue>> = (0..layout.input_kinds.len()).map(|_| None).collect();
        for (idx, kind) in layout.input_kinds.iter().enumerate() {
            if let DecoderInputKind::Past { heads, size } = *kind {
                values[idx] = Some(tensor::<f32>(vec![1, heads, 0, size], Vec::new())?);
            }
        }
        Ok(values)
    }

    fn direct_values(layout: &DecoderLayout, static_values: &mut HashMap<String, DynValue>) -> Result<Vec<Option<DynValue>>, AsrError> {
        let mut values = Self::initial_past_values(layout)?;
        for (idx, kind) in layout.input_kinds.iter().enumerate() {
            if *kind == DecoderInputKind::Static {
                let key = &layout.input_canonical[idx];
                let value = static_values.remove(key).ok_or_else(|| AsrError::Decode(format!("unbekannter Eingang {}", layout.input_names[idx])))?;
                values[idx] = Some(value);
            }
        }
        Ok(values)
    }

    fn decode_token_argmax(value: &DynValue) -> Result<Option<usize>, AsrError> {
        let (shape, data) = value.try_extract_tensor::<f32>().map_err(decode_err)?;
        let vocab = shape.last().copied().unwrap_or(0).max(0) as usize;
        let row = data.len().checked_sub(vocab).filter(|_| vocab > 0).map(|from| &data[from..]);
        // wie numpy: bei Gleichstand das erste Maximum
        Ok(row.map(|r| r.iter().enumerate().fold(0, |best, (i, x)| if *x > r[best] { i } else { best })))
    }

    /// Direkter Decoder-Pfad mit einmalig aufgelöstem Layout: keine Namen-/HashMap-/String-Allokationen je Token.
    fn decode_loop_direct(&self, s: &mut Sessions, static_values: &mut HashMap<String, DynValue>) -> Result<Decoded, AsrError> {
        if s.layout.logits_output.is_none() {
            return Err(AsrError::Decode("Decoder ohne Logits".into()));
        }
        let mut values = Self::direct_values(&s.layout, static_values)?;
        let prompt = self.prompt()?;
        let mut token_inputs = TokenInputs::new(&prompt)?;
        let mut tokens = Vec::with_capacity(self.bundle.max_length - prompt.len());
        let mut position = 0i64;
        let layout = &s.layout;
        let decoder = &mut s.decoder;
        for _ in 0..self.bundle.max_length - prompt.len() {
            let (ids, pos) = token_inputs.current();
            let mut inputs: Vec<SessionInputValue> = Vec::with_capacity(layout.input_kinds.len());
            for (idx, kind) in layout.input_kinds.iter().enumerate() {
                match kind {
                    DecoderInputKind::InputIds => inputs.push(SessionInputValue::from(ids)),
                    DecoderInputKind::PositionIds => inputs.push(SessionInputValue::from(pos)),
                    _ => {
                        let value = values[idx].as_ref().ok_or_else(|| AsrError::Decode(format!("Eingang {} fehlt", layout.input_names[idx])))?;
                        inputs.push(SessionInputValue::from(value));
                    }
                }
            }
            let outputs = decoder.run(SessionInputs::from(inputs.as_slice())).map_err(decode_err)?;
            drop(inputs);
            let mut token = None;
            for ((_, value), target) in outputs.into_iter().zip(layout.output_targets.iter()) {
                match *target {
                    DecoderOutputTarget::Logits => token = Self::decode_token_argmax(&value)?,
                    DecoderOutputTarget::Past(slot) => values[slot] = Some(value),
                    DecoderOutputTarget::Ignore => {}
                }
            }
            let token = token.ok_or_else(|| AsrError::Decode("Decoder ohne Logits".into()))? as i64;
            if token == self.bundle.eos_token_id {
                return Ok(Decoded { tokens, truncated: false });
            }
            tokens.push(token as u32);
            position += token_inputs.current_len() as i64;
            token_inputs.advance(token, position)?;
        }
        Ok(Decoded { tokens, truncated: true })
    }

    /// Decoder-Schleife über `IoBinding`: statische Cross-Attention-Eingänge bleiben gebunden, `present.*`-KV-Ausgänge
    /// werden auf DirectML im GPU-Speicher gehalten und im nächsten Token als `past_key_values.*` eingespeist.
    fn decode_loop_binding(&self, s: &mut Sessions, static_values: &HashMap<String, DynValue>) -> Result<Decoded, AsrError> {
        if s.layout.logits_output.is_none() {
            return Err(AsrError::Decode("Decoder ohne Logits".into()));
        }
        let provider = s.provider;
        let layout = &s.layout;
        let decoder = &mut s.decoder;
        let mut binding: IoBinding = decoder.create_binding().map_err(decode_err)?;
        let cpu_default = MemoryInfo::new(AllocationDevice::CPU, 0, AllocatorType::Device, MemoryType::Default).map_err(decode_err)?;
        let cpu_output = MemoryInfo::new(AllocationDevice::CPU, 0, AllocatorType::Device, MemoryType::CPUOutput).map_err(decode_err)?;
        let dml_output = if provider == Provider::DirectMl {
            Some(MemoryInfo::new(AllocationDevice::DIRECTML, 0, AllocatorType::Device, MemoryType::Default).map_err(decode_err)?)
        } else {
            None
        };
        // Ausgaben in Session-Reihenfolge binden, damit `run_binding` positional zugeordnet werden kann.
        for (outlet, target) in decoder.outputs().iter().zip(layout.output_targets.iter()) {
            let mem = match target {
                DecoderOutputTarget::Logits | DecoderOutputTarget::Ignore => {
                    if provider == Provider::DirectMl {
                        &cpu_output
                    } else {
                        &cpu_default
                    }
                }
                DecoderOutputTarget::Past(_) => {
                    if provider == Provider::DirectMl {
                        dml_output.as_ref().unwrap_or(&cpu_output)
                    } else {
                        &cpu_default
                    }
                }
            };
            binding.bind_output_to_device(outlet.name(), mem).map_err(decode_err)?;
        }
        // Cross-Attention-Cache / cross_bias: einmal binden, bleibt über alle Token unverändert.
        for (idx, kind) in layout.input_kinds.iter().enumerate() {
            if *kind == DecoderInputKind::Static {
                let value = static_values
                    .get(&layout.input_canonical[idx])
                    .ok_or_else(|| AsrError::Decode(format!("unbekannter Eingang {}", layout.input_names[idx])))?;
                binding.bind_input(layout.input_names[idx].as_str(), value).map_err(decode_err)?;
            }
        }

        let mut past_values = Self::initial_past_values(layout)?;
        let prompt = self.prompt()?;
        let mut token_inputs = TokenInputs::new(&prompt)?;
        let mut tokens = Vec::with_capacity(self.bundle.max_length - prompt.len());
        let mut position = 0i64;
        for _ in 0..self.bundle.max_length - prompt.len() {
            {
                let (ids, pos) = token_inputs.current();
                for (idx, kind) in layout.input_kinds.iter().enumerate() {
                    match kind {
                        DecoderInputKind::InputIds => binding.bind_input(layout.input_names[idx].as_str(), ids).map_err(decode_err)?,
                        DecoderInputKind::PositionIds => binding.bind_input(layout.input_names[idx].as_str(), pos).map_err(decode_err)?,
                        DecoderInputKind::Past { .. } => {
                            let value = past_values[idx].as_ref().ok_or_else(|| AsrError::Decode(format!("Eingang {} fehlt", layout.input_names[idx])))?;
                            binding.bind_input(layout.input_names[idx].as_str(), value).map_err(decode_err)?;
                        }
                        DecoderInputKind::Static => {}
                    }
                }
            }
            let outputs = decoder.run_binding(&binding).map_err(decode_err)?;
            let mut token = None;
            for ((_, value), target) in outputs.into_iter().zip(layout.output_targets.iter()) {
                match *target {
                    DecoderOutputTarget::Logits => token = Self::decode_token_argmax(&value)?,
                    DecoderOutputTarget::Past(slot) => past_values[slot] = Some(value),
                    DecoderOutputTarget::Ignore => {}
                }
            }
            let token = token.ok_or_else(|| AsrError::Decode("Decoder ohne Logits".into()))? as i64;
            if token == self.bundle.eos_token_id {
                return Ok(Decoded { tokens, truncated: false });
            }
            tokens.push(token as u32);
            position += token_inputs.current_len() as i64;
            token_inputs.advance(token, position)?;
        }
        Ok(Decoded { tokens, truncated: true })
    }

    /// Text eines Stücks. Erreicht der Decoder die Token-Grenze, wird an der leisesten Stelle der Mitte geteilt und neu erkannt,
    /// damit hinten nichts still fehlt. Unter `MIN_SPLIT_SECONDS` bleibt nur der Teiltext: als unvollständig kennzeichnen.
    fn decode_chunk(&self, s: &mut Sessions, audio: &[f32], texts: &mut Vec<String>, incomplete: &mut Option<String>) -> Result<(), AsrError> {
        // weniger als zwei Rahmen: der Encoder kann damit nicht rechnen, und gesprochen ist darin nichts
        if audio.len() < 2 * self.bundle.hop_size {
            return Ok(());
        }
        let d = self.decode_tokens(s, audio)?;
        if d.truncated {
            if audio.len() >= MIN_SPLIT_SECONDS * self.bundle.sample_rate as usize {
                let (n, window) = (audio.len(), self.bundle.energy_window_samples);
                let cut = quietest_offset(audio, n / 4, 3 * n / 4, window).unwrap_or(n / 2);
                self.decode_chunk(s, &audio[..cut], texts, incomplete)?;
                return self.decode_chunk(s, &audio[cut..], texts, incomplete);
            }
            let reason = short_truncation_reason();
            eprintln!("tell: Cohere erreichte die Token-Grenze ohne Textende (unter {MIN_SPLIT_SECONDS} s); Erkennung gilt als unvollständig, Aufnahme und Teiltext bleiben gesichert");
            *incomplete = Some(reason);
        }
        let text = self.tokenizer.decode(&d.tokens, true).map_err(decode_err)?;
        let text = text.trim();
        if !text.is_empty() {
            texts.push(text.to_string());
        }
        Ok(())
    }
}

fn short_truncation_reason() -> String {
    format!("Cohere erreichte die Token-Grenze vor dem Textende bei einem Stück unter {MIN_SPLIT_SECONDS} s")
}

/// Join der Stücke; ein abgeschnittener Kurzabschnitt wird nie als vollständiger Erfolg zurückgegeben.
fn finish_transcription(texts: Vec<String>, incomplete: Option<String>) -> Result<String, AsrError> {
    let text = texts.join(" ");
    match incomplete {
        Some(reason) => Err(AsrError::Incomplete { text, reason }),
        None => Ok(text),
    }
}

impl AsrEngine for CohereOnnxEngine {
    fn name(&self) -> String {
        let provider = self.state.lock().unwrap_or_else(|e| e.into_inner()).provider;
        format!(
            "onnxruntime cohere-transcribe-2.0-nano ({} Threads, {}, {}, {})",
            self.threads,
            self.language.lock().unwrap_or_else(|e| e.into_inner()),
            self.mode.as_str(),
            provider.as_str()
        )
    }

    fn use_language(&self, language: &str) {
        if self.bundle.prompt(language, self.mode).is_some() {
            *self.language.lock().unwrap_or_else(|e| e.into_inner()) = language.into();
        }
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
        let mut guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let EngineState { sessions, provider } = &mut *guard;
        let result = run_with_cpu_fallback(
            provider,
            sessions,
            |s| {
                let mut texts = Vec::new();
                let mut incomplete = None;
                let b = &self.bundle;
                for (start, end) in chunk_ranges(samples, b.max_chunk_samples, b.boundary_search_samples, b.energy_window_samples) {
                    self.decode_chunk(s, &samples[start..end], &mut texts, &mut incomplete)?;
                }
                finish_transcription(texts, incomplete)
            },
            || {
                open_sessions(&self.env, &self.model_dir, self.threads as usize, ProviderChoice::Cpu).map(|(s, _)| s)
            },
        );
        // Der tatsächliche Provider (nach einem CPU-Rückfall) muss auch in den Sitzungen veröffentlicht sein.
        sessions.provider = *provider;
        result
    }

    /// Die Vorab-Erkennung schneidet an Pausen und an der Bundle-Chunk-Grenze (`max_chunk_samples`), damit während
    /// langer Diktate laufend Stücke committet werden. Der Offline-Pfad `transcribe_long` bleibt über `max_segment_seconds() == None`
    /// unverändert und nutzt weiterhin Coheres eigene `chunk_ranges`.
    fn stream_segment_seconds(&self) -> Option<f32> {
        Some(self.bundle.max_chunk_samples as f32 / self.bundle.sample_rate.max(1) as f32)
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
    fn directml_run_error_falls_back_to_cpu_once_and_cpu_errors_are_not_retried() {
        let mut provider = Provider::DirectMl;
        let mut label = "directml".to_string();
        let (mut attempts, mut rebuilds) = (0, 0);
        let text = run_with_cpu_fallback(
            &mut provider,
            &mut label,
            |label| {
                attempts += 1;
                if *label == "directml" {
                    Err(AsrError::Decode("DirectML-Gerät getrennt".into()))
                } else {
                    Ok(format!("Text über {label}"))
                }
            },
            || {
                rebuilds += 1;
                Ok("cpu".to_string())
            },
        )
        .unwrap();
        assert_eq!(text, "Text über cpu");
        assert_eq!((provider, label.as_str(), attempts, rebuilds), (Provider::Cpu, "cpu", 2, 1));

        // Reiner CPU-Fehler wird nicht wiederholt und baut keine neuen Sitzungen.
        let mut provider = Provider::Cpu;
        let mut attempts = 0;
        let err = run_with_cpu_fallback(
            &mut provider,
            &mut String::new(),
            |_| {
                attempts += 1;
                Err::<String, _>(AsrError::Decode("kaputt".into()))
            },
            || panic!("CPU-Fehler darf nicht neu bauen"),
        )
        .unwrap_err();
        assert!(matches!(err, AsrError::Decode(_)));
        assert_eq!((provider, attempts), (Provider::Cpu, 1));

        // Auch ein Panic im DirectML-Lauf führt auf CPU zurück statt die Zustellung abzubrechen.
        let mut provider = Provider::DirectMl;
        let mut label = "directml".to_string();
        let text = run_with_cpu_fallback(
            &mut provider,
            &mut label,
            |label| {
                if *label == "directml" {
                    panic!("DirectML-Panic");
                }
                Ok(format!("Text über {label}"))
            },
            || Ok("cpu".to_string()),
        )
        .unwrap();
        assert_eq!((text.as_str(), provider), ("Text über cpu", Provider::Cpu));

        // Auch ein gescheiterter CPU-Rückfall nach DirectML-Fehler wird sauber als Fehler gemeldet.
        let mut provider = Provider::DirectMl;
        let err = run_with_cpu_fallback::<String>(
            &mut provider,
            &mut "directml".to_string(),
            |_| Err(AsrError::Decode("DML weg".into())),
            || Err(AsrError::ModelLoad("CPU-Aufbau fehlgeschlagen".into())),
        )
        .unwrap_err();
        assert!(matches!(err, AsrError::ModelLoad(_)));
        assert_eq!(provider, Provider::DirectMl, "Provider bleibt bei fehlgeschlagenem Rückfall unverändert");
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

    fn test_bundle(feature_bins: usize) -> Bundle {
        Bundle {
            sample_rate: 16_000,
            feature_bins,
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
        }
    }

    fn test_frontend(feature_bins: usize) -> (Frontend, Bundle) {
        let b = test_bundle(feature_bins);
        let mut tables = vec![1.0f32; 400];
        for band in 0..feature_bins {
            let lo = 8 + band * 30;
            tables.extend((0..257).map(|f| if (lo..lo + 25).contains(&f) { 1.0 } else { 0.0 }));
        }
        let bytes: Vec<u8> = tables.iter().flat_map(|f| f.to_le_bytes()).collect();
        (Frontend::new(&bytes, &b).unwrap(), b)
    }

    #[test]
    fn row_major_frontend_matches_column_major_reference() {
        let (front, _) = test_frontend(3);
        let audio: Vec<f32> = (0..12_345)
            .map(|i| ((i * i) as f32 * 0.001).sin() * (i as f32 / 16_000.0) + 0.01 * ((i as f32) * 0.31).cos())
            .collect();
        let (mut row_major, frames, bins, valid) = front.log_mel(&audio);
        assert_eq!((frames, bins, valid), (78, 3, 77));
        let mut column_major = row_major.clone();
        for m in 0..bins {
            let column = || column_major.iter().skip(m).step_by(bins).take(valid);
            let mean = column().map(|v| f64::from(*v)).sum::<f64>() / valid.max(1) as f64;
            let variance = column().map(|v| (f64::from(*v) - mean).powi(2)).sum::<f64>() / valid.saturating_sub(1).max(1) as f64;
            let scale = variance.sqrt() + 1e-5;
            for (t, v) in column_major.iter_mut().skip(m).step_by(bins).enumerate() {
                *v = if t < valid { ((f64::from(*v) - mean) / scale) as f32 } else { 0.0 };
            }
        }
        normalize_row_major(&mut row_major, bins, valid);
        assert_eq!(row_major.len(), column_major.len());
        let mut max_diff = 0.0f32;
        for (a, b) in row_major.iter().zip(&column_major) {
            let d = (a - b).abs();
            if d > max_diff {
                max_diff = d;
            }
            assert!(d < 1e-5, "Abweichung {d}: {a} vs {b}");
        }
        assert!(max_diff < 1e-5, "maximale Abweichung {max_diff}");
        let features = front.features(&audio);
        assert_eq!(features.values.len(), row_major.len());
        for (a, b) in features.values.iter().zip(&row_major) {
            assert_eq!(a.to_bits(), b.to_bits(), "features() nutzt denselben Row-Major-Pfad");
        }
    }

    #[test]
    fn decoder_layout_resolves_past_slots_and_cross_attention_once() {
        let inputs = vec![
            ("input.input_ids".to_string(), vec![1, -1]),
            ("position_ids".to_string(), vec![1, -1]),
            ("cross_bias".to_string(), vec![1, 1, 1, -1]),
            ("past_key_values.0.key".to_string(), vec![1, 8, -1, 128]),
            ("past_key_values.0.value".to_string(), vec![1, 8, -1, 128]),
            ("past_key_values.1.key".to_string(), vec![1, 8, -1, 128]),
            ("past_key_values.1.value".to_string(), vec![1, 8, -1, 128]),
            ("cross_attention_kv.0.key".to_string(), vec![1, 8, -1, 128]),
        ];
        let outputs = vec![
            "output.logits".to_string(),
            "output.present.0.key".to_string(),
            "output.present.0.value".to_string(),
            "output.present.1.key".to_string(),
            "output.present.1.value".to_string(),
            "output.present.9.key".to_string(),
            "unused".to_string(),
        ];
        let layout = build_decoder_layout(inputs, outputs).unwrap();
        assert_eq!(
            layout.input_kinds,
            vec![
                DecoderInputKind::InputIds,
                DecoderInputKind::PositionIds,
                DecoderInputKind::Static,
                DecoderInputKind::Past { heads: 8, size: 128 },
                DecoderInputKind::Past { heads: 8, size: 128 },
                DecoderInputKind::Past { heads: 8, size: 128 },
                DecoderInputKind::Past { heads: 8, size: 128 },
                DecoderInputKind::Static,
            ]
        );
        assert_eq!(layout.input_canonical[0], "input_ids");
        assert_eq!(layout.input_canonical[2], "cross_bias");
        assert_eq!(layout.input_canonical[7], "cross_attention_kv.0.key");
        assert_eq!(
            layout.output_targets,
            vec![
                DecoderOutputTarget::Logits,
                DecoderOutputTarget::Past(3),
                DecoderOutputTarget::Past(4),
                DecoderOutputTarget::Past(5),
                DecoderOutputTarget::Past(6),
                DecoderOutputTarget::Ignore,
                DecoderOutputTarget::Ignore,
            ]
        );
        assert_eq!(layout.logits_output, Some(0));

        // kaputte KV-Form wird schon beim Aufbau abgewiesen
        let bad = vec![("past_key_values.0.key".to_string(), vec![1, 8, 0])];
        assert!(build_decoder_layout(bad, Vec::<String>::new()).is_err());
    }

    #[test]
    fn truncated_short_chunk_is_marked_incomplete_and_keeps_partial_text() {
        let err = finish_transcription(vec!["Hallo Welt".into()], Some(short_truncation_reason())).unwrap_err();
        match err {
            AsrError::Incomplete { text, reason } => {
                assert_eq!(text, "Hallo Welt");
                assert!(reason.contains("Token-Grenze") && reason.contains("unvollständig") || reason.contains("unter 5 s"), "{reason}");
            }
            other => panic!("{other:?}"),
        }
        assert_eq!(finish_transcription(vec!["ganz".into()], None).unwrap(), "ganz");
        // Ein DirectML-Fehler fällt auf CPU zurück; eine unvollständige Erkennung wird nicht als Provider-Fehler wiederholt.
        let mut provider = Provider::DirectMl;
        let mut attempts = 0;
        let mut rebuilds = 0;
        let err = run_with_cpu_fallback(
            &mut provider,
            &mut 0usize,
            |_| {
                attempts += 1;
                Err(AsrError::Incomplete { text: "Teil".into(), reason: "Grenze".into() })
            },
            || {
                rebuilds += 1;
                Ok(0usize)
            },
        )
        .unwrap_err();
        assert!(matches!(err, AsrError::Incomplete { .. }));
        assert_eq!((provider, attempts, rebuilds), (Provider::DirectMl, 1, 0));
    }

    #[test]
    fn failed_iobinding_is_remembered_for_the_session() {
        let mut unsupported = false;
        let (mut binding_calls, mut direct_calls) = (0, 0);
        let first = decode_with_fallback_memory(
            &mut unsupported,
            || {
                binding_calls += 1;
                Err::<&str, _>(AsrError::Decode("IoBinding nicht unterstützt".into()))
            },
            || {
                direct_calls += 1;
                Ok("direkt-1")
            },
        )
        .unwrap();
        assert_eq!((first, unsupported, binding_calls, direct_calls), ("direkt-1", true, 1, 1));
        let second = decode_with_fallback_memory(
            &mut unsupported,
            || {
                binding_calls += 1;
                Ok("gebunden")
            },
            || {
                direct_calls += 1;
                Ok("direkt-2")
            },
        )
        .unwrap();
        assert_eq!((second, binding_calls, direct_calls), ("direkt-2", 1, 2), "kein zweiter IoBinding-Versuch");
    }

    #[test]
    fn decoder_binding_failure_falls_back_to_direct_without_retrying_cpu_rebuild() {
        let (mut binding_calls, mut direct_calls) = (0, 0);
        let ok = decode_with_fallback(
            {
                binding_calls += 1;
                Err(AsrError::Decode("IoBinding nicht unterstützt".into()))
            },
            || {
                direct_calls += 1;
                Ok("direkt".to_string())
            },
        )
        .unwrap();
        assert_eq!((ok.as_str(), binding_calls, direct_calls), ("direkt", 1, 1));

        let (mut binding_calls, mut direct_calls) = (0, 0);
        let ok = decode_with_fallback(
            {
                binding_calls += 1;
                Ok("gebunden".to_string())
            },
            || {
                direct_calls += 1;
                Ok("direkt".to_string())
            },
        )
        .unwrap();
        assert_eq!((ok.as_str(), binding_calls, direct_calls), ("gebunden", 1, 0));

        let (mut binding_calls, mut direct_calls) = (0, 0);
        let err = decode_with_fallback::<String>(
            {
                binding_calls += 1;
                Err(AsrError::Decode("Bindung kaputt".into()))
            },
            || {
                direct_calls += 1;
                Err(AsrError::Decode("DirectML-Gerät weg".into()))
            },
        )
        .unwrap_err();
        assert!(matches!(err, AsrError::Decode(_)) && err.to_string().contains("DirectML"));
        assert_eq!((binding_calls, direct_calls), (1, 1));
    }
}
