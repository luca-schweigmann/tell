//! Diktatverlauf für Agents (`tell history`, Parität zu `TellCore/Sources/TellMCP/AgentDictations.swift` auf macOS).
//!
//! Eine Stelle für Zeitgrenzen, Freigabe und Filter, damit CLI und MCP-Server (Windows `tell_list_dictations`) dieselben
//! Regeln durchsetzen:
//! - **Opt-in, fail-closed:** erst `"dictations": true` in `<home>/mcp-access.json` gibt den Verlauf frei. Fehlt die Datei oder
//!   ist sie kaputt, bleibt er gesperrt und der Ordner mit den Aufnahmen wird nicht einmal gelesen.
//! - **Nur lesen:** nichts wird angelegt, geändert oder gelöscht; ohne Aufnahmeordner kommt eine leere Liste.
//! - **Filter:** Diktate aus geschützten Apps und solche, die `Kunde`, `POINT` oder ein eigenes Lokal-Label nennen,
//!   fehlen immer (Label und Diktat werden gleich in Wörter zerlegt: `Projekt-Nord` trifft „Projekt Nord“).
//! - **Zeit:** `since`/`until` als ISO 8601 (`2026-12-09`, `2026-12-09T08:00:00Z`) oder relativ (`30m`, `24h`, `7d`, `2w`,
//!   gerechnet ab jetzt). Ein Datum ohne Uhrzeit gilt in UTC; als `until` schließt es den ganzen Tag ein. Alles andere ist
//!   ungültig und wird nie still ignoriert (und nie im Fehler zurückgespiegelt).

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::fs;
use std::path::Path;

/// Datei mit den Freigaben, die nur der Mensch in Tell setzt
pub const ACCESS_FILE: &str = "mcp-access.json";
/// Labels, die immer als geschützt gelten (Profile Kunde und POINT; Mac `builtinLabels` plus POINT wie der Windows-MCP)
pub const BUILTIN_LABELS: [&str; 2] = ["Kunde", "POINT"];
/// Obergrenze der je Aufruf gelesenen Kandidaten (neueste zuerst), wie `fetch(…, 2000)` auf macOS
pub const MAX_SCANNED: usize = 2000;
/// Obergrenze für `limit`
pub const MAX_LIMIT: usize = 50;
/// Standard für `limit`
pub const DEFAULT_LIMIT: usize = 10;

pub const OFF_HINT: &str = "Diktatverlauf für Agents ist aus. Einschalten mit \"dictations\": true in mcp-access.json (unter Windows in Tell unter Datenschutz, Agent & API). Diktate tragen kein eigenes Datenschutzprofil, gefiltert wird nur nach ausgeschlossenen Apps, den Wörtern Kunde und POINT und eigenen Lokal-Labels.";

// MARK: Zeitgrenzen

/// Eine Grenze als Sekunden seit 1970. `exclusive`: Tagesende eines Datums ohne Uhrzeit (gilt nur als `until`).
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Bound {
    pub epoch: f64,
    pub exclusive: bool,
}

/// Ungültige Zeitangabe: nennt nur den Parameter (`since` oder `until`), nie den Wert
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct InvalidBound {
    pub param: &'static str,
}

/// Zeitfenster: `since` einschließlich, `until` einschließlich oder (Datum ohne Uhrzeit = Tagesende) ausschließlich
#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct TimeRange {
    pub since: Option<f64>,
    pub until: Option<f64>,
    pub until_exclusive: bool,
}

impl TimeRange {
    pub fn is_bounded(&self) -> bool {
        self.since.is_some() || self.until.is_some()
    }

    pub fn contains(&self, ts: f64) -> bool {
        if self.since.is_some_and(|s| ts < s) {
            return false;
        }
        match self.until {
            Some(u) if self.until_exclusive => ts < u,
            Some(u) => ts <= u,
            None => true,
        }
    }
}

fn days_from_civil(y: i64, m: i64, d: i64) -> i64 {
    // Howard Hinnant, `days_from_civil`
    let y = if m <= 2 { y - 1 } else { y };
    let era = y.div_euclid(400);
    let yoe = y.rem_euclid(400);
    let mp = (m + 9) % 12;
    let doy = (153 * mp + 2) / 5 + d - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + doe - 719_468
}

fn days_in_month(y: i64, m: i64) -> i64 {
    match m {
        1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
        4 | 6 | 9 | 11 => 30,
        _ if (y % 4 == 0 && y % 100 != 0) || y % 400 == 0 => 29,
        _ => 28,
    }
}

/// `YYYY-MM-DDTHH:MM:SSZ` (UTC, abgerundet auf Sekunden)
pub fn iso_utc(epoch: f64) -> String {
    let secs = epoch.floor() as i64;
    let (days, rem) = (secs.div_euclid(86_400), secs.rem_euclid(86_400));
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097);
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let y = yoe + era * 400 + i64::from(m <= 2);
    format!("{y:04}-{m:02}-{d:02}T{:02}:{:02}:{:02}Z", rem / 3600, rem % 3600 / 60, rem % 60)
}

fn digits(b: &[u8]) -> Option<i64> {
    (!b.is_empty() && b.iter().all(u8::is_ascii_digit)).then(|| b.iter().fold(0i64, |n, d| n * 10 + i64::from(d - b'0')))
}

