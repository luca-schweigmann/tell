//! Mikrofon über WASAPI (Shared Mode). Windows wandelt selbst nach 16 kHz/mono/16 Bit (`AUTOCONVERTPCM`), Tell rechnet also
//! nichts um. Das Gerät wird beim Start geöffnet und bleibt vorbereitet, damit beim Tastendruck nur noch `Start` läuft. Mit
//! Vorpuffer (`pre-roll`) läuft es nach einem Diktat am Netzteil 60 Sekunden weiter und hält die letzten Millisekunden in einem
//! Ring, wie Tell macOS 5.5.6: das nächste Diktat beginnt mit ihnen, die erste Silbe fehlt nie. Auf Akku, im Energiesparmodus, bei
//! gesperrter Sitzung, dunklem Bildschirm und im Ruhezustand bleibt das Mikrofon nie offen (`crate::power`, `win/powerwatch.rs`),
//! damit Windows ungestört in den Standby geht. Bluetooth-Mikrofone bleiben nie offen. Alle
//! COM-Objekte leben in einem eigenen Thread. Die Gerätewahl (alle Geräte samt Eigenschaften) läuft nicht bei jedem
//! Tastendruck, sondern nur, wenn sich Einstellung, Standardgerät oder Geräteliste ändern oder ein Gerät versagt hat.

use crate::power::{self, PreRollPolicy};
use crate::session::{is_bluetooth_enumerator, MicCapture, SAMPLE_RATE};
use std::collections::VecDeque;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{channel, Receiver, Sender, TryRecvError};
use std::sync::{Arc, Mutex};
use std::time::Instant;
use tell_core::platform::{choose_mic, ChoiceCache, MicDevice};
use tell_core::preroll::{samples_for, Ring};
use tell_core::recorder::SafeRecorder;
use wasapi::{AudioCaptureClient, AudioClient, Device, DeviceEnumerator, Direction, Handle, SampleType, StreamMode, WaveFormat};
use windows::core::GUID;
use windows::Win32::Foundation::PROPERTYKEY;
use windows::Win32::System::Com::StructuredStorage::{PropVariantClear, PropVariantToStringAlloc};
use windows::Win32::System::Com::{CoTaskMemFree, CoUninitialize, STGM_READ};

/// `PKEY_Device_EnumeratorName`
const ENUMERATOR_NAME: PROPERTYKEY = PROPERTYKEY { fmtid: GUID::from_u128(0xa45c254e_df1c_4efd_8020_67d146a850e0), pid: 24 };
/// Puffer des Geräts: groß genug, um kurze Hänger beim Schreiben auf die Platte zu überbrücken
const BUFFER_HNS: i64 = 2_000_000;
/// Blockgröße zur Platte (100 ms)
const BLOCK_BYTES: usize = SAMPLE_RATE as usize / 10 * 2;

/// Gewähltes Mikrofon (leer = automatisch), die Regel `avoid-bluetooth-mic` und `pre-roll` in ms, bei jedem Start frisch gelesen
pub type MicPrefs = Box<dyn Fn() -> (String, bool, i64) + Send>;

fn enumerator_name(device: &Device) -> Option<String> {
    // SAFETY: Aufruf im COM-Thread des Geräts; PROPVARIANT und der von COM angelegte String werden wieder freigegeben.
    unsafe {
        let store = device.as_immdevice().OpenPropertyStore(STGM_READ).ok()?;
        let mut prop = store.GetValue(&ENUMERATOR_NAME).ok()?;
        let name = PropVariantToStringAlloc(&prop).ok().map(|p| {
            let s = p.to_string().unwrap_or_default();
            CoTaskMemFree(Some(p.0.cast()));
            s
        });
        let _ = PropVariantClear(&mut prop);
        name
    }
}

