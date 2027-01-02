use super::*;

#[test]
fn lost_upload_ack_retries_identical_name_and_ciphertext_then_drains_once() {
    let vault = Vault::new();
    let mut phone = Phone::paired(&vault);
    phone.local(json!({"op":"addWord","word":"Wolke"}));
    vault.server().lose_reply = true;
    assert_eq!(phone.run(), Err("network"));
    assert_eq!(phone.state()["outbox"].as_array().unwrap().len(), 1);
    phone.tell = Tell::open(phone.home()).unwrap();
    assert_eq!(phone.run().unwrap(), json!({"uploaded":1,"downloaded":1}));
    assert_eq!(phone.run().unwrap(), json!({"uploaded":0,"downloaded":0}));
    let server = vault.server();
    assert_eq!(server.blobs.len(), 1);
    assert_eq!(server.uploads.len(), 2);
    assert!(server.uploads[0] == server.uploads[1]);
    assert!(server.urls.last().unwrap().ends_with("?after=1&limit=500"));
    assert_eq!(phone.state()["pending"], json!([]));
}

#[test]
fn malformed_pages_stop_the_cursor_but_bad_ciphertext_waits_for_repair() {
    let vault = Vault::new();
    let mut phone = Phone::paired(&vault);
    let name = tsb1::blob_name().unwrap();
    for page in [
        json!({"items":[],"next":"0","more":true}),
        json!({"items":[],"next":"1","more":false}),
        json!({"items":[],"next":"+0","more":false}),
        json!({"items":[{"name":"../unknown","size":560,"seq":"1"}],"next":"1","more":false}),
        json!({"items":[{"name":name,"size":560,"seq":"0"}],"next":"0","more":false}),
        json!({"items":[{"name":name,"size":tsb1::MAX_BLOB + 1,"seq":"1"}],"next":"1","more":false}),
        json!({"items":[{"name":name,"size":560,"seq":"1"},{"name":name,"size":560,"seq":"2"}],"next":"2","more":false}),
    ] {
        vault.server().page = Some(page);
        assert_eq!(phone.run(), Err("relay"));
    }
    vault.server().page = None;
    vault.add(&vault.packet(&bundle(vec![term("Eins", 1)])));
    vault.add(&vault.packet(&bundle(vec![term("Zwei", 2)])));
    vault.server().blobs[1].1[36] ^= 1;
    assert_eq!(phone.run().unwrap()["downloaded"], 1);
    assert_eq!(phone.state()["cursor"], 2);
    assert_eq!(
        phone.state()["quarantine"],
        json!([vault.server().blobs[1].0])
    );
    assert_eq!(
        phone.local(json!({"op":"library"}))["words"],
        json!(["Eins"])
    );
    assert_eq!(phone.call(json!({"op":"syncRotate"})), Err("quarantined"));
    vault.server().blobs[1].1[36] ^= 1;
    assert_eq!(phone.run().unwrap()["downloaded"], 1);
    assert_eq!(phone.state()["quarantine"], json!([]));
    assert_eq!(phone.state()["cursor"], 2);
    assert_eq!(
        phone.local(json!({"op":"library"}))["words"],
        json!(["Eins", "Zwei"])
    );
    for (status, code) in [
        (301, "relay"),
        (401, "authorization"),
        (403, "authorization"),
        (409, "conflict"),
        (413, "tooLarge"),
        (429, "rateLimit"),
        (507, "quota"),
    ] {
        vault.server().status = Some(status);
        assert_eq!(phone.run(), Err(code));
        assert_eq!(phone.state()["cursor"], 2);
    }
}

#[test]
fn unavailable_keystore_damaged_replica_and_corrupt_local_files_fail_closed() {
    let vault = Vault::new();
    let mut phone = Phone::new(&vault);
    phone.device.refuse_keys = true;
    assert_eq!(phone.call(json!({"op":"syncCreate"})), Err("keystore"));
    assert!(!phone.home().join("data/sync/pairing").exists());
    phone.device.refuse_keys = false;
    phone
        .call(json!({"op":"syncPair","uri":vault.pair.uri()}))
        .unwrap();
    phone.device.refuse_keys = true;
    assert_eq!(phone.run(), Err("keystore"));
    phone.device.refuse_keys = false;
    phone.local(json!({"op":"addWord","word":"Testwort"}));
    phone.export();
    let mut data = fs::read(phone.replica_path()).unwrap();
    let wrapped = fs::read(phone.home().join("data/sync/pairing")).unwrap();
    for bytes in [&data, &wrapped] {
        let text = String::from_utf8_lossy(bytes);
        for secret in [
            "Testwort",
            "testwort",
            "tell-sync://",
            &vault.pair.uri(),
            &vault.desktop.key.relay_token(),
        ] {
            assert!(!text.contains(secret));
        }
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        for path in [phone.replica_path(), phone.home().join("data/sync/pairing")] {
            assert_eq!(
                fs::metadata(path).unwrap().permissions().mode() & 0o777,
                0o600
            );
        }
    }
    data[8] ^= 1;
    fs::write(phone.replica_path(), &data).unwrap();
    assert_eq!(phone.run(), Err("replica"));
    assert!(fs::read(phone.replica_path()).unwrap() == data);
    data[8] ^= 1;
    fs::write(phone.replica_path(), &data).unwrap();
    let path = phone.home().join("data/glossary.json");
    fs::write(&path, b"{").unwrap();
    assert_eq!(phone.run(), Err("storage"));
    assert!(fs::read(phone.replica_path()).unwrap() == data);
    assert_eq!(fs::read(path).unwrap(), b"{");
    assert!(vault.server().urls.is_empty());
}

