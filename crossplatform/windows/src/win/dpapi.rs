//! Geheimnisse auf der Platte: Agent-Tokens, Sync-Schlüssel (`pairing.json`) und Webhook-Secrets.
//!
//! Unter Windows versiegelt DPAPI (`CryptProtectData`, Bereich `CurrentUser`, nie mit Dialog): nur dieses Windows-Konto
//! auf diesem Rechner kann die Dateien wieder öffnen. Andere Systeme bauen und testen mit einem deterministischen
//! Test-Umschlag, dessen Name im Dateikopf (`test-envelope-unsicher`) klar sagt, dass er nichts schützt außer vor
//! Klartext-Suche. Ein unter Windows geschriebener Umschlag öffnet sich nie mit dem Test-Umschlag und umgekehrt.
//!
//! Das Dateiformat (`TELLSEAL1`, Migration alter Klartext-Dateien) liegt in `tell_core::connections`.
#[cfg(windows)]
use std::io;
use tell_core::connections::Sealer;
pub use tell_desktop::test_envelope::TestEnvelope;

/// Windows-DPAPI für das angemeldete Konto
pub struct Dpapi;

#[cfg(windows)]
impl Sealer for Dpapi {
    fn scheme(&self) -> &'static str {
        "dpapi"
    }
    fn protect(&self, plain: &[u8]) -> io::Result<Vec<u8>> {
        crypt(plain, true)
    }
    fn unprotect(&self, sealed: &[u8]) -> io::Result<Vec<u8>> {
        crypt(sealed, false)
    }
}

#[cfg(windows)]
fn crypt(input: &[u8], protect: bool) -> io::Result<Vec<u8>> {
    use windows_sys::Win32::{
        Foundation::LocalFree,
        Security::Cryptography::{CryptProtectData, CryptUnprotectData, CRYPTPROTECT_UI_FORBIDDEN, CRYPT_INTEGER_BLOB},
    };
    let len = u32::try_from(input.len()).map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "Geheimnis zu groß"))?;
    let data_in = CRYPT_INTEGER_BLOB { cbData: len, pbData: input.as_ptr().cast_mut() };
    let mut out = CRYPT_INTEGER_BLOB::default();
    // SAFETY: `data_in` zeigt auf `input`, das während des Aufrufs lebt und nicht verändert wird. `out` füllt DPAPI mit
    // eigenem Speicher, den wir nach dem Kopieren mit `LocalFree` zurückgeben.
    let ok = unsafe {
        if protect {
            CryptProtectData(&data_in, std::ptr::null(), std::ptr::null(), std::ptr::null(), std::ptr::null(), CRYPTPROTECT_UI_FORBIDDEN, &mut out)
        } else {
            CryptUnprotectData(&data_in, std::ptr::null_mut(), std::ptr::null(), std::ptr::null(), std::ptr::null(), CRYPTPROTECT_UI_FORBIDDEN, &mut out)
        }
    };
    if ok == 0 || out.pbData.is_null() {
        let error = io::Error::last_os_error();
        if !out.pbData.is_null() {
            // SAFETY: defensiv: hat DPAPI trotz Fehler einen Puffer geliefert, gehört er uns und wird genau einmal frei
            unsafe { LocalFree(out.pbData.cast()) };
        }
        return Err(io::Error::new(io::ErrorKind::PermissionDenied, format!("DPAPI: {error}")));
    }
    let len = out.cbData as usize;
    // SAFETY: Bei Erfolg zeigt `out.pbData` auf `out.cbData` Bytes, die DPAPI mit `LocalAlloc` angelegt hat.
    let bytes = unsafe { std::slice::from_raw_parts(out.pbData, len) }.to_vec();
    if !protect {
        // Klartext nicht im freigegebenen Heap liegen lassen. `write_volatile`, damit der Optimierer das Nullen vor der
        // Freigabe nicht als tote Schreiboperation streicht.
        for i in 0..len {
            // SAFETY: `i < len`, der Puffer ist noch nicht freigegeben
            unsafe { std::ptr::write_volatile(out.pbData.add(i), 0) };
        }
        std::sync::atomic::compiler_fence(std::sync::atomic::Ordering::SeqCst);
    }
    // SAFETY: einmalige Freigabe des von DPAPI gelieferten Puffers
    unsafe { LocalFree(out.pbData.cast()) };
    Ok(bytes)
}

/// Versiegelung dieses Systems: DPAPI unter Windows, sonst der Test-Umschlag
pub fn platform() -> &'static dyn Sealer {
    #[cfg(windows)]
    {
        &Dpapi
    }
    #[cfg(not(windows))]
    {
        &TestEnvelope
    }
}

/// Für alle Geheimnis-Dateien des Prozesses einsetzen. Früh aufrufen (vor Webhooks, Server, MCP); mehrfach harmlos.
pub fn install() {
    tell_core::connections::install_sealer(platform());
}

#[cfg(test)]
mod tests {
    use super::*;
    use tell_core::connections::{read_secret, write_secret, SEAL_MAGIC};

    #[test]
    fn envelope_roundtrips_hides_plaintext_and_rejects_tampering() {
        let secret = b"tell-sync://pair?key=sehr-geheim";
        let sealed = TestEnvelope.protect(secret).unwrap();
        assert!(!sealed.windows(10).any(|w| w == &secret[..10]));
        assert_eq!(TestEnvelope.unprotect(&sealed).unwrap(), secret);
        let mut bad = sealed.clone();
        bad[12] ^= 1;
        assert!(TestEnvelope.unprotect(&bad).is_err());

        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("pairing.json");
        write_secret(platform(), &path, secret).unwrap();
        let disk = std::fs::read(&path).unwrap();
        assert!(disk.starts_with(SEAL_MAGIC));
        assert!(!disk.windows(11).any(|w| w == b"sehr-geheim"));
        assert_eq!(read_secret(platform(), &path).unwrap().unwrap(), secret);
    }
}