/// Relative Angabe `<n><m|h|d|w>` (1 bis 5 Stellen, n ≥ 1) in Sekunden
fn relative_seconds(s: &str) -> Option<f64> {
    let b = s.as_bytes();
    let (num, unit) = (b.get(..b.len().checked_sub(1)?)?, *b.last()?);
    if num.len() > 5 {
        return None;
    }
    let n = digits(num).filter(|n| *n >= 1)?;
    let unit = match unit.to_ascii_lowercase() {
        b'm' => 60,
        b'h' => 3600,
        b'd' => 86_400,
        b'w' => 604_800,
        _ => return None,
    };
    Some((n * unit) as f64)
}

/// `YYYY-MM-DD` als Tagesbeginn (UTC) in Sekunden; nur echte Kalendertage (kein 30. Februar), Jahr 0001 bis 9999
fn day_start(b: &[u8]) -> Option<i64> {
    if b.len() != 10 || b[4] != b'-' || b[7] != b'-' {
        return None;
    }
    let (y, m, d) = (digits(&b[0..4])?, digits(&b[5..7])?, digits(&b[8..10])?);
    ((1..=9999).contains(&y) && (1..=12).contains(&m) && (1..=days_in_month(y, m)).contains(&d)).then(|| days_from_civil(y, m, d) * 86_400)
}

/// `…THH:MM:SS[.fff](Z|±HH[:]MM)` hinter dem Datum, Rückgabe: Sekunden ab Tagesbeginn (UTC-Versatz abgezogen)
fn time_of_day(b: &[u8]) -> Option<f64> {
    if b.len() < 9 || b[2] != b':' || b[5] != b':' {
        return None;
    }
    let (h, mi, s) = (digits(&b[0..2])?, digits(&b[3..5])?, digits(&b[6..8])?);
    if h > 23 || mi > 59 || s > 59 {
        return None;
    }
    let mut rest = &b[8..];
    let mut fraction = 0.0;
    if rest.first() == Some(&b'.') {
        let n = rest[1..].iter().take_while(|c| c.is_ascii_digit()).count();
        if n == 0 {
            return None;
        }
        // nur die ersten neun Stellen zählen, der Rest ändert eine Sekunde nie
        let frac: String = rest[1..=n.min(9)].iter().map(|c| *c as char).collect();
        fraction = format!("0.{frac}").parse::<f64>().ok()?;
        rest = &rest[1 + n..];
    }
    let offset = match rest {
        [b'Z'] | [b'z'] => 0,
        [sign @ (b'+' | b'-'), tail @ ..] => {
            let (oh, om) = match tail {
                [a, b2, b':', c, d] => (digits(&[*a, *b2])?, digits(&[*c, *d])?),
                [a, b2, c, d] => (digits(&[*a, *b2])?, digits(&[*c, *d])?),
                _ => return None,
            };
            if oh > 23 || om > 59 {
                return None;
            }
            let o = oh * 3600 + om * 60;
            if *sign == b'-' {
                -o
            } else {
                o
            }
        }
        _ => return None,
    };
    Some((h * 3600 + mi * 60 + s - offset) as f64 + fraction)
}

/// Eine Grenze lesen. `now` ist die Bezugszeit für relative Angaben (Sekunden seit 1970).
///
/// - `30m`, `24h`, `7d`, `2w` (1 bis 5 Stellen, mindestens 1): `now` minus die Dauer, einschließlich
/// - `2026-12-09`: Tagesbeginn UTC; als `until` der Beginn des Folgetages, ausschließlich
/// - `2026-12-09T08:00:00Z`, `…+02:00`, mit Leerzeichen statt `T` und mit Sekundenbruchteilen
///
/// Alles andere (leer, Wörter, 2026-02-30, `0d`, `24 h`, `1.5h`, Zeit ohne Zeitzone) ist `None`.
pub fn parse_bound(raw: &str, is_until: bool, now: f64) -> Option<Bound> {
    let s = raw.trim();
    if let Some(seconds) = relative_seconds(s) {
        return Some(Bound { epoch: now - seconds, exclusive: false });
    }
    let b = s.as_bytes();
    let day = day_start(b.get(..10)?)?;
    if b.len() == 10 {
        return Some(if is_until { Bound { epoch: (day + 86_400) as f64, exclusive: true } } else { Bound { epoch: day as f64, exclusive: false } });
    }
    if !matches!(b[10], b'T' | b't' | b' ') {
        return None;
    }
    Some(Bound { epoch: day as f64 + time_of_day(&b[11..])?, exclusive: false })
}

/// Beide Grenzen prüfen. Eine ungültige Angabe ist ein Fehler, sie wird nie still ignoriert.
pub fn range(since: Option<&str>, until: Option<&str>, now: f64) -> Result<TimeRange, InvalidBound> {
    let mut r = TimeRange::default();
    if let Some(raw) = since {
        r.since = Some(parse_bound(raw, false, now).ok_or(InvalidBound { param: "since" })?.epoch);
    }
    if let Some(raw) = until {
        let b = parse_bound(raw, true, now).ok_or(InvalidBound { param: "until" })?;
        r.until = Some(b.epoch);
        r.until_exclusive = b.exclusive;
    }
    Ok(r)
}

// MARK: Zerlegung und Freigabe