/// COM für die Lebensdauer eines Threads. Jedes erfolgreiche `CoInitializeEx` (auch `S_FALSE`) braucht sein
/// `CoUninitialize`. Der Wächter ist die erste Variable seines Threads, fällt also zuletzt, wenn alle COM-Objekte
/// (Enumerator, Geräte, Clients) schon freigegeben sind.
struct Com(bool);

impl Com {
    fn mta() -> Com {
        Com(wasapi::initialize_mta().is_ok())
    }
}

impl Drop for Com {
    fn drop(&mut self) {
        if self.0 {
            // SAFETY: gleicht genau das erfolgreiche `CoInitializeEx` dieses Threads aus.
            unsafe { CoUninitialize() };
        }
    }
}

/// Alle aktiven Mikrofone. Muss in einem Thread laufen, der COM initialisiert hat (`Com::mta`).
fn list(enumerator: &DeviceEnumerator) -> Result<Vec<MicDevice>, String> {
    let default_id = enumerator.get_default_device(Direction::Capture).ok().and_then(|d| d.get_id().ok());
    let collection = enumerator.get_device_collection(Direction::Capture).map_err(|e| e.to_string())?;
    let mut out = Vec::new();
    for device in &collection {
        let Ok(device) = device else { continue };
        let Ok(id) = device.get_id() else { continue };
        out.push(MicDevice {
            name: device.get_friendlyname().unwrap_or_else(|_| id.clone()),
            bluetooth: enumerator_name(&device).map(|n| is_bluetooth_enumerator(&n)).unwrap_or(false),
            default: default_id.as_deref() == Some(id.as_str()),
            id,
        });
    }
    Ok(out)
}

/// Mikrofon-Liste für Selbsttest und Diagnose
pub fn list_mics() -> Result<Vec<MicDevice>, String> {
    std::thread::spawn(|| {
        let _com = Com::mta();
        let enumerator = DeviceEnumerator::new().map_err(|e| e.to_string())?;
        list(&enumerator)
    })
    .join()
    .unwrap_or_else(|_| Err("Mikrofon-Abfrage ist abgestürzt".into()))
}

struct Open {
    id: String,
    bluetooth: bool,
    client: AudioClient,
    capture: AudioCaptureClient,
    event: Handle,
}

fn open(enumerator: &DeviceEnumerator, want: &Want) -> Result<Open, String> {
    let id = want.id.as_str();
    let err = |e: wasapi::WasapiError| format!("Mikrofon lässt sich nicht öffnen ({e}).");
    let device = enumerator.get_device(id).map_err(err)?;
    let mut client = device.get_iaudioclient().map_err(err)?;
    let format = WaveFormat::new(16, 16, SampleType::Int, SAMPLE_RATE as usize, 1, None);
    let mode = StreamMode::EventsShared { autoconvert: true, buffer_duration_hns: BUFFER_HNS };
    client.initialize_client(&format, Direction::Capture, mode, None).map_err(err)?;
    let event = client.set_get_eventhandle().map_err(err)?;
    let capture = client.get_audiocaptureclient().map_err(err)?;
    Ok(Open { id: id.to_string(), bluetooth: want.bluetooth, client, capture, event })
}

/// Billiger Fingerabdruck der Mikrofone: Standardgerät und IDs (ohne Eigenschaften zu öffnen)
fn fingerprint(enumerator: &DeviceEnumerator) -> Option<String> {
    let default = enumerator.get_default_device(Direction::Capture).ok().and_then(|d| d.get_id().ok()).unwrap_or_default();
    let collection = enumerator.get_device_collection(Direction::Capture).ok()?;
    let mut ids: Vec<String> = (&collection).into_iter().filter_map(|d| d.ok()?.get_id().ok()).collect();
    ids.sort();
    Some(format!("{default}|{}", ids.join(",")))
}

/// Gerät für das nächste Diktat
#[derive(Clone)]
struct Want {
    id: String,
    bluetooth: bool,
    pre_roll_ms: i64,
}

