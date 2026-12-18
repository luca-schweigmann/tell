//! Updates über Velopack im Benutzerbereich (kein Administrator, kein UAC). Geladen wird im Hintergrund, eingespielt beim
//! nächsten Start: `VelopackApp::run` wendet ein fertig geladenes Paket an, bevor Tell hochfährt. So stört nie ein Neustart
//! ein laufendes Diktat.
//!
//! Web-Feeds laufen über `WinHttpSource` (Windows-Proxy und Windows-Zertifikatsspeicher wie beim Feedback), lokale Ordner
//! (Prüfbauten, E2E) über Velopacks `FileSource`.

use super::winhttp::WinHttpSource;
use crate::updater::Reporter;
use velopack::{
    sources::{FileSource, NoneSource, UpdateSource},
    UpdateCheck, UpdateManager, VelopackApp,
};

pub use crate::updater::Checked;

/// Muss als Erstes in `main` laufen: verarbeitet Velopacks Installations-Hooks und beendet den Prozess dabei gegebenenfalls.
pub fn startup() {
    VelopackApp::build().run();
}

/// Quelle der Updates: fest, außer `TELL_UPDATE_URL` in Debug- und Testbauten (siehe `crate::feed`)
pub fn feed() -> String {
    crate::feed::feed(&|k| std::env::var(k).ok(), crate::feed::OVERRIDES)
}

fn source(feed: &str) -> Box<dyn UpdateSource> {
    if crate::feed::is_remote(feed) {
        Box::new(WinHttpSource::new(feed))
    } else {
        Box::new(FileSource::new(feed))
    }
}

pub fn installed_version() -> Option<String> {
    UpdateManager::new_boxed(Box::new(NoneSource {}), None, None).ok().map(|m| m.get_current_version_as_string())
}

/// Nach Updates sehen und laden; `source` = ausdrückliche Quelle für diesen Aufruf (`win-update --feed`).
/// `reporter` bekommt den Fortschritt des Downloads (für die Oberfläche); `Reporter::none()` ohne Anzeige.
pub fn check_and_download(feed_override: Option<&str>, reporter: &Reporter) -> Result<Checked, String> {
    if super::autostart::store_package() {
        return Ok(Checked::Store);
    }
    let feed = feed_override.map(str::to_string).unwrap_or_else(feed);
    let Ok(manager) = UpdateManager::new_boxed(source(&feed), None, None) else { return Ok(Checked::NotPackaged) };
    match manager.check_for_updates().map_err(|e| e.to_string())? {
        UpdateCheck::UpdateAvailable(info) => {
            // Velopack prüft die Dateinamen des Feeds nicht: ein Name mit `..` oder `C:` schriebe außerhalb des Paketordners
            let names = std::iter::once(&info.TargetFullRelease).chain(info.BaseRelease.iter()).chain(info.DeltasToTarget.iter()).map(|a| a.FileName.as_str());
            crate::feed::validate_release_filenames(names)?;
            let version = info.TargetFullRelease.Version.clone();
            reporter.downloading(&version);
            let (tx, rx) = std::sync::mpsc::channel::<i16>();
            let pump = {
                let reporter = reporter.clone();
                std::thread::spawn(move || rx.into_iter().for_each(|percent| reporter.progress(percent)))
            };
            // `tx` wandert in den Download und endet mit ihm; danach läuft die Schleife des Meldethreads aus
            let downloaded = manager.download_updates(&info, Some(tx));
            let _ = pump.join();
            downloaded.map_err(|e| e.to_string())?;
            Ok(Checked::Downloaded(version))
        }
        _ => Ok(Checked::UpToDate(manager.get_current_version_as_string())),
    }
}