/// Klein und ohne Akzente („Café“ → „cafe“, `ß` → „ss“, `ä` → „a“), kombinierende Zeichen entfallen
pub fn fold(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for c in s.chars() {
        for l in c.to_lowercase() {
            match l {
                '\u{300}'..='\u{36f}' => {}
                'ß' => out.push_str("ss"),
                'à' | 'á' | 'â' | 'ã' | 'ä' | 'å' | 'ā' | 'ă' | 'ą' => out.push('a'),
                'ç' | 'ć' | 'ĉ' | 'ċ' | 'č' => out.push('c'),
                'ď' | 'đ' => out.push('d'),
                'è' | 'é' | 'ê' | 'ë' | 'ē' | 'ĕ' | 'ė' | 'ę' | 'ě' => out.push('e'),
                'ĝ' | 'ğ' | 'ġ' | 'ģ' => out.push('g'),
                'ì' | 'í' | 'î' | 'ï' | 'ĩ' | 'ī' | 'ĭ' | 'į' | 'ı' => out.push('i'),
                'ķ' => out.push('k'),
                'ĺ' | 'ļ' | 'ľ' | 'ł' => out.push('l'),
                'ñ' | 'ń' | 'ņ' | 'ň' => out.push('n'),
                'ò' | 'ó' | 'ô' | 'õ' | 'ö' | 'ø' | 'ō' | 'ŏ' | 'ő' => out.push('o'),
                'ŕ' | 'ŗ' | 'ř' => out.push('r'),
                'ś' | 'ŝ' | 'ş' | 'š' => out.push('s'),
                'ţ' | 'ť' => out.push('t'),
                'ù' | 'ú' | 'û' | 'ü' | 'ũ' | 'ū' | 'ŭ' | 'ů' | 'ű' | 'ų' => out.push('u'),
                'ý' | 'ÿ' => out.push('y'),
                'ź' | 'ż' | 'ž' => out.push('z'),
                other => out.push(other),
            }
        }
    }
    out
}

/// Wörter ohne Groß-/Kleinschreibung und Akzente, getrennt an allem außer Buchstaben und Ziffern
pub fn tokens(text: &str) -> Vec<String> {
    fold(text).split(|c: char| !c.is_alphanumeric()).filter(|t| !t.is_empty()).map(str::to_string).collect()
}

fn contains_seq(tokens: &[String], needle: &[String]) -> bool {
    !needle.is_empty() && needle.len() <= tokens.len() && tokens.windows(needle.len()).any(|w| w == needle)
}

/// Wie weit ein Bereich für KI-Agents offen ist (Mac: `AgentAccess.Level`)
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Level {
    Off,
    /// nur einzeln Freigegebenes
    Selected,
    /// alles im Bereich außer Lokalem, Geschütztem und einzeln Ausgenommenem
    On,
}

/// Bereiche neben den Diktaten (`"areas"` in `mcp-access.json`). Ohne den Eintrag gilt der Stand von vor den Bereichen:
/// Meetings und Videos nur einzeln freigegeben, Wörter lesbar. Nie mehr als vorher.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Areas {
    pub meetings: Level,
    /// App-Shots und Videos
    pub clips: Level,
    /// Wörterbuch und Textbausteine: nur `On` gibt sie frei
    pub words: Level,
    /// Einzeln zurückgenommen, während der Bereich ganz offen ist
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub excluded_meetings: Vec<String>,
}

impl Default for Areas {
    fn default() -> Self {
        Self { meetings: Level::Selected, clips: Level::Selected, words: Level::On, excluded_meetings: vec![] }
    }
}

impl Areas {
    /// Alles zu: für eine Freigabedatei, die da ist und sich nicht lesen lässt
    pub fn closed() -> Self {
        Self { meetings: Level::Off, clips: Level::Off, words: Level::Off, excluded_meetings: vec![] }
    }
}

pub const WORDS_OFF_HINT: &str = "Wörter sind für Agents ausgeschaltet. Einschalten in Tell unter Einstellungen, KI-Agents.";

/// Freigaben aus `<home>/mcp-access.json`. Standard: alles aus.
#[derive(Debug, Clone, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Access {
    #[serde(default, alias = "dictations_shared", alias = "dictationsShared")]
    pub dictations: bool,
    #[serde(default, alias = "protected_apps")]
    pub protected_apps: Vec<String>,
    #[serde(default, alias = "protected_labels")]
    pub protected_labels: Vec<String>,
    #[serde(default)]
    pub areas: Areas,
}

impl Access {
    /// Unlesbar oder kaputt: alles aus (fail-closed). Legt nie etwas an.
    pub fn load(home: &Path) -> Self {
        Self::read(home).unwrap_or_else(|| Self { areas: Areas::closed(), ..Self::default() })
    }

    /// Dürfen Agents Wörterbuch und Textbausteine nutzen?
    pub fn words(&self) -> bool {
        self.areas.words == Level::On
    }

    /// Wie `load`, aber `None`, wenn die Datei da ist und sich nicht lesen lässt: dann ist unbekannt, welche Apps geschützt sind.
    pub fn read(home: &Path) -> Option<Self> {
        match fs::read(home.join(ACCESS_FILE)) {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Some(Self::default()),
            Err(_) => None,
            // nur ein JSON-Objekt zählt (ein Array wie `[true]` würde sonst als Feldliste gelesen)
            Ok(b) => serde_json::from_slice::<Value>(&b).ok().filter(Value::is_object).and_then(|v| serde_json::from_value(v).ok()),
        }
    }

    fn labels(&self) -> Vec<Vec<String>> {
        BUILTIN_LABELS.iter().map(|s| s.to_string()).chain(self.protected_labels.iter().cloned()).map(|l| tokens(&l)).filter(|t| !t.is_empty()).collect()
    }

    /// Nennt der Text ein geschütztes Label (ganze Wortfolge)?
    pub fn mentions_label(&self, text: &str) -> bool {
        self.label_filter()(text)
    }

