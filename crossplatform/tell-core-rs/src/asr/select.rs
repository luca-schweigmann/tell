//! Welche Erkennung läuft: Parakeet (Standard) oder Cohere Transcribe 2.0 Nano (`asr-engine`). Fehlt für Cohere etwas
//! (Feature, Modelldateien, ONNX Runtime) oder lädt es nicht, übernimmt Parakeet, damit kein Diktat liegen bleibt.

use super::{AsrError, SharedEngine};
use std::path::{Path, PathBuf};

pub const ENGINE_PARAKEET: &str = "parakeet";
pub const ENGINE_COHERE: &str = "cohere-nano";
/// Ordnername unter `models/`
pub const COHERE_MODEL_NAME: &str = "cohere-transcribe-2.0-nano-onnx";
/// Entpacktes Bundle: die drei Graphen brauchen ihre `.data`-Gewichte daneben
pub const COHERE_FILES: [&str; 9] = [
    "config.json",
    "frontend.f32",
    "tokenizer.json",
    "encoder/model.onnx",
    "encoder/model.onnx.data",
    "cache_init/model.onnx",
    "cache_init/model.onnx.data",
    "decoder/model.onnx",
    "decoder/model.onnx.data",
];
pub const COHERE_LANGUAGES: [&str; 15] = ["auto", "ar", "de", "el", "en", "es", "fr", "it", "ja", "ko", "nl", "pl", "pt", "vi", "zh"];
/// Ob diese Binärdatei die Cohere-Erkennung enthält
pub const COHERE_BUILT: bool = cfg!(feature = "cohere-onnx");
/// Ob diese Binärdatei überhaupt eine Erkennung enthält
pub const ENGINE_BUILT: bool = cfg!(any(feature = "sherpa", feature = "cohere-onnx"));

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum CohereMode {
    /// Versprecher und Füllwörter weglassen
    #[default]
    Clean,
    /// wie gesprochen
    Verbatim,
}

impl CohereMode {
    pub fn as_str(self) -> &'static str {
        match self {
            CohereMode::Clean => "clean",
            CohereMode::Verbatim => "verbatim",
        }
    }
    pub fn parse(s: &str) -> Self {
        if s == "verbatim" {
            CohereMode::Verbatim
        } else {
            CohereMode::Clean
        }
    }
}

/// (Datei, vorhanden)
pub fn cohere_files(dir: &Path) -> Vec<(PathBuf, bool)> {
    COHERE_FILES.iter().map(|f| (dir.join(f), dir.join(f).is_file())).collect()
}

pub fn cohere_complete(dir: &Path) -> bool {
    cohere_files(dir).iter().all(|(_, ok)| *ok)
}

#[derive(Debug, Clone)]
pub struct EngineSpec {
    /// Wert von `asr-engine`
    pub engine: String,
    pub parakeet_dir: PathBuf,
    pub cohere_dir: PathBuf,
    /// ONNX-Runtime-Bibliothek im Datenordner (`<home>/runtime/…`), nur für Cohere
    pub runtime: PathBuf,
    pub threads: i32,
    pub language: String,
    pub mode: CohereMode,
}

impl EngineSpec {
    pub fn wants_cohere(&self) -> bool {
        self.engine == ENGINE_COHERE
    }

    /// Warum Cohere hier nicht laufen kann (`None`: bereit). Lädt dafür höchstens die ONNX Runtime, nie das Modell.
    pub fn cohere_problem(&self) -> Option<String> {
        #[cfg(not(feature = "cohere-onnx"))]
        return Some("diese Binärdatei ist ohne Feature `cohere-onnx` gebaut".into());
        #[cfg(feature = "cohere-onnx")]
        {
            let missing: Vec<String> = cohere_files(&self.cohere_dir)
                .into_iter()
                .filter(|(_, ok)| !ok)
                .map(|(p, _)| p.strip_prefix(&self.cohere_dir).unwrap_or(&p).display().to_string())
                .collect();
            if !missing.is_empty() {
                let packed = self.cohere_dir.join("encoder").join("model.onnx.data.bsgz").is_file();
                let hint = if packed { " (Bundle noch gepackt: erst entpacken, siehe README)" } else { "" };
                return Some(format!("in {} fehlt {}{hint}", self.cohere_dir.display(), missing.join(", ")));
            }
            super::cohere::probe_runtime(Some(&self.runtime)).err()
        }
    }
}

pub struct Loaded {
    pub engine: SharedEngine,
    /// Gesetzt, wenn Cohere verlangt war und Parakeet eingesprungen ist
    pub fallback: Option<String>,
}

