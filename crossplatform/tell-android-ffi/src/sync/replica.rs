use super::{
    local::{Before, Local},
    merge,
    tsb1::{self, Key, MAX_PAYLOAD},
    wire::{decode, encode, sorted_json, Base, Bundle, Record, RecordKey, Version, WireText},
};
use crate::{durable_write, library_lock, now, Result};
use base64::{engine::general_purpose::STANDARD, Engine};
use serde::{Deserialize, Serialize};
use std::{
    collections::{BTreeMap, BTreeSet, VecDeque},
    fs,
    path::Path,
};
use tell_core::fsutil::uuid_v4;
use zeroize::Zeroizing;

const TOMBSTONE_TTL: f64 = 180. * 24. * 3600.;
const HISTORY: usize = 4096;

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Packet {
    pub name: String,
    pub data: String,
}

impl Packet {
    pub fn bytes(&self) -> Result<Vec<u8>> {
        if !tsb1::valid_name(&self.name) || self.data.len() > tsb1::MAX_BLOB.div_ceil(3) * 4 {
            return Err("envelope");
        }
        STANDARD.decode(&self.data).map_err(|_| "envelope")
    }

    pub fn open(&self, key: &Key) -> Result<Bundle> {
        Bundle::open(key, &self.bytes()?)
    }
}

#[derive(Default, Serialize, Deserialize)]
struct Replica {
    device: String,
    clock: u64,
    cursor: u64,
    #[serde(default)]
    quarantine: BTreeSet<String>,
    last_received: Option<f64>,
    seen: VecDeque<String>,
    #[serde(with = "record_list")]
    records: BTreeMap<RecordKey, Record>,
    pending: BTreeSet<RecordKey>,
    outbox: VecDeque<Packet>,
    applying: Vec<Before>,
}

mod record_list {
    use super::*;
    pub fn serialize<S: serde::Serializer>(
        records: &BTreeMap<RecordKey, Record>,
        s: S,
    ) -> std::result::Result<S::Ok, S::Error> {
        s.collect_seq(records.values())
    }
    pub fn deserialize<'de, D: serde::Deserializer<'de>>(
        d: D,
    ) -> std::result::Result<BTreeMap<RecordKey, Record>, D::Error> {
        let records = Vec::<Record>::deserialize(d)?;
        Ok(records.into_iter().map(|r| (r.key.clone(), r)).collect())
    }
}

impl Replica {
    fn prune(&mut self, local: &Local) {
        let count = self.records.len();
        self.records.retain(|k, _| !local.blocks(k));
        self.applying.retain(|change| !local.blocks(&change.key));
        let queued = self.pending.len();
        self.pending.retain(|k| !local.blocks(k));
        if self.pending.len() != queued || self.records.len() != count {
            self.outbox.clear();
        }
    }

    fn put(
        &mut self,
        key: RecordKey,
        payload: Option<String>,
        profile: Option<super::wire::SharedProfile>,
    ) -> Result<()> {
        let old = self.records.get(&key);
        let mut base = None;
        let mut ancestry = vec![];
        if let Some(parent) = old.filter(|_| key.kind.merges_text()) {
            ancestry = merge::ancestors(&[parent]);
            if let Some(data) = parent.payload.as_ref().filter(|_| payload.is_some()) {
                if parent.version.device == self.device {
                    base = parent.base.clone();
                }
                if base.is_none() {
                    base = Some(Base {
                        version: parent.version.clone(),
                        text: decode::<WireText>(data)?.text,
                    });
                }
            }
        }
        let counter = self.clock.checked_add(1).ok_or("clock")?;
        let mut r = Record {
            key: key.clone(),
            version: Version {
                counter,
                device: self.device.clone(),
            },
            payload,
            profile,
            op: format!("{}:{counter}", self.device),
            at: Some(now()),
            base,
            ancestry,
        };
        r.validate()?;
        self.clock = counter;
        if !self.pending.insert(key.clone()) {
            self.outbox.clear();
        }
        self.records.insert(key, r);
        Ok(())
    }

    fn capture(&mut self, local: &Local) -> Result<()> {
        self.prune(local);
        for (key, item) in &local.entries {
            if self.records.get(key).and_then(|r| r.payload.as_ref()) != Some(&item.data) {
                self.put(key.clone(), Some(item.data.clone()), item.profile)?;
            }
        }
        let removed: Vec<_> = self
            .records
            .values()
            .filter(|r| r.payload.is_some() && !local.entries.contains_key(&r.key))
            .map(|r| (r.key.clone(), r.profile))
            .collect();
        for (k, profile) in removed {
            if local.deletion(&k)? {
                self.put(k, None, profile)?;
            }
        }
        Ok(())
    }

