//! Updates über Velopack im Benutzerbereich (kein Administrator, kein UAC). Geladen wird im Hintergrund, eingespielt beim
//! nächsten Start: `VelopackApp::run` wendet ein fertig geladenes Paket an, bevor Tell hochfährt. So stört nie ein Neustart
//! ein laufendes Diktat.

use velopack::{sources::AutoSource, UpdateCheck, UpdateManager, VelopackApp};


/// Muss als Erstes in `main` laufen: verarbeitet Velopacks Installations-Hooks und beendet den Prozess dabei gegebenenfalls.
pub fn startup() {
    VelopackApp::build().run();
}

/// Quelle der Updates: fest, außer `TELL_UPDATE_URL` in Debug- und Testbauten (siehe `crate::feed`)
pub fn feed() -> String {
    crate::feed::feed(&|k| std::env::var(k).ok(), crate::feed::OVERRIDES)
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Checked {
    /// Tell läuft nicht aus einem Velopack-Paket (z. B. direkt aus `target\`)
    NotPackaged,
    UpToDate(String),
    /// Diese Version liegt bereit und wird beim nächsten Start eingespielt
    Downloaded(String),
}

pub fn installed_version() -> Option<String> {
    UpdateManager::new(AutoSource::new(&feed()), None, None).ok().map(|m| m.get_current_version_as_string())
}

/// Nach Updates sehen und laden; `source` = ausdrückliche Quelle für diesen Aufruf (`win-update --feed`)
pub fn check_and_download(source: Option<&str>) -> Result<Checked, String> {
    let feed = source.map(str::to_string).unwrap_or_else(feed);
    let Ok(manager) = UpdateManager::new(AutoSource::new(&feed), None, None) else { return Ok(Checked::NotPackaged) };
    match manager.check_for_updates().map_err(|e| e.to_string())? {
        UpdateCheck::UpdateAvailable(info) => {
            // Velopack prüft die Dateinamen des Feeds nicht: ein Name mit `..` oder `C:` schriebe außerhalb des Paketordners
            let names = std::iter::once(&info.TargetFullRelease).chain(info.BaseRelease.iter()).chain(info.DeltasToTarget.iter()).map(|a| a.FileName.as_str());
            crate::feed::validate_release_filenames(names)?;
            manager.download_updates(&info, None).map_err(|e| e.to_string())?;
            Ok(Checked::Downloaded(info.TargetFullRelease.Version.clone()))
        }
        _ => Ok(Checked::UpToDate(manager.get_current_version_as_string())),
    }
}
