//! Befehle ausführen, injizierbar: `SystemRunner` startet echte Prozesse, `ScriptedRunner` antwortet aus einem Skript und
//! protokolliert jeden Aufruf (Tests, kein echtes `wtype`/`wl-copy`).

use std::io::{self, Read, Write};
use std::process::{Child, Command, Stdio};
use std::sync::Mutex;
use std::time::{Duration, Instant};

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct CmdOutput {
    pub status: i32,
    pub stdout: Vec<u8>,
    pub stderr: Vec<u8>,
}

impl CmdOutput {
    pub fn ok(stdout: &str) -> Self {
        Self { status: 0, stdout: stdout.as_bytes().to_vec(), stderr: vec![] }
    }
    pub fn fail(status: i32, stderr: &str) -> Self {
        Self { status, stdout: vec![], stderr: stderr.as_bytes().to_vec() }
    }
    pub fn success(&self) -> bool {
        self.status == 0
    }
    pub fn stdout_str(&self) -> String {
        String::from_utf8_lossy(&self.stdout).to_string()
    }
}

#[derive(Debug, Clone)]
pub struct RunOptions {
    pub stdin: Option<Vec<u8>>,
    /// false: stdout/stderr verwerfen (nötig für `wl-copy`, das im Hintergrund weiterläuft und die Pipes offen hält)
    pub capture: bool,
    pub timeout: Duration,
    /// Zusätzliche Umgebungsvariablen für das Programm
    pub env: Vec<(String, String)>,
    /// Höchstens so viele Bytes stdout lesen: mehr beendet das Programm sofort (`ErrorKind::FileTooLarge`), statt alles in den
    /// Speicher zu laden (ein riesiges Bild in der Zwischenablage)
    pub max_output: Option<usize>,
}

impl Default for RunOptions {
    fn default() -> Self {
        Self { stdin: None, capture: true, timeout: Duration::from_secs(5), env: Vec::new(), max_output: None }
    }
}

/// Fehler „Ausgabe größer als erlaubt“
pub fn too_large(program: &str, limit: usize) -> io::Error {
    io::Error::new(io::ErrorKind::FileTooLarge, format!("{program}: Ausgabe größer als {} MB", limit >> 20))
}

/// Laufender Eigentümer einer Wayland-Zwischenablage (`wl-copy --foreground`).
/// Solange der Prozess lebt, gehört Tell die Auswahl; übernimmt eine andere App die Zwischenablage, beendet der Compositor ihn.
pub trait SelectionOwner: Send {
    fn still_owned(&mut self) -> bool;
}

struct ProcessOwner {
    child: Option<std::process::Child>,
}

impl SelectionOwner for ProcessOwner {
    fn still_owned(&mut self) -> bool {
        self.child.as_mut().is_some_and(|c| matches!(c.try_wait(), Ok(None)))
    }
}

impl Drop for ProcessOwner {
    fn drop(&mut self) {
        if let Some(mut c) = self.child.take() {
            if matches!(c.try_wait(), Ok(None)) {
                let _ = c.kill();
            }
            let _ = c.wait();
        }
    }
}

pub trait CommandRunner: Send + Sync {
    fn run(&self, program: &str, args: &[&str], opts: &RunOptions) -> io::Result<CmdOutput>;
    /// Ist das Programm im PATH?
    fn exists(&self, program: &str) -> bool;
    /// Zwischenablage im Vordergrund halten (`wl-copy --foreground`), um Eigentümerschaft vor dem Wiederherstellen zu prüfen.
    /// `Ok(None)`: dieser Runner nutzt keinen eigenen Eigentümer-Prozess.
    fn own_selection(&self, _program: &str, _args: &[&str], _stdin: &[u8]) -> io::Result<Option<Box<dyn SelectionOwner>>> {
        Ok(None)
    }
    /// Kann die Zwischenablage mit mehreren Formaten zugleich belegt werden (Bild, HTML, RTF und Text verlustfrei zurück)?
    /// Unter Wayland braucht das das Data-Control-Protokoll (KDE, Hyprland, Sway; GNOME hat es nicht).
    fn serves_formats(&self) -> bool {
        false
    }
    /// Zwischenablage mit allen Formaten belegen. Der Anbieter läuft weiter, bis jemand anderes kopiert (wie `wl-copy`).
    /// `expect`: nur belegen, wenn dort noch genau dieser reine Text liegt; der Anbieter prüft das selbst, unmittelbar vor dem
    /// Belegen. `Ok(false)`: inzwischen lag dort etwas anderes, nichts wurde verändert.
    fn serve_formats(&self, _formats: &[(String, Vec<u8>)], _expect: Option<&[u8]>) -> io::Result<bool> {
        Err(io::Error::new(io::ErrorKind::Unsupported, "mehrere Formate zugleich werden hier nicht unterstützt"))
    }
}

