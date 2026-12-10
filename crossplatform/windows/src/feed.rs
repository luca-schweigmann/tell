//! Woher die Windows-Fassung Updates lädt. Velopack prüft keine Signatur, die Quelle ist also die Vertrauensgrenze: eine
//! Release-Fassung lädt nur von der festen Adresse und lehnt beide Umleitungen ab. `TELL_UPDATE_URL` und
//! `tell.exe win-update --feed <Ordner>` gelten nur in Debug-Builds und in Testbauten mit dem Feature `test-update-feed`
//! (die Packaging-Prüfung baut dafür eine eigene Fassung). `--feed` betrifft dann nur diesen einen Aufruf, nie die
//! automatische Suche.

pub const DEFAULT_FEED: &str = "https://usetell.app/updates/win-x64";

/// In diesem Build dürfen `TELL_UPDATE_URL` und `--feed` die Quelle ändern
pub const OVERRIDES: bool = cfg!(debug_assertions) || cfg!(feature = "test-update-feed");

/// Quelle der automatischen Suche und des Menüpunkts
pub fn feed(env: &dyn Fn(&str) -> Option<String>, allow_env: bool) -> String {
    allow_env.then(|| env("TELL_UPDATE_URL")).flatten().filter(|v| !v.trim().is_empty()).unwrap_or_else(|| DEFAULT_FEED.to_string())
}

/// `win-update [--feed <Quelle>]`: ausdrückliche Quelle für genau diesen Aufruf; in Release-Fassungen ein Fehler
pub fn explicit(args: &[String], allowed: bool) -> Result<Option<String>, String> {
    let given = args.iter().any(|a| a == "--feed");
    if given && !allowed {
        return Err(format!("--feed gibt es nur in Testbauten. Diese Fassung lädt Updates nur von {DEFAULT_FEED}"));
    }
    Ok(args.windows(2).find(|w| w[0] == "--feed").map(|w| w[1].clone()).filter(|v| !v.trim().is_empty()))
}

/// Dateiname eines Pakets aus dem Update-Feed. Velopack setzt ihn ungeprüft an seinen Paketordner: ein Feed mit `..\\evil.exe`
/// oder `C:foo.nupkg` schriebe sonst außerhalb davon. Erlaubt ist genau ein Windows-sicherer Name im Muster
/// `Tell-<Version>[-<Kanal>]-full.nupkg` oder `...-delta.nupkg`.
pub fn validate_release_filename(name: &str) -> Result<(), String> {
    let bad = |why: &str| Err(format!("Der Update-Feed enthält einen unzulässigen Dateinamen ({why}): {name:?}"));
    if name.is_empty() || name.len() > 128 {
        return bad("Länge");
    }
    if name.chars().any(|c| c.is_control() || c.is_whitespace() || !(c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '_' | '+'))) {
        return bad("Zeichen wie / \\ : oder Steuerzeichen");
    }
    if name.contains("..") || name.ends_with('.') {
        return bad("..");
    }
    let lower = name.to_ascii_lowercase();
    let stem = lower.strip_suffix("-full.nupkg").or_else(|| lower.strip_suffix("-delta.nupkg"));
    match stem {
        Some(rest) if rest.starts_with("tell-") && rest.len() > "tell-".len() => Ok(()),
        _ => bad("erwartet Tell-<Version>-full.nupkg oder -delta.nupkg"),
    }
}

/// Prüft alle Dateinamen einer Veröffentlichung; der erste unzulässige bricht ab
pub fn validate_release_filenames<'a>(names: impl IntoIterator<Item = &'a str>) -> Result<(), String> {
    names.into_iter().try_for_each(validate_release_filename)
}

/// Ist die Quelle ein Web-Feed (`http`/`https`) und kein lokaler Ordner? Nur lokale Pfade laufen über Velopacks `FileSource`.
pub fn is_remote(source: &str) -> bool {
    url::Url::parse(source).is_ok_and(|u| matches!(u.scheme(), "http" | "https"))
}

