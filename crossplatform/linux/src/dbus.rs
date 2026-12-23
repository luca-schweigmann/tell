//! Das kleine Stück D-Bus, das der Schlüsselbund ([`crate::sealer`]) braucht: anmelden, eine Methode rufen, auf ihre Antwort
//! warten. Direkt über den Socket der Sitzung, damit kein Geheimnis je durch einen Hilfsprozess oder dessen Argumente läuft.

use std::{
    fmt, io,
    io::{Read, Write},
    os::unix::{fs::MetadataExt, net::UnixStream},
    time::{Duration, Instant},
};

pub const METHOD_CALL: u8 = 1;
pub const METHOD_RETURN: u8 = 2;
pub const ERROR: u8 = 3;

/// Mehr schickt kein Schlüsselbund. Schützt vor einer Antwort, die den Speicher füllt.
const MAX_MESSAGE: usize = 1 << 20;

#[derive(Debug)]
pub enum BusError {
    /// Unter keiner Adresse lauscht ein Bus
    NoBus,
    /// Der Angerufene antwortet mit einem Fehler
    Remote { name: String, message: String },
    Io(io::Error),
}

impl fmt::Display for BusError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::NoBus => f.write_str("kein Sitzungs-Bus"),
            Self::Remote { name, message } => write!(f, "{name}: {message}"),
            Self::Io(e) if matches!(e.kind(), io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut) => f.write_str("keine Antwort"),
            Self::Io(e) => e.fmt(f),
        }
    }
}

impl From<io::Error> for BusError {
    fn from(e: io::Error) -> Self {
        Self::Io(e)
    }
}

fn broken() -> BusError {
    BusError::Io(io::Error::new(io::ErrorKind::InvalidData, "ungültige D-Bus-Nachricht"))
}

// MARK: Bytes

/// Schreibt Werte mit der Ausrichtung des Protokolls (little-endian)
#[derive(Default)]
pub struct Writer(pub Vec<u8>);

impl Writer {
    pub fn align(&mut self, to: usize) {
        self.0.resize(self.0.len().next_multiple_of(to), 0);
    }
    pub fn u32(&mut self, v: u32) -> &mut Self {
        self.align(4);
        self.0.extend(v.to_le_bytes());
        self
    }
    /// `s` und `o`
    pub fn str(&mut self, s: &str) -> &mut Self {
        self.bytes(s.as_bytes());
        self.0.push(0);
        self
    }
    /// `ay`
    pub fn bytes(&mut self, b: &[u8]) -> &mut Self {
        self.u32(b.len() as u32);
        self.0.extend(b);
        self
    }
    /// `g`, auch als Kopf einer Variante
    pub fn sig(&mut self, s: &str) -> &mut Self {
        self.0.push(s.len() as u8);
        self.0.extend(s.as_bytes());
        self.0.push(0);
        self
    }
    /// Array, dessen Elemente auf `to` Bytes ausgerichtet sind
    pub fn array(&mut self, to: usize, fill: impl FnOnce(&mut Self)) -> &mut Self {
        self.u32(0);
        let at = self.0.len() - 4;
        self.align(to);
        let start = self.0.len();
        fill(self);
        let len = (self.0.len() - start) as u32;
        self.0[at..at + 4].copy_from_slice(&len.to_le_bytes());
        self
    }
    /// `a{ss}`
    pub fn dict(&mut self, entries: &[(&str, &str)]) -> &mut Self {
        self.array(8, |w| {
            for (k, v) in entries {
                w.align(8);
                w.str(k).str(v);
            }
        })
    }
}

/// Liest, was [`Writer`] schreibt. `None`: Nachricht zu kurz oder ungültig.
pub struct Reader<'a> {
    pub bytes: &'a [u8],
    pub pos: usize,
}

