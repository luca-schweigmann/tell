// Zusammenbau der Oberfläche aus `ui/template.html` und den Modulen, eingebunden per `include!` in
// `tell-desktop/build.rs`. Jede Zeile `/*__ui:<Pfad>__*/` im Template wird durch den Inhalt von `ui/<Pfad>` ersetzt (ohne
// dessen letzten Zeilenumbruch). `ui/assemble.mjs` macht dasselbe für Node; `tests/ui_assemble.test.mjs` hält beide gleich.

/// Setzt die Seite zusammen. Liefert sie und alle gelesenen Dateien (für `cargo:rerun-if-changed`).
fn assemble_ui(ui: &std::path::Path) -> std::io::Result<(String, Vec<std::path::PathBuf>)> {
    use std::io::{Error, ErrorKind};
    let read = |path: &std::path::Path| {
        std::fs::read_to_string(path).map_err(|e| Error::new(e.kind(), format!("{}: {e}", path.display())))
    };
    let template_path = ui.join("template.html");
    let template = read(&template_path)?;
    let mut sources = vec![template_path];
    let mut html = String::with_capacity(template.len());
    for (i, line) in template.split('\n').enumerate() {
        if i > 0 {
            html.push('\n');
        }
        let Some(part) = ui_marker(line) else {
            html.push_str(line);
            continue;
        };
        if part.split('/').any(|seg| seg == "..") {
            return Err(Error::new(ErrorKind::InvalidData, format!("ui/template.html: {part} liegt außerhalb von ui/")));
        }
        let path = ui.join(part);
        let text = read(&path)?;
        let text = text.strip_suffix('\n').map(|t| t.strip_suffix('\r').unwrap_or(t)).unwrap_or(&text);
        html.push_str(text);
        sources.push(path);
    }
    Ok((html, sources))
}

/// `/*__ui:<Pfad>__*/` allein auf der Zeile; Pfad aus Buchstaben, Ziffern und `_-./`
fn ui_marker(line: &str) -> Option<&str> {
    let line = line.strip_suffix('\r').unwrap_or(line);
    let part = line.strip_prefix("/*__ui:")?.strip_suffix("__*/")?;
    let valid = !part.is_empty() && part.bytes().all(|b| b.is_ascii_alphanumeric() || b"_-./".contains(&b));
    valid.then_some(part)
}