pub struct SystemRunner;

/// Ein eben geschriebenes Programm (etwa die frisch entpackte Update-Version) kann kurz „Text file busy“ melden: forkt ein
/// anderer Thread gerade, hält sein Kind den Schreib-Deskriptor bis zum eigenen exec. Das vergeht in Millisekunden.
fn spawn_retrying(cmd: &mut Command) -> io::Result<Child> {
    let mut attempt = 0;
    loop {
        match cmd.spawn() {
            Err(e) if cfg!(unix) && e.raw_os_error() == Some(26) && attempt < 20 => {
                attempt += 1;
                std::thread::sleep(Duration::from_millis(10 * attempt));
            }
            other => return other,
        }
    }
}

impl CommandRunner for SystemRunner {
    fn run(&self, program: &str, args: &[&str], opts: &RunOptions) -> io::Result<CmdOutput> {
        let mut cmd = Command::new(program);
        cmd.args(args);
        cmd.envs(opts.env.iter().map(|(k, v)| (k.as_str(), v.as_str())));
        cmd.stdin(if opts.stdin.is_some() { Stdio::piped() } else { Stdio::null() });
        if opts.capture {
            cmd.stdout(Stdio::piped()).stderr(Stdio::piped());
        } else {
            cmd.stdout(Stdio::null()).stderr(Stdio::null());
        }
        let mut child = spawn_retrying(&mut cmd)?;
        if let (Some(data), Some(mut stdin)) = (opts.stdin.as_ref(), child.stdin.take()) {
            let data = data.clone();
            std::thread::spawn(move || {
                let _ = stdin.write_all(&data);
            });
        }
        let (mut out, mut err) = (child.stdout.take(), child.stderr.take());
        let limit = opts.max_output.unwrap_or(usize::MAX);
        let over = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
        let over_t = over.clone();
        let out_t = std::thread::spawn(move || {
            let mut b = Vec::new();
            let Some(o) = out.as_mut() else { return b };
            let mut chunk = vec![0u8; 64 << 10];
            loop {
                match o.read(&mut chunk) {
                    Ok(0) | Err(_) => return b,
                    Ok(n) if b.len() + n > limit => {
                        // nicht weiterlesen: das Programm wird beendet, der Speicher bleibt beim Budget
                        over_t.store(true, std::sync::atomic::Ordering::SeqCst);
                        return Vec::new();
                    }
                    Ok(n) => b.extend_from_slice(&chunk[..n]),
                }
            }
        });
        let err_t = std::thread::spawn(move || {
            let mut b = Vec::new();
            if let Some(o) = err.as_mut() {
                let _ = o.read_to_end(&mut b);
            }
            b
        });
        let start = Instant::now();
        let status = loop {
            if over.load(std::sync::atomic::Ordering::SeqCst) {
                let _ = child.kill();
                let _ = child.wait();
                let _ = (out_t.join(), err_t.join());
                return Err(too_large(program, limit));
            }
            if let Some(s) = child.try_wait()? {
                break s;
            }
            if start.elapsed() > opts.timeout {
                let _ = child.kill();
                let _ = child.wait();
                return Err(io::Error::new(io::ErrorKind::TimedOut, format!("{program}: Zeitüberschreitung")));
            }
            std::thread::sleep(Duration::from_millis(5));
        };
        let stdout = out_t.join().unwrap_or_default();
        if over.load(std::sync::atomic::Ordering::SeqCst) {
            return Err(too_large(program, limit));
        }
        Ok(CmdOutput { status: status.code().unwrap_or(-1), stdout, stderr: err_t.join().unwrap_or_default() })
    }

    fn exists(&self, program: &str) -> bool {
        which(program)
    }