#[test]
fn journal_replay_respects_mid_apply_edits_and_preserves_unrelated_local_data() {
    let vault = Vault::new();
    let mut phone = Phone::paired(&vault);
    phone
        .import(&[vault.packet(&bundle(vec![term("Eins", 1), term("Zwei", 2)]))])
        .unwrap();
    let mut checkpoint = phone.state();
    checkpoint["applying"] = json!([
        {"key":{"kind":"glossaryTerm","id":"eins"},"digest":null},
        {"key":{"kind":"glossaryTerm","id":"zwei"},"digest":null}
    ]);
    phone.save_state(&checkpoint);
    let path = phone.home().join("data/glossary.json");
    let changed = json!({"terms":["EINS"],"pending":{"local":2},"custom":"keep"});
    fs::write(&path, changed.to_string()).unwrap();
    let out = phone.export();
    assert_eq!(out.len(), 1);
    let state = phone.state();
    assert_eq!(state["applying"], json!([]));
    assert_eq!(
        state["pending"],
        json!([{"kind":"glossaryTerm","id":"eins"}])
    );
    let glossary: Value = serde_json::from_slice(&fs::read(path).unwrap()).unwrap();
    assert_eq!(glossary["terms"], json!(["EINS", "Zwei"]));
    assert_eq!(glossary["pending"], changed["pending"]);
    assert_eq!(glossary["custom"], "keep");
    assert_eq!(phone.export(), out);
}

#[test]
fn slow_network_never_holds_the_library_lock_and_a_concurrent_local_edit_survives() {
    let vault = Vault::new();
    let mut phone = Phone::paired(&vault);
    vault.add(&vault.packet(&bundle(vec![term("Welle", 20)])));
    let home = phone.home().to_owned();
    phone.device.on_request = Some(Box::new(move || {
        let mut writer = Tell::open(&home).unwrap();
        writer
            .request(
                crate::Request::AddWord {
                    word: "WELLE".into(),
                },
                |_| panic!(),
            )
            .unwrap();
        let lock = crate::lock_file(&home.join("data/sync/session.lock")).unwrap();
        assert!(lock.try_lock().is_err());
    }));
    assert_eq!(phone.run().unwrap()["uploaded"], 1);
    assert_eq!(
        phone.local(json!({"op":"library"}))["words"],
        json!(["WELLE"])
    );
    let state = phone.state();
    assert_eq!(state["records"][0]["version"]["counter"], 21);
    assert_eq!(phone.run().unwrap()["uploaded"], 0);
}

#[test]
fn complete_snapshot_supersedes_covered_batches_but_missing_parts_do_not() {
    for complete in [true, false] {
        let vault = Vault::new();
        let mut phone = Phone::paired(&vault);
        let old = vault.packet(&bundle(vec![term("Alt", 1)]));
        let part = vault.packet(&bundle(vec![term("Teil", 2)]));
        let mut head = bundle(vec![term("Neu", 3)]);
        head["snapshot"] = json!({"covers":[old["name"]],"parts":[part["name"]]});
        vault.add(&old);
        if complete {
            vault.add(&part);
        }
        vault.add(&vault.packet(&head));
        assert_eq!(phone.run().unwrap()["uploaded"], 0);
        let mut words = GlossaryStore::at_home(phone.home()).load().terms;
        words.sort();
        if complete {
            assert_eq!(words, ["Neu", "Teil"]);
        } else {
            assert_eq!(words, ["Alt", "Neu"]);
        }
        assert_eq!(phone.run().unwrap()["downloaded"], 0);
    }
}

