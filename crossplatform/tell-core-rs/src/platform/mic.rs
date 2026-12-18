//! Mikrofone: Liste (Linux: PipeWire/Pulse-Quellen über `pactl list sources`), Bluetooth-Erkennung, automatische Wahl.
//! Regel `avoid-bluetooth-mic = true`: ein Bluetooth-Mikrofon wird nie automatisch gewählt (Headset-Profil würde die
//! Ausgabequalität einbrechen lassen); nur eine ausdrückliche Wahl des Nutzers gilt.

use super::runner::{CommandRunner, RunOptions};
use serde::Serialize;
use std::sync::Arc;

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct MicDevice {
    /// stabiler Name (bei Pulse/PipeWire der Quellenname)
    pub id: String,
    pub name: String,
    pub bluetooth: bool,
    pub default: bool,
}

#[derive(Debug, thiserror::Error)]
pub enum MicError {
    #[error("Mikrofon-Auswahl auf dieser Plattform noch nicht umgesetzt: {0}")]
    Unsupported(String),
    #[error("Werkzeug fehlt: {0}")]
    ToolMissing(&'static str),
    #[error("{program} schlug fehl: {detail}")]
    Command { program: &'static str, detail: String },
    #[error("kein Mikrofon gefunden")]
    NoDevice,
    #[error("nur Bluetooth-Mikrofone vorhanden; avoid-bluetooth-mic=true wählt sie nie automatisch (Mikrofon mit `tell mic set <id>` ausdrücklich wählen)")]
    OnlyBluetooth,
}

pub trait MicSource: Send + Sync {
    fn list(&self) -> Result<Vec<MicDevice>, MicError>;
}

/// Linux: Quellen aus `pactl` (PulseAudio und `pipewire-pulse`)
pub struct PactlMicSource {
    runner: Arc<dyn CommandRunner>,
}

impl PactlMicSource {
    pub fn new(runner: Arc<dyn CommandRunner>) -> Self {
        Self { runner }
    }
}

impl MicSource for PactlMicSource {
    fn list(&self) -> Result<Vec<MicDevice>, MicError> {
        if !self.runner.exists("pactl") {
            return Err(MicError::ToolMissing("pactl (Paket pulseaudio-utils bzw. pipewire-pulse)"));
        }
        let run = |args: &[&str]| {
            self.runner.run("pactl", args, &RunOptions::default()).map_err(|e| MicError::Command { program: "pactl", detail: e.to_string() })
        };
        let out = run(&["list", "sources"])?;
        if !out.success() {
            return Err(MicError::Command { program: "pactl", detail: String::from_utf8_lossy(&out.stderr).trim().to_string() });
        }
        let default = run(&["get-default-source"]).ok().filter(|o| o.success()).map(|o| o.stdout_str().trim().to_string());
        Ok(parse_pactl_sources(&out.stdout_str(), default.as_deref()))
    }
}

/// `pactl list sources` lesen: Monitor-Quellen (Ausgabe-Mitschnitt) fallen weg
pub fn parse_pactl_sources(text: &str, default: Option<&str>) -> Vec<MicDevice> {
    let mut out = Vec::new();
    for block in text.split("Source #").skip(1) {
        let mut name = String::new();
        let mut description = String::new();
        let mut monitor = false;
        let mut bt_hint = false;
        for line in block.lines() {
            let l = line.trim();
            if let Some(v) = l.strip_prefix("Name:") {
                name = v.trim().to_string();
            } else if let Some(v) = l.strip_prefix("Description:") {
                description = v.trim().to_string();
            } else if l.starts_with("Monitor of Sink:") {
                monitor = l.trim_start_matches("Monitor of Sink:").trim() != "n/a";
            }
            let low = l.to_lowercase();
            if low.contains("bluez") || low.contains("bluetooth") {
                bt_hint = true;
            }
        }
        if name.is_empty() || monitor || name.ends_with(".monitor") {
            continue;
        }
        let low = name.to_lowercase();
        let bluetooth = bt_hint || low.contains("bluez") || low.contains("bluetooth");
        out.push(MicDevice {
            default: default == Some(name.as_str()),
            name: if description.is_empty() { name.clone() } else { description },
            id: name,
            bluetooth,
        });
    }
    out
}

/// Argumente für `parec`: 16 kHz, mono, 16 Bit Little-Endian, rohe PCM-Daten auf stdout
pub fn parec_args(device: Option<&str>) -> Vec<String> {
    let mut a: Vec<String> = ["--raw", "--format=s16le", "--rate=16000", "--channels=1", "--latency-msec=20"].iter().map(|s| s.to_string()).collect();
    if let Some(d) = device.filter(|d| !d.is_empty()) {
        a.push(format!("--device={d}"));
    }
    a
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CaptureCommand {
    pub program: &'static str,
    pub args: Vec<String>,
}

/// Linux-Aufnahmebefehl für rohes PCM (16 kHz, mono, 16 Bit) auf stdout; reine Runner-Logik ohne OS-Aufrufe.
pub fn capture_command(runner: &dyn CommandRunner, device: Option<&str>) -> Result<CaptureCommand, MicError> {
    let args = |list: &[&str]| list.iter().map(|s| s.to_string()).collect::<Vec<_>>();
    // ältere pw-record-Versionen kennen --raw nicht und schreiben dann einen Dateikopf in den Ton
    let pw = runner.exists("pw-record");
    let raw = pw && runner.run("pw-record", &["--help"], &RunOptions::default()).is_ok_and(|o| o.stdout_str().contains("--raw"));
    if raw {
        let mut a = args(&["--raw", "--format=s16", "--rate=16000", "--channels=1", "--latency=20ms"]);
        if let Some(d) = device.filter(|d| !d.is_empty()) {
            a.push(format!("--target={d}"));
        }
        a.push("-".into());
        return Ok(CaptureCommand { program: "pw-record", args: a });
    }
    if runner.exists("parec") {
        return Ok(CaptureCommand { program: "parec", args: parec_args(device) });
    }
    if runner.exists("arecord") {
        let mut a = args(&["-q", "-t", "raw", "-f", "S16_LE", "-r", "16000", "-c", "1", "--period-time=20000", "--buffer-time=80000"]);
        if let Some(d) = device.filter(|d| !d.is_empty()) {
            a.push(format!("--device={d}"));
        }
        return Ok(CaptureCommand { program: "arecord", args: a });
    }
    Err(MicError::ToolMissing(if pw {
        "arecord (Paket alsa-utils); das vorhandene pw-record ist zu alt für rohe Aufnahme (kein --raw)"
    } else {
        "pw-record (Paket pipewire oder pipewire-bin) oder arecord (Paket alsa-utils)"
    }))
}

/// Laufende Aufnahme über `parec`. Die Blöcke gehen an `on_block` (z. B. `SafeRecorder::write_block`); `stop()` beendet sie.
pub struct ParecCapture {
    child: std::process::Child,
    reader: Option<std::thread::JoinHandle<()>>,
}

impl ParecCapture {
    pub fn start(device: Option<&str>, mut on_block: impl FnMut(&[i16]) + Send + 'static) -> std::io::Result<Self> {
        use std::io::Read;
        let mut child = std::process::Command::new("parec")
            .args(parec_args(device))
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::null())
            .spawn()?;
        let mut stdout = child.stdout.take().ok_or_else(|| std::io::Error::other("parec ohne stdout"))?;
        let reader = std::thread::spawn(move || {
            let mut buf = [0u8; 640]; // 20 ms
            let mut carry: Option<u8> = None;
            let mut pcm: Vec<i16> = Vec::with_capacity(320);
            loop {
                let n = match stdout.read(&mut buf) {
                    Ok(0) | Err(_) => break,
                    Ok(n) => n,
                };
                pcm.clear();
                let mut bytes = buf[..n].iter().copied();
                if let Some(lo) = carry.take() {
                    if let Some(hi) = bytes.next() {
                        pcm.push(i16::from_le_bytes([lo, hi]));
                    }
                }
                let rest: Vec<u8> = bytes.collect();
                let mut chunks = rest.chunks_exact(2);
                pcm.extend(chunks.by_ref().map(|c| i16::from_le_bytes([c[0], c[1]])));
                carry = chunks.remainder().first().copied();
                if !pcm.is_empty() {
                    on_block(&pcm);
                }
            }
        });
        Ok(Self { child, reader: Some(reader) })
    }

    pub fn stop(mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
        if let Some(r) = self.reader.take() {
            let _ = r.join();
        }
    }
}

/// Welches Mikrofon wird benutzt? `selected` (ausdrückliche Wahl) gewinnt, sonst das Standard-Mikrofon, sonst das erste.
/// Mit `avoid_bluetooth` werden Bluetooth-Mikrofone dabei nie automatisch gewählt.
pub fn choose_mic<'a>(devices: &'a [MicDevice], selected: Option<&str>, avoid_bluetooth: bool) -> Result<&'a MicDevice, MicError> {
    if devices.is_empty() {
        return Err(MicError::NoDevice);
    }
    if let Some(id) = selected.filter(|s| !s.is_empty()) {
        if let Some(d) = devices.iter().find(|d| d.id == id) {
            return Ok(d);
        }
    }
    let allowed = |d: &&MicDevice| !(avoid_bluetooth && d.bluetooth);
    if let Some(d) = devices.iter().filter(allowed).find(|d| d.default) {
        return Ok(d);
    }
    if let Some(d) = devices.iter().find(allowed) {
        return Ok(d);
    }
    Err(MicError::OnlyBluetooth)
}

