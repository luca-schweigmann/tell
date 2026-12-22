//! Mikrofon über WASAPI (Shared Mode). Windows wandelt selbst nach 16 kHz/mono/16 Bit (`AUTOCONVERTPCM`), Tell rechnet also
//! nichts um. Das Gerät wird beim Start geöffnet und bleibt vorbereitet, damit beim Tastendruck nur noch `Start` läuft. Mit
//! Vorpuffer (`pre-roll`) läuft es nach einem Diktat am Netzteil 60 Sekunden weiter und hält die letzten Millisekunden in einem
//! Ring, wie Tell macOS 5.5.6: das nächste Diktat beginnt mit ihnen, die erste Silbe fehlt nie. Auf Akku, im Energiesparmodus, bei
//! gesperrter Sitzung, dunklem Bildschirm und im Ruhezustand bleibt das Mikrofon nie offen (`crate::power`, `win/powerwatch.rs`),
//! damit Windows ungestört in den Standby geht. Bluetooth-Mikrofone bleiben nie offen. Alle
//! COM-Objekte leben in einem eigenen Thread. Die Gerätewahl (alle Geräte samt Eigenschaften) läuft nicht bei jedem
//! Tastendruck, sondern nur, wenn sich Einstellung, Standardgerät oder Geräteliste ändern oder ein Gerät versagt hat.

use crate::audio_queue::{drain_all, flush_queue, AudioSink, QUEUE_PREFILL_BYTES};
use crate::power::{self, PreRollPolicy};
use crate::session::{is_bluetooth_enumerator, MicCapture, SAMPLE_RATE};
use std::collections::VecDeque;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{channel, Receiver, Sender, TryRecvError};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Instant;
use tell_core::platform::{choose_mic, ChoiceCache, MicDevice};
use tell_core::preroll::{samples_for, Ring};
use tell_core::recorder::SafeRecorder;
use wasapi::{AudioCaptureClient, AudioClient, AudioMeterInformation, Device, DeviceEnumerator, Direction, Handle, SampleType, StreamMode, WaveFormat};
use windows::core::GUID;
use windows::Win32::Foundation::PROPERTYKEY;
use windows::Win32::System::Com::StructuredStorage::{PropVariantClear, PropVariantToStringAlloc};
use windows::Win32::System::Com::{CoTaskMemFree, CoUninitialize, STGM_READ};
use windows_sys::Win32::Foundation::{CloseHandle, HANDLE, WAIT_FAILED, WAIT_OBJECT_0, WAIT_TIMEOUT};
use windows_sys::Win32::System::Threading::{CreateEventW, SetEvent, WaitForMultipleObjects};

/// Letzter gemessener Aufnahmepegel (RMS/Peak) für die schnelle `mic_level()`-Abfrage ohne COM-Thread
static LAST_LEVEL: Mutex<Option<(f32, Instant)>> = Mutex::new(None);

fn remember_level(rms: f32) {
    *LAST_LEVEL.lock().unwrap_or_else(|e| e.into_inner()) = Some((rms, Instant::now()));
}

enum MeterMsg {
    Query { selected: String, avoid_bluetooth: bool, reply: Sender<Result<f32, String>> },
}