    fn serves_formats(&self) -> bool {
        static SUPPORTED: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
        *SUPPORTED.get_or_init(|| {
            clipboard_helper().is_some_and(|exe| {
                let opts = RunOptions { timeout: Duration::from_secs(3), ..Default::default() };
                self.run(&exe.to_string_lossy(), &["clipboard-serve", "--probe"], &opts).is_ok_and(|o| o.success())
            })
        })
    }

    fn serve_formats(&self, formats: &[(String, Vec<u8>)], expect: Option<&[u8]>) -> io::Result<bool> {
        let exe = clipboard_helper().ok_or_else(|| io::Error::new(io::ErrorKind::Unsupported, "tell-Binärdatei nicht gefunden"))?;
        let mut child = Command::new(exe).arg("clipboard-serve").stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped()).spawn()?;
        if let Some(mut pipe) = child.stdin.take() {
            let data = super::clip_formats::encode_with_expect(formats, expect);
            std::thread::spawn(move || {
                let _ = pipe.write_all(&data);
            });
        }
        // Der Anbieter meldet „ok“, sobald die Auswahl ihm gehört (danach läuft er allein weiter), oder „no“, wenn inzwischen
        // etwas anderes in der Zwischenablage lag.
        let mut stdout = child.stdout.take().expect("stdout ist eine Pipe");
        let (tx, rx) = std::sync::mpsc::channel();
        std::thread::spawn(move || {
            let mut line = [0u8; 3];
            let _ = tx.send(stdout.read_exact(&mut line).map(|_| line));
        });
        // 32 MB Formate über die Pipe und das Belegen brauchen auf langsamen Rechnern mehr als 2 s
        let ready = rx.recv_timeout(Duration::from_secs(5));
        if matches!(ready, Ok(Ok(line)) if line == *b"no\n") {
            let _ = child.wait();
            return Ok(false);
        }
        if !matches!(ready, Ok(Ok(line)) if line == *b"ok\n") {
            let _ = child.kill();
            let _ = child.wait();
            let mut detail = String::new();
            if let Some(e) = child.stderr.take() {
                let _ = e.take(500).read_to_string(&mut detail);
            }
            let detail = if detail.trim().is_empty() { "Zwischenablage ließ sich nicht belegen".to_string() } else { detail.trim().to_string() };
            return Err(io::Error::other(format!("tell clipboard-serve: {detail}")));
        }
        // kein Zombie, wenn er später endet
        std::thread::spawn(move || {
            let _ = child.wait();
        });
        Ok(true)
    }

    fn own_selection(&self, program: &str, args: &[&str], stdin: &[u8]) -> io::Result<Option<Box<dyn SelectionOwner>>> {
        let mut child = Command::new(program).args(args).stdin(Stdio::piped()).stdout(Stdio::null()).stderr(Stdio::piped()).spawn()?;
        if let Some(mut pipe) = child.stdin.take() {
            let data = stdin.to_vec();
            std::thread::spawn(move || {
                let _ = pipe.write_all(&data);
            });
        }
        let mut stderr = child.stderr.take();
        let err_t = std::thread::spawn(move || {
            let mut b = Vec::new();
            if let Some(e) = stderr.as_mut() {
                let _ = e.read_to_end(&mut b);
            }
            b
        });
        let deadline = Instant::now() + Duration::from_millis(500);
        let probe_opts = RunOptions { timeout: Duration::from_millis(200), ..Default::default() };
        loop {
            if let Some(status) = child.try_wait()? {
                let msg = String::from_utf8_lossy(&err_t.join().unwrap_or_default()).trim().to_string();
                let detail = if msg.is_empty() { format!("Status {}", status.code().unwrap_or(-1)) } else { msg };
                return Err(io::Error::other(format!("{program}: {detail}")));
            }
            if let Ok(out) = self.run("wl-paste", &["--no-newline"], &probe_opts) {
                if out.success() && out.stdout == stdin {
                    return Ok(Some(Box::new(ProcessOwner { child: Some(child) })));
                }
            }
            if Instant::now() >= deadline {
                let _ = child.kill();
                let _ = child.wait();
                let msg = String::from_utf8_lossy(&err_t.join().unwrap_or_default()).trim().to_string();
                let detail = if msg.is_empty() { "Zwischenablage konnte nicht bestätigt werden".to_string() } else { msg };
                return Err(io::Error::new(io::ErrorKind::TimedOut, format!("{program}: {detail}")));
            }
            std::thread::sleep(Duration::from_millis(5));
        }
    }
}