impl<'a> Reader<'a> {
    pub fn new(bytes: &'a [u8]) -> Self {
        Self { bytes, pos: 0 }
    }
    pub fn align(&mut self, to: usize) {
        self.pos = self.pos.next_multiple_of(to);
    }
    fn take(&mut self, n: usize) -> Option<&'a [u8]> {
        let part = self.bytes.get(self.pos..self.pos.checked_add(n)?)?;
        self.pos += n;
        Some(part)
    }
    pub fn byte(&mut self) -> Option<u8> {
        self.take(1).map(|b| b[0])
    }
    pub fn u32(&mut self) -> Option<u32> {
        self.align(4);
        self.take(4).map(|b| u32::from_le_bytes([b[0], b[1], b[2], b[3]]))
    }
    pub fn bytes(&mut self) -> Option<&'a [u8]> {
        let n = self.u32()? as usize;
        self.take(n)
    }
    pub fn str(&mut self) -> Option<&'a str> {
        let s = self.bytes()?;
        self.take(1)?;
        std::str::from_utf8(s).ok()
    }
    pub fn sig(&mut self) -> Option<&'a str> {
        let n = self.byte()? as usize;
        let s = self.take(n)?;
        self.take(1)?;
        std::str::from_utf8(s).ok()
    }
    /// `as` und `ao`
    pub fn strings(&mut self) -> Option<Vec<String>> {
        let end = (self.u32()? as usize).checked_add(self.pos)?;
        if end > self.bytes.len() {
            return None;
        }
        let mut out = vec![];
        while self.pos < end {
            out.push(self.str()?.to_owned());
        }
        (self.pos == end).then_some(out)
    }
    /// `v` mit einem Wahrheitswert
    pub fn bool_variant(&mut self) -> Option<bool> {
        (self.sig()? == "b").then(|| self.u32())?.map(|v| v != 0)
    }
}

// MARK: Nachrichten

#[derive(Debug, Default)]
pub struct Message {
    pub kind: u8,
    pub serial: u32,
    pub reply_to: u32,
    pub path: String,
    pub member: String,
    pub error: String,
    pub signature: String,
    pub body: Vec<u8>,
}

/// Ziel und Methode eines Aufrufs
#[derive(Clone, Copy)]
pub struct Target<'a> {
    pub dest: &'a str,
    pub path: &'a str,
    pub interface: &'a str,
    pub member: &'a str,
}

fn header(kind: u8, serial: u32, body: usize, fields: &[(u8, &str, &str)], reply_to: Option<u32>) -> Vec<u8> {
    let mut w = Writer(vec![b'l', kind, 0, 1]);
    w.u32(body as u32).u32(serial);
    w.array(8, |w| {
        for (code, ty, value) in fields.iter().filter(|f| !f.2.is_empty()) {
            w.align(8);
            w.0.push(*code);
            w.sig(ty);
            if *ty == "g" { w.sig(value) } else { w.str(value) };
        }
        if let Some(serial) = reply_to {
            w.align(8);
            w.0.push(5);
            w.sig("u").u32(serial);
        }
    });
    w.align(8);
    w.0
}

pub fn call_message(serial: u32, t: Target, signature: &str, body: &[u8]) -> Vec<u8> {
    let fields = [(1, "o", t.path), (2, "s", t.interface), (3, "s", t.member), (6, "s", t.dest), (8, "g", signature)];
    [header(METHOD_CALL, serial, body.len(), &fields, None), body.to_vec()].concat()
}

/// Antwort auf `reply_to`; mit `error` eine Fehlermeldung dieses Namens
pub fn reply_message(serial: u32, reply_to: u32, error: &str, signature: &str, body: &[u8]) -> Vec<u8> {
    let kind = if error.is_empty() { METHOD_RETURN } else { ERROR };
    [header(kind, serial, body.len(), &[(4, "s", error), (8, "g", signature)], Some(reply_to)), body.to_vec()].concat()
}

