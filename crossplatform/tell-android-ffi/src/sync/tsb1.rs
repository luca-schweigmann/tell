use crate::Result;
use aes_gcm::{
    aead::{Aead, Payload},
    Aes256Gcm, KeyInit, Nonce,
};
use bip39::{Language, Mnemonic};
use hkdf::Hkdf;
use sha2::Sha256;
use unicode_normalization::UnicodeNormalization;
use url::Url;
use zeroize::Zeroizing;

pub(crate) const MAX_BLOB: usize = 8 * 1024 * 1024;
const OVERHEAD: usize = 48;
const BLOCK: usize = 65_536;
pub(super) const MAX_PAYLOAD: usize = (MAX_BLOB - OVERHEAD) / BLOCK * BLOCK - 4;
pub(super) const DEFAULT_RELAY: &str = "https://sync.usetell.app";

pub(super) fn hex(bytes: &[u8]) -> String {
    use std::fmt::Write;
    let mut out = String::with_capacity(bytes.len() * 2);
    for b in bytes {
        write!(out, "{b:02x}").expect("writing to a String");
    }
    out
}

fn random<const N: usize>() -> Result<[u8; N]> {
    let mut bytes = [0; N];
    getrandom::fill(&mut bytes).map_err(|_| "random")?;
    Ok(bytes)
}

pub(super) fn blob_name() -> Result<String> {
    Ok(format!("{}.tsb", hex(&random::<16>()?)))
}

pub(super) fn valid_name(name: &str) -> bool {
    name.strip_suffix(".tsb").is_some_and(|s| {
        s.len() == 32
            && s.bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
    })
}

fn relay_url(value: &str) -> Result<Url> {
    let url = Url::parse(value).map_err(|_| "pairing")?;
    if url.scheme() != "https"
        || url.host().is_none()
        || !url.username().is_empty()
        || url.password().is_some()
        || url.query().is_some()
        || url.fragment().is_some()
    {
        return Err("pairing");
    }
    Ok(url)
}

pub(super) struct Pairing {
    pub key: Key,
    relay: Option<Url>,
}

impl Pairing {
    pub fn create(relay: Option<&str>) -> Result<Self> {
        Ok(Self {
            key: Key(Zeroizing::new(random()?)),
            relay: relay.map(relay_url).transpose()?,
        })
    }

    pub fn parse(input: &str) -> Result<Self> {
        let input = input.trim();
        if !input.contains("://") {
            return Ok(Self {
                key: Key::from_phrase(input)?,
                relay: None,
            });
        }
        let uri = Url::parse(&input.replace('+', "%2B")).map_err(|_| "pairing")?;
        if uri.scheme() != "tell-sync"
            || uri.host_str() != Some("v1")
            || uri.port().is_some()
            || !uri.username().is_empty()
            || uri.password().is_some()
            || uri.fragment().is_some()
        {
            return Err("pairing");
        }
        let key = Key::from_phrase(uri.path().strip_prefix('/').ok_or("pairing")?)?;
        let mut relay = None;
        for (name, value) in uri.query_pairs() {
            if name != "relay" || relay.is_some() {
                return Err("pairing");
            }
            relay = Some(relay_url(&value)?);
        }
        Ok(Self { key, relay })
    }

    /// New words on the same relay.
    pub fn renew(&self) -> Result<Self> {
        Ok(Self {
            key: Key(Zeroizing::new(random()?)),
            relay: self.relay.clone(),
        })
    }

    pub fn relay(&self) -> &str {
        self.relay
            .as_ref()
            .map(Url::as_str)
            .unwrap_or(DEFAULT_RELAY)
    }

    pub fn uri(&self) -> String {
        use std::fmt::Write;
        let mut uri = format!("tell-sync://v1/{}", self.key.words().join("-"));
        if let Some(relay) = &self.relay {
            uri.push_str("?relay=");
            // Match URLComponents, including literal '+' and escaped '%' in a nested URL.
            for b in relay.as_str().bytes() {
                if b.is_ascii_alphanumeric() || b"-._~!$'()*+,;:@/?".contains(&b) {
                    uri.push(b as char);
                } else {
                    write!(uri, "%{b:02X}").expect("writing to a String");
                }
            }
        }
        uri
    }
}

// Kept out of Debug, serde and every transport request.
pub(super) struct Key(Zeroizing<[u8; 16]>);
impl Key {
    /// Vaults next to the main one have their own root, so that peers which
    /// only know the main vault never meet their records.
    pub fn side(&self, vault: &str) -> Self {
        Self(self.derive(vault))
    }

    fn from_phrase(phrase: &str) -> Result<Self> {
        let normalized = Zeroizing::new(
            phrase
                .nfkc()
                .flat_map(char::to_lowercase)
                .collect::<String>(),
        );
        let language = Language::English;
        let mut words = Vec::with_capacity(12);
        for part in normalized
            .split(|c: char| c.is_whitespace() || c == '-' || c == ',')
            .filter(|w| !w.is_empty())
        {
            if words.len() == 12 {
                return Err("pairing");
            }
            let word = if let Some(index) = language.find_word(part) {
                language.word_list()[index as usize]
            } else if part.len() >= 4 {
                let [word] = language.words_by_prefix(part) else {
                    return Err("pairing");
                };
                word
            } else {
                return Err("pairing");
            };
            words.push(word);
        }
        if words.len() != 12 {
            return Err("pairing");
        }
        let mnemonic = Mnemonic::parse_in_normalized(language, &Zeroizing::new(words.join(" ")))
            .map_err(|_| "checksum")?;
        let entropy = Zeroizing::new(mnemonic.to_entropy_array().0);
        Ok(Self(Zeroizing::new(
            entropy[..16].try_into().expect("128-bit root"),
        )))
    }

