//! Linux-Messung am nativen Erkenner ohne Dienst, Dateiausgabe und Nachbearbeitung.
//! `cargo run --release --features sherpa --example sherpa-rss -- MODELLORDNER WAV [WAV …]`

#[cfg(all(target_os = "linux", feature = "sherpa"))]
fn main() {
    use serde_json::json;
    use std::{env, fs, path::PathBuf, time::Instant};
    use tell_core::asr::{auto_threads, transcribe_long, AsrEngine, SherpaConfig, SherpaOnnxEngine};
    use tell_core::wav;

    let memory = || {
        let status = fs::read_to_string("/proc/self/status").unwrap();
        let kib = |key| -> u64 {
            status.lines().find_map(|line| line.strip_prefix(key)).unwrap().split_whitespace().next().unwrap().parse().unwrap()
        };
        json!({"VmRSS": kib("VmRSS:"), "VmHWM": kib("VmHWM:"), "VmSwap": kib("VmSwap:")})
    };
    let mut args = env::args_os().skip(1);
    let mut config = SherpaConfig::new(args.next().expect("Modellordner fehlt"));
    config.num_threads = auto_threads(0);
    assert!(args.len() > 0, "Testclip fehlt");
    let before = memory();
    let start = Instant::now();
    let engine = std::thread::spawn(move || SherpaOnnxEngine::new(&config)).join().unwrap().unwrap();
    let load_ms = start.elapsed().as_secs_f64() * 1000.0;
    let loaded = memory();
    engine.transcribe(&vec![0.0; 16_000], 16_000).unwrap();
    let warm = memory();
    let mut clips = Vec::new();
    for path in args.map(PathBuf::from) {
        let pcm = wav::read_f32(&path).unwrap();
        assert_eq!(pcm.sample_rate, 16_000);
        let start = Instant::now();
        let raw = transcribe_long(&engine, &pcm.samples, pcm.sample_rate).unwrap();
        let ms = start.elapsed().as_secs_f64() * 1000.0;
        assert!(!raw.trim().is_empty(), "Leeres Transkript");
        clips.push(json!({"clip": path.file_name().unwrap().to_string_lossy(), "ms": ms, "raw": raw, "mem": memory()}));
    }
    let name = engine.name();
    drop(engine);
    println!("{}", json!({
        "engine": name, "before": before, "load_ms": load_ms, "loaded": loaded,
        "warm": warm, "clips": clips, "after_drop": memory()
    }));
}

#[cfg(not(all(target_os = "linux", feature = "sherpa")))]
fn main() {
    eprintln!("Dieses Beispiel braucht Linux und --features sherpa.");
    std::process::exit(2);
}
