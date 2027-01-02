//! Parakeet im Hintergrunddienst. Ein zweites Diktat im Warmfenster nutzt dasselbe Modell.

use super::{AsrEngine, AsrError, LanguageSelection, SharedEngine};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{sync_channel, Receiver, RecvTimeoutError, SyncSender};
use std::sync::{Arc, Mutex, Weak};
use std::time::Duration;

struct Idle {
    engine: Mutex<Option<SharedEngine>>,
    reload: Box<dyn Fn() -> Result<SharedEngine, AsrError> + Send + Sync>,
    resident: AtomicBool,
    wake: SyncSender<()>,
    name: String,
    segment: Option<f32>,
    languages: LanguageSelection,
}

pub(super) fn load(
    timeout: Duration,
    load: impl Fn() -> Result<SharedEngine, AsrError> + Send + Sync + 'static,
) -> Result<SharedEngine, AsrError> {
    let first = load()?;
    let (wake, requests) = sync_channel(1);
    let service = Arc::new(Idle {
        engine: Mutex::new(Some(first.clone())),
        reload: Box::new(load),
        resident: AtomicBool::new(true),
        wake,
        name: first.name(),
        segment: first.max_segment_seconds(),
        languages: first.languages(),
    });
    let owner = Arc::downgrade(&service);
    if std::thread::Builder::new().name("tell-asr-idle".into()).spawn(move || Idle::run(owner, requests, timeout)).is_err() {
        return Ok(first);
    }
    Ok(service)
}

impl Idle {
    fn ensure<'a>(&self, slot: &'a mut Option<SharedEngine>) -> Result<&'a SharedEngine, AsrError> {
        if let Some(engine) = slot {
            return Ok(engine);
        }
        let engine = (self.reload)()?;
        self.resident.store(true, Ordering::Relaxed);
        Ok(slot.insert(engine))
    }

    fn run(owner: Weak<Self>, requests: Receiver<()>, timeout: Duration) {
        let mut warm = true;
        loop {
            let event = if warm {
                requests.recv_timeout(timeout)
            } else {
                requests.recv().map_err(|_| RecvTimeoutError::Disconnected)
            };
            if matches!(event, Err(RecvTimeoutError::Disconnected)) {
                return;
            }
            let Some(service) = owner.upgrade() else { return };
            let mut slot = service.engine.lock().unwrap_or_else(|e| e.into_inner());
            // Eine Erkennung kann die Frist überschreiten. Sie meldet sich vor der Freigabe der Sperre.
            if event.is_ok() || requests.try_recv().is_ok() {
                // Vorladen ist optional. Bei einem Fehler versucht es transcribe erneut und meldet den Grund.
                let _ = service.ensure(&mut slot);
            } else {
                drop(slot.take());
                #[cfg(all(feature = "sherpa", target_os = "linux", target_env = "gnu"))]
                // SAFETY: glibc gibt nur freie Seiten an das System zurück. Null lässt keinen Reserveblock stehen.
                unsafe { libc::malloc_trim(0); }
                service.resident.store(false, Ordering::Relaxed);
            }
            warm = slot.is_some();
        }
    }
}

impl AsrEngine for Idle {
    fn name(&self) -> String {
        self.name.clone()
    }

    fn languages(&self) -> LanguageSelection {
        self.languages.clone()
    }

    fn max_segment_seconds(&self) -> Option<f32> {
        self.segment
    }

    fn model_loaded(&self) -> bool {
        self.resident.load(Ordering::Relaxed)
    }

    fn prepare(&self) {
        let _ = self.wake.try_send(());
    }