fn wanted(enumerator: &DeviceEnumerator, prefs: &MicPrefs, cache: &mut ChoiceCache<Want>) -> Result<Want, String> {
    let (selected, avoid_bluetooth, pre_roll_ms) = prefs();
    let choose = || {
        let devices = list(enumerator)?;
        choose_mic(&devices, Some(&selected), avoid_bluetooth).map(|d| Want { id: d.id.clone(), bluetooth: d.bluetooth, pre_roll_ms }).map_err(|e| match e {
            tell_core::platform::MicError::NoDevice => "Kein Mikrofon gefunden. Bitte ein Mikrofon anschließen und in Windows unter Datenschutz → Mikrofon den Zugriff für Desktop-Apps erlauben.".to_string(),
            other => other.to_string(),
        })
    };
    let mut want = cache.get(&format!("{selected}|{avoid_bluetooth}"), fingerprint(enumerator), choose)?;
    want.pre_roll_ms = pre_roll_ms;
    Ok(want)
}

/// Vorbereitetes Gerät liefern; neu öffnen, wenn sich die Wahl geändert hat
fn ensure<'a>(dev: &'a mut Option<Open>, enumerator: &DeviceEnumerator, want: &Want) -> Result<&'a Open, String> {
    if dev.as_ref().map(|o| o.id != want.id).unwrap_or(true) {
        *dev = None;
        *dev = Some(open(enumerator, want)?);
    }
    Ok(dev.as_ref().expect("gerade gesetzt"))
}

fn samples(bytes: impl Iterator<Item = u8>) -> Vec<i16> {
    let bytes: Vec<u8> = bytes.collect();
    bytes.chunks_exact(2).map(|b| i16::from_le_bytes([b[0], b[1]])).collect()
}

fn flush(queue: &mut VecDeque<u8>, recorder: &mut SafeRecorder, tap: Option<&Sender<Vec<i16>>>, all: bool) -> Result<(), String> {
    while queue.len() >= BLOCK_BYTES || (all && queue.len() >= 2) {
        let n = queue.len().min(BLOCK_BYTES) & !1;
        let block = samples(queue.drain(..n));
        recorder.write_block(&block).map_err(|e| format!("Aufnahme lässt sich nicht schreiben ({e})."))?;
        if let Some(tap) = tap {
            let _ = tap.send(block);
        }
    }
    Ok(())
}

/// RMS und Spitzenwert der Bytes ab `from` (16 Bit little endian, ohne Allokation)
fn level_of(queue: &VecDeque<u8>, from: usize) -> (f32, i16) {
    let from = from & !1;
    let (mut sum, mut peak, mut n) = (0f64, 0i32, 0usize);
    let mut it = queue.range(from..);
    while let (Some(&lo), Some(&hi)) = (it.next(), it.next()) {
        let v = i16::from_le_bytes([lo, hi]) as i32;
        sum += (v * v) as f64;
        peak = peak.max(v.abs());
        n += 1;
    }
    if n == 0 {
        return (0.0, 0);
    }
    (((sum / n as f64).sqrt() / 32768.0) as f32, peak.min(i16::MAX as i32) as i16)
}

/// Gerät anhalten, damit es beim nächsten Diktat wieder starten kann; `false`: es ist unbrauchbar und wird neu geöffnet
fn halt(open: &Open) -> bool {
    open.client.stop_stream().is_ok() && open.client.reset_stream().is_ok()
}

/// Warmer Leerlauf nach einem Diktat: das Gerät läuft weiter und füllt den Vorpuffer
struct Warm {
    until: Instant,
    ring: Ring,
    queue: VecDeque<u8>,
}

/// Höchstens 100 ms warten und, was kam, in den Ring legen. `Err`: Gerät weg.
fn idle(open: &Open, warm: &mut Warm) -> Result<(), String> {
    if open.event.wait_for_event(100).is_ok() {
        drain(open, &mut warm.queue)?;
        let n = warm.queue.len() & !1;
        warm.ring.push(&samples(warm.queue.drain(..n)));
    }
    Ok(())
}