/// Die eigene `tell`-Binärdatei als Anbieter für mehrere Formate (`tell clipboard-serve`). Nur wenn dieser Prozess wirklich
/// `tell` ist: eine Test-Binärdatei würde `clipboard-serve` als Testfilter lesen und „unterstützt“ vortäuschen.
fn clipboard_helper() -> Option<std::path::PathBuf> {
    if !cfg!(target_os = "linux") {
        return None;
    }
    let exe = std::env::current_exe().ok()?;
    if exe.file_name()? == "tell" {
        return Some(exe);
    }
    // nur Debug-Builds (Live-Tests unter sway): die gebaute `tell`-Binärdatei ausdrücklich nennen
    cfg!(debug_assertions).then(|| std::env::var_os("TELL_CLIPBOARD_HELPER").map(std::path::PathBuf::from)).flatten()
}

/// `which`: Programm im PATH (unter Windows mit `.exe`/`.cmd`)
pub fn which(program: &str) -> bool {
    let Some(paths) = std::env::var_os("PATH") else { return false };
    let exts: &[&str] = if cfg!(windows) { &["", ".exe", ".cmd", ".bat"] } else { &[""] };
    std::env::split_paths(&paths).any(|dir| exts.iter().any(|e| dir.join(format!("{program}{e}")).is_file()))
}

/// Ein protokollierter Aufruf des Skript-Runners
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Call {
    pub program: String,
    pub args: Vec<String>,
    pub stdin: Option<String>,
    pub capture: bool,
    /// Zeitgrenze, mit der der Aufruf lief
    pub timeout: Duration,
    /// Bytebudget für stdout, mit dem der Aufruf lief
    pub max_output: Option<usize>,
    pub env: Vec<(String, String)>,
}

impl Call {
    /// `programm arg1 arg2` für lesbare Vergleiche
    pub fn line(&self) -> String {
        std::iter::once(self.program.as_str()).chain(self.args.iter().map(String::as_str)).collect::<Vec<_>>().join(" ")
    }
}

type Handler = dyn Fn(&Call) -> io::Result<CmdOutput> + Send + Sync;
type OwnerFactory = dyn Fn(&Call) -> io::Result<Option<Box<dyn SelectionOwner>>> + Send + Sync;
type FormatServer = dyn Fn(&[(String, Vec<u8>)], Option<&[u8]>) -> io::Result<bool> + Send + Sync;

/// Skript-Runner für Tests: `handler` entscheidet je Aufruf, `calls()` liefert das Protokoll, `installed` die „vorhandenen“ Programme.
pub struct ScriptedRunner {
    calls: Mutex<Vec<Call>>,
    handler: Box<Handler>,
    owner: Option<Box<OwnerFactory>>,
    formats: Option<Box<FormatServer>>,
    installed: Vec<String>,
}

impl ScriptedRunner {
    pub fn new(installed: &[&str], handler: impl Fn(&Call) -> io::Result<CmdOutput> + Send + Sync + 'static) -> Self {
        Self { calls: Mutex::new(vec![]), handler: Box::new(handler), owner: None, formats: None, installed: installed.iter().map(|s| s.to_string()).collect() }
    }

    /// Kann mehrere Formate zugleich anbieten (wie `tell clipboard-serve` mit Data-Control); `serve` belegt die Zwischenablage
    /// (zweites Argument: nur, wenn dort noch dieser Text liegt)
    pub fn with_formats(mut self, serve: impl Fn(&[(String, Vec<u8>)], Option<&[u8]>) -> io::Result<bool> + Send + Sync + 'static) -> Self {
        self.formats = Some(Box::new(serve));
        self
    }

    pub fn with_owner(mut self, owner: impl Fn(&Call) -> io::Result<Option<Box<dyn SelectionOwner>>> + Send + Sync + 'static) -> Self {
        self.owner = Some(Box::new(owner));
        self
    }

    /// Alles klappt, jeder Befehl liefert Erfolg ohne Ausgabe
    pub fn ok(installed: &[&str]) -> Self {
        Self::new(installed, |_| Ok(CmdOutput::default()))
    }

    pub fn calls(&self) -> Vec<Call> {
        self.calls.lock().unwrap().clone()
    }

