//! Audio aus Dateien für die Datei-Transkription: 16-Bit-WAV direkt, alles andere (MP3, M4A, MP4, WMA, AAC, FLAC …) über
//! den Media-Foundation-Source-Reader, der selbst auf 16 kHz mono PCM umrechnet.

use crate::session::{into_mono_16k, MAX_CHANNELS, MAX_FILE_SAMPLES, PLAUSIBLE_RATES};
use std::path::Path;
use windows::core::HSTRING;
use windows::Win32::Media::MediaFoundation::{
    IMFMediaBuffer, IMFSourceReader, MFAudioFormat_PCM, MFCreateMediaType, MFCreateSourceReaderFromURL, MFMediaType_Audio, MFShutdown,
    MFStartup, MFSTARTUP_FULL, MF_MT_AUDIO_BITS_PER_SAMPLE, MF_MT_AUDIO_NUM_CHANNELS, MF_MT_AUDIO_SAMPLES_PER_SECOND, MF_MT_MAJOR_TYPE,
    MF_MT_SUBTYPE, MF_SOURCE_READERF_ENDOFSTREAM, MF_SOURCE_READERF_ERROR, MF_SOURCE_READER_ALL_STREAMS, MF_SOURCE_READER_FIRST_AUDIO_STREAM,
    MF_VERSION,
};
use windows::Win32::System::Com::{CoInitializeEx, CoUninitialize, COINIT_MULTITHREADED};

/// 16 kHz mono, höchstens `MAX_FILE_SAMPLES`. WAV wird erst nach geprüftem Kopf gelesen, alles andere über Media Foundation.
pub fn decode(path: &Path) -> Result<Vec<i16>, String> {
    match crate::session::decode_wav(path)? {
        Some(mono) => Ok(mono),
        None => decode_mf(path),
    }
}

/// Hält einen gesperrten Media-Foundation-Puffer und entsperrt ihn in jedem Fall (auch bei Panic)
struct Locked<'a>(&'a IMFMediaBuffer);
impl Drop for Locked<'_> {
    fn drop(&mut self) {
        // SAFETY: gleicht genau das erfolgreiche `Lock` dieses Wächters aus.
        let _ = unsafe { self.0.Unlock() };
    }
}

struct Com(bool);
impl Drop for Com {
    fn drop(&mut self) {
        if self.0 {
            // SAFETY: gleicht genau das erfolgreiche `CoInitializeEx` dieses Threads aus.
            unsafe { CoUninitialize() };
        }
    }
}

struct Mf;
impl Drop for Mf {
    fn drop(&mut self) {
        // SAFETY: gleicht genau das erfolgreiche `MFStartup` aus.
        let _ = unsafe { MFShutdown() };
    }
}

fn decode_mf(path: &Path) -> Result<Vec<i16>, String> {
    let err = |e: windows::core::Error| format!("Datei nicht lesbar ({})", e.message());
    // SAFETY: COM und Media Foundation leben bis zum Ende dieser Funktion (Wächter fallen nach dem Reader).
    let _com = Com(unsafe { CoInitializeEx(None, COINIT_MULTITHREADED) }.is_ok());
    // SAFETY: referenzgezählt; jedes erfolgreiche `MFStartup` bekommt sein `MFShutdown` im Drop.
    unsafe { MFStartup(MF_VERSION, MFSTARTUP_FULL) }
        .map_err(|_| "Media Foundation fehlt. Unter Windows N das Media Feature Pack installieren.".to_string())?;
    let _mf = Mf;
    // SAFETY: Pfad als nullterminierter HSTRING; alle Objekte sind referenzgezählt.
    unsafe {
        let reader: IMFSourceReader = MFCreateSourceReaderFromURL(&HSTRING::from(path.as_os_str()), None).map_err(err)?;
        let audio = MF_SOURCE_READER_FIRST_AUDIO_STREAM.0 as u32;
        let _ = reader.SetStreamSelection(MF_SOURCE_READER_ALL_STREAMS.0 as u32, false);
        reader.SetStreamSelection(audio, true).map_err(|_| "Keine Tonspur in der Datei.".to_string())?;
        let t = MFCreateMediaType().map_err(err)?;
        t.SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Audio).map_err(err)?;
        t.SetGUID(&MF_MT_SUBTYPE, &MFAudioFormat_PCM).map_err(err)?;
        t.SetUINT32(&MF_MT_AUDIO_BITS_PER_SAMPLE, 16).map_err(err)?;
        t.SetUINT32(&MF_MT_AUDIO_SAMPLES_PER_SECOND, crate::session::SAMPLE_RATE).map_err(err)?;
        t.SetUINT32(&MF_MT_AUDIO_NUM_CHANNELS, 1).map_err(err)?;
        reader.SetCurrentMediaType(audio, None, &t).map_err(err)?;
        let out = reader.GetCurrentMediaType(audio).map_err(err)?;
        let rate = out.GetUINT32(&MF_MT_AUDIO_SAMPLES_PER_SECOND).map_err(err)?;
        let channels = out.GetUINT32(&MF_MT_AUDIO_NUM_CHANNELS).map_err(err)?;
        if !PLAUSIBLE_RATES.contains(&rate) {
            return Err(format!("Unplausible Abtastrate ({rate} Hz)"));
        }
        let channels = u16::try_from(channels).ok().filter(|c| (1..=MAX_CHANNELS).contains(c)).ok_or("Unplausible Kanalzahl")?;
        // Eingangsgrenze in u128: so viele Samples ergeben höchstens `MAX_FILE_SAMPLES` bei 16 kHz mono
        let limit = (MAX_FILE_SAMPLES as u128 * channels as u128 * rate as u128).div_ceil(crate::session::SAMPLE_RATE as u128);
        let limit = usize::try_from(limit).unwrap_or(usize::MAX);
        let mut pcm: Vec<i16> = Vec::new();
        loop {
            let mut flags = 0u32;
            let mut sample = None;
            reader.ReadSample(audio, 0, None, Some(&mut flags), None, Some(&mut sample)).map_err(err)?;
            if flags & MF_SOURCE_READERF_ERROR.0 as u32 != 0 {
                return Err("Datei nicht lesbar (Decoder-Fehler)".into());
            }
            if let Some(sample) = sample {
                let buffer = sample.ConvertToContiguousBuffer().map_err(err)?;
                let mut ptr = std::ptr::null_mut();
                let mut len = 0u32;
                buffer.Lock(&mut ptr, None, Some(&mut len)).map_err(err)?;
                let _locked = Locked(&buffer);
                if !ptr.is_null() && len > 0 {
                    // SAFETY: `Lock` lieferte einen gültigen, nicht leeren Zeiger auf `len` Bytes; gültig bis `Unlock` im Wächter.
                    let bytes = std::slice::from_raw_parts(ptr, len as usize);
                    let room = limit.saturating_sub(pcm.len());
                    pcm.extend(bytes.chunks_exact(2).take(room).map(|c| i16::from_le_bytes([c[0], c[1]])));
                }
            }
            if flags & MF_SOURCE_READERF_ENDOFSTREAM.0 as u32 != 0 || pcm.len() >= limit {
                break;
            }
        }
        into_mono_16k(pcm, rate, channels, MAX_FILE_SAMPLES)
    }
}