#[cfg(feature = "sherpa")]
fn load_parakeet(spec: &EngineSpec) -> Result<SharedEngine, AsrError> {
    let mut c = super::SherpaConfig::new(&spec.parakeet_dir);
    c.num_threads = spec.threads;
    Ok(std::sync::Arc::new(super::SherpaOnnxEngine::new(&c)?))
}

#[cfg(not(feature = "sherpa"))]
fn load_parakeet(_spec: &EngineSpec) -> Result<SharedEngine, AsrError> {
    Err(AsrError::Unavailable("ohne Feature `sherpa` gebaut".into()))
}

#[cfg(feature = "cohere-onnx")]
fn load_cohere(spec: &EngineSpec) -> Result<SharedEngine, String> {
    if let Some(why) = spec.cohere_problem() {
        return Err(why);
    }
    let c = super::CohereOnnxConfig {
        model_dir: spec.cohere_dir.clone(),
        threads: spec.threads,
        language: spec.language.clone(),
        mode: spec.mode,
        runtime: Some(spec.runtime.clone()),
    };
    Ok(std::sync::Arc::new(super::CohereOnnxEngine::new(&c).map_err(|e| e.to_string())?))
}

#[cfg(not(feature = "cohere-onnx"))]
fn load_cohere(spec: &EngineSpec) -> Result<SharedEngine, String> {
    Err(spec.cohere_problem().unwrap_or_default())
}

pub fn load_engine(spec: &EngineSpec) -> Result<Loaded, AsrError> {
    select(spec, || load_parakeet(spec))
}

/// Im Dienst bleibt Parakeet nach dem letzten Diktat so lange warm wie auf dem Mac.
#[cfg(any(target_os = "linux", windows))]
pub fn load_service_engine(spec: &EngineSpec) -> Result<Loaded, AsrError> {
    select(spec, || {
        let spec = spec.clone();
        super::idle::load(std::time::Duration::from_secs(60), move || load_parakeet(&spec))
    })
}

fn select(spec: &EngineSpec, parakeet: impl FnOnce() -> Result<SharedEngine, AsrError>) -> Result<Loaded, AsrError> {
    if !spec.wants_cohere() {
        return Ok(Loaded { engine: parakeet()?, fallback: None });
    }
    let why = match load_cohere(spec) {
        Ok(engine) => return Ok(Loaded { engine, fallback: None }),
        Err(why) => why,
    };
    match parakeet() {
        Ok(engine) => {
            let note = format!("Cohere nicht nutzbar, Parakeet übernimmt: {why}");
            eprintln!("tell: {note}");
            Ok(Loaded { engine, fallback: Some(note) })
        }
        Err(e) => Err(AsrError::Unavailable(format!("Cohere nicht nutzbar: {why}; Parakeet ebenfalls nicht: {e}"))),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn spec(dir: &Path, engine: &str) -> EngineSpec {
        EngineSpec {
            engine: engine.into(),
            parakeet_dir: dir.join("parakeet"),
            cohere_dir: dir.join(COHERE_MODEL_NAME),
            runtime: dir.join("runtime"),
            threads: 1,
            language: "auto".into(),
            mode: CohereMode::Clean,
        }
    }

    #[test]
    fn missing_cohere_falls_back_and_names_both_problems_without_parakeet() {
        let d = tempfile::tempdir().unwrap();
        assert!(!cohere_complete(d.path()));
        let s = spec(d.path(), ENGINE_COHERE);
        assert!(s.cohere_problem().is_some());
        let e = load_engine(&s).err().expect("ohne Modelle lädt nichts").to_string();
        assert!(e.contains("Cohere nicht nutzbar") && e.contains("Parakeet ebenfalls nicht"), "{e}");
        let e = load_engine(&spec(d.path(), ENGINE_PARAKEET)).err().unwrap().to_string();
        assert!(!e.contains("Cohere"), "{e}");
    }

    #[test]
    fn complete_means_all_graphs_with_weights() {
        let d = tempfile::tempdir().unwrap();
        for f in COHERE_FILES {
            std::fs::create_dir_all(d.path().join(f).parent().unwrap()).unwrap();
            std::fs::write(d.path().join(f), b"x").unwrap();
        }
        assert!(cohere_complete(d.path()));
        std::fs::remove_file(d.path().join("decoder/model.onnx.data")).unwrap();
        assert!(!cohere_complete(d.path()));
        assert_eq!(CohereMode::parse("verbatim"), CohereMode::Verbatim);
        assert_eq!(CohereMode::parse("irgendwas"), CohereMode::Clean);
    }
}
