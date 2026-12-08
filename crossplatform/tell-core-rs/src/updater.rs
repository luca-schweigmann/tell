//! `tell update`: neue Version laden, prüfen und umschalten. Läuft nur, wenn der Nutzer es aufruft.
//!
//! Vertrauensweg: eingebauter Ed25519-Schlüssel → Signatur über `manifest.json` → SHA-256 des Archivs. Schlägt ein Schritt
//! fehl, bleibt die alte Version unverändert aktiv.
//!
//! Jede Version liegt in `versions/<version>/`, `current` ist ein Symlink darauf. Umgeschaltet wird per `rename` des Symlinks:
//! eine laufende Binärdatei wird nie überschrieben, deshalb gibt es kein „Text file busy“. Vor dem Umschalten muss
//! `versions/<neu>/bin/tell selfcheck --json` mit demselben `TELL_HOME` durchlaufen (Bibliotheken, Konfiguration,
//! Aufnahmeordner, eingebaute Erkennung); erst dann zeigt `current` auf die neue Version. Danach läuft die Prüfung noch einmal
//! über `current`, scheitert sie dort, zeigt `current` sofort wieder auf die vorige Version. Zum Schluss bleiben nur die neue und
//! die vorige Version liegen.

use crate::fsutil::{ensure_private_dir, short_id};
use crate::platform::{CommandRunner, RunOptions};
use base64::{engine::general_purpose::STANDARD, Engine as _};
use ed25519_dalek::{Signature, VerifyingKey};
use serde::Deserialize;
use sha2::{Digest, Sha256};
use std::fs::{self, File};
use std::io;
use std::path::{Component, Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

/// Derselbe Schlüssel, mit dem die Mac-Updates signiert sind. Testbauten setzen `TELL_UPDATE_PUBLIC_KEY` beim Bauen.
pub const PUBLIC_KEY: &str = match option_env!("TELL_UPDATE_PUBLIC_KEY") {
    Some(k) => k,
    None => include_str!("../../../app/sparkle-public-key.txt"),
};
pub const BASE_URL: &str = "https://usetell.app/updates/linux-x86_64";
const FORMAT: &str = "tell-linux-update";
const PLATFORM: &str = "linux-x86_64";

#[derive(Debug, thiserror::Error)]
pub enum UpdateError {
    #[error("Diese Kopie von Tell wurde nicht mit install.sh installiert (AppImage oder eigener Bau). Lade die neue Version von usetell.app")]
    NotInstalled,
    #[error("Es läuft schon ein Update")]
    Busy,
    #[error("Laden fehlgeschlagen: {0}")]
    Download(String),
    /// Der Server kennt noch kein Update (HTTP 404 auf das Manifest)
    #[error("Noch kein Update veröffentlicht")]
    NotPublished,
    #[error("Die Signatur des Updates stimmt nicht. Es wurde nichts geändert")]
    BadSignature,
    #[error("Das Update-Archiv ist beschädigt oder verändert. Es wurde nichts geändert")]
    BadHash,
    #[error("Unbrauchbares Update ({0}). Es wurde nichts geändert")]
    Invalid(String),
    #[error("Die neue Version startet auf diesem System nicht ({0}). Tell bleibt auf der bisherigen Version")]
    RolledBack(String),
    #[error("Dateifehler: {0}")]
    Io(#[from] io::Error),
}

impl UpdateError {
    pub fn code(&self) -> &'static str {
        match self {
            Self::NotInstalled => "not_installed",
            Self::Busy => "busy",
            Self::Download(_) => "download_failed",
            Self::NotPublished => "not_published",
            Self::BadSignature => "bad_signature",
            Self::BadHash => "bad_hash",
            Self::Invalid(_) => "invalid_update",
            Self::RolledBack(_) => "rolled_back",
            Self::Io(_) => "io",
        }
    }
}

#[derive(Deserialize)]
struct Manifest {
    format: String,
    platform: String,
    version: String,
    archive: String,
    sha256: String,
}

/// `1.2.3`, sonst nichts: die Version wird zum Ordnernamen
fn parse_version(v: &str) -> Option<[u32; 3]> {
    let parts: Vec<u32> = v.split('.').map(|p| p.parse().ok().filter(|n: &u32| n.to_string() == p)).collect::<Option<_>>()?;
    parts.try_into().ok()
}

/// Entpackt ohne den obersten Ordner. Erst wenn jeder Eintrag eine normale Datei oder ein Ordner innerhalb des Archivs ist, wird
/// überhaupt etwas geschrieben.
fn unpack(archive: &Path, to: &Path) -> io::Result<()> {
    for write in [false, true] {
        let mut tar = tar::Archive::new(flate2::read::GzDecoder::new(File::open(archive)?));
        for entry in tar.entries()? {
            let mut entry = entry?;
            let path = entry.path()?.into_owned();
            let kind = entry.header().entry_type();
            if !(kind.is_file() || kind.is_dir()) || !path.components().all(|c| matches!(c, Component::Normal(_))) {
                return Err(io::Error::other(format!("unerlaubter Eintrag „{}“ im Archiv", path.display())));
            }
            let target = to.join(path.components().skip(1).collect::<PathBuf>());
            if write && kind.is_dir() {
                fs::create_dir_all(&target)?;
            } else if write {
                fs::create_dir_all(target.parent().unwrap_or(to))?;
                entry.unpack(&target)?;
            }
        }
    }
    Ok(())
}

/// Datei oder Ordner samt allem darin dauerhaft schreiben (`fsync`); Symlinks gibt es im Archiv nicht
fn sync_tree(path: &Path) -> io::Result<()> {
    if fs::symlink_metadata(path)?.is_dir() {
        for entry in fs::read_dir(path)? {
            sync_tree(&entry?.path())?;
        }
    }
    File::open(path)?.sync_all()
}

fn sync_dir(dir: &Path) -> io::Result<()> {
    File::open(dir)?.sync_all()
}

/// Alte Versionen löschen, nur `keep` bleibt (neue und vorige). Eine noch laufende ältere Binärdatei läuft unter Linux weiter,
/// ihr Speicher bleibt bis zum Ende belegt; der Dienst startet nach dem Update ohnehin über `current` neu.
fn prune(versions: &Path, keep: &[&str]) {
    let Ok(entries) = fs::read_dir(versions) else { return };
    for e in entries.flatten() {
        let name = e.file_name().to_string_lossy().to_string();
        if parse_version(&name).is_some() && !keep.contains(&name.as_str()) && e.path().is_dir() {
            let _ = fs::remove_dir_all(e.path());
        }
    }
}

pub struct Updater {
    pub home: PathBuf,
    pub base_url: String,
    /// Ed25519-Schlüssel, 32 Byte als Base64
    pub public_key: String,
    pub current: String,
    pub runner: Arc<dyn CommandRunner>,
    /// Die neue Version muss die Erkennung eingebaut haben (`engine_built` in der Startprüfung). Aus nur für Testbauten.
    pub require_engine: bool,
}

impl Updater {
    /// Gibt die neu installierte Version zurück, `None` wenn schon die neueste läuft.
    pub fn run(&self) -> Result<Option<String>, UpdateError> {
        if !self.home.join("current").is_symlink() {
            return Err(UpdateError::NotInstalled);
        }
        let versions = self.home.join("versions");
        fs::create_dir_all(&versions)?;
        let lock = File::create(versions.join(".lock"))?;
        // kurz warten: ein gerade geforktes Kind eines anderen Threads hält den Deskriptor bis zu seinem exec mit
        let mut tries = 0;
        while lock.try_lock().is_err() {
            tries += 1;
            if tries == 25 {
                return Err(UpdateError::Busy);
            }
            std::thread::sleep(std::time::Duration::from_millis(20));
        }

        let staging = versions.join(format!(".neu-{}", short_id()));
        ensure_private_dir(&staging)?;
        let result = self.install(&versions, &staging);
        let _ = fs::remove_dir_all(&staging);
        result
    }

    fn install(&self, versions: &Path, staging: &Path) -> Result<Option<String>, UpdateError> {
        let (manifest, sig) = (staging.join("manifest.json"), staging.join("manifest.json.sig"));
        self.fetch("manifest.json", &manifest, 60)?;
        self.fetch("manifest.json.sig", &sig, 60)?;
        let m = self.verify(&fs::read(&manifest)?, &fs::read_to_string(&sig).map_err(|_| UpdateError::BadSignature)?)?;

        let new = parse_version(&m.version).ok_or_else(|| UpdateError::Invalid(format!("Version „{}“", m.version)))?;
        // auch ein echt signiertes, aber älteres Manifest darf nicht zurückstufen: weder die aufgerufene noch die aktive Version
        let known = |v: &str| parse_version(v).ok_or_else(|| UpdateError::Invalid(format!("installierte Version „{v}“")));
        let active = fs::read_link(self.home.join("current"))?;
        if new <= known(&self.current)?.max(known(&active.file_name().unwrap_or_default().to_string_lossy())?) {
            return Ok(None);
        }

        let archive = staging.join("archive.tar.gz");
        self.fetch(&m.archive, &archive, 1800)?;
        let mut hash = Sha256::new();
        io::copy(&mut File::open(&archive)?, &mut hash)?;
        if format!("{:x}", hash.finalize()) != m.sha256.to_lowercase() {
            return Err(UpdateError::BadHash);
        }

        let tree = staging.join("tell");
        unpack(&archive, &tree).map_err(|e| UpdateError::Invalid(e.to_string()))?;
        // startet die neue Version auf diesem System überhaupt (glibc, Architektur)?
        let exe = tree.join("bin/tell");
        let says = self.command(&exe.to_string_lossy(), &["--version"], 30).map_err(UpdateError::Invalid)?;
        if says.trim() != format!("tell {}", m.version) {
            return Err(UpdateError::Invalid(format!("Archiv enthält „{}“ statt {}", says.trim(), m.version)));
        }
        File::open(&exe)?.sync_all()?;

        let target = versions.join(&m.version);
        if target.exists() {
            fs::remove_dir_all(&target)?; // Rest eines abgebrochenen Updates
        }
        // Dateien und Ordner auf die Platte zwingen, bevor `current` darauf zeigt: ein Stromausfall nach dem Umschalten ließe sonst
        // eine halb geschriebene Version aktiv zurück
        sync_tree(&tree)?;
        fs::rename(&tree, &target)?;
        sync_dir(versions)?;
        // erst prüfen, dann umschalten: bricht hier etwas ab, zeigt `current` nie auf eine ungeprüfte Version
        if let Err(why) = self.healthy(&target.join("bin/tell"), &m.version) {
            let _ = fs::remove_dir_all(&target);
            return Err(UpdateError::RolledBack(why));
        }
        self.point_current(staging, &Path::new("versions").join(&m.version))?;
        if let Err(why) = self.healthy(&self.home.join("current/bin/tell"), &m.version) {
            self.point_current(staging, &active)?;
            let _ = fs::remove_dir_all(&target);
            return Err(UpdateError::RolledBack(why));
        }
        let previous = active.file_name().unwrap_or_default().to_string_lossy().to_string();
        prune(versions, &[m.version.as_str(), previous.as_str()]);
        Ok(Some(m.version))
    }

    /// `current` atomar umhängen
    fn point_current(&self, staging: &Path, to: &Path) -> io::Result<()> {
        let link = staging.join("current");
        let _ = fs::remove_file(&link);
        std::os::unix::fs::symlink(to, &link)?;
        fs::rename(&link, self.home.join("current"))?;
        File::open(&self.home)?.sync_all()
    }

    /// Startet die neue Version mit diesem Datenordner wirklich durch, nicht nur bis `--version`?
    fn healthy(&self, exe: &Path, version: &str) -> Result<(), String> {
        let opts = RunOptions {
            timeout: Duration::from_secs(60),
            env: vec![("TELL_HOME".into(), self.home.display().to_string())],
            max_output: Some(64 << 10),
            ..Default::default()
        };
        let out = self.runner.run(&exe.to_string_lossy(), &["selfcheck", "--json"], &opts).map_err(|e| format!("Startprüfung: {e}"))?;
        let text = out.stdout_str();
        let v: serde_json::Value = serde_json::from_str(text.trim()).map_err(|_| {
            let err = String::from_utf8_lossy(&out.stderr);
            format!("Startprüfung ohne Antwort: „{}“", if text.trim().is_empty() { err.trim() } else { text.trim() })
        })?;
        if !out.success() || v["ok"] != true || v["version"] != version {
            return Err(format!("Startprüfung: {}", text.trim()));
        }
        if self.require_engine && v["engine_built"] != true {
            return Err("die neue Version hat keine Spracherkennung eingebaut".into());
        }
        Ok(())
    }

    fn verify(&self, manifest: &[u8], signature: &str) -> Result<Manifest, UpdateError> {
        let bytes = |s: &str| STANDARD.decode(s.trim()).map_err(|_| UpdateError::BadSignature);
        let key: [u8; 32] = bytes(&self.public_key)?.try_into().map_err(|_| UpdateError::BadSignature)?;
        let key = VerifyingKey::from_bytes(&key).map_err(|_| UpdateError::BadSignature)?;
        let sig = Signature::from_slice(&bytes(signature)?).map_err(|_| UpdateError::BadSignature)?;
        key.verify_strict(manifest, &sig).map_err(|_| UpdateError::BadSignature)?;

        let m: Manifest = serde_json::from_slice(manifest).map_err(|e| UpdateError::Invalid(e.to_string()))?;
        if m.format != FORMAT || m.platform != PLATFORM {
            return Err(UpdateError::Invalid(format!("{} für {}", m.format, m.platform)));
        }
        Ok(m)
    }

    fn fetch(&self, name: &str, to: &Path, seconds: u64) -> Result<(), UpdateError> {
        let url = format!("{}/{name}", self.base_url.trim_end_matches('/'));
        let output = to.to_string_lossy();
        let limit = seconds.to_string();
        let mut args = vec!["--fail", "--silent", "--show-error", "--location", "--retry", "2", "--connect-timeout", "15", "--max-time", &limit];
        // Das echte Update kommt nur über HTTPS, auch über Weiterleitungen (kein Herabstufen auf http oder file). Nur ein
        // ausdrücklich gesetztes `TELL_UPDATE_URL` (Tests, eigener Spiegel) darf ein anderes Schema nutzen.
        if url.starts_with("https://") {
            args.extend(["--proto", "=https", "--proto-redir", "=https"]);
        }
        args.extend(["--output", &output, &url]);
        self.command("curl", &args, seconds + 15).map(drop).map_err(|e| classify_download_error(name, e))
    }

    fn command(&self, program: &str, args: &[&str], seconds: u64) -> Result<String, String> {
        let opts = RunOptions { timeout: Duration::from_secs(seconds), ..Default::default() };
        let out = self.runner.run(program, args, &opts).map_err(|e| format!("{program}: {e}"))?;
        if out.success() {
            Ok(out.stdout_str())
        } else {
            Err(format!("{program}: {}", String::from_utf8_lossy(&out.stderr).trim()))
        }
    }
}

/// „404“ auf das Manifest heißt: es gibt noch kein Update. Alles andere bleibt ein Ladefehler mit der Meldung von curl.
fn classify_download_error(name: &str, message: String) -> UpdateError {
    if name == "manifest.json" && (message.contains("error: 404") || message.contains("returned error: 404")) {
        UpdateError::NotPublished
    } else {
        UpdateError::Download(message)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_404_on_the_manifest_reads_as_no_update_yet() {
        let curl = "curl: curl: (22) The requested URL returned error: 404".to_string();
        let e = classify_download_error("manifest.json", curl.clone());
        assert!(matches!(e, UpdateError::NotPublished));
        assert_eq!(e.to_string(), "Noch kein Update veröffentlicht");
        assert_eq!(e.code(), "not_published");
        // ein fehlendes Archiv oder andere Fehler bleiben Ladefehler
        assert!(matches!(classify_download_error("tell.tar.gz", curl), UpdateError::Download(_)));
        assert!(matches!(classify_download_error("manifest.json", "curl: (28) Timeout".into()), UpdateError::Download(_)));
    }

    #[test]
    fn extracted_trees_can_be_synced() {
        let dir = tempfile::tempdir().unwrap();
        fs::create_dir_all(dir.path().join("a/b")).unwrap();
        fs::write(dir.path().join("a/b/c"), "x").unwrap();
        sync_tree(dir.path()).unwrap();
        sync_dir(dir.path()).unwrap();
    }
}
