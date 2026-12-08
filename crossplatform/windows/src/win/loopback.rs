//! User-started WASAPI meeting capture. Stop returns the durable recording even if a device failed.
use crate::meetings::{Meeting, MeetingSession, Speaker, SAMPLE_RATE};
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
    fn open(
        enumerator: &DeviceEnumerator,
        endpoint: Direction,
    ) -> Result<Self, wasapi::WasapiError> {
        let device = enumerator.get_default_device(endpoint)?;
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
            let data: Vec<u8> = bytes.drain(..).collect();
            let pcm: Vec<i16> = data
                .chunks_exact(2)
                .map(|b| i16::from_le_bytes([b[0], b[1]]))
                .collect();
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
}
type MarkerCommand = (SessionCommand, mpsc::SyncSender<Result<(), String>>);

pub struct LoopbackCapture {
    stop: Arc<AtomicBool>,
    markers: mpsc::Sender<MarkerCommand>,
    status: Arc<Mutex<CaptureStatus>>,
    thread: Option<JoinHandle<(MeetingSession, Option<String>)>>,
}
impl LoopbackCapture {
    pub fn start(session: MeetingSession) -> Result<Self, String> {
        let stop = Arc::new(AtomicBool::new(false));
        let status = Arc::new(Mutex::new(CaptureStatus::default()));
        let (tx, rx) = mpsc::sync_channel(1);
        let (markers, marker_rx) = mpsc::channel::<MarkerCommand>();
        let worker_stop = stop.clone();
        let worker_status = status.clone();
        let thread = thread::Builder::new()
            .name("tell-meeting-wasapi".into())
            .spawn(move || {
                let mut session = session;
                let result = (|| -> Result<(), String> {
                    wasapi::initialize_mta()
                        .ok()
                        .map_err(|e| format!("COM konnte nicht initialisiert werden: {e}"))?;
                    let _com = Com;
                    let en = DeviceEnumerator::new().map_err(|e| e.to_string())?;
                    let origin = qpc_hns()?;
                    let mic = Track::open(&en, Direction::Capture)
                        .map_err(|e| format!("Mikrofon: {e}"))?;
                    let mut sys = match Track::open(&en, Direction::Render) {
                        Ok(track) => Some(track),
                        Err(e) => {
                            worker_status.lock().unwrap().warning =
                                Some(format!("Nur Mikrofon: Systemaudio nicht verfügbar ({e})"));
                            None
                        }
                    };
                    tx.send(Ok(()))
                        .map_err(|_| "Aufnahme abgebrochen".to_string())?;
                    let mut last_mic = Instant::now();
                    let mut last_sys = Instant::now();
                    while !worker_stop.load(Ordering::Acquire) {
                        while let Ok((command, reply)) = marker_rx.try_recv() {
                            let result = match command {
                                SessionCommand::Mark(text) => qpc_hns().and_then(|now| {
                                    session
                                        .mark(now.saturating_sub(origin) as f64 / 10_000_000., text)
                                        .map_err(|e| e.to_string())
                                }),
                                SessionCommand::Note(id, text, anchor_sec) => session
                                    .write_note(id.as_deref(), &text, anchor_sec)
                                    .map(|_| ())
                                    .map_err(|e| e.to_string()),
                            };
                            let _ = reply.send(result);
                        }
                        let _ = mic.event.wait_for_event(20);
                        let before = session.samples(Speaker::Du);
                        mic.drain(&mut session, Speaker::Du, origin)?;
                        if session.samples(Speaker::Du) > before {
                            last_mic = Instant::now();
                        }
                        if let Some(track) = &sys {
                            let before = session.samples(Speaker::Gegenüber);
                            if let Err(e) = track.drain(&mut session, Speaker::Gegenüber, origin) {
                                worker_status.lock().unwrap().warning =
                                    Some(format!("Nur Mikrofon: Systemaudio unterbrochen ({e})"));
                                sys = None;
                            } else if session.samples(Speaker::Gegenüber) > before {
                                last_sys = Instant::now();
                            }
                        }
                        let mut status = worker_status.lock().unwrap();
                        status.mic_level = if last_mic.elapsed() < Duration::from_millis(150) {
                            session.mic_level
                        } else {
                            0.
                        };
                        status.sys_level =
                            if sys.is_some() && last_sys.elapsed() < Duration::from_millis(150) {
                                session.sys_level
                            } else {
                                0.
                            };
                    }
                    // Drain queued packets before stopping the clients.
                    mic.drain(&mut session, Speaker::Du, origin)?;
                    if let Some(track) = sys {
                        track.drain(&mut session, Speaker::Gegenüber, origin)?;
                    }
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
        let meeting = session.finish(engine).map_err(|e| e.to_string())?;
        Ok((meeting, warning))
    }
}
impl Drop for LoopbackCapture {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Release);
        if let Some(t) = self.thread.take() {
            if let Ok((s, _)) = t.join() {
                let _ = s.finish(None);
            }
        }
    }
}
