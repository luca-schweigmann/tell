//! Loom-Videoclips unter Windows, rein nativ (kein FFmpeg): Bildschirm oder Fenster mit 30 fps (DXGI Desktop Duplication,
//! Rückfall auf GDI `BitBlt`, auch auf headless VMs), Mauszeiger und Klick-Ringe, optional Kamera (`IMFSourceReader`) und
//! Mikrofon (WASAPI). Jedes Bild läuft durch `clip_studio` (Studio-Finish) und als NV12 in einen Media-Foundation-
//! `IMFSinkWriter` (H.264 ~4 Mbit/s + AAC 128 kbit/s, Hardware-Encoder mit Software-Rückfall) nach `.partial/video.mp4`.
//!
//! Kein Diktat geht verloren: das Mikrofon läuft parallel als `.partial/audio.wav` auf die Platte, bevor es in den Encoder
//! geht. Scheitert der Encoder oder stürzt Tell ab, bleibt das Audio liegen; `ClipStore::recover_partials` holt es zurück.
//!
//! Dazu die Video-Taste und `tell://video` ([`spawn_trigger`]) und der Export mit Zuschnitt ([`export`], Media-Foundation-
//! Remux ohne neues Kodieren).
//!
//! Außerdem der WinHTTP-Weg für `clip_share` (nur HTTPS, keine Weiterleitungen, keine Cookies, Video als Datei-Stream).
use crate::clip_share::{HttpBody, HttpRequest, HttpResponse, HttpTransport};
use crate::clip_studio::{self, ClickEvent, StudioRenderer, WebcamFrame};
use crate::clips::{Clip, ClipStore, PartialVideo, StudioStyle, VideoFinish};
use crate::extensions::{ActiveVideoClip, VideoRecordRequest, VideoRecordStatus};
use std::collections::VecDeque;
use std::ffi::c_void;
use std::fs::{self, File};
use std::io::{Read, Write};
use std::path::Path;
use std::ptr::{null, null_mut};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc;
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};
use tell_core::asr::SharedEngine;
use wasapi::{AudioCaptureClient, AudioClient, DeviceEnumerator, Direction, Handle, SampleType, StreamMode, WaveFormat};
use windows::core::{Interface, HSTRING};
use windows::Win32::Foundation::HMODULE;
use windows::Win32::Graphics::Direct3D::D3D_DRIVER_TYPE_HARDWARE;
use windows::Win32::Graphics::Direct3D11::*;
use windows::Win32::Graphics::Dxgi::Common::DXGI_FORMAT_B8G8R8A8_UNORM;
use windows::Win32::Graphics::Dxgi::*;
use windows::Win32::Media::MediaFoundation::*;
use windows::Win32::Media::{timeBeginPeriod, timeEndPeriod};
use windows::Win32::System::Com::{CoTaskMemFree, CoUninitialize};
use windows_sys::Win32::Foundation::{HWND, POINT, RECT};
use windows_sys::Win32::Graphics::Dwm::{DwmGetWindowAttribute, DWMWA_EXTENDED_FRAME_BOUNDS};
use windows_sys::Win32::Graphics::Gdi::*;
use windows_sys::Win32::UI::Input::KeyboardAndMouse::{GetAsyncKeyState, VK_LBUTTON};
use windows_sys::Win32::UI::WindowsAndMessaging::{
    DrawIconEx, GetCursorInfo, GetForegroundWindow, GetIconInfo, GetSystemMetrics, GetWindowTextLengthW,
    GetWindowTextW, IsWindow, CURSORINFO, CURSOR_SHOWING, DI_NORMAL, HCURSOR, ICONINFO, SM_CXSCREEN, SM_CYSCREEN,
};