    fn words(&self) -> Vec<&'static str> {
        Mnemonic::from_entropy(self.0.as_ref())
            .expect("128-bit root")
            .words()
            .collect()
    }

    fn derive<const N: usize>(&self, label: &str) -> Zeroizing<[u8; N]> {
        let mut out = Zeroizing::new([0; N]);
        Hkdf::<Sha256>::new(Some(b"tell-sync/v2"), self.0.as_ref())
            .expand(label.as_bytes(), out.as_mut())
            .expect("fixed HKDF length");
        out
    }

    pub fn vault_id(&self) -> String {
        hex(self.derive::<16>("vault-id").as_ref())
    }

    pub fn token(&self) -> Zeroizing<String> {
        Zeroizing::new(hex(self.derive::<32>("relay-token").as_ref()))
    }

    fn cipher(&self, label: &str) -> Aes256Gcm {
        Aes256Gcm::new_from_slice(self.derive::<32>(label).as_ref()).expect("AES-256 key")
    }

    fn aad(&self, header: &[u8]) -> Vec<u8> {
        [header, self.vault_id().as_bytes()].concat()
    }

    pub fn seal(&self, payload: &[u8]) -> Result<Vec<u8>> {
        self.seal_with(payload, random()?, random()?)
    }

    fn seal_with(&self, payload: &[u8], id: [u8; 16], nonce: [u8; 12]) -> Result<Vec<u8>> {
        let padded = bucket(payload.len())?;
        let mut plain = Zeroizing::new(Vec::with_capacity(padded));
        plain.extend_from_slice(&(payload.len() as u32).to_be_bytes());
        plain.extend_from_slice(payload);
        plain.resize(padded, 0);
        let mut blob = Vec::with_capacity(padded + OVERHEAD);
        blob.extend_from_slice(b"TSB1");
        blob.extend_from_slice(&id);
        let encrypted = self
            .cipher("bundle-key")
            .encrypt(
                &nonce.into(),
                Payload {
                    msg: &plain,
                    aad: &self.aad(&blob),
                },
            )
            .map_err(|_| "envelope")?;
        blob.extend_from_slice(&nonce);
        blob.extend_from_slice(&encrypted);
        Ok(blob)
    }

    pub fn open(&self, blob: &[u8]) -> Result<Zeroizing<Vec<u8>>> {
        if !valid_size(blob.len()) || !blob.starts_with(b"TSB1") {
            return Err("envelope");
        }
        let mut plain = Zeroizing::new(
            self.cipher("bundle-key")
                .decrypt(
                    Nonce::from_slice(&blob[20..32]),
                    Payload {
                        msg: &blob[32..],
                        aad: &self.aad(&blob[..20]),
                    },
                )
                .map_err(|_| "envelope")?,
        );
        let n = u32::from_be_bytes(plain[..4].try_into().expect("length prefix")) as usize;
        if bucket(n) != Ok(plain.len()) || plain[4 + n..].iter().any(|&b| b != 0) {
            return Err("envelope");
        }
        plain.truncate(n + 4);
        plain.drain(..4);
        Ok(plain)
    }

    pub fn seal_replica(&self, data: &[u8]) -> Result<Vec<u8>> {
        let nonce = random::<12>()?;
        let mut out = nonce.to_vec();
        out.extend(
            self.cipher("replica")
                .encrypt(
                    &nonce.into(),
                    Payload {
                        msg: data,
                        aad: &self.aad(b"tell-android-replica-v1"),
                    },
                )
                .map_err(|_| "replica")?,
        );
        Ok(out)
    }

    pub fn open_replica(&self, data: &[u8]) -> Result<Zeroizing<Vec<u8>>> {
        let (nonce, encrypted) = data.split_at_checked(12).ok_or("replica")?;
        self.cipher("replica")
            .decrypt(
                Nonce::from_slice(nonce),
                Payload {
                    msg: encrypted,
                    aad: &self.aad(b"tell-android-replica-v1"),
                },
            )
            .map(Zeroizing::new)
            .map_err(|_| "replica")
    }
}

fn bucket(len: usize) -> Result<usize> {
    if len > MAX_PAYLOAD {
        return Err("tooLarge");
    }
    let size = len + 4;
    Ok(if size <= BLOCK {
        size.max(512).next_power_of_two()
    } else {
        size.next_multiple_of(BLOCK)
    })
}

pub(super) fn valid_size(size: usize) -> bool {
    (OVERHEAD + 512..=MAX_BLOB).contains(&size)
        && bucket(size - OVERHEAD - 4) == Ok(size - OVERHEAD)
}

#[cfg(test)]
mod tests;
