//! What leaves this device on its own: finished dictations and meetings, and
//! only where the user switched that on.
//!
//! The queue holds references. `gate` reads the switches and the content again
//! before queueing, before every attempt and once the connection stands. So a
//! lock set in the meantime always wins, and nothing here outlives a deletion.
//! Once the connection stands, the queue itself is asked as well: switching off
//! empties it, and switching on again does not bring a taken copy back.
use super::{
    folder, paired, pairing,
    relay::Relay,
    session_lock,
    tsb1::{blob_name, hex, Pairing},
    webhook, wire, write_json, Options, Platform,
};
use crate::{library_lock, lock_file, meetings, now, profiles::incognito, valid_id, Result};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use sha2::{Digest, Sha256};
use std::{
    fs,
    io::ErrorKind,
    path::{Path, PathBuf},
};
use tell_core::{
    fsutil::uuid_v4,
    history,
    webhooks::{MAX_ATTEMPTS, RETRY_WAITS},
};
use zeroize::Zeroizing;

pub type Permit<'a> = &'a dyn Fn() -> bool;

pub(super) const VAULT: &str = "dictations-v1";
/// Between tries of a dictation once the short waits are used up.
const LONG_WAIT: u64 = 900;

#[derive(Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
enum Lane {
    Vault,
    /// The endpoint it was queued for. Another address is another endpoint.
    Agent(String),
}

#[derive(Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) enum Item {
    Dictation(String),
    MeetingCompleted(String),
    TranscriptReady(String),
}

#[derive(Clone, Serialize, Deserialize)]
struct Delivery {
    /// The blob name or the event id. Every retry repeats it.
    id: String,
    lane: Lane,
    item: Item,
    created: f64,
    attempts: u32,
    due: f64,
    /// Hash of what the last attempt carried.
    sent: Option<String>,
}

impl Delivery {
    fn hash(&self, content: &[u8]) -> String {
        hex(&Sha256::digest([self.id.as_bytes(), content].concat()))
    }
}

enum Gate {
    Open(Zeroizing<Vec<u8>>),
    /// Incognito. Kept, and silent.
    Paused,
    /// Never again.
    Closed,
}

/// A stable UUID, as the phone app on iOS makes it from its own ids.
fn uuid(id: &str) -> String {
    let h = hex(&Sha256::digest(id)[..16]).to_uppercase();
    let parts = [&h[..8], &h[8..12], &h[12..16], &h[16..20], &h[20..]];
    parts.join("-")
}

/// `private` in the metadata next to the text. Metadata that exists but cannot
/// be read counts as private, and so does any value other than `false`.
fn marked_private(recordings: &Path, id: &str) -> bool {
    match fs::read(recordings.join(format!("{id}.meta.json"))) {
        Ok(bytes) => serde_json::from_slice::<Map<_, _>>(&bytes).map_or(true, |meta| {
            !matches!(
                meta.get("private"),
                None | Some(Value::Null | Value::Bool(false))
            )
        }),
        Err(e) => e.kind() != ErrorKind::NotFound,
    }
}

fn dictation_text(home: &Path, id: &str) -> Option<String> {
    let recordings = home.join("recordings");
    if !valid_id(id) || marked_private(&recordings, id) {
        return None;
    }
    Some(history::read_row(&recordings, id, None)?.text)
}

fn content(home: &Path, d: &Delivery) -> Option<Zeroizing<Vec<u8>>> {
    let (resource, id, inline) = match &d.item {
        Item::Dictation(id) => {
            let text = dictation_text(home, id)?;
            let uuid = uuid(id);
            // Checks the text for both lanes: protected words, length, time.
            let bundle = wire::dictation(&uuid, &text, d.created).ok()?;
            if d.lane == Lane::Vault {
                return Some(bundle);
            }
            ("dictation", uuid, json!({"text":text}))
        }
        Item::MeetingCompleted(id) => {
            let shared = meetings::shared(home, id)?;
            ("meeting", id.clone(), shared.completed)
        }
        Item::TranscriptReady(id) => {
            let shared = meetings::shared(home, id)?;
            ("meeting", id.clone(), shared.transcript)
        }
    };
    let body = webhook::body(
        d.item.event(),
        &d.id,
        resource,
        &id,
        d.created,
        Some(inline),
    );
    Some(Zeroizing::new(body.into_bytes()))
}

impl Item {
    pub fn event(&self) -> &'static str {
        match self {
            Item::Dictation(_) => "dictation.created",
            Item::MeetingCompleted(_) => "meeting.completed",
            Item::TranscriptReady(_) => "transcript.ready",
        }
    }
}