pub const FPS: u32 = 30;
const FRAME_HNS: i64 = 10_000_000 / FPS as i64;
pub const AUDIO_RATE: u32 = 48_000;
const VIDEO_BITRATE: u32 = 4_000_000;
/// AAC 128 kbit/s (einer der vier Werte, die der Microsoft-AAC-Encoder annimmt)
const AAC_BYTES_PER_SEC: u32 = 16_000;
const MAX_W: u32 = 1920;
const MAX_H: u32 = 1200;
/// `MF_VERSION` (SDK 2, API 0x70) ist im `windows`-Crate nur als Makro dokumentiert
const MF_VERSION: u32 = (MF_SDK_VERSION << 16) | MF_API_VERSION;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CaptureMode {
    Screen,
    Window,
    /// Bildschirmbereich in virtuellen Desktop-Koordinaten
    Region { x: i32, y: i32, w: i32, h: i32 },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct VideoClipOptions {
    pub mode: CaptureMode,
    pub studio_style: StudioStyle,
    pub camera: bool,
    pub mic: bool,
}

impl VideoClipOptions {
    pub fn from_request(r: &VideoRecordRequest) -> Self {
        Self {
            mode: match (r.mode.as_str(), r.region) {
                ("window", _) => CaptureMode::Window,
                ("region", Some((x, y, w, h))) => CaptureMode::Region { x, y, w, h },
                _ => CaptureMode::Screen,
            },
            studio_style: r.studio_style,
            camera: r.camera,
            mic: r.mic,
        }
    }
}

fn err(e: windows::core::Error) -> String {
    format!("{} (0x{:08X})", e.message(), e.code().0 as u32)
}

// ============================================================================
// COM / Media Foundation Lebensdauer
// ============================================================================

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

struct MfSession;
impl MfSession {
    fn start() -> Result<Self, String> {
        // SAFETY: referenzgezählt je Prozess; jedes erfolgreiche MFStartup bekommt sein MFShutdown im Drop.
        unsafe { MFStartup(MF_VERSION, MFSTARTUP_FULL) }
            .map_err(|e| format!("Media Foundation fehlt ({}). Unter Windows N das Media Feature Pack installieren.", err(e)))?;
        Ok(MfSession)
    }
}
impl Drop for MfSession {
    fn drop(&mut self) {
        // SAFETY: siehe `start`.
        let _ = unsafe { MFShutdown() };
    }
}

/// Feinere Zeitscheiben (1 ms) für gleichmäßige 30 fps, nur solange aufgenommen wird
struct TimerResolution;
impl TimerResolution {
    fn begin() -> Self {
        // SAFETY: wird im Drop mit demselben Wert beendet.
        unsafe { timeBeginPeriod(1) };
        TimerResolution
    }
}
impl Drop for TimerResolution {
    fn drop(&mut self) {
        // SAFETY: siehe `begin`.
        unsafe { timeEndPeriod(1) };
    }
}

// ============================================================================
// Bildquelle: DXGI Desktop Duplication, Rückfall GDI
// ============================================================================

struct Dxgi {
    ctx: ID3D11DeviceContext,
    device: ID3D11Device,
    dup: IDXGIOutputDuplication,
    staging: Option<ID3D11Texture2D>,
    w: u32,
    h: u32,
}

impl Dxgi {
    /// Nur für den Hauptbildschirm, und nur wenn Ausgabe 0 genau dort liegt (sonst GDI)
    fn open(w: u32, h: u32) -> windows::core::Result<Self> {
        let mut device = None;
        let mut ctx = None;
        // SAFETY: Standardaufrufe mit gültigen Ausgabezeigern; alle Objekte sind COM-referenzgezählt.
        unsafe {
            D3D11CreateDevice(
                None,
                D3D_DRIVER_TYPE_HARDWARE,
                HMODULE::default(),
                D3D11_CREATE_DEVICE_BGRA_SUPPORT,
                None,
                D3D11_SDK_VERSION,
                Some(&mut device),
                None,
                Some(&mut ctx),
            )?;
            let device: ID3D11Device = device.ok_or_else(|| windows::core::Error::from(DXGI_ERROR_UNSUPPORTED))?;
            let ctx = ctx.ok_or_else(|| windows::core::Error::from(DXGI_ERROR_UNSUPPORTED))?;
            let adapter = device.cast::<IDXGIDevice>()?.GetAdapter()?;
            let output = adapter.EnumOutputs(0)?;
            let desc = output.GetDesc()?;
            let r = desc.DesktopCoordinates;
            if r.left != 0 || r.top != 0 || r.right as u32 != w || r.bottom as u32 != h {
                return Err(DXGI_ERROR_UNSUPPORTED.into());
            }
            let dup = output.cast::<IDXGIOutput1>()?.DuplicateOutput(&device)?;
            let dd = dup.GetDesc();
            if dd.ModeDesc.Format != DXGI_FORMAT_B8G8R8A8_UNORM || dd.Rotation.0 > 1 {
                return Err(DXGI_ERROR_UNSUPPORTED.into());
            }
            Ok(Dxgi { ctx, device, dup, staging: None, w, h })
        }
    }

    /// Neues Bild nach `dst` (oben links, `w*4` je Zeile). `Ok(false)`: keine Änderung seit dem letzten Bild.
    fn grab(&mut self, dst: &mut [u8]) -> windows::core::Result<bool> {
        let mut info = DXGI_OUTDUPL_FRAME_INFO::default();
        let mut resource = None;
        // SAFETY: Frame wird in jedem Pfad mit `ReleaseFrame` zurückgegeben; Map/Unmap paarweise.
        unsafe {
            match self.dup.AcquireNextFrame(0, &mut info, &mut resource) {
                Ok(()) => {}
                Err(e) if e.code() == DXGI_ERROR_WAIT_TIMEOUT => return Ok(false),
                Err(e) => return Err(e),
            }
            let result = (|| {
                if info.LastPresentTime == 0 {
                    return Ok(false); // nur Zeigerbewegung
                }
                let tex: ID3D11Texture2D = resource.ok_or_else(|| windows::core::Error::from(DXGI_ERROR_UNSUPPORTED))?.cast()?;
                if self.staging.is_none() {
                    let mut desc = D3D11_TEXTURE2D_DESC::default();
                    tex.GetDesc(&mut desc);
                    desc.Usage = D3D11_USAGE_STAGING;
                    desc.BindFlags = 0;
                    desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ.0 as u32;
                    desc.MiscFlags = 0;
                    desc.MipLevels = 1;
                    desc.ArraySize = 1;
                    desc.SampleDesc.Count = 1;
                    desc.SampleDesc.Quality = 0;
                    let mut staging = None;
                    self.device.CreateTexture2D(&desc, None, Some(&mut staging))?;
                    self.staging = staging;
                }
                let staging = self.staging.as_ref().unwrap();
                self.ctx.CopyResource(staging, &tex);
                let mut mapped = D3D11_MAPPED_SUBRESOURCE::default();
                self.ctx.Map(staging, 0, D3D11_MAP_READ, 0, Some(&mut mapped))?;
                let row = self.w as usize * 4;
                for y in 0..self.h as usize {
                    let src = (mapped.pData as *const u8).add(y * mapped.RowPitch as usize);
                    std::ptr::copy_nonoverlapping(src, dst[y * row..].as_mut_ptr(), row);
                }
                self.ctx.Unmap(staging, 0);
                Ok(true)
            })();
            let _ = self.dup.ReleaseFrame();
            result
        }
    }
}

struct Source {
    hwnd: HWND,
    rect: RECT,
    w: u32,
    h: u32,
    title: String,
    screen_dc: HDC,
    mem_dc: HDC,
    dib: HBITMAP,
    old: HGDIOBJ,
    bits: *mut u8,
    dxgi: Option<Dxgi>,
    desktop: Vec<u8>,
    cursor: Option<(HCURSOR, i32, i32)>,
}

fn window_rect(hwnd: HWND) -> Option<RECT> {
    let mut r = RECT { left: 0, top: 0, right: 0, bottom: 0 };
    // SAFETY: gültiger Ausgabepuffer der passenden Größe.
    let ok = unsafe {
        DwmGetWindowAttribute(hwnd, DWMWA_EXTENDED_FRAME_BOUNDS as u32, (&mut r as *mut RECT).cast(), std::mem::size_of::<RECT>() as u32)
    } == 0;
    (ok && r.right > r.left && r.bottom > r.top).then_some(r)
}

fn window_title(hwnd: HWND) -> String {
    // SAFETY: Puffer ist so groß wie angegeben.
    unsafe {
        let n = GetWindowTextLengthW(hwnd).max(0) + 1;
        let mut text = vec![0u16; n as usize];
        let len = GetWindowTextW(hwnd, text.as_mut_ptr(), n).max(0) as usize;
        String::from_utf16_lossy(&text[..len])
    }
}

impl Source {
    fn open(mode: CaptureMode) -> Result<Self, String> {
        // SAFETY: GDI-Objekte gehören `Source` und werden im Drop in umgekehrter Reihenfolge freigegeben.
        unsafe {
            let (sw, sh) = (GetSystemMetrics(SM_CXSCREEN), GetSystemMetrics(SM_CYSCREEN));
            let (hwnd, rect, title) = match mode {
                CaptureMode::Screen => (null_mut(), RECT { left: 0, top: 0, right: sw, bottom: sh }, "Bildschirm".to_string()),
                CaptureMode::Window => {
                    let hwnd = GetForegroundWindow();
                    if hwnd.is_null() {
                        return Err("Kein Vordergrundfenster".into());
                    }
                    let r = window_rect(hwnd).ok_or("Fenstergröße unbekannt")?;
                    (hwnd, r, window_title(hwnd))
                }
                CaptureMode::Region { x, y, w, h } => {
                    (null_mut(), RECT { left: x, top: y, right: x.saturating_add(w), bottom: y.saturating_add(h) }, "Bereich".to_string())
                }
            };
            let w = (rect.right - rect.left).max(0) as u32 & !1;
            let h = (rect.bottom - rect.top).max(0) as u32 & !1;
            if w < 16 || h < 16 || w as u64 * h as u64 > 80_000_000 {
                return Err("Ungültige Aufnahmegröße".into());
            }
            let screen_dc = GetDC(null_mut());
            if screen_dc.is_null() {
                return Err("Bildschirm nicht lesbar".into());
            }
            let mem_dc = CreateCompatibleDC(screen_dc);
            let mut info: BITMAPINFO = std::mem::zeroed();
            info.bmiHeader = BITMAPINFOHEADER {
                biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
                biWidth: w as i32,
                biHeight: -(h as i32),
                biPlanes: 1,
                biBitCount: 32,
                biCompression: BI_RGB,
                biSizeImage: w * h * 4,
                biXPelsPerMeter: 0,
                biYPelsPerMeter: 0,
                biClrUsed: 0,
                biClrImportant: 0,
            };
            let mut bits: *mut c_void = null_mut();
            let dib = if mem_dc.is_null() {
                null_mut()
            } else {
                CreateDIBSection(mem_dc, &info, DIB_RGB_COLORS, &mut bits, null_mut(), 0)
            };
            if dib.is_null() || bits.is_null() {
                if !mem_dc.is_null() {
                    DeleteDC(mem_dc);
                }
                ReleaseDC(null_mut(), screen_dc);
                return Err("Kein Bildpuffer".into());
            }
            let old = SelectObject(mem_dc, dib);
            let dxgi = if mode == CaptureMode::Screen { Dxgi::open(w, h).ok() } else { None };
            Ok(Source {
                hwnd,
                rect,
                w,
                h,
                title,
                screen_dc,
                mem_dc,
                dib,
                old,
                bits: bits.cast(),
                desktop: if dxgi.is_some() { vec![0; (w * h * 4) as usize] } else { vec![] },
                dxgi,
                cursor: None,
            })
        }
    }

    /// Nächstes Bild in den DIB-Puffer, Zeiger darüber. Fehler von DXGI schalten dauerhaft auf GDI.
    fn grab(&mut self, warning: &mut Option<String>) -> Result<(), String> {
        let len = (self.w * self.h * 4) as usize;
        if let Some(d) = self.dxgi.as_mut() {
            match d.grab(&mut self.desktop) {
                Ok(_) => {
                    // SAFETY: `bits` zeigt auf den DIB mit genau `len` Bytes.
                    unsafe { std::ptr::copy_nonoverlapping(self.desktop.as_ptr(), self.bits, len) };
                }
                Err(e) => {
                    *warning = Some(format!("Bildschirmaufnahme auf GDI umgestellt ({})", err(e)));
                    self.dxgi = None;
                    self.desktop = vec![];
                }
            }
        }
        // SAFETY: alle Handles gehören `self` und sind gültig, solange `self` lebt.
        unsafe {
            if self.dxgi.is_none() {
                if !self.hwnd.is_null() && IsWindow(self.hwnd) != 0 {
                    // Fenster folgt beim Verschieben, Größe bleibt fest
                    if let Some(r) = window_rect(self.hwnd) {
                        self.rect.left = r.left;
                        self.rect.top = r.top;
                    }
                }
                if BitBlt(self.mem_dc, 0, 0, self.w as i32, self.h as i32, self.screen_dc, self.rect.left, self.rect.top, SRCCOPY | CAPTUREBLT) == 0 {
                    return Err(std::io::Error::last_os_error().to_string());
                }
            }
            self.draw_cursor();
            GdiFlush();
        }
        Ok(())
    }

    unsafe fn draw_cursor(&mut self) {
        let mut ci: CURSORINFO = std::mem::zeroed();
        ci.cbSize = std::mem::size_of::<CURSORINFO>() as u32;
        if GetCursorInfo(&mut ci) == 0 || ci.flags & CURSOR_SHOWING == 0 || ci.hCursor.is_null() {
            return;
        }
        let (hx, hy) = match self.cursor {
            Some((c, x, y)) if c == ci.hCursor => (x, y),
            _ => {
                let mut ii: ICONINFO = std::mem::zeroed();
                let hot = if GetIconInfo(ci.hCursor, &mut ii) != 0 {
                    if !ii.hbmMask.is_null() {
                        DeleteObject(ii.hbmMask);
                    }
                    if !ii.hbmColor.is_null() {
                        DeleteObject(ii.hbmColor);
                    }
                    (ii.xHotspot as i32, ii.yHotspot as i32)
                } else {
                    (0, 0)
                };
                self.cursor = Some((ci.hCursor, hot.0, hot.1));
                hot
            }
        };
        let (x, y) = (ci.ptScreenPos.x - self.rect.left - hx, ci.ptScreenPos.y - self.rect.top - hy);
        DrawIconEx(self.mem_dc, x, y, ci.hCursor, 0, 0, 0, null_mut(), DI_NORMAL);
    }

    fn pixels(&self) -> &[u8] {
        // SAFETY: DIB-Puffer mit `w*h*4` Bytes, lebt so lange wie `self`.
        unsafe { std::slice::from_raw_parts(self.bits, (self.w * self.h * 4) as usize) }
    }

    /// Zeigerposition normiert auf die Aufnahmefläche
    fn pointer(&self) -> Option<(f32, f32)> {
        let mut p = POINT { x: 0, y: 0 };
        // SAFETY: gültiger Ausgabezeiger.
        if unsafe { windows_sys::Win32::UI::WindowsAndMessaging::GetCursorPos(&mut p) } == 0 {
            return None;
        }
        Some(((p.x - self.rect.left) as f32 / self.w as f32, (p.y - self.rect.top) as f32 / self.h as f32))
    }
}

impl Drop for Source {
    fn drop(&mut self) {
        // SAFETY: gibt genau die in `open` angelegten GDI-Objekte frei.
        unsafe {
            SelectObject(self.mem_dc, self.old);
            DeleteObject(self.dib);
            DeleteDC(self.mem_dc);
            ReleaseDC(null_mut(), self.screen_dc);
        }
    }
}

// ============================================================================
// Mikrofon (WASAPI, 48 kHz mono 16 bit)
// ============================================================================

struct MicTrack {
    client: AudioClient,
    capture: AudioCaptureClient,
    /// Ereignis des Event-Modus: muss so lange leben wie der Stream, sonst signalisiert WASAPI ins Leere
    _event: Handle,
}

impl MicTrack {
    fn open() -> Result<Self, String> {
        let enumerator = DeviceEnumerator::new().map_err(|e| e.to_string())?;
        let device = enumerator.get_default_device(Direction::Capture).map_err(|e| e.to_string())?;
        let mut client = device.get_iaudioclient().map_err(|e| e.to_string())?;
        let format = WaveFormat::new(16, 16, SampleType::Int, AUDIO_RATE as usize, 1, None);
        client
            .initialize_client(
                &format,
                Direction::Capture,
                StreamMode::EventsShared { autoconvert: true, buffer_duration_hns: 200_000 },
                None,
            )
            .map_err(|e| e.to_string())?;
        let event = client.set_get_eventhandle().map_err(|e| e.to_string())?;
        let capture = client.get_audiocaptureclient().map_err(|e| e.to_string())?;
        client.start_stream().map_err(|e| e.to_string())?;
        Ok(MicTrack { client, capture, _event: event })
    }
    fn drain(&self) -> Result<Vec<i16>, String> {
        let mut bytes = VecDeque::new();
        while self.capture.get_next_packet_size().map_err(|e| e.to_string())?.unwrap_or(0) > 0 {
            self.capture.read_from_device_to_deque(&mut bytes).map_err(|e| e.to_string())?;
        }
        let data: Vec<u8> = bytes.into_iter().collect();
        Ok(data.chunks_exact(2).map(|b| i16::from_le_bytes([b[0], b[1]])).collect())
    }
}

impl Drop for MicTrack {
    fn drop(&mut self) {
        let _ = self.client.stop_stream();
    }
}

/// WAV, das während der Aufnahme wächst; die Kopf-Längen werden jede Sekunde nachgetragen (`wav::repair` heilt den Rest)
struct WavSink {
    file: File,
    bytes: u64,
    patched: Instant,
}

impl WavSink {
    fn create(path: &Path) -> std::io::Result<Self> {
        let mut file = File::create(path)?;
        file.write_all(&tell_core::wav::header(0, AUDIO_RATE, 1))?;
        Ok(WavSink { file, bytes: 0, patched: Instant::now() })
    }
    fn write(&mut self, pcm: &[i16]) -> std::io::Result<()> {
        let bytes: Vec<u8> = pcm.iter().flat_map(|s| s.to_le_bytes()).collect();
        self.file.write_all(&bytes)?;
        self.bytes += bytes.len() as u64;
        if self.patched.elapsed() >= Duration::from_secs(1) {
            tell_core::wav::patch_sizes(&mut self.file, self.bytes)?;
            self.patched = Instant::now();
        }
        Ok(())
    }
    fn finish(mut self) -> std::io::Result<()> {
        tell_core::wav::patch_sizes(&mut self.file, self.bytes)?;
        self.file.sync_all()
    }
}

// ============================================================================
// Kamera (IMFSourceReader → RGB32)
// ============================================================================

type CamFrame = Arc<Mutex<Option<(u32, u32, Vec<u8>)>>>;

struct Camera {
    stop: Arc<AtomicBool>,
    latest: CamFrame,
    thread: Option<JoinHandle<()>>,
}

impl Camera {
    fn start() -> Result<Self, String> {
        let stop = Arc::new(AtomicBool::new(false));
        let latest: CamFrame = Arc::default();
        let (ready_tx, ready_rx) = mpsc::sync_channel(1);
        let (s, l) = (stop.clone(), latest.clone());
        let thread = std::thread::Builder::new()
            .name("tell-clip-camera".into())
            .spawn(move || {
                let _com = Com::mta();
                let _mf = match MfSession::start() {
                    Ok(m) => m,
                    Err(e) => {
                        let _ = ready_tx.send(Err(e));
                        return;
                    }
                };
                // SAFETY: alle MF-Objekte bleiben in diesem Thread; Quelle wird am Ende heruntergefahren.
                let opened = unsafe { open_camera() };
                let (source, reader) = match opened {
                    Ok(v) => v,
                    Err(e) => {
                        let _ = ready_tx.send(Err(e));
                        return;
                    }
                };
                let _ = ready_tx.send(Ok(()));
                while !s.load(Ordering::Acquire) {
                    // SAFETY: wie oben.
                    match unsafe { read_camera(&reader) } {
                        Ok(Some(frame)) => *l.lock().unwrap() = Some(frame),
                        Ok(None) => {}
                        Err(_) => break,
                    }
                }
                // SAFETY: Quelle gehört diesem Thread.
                let _ = unsafe { source.Shutdown() };
            })
            .map_err(|e| e.to_string())?;
        match ready_rx.recv() {
            Ok(Ok(())) => Ok(Camera { stop, latest, thread: Some(thread) }),
            Ok(Err(e)) => {
                let _ = thread.join();
                Err(e)
            }
            Err(e) => Err(e.to_string()),
        }
    }
}

impl Drop for Camera {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Release);
        if let Some(t) = self.thread.take() {
            let _ = t.join();
        }
    }
}