/// Aktueller Mikrofonpegel für Einstellungen/Diagnose: nutzt den gerade laufenden Aufnahmepegel, sonst einen dauerhaft
/// laufenden COM-Meter-Thread mit gecachtem Gerät statt eines neuen Threads je Abruf.
pub fn cached_mic_level(selected: String, avoid_bluetooth: bool) -> Result<f32, String> {
    if let Some((rms, at)) = *LAST_LEVEL.lock().unwrap_or_else(|e| e.into_inner()) {
        if at.elapsed() < std::time::Duration::from_millis(250) {
            return Ok(rms);
        }
    }
    static METER: OnceLock<Mutex<Sender<MeterMsg>>> = OnceLock::new();
    let tx = METER
        .get_or_init(|| {
            let (tx, rx) = channel::<MeterMsg>();
            std::thread::Builder::new()
                .name("tell-mic-meter".into())
                .spawn(move || {
                    let _com = Com::mta();
                    let mut enumerator = DeviceEnumerator::new().ok();
                    let mut choice = ChoiceCache::<MicDevice>::default();
                    let mut cached: Option<(String, AudioMeterInformation)> = None;
                    while let Ok(MeterMsg::Query { selected, avoid_bluetooth, reply }) = rx.recv() {
                        let key = format!("{selected}|{avoid_bluetooth}");
                        let mut result = cached
                            .as_ref()
                            .filter(|(k, _)| *k == key)
                            .ok_or_else(|| "Gerät nicht zwischengespeichert".to_string())
                            .and_then(|(_, meter)| meter.get_peak_value().map_err(|e| e.to_string()));
                        if result.is_err() {
                            result = (|| -> Result<f32, String> {
                                if enumerator.is_none() {
                                    enumerator = DeviceEnumerator::new().ok();
                                }
                                let en = enumerator.as_ref().ok_or("Windows-Audiodienste antworten nicht.")?;
                                let devices = list(en)?;
                                let chosen = choose_mic(&devices, Some(selected.as_str()).filter(|s| !s.is_empty()), avoid_bluetooth)
                                    .map_err(|e| e.to_string())?;
                                let device = en.get_device(&chosen.id).map_err(|e| e.to_string())?;
                                let meter = device.get_audiometerinformation().map_err(|e| e.to_string())?;
                                let peak = meter.get_peak_value().map_err(|e| e.to_string())?;
                                cached = Some((key.clone(), meter));
                                Ok(peak)
                            })();
                            if result.is_err() {
                                cached = None;
                                choice.forget();
                            }
                        }
                        let _ = reply.send(result);
                    }
                })
                .expect("Meter-Thread");
            Mutex::new(tx)
        })
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .clone();
    let (reply_tx, reply_rx) = channel();
    tx.send(MeterMsg::Query { selected, avoid_bluetooth, reply: reply_tx }).map_err(|_| "Meter-Thread läuft nicht mehr.".to_string())?;
    reply_rx.recv().map_err(|_| "Meter-Thread ist abgestürzt.".to_string())?
}

