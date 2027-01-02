use super::*;
use crate::{meetings::Store, Tell};
use base64::{engine::general_purpose::STANDARD, Engine};
use std::sync::Mutex;
use tell_core::{asr::MockAsr, fsutil::uuid_v4, glossary::GlossaryStore, snippets::SnippetStore};
use tell_win::sync as desktop;
use tempfile::{tempdir, TempDir};

mod interop;
mod lifecycle;
mod privacy;
mod texts;
mod transport;

#[derive(Default)]
struct Server {
    blobs: Vec<(String, Vec<u8>)>,
    uploads: Vec<(String, Vec<u8>)>,
    urls: Vec<String>,
    lose_reply: bool,
    page: Option<Value>,
    status: Option<u16>,
    get_status: Option<u16>,
}

struct Vault {
    pair: Pairing,
    desktop: desktop::SyncPairing,
    server: Mutex<Server>,
}

impl Vault {
    fn new() -> Self {
        let pair = Pairing::create(None).unwrap();
        let desktop = desktop::SyncPairing::from_uri(&pair.uri()).unwrap();
        Self {
            pair,
            desktop,
            server: Mutex::default(),
        }
    }

    fn server(&self) -> std::sync::MutexGuard<'_, Server> {
        self.server.lock().unwrap()
    }

    fn packet(&self, bundle: &Value) -> Value {
        let bytes = desktop::SyncEnvelope::seal_payload(
            &serde_json::to_vec(bundle).unwrap(),
            &self.desktop.key,
        )
        .unwrap();
        json!({"name":tsb1::blob_name().unwrap(),"data":STANDARD.encode(bytes)})
    }

    fn add(&self, packet: &Value) {
        let p: Packet = serde_json::from_value(packet.clone()).unwrap();
        let bytes = p.bytes().unwrap();
        self.server().blobs.push((p.name, bytes));
    }

    fn http(&self, url: &Url, bearer: &str, upload: Option<&[u8]>) -> Result<(u16, Vec<u8>)> {
        let mut server = self.server();
        assert_eq!(url.scheme(), "https");
        assert_eq!(url.origin().ascii_serialization(), tsb1::DEFAULT_RELAY);
        assert!(bearer == self.desktop.key.relay_token());
        assert!(!url.as_str().contains(bearer));
        let path = format!("/v1/vault/{}/blobs", self.desktop.key.vault_id());
        server.urls.push(url.to_string());
        if let Some(status) = server.status {
            return Ok((status, vec![]));
        }
        if url.path() == path {
            assert!(upload.is_none());
            let params: std::collections::BTreeMap<_, _> = url.query_pairs().collect();
            assert_eq!(params.len(), 2);
            assert_eq!(params["limit"], "500");
            let after: usize = params["after"].parse().unwrap();
            let items: Vec<_> = server
                .blobs
                .iter()
                .enumerate()
                .skip(after)
                .take(1)
                .map(|(i, (n, b))| json!({"seq":(i+1).to_string(),"size":b.len(),"name":n}))
                .collect();
            let next = after + items.len();
            let page = server.page.clone().unwrap_or_else(
                || json!({"items":items,"next":next.to_string(),"more":next<server.blobs.len()}),
            );
            return Ok((200, page.to_string().into_bytes()));
        }
        let name = url.path().strip_prefix(&format!("{path}/")).unwrap();
        assert!(tsb1::valid_name(name));
        assert!(url.query().is_none());
        let index = server.blobs.iter().position(|(n, _)| n == name);
        if let Some(blob) = upload {
            assert!(blob.starts_with(b"TSB1"));
            assert_ne!(name, format!("{}.tsb", tsb1::hex(&blob[4..20])));
            desktop::SyncEnvelope::open(blob, &self.desktop.key).unwrap();
            server.uploads.push((name.into(), blob.to_vec()));
            let (code, seq) = if let Some(i) = index {
                assert!(server.blobs[i].1 == blob);
                (200, i + 1)
            } else {
                server.blobs.push((name.into(), blob.to_vec()));
                (201, server.blobs.len())
            };
            if std::mem::take(&mut server.lose_reply) {
                return Err("network");
            }
            return Ok((
                code,
                json!({"seq":seq.to_string()}).to_string().into_bytes(),
            ));
        }
        if let Some(code) = server.get_status {
            return Ok((code, vec![]));
        }
        Ok(index
            .map(|i| (200, server.blobs[i].1.clone()))
            .unwrap_or((404, vec![])))
    }
}

impl desktop::RelayHttp for &Vault {
    fn request(
        &self,
        method: &str,
        url: &Url,
        bearer: &str,
        content_type: Option<&str>,
        body: &[u8],
    ) -> desktop::Result<(u32, Vec<u8>)> {
        let upload = match method {
            "PUT" => {
                assert_eq!(content_type, Some("application/octet-stream"));
                Some(body)
            }
            "GET" => {
                assert!(body.is_empty());
                None
            }
            _ => panic!("unexpected HTTP method"),
        };
        let (code, body) = self
            .http(url, bearer, upload)
            .map_err(|_| desktop::SyncError::Http(500))?;
        Ok((code.into(), body))
    }
}

struct Device<'a> {
    vault: &'a Vault,
    hardware_key: tsb1::Key,
    on_request: Option<Box<dyn FnOnce()>>,
    /// Runs once the connection for an upload stands.
    on_upload: Option<Box<dyn FnOnce()>>,
    refuse_keys: bool,
}

