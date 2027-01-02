mod diff3;
#[cfg(any(target_os = "android", test))]
pub(crate) mod http;
mod local;
mod merge;
pub(crate) mod outbox;
mod profiles;
mod relay;
mod replica;
mod rotate;
mod tsb1;
mod webhook;
mod wire;

use crate::{durable_write, library_lock, lock_file, now, profiles::incognito, Result};
pub use outbox::Permit;
use replica::{Packet, Session};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    fs,
    net::{IpAddr, ToSocketAddrs},
    path::{Path, PathBuf},
};
use tell_core::fsutil::ensure_private_dir;
use tsb1::Pairing;
#[cfg(target_os = "android")]
pub(crate) use tsb1::MAX_BLOB;
use url::Url;
use wire::RecordKey;
use zeroize::Zeroizing;

/// One HTTPS request with a body.
pub struct Outgoing<'a> {
    pub method: &'static str,
    pub url: &'a Url,
    pub headers: &'a [(&'a str, &'a str)],
    pub body: &'a [u8],
    /// Limit for connecting, and again for the answer.
    pub seconds: u32,
    /// The checked addresses of a host the user entered. The connection goes to
    /// one of them, and the name is not looked up again. `None` for the relay.
    pub addresses: Option<&'a [IpAddr]>,
}

/// Only the platform keystore sees the pairing URI. The relay boundary receives
/// the public vault address, its credential and optional TSB1 ciphertext.
pub trait Platform {
    fn wrap(&mut self, secret: &[u8]) -> Result<Vec<u8>>;
    fn unwrap(&mut self, wrapped: &[u8]) -> Result<Zeroizing<Vec<u8>>>;
    /// Asks `permit` like `send` does, before the first byte of an upload.
    fn request(
        &mut self,
        url: &Url,
        bearer: &str,
        upload: Option<&[u8]>,
        permit: Permit,
    ) -> Result<(u16, Vec<u8>)>;
    /// Returns the status. Asks `permit` again once the connection stands and
    /// before the first byte of the body, and fails with "withheld" without it.
    fn send(&mut self, request: &Outgoing, permit: Permit) -> Result<u16>;
    fn resolve(&mut self, host: &str, port: u16) -> Result<Vec<IpAddr>> {
        let found = (host, port).to_socket_addrs().map_err(|_| "network")?;
        Ok(found.map(|address| address.ip()).collect())
    }
}

/// What the user switched on besides the main vault. Everything is off until
/// then, and off again if the file is unreadable.
#[derive(Default, Serialize, Deserialize)]
#[serde(default, deny_unknown_fields)]
struct Options {
    dictations: bool,
    profiles: bool,
}

impl Options {
    fn load(home: &Path) -> Self {
        read_json(&folder(home).join("options.json")).unwrap_or_default()
    }

    fn save(&self, home: &Path) -> Result<()> {
        write_json(&folder(home).join("options.json"), self)
    }
}

/// The last complete run.
#[derive(Serialize, Deserialize)]
struct Last {
    at: f64,
    uploaded: usize,
    downloaded: usize,
    #[serde(default)]
    quarantined: usize,
}

fn read_json<T: serde::de::DeserializeOwned>(path: &Path) -> Option<T> {
    serde_json::from_slice(&fs::read(path).ok()?).ok()
}

fn write_json(path: &Path, value: &impl Serialize) -> Result<()> {
    durable_write(path, &serde_json::to_vec(value).map_err(|_| "storage")?)
}

fn remove(path: &Path) -> Result<()> {
    match fs::remove_file(path) {
        Err(e) if e.kind() != std::io::ErrorKind::NotFound => Err("storage"),
        _ => Ok(()),
    }
}

fn folder(home: &Path) -> PathBuf {
    home.join("data/sync")
}

fn paired(home: &Path) -> bool {
    folder(home).join("pairing").exists()
}

fn pairing(home: &Path, platform: &mut impl Platform) -> Result<Pairing> {
    let sealed = fs::read(folder(home).join("pairing")).map_err(|_| "storage")?;
    let secret = platform.unwrap(&sealed)?;
    Pairing::parse(std::str::from_utf8(&secret).map_err(|_| "keystore")?)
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
    /// Sends what is due from the queue. Called after every recording.
    #[serde(rename = "syncDeliver")]
    Deliver {},
    #[serde(rename = "syncOptions")]
    Options {
        dictations: Option<bool>,
        profiles: Option<bool>,
    },
    #[serde(rename = "syncRotate")]
    Rotate {},
    #[serde(rename = "syncErase")]
    Erase {},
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
    #[serde(untagged)]
    Agent(webhook::Command),
}

fn status(home: &Path, pairing: &Pairing) -> Value {
    let options = Options::load(home);
    json!({
        "paired":true, "vault":pairing.key.vault_id(), "relay":pairing.relay(),
        "dictations":options.dictations, "profiles":options.profiles,
        "paused":incognito(home), "waiting":outbox::waiting_dictations(home),
        "last":read_json::<Last>(&folder(home).join("last.json")),
        "cleanup":rotate::pending(home)
    })
}