/// Basis-URL eines Remote-Feeds: ausschließlich `https`, ein Host, keine Zugangsdaten, kein Fragment. Gibt die URL mit
/// abschließendem `/` zurück, damit `join` den letzten Pfadteil nicht ersetzt.
pub fn https_base(source: &str) -> Result<url::Url, String> {
    let mut u = url::Url::parse(source.trim()).map_err(|_| "Der Update-Feed ist keine gültige Adresse".to_string())?;
    if u.scheme() != "https" {
        return Err("Der Update-Feed muss eine https-Adresse sein".into());
    }
    if u.host_str().is_none_or(str::is_empty) || !u.username().is_empty() || u.password().is_some() {
        return Err("Der Update-Feed hat keinen gültigen Host oder enthält Zugangsdaten".into());
    }
    u.set_query(None);
    u.set_fragment(None);
    let path = format!("{}/", u.path().trim_end_matches('/'));
    u.set_path(&path);
    Ok(u)
}

/// Kanalname des Feeds (`releases.<Kanal>.json`): nur ein einfaches Wort, nie ein Pfad
fn valid_channel(channel: &str) -> bool {
    !channel.is_empty() && channel.len() <= 32 && channel.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_'))
}

/// Adresse der Feed-Datei `releases.<Kanal>.json` samt den Abfrageparametern, die Velopack mitschickt
pub fn release_feed_url(source: &str, channel: &str, local_version: &str, app_id: &str, staging_id: &str) -> Result<String, String> {
    if !valid_channel(channel) {
        return Err("Der Update-Kanal ist ungültig".into());
    }
    let mut url = https_base(source)?.join(&format!("releases.{channel}.json")).map_err(|_| "Der Update-Feed ist keine gültige Adresse".to_string())?;
    url.query_pairs_mut().append_pair("localVersion", local_version).append_pair("id", app_id).append_pair("stagingId", staging_id);
    Ok(url.into())
}

/// Adresse eines Pakets des Feeds; der Dateiname muss `validate_release_filename` bestehen
pub fn asset_url(source: &str, file_name: &str) -> Result<String, String> {
    validate_release_filename(file_name)?;
    https_base(source)?.join(file_name).map(String::from).map_err(|_| "Der Update-Feed ist keine gültige Adresse".to_string())
}

/// Zerlegte https-Adresse für WinHTTP: Host, Port und Pfad samt Abfrage
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Endpoint {
    pub host: String,
    pub port: u16,
    pub path: String,
}

pub fn endpoint(url: &str) -> Result<Endpoint, String> {
    let u = url::Url::parse(url).map_err(|_| "Ungültige Adresse".to_string())?;
    if u.scheme() != "https" {
        return Err("Nur https-Adressen sind erlaubt".into());
    }
    let host = u.host_str().filter(|h| !h.is_empty()).ok_or("Adresse ohne Host")?.to_string();
    let path = match u.query() {
        Some(q) => format!("{}?{q}", u.path()),
        None => u.path().to_string(),
    };
    Ok(Endpoint { host, port: u.port().unwrap_or(443), path })
}

/// Kurze, sichere Beschreibung eines WinHTTP-Fehlercodes für Anwender (kein Pfad, keine Adresse)
pub fn describe_winhttp_error(code: u32) -> String {
    match code {
        12002 => "Zeitüberschreitung: der Update-Server hat nicht rechtzeitig geantwortet".into(),
        12007 => "Der Update-Server wurde nicht gefunden (DNS oder Proxy)".into(),
        12029..=12031 => "Keine Verbindung zum Update-Server (Netzwerk, Firewall oder Proxy)".into(),
        12037 | 12038 | 12044 | 12045 | 12055 | 12057 | 12169 | 12170 | 12175 => format!("Zertifikatsfehler bei der sicheren Verbindung (Windows-Fehler {code}); eine Firmen-Prüfung des Datenverkehrs kann die Ursache sein"),
        12005 | 12006 | 12016 | 12017 => "Die Update-Adresse ist ungültig".into(),
        12156 | 12157 => "Zu viele oder unzulässige Weiterleitungen des Update-Servers".into(),
        _ => format!("Netzwerkfehler (Windows-Fehler {code})"),
    }
}

