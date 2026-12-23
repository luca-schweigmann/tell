use std::{env, fs, path::PathBuf};

include!("../windows/ui/assemble.rs");

// Dieselbe Oberfläche wie `windows/build.rs`, auch für `tell ui` unter Linux: `windows/ui/template.html` + Module → `OUT_DIR/index.html`
fn main() {
    let manifest = PathBuf::from(env::var_os("CARGO_MANIFEST_DIR").expect("CARGO_MANIFEST_DIR"));
    let ui = manifest.join("../windows/ui");
    println!("cargo:rerun-if-changed={}", ui.join("assemble.rs").display());
    println!("cargo:rerun-if-changed={}", ui.join("template.html").display());
    let (html, sources) = assemble_ui(&ui).unwrap_or_else(|e| panic!("Tell UI (windows/ui): {e}"));
    for source in sources {
        println!("cargo:rerun-if-changed={}", source.display());
    }
    fs::write(PathBuf::from(env::var_os("OUT_DIR").expect("OUT_DIR")).join("index.html"), html).expect("index.html schreiben");
}
