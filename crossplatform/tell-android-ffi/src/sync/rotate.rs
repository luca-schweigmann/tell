//! New words, and emptying vaults on the relay.
use super::{
    folder, outbox, pairing, profiles, relay, remove, replica::Session, setup, status,
    tsb1::Pairing, Options, Platform,
};
use crate::{durable_write, library_lock, Result};
use serde_json::Value;
use std::{fs, path::Path};
use zeroize::Zeroizing;

fn wipe(pairing: &Pairing, platform: &mut impl Platform) -> Result<()> {
    relay::Relay::new(platform, pairing, &pairing.key).wipe()?;
    for vault in [outbox::VAULT, profiles::VAULT] {
        relay::Relay::new(platform, pairing, &pairing.key.side(vault)).wipe()?;
    }
    Ok(())
}

fn forget_receipts(home: &Path, pairing: &Pairing) -> Result<()> {
    match fs::remove_dir_all(profiles::receipts(home, pairing)) {
        Err(e) if e.kind() != std::io::ErrorKind::NotFound => Err("storage"),
        _ => Ok(()),
    }
}

/// Vaults left behind by earlier words, sealed like the pairing itself.
fn job(home: &Path) -> std::path::PathBuf {
    folder(home).join("cleanup")
}

pub(super) fn pending(home: &Path) -> bool {
    job(home).exists()
}

fn read(home: &Path, platform: &mut impl Platform) -> Result<Zeroizing<String>> {
    match fs::read(job(home)) {
        Ok(sealed) => {
            let text = platform.unwrap(&sealed)?;
            let text = std::str::from_utf8(&text).map_err(|_| "keystore")?;
            Ok(Zeroizing::new(text.into()))
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(Zeroizing::default()),
        Err(_) => Err("storage"),
    }
}

fn write(home: &Path, uris: &str, platform: &mut impl Platform) -> Result<()> {
    if uris.is_empty() {
        return remove(&job(home));
    }
    durable_write(&job(home), &platform.wrap(uris.as_bytes())?)
}

/// Empties every vault left behind. What fails stays for the next run.
pub(super) fn clean(home: &Path, active: &Pairing, platform: &mut impl Platform) -> Result<()> {
    if !pending(home) {
        return Ok(());
    }
    let mut left = Zeroizing::new(String::new());
    let mut failure = Ok(());
    for uri in read(home, platform)?.lines() {
        let old = Pairing::parse(uri)?;
        // A rotation that never finished left the words in use.
        if old.key.vault_id() == active.key.vault_id() {
            continue;
        }
        let done = wipe(&old, platform);
        if done.is_ok() {
            forget_receipts(home, &old)?;
            remove(&Session::path(home, &old.key))?;
        } else {
            left.push_str(uri);
            left.push('\n');
            failure = done;
        }
    }
    write(home, &left, platform)?;
    failure
}

/// The old vault is read to the end first, so nothing another device sent is
/// lost. The job for emptying it is durable before the new words count.
pub(super) fn rotate(home: &Path, old: &Pairing, platform: &mut impl Platform) -> Result<Value> {
    let mut session = Session::load(home, &old.key)?;
    relay::exchange(&mut session, old, platform)?;
    if !session.quarantine().is_empty() {
        return Err("quarantined");
    }
    profiles::exchange(home, old, platform)?;
    let new = old.renew()?;
    session.restart(&new.key)?;
    let mut uris = read(home, platform)?;
    uris.push_str(&Zeroizing::new(old.uri()));
    uris.push('\n');
    write(home, &uris, platform)?;
    setup(home, &new, platform)?;
    remove(&folder(home).join("last.json"))?;
    let _ = clean(home, &new, platform);
    Ok(status(home, &pairing(home, platform)?))
}

/// Stops the automatic uploads before the first deletion. Everything stays on
/// this device and counts as unsent.
pub(super) fn erase(home: &Path, pairing: &Pairing, platform: &mut impl Platform) -> Result<Value> {
    {
        let _lock = library_lock(home)?;
        Options::default().save(home)?;
    }
    outbox::sweep(home)?;
    let mut session = Session::load(home, &pairing.key)?;
    session.capture()?;
    session.restart(&pairing.key)?;
    forget_receipts(home, pairing)?;
    remove(&folder(home).join("last.json"))?;
    wipe(pairing, platform)?;
    clean(home, pairing, platform)?;
    Ok(status(home, pairing))
}
