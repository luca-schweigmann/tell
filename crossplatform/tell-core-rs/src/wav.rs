//! 16-bit-PCM-WAV (RIFF, 44-Byte-Kopf) schreiben, lesen und reparieren. Das Format ist das von `WavWriter.swift`.

use std::fs::File;
use std::io::{self, BufRead, BufReader, Read, Seek, SeekFrom, Write};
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

fn plausible(rate: u32) -> bool {
    (8_000..=192_000).contains(&rate)
}

/// Abtastrate aus dem Kopf einer liegengebliebenen Aufnahme. Ist die Kennung zerstört, zählen die Format-Felder, solange sie
/// zu unserem Kopf passen (PCM, mono, 16 bit). `None`: unlesbar oder keine Rate, die es gibt.
pub fn recorded_rate(f: &mut File) -> io::Result<Option<u32>> {
    f.seek(SeekFrom::Start(0))?;
    if let Some(info) = info_of(f)? {
        return Ok(Some(info.sample_rate).filter(|rate| plausible(*rate)));
    }
    let mut buf = [0u8; HEADER_LEN as usize];
    f.seek(SeekFrom::Start(0))?;
    if f.read_exact(&mut buf).is_err() {
        return Ok(None);
    }
    let rate = u32::from_le_bytes([buf[24], buf[25], buf[26], buf[27]]);
    Ok((plausible(rate) && buf[20..36] == header(0, rate, 1)[20..36]).then_some(rate))
}

/// Eine Aufnahme ohne `finish` (Absturz): Kopf aus der Dateigröße neu setzen. Gibt die Zahl der Samples zurück.
/// `fallback_rate` gilt nur, wenn im Kopf keine brauchbare Rate steht ([`recorded_rate`]).
pub fn repair(f: &mut File, fallback_rate: u32) -> io::Result<u64> {
    let rate = recorded_rate(f)?;
    f.seek(SeekFrom::Start(0))?;
    let info = info_of(f)?.filter(|info| plausible(info.sample_rate));
    let size = f.metadata()?.len();
    let data_bytes = size.saturating_sub(HEADER_LEN) & !1;
    if info.is_none() {
        // Kopf kaputt oder nie geschrieben: Standard-Kopf voranstellen (die ersten 44 Byte sind ohnehin Kopf-Platz)
        f.seek(SeekFrom::Start(0))?;
        f.write_all(&header(data_bytes as u32, rate.unwrap_or(fallback_rate), 1))?;
    } else {
        patch_sizes(f, data_bytes)?;
    }
    f.sync_all()?;
    Ok(data_bytes / 2)
}

#[derive(Debug, Clone, PartialEq)]
pub struct Pcm<T = i16> {
    pub samples: Vec<T>,
    pub sample_rate: u32,
    pub channels: u16,
}

/// 16-bit-PCM lesen, nachsichtig: steht im Kopf 0 oder mehr als in der Datei liegt, zählt der Rest der Datei.
pub fn read_pcm16(path: &Path) -> io::Result<Pcm> {
    read_samples(path, std::convert::identity)
}

pub(crate) fn normalized(sample: i16) -> f32 {
    sample as f32 / 32768.0
}

pub fn to_f32(samples: &[i16]) -> Vec<f32> {
    samples.iter().copied().map(normalized).collect()
}

pub type PcmF32 = Pcm<f32>;

/// Direkt in Gleitkomma-PCM wandeln, ohne einen zweiten, vollständigen i16-Puffer.
pub fn read_f32(path: &Path) -> io::Result<PcmF32> {
    read_samples(path, normalized)
}

fn read_samples<T>(path: &Path, convert: impl Fn(i16) -> T) -> io::Result<Pcm<T>> {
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
            let mut fmt = [0u8; 16];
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
            // Nur tatsächlich vorhandene Bytes reservieren, auch bei unvollständigem WAV-Kopf.
            let mut samples = Vec::new();
            let meta = f.get_ref().metadata()?;
            if meta.is_file() {
                let available = meta.len().saturating_sub(f.stream_position()?);
                let bytes = if size == 0 { available } else { size.min(available) };
                let count = usize::try_from(bytes / 2).map_err(|_| bad("WAV-Datei zu groß"))?;
                samples.try_reserve_exact(count).map_err(|_| io::ErrorKind::OutOfMemory)?;
            }
            let mut data = f.take(if size == 0 { u64::MAX } else { size });
            let mut carry = None;
            loop {
                let block = data.fill_buf()?;
                if block.is_empty() {
                    break;
                }
                let n = block.len();
                let bytes = if let Some(lo) = carry {
                    samples.push(convert(i16::from_le_bytes([lo, block[0]])));
                    &block[1..]
                } else {
                    block
                };
                let (pairs, rest) = bytes.as_chunks::<2>();
                samples.extend(pairs.iter().map(|&pair| convert(i16::from_le_bytes(pair))));
                carry = rest.first().copied();
                data.consume(n);
            }
            return Ok(Pcm { samples, sample_rate: rate, channels });
        }
        let skip = size + (size & 1);
        f.seek(SeekFrom::Current(skip as i64))?;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Auch ein heiler RIFF-Kopf zählt nur mit einer Abtastrate, die es gibt. `repair` ersetzt sie dann durch die Ausweich-Rate.
    #[test]
    fn an_intact_header_with_an_absurd_rate_counts_as_unreadable() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("rate.wav");
        for (rate, plausible) in [(0u32, false), (7_999, false), (8_000, true), (48_000, true), (192_000, true), (192_001, false), (4_000_000_000, false)] {
            let mut wav = encode(&[1, 2, 3], 16_000);
            wav[24..28].copy_from_slice(&rate.to_le_bytes());
            std::fs::write(&path, wav).unwrap();
            let mut file = std::fs::OpenOptions::new().read(true).write(true).open(&path).unwrap();
            assert_eq!(recorded_rate(&mut file).unwrap(), plausible.then_some(rate), "{rate}");
            assert_eq!(repair(&mut file, 16_000).unwrap(), 3, "{rate}");
            let pcm = read_pcm16(&path).unwrap();
            assert_eq!((pcm.sample_rate, pcm.samples), (if plausible { rate } else { 16_000 }, vec![1, 2, 3]), "{rate}");
        }
    }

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
    fn both_readers_skip_padded_chunks_and_obey_the_audio_boundary() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("chunks.wav");
        let samples: Vec<_> = (0..65_537).map(|i| i as i16).collect();
        let mut wav = encode(&samples, 48_000);
        wav[22..24].copy_from_slice(&2u16.to_le_bytes());
        wav.splice(36..36, *b"JUNK\x03\0\0\0abc\0");
        wav.push(0xff);
        for (declared, len) in [(0, samples.len()), (u32::MAX, samples.len()), (65_537, 32_768), (2, 1)] {
            wav[52..56].copy_from_slice(&declared.to_le_bytes());
            std::fs::write(&path, &wav).unwrap();
            let pcm = read_pcm16(&path).unwrap();
            assert_eq!((pcm.sample_rate, pcm.channels), (48_000, 2));
            assert_eq!(pcm.samples, samples[..len]);
            let floats = read_f32(&path).unwrap();
            assert_eq!((floats.sample_rate, floats.channels), (48_000, 2));
            assert_eq!(floats.samples, to_f32(&samples[..len]));
        }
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