fn gate(home: &Path, d: &Delivery) -> Gate {
    let wanted = match &d.lane {
        Lane::Vault => paired(home) && Options::load(home).dictations,
        Lane::Agent(endpoint) => {
            webhook::Endpoint::load(home).is_some_and(|e| e.id == *endpoint && e.wants(&d.item))
        }
    };
    if !wanted {
        return Gate::Closed;
    }
    match content(home, d) {
        None => Gate::Closed,
        Some(_) if incognito(home) => Gate::Paused,
        Some(content) => Gate::Open(content),
    }
}

/// The last word before the first byte of `d` leaves.
fn still_wanted(home: &Path, d: &Delivery) -> bool {
    let Ok(_lock) = library_lock(home) else {
        return false;
    };
    let Gate::Open(content) = gate(home, d) else {
        return false;
    };
    let queued =
        |o: &Delivery| o.id == d.id && o.lane == d.lane && o.item == d.item && o.sent == d.sent;
    let Ok(all) = read(home) else {
        return false;
    };
    d.sent.as_ref() == Some(&d.hash(&content)) && all.iter().any(queued)
}

fn path(home: &Path) -> PathBuf {
    folder(home).join("outbox.json")
}

fn read(home: &Path) -> Result<Vec<Delivery>> {
    match fs::read(path(home)) {
        Ok(bytes) => serde_json::from_slice(&bytes).map_err(|_| "storage"),
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(Vec::new()),
        Err(_) => Err("storage"),
    }
}

fn write(home: &Path, all: &[Delivery]) -> Result<()> {
    write_json(&path(home), &all)
}

fn waiting(home: &Path, lane: impl Fn(&Lane) -> bool) -> usize {
    read(home)
        .map(|all| all.iter().filter(|d| lane(&d.lane)).count())
        .unwrap_or(0)
}

pub(super) fn waiting_dictations(home: &Path) -> usize {
    waiting(home, |lane| *lane == Lane::Vault)
}

pub(crate) fn waiting_events(home: &Path) -> usize {
    waiting(home, |lane| *lane != Lane::Vault)
}

fn offer(home: &Path, items: &[Item]) -> Result<()> {
    let _lock = library_lock(home)?;
    let agent = webhook::Endpoint::load(home).map(|e| Lane::Agent(e.id));
    let mut all = read(home)?;
    let before = all.len();
    for item in items {
        let vault = matches!(item, Item::Dictation(_)).then_some(Lane::Vault);
        for lane in vault.into_iter().chain(agent.clone()) {
            let id = match lane {
                Lane::Vault => blob_name()?,
                Lane::Agent(_) => uuid_v4(),
            };
            let time = now();
            let d = Delivery {
                id,
                lane,
                item: item.clone(),
                created: time,
                attempts: 0,
                due: time,
                sent: None,
            };
            if matches!(gate(home, &d), Gate::Open(_))
                && !all.iter().any(|o| o.lane == d.lane && o.item == d.item)
            {
                all.push(d);
            }
        }
    }
    if all.len() == before {
        return Ok(());
    }
    tell_core::fsutil::ensure_private_dir(&folder(home)).map_err(|_| "storage")?;
    write(home, &all)
}

/// Called with the text already saved. Sharing never fails a dictation.
pub(crate) fn dictation(home: &Path, id: &str) {
    let _ = offer(home, &[Item::Dictation(id.into())]);
}

pub(crate) fn meeting(home: &Path, id: &str) {
    let events = [
        Item::MeetingCompleted(id.into()),
        Item::TranscriptReady(id.into()),
    ];
    let _ = offer(home, &events);
}

/// Drops everything a changed switch no longer allows.
pub(crate) fn sweep(home: &Path) -> Result<()> {
    let _lock = library_lock(home)?;
    sweep_locked(home)
}

/// Under the same library lock as the change, so no later one comes in between.
pub(super) fn sweep_locked(home: &Path) -> Result<()> {
    let mut all = read(home)?;
    let before = all.len();
    all.retain(|d| !matches!(gate(home, d), Gate::Closed));
    if all.len() < before {
        write(home, &all)?;
    }
    Ok(())
}

