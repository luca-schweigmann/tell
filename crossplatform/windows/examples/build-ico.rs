//! `cargo run --example build-ico [master.png] [out.ico]`: erzeugt `assets/tell.ico` aus dem einen Master-Icon
//! (`app/Resources/AppIcon-master-1024.png`). Reproduzierbar; ein Test prüft, dass die eingecheckte Datei aktuell ist.

fn main() {
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR"));
    let mut args = std::env::args().skip(1);
    let master = args.next().map(Into::into).unwrap_or_else(|| root.join("../../app/Resources/AppIcon-master-1024.png"));
    let out = args.next().map(Into::into).unwrap_or_else(|| root.join("assets/tell.ico"));
    let png = std::fs::read(&master).unwrap_or_else(|e| panic!("{}: {e}", master.display()));
    let ico = tell_win::ico::build_ico(&png).expect("ICO bauen");
    std::fs::write(&out, &ico).unwrap_or_else(|e| panic!("{}: {e}", out.display()));
    println!("{} ({} Bytes)", out.display(), ico.len());
}
