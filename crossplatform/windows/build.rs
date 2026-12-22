use std::{
    env, fs,
    path::{Path, PathBuf},
    process::Command,
};

include!("ui/assemble.rs");

fn main() {
    println!("cargo:rerun-if-changed=Cargo.toml");
    println!("cargo:rerun-if-changed=assets/tell.ico");
    println!("cargo:rerun-if-changed=ui/assemble.rs");
    println!("cargo:rerun-if-changed=ui/template.html");
    // Oberfläche: `ui/template.html` + Module (`ui/assemble.rs`) → `OUT_DIR/index.html`, eingebettet von `server.rs`
    let html = match assemble_ui(Path::new("ui")) {
        Ok((html, sources)) => {
            for source in sources {
                println!("cargo:rerun-if-changed={}", source.display());
            }
            html
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound && !Path::new("ui/template.html").exists() => {
            "<!doctype html><html lang=\"de\"><head><meta charset=\"utf-8\"><title>Tell</title></head><body><h1>Tell</h1><p>Tell läuft im Infobereich.</p></body></html>".to_string()
        }
        Err(e) => panic!("Tell UI: {e}"),
    };
    let out_dir = PathBuf::from(env::var_os("OUT_DIR").unwrap());
    fs::write(out_dir.join("index.html"), html).unwrap();

    // SignPath Foundation erzwingt PE-Metadaten (ProductName + ProductVersion) via File Metadata Restrictions. Dieselbe
    // Ressource trägt das App-Symbol (`1 ICON`): Explorer, Taskleiste, Alt+Tab und Velopack-Verknüpfungen zeigen Tell.
    // GNU-Prüfbauten (Linux-Gate, Wine) nehmen windres, wenn es da ist; ohne lädt die App das Symbol zur Laufzeit aus dem ICO.
    if env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("windows") {
        let msvc = env::var("CARGO_CFG_TARGET_ENV").as_deref() == Ok("msvc");
        embed_windows_version_info(&out_dir, msvc);
    }
}

fn embed_windows_version_info(out_dir: &Path, msvc: bool) {
    let ver = env::var("CARGO_PKG_VERSION").unwrap_or_else(|_| "0.0.0".into());
    let nums: Vec<u16> = ver
        .split('.')
        .take(3)
        .map(|p| p.split('-').next().unwrap_or("0").parse().unwrap_or(0))
        .collect();
    let (maj, min, pat) = (
        nums.first().copied().unwrap_or(0),
        nums.get(1).copied().unwrap_or(0),
        nums.get(2).copied().unwrap_or(0),
    );
    let manifest = PathBuf::from(env::var_os("CARGO_MANIFEST_DIR").expect("CARGO_MANIFEST_DIR"));
    let icon = manifest.join("assets").join("tell.ico");
    assert!(icon.is_file(), "App-Symbol fehlt: {} (cargo run --example build-ico)", icon.display());
    let icon_rc = rc_string(&icon);
    let rc_path = out_dir.join("tell-version.rc");
    let res_path = out_dir.join("tell-version.res");
    let rc = format!(
        r#"1 ICON "{icon_rc}"
1 VERSIONINFO
FILEVERSION {maj},{min},{pat},0
PRODUCTVERSION {maj},{min},{pat},0
FILEFLAGSMASK 0x3fL
FILEFLAGS 0x0L
FILEOS 0x40004L
FILETYPE 0x1L
FILESUBTYPE 0x0L
BEGIN
    BLOCK "StringFileInfo"
    BEGIN
        BLOCK "040904b0"
        BEGIN
            VALUE "CompanyName", "Luca Schweigmann\0"
            VALUE "FileDescription", "Tell\0"
            VALUE "FileVersion", "{maj}.{min}.{pat}.0\0"
            VALUE "InternalName", "tell\0"
            VALUE "OriginalFilename", "tell.exe\0"
            VALUE "ProductName", "Tell\0"
            VALUE "ProductVersion", "{ver}\0"
        END
    END
    BLOCK "VarFileInfo"
    BEGIN
        VALUE "Translation", 0x0409, 1200
    END
END
"#
    );
    fs::write(&rc_path, rc).expect("tell-version.rc schreiben");

    if !msvc {
        let obj = out_dir.join("tell-version.o");
        let windres = ["x86_64-w64-mingw32-windres", "windres"]
            .into_iter()
            .find(|w| Command::new(w).arg("--version").output().is_ok_and(|o| o.status.success()));
        let Some(windres) = windres else {
            println!("cargo:warning=windres fehlt: tell.exe (GNU) ohne eingebettetes Symbol, die App lädt es aus assets/tell.ico");
            return;
        };
        let status = Command::new(windres).arg(&rc_path).arg("-O").arg("coff").arg("-o").arg(&obj).status().expect("windres starten");
        assert!(status.success(), "windres fehlgeschlagen mit Status {status}");
        println!("cargo:rustc-link-arg-bin=tell={}", obj.display());
        return;
    }

    let rc_exe = find_rc_exe().expect("Windows SDK rc.exe nicht gefunden (nötig für PE-Metadaten / SignPath)");
    let status = Command::new(&rc_exe)
        .arg("/nologo")
        .arg("/fo")
        .arg(&res_path)
        .arg(&rc_path)
        .status()
        .unwrap_or_else(|e| panic!("rc.exe ({}) starten fehlgeschlagen: {e}", rc_exe.display()));
    assert!(status.success(), "rc.exe fehlgeschlagen mit Status {status}");
    println!("cargo:rustc-link-arg-bin=tell={}", res_path.display());
}

/// Pfad als RC-Zeichenkette: Backslashes verdoppelt (rc.exe liest `\\` als `\`), Anführungszeichen verdoppelt
fn rc_string(path: &Path) -> String {
    path.display().to_string().replace('\\', "\\\\").replace('"', "\"\"")
}

fn find_rc_exe() -> Option<PathBuf> {
    if Command::new("rc.exe").arg("/?").output().is_ok() {
        return Some(PathBuf::from("rc.exe"));
    }
    let arch = match env::var("CARGO_CFG_TARGET_ARCH").as_deref() {
        Ok("aarch64") => "arm64",
        Ok("x86") => "x86",
        _ => "x64",
    };
    let mut roots = Vec::new();
    if let Some(pf86) = env::var_os("ProgramFiles(x86)") {
        roots.push(PathBuf::from(pf86).join("Windows Kits").join("10").join("bin"));
    }
    if let Some(pf) = env::var_os("ProgramFiles") {
        roots.push(PathBuf::from(pf).join("Windows Kits").join("10").join("bin"));
    }
    for root in roots {
        let Ok(entries) = fs::read_dir(&root) else { continue };
        let mut versions: Vec<PathBuf> = entries
            .filter_map(|e| e.ok().map(|e| e.path()))
            .filter(|p| p.is_dir())
            .collect();
        versions.sort();
        versions.reverse();
        for v in versions {
            let candidate = v.join(arch).join("rc.exe");
            if candidate.is_file() {
                return Some(candidate);
            }
        }
        let direct = root.join(arch).join("rc.exe");
        if direct.is_file() {
            return Some(direct);
        }
    }
    None
}
