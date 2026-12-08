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
}
