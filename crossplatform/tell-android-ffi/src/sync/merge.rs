use super::{
    diff3,
    tsb1::hex,
    wire::{decode, encode, Base, Record, Version, WireText},
};
use crate::Result;
use sha2::{Digest, Sha256};

const ANCESTRY_CAP: usize = 16;

fn label(v: &Version) -> &str {
    if v.device.starts_with("merge:") {
        "Zusammenführung"
    } else {
        v.device
            .split('#')
            .find(|s| !s.is_empty())
            .unwrap_or(&v.device)
    }
}

fn knows(r: &Record, v: &Version) -> bool {
    r.version == *v || r.ancestry.contains(v) || r.base.as_ref().is_some_and(|b| b.version == *v)
}

fn common_base<'a>(lo: &'a Record, hi: &'a Record) -> Option<&'a Base> {
    match (lo.base.as_ref(), hi.base.as_ref()) {
        (Some(a), Some(b)) if a.version == b.version => Some(if a.text <= b.text { a } else { b }),
        (Some(a), Some(b)) => {
            let newest = a.version > b.version;
            Some(match (knows(hi, &a.version), knows(lo, &b.version)) {
                (true, true) => {
                    if newest {
                        a
                    } else {
                        b
                    }
                }
                (true, false) => a,
                (false, true) => b,
                (false, false) => {
                    if newest {
                        b
                    } else {
                        a
                    }
                }
            })
        }
        (a, b) => a.or(b),
    }
}

pub(super) fn ancestors(parents: &[&Record]) -> Vec<Version> {
    let mut versions: Vec<_> = parents
        .iter()
        .flat_map(|r| r.ancestry.iter().chain([&r.version]))
        .cloned()
        .collect();
    versions.sort();
    versions.dedup();
    versions.drain(..versions.len().saturating_sub(ANCESTRY_CAP));
    versions
}

fn text_merge(lo: &Record, hi: &Record) -> Result<Option<Record>> {
    let (Some(a), Some(b), Some(base)) = (&lo.payload, &hi.payload, common_base(lo, hi)) else {
        return Ok(None);
    };
    let left: WireText = decode(a)?;
    let mut right: WireText = decode(b)?;
    let reverted = [lo, hi].map(|r| r.version != base.version && knows(r, &base.version));
    right.text = diff3::merge(
        &base.text,
        &left.text,
        &right.text,
        [label(&lo.version), label(&hi.version)],
        reverted,
    )?
    .0;
    let input = format!(
        "{}@{}|{}@{}",
        lo.version.counter, lo.version.device, hi.version.counter, hi.version.device
    );
    let tag = format!("merge:{}", hex(&Sha256::digest(input)[..6]));
    let mut merged = Record {
        key: hi.key.clone(),
        version: Version {
            counter: hi.version.counter + 1,
            device: tag.clone(),
        },
        op: tag,
        payload: Some(encode(&right)?),
        profile: hi.profile,
        at: Some(lo.at.unwrap_or(0.).max(hi.at.unwrap_or(0.))),
        base: Some(base.clone()),
        ancestry: ancestors(&[lo, hi]),
    };
    merged.validate()?;
    Ok(Some(merged))
}

// None keeps the local value. A descendant always wins over a fresh diff3.
pub(super) fn resolve(current: &Record, incoming: Record) -> Result<Option<Record>> {
    if current.version == incoming.version || current.ancestry.contains(&incoming.version) {
        return Ok(None);
    }
    if current.key.kind.merges_text() {
        if incoming.ancestry.contains(&current.version) {
            return Ok(Some(incoming));
        }
        let (lo, hi) = if current.version < incoming.version {
            (current, &incoming)
        } else {
            (&incoming, current)
        };
        if let Some(merged) = text_merge(lo, hi)? {
            return Ok(Some(merged));
        }
    }
    Ok((incoming.version > current.version).then_some(incoming))
}

#[cfg(test)]
mod tests {
    use super::super::wire::{sorted_json, Kind, RecordKey};
    use super::*;
    fn doc(device: &str, counter: u64, text: &str) -> Record {
        let t = WireText {
            id: "d".into(),
            meeting_id: None,
            title: "Test".into(),
            text: text.into(),
            profile: None,
        };
        let base = Base {
            version: Version {
                counter: 1,
                device: "old".into(),
            },
            text: "A\n\nB".into(),
        };
        Record {
            key: RecordKey::new(Kind::Document, "d"),
            version: Version {
                counter,
                device: device.into(),
            },
            payload: Some(encode(&t).unwrap()),
            profile: None,
            op: format!("{device}:{counter}"),
            at: None,
            ancestry: vec![base.version.clone()],
            base: Some(base),
        }
    }