unsafe fn open_camera() -> Result<(IMFMediaSource, IMFSourceReader), String> {
    let mut attrs = None;
    MFCreateAttributes(&mut attrs, 1).map_err(err)?;
    let attrs = attrs.ok_or("MF-Attribute fehlen")?;
    attrs.SetGUID(&MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE, &MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_GUID).map_err(err)?;
    let mut list: *mut Option<IMFActivate> = null_mut();
    let mut count = 0u32;
    MFEnumDeviceSources(&attrs, &mut list, &mut count).map_err(err)?;
    let activates: Vec<Option<IMFActivate>> = if list.is_null() {
        vec![]
    } else {
        let v = (0..count as usize).map(|i| std::ptr::replace(list.add(i), None)).collect();
        CoTaskMemFree(Some(list as *const c_void));
        v
    };
    let first = activates.into_iter().flatten().next().ok_or("Keine Kamera gefunden")?;
    let source: IMFMediaSource = first.ActivateObject().map_err(err)?;
    let mut ra = None;
    MFCreateAttributes(&mut ra, 1).map_err(err)?;
    let ra = ra.ok_or("MF-Attribute fehlen")?;
    ra.SetUINT32(&MF_SOURCE_READER_ENABLE_VIDEO_PROCESSING, 1).map_err(err)?;
    let reader = MFCreateSourceReaderFromMediaSource(&source, &ra).map_err(err)?;
    let mt = MFCreateMediaType().map_err(err)?;
    mt.SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Video).map_err(err)?;
    mt.SetGUID(&MF_MT_SUBTYPE, &MFVideoFormat_RGB32).map_err(err)?;
    reader.SetCurrentMediaType(MF_SOURCE_READER_FIRST_VIDEO_STREAM.0 as u32, None, &mt).map_err(err)?;
    Ok((source, reader))
}