/// The next delivery that may leave right now, with what it carries.
fn next(
    home: &Path,
    lane: impl Fn(&Lane) -> bool,
    waits: bool,
) -> Result<Option<(Delivery, Zeroizing<Vec<u8>>)>> {
    sweep(home)?;
    let _lock = library_lock(home)?;
    let mut all = read(home)?;
    let time = now();
    for i in 0..all.len() {
        if !lane(&all[i].lane) || (waits && all[i].due > time) {
            continue;
        }
        let Gate::Open(mut content) = gate(home, &all[i]) else {
            continue;
        };
        if all[i].attempts > 0 && all[i].sent.as_ref() != Some(&all[i].hash(&content)) {
            // The text was corrected since the last try. That is a new event,
            // because a retry has to repeat its bytes.
            all[i].id = match all[i].lane {
                Lane::Vault => blob_name()?,
                Lane::Agent(_) => uuid_v4(),
            };
            all[i].attempts = 0;
            let Gate::Open(fresh) = gate(home, &all[i]) else {
                continue;
            };
            content = fresh;
        }
        all[i].sent = Some(all[i].hash(&content));
        write(home, &all)?;
        return Ok(Some((all[i].clone(), content)));
    }
    Ok(None)
}

fn settle(home: &Path, d: &Delivery, outcome: Result<()>) -> Result<()> {
    let _lock = library_lock(home)?;
    let mut all = read(home)?;
    let Some(i) = all.iter().position(|o| o.id == d.id) else {
        return Ok(());
    };
    match outcome {
        Ok(()) => {
            all.remove(i);
        }
        // Not a failure of the target. The next look at the gate decides.
        Err("withheld") => return Ok(()),
        Err(_) => {
            all[i].attempts += 1;
            let tries = all[i].attempts;
            let wait = RETRY_WAITS.get(tries as usize - 1).copied();
            let due = now() + wait.unwrap_or(LONG_WAIT) as f64;
            all[i].due = due;
            if d.lane != Lane::Vault && tries >= MAX_ATTEMPTS {
                all.remove(i);
            }
            // The same target would refuse the others as well.
            for other in all.iter_mut().filter(|o| o.lane == d.lane) {
                other.due = other.due.max(due);
            }
        }
    }
    write(home, &all)
}

/// Under the session lock. A manual run does not wait for the next retry.
pub(super) fn dictations(
    home: &Path,
    pairing: &Pairing,
    now: bool,
    platform: &mut impl Platform,
) -> Result<usize> {
    let key = pairing.key.side(VAULT);
    let mut sent = 0;
    while let Some((d, bundle)) = next(home, |lane| *lane == Lane::Vault, !now)? {
        let blob = key.seal(&bundle)?;
        let permit = || still_wanted(home, &d);
        let outcome = Relay::new(platform, pairing, &key).deliver(&d.id, &blob, &permit);
        settle(home, &d, outcome)?;
        match outcome {
            Ok(()) => sent += 1,
            Err("withheld") => break,
            Err(code) => return Err(code),
        }
    }
    Ok(sent)
}

fn events(home: &Path, platform: &mut impl Platform) -> Result<usize> {
    let mut sent = 0;
    while let Some((d, body)) = next(home, |lane| *lane != Lane::Vault, true)? {
        let Some(endpoint) = webhook::Endpoint::load(home) else {
            break;
        };
        let permit = || still_wanted(home, &d);
        let answer = webhook::post(&endpoint, d.item.event(), &d.id, &body, platform, &permit);
        let outcome = answer.and_then(webhook::accepted);
        settle(home, &d, outcome)?;
        if outcome == Err("withheld") {
            break;
        }
        webhook::remember(home, &endpoint.id, answer)?;
        sent += usize::from(outcome.is_ok());
    }
    Ok(sent)
}

/// Sends what is due. `next` says in how many seconds to call again. `null`
/// waits for the next recording or a changed switch.
pub(super) fn deliver(home: &Path, platform: &mut impl Platform) -> Result<Value> {
    let mut sent = 0;
    let mut soonest = 0.;
    let lane = lock_file(&folder(home).join("agent.lock"))?;
    match lane.try_lock() {
        Ok(()) => {
            let res = events(home, platform);
            let _ = lane.unlock();
            sent += res?;
        }
        Err(_) => soonest = 2.,
    }
    if waiting_dictations(home) > 0 && paired(home) && !incognito(home) {
        let lane = session_lock(home)?;
        match lane.try_lock() {
            Ok(()) => {
                let pairing = pairing(home, platform);
                let res = pairing.map(|p| dictations(home, &p, false, platform).unwrap_or(0));
                let _ = lane.unlock();
                sent += res?;
            }
            Err(_) => soonest = 2.,
        }
    }
    let due = read(home)?.into_iter().map(|d| d.due).reduce(f64::min);
    let next = due
        .filter(|_| !incognito(home))
        .map(|due| (due - now()).max(soonest));
    Ok(json!({"sent":sent,"next":next}))
}