fn drain(open: &Open, queue: &mut VecDeque<u8>) -> Result<(), String> {
    loop {
        match open.capture.get_next_packet_size() {
            Ok(Some(n)) if n > 0 => {
                open.capture.read_from_device_to_deque(queue).map_err(|e| e.to_string())?;
            }
            Ok(_) => return Ok(()),
            Err(e) => return Err(e.to_string()),
        }
    }
}

/// Läuft, bis `stop` gesetzt ist. Liefert einen Hinweis, wenn die Aufnahme vorher abbrach; was bis dahin kam, ist geschrieben.
fn pump(open: &Open, recorder: &mut SafeRecorder, tap: Option<&Sender<Vec<i16>>>, stop: &AtomicBool) -> Option<String> {
    let mut queue = VecDeque::with_capacity(BLOCK_BYTES * 8);
    let mut silent_waits = 0;
    let mut warning = None;
    while !stop.load(Ordering::Relaxed) {
        if open.event.wait_for_event(100).is_err() {
            silent_waits += 1;
            if silent_waits >= 30 {
                warning = Some("Das Mikrofon liefert keinen Ton mehr. Was bis dahin aufgenommen wurde, ist gesichert.".to_string());
                break;
            }
            continue;
        }
        silent_waits = 0;
        let before = queue.len();
        if drain(open, &mut queue).is_err() {
            warning = Some("Das Mikrofon wurde getrennt. Was bis dahin aufgenommen wurde, ist gesichert.".to_string());
            break;
        }
        // Audio-Wahrheit und Waveform der Pille: Pegel und Spitze jedes Pakets (alle ~10 ms; die Pille liest höchstens 30/s)
        if queue.len() > before + 1 {
            let (rms, peak) = level_of(&queue, before);
            super::ui::push_audio(rms, peak);
        }
        if let Err(e) = flush(&mut queue, recorder, tap, false) {
            warning = Some(e);
            break;
        }
    }
    if warning.is_none() {
        let _ = drain(open, &mut queue);
    }
    if let Err(e) = flush(&mut queue, recorder, tap, true) {
        warning.get_or_insert(e);
    }
    let _ = recorder.flush();
    warning
}

struct Start {
    recorder: SafeRecorder,
    tap: Option<Sender<Vec<i16>>>,
    stop: Arc<AtomicBool>,
    started: Sender<Result<u64, (Option<SafeRecorder>, String)>>,
    done: Sender<(SafeRecorder, Option<String>)>,
}

/// Befehl an den Mikrofon-Thread
enum Msg {
    Start(Start),
    /// Stromlage hat sich verschlechtert (Akku, Energiesparmodus, Sperre, Bildschirm aus, Ruhezustand): Warm-Leerlauf und bei
    /// Ruhe auch das vorbereitete Gerät sofort freigeben. Eine laufende Aufnahme sieht das erst nach ihrem Ende.
    Release,
}

/// Sender zum Mikrofon-Thread für `release_idle` (gesetzt von `WasapiMic::new`)
static RELEASE: Mutex<Option<Sender<Msg>>> = Mutex::new(None);

/// Das Mikrofon sofort freigeben, soweit keine Aufnahme läuft. Wird aus der Nachrichtenschleife gerufen, wenn Windows auf Akku,
/// in den Energiesparmodus, in die Sperre, in den Ruhezustand oder den Bildschirm ausschaltet (`win/powerwatch.rs`).
pub fn release_idle() {
    if let Some(tx) = RELEASE.lock().unwrap_or_else(|e| e.into_inner()).as_ref() {
        let _ = tx.send(Msg::Release);
    }
}

