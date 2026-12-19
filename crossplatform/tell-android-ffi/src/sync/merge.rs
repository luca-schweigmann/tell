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
}
