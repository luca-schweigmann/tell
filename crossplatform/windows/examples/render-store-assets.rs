//! `cargo run --example render-store-assets [store]`: Zutaten für die Store-Bilder aus dem echten Code, nicht nachgebaut:
//! `pill.png` (Pille während der Aufnahme, freigestellt in 4x) und `meeting.json` (erfundenes Gespräch, Auswertung durch
//! `meeting_synthesis`). Die Bilder selbst macht `store/render.mjs`.

use tell_win::hud::{sample_levels, AudioState, PillStyle};
use tell_win::hud_render::{render_pill, write_png, PillContent, PillScene};
use tell_win::meetings::{Meeting, MeetingPrivacy, MeetingSegment, Speaker};

fn main() {
    let out = std::path::PathBuf::from(std::env::args().nth(1).unwrap_or_else(|| "store".into()));
    let scene = PillScene {
        style: PillStyle::Compact,
        content: PillContent::Recording { cancel_hint: false, elapsed: 3.4, audio: AudioState::Live, fly: None, locked: false },
        levels: sample_levels(),
        hovering: false,
    };
    write_png(&render_pill(&scene, 4.0).0, &out.join("pill.png")).expect("Pille schreiben");

    let mut m = Meeting::new(MeetingPrivacy::Standard, 0.);
    m.title = "Planung Sommerfest".into();
    let talk = [
        (4., Speaker::Du, "Okay, dann fangen wir an. Wie weit sind wir mit dem Sommerfest?"),
        (12., Speaker::Gegenüber, "Der Platz ist reserviert, am 20. Juni geht es los. Die Musik fehlt noch."),
        (22., Speaker::Gegenüber, "Die Band vom letzten Jahr hätte Zeit, sie kostet aber 200 Euro mehr."),
        (31., Speaker::Du, "Das ist okay, wir nehmen die Band wieder."),
        (43., Speaker::Gegenüber, "Gut. Und das Essen? Letztes Mal war zu wenig Vegetarisches da."),
        (52., Speaker::Du, "Ich frage diese Woche zwei Caterer an."),
        (61., Speaker::Gegenüber, "Ich schreibe bis Freitag die Einladung."),
        (74., Speaker::Gegenüber, "Offen ist noch, was wir bei Regen machen."),
        (83., Speaker::Du, "Ich kläre bis Dienstag, ob die Halle dann frei ist."),
    ];
    for (ts, who, text) in talk {
        m.segments.push(MeetingSegment::new(ts, ts + 7., who, text.into()));
    }
    for (text, at) in [("Band vom letzten Jahr", 24.), ("Essen: mehr vegetarisch", 45.), ("Was bei Regen?", 76.)] {
        m.upsert_note(None, text, at).expect("Notiz");
    }
    let json = serde_json::json!({ "segments": m.segments, "notes": m.notes, "synthesis": m.synthesize() });
    std::fs::write(out.join("meeting.json"), serde_json::to_string_pretty(&json).unwrap() + "\n").expect("Meeting schreiben");
}
