//! Tell-Relay über `curl`: nur HTTPS mit den Zertifikaten des Systems, nie Umleitungen. `curl` ist schon für Updates und
//! Webhooks Voraussetzung.
//!
//! In den Argumenten steht nichts als `--disable --config -`. Adresse, Bearer-Token und Kopfzeilen gehen über stdin, der (schon
//! verschlüsselte) Inhalt über eine 0600-Datei, die mit der Anfrage verschwindet. `--disable` hält eine `~/.curlrc` heraus, in
//! der jemand etwa `insecure` stehen hat.

use std::{
    fs,
    io::{self, Write},
    os::unix::fs::OpenOptionsExt,
    path::{Path, PathBuf},
    time::Duration,
};
use tell_core::platform::{CommandRunner, RunOptions, SystemRunner};
use tell_desktop::sync::{RelayHttp, Result, SyncError, MAX_BLOB};
use url::Url;

pub const ARGS: [&str; 3] = ["--disable", "--config", "-"];
/// Beendet `curl` sich nach `max_time` nicht selbst, wird es nach dieser Frist abgeschossen
pub(crate) const GRACE: Duration = Duration::from_secs(5);

#[derive(Clone)]
pub struct CurlHttp {
    pub program: PathBuf,
    /// Ordner nur für diesen Benutzer, für den Inhalt einer laufenden Anfrage
    pub dir: PathBuf,
    /// So lange darf eine Anfrage höchstens dauern. Ohne Fortschritt bricht `curl` schon nach 30 s ab.
    pub max_time: Duration,
}

impl CurlHttp {
    pub fn new(home: &Path) -> Self {
        Self { program: "curl".into(), dir: home.join("data/sync"), max_time: Duration::from_secs(300) }
    }
}

/// Inhalt einer laufenden Anfrage. Verschwindet auf jedem Weg hinaus.
pub(crate) struct Upload(pub(crate) PathBuf);

impl Upload {
    pub(crate) fn new(dir: &Path, body: &[u8]) -> io::Result<Self> {
        tell_core::fsutil::ensure_private_dir(dir)?;
        let upload = Self(dir.join(format!(".relay-{}.tmp", tell_core::fsutil::uuid_v4())));
        fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(&upload.0)?.write_all(body)?;
        Ok(upload)
    }
}

impl Drop for Upload {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.0);
    }
}

/// `name = "wert"`. Steuerzeichen könnten eine weitere Zeile oder Kopfzeile einschleusen.
pub(crate) fn option(name: &str, value: &str) -> Result<String> {
    if value.chars().any(char::is_control) {
        return Err(SyncError::Response);
    }
    Ok(format!("{name} = \"{}\"\n", value.replace('\\', "\\\\").replace('"', "\\\"")))
}

fn config(max_time: Duration, method: &str, url: &Url, bearer: &str, content_type: Option<&str>, upload: Option<&Upload>) -> Result<String> {
    let mut c = String::from("silent\ngloboff\nproto = \"=https\"\ntlsv1.2\nmax-redirs = 0\nconnect-timeout = 10\nspeed-limit = 1\nspeed-time = 30\n");
    c += &format!("max-time = {}\nmax-filesize = {MAX_BLOB}\n", max_time.as_secs());
    c += &option("url", url.as_str())?;
    c += &option("request", method)?;
    c += &option("user-agent", "Tell Linux")?;
    c += &option("header", &format!("Authorization: Bearer {bearer}"))?;
    c += &option("header", "Expect:")?;
    if let Some(upload) = upload {
        c += &option("header", &format!("Content-Type: {}", content_type.unwrap_or("application/octet-stream")))?;
        c += &option("data-binary", &format!("@{}", upload.0.to_str().ok_or(SyncError::Response)?))?;
    }
    // Der Status steht hinter dem Inhalt in der letzten Zeile
    Ok(c + "write-out = \"\\n%{http_code}\"\n")
}

fn failed(why: &str) -> SyncError {
    SyncError::Io(io::Error::other(why))
}

/// Exit-Codes von `curl`
fn curl_error(code: i32) -> SyncError {
    match code {
        5 | 6 => failed("Relay nicht gefunden. Internetverbindung prüfen."),
        7 => failed("Relay nicht erreichbar."),
        28 => failed("Relay antwortet nicht rechtzeitig."),
        35 | 51 | 53..=54 | 58..=60 | 66 | 77 | 80 | 83 | 90 | 91 => failed("Keine sichere Verbindung zum Relay (TLS-Zertifikat)."),
        63 => SyncError::TooLarge,
        code => failed(&format!("Verbindung zum Relay fehlgeschlagen (curl {code}).")),
    }
}

impl RelayHttp for CurlHttp {
    fn request(&self, method: &str, url: &Url, bearer: &str, content_type: Option<&str>, body: &[u8]) -> Result<(u32, Vec<u8>)> {
        if url.scheme() != "https" || url.host_str().is_none() || !url.username().is_empty() || url.password().is_some() || body.len() > MAX_BLOB {
            return Err(SyncError::Response);
        }
        let upload = (!body.is_empty()).then(|| Upload::new(&self.dir, body)).transpose()?;
        let options = RunOptions {
            stdin: Some(config(self.max_time, method, url, bearer, content_type, upload.as_ref())?.into_bytes()),
            timeout: self.max_time + GRACE,
            max_output: Some(MAX_BLOB + 4),
            ..RunOptions::default()
        };
        let out = SystemRunner.run(&self.program.to_string_lossy(), &ARGS, &options).map_err(|e| match e.kind() {
            io::ErrorKind::NotFound => failed("curl fehlt. Bitte installieren."),
            io::ErrorKind::FileTooLarge => SyncError::TooLarge,
            _ => SyncError::Io(e),
        })?;
        if !out.success() {
            return Err(curl_error(out.status));
        }
        let mut data = out.stdout;
        let cut = data.iter().rposition(|b| *b == b'\n').ok_or(SyncError::Response)?;
        let status = std::str::from_utf8(&data[cut + 1..]).ok().and_then(|s| s.trim().parse().ok()).filter(|s| (200..600).contains(s));
        data.truncate(cut);
        Ok((status.ok_or(SyncError::Response)?, data))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn values_cannot_leave_their_line() {
        assert_eq!(option("header", r#"a"b\c"#).unwrap(), "header = \"a\\\"b\\\\c\"\n");
        for bad in ["a\nb", "a\r", "\0"] {
            assert!(option("header", bad).is_err(), "{bad:?}");
        }
    }
}