    fn ingest(&mut self, b: Bundle, local: &Local) -> Result<()> {
        if self.seen.contains(&b.id) {
            return Ok(());
        }
        for incoming in b.records {
            if local.blocks(&incoming.key) {
                continue;
            }
            self.clock = self.clock.max(incoming.version.counter);
            let record = if let Some(old) = self.records.get(&incoming.key) {
                let version = incoming.version.clone();
                let Some(next) = merge::resolve(old, incoming)? else {
                    continue;
                };
                if self.pending.contains(&next.key) {
                    self.outbox.clear();
                }
                if next.version == version {
                    self.pending.remove(&next.key);
                } else {
                    self.pending.insert(next.key.clone());
                }
                next
            } else {
                incoming
            };
            self.clock = self.clock.max(record.version.counter);
            self.records.insert(record.key.clone(), record);
        }
        self.seen.push_back(b.id);
        if self.seen.len() > HISTORY {
            self.seen.pop_front();
        }
        Ok(())
    }

    fn enqueue(&mut self, key: &Key, limit: usize) -> Result<usize> {
        let mut missing = self.pending.clone();
        let mut keep = VecDeque::new();
        for packet in self.outbox.drain(..) {
            let b = packet.open(key)?;
            if b.records.iter().all(|r| {
                missing.contains(&r.key)
                    && self.records.get(&r.key).is_some_and(|cur| {
                        cur.version == r.version
                            && cur.payload == r.payload
                            && cur.profile == r.profile
                    })
            }) {
                for r in b.records {
                    missing.remove(&r.key);
                }
                keep.push_back(packet);
            }
        }
        self.outbox = keep;
        let mut batch = Bundle {
            id: uuid_v4(),
            device: self.device.clone(),
            records: vec![],
            snapshot: None,
        };
        let overhead = sorted_json(&batch)?.len();
        let mut size = overhead;
        let mut oversized = 0;
        for k in missing {
            let record = self.records.get(&k).ok_or("replica")?;
            let n = sorted_json(record)?.len();
            if n + overhead > limit {
                oversized += 1;
                continue;
            }
            if size + n + usize::from(!batch.records.is_empty()) > limit {
                self.outbox.push_back(seal_batch(key, &batch)?);
                batch.records.clear();
                batch.id = uuid_v4();
                size = overhead;
            }
            size += n + usize::from(!batch.records.is_empty());
            batch.records.push(record.clone());
        }
        if !batch.records.is_empty() {
            self.outbox.push_back(seal_batch(key, &batch)?);
        }
        Ok(oversized)
    }
}

fn seal_batch(key: &Key, batch: &Bundle) -> Result<Packet> {
    let bytes = Zeroizing::new(sorted_json(batch)?);
    Ok(Packet {
        name: tsb1::blob_name()?,
        data: STANDARD.encode(key.seal(&bytes)?),
    })
}

pub(super) struct Session<'a> {
    pub home: &'a Path,
    key: &'a Key,
    state: Replica,
}

impl<'a> Session<'a> {
    pub fn path(home: &Path, key: &Key) -> std::path::PathBuf {
        home.join("data/sync")
            .join(format!("{}.tsr", key.vault_id()))
    }

    pub fn load(home: &'a Path, key: &'a Key) -> Result<Self> {
        let state = match fs::read(Self::path(home, key)) {
            Ok(data) => serde_json::from_slice(&key.open_replica(&data)?).map_err(|_| "replica")?,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Replica {
                device: uuid_v4(),
                ..Replica::default()
            },
            Err(_) => return Err("storage"),
        };
        Ok(Self { home, key, state })
    }
    fn save(&self) -> Result<()> {
        let bytes = Zeroizing::new(serde_json::to_vec(&self.state).map_err(|_| "replica")?);
        durable_write(
            &Self::path(self.home, self.key),
            &self.key.seal_replica(&bytes)?,
        )
    }

    fn finish(&mut self, mut local: Local) -> Result<Local> {
        self.state.prune(&local);
        if !self.state.applying.is_empty() {
            local.apply(self.home, &self.state.applying, &self.state.records)?;
            self.state.applying.clear();
            local = Local::read(self.home)?;
        }
        self.state.capture(&local)?;
        Ok(local)
    }

    pub fn capture(&mut self) -> Result<Local> {
        let _lock = library_lock(self.home)?;
        let local = self.finish(Local::read(self.home)?)?;
        self.save()?;
        Ok(local)
    }

    /// Everything here counts as unsent again, for an empty vault under `key`.
    pub fn restart(&mut self, key: &Key) -> Result<()> {
        self.state.cursor = 0;
        self.state.last_received = None;
        self.state.quarantine.clear();
        self.state.seen.clear();
        self.state.outbox.clear();
        self.state.pending = self.state.records.keys().cloned().collect();
        let bytes = Zeroizing::new(serde_json::to_vec(&self.state).map_err(|_| "replica")?);
        durable_write(&Self::path(self.home, key), &key.seal_replica(&bytes)?)
    }

