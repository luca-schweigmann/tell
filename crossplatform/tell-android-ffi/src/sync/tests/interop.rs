use super::*;
use tell_win::meetings::{
    Meeting, MeetingMarker, MeetingPrivacy, MeetingSegment, MeetingStore, Speaker,
};

#[test]
fn actual_desktop_peer_roundtrips_words_aliases_snippets_meetings_markers_and_deletions() {
    let vault = Vault::new();
    let mut phone = Phone::paired(&vault);
    phone.local(json!({"op":"addWord","word":"Eisvogel"}));
    assert!(GlossaryStore::at_home(phone.home()).set_alias("wald weg", "Waldweg"));
    phone.local(json!({"op":"saveSnippet","trigger":"Grußwort","text":"Guten Tag!"}));
    let id = phone.record("GenAI", false, "Planung");
    let desktop_home = tempdir().unwrap();
    let home = desktop_home.path();
    let words = GlossaryStore::at_home(home);
    let snippets = SnippetStore::at_home(home);
    let meetings = MeetingStore::new(home);
    let relay = desktop::RelayClient::new(&vault.desktop, &vault).unwrap();
    let sync = || desktop::sync_once(home, &relay).unwrap();
    assert_eq!(phone.run().unwrap()["uploaded"], 1);
    assert_eq!(sync().downloaded, 1);
    assert_eq!(words.load().aliases["wald weg"], "Waldweg");
    assert!(words.load().terms.contains(&"Eisvogel".to_string()));
    let original = snippets.active().pop().unwrap();
    assert_eq!(original.text, "Guten Tag!");
    let mut received = meetings.get_optional(&id).unwrap().unwrap();
    assert_eq!(received.title, "Planung");
    assert_eq!(received.segments[0].text, "text-Planung");
    assert_eq!(received.markers[0].text, "mark-Planung");
    assert_eq!(received.markers[0].ts_sec, 0.5);
    assert_eq!(received.duration_sec, 1.);
    assert_eq!(sync(), desktop::SyncReport::default());

    received.title = "Planung neu".into();
    meetings.save(&received).unwrap();
    let mut new = Meeting::new(MeetingPrivacy::Standard, 1234.);
    new.title = "Entwurf".into();
    new.duration_sec = 4.5;
    new.finished = true;
    new.segments
        .push(MeetingSegment::new(0.5, 4., Speaker::Du, "Ergebnis".into()));
    new.markers.push(MeetingMarker {
        ts_sec: 3.25,
        text: "Beschluss".into(),
    });
    meetings.save(&new).unwrap();
    assert!(words.remove_term("Eisvogel"));
    assert!(words.set_alias("wald weg", "WaldWeg"));
    snippets.upsert("Grußwort", "Hallo!", 1234.);
    assert_eq!(sync().uploaded, 1);
    assert_eq!(phone.run().unwrap()["uploaded"], 0);
    let m = phone.local(json!({"op":"meetingDetail","id":id}));
    assert_eq!(m["title"], "Planung neu");
    assert_eq!(m["privacy_profile"], "genai");
    let m = phone.local(json!({"op":"meetingDetail","id":new.id}));
    assert_eq!(m["privacy_profile"], "privat");
    assert_eq!(m["segments"][0]["speaker"], "Du");
    assert_eq!(m["markers"][0]["detail"], "Beschluss");
    assert_eq!(m["markers"][0]["t"], 3.25);
    assert_eq!(m["duration_sec"], 4.5);
    let lib = phone.local(json!({"op":"library"}));
    assert_eq!(lib["aliases"]["wald weg"], "WaldWeg");
    assert!(!lib["words"]
        .as_array()
        .unwrap()
        .contains(&json!("Eisvogel")));
    assert_eq!(lib["snippets"][0]["text"], "Hallo!");
    assert_eq!(lib["snippets"][0]["id"], original.id);
    assert_eq!(phone.run().unwrap(), json!({"uploaded":0,"downloaded":0}));

    phone.local(json!({"op":"meetingDelete","id":new.id}));
    phone.local(json!({"op":"removeSnippet","id":original.id}));
    assert!(GlossaryStore::at_home(phone.home()).remove_alias("wald weg"));
    assert_eq!(phone.run().unwrap()["uploaded"], 1);
    sync();
    assert!(meetings.get_optional(&new.id).unwrap().is_none());
    assert!(snippets.active().is_empty());
    assert!(words.load().aliases.is_empty());
    meetings.delete(&id).unwrap();
    assert_eq!(sync().uploaded, 1);
    assert_eq!(phone.run().unwrap()["uploaded"], 0);
    assert_eq!(
        phone.local(json!({"op":"meetingList"}))["meetings"],
        json!([])
    );
    assert!(phone
        .home()
        .join(format!("data/meetings/{id}.pcm"))
        .exists());
    assert!(phone.export().is_empty());
}

