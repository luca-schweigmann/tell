//! The user's own HTTPS address for finished dictations and meetings, after
//! the Tell Events v1 contract. Off until an address and a switch are set.
use super::{
    outbox::{self, Item, Permit},
    Outgoing, Platform,
};
use crate::{durable_write, library_lock, now, profiles::incognito, Result};
use base64::{engine::general_purpose::STANDARD, Engine};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    fs,
    net::{IpAddr, Ipv4Addr},
    path::{Path, PathBuf},
};
use tell_core::{
    fsutil::uuid_v4,
    history::iso_utc,
    webhooks::{
        blocked_range, canonical, envelope, parse_url, signature, UrlError, MIN_SECRET_BYTES,
        TIMEOUT, USER_AGENT,
    },
};
use url::Url;
use zeroize::Zeroizing;

const DEVICE: &str = "android";

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "camelCase", deny_unknown_fields)]
// The names are the ops on the wire.
#[allow(clippy::enum_variant_names)]
pub enum Command {
    SyncAgent {},
    /// A new address gets a new key, and both switches start off.
    SyncAgentSave {
        url: String,
    },
    SyncAgentSet {
        dictations: bool,
        meetings: bool,
    },
    SyncAgentSecret {},
    SyncAgentTest {},
    SyncAgentRemove {},
}

/// How the last attempt went. Never holds content or the address.
#[derive(Serialize, Deserialize)]
struct Attempt {
    at: f64,
    status: Option<u16>,
    error: Option<String>,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Endpoint {
    pub id: String,
    url: String,
    dictations: bool,
    meetings: bool,
    /// Wrapped by the platform keystore.
    secret: String,
    last: Option<Attempt>,
}

impl Endpoint {
    fn path(home: &Path) -> PathBuf {
        home.join("data/webhook.json")
    }

    /// An unreadable file is no endpoint.
    pub fn load(home: &Path) -> Option<Self> {
        serde_json::from_slice(&fs::read(Self::path(home)).ok()?).ok()
    }

    fn save(&self, home: &Path) -> Result<()> {
        let bytes = serde_json::to_vec(self).map_err(|_| "storage")?;
        durable_write(&Self::path(home), &bytes)
    }

    pub fn wants(&self, item: &Item) -> bool {
        match item {
            Item::Dictation(_) => self.dictations,
            Item::MeetingCompleted(_) | Item::TranscriptReady(_) => self.meetings,
        }
    }

