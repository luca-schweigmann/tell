mod diff3;
mod local;
mod merge;
mod relay;
mod replica;
mod tsb1;
mod wire;

use crate::{durable_write, lock_file, Result};
use replica::{Packet, Session};
use serde::Deserialize;
use serde_json::{json, Value};
use std::{fs, path::Path};
use tell_core::fsutil::ensure_private_dir;
use tsb1::Pairing;
#[cfg(target_os = "android")]
pub(crate) use tsb1::MAX_BLOB;
use url::Url;
use wire::RecordKey;
use zeroize::Zeroizing;

/// Only the platform keystore sees the pairing URI. The HTTP boundary receives
/// the public vault address, its relay credential and optional TSB1 ciphertext.
pub trait Platform {
    fn wrap(&mut self, secret: &[u8]) -> Result<Vec<u8>>;
    fn unwrap(&mut self, wrapped: &[u8]) -> Result<Zeroizing<Vec<u8>>>;
    fn request(&mut self, url: &Url, bearer: &str, upload: Option<&[u8]>)
        -> Result<(u16, Vec<u8>)>;
}

#[derive(Deserialize)]
#[serde(tag = "op", deny_unknown_fields)]
enum Command {
    #[serde(rename = "syncStatus")]
    Status {},
    #[serde(rename = "syncCreate")]
    Create { relay: Option<String> },
    #[serde(rename = "syncPair")]
    Pair { uri: String },
    #[serde(rename = "syncPreview")]
    Preview { uri: String },
    #[serde(rename = "syncQr")]
    Qr {},
    #[serde(rename = "syncDisconnect")]
    Disconnect {},
    #[serde(rename = "syncRun")]
    Run {},
    #[serde(rename = "syncExport")]
    Export {},
    #[serde(rename = "syncImport")]
    Import { blobs: Vec<Packet> },
    #[serde(rename = "syncTexts")]
    Texts {},
    #[serde(rename = "syncEditText")]
    EditText { key: RecordKey, text: String },
    #[serde(rename = "syncDeleteText")]
    DeleteText { key: RecordKey },
}

fn status(pairing: &Pairing) -> Value {
    json!({"paired":true,"vault":pairing.key.vault_id(),"relay":pairing.relay()})
}

fn setup(file: &Path, pairing: Pairing, platform: &mut impl Platform) -> Result<Value> {
    let uri = Zeroizing::new(pairing.uri());
    let wrapped = platform.wrap(uri.as_bytes())?;
    if wrapped.is_empty() || wrapped == uri.as_bytes() {
        return Err("keystore");
    }
    durable_write(file, &wrapped)?;
    Ok(status(&pairing))
}

/// Synchronous. Call on an IO worker. Only syncRun may access the relay.
pub fn command(home: &Path, request: &str, platform: &mut impl Platform) -> Result<Value> {
    let cmd: Command = serde_json::from_str(request).map_err(|_| "request")?;
    if let Command::Preview { uri } = cmd {
        let pair = Pairing::parse(&Zeroizing::new(uri))?;
        return Ok(json!({"vault": pair.key.vault_id(), "relay": pair.relay()}));
    }
    let dir = home.join("data/sync");
    ensure_private_dir(&dir).map_err(|_| "storage")?;
    let lock = lock_file(&dir.join("session.lock"))?;
    lock.try_lock().map_err(|_| "busy")?;
    let file = dir.join("pairing");
    let paired = file.try_exists().map_err(|_| "storage")?;
    match cmd {
        Command::Disconnect {} => {
            if paired {
                fs::remove_file(file).map_err(|_| "storage")?;
            }
            return Ok(json!({"paired":false}));
        }
        Command::Status {} if !paired => return Ok(json!({"paired":false})),
        Command::Create { .. } | Command::Pair { .. } if paired => return Err("paired"),
        Command::Create { relay } => {
            return setup(&file, Pairing::create(relay.as_deref())?, platform)
        }
        Command::Pair { uri } => {
            return setup(&file, Pairing::parse(&Zeroizing::new(uri))?, platform)
        }
        _ if !paired => return Err("unpaired"),
        _ => {}
    }
    let pairing = {
        let secret = platform.unwrap(&fs::read(file).map_err(|_| "storage")?)?;
        Pairing::parse(std::str::from_utf8(&secret).map_err(|_| "keystore")?)?
    };
    match cmd {
        Command::Status {} => return Ok(status(&pairing)),
        Command::Qr {} => return Ok(json!({"uri":pairing.uri()})),
        _ => {}
    }
    let mut session = Session::load(home, &pairing.key)?;
    match cmd {
        Command::Run {} => {
            let (uploaded, downloaded) = relay::exchange(&mut session, &pairing, platform)?;
            Ok(json!({"uploaded":uploaded,"downloaded":downloaded}))
        }
        Command::Export {} => {
            let (blobs, oversized) = session.prepare()?;
            Ok(json!({"blobs": blobs, "oversized": oversized}))
        }
        Command::Import { blobs } => {
            Ok(json!({"downloaded":relay::import(&mut session,&pairing.key,&blobs)?}))
        }
        Command::Texts {} => {
            session.capture()?;
            Ok(json!({"texts":session.texts()?}))
        }
        Command::EditText { key, text } => {
            session.edit(key, Some(text))?;
            Ok(json!({}))
        }
        Command::DeleteText { key } => {
            session.edit(key, None)?;
            Ok(json!({}))
        }
        _ => Err("request"),
    }
}

#[cfg(all(test, not(target_os = "android")))]
mod tests;
