//! 16-bit-PCM-WAV (RIFF, 44-Byte-Kopf) schreiben, lesen und reparieren. Das Format ist das von `WavWriter.swift`.

use std::fs::File;
use std::io::{self, BufReader, Read, Seek, SeekFrom, Write};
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

/// Exakt `buf` ab `offset` schreiben, ohne zusätzliche Seek-Syscalls.
#[cfg(unix)]
pub fn write_all_at(f: &File, buf: &[u8], offset: u64) -> io::Result<()> {
    use std::os::unix::fs::FileExt;
    f.write_all_at(buf, offset)
}

/// Exakt `buf` ab `offset` schreiben, ohne zusätzliche Seek-Syscalls.
#[cfg(windows)]
pub fn write_all_at(f: &File, mut buf: &[u8], mut offset: u64) -> io::Result<()> {
    use std::os::windows::fs::FileExt;
    while !buf.is_empty() {
        let n = f.seek_write(buf, offset)?;
        if n == 0 {
            return Err(io::Error::new(io::ErrorKind::WriteZero, "failed to write whole buffer"));
        }
        buf = &buf[n..];
        offset += n as u64;
    }
    Ok(())
}

/// Fallback für sonstige Plattformen.
#[cfg(not(any(unix, windows)))]
pub fn write_all_at(f: &mut File, buf: &[u8], offset: u64) -> io::Result<()> {
    f.seek(SeekFrom::Start(offset))?;
    f.write_all(buf)?;
    f.seek(SeekFrom::End(0))?;
    Ok(())
}

