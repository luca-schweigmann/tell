use super::{
    local::Local,
    outbox::Permit,
    replica::{Packet, Session},
    tsb1::{self, Key, Pairing},
    wire::{Bundle, Snapshot},
    Outgoing, Platform,
};
use crate::Result;
use serde::Deserialize;
use serde_json::json;
use std::collections::BTreeSet;
use url::Url;
use zeroize::Zeroizing;

const LIMIT: usize = 500;
const MAX_COUNT: usize = 50_000;

#[derive(Deserialize)]
pub(super) struct Item {
    pub name: String,
    pub size: usize,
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

fn refused(status: u16) -> &'static str {
    match status {
        401 | 403 => "authorization",
        404 | 410 => "missing",
        409 => "conflict",
        413 => "tooLarge",
        429 => "rateLimit",
        507 => "quota",
        _ => "relay",
    }
}

/// One vault on the relay of `pairing`.
pub(super) struct Relay<'a, P> {
    platform: &'a mut P,
    key: &'a Key,
    base: String,
}

impl<'a, P: Platform> Relay<'a, P> {
    pub fn new(platform: &'a mut P, pairing: &Pairing, key: &'a Key) -> Self {
        let base = format!(
            "{}/v1/vault/{}/blobs",
            pairing.relay().trim_end_matches('/'),
            key.vault_id()
        );
        Self {
            platform,
            key,
            base,
        }
    }

    fn send(
        &mut self,
        method: &'static str,
        path: &str,
        content_type: &'static str,
        body: &[u8],
        permit: Permit,
    ) -> Result<u16> {
        let url = Url::parse(&format!("{}{path}", self.base)).map_err(|_| "pairing")?;
        let bearer = Zeroizing::new(format!("Bearer {}", *self.key.token()));
        let headers = [
            ("Authorization", bearer.as_str()),
            ("Content-Type", content_type),
        ];
        let request = Outgoing {
            method,
            url: &url,
            headers: &headers,
            body,
            seconds: 30,
            addresses: None,
        };
        self.platform.send(&request, permit)
    }

    /// `name` is random and ours alone. If it exists, an earlier try arrived.
    pub fn deliver(&mut self, name: &str, blob: &[u8], permit: Permit) -> Result<()> {
        let path = format!("/{name}");
        match self.send("PUT", &path, "application/octet-stream", blob, permit)? {
            200 | 201 | 409 => Ok(()),
            status => Err(refused(status)),
        }
    }

    /// Returns once the relay lists nothing any more.
    pub fn wipe(&mut self) -> Result<()> {
        let mut before = Vec::new();
        loop {
            let names: Vec<_> = self.page(0)?.items.into_iter().map(|i| i.name).collect();
            if names.is_empty() {
                return Ok(());
            }
            if names == before || !names.iter().all(|n| tsb1::valid_name(n)) {
                return Err("relay");
            }
            let body = json!({"names":names}).to_string();
            let status = self.send("DELETE", "", "application/json", body.as_bytes(), &|| true)?;
            if status != 200 {
                return Err(refused(status));
            }
            before = names;
        }
    }

    fn page(&mut self, after: u64) -> Result<Page> {
        let response = self.request(&format!("?after={after}&limit={LIMIT}"), None, &|| true)?;
        serde_json::from_slice(&response).map_err(|_| "relay")
    }

    fn request(&mut self, path: &str, upload: Option<&[u8]>, permit: Permit) -> Result<Vec<u8>> {
        let url = Url::parse(&format!("{}{path}", self.base)).map_err(|_| "pairing")?;
        let token = self.key.token();
        let (status, response) = self.platform.request(&url, &token, upload, permit)?;
        if status != 200 && !(upload.is_some() && status == 201) {
            return Err(refused(status));
        }
        if response.len() > tsb1::MAX_BLOB {
            return Err("tooLarge");
        }
        Ok(response)
    }