/// Warm-Leerlauf beenden (Gerät anhalten) und bei Ruhe das vorbereitete Gerät schließen. Nie während einer Aufnahme: der Aufruf
/// kommt nur zwischen Diktaten.
fn release(dev: &mut Option<Open>, warm: &mut Option<Warm>) {
    let power = power::shared().snapshot();
    if warm.take().is_some() && !dev.as_ref().is_some_and(halt) {
        *dev = None;
    }
    if power.idle.any() {
        // Nach Sperre/Ruhezustand ist das Gerät oft ungültig; es öffnet beim nächsten Diktat frisch.
        *dev = None;
    }
}

/// Nächster Befehl. Läuft das Gerät warm, füllt es währenddessen den Vorpuffer und geht aus, sobald das Fenster endet oder die
/// Stromlage es nicht mehr zulässt (spätestens nach 100 ms, meist sofort über `Msg::Release`).
fn next(commands: &Receiver<Msg>, dev: &mut Option<Open>, warm: &mut Option<Warm>) -> Option<Start> {
    loop {
        let (Some(o), Some(w)) = (dev.as_ref(), warm.as_mut()) else {
            *warm = None;
            match commands.recv() {
                Ok(Msg::Start(start)) => return Some(start),
                Ok(Msg::Release) => {
                    release(dev, warm);
                    continue;
                }
                Err(_) => return None,
            }
        };
        match commands.try_recv() {
            Ok(Msg::Start(start)) => return Some(start),
            Ok(Msg::Release) => {
                if !power::shared().snapshot().warm_allowed() {
                    release(dev, warm);
                }
                continue;
            }
            Err(TryRecvError::Disconnected) => return None,
            Err(TryRecvError::Empty) => {}
        }
        let gone = idle(o, w).is_err();
        // `bluetooth` ist schon beim Eintritt in den Warm-Zustand ausgeschlossen
        if gone || !PreRollPolicy::should_stay_warm(false, power::shared().snapshot(), Instant::now(), w.until) {
            let idle_power = power::shared().snapshot().idle.any();
            *warm = None;
            if gone || idle_power || !halt(o) {
                *dev = None;
            }
        }
    }
}

fn capture_thread(commands: Receiver<Msg>, prefs: MicPrefs) {
    let _com = Com::mta();
    let mut enumerator = DeviceEnumerator::new().ok();
    let mut dev: Option<Open> = None;
    let mut warm: Option<Warm> = None;
    let mut choice = ChoiceCache::default();
    if let Some(e) = &enumerator {
        if let Ok(want) = wanted(e, &prefs, &mut choice) {
            let _ = ensure(&mut dev, e, &want);
        }
    }
    while let Some(Start { mut recorder, tap, stop, started, done }) = next(&commands, &mut dev, &mut warm) {
        if enumerator.is_none() {
            enumerator = DeviceEnumerator::new().ok();
        }
        let Some(e) = &enumerator else {
            let _ = started.send(Err((Some(recorder), "Die Windows-Audiodienste antworten nicht.".into())));
            continue;
        };
        let want = match wanted(e, &prefs, &mut choice) {
            Ok(w) => w,
            Err(msg) => {
                if warm.take().is_some() && !dev.as_ref().is_some_and(halt) {
                    dev = None;
                }
                let _ = started.send(Err((Some(recorder), msg)));
                continue;
            }
        };
        // Läuft das gewünschte Gerät noch warm, beginnt die Aufnahme mit dem Vorpuffer und ohne Neustart.
        let mut prefix = Vec::new();
        let running = match warm.take() {
            Some(mut w) if dev.as_ref().is_some_and(|o| o.id == want.id) => {
                prefix = w.ring.take();
                true
            }
            Some(_) => {
                if !dev.as_ref().is_some_and(halt) {
                    dev = None;
                }
                false
            }
            None => false,
        };
        if !running {
            // Ein vorbereitetes Gerät kann inzwischen ungültig sein (abgezogen, Format geändert): dann einmal frisch öffnen.
            let mut ready = ensure(&mut dev, e, &want).and_then(|o| o.client.start_stream().map_err(|e| e.to_string()));
            if ready.is_err() {
                dev = None;
                ready = ensure(&mut dev, e, &want).and_then(|o| o.client.start_stream().map_err(|e| format!("Mikrofon lässt sich nicht starten ({e}).")));
            }
            if let Err(msg) = ready {
                dev = None;
                choice.forget(); // beim nächsten Mal alle Geräte frisch ansehen
                let _ = started.send(Err((Some(recorder), msg)));
                continue;
            }
        }
        let open = dev.as_ref().expect("gerade geöffnet");
        if !prefix.is_empty() {
            if let Err(err) = recorder.write_block(&prefix) {
                if !halt(open) {
                    dev = None;
                }
                let _ = started.send(Err((Some(recorder), format!("Aufnahme lässt sich nicht schreiben ({err})."))));
                continue;
            }
            if let Some(tap) = &tap {
                let _ = tap.send(prefix.clone());
            }
        }
        let _ = started.send(Ok(prefix.len() as u64));
        let warning = pump(open, &mut recorder, tap.as_ref(), &stop);
        drop(tap); // Ende der Aufnahme für die Vorab-Erkennung
        let capacity = samples_for(want.pre_roll_ms, SAMPLE_RATE);
        // Auf Akku, im Energiesparmodus und in der Ruhe ist das Fenster 0: das Mikrofon geht direkt nach dem Diktat zu
        let power = power::shared().snapshot();
        let window = PreRollPolicy::warm_window(power.on_battery, power.power_saver, power.idle);
        if warning.is_none() && capacity > 0 && !open.bluetooth && !window.is_zero() {
            warm = Some(Warm { until: Instant::now() + window, ring: Ring::new(capacity), queue: VecDeque::new() });
        } else if warning.is_some() || !halt(open) {
            dev = None;
        }
        if warning.is_some() {
            choice.forget(); // Gerät fiel aus
        }
        let _ = done.send((recorder, warning));
    }
}

