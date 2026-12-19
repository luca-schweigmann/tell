use super::{
    replica::{Packet, Session},
    tsb1::{self, Pairing},
    wire::{Bundle, Snapshot},
    Platform,
};
use crate::Result;
use serde::Deserialize;
use std::collections::BTreeSet;
use url::Url;

const LIMIT: usize = 500;
const MAX_COUNT: usize = 50_000;

#[derive(Deserialize)]
struct Item {
    name: String,
    size: usize,
    seq: String,
}
#[derive(Deserialize)]
struct Page {
    items: Vec<Item>,
    next: String,
    more: bool,
}
#[derive(Deserialize)]
struct Ack {
    seq: String,
}

fn cursor(text: &str) -> Result<u64> {
    if !text.bytes().all(|b| b.is_ascii_digit()) {
        return Err("relay");
    }
    text.parse().map_err(|_| "relay")
}

struct Relay<'a, P> {
    platform: &'a mut P,
    pairing: &'a Pairing,
    base: String,
}

impl<P: Platform> Relay<'_, P> {
    fn request(&mut self, path: &str, upload: Option<&[u8]>) -> Result<Vec<u8>> {
        let url = Url::parse(&format!("{}{path}", self.base)).map_err(|_| "pairing")?;
        let (status, response) = self
            .platform
            .request(&url, &self.pairing.key.token(), upload)?;
        if status != 200 && !(upload.is_some() && status == 201) {
            return Err(match status {
                401 | 403 => "authorization",
                409 => "conflict",
                413 => "tooLarge",
                429 => "rateLimit",
                507 => "quota",
                _ => "relay",
            });
        }
        if response.len() > tsb1::MAX_BLOB {
            return Err("tooLarge");
        }
        Ok(response)
    }

    fn list(&mut self, mut after: u64) -> Result<(Vec<Item>, u64)> {
        let mut items = Vec::new();
        let mut names = BTreeSet::new();
        loop {
            let page: Page = serde_json::from_slice(
                &self.request(&format!("?after={after}&limit={LIMIT}"), None)?,
            )
            .map_err(|_| "relay")?;
            if page.items.len() > LIMIT
                || items.len() + page.items.len() > MAX_COUNT
                || (page.more && page.items.is_empty())
            {
                return Err("relay");
            }
            for item in page.items {
                let seq = cursor(&item.seq)?;
                if !tsb1::valid_name(&item.name)
                    || !tsb1::valid_size(item.size)
                    || seq <= after
                    || !names.insert(item.name.clone())
                {
                    return Err("relay");
                }
                after = seq;
                items.push(item);
            }
            if cursor(&page.next)? != after {
                return Err("relay");
            }
            if !page.more {
                return Ok((items, after));
            }
        }
    }

    fn fetch(&mut self, item: &Item) -> Result<Bundle> {
        let bytes = self.request(&format!("/{}", item.name), None)?;
        if bytes.len() != item.size {
            return Err("relay");
        }
        Bundle::open(&self.pairing.key, &bytes)
    }

    fn upload(&mut self, packet: &Packet) -> Result<()> {
        let blob = packet.bytes()?;
        let response = self.request(&format!("/{}", packet.name), Some(&blob))?;
        let ack: Ack = serde_json::from_slice(&response).map_err(|_| "relay")?;
        if cursor(&ack.seq)? == 0 {
            return Err("relay");
        }
        Ok(())
    }
}

fn replaced(head: &str, s: &Snapshot, names: &BTreeSet<&str>) -> BTreeSet<String> {
    if !s.parts.iter().all(|p| names.contains(p.as_str())) {
        return BTreeSet::new();
    }
    let parts: BTreeSet<_> = s.parts.iter().collect();
    s.covers
        .iter()
        .filter(|n| n.as_str() != head && names.contains(n.as_str()) && !parts.contains(*n))
        .cloned()
        .collect()
}

pub(super) fn exchange(
    session: &mut Session,
    pairing: &Pairing,
    platform: &mut impl Platform,
) -> Result<(usize, usize)> {
    let base = format!(
        "{}/v1/vault/{}/blobs",
        pairing.relay().trim_end_matches('/'),
        pairing.key.vault_id()
    );
    let mut relay = Relay {
        platform,
        pairing,
        base,
    };
    let initial = session.capture()?;
    let (items, cursor) = relay.list(session.after())?;
    let names = items.iter().map(|i| i.name.as_str()).collect();
    let mut covered = BTreeSet::new();
    for item in &items {
        let b = relay.fetch(item)?;
        if let Some(s) = &b.snapshot {
            covered.extend(replaced(&item.name, s, &names));
        }
        session.ingest(&initial, b)?;
    }
    // A compacting peer can publish its last part before removing old blobs.
    // Rebuild only in that overlap, without buffering a vault of cleartext.
    if !covered.is_empty() {
        session.rewind()?;
        for item in items.iter().filter(|i| !covered.contains(&i.name)) {
            session.ingest(&initial, relay.fetch(item)?)?;
        }
    }
    session.commit(initial, Some(cursor))?;
    let mut uploaded = 0;
    loop {
        let (ready, oversized) = session.prepare()?;
        let Some(packet) = ready.front() else {
            if oversized != 0 {
                return Err("tooLarge");
            }
            break;
        };
        relay.upload(packet)?;
        session.acknowledge()?;
        uploaded += 1;
    }
    Ok((uploaded, items.len() - covered.len()))
}

pub(super) fn import(session: &mut Session, key: &tsb1::Key, packets: &[Packet]) -> Result<usize> {
    let initial = session.capture()?;
    let names: BTreeSet<_> = packets.iter().map(|p| p.name.as_str()).collect();
    if names.len() != packets.len() {
        return Err("bundle");
    }
    let mut covered = BTreeSet::new();
    let mut bundles = Vec::with_capacity(packets.len());
    for p in packets {
        let bundle = p.open(key)?;
        if let Some(s) = &bundle.snapshot {
            covered.extend(replaced(&p.name, s, &names));
        }
        bundles.push((&p.name, bundle));
    }
    for (name, b) in bundles {
        if !covered.contains(name) {
            session.ingest(&initial, b)?;
        }
    }
    session.commit(initial, None)?;
    Ok(packets.len() - covered.len())
}