unsafe fn read_camera(reader: &IMFSourceReader) -> Result<Option<(u32, u32, Vec<u8>)>, String> {
    let stream = MF_SOURCE_READER_FIRST_VIDEO_STREAM.0 as u32;
    let mut flags = 0u32;
    let mut ts = 0i64;
    let mut sample = None;
    reader.ReadSample(stream, 0, None, Some(&mut flags), Some(&mut ts), Some(&mut sample)).map_err(err)?;
    if flags & (MF_SOURCE_READERF_ENDOFSTREAM.0 as u32 | MF_SOURCE_READERF_ERROR.0 as u32) != 0 {
        return Err("Kamera beendet".into());
    }
    let Some(sample) = sample else { return Ok(None) };
    let size = reader.GetCurrentMediaType(stream).map_err(err)?.GetUINT64(&MF_MT_FRAME_SIZE).map_err(err)?;
    let (w, h) = ((size >> 32) as u32, size as u32);
    if w == 0 || h == 0 {
        return Ok(None);
    }
    let buffer = sample.ConvertToContiguousBuffer().map_err(err)?;
    let row = w as usize * 4;
    let mut out = vec![0u8; row * h as usize];
    if let Ok(b2) = buffer.cast::<IMF2DBuffer>() {
        // Lock2D liefert die oberste Zeile und eine (bei Bottom-up negative) Schrittweite
        let mut scan0 = null_mut();
        let mut pitch = 0i32;
        b2.Lock2D(&mut scan0, &mut pitch).map_err(err)?;
        for y in 0..h as isize {
            let src = scan0.offset(y * pitch as isize);
            std::ptr::copy_nonoverlapping(src, out[y as usize * row..].as_mut_ptr(), row);
        }
        let _ = b2.Unlock2D();
    } else {
        let mut ptr = null_mut();
        let mut len = 0u32;
        buffer.Lock(&mut ptr, None, Some(&mut len)).map_err(err)?;
        let n = (len as usize).min(out.len());
        std::ptr::copy_nonoverlapping(ptr, out.as_mut_ptr(), n);
        let _ = buffer.Unlock();
    }
    Ok(Some((w, h, out)))
}

// ============================================================================
// Encoder (IMFSinkWriter, H.264 + AAC in MP4)
// ============================================================================

struct Encoder {
    writer: IMFSinkWriter,
    video: u32,
    audio: Option<u32>,
}

unsafe fn video_type(subtype: &windows::core::GUID, w: u32, h: u32) -> windows::core::Result<IMFMediaType> {
    let t = MFCreateMediaType()?;
    t.SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Video)?;
    t.SetGUID(&MF_MT_SUBTYPE, subtype)?;
    t.SetUINT32(&MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive.0 as u32)?;
    t.SetUINT64(&MF_MT_FRAME_SIZE, ((w as u64) << 32) | h as u64)?;
    t.SetUINT64(&MF_MT_FRAME_RATE, ((FPS as u64) << 32) | 1)?;
    t.SetUINT64(&MF_MT_PIXEL_ASPECT_RATIO, (1u64 << 32) | 1)?;
    if subtype == &MFVideoFormat_NV12 {
        // passt zu `clip_studio::bgra_to_nv12` (BT.709, 16–235)
        t.SetUINT32(&MF_MT_YUV_MATRIX, MFVideoTransferMatrix_BT709.0 as u32)?;
        t.SetUINT32(&MF_MT_VIDEO_NOMINAL_RANGE, MFNominalRange_16_235.0 as u32)?;
    }
    Ok(t)
}

unsafe fn audio_type(subtype: &windows::core::GUID, avg_bytes: u32) -> windows::core::Result<IMFMediaType> {
    let t = MFCreateMediaType()?;
    t.SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Audio)?;
    t.SetGUID(&MF_MT_SUBTYPE, subtype)?;
    t.SetUINT32(&MF_MT_AUDIO_BITS_PER_SAMPLE, 16)?;
    t.SetUINT32(&MF_MT_AUDIO_SAMPLES_PER_SECOND, AUDIO_RATE)?;
    t.SetUINT32(&MF_MT_AUDIO_NUM_CHANNELS, 1)?;
    t.SetUINT32(&MF_MT_AUDIO_AVG_BYTES_PER_SECOND, avg_bytes)?;
    if subtype == &MFAudioFormat_PCM {
        t.SetUINT32(&MF_MT_AUDIO_BLOCK_ALIGNMENT, 2)?;
    }
    Ok(t)
}

impl Encoder {
    unsafe fn try_create(path: &Path, w: u32, h: u32, hardware: bool, audio: bool) -> windows::core::Result<Self> {
        let mut attrs = None;
        MFCreateAttributes(&mut attrs, 2)?;
        let attrs = attrs.ok_or_else(|| windows::core::Error::from(DXGI_ERROR_UNSUPPORTED))?;
        attrs.SetUINT32(&MF_READWRITE_ENABLE_HARDWARE_TRANSFORMS, hardware as u32)?;
        attrs.SetGUID(&MF_TRANSCODE_CONTAINERTYPE, &MFTranscodeContainerType_MPEG4)?;
        let writer = MFCreateSinkWriterFromURL(&HSTRING::from(path.as_os_str()), None, &attrs)?;
        let out = video_type(&MFVideoFormat_H264, w, h)?;
        out.SetUINT32(&MF_MT_AVG_BITRATE, VIDEO_BITRATE)?;
        let video = writer.AddStream(&out)?;
        writer.SetInputMediaType(video, &video_type(&MFVideoFormat_NV12, w, h)?, None)?;
        let audio = if audio {
            let stream = writer.AddStream(&audio_type(&MFAudioFormat_AAC, AAC_BYTES_PER_SEC)?)?;
            writer.SetInputMediaType(stream, &audio_type(&MFAudioFormat_PCM, AUDIO_RATE * 2)?, None)?;
            Some(stream)
        } else {
            None
        };
        writer.BeginWriting()?;
        Ok(Encoder { writer, video, audio })
    }

