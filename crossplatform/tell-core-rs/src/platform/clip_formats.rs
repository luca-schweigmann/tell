//! Übergabe einer gesicherten Zwischenablage (alle Formate) an `tell clipboard-serve`: je Format Länge + MIME-Typ + Länge +
//! Inhalt (Little Endian). Rein und plattformneutral, damit die Kodierung überall getestet ist.

/// MIME-Typ höchstens so lang (sonst ist die Eingabe kaputt)
const MAX_MIME: usize = 256;
/// Kein echtes Format: der reine Text, der beim Belegen noch in der Zwischenablage liegen muss (sonst nichts verändern)
pub const EXPECT_MIME: &str = "x-tell-expect";

/// Wie `encode`, davor optional der erwartete Text (`EXPECT_MIME`)
pub fn encode_with_expect(formats: &[(String, Vec<u8>)], expect: Option<&[u8]>) -> Vec<u8> {
    let mut all: Vec<(String, Vec<u8>)> = expect.map(|e| vec![(EXPECT_MIME.to_string(), e.to_vec())]).unwrap_or_default();
    all.extend_from_slice(formats);
    encode(&all)
}

/// Trennt den erwarteten Text von den Formaten
pub fn split_expect(mut formats: Vec<(String, Vec<u8>)>) -> (Vec<(String, Vec<u8>)>, Option<Vec<u8>>) {
    let expect = formats.iter().position(|(m, _)| m == EXPECT_MIME).map(|i| formats.remove(i).1);
    (formats, expect)
}

pub fn encode(formats: &[(String, Vec<u8>)]) -> Vec<u8> {
    let mut out = Vec::with_capacity(formats.iter().map(|(m, d)| 12 + m.len() + d.len()).sum());
    for (mime, data) in formats {
        out.extend_from_slice(&(mime.len() as u32).to_le_bytes());
        out.extend_from_slice(mime.as_bytes());
        out.extend_from_slice(&(data.len() as u64).to_le_bytes());
        out.extend_from_slice(data);
    }
    out
}

/// `None`, wenn die Eingabe abgeschnitten oder unsinnig ist; dann wird nichts angeboten
pub fn decode(mut bytes: &[u8]) -> Option<Vec<(String, Vec<u8>)>> {
    let mut formats = Vec::new();
    let take = |n: usize, bytes: &mut &[u8]| -> Option<Vec<u8>> {
        let (head, rest) = (bytes.get(..n)?, bytes.get(n..)?);
        *bytes = rest;
        Some(head.to_vec())
    };
    while !bytes.is_empty() {
        let len = u32::from_le_bytes(take(4, &mut bytes)?.try_into().ok()?) as usize;
        if len == 0 || len > MAX_MIME {
            return None;
        }
        let mime = String::from_utf8(take(len, &mut bytes)?).ok()?;
        let size = usize::try_from(u64::from_le_bytes(take(8, &mut bytes)?.try_into().ok()?)).ok()?;
        formats.push((mime, take(size, &mut bytes)?));
    }
    (!formats.is_empty()).then_some(formats)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn roundtrip_and_rejects_garbage() {
        let f = vec![("text/html".to_string(), b"<b>Hallo</b>".to_vec()), ("image/png".to_string(), vec![0x89, b'P', b'N', b'G', 0, 255]), ("text/plain;charset=utf-8".to_string(), "Grüße".as_bytes().to_vec())];
        let bytes = encode(&f);
        assert_eq!(decode(&bytes), Some(f.clone()));
        assert_eq!(decode(&bytes[..bytes.len() - 1]), None, "abgeschnitten");
        assert_eq!(decode(&[]), None);
        assert_eq!(decode(&[0, 0, 0, 0]), None, "leerer MIME-Typ");
        assert_eq!(decode(&[255, 255, 255, 255, 1]), None);
        let (back, expect) = split_expect(decode(&encode_with_expect(&f, Some(b"Diktat"))).unwrap());
        assert_eq!((back, expect.as_deref()), (f.clone(), Some(&b"Diktat"[..])));
        assert_eq!(split_expect(decode(&encode_with_expect(&f, None)).unwrap()), (f, None));
    }
}
