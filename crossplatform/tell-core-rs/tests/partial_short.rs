//! Schreibfehler schon unterhalb von 250 ms Audio: gespeicherte Samples dürfen nie verworfen werden.
#![cfg(unix)]

use std::sync::{Arc, Mutex};
use std::time::Duration;
use tell_core::asr::MockAsr;
use tell_core::daemon::{request, Daemon, Services, StopCapture};
use tell_core::platform::{InjectError, TextInjector};
use tell_core::recorder::RecordingStore;

#[derive(Clone, Default)]
struct DummyInjector;
impl TextInjector for DummyInjector {
    fn name(&self) -> &'static str {
        "dummy"
    }
    fn insert(&self, _text: &str) -> Result<(), InjectError> {
        Ok(())
    }
}

#[test]
fn short_partial_recording_is_preserved_on_write_failure() {
    // Limit unterhalb von 250 ms (8044 B), aber groß genug für Kopf + ersten Block (3244 B)
    const LIMIT: u64 = 4096;
    let orig_limit = unsafe {
        libc::signal(libc::SIGXFSZ, libc::SIG_IGN);
        let mut l: libc::rlimit = std::mem::zeroed();
        libc::getrlimit(libc::RLIMIT_FSIZE, &mut l);
        let orig = l;
        l.rlim_cur = LIMIT as _;
        assert_eq!(libc::setrlimit(libc::RLIMIT_FSIZE, &l), 0);
        orig
    };
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("run/tell.sock");
    let rec_dir = dir.path().join("recordings");
    let hints: Arc<Mutex<Vec<String>>> = Arc::default();
    let hints_ref = hints.clone();
    // 2 Blöcke à 1600 Samples (3200 B): Block 1 passt (< 4096 B), Block 2 scheitert mit EFBIG (< 250 ms insgesamt)
    let pcm = vec![1500i16; 3200];
    let d = Daemon::bind(&socket, Services {
        recordings: rec_dir.clone(),
        load_engine: Box::new(|| Ok(Arc::new(MockAsr::text("kurz")))),
        capture: Box::new(move |mut on_block| {
            let pcm = pcm.clone();
            let t = std::thread::spawn(move || pcm.chunks(1600).for_each(&mut *on_block));
            let stop: StopCapture = Box::new(move || t.join().map_err(|_| "weg".into()));
            Ok(stop.into())
        }),
        post: Box::new(|raw| raw.to_string()),
        injector: Box::new(DummyInjector),
        notify: Box::new(move |m| hints_ref.lock().unwrap().push(m.into())),
        patience: Duration::from_secs(10),
    })
    .unwrap();
    let stopper = d.stopper();
    let thread = std::thread::spawn(move || d.run());

    assert_eq!(request(&socket, "start").unwrap()["state"], "recording");
    let store = RecordingStore::new(&rec_dir);
    let deadline = std::time::Instant::now() + Duration::from_secs(20);
    while store.pending().is_empty() || hints.lock().unwrap().is_empty() {
        assert!(std::time::Instant::now() < deadline, "Teilaufnahme wurde nicht rechtzeitig gesichert und gemeldet");
        std::thread::sleep(Duration::from_millis(10));
    }
    stopper.stop();
    thread.join().unwrap().unwrap();

    let recovered = store.recover().unwrap();
    // Ursprüngliches Dateigrößen-Limit vor der Test-Ausgabe wiederherstellen (wichtig, wenn stdout in eine Logdatei läuft).
    unsafe {
        libc::setrlimit(libc::RLIMIT_FSIZE, &orig_limit);
    }
    assert_eq!(recovered.len(), 1, "kurze Teilaufnahme nach Schreibfehler muss erhalten bleiben");
    let wav = tell_core::wav::read_pcm16(&recovered[0].wav).unwrap();
    assert!(wav.samples.len() >= 1600, "gesicherte Samples bleiben lesbar: {}", wav.samples.len());
}
