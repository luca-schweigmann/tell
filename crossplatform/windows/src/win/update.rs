//! Updates über Velopack im Benutzerbereich (kein Administrator, kein UAC). Geladen wird im Hintergrund, eingespielt beim
//! nächsten Start: `VelopackApp::run` wendet ein fertig geladenes Paket an, bevor Tell hochfährt. So stört nie ein Neustart
//! ein laufendes Diktat.
//!
//! Web-Feeds laufen über `WinHttpSource` (Windows-Proxy und Windows-Zertifikatsspeicher wie beim Feedback), lokale Ordner
//! (Prüfbauten, E2E) über Velopacks `FileSource`.

use super::winhttp::WinHttpSource;
use crate::updater::{downloaded_label, verify_package, Reporter, Signature, SignaturePolicy, Verdict};
use std::path::Path;
use velopack::{
    locator::{auto_locate_app_manifest, LocationContext},
    sources::{FileSource, NoneSource, UpdateSource},
    UpdateCheck, UpdateManager, VelopackApp, VelopackAsset,
};

pub use crate::updater::Checked;

/// Muss als Erstes in `main` laufen: verarbeitet Velopacks Installations-Hooks und beendet den Prozess dabei gegebenenfalls.
pub fn startup() {
    VelopackApp::build().run();
    // Geheimnisse (Tokens, Sync-Schlüssel, Webhook-Secrets) ab jetzt mit DPAPI versiegeln, für App und Kommandozeile
    crate::sync::dpapi::install();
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
            let verdict = verify_download(&info.TargetFullRelease)?;
            Ok(Checked::Downloaded(downloaded_label(&version, verdict)))
        }
        _ => Ok(Checked::UpToDate(manager.get_current_version_as_string())),
    }
}

/// Geladenes Paket selbst prüfen (SHA-256 und Authenticode, siehe `crate::updater::verify_package`). Fällt die Prüfung
/// durch, wird das Paket gelöscht, damit der nächste Start es nicht einspielt.
fn verify_download(asset: &VelopackAsset) -> Result<Verdict, String> {
    let locator = auto_locate_app_manifest(LocationContext::FromCurrentExe).map_err(|e| e.to_string())?;
    let package = locator.get_packages_dir().join(&asset.FileName);
    let current = std::env::current_exe().ok().map(|exe| authenticode(&exe));
    let policy = SignaturePolicy::for_running(current.as_ref(), std::env::var("TELL_UPDATE_SIGNATURE").ok().as_deref());
    let result = verify_package(&package, &asset.SHA256, policy, || package_signature(&package));
    if result.is_err() {
        let _ = std::fs::remove_file(&package);
    }
    result
}

/// Programmdatei aus dem Paket in einen leeren Prüfordner entpacken und ihre Signatur prüfen
fn package_signature(package: &Path) -> Signature {
    let mut bundle = match velopack::bundle::load_bundle_from_file(package) {
        Ok(b) => b,
        Err(e) => return Signature::Invalid(format!("Paket nicht lesbar: {e}")),
    };
    let main = bundle.read_manifest().map(|m| m.main_exe).unwrap_or_else(|_| "tell.exe".into());
    let names = match bundle.get_file_names() {
        Ok(names) => names,
        Err(e) => return Signature::Invalid(format!("Paket nicht lesbar: {e}")),
    };
    let index = match crate::updater::package_main_entry(names.iter().map(String::as_str), &main) {
        Ok(index) => index,
        Err(why) => return Signature::Invalid(why),
    };
    let dir = std::env::temp_dir().join(format!("tell-update-check-{}", tell_core::fsutil::uuid_v4()));
    let exe = dir.join("tell-check.exe");
    let signature = match std::fs::create_dir_all(&dir).map_err(|e| e.to_string()).and_then(|_| bundle.extract_zip_idx_to_path(index, &exe).map_err(|e| e.to_string())) {
        Ok(()) => authenticode(&exe),
        Err(e) => Signature::Invalid(format!("Entpacken fehlgeschlagen: {e}")),
    };
    let _ = std::fs::remove_dir_all(&dir);
    signature
}

