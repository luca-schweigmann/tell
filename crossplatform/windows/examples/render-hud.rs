//! `cargo run --example render-hud [out_dir]`: dieselben Offscreen-Bögen wie `tell win-render-hud <out_dir>`, aber auf
//! jedem System (macOS, Linux), zum Vergleich mit `mac-hud.png`.

fn main() {
    let out = std::env::args().nth(1).unwrap_or_else(|| "tell-win-hud-ref".into());
    match tell_win::hud_render::render_all(std::path::Path::new(&out)) {
        Ok(files) => {
            if !tell_win::hud_render::has_font() {
                eprintln!("Hinweis: keine Systemschrift gefunden, Text fehlt in den Bildern");
            }
            for f in files {
                println!("{}", f.display());
            }
        }
        Err(e) => {
            eprintln!("render-hud: {e}");
            std::process::exit(1);
        }
    }
}
