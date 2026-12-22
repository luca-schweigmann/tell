//! Die eingebettete Oberfläche (`OUT_DIR/index.html` aus `build.rs`) ist genau der Quelltext unter `ui/`, und Rust
//! (`ui/assemble.rs`) und Node (`ui/assemble.mjs`, Mock-Vorschau und Browser-E2E) setzen dieselben Bytes zusammen.

use std::path::{Path, PathBuf};
use std::process::Command;

include!("../ui/assemble.rs");

const EMBEDDED: &str = include_str!(concat!(env!("OUT_DIR"), "/index.html"));

fn ui_dir() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("ui")
}

#[test]
fn embedded_ui_is_the_assembled_source() {
    let (html, sources) = assemble_ui(&ui_dir()).expect("Oberfläche zusammensetzen");
    assert_eq!(html, EMBEDDED, "build.rs hat eine andere Oberfläche eingebettet");
    assert!(sources.iter().any(|p| p.ends_with("shell.js")) && sources.iter().any(|p| p.ends_with("settings/general.js")));
    assert!(!html.contains("/*__ui:") && html.matches("__TELL_TOKEN__").count() == 1);
    assert_eq!(ui_marker("/*__ui:settings/general.js__*/\r"), Some("settings/general.js"));
    assert_eq!(ui_marker("  /*__ui:shell.js__*/"), None);
    assert_eq!(ui_marker("/*__ui:a b.js__*/"), None);
}

#[test]
fn rust_and_node_assemble_the_same_bytes() {
    let out = match Command::new("node").arg(ui_dir().join("assemble.mjs")).output() {
        Ok(out) => out,
        Err(e) => {
            eprintln!("node fehlt ({e}): Vergleich mit ui/assemble.mjs übersprungen");
            return;
        }
    };
    assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
    assert!(String::from_utf8(out.stdout).expect("UTF-8") == EMBEDDED, "ui/assemble.mjs und ui/assemble.rs weichen ab");
}
