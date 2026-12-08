//! `tell clipboard-serve`: legt eine gesicherte Zwischenablage mit **allen** Formaten zurück (Bild, HTML, RTF und Text
//! zugleich) und bedient sie, bis eine andere App kopiert, wie `wl-copy`. `wl-copy` kann nur ein Format; dafür braucht es das
//! Data-Control-Protokoll (`ext-data-control-v1` oder `wlr-data-control`), das KDE, Hyprland und Sway haben, GNOME nicht.
//! Ohne es fasst Tell eine reiche Zwischenablage gar nicht an und tippt den Text.

use std::io::{Read, Write};
use wl_clipboard_rs::copy::{ClipboardType, MimeSource, MimeType, Options, Seat, Source};
use wl_clipboard_rs::utils::{is_primary_selection_supported, PrimarySelectionCheckError};

/// Hat der Compositor Data-Control? (Exit-Code 0 bei `tell clipboard-serve --probe`)
pub fn probe() -> Result<(), String> {
    match is_primary_selection_supported() {
        Ok(_) | Err(PrimarySelectionCheckError::NoSeats) => Ok(()),
        Err(e) => Err(e.to_string()),
    }
}

/// Liegt in der Zwischenablage noch genau dieser reine Text (das Diktat, das Tell selbst hineingelegt hat)?
fn still_ours(expect: &[u8]) -> bool {
    use wl_clipboard_rs::paste::{get_contents, get_mime_types, ClipboardType as Board, MimeType as Want, Seat as Which};
    let Ok(types) = get_mime_types(Board::Regular, Which::Unspecified) else { return false };
    if types.is_empty() || !types.iter().all(|t| super::injector::is_plain_text_mime(t)) {
        return false;
    }
    let Ok((pipe, _)) = get_contents(Board::Regular, Which::Unspecified, Want::Text) else { return false };
    let mut now = Vec::new();
    pipe.take(expect.len() as u64 + 1).read_to_end(&mut now).is_ok() && now == expect
}

/// Liest die Formate von stdin, belegt die Zwischenablage, meldet „ok“ und bedient sie, bis eine andere App kopiert. Mit
/// erwartetem Text (`x-tell-expect`) wird erst unmittelbar davor geprüft, ob er noch dort liegt; sonst „no“ und nichts ändert
/// sich. Wayland kennt kein atomares „nur wenn unverändert“: zwischen Prüfen und Belegen bleiben Millisekunden in diesem einen
/// Prozess (vorher lag dazwischen der Start eines Prozesses samt Übergabe aller Formate).
pub fn serve_stdin() -> Result<(), String> {
    let mut input = Vec::new();
    std::io::stdin().read_to_end(&mut input).map_err(|e| e.to_string())?;
    let (formats, expect) = super::clip_formats::split_expect(super::clip_formats::decode(&input).ok_or("ungültige Eingabe")?);
    let mut out = std::io::stdout();
    if let Some(e) = expect {
        if !still_ours(&e) {
            let _ = out.write_all(b"no\n").and_then(|_| out.flush());
            return Ok(());
        }
    }
    if formats.is_empty() {
        wl_clipboard_rs::copy::clear(ClipboardType::Regular, Seat::All).map_err(|e| e.to_string())?;
        let _ = out.write_all(b"ok\n").and_then(|_| out.flush());
        return Ok(());
    }
    let sources = formats
        .into_iter()
        .map(|(mime, data)| MimeSource { source: Source::Bytes(data.into_boxed_slice()), mime_type: MimeType::Specific(mime) })
        .collect();
    let mut opts = Options::new();
    opts.clipboard(ClipboardType::Regular).seat(Seat::All).omit_additional_text_mime_types(true).foreground(true);
    let prepared = opts.prepare_copy_multi(sources).map_err(|e| e.to_string())?;
    let _ = out.write_all(b"ok\n").and_then(|_| out.flush());
    prepared.serve().map_err(|e| e.to_string())
}