    fn transcribe(&self, samples: &[f32], rate: u32) -> Result<String, AsrError> {
        let mut slot = self.engine.lock().unwrap_or_else(|e| e.into_inner());
        let result = self.ensure(&mut slot)?.transcribe(samples, rate);
        self.prepare();
        result
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::asr::{Early, MockAsr, Watchdog};
    use std::sync::atomic::AtomicUsize;
    use std::sync::mpsc::channel;
    use std::time::Instant;

    const LIMIT: Duration = Duration::from_secs(8);

    fn wait_for_release(engine: &SharedEngine) {
        let start = Instant::now();
        while engine.model_loaded() {
            assert!(start.elapsed() < LIMIT, "Das Modell blieb im Leerlauf geladen");
            std::thread::sleep(Duration::from_millis(5));
        }
    }

    #[test]
    fn idle_releases_the_model_and_a_failed_reload_can_be_retried() {
        let (seen, models) = channel();
        let loads = AtomicUsize::new(0);
        let service = load(Duration::from_millis(50), move || {
            if loads.fetch_add(1, Ordering::Relaxed) == 1 {
                return Err(AsrError::ModelMissing("encoder".into()));
            }
            let model = Arc::new(MockAsr::text("Hallo").with_max_segment(30.0));
            seen.send(Arc::downgrade(&model)).unwrap();
            Ok(model)
        }).unwrap();
        let original = models.recv_timeout(LIMIT).unwrap();
        wait_for_release(&service);
        assert!(original.upgrade().is_none());
        assert_eq!(service.name(), "mock");
        assert_eq!(service.stream_segment_seconds(), Some(30.0));
        assert!(matches!(service.transcribe(&[0.1; 1600], 16000), Err(AsrError::ModelMissing(_))));
        assert!(!service.model_loaded());
        assert_eq!(service.transcribe(&[0.1; 1600], 16000).unwrap(), "Hallo");
        let reloaded = models.recv_timeout(LIMIT).unwrap();
        wait_for_release(&service);
        assert!(reloaded.upgrade().is_none());
    }

    #[test]
    fn first_audio_starts_one_reload_without_blocking_capture_or_status() {
        let (started, loading) = channel();
        let (resume, wait) = channel();
        let wait = Mutex::new(wait);
        let loads = AtomicUsize::new(0);
        let service = load(Duration::from_millis(300), move || {
            let count = loads.fetch_add(1, Ordering::Relaxed);
            if count == 1 {
                started.send(()).unwrap();
                wait.lock().unwrap().recv_timeout(LIMIT).unwrap();
            }
            Ok(Arc::new(MockAsr::text(&count.to_string()).with_max_segment(30.0)))
        }).unwrap();
        wait_for_release(&service);
        let dog = Arc::new(Watchdog::new(service.clone(), LIMIT));
        let (tx, blocks) = channel();
        let (done, captured) = channel();
        let capture = std::thread::spawn(move || {
            let _ = Early::run(&|| Some(dog.clone()), blocks, 16000, None);
            done.send(()).unwrap();
        });
        tx.send(vec![0; 320]).unwrap();
        loading.recv_timeout(LIMIT).unwrap();
        drop(tx);
        captured.recv_timeout(LIMIT).unwrap();
        capture.join().unwrap();
        assert!(!service.model_loaded());
        let next = service.clone();
        let decode = std::thread::spawn(move || next.transcribe(&[0.1; 1600], 16000));
        resume.send(()).unwrap();
        assert_eq!(decode.join().unwrap().unwrap(), "1");
    }

    #[test]
    fn idle_timeout_starts_again_after_a_busy_decode() {
        struct Busy {
            entered: std::sync::mpsc::Sender<()>,
            resume: Arc<Mutex<Receiver<()>>>,
            dropped: std::sync::mpsc::Sender<Instant>,
        }

        impl AsrEngine for Busy {
            fn name(&self) -> String { "busy".into() }
            fn transcribe(&self, _: &[f32], _: u32) -> Result<String, AsrError> {
                self.entered.send(()).unwrap();
                self.resume.lock().unwrap().recv_timeout(LIMIT).unwrap();
                Ok("fertig".into())
            }
        }

        impl Drop for Busy {
            fn drop(&mut self) {
                let _ = self.dropped.send(Instant::now());
            }
        }

        let timeout = Duration::from_millis(100);
        let (entered, busy) = channel();
        let (finish, resume) = channel();
        let resume = Arc::new(Mutex::new(resume));
        let (dropped, released) = channel();
        let service = load(timeout, move || {
            Ok(Arc::new(Busy { entered: entered.clone(), resume: resume.clone(), dropped: dropped.clone() }))
        }).unwrap();
        let decoder = service.clone();
        let worker = std::thread::spawn(move || decoder.transcribe(&[0.1; 1600], 16000));
        busy.recv_timeout(LIMIT).unwrap();
        while released.try_recv().is_ok() {}
        assert!(matches!(released.recv_timeout(timeout * 2), Err(RecvTimeoutError::Timeout)));
        let start = Instant::now();
        finish.send(()).unwrap();
        assert_eq!(worker.join().unwrap().unwrap(), "fertig");
        assert!(released.recv_timeout(LIMIT).unwrap().duration_since(start) >= timeout);
    }
}