// `WinVerifyTrust` liegt in `Win32_Security_WinTrust`, das in Cargo.toml nicht freigeschaltet ist: schmale eigene Bindung.
#[repr(C)]
struct WintrustFileInfo {
    cb_struct: u32,
    path: *const u16,
    file: *mut core::ffi::c_void,
    known_subject: *mut windows_sys::core::GUID,
}
#[repr(C)]
struct WintrustData {
    cb_struct: u32,
    policy_callback_data: *mut core::ffi::c_void,
    sip_client_data: *mut core::ffi::c_void,
    ui_choice: u32,
    revocation_checks: u32,
    union_choice: u32,
    file: *mut WintrustFileInfo,
    state_action: u32,
    state_data: *mut core::ffi::c_void,
    url_reference: *mut u16,
    prov_flags: u32,
    ui_context: u32,
    signature_settings: *mut core::ffi::c_void,
}
#[link(name = "wintrust")]
extern "system" {
    fn WinVerifyTrust(hwnd: *mut core::ffi::c_void, action: *mut windows_sys::core::GUID, data: *mut core::ffi::c_void) -> i32;
}
const WINTRUST_ACTION_GENERIC_VERIFY_V2: windows_sys::core::GUID = windows_sys::core::GUID::from_u128(0x00aac56b_cd44_11d0_8cc2_00c04fc295ee);
const WTD_UI_NONE: u32 = 2;
const WTD_REVOKE_WHOLECHAIN: u32 = 1;
const WTD_CHOICE_FILE: u32 = 1;
const WTD_STATEACTION_VERIFY: u32 = 1;
const WTD_STATEACTION_CLOSE: u32 = 2;
const WTD_REVOCATION_CHECK_CHAIN_EXCLUDE_ROOT: u32 = 0x80;

/// Authenticode einer Datei (ohne Dialog, Sperrlisten der Kette außer Wurzel)
pub fn authenticode(path: &Path) -> Signature {
    use std::os::windows::ffi::OsStrExt;
    use windows_sys::Win32::Foundation::{TRUST_E_NOSIGNATURE, TRUST_E_PROVIDER_UNKNOWN, TRUST_E_SUBJECT_FORM_UNKNOWN};
    let wide: Vec<u16> = path.as_os_str().encode_wide().chain(std::iter::once(0)).collect();
    let mut file = WintrustFileInfo { cb_struct: size_of::<WintrustFileInfo>() as u32, path: wide.as_ptr(), file: std::ptr::null_mut(), known_subject: std::ptr::null_mut() };
    let mut data = WintrustData {
        cb_struct: size_of::<WintrustData>() as u32,
        policy_callback_data: std::ptr::null_mut(),
        sip_client_data: std::ptr::null_mut(),
        ui_choice: WTD_UI_NONE,
        revocation_checks: WTD_REVOKE_WHOLECHAIN,
        union_choice: WTD_CHOICE_FILE,
        file: &mut file,
        state_action: WTD_STATEACTION_VERIFY,
        state_data: std::ptr::null_mut(),
        url_reference: std::ptr::null_mut(),
        prov_flags: WTD_REVOCATION_CHECK_CHAIN_EXCLUDE_ROOT,
        ui_context: 0,
        signature_settings: std::ptr::null_mut(),
    };
    let mut action = WINTRUST_ACTION_GENERIC_VERIFY_V2;
    // SAFETY: `data` und `file` leben bis nach dem Schließen; `wide` ist nullterminiert. Der zweite Aufruf gibt den Zustand
    // aus `WTD_STATEACTION_VERIFY` wieder frei.
    let status = unsafe {
        let status = WinVerifyTrust(std::ptr::null_mut(), &mut action, (&mut data as *mut WintrustData).cast());
        data.state_action = WTD_STATEACTION_CLOSE;
        WinVerifyTrust(std::ptr::null_mut(), &mut action, (&mut data as *mut WintrustData).cast());
        status
    };
    match status {
        0 => Signature::Valid,
        s if s == TRUST_E_NOSIGNATURE || s == TRUST_E_SUBJECT_FORM_UNKNOWN || s == TRUST_E_PROVIDER_UNKNOWN => Signature::Unsigned,
        s => Signature::Invalid(format!("WinVerifyTrust 0x{:08X}", s as u32)),
    }
}