    pub fn quarantine(&mut self) -> &mut BTreeSet<String> {
        &mut self.state.quarantine
    }

    pub fn rewind(&mut self) -> Result<()> {
        self.state = Self::load(self.home, self.key)?.state;
        self.after();
        Ok(())
    }

    pub fn after(&mut self) -> u64 {
        if self
            .state
            .last_received
            .is_some_and(|last| last + TOMBSTONE_TTL < now())
        {
            self.state
                .records
                .retain(|key, _| self.state.pending.contains(key));
            self.state.seen.clear();
            self.state.cursor = 0;
            self.state.quarantine.clear();
        }
        self.state.cursor
    }

    pub fn ingest(&mut self, local: &Local, bundle: Bundle) -> Result<()> {
        self.state.ingest(bundle, local)
    }

    // The cursor and pre-apply hashes commit together. Until this checkpoint
    // an interrupted download changes neither the library nor its cursor.
    pub fn commit(&mut self, initial: Local, cursor: Option<u64>) -> Result<()> {
        let _lock = library_lock(self.home)?;
        let current = Local::read(self.home)?;
        self.state.applying = initial.changes(&self.state.records);
        self.state.prune(&current);
        if let Some(next) = cursor {
            let time = now();
            self.state.cursor = next;
            self.state.last_received = Some(time);
            self.state.records.retain(|key, r| {
                r.payload.is_some()
                    || self.state.pending.contains(key)
                    || r.at.is_none_or(|t| t + TOMBSTONE_TTL >= time)
            });
        }
        if !self.state.applying.is_empty() {
            self.save()?;
        }
        self.finish(current)?;
        self.save()
    }

    pub fn prepare(&mut self) -> Result<(&VecDeque<Packet>, usize)> {
        let _lock = library_lock(self.home)?;
        self.finish(Local::read(self.home)?)?;
        let oversized = self.state.enqueue(self.key, MAX_PAYLOAD)?;
        self.save()?;
        Ok((&self.state.outbox, oversized))
    }

    pub fn acknowledge(&mut self) -> Result<()> {
        let packet = self.state.outbox.pop_front().ok_or("replica")?;
        for r in packet.open(self.key)?.records {
            self.state.pending.remove(&r.key);
        }
        self.save()
    }

    pub fn texts(&self) -> Result<Vec<WireText>> {
        self.state
            .records
            .values()
            .filter(|r| r.key.kind.merges_text())
            .filter_map(|r| r.payload.as_deref())
            .map(decode)
            .collect()
    }
    pub fn edit(&mut self, key: RecordKey, text: Option<String>) -> Result<()> {
        let _lock = library_lock(self.home)?;
        self.finish(Local::read(self.home)?)?;
        if !key.kind.merges_text() {
            return Err("record");
        }
        let old = self.state.records.get(&key).ok_or("record")?;
        let mut item: WireText = decode(old.payload.as_deref().ok_or("record")?)?;
        let data = if let Some(t) = text {
            item.text = t;
            Some(encode(&item)?)
        } else {
            None
        };
        if old.payload != data {
            self.state.put(key, data, old.profile)?;
        }
        self.save()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::sync::{tsb1::Pairing, wire::Kind};

    #[test]
    fn exact_encoded_size_splits_batches_and_leaves_an_oversized_record_pending() {
        let key = Pairing::create(None).unwrap().key;
        let mut replica = Replica {
            device: "phone".into(),
            ..Replica::default()
        };
        let big = RecordKey::new(Kind::Document, "d");
        let text = WireText {
            id: big.id.clone(),
            title: "Test".into(),
            text: "x".repeat(4096),
            profile: None,
            meeting_id: None,
        };
        replica
            .put(big.clone(), Some(encode(&text).unwrap()), None)
            .unwrap();
        for n in 0..15 {
            let word = format!("term-{n}");
            replica
                .put(
                    RecordKey::new(Kind::GlossaryTerm, &word),
                    Some(STANDARD.encode(&word)),
                    None,
                )
                .unwrap();
        }
        let limit = 512;
        assert_eq!(replica.enqueue(&key, limit).unwrap(), 1);
        assert!(replica.outbox.len() > 1);
        let mut sent = BTreeSet::new();
        for packet in &replica.outbox {
            let bytes = packet.bytes().unwrap();
            assert!(key.open(&bytes).unwrap().len() <= limit);
            for r in packet.open(&key).unwrap().records {
                assert!(r.key != big);
                assert!(sent.insert(r.key));
            }
        }
        assert_eq!(sent.len(), 15);
        assert!(replica.pending.contains(&big));
        let queued = replica.outbox.len();
        assert_eq!(replica.enqueue(&key, MAX_PAYLOAD).unwrap(), 0);
        assert_eq!(replica.outbox.len(), queued + 1);
        assert!(replica.outbox.back().unwrap().open(&key).unwrap().records[0].key == big);
    }
}