/// `PKEY_Device_EnumeratorName`
const ENUMERATOR_NAME: PROPERTYKEY = PROPERTYKEY { fmtid: GUID::from_u128(0xa45c254e_df1c_4efd_8020_67d146a850e0), pid: 24 };
/// Puffer des Geräts: groß genug, um kurze Hänger beim Schreiben auf die Platte zu überbrücken
const BUFFER_HNS: i64 = 2_000_000;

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
pub(crate) fn list(enumerator: &DeviceEnumerator) -> Result<Vec<MicDevice>, String> {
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

fn wanted_full(enumerator: &DeviceEnumerator, selected: &str, avoid_bluetooth: bool, pre_roll_ms: i64, cache: &mut ChoiceCache<Want>) -> Result<Want, String> {
    let choose = || {
        let devices = list(enumerator)?;
        choose_mic(&devices, Some(selected), avoid_bluetooth).map(|d| Want { id: d.id.clone(), bluetooth: d.bluetooth, pre_roll_ms }).map_err(|e| match e {
            tell_core::platform::MicError::NoDevice => "Kein Mikrofon gefunden. Bitte ein Mikrofon anschließen und in Windows unter Datenschutz → Mikrofon den Zugriff für Desktop-Apps erlauben.".to_string(),
            other => other.to_string(),
        })
    };
    let mut want = cache.get(&format!("{selected}|{avoid_bluetooth}"), fingerprint(enumerator), choose)?;
    want.pre_roll_ms = pre_roll_ms;
    Ok(want)
}

/// Gerätewahl mit Snapshot: bei unveränderter Konfiguration wird weder neu enumeriert noch `fingerprint` gebildet.
fn wanted(
    enumerator: &DeviceEnumerator,
    prefs: &MicPrefs,
    cache: &mut ChoiceCache<Want>,
    last: &mut Option<(String, bool, Want)>,
) -> Result<Want, String> {
    let (selected, avoid_bluetooth, pre_roll_ms) = prefs();
    if let Some((s, a, want)) = last.as_ref() {
        if *s == selected && *a == avoid_bluetooth {
            let mut want = want.clone();
            want.pre_roll_ms = pre_roll_ms;
            return Ok(want);
        }
    }
    let want = wanted_full(enumerator, &selected, avoid_bluetooth, pre_roll_ms, cache)?;
    *last = Some((selected, avoid_bluetooth, want.clone()));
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

/// Läuft, bis das Stop-Ereignis signalisiert wird; WASAPI- und Stop-Ereignis werden gemeinsam abgewartet. Liefert einen
/// Hinweis, wenn die Aufnahme vorher abbrach; was bis dahin kam, ist geschrieben.
fn pump(open: &Open, recorder: &mut SafeRecorder, tap: Option<&Sender<Vec<i16>>>, stop: HANDLE, cancel: &AtomicBool) -> Option<String> {
    let mut queue = VecDeque::with_capacity(QUEUE_PREFILL_BYTES);
    let mut silent_waits = 0;
    let mut warning = None;
    let mut write_failed = false;
    let wasapi_handle = open.event.as_handle().0 as HANDLE;
    let handles = [wasapi_handle, stop];
    loop {
        // SAFETY: beide Handles gehören bis zum Thread-Ende; `stop` ist ein gültiges manuelles Event.
        let wait = unsafe { WaitForMultipleObjects(2, handles.as_ptr(), 0, 100) };
        if wait == WAIT_OBJECT_0 + 1 {
            break;
        }
        if wait == WAIT_OBJECT_0 {
            silent_waits = 0;
            let before = queue.len();
            if drain(open, &mut queue).is_err() {
                warning = Some("Das Mikrofon wurde getrennt. Was bis dahin aufgenommen wurde, ist gesichert.".to_string());
                break;
            }
            // Audio-Wahrheit und Waveform der Pille: Pegel und Spitze jedes Pakets (alle ~10 ms; die Pille liest höchstens 30/s)
            if queue.len() > before + 1 {
                let (rms, peak) = level_of(&queue, before);
                remember_level(rms);
                super::ui::push_audio(rms, peak);
            }
            if let Err(e) = flush_queue(&mut queue, recorder, tap, false) {
                warning = Some(e);
                write_failed = true;
                break;
            }
        } else if wait == WAIT_TIMEOUT {
            silent_waits += 1;
            if silent_waits >= 10 {
                warning = Some("Das Mikrofon liefert keinen Ton mehr. Was bis dahin aufgenommen wurde, ist gesichert.".to_string());
                break;
            }
        } else if wait == WAIT_FAILED || wait == u32::MAX {
            warning = Some("Die Mikrofon-Ereignisschleife ist ausgefallen. Was bis dahin aufgenommen wurde, ist gesichert.".to_string());
            break;
        }
    }
    if warning.is_none() {
        if let Err(e) = drain(open, &mut queue) {
            warning = Some(format!("Das Mikrofon ließ sich beim Beenden nicht mehr lesen ({e}). Was bis dahin aufgenommen wurde, ist gesichert."));
        }
    }
    // Nach einem Schreibfehler den nicht bestätigten Block nicht erneut senden (SafeRecorder hat ihn womöglich schon
    // gezählt); sonst den Rest ohne doppeltes fsync schreiben, `finish()` synchronisiert genau einmal.
    if !write_failed {
        if let Err(e) = drain_all(&mut queue, recorder, tap, true) {
            warning.get_or_insert(e);
        }
    }
    let _ = cancel;
    warning
}

/// Windows-Handle für das Stop-Ereignis. `HANDLE` ist ein Rohzeiger und ohne Wrapper weder `Send` noch `Sync`;
/// der Besitz wandert mit `Start` in den Mikrofon-Thread. Der Lebenszyklus bleibt explizit (`CloseHandle` genau einmal),
/// deshalb bewusst kein `Drop` (ein Kopieren darf kein doppeltes Schließen auslösen).
#[derive(Clone, Copy)]
struct SendHandle(HANDLE);
// SAFETY: Das Handle bezeichnet ein Kernel-Event; `SetEvent`, `WaitForMultipleObjects` und `CloseHandle` sind thread-sicher,
// und der Besitz wird an genau einer Stelle gehalten (Start → Mikrofon-Thread oder `WasapiMic::running`).
unsafe impl Send for SendHandle {}
unsafe impl Sync for SendHandle {}

struct Start {
    recorder: SafeRecorder,
    tap: Option<Sender<Vec<i16>>>,
    stop: SendHandle,
    cancel: Arc<AtomicBool>,
    started: Sender<Result<u64, (Option<SafeRecorder>, String)>>,
    done: Sender<(SafeRecorder, Option<String>)>,
}

/// Befehl an den Mikrofon-Thread
enum Msg {
    Start(Start),
    /// Stromlage hat sich verschlechtert (Akku, Energiesparmodus, Sperre, Bildschirm aus, Ruhezustand): Warm-Leerlauf und bei
    /// Ruhe auch das vorbereitete Gerät sofort freigeben. Eine laufende Aufnahme sieht das erst nach ihrem Ende.
    Release,
    /// Verworfener Kurztipp (TooShort): Vorpuffer-Ring leeren und keinen neuen Warmbetrieb starten.
    DiscardWarm,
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
                Ok(Msg::DiscardWarm) => {
                    *warm = None;
                    if dev.as_ref().is_some_and(|o| !halt(o)) {
                        *dev = None;
                    }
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
            Ok(Msg::DiscardWarm) => {
                *warm = None;
                if dev.as_ref().is_some_and(|o| !halt(o)) {
                    *dev = None;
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
    let mut last_want: Option<(String, bool, Want)> = None;
    if let Some(e) = &enumerator {
        if let Ok(want) = wanted(e, &prefs, &mut choice, &mut last_want) {
            let _ = ensure(&mut dev, e, &want);
        }
    }
    while let Some(Start { mut recorder, tap, stop, cancel, started, done }) = next(&commands, &mut dev, &mut warm) {
        if enumerator.is_none() {
            enumerator = DeviceEnumerator::new().ok();
        }
        let Some(e) = &enumerator else {
            let _ = started.send(Err((Some(recorder), "Die Windows-Audiodienste antworten nicht.".into())));
            unsafe { CloseHandle(stop.0) };
            continue;
        };
        let want = match wanted(e, &prefs, &mut choice, &mut last_want) {
            Ok(w) => w,
            Err(msg) => {
                if warm.take().is_some() && !dev.as_ref().is_some_and(halt) {
                    dev = None;
                }
                last_want = None;
                let _ = started.send(Err((Some(recorder), msg)));
                unsafe { CloseHandle(stop.0) };
                continue;
            }
        };
        // Läuft das gewünschte Gerät noch warm, beginnt die Aufnahme mit dem Vorpuffer und ohne Neustart.
        let mut prefix = Vec::new();
        let running = match warm.take() {
            Some(mut w) if dev.as_ref().is_some_and(|o| o.id == want.id) => {
                prefix = w.ring.take();
                // Geänderte (kürzere) `pre-roll`-Länge begrenzt den Vorpuffer sofort auf den neuesten Rest.
                let cap = samples_for(want.pre_roll_ms, SAMPLE_RATE);
                if prefix.len() > cap {
                    prefix.drain(..prefix.len() - cap);
                }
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
                last_want = None;
                let _ = started.send(Err((Some(recorder), msg)));
                unsafe { CloseHandle(stop.0) };
                continue;
            }
        }
        let open = dev.as_ref().expect("gerade geöffnet");
        if !prefix.is_empty() {
            if let Err(err) = AudioSink::write_block(&mut recorder, &prefix) {
                if !halt(open) {
                    dev = None;
                }
                let _ = started.send(Err((Some(recorder), err)));
                unsafe { CloseHandle(stop.0) };
                continue;
            }
            if let Some(tap) = &tap {
                let _ = tap.send(prefix.clone());
            }
        }
        let _ = started.send(Ok(prefix.len() as u64));
        let warning = pump(open, &mut recorder, tap.as_ref(), stop.0, &cancel);
        unsafe { CloseHandle(stop.0) };
        let cancelled = cancel.load(Ordering::SeqCst);
        drop(tap); // Ende der Aufnahme für die Vorab-Erkennung
        let capacity = samples_for(want.pre_roll_ms, SAMPLE_RATE);
        // Auf Akku, im Energiesparmodus und in der Ruhe ist das Fenster 0: das Mikrofon geht direkt nach dem Diktat zu.
        // Nach explizitem Abbruch (AltGr+Q/Pille) wird der Ring geleert und kein neuer Warmbetrieb gestartet.
        let power = power::shared().snapshot();
        let window = PreRollPolicy::warm_window(power.on_battery, power.power_saver, power.idle);
        if !cancelled && warning.is_none() && capacity > 0 && !open.bluetooth && !window.is_zero() {
            warm = Some(Warm { until: Instant::now() + window, ring: Ring::new(capacity), queue: VecDeque::new() });
        } else {
            warm = None;
            if cancelled || warning.is_some() || !halt(open) {
                dev = None;
            }
        }
        if warning.is_some() || cancelled {
            choice.forget(); // Gerät fiel aus oder Abbruch: beim nächsten Start frisch wählen
            last_want = None;
        }
        let _ = done.send((recorder, warning));
    }
}

pub struct WasapiMic {
    commands: Sender<Msg>,
    running: Option<(SendHandle, Arc<AtomicBool>, Receiver<(SafeRecorder, Option<String>)>)>,
}

impl WasapiMic {
    pub fn new(prefs: MicPrefs) -> Self {
        let (commands, rx) = channel();
        *RELEASE.lock().unwrap_or_else(|e| e.into_inner()) = Some(commands.clone());
        std::thread::Builder::new().name("tell-mic".into()).spawn(move || capture_thread(rx, prefs)).expect("Mikrofon-Thread");
        Self { commands, running: None }
    }
}

impl Drop for WasapiMic {
    fn drop(&mut self) {
        if let Some((stop, _, _)) = self.running.take() {
            unsafe { CloseHandle(stop.0) };
        }
    }
}

impl MicCapture for WasapiMic {
    fn start(&mut self, recorder: SafeRecorder, tap: Option<Sender<Vec<i16>>>) -> Result<u64, (Option<SafeRecorder>, String)> {
        // Manuelles Stop-Ereignis: WASAPI- und Stop-Ereignis werden gemeinsam abgewartet (kein 100-ms-Polling).
        let stop = unsafe { CreateEventW(std::ptr::null(), 1, 0, std::ptr::null()) };
        if stop.is_null() {
            return Err((Some(recorder), "Stop-Ereignis für das Mikrofon ließ sich nicht anlegen.".into()));
        }
        let stop = SendHandle(stop);
        let cancel = Arc::new(AtomicBool::new(false));
        let (started_tx, started_rx) = channel();
        let (done_tx, done_rx) = channel();
        if let Err(e) = self.commands.send(Msg::Start(Start { recorder, tap, stop, cancel: cancel.clone(), started: started_tx, done: done_tx })) {
            let Msg::Start(start) = e.0 else { unreachable!("gerade als Start gesendet") };
            unsafe { CloseHandle(start.stop.0) };
            return Err((Some(start.recorder), "Der Mikrofon-Thread läuft nicht mehr. Bitte Tell neu starten.".into()));
        }
        match started_rx.recv() {
            Ok(Ok(pre_roll)) => {
                self.running = Some((stop, cancel, done_rx));
                Ok(pre_roll)
            }
            Ok(Err(e)) => Err(e),
            // Der Thread ist mit dem Recorder gestorben; die leere Datei räumt `recover()` beim nächsten Start weg.
            Err(_) => Err((None, "Der Mikrofon-Thread ist abgestürzt. Bitte Tell neu starten.".into())),
        }
    }

    fn stop(&mut self) -> Option<(SafeRecorder, Option<String>)> {
        let (stop, _cancel, done) = self.running.take()?;
        unsafe { SetEvent(stop.0) };
        let result = done.recv().ok();
        unsafe { CloseHandle(stop.0) };
        result
    }

    fn cancel_capture(&mut self) -> Option<(SafeRecorder, Option<String>)> {
        let (stop, cancel, done) = self.running.take()?;
        cancel.store(true, Ordering::SeqCst);
        unsafe { SetEvent(stop.0) };
        let result = done.recv().ok();
        unsafe { CloseHandle(stop.0) };
        result
    }

    fn discard_warm(&mut self) {
        let _ = self.commands.send(Msg::DiscardWarm);
    }
}
