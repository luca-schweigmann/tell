//! Wo Tell auf Windows schreibt. Zwei Fälle, beide ohne Administratorrechte:
//!
//! - **Portable:** neben `tell.exe` liegt `portable.flag` (oder Tell läuft aus `current\` eines Velopack-Portable-Ordners, in
//!   dessen Wurzel `portable.flag` oder Velopacks `.portable` liegt). Alles landet in `<Wurzel>\TellData`; `TELL_HOME` und
//!   `%LocalAppData%` werden dann nicht angefasst.
//! - **Installiert:** `%LocalAppData%\TellData` (überschreibbar mit `TELL_HOME`). Das Programm liegt in `%LocalAppData%\Tell`, und
//!   den Ordner löscht Velopack bei der Deinstallation ganz; Verlauf, Glossar und Modell liegen deshalb daneben und bleiben.
//!   Ältere Versionen schrieben in den Programmordner: `migrate` zieht die Daten beim ersten Start einmal um. Klappt das nicht
//!   (eine alte Instanz hält eine Datei offen), startet Tell nicht und sagt es, statt die Daten dort der Deinstallation zu lassen.
//!
//! Die Auflösung ist rein (Dateiprüfung und Umgebung werden hereingereicht) und läuft deshalb auch in den Linux-Tests.

use std::path::{Path, PathBuf};

pub const PORTABLE_FLAG: &str = "portable.flag";
/// Marker, den Velopack in die Wurzel seines Portable-Pakets legt
pub const VELOPACK_PORTABLE_MARKER: &str = ".portable";
pub const PORTABLE_DATA_DIR: &str = "TellData";
/// Datenordner der installierten Fassung unter `%LocalAppData%`, getrennt vom Programmordner `Tell`
pub const INSTALLED_DATA_DIR: &str = "TellData";
/// Programmordner von Velopack, in dem ältere Versionen auch ihre Daten hatten
pub const LEGACY_DIR: &str = "Tell";
/// Was ältere Versionen im Programmordner angelegt haben
pub const LEGACY_ITEMS: [&str; 4] = ["config.json", "data", "models", "logs"];
/// Unterordner des Datenordners für alte Dateien, die beim Umzug neben einer anderen gleichnamigen lagen
pub const CONFLICT_DIR: &str = "Altdaten";

