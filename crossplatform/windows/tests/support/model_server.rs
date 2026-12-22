//! Echter HTTP-Server auf 127.0.0.1 mit einem synthetischen Modellpaket (Manifest + Parakeet-Dateinamen), für
//! `tests/win_integration.rs` und das Browser-Fixture `examples/model-ui-e2e.rs`. Verhalten zur Laufzeit umschaltbar:
//! Fehlerstatus für jede Anfrage, Tropfgeschwindigkeit, Verzögerung des Manifests, ausgetauschtes Manifest. Gezählt werden
//! Anfragen, Fortsetzungen per `Range` und gesendete Bytes der Modelldateien. Steuerbar auch per
//! `GET /__ctl?fail=503&drip=30&manifest_delay=500`.

#![allow(dead_code)]

use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    io::{BufRead, BufReader, Write},
    net::{SocketAddr, TcpListener, TcpStream},
    sync::{
        atomic::{AtomicU16, AtomicU64, AtomicUsize, Ordering},
        Arc, Mutex,
    },
    thread,
    time::Duration,
};

pub const MODEL_NAME: &str = "parakeet-tdt-0.6b-v3-int8";
const STEP: usize = 16 * 1024;
const MANIFEST_PATH: &str = "/m/manifest.json";

#[derive(Clone, Default)]
struct Shared {
    fail: Arc<AtomicU16>,
    drip_ms: Arc<AtomicU64>,
    manifest_delay_ms: Arc<AtomicU64>,
    hits: Arc<AtomicUsize>,
    range_hits: Arc<AtomicUsize>,
    bytes_sent: Arc<AtomicU64>,
    manifest: Arc<Mutex<Vec<u8>>>,
}

pub struct ModelServer {
    pub addr: SocketAddr,
    /// Statuscode für jede Anfrage (0 = normal ausliefern)
    pub fail: Arc<AtomicU16>,
    /// Pause in ms nach jedem 16-KiB-Stück der Modelldateien
    pub drip_ms: Arc<AtomicU64>,
    /// Pause in ms, bevor das Manifest ausgeliefert wird (Abbruch während des Manifest-Abrufs)
    pub manifest_delay_ms: Arc<AtomicU64>,
    /// Anfragen insgesamt (Manifest und Dateien)
    pub hits: Arc<AtomicUsize>,
    /// Anfragen mit `Range: bytes=<offset>-` und `offset > 0` (Fortsetzung statt Neustart)
    pub range_hits: Arc<AtomicUsize>,
    /// Gesendete Bytes der Modelldateien (ohne Manifest und Köpfe)
    pub bytes_sent: Arc<AtomicU64>,
    pub total_bytes: u64,
    manifest: Arc<Mutex<Vec<u8>>>,
}

impl ModelServer {
    /// `name` steht im Manifest (ein anderer Name als [`MODEL_NAME`] prüft die Ablehnung)
    pub fn start(name: &str, encoder_bytes: usize) -> Self {
        let mut files: HashMap<String, Vec<u8>> = HashMap::new();
        let sizes = [("encoder.int8.onnx", encoder_bytes), ("decoder.int8.onnx", 64 * 1024), ("joiner.int8.onnx", 32 * 1024), ("tokens.txt", 4096)];
        let mut entries = Vec::new();
        let mut seed = 0x9e37_79b9_7f4a_7c15u64;
        for (file, size) in sizes {
            let data: Vec<u8> = (0..size)
                .map(|_| {
                    seed ^= seed << 13;
                    seed ^= seed >> 7;
                    seed ^= seed << 17;
                    seed as u8
                })
                .collect();
            let sha: String = Sha256::digest(&data).iter().map(|b| format!("{b:02x}")).collect();
            entries.push(serde_json::json!({"path": file, "size": size, "sha256": sha}));
            files.insert(format!("/m/{file}"), data);
        }
        let total_bytes = sizes.iter().map(|(_, n)| *n as u64).sum();
        let shared = Shared::default();
        *shared.manifest.lock().unwrap() = serde_json::json!({"name": name, "files": entries}).to_string().into_bytes();
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let server = Self {
            addr,
            fail: shared.fail.clone(),
            drip_ms: shared.drip_ms.clone(),
            manifest_delay_ms: shared.manifest_delay_ms.clone(),
            hits: shared.hits.clone(),
            range_hits: shared.range_hits.clone(),
            bytes_sent: shared.bytes_sent.clone(),
            total_bytes,
            manifest: shared.manifest.clone(),
        };
        let files = Arc::new(files);
        thread::spawn(move || {
            for stream in listener.incoming().flatten() {
                let (files, shared) = (files.clone(), shared.clone());
                thread::spawn(move || {
                    let _ = serve(stream, &files, &shared);
                });
            }
        });
        server
    }

