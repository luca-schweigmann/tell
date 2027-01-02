//! Videos teilen über `curl`, nach denselben Regeln wie das Relay ([`crate::relay_http`]): nur HTTPS mit den Zertifikaten des
//! Systems, nie Umleitungen, Adresse und Token nur über stdin. Das Video liest `curl` selbst von der Platte, es liegt nie im
//! Speicher von Tell.

use crate::relay_http::{option, Upload, ARGS, GRACE};
use std::{
    io,
    path::{Path, PathBuf},
    time::Duration,
};
use tell_core::platform::{CommandRunner, RunOptions, SystemRunner};
use tell_desktop::clip_share::{HttpBody, HttpRequest, HttpResponse, HttpTransport};
use url::Url;

/// Der Worker antwortet mit ein paar Zeilen JSON
const MAX_REPLY: usize = 1 << 20;

#[derive(Clone)]
pub struct CurlClipTransport {
    pub program: PathBuf,
    /// Ordner nur für diesen Benutzer, für Vorschaubild und Metadaten während der Anfrage
    pub dir: PathBuf,
    /// Großzügig, denn ein langes Video braucht über eine schmale Leitung Stunden. Ohne Fortschritt endet `curl` nach 2 Minuten.
    pub max_time: Duration,
}

impl CurlClipTransport {
    pub fn new(home: &Path) -> Self {
        Self { program: "curl".into(), dir: home.join("data/clip-upload"), max_time: Duration::from_secs(6 * 3600) }
    }

    fn config(&self, request: &HttpRequest, url: &Url, file: Option<&Path>) -> Result<String, String> {
        let odd = |_| "Ungültige Anfrage an den Video-Server.".to_string();
        let mut c = String::from("silent\ngloboff\nproto = \"=https\"\ntlsv1.2\nmax-redirs = 0\nconnect-timeout = 15\nspeed-limit = 1\nspeed-time = 120\n");
        c += &format!("max-time = {}\nmax-filesize = {MAX_REPLY}\n", self.max_time.as_secs());
        c += &option("url", url.as_str()).map_err(odd)?;
        c += &option("request", &request.method).map_err(odd)?;
        c += &option("user-agent", "Tell Linux").map_err(odd)?;
        c += &option("header", "Expect:").map_err(odd)?;
        for (name, value) in &request.headers {
            if name.is_empty() || !name.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-') {
                return Err("Ungültige Anfrage an den Video-Server.".into());
            }
            c += &option("header", &format!("{name}: {value}")).map_err(odd)?;
        }
        if let Some(file) = file {
            c += &option("upload-file", file.to_str().ok_or("Der Pfad des Videos ist nicht lesbar.")?).map_err(odd)?;
        }
        Ok(c + "write-out = \"\\n%{http_code}\"\n")
    }
}

/// Exit-Codes von `curl`, ohne Adresse oder Token
fn curl_error(code: i32) -> String {
    match code {
        5 | 6 => "Video-Server nicht gefunden. Internetverbindung prüfen.".into(),
        7 => "Video-Server nicht erreichbar.".into(),
        26 => "Das Video ließ sich nicht lesen.".into(),
        28 => "Video-Server antwortet nicht rechtzeitig.".into(),
        35 | 51 | 53..=54 | 58..=60 | 66 | 77 | 80 | 83 | 90 | 91 => "Keine sichere Verbindung zum Video-Server (TLS-Zertifikat).".into(),
        code => format!("Verbindung zum Video-Server fehlgeschlagen (curl {code})."),
    }
}

impl HttpTransport for CurlClipTransport {
    fn send(&self, request: &HttpRequest) -> Result<HttpResponse, String> {
        let url = Url::parse(&request.url).map_err(|_| "Ungültige Adresse des Video-Servers.".to_string())?;
        if url.scheme() != "https" || url.host_str().is_none() || !url.username().is_empty() || url.password().is_some() {
            return Err("Der Video-Server muss eine https-Adresse haben.".into());
        }
        let small = match &request.body {
            HttpBody::Bytes(bytes) => Some(Upload::new(&self.dir, bytes).map_err(|e| format!("Datenordner nicht beschreibbar: {e}"))?),
            _ => None,
        };
        let file = match &request.body {
            HttpBody::File(path) => Some(path.as_path()),
            _ => small.as_ref().map(|u| u.0.as_path()),
        };
        let options = RunOptions {
            stdin: Some(self.config(request, &url, file)?.into_bytes()),
            timeout: self.max_time + GRACE,
            max_output: Some(MAX_REPLY + 4),
            ..RunOptions::default()
        };
        let out = SystemRunner.run(&self.program.to_string_lossy(), &ARGS, &options).map_err(|e| match e.kind() {
            io::ErrorKind::NotFound => "curl fehlt. Bitte installieren.".to_string(),
            io::ErrorKind::FileTooLarge => "Der Video-Server antwortet unerwartet lang.".into(),
            _ => format!("curl lief nicht: {e}"),
        })?;
        if !out.success() {
            return Err(curl_error(out.status));
        }
        // Der Status steht hinter dem Inhalt in der letzten Zeile
        let mut body = out.stdout;
        let cut = body.iter().rposition(|b| *b == b'\n').ok_or("Der Video-Server antwortet unverständlich.")?;
        let status = std::str::from_utf8(&body[cut + 1..]).ok().and_then(|s| s.trim().parse().ok()).filter(|s| (200..600).contains(s));
        body.truncate(cut);
        Ok(HttpResponse { status: status.ok_or("Der Video-Server antwortet unverständlich.")?, body })
    }
}