pub struct WasapiMic {
    commands: Sender<Msg>,
    running: Option<(Arc<AtomicBool>, Receiver<(SafeRecorder, Option<String>)>)>,
}

impl WasapiMic {
    pub fn new(prefs: MicPrefs) -> Self {
        let (commands, rx) = channel();
        *RELEASE.lock().unwrap_or_else(|e| e.into_inner()) = Some(commands.clone());
        std::thread::Builder::new().name("tell-mic".into()).spawn(move || capture_thread(rx, prefs)).expect("Mikrofon-Thread");
        Self { commands, running: None }
    }
}

impl MicCapture for WasapiMic {
    fn start(&mut self, recorder: SafeRecorder, tap: Option<Sender<Vec<i16>>>) -> Result<u64, (Option<SafeRecorder>, String)> {
        let stop = Arc::new(AtomicBool::new(false));
        let (started_tx, started_rx) = channel();
        let (done_tx, done_rx) = channel();
        if let Err(e) = self.commands.send(Msg::Start(Start { recorder, tap, stop: stop.clone(), started: started_tx, done: done_tx })) {
            let Msg::Start(start) = e.0 else { unreachable!("gerade als Start gesendet") };
            return Err((Some(start.recorder), "Der Mikrofon-Thread läuft nicht mehr. Bitte Tell neu starten.".into()));
        }
        match started_rx.recv() {
            Ok(Ok(pre_roll)) => {
                self.running = Some((stop, done_rx));
                Ok(pre_roll)
            }
            Ok(Err(e)) => Err(e),
            // Der Thread ist mit dem Recorder gestorben; die leere Datei räumt `recover()` beim nächsten Start weg.
            Err(_) => Err((None, "Der Mikrofon-Thread ist abgestürzt. Bitte Tell neu starten.".into())),
        }
    }

    fn stop(&mut self) -> Option<(SafeRecorder, Option<String>)> {
        let (stop, done) = self.running.take()?;
        stop.store(true, Ordering::Relaxed);
        done.recv().ok()
    }
}
