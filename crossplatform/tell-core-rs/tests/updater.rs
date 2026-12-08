//! `tell update`: alles mit eigenem Testschlüssel und `file://`, ohne Netz. Jeder Fehler muss die alte Version aktiv lassen.
#![cfg(unix)]

use base64::{engine::general_purpose::STANDARD, Engine as _};
use ed25519_dalek::{Signer, SigningKey};
use sha2::{Digest, Sha256};
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::Arc;
use tell_core::platform::SystemRunner;
use tell_core::updater::{UpdateError, Updater};

struct World {
    _tmp: tempfile::TempDir,
    home: PathBuf,
    server: PathBuf,
    key: SigningKey,
}

fn write_tell(dir: &Path, version: &str) {
    write_tell_with(dir, version, &healthy(version));
}

/// Wie die echte Startprüfung einer Release-Version
fn healthy(version: &str) -> String {
    format!(r#"echo '{{"ok": true, "version": "{version}", "engine_built": true, "recordings_writable": true}}'"#)
}

/// Wie die echte Binärdatei: `--version` und die Startprüfung `selfcheck --json`
fn write_tell_with(dir: &Path, version: &str, selfcheck: &str) {
    fs::create_dir_all(dir.join("bin")).unwrap();
    let exe = dir.join("bin/tell");
    fs::write(&exe, format!("#!/bin/sh\ncase \"$1\" in selfcheck) {selfcheck} ;; *) echo tell {version} ;; esac\n")).unwrap();
    fs::set_permissions(&exe, fs::Permissions::from_mode(0o755)).unwrap();
}

impl World {
    /// Installiert ist 0.1.0, auf dem Server liegt eine gültig signierte 0.2.0
    fn new() -> Self {
        let tmp = tempfile::tempdir().unwrap();
        let (home, server) = (tmp.path().join("home"), tmp.path().join("server"));
        write_tell(&home.join("versions/0.1.0"), "0.1.0");
        std::os::unix::fs::symlink("versions/0.1.0", home.join("current")).unwrap();
        fs::create_dir(&server).unwrap();
        let w = Self { _tmp: tmp, home, server, key: SigningKey::from_bytes(&[7; 32]) };
        w.publish("0.2.0", "0.2.0");
        w
    }

    fn publish(&self, version: &str, binary_says: &str) {
        self.publish_with_selfcheck(version, binary_says, &healthy(binary_says));
    }

    fn publish_with_selfcheck(&self, version: &str, binary_says: &str, selfcheck: &str) {
        let tree = self.server.join(format!("tell-{version}"));
        let _ = fs::remove_dir_all(&tree);
        write_tell_with(&tree, binary_says, selfcheck);
        let archive = self.server.join("tell.tar.gz");
        assert!(Command::new("tar").arg("-czf").arg(&archive).arg("-C").arg(&self.server).arg(format!("tell-{version}")).status().unwrap().success());
        self.sign_archive(version);
    }

    /// Echt signiert, aber mit einem Eintrag, den Tell nie packt
    fn publish_with(&self, kind: tar::EntryType, name: &str, link: &str) {
        let mut h = tar::Header::new_gnu();
        // direkt in den Kopf: die Bibliothek selbst weigert sich, solche Namen zu schreiben
        h.as_old_mut().name[..name.len()].copy_from_slice(name.as_bytes());
        h.as_old_mut().linkname[..link.len()].copy_from_slice(link.as_bytes());
        h.set_entry_type(kind);
        h.set_mode(0o644);
        h.set_size(if kind.is_file() { 4 } else { 0 });
        h.set_cksum();
        let gz = flate2::write::GzEncoder::new(fs::File::create(self.server.join("tell.tar.gz")).unwrap(), flate2::Compression::fast());
        let mut t = tar::Builder::new(gz);
        t.append_dir_all("tell-0.2.0", self.server.join("tell-0.2.0")).unwrap();
        t.append(&h, if kind.is_file() { &b"boes"[..] } else { &[] }).unwrap();
        t.into_inner().unwrap().finish().unwrap();
        self.sign_archive("0.2.0");
    }

    fn sign_archive(&self, version: &str) {
        let archive = self.server.join("tell.tar.gz");
        let sha = format!("{:x}", Sha256::digest(fs::read(&archive).unwrap()));
        self.sign(&format!(r#"{{"format":"tell-linux-update","platform":"linux-x86_64","version":"{version}","archive":"tell.tar.gz","sha256":"{sha}"}}"#));
    }

    fn sign(&self, manifest: &str) {
        fs::write(self.server.join("manifest.json"), manifest).unwrap();
        fs::write(self.server.join("manifest.json.sig"), STANDARD.encode(self.key.sign(manifest.as_bytes()).to_bytes())).unwrap();
    }

    fn manifest(&self) -> String {
        fs::read_to_string(self.server.join("manifest.json")).unwrap()
    }

    fn updater(&self) -> Updater {
        Updater {
            home: self.home.clone(),
            base_url: format!("file://{}", self.server.display()),
            public_key: STANDARD.encode(self.key.verifying_key().to_bytes()),
            current: "0.1.0".into(),
            runner: Arc::new(SystemRunner),
            require_engine: true,
        }
    }

    fn active(&self) -> String {
        // Parallele Test-Threads können beim fork() kurz einen Schreib-FD auf das frisch geschriebene Test-Skript erben (ETXTBSY).
        for _ in 0..20 {
            match Command::new(self.home.join("current/bin/tell")).output() {
                Ok(out) => return String::from_utf8(out.stdout).unwrap().trim().to_string(),
                Err(e) if e.raw_os_error() == Some(libc::ETXTBSY) => std::thread::sleep(std::time::Duration::from_millis(10)),
                Err(e) => panic!("active tell failed: {e}"),
            }
        }
        let out = Command::new(self.home.join("current/bin/tell")).output().unwrap();
        String::from_utf8(out.stdout).unwrap().trim().to_string()
    }

    /// Fehlgeschlagen, alte Version aktiv, keine Reste
    fn rejects(&self, code: &str) {
        let e = self.updater().run().expect_err(code);
        assert_eq!(e.code(), code, "{e}");
        assert_eq!(self.active(), "tell 0.1.0");
        let left: Vec<_> = fs::read_dir(self.home.join("versions")).unwrap().flatten().map(|e| e.file_name().to_string_lossy().to_string()).filter(|n| n != ".lock").collect();
        assert_eq!(left, ["0.1.0"]);
    }
}

#[test]
fn valid_update_switches_and_keeps_the_old_version() {
    let w = World::new();
    assert_eq!(w.updater().run().unwrap(), Some("0.2.0".into()));
    assert_eq!(w.active(), "tell 0.2.0");
    assert!(w.home.join("versions/0.1.0/bin/tell").exists());
    // ein zweiter Aufruf der noch laufenden alten Binärdatei fasst die aktive Version nicht an
    assert_eq!(w.updater().run().unwrap(), None);
    assert_eq!(w.active(), "tell 0.2.0");
}

#[test]
fn bad_signatures_are_rejected() {
    let w = World::new();
    let good = fs::read_to_string(w.server.join("manifest.json.sig")).unwrap();
    // Manifest nach dem Signieren verändert
    fs::write(w.server.join("manifest.json"), w.manifest().replace("0.2.0", "0.3.0")).unwrap();
    w.rejects("bad_signature");
    // fremder Schlüssel
    let mut foreign = World::new();
    foreign.key = SigningKey::from_bytes(&[8; 32]);
    let key = STANDARD.encode(SigningKey::from_bytes(&[7; 32]).verifying_key().to_bytes());
    foreign.sign(&foreign.manifest());
    let e = Updater { public_key: key, ..foreign.updater() }.run().unwrap_err();
    assert!(matches!(e, UpdateError::BadSignature));
    assert_eq!(foreign.active(), "tell 0.1.0");
    // leere, kaputte, gekürzte Signatur
    for sig in ["", "kein base64!", &good[..40]] {
        let w = World::new();
        fs::write(w.server.join("manifest.json.sig"), sig).unwrap();
        w.rejects("bad_signature");
    }
    // kaputter eingebauter Schlüssel lässt nichts durch
    let w = World::new();
    assert!(matches!(Updater { public_key: String::new(), ..w.updater() }.run(), Err(UpdateError::BadSignature)));
}

#[test]
fn missing_signature_or_archive_changes_nothing() {
    for file in ["manifest.json", "manifest.json.sig", "tell.tar.gz"] {
        let w = World::new();
        fs::remove_file(w.server.join(file)).unwrap();
        w.rejects("download_failed");
    }
}

#[test]
fn changed_archive_is_rejected() {
    let w = World::new();
    let path = w.server.join("tell.tar.gz");
    let mut bytes = fs::read(&path).unwrap();
    bytes.push(0);
    fs::write(&path, bytes).unwrap();
    w.rejects("bad_hash");
}

#[test]
fn signed_but_unusable_updates_are_rejected() {
    let w = World::new();
    w.publish("0.2.0", "9.9.9"); // Archiv passt nicht zum Manifest
    w.rejects("invalid_update");
    let w = World::new();
    w.sign(&w.manifest().replace("linux-x86_64", "linux-aarch64"));
    w.rejects("invalid_update");
    for version in ["../0.2.0", "0.2", "0.2.0-rc1", "00.2.0", "+1.2.0"] {
        let w = World::new();
        w.sign(&w.manifest().replace("0.2.0", version));
        w.rejects("invalid_update");
    }
}

#[test]
fn never_downgrades() {
    let w = World::new();
    w.publish("0.0.9", "0.0.9");
    assert_eq!(w.updater().run().unwrap(), None);
    assert_eq!(w.active(), "tell 0.1.0");
}

#[test]
fn an_older_binary_never_downgrades_the_active_version() {
    let w = World::new();
    write_tell(&w.home.join("versions/0.3.0"), "0.3.0");
    let link = w.home.join("current");
    fs::remove_file(&link).unwrap();
    std::os::unix::fs::symlink("versions/0.3.0", &link).unwrap();
    // aufgerufen wird die alte 0.1.0, auf dem Server liegt 0.2.0
    assert_eq!(w.updater().run().unwrap(), None);
    assert_eq!(w.active(), "tell 0.3.0");
    // ist die aktive Version nicht erkennbar, wird nichts geändert
    fs::rename(w.home.join("versions/0.3.0"), w.home.join("versions/eigener-bau")).unwrap();
    fs::remove_file(&link).unwrap();
    std::os::unix::fs::symlink("versions/eigener-bau", &link).unwrap();
    assert_eq!(w.updater().run().unwrap_err().code(), "invalid_update");
    assert_eq!(w.active(), "tell 0.3.0");
}

#[test]
fn signed_archives_with_links_devices_or_escaping_paths_are_rejected() {
    use tar::EntryType as T;
    let outside = "/tmp/tell-update-darf-nie-entstehen";
    for (kind, name, link) in [
        (T::Symlink, "tell-0.2.0/share", "/etc"),
        (T::Link, "tell-0.2.0/share", "/etc/hostname"),
        (T::Fifo, "tell-0.2.0/pipe", ""),
        (T::Char, "tell-0.2.0/null", ""),
        (T::Regular, "tell-0.2.0/../../../boese", ""),
        (T::Regular, "../boese", ""),
        (T::Regular, outside, ""),
    ] {
        let w = World::new();
        w.publish_with(kind, name, link);
        w.rejects("invalid_update");
        let mut seen = vec![w.home.clone()];
        while let Some(d) = seen.pop() {
            for e in fs::read_dir(d).unwrap().flatten() {
                assert_ne!(e.file_name(), "boese");
                if e.file_type().unwrap().is_dir() { seen.push(e.path()) }
            }
        }
        assert!(!Path::new(outside).exists());
    }
    // Gegenprobe: derselbe Weg mit einer harmlosen Datei wird angenommen
    let w = World::new();
    w.publish_with(T::Regular, "tell-0.2.0/share/hinweis", "");
    assert_eq!(w.updater().run().unwrap(), Some("0.2.0".into()));
    assert_eq!(fs::read(w.home.join("current/share/hinweis")).unwrap(), b"boes");
}

#[test]
fn only_installed_copies_update_and_only_once_at_a_time() {
    let w = World::new();
    let lock = fs::File::create(w.home.join("versions/.lock")).unwrap();
    lock.lock().unwrap();
    w.rejects("busy");
    drop(lock);
    fs::remove_file(w.home.join("current")).unwrap();
    assert!(matches!(w.updater().run(), Err(UpdateError::NotInstalled)));
}

#[test]
fn embedded_key_is_a_real_ed25519_key() {
    let raw: [u8; 32] = STANDARD.decode(tell_core::updater::PUBLIC_KEY.trim()).unwrap().try_into().unwrap();
    ed25519_dalek::VerifyingKey::from_bytes(&raw).unwrap();
}

#[test]
fn a_version_that_fails_its_selfcheck_is_rolled_back() {
    for broken in ["echo 'kaputt' >&2; exit 127", r#"echo '{"ok": false, "version": "0.2.0"}'"#, "sleep 0; echo"] {
        let w = World::new();
        w.publish_with_selfcheck("0.2.0", "0.2.0", broken);
        let e = w.updater().run().expect_err(broken);
        assert_eq!(e.code(), "rolled_back", "{e}");
        assert_eq!(fs::read_link(w.home.join("current")).unwrap(), Path::new("versions/0.1.0"));
        assert_eq!(w.active(), "tell 0.1.0");
        assert!(!w.home.join("versions/0.2.0").exists(), "die kaputte Version bleibt nicht liegen");
    }
}

#[test]
fn only_the_new_and_the_previous_version_are_kept() {
    let w = World::new();
    write_tell(&w.home.join("versions/0.0.5"), "0.0.5");
    write_tell(&w.home.join("versions/0.0.9"), "0.0.9");
    fs::create_dir_all(w.home.join("versions/eigener-ordner")).unwrap();
    assert_eq!(w.updater().run().unwrap(), Some("0.2.0".into()));
    let mut left: Vec<_> = fs::read_dir(w.home.join("versions")).unwrap().flatten().map(|e| e.file_name().to_string_lossy().to_string()).filter(|n| n != ".lock").collect();
    left.sort();
    assert_eq!(left, ["0.1.0", "0.2.0", "eigener-ordner"]);
}

#[test]
fn the_new_version_is_checked_with_the_same_home_before_current_moves() {
    let w = World::new();
    // die Prüfung hält fest, wohin `current` gerade zeigt und welchen Datenordner sie bekam
    let seen = w.home.join("seen");
    let check = format!(
        r#"readlink "$TELL_HOME/current" >> {seen}; [ "$TELL_HOME" = "{home}" ] && {ok}"#,
        seen = seen.display(),
        home = w.home.display(),
        ok = healthy("0.2.0")
    );
    w.publish_with_selfcheck("0.2.0", "0.2.0", &check);
    assert_eq!(w.updater().run().unwrap(), Some("0.2.0".into()));
    let seen = fs::read_to_string(&seen).unwrap();
    assert_eq!(seen.lines().collect::<Vec<_>>(), ["versions/0.1.0", "versions/0.2.0"], "erst die neue Version prüfen, dann umschalten, dann noch einmal über current");
}

#[test]
fn a_broken_version_never_becomes_current_even_for_a_moment() {
    let w = World::new();
    let seen = w.home.join("seen");
    w.publish_with_selfcheck("0.2.0", "0.2.0", &format!(r#"readlink "$TELL_HOME/current" >> {}; exit 1"#, seen.display()));
    assert_eq!(w.updater().run().unwrap_err().code(), "rolled_back");
    assert_eq!(fs::read_to_string(&seen).unwrap().trim(), "versions/0.1.0");
    assert_eq!(fs::read_link(w.home.join("current")).unwrap(), Path::new("versions/0.1.0"));
    assert!(!w.home.join("versions/0.2.0").exists());
}

#[test]
fn a_release_without_speech_recognition_is_refused_even_if_recordings_are_writable() {
    let w = World::new();
    w.publish_with_selfcheck("0.2.0", "0.2.0", r#"echo '{"ok": true, "version": "0.2.0", "engine_built": false, "recordings_writable": true}'"#);
    let e = w.updater().run().unwrap_err();
    assert_eq!(e.code(), "rolled_back", "{e}");
    assert!(e.to_string().contains("Spracherkennung"), "{e}");
    assert_eq!(w.active(), "tell 0.1.0");
    assert!(!w.home.join("versions/0.2.0").exists());
}