    /// Hardware zuerst, dann Software; scheitert AAC, läuft das Video ohne Ton (Audio bleibt als WAV)
    fn create(path: &Path, w: u32, h: u32, audio: bool) -> Result<(Self, Option<String>), String> {
        let mut attempts = vec![(true, audio), (false, audio)];
        if audio {
            attempts.extend([(true, false), (false, false)]);
        }
        let mut last = String::new();
        for (hw, with_audio) in attempts {
            // SAFETY: MF ist im aufrufenden Thread gestartet; der Writer gehört danach `Encoder`.
            match unsafe { Self::try_create(path, w, h, hw, with_audio) } {
                Ok(e) => {
                    let warn = (audio && !with_audio).then(|| "Kein AAC-Encoder: Video ohne Ton, Audio liegt als WAV bei.".to_string());
                    return Ok((e, warn));
                }
                Err(e) => {
                    last = err(e);
                    let _ = fs::remove_file(path);
                }
            }
        }
        Err(format!("Kein H.264-Encoder verfügbar: {last}"))
    }

    unsafe fn write(&self, stream: u32, data: &[u8], time: i64, duration: i64) -> windows::core::Result<()> {
        let buffer = MFCreateMemoryBuffer(data.len() as u32)?;
        let mut ptr = null_mut();
        buffer.Lock(&mut ptr, None, None)?;
        std::ptr::copy_nonoverlapping(data.as_ptr(), ptr, data.len());
        buffer.Unlock()?;
        buffer.SetCurrentLength(data.len() as u32)?;
        let sample = MFCreateSample()?;
        sample.AddBuffer(&buffer)?;
        sample.SetSampleTime(time)?;
        sample.SetSampleDuration(duration)?;
        self.writer.WriteSample(stream, &sample)
    }

    fn video(&self, nv12: &[u8], time: i64) -> Result<(), String> {
        // SAFETY: siehe `create`.
        unsafe { self.write(self.video, nv12, time, FRAME_HNS) }.map_err(err)
    }

    fn audio(&self, pcm: &[i16], time: i64) -> Result<(), String> {
        let Some(stream) = self.audio else { return Ok(()) };
        if pcm.is_empty() {
            return Ok(());
        }
        let bytes: Vec<u8> = pcm.iter().flat_map(|s| s.to_le_bytes()).collect();
        let duration = pcm.len() as i64 * 10_000_000 / AUDIO_RATE as i64;
        // SAFETY: siehe `create`.
        unsafe { self.write(stream, &bytes, time, duration) }.map_err(err)
    }

    fn finalize(self) -> Result<(), String> {
        // SAFETY: letzter Aufruf auf dem Writer.
        unsafe { self.writer.Finalize() }.map_err(err)
    }
}

// ============================================================================
// Aufnahme
// ============================================================================

struct Shared {
    stop: AtomicBool,
    status: Mutex<VideoRecordStatus>,
}

struct Recorded {
    duration: f64,
    width: u32,
    height: u32,
    thumb: Option<Vec<u8>>,
    window_title: String,
    warning: Option<String>,
    mic: bool,
}

type Ready = mpsc::SyncSender<Result<String, String>>;

/// Mikrofon → WAV (zuerst, die Stimme ist dann sicher) → AAC im Encoder
struct AudioPump {
    mic: Option<MicTrack>,
    wav: Option<WavSink>,
    samples: u64,
    origin: Option<i64>,
    error: Option<String>,
}

impl AudioPump {
    fn pump(&mut self, encoder: &Encoder, shared: &Shared, elapsed: Duration) -> Result<(), String> {
        let Some(m) = &self.mic else { return Ok(()) };
        let pcm = m.drain()?;
        if pcm.is_empty() {
            return Ok(());
        }
        if let Some(w) = self.wav.as_mut() {
            w.write(&pcm).map_err(|e| format!("Audio konnte nicht gesichert werden: {e}"))?;
        }
        let origin = *self.origin.get_or_insert_with(|| {
            let lead = pcm.len() as i64 * 10_000_000 / AUDIO_RATE as i64;
            (elapsed.as_nanos() as i64 / 100 - lead).max(0)
        });
        let ts = origin + (self.samples as i64 * 10_000_000 / AUDIO_RATE as i64);
        if self.error.is_none() {
            if let Err(e) = encoder.audio(&pcm, ts) {
                self.error = Some(format!("Ton im Video unterbrochen, Audio liegt vollständig als WAV vor ({e})"));
            }
        }
        self.samples += pcm.len() as u64;
        shared.status.lock().unwrap().mic_level = level(&pcm);
        Ok(())
    }
}

fn level(pcm: &[i16]) -> f32 {
    let peak = pcm.iter().map(|s| s.unsigned_abs()).max().unwrap_or(0) as f32 / 32768.;
    peak.min(1.)
}