/// Kompletten 44-Byte-WAV-Kopf in einem einzigen Schreibaufruf an Offset 0 schreiben (0 Seeks).
pub fn write_header(f: &mut File, data_bytes: u64, sample_rate: u32, channels: u16) -> io::Result<()> {
    let data = data_bytes.min(u32::MAX as u64 - 36) as u32;
    let hdr = header(data, sample_rate, channels);
    write_all_at(f, &hdr, 0)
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

/// Gleitkomma-PCM, blockweise aus der WAV-Datei gelesen (kein voller i16-Zwischenpuffer: spart bei 20 Minuten
/// Aufnahmen den 38–115 MB großen Speicher-Peak von `read_pcm16` + `to_f32`).
#[derive(Debug, Clone, PartialEq)]
pub struct PcmF32 {
    pub samples: Vec<f32>,
    pub sample_rate: u32,
    pub channels: u16,
}

/// 16-bit-PCM blockweise lesen und direkt in `-1.0..=1.0` wandeln. Verhält sich tolerant wie `read_pcm16`:
/// Kopfangaben jenseits des Dateiendes zählen nur bis zum tatsächlichen Ende, fehlende/übergroße Längen werden geklemmt.
pub fn read_f32(path: &Path) -> io::Result<PcmF32> {
    let mut f = BufReader::with_capacity(64 << 10, File::open(path)?);
    let bad = |m: &str| io::Error::new(io::ErrorKind::InvalidData, format!("{m}: {}", path.display()));
    let mut head = [0u8; 12];
    f.read_exact(&mut head).map_err(|_| bad("kein RIFF/WAV"))?;
    if &head[0..4] != b"RIFF" || &head[8..12] != b"WAVE" {
        return Err(bad("kein RIFF/WAV"));
    }
    let (mut rate, mut channels, mut bits) = (16_000u32, 1u16, 16u16);
    loop {
        let mut ch = [0u8; 8];
        if f.read_exact(&mut ch).is_err() {
            return Err(bad("kein data-Chunk"));
        }
        let size = u32::from_le_bytes([ch[4], ch[5], ch[6], ch[7]]) as u64;
        if &ch[0..4] == b"fmt " {
            if size < 16 {
                return Err(bad("fmt-Chunk zu kurz"));
            }
            let mut fmt = vec![0u8; 16];
            f.read_exact(&mut fmt)?;
            channels = u16::from_le_bytes([fmt[2], fmt[3]]);
            rate = u32::from_le_bytes([fmt[4], fmt[5], fmt[6], fmt[7]]);
            bits = u16::from_le_bytes([fmt[14], fmt[15]]);
            let rest = size - 16;
            if rest > 0 {
                f.seek(SeekFrom::Current((rest + (size & 1)) as i64))?;
            }
            continue;
        }
        if &ch[0..4] == b"data" {
            if bits != 16 {
                return Err(bad(&format!("{bits} bit statt 16")));
            }
            let declared = (size > 0).then_some(size);
            let mut remaining = declared;
            let mut samples = Vec::with_capacity(declared.unwrap_or(16_000).min(1 << 20) as usize / 2);
            let mut buf = [0u8; 64 * 1024];
            let mut carry: Option<u8> = None;
            loop {
                let want = remaining.map(|r| r.min(buf.len() as u64) as usize).unwrap_or(buf.len());
                if want == 0 {
                    break;
                }
                let n = f.read(&mut buf[..want])?;
                if n == 0 {
                    break;
                }
                let mut data = &buf[..n];
                if let Some(lo) = carry.take() {
                    samples.push(i16::from_le_bytes([lo, data[0]]) as f32 / 32768.0);
                    data = &data[1..];
                }
                let chunks = data.chunks_exact(2);
                let rem = chunks.remainder().first().copied();
                samples.extend(chunks.map(|c| i16::from_le_bytes([c[0], c[1]]) as f32 / 32768.0));
                carry = rem;
                if let Some(r) = remaining.as_mut() {
                    *r = r.saturating_sub(n as u64);
                    if *r == 0 {
                        if size & 1 == 1 {
                            let mut pad = [0u8; 1];
                            let _ = f.read(&mut pad);
                        }
                        break;
                    }
                }
            }
            return Ok(PcmF32 { samples, sample_rate: rate, channels });
        }
        let skip = size + (size & 1);
        f.seek(SeekFrom::Current(skip as i64))?;
    }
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

    #[test]
    fn blockwise_f32_read_matches_pcm16_conversion() {
        let dir = tempfile::tempdir().unwrap();
        let p = dir.path().join("b.wav");
        let s: Vec<i16> = (0..100_000).map(|i| ((i * 37 % 65536) as i32 - 32768) as i16).collect();
        std::fs::write(&p, encode(&s, 16_000)).unwrap();
        let want = to_f32(&s);
        let got = read_f32(&p).unwrap();
        assert_eq!((got.sample_rate, got.channels), (16_000, 1));
        assert_eq!(got.samples, want);
        // abgeschnittene Datei mit zu großem data-Chunk bleibt tolerant
        let truncated = dir.path().join("t.wav");
        std::fs::write(&truncated, &std::fs::read(&p).unwrap()[..44 + 4000]).unwrap();
        assert_eq!(read_f32(&truncated).unwrap().samples.len(), 2000);
    }

    #[test]
    fn write_all_at_and_write_header_update_in_place_without_corruption() {
        let dir = tempfile::tempdir().unwrap();
        let p = dir.path().join("stream.wav");
        let mut f = std::fs::OpenOptions::new().read(true).write(true).create_new(true).open(&p).unwrap();
        write_header(&mut f, 0, 16_000, 1).unwrap();
        let block1: Vec<i16> = (0..320).map(|i| i as i16 * 3).collect();
        let block2: Vec<i16> = (320..640).map(|i| -(i as i16) * 2).collect();
        let to_bytes = |s: &[i16]| s.iter().flat_map(|v| v.to_le_bytes()).collect::<Vec<u8>>();
        write_all_at(&f, &to_bytes(&block1), HEADER_LEN).unwrap();
        write_header(&mut f, (block1.len() * 2) as u64, 16_000, 1).unwrap();
        assert_eq!(read_info(&p).unwrap().unwrap().declared_data_bytes, 640);
        write_all_at(&f, &to_bytes(&block2), HEADER_LEN + 640).unwrap();
        write_header(&mut f, ((block1.len() + block2.len()) * 2) as u64, 16_000, 1).unwrap();
        let pcm = read_pcm16(&p).unwrap();
        let mut expected = block1;
        expected.extend(block2);
        assert_eq!((pcm.sample_rate, pcm.channels, pcm.samples), (16_000, 1, expected));
        assert_eq!(read_info(&p).unwrap().unwrap().declared_data_bytes, 1280);
    }
}
