//! Einmal-Link für `xdg-open`: Prozessargumente kann unter Linux jeder Benutzer lesen (`ps`, `/proc/<pid>/cmdline`). Darum
//! bekommt der Browser-Starter nie das Sitzungs-Token, sondern `/open/<code>`. Der Code
//! - gilt genau einmal und höchstens [`LIFETIME`],
//! - gilt nur für eine Verbindung desselben Benutzers (Kernel-Tabelle `/proc/net/tcp`). Ein fremder Versuch wird abgelehnt und
//!   verbraucht den Code nicht, sonst könnte er den Start stören,
//! - öffnet nur die Weiterleitung auf die Sitzungsadresse.
//!
//! Zustände: `leer → ausgestellt → leer` (eingelöst oder abgelaufen). Ein neuer Link ersetzt den alten.

use std::io;
use std::net::TcpStream;
use std::sync::Mutex;
use std::time::{Duration, Instant};

pub const ROUTE: &str = "/open/";
/// Reicht für den Kaltstart eines Browsers
pub const LIFETIME: Duration = Duration::from_secs(60);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Redeem {
    Granted,
    /// Falsch, verbraucht, abgelaufen oder fremder Benutzer: die Antwort verrät nicht, was davon
    Denied,
}

#[derive(Debug, Default)]
pub struct OneTimeLink {
    issued: Mutex<Option<(String, Instant)>>,
}

impl OneTimeLink {
    /// Neuen Code ausstellen; ein früherer gilt ab sofort nicht mehr
    pub fn issue(&self, now: Instant) -> io::Result<String> {
        let code = random_hex()?;
        *self.lock() = Some((code.clone(), now + LIFETIME));
        Ok(code)
    }

    /// `owner`: die Verbindung gehört demselben Benutzer wie dieser Prozess ([`same_user`])
    pub fn redeem(&self, code: &str, owner: bool, now: Instant) -> Redeem {
        let mut issued = self.lock();
        if issued.as_ref().is_some_and(|(_, until)| now >= *until) {
            *issued = None;
        }
        let hit = issued.as_ref().is_some_and(|(want, _)| tell_core::connections::token_matches(want, Some(code)));
        if !(hit && owner) {
            return Redeem::Denied;
        }
        *issued = None;
        Redeem::Granted
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, Option<(String, Instant)>> {
        self.issued.lock().unwrap_or_else(|e| e.into_inner())
    }
}

/// 32 Zufallsbytes des Systems als Hex (Sitzungs-Token, Einmal-Code)
pub fn random_hex() -> io::Result<String> {
    let mut random = [0u8; 32];
    getrandom::fill(&mut random).map_err(io::Error::other)?;
    Ok(random.iter().map(|b| format!("{b:02x}")).collect())
}

/// Gehört das andere Ende dieser Loopback-Verbindung demselben Benutzer? Nicht feststellbar zählt als nein.
#[cfg(target_os = "linux")]
pub fn same_user(stream: &TcpStream) -> bool {
    use std::os::unix::fs::MetadataExt;
    let (Ok(peer), Ok(local), Ok(me)) = (stream.peer_addr(), stream.local_addr(), std::fs::metadata("/proc/self")) else {
        return false;
    };
    std::fs::read_to_string("/proc/net/tcp").is_ok_and(|table| peer_uid(&table, peer, local) == Some(me.uid()))
}

/// Außerhalb von Linux stellt niemand Einmal-Links aus
#[cfg(not(target_os = "linux"))]
pub fn same_user(_: &TcpStream) -> bool {
    false
}

/// UID des Sockets `peer → local` aus `/proc/net/tcp` (Adressen hexadezimal in Speicherreihenfolge, Port in Netzreihenfolge)
#[cfg(any(target_os = "linux", test))]
fn peer_uid(table: &str, peer: std::net::SocketAddr, local: std::net::SocketAddr) -> Option<u32> {
    let hex = |a: std::net::SocketAddr| match a {
        std::net::SocketAddr::V4(a) => Some(format!("{:08X}:{:04X}", u32::from_ne_bytes(a.ip().octets()), a.port())),
        std::net::SocketAddr::V6(_) => None,
    };
    let (from, to) = (hex(peer)?, hex(local)?);
    table.lines().skip(1).find_map(|line| {
        let f: Vec<&str> = line.split_whitespace().collect();
        // Nur bestehende Verbindungen (01): ein Socket in TIME_WAIT trägt keinen Besitzer mehr und meldet 0
        (f.len() > 7 && f[1] == from && f[2] == to && f[3] == "01").then(|| f[7].parse().ok()).flatten()
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn peer_uid_matches_only_the_exact_established_connection() {
        let table = "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n\
            \x20  0: 0100007F:BA73 0100007F:C001 01 00000000:00000000 00:00000000 00000000  1000        0 1\n\
            \x20  1: 0100007F:C001 0100007F:BA73 01 00000000:00000000 00:00000000 00000000  1001        0 2\n\
            \x20  2: 0100007F:C002 0100007F:BA73 06 00000000:00000000 03:00000000 00000000     0        0 0\n";
        let at = |port: u16| std::net::SocketAddr::from(([127, 0, 0, 1], port));
        if cfg!(target_endian = "little") {
            assert_eq!(peer_uid(table, at(0xC001), at(0xBA73)), Some(1001), "die Client-Seite zählt, nicht unser Ende");
            assert_eq!(peer_uid(table, at(0xC002), at(0xBA73)), None, "TIME_WAIT hat keinen Besitzer");
            assert_eq!(peer_uid(table, at(0xC003), at(0xBA73)), None);
        }
        assert_eq!(peer_uid("", at(1), at(2)), None);
    }

    /// Modell: höchstens ein offener Code. Alle Ereignisfolgen der Länge 5 über zwei Codes, Eigentümer/Fremder und Zeit.
    #[test]
    fn mbt_one_time_link_grants_at_most_once_only_to_the_owner_and_only_in_time() {
        #[derive(Clone, Copy, Debug)]
        enum Ev { Issue, Owner, Stranger, Wrong, OldCode, Wait }
        const ALL: [Ev; 6] = [Ev::Issue, Ev::Owner, Ev::Stranger, Ev::Wrong, Ev::OldCode, Ev::Wait];
        let start = Instant::now();
        for n in 0..ALL.len().pow(5) {
            let link = OneTimeLink::default();
            let (mut now, mut codes, mut open, mut grants) = (start, Vec::<String>::new(), None::<Instant>, 0usize);
            let mut rest = n;
            for _ in 0..5 {
                let ev = ALL[rest % ALL.len()];
                rest /= ALL.len();
                let current = codes.last().cloned().unwrap_or_default();
                let (got, want) = match ev {
                    Ev::Issue => {
                        codes.push(link.issue(now).unwrap());
                        open = Some(now + LIFETIME);
                        continue;
                    }
                    Ev::Wait => {
                        now += LIFETIME;
                        continue;
                    }
                    Ev::Owner => (link.redeem(&current, true, now), open.is_some_and(|until| now < until)),
                    Ev::Stranger => (link.redeem(&current, false, now), false),
                    Ev::Wrong => (link.redeem(&"0".repeat(64), true, now), false),
                    Ev::OldCode => match codes.len() {
                        0 | 1 => continue,
                        len => (link.redeem(&codes[len - 2].clone(), true, now), false),
                    },
                };
                assert_eq!(got == Redeem::Granted, want, "{ev:?} in Folge {n}");
                if want {
                    open = None;
                    grants += 1;
                }
                assert!(grants <= codes.len(), "nie mehr Einlösungen als Links");
            }
        }
    }
}