fn record(partial: &PartialVideo, options: VideoClipOptions, shared: &Shared, ready: Ready) -> Result<Recorded, String> {
    let fail = |e: String| {
        let _ = ready.try_send(Err(e.clone()));
        e
    };
    let _com = Com::mta();
    let _mf = MfSession::start().map_err(fail)?;
    let mut source = Source::open(options.mode).map_err(fail)?;
    let (sw, sh) = (source.w, source.h);
    let (ow, oh) = clip_studio::output_size(sw, sh, MAX_W, MAX_H);
    let mut renderer = StudioRenderer::new(options.studio_style, ow, oh, sw, sh);
    let mut warnings: Vec<String> = vec![];
    let mic = if options.mic {
        match MicTrack::open() {
            Ok(m) => Some(m),
            Err(e) => {
                warnings.push(format!("Ohne Mikrofon aufgenommen ({e})"));
                None
            }
        }
    } else {
        None
    };
    let wav = match &mic {
        Some(_) => Some(WavSink::create(&partial.audio_path()).map_err(|e| fail(e.to_string()))?),
        None => None,
    };
    let has_mic = mic.is_some();
    let (encoder, enc_warning) = Encoder::create(&partial.video_path(), ow, oh, has_mic).map_err(fail)?;
    let mut audio = AudioPump { mic, wav, samples: 0, origin: None, error: None };
    warnings.extend(enc_warning);
    let camera = if options.camera {
        match Camera::start() {
            Ok(c) => Some(c),
            Err(e) => {
                warnings.push(format!("Ohne Kamera aufgenommen ({e})"));
                None
            }
        }
    } else {
        None
    };
    {
        let mut st = shared.status.lock().unwrap();
        st.mic = has_mic;
        st.camera = camera.is_some();
        st.warning = warnings.last().cloned();
    }
    let _timer = TimerResolution::begin();
    let _ = ready.send(Ok(source.title.clone()));

    let frame_dur = Duration::from_nanos(1_000_000_000 / FPS as u64);
    let start = Instant::now();
    let mut next_frame = 0u64;
    let mut last_ts = -1i64;
    let mut frame = vec![0u8; (ow * oh * 4) as usize];
    let mut nv12 = vec![];
    let mut clicks: Vec<ClickEvent> = vec![];
    let mut was_down = false;
    let mut thumb: Option<(Vec<u8>, bool)> = None;
    let mut grab_warning = None;
    let mut grab_failures = 0u64;
    let mut frames = 0u64;

    let result = (|| -> Result<(), String> {
        while !shared.stop.load(Ordering::Acquire) {
            let elapsed = start.elapsed();
            audio.pump(&encoder, shared, elapsed)?;
            let due = frame_dur * next_frame as u32;
            if elapsed < due {
                std::thread::sleep((due - elapsed).min(Duration::from_millis(4)));
                continue;
            }
            // Zu spät (System ausgelastet): verpasste Bilder überspringen, Zeitstempel bleiben echt
            if elapsed > due + frame_dur * 2 {
                next_frame = (elapsed.as_nanos() / frame_dur.as_nanos()) as u64;
            }
            // Aussetzer (UAC, Sperrbildschirm): letztes Bild wiederholen, Ton läuft weiter; nie deswegen abbrechen
            if let Err(e) = source.grab(&mut grab_warning) {
                grab_failures += 1;
                if grab_failures == 1 {
                    grab_warning = Some(format!("Bildschirm zeitweise nicht lesbar ({e}), letztes Bild gehalten"));
                }
            }
            let t = elapsed.as_secs_f64();
            // SAFETY: liest nur den Tastenzustand.
            let down = unsafe { GetAsyncKeyState(VK_LBUTTON as i32) } as u16 & 0x8000 != 0;
            if down && !was_down {
                if let Some((nx, ny)) = source.pointer() {
                    clicks.push(ClickEvent { t, nx, ny });
                }
            }
            was_down = down;
            clicks.retain(|c| t - c.t < clip_studio::RIPPLE_DURATION);
            let cam = camera.as_ref().and_then(|c| c.latest.lock().unwrap().clone());
            let webcam = cam.as_ref().map(|(w, h, px)| WebcamFrame { width: *w, height: *h, bgra: px });
            renderer.render(source.pixels(), (sw * 4) as usize, t, &clicks, webcam, &mut frame);
            clip_studio::bgra_to_nv12(ow, oh, &frame, &mut nv12);
            let ts = (elapsed.as_nanos() as i64 / 100).max(last_ts + 1);
            encoder.video(&nv12, ts)?;
            last_ts = ts;
            frames += 1;
            // Vorschaubild: erstes Bild sofort, ersetzt durch das Bild bei 1 s
            let want = match &thumb {
                None => true,
                Some((_, done)) => !*done && t >= 1.0,
            };
            if want {
                thumb = Some((frame.clone(), t >= 1.0));
            }
            let mut st = shared.status.lock().unwrap();
            st.elapsed_sec = t;
            st.frames = frames;
            if let Some(w) = grab_warning.as_ref().or(audio.error.as_ref()) {
                st.warning = Some(w.clone());
            }
            drop(st);
            next_frame += 1;
        }
        audio.pump(&encoder, shared, start.elapsed())?;
        Ok(())
    })();
    let duration = start.elapsed().as_secs_f64();
    drop(camera);
    // Audio zuerst schließen: auch wenn der Encoder scheitert, ist das WAV vollständig
    audio.mic = None;
    if let Some(w) = audio.wav.take() {
        w.finish().map_err(|e| format!("Audio konnte nicht abgeschlossen werden: {e}"))?;
    }
    if frames == 0 {
        return Err("Kein einziges Bild aufgenommen".into());
    }
    // Fehler mitten in der Aufnahme: was bis dahin im MP4 steht, wird trotzdem ein Clip (finalize_video prüft das MP4)
    encoder.finalize()?;
    if let Err(e) = result {
        warnings.push(format!("Aufnahme vorzeitig beendet: {e}"));
    }
    warnings.extend(grab_warning);
    warnings.extend(audio.error);
    let thumb = thumb.and_then(|(px, _)| clip_studio::encode_thumb_png(ow, oh, &px).ok());
    Ok(Recorded {
        duration,
        width: ow,
        height: oh,
        thumb,
        window_title: source.title.clone(),
        warning: (!warnings.is_empty()).then(|| warnings.join(" · ")),
        mic: has_mic,
    })
}

type EngineFn = Box<dyn Fn() -> Option<SharedEngine> + Send>;

/// Laufende Aufnahme. `stop` schreibt das MP4 fertig, prüft es, transkribiert das Mikrofon (falls die Erkennung geladen
/// ist) und legt den Clip ab. Fällt der Handle ohne `stop`/`cancel`, bleibt die Aufnahme wiederherstellbar liegen.
pub struct VideoClipRecorder {
    store: ClipStore,
    partial: PartialVideo,
    shared: Arc<Shared>,
    thread: Option<JoinHandle<Result<Recorded, String>>>,
    engine: EngineFn,
}

impl VideoClipRecorder {
    pub fn start(store: ClipStore, mut partial: PartialVideo, options: VideoClipOptions, engine: EngineFn) -> Result<Self, String> {
        let shared = Arc::new(Shared { stop: AtomicBool::new(false), status: Mutex::new(VideoRecordStatus::default()) });
        let (ready_tx, ready_rx) = mpsc::sync_channel(1);
        let (p, s) = (partial.clone(), shared.clone());
        let thread = std::thread::Builder::new()
            .name("tell-clip-video".into())
            .spawn(move || record(&p, options, &s, ready_tx))
            .map_err(|e| e.to_string())?;
        match ready_rx.recv() {
            Ok(Ok(title)) => {
                partial.clip.window_title = title;
                Ok(VideoClipRecorder { store, partial, shared, thread: Some(thread), engine })
            }
            Ok(Err(e)) => {
                let _ = thread.join();
                Err(e)
            }
            Err(_) => match thread.join() {
                Ok(Err(e)) => Err(e),
                _ => Err("Aufnahme konnte nicht starten".into()),
            },
        }
    }

    fn join(&mut self) -> Result<Recorded, String> {
        self.shared.stop.store(true, Ordering::Release);
        self.thread
            .take()
            .ok_or("Aufnahme schon beendet")?
            .join()
            .map_err(|_| "Aufnahme-Thread abgestürzt".to_string())?
    }

    fn transcribe(&self) -> Result<String, String> {
        let Some(engine) = (self.engine)() else { return Ok(String::new()) };
        let pcm = tell_core::wav::read_pcm16(&self.partial.audio_path()).map_err(|e| e.to_string())?;
        if pcm.samples.is_empty() {
            return Ok(String::new());
        }
        let (samples, rate) = downsample_to_16k(&pcm.samples, pcm.sample_rate);
        tell_core::asr::transcribe_long(engine.as_ref(), &tell_core::wav::to_f32(&samples), rate).map_err(|e| e.to_string())
    }
}

/// 48 kHz → 16 kHz durch Mitteln je drei Samples (einfacher Tiefpass); andere Raten bleiben unverändert
pub fn downsample_to_16k(samples: &[i16], rate: u32) -> (Vec<i16>, u32) {
    if rate != 48_000 {
        return (samples.to_vec(), rate);
    }
    (samples.chunks(3).map(|c| (c.iter().map(|&s| s as i32).sum::<i32>() / c.len() as i32) as i16).collect(), 16_000)
}

impl ActiveVideoClip for VideoClipRecorder {
    fn id(&self) -> &str {
        &self.partial.clip.id
    }
    fn status(&self) -> VideoRecordStatus {
        self.shared.status.lock().unwrap().clone()
    }
    fn stop(mut self: Box<Self>) -> Result<(Clip, Option<String>), String> {
        let rec = self.join()?;
        let mut warning = rec.warning.clone();
        let transcript = if rec.mic {
            self.transcribe().unwrap_or_else(|e| {
                warning = Some(format!("Transkript fehlt ({e}); das Video ist vollständig."));
                String::new()
            })
        } else {
            String::new()
        };
        let mut partial = self.partial.clone();
        partial.clip.window_title = rec.window_title.clone();
        let clip = self
            .store
            .finalize_video(
                &partial,
                VideoFinish { duration_sec: rec.duration, width: rec.width, height: rec.height, transcript, thumb_png: rec.thumb },
            )
            .map_err(|e| e.to_string())?;
        Ok((clip, warning))
    }
    fn cancel(mut self: Box<Self>) {
        let _ = self.join();
        let _ = self.store.discard_partial(&self.partial);
    }
}

impl Drop for VideoClipRecorder {
    fn drop(&mut self) {
        if self.thread.is_some() {
            // Weder gestoppt noch verworfen: MP4 fertig schreiben, `.partial/` bleibt für `recover_partials`
            let _ = self.join();
        }
    }
}

// ============================================================================
// WinHTTP für clip-worker
// ============================================================================

mod winhttp {
    use super::*;
    use windows_sys::Win32::Networking::WinHttp::*;

    const MAX_RESPONSE: usize = 1024 * 1024;
    const CHUNK: usize = 1024 * 1024;