    #[test]
    fn concurrent_edits_converge_in_both_orders_and_parent_replays_are_noops() {
        let a = doc("Mac#1", 2, "changed\n\nB");
        let b = doc("iPhone#2", 2, "A\n\nother");
        let ab = resolve(&a, b.clone()).unwrap().unwrap();
        let ba = resolve(&b, a.clone()).unwrap().unwrap();
        assert_eq!(sorted_json(&ab).unwrap(), sorted_json(&ba).unwrap());
        assert_eq!(ab.version.counter, 3);
        assert_eq!(ab.version.device, "merge:2470fd2c77c9");
        assert_eq!(ab.op, ab.version.device);
        assert_eq!(
            decode::<WireText>(ab.payload.as_deref().unwrap())
                .unwrap()
                .text,
            "changed\n\nother"
        );
        assert!(resolve(&a, ab.clone()).unwrap().unwrap().version == ab.version);
        assert!(resolve(&ab, a).unwrap().is_none());
        assert!(resolve(&ab, b).unwrap().is_none());
    }
    #[test]
    fn failed_merge_never_overflows_the_lamport_clock() {
        let first = doc("a", 2, "a");
        let last = doc("b", u64::MAX - 2, "b");
        assert!(resolve(&first, last).is_err());
    }
    #[test]
    fn deletion_and_no_base_follow_lww_but_known_revert_is_a_conflict() {
        let a = doc("one#1", 2, "A\n\nB");
        let mut b = doc("two#2", 3, "B");
        let r = resolve(&a, b.clone()).unwrap().unwrap();
        let t: WireText = decode(r.payload.as_deref().unwrap()).unwrap();
        assert!(t.text.contains("[Konflikt: Version one]"));
        assert!(t.text.contains("[Konflikt: Version two]"));
        let mut a = a;
        a.base = None;
        b.base = None;
        assert!(resolve(&b, a.clone()).unwrap().is_none());
        b.payload = None;
        assert!(resolve(&a, b).unwrap().unwrap().payload.is_none());
    }

    /// `contract/sync-merge-vectors.json`, shared with Swift (`SyncMergeContractTests`) and the desktop.
    /// Every record enters through `Bundle::open`, as it does on the device.
    #[test]
    fn shared_merge_contract() {
        use super::super::{tsb1, wire::Bundle};
        use base64::{engine::general_purpose::STANDARD, Engine};
        use serde_json::{json, Value};

        fn wire(record: &Value) -> Value {
            let mut r = record.clone();
            match r["payload"].take() {
                Value::Null => drop(r.as_object_mut().unwrap().remove("payload")),
                Value::String(s) => r["payload"] = STANDARD.encode(s).into(),
                object => r["payload"] = STANDARD.encode(object.to_string()).into(),
            }
            r
        }
        // Peers may order fields and escape slashes differently, so compare payloads as values.
        fn readable(r: &Record) -> Value {
            let mut v = serde_json::to_value(r).unwrap();
            if let Some(data) = &r.payload {
                let bytes = STANDARD.decode(data).unwrap();
                v["payload"] = serde_json::from_slice(&bytes)
                    .unwrap_or_else(|_| String::from_utf8(bytes).unwrap().into());
            }
            v
        }

        let v: Value =
            serde_json::from_str(include_str!("../../../../contract/sync-merge-vectors.json"))
                .unwrap();
        assert_eq!(v["format"], "tell-sync-merge-vectors");
        assert_eq!(v["version"], 1);
        let key = tsb1::Pairing::create(None).unwrap().key;
        let open = |record: &Value| {
            let bundle = json!({"id": "b", "device": "peer", "records": [wire(record)]});
            let blob = key.seal(bundle.to_string().as_bytes()).unwrap();
            Bundle::open(&key, &blob).map(|mut b| b.records.remove(0))
        };
        let cases = v["cases"].as_array().unwrap();
        assert!(!cases.is_empty());
        for case in cases {
            let expected = match &case["expected"] {
                Value::Null => None,
                r => Some(readable(&open(r).unwrap_or_else(|e| panic!("{}: {e}", case["name"])))),
            };
            for order in case["orders"].as_array().unwrap() {
                let mut state: Option<Record> = None;
                for i in order.as_array().unwrap() {
                    let Ok(incoming) = open(&case["records"][i.as_u64().unwrap() as usize]) else {
                        continue;
                    };
                    state = match state {
                        None => Some(incoming),
                        Some(old) => resolve(&old, incoming).unwrap().or(Some(old)),
                    };
                }
                let got = state.as_ref().map(readable);
                assert_eq!(got, expected, "{} {order}", case["name"]);
            }
        }
    }
}
