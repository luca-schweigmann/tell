//! Der Sync-Schlüssel unter Linux: versiegelt mit einem Schlüssel aus dem Schlüsselbund der Sitzung (Secret Service, also
//! GNOME Keyring, KWallet oder KeePassXC). Gesprochen wird direkt über D-Bus ([`crate::dbus`]), nie über einen Hilfsprozess.
//!
//! Regeln:
//! - **Schlüsselbund da, aber gesperrt, ohne Antwort oder mit Fehler:** Lesen und Schreiben scheitern. Nie weicht Tell dann auf
//!   eine Klartext-Datei aus, nie öffnet es ungefragt einen Passwortdialog.
//! - **Gar kein Schlüsselbund** (weder läuft einer, noch kann der Bus einen starten): Der Schlüssel liegt als Datei nur für
//!   diesen Benutzer (0600), und `GET /api/sync` warnt. Liegt schon eine im Schlüsselbund versiegelte Kopplung da, scheitert
//!   auch das: Sie wird nicht im Klartext überschrieben.
//! - Tell legt im Schlüsselbund nur an. Vorhandene Einträge ändert oder ersetzt es nie.
//!
//! Dateiinhalt nach dem Kopf aus `tell_core::connections`: `keyring <Kennung>\n<Umschlag>` oder `file-0600\n<Klartext>`. Die
//! Kennung nennt den Eintrag, mit dem der Umschlag aufgeht. Sie ist ein Hash und verrät den Schlüssel nicht.

use crate::dbus::{Bus, BusError, Message, Reader, Target, Writer};
use std::{
    fmt, fs, io,
    path::{Path, PathBuf},
    time::Duration,
};
use tell_core::connections::{Sealer, SEAL_MAGIC};
use tell_desktop::sync::{SyncEnvelope, SyncKey};

/// Mehr Zeit bekommt der Schlüsselbund je Zugriff nicht: Die Oberfläche fragt den Status alle paar Sekunden ab
const PATIENCE: Duration = Duration::from_secs(3);

const SCHEME: &str = "linux";
const IN_KEYRING: &[u8] = b"keyring ";
const IN_FILE: &[u8] = b"file-0600\n";

const SERVICE: &str = "org.freedesktop.secrets";
const SERVICE_PATH: &str = "/org/freedesktop/secrets";
const DEFAULT_COLLECTION: &str = "/org/freedesktop/secrets/aliases/default";

/// Warum der Schlüsselbund nicht hilft
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum KeyringError {
    /// Dieses System hat keinen. Nur das erlaubt die 0600-Datei.
    Absent,
    Locked,
    /// Unser Eintrag ist nicht (mehr) da
    Missing,
    Failed(String),
}

impl fmt::Display for KeyringError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Absent => f.write_str("kein Schlüsselbund erreichbar"),
            Self::Locked => f.write_str("der Schlüsselbund ist gesperrt, bitte entsperren"),
            Self::Missing => f.write_str("der Eintrag von Tell fehlt im Schlüsselbund"),
            Self::Failed(e) => write!(f, "der Schlüsselbund meldet einen Fehler: {e}"),
        }
    }
}

impl From<BusError> for KeyringError {
    fn from(e: BusError) -> Self {
        match e {
            BusError::NoBus => Self::Absent,
            BusError::Remote { name, .. } if name == "org.freedesktop.Secret.Error.IsLocked" => Self::Locked,
            e => Self::Failed(e.to_string()),
        }
    }
}

impl From<KeyringError> for io::Error {
    fn from(e: KeyringError) -> Self {
        io::Error::new(io::ErrorKind::PermissionDenied, e.to_string())
    }
}

type Result<T> = std::result::Result<T, KeyringError>;

fn garbled() -> KeyringError {
    KeyringError::Failed("unverständliche Antwort".into())
}

// MARK: Schlüsselbund

/// Offene Verbindung zum Schlüsselbund
struct Keyring {
    bus: Bus,
    session: String,
}