fn setup(home: &Path, pairing: &Pairing, platform: &mut impl Platform) -> Result<()> {
    let uri = Zeroizing::new(pairing.uri());
    let wrapped = platform.wrap(uri.as_bytes())?;
    if wrapped.is_empty() || wrapped == uri.as_bytes() {
        return Err("keystore");
    }
    durable_write(&folder(home).join("pairing"), &wrapped)
}

struct LockGuard(fs::File);

impl Drop for LockGuard {
    fn drop(&mut self) {
        // Explicit LOCK_UN releases the flock immediately even if a sibling
        // thread forked a short-lived child before execve closed O_CLOEXEC fds.
        let _ = self.0.unlock();
    }
}

fn session_lock(home: &Path) -> Result<fs::File> {
    lock_file(&folder(home).join("session.lock"))
}

fn set_options(home: &Path, dictations: Option<bool>, profiles: Option<bool>) -> Result<()> {
    if !paired(home) {
        return Err("unpaired");
    }
    let _lock = library_lock(home)?;
    let mut options = Options::load(home);
    // Turning a lane back on must first drop any stale deliveries left by an
    // earlier failed sweep while the switch is still off; turning off persists
    // the closed state first and still propagates any sweep failure.
    if dictations == Some(true) && !options.dictations {
        outbox::sweep_locked(home)?;
    }
    options.dictations = dictations.unwrap_or(options.dictations);
    options.profiles = profiles.unwrap_or(options.profiles);
    options.save(home)?;
    outbox::sweep_locked(home)
}

fn run(home: &Path, pairing: &Pairing, platform: &mut impl Platform) -> Result<Value> {
    let mut session = Session::load(home, &pairing.key)?;
    let (mut uploaded, mut downloaded) = relay::exchange(&mut session, pairing, platform)?;
    let (sent, received) = profiles::exchange(home, pairing, platform)?;
    uploaded += sent + outbox::dictations(home, pairing, true, platform)?;
    downloaded += received;
    // Data under words nobody uses any more. Retried on the next run.
    let _ = rotate::clean(home, pairing, platform);
    let last = Last {
        at: now(),
        uploaded,
        downloaded,
        quarantined: session.quarantine().len(),
    };
    write_json(&folder(home).join("last.json"), &last)?;
    let mut counts = json!({"uploaded":uploaded,"downloaded":downloaded});
    if last.quarantined > 0 {
        counts["quarantined"] = json!(last.quarantined);
    }
    Ok(counts)
}

/// Synchronous. Call on an IO worker. Only syncRun, syncDeliver, syncRotate,
/// syncErase and syncAgentTest open a connection.
pub fn command(home: &Path, request: &str, platform: &mut impl Platform) -> Result<Value> {
    let cmd: Command = serde_json::from_str(request).map_err(|_| "request")?;
    if let Command::Preview { uri } = cmd {
        let pair = Pairing::parse(&Zeroizing::new(uri))?;
        return Ok(json!({"vault": pair.key.vault_id(), "relay": pair.relay()}));
    }
    ensure_private_dir(&folder(home)).map_err(|_| "storage")?;
    // These work while another request waits for the relay.
    match cmd {
        Command::Agent(command) => return webhook::command(home, command, platform),
        Command::Deliver {} => return outbox::deliver(home, platform),
        Command::Status {} if !paired(home) => return Ok(json!({"paired":false})),
        Command::Status {} => return Ok(status(home, &pairing(home, platform)?)),
        Command::Options {
            dictations,
            profiles,
        } => {
            set_options(home, dictations, profiles)?;
            return Ok(status(home, &pairing(home, platform)?));
        }
        _ => {}
    }
    let lock = session_lock(home)?;
    lock.try_lock().map_err(|_| "busy")?;
    let _session_guard = LockGuard(lock);
    let paired = paired(home);
    match cmd {
        Command::Disconnect {} => {
            // The next vault may belong to someone else.
            for name in ["pairing", "options.json", "last.json"] {
                remove(&folder(home).join(name))?;
            }
            outbox::sweep(home)?;
            return Ok(json!({"paired":false}));
        }
        Command::Create { .. } | Command::Pair { .. } if paired => return Err("paired"),
        Command::Create { relay } => {
            let pairing = Pairing::create(relay.as_deref())?;
            setup(home, &pairing, platform)?;
            return Ok(status(home, &pairing));
        }
        Command::Pair { uri } => {
            let pairing = Pairing::parse(&Zeroizing::new(uri))?;
            setup(home, &pairing, platform)?;
            return Ok(status(home, &pairing));
        }
        _ if !paired => return Err("unpaired"),
        _ => {}
    }
    let pairing = pairing(home, platform)?;
    match cmd {
        Command::Run {} => return run(home, &pairing, platform),
        Command::Rotate {} => return rotate::rotate(home, &pairing, platform),
        Command::Erase {} => return rotate::erase(home, &pairing, platform),
        Command::Qr {} => return Ok(json!({"uri":pairing.uri()})),
        _ => {}
    }
    let mut session = Session::load(home, &pairing.key)?;
    match cmd {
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
