//! Glossar und Snippets im Tell-macOS-Format. Die Dateien in `tests/fixtures/swift_*.json` hat echter Swift-Code geschrieben
//! (`JSONSerialization`/`JSONEncoder` mit `.prettyPrinted, .sortedKeys, .withoutEscapingSlashes`); Rust muss sie lesen und
//! Byte für Byte identisch wieder schreiben.

use std::path::{Path, PathBuf};
use tell_core::glossary::{GlossaryData, GlossaryStore, MAX_TERMS};
use tell_core::snippets::{self, AddResult, SnippetFile, SnippetStore};

fn fixture(name: &str) -> Vec<u8> {
    std::fs::read(Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures").join(name)).unwrap()
}

fn s(x: &str) -> String {
    x.to_string()
}

// MARK: Snippets

#[test]
fn swift_snippets_roundtrip_byte_identical() {
    for name in ["swift_snippets.json", "swift_snippets_empty.json"] {
        let bytes = fixture(name);
        let f = snippets::parse(&bytes).unwrap_or_else(|| panic!("{name} nicht lesbar"));
        assert_eq!(String::from_utf8(snippets::export(&f)).unwrap(), String::from_utf8(bytes).unwrap(), "{name}");
    }
}

#[test]
fn swift_snippets_are_read_with_all_fields() {
    let f = snippets::parse(&fixture("swift_snippets.json")).unwrap();
    assert_eq!((f.format.as_str(), f.version, f.snippets.len()), ("tell-snippets", 1, 3));
    let a = &f.snippets[0];
    assert_eq!(a.id, "6f1c1d2e-5a53-4b8e-9a43-0f6f6e1b7a10");
    assert_eq!(a.trigger, "Kalender-Link");
    assert_eq!(a.text, "https://cal.example/luca\nZeile 2 mit Umlaut ä und \"Quotes\"");
    assert_eq!((a.rev, a.deleted, a.updated), (2, false, 1764460800.0));
    assert_eq!(f.snippets[1].updated, 1764460800.123456);
    assert!(f.snippets[2].deleted);
    assert_eq!(f.active().len(), 2, "Löschmarker zählt nicht");
    // fremdes JSON (Glossar) ist keine Snippet-Datei
    assert!(snippets::parse(&fixture("swift_glossary.json")).is_none());
    assert!(snippets::parse(b"{\"format\":\"andere\",\"snippets\":[],\"version\":1}").is_none());
}

#[test]
fn snippet_store_writes_0600_atomically_and_keeps_swift_format() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("data/snippets.json");
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(&path, fixture("swift_snippets.json")).unwrap();
    let store = SnippetStore::new(&path, "rust-device");
    // vorhandener Eintrag wird ersetzt: rev zählt hoch, Gerät wechselt
    let AddResult::Updated(u) = store.upsert("kalender link", "neu", 1764500000.0) else { panic!("Update erwartet") };
    assert_eq!((u.rev, u.device.as_str(), u.id.as_str()), (3, "rust-device", "6f1c1d2e-5a53-4b8e-9a43-0f6f6e1b7a10"));
    // ein gelöschter Eintrag wird wieder lebendig (als „added“)
    let AddResult::Added(a) = store.upsert("alter Eintrag", "wieder da", 1764500001.0) else { panic!("Added erwartet") };
    assert_eq!((a.rev, a.deleted), (4, false));
    let written = String::from_utf8(std::fs::read(&path).unwrap()).unwrap();
    assert!(written.starts_with("{\n  \"format\" : \"tell-snippets\",\n  \"snippets\" : [\n    {\n      \"deleted\" : false,"), "{written}");
    assert!(written.ends_with("  ],\n  \"version\" : 1\n}"), "kein Zeilenumbruch am Ende");
    // 0600 und keine liegengebliebenen Temp-Dateien
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(std::fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
    }
    let leftovers: Vec<PathBuf> = std::fs::read_dir(path.parent().unwrap()).unwrap().flatten().map(|e| e.path()).filter(|p| p != &path).collect();
    assert!(leftovers.is_empty(), "{leftovers:?}");
    // alles bleibt für den Swift-Leser gültig: erneut parsen und schreiben ist stabil
    let f = snippets::parse(written.as_bytes()).unwrap();
    assert_eq!(String::from_utf8(snippets::export(&f)).unwrap(), written);
}