impl Keyring {
    fn open(address: &str) -> Result<Self> {
        let mut bus = Bus::connect(address, PATIENCE)?;
        let dbus = Target { dest: "org.freedesktop.DBus", path: "/org/freedesktop/DBus", interface: "org.freedesktop.DBus", member: "" };
        // „Nicht da“ heißt: läuft nicht und ist auch nicht startbar. Ein eingerichteter, der nicht startet, ist ein Fehler.
        let mut known = false;
        for member in ["ListNames", "ListActivatableNames"] {
            let names = bus.call(Target { member, ..dbus }, "", &[])?;
            known |= Reader::new(&names.body).strings().ok_or_else(garbled)?.iter().any(|n| n == SERVICE);
        }
        if !known {
            return Err(KeyringError::Absent);
        }
        let mut keyring = Self { bus, session: String::new() };
        // „plain“: Das Geheimnis läuft über den Socket der Sitzung, den ohnehin nur dieser Benutzer lesen kann
        let mut body = Writer::default();
        body.str("plain").sig("s").str("");
        let opened = keyring.call(SERVICE_PATH, "org.freedesktop.Secret.Service", "OpenSession", "sv", &body.0)?;
        let mut r = Reader::new(&opened.body);
        let session = r.sig().filter(|s| *s == "s").and_then(|_| r.str()).and_then(|_| r.str());
        keyring.session = session.ok_or_else(garbled)?.to_owned();
        Ok(keyring)
    }

    fn call(&mut self, path: &str, interface: &str, member: &str, signature: &str, body: &[u8]) -> Result<Message> {
        Ok(self.bus.call(Target { dest: SERVICE, path, interface, member }, signature, body)?)
    }

    /// Geheimnis eines Eintrags mit diesen Merkmalen
    fn find(&mut self, attributes: &[(&str, &str)]) -> Result<SyncKey> {
        let mut query = Writer::default();
        query.dict(attributes);
        let found = self.call(SERVICE_PATH, "org.freedesktop.Secret.Service", "SearchItems", "a{ss}", &query.0)?;
        let mut r = Reader::new(&found.body);
        let (open, locked) = r.strings().zip(r.strings()).ok_or_else(garbled)?;
        let Some(item) = open.first() else {
            // KWallet findet in einem geschlossenen Bund nichts: Dann ist „fehlt“ nicht bewiesen
            return Err(if locked.is_empty() && !self.default_locked()? { KeyringError::Missing } else { KeyringError::Locked });
        };
        let mut body = Writer::default();
        body.str(&self.session);
        let secret = self.call(item, "org.freedesktop.Secret.Item", "GetSecret", "o", &body.0)?;
        // (oayays): Sitzung, Parameter, Geheimnis, Art
        let mut r = Reader::new(&secret.body);
        let value = r.str().and_then(|_| r.bytes()).and_then(|_| r.bytes()).ok_or_else(garbled)?;
        parse_key(value).ok_or_else(|| KeyringError::Failed("der Eintrag von Tell ist beschädigt".into()))
    }

    fn default_locked(&mut self) -> Result<bool> {
        let mut body = Writer::default();
        body.str("org.freedesktop.Secret.Collection").str("Locked");
        let answer = self.call(DEFAULT_COLLECTION, "org.freedesktop.DBus.Properties", "Get", "ss", &body.0)?;
        Reader::new(&answer.body).bool_variant().ok_or_else(garbled)
    }

    /// Vorhandenen Schlüssel nehmen, sonst einen neuen Eintrag anlegen
    fn key_for_sealing(&mut self) -> Result<SyncKey> {
        match self.find(&OURS) {
            Err(KeyringError::Missing) => {}
            known => return known,
        }
        let key = SyncKey::random().map_err(|e| KeyringError::Failed(e.to_string()))?;
        let id = key.vault_id();
        let mut w = Writer::default();
        w.array(8, |w| {
            w.align(8);
            w.str("org.freedesktop.Secret.Item.Label").sig("s").str("Tell Geräte-Sync");
            w.align(8);
            w.str("org.freedesktop.Secret.Item.Attributes").sig("a{ss}").dict(&[OURS[0], OURS[1], ("id", &id)]);
        });
        w.align(8);
        w.str(&self.session).bytes(b"").bytes(hex(&key.root_data()).as_bytes()).str("text/plain");
        w.u32(0); // nie ersetzen
        let made = self.call(DEFAULT_COLLECTION, "org.freedesktop.Secret.Collection", "CreateItem", "a{sv}(oayays)b", &w.0)?;
        // Kein Eintrag, dafür ein Dialog: ohne den Nutzer geht es nicht, und ungefragt öffnet Tell keinen
        if Reader::new(&made.body).str().ok_or_else(garbled)? == "/" {
            return Err(KeyringError::Locked);
        }
        // Erst zurücklesen, dann damit versiegeln: Was der Schlüsselbund nicht hergibt, ginge sonst verloren
        self.find(&[OURS[0], OURS[1], ("id", &id)])
    }
}

