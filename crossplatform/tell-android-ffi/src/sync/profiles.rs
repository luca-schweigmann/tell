//! Dictation profiles in their own vault, as `ProfileSync` does it in TellSync.
//! Every change is immutable. An empty receipt per operation marks what this
//! relay already has.
use super::{
    folder, paired,
    relay::Relay,
    tsb1::{blob_name, hex, valid_size, Pairing},
    Options, Platform,
};
use crate::{durable_write, profiles, Result};
use sha2::{Digest, Sha256};
use std::{fs, path::Path};
use tell_core::fsutil::ensure_private_dir;

pub(super) const VAULT: &str = "profiles-v1";
/// The largest blob a 64 000 byte change can become after padding.
const MAX_BLOB: usize = 65_536 + 48;

pub(super) fn exchange(
    home: &Path,
    pairing: &Pairing,
    platform: &mut impl Platform,
) -> Result<(usize, usize)> {
    let allowed = || Options::load(home).profiles && paired(home);
    if !allowed() {
        return Ok((0, 0));
    }
    let key = pairing.key.side(VAULT);
    let scope = hex(&Sha256::digest(pairing.relay()));
    let vault = receipts(home, pairing);
    let dir = vault.join(scope);
    for dir in [&folder(home).join("profiles"), &vault, &dir] {
        ensure_private_dir(dir).map_err(|_| "storage")?;
    }
    let cursor = dir.join("cursor");
    let after = match fs::read_to_string(&cursor) {
        Ok(text) => text.parse().map_err(|_| "storage")?,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => 0,
        Err(_) => return Err("storage"),
    };
    let mut relay = Relay::new(platform, pairing, &key);
    let (mut uploaded, mut downloaded) = (0, 0);
    let (items, next) = relay.list(after)?;
    for item in items {
        if !allowed() {
            return Ok((uploaded, downloaded));
        }
        if !valid_size(item.size) || item.size > MAX_BLOB {
            continue;
        }
        let blob = match relay.bytes(&item) {
            Err("missing") => continue,
            blob => blob?,
        };
        let Ok(change) = key.open(&blob) else {
            continue;
        };
        if !allowed() {
            return Ok((uploaded, downloaded));
        }
        if let Some(received) = profiles::receive(home, &change)? {
            downloaded += usize::from(received.applied);
            durable_write(&dir.join(received.operation), &[])?;
        }
    }
    durable_write(&cursor, next.to_string().as_bytes())?;
    for (operation, change) in profiles::outgoing(home)? {
        let receipt = dir.join(operation);
        if receipt.exists() {
            continue;
        }
        let blob = key.seal(&change)?;
        match relay.upload(&blob_name()?, &blob, &allowed) {
            Err("withheld") => break,
            sent => sent?,
        }
        durable_write(&receipt, &[])?;
        uploaded += 1;
    }
    Ok((uploaded, downloaded))
}

/// Everything known about the profile vault of one pairing.
pub(super) fn receipts(home: &Path, pairing: &Pairing) -> std::path::PathBuf {
    folder(home)
        .join("profiles")
        .join(pairing.key.side(VAULT).vault_id())
}