#[test]
fn snippet_rules_reject_common_words_and_limits() {
    let dir = tempfile::tempdir().unwrap();
    let store = SnippetStore::new(dir.path().join("s.json"), "d");
    for bad in ["heute", "abc", "danke", "this", ""] {
        assert!(matches!(store.upsert(bad, "x", 1.0), AddResult::Invalid(_)), "{bad}");
    }
    assert!(matches!(store.upsert("ein zwei drei vier fünf sechs sieben", "x", 1.0), AddResult::Invalid(m) if m.contains("höchstens 6")));
    assert!(matches!(store.upsert("brauchbar", "", 1.0), AddResult::Invalid(m) if m.contains("Text fehlt")));
    assert!(matches!(store.upsert("brauchbar", &"x".repeat(4001), 1.0), AddResult::Invalid(m) if m.contains("4000")));
    assert!(matches!(store.upsert("brauchbar", &"x".repeat(4000), 1.0), AddResult::Added(_)));
    assert!(!dir.path().join("s.json").exists() || store.active().len() == 1);
}

#[test]
fn snippet_remove_sets_marker_and_merge_is_idempotent() {
    let dir = tempfile::tempdir().unwrap();
    let store = SnippetStore::new(dir.path().join("s.json"), "mine");
    let AddResult::Added(a) = store.upsert("mein Gruß", "Viele Grüße", 10.0) else { panic!() };
    assert!(store.remove(&a.id, 20.0));
    assert!(!store.remove(&a.id, 21.0), "zweites Löschen findet nichts");
    let f = store.load();
    assert_eq!((f.snippets.len(), f.snippets[0].deleted, f.snippets[0].rev), (1, true, 2));
    // fremde Datei dazumischen: höhere rev gewinnt, zweimal dasselbe ändert nichts
    let other = snippets::parse(&fixture("swift_snippets.json")).unwrap();
    let r1 = store.merge(&other);
    assert_eq!((r1.added, r1.updated, r1.removed), (2, 0, 0));
    assert!(store.merge(&other).is_empty());
    assert_eq!(store.active().len(), 2);
}

#[test]
fn unreadable_snippet_file_is_not_silently_overwritten() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("snippets.json");
    std::fs::write(&path, b"das ist kein json").unwrap();
    let store = SnippetStore::new(&path, "d");
    assert_eq!(store.load(), SnippetFile::default(), "wie Tell macOS: kaputt = leer");
    assert!(matches!(store.upsert("brauchbar", "text", 1.0), AddResult::Added(_)));
    let backups: Vec<String> = std::fs::read_dir(dir.path()).unwrap().flatten().map(|e| e.file_name().to_string_lossy().to_string()).filter(|n| n.contains("unreadable")).collect();
    assert_eq!(backups.len(), 1, "Kopie der unlesbaren Datei bleibt");
}

#[test]
fn local_device_id_is_stable() {
    let dir = tempfile::tempdir().unwrap();
    let a = snippets::local_device(dir.path());
    assert_eq!(a, snippets::local_device(dir.path()));
    assert_eq!(a.len(), 36);
}

// MARK: Glossar

#[test]
fn swift_glossary_roundtrip_byte_identical_and_keeps_unknown_keys() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("glossary.json");
    let bytes = fixture("swift_glossary.json");
    std::fs::write(&path, &bytes).unwrap();
    let store = GlossaryStore::new(&path);
    let g = store.load();
    assert_eq!(g.terms, vec![s("Supabase"), s("Gemma 4"), s("Ünïcode-Wort"), s("Emoji 😀 Test"), s("a/b Pfad")]);
    assert_eq!(g.aliases.get("super base").map(String::as_str), Some("Supabase"));
    // schreiben, ohne etwas zu ändern: dieselben Bytes (Schlüssel sortiert, `"k" : v`, unbekannte Schlüssel erhalten)
    assert!(store.set_alias("gemma vier", "Gemma 4"));
    assert_eq!(String::from_utf8(std::fs::read(&path).unwrap()).unwrap(), String::from_utf8(bytes).unwrap());
    // Export/Import: nur Begriffe + Aliase
    let empty = fixture("swift_glossary_empty.json");
    assert_eq!(String::from_utf8(GlossaryStore::export(&GlossaryData::default())).unwrap(), String::from_utf8(empty.clone()).unwrap());
    assert_eq!(GlossaryStore::parse(&empty), Some(GlossaryData::default()));
    assert_eq!(GlossaryStore::parse(&fixture("swift_snippets.json")), None);
}

