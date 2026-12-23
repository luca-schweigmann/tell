//! Secret Service auf einem eigenen Socket: Bus und Schlüsselbund in einem, mit den Zuständen, die ein echter haben kann.
//! Spricht dasselbe Protokoll wie `dbus-daemon` mit GNOME Keyring. Gegen die echten beiden prüft `scripts/e2e-linux-sync.mjs`.

use std::{
    collections::BTreeMap,
    io::{Read, Write},
    os::unix::net::{UnixListener, UnixStream},
    path::Path,
    sync::{Arc, Mutex},
    time::Duration,
};
use tell_linux::dbus::{read_message, reply_message, Message, Reader, Writer};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Mode {
    /// Bus da, aber kein Schlüsselbund und keiner startbar
    Absent,
    Open,
    /// GNOME Keyring: nennt gesperrte Einträge, will zum Anlegen einen Dialog
    Locked,
    /// KWallet: findet in einem geschlossenen Bund nichts
    LockedHidden,
    /// Jeder Aufruf scheitert
    Broken,
    /// Eingerichtet, startet aber nicht
    StartFails,
    /// Antwortet nie
    Silent,
}

pub type Item = (BTreeMap<String, String>, Vec<u8>);

pub struct State {
    pub mode: Mode,
    pub items: Vec<Item>,
    /// Aufrufe, die Tell nie machen darf: Dialog, Entsperren, Löschen, Ersetzen
    pub forbidden: Vec<String>,
}

#[derive(Clone)]
pub struct FakeKeyring {
    pub state: Arc<Mutex<State>>,
    pub address: String,
}

const SERVICE: &str = "org.freedesktop.secrets";

impl FakeKeyring {
    pub fn start(dir: &Path, mode: Mode) -> Self {
        let path = dir.join("bus");
        let listener = UnixListener::bind(&path).unwrap();
        let state = Arc::new(Mutex::new(State { mode, items: vec![], forbidden: vec![] }));
        let shared = state.clone();
        std::thread::spawn(move || {
            for stream in listener.incoming().flatten() {
                let state = shared.clone();
                std::thread::spawn(move || serve(stream, &state));
            }
        });
        Self { state, address: format!("unix:path={}", path.display()) }
    }
    pub fn set(&self, mode: Mode) {
        self.state.lock().unwrap().mode = mode;
    }
}

fn serve(mut s: UnixStream, state: &Mutex<State>) -> Option<()> {
    let mut line = || {
        let mut out = vec![];
        while !out.ends_with(b"\r\n") {
            let mut b = [0];
            s.read_exact(&mut b).ok()?;
            out.push(b[0]);
        }
        if out.starts_with(b"\0AUTH EXTERNAL ") {
            s.write_all(b"OK 0123456789abcdef0123456789abcdef\r\n").ok()?;
        }
        Some(out)
    };
    while line()? != b"BEGIN\r\n" {}
    loop {
        let m = read_message(&mut s).ok()?;
        let mut state = state.lock().unwrap();
        if state.mode == Mode::Silent && m.member != "Hello" {
            drop(state);
            std::thread::sleep(Duration::from_secs(20));
            return None;
        }
        let answer = match state.answer(&m) {
            Ok((signature, body)) => reply_message(1, m.serial, "", signature, &body.0),
            Err(error) => reply_message(1, m.serial, error, "s", &Writer::default().str("absichtlich").0),
        };
        s.write_all(&answer).ok()?;
    }
}

fn strings(w: &mut Writer, values: &[String]) {
    w.array(4, |w| values.iter().for_each(|v| { w.str(v); }));
}

fn read_dict(r: &mut Reader) -> BTreeMap<String, String> {
    let len = r.u32().unwrap() as usize;
    r.align(8);
    let end = r.pos + len;
    let mut out = BTreeMap::new();
    while r.pos < end {
        r.align(8);
        out.insert(r.str().unwrap().into(), r.str().unwrap().into());
    }
    out
}

impl State {
    fn locked(&self) -> bool {
        matches!(self.mode, Mode::Locked | Mode::LockedHidden)
    }

    fn answer(&mut self, m: &Message) -> Result<(&'static str, Writer), &'static str> {
        let mut w = Writer::default();
        let mut r = Reader::new(&m.body);
        match m.member.as_str() {
            "Hello" => return Ok(("s", { w.str(":1.1"); w })),
            "ListNames" | "ListActivatableNames" => {
                let here = if self.mode == Mode::StartFails { m.member == "ListActivatableNames" } else { self.mode != Mode::Absent && m.member == "ListNames" };
                let names = ["org.freedesktop.DBus", SERVICE].map(str::to_owned);
                strings(&mut w, &names[..1 + here as usize]);
                return Ok(("as", w));
            }
            _ => {}
        }
        match self.mode {
            Mode::Absent => return Err("org.freedesktop.DBus.Error.ServiceUnknown"),
            Mode::StartFails => return Err("org.freedesktop.DBus.Error.Spawn.ChildExited"),
            Mode::Broken => return Err("org.freedesktop.DBus.Error.Failed"),
            _ => {}
        }
        match m.member.as_str() {
            "OpenSession" => {
                w.sig("s").str("").str("/session/1");
                Ok(("vo", w))
            }
            "SearchItems" => {
                let want = read_dict(&mut r);
                let hits: Vec<String> = (0..self.items.len()).filter(|i| want.iter().all(|(k, v)| self.items[*i].0.get(k) == Some(v))).map(|i| format!("/item/{i}")).collect();
                let (open, locked) = match self.mode {
                    Mode::Locked => (vec![], hits),
                    Mode::LockedHidden => (vec![], vec![]),
                    _ => (hits, vec![]),
                };
                strings(&mut w, &open);
                strings(&mut w, &locked);
                Ok(("aoao", w))
            }
            "Get" => {
                w.sig("b").u32(self.locked() as u32);
                Ok(("v", w))
            }
            "GetSecret" if self.locked() => Err("org.freedesktop.Secret.Error.IsLocked"),
            "GetSecret" => {
                let item = m.path.strip_prefix("/item/").and_then(|i| self.items.get(i.parse::<usize>().ok()?)).ok_or("org.freedesktop.Secret.Error.NoSuchObject")?;
                w.str("/session/1").bytes(b"").bytes(&item.1).str("text/plain");
                Ok(("(oayays)", w))
            }
            "CreateItem" if self.locked() => {
                w.str("/").str("/prompt/1");
                Ok(("oo", w))
            }
            "CreateItem" => {
                let end = r.u32().unwrap() as usize;
                r.align(8);
                let end = r.pos + end;
                let mut attributes = BTreeMap::new();
                while r.pos < end {
                    r.align(8);
                    r.str().unwrap();
                    match r.sig().unwrap() {
                        "s" => drop(r.str().unwrap()),
                        "a{ss}" => attributes = read_dict(&mut r),
                        other => panic!("unerwartete Eigenschaft {other}"),
                    }
                }
                r.align(8);
                r.str().unwrap();
                r.bytes().unwrap();
                let secret = r.bytes().unwrap().to_vec();
                r.str().unwrap();
                if r.u32().unwrap() != 0 {
                    self.forbidden.push("CreateItem mit Ersetzen".into());
                }
                self.items.push((attributes, secret));
                w.str(&format!("/item/{}", self.items.len() - 1)).str("/");
                Ok(("oo", w))
            }
            other => {
                self.forbidden.push(other.into());
                Err("org.freedesktop.DBus.Error.UnknownMethod")
            }
        }
    }
}
