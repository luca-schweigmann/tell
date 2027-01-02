//! User-started WASAPI meeting capture. Stop returns the durable recording even if a device failed.
use crate::meetings::{calm_capture_error, Meeting, MeetingSession, Speaker, SAMPLE_RATE};
use std::{
    collections::VecDeque,
    sync::{
        atomic::{AtomicBool, Ordering},
        mpsc, Arc, Mutex,
    },
    thread::{self, JoinHandle},
    time::{Duration, Instant},
};
use tell_core::asr::SharedEngine;
use wasapi::{
    AudioCaptureClient, AudioClient, DeviceEnumerator, Direction, Handle, SampleType, StreamMode,
    WaveFormat,
};
use windows::Win32::System::Com::CoUninitialize;
use windows_sys::Win32::System::Performance::{QueryPerformanceCounter, QueryPerformanceFrequency};

struct Com;
impl Drop for Com {
    fn drop(&mut self) {
        unsafe {
            CoUninitialize();
        }
    }
}

struct Track {
    client: AudioClient,
    capture: AudioCaptureClient,
    event: Handle,
}
impl Track {
    /// `device_id = None`: Standardgerät der Richtung
    fn open(
        enumerator: &DeviceEnumerator,
        endpoint: Direction,
        device_id: Option<&str>,
    ) -> Result<Self, wasapi::WasapiError> {
        let device = match device_id {
            Some(id) => enumerator.get_device(id)?,
            None => enumerator.get_default_device(endpoint)?,
        };
        let mut client = device.get_iaudioclient()?;
        let format = WaveFormat::new(16, 16, SampleType::Int, SAMPLE_RATE as usize, 1, None);
        // Capture on a render endpoint sets AUDCLNT_STREAMFLAGS_LOOPBACK in wasapi 0.28.
        client.initialize_client(
            &format,
            Direction::Capture,
            StreamMode::EventsShared {
                autoconvert: true,
                buffer_duration_hns: 200_000,
            },
            None,
        )?;
        let event = client.set_get_eventhandle()?;
        let capture = client.get_audiocaptureclient()?;
        client.start_stream()?;
        Ok(Self {
            client,
            capture,
            event,
        })
    }
    fn drain(
        &self,
        session: &mut MeetingSession,
        speaker: Speaker,
        origin: u64,
    ) -> Result<(), String> {
        let mut bytes = VecDeque::new();
        while self
            .capture
            .get_next_packet_size()
            .map_err(|e| e.to_string())?
            .unwrap_or(0)
            > 0
        {
            let info = self
                .capture
                .read_from_device_to_deque(&mut bytes)
                .map_err(|e| e.to_string())?;
            let pcm = crate::audio_queue::front_samples(&bytes, bytes.len());
            bytes.clear();
            if pcm.is_empty() {
                break;
            }
            let current = session.samples(speaker);
            let start = if info.flags.timestamp_error || info.timestamp == 0 {
                current
            } else {
                ((info.timestamp.saturating_sub(origin) as u128 * SAMPLE_RATE as u128) / 10_000_000)
                    as u64
            };
            // Avoid enormous gaps from a broken driver timestamp, keep a warning instead of allocating forever.
            if start.saturating_sub(current) > 24 * 3600 * SAMPLE_RATE as u64 {
                return Err("Ungültiger WASAPI-Zeitstempel".into());
            }
            // Small timestamp jitter (under 20 ms) must not truncate valid packets.
            let start = if start <= current || current.abs_diff(start) < SAMPLE_RATE as u64 / 50 {
                current
            } else {
                start
            };
            session
                .push_at(speaker, start, &pcm)
                .map_err(|e| e.to_string())?;
        }
        Ok(())
    }
}
impl Drop for Track {
    fn drop(&mut self) {
        let _ = self.client.stop_stream();
    }
}

fn qpc_hns() -> Result<u64, String> {
    let (mut count, mut freq) = (0i64, 0i64);
    if unsafe {
        QueryPerformanceCounter(&mut count) == 0 || QueryPerformanceFrequency(&mut freq) == 0
    } || freq <= 0
    {
        return Err("Keine monotone Audio-Uhr".into());
    }
    Ok((count as u128 * 10_000_000 / freq as u128) as u64)
}
const DEVICE_CHECK: Duration = Duration::from_secs(2);

/// Offene Spuren und welches Gerät sie nutzen. Fehlt ein Gerät, versucht `reconcile` es alle 2 s neu.
#[derive(Default)]
struct Devices {
    mic: Option<Track>,
    mic_id: Option<String>,
    mic_warning: Option<String>,
    sys: Option<Track>,
    sys_id: Option<String>,
    sys_warning: Option<String>,
    fingerprint: String,
}

