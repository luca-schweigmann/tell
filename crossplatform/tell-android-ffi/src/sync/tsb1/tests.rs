use super::*;
use serde_json::{json, Value};
use sha2::Digest;

fn vectors() -> Value {
    serde_json::from_str(include_str!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../contract/tsb1-vectors.json"
    )))
    .unwrap()
}

fn bytes<const N: usize>(s: &str) -> [u8; N] {
    assert_eq!(s.len(), 2 * N);
    std::array::from_fn(|i| u8::from_str_radix(&s[2 * i..2 * i + 2], 16).unwrap())
}

fn key(record: &Value) -> Key {
    Key(Zeroizing::new(bytes(record["root"].as_str().unwrap())))
}

#[test]
fn all_key_vectors_and_wordlist_match_the_contract() {
    let v = vectors();
    let words = include_str!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../contract/bip39-english.txt"
    ));
    assert_eq!(hex(&Sha256::digest(words)), v["bip39_wordlist_sha256"]);
    assert_eq!(
        Language::English.word_list().as_slice(),
        words.lines().collect::<Vec<_>>()
    );
    let keys = v["keys"].as_array().unwrap();
    assert_eq!(keys.len(), 5);
    for expected in keys {
        let k = key(expected);
        assert_eq!(json!(k.words()), expected["words"]);
        let phrase = k
            .words()
            .iter()
            .map(|x| &x[..x.len().min(4)])
            .collect::<Vec<_>>()
            .join(",\n")
            .to_uppercase();
        assert_eq!(
            Pairing::parse(&phrase).unwrap().key.vault_id(),
            expected["vault_id"]
        );
        assert_eq!(k.vault_id(), expected["vault_id"]);
        assert_eq!(k.token().as_str(), expected["relay_token"]);
        assert_eq!(
            hex(&Sha256::digest(k.token().as_bytes())),
            expected["relay_token_sha256"]
        );
        for (label, field) in [
            ("bundle-key", "bundle_key"),
            ("replica", "replica_key"),
            ("peer-auth", "peer_auth"),
        ] {
            assert_eq!(hex(k.derive::<32>(label).as_ref()), expected[field]);
        }
        let uri = expected["pairing_uri"].as_str().unwrap();
        let pairing = Pairing::parse(uri).unwrap();
        assert_eq!(pairing.uri(), uri);
        assert_eq!(pairing.key.0.as_ref(), k.0.as_ref());
    }
}

#[test]
fn all_blob_vectors_match_aad_padding_ciphertext_and_tag_byte_for_byte() {
    let v = vectors();
    let cases = v["blobs"].as_array().unwrap();
    assert_eq!(cases.len(), 3);
    for expected in cases {
        let k = key(expected);
        let payload = expected["payload"].as_str().unwrap().as_bytes();
        assert_eq!(payload.len() as u64, expected["payload_utf8_bytes"]);
        let blob = k
            .seal_with(
                payload,
                bytes(expected["blob_id"].as_str().unwrap()),
                bytes(expected["nonce"].as_str().unwrap()),
            )
            .unwrap();
        assert_eq!(hex(&k.aad(&blob[..20])), expected["aad"]);
        assert_eq!(
            (blob.len() - OVERHEAD) as u64,
            expected["padded_plaintext_length"]
        );
        assert_eq!(hex(&blob), expected["blob"]);
        assert_eq!(k.open(&blob).unwrap().as_slice(), payload);
        #[cfg(not(target_os = "android"))]
        {
            let desktop = tell_win::sync::SyncKey::from_root(*k.0);
            assert_eq!(
                tell_win::sync::SyncEnvelope::open_payload(&blob, &desktop).unwrap(),
                payload
            );
        }
    }
}

#[test]
fn every_bucket_edge_up_to_the_relay_limit_is_canonical() {
    let buckets = (9..16)
        .map(|p| 1 << p)
        .chain((1..=MAX_BLOB / BLOCK).map(|n| n * BLOCK));
    let mut previous = 0;
    for padded in buckets {
        if padded + OVERHEAD > MAX_BLOB {
            assert_eq!(bucket(previous - 3), Err("tooLarge"));
            break;
        }
        assert_eq!(bucket(previous.saturating_sub(3)), Ok(padded));
        assert_eq!(bucket(padded - 4), Ok(padded));
        assert!(valid_size(padded + OVERHEAD));
        assert!(!valid_size(padded + OVERHEAD - 1));
        assert!(!valid_size(padded + OVERHEAD + 1));
        previous = padded;
    }
}