/// Kurze, sichere Beschreibung eines HTTP-Status ungleich 2xx
pub fn describe_http_status(status: u32) -> String {
    match status {
        404 | 410 => format!("Der Update-Feed wurde nicht gefunden (HTTP {status})"),
        407 => "Der Proxy verlangt eine Anmeldung (HTTP 407)".into(),
        401 | 403 => format!("Der Update-Server verweigert den Zugriff (HTTP {status})"),
        429 => "Der Update-Server ist überlastet (HTTP 429)".into(),
        500..=599 => format!("Der Update-Server meldet einen Fehler (HTTP {status})"),
        _ => format!("Unerwartete Antwort des Update-Servers (HTTP {status})"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn args(a: &[&str]) -> Vec<String> {
        a.iter().map(|s| s.to_string()).collect()
    }

    #[test]
    fn release_builds_reject_both_overrides() {
        let env = |k: &str| (k == "TELL_UPDATE_URL").then(|| "file:///C:/boese".to_string());
        assert_eq!(feed(&env, false), DEFAULT_FEED);
        let e = explicit(&args(&["tell.exe", "win-update", "--feed", "C:\\boese"]), false).unwrap_err();
        assert!(e.contains("Testbauten") && e.contains(DEFAULT_FEED), "{e}");
        assert_eq!(explicit(&args(&["tell.exe", "win-update"]), false), Ok(None));
        assert_eq!(OVERRIDES, cfg!(debug_assertions) || cfg!(feature = "test-update-feed"));
    }

    #[test]
    fn test_builds_take_the_feed_per_call() {
        let env = |k: &str| (k == "TELL_UPDATE_URL").then(|| "file:///C:/test".to_string());
        assert_eq!(feed(&env, true), "file:///C:/test");
        assert_eq!(feed(&|_| Some(" ".into()), true), DEFAULT_FEED);
        assert_eq!(explicit(&args(&["tell.exe", "win-update", "--feed", "C:\\feed"]), true), Ok(Some("C:\\feed".into())));
        assert_eq!(explicit(&args(&["tell.exe", "win-update", "--feed"]), true), Ok(None));
    }

    #[test]
    fn velopack_package_names_pass_and_traversal_payloads_fail() {
        for ok in ["Tell-5.5.0-full.nupkg", "Tell-5.5.0-delta.nupkg", "Tell-5.5.0-beta.1-win-x64-full.nupkg", "tell-1.0.0+7-full.nupkg"] {
            assert_eq!(validate_release_filename(ok), Ok(()), "{ok}");
        }
        for bad in [
            "../evil.exe",
            "..\\evil.nupkg",
            "a\\b.nupkg",
            "a/b-full.nupkg",
            "C:foo.nupkg",
            "C:\\Windows\\Tell-1.0.0-full.nupkg",
            "Tell-1.0.0-full.nupkg:stream",
            "Tell-1..0-full.nupkg",
            "Tell-1.0.0-full.nupkg\0.exe",
            "Tell-1.0.0-full.nupkg\n",
            "Tell-1.0.0-full.nupkg ",
            "Tell-1.0.0-full.nupkg.",
            "evil.exe",
            "Other-1.0.0-full.nupkg",
            "Tell--full.nupkg",
            "CON",
            "",
        ] {
            assert!(validate_release_filename(bad).is_err(), "{bad:?}");
        }
        assert!(validate_release_filenames(["Tell-1.0.0-full.nupkg", "../evil.exe"]).is_err());
        assert_eq!(validate_release_filenames(["Tell-1.0.0-full.nupkg", "Tell-1.0.0-delta.nupkg"]), Ok(()));
    }

    #[test]
    fn remote_detection_and_https_base() {
        assert!(is_remote("https://usetell.app/updates/win-x64"));
        assert!(is_remote("http://example.com/x"));
        for local in ["C:\\feed", "\\\\server\\share", "/tmp/feed", "file:///C:/boese", "relativ\\ordner"] {
            assert!(!is_remote(local), "{local}");
        }
        assert_eq!(https_base(DEFAULT_FEED).unwrap().as_str(), "https://usetell.app/updates/win-x64/");
        assert_eq!(https_base("https://usetell.app/updates/win-x64/?a=1#f").unwrap().as_str(), "https://usetell.app/updates/win-x64/");
        for bad in ["http://usetell.app/updates", "ftp://usetell.app/x", "https://user:pw@usetell.app/x", "usetell.app/updates", ""] {
            assert!(https_base(bad).is_err(), "{bad}");
        }
    }

    #[test]
    fn feed_and_asset_urls_are_built_from_validated_parts() {
        let url = release_feed_url(DEFAULT_FEED, "win", "5.5.6", "Tell", "0b6a3c2e-1111-4222-8333-444455556666").unwrap();
        assert_eq!(url, "https://usetell.app/updates/win-x64/releases.win.json?localVersion=5.5.6&id=Tell&stagingId=0b6a3c2e-1111-4222-8333-444455556666");
        // ein abschließender Schrägstrich ändert nichts, Sonderzeichen in Parametern werden kodiert
        let url = release_feed_url("https://usetell.app/updates/win-x64/", "beta", "1.0.0+7", "T ell&x", "").unwrap();
        assert!(url.starts_with("https://usetell.app/updates/win-x64/releases.beta.json?"), "{url}");
        assert!(url.contains("localVersion=1.0.0%2B7") && url.contains("id=T+ell%26x"), "{url}");
        for channel in ["", "../x", "a/b", "a\\b", "win?x", "a b", &"x".repeat(40)] {
            assert!(release_feed_url(DEFAULT_FEED, channel, "1.0.0", "Tell", "").is_err(), "{channel:?}");
        }
        assert!(release_feed_url("http://usetell.app/updates", "win", "1.0.0", "Tell", "").is_err());
        assert_eq!(asset_url(DEFAULT_FEED, "Tell-5.5.7-full.nupkg").unwrap(), "https://usetell.app/updates/win-x64/Tell-5.5.7-full.nupkg");
        assert_eq!(asset_url(DEFAULT_FEED, "Tell-1.0.0+7-delta.nupkg").unwrap(), "https://usetell.app/updates/win-x64/Tell-1.0.0+7-delta.nupkg");
        for name in ["../evil.exe", "..\\Tell-1.0.0-full.nupkg", "https://evil.example/Tell-1.0.0-full.nupkg", "C:foo-full.nupkg", "Tell-1.0.0-full.nupkg?x=1", "Tell-1.0.0-full.nupkg#x", "%2e%2e/Tell-1.0.0-full.nupkg"] {
            assert!(asset_url(DEFAULT_FEED, name).is_err(), "{name}");
        }
        assert!(asset_url("http://usetell.app/updates", "Tell-1.0.0-full.nupkg").is_err());
    }

    #[test]
    fn endpoints_split_for_winhttp() {
        let e = endpoint("https://usetell.app/updates/win-x64/releases.win.json?localVersion=5.5.6&id=Tell").unwrap();
        assert_eq!(e, Endpoint { host: "usetell.app".into(), port: 443, path: "/updates/win-x64/releases.win.json?localVersion=5.5.6&id=Tell".into() });
        let e = endpoint("https://cdn.example.com:8443/a/Tell-1.0.0-full.nupkg").unwrap();
        assert_eq!((e.host.as_str(), e.port, e.path.as_str()), ("cdn.example.com", 8443, "/a/Tell-1.0.0-full.nupkg"));
        assert_eq!(endpoint("https://usetell.app").unwrap().path, "/");
        assert!(endpoint("http://usetell.app/x").is_err());
        assert!(endpoint("usetell.app/x").is_err());
    }

    #[test]
    fn transport_errors_are_short_and_name_the_cause() {
        assert!(describe_winhttp_error(12002).contains("Zeitüberschreitung"));
        assert!(describe_winhttp_error(12175).contains("Zertifikat"));
        assert!(describe_winhttp_error(12007).contains("nicht gefunden"));
        assert!(describe_winhttp_error(99999).contains("99999"));
        assert!(describe_http_status(404).contains("404"));
        assert!(describe_http_status(407).contains("Proxy"));
        assert!(describe_http_status(503).contains("503"));
        assert!(describe_http_status(302).contains("302"));
    }
}