#[test]
fn swift_shaped_meeting_roundtrip_preserves_optional_speaker_meta_and_epoch_seconds() {
    let vault = Vault::new();
    let mut phone = Phone::paired(&vault);
    let meta=json!({"schemaVersion":1,"endedAt":44,"markers":[{"kind":"gap","t":2.5,"detail":"Pause"}],"doneItems":["a"]}).to_string();
    let data = json!({"id":"m","title":"Änderung","profile":"privat","started":40,"segments":[{"index":3,"start":1,"end":2,"text":"Text"}],"meta":meta});
    let mut r = record("meeting", "m", 3, Some(data.to_string().as_bytes()));
    r["profile"] = json!("privat");
    let packet = vault.packet(&bundle(vec![r]));
    phone.import(&[packet]).unwrap();
    let m = phone.local(json!({"op":"meetingDetail","id":"m"}));
    assert_eq!(m["duration_sec"], 4.);
    assert_eq!(m["markers"][0]["kind"], "gap");
    assert_eq!(m["segments"][0]["index"], 3);
    assert!(m["segments"][0].get("speaker").is_none());
    assert!(phone.export().is_empty());
    assert_eq!(
        Store::new(phone.home())
            .read("m")
            .unwrap()
            .unwrap()
            .imported_meta
            .unwrap(),
        meta
    );
}

#[test]
fn qr_reopens_after_restart_and_only_explicit_qr_can_return_the_phrase() {
    let vault = Vault::new();
    let mut first = Phone::new(&vault);
    let mut second = Phone::new(&vault);
    assert_eq!(
        first.call(json!({"op":"syncStatus"})).unwrap(),
        json!({"paired":false})
    );
    let status = first
        .call(json!({"op":"syncCreate","relay":"https://example.org/a+b"}))
        .unwrap();
    let uri = first.call(json!({"op":"syncQr"})).unwrap()["uri"]
        .as_str()
        .unwrap()
        .to_string();
    assert!(desktop::SyncPairing::from_uri(&uri).is_ok());
    let preview = second.call(json!({"op":"syncPreview","uri":uri})).unwrap();
    assert_eq!(
        preview,
        json!({"vault":status["vault"],"relay":status["relay"]})
    );
    assert!(!second.home().join("data/sync/pairing").exists());
    first.tell = Tell::open(first.home()).unwrap();
    assert_eq!(first.call(json!({"op":"syncStatus"})).unwrap(), status);
    assert_eq!(
        second.call(json!({"op":"syncPair","uri":uri})).unwrap(),
        status
    );
    assert_eq!(second.call(json!({"op":"syncCreate"})), Err("paired"));
    first.local(json!({"op":"addWord","word":"Wolke"}));
    second.import(&first.export()).unwrap();
    assert_eq!(
        second.local(json!({"op":"library"}))["words"],
        json!(["Wolke"])
    );
    assert_eq!(
        second.call(json!({"op":"syncDisconnect"})).unwrap(),
        json!({"paired":false})
    );
    assert_eq!(second.run(), Err("unpaired"));
    assert!(vault.server().urls.is_empty());
}
