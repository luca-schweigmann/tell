//! `cargo run --example build-store-logos -- <Ordner>`: Symbole des Store-Pakets (ruft `packaging/package-msix.ps1` auf)
fn main() {
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR"));
    let out = std::path::PathBuf::from(std::env::args_os().nth(1).expect("Zielordner fehlt"));
    let png = std::fs::read(root.join("../../app/Resources/AppIcon-master-1024.png")).expect("Master-Icon");
    std::fs::create_dir_all(&out).expect("Zielordner anlegen");
    for (name, data) in tell_win::ico::store_logos(&png).expect("Symbole bauen") {
        std::fs::write(out.join(&name), data).unwrap_or_else(|e| panic!("{name}: {e}"));
    }
}
