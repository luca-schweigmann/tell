//! Erststart-Download des Sprachmodells gegen einen echten HTTP-Server auf 127.0.0.1 (eigene TCP-Verbindungen, keine
//! Attrappen im Downloader): synthetisches Modellpaket, Fortschritt, SHA-256, atomare Ablage, manipulierter Hash,
//! Verbindungsabbruch mit Wiederaufnahme, Abbruch durch den Nutzer, stiller Server, kein Netz, Proxy.

use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    fs,
    io::{BufRead, BufReader, Write},
    net::{SocketAddr, TcpListener, TcpStream},
    path::Path,
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc, Mutex,
    },
    thread,
    time::{Duration, Instant},
};
use tell_win::model_download::{
    discard_partial, is_installed, staging_dir, verify_installed, FailReason, HttpTransport, ModelDownloader, ModelFile,
    ModelManifest, ModelSource, RetryPolicy, State, INSTALLED_MARKER,
};

const NAME: &str = "parakeet-tdt-0.6b-v3-int8";

/// Wie der Testserver eine Datei ausliefert
#[derive(Clone, Copy, Debug)]
enum Fault {
    None,
    /// Erste Anfrage: nach so vielen Bytes Verbindung kappen
    DropOnce(usize),
    /// Ein Byte gekippt (immer)
    Corrupt,
    /// Kopf senden, dann schweigen
    Stall,
    /// Langsam tropfen lassen: 4 KiB je Schritt
    Drip(Duration),
    /// `Range` ignorieren und immer die ganze Datei mit 200 senden
    IgnoreRange,
    /// Mehr Bytes als das Manifest nennt (Content-Length passt zu den Bytes)
    Oversize,
    /// Mehr Bytes als das Manifest nennt, ohne `Content-Length` (Ende erst beim Schließen der Verbindung)
    OversizeNoLength,
    /// Jede Anfrage mit `Range` bekommt `416 Range Not Satisfiable`, ohne `Range` die ganze Datei
    RangeNotSatisfiable,
    /// Kopfzeile ohne `\n`, die nie endet (1 MiB, dann schweigen)
    EndlessHeaderLine,
    /// `chunked` mit einer Größenzeile ohne `\n`, die nie endet
    EndlessChunkLine,
    Status(u16),
}

struct Loopback {
    addr: SocketAddr,
    /// Kopf jeder Anfrage (erste Zeile und `Range`), in Ankunftsreihenfolge
    log: Arc<Mutex<Vec<String>>>,
    stop: Arc<AtomicBool>,
}

impl Loopback {
    fn start(files: HashMap<String, (Vec<u8>, Fault)>) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let log = Arc::new(Mutex::new(Vec::new()));
        let stop = Arc::new(AtomicBool::new(false));
        let files = Arc::new(files);
        let seen: Arc<Mutex<HashMap<String, usize>>> = Arc::default();
        let (log2, stop2) = (log.clone(), stop.clone());
        thread::spawn(move || {
            for stream in listener.incoming().flatten() {
                if stop2.load(Ordering::SeqCst) {
                    break;
                }
                let (files, seen, log, stop) = (files.clone(), seen.clone(), log2.clone(), stop2.clone());
                thread::spawn(move || {
                    let _ = serve(stream, &files, &seen, &log, &stop);
                });
            }
        });
        Self { addr, log, stop }
    }

    fn base(&self) -> String {
        format!("http://{}/models/{NAME}", self.addr)
    }

    fn requests(&self) -> Vec<String> {
        self.log.lock().unwrap().clone()
    }
}

impl Drop for Loopback {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
        let _ = TcpStream::connect(self.addr);
    }
}