/// Merkmale aller Einträge von Tell
const OURS: [(&str, &str); 2] = [("xdg:schema", "app.usetell.Sync"), ("application", "tell")];

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn parse_key(text: &[u8]) -> Option<SyncKey> {
    let text = std::str::from_utf8(text).ok().filter(|t| t.len() == 32 && t.bytes().all(|b| b.is_ascii_hexdigit()))?;
    Some(SyncKey::from_root(u128::from_str_radix(text, 16).ok()?.to_be_bytes()))
}

// MARK: Versiegelung

/// Wo der Sync-Schlüssel liegt
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Storage {
    Keyring,
    /// Klartext, nur durch Dateirechte geschützt
    File,
}

/// `None`: keine Kopplung da
pub fn storage(pairing: &Path) -> io::Result<Option<Storage>> {
    let bytes = match fs::read(pairing) {
        Ok(bytes) => bytes,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(e),
    };
    let plain = match bytes.strip_prefix(SEAL_MAGIC) {
        Some(sealed) => sealed.strip_prefix(SCHEME.as_bytes()).and_then(|r| r.strip_prefix(b"\n")).is_some_and(|r| r.starts_with(IN_FILE)),
        None => true,
    };
    Ok(Some(if plain { Storage::File } else { Storage::Keyring }))
}

pub struct LinuxSealer {
    /// `pairing.json`: entscheidet, ob eine Klartext-Datei noch infrage kommt
    pub pairing: PathBuf,
    /// Adressen des Sitzungs-Busses, leer ohne
    pub bus: String,
}

impl LinuxSealer {
    pub fn new(home: &Path, env: &dyn Fn(&str) -> Option<String>) -> Self {
        let set = |k: &str| env(k).filter(|v| !v.is_empty());
        let bus = set("DBUS_SESSION_BUS_ADDRESS").or_else(|| set("XDG_RUNTIME_DIR").map(|dir| format!("unix:path={dir}/bus")));
        Self { pairing: home.join("data/sync/pairing.json"), bus: bus.unwrap_or_default() }
    }

    /// Hat dieses System gar keinen Schlüsselbund?
    pub fn absent(&self) -> bool {
        matches!(Keyring::open(&self.bus), Err(KeyringError::Absent))
    }
}

impl Sealer for LinuxSealer {
    fn scheme(&self) -> &'static str {
        SCHEME
    }

    fn protect(&self, plain: &[u8]) -> io::Result<Vec<u8>> {
        match Keyring::open(&self.bus).and_then(|mut k| k.key_for_sealing()) {
            Ok(key) => {
                let sealed = SyncEnvelope::seal_payload(plain, &key).map_err(|e| io::Error::other(e.to_string()))?;
                Ok([IN_KEYRING, key.vault_id().as_bytes(), b"\n", &sealed].concat())
            }
            Err(KeyringError::Absent) if storage(&self.pairing)? != Some(Storage::Keyring) => Ok([IN_FILE, plain].concat()),
            Err(e) => Err(io::Error::new(io::ErrorKind::PermissionDenied, format!("Sync-Schlüssel nicht gespeichert: {e}."))),
        }
    }

    fn unprotect(&self, sealed: &[u8]) -> io::Result<Vec<u8>> {
        if let Some(plain) = sealed.strip_prefix(IN_FILE) {
            return Ok(plain.to_vec());
        }
        let damaged = || io::Error::new(io::ErrorKind::InvalidData, "Versiegelung beschädigt");
        let rest = sealed.strip_prefix(IN_KEYRING).ok_or_else(damaged)?;
        let cut = rest.iter().position(|b| *b == b'\n').ok_or_else(damaged)?;
        let id = std::str::from_utf8(&rest[..cut]).map_err(|_| damaged())?;
        let key = Keyring::open(&self.bus)?.find(&[OURS[0], OURS[1], ("id", id)])?;
        SyncEnvelope::open_payload(&rest[cut + 1..], &key).map_err(|_| damaged())
    }
}
