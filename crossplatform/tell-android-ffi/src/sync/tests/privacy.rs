use super::*;
use crate::meetings::Profile;

fn protected(phone: &mut Phone) -> Vec<String> {
    [
        ("Lokal", false),
        ("POINT", false),
        ("Kunde", false),
        ("Privat", true),
        ("GenAI", true),
    ]
    .iter()
    .map(|(profile, only)| phone.record(profile, *only, &format!("private-{profile}")))
    .collect()
}

fn no_traces(text: &str, ids: &[String]) {
    assert!(!text.contains("private-"));
    for id in ids {
        assert!(!text.contains(id));
    }
}

fn check_blob(vault: &Vault, blob: &[u8], ids: &[String]) -> Vec<String> {
    let b = desktop::SyncEnvelope::open(blob, &vault.desktop.key).unwrap();
    no_traces(&serde_json::to_string(&b).unwrap(), ids);
    b.records
        .into_iter()
        .map(|r| {
            if let Some(data) = r.payload {
                no_traces(std::str::from_utf8(&data).unwrap(), ids);
            }
            r.key.id
        })
        .collect()
}

fn remote_meeting(id: &str, profile: &str) -> Value {
    let data = json!({"id":id,"started":5,"title":"Remote","profile":profile,"segments":[]});
    let mut r = record("meeting", id, 10, Some(data.to_string().as_bytes()));
    r["profile"] = json!(profile);
    r
}

#[test]
fn local_point_kunde_and_local_only_export_zero_bytes_even_after_deletion() {
    let vault = Vault::new();
    let mut phone = Phone::paired(&vault);
    let ids = protected(&mut phone);
    assert!(phone.export().is_empty());
    assert!(vault.server().urls.is_empty());
    assert_eq!(phone.run().unwrap()["uploaded"], 0);
    for id in &ids {
        phone.local(json!({"op":"meetingDelete","id":id}));
    }
    assert!(phone.export().is_empty());
    assert_eq!(phone.run().unwrap()["uploaded"], 0);
    let state = phone.state();
    for field in ["records", "pending", "outbox", "applying"] {
        assert_eq!(state[field], json!([]));
    }
    no_traces(&state.to_string(), &ids);
    let server = vault.server();
    assert!(server.uploads.is_empty());
    assert!(server.blobs.is_empty());
    no_traces(&server.urls.join(" "), &ids);
}

#[test]
fn mixed_batch_contains_only_whitelisted_completed_meetings_and_words_at_every_boundary() {
    let vault = Vault::new();
    let mut phone = Phone::paired(&vault);
    let mut ids = protected(&mut phone);
    let share = phone.record("Privat", false, "shared");
    let other = phone.record("GenAI", false, "other");
    let active=phone.local(json!({"op":"meetingStart","consent":"chat","privacy_profile":"privat","title":"private-incomplete"}))["id"].as_str().unwrap().to_string();
    phone.tell.append(&active, &[1450; 1000]).unwrap();
    ids.push(active.clone());
    phone.local(json!({"op":"addWord","word":"Testwort"}));
    let out = phone.export();
    assert_eq!(out.len(), 1);
    let state = phone.state();
    no_traces(&state.to_string(), &ids);
    assert_eq!(state["records"].as_array().unwrap().len(), 3);
    assert_eq!(state["outbox"], json!(out));
    let blob = STANDARD.decode(out[0]["data"].as_str().unwrap()).unwrap();
    let mut expected = vec![share, other, "testwort".to_string()];
    expected.sort();
    let mut keys = check_blob(&vault, &blob, &ids);
    keys.sort();
    assert_eq!(keys, expected);
    phone.local(json!({"op":"meetingStop","id":active}));
    assert_eq!(phone.run().unwrap()["uploaded"], 1);
    let server = vault.server();
    assert_eq!(server.uploads.len(), 1);
    assert!(server.uploads[0].1 == blob);
    no_traces(&server.urls.join(" "), &ids);
    check_blob(&vault, &server.uploads[0].1, &ids);
}

#[test]
fn a_new_privacy_lock_rebuilds_an_existing_mixed_outbox_before_upload() {
    let vault = Vault::new();
    let mut phone = Phone::paired(&vault);
    let id = phone.record("privat", false, "private-reclassified");
    phone.local(json!({"op":"addWord","word":"Kiesel"}));
    let original = phone.export();
    let store = Store::new(phone.home());
    let mut m = store.read(&id).unwrap().unwrap();
    m.privacy_profile = Profile::Point;
    m.local_only = false;
    store.save(&m).unwrap();
    assert_eq!(phone.run().unwrap()["uploaded"], 1);
    let server = vault.server();
    let (name, blob) = &server.uploads[0];
    assert_ne!(*name, original[0]["name"]);
    assert_eq!(
        check_blob(&vault, blob, std::slice::from_ref(&id)),
        ["kiesel"]
    );
    no_traces(&phone.state().to_string(), &[id]);
}