    struct H(*mut c_void);
    impl H {
        fn new(h: *mut c_void) -> Result<Self, String> {
            if h.is_null() {
                Err(std::io::Error::last_os_error().to_string())
            } else {
                Ok(H(h))
            }
        }
    }
    impl Drop for H {
        fn drop(&mut self) {
            // SAFETY: eigenes, gültiges WinHTTP-Handle.
            unsafe { WinHttpCloseHandle(self.0) };
        }
    }
    fn check(ok: i32) -> Result<(), String> {
        if ok == 0 {
            Err(std::io::Error::last_os_error().to_string())
        } else {
            Ok(())
        }
    }
    fn wide(s: &str) -> Vec<u16> {
        s.encode_utf16().chain([0]).collect()
    }

    /// Nur HTTPS (Windows-Zertifikatsprüfung), keine Weiterleitungen, keine Cookies; Video als Datei-Stream.
    pub struct WinHttpTransport;

    impl HttpTransport for WinHttpTransport {
        fn send(&self, request: &HttpRequest) -> Result<HttpResponse, String> {
            let url = url::Url::parse(&request.url).map_err(|e| e.to_string())?;
            if url.scheme() != "https" {
                return Err("Nur HTTPS erlaubt".into());
            }
            for (k, v) in &request.headers {
                if k.contains(['\r', '\n', ':']) || v.contains(['\r', '\n']) {
                    return Err("Ungültiger Header".into());
                }
            }
            let mut file = None;
            let (inline, total): (&[u8], u64) = match &request.body {
                HttpBody::None => (&[], 0),
                HttpBody::Bytes(b) => (b, b.len() as u64),
                HttpBody::File(p) => {
                    let f = File::open(p).map_err(|e| e.to_string())?;
                    let len = f.metadata().map_err(|e| e.to_string())?.len();
                    file = Some(f);
                    (&[], len)
                }
            };
            if total > u32::MAX as u64 {
                return Err("Datei größer als 4 GB".into());
            }
            // SAFETY: alle Handles sind RAII (`H`), Puffer leben bis zum Ende des jeweiligen Aufrufs.
            unsafe {
                let session = H::new(WinHttpOpen(wide("Tell Windows").as_ptr(), WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY, null(), null(), 0))?;
                check(WinHttpSetTimeouts(session.0, 15_000, 15_000, 120_000, 120_000))?;
                let server = H::new(WinHttpConnect(
                    session.0,
                    wide(url.host_str().ok_or("Host fehlt")?).as_ptr(),
                    url.port_or_known_default().ok_or("Port fehlt")?,
                    0,
                ))?;
                let path = format!("{}{}", url.path(), url.query().map(|q| format!("?{q}")).unwrap_or_default());
                let req = H::new(WinHttpOpenRequest(
                    server.0,
                    wide(&request.method).as_ptr(),
                    wide(&path).as_ptr(),
                    null(),
                    null(),
                    null(),
                    WINHTTP_FLAG_SECURE,
                ))?;
                let never = WINHTTP_OPTION_REDIRECT_POLICY_NEVER;
                check(WinHttpSetOption(req.0, WINHTTP_OPTION_REDIRECT_POLICY, (&never as *const u32).cast(), 4))?;
                let no_cookies = WINHTTP_DISABLE_COOKIES;
                check(WinHttpSetOption(req.0, WINHTTP_OPTION_DISABLE_FEATURE, (&no_cookies as *const u32).cast(), 4))?;
                let headers: String = request.headers.iter().map(|(k, v)| format!("{k}: {v}\r\n")).collect();
                let headers = wide(&headers);
                check(WinHttpSendRequest(
                    req.0,
                    headers.as_ptr(),
                    u32::MAX,
                    if inline.is_empty() { null() } else { inline.as_ptr().cast() },
                    inline.len() as u32,
                    total as u32,
                    0,
                ))?;
                if let Some(mut f) = file {
                    let mut buf = vec![0u8; CHUNK];
                    let mut sent = 0u64;
                    loop {
                        let n = f.read(&mut buf).map_err(|e| e.to_string())?;
                        if n == 0 {
                            break;
                        }
                        let mut off = 0;
                        while off < n {
                            let mut written = 0u32;
                            check(WinHttpWriteData(req.0, buf[off..n].as_ptr().cast(), (n - off) as u32, &mut written))?;
                            if written == 0 {
                                return Err("Upload abgebrochen".into());
                            }
                            off += written as usize;
                        }
                        sent += n as u64;
                    }
                    if sent != total {
                        return Err("Datei hat sich während des Uploads verändert".into());
                    }
                }
                check(WinHttpReceiveResponse(req.0, null_mut()))?;
                let mut code = 0u32;
                let mut size = 4u32;
                check(WinHttpQueryHeaders(
                    req.0,
                    WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER,
                    null(),
                    (&mut code as *mut u32).cast(),
                    &mut size,
                    null_mut(),
                ))?;
                let mut body = vec![];
                let mut buf = [0u8; 16384];
                loop {
                    let mut count = 0u32;
                    check(WinHttpReadData(req.0, buf.as_mut_ptr().cast(), buf.len() as u32, &mut count))?;
                    if count == 0 {
                        break;
                    }
                    if body.len() + count as usize > MAX_RESPONSE {
                        return Err("Antwort zu groß".into());
                    }
                    body.extend_from_slice(&buf[..count as usize]);
                }
                Ok(HttpResponse { status: code as u16, body })
            }
        }
    }
}

pub use winhttp::WinHttpTransport;

/// Für `WinClipRuntime::share_transport`
pub fn transport() -> Arc<dyn HttpTransport> {
    Arc::new(WinHttpTransport)
}

// ============================================================================
// Export mit Zuschnitt (Remux: Samples werden nur umkopiert, nicht neu kodiert)
// ============================================================================

/// Video nach `dst`. Ohne Zuschnitt eine Kopie; mit Zuschnitt ab dem Schlüsselbild vor `start` bis `end` (Sekunden),
/// Zeitstempel auf 0 verschoben. Scheitert es, bleibt keine halbe Datei liegen.
pub fn export(src: &Path, dst: &Path, trim: Option<(f64, f64)>) -> Result<(), String> {
    let Some((start, end)) = trim else {
        return fs::copy(src, dst).map(|_| ()).map_err(|e| e.to_string());
    };
    if !(start.is_finite() && end.is_finite() && start >= 0.0 && end > start) {
        return Err("Ende liegt vor dem Anfang.".into());
    }
    let _com = Com::mta();
    let _mf = MfSession::start()?;
    // SAFETY: COM und MF laufen in diesem Thread; Reader und Writer leben nur in `remux`.
    let result = unsafe { remux(src, dst, (start * 1e7) as i64, (end * 1e7) as i64) };
    if result.is_err() {
        let _ = fs::remove_file(dst);
    }
    result
}