#[test]
fn long_offline_rebase_keeps_pending_edits_but_drops_compacted_values() {
    let vault = Vault::new();
    let mut phone = Phone::paired(&vault);
    vault.add(&vault.packet(&bundle(vec![term("Alt", 1)])));
    phone.run().unwrap();
    let mut state = phone.state();
    state["last_received"] = json!(crate::now() - 181. * 86400.);
    phone.save_state(&state);
    phone.local(json!({"op":"addWord","word":"Lokalwort"}));
    vault.server().blobs.clear();
    vault.add(&vault.packet(&bundle(vec![term("Neu", 5)])));
    assert_eq!(phone.run().unwrap()["uploaded"], 1);
    let mut words = GlossaryStore::at_home(phone.home()).load().terms;
    words.sort();
    assert_eq!(words, ["Lokalwort", "Neu"]);
    assert!(vault
        .server()
        .urls
        .iter()
        .rev()
        .nth(2)
        .unwrap()
        .contains("?after=0&"));
    let mut deleted = record("glossaryTerm", "neu", 8, None);
    deleted["at"] = json!(crate::now() - 181. * 86400.);
    vault.add(&vault.packet(&bundle(vec![deleted])));
    phone.run().unwrap();
    assert_eq!(
        phone.local(json!({"op":"library"}))["words"],
        json!(["Lokalwort"])
    );
    assert!(!phone.state()["records"]
        .as_array()
        .unwrap()
        .iter()
        .any(|r| r["key"]["id"] == "neu"));
}

#[test]
fn missing_glossary_fields_cannot_delete_all_terms_or_aliases() {
    let vault = Vault::new();
    let mut phone = Phone::paired(&vault);
    let glossary = GlossaryStore::at_home(phone.home());
    assert!(glossary.set_alias("wellen gang", "Wellengang"));
    let original = fs::read(glossary.path()).unwrap();
    let out = phone.export();
    for field in ["terms", "aliases"] {
        let mut partial: Value = serde_json::from_slice(&original).unwrap();
        partial.as_object_mut().unwrap().remove(field);
        fs::write(glossary.path(), partial.to_string()).unwrap();
        assert_eq!(phone.run(), Err("storage"));
        assert!(vault.server().urls.is_empty());
        fs::write(glossary.path(), &original).unwrap();
        assert_eq!(phone.export(), out);
    }
    assert!(glossary.remove_term("Wellengang"));
    let deletion = phone.export();
    let bytes = STANDARD
        .decode(deletion[0]["data"].as_str().unwrap())
        .unwrap();
    let b = desktop::SyncEnvelope::open(&bytes, &vault.desktop.key).unwrap();
    assert_eq!(b.records.len(), 2);
    assert!(b.records.iter().all(|r| r.payload.is_none()));
}

#[test]
fn missing_files_are_not_tombstones_and_are_never_uploaded_as_deletions() {
    let vault = Vault::new();
    let mut phone = Phone::paired(&vault);
    phone.local(json!({"op":"addWord","word":"Testwort"}));
    phone.local(json!({"op":"saveSnippet","trigger":"Grußwort","text":"Hallo"}));
    let id = phone.record("privat", false, "Test");
    let expected = phone.export();
    for file in [
        "glossary.json".to_owned(),
        "snippets.json".to_owned(),
        format!("meetings/{id}.json"),
    ] {
        let path = phone.home().join("data").join(file);
        let held = path.with_extension("backup");
        fs::rename(&path, &held).unwrap();
        assert_eq!(phone.run(), Err("storage"));
        assert!(vault.server().urls.is_empty());
        fs::rename(&held, &path).unwrap();
        assert_eq!(phone.export(), expected);
    }
}

#[test]
fn unreadable_metadata_cannot_poison_a_future_apply_journal() {
    let vault = Vault::new();
    let mut phone = Phone::paired(&vault);
    let meta = json!({"markers":[{"kind":"highlight","t":"bad","detail":"Test"}]});
    let meeting = json!({"id":"m","title":"Test","started":1,"profile":"privat","segments":[],"meta":meta.to_string()});
    let mut r = record("meeting", "m", 3, Some(meeting.to_string().as_bytes()));
    r["profile"] = json!("privat");
    vault.add(&vault.packet(&bundle(vec![r])));
    assert_eq!(phone.run().unwrap()["downloaded"], 0);
    assert_eq!(phone.state()["cursor"], 1);
    assert_eq!(
        phone.state()["quarantine"],
        json!([vault.server().blobs[0].0])
    );
    assert_eq!(phone.state()["applying"], json!([]));
    vault.add(&vault.packet(&bundle(vec![term("Testwort", 4)])));
    assert_eq!(phone.run().unwrap()["downloaded"], 1);
    assert_eq!(
        phone.local(json!({"op":"library"}))["words"],
        json!(["Testwort"])
    );
}

#[test]
fn desktop_quarantine_survives_restart_and_retries_only_the_gap() {
    quarantine_rounds(true);
}

#[test]
fn android_quarantine_survives_restart_and_retries_only_the_gap() {
    quarantine_rounds(false);
}

