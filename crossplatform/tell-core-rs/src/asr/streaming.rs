//! Erkennen während des Sprechens, eine Erkennung zur Zeit und eine Zeitgrenze für hängende Erkennung, für Linux-Dienst und
//! Windows gleich.
//!
//! `Early` erkennt schon während der Aufnahme fertige Stücke, mit denselben Schnitten in Sprechpausen wie `transcribe_long`
//! danach; `Continued` erkennt nach dem Loslassen nur den Rest. Gleicher Text, nach 20 Minuten Diktat bleibt nur das letzte
//! Stück zu tun. `DecodeGate` lässt nie zwei Erkennungen gleichzeitig rechnen (ein 2-Kern-Rechner fährt sonst doppelt so viele
//! Threads wie Kerne): Zustellen und Nachholen warten darauf, die Vorab-Erkennung greift nur zu, wenn niemand wartet.
//! `Watchdog` bricht ein hängendes Stück ab, damit es kein späteres Diktat blockiert; die Aufnahme bleibt dabei gesichert.

use super::{transcribe_long, AsrEngine, AsrError};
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
    fn transcribe(&self, samples: &[f32], rate: u32) -> Result<String, AsrError> {
        let _turn = self.gate.hold();
        transcribe_long(self.inner, samples, rate)
    }
}

// MARK: Vorab-Erkennung

/// Schon erkannte Stücke vom Anfang der Aufnahme
#[derive(Debug, Default)]
pub struct Early {
    samples: usize,
    texts: Vec<String>,
    hung: bool,
}

impl Early {
    /// Erkannte Samples vom Anfang
    pub fn samples(&self) -> usize {
        self.samples
    }

    /// Ein Stück hat die Zeitgrenze überschritten: die Engine hängt, nach dem Loslassen wird sie nicht noch einmal gefragt
    pub fn hung(&self) -> bool {
        self.hung
    }

    /// Nimmt Blöcke, bis der Sender fällt (Ende der Aufnahme). `engine` liefert die Erkennung, sobald sie geladen ist; bis dahin
    /// wird nur gesammelt, ebenso solange `gate` belegt ist. Scheitert ein Stück, hört das Vorab-Erkennen auf, der Durchgang nach
    /// dem Loslassen holt den Rest nach.
    pub fn run(engine: &dyn Fn() -> Option<SharedEngine>, blocks: Receiver<Vec<i16>>, rate: u32, gate: Option<&DecodeGate>) -> Self {
        let mut done = Early::default();
        let mut open: Vec<f32> = Vec::new();
        let mut stopped = false;
        for block in blocks {
            if stopped {
                continue;
            }
            open.extend(crate::wav::to_f32(&block));
            let Some(engine) = engine() else { continue };
            let Some(max) = engine.max_segment_seconds() else { continue };
            let max = ((max * rate as f32) as usize).max(rate as usize);
            while open.len() > max && !stopped {
                let turn = match gate {
                    Some(g) => match g.try_hold() {
                        Some(t) => Some(t),
                        None => break, // Zustellung hat Vorrang; beim nächsten Block wieder versuchen
                    },
                    None => None,
                };
                let first = FirstPiece { engine: &*engine, got: Mutex::new(None) };
                let result = transcribe_long(&first, &open[..=max], rate);
                drop(turn);
                match (result, first.got.into_inner().unwrap()) {
                    (Ok(_), Some((len, text))) => {
                        done.samples += len;
                        done.texts.push(text);
                        open.drain(..len);
                    }
                    (Err(AsrError::Hung(_)), _) => (done.hung, stopped) = (true, true),
                    _ => stopped = true,
                }
            }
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
    fn transcribe(&self, samples: &[f32], rate: u32) -> Result<String, AsrError> {
        let mut got = self.got.lock().unwrap();
        if got.is_none() {
            *got = Some((samples.len(), self.engine.transcribe(samples, rate)?));
        }
        Ok(String::new())
    }
    fn max_segment_seconds(&self) -> Option<f32> {
        self.engine.max_segment_seconds()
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
}

impl AsrEngine for Continued {
    fn name(&self) -> String {
        self.engine.name()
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
            early.texts.push(transcribe_long(&*self.engine, rest, rate)?);
        }
        let parts: Vec<&str> = early.texts.iter().map(|t| t.trim()).filter(|t| !t.is_empty()).collect();
        Ok(parts.join(" "))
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
}

impl Watchdog {
    pub fn new(inner: SharedEngine, patience: Duration) -> Self {
        Self { inner, patience, hung: AtomicBool::new(false) }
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

    fn transcribe(&self, samples: &[f32], rate: u32) -> Result<String, AsrError> {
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

    fn max_segment_seconds(&self) -> Option<f32> {
        self.inner.max_segment_seconds()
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
}