impl Devices {
    /// Billiger Fingerabdruck: Standardgeräte, Mikrofon-IDs und die Auswahl in den Einstellungen
    fn fingerprint(en: &DeviceEnumerator, selected: &str) -> String {
        let default = |d: Direction| en.get_default_device(d).ok().and_then(|d| d.get_id().ok()).unwrap_or_default();
        let mut ids: Vec<String> = en
            .get_device_collection(Direction::Capture)
            .ok()
            .map(|c| (&c).into_iter().filter_map(|d| d.ok()?.get_id().ok()).collect())
            .unwrap_or_default();
        ids.sort();
        format!("{}|{}|{selected}|{}", default(Direction::Capture), default(Direction::Render), ids.join(","))
    }

    fn reconcile(&mut self, en: &DeviceEnumerator, home: &std::path::Path) {
        let config = tell_core::config::Config::load(&tell_core::home::Paths::new(home).config());
        let selected = config.string("mic");
        let fingerprint = Self::fingerprint(en, &selected);
        let changed = fingerprint != self.fingerprint;
        if !changed && self.mic.is_some() && self.sys.is_some() {
            return;
        }
        self.fingerprint = fingerprint;
        if changed || self.mic.is_none() {
            self.reconcile_mic(en, &selected, config.bool("avoid-bluetooth-mic"));
        }
        let render = en.get_default_device(Direction::Render).ok().and_then(|d| d.get_id().ok());
        if self.sys.is_none() || render != self.sys_id {
            match Track::open(en, Direction::Render, None) {
                Ok(track) => {
                    self.sys = Some(track);
                    self.sys_id = render;
                    self.sys_warning = None;
                }
                Err(e) => self.lost(Speaker::Gegenüber, &e.to_string()),
            }
        }
    }

    /// Gewähltes Mikrofon wie beim Diktat (Auswahl, sonst Standard ohne Bluetooth, wenn so eingestellt), direkt auf dem
    /// Enumerator dieses COM-Threads (kein Hilfsthread je Prüfung).
    fn reconcile_mic(&mut self, en: &DeviceEnumerator, selected: &str, avoid_bluetooth: bool) {
        let wanted = crate::win::audio::list(en).and_then(|devices| {
            tell_core::platform::choose_mic(&devices, Some(selected), avoid_bluetooth)
                .map(|d| d.id.clone())
                .map_err(|e| e.to_string())
        });
        match wanted {
            Ok(id) if self.mic.is_none() || self.mic_id.as_deref() != Some(id.as_str()) => {
                match Track::open(en, Direction::Capture, Some(&id)) {
                    Ok(track) => {
                        self.mic = Some(track);
                        self.mic_id = Some(id);
                        self.mic_warning = None;
                    }
                    Err(e) => self.lost(Speaker::Du, &e.to_string()),
                }
            }
            Ok(_) => {}
            Err(e) => self.lost(Speaker::Du, &e),
        }
    }

    /// Letzter Rest vor dem Schließen; ein Fehler ändert dann nichts mehr.
    fn drain(&self, session: &mut MeetingSession, origin: u64) {
        for (track, speaker) in [(&self.mic, Speaker::Du), (&self.sys, Speaker::Gegenüber)] {
            if let Some(track) = track {
                let _ = track.drain(session, speaker, origin);
            }
        }
    }

    fn lost(&mut self, speaker: Speaker, raw: &str) {
        match speaker {
            Speaker::Du => {
                self.mic = None;
                self.mic_id = None;
                self.mic_warning = Some(calm_capture_error("Mikrofon", raw));
            }
            Speaker::Gegenüber => {
                self.sys = None;
                self.sys_id = None;
                self.sys_warning = Some(calm_capture_error("Systemton", raw));
            }
        }
    }

    /// Beide Gerätehinweise, das Mikrofon zuerst: ein fehlendes Ausgabegerät verdeckt nie eine Mikrofon-Warnung.
    fn warning(&self) -> Option<String> {
        match (&self.mic_warning, &self.sys_warning) {
            (Some(mic), Some(sys)) => Some(format!("{mic} {sys}")),
            (mic, sys) => mic.clone().or_else(|| sys.clone()),
        }
    }
}

#[derive(Debug, Clone, Default)]
pub struct CaptureStatus {
    pub mic_level: f32,
    pub sys_level: f32,
    pub warning: Option<String>,
}

