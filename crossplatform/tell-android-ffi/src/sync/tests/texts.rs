use super::*;

fn entry(kind: &str, id: &str, text: &str, version: u64) -> Value {
    let mut payload = json!({"id":id,"title":"Test","text":text});
    if kind == "meetingNote" {
        payload["meetingID"] = json!(id.split_once('/').unwrap().0);
        payload["profile"] = json!("privat");
    }
    let mut r = record(kind, id, version, Some(payload.to_string().as_bytes()));
    if kind == "meetingNote" {
        r["profile"] = json!("privat");
    }
    r
}

fn text(phone: &mut Phone) -> String {
    phone.call(json!({"op":"syncTexts"})).unwrap()["texts"][0]["text"]
        .as_str()
        .unwrap()
        .to_string()
}

#[test]
fn parallel_swift_note_and_document_edits_converge_and_accept_tombstones() {
    for (kind, id) in [("meetingNote", "m/n"), ("document", "d")] {
        let vault = Vault::new();
        let mut a = Phone::paired(&vault);
        let mut b = Phone::paired(&vault);
        let first = vault.packet(&bundle(vec![entry(kind, id, "A\n\nB", 3)]));
        let key = json!({"kind":kind,"id":id});
        for (p, value) in [(&mut a, "A1\n\nB"), (&mut b, "A\n\nB1")] {
            p.import(std::slice::from_ref(&first)).unwrap();
            p.call(json!({"op":"syncEditText","key":key,"text":value}))
                .unwrap();
        }
        let left = a.export();
        let right = b.export();
        a.import(&right).unwrap();
        b.import(&left).unwrap();
        assert_eq!(text(&mut a), "A1\n\nB1");
        assert_eq!(text(&mut a), text(&mut b));
        assert_eq!(a.state()["records"], b.state()["records"]);
        let merged = a.export();
        let bytes = STANDARD
            .decode(merged[0]["data"].as_str().unwrap())
            .unwrap();
        let wire = desktop::SyncEnvelope::open(&bytes, &vault.desktop.key).unwrap();
        assert_eq!(wire.records[0].version.counter, 5);
        assert!(wire.records[0].version.device.starts_with("merge:"));
        assert_eq!(wire.records[0].extensions["base"]["text"], "A\n\nB");
        b.import(&merged).unwrap();
        b.import(&left).unwrap();
        assert_eq!(text(&mut b), "A1\n\nB1");
        a.call(json!({"op":"syncDeleteText","key":key})).unwrap();
        b.import(&a.export()).unwrap();
        assert_eq!(
            b.call(json!({"op":"syncTexts"})).unwrap()["texts"],
            json!([])
        );
        assert!(b.export().is_empty());
    }
}

#[test]
fn own_revisions_keep_last_foreign_base_and_bounded_ancestry() {
    let vault = Vault::new();
    let mut phone = Phone::paired(&vault);
    let initial = vault.packet(&bundle(vec![entry("document", "d", "Start", 1)]));
    phone.import(&[initial]).unwrap();
    for i in 0..24 {
        phone.call(json!({"op":"syncEditText","key":{"kind":"document","id":"d"},"text":format!("edit {i}")})).unwrap();
    }
    let r = &phone.state()["records"][0];
    assert_eq!(r["version"]["counter"], 25);
    assert_eq!(r["base"]["text"], "Start");
    assert_eq!(r["ancestry"].as_array().unwrap().len(), 16);
    assert_eq!(r["ancestry"][0]["counter"], 9);
    assert_eq!(r["ancestry"][15]["counter"], 24);
}

#[test]
fn lww_uses_counter_then_device_independent_of_wall_clock_or_arrival_order() {
    let vault = Vault::new();
    let mut a = term("Echo", 4);
    let mut b = term("ECHO", 4);
    a["version"]["device"] = json!("A");
    b["version"]["device"] = json!("B");
    a["at"] = json!(9999);
    b["at"] = json!(1);
    let low = vault.packet(&bundle(vec![a]));
    let high = vault.packet(&bundle(vec![b]));
    for packets in [[low.clone(), high.clone()], [high, low]] {
        let mut p = Phone::paired(&vault);
        p.import(&packets).unwrap();
        p.import(&packets).unwrap();
        assert_eq!(p.local(json!({"op":"library"}))["words"], json!(["ECHO"]));
        assert!(p.export().is_empty());
        let bad = vault.packet(&bundle(vec![term("Test", u64::MAX - 1)]));
        assert!(p.import(&[bad]).is_err());
        assert_eq!(p.state()["clock"], 4);
    }
}