fn serve(
    stream: TcpStream,
    files: &HashMap<String, (Vec<u8>, Fault)>,
    seen: &Mutex<HashMap<String, usize>>,
    log: &Mutex<Vec<String>>,
    stop: &AtomicBool,
) -> std::io::Result<()> {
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
    let target = first.split_whitespace().nth(1).unwrap_or("/").to_string();
    log.lock().unwrap().push(format!("{} range={range:?}", first.trim_end()));
    // Absolute Form (über Proxy) auf den Pfad kürzen
    let path = match target.strip_prefix("http://") {
        Some(rest) => rest.find('/').map_or("/".to_string(), |i| rest[i..].to_string()),
        None => target,
    };
    let name = path.rsplit('/').next().unwrap_or("").to_string();
    let mut out = stream;
    let Some((body, fault)) = files.get(&name) else {
        out.write_all(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")?;
        return Ok(());
    };
    let count = {
        let mut seen = seen.lock().unwrap();
        let c = seen.entry(name.clone()).or_default();
        *c += 1;
        *c
    };
    let mut body = body.clone();
    match fault {
        Fault::Status(code) => {
            write!(out, "HTTP/1.1 {code} Fehler\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")?;
            return Ok(());
        }
        Fault::Corrupt => {
            let mid = body.len() / 2;
            body[mid] ^= 0x5a;
        }
        Fault::Oversize | Fault::OversizeNoLength => body.extend_from_slice(b"Zusatz"),
        Fault::RangeNotSatisfiable if range.is_some() => {
            write!(out, "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */{}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", body.len())?;
            return Ok(());
        }
        Fault::EndlessHeaderLine | Fault::EndlessChunkLine => {
            let (head, filler): (&[u8], u8) = match fault {
                Fault::EndlessHeaderLine => (b"HTTP/1.1 200 OK\r\nX-Endlos: ", b'a'),
                _ => (b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n", b'0'),
            };
            out.write_all(head)?;
            let block = vec![filler; 64 * 1024];
            for _ in 0..16 {
                if out.write_all(&block).is_err() {
                    return Ok(());
                }
            }
            while !stop.load(Ordering::SeqCst) {
                thread::sleep(Duration::from_millis(20));
            }
            return Ok(());
        }
        _ => {}
    }
    let start = match (fault, range) {
        (Fault::IgnoreRange, _) | (_, None) => 0,
        (_, Some(r)) => r.min(body.len()),
    };
    let slice = &body[start..];
    if let Fault::OversizeNoLength = fault {
        out.write_all(b"HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n")?;
        out.write_all(&body)?;
        return Ok(());
    }
    if start > 0 {
        write!(
            out,
            "HTTP/1.1 206 Partial Content\r\nContent-Length: {}\r\nContent-Range: bytes {start}-{}/{}\r\nConnection: close\r\n\r\n",
            slice.len(),
            body.len() - 1,
            body.len()
        )?;
    } else {
        write!(out, "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n", slice.len())?;
    }
    match *fault {
        Fault::DropOnce(n) if count == 1 => {
            out.write_all(&slice[..n.min(slice.len())])?;
            out.flush()?;
            // Verbindung hart schließen, mitten in der Datei
            drop(out);
        }
        Fault::Stall => {
            out.write_all(&slice[..1024.min(slice.len())])?;
            while !stop.load(Ordering::SeqCst) {
                thread::sleep(Duration::from_millis(20));
            }
        }
        Fault::Drip(pause) => {
            for chunk in slice.chunks(4096) {
                if out.write_all(chunk).is_err() {
                    break;
                }
                thread::sleep(pause);
            }
        }
        _ => out.write_all(slice)?,
    }
    Ok(())
}

/// Deterministische Pseudo-Zufallsbytes, damit Kompression oder Muster nichts verdecken
fn synthetic(seed: u64, len: usize) -> Vec<u8> {
    let mut x = seed | 1;
    (0..len)
        .map(|_| {
            x ^= x << 13;
            x ^= x >> 7;
            x ^= x << 17;
            (x >> 24) as u8
        })
        .collect()
}

fn sha(bytes: &[u8]) -> String {
    Sha256::digest(bytes).iter().map(|b| format!("{b:02x}")).collect()
}

/// Synthetisches Modellpaket in der Form des echten (Encoder groß, Decoder, Joiner, Tokens, Hinweis)
fn package() -> Vec<(String, Vec<u8>)> {
    vec![
        ("encoder.int8.onnx".into(), synthetic(1, 640 * 1024 + 7)),
        ("decoder.int8.onnx".into(), synthetic(2, 96 * 1024)),
        ("joiner.int8.onnx".into(), synthetic(3, 48 * 1024 + 3)),
        ("tokens.txt".into(), "<blk> 0\n▁der 1\n▁die 2\n▁und 3\nä 4\n".repeat(50).into_bytes()),
        ("NOTICE.txt".into(), b"CC-BY-4.0, synthetisch fuer den Test\n".to_vec()),
    ]
}

fn manifest(files: &[(String, Vec<u8>)]) -> ModelManifest {
    ModelManifest {
        name: NAME.into(),
        files: files.iter().map(|(p, b)| ModelFile { path: p.clone(), size: b.len() as u64, sha256: sha(b), url: None }).collect(),
    }
}

fn server(files: &[(String, Vec<u8>)], faults: &[(&str, Fault)]) -> Loopback {
    let faults: HashMap<&str, Fault> = faults.iter().copied().collect();
    Loopback::start(files.iter().map(|(p, b)| (p.clone(), (b.clone(), faults.get(p.as_str()).copied().unwrap_or(Fault::None)))).collect())
}

fn transport() -> Arc<HttpTransport> {
    Arc::new(HttpTransport::new().with_timeouts(Duration::from_secs(2), Duration::from_millis(600)))
}

fn fast_retry(attempts: u32) -> RetryPolicy {
    RetryPolicy { attempts, backoff: Duration::from_millis(10), max_backoff: Duration::from_millis(50) }
}

/// Downloader, der jeden Zustand mitschreibt
fn downloader(retry: RetryPolicy) -> (ModelDownloader, Arc<Mutex<Vec<State>>>) {
    let seen = Arc::new(Mutex::new(Vec::new()));
    let s = seen.clone();
    let dl = ModelDownloader::new(transport()).with_retry(retry).with_listener(move |st: &State| s.lock().unwrap().push(st.clone()));
    (dl, seen)
}

/// Alle Dateien unter `dir`, rekursiv
fn files_in(dir: &Path) -> Vec<String> {
    let mut out = Vec::new();
    if let Ok(entries) = fs::read_dir(dir) {
        for e in entries.flatten() {
            let p = e.path();
            if p.is_dir() {
                out.extend(files_in(&p));
            } else {
                out.push(p.to_string_lossy().into_owned());
            }
        }
    }
    out.sort();
    out
}

/// Zustandsfolge ohne die vielen Fortschrittsschritte
fn phases(states: &[State]) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    for s in states {
        let name = match s {
            State::Downloading { .. } => "Downloading".to_string(),
            State::Failed(r) => format!("Failed({r:?})"),
            other => format!("{other:?}"),
        };
        if out.last() != Some(&name) {
            out.push(name);
        }
    }
    out
}

fn assert_installed_exactly(root: &Path, files: &[(String, Vec<u8>)]) {
    let dir = root.join(NAME);
    for (p, b) in files {
        assert_eq!(fs::read(dir.join(p)).unwrap(), *b, "{p} byte-gleich am Ziel");
    }
    let mut want: Vec<String> = files.iter().map(|(p, _)| dir.join(p).to_string_lossy().into_owned()).collect();
    want.push(dir.join(INSTALLED_MARKER).to_string_lossy().into_owned());
    want.sort();
    assert_eq!(files_in(&dir), want, "am Ziel liegen genau die Modelldateien und die Markierung");
    assert!(!staging_dir(root, NAME).exists(), "kein Bereitstellungsordner übrig");
}

#[test]
fn downloads_verifies_and_installs_atomically() {
    let files = package();
    let srv = server(&files, &[]);
    let root = tempfile::tempdir().unwrap();
    let m = manifest(&files);
    assert!(!is_installed(root.path(), &m));
    let (dl, seen) = downloader(RetryPolicy::none());
    let source = ModelSource { base_url: srv.base(), manifest: m.clone() };
    assert_eq!(dl.install(&source, root.path()), State::Ready);
    assert_eq!(dl.state(), State::Ready);
    assert!(!dl.is_running());

    let seen = seen.lock().unwrap().clone();
    assert_eq!(phases(&seen), ["Downloading", "Verifying", "Installing", "Ready"]);
    // Fortschritt: monoton, Gesamtgröße fest, endet bei 100 %
    let progress: Vec<(u64, u64)> = seen.iter().filter_map(|s| if let State::Downloading { done, total } = s { Some((*done, *total)) } else { None }).collect();
    assert!(progress.len() > 10, "Fortschritt in vielen Schritten, nicht nur am Ende: {}", progress.len());
    assert!(progress.windows(2).all(|w| w[0].0 <= w[1].0 && w[0].1 == w[1].1));
    assert_eq!(progress.last().unwrap(), &(m.total_bytes(), m.total_bytes()));

    assert_installed_exactly(root.path(), &files);
    assert!(is_installed(root.path(), &m));
    verify_installed(root.path(), &m).unwrap();
    assert_eq!(srv.requests().len(), files.len(), "jede Datei genau einmal geladen");

    // Ein zweiter Lauf (Reparatur) ersetzt die Installation in einem Schritt und lässt nichts liegen
    assert_eq!(dl.install(&source, root.path()), State::Ready);
    assert_installed_exactly(root.path(), &files);
    let leftovers: Vec<_> = fs::read_dir(root.path()).unwrap().flatten().map(|e| e.file_name().to_string_lossy().into_owned()).collect();
    assert_eq!(leftovers, [NAME], "kein .old- oder .download-Ordner neben dem Modell");
}

#[test]
fn tampered_hash_fails_closed_and_leaves_no_bad_file() {
    let files = package();
    let srv = server(&files, &[("decoder.int8.onnx", Fault::Corrupt)]);
    let root = tempfile::tempdir().unwrap();
    let m = manifest(&files);
    let (dl, seen) = downloader(fast_retry(2));
    let end = dl.install(&ModelSource { base_url: srv.base(), manifest: m.clone() }, root.path());
    assert_eq!(end, State::Failed(FailReason::Checksum { file: "decoder.int8.onnx".into() }));
    assert_eq!(end.to_json()["reason"], "checksum");
    // Zwei Versuche (Prüfsummenfehler gilt als vorübergehend), beide scheitern an derselben Datei
    let fails = seen.lock().unwrap().iter().filter(|s| matches!(s, State::Failed(_))).count();
    assert_eq!(fails, 2);
    assert!(!root.path().join(NAME).exists(), "Zielordner existiert nicht");
    assert!(!is_installed(root.path(), &m));
    // Fail-closed: keine Datei mit falschem Hash, weder am Ziel noch in der Bereitstellung
    for path in files_in(root.path()) {
        let bytes = fs::read(&path).unwrap();
        let name = Path::new(&path).file_name().unwrap().to_string_lossy().into_owned();
        if let Some(f) = m.files.iter().find(|f| f.path == name) {
            assert_eq!(sha(&bytes), f.sha256, "{path} liegt mit falschem Hash herum");
        }
        assert!(!path.contains("decoder"), "manipulierte Datei {path} wurde nicht gelöscht");
    }
    // Der zweite Versuch lud nur die verworfene Datei neu
    let decoder_requests = srv.requests().iter().filter(|r| r.contains("decoder")).count();
    assert_eq!((decoder_requests, srv.requests().len()), (2, files.len() + 1));
    discard_partial(root.path(), NAME).unwrap();
    assert!(files_in(root.path()).is_empty());
}

#[test]
fn dropped_connection_resumes_with_range_and_succeeds() {
    let files = package();
    let cut = 300 * 1024;
    let srv = server(&files, &[("encoder.int8.onnx", Fault::DropOnce(cut))]);
    let root = tempfile::tempdir().unwrap();
    let m = manifest(&files);
    let (dl, seen) = downloader(fast_retry(3));
    assert_eq!(dl.install(&ModelSource { base_url: srv.base(), manifest: m.clone() }, root.path()), State::Ready);
    let phases = phases(&seen.lock().unwrap());
    assert!(phases[1].starts_with("Failed(Network"), "erst Abbruch, dann neuer Versuch: {phases:?}");
    assert_eq!(phases.last().unwrap(), "Ready");
    let encoder: Vec<String> = srv.requests().into_iter().filter(|r| r.contains("encoder")).collect();
    assert_eq!(encoder.len(), 2, "{encoder:?}");
    assert!(encoder[0].ends_with("range=None"));
    assert!(encoder[1].ends_with(&format!("range=Some({cut})")), "Wiederaufnahme ab dem Abbruch: {}", encoder[1]);
    assert_installed_exactly(root.path(), &files);
    verify_installed(root.path(), &m).unwrap();
}

#[test]
fn manual_retry_after_failure_resumes_and_skips_finished_files() {
    let files = package();
    let srv = server(&files, &[("joiner.int8.onnx", Fault::DropOnce(10 * 1024))]);
    let root = tempfile::tempdir().unwrap();
    let m = manifest(&files);
    let (dl, _) = downloader(RetryPolicy::none());
    let source = ModelSource { base_url: srv.base(), manifest: m.clone() };
    let first = dl.install(&source, root.path());
    assert!(matches!(first, State::Failed(FailReason::Network(_))), "{first:?}");
    assert_eq!(first.to_json()["retryable"], true);
    assert!(!root.path().join(NAME).exists());
    // „Erneut versuchen“ in der Oberfläche
    assert_eq!(dl.install(&source, root.path()), State::Ready);
    let per_file = |n: &str| srv.requests().iter().filter(|r| r.contains(n)).count();
    assert_eq!(per_file("encoder"), 1, "fertige Dateien werden nicht neu geladen");
    assert_eq!(per_file("joiner"), 2);
    assert_installed_exactly(root.path(), &files);
}

#[test]
fn server_without_range_support_restarts_the_file_cleanly() {
    let files = package();
    let srv = server(&files, &[("encoder.int8.onnx", Fault::IgnoreRange)]);
    let root = tempfile::tempdir().unwrap();
    let m = manifest(&files);
    // Angefangene Datei aus einem früheren Lauf, mit falschem Inhalt
    let staging = staging_dir(root.path(), NAME);
    fs::create_dir_all(&staging).unwrap();
    fs::write(staging.join("encoder.int8.onnx.part"), vec![0xAA; 4096]).unwrap();
    let (dl, _) = downloader(RetryPolicy::none());
    assert_eq!(dl.install(&ModelSource { base_url: srv.base(), manifest: m.clone() }, root.path()), State::Ready);
    assert_installed_exactly(root.path(), &files);
}

#[test]
fn cancel_returns_to_idle_quickly_without_touching_the_target() {
    let files = package();
    let srv = server(&files, &[("encoder.int8.onnx", Fault::Drip(Duration::from_millis(30)))]);
    let root = tempfile::tempdir().unwrap();
    let m = manifest(&files);
    let (dl, seen) = downloader(fast_retry(3));
    let dl = Arc::new(dl);
    let worker = dl.clone();
    let source = ModelSource { base_url: srv.base(), manifest: m.clone() };
    let (src2, root2) = (source.clone(), root.path().to_path_buf());
    let handle = thread::spawn(move || worker.install(&src2, &root2));
    // Warten, bis wirklich Bytes fließen
    let deadline = Instant::now() + Duration::from_secs(10);
    while !matches!(dl.state(), State::Downloading { done, .. } if done > 8 * 1024) {
        assert!(Instant::now() < deadline, "Download startet nicht: {:?}", dl.state());
        thread::sleep(Duration::from_millis(5));
    }
    // Zweiter Start während des Laufs startet nichts doppelt
    assert!(matches!(dl.install(&source, root.path()), State::Downloading { .. }));
    let asked = Instant::now();
    dl.cancel();
    let end = handle.join().unwrap();
    let took = asked.elapsed();
    assert_eq!(end, State::Idle);
    assert_eq!(dl.state(), State::Idle);
    assert!(!dl.is_running());
    assert!(took < Duration::from_secs(2), "Abbruch dauerte {took:?}");
    let phases = phases(&seen.lock().unwrap());
    assert_eq!(phases, ["Downloading", "Cancelled", "Idle"]);
    assert!(!root.path().join(NAME).exists(), "Abbruch legt nichts am Ziel ab");
    // Danach geht es normal weiter (der Testserver tropft weiter, darum ohne Tropfen neu)
    drop(srv);
    let fresh = server(&files, &[]);
    let source = ModelSource { base_url: fresh.base(), manifest: m.clone() };
    assert_eq!(dl.install(&source, root.path()), State::Ready);
    assert_installed_exactly(root.path(), &files);
}

#[test]
fn silent_server_times_out_instead_of_hanging() {
    let files = package();
    let srv = server(&files, &[("encoder.int8.onnx", Fault::Stall)]);
    let root = tempfile::tempdir().unwrap();
    let (dl, _) = downloader(fast_retry(2));
    let started = Instant::now();
    let end = dl.install(&ModelSource { base_url: srv.base(), manifest: manifest(&files) }, root.path());
    let took = started.elapsed();
    assert_eq!(end, State::Failed(FailReason::Timeout));
    assert!(!dl.state().is_running() && !dl.is_running());
    // 2 Versuche × 600 ms Lese-Zeitgrenze plus Wartezeit, mit Luft für langsame Prüfrechner
    assert!(took < Duration::from_secs(5), "Zeitgrenze greift nicht: {took:?}");
    assert!(!root.path().join(NAME).exists());
}

#[test]
fn no_network_fails_fast_and_cleanly() {
    // Port belegen und sofort freigeben: dort hört niemand mehr zu (Verbindung abgelehnt)
    let closed = TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap();
    let files = package();
    let root = tempfile::tempdir().unwrap();
    // Ein Versuch: Windows wiederholt den Verbindungsaufbau zu einem geschlossenen Loopback-Port selbst (1–2 s), mehrere
    // Versuche machten den Test dort zeitabhängig. Das Wiederholen selbst prüfen die Tests mit `fast_retry`.
    let (dl, seen) = downloader(RetryPolicy::none());
    let started = Instant::now();
    let end = dl.install(&ModelSource { base_url: format!("http://{closed}/m"), manifest: manifest(&files) }, root.path());
    // Windows meldet den geschlossenen Port je nach Rechner als abgelehnt oder erst nach der Zeitgrenze des Transports
    let expected = match &end {
        State::Failed(FailReason::Network(_)) => "Keine Verbindung",
        State::Failed(FailReason::Timeout) => "antwortet nicht mehr",
        _ => panic!("{end:?}"),
    };
    // Obergrenze: Verbindungs-Zeitgrenze des Transports (2 s) plus Luft
    assert!(started.elapsed() < Duration::from_secs(5), "{:?}", started.elapsed());
    assert_eq!(seen.lock().unwrap().iter().filter(|s| matches!(s, State::Failed(_))).count(), 1, "ein Versuch");
    assert!(!root.path().join(NAME).exists());
    assert!(end.to_json()["message"].as_str().unwrap().contains(expected));
}

#[test]
fn http_errors_are_final_or_retried_by_kind() {
    let files = package();
    let root = tempfile::tempdir().unwrap();
    let m = manifest(&files);
    let srv = server(&files, &[("tokens.txt", Fault::Status(404))]);
    let (dl, _) = downloader(fast_retry(4));
    assert_eq!(dl.install(&ModelSource { base_url: srv.base(), manifest: m.clone() }, root.path()), State::Failed(FailReason::Http(404)));
    assert_eq!(srv.requests().iter().filter(|r| r.contains("tokens")).count(), 1, "404 wird nicht wiederholt");

    let srv = server(&files, &[("tokens.txt", Fault::Status(503))]);
    let (dl, _) = downloader(fast_retry(3));
    assert_eq!(dl.install(&ModelSource { base_url: srv.base(), manifest: m.clone() }, root.path()), State::Failed(FailReason::Http(503)));
    assert_eq!(srv.requests().iter().filter(|r| r.contains("tokens")).count(), 3, "503 wird wiederholt");
    assert!(!root.path().join(NAME).exists());
}

#[test]
fn oversized_file_is_rejected_before_it_lands() {
    let files = package();
    let srv = server(&files, &[("joiner.int8.onnx", Fault::Oversize)]);
    let root = tempfile::tempdir().unwrap();
    let (dl, _) = downloader(RetryPolicy::none());
    let end = dl.install(&ModelSource { base_url: srv.base(), manifest: manifest(&files) }, root.path());
    assert!(matches!(&end, State::Failed(FailReason::Size { file, .. }) if file == "joiner.int8.onnx"), "{end:?}");
    assert!(files_in(root.path()).iter().all(|p| !p.contains("joiner")), "{:?}", files_in(root.path()));
}

#[test]
fn http_proxy_gets_absolute_form_requests() {
    let files = package();
    let proxy = server(&files, &[]);
    let root = tempfile::tempdir().unwrap();
    let m = manifest(&files);
    // Der Host existiert nicht: ohne Proxy käme keine Verbindung zustande
    let source = ModelSource { base_url: format!("http://models.tell.invalid/m/{NAME}"), manifest: m.clone() };
    let transport = HttpTransport::new()
        .with_timeouts(Duration::from_secs(2), Duration::from_millis(600))
        .with_env_proxy(&|k| (k == "HTTP_PROXY").then(|| format!("http://{}", proxy.addr)));
    let dl = ModelDownloader::new(Arc::new(transport)).with_retry(RetryPolicy::none());
    assert_eq!(dl.install(&source, root.path()), State::Ready);
    let requests = proxy.requests();
    assert!(requests.iter().all(|r| r.starts_with("GET http://models.tell.invalid/m/")), "{requests:?}");
    assert_installed_exactly(root.path(), &files);
}

#[test]
fn tampered_installation_is_detected_later() {
    let files = package();
    let srv = server(&files, &[]);
    let root = tempfile::tempdir().unwrap();
    let m = manifest(&files);
    let (dl, _) = downloader(RetryPolicy::none());
    assert_eq!(dl.install(&ModelSource { base_url: srv.base(), manifest: m.clone() }, root.path()), State::Ready);
    // Gleiche Größe, anderer Inhalt: der schnelle Start-Check sieht das nicht, die gründliche Prüfung schon
    let path = root.path().join(NAME).join("encoder.int8.onnx");
    let mut bytes = fs::read(&path).unwrap();
    bytes[100] ^= 1;
    fs::write(&path, &bytes).unwrap();
    assert!(is_installed(root.path(), &m));
    assert_eq!(verify_installed(root.path(), &m), Err(FailReason::Checksum { file: "encoder.int8.onnx".into() }));
    // Fehlt eine Datei oder stimmt die Größe nicht, ist das Modell nicht installiert
    fs::remove_file(root.path().join(NAME).join("tokens.txt")).unwrap();
    assert!(!is_installed(root.path(), &m));
    // Ein anderes Manifest (neue Modellfassung) gilt ebenfalls als nicht installiert
    let mut newer = m.clone();
    newer.files[0].sha256 = "0".repeat(64);
    assert!(!is_installed(root.path(), &newer));
}

#[test]
fn invalid_manifest_never_touches_the_disk() {
    let root = tempfile::tempdir().unwrap();
    let bad = ModelManifest { name: NAME.into(), files: vec![ModelFile { path: "../../evil.exe".into(), size: 1, sha256: "0".repeat(64), url: None }] };
    let (dl, _) = downloader(fast_retry(3));
    let end = dl.install(&ModelSource { base_url: "http://127.0.0.1:9/m".into(), manifest: bad }, root.path());
    assert!(matches!(end, State::Failed(FailReason::Manifest(_))), "{end:?}");
    assert!(files_in(root.path()).is_empty());
    assert!(fs::read_dir(root.path()).unwrap().next().is_none());
    // ManifestOut von fetch-model.ps1 hat genau dieses Format
    let json = serde_json::to_string(&manifest(&package())).unwrap();
    assert_eq!(ModelManifest::parse(&json).unwrap(), manifest(&package()));
}

#[test]
fn range_not_satisfiable_discards_the_rest_and_restarts_once_from_zero() {
    let files = package();
    let srv = server(&files, &[("encoder.int8.onnx", Fault::RangeNotSatisfiable)]);
    let root = tempfile::tempdir().unwrap();
    let m = manifest(&files);
    // Rest aus einem früheren Lauf, den der Server nicht (mehr) fortsetzen kann
    let staging = staging_dir(root.path(), NAME);
    fs::create_dir_all(&staging).unwrap();
    fs::write(staging.join("encoder.int8.onnx.part"), vec![0xAA; 4096]).unwrap();
    let (dl, seen) = downloader(RetryPolicy::none());
    assert_eq!(dl.install(&ModelSource { base_url: srv.base(), manifest: m.clone() }, root.path()), State::Ready);
    let encoder: Vec<String> = srv.requests().into_iter().filter(|r| r.contains("encoder")).collect();
    assert_eq!(encoder.len(), 2, "{encoder:?}");
    assert!(encoder[0].ends_with("range=Some(4096)"), "{}", encoder[0]);
    assert!(encoder[1].ends_with("range=None"), "Neustart ab Byte 0: {}", encoder[1]);
    assert!(!phases(&seen.lock().unwrap()).iter().any(|p| p.starts_with("Failed")), "416 führt nicht zu Failed");
    assert_installed_exactly(root.path(), &files);
    verify_installed(root.path(), &m).unwrap();
}

#[test]
fn endless_header_line_fails_fast_without_filling_memory() {
    let files = package();
    let srv = server(&files, &[("encoder.int8.onnx", Fault::EndlessHeaderLine)]);
    let root = tempfile::tempdir().unwrap();
    let (dl, _) = downloader(RetryPolicy::none());
    let end = dl.install(&ModelSource { base_url: srv.base(), manifest: manifest(&files) }, root.path());
    // Ohne Grenze je Zeile käme hier erst nach der Lese-Zeitgrenze `Timeout` (oder bei endlosem Strom zu wenig Speicher)
    assert_eq!(end, State::Failed(FailReason::Network("Antwortkopf zu groß".into())));
    assert!(!root.path().join(NAME).exists());
}

#[test]
fn endless_chunk_size_line_fails_fast() {
    let files = package();
    let srv = server(&files, &[("encoder.int8.onnx", Fault::EndlessChunkLine)]);
    let root = tempfile::tempdir().unwrap();
    let (dl, _) = downloader(RetryPolicy::none());
    let end = dl.install(&ModelSource { base_url: srv.base(), manifest: manifest(&files) }, root.path());
    assert_eq!(end, State::Failed(FailReason::Network("InvalidData".into())));
    assert!(!root.path().join(NAME).exists());
}

#[test]
fn oversized_stream_without_content_length_is_cut_off() {
    let files = package();
    let srv = server(&files, &[("joiner.int8.onnx", Fault::OversizeNoLength)]);
    let root = tempfile::tempdir().unwrap();
    let (dl, _) = downloader(RetryPolicy::none());
    let end = dl.install(&ModelSource { base_url: srv.base(), manifest: manifest(&files) }, root.path());
    let joiner = files.iter().find(|(p, _)| p == "joiner.int8.onnx").unwrap().1.len() as u64;
    assert!(
        matches!(&end, State::Failed(FailReason::Size { file, expected, got }) if file == "joiner.int8.onnx" && *expected == joiner && *got > joiner),
        "{end:?}"
    );
    assert!(files_in(root.path()).iter().all(|p| !p.contains("joiner")), "{:?}", files_in(root.path()));
}

#[test]
fn finished_part_file_still_reports_full_progress() {
    let files = package();
    let srv = server(&files, &[]);
    let root = tempfile::tempdir().unwrap();
    let m = manifest(&files);
    // Letzte Datei liegt schon vollständig als `.part` (Abbruch zwischen letztem Byte und Umbenennen)
    let (last, bytes) = files.last().unwrap();
    let staging = staging_dir(root.path(), NAME);
    fs::create_dir_all(&staging).unwrap();
    fs::write(staging.join(format!("{last}.part")), bytes).unwrap();
    let (dl, seen) = downloader(RetryPolicy::none());
    assert_eq!(dl.install(&ModelSource { base_url: srv.base(), manifest: m.clone() }, root.path()), State::Ready);
    let seen = seen.lock().unwrap().clone();
    let at = seen.iter().position(|s| *s == State::Verifying).unwrap();
    assert_eq!(seen[at - 1], State::Downloading { done: m.total_bytes(), total: m.total_bytes() });
    assert!(srv.requests().iter().all(|r| !r.contains(last.as_str())), "fertiger Rest wird nicht neu geladen");
    assert_installed_exactly(root.path(), &files);
}
