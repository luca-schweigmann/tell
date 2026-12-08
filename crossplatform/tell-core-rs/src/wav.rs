//! 16-bit-PCM-WAV (RIFF, 44-Byte-Kopf) schreiben, lesen und reparieren. Das Format ist das von `WavWriter.swift`.

use std::fs::File;
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::path::Path;

pub const HEADER_LEN: u64 = 44;

/// 44-Byte-Kopf für `data_bytes` Nutzdaten
pub fn header(data_bytes: u32, sample_rate: u32, channels: u16) -> [u8; 44] {
    let mut h = [0u8; 44];
    h[0..4].copy_from_slice(b"RIFF");
    h[4..8].copy_from_slice(&(36u32.wrapping_add(data_bytes)).to_le_bytes());
    h[8..12].copy_from_slice(b"WAVE");
    h[12..16].copy_from_slice(b"fmt ");
    h[16..20].copy_from_slice(&16u32.to_le_bytes());
    h[20..22].copy_from_slice(&1u16.to_le_bytes());
    h[22..24].copy_from_slice(&channels.to_le_bytes());
    h[24..28].copy_from_slice(&sample_rate.to_le_bytes());
    h[28..32].copy_from_slice(&(sample_rate * channels as u32 * 2).to_le_bytes());
    h[32..34].copy_from_slice(&(channels * 2).to_le_bytes());
    h[34..36].copy_from_slice(&16u16.to_le_bytes());
    h[36..40].copy_from_slice(b"data");
    h[40..44].copy_from_slice(&data_bytes.to_le_bytes());
    h
}

/// Komplette WAV-Datei im Speicher
pub fn encode(samples: &[i16], sample_rate: u32) -> Vec<u8> {
    let mut out = Vec::with_capacity(44 + samples.len() * 2);
    out.extend_from_slice(&header((samples.len() * 2) as u32, sample_rate, 1));
    for s in samples {
        out.extend_from_slice(&s.to_le_bytes());
    }
    out
}

/// Kopf-Längen (Offset 4 und 40) setzen, Schreibposition danach wieder ans Dateiende
pub fn patch_sizes(f: &mut File, data_bytes: u64) -> io::Result<()> {
    let data = data_bytes.min(u32::MAX as u64 - 36) as u32;
    f.seek(SeekFrom::Start(4))?;
    f.write_all(&(36 + data).to_le_bytes())?;
    f.seek(SeekFrom::Start(40))?;
    f.write_all(&data.to_le_bytes())?;
    f.seek(SeekFrom::End(0))?;
    Ok(())
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Info {
    pub sample_rate: u32,
    pub channels: u16,
    pub bits: u16,
    /// im Kopf eingetragene Nutzdaten-Bytes
    pub declared_data_bytes: u32,
}

/// Kopf lesen (nur die ersten 44 Byte). None = kein RIFF/WAVE-Kopf.
pub fn read_info(path: &Path) -> io::Result<Option<Info>> {
    info_of(&mut File::open(path)?)
}

fn info_of(f: &mut File) -> io::Result<Option<Info>> {
    let mut buf = [0u8; 44];
    if f.read(&mut buf)? < 44 || &buf[0..4] != b"RIFF" || &buf[8..12] != b"WAVE" {
        return Ok(None);
    }
    Ok(Some(Info {
        channels: u16::from_le_bytes([buf[22], buf[23]]),
        sample_rate: u32::from_le_bytes([buf[24], buf[25], buf[26], buf[27]]),
        bits: u16::from_le_bytes([buf[34], buf[35]]),
        declared_data_bytes: u32::from_le_bytes([buf[40], buf[41], buf[42], buf[43]]),
    }))
}

/// Eine Aufnahme ohne `finish` (Absturz): Kopf aus der Dateigröße neu setzen. Gibt die Zahl der Samples zurück.
pub fn repair(f: &mut File, fallback_rate: u32) -> io::Result<u64> {
    let info = info_of(f)?;
    let size = f.metadata()?.len();
    let data_bytes = size.saturating_sub(HEADER_LEN) & !1;
    if info.is_none() {
        // Kopf kaputt oder nie geschrieben: Standard-Kopf voranstellen (die ersten 44 Byte sind ohnehin Kopf-Platz)
        f.seek(SeekFrom::Start(0))?;
        f.write_all(&header(data_bytes as u32, fallback_rate, 1))?;
    } else {
        patch_sizes(f, data_bytes)?;
    }
    f.sync_all()?;
    Ok(data_bytes / 2)
}

#[derive(Debug, Clone, PartialEq)]
pub struct Pcm {
    pub samples: Vec<i16>,
    pub sample_rate: u32,
    pub channels: u16,
}

/// 16-bit-PCM lesen, nachsichtig: steht im Kopf 0 oder mehr als in der Datei liegt, zählt der Rest der Datei.
pub fn read_pcm16(path: &Path) -> io::Result<Pcm> {
    let d = std::fs::read(path)?;
    let bad = |m: &str| io::Error::new(io::ErrorKind::InvalidData, format!("{m}: {}", path.display()));
    if d.len() < 12 || &d[0..4] != b"RIFF" || &d[8..12] != b"WAVE" {
        return Err(bad("kein RIFF/WAV"));
    }
    let u16_at = |o: usize| u16::from_le_bytes([d[o], d[o + 1]]);
    let u32_at = |o: usize| u32::from_le_bytes([d[o], d[o + 1], d[o + 2], d[o + 3]]);
    let (mut rate, mut channels, mut bits) = (16_000u32, 1u16, 16u16);
    let mut i = 12usize;
    while i + 8 <= d.len() {
        let id = &d[i..i + 4];
        let size = u32_at(i + 4) as usize;
        if id == b"fmt " && i + 24 <= d.len() {
            channels = u16_at(i + 10);
            rate = u32_at(i + 12);
            bits = u16_at(i + 22);
        }
        if id == b"data" {
            if bits != 16 {
                return Err(bad(&format!("{bits} bit statt 16")));
            }
            let start = i + 8;
            let remaining = d.len() - start;
            let n = if size == 0 || size > remaining { remaining } else { size } & !1;
            let samples = d[start..start + n].chunks_exact(2).map(|c| i16::from_le_bytes([c[0], c[1]])).collect();
            return Ok(Pcm { samples, sample_rate: rate, channels });
        }
        i += 8 + size + (size & 1);
    }
    Err(bad("kein data-Chunk"))
}

pub fn to_f32(samples: &[i16]) -> Vec<f32> {
    samples.iter().map(|s| *s as f32 / 32768.0).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn encode_read_roundtrip() {
        let dir = tempfile::tempdir().unwrap();
        let p = dir.path().join("a.wav");
        let s: Vec<i16> = (0..1000).map(|i| (i * 7 % 3000) as i16).collect();
        std::fs::write(&p, encode(&s, 16_000)).unwrap();
        let pcm = read_pcm16(&p).unwrap();
        assert_eq!((pcm.sample_rate, pcm.channels, pcm.samples), (16_000, 1, s));
        assert_eq!(read_info(&p).unwrap().unwrap().declared_data_bytes, 2000);
    }
}