/// Nächste Nachricht vom Socket. Alles Unerwartete ist ein Fehler, nie eine halbe Nachricht.
pub fn read_message(s: &mut impl Read) -> Result<Message, BusError> {
    let mut head = [0; 16];
    s.read_exact(&mut head)?;
    if head[0] != b'l' || head[3] != 1 {
        return Err(broken());
    }
    let word = |at: usize| u32::from_le_bytes([head[at], head[at + 1], head[at + 2], head[at + 3]]) as usize;
    let (body, fields) = (word(4), word(12));
    if body > MAX_MESSAGE || fields > MAX_MESSAGE {
        return Err(broken());
    }
    let mut rest = vec![0; fields.next_multiple_of(8) + body];
    s.read_exact(&mut rest)?;
    let mut m = Message { kind: head[1], serial: word(8) as u32, body: rest.split_off(fields.next_multiple_of(8)), ..Message::default() };
    let mut r = Reader::new(&rest[..fields]);
    while r.pos < fields {
        r.align(8);
        let code = r.byte().ok_or_else(broken)?;
        let value = match r.sig().ok_or_else(broken)? {
            "u" => r.u32().map(|v| { if code == 5 { m.reply_to = v } String::new() }),
            "g" => r.sig().map(str::to_owned),
            "s" | "o" => r.str().map(str::to_owned),
            _ => None,
        }
        .ok_or_else(broken)?;
        match code {
            1 => m.path = value,
            3 => m.member = value,
            4 => m.error = value,
            8 => m.signature = value,
            _ => {}
        }
    }
    Ok(m)
}

// MARK: Verbindung

pub struct Bus {
    stream: UnixStream,
    serial: u32,
    until: Instant,
}

impl Bus {
    /// Erste erreichbare Adresse aus `DBUS_SESSION_BUS_ADDRESS`. `patience` gilt für die ganze Verbindung, nicht je Aufruf.
    pub fn connect(addresses: &str, patience: Duration) -> Result<Self, BusError> {
        let until = Instant::now() + patience;
        for address in addresses.split(';').filter(|a| !a.is_empty()) {
            match open(address) {
                Ok(stream) => {
                    let mut bus = Self { stream, serial: 0, until };
                    bus.login()?;
                    return Ok(bus);
                }
                Err(e) if matches!(e.kind(), io::ErrorKind::NotFound | io::ErrorKind::ConnectionRefused) => {}
                Err(e) => return Err(e.into()),
            }
        }
        Err(BusError::NoBus)
    }

    fn arm(&self) -> io::Result<()> {
        let left = self.until.saturating_duration_since(Instant::now());
        if left.is_zero() {
            return Err(io::ErrorKind::TimedOut.into());
        }
        self.stream.set_read_timeout(Some(left))?;
        self.stream.set_write_timeout(Some(left))
    }

    fn login(&mut self) -> Result<(), BusError> {
        self.arm()?;
        // Der Bus prüft die Benutzerkennung selbst am Socket
        let uid: String = std::fs::metadata("/proc/self")?.uid().to_string().bytes().map(|b| format!("{b:02x}")).collect();
        self.stream.write_all(format!("\0AUTH EXTERNAL {uid}\r\n").as_bytes())?;
        let mut line = vec![];
        while !line.ends_with(b"\r\n") {
            let mut b = [0];
            self.arm()?;
            self.stream.read_exact(&mut b)?;
            line.push(b[0]);
            if line.len() > 512 {
                return Err(broken());
            }
        }
        if !line.starts_with(b"OK") {
            return Err(BusError::Io(io::Error::new(io::ErrorKind::PermissionDenied, "Sitzungs-Bus lehnt die Anmeldung ab")));
        }
        self.stream.write_all(b"BEGIN\r\n")?;
        let bus = "org.freedesktop.DBus";
        self.call(Target { dest: bus, path: "/org/freedesktop/DBus", interface: bus, member: "Hello" }, "", &[]).map(drop)
    }

    /// Methode rufen und auf genau ihre Antwort warten
    pub fn call(&mut self, target: Target, signature: &str, body: &[u8]) -> Result<Message, BusError> {
        self.serial += 1;
        self.arm()?;
        self.stream.write_all(&call_message(self.serial, target, signature, body))?;
        loop {
            self.arm()?;
            let m = read_message(&mut self.stream)?;
            match m.kind {
                METHOD_RETURN if m.reply_to == self.serial => return Ok(m),
                ERROR if m.reply_to == self.serial => {
                    let message = if m.signature.starts_with('s') { Reader::new(&m.body).str().unwrap_or("").to_owned() } else { String::new() };
                    return Err(BusError::Remote { name: m.error, message });
                }
                _ => {} // Signale
            }
        }
    }
}