    pub fn lines(&self) -> Vec<String> {
        self.calls().iter().map(Call::line).collect()
    }
}

impl CommandRunner for ScriptedRunner {
    fn run(&self, program: &str, args: &[&str], opts: &RunOptions) -> io::Result<CmdOutput> {
        let call = Call {
            program: program.to_string(),
            args: args.iter().map(|a| a.to_string()).collect(),
            stdin: opts.stdin.as_ref().map(|b| String::from_utf8_lossy(b).to_string()),
            capture: opts.capture,
            timeout: opts.timeout,
            max_output: opts.max_output,
            env: opts.env.clone(),
        };
        self.calls.lock().unwrap().push(call.clone());
        let out = (self.handler)(&call)?;
        match opts.max_output {
            Some(limit) if out.stdout.len() > limit => Err(too_large(program, limit)),
            _ => Ok(out),
        }
    }

    fn serves_formats(&self) -> bool {
        self.formats.is_some()
    }

    fn serve_formats(&self, formats: &[(String, Vec<u8>)], expect: Option<&[u8]>) -> io::Result<bool> {
        let serve = self.formats.as_ref().ok_or_else(|| io::Error::new(io::ErrorKind::Unsupported, "keine Formate"))?;
        let mimes: Vec<String> = formats.iter().map(|(m, _)| m.clone()).collect();
        let stdin = expect.map(|e| String::from_utf8_lossy(e).to_string());
        self.calls.lock().unwrap().push(Call { program: "tell".into(), args: [vec!["clipboard-serve".to_string()], mimes].concat(), stdin, capture: false, timeout: Duration::ZERO, max_output: None, env: vec![] });
        serve(formats, expect)
    }

    fn exists(&self, program: &str) -> bool {
        self.installed.iter().any(|p| p == program)
    }

    fn own_selection(&self, program: &str, args: &[&str], stdin: &[u8]) -> io::Result<Option<Box<dyn SelectionOwner>>> {
        let Some(owner) = self.owner.as_ref() else { return Ok(None) };
        let call = Call {
            program: program.to_string(),
            args: args.iter().map(|a| a.to_string()).collect(),
            stdin: Some(String::from_utf8_lossy(stdin).to_string()),
            capture: false,
            timeout: Duration::ZERO,
            max_output: None,
            env: vec![],
        };
        let res = owner(&call)?;
        self.calls.lock().unwrap().push(call);
        Ok(res)
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;

    #[test]
    fn system_runner_runs_a_real_harmless_command() {
        let out = SystemRunner.run("echo", &["hallo"], &RunOptions::default()).unwrap();
        assert!(out.success());
        assert_eq!(out.stdout_str().trim(), "hallo");
        let out = SystemRunner.run("cat", &[], &RunOptions { stdin: Some(b"abc".to_vec()), ..Default::default() }).unwrap();
        assert_eq!(out.stdout_str(), "abc");
        assert!(SystemRunner.run("sleep", &["5"], &RunOptions { timeout: Duration::from_millis(50), ..Default::default() }).is_err());
        let env = RunOptions { env: vec![("TELL_HOME".into(), "/daten".into())], ..Default::default() };
        assert_eq!(SystemRunner.run("sh", &["-c", "printf %s \"$TELL_HOME\""], &env).unwrap().stdout_str(), "/daten");
    }

    #[test]
    fn output_over_the_budget_kills_the_program_instead_of_filling_memory() {
        let t = Instant::now();
        // liefert endlos Daten (wie ein riesiges Bild aus `wl-paste`)
        let opts = RunOptions { max_output: Some(1 << 20), timeout: Duration::from_secs(20), ..Default::default() };
        let err = SystemRunner.run("sh", &["-c", "exec cat /dev/zero"], &opts).unwrap_err();
        assert_eq!(err.kind(), io::ErrorKind::FileTooLarge, "{err}");
        assert!(t.elapsed() < Duration::from_secs(5), "sofort beendet: {:?}", t.elapsed());
        let ok = SystemRunner.run("sh", &["-c", "head -c 1000 /dev/zero"], &RunOptions { max_output: Some(1000), ..Default::default() }).unwrap();
        assert_eq!(ok.stdout.len(), 1000, "genau das Budget ist erlaubt");
    }
}
