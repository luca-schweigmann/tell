//! Locking for the JNI entry points. Recognition can take minutes, so it runs
//! under its own lock and never keeps the library or recorder waiting.
//! Order: model before data. Nothing waits for the model while holding the data.
use super::{Request, Result, Step, Tell};
use serde_json::Value;
use std::path::Path;
use std::sync::{Mutex, PoisonError};
use tell_core::asr::AsrEngine;

pub struct Runtime<M> {
    model: Mutex<Option<M>>,
    data: Mutex<Option<Tell>>,
}

impl<M> Runtime<M> {
    pub const fn new() -> Self {
        Self {
            model: Mutex::new(None),
            data: Mutex::new(None),
        }
    }

    /// Opens the library on first use and refuses a second home.
    pub fn open<T>(&self, home: &Path, op: impl FnOnce(&mut Tell) -> Result<T>) -> Result<T> {
        let mut data = self.data.lock().map_err(|_| "native")?;
        if data.is_none() {
            *data = Some(Tell::open(home)?);
        }
        let tell = data.as_mut().ok_or("storage")?;
        if tell.home != home {
            return Err("path");
        }
        op(tell)
    }

    pub fn request(
        &self,
        home: &Path,
        request: Request,
        engine: impl for<'a> FnOnce(&'a mut Option<M>, &Path) -> Result<&'a dyn AsrEngine>,
    ) -> Result<Value> {
        // Prepare only once the decoder is free. A second request for the same
        // recording then sees the finished text instead of decoding it again.
        let mut model = if request.transcribes() {
            Some(self.model.lock().map_err(|_| "native")?)
        } else {
            None
        };
        match (self.open(home, |tell| tell.prepare(request))?, &mut model) {
            (Step::Done(value), _) => Ok(value),
            (Step::Transcribe(job), Some(model)) => job.run(engine(model, &home.join("parakeet"))?),
            (Step::Transcribe(_), None) => Err("native"),
        }
    }

    pub fn append(&self, id: &str, samples: &[i16]) -> Result<()> {
        let mut data = self.data.lock().map_err(|_| "native")?;
        data.as_mut().ok_or("session")?.append(id, samples)
    }

    /// Waits for a running recognition. Also works after a panic in one: an
    /// empty slot is a valid state again.
    pub fn unload(&self) {
        let mut slot = self.model.lock().unwrap_or_else(PoisonError::into_inner);
        let model = slot.take();
        self.model.clear_poison();
        drop(slot);
        drop(model);
    }
}