/// Gemerkte Gerätewahl (Windows): die volle Abfrage aller Geräte samt Eigenschaften läuft nur, wenn sich die Einstellung
/// oder der billige Fingerabdruck der Geräte (Standardgerät, IDs) ändert, oder nach `forget` (Fehler beim Öffnen, Gerät weg).
/// Ohne Fingerabdruck wird jedes Mal neu gewählt.
pub struct ChoiceCache<T> {
    key: Option<String>,
    value: Option<T>,
}

impl<T> Default for ChoiceCache<T> {
    fn default() -> Self {
        Self { key: None, value: None }
    }
}

impl<T: Clone> ChoiceCache<T> {
    pub fn get<E>(&mut self, settings: &str, fingerprint: Option<String>, choose: impl FnOnce() -> Result<T, E>) -> Result<T, E> {
        let key = fingerprint.map(|f| format!("{settings}\u{1f}{f}"));
        if let (Some(k), Some(v)) = (&key, &self.value) {
            if self.key.as_ref() == Some(k) {
                return Ok(v.clone());
            }
        }
        self.forget();
        let v = choose()?;
        if key.is_some() {
            (self.key, self.value) = (key, Some(v.clone()));
        }
        Ok(v)
    }

    pub fn forget(&mut self) {
        (self.key, self.value) = (None, None);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::platform::runner::{CmdOutput, ScriptedRunner};

    #[test]
    fn device_choice_is_reused_until_settings_devices_or_an_error_change_it() {
        let mut cache = ChoiceCache::default();
        let calls = std::cell::Cell::new(0);
        let get = |cache: &mut ChoiceCache<String>, settings: &str, fp: Option<&str>| {
            cache.get(settings, fp.map(str::to_string), || {
                calls.set(calls.get() + 1);
                Ok::<_, ()>(format!("{settings}@{}", fp.unwrap_or("?")))
            })
        };
        assert_eq!(get(&mut cache, "auto", Some("A|A,B")), Ok("auto@A|A,B".into()));
        assert_eq!(get(&mut cache, "auto", Some("A|A,B")), Ok("auto@A|A,B".into()));
        assert_eq!(calls.get(), 1, "gleiche Lage: keine neue Abfrage");
        get(&mut cache, "auto", Some("B|A,B")).unwrap(); // anderes Standardgerät
        get(&mut cache, "auto", Some("B|A,B,C")).unwrap(); // Gerät dazu
        get(&mut cache, "usb|true", Some("B|A,B,C")).unwrap(); // Einstellung geändert
        assert_eq!(calls.get(), 4);
        cache.forget(); // Öffnen schlug fehl
        get(&mut cache, "usb|true", Some("B|A,B,C")).unwrap();
        assert_eq!(calls.get(), 5);
        get(&mut cache, "usb|true", None).unwrap();
        get(&mut cache, "usb|true", None).unwrap();
        assert_eq!(calls.get(), 7, "ohne Fingerabdruck nie aus dem Gedächtnis");
        assert_eq!(cache.get("x", Some("f".into()), || Err::<String, _>("kein Gerät")), Err("kein Gerät"));
        assert_eq!(get(&mut cache, "x", Some("f")), Ok("x@f".into()), "ein Fehler wird nicht gemerkt");
    }

    pub const PACTL: &str = "Source #50\n\tState: SUSPENDED\n\tName: alsa_output.pci-0000_00_1f.3.analog-stereo.monitor\n\tDescription: Monitor of Built-in Audio Analog Stereo\n\tMonitor of Sink: alsa_output.pci-0000_00_1f.3.analog-stereo\n\nSource #51\n\tState: RUNNING\n\tName: alsa_input.pci-0000_00_1f.3.analog-stereo\n\tDescription: Built-in Audio Analog Stereo\n\tMonitor of Sink: n/a\n\tProperties:\n\t\tdevice.bus = \"pci\"\n\nSource #77\n\tState: SUSPENDED\n\tName: bluez_input.AA_BB_CC_DD_EE_FF.0\n\tDescription: WH-1000XM5\n\tMonitor of Sink: n/a\n\tProperties:\n\t\tdevice.api = \"bluez5\"\n\t\tdevice.bus = \"bluetooth\"\n\nSource #80\n\tName: usb-Blue_Yeti-00.analog-stereo\n\tDescription: Yeti Stereo Microphone\n\tMonitor of Sink: n/a\n\tProperties:\n\t\tdevice.bus = \"usb\"\n";

    #[test]
    fn parses_sources_skips_monitors_and_flags_bluetooth() {
        let d = parse_pactl_sources(PACTL, Some("bluez_input.AA_BB_CC_DD_EE_FF.0"));
        assert_eq!(d.iter().map(|x| x.id.as_str()).collect::<Vec<_>>(), vec!["alsa_input.pci-0000_00_1f.3.analog-stereo", "bluez_input.AA_BB_CC_DD_EE_FF.0", "usb-Blue_Yeti-00.analog-stereo"]);
        assert_eq!(d.iter().map(|x| x.bluetooth).collect::<Vec<_>>(), vec![false, true, false]);
        assert_eq!(d.iter().filter(|x| x.default).count(), 1);
        assert_eq!(d[1].name, "WH-1000XM5");
    }

    #[test]
    fn never_picks_bluetooth_automatically() {
        let d = parse_pactl_sources(PACTL, Some("bluez_input.AA_BB_CC_DD_EE_FF.0"));
        // Standard ist Bluetooth, avoid=true: nächstes Nicht-BT-Mikro
        assert_eq!(choose_mic(&d, None, true).unwrap().id, "alsa_input.pci-0000_00_1f.3.analog-stereo");
        // avoid=false: Standard-Mikro gilt
        assert_eq!(choose_mic(&d, None, false).unwrap().id, "bluez_input.AA_BB_CC_DD_EE_FF.0");
        // ausdrückliche Wahl gilt immer
        assert_eq!(choose_mic(&d, Some("bluez_input.AA_BB_CC_DD_EE_FF.0"), true).unwrap().bluetooth, true);
        // nur BT vorhanden
        let only: Vec<MicDevice> = d.into_iter().filter(|x| x.bluetooth).collect();
        assert!(matches!(choose_mic(&only, None, true), Err(MicError::OnlyBluetooth)));
        assert!(matches!(choose_mic(&[], None, true), Err(MicError::NoDevice)));
    }

    #[test]
    fn parec_arguments() {
        assert_eq!(parec_args(None).last().unwrap(), "--latency-msec=20");
        assert!(parec_args(Some("alsa_input.x")).contains(&"--device=alsa_input.x".to_string()));
        assert!(parec_args(Some("")).iter().all(|a| !a.starts_with("--device")));
    }

    #[test]
    fn arecord_gets_a_20ms_period_and_never_silently_drops_the_selected_device() {
        let r = ScriptedRunner::new(&["arecord"], |_| Ok(CmdOutput::default()));
        let c = capture_command(&r, Some("hw:2,0")).unwrap();
        assert_eq!(c.program, "arecord");
        assert!(c.args.contains(&"--period-time=20000".to_string()), "{:?}", c.args);
        assert!(c.args.contains(&"--buffer-time=80000".to_string()), "{:?}", c.args);
        assert!(c.args.contains(&"--device=hw:2,0".to_string()), "explizite Wahl wird übergeben: {:?}", c.args);
        // parec wird bevorzugt, wo vorhanden, und nutzt dieselben Argumente wie parec_args
        let p = ScriptedRunner::new(&["parec"], |_| Ok(CmdOutput::default()));
        let c = capture_command(&p, Some("alsa_input.usb")).unwrap();
        assert_eq!((c.program, c.args), ("parec", parec_args(Some("alsa_input.usb"))));
    }

    #[test]
    fn lists_through_the_injected_runner() {
        let r = Arc::new(ScriptedRunner::new(&["pactl"], |c| {
            Ok(match c.args.first().map(String::as_str) {
                Some("list") => CmdOutput::ok(PACTL),
                Some("get-default-source") => CmdOutput::ok("usb-Blue_Yeti-00.analog-stereo\n"),
                _ => CmdOutput::fail(1, "?"),
            })
        }));
        let devices = PactlMicSource::new(r.clone()).list().unwrap();
        assert_eq!(devices.len(), 3);
        assert!(devices.iter().find(|d| d.default).unwrap().id.starts_with("usb-"));
        assert_eq!(r.lines(), vec!["pactl list sources", "pactl get-default-source"]);
        let none = Arc::new(ScriptedRunner::ok(&[]));
        assert!(matches!(PactlMicSource::new(none).list(), Err(MicError::ToolMissing(_))));
    }
}