#[test]
fn glossary_edit_rules_like_tell_macos() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("data/glossary.json");
    let store = GlossaryStore::new(&path);
    assert!(store.add_term("  Supabase \n"));
    assert!(!store.add_term("Supabase"), "doppelt");
    assert!(!store.add_term(""));
    assert!(!store.add_term(&"x".repeat(65)));
    assert!(store.set_alias("Super   Base", "Supabase"), "gehört wird klein und mit einfachen Leerzeichen gespeichert");
    assert!(!store.set_alias("gleich", "gleich"));
    assert!(store.set_alias("gemma vier", "Gemma 4"));
    let g = store.load();
    assert_eq!(g.terms, vec![s("Supabase"), s("Gemma 4")], "Ziel-Schreibweise kommt auch in die Begriffe");
    assert_eq!(g.aliases.len(), 2);
    assert!(store.remove_term("Gemma 4"));
    assert_eq!(store.load().aliases.len(), 1, "Aliase auf den Begriff gehen mit");
    assert!(!store.remove_term("Gemma 4"));
    assert!(store.remove_alias("super base"));
    assert!(!store.remove_alias("super base"));
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(std::fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
    }
}

#[test]
fn glossary_limit_and_broken_file() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("glossary.json");
    let store = GlossaryStore::new(&path);
    std::fs::write(&path, b"{kaputt").unwrap();
    assert_eq!(store.load(), GlossaryData::default(), "kaputt = leer, nie ein Fehler im Diktat");
    std::fs::remove_file(&path).unwrap();
    for i in 0..MAX_TERMS {
        assert!(store.add_term(&format!("Begriff{i}")), "{i}");
    }
    assert!(!store.add_term("einer zu viel"));
    assert_eq!(store.load().terms.len(), MAX_TERMS);
}

#[test]
fn editing_one_term_keeps_all_terms_beyond_the_ui_limit() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("glossary.json");
    let store = GlossaryStore::new(&path);
    let terms: Vec<String> = (0..550).map(|i| format!("Begriff{i}")).collect();
    std::fs::write(&path, serde_json::to_vec(&serde_json::json!({"terms": terms})).unwrap()).unwrap();
    assert_eq!(store.load().terms.len(), 550, "alle Begriffe lesen, nicht bei 500 abschneiden");
    assert!(store.remove_term("Begriff0"));
    let g = store.load();
    assert_eq!(g.terms.len(), 549, "ein gelöschter Begriff darf nicht 51 weitere mitlöschen");
    assert!(!g.terms.iter().any(|t| t == "Begriff0"));
    assert!(g.terms.iter().any(|t| t == "Begriff549"), "Begriff #550 bleibt erhalten");
    let raw: serde_json::Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    assert_eq!(raw["terms"].as_array().unwrap().len(), 549);
}

#[test]
fn learn_correction_weak_then_alias_on_second_time() {
    let dir = tempfile::tempdir().unwrap();
    let store = GlossaryStore::new(dir.path().join("glossary.json"));
    let l = store.learn_correction("das läuft auf super base", "Das läuft auf super base.", "Das läuft auf Supabase.", false);
    assert_eq!(l.iter().map(|x| x.canonical.as_str()).collect::<Vec<_>>(), vec!["Supabase"]);
    assert!(!l[0].alias_set, "schwach: Begriff sofort, Alias beim 2. Mal");
    assert_eq!(store.load().terms, vec![s("Supabase")]);
    assert!(store.load().aliases.is_empty());
    let again = store.learn_correction("das läuft auf super base", "Das läuft auf super base.", "Das läuft auf Supabase.", false);
    assert!(again[0].alias_set);
    let g = store.load();
    assert_eq!(g.aliases.get("super base").map(String::as_str), Some("Supabase"));
    assert_eq!(tell_core::postprocess::process("läuft auf super base", &g.terms, &g.aliases, &[]), "läuft auf Supabase");
    let lines = std::fs::read_to_string(store.corrections_path()).unwrap();
    assert_eq!(lines.lines().count(), 2);
    store.unlearn(&again);
    assert!(store.load().aliases.is_empty());
}

#[test]
fn strong_pairs_become_alias_immediately_and_merge_adds() {
    let dir = tempfile::tempdir().unwrap();
    let store = GlossaryStore::new(dir.path().join("glossary.json"));
    let l = store.learn(&[(s("gemma vier"), s("Gemma 4")), (s("ich"), s("Ich"))]);
    assert_eq!(l.len(), 1);
    assert!(l[0].alias_set && l[0].added_term);
    let incoming = GlossaryData { terms: vec![s("Vercel"), s("Gemma 4")], aliases: [(s("Fer Sell"), s("Vercel"))].into_iter().collect() };
    let r = store.merge(&incoming);
    assert_eq!((r.terms, r.aliases), (1, 1));
    assert!(store.merge(&incoming).terms == 0);
    assert_eq!(store.load().aliases.get("fer sell").map(String::as_str), Some("Vercel"));
}