    fn secret(&self, platform: &mut impl Platform) -> Result<Zeroizing<Vec<u8>>> {
        let wrapped = STANDARD.decode(&self.secret).map_err(|_| "keystore")?;
        let secret = platform.unwrap(&wrapped)?;
        if secret.len() < MIN_SECRET_BYTES {
            return Err("keystore");
        }
        Ok(secret)
    }
}

fn public_v4(ip: Ipv4Addr) -> bool {
    let [a, b, c, _] = ip.octets();
    !(ip.is_private()
        || (a == 100 && (64..128).contains(&b))
        || (a == 198 && (b == 18 || b == 19))
        || (a == 192 && b == 0 && c == 0))
}

/// Stricter than the desktop, which may reach the user's own network.
fn public(ip: IpAddr) -> bool {
    if blocked_range(ip).is_some() {
        return false;
    }
    match ip {
        IpAddr::V4(v4) => public_v4(v4),
        IpAddr::V6(v6) => {
            let s = v6.segments();
            let v4 = |high: u16, low: u16| {
                public_v4(Ipv4Addr::from((u32::from(high) << 16) | u32::from(low)))
            };
            match s[0] {
                // Mobile networks without IPv4 reach every IPv4 host this way.
                0x0064 if s[1..6] == [0xff9b, 0, 0, 0, 0] => v4(s[6], s[7]),
                0x2002 => v4(s[1], s[2]),
                0x2001 => s[1] != 0,
                first => first & 0xe000 == 0x2000,
            }
        }
    }
}

/// The address as it is connected to, with the host and port to resolve.
fn target(raw: &str) -> Result<(Url, String, u16)> {
    let mut url = Url::parse(raw.trim()).map_err(|_| "address")?;
    url.set_fragment(None);
    let target = parse_url(url.as_str()).map_err(|e| match e {
        UrlError::Scheme => "https",
        UrlError::Blocked(_) => "private",
        _ => "address",
    })?;
    if !target.https {
        return Err("https");
    }
    if target.loopback || target.ip.is_some_and(|ip| !public(ip)) {
        return Err("private");
    }
    Ok((url, target.host, target.port))
}

pub(crate) fn body(
    event: &str,
    id: &str,
    resource: &str,
    resource_id: &str,
    occurred: f64,
    inline: Option<Value>,
) -> String {
    let body = envelope(DEVICE, event, id, resource_id, resource, inline);
    let mut body: Value = serde_json::from_str(&body).expect("envelope is JSON");
    body["occurred_at"] = json!(iso_utc(occurred));
    canonical(&body)
}

/// Signs and sends one attempt. The name is resolved once, every address is
/// checked, and the connection goes to one of exactly these addresses. A name
/// that changes in between has no effect.
pub(crate) fn post(
    endpoint: &Endpoint,
    event: &str,
    id: &str,
    body: &[u8],
    platform: &mut impl Platform,
    permit: Permit,
) -> Result<u16> {
    let (url, host, port) = target(&endpoint.url)?;
    let secret = endpoint.secret(platform)?;
    let found = platform.resolve(&host, port)?;
    if found.is_empty() {
        return Err("network");
    }
    if !found.iter().copied().all(public) {
        return Err("private");
    }
    if !permit() {
        return Err("withheld");
    }
    let time = now() as u64;
    let headers = [
        ("Content-Type", "application/json; charset=utf-8"),
        ("User-Agent", USER_AGENT),
        ("X-Tell-Event", event),
        ("X-Tell-Delivery", id),
        ("X-Tell-Timestamp", &time.to_string()),
        ("X-Tell-Signature-256", &signature(&secret, time, body)),
    ];
    let request = Outgoing {
        method: "POST",
        url: &url,
        headers: &headers,
        body,
        seconds: TIMEOUT.as_secs() as u32,
        addresses: Some(&found),
    };
    platform.send(&request, permit)
}

pub(crate) fn accepted(status: u16) -> Result<()> {
    if (200..300).contains(&status) {
        Ok(())
    } else {
        Err("refused")
    }
}

pub(crate) fn remember(home: &Path, id: &str, answer: Result<u16>) -> Result<()> {
    let _lock = library_lock(home)?;
    let Some(mut endpoint) = Endpoint::load(home).filter(|e| e.id == id) else {
        return Ok(());
    };
    endpoint.last = Some(Attempt {
        at: now(),
        status: answer.ok(),
        error: answer.err().map(Into::into),
    });
    endpoint.save(home)
}

fn status(home: &Path) -> Value {
    let Some(e) = Endpoint::load(home) else {
        return json!({"set":false});
    };
    json!({
        "set":true, "url":e.url, "dictations":e.dictations, "meetings":e.meetings,
        "paused":incognito(home), "waiting":outbox::waiting_events(home), "last":e.last
    })
}

fn create(url: &str, platform: &mut impl Platform) -> Result<Endpoint> {
    let (url, ..) = target(url)?;
    let mut bytes = Zeroizing::new([0; 32]);
    getrandom::fill(bytes.as_mut()).map_err(|_| "random")?;
    let hex: String = bytes.iter().map(|b| format!("{b:02x}")).collect();
    let secret = Zeroizing::new(format!("whsec_{hex}"));
    let wrapped = platform.wrap(secret.as_bytes())?;
    if wrapped.is_empty() || wrapped == secret.as_bytes() {
        return Err("keystore");
    }
    Ok(Endpoint {
        id: uuid_v4(),
        url: url.into(),
        dictations: false,
        meetings: false,
        secret: STANDARD.encode(wrapped),
        last: None,
    })
}

/// A ping without content, only because someone asked for it.
fn test(home: &Path, platform: &mut impl Platform) -> Result<Value> {
    let endpoint = Endpoint::load(home).ok_or("unset")?;
    if incognito(home) {
        return Err("withheld");
    }
    let (event, id) = ("webhook.test", uuid_v4());
    let body = body(event, &id, "test", &endpoint.id, now(), None);
    let permit = || !incognito(home) && Endpoint::load(home).is_some_and(|e| e.id == endpoint.id);
    let status = post(&endpoint, event, &id, body.as_bytes(), platform, &permit)?;
    Ok(json!({"ok":accepted(status).is_ok(),"status":status}))
}

pub(crate) fn command(
    home: &Path,
    command: Command,
    platform: &mut impl Platform,
) -> Result<Value> {
    match command {
        Command::SyncAgent {} => {}
        Command::SyncAgentTest {} => return test(home, platform),
        Command::SyncAgentSecret {} => {
            let secret = Endpoint::load(home).ok_or("unset")?.secret(platform)?;
            let secret = std::str::from_utf8(&secret).map_err(|_| "keystore")?;
            return Ok(json!({"secret":secret}));
        }
        Command::SyncAgentSave { url } => {
            let endpoint = create(&url, platform)?;
            let _lock = library_lock(home)?;
            outbox::sweep_locked(home)?;
            endpoint.save(home)?;
            outbox::sweep_locked(home)?;
        }
        Command::SyncAgentSet {
            dictations,
            meetings,
        } => {
            let _lock = library_lock(home)?;
            let mut endpoint = Endpoint::load(home).ok_or("unset")?;
            if (!dictations && endpoint.dictations) || (!meetings && endpoint.meetings) {
                endpoint.dictations &= dictations;
                endpoint.meetings &= meetings;
                endpoint.save(home)?;
            }
            outbox::sweep_locked(home)?;
            if endpoint.dictations != dictations || endpoint.meetings != meetings {
                endpoint.dictations = dictations;
                endpoint.meetings = meetings;
                endpoint.save(home)?;
            }
        }
        Command::SyncAgentRemove {} => {
            let _lock = library_lock(home)?;
            match fs::remove_file(Endpoint::path(home)) {
                Err(e) if e.kind() != std::io::ErrorKind::NotFound => return Err("storage"),
                _ => {}
            }
            outbox::sweep_locked(home)?;
        }
    }
    Ok(status(home))
}
