//! „Direkt an T3“ unter Windows: App-Shot-Notiz über die offizielle T3-CLI (`t3 thread send <chat> -`, Nachricht per
//! stdin) in einen festen T3-Chat schicken. Die Bilder liegen als Dateien im Datenordner; ihre Pfade stehen im Markdown.
//!
//! Wie am Mac (`T3Bridge.swift`): `composer_url` baut den Link `t3code://threads/<env>/<chat>?prompt=…` für den Fall, dass
//! die CLI fehlt. Alles außer `send` ist rein und hier getestet.

use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

/// T3 Code prüft Prompt-Links auf höchstens 8.000 Zeichen; etwas Puffer lassen
pub const COMPOSER_MAX_PROMPT_CHARS: usize = 7_900;

/// Benutzerordner (`%USERPROFILE%`, sonst `$HOME`)
pub fn user_home() -> PathBuf {
    std::env::var_os("USERPROFILE").or_else(|| std::env::var_os("HOME")).map(PathBuf::from).unwrap_or_default()
}

pub fn cli_candidates(home: &Path) -> Vec<PathBuf> {
    vec![
        home.join(".local").join("bin").join("t3.exe"),
        home.join(".t3").join("bin").join("t3.exe"),
        home.join(".local").join("bin").join("t3.cmd"),
        home.join(".t3").join("bin").join("t3.cmd"),
    ]
}

pub fn cli_path(home: &Path) -> Option<PathBuf> {
    cli_candidates(home).into_iter().find(|p| p.is_file())
}

pub fn environment_id(home: &Path) -> Option<String> {
    let raw = std::fs::read_to_string(home.join(".t3").join("userdata").join("environment-id")).ok()?;
    let id = raw.trim();
    (!id.is_empty()).then(|| id.to_string())
}

/// Nachricht an den Chat: die strukturierte App-Shot-Notiz (Bildpfade inklusive)
pub fn message(markdown: &str) -> String {
    markdown.trim().to_string()
}

fn encode(s: &str, keep: &dyn Fn(u8) -> bool) -> String {
    let mut out = String::with_capacity(s.len());
    for b in s.bytes() {
        if keep(b) {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}

/// `t3code://threads/<env>/<chat>?prompt=<…>`; `+` wird als `%2B` kodiert (T3 liest ein rohes `+` als Leerzeichen).
/// Zu lange Prompts lässt der Link weg: dann öffnet er nur den Chat.
pub fn composer_url(env: &str, thread: &str, prompt: Option<&str>) -> Option<String> {
    if env.is_empty() || thread.is_empty() {
        return None;
    }
    let path = |b: u8| b.is_ascii_alphanumeric() || b"-._~:@!$'()*,;".contains(&b);
    let mut url = format!("t3code://threads/{}/{}", encode(env, &path), encode(thread, &path));
    if let Some(p) = prompt.filter(|p| !p.is_empty() && p.chars().count() <= COMPOSER_MAX_PROMPT_CHARS) {
        let query = |b: u8| b.is_ascii_alphanumeric() || b"-._~".contains(&b);
        url.push_str("?prompt=");
        url.push_str(&encode(p, &query));
    }
    Some(url)
}

/// Gültige Chat-Kennung: nur `[A-Za-z0-9-_:]`, höchstens 200 Zeichen, nicht mit `-` vorn. `t3.cmd` läuft über `cmd.exe`,
/// das `&`, `|`, `%`, `^`, Leerzeichen und Anführungszeichen selbst auswertet: solche Zeichen erreichen die CLI nie.
pub fn valid_thread(thread: &str) -> bool {
    !thread.is_empty()
        && thread.len() <= 200
        && !thread.starts_with('-')
        && thread.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b':'))
}

/// Höchstens so viel vom Ende von stderr wird behalten (dort steht die Meldung); alles wird weggelesen, damit die CLI nie
/// an voller Pipe hängt
const STDERR_LIMIT: usize = 16 * 1024;