    /// `mentions_label` für viele Texte: die Labels werden nur einmal zerlegt
    pub fn label_filter(&self) -> impl Fn(&str) -> bool + use<> {
        let labels = self.labels();
        move |text| {
            let t = tokens(text);
            labels.iter().any(|l| contains_seq(&t, l))
        }
    }

    /// Gehört die App (Anzeigename oder Programm) zu den ausgeschlossenen?
    pub fn is_protected_app(&self, app: Option<&str>, exe: Option<&str>) -> bool {
        let protected: Vec<String> = self.protected_apps.iter().flat_map(|a| app_keys(a)).filter(|k| !k.is_empty()).collect();
        [app, exe].into_iter().flatten().flat_map(app_names).any(|k| protected.contains(&k))
    }
}

fn app_keys(raw: &str) -> [String; 3] {
    let name = raw.rsplit(['\\', '/']).next().unwrap_or("").trim().to_lowercase();
    let stem = name.strip_suffix(".exe").unwrap_or(&name).to_string();
    [raw.trim().to_lowercase(), name, stem]
}

/// Alle Namen, unter denen eine laufende App gemeint sein kann. Linux meldet oft die umgekehrte Domain
/// (`org.keepassxc.KeePassXC`); wer `KeePassXC` schützt, meint auch die.
pub fn app_names(raw: &str) -> Vec<String> {
    let keys = app_keys(raw);
    let mut names: Vec<String> = Vec::new();
    for n in keys.iter().map(String::as_str).chain(keys[2].split('.')) {
        if !n.is_empty() && !names.iter().any(|known| known == n) {
            names.push(n.to_string());
        }
    }
    names
}

/// Verlauf für Agents ein- oder ausschalten (`"dictations"` in `mcp-access.json`); andere Felder bleiben erhalten.
/// Nur der Mensch ruft das auf (Einstellungen in der Oberfläche), nie ein Agent.
pub fn set_dictations(home: &Path, on: bool) -> std::io::Result<()> {
    let mut v: Value = fs::read(home.join(ACCESS_FILE)).ok().and_then(|b| serde_json::from_slice(&b).ok()).filter(Value::is_object).unwrap_or_else(|| json!({}));
    v["dictations"] = json!(on);
    crate::fsutil::write_atomic(&home.join(ACCESS_FILE), serde_json::to_vec_pretty(&v)?.as_slice())
}

// MARK: Lesen und Suchen

/// Ein Diktat aus dem Aufnahmeordner (`<id>.txt`, `<id>.raw.txt`, `<id>.meta.json`)
#[derive(Debug, Clone, PartialEq)]
pub struct Row {
    pub id: String,
    /// Sekunden seit 1970 (Änderungszeit der Textdatei)
    pub ts: Option<f64>,
    pub text: String,
    pub raw_text: String,
    pub app: Option<String>,
    pub exe: Option<String>,
    /// geschützt gespeichert: nie an Agents
    pub private: bool,
    /// Meta-Daten sind da, nennen aber keine App: sie ließ sich beim Diktat nicht feststellen
    pub unknown_app: bool,
}

/// Was neben dem Text in `<id>.meta.json` steht
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Meta {
    pub app: Option<String>,
    pub exe: Option<String>,
    pub private: bool,
    /// gibt es überhaupt Meta-Daten? Ältere Diktate haben keine.
    pub found: bool,
}

/// Meta-Daten eines Diktats. Eine nach dem Absturz gerettete, abgebrochene oder Teilaufnahme heißt anders als beim Start
/// (`-teil`, `-aborted`, `-r…`); dann gelten die Daten vom Start. Unlesbar oder `private` nicht `false`: geschützt.
pub fn read_meta(dir: &Path, id: &str) -> Meta {
    let at_start = id.match_indices('-').nth(3).filter(|_| id.starts_with("rec-")).map(|(end, _)| &id[..end]);
    for id in [Some(id), at_start].into_iter().flatten() {
        let raw = match fs::read(dir.join(format!("{id}.meta.json"))) {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => continue,
            other => other.unwrap_or_default(),
        };
        let Some(meta) = serde_json::from_slice::<Value>(&raw).ok().filter(Value::is_object) else {
            return Meta { private: true, found: true, ..Default::default() };
        };
        let field = |k: &str| meta.get(k).and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty()).map(str::to_string);
        return Meta { app: field("app"), exe: field("exe"), private: meta.get("private").is_some_and(|p| *p != json!(false)), found: true };
    }
    Meta::default()
}

/// Meta-Daten sichern. Geht das bei einem geschützten Diktat nicht (Platte voll), bleibt eine leere Datei: die zählt als geschützt.
pub fn write_meta(dir: &Path, id: &str, app: Option<&str>, private: bool) -> std::io::Result<()> {
    let mut meta = json!({"private": private});
    if let Some(app) = app {
        meta["app"] = json!(app);
    }
    let path = dir.join(format!("{id}.meta.json"));
    crate::fsutil::write_atomic(&path, meta.to_string().as_bytes()).or_else(|e| if private { fs::write(&path, b"") } else { Err(e) })
}