fn quarantine_rounds(desktop_peer: bool) {
    let vault = Vault::new();
    let mut phone = Phone::paired(&vault);
    let pc = tempdir().unwrap();
    let home = if desktop_peer {
        pc.path()
    } else {
        phone.home()
    }
    .to_owned();
    let words = GlossaryStore::at_home(&home);
    let relay = desktop::RelayClient::new(&vault.desktop, &vault).unwrap();
    let mut run = || {
        if desktop_peer {
            desktop::sync_once(&home, &relay)
                .map(|r| (r.downloaded, r.quarantined))
                .map_err(|_| ())
        } else {
            phone.tell = Tell::open(&home).unwrap();
            phone
                .run()
                .map(|r| {
                    (
                        r["downloaded"].as_u64().unwrap() as usize,
                        r["quarantined"].as_u64().unwrap_or_default() as usize,
                    )
                })
                .map_err(|_| ())
        }
    };
    for (i, word) in ["Eins", "Zwei", "Drei"].iter().enumerate() {
        vault.add(&vault.packet(&bundle(vec![term(word, i as u64 + 1)])));
    }
    vault.server().blobs[1].1[36] ^= 1;
    let gap = vault.server().blobs[1].0.clone();
    vault.server().get_status = Some(503);
    assert_eq!(run(), Err(()));
    assert!(words.load().terms.is_empty());
    vault.server().get_status = None;
    assert_eq!(
        run(),
        Ok((2, 1)),
        "the third packet must pass the damaged second one"
    );
    let mut terms = words.load().terms;
    terms.sort();
    assert_eq!(terms, ["Drei", "Eins"]);
    vault.server().urls.clear();
    assert_eq!(run(), Ok((0, 1)));
    {
        let server = vault.server();
        assert_eq!(server.urls.len(), 2);
        assert!(server.urls[0].ends_with("?after=3&limit=500"));
        assert!(server.urls[1].ends_with(&gap));
    }
    vault.server().get_status = Some(503);
    assert_eq!(run(), Ok((0, 1)));
    vault.server().get_status = None;
    vault.server().blobs[1].1[36] ^= 1;
    assert_eq!(run(), Ok((1, 0)));
    let mut terms = words.load().terms;
    terms.sort();
    assert_eq!(terms, ["Drei", "Eins", "Zwei"]);
    vault.server().urls.clear();
    assert_eq!(run(), Ok((0, 0)));
    assert_eq!(vault.server().urls.len(), 1);
}

#[test]
fn truncated_snapshot_part_cannot_supersede_a_readable_batch() {
    let vault = Vault::new();
    let mut phone = Phone::paired(&vault);
    let old = vault.packet(&bundle(vec![term("Alt", 1)]));
    let part = vault.packet(&bundle(vec![term("Teil", 2)]));
    let mut head = bundle(vec![term("Neu", 3)]);
    head["snapshot"] = json!({"covers":[old["name"]],"parts":[part["name"]]});
    vault.add(&old);
    vault.add(&part);
    vault.server().blobs[1].1.resize(561, 0);
    vault.add(&vault.packet(&head));
    assert_eq!(
        phone.run().unwrap(),
        json!({"uploaded":0,"downloaded":2,"quarantined":1})
    );
    assert_eq!(phone.state()["cursor"], 3);
    let mut words = GlossaryStore::at_home(phone.home()).load().terms;
    words.sort();
    assert_eq!(words, ["Alt", "Neu"]);
    assert_eq!(
        phone.call(json!({"op":"syncStatus"})).unwrap()["last"]["quarantined"],
        1
    );
    vault.server().get_status = Some(404);
    assert_eq!(phone.run().unwrap(), json!({"uploaded":0,"downloaded":0}));
    assert_eq!(phone.state()["quarantine"], json!([]));
}

#[test]
fn desktop_rejects_invalid_meeting_times_before_saving_any_part_of_the_batch() {
    let vault = Vault::new();
    let pc = tempdir().unwrap();
    let relay = desktop::RelayClient::new(&vault.desktop, &vault).unwrap();
    let meta = json!({"markers":[{"kind":"highlight","t":-1,"detail":"Test"}]});
    let meeting = json!({"id":"m","title":"Test","started":1,"profile":"privat","segments":[],"meta":meta.to_string()});
    let mut invalid = record("meeting", "m", 2, Some(meeting.to_string().as_bytes()));
    invalid["profile"] = json!("privat");
    vault.add(&vault.packet(&bundle(vec![term("Unvollständig", 1), invalid])));
    vault.add(&vault.packet(&bundle(vec![term("Gültig", 3)])));
    for count in [1, 0] {
        let report = desktop::sync_once(pc.path(), &relay).unwrap();
        assert_eq!((report.downloaded, report.quarantined), (count, 1));
        assert_eq!(GlossaryStore::at_home(pc.path()).load().terms, ["Gültig"]);
    }
}
