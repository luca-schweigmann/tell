//! Unsicherer Test-Umschlag für Tests und Prüfbauten ohne echten Schlüsselspeicher. Kein Schutz: Schlüssel und Verfahren
//! stehen hier im Klartext. Eine ausgelieferte Plattform setzt immer ihren eigenen `Sealer` ein (Windows: DPAPI).
use std::io;
use tell_core::connections::Sealer;

/// Deterministischer Umschlag für Tests und Nicht-Windows-Builds: SHA-256-Schlüsselstrom (XOR) plus Prüfsumme.
/// Schützt nur davor, dass Klartext auf der Platte steht; Windows nutzt ihn nie.
pub struct TestEnvelope;

const TEST_KEY: &[u8] = b"tell-test-envelope-v1 (kein Schutz, nur gegen Klartext auf der Platte)";

impl TestEnvelope {
    fn stream(len: usize) -> Vec<u8> {
        use sha2::{Digest, Sha256};
        (0u64..)
            .flat_map(|i| Sha256::new().chain_update(TEST_KEY).chain_update(i.to_le_bytes()).finalize())
            .take(len)
            .collect()
    }
    fn check(plain: &[u8]) -> [u8; 8] {
        use sha2::{Digest, Sha256};
        let d = Sha256::new().chain_update(TEST_KEY).chain_update(plain).finalize();
        d[..8].try_into().expect("8 Bytes")
    }
}

impl Sealer for TestEnvelope {
    fn scheme(&self) -> &'static str {
        "test-envelope-unsicher"
    }
    fn protect(&self, plain: &[u8]) -> io::Result<Vec<u8>> {
        let mut out = Self::check(plain).to_vec();
        out.extend(plain.iter().zip(Self::stream(plain.len())).map(|(p, k)| p ^ k));
        Ok(out)
    }
    fn unprotect(&self, sealed: &[u8]) -> io::Result<Vec<u8>> {
        let (check, body) = sealed.split_at_checked(8).ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, "Umschlag zu kurz"))?;
        let plain: Vec<u8> = body.iter().zip(Self::stream(body.len())).map(|(c, k)| c ^ k).collect();
        if Self::check(&plain) != check {
            return Err(io::Error::new(io::ErrorKind::InvalidData, "Umschlag beschädigt"));
        }
        Ok(plain)
    }
}