#[test]
fn protection_added_while_download_is_in_flight_blocks_the_prepared_upload() {
    let vault = Vault::new();
    let mut phone = Phone::paired(&vault);
    let id = phone.record("privat", false, "private-in-flight");
    assert_eq!(phone.export().len(), 1);
    let store = Store::new(phone.home());
    let mut m = store.read(&id).unwrap().unwrap();
    phone.device.on_request = Some(Box::new(move || {
        m.local_only = true;
        store.save(&m).unwrap();
    }));
    assert_eq!(phone.run().unwrap()["uploaded"], 0);
    assert!(vault.server().uploads.is_empty());
    no_traces(&phone.state().to_string(), &[id]);
}

#[test]
fn colliding_remote_meeting_note_or_tombstone_cannot_touch_a_protected_id() {
    let vault = Vault::new();
    let mut phone = Phone::paired(&vault);
    let ids = protected(&mut phone);
    let mut rows = vec![term("Welle", 1)];
    for id in &ids {
        let note_id = format!("{id}/n");
        let text =
            json!({"id":note_id,"title":"Test","meetingID":id,"text":"Text","profile":"privat"});
        let mut note = record(
            "meetingNote",
            &note_id,
            11,
            Some(text.to_string().as_bytes()),
        );
        note["profile"] = json!("privat");
        rows.extend([
            remote_meeting(id, "privat"),
            note,
            record("meeting", id, 12, None),
        ]);
    }
    vault.add(&vault.packet(&bundle(rows)));
    assert_eq!(phone.run().unwrap()["uploaded"], 0);
    assert_eq!(
        phone.local(json!({"op":"library"}))["words"],
        json!(["Welle"])
    );
    assert_eq!(
        phone.call(json!({"op":"syncTexts"})).unwrap()["texts"],
        json!([])
    );
    no_traces(&phone.state().to_string(), &ids);
    for id in &ids {
        let m = phone.local(json!({"op":"meetingDetail","id":id}));
        assert_eq!(m["local_only"], true);
        assert!(m["title"].as_str().unwrap().starts_with("private-"));
    }
    assert!(vault.server().uploads.is_empty());
}

#[test]
fn forged_profiles_and_disguised_local_flags_reject_the_entire_bundle() {
    let vault = Vault::new();
    let mut phone = Phone::paired(&vault);
    let mut invalid = vec![];
    for profile in ["point", "POINT", "kunde", "lokal", "local", "unknown"] {
        invalid.push(remote_meeting("m", profile));
        let mut forged = remote_meeting("m", profile);
        forged["profile"] = json!("privat");
        invalid.push(forged);
        let mut tombstone = record("meeting", "m", 8, None);
        tombstone["profile"] = json!(profile);
        invalid.push(tombstone);
    }
    let mut wrong = remote_meeting("m", "privat");
    wrong["profile"] = json!("genai");
    invalid.push(wrong);
    let mut outside = remote_meeting("m", "privat");
    outside["local_only"] = json!(true);
    invalid.push(outside);
    for (field, v) in [
        ("localOnly", json!(true)),
        ("local_only", json!(true)),
        ("privacy_profile", json!("kunde")),
        ("id", json!("other")),
        ("meta", json!(r#"{"local_only":true}"#)),
    ] {
        let mut r = remote_meeting("m", "privat");
        let mut data: Value = wire::decode(r["payload"].as_str().unwrap()).unwrap();
        data[field] = v;
        r["payload"] = json!(wire::encode(&data).unwrap());
        invalid.push(r);
    }
    let mut note = record(
        "meetingNote",
        "m/n",
        10,
        Some(br#"{"id":"m/n","title":"x","text":"x","meetingID":"other","profile":"privat"}"#),
    );
    note["profile"] = json!("privat");
    invalid.push(note);
    for bad in invalid {
        let packet = vault.packet(&bundle(vec![term("Welle", 1), bad]));
        assert!(phone.import(&[packet]).is_err());
    }
    assert_eq!(phone.local(json!({"op":"library"}))["words"], json!([]));
    assert_eq!(phone.state()["records"], json!([]));
    assert!(vault.server().urls.is_empty());
}

#[test]
fn rewriting_both_flags_or_losing_the_metadata_file_cannot_unlock_a_local_id() {
    let vault = Vault::new();
    let mut phone = Phone::paired(&vault);
    let id = phone.record("POINT", false, "private-locked");
    let file = phone.home().join(format!("data/meetings/{id}.json"));
    let mut m: Value = serde_json::from_slice(&fs::read(&file).unwrap()).unwrap();
    m["privacy_profile"] = json!("privat");
    m["local_only"] = json!(false);
    fs::write(&file, m.to_string()).unwrap();
    assert_eq!(
        phone.local(json!({"op":"meetingDetail","id":id}))["local_only"],
        true
    );
    assert!(phone.export().is_empty());
    fs::rename(&file, file.with_extension("backup")).unwrap();
    vault.add(&vault.packet(&bundle(vec![remote_meeting(&id, "privat")])));
    assert_eq!(phone.run().unwrap()["uploaded"], 0);
    assert!(!file.exists());
    no_traces(&phone.state().to_string(), &[id]);
}