/// `unix:path=…` oder `unix:abstract=…`. Andere Transporte gelten als nicht erreichbar.
fn open(address: &str) -> io::Result<UnixStream> {
    let (transport, pairs) = address.split_once(':').unwrap_or((address, ""));
    let value = |key: &str| pairs.split(',').find_map(|p| p.strip_prefix(key)?.strip_prefix('=')).map(unescape);
    if transport == "unix" {
        if let Some(path) = value("path") {
            return UnixStream::connect(std::path::Path::new(<std::ffi::OsStr as std::os::unix::ffi::OsStrExt>::from_bytes(&path)));
        }
        #[cfg(target_os = "linux")]
        if let Some(name) = value("abstract") {
            use std::os::linux::net::SocketAddrExt;
            return UnixStream::connect_addr(&std::os::unix::net::SocketAddr::from_abstract_name(name)?);
        }
    }
    Err(io::Error::new(io::ErrorKind::Unsupported, format!("Sitzungs-Bus über „{transport}“ wird nicht unterstützt")))
}

/// `%41` → `A`
fn unescape(s: &str) -> Vec<u8> {
    let mut out = vec![];
    let mut rest = s.as_bytes();
    while let Some((&b, tail)) = rest.split_first() {
        let hex = tail.get(..2).and_then(|h| std::str::from_utf8(h).ok()).and_then(|h| u8::from_str_radix(h, 16).ok());
        match hex {
            Some(v) if b == b'%' => {
                out.push(v);
                rest = &tail[2..];
            }
            _ => {
                out.push(b);
                rest = tail;
            }
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_call_has_the_bytes_of_the_specification() {
        let bus = "org.freedesktop.DBus";
        let m = call_message(1, Target { dest: bus, path: "/org/freedesktop/DBus", interface: bus, member: "Hello" }, "", &[]);
        // Von Hand nach der Spezifikation: 16 Byte Kopf, dann Pfad (30), Schnittstelle (29), Methode (14) und Ziel (29), je auf 8
        // Bytes ausgerichtet: 32 + 32 + 16 + 29 = 109
        assert_eq!(&m[..16], [b'l', 1, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 109, 0, 0, 0]);
        assert_eq!(&m[16..24], [1, 1, b'o', 0, 21, 0, 0, 0]);
        assert_eq!(m.len() % 8, 0);
    }

    #[test]
    fn messages_roundtrip_and_every_cut_is_an_error() {
        let mut body = Writer::default();
        body.dict(&[("a", "1"), ("lang", "zwei")]).bytes(b"\0\xff").str("ende");
        let sent = reply_message(7, 3, "", "a{ss}ays", &body.0);
        let got = read_message(&mut &sent[..]).unwrap();
        assert_eq!((got.kind, got.serial, got.reply_to, got.signature.as_str(), &got.body), (METHOD_RETURN, 7, 3, "a{ss}ays", &body.0));
        for cut in 0..sent.len() {
            assert!(read_message(&mut &sent[..cut]).is_err(), "nach {cut} Bytes");
        }
        let mut huge = sent.clone();
        huge[4..8].copy_from_slice(&u32::MAX.to_le_bytes());
        assert!(read_message(&mut &huge[..]).is_err());
    }

    #[test]
    fn addresses_are_read_like_the_reference_implementation() {
        assert_eq!(unescape("/run/user/1000/a%20b%"), b"/run/user/1000/a b%");
        let gone = |a: &str| matches!(Bus::connect(a, Duration::from_secs(1)), Err(BusError::NoBus));
        assert!(gone("") && gone("unix:path=/gibt/es/nicht,guid=1") && gone("unix:abstract=tell-gibt-es-nicht"));
        assert!(matches!(Bus::connect("tcp:host=x", Duration::from_secs(1)), Err(BusError::Io(_))), "unbekannt heißt Fehler, nicht „kein Bus“");
    }
}