unsafe fn remux(src: &Path, dst: &Path, start: i64, end: i64) -> Result<(), String> {
    let reader = MFCreateSourceReaderFromURL(&HSTRING::from(src.as_os_str()), None).map_err(err)?;
    let mut attrs = None;
    MFCreateAttributes(&mut attrs, 1).map_err(err)?;
    let attrs = attrs.ok_or("MF-Attribute fehlen")?;
    attrs.SetGUID(&MF_TRANSCODE_CONTAINERTYPE, &MFTranscodeContainerType_MPEG4).map_err(err)?;
    let writer = MFCreateSinkWriterFromURL(&HSTRING::from(dst.as_os_str()), None, &attrs).map_err(err)?;
    // Spuren 1:1 übernehmen (H.264 und AAC, wie aufgenommen)
    // (Spur im Reader, Spur im Writer, ist Video)
    let mut streams: Vec<(u32, u32, bool)> = Vec::new();
    for i in 0..8u32 {
        let Ok(native) = reader.GetNativeMediaType(i, 0) else { break };
        let is_video = native.GetMajorType().is_ok_and(|t| t == MFMediaType_Video);
        reader.SetStreamSelection(i, true).map_err(err)?;
        reader.SetCurrentMediaType(i, None, &native).map_err(err)?;
        let out = writer.AddStream(&native).map_err(err)?;
        writer.SetInputMediaType(out, &native, None).map_err(err)?;
        streams.push((i, out, is_video));
    }
    if streams.is_empty() {
        return Err("Video hat keine Spuren.".into());
    }
    let position = windows::Win32::System::Com::StructuredStorage::PROPVARIANT::from(start);
    reader.SetCurrentPosition(&windows::core::GUID::zeroed(), &position).map_err(err)?;
    writer.BeginWriting().map_err(err)?;
    let mut done = vec![false; streams.len()];
    let has_video = streams.iter().any(|s| s.2);
    let mut clock = crate::clips::TrimClock::default();
    let mut written = 0u64;
    for _ in 0..50_000_000u64 {
        if done.iter().all(|d| *d) {
            break;
        }
        let (mut index, mut flags, mut ts) = (0u32, 0u32, 0i64);
        let mut sample = None;
        reader
            .ReadSample(MF_SOURCE_READER_ANY_STREAM.0 as u32, 0, Some(&mut index), Some(&mut flags), Some(&mut ts), Some(&mut sample))
            .map_err(err)?;
        let Some(slot) = streams.iter().position(|(i, _, _)| *i == index) else { continue };
        if flags & MF_SOURCE_READERF_ERROR.0 as u32 != 0 {
            return Err("Video lässt sich nicht lesen.".into());
        }
        if flags & MF_SOURCE_READERF_ENDOFSTREAM.0 as u32 != 0 {
            done[slot] = true;
            continue;
        }
        let Some(sample) = sample else { continue };
        if ts >= end {
            done[slot] = true;
            let _ = reader.SetStreamSelection(index, false);
            continue;
        }
        let Some(at) = clock.place(ts, streams[slot].2, has_video) else { continue };
        sample.SetSampleTime(at).map_err(err)?;
        writer.WriteSample(streams[slot].1, &sample).map_err(err)?;
        written += 1;
    }
    if written == 0 {
        return Err("Im gewählten Abschnitt ist nichts zu sehen.".into());
    }
    writer.Finalize().map_err(err)
}

// ============================================================================
// Video-Taste und `tell://video`
// ============================================================================

/// Thread mit eigener Nachrichtenschleife: registriert die Video-Taste aus `appshot.json` (Änderungen werden
/// übernommen), schaut zweimal je Sekunde nach der `tell://video`-Marke und meldet `tell://` einmal für diesen Nutzer an.
pub fn spawn_trigger(home: std::path::PathBuf) {
    let _ = std::thread::Builder::new().name("tell-video-key".into()).spawn(move || trigger_loop(&home));
}

/// Videoaufnahme starten oder stoppen (Video-Taste, `tell://video`, Tray „Video aufnehmen“); Rückmeldung in der Pille
pub fn toggle() {
    use crate::extensions::VideoToggle;
    match crate::extensions::toggle_video() {
        Ok(VideoToggle::Started) => super::ui::notify("Videoaufnahme läuft. Gleiche Taste beendet sie.", false),
        Ok(VideoToggle::Stopped { title, warning }) => {
            super::ui::delivered("Video gesichert");
            if let Some(w) = warning {
                super::ui::warn(&w, false);
            } else {
                super::ui::notify(&format!("„{title}“ liegt unter Videos."), false);
            }
        }
        Err(e) => super::ui::warn(&e, false),
    }
}

fn trigger_loop(home: &Path) {
    use windows_sys::Win32::UI::Input::KeyboardAndMouse::{RegisterHotKey, UnregisterHotKey, MOD_NOREPEAT};
    use windows_sys::Win32::UI::WindowsAndMessaging::{GetMessageW, KillTimer, SetTimer, MSG, WM_HOTKEY, WM_TIMER};
    // Eigene Kennung neben Strg+Alt+V (`0x7E11` im Einfüge-Thread)
    const HOTKEY_ID: i32 = 0x7E12;
    register_protocol();
    let request = crate::clips::video_request_path(home);
    let mut registered: Option<String> = None;
    // SAFETY: Thread-Timer und Hotkey gehören diesem Thread (Fenster NULL) und werden am Ende freigegeben.
    unsafe {
        let timer = SetTimer(null_mut(), 0, 500, None);
        let mut msg: MSG = std::mem::zeroed();
        while GetMessageW(&mut msg, null_mut(), 0, 0) > 0 {
            match msg.message {
                WM_HOTKEY if msg.wParam == HOTKEY_ID as usize => toggle(),
                WM_TIMER => {
                    let key = crate::appshot::Settings::load(home).normalized().video_key;
                    if registered.as_deref() != Some(key.as_str()) {
                        if registered.take().is_some() {
                            UnregisterHotKey(null_mut(), HOTKEY_ID);
                        }
                        let parts = tell_core::platform::Chord::parse(&key)
                            .ok()
                            .and_then(|c| tell_core::platform::windows::chord_vks(&c))
                            .and_then(|vks| crate::clips::hotkey_parts(&vks));
                        match parts {
                            Some((mods, vk)) if RegisterHotKey(null_mut(), HOTKEY_ID, mods | MOD_NOREPEAT, vk) != 0 => {
                                registered = Some(key);
                            }
                            Some(_) => {
                                super::ui::warn("Die Video-Taste ist schon von einer anderen App belegt.", false);
                                registered = Some(key);
                            }
                            None => registered = Some(key),
                        }
                    }
                    if fs::remove_file(&request).is_ok() {
                        toggle();
                    }
                }
                _ => {}
            }
        }
        KillTimer(null_mut(), timer);
        if registered.is_some() {
            UnregisterHotKey(null_mut(), HOTKEY_ID);
        }
    }
}

/// `tell://` unter `HKCU\Software\Classes\tell` auf diese EXE zeigen lassen (nur wenn es fehlt oder auf eine
/// andere, nicht mehr vorhandene Datei zeigt)
fn register_protocol() {
    use windows_sys::Win32::System::Registry::{
        RegCloseKey, RegCreateKeyExW, RegGetValueW, RegSetValueExW, HKEY, HKEY_CURRENT_USER, KEY_SET_VALUE, REG_OPTION_NON_VOLATILE,
        REG_SZ, RRF_RT_REG_SZ,
    };
    let Ok(exe) = std::env::current_exe() else { return };
    let command = format!("\"{}\" \"%1\"", exe.display());
    let wide = |s: &str| s.encode_utf16().chain(Some(0)).collect::<Vec<u16>>();
    // SAFETY: nur eigene Schlüssel unter HKCU; jeder geöffnete Schlüssel wird geschlossen.
    unsafe {
        let mut buf = [0u16; 1024];
        let mut len = (buf.len() * 2) as u32;
        let cmd_key = wide("Software\\Classes\\tell\\shell\\open\\command");
        if RegGetValueW(HKEY_CURRENT_USER, cmd_key.as_ptr(), null(), RRF_RT_REG_SZ, null_mut(), buf.as_mut_ptr().cast(), &mut len) == 0 {
            let current = String::from_utf16_lossy(&buf[..(len as usize / 2).saturating_sub(1)]);
            let target = current.trim_start_matches('"').split('"').next().unwrap_or("").to_string();
            if current == command || Path::new(&target).is_file() {
                return;
            }
        }
        let set = |path: &str, name: Option<&str>, value: &str| {
            let mut key: HKEY = null_mut();
            let p = wide(path);
            if RegCreateKeyExW(HKEY_CURRENT_USER, p.as_ptr(), 0, null(), REG_OPTION_NON_VOLATILE, KEY_SET_VALUE, null(), &mut key, null_mut()) != 0 {
                return;
            }
            let n = name.map(wide);
            let v = wide(value);
            RegSetValueExW(key, n.as_ref().map_or(null(), |n| n.as_ptr()), 0, REG_SZ, v.as_ptr().cast(), (v.len() * 2) as u32);
            RegCloseKey(key);
        };
        set("Software\\Classes\\tell", None, "URL:Tell");
        set("Software\\Classes\\tell", Some("URL Protocol"), "");
        set("Software\\Classes\\tell\\shell\\open\\command", None, &command);
    }
}