impl Platform for Device<'_> {
    fn wrap(&mut self, secret: &[u8]) -> Result<Vec<u8>> {
        if self.refuse_keys {
            return Err("keystore");
        }
        self.hardware_key.seal_replica(secret)
    }
    fn unwrap(&mut self, wrapped: &[u8]) -> Result<Zeroizing<Vec<u8>>> {
        if self.refuse_keys {
            return Err("keystore");
        }
        self.hardware_key
            .open_replica(wrapped)
            .map_err(|_| "keystore")
    }
    fn request(
        &mut self,
        url: &Url,
        bearer: &str,
        upload: Option<&[u8]>,
        permit: Permit,
    ) -> Result<(u16, Vec<u8>)> {
        if let Some(cb) = self.on_request.take() {
            cb();
        }
        if upload.is_some() {
            if let Some(cb) = self.on_upload.take() {
                cb();
            }
            if !permit() {
                return Err("withheld");
            }
        }
        self.vault.http(url, bearer, upload)
    }
    fn send(&mut self, _: &Outgoing, _: Permit) -> Result<u16> {
        panic!("every switch is off")
    }
}

struct Phone<'a> {
    dir: TempDir,
    tell: Tell,
    device: Device<'a>,
}

impl<'a> Phone<'a> {
    fn new(vault: &'a Vault) -> Self {
        let dir = tempdir().unwrap();
        let tell = Tell::open(dir.path()).unwrap();
        let device = Device {
            vault,
            hardware_key: Pairing::create(None).unwrap().key,
            on_request: None,
            on_upload: None,
            refuse_keys: false,
        };
        Self { dir, tell, device }
    }
    fn paired(vault: &'a Vault) -> Self {
        let mut p = Self::new(vault);
        let status = p
            .call(json!({"op":"syncPair","uri":vault.pair.uri()}))
            .unwrap();
        assert_eq!(status["vault"], vault.desktop.key.vault_id());
        assert!(status.get("uri").is_none());
        p
    }
    fn home(&self) -> &Path {
        self.dir.path()
    }
    fn call(&mut self, cmd: Value) -> Result<Value> {
        command(self.dir.path(), &cmd.to_string(), &mut self.device)
    }
    fn run(&mut self) -> Result<Value> {
        self.call(json!({"op":"syncRun"}))
    }
    fn export(&mut self) -> Vec<Value> {
        self.call(json!({"op":"syncExport"})).unwrap()["blobs"]
            .as_array()
            .unwrap()
            .clone()
    }
    fn import(&mut self, packets: &[Value]) -> Result<Value> {
        self.call(json!({"op":"syncImport","blobs":packets}))
    }
    fn replica_path(&self) -> std::path::PathBuf {
        self.home()
            .join("data/sync")
            .join(format!("{}.tsr", self.device.vault.pair.key.vault_id()))
    }
    fn state(&self) -> Value {
        let bytes = fs::read(self.replica_path()).unwrap();
        serde_json::from_slice(&self.device.vault.pair.key.open_replica(&bytes).unwrap()).unwrap()
    }
    fn save_state(&self, value: &Value) {
        let sealed = self
            .device
            .vault
            .pair
            .key
            .seal_replica(&serde_json::to_vec(value).unwrap())
            .unwrap();
        fs::write(self.replica_path(), sealed).unwrap();
    }
    fn local(&mut self, cmd: Value) -> Value {
        self.tell
            .request(serde_json::from_value(cmd).unwrap(), |_| {
                panic!("unexpected model load")
            })
            .unwrap()
    }
    fn record(&mut self, profile: &str, only: bool, label: &str) -> String {
        let id=self.local(json!({"op":"meetingStart","privacy_profile":profile,"local_only":only,"title":label,"consent":"verbal"}))["id"].as_str().unwrap().to_owned();
        self.tell.append(&id, &[2500; 8000]).unwrap();
        self.local(json!({"op":"meetingMark","id":id,"text":format!("mark-{label}")}));
        self.tell.append(&id, &[3500; 8000]).unwrap();
        self.local(json!({"op":"meetingStop","id":id}));
        let engine = MockAsr::text(&format!("text-{label}"));
        let cmd = serde_json::from_value(json!({"op":"meetingTranscribe","id":id})).unwrap();
        let m = self.tell.request(cmd, |_| Ok(&engine)).unwrap();
        assert_eq!(m["status"], "complete");
        id
    }
}

fn bundle(records: Vec<Value>) -> Value {
    json!({"id":uuid_v4(),"device":"test","records":records})
}

fn record(kind: &str, id: &str, counter: u64, payload: Option<&[u8]>) -> Value {
    let mut r = json!({"key":{"kind":kind,"id":id},"version":{"counter":counter,"device":"test"},"op":format!("test:{counter}")});
    if let Some(bytes) = payload {
        r["payload"] = json!(STANDARD.encode(bytes));
    }
    r
}

fn term(text: &str, counter: u64) -> Value {
    record(
        "glossaryTerm",
        &tell_core::glossary::heard_key(text),
        counter,
        Some(text.as_bytes()),
    )
}

#[test]
fn text_only_dictations_decode_but_do_not_accept_extra_fields() {
    let id = uuid_v4().to_uppercase();
    let mut d = json!({"id":id,"text":"example","createdAt":42,"sourceDevice":"iPhone"});
    for valid in [true, false] {
        let mut r = record("dictation", &id, 1, Some(d.to_string().as_bytes()));
        r["op"] = json!(id);
        r["version"]["device"] = json!("iPhone");
        let mut r: wire::Record = serde_json::from_value(r).unwrap();
        assert_eq!(r.validate().is_ok(), valid);
        d["audio"] = json!("forbidden");
    }
}