fn valid_id(id: &str) -> bool {
    !id.is_empty() && id.len() <= 128 && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

/// Kandidaten (ID, Zeit), neueste zuerst, nur im Zeitfenster. Liest nur die Dateinamen und Änderungszeiten.
fn candidates(dir: &Path, range: &TimeRange) -> Vec<(String, Option<f64>)> {
    let Ok(entries) = fs::read_dir(dir) else { return vec![] };
    let mut found: Vec<(String, Option<f64>)> = entries
        .flatten()
        .filter(|e| e.file_type().is_ok_and(|t| t.is_file()))
        .filter_map(|e| {
            let name = e.file_name().to_string_lossy().into_owned();
            let id = name.strip_suffix(".txt").filter(|id| !id.ends_with(".raw") && valid_id(id))?.to_string();
            let ts = e
                .metadata()
                .ok()
                .and_then(|m| m.modified().ok())
                .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
                .map(|d| d.as_secs_f64());
            // ohne bekannte Zeit lässt sich ein Zeitfenster nicht belegen: dann fehlt das Diktat
            match ts {
                Some(t) if range.contains(t) => Some((id, ts)),
                None if !range.is_bounded() => Some((id, ts)),
                _ => None,
            }
        })
        .collect();
    found.sort_by(|a, b| b.1.unwrap_or(0.).total_cmp(&a.1.unwrap_or(0.)).then_with(|| b.0.cmp(&a.0)));
    found.truncate(MAX_SCANNED);
    found
}

pub fn read_row(dir: &Path, id: &str, ts: Option<f64>) -> Option<Row> {
    let text = fs::read_to_string(dir.join(format!("{id}.txt"))).ok()?.trim().to_string();
    if text.is_empty() {
        return None;
    }
    let raw_text = fs::read_to_string(dir.join(format!("{id}.raw.txt"))).map(|s| s.trim().to_string()).unwrap_or_default();
    let Meta { app, exe, private, found } = read_meta(dir, id);
    let unknown_app = found && app.is_none() && exe.is_none();
    Some(Row { id: id.to_string(), ts, text, raw_text, app, exe, private, unknown_app })
}

/// Antwort für `tell history --json` (ohne `ok`): Verlauf aus `recordings` unter der Freigabe in `home`.
///
/// Ohne Freigabe: `{"enabled": false, "count": 0, "dictations": [], "hint": …}`, `recordings` bleibt ungelesen.
/// `limit` wird auf 1 bis 50 begrenzt (die CLI prüft es vorher streng).
pub fn search(home: &Path, recordings: &Path, query: &str, range: &TimeRange, limit: usize) -> Value {
    let access = Access::load(home);
    if !access.dictations {
        return json!({"enabled": false, "count": 0, "dictations": [], "hint": OFF_HINT});
    }
    let query = query.trim();
    let limit = limit.clamp(1, MAX_LIMIT);
    let words: Vec<String> = fold(query).split_whitespace().map(str::to_string).collect();
    let mut out: Vec<Value> = vec![];
    for (id, ts) in candidates(recordings, range) {
        let Some(row) = read_row(recordings, &id, ts) else { continue };
        // Mit geschützten Apps bleibt auch ein Diktat draußen, dessen App sich nicht feststellen ließ: es könnte aus einer davon stammen.
        let unknown = !access.protected_apps.is_empty() && row.unknown_app;
        if row.private || unknown || access.is_protected_app(row.app.as_deref(), row.exe.as_deref()) || access.mentions_label(&row.text) || access.mentions_label(&row.raw_text) {
            continue;
        }
        let folded = fold(&row.text);
        if !words.iter().all(|w| folded.contains(w.as_str())) {
            continue;
        }
        let mut d = json!({"id": row.id, "text": row.text});
        if let Some(ts) = row.ts {
            d["at"] = json!(iso_utc(ts));
        }
        if let Some(app) = &row.app {
            d["app"] = json!(app);
        }
        out.push(d);
        if out.len() >= limit {
            break;
        }
    }
    let mut result = json!({"enabled": true, "count": out.len(), "dictations": out});
    if !query.is_empty() {
        result["query"] = json!(query);
    }
    if let Some(s) = range.since {
        result["since"] = json!(iso_utc(s));
    }
    if let Some(u) = range.until {
        result["until"] = json!(iso_utc(u));
    }
    result
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{Duration, SystemTime};

    // 2026-12-09T12:00:00Z
    const NOW: f64 = 1_796_817_600.0;

    fn b(raw: &str, until: bool) -> Option<Bound> {
        parse_bound(raw, until, NOW)
    }

    #[test]
    fn iso_roundtrip() {
        assert_eq!(iso_utc(0.0), "1970-01-01T00:00:00Z");
        assert_eq!(iso_utc(NOW), "2026-12-09T12:00:00Z");
        assert_eq!(iso_utc(951_782_400.0), "2000-02-29T00:00:00Z");
        assert_eq!(b("2026-12-09T12:00:00Z", false).unwrap().epoch, NOW);
    }

    #[test]
    fn relative_bounds() {
        for (raw, secs) in [("30m", 1800.0), ("24h", 86_400.0), ("7d", 604_800.0), ("2w", 1_209_600.0), ("1M", 60.0), ("3H", 10_800.0), (" 7d ", 604_800.0), ("99999d", 99_999.0 * 86_400.0)] {
            assert_eq!(b(raw, false), Some(Bound { epoch: NOW - secs, exclusive: false }), "{raw}");
            assert_eq!(b(raw, true), Some(Bound { epoch: NOW - secs, exclusive: false }), "{raw} als until");
        }
        for raw in ["0d", "00m", "100000d", "-1d", "+1d", "1.5h", "24 h", "h", "d", "7x", "7dd", "1d2h", "٣d", "７d"] {
            assert_eq!(b(raw, false), None, "{raw}");
        }
    }

    #[test]
    fn date_only_is_utc_and_until_covers_the_day() {
        let day = b("2026-12-09", false).unwrap();
        assert_eq!((day.epoch, day.exclusive), (1_796_774_400.0, false));
        let end = b("2026-12-09", true).unwrap();
        assert_eq!((end.epoch, end.exclusive), (1_796_774_400.0 + 86_400.0, true));
        // Schaltjahr
        assert!(b("2024-02-29", false).is_some());
        assert!(b("2025-02-29", false).is_none());
        assert!(b("2100-02-29", false).is_none());
        assert!(b("2000-02-29", false).is_some());
        // Monatsende
        assert!(b("2026-04-31", false).is_none());
        assert!(b("2026-12-31", true).is_some());
        assert!(b("2026-13-01", false).is_none());
        assert!(b("2026-00-10", false).is_none());
        assert!(b("2026-01-00", false).is_none());
        assert!(b("0000-01-01", false).is_none());
    }

    #[test]
    fn timestamps_with_zone_fraction_and_offset() {
        assert_eq!(b("2026-12-09T08:00:00Z", false).unwrap().epoch, 1_796_774_400.0 + 8.0 * 3600.0);
        assert_eq!(b("2026-12-09T10:00:00+02:00", false).unwrap().epoch, 1_796_774_400.0 + 8.0 * 3600.0);
        assert_eq!(b("2026-12-09T10:00:00+0200", false).unwrap().epoch, 1_796_774_400.0 + 8.0 * 3600.0);
        assert_eq!(b("2026-12-09T05:30:00-02:30", false).unwrap().epoch, 1_796_774_400.0 + 8.0 * 3600.0);
        assert_eq!(b("2026-12-09 08:00:00Z", true).unwrap().epoch, 1_796_774_400.0 + 8.0 * 3600.0);
        assert!((b("2026-12-09T08:00:00.250Z", false).unwrap().epoch - (1_796_774_400.0 + 28_800.25)).abs() < 1e-6);
        // Uhrzeit-Grenzen gelten ohne Tagesende-Regel, auch als until
        assert!(!b("2026-12-09T08:00:00Z", true).unwrap().exclusive);
        // Grenzen der Uhrzeit
        assert!(b("2026-12-09T23:59:59Z", false).is_some());
        for raw in [
            "2026-12-09T24:00:00Z", "2026-12-09T12:60:00Z", "2026-12-09T12:00:60Z", "2026-12-09T08:00:00", "2026-12-09T08:00Z",
            "2026-12-09T08:00:00.Z", "2026-12-09T08:00:00+2", "2026-12-09T08:00:00+24:00", "2026-12-09T08:00:00+02:60",
            "2026-12-09T", "2026-12-09T08:00:00ZZ", "2026-12-09X08:00:00Z", "2026-12-09T8:00:00Z",
        ] {
            assert_eq!(b(raw, false), None, "{raw}");
        }
    }

    #[test]
    fn garbage_is_rejected_and_unicode_never_panics() {
        for raw in ["", "   ", "gestern", "heute", "2026", "2026-12", "2026/12/09", "26-12-09", "2026-1-9", "2026-12-09Z", "9999999999", "now", "٢٠٢٦-١٢-٠٩", "２０２６-１２-０９", "2026-12-0é", "é2026-12-09", "日本語日本語日本語", "2026-12-09T08:00:00+０２:００"] {
            assert_eq!(b(raw, false), None, "{raw}");
            assert_eq!(b(raw, true), None, "{raw}");
        }
    }

    #[test]
    fn range_names_only_the_parameter() {
        let r = range(Some("24h"), Some("2026-12-09"), NOW).unwrap();
        assert_eq!(r.since, Some(NOW - 86_400.0));
        assert!(r.until_exclusive && r.until == Some(1_796_774_400.0 + 86_400.0));
        assert_eq!(range(None, None, NOW).unwrap(), TimeRange::default());
        assert_eq!(range(Some("kaputt"), None, NOW), Err(InvalidBound { param: "since" }));
        assert_eq!(range(None, Some("geheim-42"), NOW), Err(InvalidBound { param: "until" }));
        // die erste ungültige Angabe gewinnt, beide zu prüfen genügt nicht als Ausrede für stilles Ignorieren
        assert_eq!(range(Some("x"), Some("y"), NOW), Err(InvalidBound { param: "since" }));
    }

    #[test]
    fn time_range_boundaries() {
        let r = TimeRange { since: Some(100.0), until: Some(200.0), until_exclusive: false };
        assert!(!r.contains(99.9) && r.contains(100.0) && r.contains(200.0) && !r.contains(200.1));
        let r = TimeRange { until_exclusive: true, ..r };
        assert!(r.contains(199.9) && !r.contains(200.0));
        assert!(TimeRange::default().contains(f64::MIN) && !TimeRange::default().is_bounded());
        assert!(r.is_bounded());
        // since nach until: leer, kein Fehler (wie macOS)
        let r = TimeRange { since: Some(300.0), until: Some(200.0), until_exclusive: false };
        assert!(!r.contains(250.0));
    }

    #[test]
    fn fold_and_tokens() {
        assert_eq!(fold("Café Müller Straße ÅNGSTRÖM"), "cafe muller strasse angstrom");
        assert_eq!(fold("Cafe\u{301}"), "cafe");
        assert_eq!(tokens("Projekt-Nord_Kunde!"), ["projekt", "nord", "kunde"]);
        let a = Access { protected_labels: vec!["Projekt-Nord".into()], ..Access::default() };
        assert!(a.mentions_label("Notiz für Kunde Meier"));
        assert!(a.mentions_label("wir treffen POINT morgen"));
        assert!(a.mentions_label("das projekt nord läuft"));
        assert!(a.mentions_label("PROJEKT_NORD"));
        assert!(!a.mentions_label("Kundenservice und Pointe"));
        assert!(!a.mentions_label("Projekt Süd"));
    }

    #[test]
    fn protected_apps_match_name_exe_and_stem() {
        let a = Access { protected_apps: vec!["Slack".into(), "C:\\Tools\\Bank.exe".into(), "com.example.Secret".into()], ..Access::default() };
        assert!(a.is_protected_app(Some("slack"), None));
        assert!(a.is_protected_app(None, Some("C:\\Program Files\\Slack\\slack.exe")));
        assert!(a.is_protected_app(Some("Bank"), None));
        assert!(a.is_protected_app(None, Some("/opt/bank")));
        assert!(a.is_protected_app(Some("COM.EXAMPLE.SECRET"), None));
        assert!(!a.is_protected_app(Some("Slackware"), Some("C:\\x\\notes.exe")));
        assert!(!a.is_protected_app(None, None));
        assert!(!Access::default().is_protected_app(Some("Slack"), None));
        assert!(!Access { protected_apps: vec!["".into(), "  ".into()], ..Access::default() }.is_protected_app(Some(""), Some("")));
    }

    #[test]
    fn access_is_fail_closed() {
        let tmp = tempfile::tempdir().unwrap();
        assert_eq!(Access::load(tmp.path()), Access::default());
        for broken in ["{kaputt", "", "[]", "[true]", "true", "null", r#"{"dictations": "ja"}"#, r#"{"dictations": 1}"#, r#"{"dictations": true, "protectedApps": "x"}"#] {
            fs::write(tmp.path().join(ACCESS_FILE), broken).unwrap();
            assert!(!Access::load(tmp.path()).dictations, "{broken}");
        }
        fs::write(tmp.path().join(ACCESS_FILE), r#"{"dictations": true, "protectedApps": ["Slack"], "protectedLabels": ["Nord"], "sharedMeetings": ["a"]}"#).unwrap();
        let a = Access::load(tmp.path());
        assert!(a.dictations && a.protected_apps == ["Slack"] && a.protected_labels == ["Nord"]);
        fs::write(tmp.path().join(ACCESS_FILE), r#"{"dictations_shared": true}"#).unwrap();
        assert!(Access::load(tmp.path()).dictations);
        assert_eq!(fs::read_dir(tmp.path()).unwrap().count(), 1, "Laden legt nichts an");
    }

    /// Aufnahmeordner mit Diktaten; `age` = Sekunden vor `NOW`
    fn dictate(dir: &Path, id: &str, text: &str, age: u64, meta: Option<&str>) {
        fs::create_dir_all(dir).unwrap();
        let path = dir.join(format!("{id}.txt"));
        fs::write(&path, text).unwrap();
        if let Some(m) = meta {
            fs::write(dir.join(format!("{id}.meta.json")), m).unwrap();
        }
        let t = SystemTime::UNIX_EPOCH + Duration::from_secs_f64(NOW - age as f64);
        fs::File::options().write(true).open(&path).unwrap().set_modified(t).unwrap();
    }

    fn texts(v: &Value) -> Vec<String> {
        v["dictations"].as_array().unwrap().iter().map(|d| d["text"].as_str().unwrap().to_string()).collect()
    }

    fn allow(home: &Path, extra: &str) {
        fs::write(home.join(ACCESS_FILE), format!(r#"{{"dictations": true{extra}}}"#)).unwrap();
    }

    #[test]
    fn disabled_never_reads_recordings() {
        let tmp = tempfile::tempdir().unwrap();
        let rec = tmp.path().join("data/recordings");
        dictate(&rec, "rec-1", "geheim", 10, None);
        for access in [None, Some("{kaputt"), Some(r#"{"dictations": false}"#)] {
            if let Some(a) = access {
                fs::write(tmp.path().join(ACCESS_FILE), a).unwrap();
            }
            let v = search(tmp.path(), &rec, "", &TimeRange::default(), 10);
            assert_eq!(v["enabled"], false);
            assert_eq!(v["count"], 0);
            assert_eq!(v["dictations"], json!([]));
            assert!(v["hint"].as_str().unwrap().contains("mcp-access.json"));
            assert!(!v.to_string().contains("geheim"));
        }
    }

    #[test]
    fn search_orders_filters_and_limits() {
        let tmp = tempfile::tempdir().unwrap();
        let rec = tmp.path().join("data/recordings");
        allow(tmp.path(), r#", "protectedApps": ["Banking"], "protectedLabels": ["Projekt-Nord"]"#);
        dictate(&rec, "rec-a", "Erste Notiz zum Café", 7200, Some(r#"{"app":"Notizen","exe":"C:\\x\\notes.exe"}"#));
        dictate(&rec, "rec-b", "Zweite Notiz", 3600, None);
        dictate(&rec, "rec-c", "Der Kunde Meier will Rabatt", 1800, None);
        dictate(&rec, "rec-d", "Überweisung vorbereiten", 900, Some(r#"{"app":"Banking"}"#));
        dictate(&rec, "rec-e", "Das Projekt Nord startet", 600, None);
        dictate(&rec, "rec-f", "Dritte Notiz zum CAFE", 60, Some(r#"{"app":"Code"}"#));
        dictate(&rec, "rec-g", "   ", 30, None);
        fs::write(rec.join("rec-h.raw.txt"), "roh").unwrap();
        fs::write(rec.join("rec-i.wav"), "x").unwrap();
        fs::write(rec.join("bad id.txt"), "ungültige ID").unwrap();

        let all = search(tmp.path(), &rec, "", &TimeRange::default(), 50);
        assert_eq!(all["enabled"], true);
        assert_eq!(texts(&all), ["Dritte Notiz zum CAFE", "Zweite Notiz", "Erste Notiz zum Café"]);
        assert_eq!(all["count"], 3);
        assert!(all.get("query").is_none() && all.get("since").is_none() && all.get("until").is_none());
        assert_eq!(all["dictations"][0]["app"], "Code");
        assert_eq!(all["dictations"][0]["at"], iso_utc(NOW - 60.0));
        assert!(all["dictations"][1].get("app").is_none());
        // Limit
        assert_eq!(texts(&search(tmp.path(), &rec, "", &TimeRange::default(), 1)), ["Dritte Notiz zum CAFE"]);
        assert_eq!(search(tmp.path(), &rec, "", &TimeRange::default(), 0)["count"], 1, "0 wird auf 1 gehoben");
        assert_eq!(search(tmp.path(), &rec, "", &TimeRange::default(), 9999)["count"], 3);
        // Wörter ohne Akzent und Groß-/Kleinschreibung, alle müssen vorkommen
        let q = search(tmp.path(), &rec, "  notiz   cafe ", &TimeRange::default(), 10);
        assert_eq!(texts(&q), ["Dritte Notiz zum CAFE", "Erste Notiz zum Café"]);
        assert_eq!(q["query"], "notiz   cafe");
        assert_eq!(search(tmp.path(), &rec, "notiz tisch", &TimeRange::default(), 10)["count"], 0);
        // geschützte Apps, Kunde und eigene Labels tauchen auch mit passender Suche nie auf
        for probe in ["kunde", "Rabatt", "Überweisung", "Projekt Nord", "nord"] {
            assert_eq!(search(tmp.path(), &rec, probe, &TimeRange::default(), 10)["count"], 0, "{probe}");
        }
        // Zeitfenster
        let r = range(Some("90m"), Some("20m"), NOW).unwrap();
        let v = search(tmp.path(), &rec, "", &r, 10);
        assert_eq!(texts(&v), ["Zweite Notiz"]);
        assert_eq!(v["since"], iso_utc(NOW - 5400.0));
        assert_eq!(v["until"], iso_utc(NOW - 1200.0));
        let r = range(Some("1m"), None, NOW).unwrap();
        assert_eq!(texts(&search(tmp.path(), &rec, "", &r, 10)), ["Dritte Notiz zum CAFE"]);
        let r = range(None, Some("90m"), NOW).unwrap();
        assert_eq!(texts(&search(tmp.path(), &rec, "", &r, 10)), ["Erste Notiz zum Café"]);
        let r = TimeRange { since: Some(NOW), until: Some(NOW - 10.0), until_exclusive: false };
        assert_eq!(search(tmp.path(), &rec, "", &r, 10)["count"], 0);
    }

    #[test]
    fn until_with_plain_date_includes_the_whole_day_and_excludes_the_next() {
        let tmp = tempfile::tempdir().unwrap();
        let rec = tmp.path().join("r");
        allow(tmp.path(), "");
        // 2026-12-09T00:00:00Z = 1_796_774_400
        let day = 1_796_774_400.0;
        for (id, t) in [("rec-1", day - 1.0), ("rec-2", day), ("rec-3", day + 86_399.0), ("rec-4", day + 86_400.0)] {
            dictate(&rec, id, id, 0, None);
            let p = rec.join(format!("{id}.txt"));
            fs::File::options().write(true).open(p).unwrap().set_modified(SystemTime::UNIX_EPOCH + Duration::from_secs_f64(t)).unwrap();
        }
        let both = range(Some("2026-12-09"), Some("2026-12-09"), NOW).unwrap();
        assert_eq!(texts(&search(tmp.path(), &rec, "", &both, 10)), ["rec-3", "rec-2"]);
        let exact = range(None, Some("2026-12-09T00:00:00Z"), NOW).unwrap();
        assert_eq!(texts(&search(tmp.path(), &rec, "", &exact, 10)), ["rec-2", "rec-1"]);
    }

    #[test]
    fn missing_or_hostile_recordings_dir_is_read_only_and_empty() {
        let tmp = tempfile::tempdir().unwrap();
        allow(tmp.path(), "");
        let rec = tmp.path().join("data/recordings");
        let v = search(tmp.path(), &rec, "", &TimeRange::default(), 10);
        assert_eq!((v["enabled"].as_bool(), v["count"].as_i64()), (Some(true), Some(0)));
        assert!(!rec.exists() && !tmp.path().join("data").exists(), "Lesen legt nie Ordner an");
        // eine Datei statt eines Ordners
        fs::write(tmp.path().join("file"), "x").unwrap();
        assert_eq!(search(tmp.path(), &tmp.path().join("file"), "", &TimeRange::default(), 10)["count"], 0);
    }

    #[cfg(unix)]
    #[test]
    fn symlinked_texts_are_skipped() {
        let tmp = tempfile::tempdir().unwrap();
        let rec = tmp.path().join("r");
        allow(tmp.path(), "");
        fs::create_dir_all(&rec).unwrap();
        fs::write(tmp.path().join("outside.txt"), "fremd").unwrap();
        std::os::unix::fs::symlink(tmp.path().join("outside.txt"), rec.join("rec-1.txt")).unwrap();
        assert_eq!(search(tmp.path(), &rec, "", &TimeRange::default(), 10)["count"], 0);
    }
}