/// Ergebnis von `migrate`, Pfade relativ zum Datenordner
#[derive(Debug, Default, PartialEq, Eq)]
pub struct Migration {
    /// Umgezogen (ganze Einträge oder einzelne Dateien, die im neuen Ordner fehlten)
    pub moved: Vec<PathBuf>,
    /// Lagen alt und neu verschieden vor: das Neue bleibt, das Alte liegt jetzt unter `Altdaten\<pfad>`
    pub conflicts: Vec<PathBuf>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Mode {
    Portable,
    Installed,
}

impl Mode {
    pub fn as_str(self) -> &'static str {
        match self {
            Mode::Portable => "portable",
            Mode::Installed => "installed",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Layout {
    pub mode: Mode,
    /// Datenordner (`config.json`, `data\`, `models\`, `logs\`)
    pub home: PathBuf,
    /// Ordner, in dem `tell.exe` liegt (dort darf ein mitgeliefertes `models\` liegen)
    pub exe_dir: PathBuf,
}

/// Wurzel des Portable-Ordners, falls Tell portabel läuft
pub fn portable_root(exe: &Path, exists: &dyn Fn(&Path) -> bool) -> Option<PathBuf> {
    let dir = exe.parent()?;
    if exists(&dir.join(PORTABLE_FLAG)) {
        return Some(dir.to_path_buf());
    }
    let in_current = dir.file_name().map(|n| n.to_string_lossy().eq_ignore_ascii_case("current")).unwrap_or(false);
    let root = dir.parent()?;
    if in_current && (exists(&root.join(PORTABLE_FLAG)) || exists(&root.join(VELOPACK_PORTABLE_MARKER))) {
        return Some(root.to_path_buf());
    }
    None
}

pub fn resolve(exe: &Path, exists: &dyn Fn(&Path) -> bool, env: &dyn Fn(&str) -> Option<String>) -> Layout {
    let get = |k: &str| env(k).filter(|v| !v.is_empty());
    let exe_dir = exe.parent().map(Path::to_path_buf).unwrap_or_default();
    if let Some(root) = portable_root(exe, exists) {
        return Layout { mode: Mode::Portable, home: root.join(PORTABLE_DATA_DIR), exe_dir };
    }
    let home = if let Some(h) = get("TELL_HOME") {
        PathBuf::from(h)
    } else if let Some(l) = local_appdata(&get) {
        l.join(INSTALLED_DATA_DIR)
    } else {
        // Ohne Benutzerprofil bleibt nur der eigene Ordner; nie das Arbeitsverzeichnis.
        exe_dir.join(PORTABLE_DATA_DIR)
    };
    Layout { mode: Mode::Installed, home, exe_dir }
}

fn local_appdata(get: &dyn Fn(&str) -> Option<String>) -> Option<PathBuf> {
    get("LOCALAPPDATA").map(PathBuf::from).or_else(|| get("USERPROFILE").map(|u| Path::new(&u).join("AppData").join("Local")))
}

/// Datenordner älterer Versionen, falls dieser Start ihn umziehen sollte (nur installiert, ohne `TELL_HOME`)
pub fn legacy_home(layout: &Layout, env: &dyn Fn(&str) -> Option<String>) -> Option<PathBuf> {
    let get = |k: &str| env(k).filter(|v| !v.is_empty());
    if layout.mode != Mode::Installed || get("TELL_HOME").is_some() {
        return None;
    }
    let legacy = local_appdata(&get)?.join(LEGACY_DIR);
    (legacy != layout.home).then_some(legacy)
}

/// Daten älterer Versionen aus dem Programmordner in den neuen Datenordner verschieben (gleiches Laufwerk: nur umbenennen,
/// auch das Modell). Gibt es einen Eintrag schon an beiden Orten, kommen fehlende Dateien einzeln dazu; nichts wird
/// überschrieben. Gleiche Dateien fallen alt weg, verschiedene landen alt unter `Altdaten\` und stehen in `conflicts`.
/// Jeder Fehler (etwa eine Datei, die eine alte Instanz offen hält) bricht ab und geht an den Aufrufer: Was im Programmordner
/// bleibt, würde die Deinstallation löschen. Läuft vor dem Start und vor jedem CLI-Befehl; ein zweiter Lauf findet nichts mehr.
pub fn migrate(from: &Path, to: &Path) -> std::io::Result<Migration> {
    let mut m = Migration::default();
    // Beide Wurzeln müssen echte Ordner sein: ein Symlink oder eine Junction dort ließe den Umzug fremde Ordner verschieben
    for root in [from, to] {
        match root.symlink_metadata() {
            Ok(meta) if is_reparse_point(&meta) => return Err(reparse_error(root)),
            Ok(meta) if !meta.is_dir() => {
                let target = if root == from { from.join(LEGACY_ITEMS[0]) } else { root.to_path_buf() };
                return Err(failed("lesen", &target, std::io::Error::new(std::io::ErrorKind::InvalidInput, "kein Ordner")));
            }
            Ok(_) => {}
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => return Err(failed("lesen", root, e)),
        }
    }
    for item in LEGACY_ITEMS {
        // Nur „gibt es nicht“ überspringt einen Eintrag; jeder andere Lesefehler (gesperrt, keine Rechte) stoppt den Start.
        match from.join(item).symlink_metadata() {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => continue,
            Err(e) => return Err(failed("lesen", &from.join(item), e)),
            Ok(_) => {}
        }
        std::fs::create_dir_all(to).map_err(|e| failed("anlegen", to, e))?;
        merge(from, to, Path::new(item), &mut m)?;
    }
    Ok(m)
}

/// Symlink, Junction oder anderer Reparse-Punkt (unter Windows `FILE_ATTRIBUTE_REPARSE_POINT`, 0x0400). `symlink_metadata`
/// folgt der Verknüpfung nicht; Junctions meldet Rust nicht immer als Symlink, deshalb zählt unter Windows das Attribut.
pub fn is_reparse_point(meta: &std::fs::Metadata) -> bool {
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        if meta.file_attributes() & 0x0400 != 0 {
            return true;
        }
    }
    meta.file_type().is_symlink()
}

fn reparse_error(path: &Path) -> std::io::Error {
    std::io::Error::new(
        std::io::ErrorKind::InvalidInput,
        format!("{} ist ein Symlink oder eine Junction. Tell zieht Daten nur aus echten Ordnern um und lässt sie unberührt: entferne die Verknüpfung oder verschiebe die Daten selbst", path.display()),
    )
}

fn failed(what: &str, path: &Path, e: std::io::Error) -> std::io::Error {
    std::io::Error::new(e.kind(), format!("{} lässt sich nicht {what}: {e}", path.display()))
}

fn merge(from: &Path, to: &Path, rel: &Path, m: &mut Migration) -> std::io::Result<()> {
    use std::fs;
    let (old, new) = (from.join(rel), to.join(rel));
    let meta = match old.symlink_metadata() {
        Ok(meta) => meta,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(()),
        Err(e) => return Err(failed("lesen", &old, e)),
    };
    if is_reparse_point(&meta) {
        return Err(reparse_error(&old));
    }
    match new.symlink_metadata() {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            fs::rename(&old, &new).map_err(|e| failed("verschieben", &old, e))?;
            m.moved.push(rel.to_path_buf());
            return Ok(());
        }
        Err(e) => return Err(failed("lesen", &new, e)),
        Ok(existing) if is_reparse_point(&existing) => return Err(reparse_error(&new)),
        Ok(_) => {}
    }
    if meta.is_dir() && new.is_dir() {
        for entry in fs::read_dir(&old).map_err(|e| failed("lesen", &old, e))? {
            let entry = entry.map_err(|e| failed("lesen", &old, e))?;
            merge(from, to, &rel.join(entry.file_name()), m)?;
        }
        let _ = fs::remove_dir(&old); // leer: weg; sonst steht der Fehler oben schon
        return Ok(());
    }
    if meta.is_file() && new.is_file() && same_content(&old, &new)? {
        return fs::remove_file(&old).map_err(|e| failed("entfernen", &old, e));
    }
    let base = to.join(CONFLICT_DIR).join(rel);
    let keep = (0..).map(|n| if n == 0 { base.clone() } else { PathBuf::from(format!("{}.{n}", base.display())) }).find(|p| p.symlink_metadata().is_err()).unwrap_or(base);
    fs::create_dir_all(keep.parent().unwrap_or(to)).map_err(|e| failed("anlegen", to, e))?;
    fs::rename(&old, &keep).map_err(|e| failed("verschieben", &old, e))?;
    m.conflicts.push(rel.to_path_buf());
    Ok(())
}

/// Gleicher Inhalt? Erst die Größe, dann blockweise: ein Modell mit mehreren GB kommt so nie ganz in den Speicher.
fn same_content(a: &Path, b: &Path) -> std::io::Result<bool> {
    let len = |p: &Path| std::fs::metadata(p).map(|m| m.len()).map_err(|e| failed("lesen", p, e));
    if len(a)? != len(b)? {
        return Ok(false);
    }
    let open = |p: &Path| std::fs::File::open(p).map_err(|e| failed("lesen", p, e));
    let (mut fa, mut fb) = (open(a)?, open(b)?);
    let (mut ba, mut bb) = (vec![0u8; COMPARE_CHUNK], vec![0u8; COMPARE_CHUNK]);
    loop {
        let n = read_full(&mut fa, &mut ba).map_err(|e| failed("lesen", a, e))?;
        let k = read_full(&mut fb, &mut bb).map_err(|e| failed("lesen", b, e))?;
        if n != k || ba[..n] != bb[..k] {
            return Ok(false);
        }
        if n == 0 {
            return Ok(true);
        }
    }
}

/// Blockgröße für `same_content`
const COMPARE_CHUNK: usize = 64 << 10;

/// Füllt `buf` so weit es geht (`read` darf kürzer liefern); 0 nur am Dateiende
fn read_full(f: &mut impl std::io::Read, buf: &mut [u8]) -> std::io::Result<usize> {
    let mut n = 0;
    while n < buf.len() {
        match f.read(&mut buf[n..]) {
            Ok(0) => break,
            Ok(k) => n += k,
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => {}
            Err(e) => return Err(e),
        }
    }
    Ok(n)
}

/// Name des Mutex, der eine zweite Tray-App verhindert: je Benutzer (SID) und Datenordner. Zwei Konten oder zwei
/// Portable-Ordner laufen nebeneinander, zwei Tells auf denselben Daten nie.
pub fn instance_name(sid: &str, home: &Path) -> String {
    // FNV-1a über den Pfad ohne Groß-/Kleinschreibung (Windows-Pfade sind es auch nicht)
    let hash = home.to_string_lossy().to_lowercase().bytes().fold(0xcbf2_9ce4_8422_2325u64, |h, b| (h ^ b as u64).wrapping_mul(0x0100_0000_01b3));
    let sid: String = sid.chars().filter(|c| c.is_ascii_alphanumeric() || *c == '-').collect();
    format!("Tell.{sid}.{hash:016x}")
}

/// Modellordner: Einstellung `model-dir`, sonst `<home>\models\<modell>`, sonst das mitgelieferte `models\<modell>` neben
/// `tell.exe`. Der erste Ordner, den es gibt, gewinnt; gibt es keinen, zeigt der Pfad in den Datenordner.
pub fn model_dir(layout: &Layout, configured: &str, model: &str, exists: &dyn Fn(&Path) -> bool) -> PathBuf {
    if !configured.is_empty() {
        return PathBuf::from(configured);
    }
    let in_home = layout.home.join("models").join(model);
    let bundled = layout.exe_dir.join("models").join(model);
    if !exists(&in_home) && exists(&bundled) {
        return bundled;
    }
    in_home
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::{HashMap, HashSet};

    fn files(list: &[&str]) -> impl Fn(&Path) -> bool {
        let set: HashSet<PathBuf> = list.iter().map(PathBuf::from).collect();
        move |p| set.contains(p)
    }

    fn env(pairs: &[(&str, &str)]) -> impl Fn(&str) -> Option<String> {
        let m: HashMap<String, String> = pairs.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect();
        move |k| m.get(k).cloned()
    }

    #[test]
    fn installed_data_lives_next_to_the_velopack_folder_never_inside_or_roaming() {
        let l = resolve(Path::new("/la/Tell/current/tell.exe"), &files(&[]), &env(&[("LOCALAPPDATA", "/la"), ("APPDATA", "/roaming")]));
        assert_eq!(l.mode, Mode::Installed);
        assert_eq!(l.home, Path::new("/la/TellData"));
        assert!(!l.home.starts_with("/la/Tell/"), "die Deinstallation löscht /la/Tell ganz");
        let l = resolve(Path::new("/x/tell.exe"), &files(&[]), &env(&[("USERPROFILE", "/u")]));
        assert_eq!(l.home, Path::new("/u/AppData/Local/TellData"));
        let l = resolve(Path::new("/x/tell.exe"), &files(&[]), &env(&[("TELL_HOME", "/t"), ("LOCALAPPDATA", "/la")]));
        assert_eq!(l.home, Path::new("/t"));
    }

    #[test]
    fn portable_flag_next_to_exe_keeps_everything_in_the_folder() {
        let l = resolve(Path::new("/usb/Tell/tell.exe"), &files(&["/usb/Tell/portable.flag"]), &env(&[("LOCALAPPDATA", "/la"), ("TELL_HOME", "/t")]));
        assert_eq!(l.mode, Mode::Portable);
        assert_eq!(l.home, Path::new("/usb/Tell/TellData"));
        assert!(l.home.starts_with("/usb/Tell"));
    }

    #[test]
    fn velopack_portable_layout_survives_updates() {
        // Velopack ersetzt `current\` bei jedem Update; Flag und Daten liegen deshalb eine Ebene höher.
        for marker in ["/p/Tell/portable.flag", "/p/Tell/.portable"] {
            let l = resolve(Path::new("/p/Tell/current/tell.exe"), &files(&[marker]), &env(&[("LOCALAPPDATA", "/la")]));
            assert_eq!(l.mode, Mode::Portable, "{marker}");
            assert_eq!(l.home, Path::new("/p/Tell/TellData"));
            assert_eq!(l.exe_dir, Path::new("/p/Tell/current"));
        }
        // Ein Flag im Elternordner zählt nur für `current\`, nicht für beliebige Unterordner.
        let l = resolve(Path::new("/p/Tell/bin/tell.exe"), &files(&["/p/Tell/portable.flag"]), &env(&[("LOCALAPPDATA", "/la")]));
        assert_eq!(l.mode, Mode::Installed);
    }

    #[test]
    fn old_data_moves_out_of_the_program_folder_once_and_never_overwrites() {
        let la = tempfile::tempdir().unwrap();
        let e = env(&[("LOCALAPPDATA", la.path().to_str().unwrap())]);
        let l = resolve(&la.path().join("Tell/current/tell.exe"), &|p: &Path| p.exists(), &e);
        let old = legacy_home(&l, &e).unwrap();
        assert_eq!(old, la.path().join("Tell"));
        std::fs::create_dir_all(old.join("data/recordings")).unwrap();
        std::fs::create_dir_all(old.join("models/pk")).unwrap();
        std::fs::create_dir_all(old.join("current")).unwrap();
        std::fs::write(old.join("data/recordings/rec-1.wav"), b"RIFF").unwrap();
        std::fs::write(old.join("config.json"), b"{\"pre-roll\": 0}").unwrap();
        std::fs::create_dir_all(&l.home).unwrap();
        std::fs::write(l.home.join("config.json"), b"{}").unwrap(); // neuer Stand gewinnt
        let m = migrate(&old, &l.home).unwrap();
        assert_eq!(m.moved, [Path::new("data"), Path::new("models")]);
        assert_eq!(m.conflicts, [Path::new("config.json")]);
        assert_eq!(std::fs::read(l.home.join("data/recordings/rec-1.wav")).unwrap(), b"RIFF");
        assert!(l.home.join("models/pk").is_dir());
        assert_eq!(std::fs::read(l.home.join("config.json")).unwrap(), b"{}", "neuer Stand gewinnt");
        assert_eq!(std::fs::read(l.home.join("Altdaten/config.json")).unwrap(), b"{\"pre-roll\": 0}", "der alte bleibt erhalten");
        assert!(!old.join("config.json").exists() && old.join("current").exists(), "das Programm bleibt");
        assert_eq!(migrate(&old, &l.home).unwrap(), Migration::default(), "zweiter Lauf: nichts mehr zu tun");
        // portabel oder mit TELL_HOME: nie umziehen
        let p = Layout { mode: Mode::Portable, home: "/p/TellData".into(), exe_dir: "/p".into() };
        assert_eq!(legacy_home(&p, &e), None);
        assert_eq!(legacy_home(&l, &env(&[("LOCALAPPDATA", "/la"), ("TELL_HOME", "/t")])), None);
    }

    #[test]
    fn when_both_folders_exist_missing_recordings_move_over_and_nothing_is_overwritten() {
        let (old, new) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
        let (old, new) = (old.path(), new.path());
        let rec = |root: &Path, name: &str, data: &[u8]| {
            std::fs::create_dir_all(root.join("data/recordings")).unwrap();
            std::fs::write(root.join("data/recordings").join(name), data).unwrap();
        };
        rec(old, "rec-alt.wav", b"RIFF-alt");
        rec(old, "rec-gleich.wav", b"RIFF-gleich");
        rec(old, "rec-streit.txt", b"alter Text");
        rec(new, "rec-gleich.wav", b"RIFF-gleich");
        rec(new, "rec-streit.txt", b"neuer Text");
        rec(new, "rec-neu.wav", b"RIFF-neu");
        let m = migrate(old, new).unwrap();
        assert_eq!(m.moved, [Path::new("data/recordings/rec-alt.wav")]);
        assert_eq!(m.conflicts, [Path::new("data/recordings/rec-streit.txt")]);
        let read = |p: &str| std::fs::read(new.join(p)).unwrap();
        assert_eq!(read("data/recordings/rec-alt.wav"), b"RIFF-alt");
        assert_eq!(read("data/recordings/rec-neu.wav"), b"RIFF-neu");
        assert_eq!(read("data/recordings/rec-streit.txt"), b"neuer Text");
        assert_eq!(read("Altdaten/data/recordings/rec-streit.txt"), b"alter Text");
        assert!(!old.join("data").exists(), "der alte Ordner ist leer und weg");
    }

    #[cfg(unix)]
    #[test]
    fn a_folder_that_cannot_be_moved_stops_the_start_instead_of_staying_behind() {
        use std::os::unix::fs::PermissionsExt;
        let (old, new) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
        std::fs::create_dir_all(old.path().join("data/recordings")).unwrap();
        std::fs::write(old.path().join("data/recordings/rec-1.wav"), b"RIFF").unwrap();
        // wie eine offene Datei unter Windows: der alte Ordner gibt nichts her
        std::fs::set_permissions(old.path(), std::fs::Permissions::from_mode(0o555)).unwrap();
        let e = migrate(old.path(), new.path());
        std::fs::set_permissions(old.path(), std::fs::Permissions::from_mode(0o755)).unwrap();
        if nix_root() {
            return; // root darf trotzdem verschieben
        }
        let e = e.expect_err("Fehler geht an den Aufrufer");
        assert!(e.to_string().contains("data") && e.to_string().contains("verschieben"), "{e}");
        assert_eq!(std::fs::read(old.path().join("data/recordings/rec-1.wav")).unwrap(), b"RIFF", "nichts verloren");
    }

    #[test]
    fn an_unreadable_old_entry_stops_the_start_instead_of_being_skipped() {
        // Jeder Lesefehler außer „gibt es nicht“ geht an den Aufrufer; auch als root: der alte Ordner ist eine Datei (ENOTDIR).
        let la = tempfile::tempdir().unwrap();
        let (old, new) = (la.path().join("Tell"), la.path().join("TellData"));
        std::fs::write(&old, b"kein Ordner").unwrap();
        let e = migrate(&old, &new).expect_err("kein stiller Start");
        assert!(e.to_string().contains("config.json") && e.to_string().contains("lesen"), "{e}");
        assert!(!new.exists(), "nichts angelegt");
        #[cfg(unix)]
        if !nix_root() {
            // wie ein Ordner, dessen Rechte das Lesen verbieten: früher sah die Vorprüfung „nichts da“ und Tell startete
            use std::os::unix::fs::PermissionsExt;
            let old = la.path().join("Gesperrt");
            std::fs::create_dir_all(old.join("data/recordings")).unwrap();
            std::fs::write(old.join("data/recordings/rec-1.wav"), b"RIFF").unwrap();
            std::fs::set_permissions(&old, std::fs::Permissions::from_mode(0o000)).unwrap();
            let r = migrate(&old, &new);
            std::fs::set_permissions(&old, std::fs::Permissions::from_mode(0o755)).unwrap();
            let e = r.expect_err("unlesbarer Alteintrag stoppt den Start");
            assert_eq!(e.kind(), std::io::ErrorKind::PermissionDenied, "{e}");
            assert_eq!(std::fs::read(old.join("data/recordings/rec-1.wav")).unwrap(), b"RIFF", "nichts verloren");
        }
        // gibt es den alten Ordner gar nicht, ist nichts zu tun
        assert_eq!(migrate(&la.path().join("fehlt"), &new).unwrap(), Migration::default());
    }

    #[test]
    fn equal_and_different_files_are_compared_in_blocks_by_size_first() {
        let d = tempfile::tempdir().unwrap();
        let w = |n: &str, b: &[u8]| {
            std::fs::write(d.path().join(n), b).unwrap();
            d.path().join(n)
        };
        // über mehrere Blöcke, Unterschied erst im letzten Byte
        let big: Vec<u8> = (0..COMPARE_CHUNK * 3 + 17).map(|i| (i % 251) as u8).collect();
        let mut late = big.clone();
        *late.last_mut().unwrap() ^= 1;
        let (a, b, c) = (w("a", &big), w("b", &big), w("c", &late));
        assert!(same_content(&a, &b).unwrap());
        assert!(!same_content(&a, &c).unwrap());
        assert!(same_content(&w("e1", b""), &w("e2", b"")).unwrap());
        #[cfg(unix)]
        if !nix_root() {
            // verschiedene Größe: entschieden, ohne die Datei zu öffnen (unlesbar wäre sonst ein Fehler)
            use std::os::unix::fs::PermissionsExt;
            let short = w("kurz", &big[..10]);
            std::fs::set_permissions(&short, std::fs::Permissions::from_mode(0o000)).unwrap();
            assert!(!same_content(&a, &short).unwrap());
            std::fs::set_permissions(&short, std::fs::Permissions::from_mode(0o644)).unwrap();
        }
        // im Umzug: gleich fällt alt weg, verschieden landet unter Altdaten
        let (old, new) = (d.path().join("alt"), d.path().join("neu"));
        for (root, model, cfg) in [(&old, &big, &b"1"[..]), (&new, &big, &b"2"[..])] {
            std::fs::create_dir_all(root.join("models/pk")).unwrap();
            std::fs::write(root.join("models/pk/encoder.onnx"), model).unwrap();
            std::fs::write(root.join("config.json"), cfg).unwrap();
        }
        let m = migrate(&old, &new).unwrap();
        assert_eq!(m.conflicts, [Path::new("config.json")]);
        assert!(!old.join("models/pk/encoder.onnx").exists() && new.join("models/pk/encoder.onnx").exists());
    }

    /// Symlink auf einen fremden Ordner (unter Windows entsprechend eine Junction): wird nie betreten, verschoben oder gelöscht
    #[cfg(unix)]
    #[test]
    fn symlinks_and_junction_like_links_are_rejected_before_anything_moves() {
        use std::os::unix::fs::symlink;
        let d = tempfile::tempdir().unwrap();
        let outside = d.path().join("fremd");
        std::fs::create_dir_all(&outside).unwrap();
        std::fs::write(outside.join("wichtig.txt"), "nicht anfassen").unwrap();

        // 1. Eintrag im alten Ordner ist ein Link
        let (old, new) = (d.path().join("alt"), d.path().join("neu"));
        std::fs::create_dir_all(&old).unwrap();
        symlink(&outside, old.join("data")).unwrap();
        let e = migrate(&old, &new).unwrap_err();
        assert!(e.to_string().contains("Symlink oder eine Junction"), "{e}");
        assert!(outside.join("wichtig.txt").exists() && old.join("data").symlink_metadata().is_ok(), "nichts bewegt");
        assert!(!new.join("data").exists());

        // 2. Link tief im Baum, beide Seiten haben den Ordner (Zusammenführen steigt hinab)
        let (old, new) = (d.path().join("alt2"), d.path().join("neu2"));
        std::fs::create_dir_all(old.join("models")).unwrap();
        std::fs::create_dir_all(new.join("models")).unwrap();
        symlink(&outside, old.join("models/pk")).unwrap();
        assert!(migrate(&old, &new).is_err());
        assert!(outside.join("wichtig.txt").exists());

        // 3. Der Link steht auf der neuen Seite
        let (old, new) = (d.path().join("alt3"), d.path().join("neu3"));
        std::fs::create_dir_all(old.join("logs")).unwrap();
        std::fs::write(old.join("logs/a.log"), "x").unwrap();
        std::fs::create_dir_all(&new).unwrap();
        symlink(&outside, new.join("logs")).unwrap();
        assert!(migrate(&old, &new).is_err());
        assert!(old.join("logs/a.log").exists() && outside.join("wichtig.txt").exists());

        // 4. Die Wurzeln selbst sind Links
        let real = d.path().join("echt");
        std::fs::create_dir_all(real.join("data")).unwrap();
        let (link_old, new) = (d.path().join("alt-link"), d.path().join("neu4"));
        symlink(&real, &link_old).unwrap();
        assert!(migrate(&link_old, &new).is_err());
        assert!(real.join("data").exists());
        let (old, link_new) = (d.path().join("alt5"), d.path().join("neu-link"));
        std::fs::create_dir_all(old.join("data")).unwrap();
        symlink(&outside, &link_new).unwrap();
        assert!(migrate(&old, &link_new).is_err());
        assert!(old.join("data").exists() && outside.join("wichtig.txt").exists());

        // normale Ordner gehen weiter
        let (old, new) = (d.path().join("alt6"), d.path().join("neu6"));
        std::fs::create_dir_all(old.join("data")).unwrap();
        assert_eq!(migrate(&old, &new).unwrap().moved, [Path::new("data")]);
    }

    #[cfg(unix)]
    fn nix_root() -> bool {
        std::fs::metadata("/proc/self").map(|m| std::os::unix::fs::MetadataExt::uid(&m) == 0).unwrap_or(false)
    }

    #[test]
    fn one_instance_per_user_and_data_folder() {
        let a = instance_name("S-1-5-21-1-2-3-1001", Path::new("C:\\Users\\a\\AppData\\Local\\TellData"));
        assert!(a.starts_with("Tell.S-1-5-21-1-2-3-1001.") && !a.contains('\\'), "{a}");
        assert_eq!(a, instance_name("S-1-5-21-1-2-3-1001", Path::new("c:\\users\\A\\appdata\\local\\telldata")));
        assert_ne!(a, instance_name("S-1-5-21-1-2-3-1002", Path::new("C:\\Users\\a\\AppData\\Local\\TellData")));
        assert_ne!(a, instance_name("S-1-5-21-1-2-3-1001", Path::new("E:\\Tell\\TellData")));
        assert_eq!(instance_name("S-1\\x/y", Path::new("/h")).split('.').nth(1), Some("S-1xy"));
    }

    #[test]
    fn without_profile_falls_back_next_to_the_exe() {
        let l = resolve(Path::new("/x/tell.exe"), &files(&[]), &env(&[]));
        assert_eq!(l.home, Path::new("/x/TellData"));
    }

    #[test]
    fn model_dir_prefers_setting_then_home_then_bundle() {
        let l = Layout { mode: Mode::Portable, home: "/p/TellData".into(), exe_dir: "/p/current".into() };
        assert_eq!(model_dir(&l, "/m", "pk", &files(&[])), Path::new("/m"));
        assert_eq!(model_dir(&l, "", "pk", &files(&[])), Path::new("/p/TellData/models/pk"));
        assert_eq!(model_dir(&l, "", "pk", &files(&["/p/current/models/pk"])), Path::new("/p/current/models/pk"));
        assert_eq!(model_dir(&l, "", "pk", &files(&["/p/current/models/pk", "/p/TellData/models/pk"])), Path::new("/p/TellData/models/pk"));
    }
}