/// This handle is intentionally explicit: no background capture starts without a caller-provided MeetingSession.
/// Befehle an den Aufnahme-Thread, der die `MeetingSession` allein besitzt (Marker und Notizzeilen speichert sie selbst,
/// sonst überschriebe die Sitzung die Änderung beim nächsten Speichern).
enum SessionCommand {
    Mark(String),
    Note(Option<String>, String, f64),
    Pause,
    Resume,
}
type MarkerCommand = (SessionCommand, mpsc::SyncSender<Result<(), String>>);

pub struct LoopbackCapture {
    stop: Arc<AtomicBool>,
    /// Abbruch-Schalter der Sitzung: Live-Erkennung und Abschluss warten nicht mehr.
    cancel: Arc<AtomicBool>,
    markers: mpsc::Sender<MarkerCommand>,
    status: Arc<Mutex<CaptureStatus>>,
    thread: Option<JoinHandle<(MeetingSession, Option<String>)>>,
}
impl LoopbackCapture {
    pub fn start(session: MeetingSession) -> Result<Self, String> {
        let stop = Arc::new(AtomicBool::new(false));
        let cancel = session.cancel_handle();
        let status = Arc::new(Mutex::new(CaptureStatus::default()));
        let (tx, rx) = mpsc::sync_channel(1);
        let (markers, marker_rx) = mpsc::channel::<MarkerCommand>();
        let worker_stop = stop.clone();
        let worker_status = status.clone();
        let thread = thread::Builder::new()
            .name("tell-meeting-wasapi".into())
            .spawn(move || {
                let mut session = session;
                let home = session.home().to_path_buf();
                let result = (|| -> Result<(), String> {
                    wasapi::initialize_mta()
                        .ok()
                        .map_err(|e| calm_capture_error("Audio", &e.to_string()))?;
                    let _com = Com;
                    let en = DeviceEnumerator::new().map_err(|e| calm_capture_error("Audio", &e.to_string()))?;
                    let mut origin = qpc_hns()?;
                    let mut devices = Devices::default();
                    devices.reconcile(&en, &home);
                    tx.send(Ok(()))
                        .map_err(|_| "Aufnahme abgebrochen".to_string())?;
                    let mut last_mic = Instant::now();
                    let mut last_sys = Instant::now();
                    let mut last_check = Instant::now();
                    while !worker_stop.load(Ordering::Acquire) {
                        while let Ok((command, reply)) = marker_rx.try_recv() {
                            let result = match command {
                                SessionCommand::Mark(text) => session.mark_now(text).map_err(|e| e.to_string()),
                                SessionCommand::Pause => {
                                    if !session.paused() {
                                        // Erst einsortieren, was die Geräte schon geliefert haben, dann beide schließen.
                                        devices.drain(&mut session, origin);
                                        let warning = devices.warning();
                                        devices = Devices::default();
                                        session.pause(warning);
                                    }
                                    Ok(())
                                }
                                // Erst öffnen, dann die Pause verlassen: Geht keine Spur auf, bleibt alles, wie es in der Pause war.
                                SessionCommand::Resume if session.paused() => qpc_hns().and_then(|now| {
                                    devices.reconcile(&en, &home);
                                    let opened = if devices.mic.is_some() || devices.sys.is_some() {
                                        Ok(())
                                    } else {
                                        Err(devices.warning().unwrap_or_default())
                                    };
                                    match session.resume(opened) {
                                        Ok(at) => {
                                            let recorded = (at.unwrap_or(0) as u128 * 10_000_000 / SAMPLE_RATE as u128) as u64;
                                            origin = now.saturating_sub(recorded);
                                            last_check = Instant::now();
                                            Ok(())
                                        }
                                        Err(e) => {
                                            devices = Devices::default();
                                            Err(e.to_string())
                                        }
                                    }
                                }),
                                SessionCommand::Resume => Ok(()),
                                SessionCommand::Note(id, text, anchor_sec) => session
                                    .write_note(id.as_deref(), &text, anchor_sec)
                                    .map(|_| ())
                                    .map_err(|e| e.to_string()),
                            };
                            let _ = reply.send(result);
                        }
                        // Gerätewechsel, Trennung und neue Auswahl in den Einstellungen alle 2 s prüfen.
                        if !session.paused() && last_check.elapsed() >= DEVICE_CHECK {
                            last_check = Instant::now();
                            devices.reconcile(&en, &home);
                        }
                        match (&devices.mic, &devices.sys) {
                            (Some(track), _) | (None, Some(track)) => {
                                let _ = track.event.wait_for_event(20);
                            }
                            (None, None) => thread::sleep(Duration::from_millis(20)),
                        }
                        if let Some(track) = &devices.mic {
                            let before = session.samples(Speaker::Du);
                            if let Err(e) = track.drain(&mut session, Speaker::Du, origin) {
                                devices.lost(Speaker::Du, &e);
                            } else if session.samples(Speaker::Du) > before {
                                last_mic = Instant::now();
                            }
                        }
                        if let Some(track) = &devices.sys {
                            let before = session.samples(Speaker::Gegenüber);
                            if let Err(e) = track.drain(&mut session, Speaker::Gegenüber, origin) {
                                devices.lost(Speaker::Gegenüber, &e);
                            } else if session.samples(Speaker::Gegenüber) > before {
                                last_sys = Instant::now();
                            }
                        }
                        session.tick();
                        let mut status = worker_status.lock().unwrap();
                        status.mic_level = if devices.mic.is_some() && last_mic.elapsed() < Duration::from_millis(150) {
                            session.mic_level
                        } else {
                            0.
                        };
                        status.sys_level =
                            if devices.sys.is_some() && last_sys.elapsed() < Duration::from_millis(150) {
                                session.sys_level
                            } else {
                                0.
                            };
                        status.warning = devices.warning();
                    }
                    // Drain queued packets before stopping the clients.
                    devices.drain(&mut session, origin);
                    Ok(())
                })();
                let error = result.err();
                if let Some(e) = &error {
                    let _ = tx.try_send(Err(e.clone()));
                    worker_status.lock().unwrap().warning = Some(e.clone());
                }
                (session, error)
            })
            .map_err(|e| e.to_string())?;
        match rx.recv() {
            Ok(Ok(())) => Ok(Self {
                stop,
                cancel,
                markers,
                status,
                thread: Some(thread),
            }),
            Ok(Err(e)) => {
                if let Ok((session, _)) = thread.join() {
                    let _ = session.finish(None);
                }
                Err(e)
            }
            Err(e) => {
                let _ = thread.join();
                Err(e.to_string())
            }
        }
    }
    pub fn mark(&self, text: String) -> Result<(), String> {
        self.command(SessionCommand::Mark(text))
    }
    /// Notizzeile im laufenden Meeting (`anchor_sec` = Meeting-Sekunde des ersten Zeichens)
    pub fn write_note(&self, note_id: Option<String>, text: String, anchor_sec: f64) -> Result<(), String> {
        self.command(SessionCommand::Note(note_id, text, anchor_sec))
    }
    /// Beide Geräte sind geschlossen, wenn das zurückkommt; das Meeting bleibt offen.
    pub fn pause(&self) -> Result<(), String> {
        self.command(SessionCommand::Pause)
    }
    pub fn resume(&self) -> Result<(), String> {
        self.command(SessionCommand::Resume)
    }
    fn command(&self, command: SessionCommand) -> Result<(), String> {
        let (reply, result) = mpsc::sync_channel(1);
        self.markers
            .send((command, reply))
            .map_err(|_| "Aufnahme läuft nicht mehr".to_string())?;
        result
            .recv()
            .map_err(|_| "Aufnahme läuft nicht mehr".to_string())?
    }
    pub fn status(&self) -> CaptureStatus {
        self.status.lock().unwrap().clone()
    }
    pub fn stop(
        mut self,
        engine: Option<&SharedEngine>,
    ) -> Result<(Meeting, Option<String>), String> {
        self.stop.store(true, Ordering::Release);
        let (session, error) = self.thread.take().unwrap().join().map_err(|_| {
            "Aufnahme-Thread abgestürzt; WAV-Dateien bleiben wiederherstellbar".to_string()
        })?;
        let warning = error.or_else(|| self.status().warning);
        let meeting = session.finish_with_warning(engine, warning).map_err(|e| e.to_string())?;
        let warning = meeting.capture_warning.clone();
        Ok((meeting, warning))
    }
}
/// Bei Fehler oder Panik ohne `stop`: Aufnahme-Thread anhalten und schnell abschließen. Kein Warten auf laufende
/// Erkennungen, keine Resterkennung; Audio bleibt wiederherstellbar, „Nur Text“ verwirft den Rest wie gewählt.
impl Drop for LoopbackCapture {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Release);
        self.cancel.store(true, Ordering::Release);
        if let Some(t) = self.thread.take() {
            if let Ok((s, _)) = t.join() {
                let _ = s.abort(None);
            }
        }
    }
}