#[test]
fn pairing_and_nested_relay_roundtrip_without_leaking_credentials() {
    for relay in [
        None,
        Some("https://example.org/a+b/c%20d&x=y"),
        Some("https://example.org:8443/path"),
    ] {
        let original = Pairing::create(relay).unwrap();
        let restored = Pairing::parse(&original.uri()).unwrap();
        assert_eq!(restored.key.vault_id(), original.key.vault_id());
        assert_eq!(restored.relay(), relay.unwrap_or(DEFAULT_RELAY));
        #[cfg(not(target_os = "android"))]
        {
            let desktop = tell_win::sync::SyncPairing::from_uri(&original.uri()).unwrap();
            assert_eq!(desktop.uri(), original.uri());
            assert_eq!(desktop.key.vault_id(), original.key.vault_id());
        }
    }
    let valid = Pairing::create(None).unwrap().uri();
    for suffix in [
        "?relay=http://example.org",
        "?relay=https://a:b@example.org",
        "?relay=https://example.org?a",
        "?relay=https://example.org&relay=https://test.example",
        "?x=y",
        "#bad",
        "/more",
    ] {
        assert!(Pairing::parse(&(valid.clone() + suffix)).is_err());
    }
    for bad in [
        "tell-sync://v2/",
        "other://v1/",
        "tell-sync://user@v1/",
        "tell-sync://v1:80/",
    ] {
        assert!(Pairing::parse(&valid.replace("tell-sync://v1/", bad)).is_err());
    }
    assert!(matches!(
        Pairing::parse(&["abandon"; 12].join("-")),
        Err("checksum")
    ));
    assert!(Pairing::parse(&["aba"; 12].join(" ")).is_err());
}

#[test]
fn padding_boundaries_random_payloads_and_wrong_vault() {
    let first = Pairing::create(None).unwrap().key;
    let second = Pairing::create(None).unwrap().key;
    for (n, padded) in [
        (0, 512),
        (508, 512),
        (509, 1024),
        (1020, 1024),
        (1021, 2048),
        (65532, 65536),
        (65533, 131072),
        (131068, 131072),
        (131069, 196608),
    ] {
        let mut data = vec![0; n];
        getrandom::fill(&mut data).unwrap();
        let blob = first.seal(&data).unwrap();
        assert_eq!(blob.len(), OVERHEAD + padded);
        assert_eq!(first.open(&blob).unwrap().as_slice(), data);
        assert!(second.open(&blob).is_err());
        let again = first.seal(&data).unwrap();
        assert_ne!(&blob[4..20], &again[4..20]);
        assert_ne!(&blob[20..32], &again[20..32]);
    }
    let mut blob = first.seal(b"one").unwrap();
    for at in [0, 4, 20, 32, blob.len() - 1] {
        blob[at] ^= 1;
        assert!(first.open(&blob).is_err());
        blob[at] ^= 1;
    }
    assert!(first.open(&blob[..blob.len() - 1]).is_err());
    assert!(valid_size(bucket(MAX_PAYLOAD).unwrap() + OVERHEAD));
    assert_eq!(bucket(MAX_PAYLOAD + 1), Err("tooLarge"));
    assert!(!valid_size(MAX_BLOB + 1));
    assert!(valid_name(&blob_name().unwrap()));
}

#[test]
fn authenticated_but_noncanonical_padding_is_rejected() {
    let key = Pairing::create(None).unwrap().key;
    for (bucket, len, last) in [
        (512, 0u32, 1u8),
        (512, 509, 0),
        (1024, 16, 0),
        (512, u32::MAX, 0),
    ] {
        let mut plain = vec![0; bucket];
        plain[..4].copy_from_slice(&len.to_be_bytes());
        plain[bucket - 1] = last;
        let mut blob = b"TSB1".to_vec();
        blob.extend(random::<16>().unwrap());
        let aad = key.aad(&blob);
        let nonce = random::<12>().unwrap();
        blob.extend(nonce);
        blob.extend(
            key.cipher("bundle-key")
                .encrypt(
                    &nonce.into(),
                    Payload {
                        msg: &plain,
                        aad: &aad,
                    },
                )
                .unwrap(),
        );
        assert!(matches!(key.open(&blob), Err("envelope")));
    }
}

#[test]
fn replica_key_and_envelope_key_are_separate() {
    let key = Pairing::create(None).unwrap().key;
    let sealed = key.seal_replica(b"private state").unwrap();
    assert_eq!(
        key.open_replica(&sealed).unwrap().as_slice(),
        b"private state"
    );
    assert!(key.open(&sealed).is_err());
    assert!(key
        .open_replica(&key.seal(b"private state").unwrap())
        .is_err());
    assert!(Pairing::create(None)
        .unwrap()
        .key
        .open_replica(&sealed)
        .is_err());
}