    pub fn list(&mut self, mut after: u64) -> Result<(Vec<Item>, u64)> {
        let mut items = Vec::new();
        let mut names = BTreeSet::new();
        loop {
            let page = self.page(after)?;
            if page.items.len() > LIMIT
                || items.len() + page.items.len() > MAX_COUNT
                || (page.more && page.items.is_empty())
            {
                return Err("relay");
            }
            for item in page.items {
                let seq = cursor(&item.seq)?;
                if !tsb1::valid_name(&item.name)
                    || item.size > tsb1::MAX_BLOB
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

    pub fn bytes(&mut self, item: &Item) -> Result<Vec<u8>> {
        let bytes = self.request(&format!("/{}", item.name), None, &|| true)?;
        if bytes.len() != item.size {
            return Err("relay");
        }
        Ok(bytes)
    }

    fn fetch(
        &mut self,
        name: &str,
        size: Option<usize>,
        quarantine: &mut BTreeSet<String>,
    ) -> Result<Option<Bundle>> {
        if !tsb1::valid_name(name) {
            return Err("replica");
        }
        match self.request(&format!("/{name}"), None, &|| true) {
            Ok(bytes) => {
                if size.is_none_or(|expected| bytes.len() == expected) {
                    if let Ok(bundle) = Bundle::open(self.key, &bytes) {
                        return Ok(Some(bundle));
                    }
                }
            }
            Err("missing") => return Ok(None),
            Err("tooLarge") => {}
            Err("network" | "relay" | "rateLimit") if size.is_none() => {}
            Err(error) => return Err(error),
        }
        quarantine.insert(name.to_owned());
        Ok(None)
    }

    /// Fails with "withheld" and sends no body if `permit` refuses once the
    /// connection stands.
    pub fn upload(&mut self, name: &str, blob: &[u8], permit: Permit) -> Result<()> {
        let response = self.request(&format!("/{name}"), Some(blob), permit)?;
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
    let mut relay = Relay::new(platform, pairing, &pairing.key);
    let initial = session.capture()?;
    let (items, cursor) = relay.list(session.after())?;
    let mut retry = std::mem::take(session.quarantine());
    for item in &items {
        retry.remove(&item.name);
    }
    let fresh = items.iter().map(|i| (i.name.as_str(), Some(i.size)));
    let previous = retry.iter().map(|name| (name.as_str(), None));
    let mut quarantine = BTreeSet::new();
    let mut accepted = Vec::new();
    let mut snapshots = Vec::new();
    for (name, size) in fresh.chain(previous) {
        let Some(mut bundle) = relay.fetch(name, size, &mut quarantine)? else {
            continue;
        };
        if let Some(snapshot) = bundle.snapshot.take() {
            snapshots.push((name, snapshot));
        }
        session.ingest(&initial, bundle)?;
        accepted.push((name, size));
    }
    // Only authenticated parts can supersede earlier batches.
    let names = accepted.iter().map(|&(name, _)| name).collect();
    let mut covered = BTreeSet::new();
    for (head, snapshot) in snapshots {
        covered.extend(replaced(head, &snapshot, &names));
    }
    if !covered.is_empty() {
        session.rewind()?;
        for &(name, size) in &accepted {
            if !covered.contains(name) {
                // A changed snapshot during replay invalidates the cover decision.
                let bundle = relay.fetch(name, size, &mut quarantine)?.ok_or("relay")?;
                session.ingest(&initial, bundle)?;
            }
        }
    }
    *session.quarantine() = quarantine;
    session.commit(initial, Some(cursor))?;
    let mut uploaded = 0;
    let home = session.home;
    loop {
        let (ready, oversized) = session.prepare()?;
        let Some(packet) = ready.front() else {
            if oversized != 0 {
                return Err("tooLarge");
            }
            break;
        };
        let records = packet.open(&pairing.key)?.records;
        let permit = || Local::releases(home, &records);
        match relay.upload(&packet.name, &packet.bytes()?, &permit) {
            // The next look at the library packs what may still leave.
            Err("withheld") => continue,
            sent => sent?,
        }
        session.acknowledge()?;
        uploaded += 1;
    }
    Ok((uploaded, accepted.len() - covered.len()))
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