/// `t3 thread send <chat> -` mit der Nachricht auf stdin, höchstens `timeout`. Fehler kommen als kurzer Text.
pub fn send(cli: &Path, thread: &str, message: &str, timeout: Duration) -> Result<(), String> {
    if !valid_thread(thread) {
        return Err("Kein gültiger T3-Chat eingerichtet".into());
    }
    let mut cmd = Command::new(cli);
    cmd.args(["thread", "send", thread, "-"]).stdin(Stdio::piped()).stdout(Stdio::null()).stderr(Stdio::piped());
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        cmd.creation_flags(CREATE_NO_WINDOW);
    }
    let mut child = cmd.spawn().map_err(|e| format!("T3 nicht startbar: {e}"))?;
    // stderr parallel leeren (mit Obergrenze): schreibt die CLI viel, bevor sie stdin liest, hängt sonst beides
    let stderr = child.stderr.take().map(|mut e| {
        std::thread::spawn(move || {
            use std::io::Read;
            let mut kept = Vec::new();
            let mut buf = [0u8; 4096];
            while let Ok(n) = e.read(&mut buf) {
                if n == 0 {
                    break;
                }
                kept.extend_from_slice(&buf[..n]);
                if kept.len() > 2 * STDERR_LIMIT {
                    kept.drain(..kept.len() - STDERR_LIMIT);
                }
            }
            if kept.len() > STDERR_LIMIT {
                kept.drain(..kept.len() - STDERR_LIMIT);
            }
            String::from_utf8_lossy(&kept).into_owned()
        })
    });
    if let Some(mut stdin) = child.stdin.take() {
        let _ = stdin.write_all(message.as_bytes());
    }
    let end = Instant::now() + timeout;
    loop {
        match child.try_wait() {
            Ok(Some(status)) if status.success() => return Ok(()),
            Ok(Some(status)) => {
                let err = stderr.and_then(|t| t.join().ok()).unwrap_or_default();
                let last = err.lines().last().unwrap_or("").chars().take(200).collect::<String>();
                return Err(if last.is_empty() { format!("T3 beendet mit {}", status.code().unwrap_or(-1)) } else { last });
            }
            Ok(None) if Instant::now() >= end => {
                let _ = child.kill();
                let _ = child.wait();
                return Err(format!("T3 antwortet nicht binnen {} s", timeout.as_secs()));
            }
            Ok(None) => std::thread::sleep(Duration::from_millis(25)),
            Err(e) => return Err(e.to_string()),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn composer_link_encodes_plus_and_drops_long_prompts() {
        let u = composer_url("env-1", "thread:abc", Some("a+b c&d")).unwrap();
        assert_eq!(u, "t3code://threads/env-1/thread:abc?prompt=a%2Bb%20c%26d");
        assert_eq!(composer_url("env", "t", Some(&"x".repeat(COMPOSER_MAX_PROMPT_CHARS + 1))).unwrap(), "t3code://threads/env/t");
        assert_eq!(composer_url("", "t", None), None);
        assert_eq!(composer_url("e/x", "t", None).unwrap(), "t3code://threads/e%2Fx/t");
    }

    #[test]
    fn cli_lookup_and_environment_id() {
        let tmp = tempfile::tempdir().unwrap();
        assert_eq!(cli_path(tmp.path()), None);
        assert_eq!(environment_id(tmp.path()), None);
        let bin = tmp.path().join(".t3/bin");
        std::fs::create_dir_all(&bin).unwrap();
        std::fs::write(bin.join("t3.exe"), b"").unwrap();
        assert_eq!(cli_path(tmp.path()), Some(bin.join("t3.exe")));
        std::fs::create_dir_all(tmp.path().join(".t3/userdata")).unwrap();
        std::fs::write(tmp.path().join(".t3/userdata/environment-id"), " env-9\n").unwrap();
        assert_eq!(environment_id(tmp.path()).as_deref(), Some("env-9"));
    }

    #[cfg(unix)]
    #[test]
    fn send_pipes_the_message_and_reports_failures() {
        use std::os::unix::fs::PermissionsExt;
        let tmp = tempfile::tempdir().unwrap();
        let out = tmp.path().join("got.txt");
        let ok = tmp.path().join("ok.sh");
        std::fs::write(&ok, format!("#!/bin/sh\necho \"$@\" > '{0}'\ncat >> '{0}'\n", out.display())).unwrap();
        std::fs::set_permissions(&ok, std::fs::Permissions::from_mode(0o755)).unwrap();
        send(&ok, "thread:1", "Hallo T3", Duration::from_secs(5)).unwrap();
        assert_eq!(std::fs::read_to_string(&out).unwrap(), "thread send thread:1 -\nHallo T3");
        let bad = tmp.path().join("bad.sh");
        std::fs::write(&bad, "#!/bin/sh\ncat >/dev/null\necho 'Chat nicht gefunden' >&2\nexit 3\n").unwrap();
        std::fs::set_permissions(&bad, std::fs::Permissions::from_mode(0o755)).unwrap();
        assert_eq!(send(&bad, "thread:1", "x", Duration::from_secs(5)), Err("Chat nicht gefunden".into()));
        assert!(send(&ok, "--evil", "x", Duration::from_secs(5)).is_err());
        // Viel stderr vor dem Lesen von stdin: kein Hängen an voller Pipe, Fehlertext kommt trotzdem
        let noisy = tmp.path().join("noisy.sh");
        std::fs::write(&noisy, "#!/bin/sh\nhead -c 300000 /dev/zero | tr '\\0' 'x' >&2\necho >&2\necho 'zu laut' >&2\ncat >/dev/null\nexit 1\n").unwrap();
        std::fs::set_permissions(&noisy, std::fs::Permissions::from_mode(0o755)).unwrap();
        let started = Instant::now();
        assert_eq!(send(&noisy, "thread:1", &"m".repeat(200_000), Duration::from_secs(10)), Err("zu laut".into()));
        assert!(started.elapsed() < Duration::from_secs(5), "an voller Pipe gehangen: {:?}", started.elapsed());
    }

    /// `t3.cmd` läuft über `cmd.exe`: Metazeichen in der Chat-Kennung starten die CLI gar nicht erst
    #[cfg(unix)]
    #[test]
    fn send_rejects_cmd_metacharacters_in_thread() {
        use std::os::unix::fs::PermissionsExt;
        let tmp = tempfile::tempdir().unwrap();
        let ran = tmp.path().join("ran.txt");
        let cli = tmp.path().join("t3.sh");
        std::fs::write(&cli, format!("#!/bin/sh
touch '{}'
cat >/dev/null
", ran.display())).unwrap();
        std::fs::set_permissions(&cli, std::fs::Permissions::from_mode(0o755)).unwrap();
        for evil in ["a&calc", "a|calc", "%PATH%", "a^b", "a b", "a\"b", "a>b", "a<b", "a;b", "a\nb", "", "-x", &"x".repeat(201)] {
            assert!(!valid_thread(evil), "{evil:?} gilt als gültig");
            assert!(send(&cli, evil, "x", Duration::from_secs(5)).is_err(), "{evil:?} wurde gesendet");
            assert!(!ran.exists(), "{evil:?}: CLI lief");
        }
        for ok in ["thread:abc-1_2", "0f4aa08c-fe88-4e7a"] {
            assert!(valid_thread(ok), "{ok}");
        }
    }
}
