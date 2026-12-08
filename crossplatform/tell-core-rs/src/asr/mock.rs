use super::{AsrEngine, AsrError};
use std::sync::Mutex;

/// Test-Engine: liefert feste Texte oder Fehler und merkt sich die Aufrufe. Braucht kein Modell.
pub struct MockAsr {
    script: Mutex<Vec<Result<String, String>>>,
    calls: Mutex<Vec<usize>>,
    max_segment: Option<f32>,
}

impl MockAsr {
    /// Immer derselbe Text
    pub fn text(t: &str) -> Self {
        Self { script: Mutex::new(vec![Ok(t.to_string())]), calls: Mutex::new(vec![]), max_segment: None }
    }

    /// Immer derselbe Fehler (z. B. „Modell lädt nicht“)
    pub fn failing(message: &str) -> Self {
        Self { script: Mutex::new(vec![Err(message.to_string())]), calls: Mutex::new(vec![]), max_segment: None }
    }

    /// Reihenfolge von Antworten (die letzte wiederholt sich)
    pub fn scripted(script: Vec<Result<String, String>>) -> Self {
        Self { script: Mutex::new(script), calls: Mutex::new(vec![]), max_segment: None }
    }

    pub fn with_max_segment(mut self, seconds: f32) -> Self {
        self.max_segment = Some(seconds);
        self
    }

    /// Länge (Samples) jedes bisherigen `transcribe`-Aufrufs
    pub fn calls(&self) -> Vec<usize> {
        self.calls.lock().unwrap().clone()
    }
}

impl AsrEngine for MockAsr {
    fn name(&self) -> String {
        "mock".into()
    }

    fn transcribe(&self, samples: &[f32], _sample_rate: u32) -> Result<String, AsrError> {
        self.calls.lock().unwrap().push(samples.len());
        let mut s = self.script.lock().unwrap();
        let next = if s.len() > 1 { s.remove(0) } else { s[0].clone() };
        next.map_err(AsrError::Decode)
    }

    fn max_segment_seconds(&self) -> Option<f32> {
        self.max_segment
    }
}