    pub fn manifest_url(&self) -> String {
        format!("http://{}{MANIFEST_PATH}", self.addr)
    }

    /// Das ausgelieferte Manifest als JSON
    pub fn manifest_json(&self) -> serde_json::Value {
        serde_json::from_slice(&self.manifest.lock().unwrap()).unwrap()
    }

    /// Liefert ab jetzt genau diese Bytes als Manifest aus
    pub fn set_manifest(&self, bytes: Vec<u8>) {
        *self.manifest.lock().unwrap() = bytes;
    }

    /// SHA-256 (Hex) der Manifest-Bytes, wie sie ausgeliefert werden
    pub fn manifest_sha256(&self) -> String {
        Sha256::digest(&*self.manifest.lock().unwrap()).iter().map(|b| format!("{b:02x}")).collect()
    }
}

fn serve(stream: TcpStream, files: &HashMap<String, Vec<u8>>, s: &Shared) -> std::io::Result<()> {
    stream.set_read_timeout(Some(Duration::from_secs(5)))?;
    let mut reader = BufReader::new(stream.try_clone()?);
    let mut first = String::new();
    reader.read_line(&mut first)?;
    let mut range = None;
    loop {
        let mut line = String::new();
        if reader.read_line(&mut line)? == 0 || line.trim().is_empty() {
            break;
        }
        if let Some(v) = line.to_ascii_lowercase().strip_prefix("range: bytes=") {
            range = v.trim().trim_end_matches('-').parse::<usize>().ok();
        }
    }
    let path = first.split_whitespace().nth(1).unwrap_or("/").to_string();
    let mut out = stream;
    if let Some(query) = path.strip_prefix("/__ctl?") {
        for pair in query.split('&') {
            match pair.split_once('=') {
                Some(("fail", v)) => s.fail.store(v.parse().unwrap_or(0), Ordering::SeqCst),
                Some(("drip", v)) => s.drip_ms.store(v.parse().unwrap_or(0), Ordering::SeqCst),
                Some(("manifest_delay", v)) => s.manifest_delay_ms.store(v.parse().unwrap_or(0), Ordering::SeqCst),
                _ => {}
            }
        }
        let body = format!(
            "{{\"fail\":{},\"drip\":{},\"hits\":{},\"rangeHits\":{},\"bytesSent\":{}}}",
            s.fail.load(Ordering::SeqCst),
            s.drip_ms.load(Ordering::SeqCst),
            s.hits.load(Ordering::SeqCst),
            s.range_hits.load(Ordering::SeqCst),
            s.bytes_sent.load(Ordering::SeqCst)
        );
        return write!(out, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nAccess-Control-Allow-Origin: *\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len());
    }
    s.hits.fetch_add(1, Ordering::SeqCst);
    let code = s.fail.load(Ordering::SeqCst);
    if code != 0 {
        return write!(out, "HTTP/1.1 {code} Fehler\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
    }
    let is_manifest = path == MANIFEST_PATH;
    let data = if is_manifest {
        let delay = s.manifest_delay_ms.load(Ordering::SeqCst);
        if delay > 0 {
            thread::sleep(Duration::from_millis(delay));
        }
        s.manifest.lock().unwrap().clone()
    } else {
        match files.get(&path) {
            Some(d) => d.clone(),
            None => return write!(out, "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"),
        }
    };
    let start = range.filter(|s| *s < data.len()).unwrap_or(0);
    if start > 0 {
        s.range_hits.fetch_add(1, Ordering::SeqCst);
        write!(out, "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes {start}-{}/{}\r\n", data.len() - 1, data.len())?;
    } else {
        write!(out, "HTTP/1.1 200 OK\r\n")?;
    }
    write!(out, "Content-Length: {}\r\nConnection: close\r\n\r\n", data.len() - start)?;
    for chunk in data[start..].chunks(STEP) {
        out.write_all(chunk)?;
        if !is_manifest {
            s.bytes_sent.fetch_add(chunk.len() as u64, Ordering::SeqCst);
            let wait = s.drip_ms.load(Ordering::SeqCst);
            if wait > 0 {
                thread::sleep(Duration::from_millis(wait));
            }
        }
    }
    out.flush()
}
