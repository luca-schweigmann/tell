//! Call-Hinweis (DESIGN.md, Abschnitt E): erkennt ein laufendes Gespräch in Zoom, Microsoft Teams, Google Meet,
//! Slack Huddle, Discord, Webex, Whereby und Jitsi an Fenstertitel, Fensterklasse und Prozess.
//!
//! Die Erkennung ist eine reine Funktion über eine Fensterliste (`detect_call`) und testet auf jedem System. Unter
//! Windows liefert `enumerate_top_windows` die sichtbaren Hauptfenster (`EnumWindows`, `GetWindowTextW`,
//! `GetWindowThreadProcessId`, `QueryFullProcessImageNameW`). Lobby-, Chat- und Startfenster lösen nie einen Hinweis aus:
//! lieber einen Call verpassen als ohne Gespräch nach einer Aufnahme fragen. Kein Netz, keine Aufnahme; der Hinweis
//! fragt nur, ob Luca ein Meeting starten will.

use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::time::{Duration, Instant};

/// Abfrage-Intervall, solange ein Call oder ein Meeting-Kandidat offen ist
pub const POLL_ACTIVE: Duration = Duration::from_secs(3);
/// Abfrage-Intervall im echten Leerlauf (kein Call, kein Kandidaten-Fenster)
pub const POLL_IDLE: Duration = Duration::from_secs(10);

/// Ein sichtbares Hauptfenster
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct WindowInfo {
    pub title: String,
    /// Voller Pfad oder nur Dateiname der EXE (`C:\…\Zoom.exe` oder `zoom.exe`)
    pub process_path: String,
    #[serde(default)]
    pub class_name: String,
    #[serde(default)]
    pub pid: u32,
    /// HWND als Zahl (0 = unbekannt), z. B. für `app_icons::icon_for_hwnd`
    #[serde(default)]
    pub hwnd: isize,
}

impl WindowInfo {
    pub fn new(process_path: &str, title: &str) -> Self {
        Self {
            title: title.into(),
            process_path: process_path.into(),
            ..Self::default()
        }
    }
    /// `zoom.exe` aus `C:\Program Files\Zoom\bin\Zoom.exe`, klein geschrieben
    pub fn process_name(&self) -> String {
        self.process_path
            .rsplit(['\\', '/'])
            .next()
            .unwrap_or("")
            .to_lowercase()
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum CallProvider {
    Zoom,
    Teams,
    GoogleMeet,
    SlackHuddle,
    Discord,
    Webex,
    Whereby,
    Jitsi,
}

impl CallProvider {
    pub fn display_name(self) -> &'static str {
        match self {
            Self::Zoom => "Zoom",
            Self::Teams => "Microsoft Teams",
            Self::GoogleMeet => "Google Meet",
            Self::SlackHuddle => "Slack Huddle",
            Self::Discord => "Discord",
            Self::Webex => "Webex",
            Self::Whereby => "Whereby",
            Self::Jitsi => "Jitsi Meet",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DetectedCall {
    /// Anzeigename der App, in der das Gespräch läuft (`Zoom`, `Google Chrome`, …)
    pub app_name: String,
    pub window_title: String,
    pub provider: CallProvider,
    /// EXE-Pfad, damit der Hinweis das echte App-Icon zeigen kann
    #[serde(default)]
    pub process_path: String,
}

const BROWSERS: &[(&str, &str)] = &[
    ("chrome.exe", "Google Chrome"),
    ("msedge.exe", "Microsoft Edge"),
    ("firefox.exe", "Firefox"),
    ("brave.exe", "Brave"),
    ("opera.exe", "Opera"),
    ("vivaldi.exe", "Vivaldi"),
    ("arc.exe", "Arc"),
    ("chromium.exe", "Chromium"),
];

/// Browser hängen ihren Namen an den Tab-Titel; für die Erkennung zählt nur der Tab
fn strip_browser_suffix(title: &str) -> &str {
    const SUFFIXES: &[&str] = &[
        " - Google Chrome", " – Google Chrome", " - Microsoft Edge", " – Microsoft Edge", " - Microsoft\u{200b} Edge",
        " — Mozilla Firefox", " - Mozilla Firefox", " – Mozilla Firefox", " - Brave", " – Brave", " - Opera", " - Vivaldi",
        " - Chromium", " - Arc",
    ];
    let mut t = title.trim();
    // Edge: „… und 3 weitere Seiten - Profil 1 - Microsoft Edge“
    for s in SUFFIXES {
        if let Some(rest) = t.strip_suffix(s) {
            t = rest.trim_end();
            break;
        }
    }
    if let Some(i) = t.rfind(" - Profil ").or_else(|| t.rfind(" - Profile ")).or_else(|| t.rfind(" - Persönlich")) {
        t = &t[..i];
    }
    for marker in [" und ", " and "] {
        if let Some(i) = t.rfind(marker) {
            let tail = &t[i..];
            if tail.contains("weitere Seite") || tail.contains("more page") {
                t = &t[..i];
            }
        }
    }
    t.trim()
}

fn has_any(lower: &str, needles: &[&str]) -> bool {
    needles.iter().any(|n| lower.contains(n))
}

/// Google-Meet-Code `abc-defg-hij`
fn is_meet_code(s: &str) -> bool {
    let parts: Vec<&str> = s.split('-').collect();
    parts.len() == 3
        && [3, 4, 3].iter().zip(&parts).all(|(n, p)| p.len() == *n && p.bytes().all(|b| b.is_ascii_lowercase()))
}

/// Ein Browser-Tab mit laufendem Gespräch
fn browser_tab(tab: &str) -> Option<CallProvider> {
    let lower = tab.to_lowercase();
    // Google Meet: „Meet – abc-defg-hij“ oder „Meet - Wochenrunde“; die Startseite heißt nur „Google Meet“
    for prefix in ["meet – ", "meet - ", "meet — "] {
        if let Some(rest) = lower.strip_prefix(prefix) {
            let rest = rest.trim();
            if !rest.is_empty() && rest != "google meet" {
                return Some(CallProvider::GoogleMeet);
            }
        }
    }
    if lower.split_whitespace().any(is_meet_code) && lower.contains("meet") {
        return Some(CallProvider::GoogleMeet);
    }
    if lower.ends_with("| microsoft teams") || lower.ends_with("| teams") {
        let head = lower.rsplit_once('|').map_or("", |(h, _)| h).trim();
        if teams_meeting_title(head) {
            return Some(CallProvider::Teams);
        }
    }
    // Zoom im Browser (app.zoom.us/wc): „Zoom Meeting“, „Zoom Webinar“; die Startseite heißt nur „Zoom“
    if lower == "zoom meeting" || lower == "zoom webinar" || lower.starts_with("zoom meeting ") {
        return Some(CallProvider::Zoom);
    }
    // Whereby/Jitsi: Raumname vor dem Dienst, die Startseite trägt nur den Dienst
    for (suffix, provider) in [("| whereby", CallProvider::Whereby), ("| jitsi meet", CallProvider::Jitsi), ("- whereby", CallProvider::Whereby), ("- jitsi meet", CallProvider::Jitsi)] {
        if let Some(room) = lower.strip_suffix(suffix) {
            let room = room.trim();
            if !room.is_empty() && !has_any(room, &["home", "start", "sign in", "anmelden", "dashboard", "pricing"]) {
                return Some(provider);
            }
        }
    }
    None
}

/// Teams-Fenster eines laufenden Gesprächs (Desktop und Web). Chat, Aktivität, Kalender und Teams selbst sind Lobby.
fn teams_meeting_title(head: &str) -> bool {
    let head = head.trim();
    if head.is_empty() {
        return false;
    }
    const LOBBY: &[&str] = &[
        "chat", "aktivität", "activity", "kalender", "calendar", "teams", "dateien", "files", "apps", "anrufe", "calls",
        "onedrive", "community", "communities", "copilot", "suchen", "search", "einstellungen", "settings", "microsoft teams",
        "posteingang",
    ];
    let first = head.split('|').next().unwrap_or(head).trim();
    if LOBBY.contains(&first) || LOBBY.iter().any(|l| first.starts_with(&format!("{l} "))) && !has_any(first, &["meeting", "besprechung", "call with", "anruf mit"]) {
        return false;
    }
    has_any(
        head,
        &[
            "meeting", "besprechung", "call with", "anruf mit", "meet now", "sofortbesprechung", "compact meeting view",
            "kompaktansicht", "webinar", "town hall", "live event", "liveereignis", "im anruf", "in call",
        ],
    )
}

/// Schneller Vorfilter über Fenstertitel und -klasse, bevor `OpenProcess` aufgerufen wird.
/// Lässt jeden möglichen Call-Kandidaten (alle 8 Anbieter, nativ und Browser) durch und verwirft gewöhnliche Fenster
/// sowie offensichtliche Lobbys ohne Prozess-Abfrage.
pub fn is_call_candidate(title: &str, class_name: &str) -> bool {
    let title = title.trim();
    if title.is_empty() {
        return false;
    }
    if class_name == "ZPContentViewWndClass" {
        return true;
    }
    let class_lower = class_name.to_lowercase();
    if has_any(&class_lower, &["webex", "cisco", "wbx"]) {
        return true;
    }
    let lower = title.to_lowercase();
    if has_any(
        &lower,
        &[
            "meeting",
            "besprechung",
            "call with",
            "anruf mit",
            "meet now",
            "sofortbesprechung",
            "compact meeting view",
            "kompaktansicht",
            "webinar",
            "town hall",
            "live event",
            "liveereignis",
            "im anruf",
            "in call",
            "huddle",
            "voice connected",
            "sprachverbindung hergestellt",
            "im sprachkanal",
            "in voice",
            "persönlicher raum",
            "personal room",
            "webex",
        ],
    ) {
        return true;
    }
    let tab = strip_browser_suffix(title).to_lowercase();
    if tab.starts_with("meet – ") || tab.starts_with("meet - ") || tab.starts_with("meet — ") {
        return true;
    }
    if tab.contains("meet") && tab.split_whitespace().any(is_meet_code) {
        return true;
    }
    has_any(&tab, &["whereby", "jitsi"])
}

/// Kurzzeitiger PID→EXE-Pfad-Cache mit Größenlimit und TTL, damit wiederholte Polls `OpenProcess` sparen.
#[derive(Debug)]
pub struct ProcessPathCache {
    entries: HashMap<u32, (String, Instant)>,
    ttl: Duration,
    max_entries: usize,
}

impl Default for ProcessPathCache {
    fn default() -> Self {
        Self::new(Duration::from_secs(60), 128)
    }
}

impl ProcessPathCache {
    pub fn new(ttl: Duration, max_entries: usize) -> Self {
        Self {
            entries: HashMap::new(),
            ttl,
            max_entries: max_entries.max(1),
        }
    }

    pub fn get_or_resolve(&mut self, pid: u32, now: Instant, resolve: impl FnOnce(u32) -> String) -> String {
        if let Some((path, at)) = self.entries.get(&pid) {
            if now.saturating_duration_since(*at) < self.ttl {
                return path.clone();
            }
        }
        let path = resolve(pid);
        if self.entries.len() >= self.max_entries && !self.entries.contains_key(&pid) {
            self.entries.retain(|_, (_, at)| now.saturating_duration_since(*at) < self.ttl);
            if self.entries.len() >= self.max_entries {
                if let Some(&oldest_pid) = self.entries.iter().min_by_key(|(_, (_, at))| *at).map(|(k, _)| k) {
                    self.entries.remove(&oldest_pid);
                }
            }
        }
        self.entries.insert(pid, (path.clone(), now));
        path
    }

    pub fn len(&self) -> usize {
        self.entries.len()
    }

    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }
}

fn classify(w: &WindowInfo) -> Option<(CallProvider, String)> {
    let process = w.process_name();
    let title = w.title.trim();
    if title.is_empty() {
        return None;
    }
    let lower = title.to_lowercase();
    match process.as_str() {
        "zoom.exe" => {
            // Meeting-Fenster: Klasse `ZPContentViewWndClass` oder Titel „Zoom Meeting“/„Zoom Webinar“. Die Startseite
            // heißt „Zoom“ oder „Zoom Workplace“ und bleibt still.
            let meeting_class = w.class_name == "ZPContentViewWndClass";
            let meeting_title = lower == "zoom meeting"
                || lower == "zoom webinar"
                || lower.starts_with("zoom meeting ")
                || (lower.starts_with("zoom workplace") && has_any(&lower, &["meeting", "webinar", "besprechung"]));
            (meeting_class || meeting_title).then(|| (CallProvider::Zoom, "Zoom".into()))
        }
        "ms-teams.exe" | "teams.exe" | "msteams.exe" => {
            let head = lower
                .strip_suffix("| microsoft teams")
                .or_else(|| lower.strip_suffix("| microsoft teams (work or school)"))
                .or_else(|| lower.strip_suffix("| teams"))
                .unwrap_or(&lower);
            teams_meeting_title(head).then(|| (CallProvider::Teams, "Microsoft Teams".into()))
        }
        "slack.exe" => has_any(&lower, &["huddle"]).then(|| (CallProvider::SlackHuddle, "Slack".into())),
        "discord.exe" | "discordptb.exe" | "discordcanary.exe" => has_any(
            &lower,
            &["voice connected", "sprachverbindung hergestellt", "call with", "anruf mit", "im sprachkanal", "in voice"],
        )
        .then(|| (CallProvider::Discord, "Discord".into())),
        // Webex Meetings: eigener Meeting-Prozess (`atmgr.exe`) oder ein Meeting-Fenster der Webex-App
        "atmgr.exe" => Some((CallProvider::Webex, "Webex".into())),
        "webex.exe" | "ciscocollabhost.exe" | "webexmta.exe" | "ptoneclk.exe" => {
            let lobby = matches!(lower.as_str(), "webex" | "cisco webex meetings" | "webex meetings" | "webex app");
            (!lobby && has_any(&lower, &["meeting", "besprechung", "persönlicher raum", "personal room", "call with", "anruf mit"]))
                .then(|| (CallProvider::Webex, "Webex".into()))
        }
        _ => {
            let (_, browser) = BROWSERS.iter().find(|(exe, _)| *exe == process)?;
            browser_tab(strip_browser_suffix(title)).map(|p| (p, (*browser).to_string()))
        }
    }
}

/// Erstes Fenster mit laufendem Gespräch. Native Apps haben Vorrang vor Browser-Tabs (genauere Signale).
pub fn detect_call(windows: &[WindowInfo]) -> Option<DetectedCall> {
    let mut found: Vec<(bool, DetectedCall)> = windows
        .iter()
        .filter_map(|w| {
            let (provider, app_name) = classify(w)?;
            let browser = BROWSERS.iter().any(|(exe, _)| *exe == w.process_name());
            Some((
                browser,
                DetectedCall {
                    app_name,
                    window_title: w.title.trim().to_string(),
                    provider,
                    process_path: w.process_path.clone(),
                },
            ))
        })
        .collect();
    found.sort_by_key(|(browser, _)| *browser);
    found.into_iter().next().map(|(_, c)| c)
}

/// Entprellt den Hinweis: erst nach `confirm_polls` gleichen Treffern melden, denselben Call nur einmal, und erst nach
/// `release_polls` Abfragen ohne Call wieder bereit sein.
#[derive(Debug, Clone)]
pub struct CallWatcher {
    pub confirm_polls: u32,
    pub release_polls: u32,
    seen: Option<CallProvider>,
    streak: u32,
    quiet: u32,
    announced: Option<CallProvider>,
}

impl Default for CallWatcher {
    fn default() -> Self {
        Self::new(2, 3)
    }
}

impl CallWatcher {
    pub fn new(confirm_polls: u32, release_polls: u32) -> Self {
        Self {
            confirm_polls: confirm_polls.max(1),
            release_polls: release_polls.max(1),
            seen: None,
            streak: 0,
            quiet: 0,
            announced: None,
        }
    }

    /// Eine Abfrage; `Some` genau dann, wenn jetzt ein Call-Hinweis gezeigt werden soll.
    pub fn poll(&mut self, windows: &[WindowInfo]) -> Option<DetectedCall> {
        let call = detect_call(windows);
        let Some(call) = call else {
            self.quiet += 1;
            self.streak = 0;
            self.seen = None;
            if self.quiet >= self.release_polls {
                self.announced = None;
            }
            return None;
        };
        self.quiet = 0;
        if self.seen == Some(call.provider) {
            self.streak += 1;
        } else {
            self.seen = Some(call.provider);
            self.streak = 1;
        }
        if self.streak >= self.confirm_polls && self.announced != Some(call.provider) {
            self.announced = Some(call.provider);
            return Some(call);
        }
        None
    }

    /// Adaptives Poll-Intervall: 3 s bei aktivem Call oder sichtbarem Kandidaten, sonst 10 s im Leerlauf.
    pub fn next_poll_interval(&self, has_candidates: bool) -> Duration {
        if has_candidates || self.seen.is_some() || self.announced.is_some() {
            POLL_ACTIVE
        } else {
            POLL_IDLE
        }
    }
}

/// Sichtbare Hauptfenster (ohne Besitzer), vorgefiltert auf Call-Kandidaten, mit gecachter PID→EXE-Auflösung.
#[cfg(windows)]
pub fn enumerate_top_windows() -> Vec<WindowInfo> {
    use std::sync::{Mutex, OnceLock};
    use windows_sys::Win32::{
        Foundation::{CloseHandle, HWND, LPARAM},
        System::Threading::{OpenProcess, QueryFullProcessImageNameW, PROCESS_NAME_WIN32, PROCESS_QUERY_LIMITED_INFORMATION},
        UI::WindowsAndMessaging::{
            EnumWindows, GetClassNameW, GetWindow, GetWindowTextLengthW, GetWindowTextW, GetWindowThreadProcessId,
            IsWindowVisible, GW_OWNER,
        },
    };

    static PID_CACHE: OnceLock<Mutex<ProcessPathCache>> = OnceLock::new();

    unsafe extern "system" fn collect(hwnd: HWND, lparam: LPARAM) -> windows_sys::core::BOOL {
        let out = &mut *(lparam as *mut Vec<(HWND, String, String, u32)>);
        if IsWindowVisible(hwnd) == 0 || !GetWindow(hwnd, GW_OWNER).is_null() {
            return 1;
        }
        let len = GetWindowTextLengthW(hwnd);
        if len <= 0 {
            return 1;
        }
        let mut buf = vec![0u16; len as usize + 1];
        let n = GetWindowTextW(hwnd, buf.as_mut_ptr(), buf.len() as i32);
        let title = String::from_utf16_lossy(&buf[..n.max(0) as usize]);
        let mut cls = [0u16; 256];
        let c = GetClassNameW(hwnd, cls.as_mut_ptr(), cls.len() as i32);
        let class = String::from_utf16_lossy(&cls[..c.max(0) as usize]);
        // Vorfilter: gewöhnliche Desktop-Fenster und Lobbys berühren weder GetWindowThreadProcessId noch OpenProcess
        if !is_call_candidate(&title, &class) {
            return 1;
        }
        let mut pid = 0u32;
        GetWindowThreadProcessId(hwnd, &mut pid);
        out.push((hwnd, title, class, pid));
        1
    }

    fn image_path(pid: u32) -> String {
        unsafe {
            let h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid);
            if h.is_null() {
                return String::new();
            }
            let mut buf = vec![0u16; 1024];
            let mut size = buf.len() as u32;
            let ok = QueryFullProcessImageNameW(h, PROCESS_NAME_WIN32, buf.as_mut_ptr(), &mut size);
            CloseHandle(h);
            if ok == 0 {
                return String::new();
            }
            String::from_utf16_lossy(&buf[..size as usize])
        }
    }

    let mut raw: Vec<(HWND, String, String, u32)> = vec![];
    unsafe {
        EnumWindows(Some(collect), &mut raw as *mut _ as LPARAM);
    }
    if raw.is_empty() {
        return Vec::new();
    }
    let now = Instant::now();
    let cache = PID_CACHE.get_or_init(|| Mutex::new(ProcessPathCache::default()));
    let mut cache = cache.lock().unwrap_or_else(|e| e.into_inner());
    raw.into_iter()
        .map(|(hwnd, title, class_name, pid)| WindowInfo {
            process_path: cache.get_or_resolve(pid, now, image_path),
            title,
            class_name,
            pid,
            hwnd: hwnd as isize,
        })
        .collect()
}

/// Ohne Windows gibt es keine Fenster zu prüfen
#[cfg(not(windows))]
pub fn enumerate_top_windows() -> Vec<WindowInfo> {
    vec![]
}

#[cfg(test)]
mod tests {
    use super::*;

    fn w(p: &str, t: &str) -> WindowInfo {
        WindowInfo::new(p, t)
    }

    #[test]
    fn recognizes_real_calls() {
        let cases = [
            (w(r"C:\Users\l\AppData\Roaming\Zoom\bin\Zoom.exe", "Zoom Meeting"), CallProvider::Zoom),
            (w("zoom.exe", "Zoom Workplace - Meeting"), CallProvider::Zoom),
            (WindowInfo { class_name: "ZPContentViewWndClass".into(), ..w("Zoom.exe", "Zoom") }, CallProvider::Zoom),
            (w("ms-teams.exe", "Meeting with Sam | Microsoft Teams"), CallProvider::Teams),
            (w("ms-teams.exe", "Besprechung in „Allgemein“ | Microsoft Teams"), CallProvider::Teams),
            (w("Teams.exe", "Call with Alex | Microsoft Teams"), CallProvider::Teams),
            (w("chrome.exe", "Meet – abc-defg-hij - Google Chrome"), CallProvider::GoogleMeet),
            (w("msedge.exe", "Meet - Wochenrunde und 2 weitere Seiten - Profil 1 - Microsoft Edge"), CallProvider::GoogleMeet),
            (w("firefox.exe", "Meeting with Sam | Microsoft Teams — Mozilla Firefox"), CallProvider::Teams),
            (w("brave.exe", "Zoom Meeting - Brave"), CallProvider::Zoom),
            (w("chrome.exe", "team-sync | Whereby - Google Chrome"), CallProvider::Whereby),
            (w("chrome.exe", "Projektrunde | Jitsi Meet - Google Chrome"), CallProvider::Jitsi),
            (w("slack.exe", "Huddle: #design - Acme - Slack"), CallProvider::SlackHuddle),
            (w("Discord.exe", "Voice Connected - Discord"), CallProvider::Discord),
            (w("webex.exe", "Webex Meeting - Persönlicher Raum von Sam"), CallProvider::Webex),
            (w("atmgr.exe", "Cisco Webex Meetings"), CallProvider::Webex),
        ];
        for (win, provider) in cases {
            let call = detect_call(std::slice::from_ref(&win)).unwrap_or_else(|| panic!("nicht erkannt: {win:?}"));
            assert_eq!(call.provider, provider, "{win:?}");
            assert_eq!(call.window_title, win.title);
        }
    }

    #[test]
    fn ignores_lobbies_and_chats() {
        let quiet = [
            w("zoom.exe", "Zoom Workplace"),
            w("zoom.exe", "Zoom"),
            w("ms-teams.exe", "Chat | Sam | Microsoft Teams"),
            w("ms-teams.exe", "Activity | Microsoft Teams"),
            w("ms-teams.exe", "Kalender | Microsoft Teams"),
            w("ms-teams.exe", "Microsoft Teams"),
            w("chrome.exe", "Google Meet - Google Chrome"),
            w("chrome.exe", "Meet - Google Chrome"),
            w("chrome.exe", "Inbox (3) - Gmail - Google Chrome"),
            w("chrome.exe", "Whereby - Google Chrome"),
            w("chrome.exe", "Zoom - Google Chrome"),
            w("msedge.exe", "Chat | Microsoft Teams - Microsoft Edge"),
            w("slack.exe", "#allgemein - Acme - Slack"),
            w("discord.exe", "#general | Server - Discord"),
            w("webex.exe", "Webex"),
            w("notepad.exe", "Meeting Notizen.txt - Editor"),
            w("winword.exe", "Zoom Meeting Protokoll.docx - Word"),
            w("chrome.exe", ""),
        ];
        for win in quiet {
            assert_eq!(detect_call(std::slice::from_ref(&win)), None, "{win:?}");
        }
    }

    #[test]
    fn native_app_wins_over_browser_tab_and_watcher_debounces() {
        let windows = [w("chrome.exe", "Meet – abc-defg-hij - Google Chrome"), w("zoom.exe", "Zoom Meeting")];
        assert_eq!(detect_call(&windows).unwrap().provider, CallProvider::Zoom);
        let mut watcher = CallWatcher::default();
        assert!(watcher.poll(&windows).is_none(), "erst nach zwei Treffern");
        let shown = watcher.poll(&windows).unwrap();
        assert_eq!(shown.app_name, "Zoom");
        assert!(watcher.poll(&windows).is_none(), "nur einmal je Call");
        assert!(watcher.poll(&[]).is_none());
        assert!(watcher.poll(&windows).is_none(), "kurze Lücke zählt nicht als neuer Call");
        for _ in 0..3 {
            watcher.poll(&[]);
        }
        watcher.poll(&windows);
        assert!(watcher.poll(&windows).is_some(), "nach echter Pause wieder bereit");
        assert_eq!(serde_json::to_value(CallProvider::GoogleMeet).unwrap(), "google-meet");
        assert!(enumerate_top_windows().len() < 100_000);
    }

    #[test]
    fn prefilter_accepts_every_real_call_and_skips_ordinary_desktop_windows() {
        // Jeder echte Call muss den Vorfilter passieren, damit OpenProcess dafür aufgerufen wird
        for (title, class) in [
            ("Zoom Meeting", ""),
            ("Zoom", "ZPContentViewWndClass"),
            ("Meeting with Sam | Microsoft Teams", ""),
            ("Besprechung in „Allgemein“ | Microsoft Teams", ""),
            ("Meet – abc-defg-hij - Google Chrome", ""),
            ("Meet - Wochenrunde - Microsoft Edge", ""),
            ("team-sync | Whereby - Google Chrome", ""),
            ("Projektrunde | Jitsi Meet - Google Chrome", ""),
            ("Huddle: #design - Acme - Slack", ""),
            ("Voice Connected - Discord", ""),
            ("Cisco Webex Meetings", ""),
        ] {
            assert!(is_call_candidate(title, class), "echter Call darf nicht vorgefiltert werden: {title:?} ({class:?})");
        }
        // Gewöhnliche Fenster und Lobbys werden vor OpenProcess verworfen
        for title in [
            "",
            "Zoom",
            "Zoom Workplace",
            "Chat | Sam | Microsoft Teams",
            "Kalender | Microsoft Teams",
            "Google Meet - Google Chrome",
            "Inbox (3) - Gmail - Google Chrome",
            "#allgemein - Acme - Slack",
            "#general | Server - Discord",
            "main.rs - Visual Studio Code",
            "Dokument1 - Word",
        ] {
            assert!(!is_call_candidate(title, ""), "Leerlauf-Fenster sollte vorgefiltert werden: {title:?}");
        }
    }

    #[test]
    fn process_path_cache_respects_ttl_and_capacity_and_watcher_adapts_interval() {
        let mut cache = ProcessPathCache::new(Duration::from_secs(30), 2);
        let t0 = Instant::now();
        let mut calls = 0usize;
        let p1 = cache.get_or_resolve(10, t0, |_| {
            calls += 1;
            "zoom.exe".into()
        });
        assert_eq!((p1.as_str(), calls), ("zoom.exe", 1));
        // Treffer innerhalb der TTL -> kein zweiter Resolve-Aufruf
        let p2 = cache.get_or_resolve(10, t0 + Duration::from_secs(15), |_| {
            calls += 1;
            "neu.exe".into()
        });
        assert_eq!((p2.as_str(), calls), ("zoom.exe", 1));
        // Nach Ablauf der TTL -> neu aufgelöst
        let p3 = cache.get_or_resolve(10, t0 + Duration::from_secs(31), |_| {
            calls += 1;
            "frisch.exe".into()
        });
        assert_eq!((p3.as_str(), calls), ("frisch.exe", 2));
        // Kapazitätsgrenze (2 Einträge) wird eingehalten
        cache.get_or_resolve(20, t0 + Duration::from_secs(32), |_| "chrome.exe".into());
        cache.get_or_resolve(30, t0 + Duration::from_secs(33), |_| "teams.exe".into());
        assert_eq!(cache.len(), 2);

        // Adaptives Poll-Intervall: Leerlauf 10 s, Kandidat/Call aktiv 3 s, nach Release wieder 10 s
        let mut watcher = CallWatcher::default();
        assert_eq!(watcher.next_poll_interval(false), POLL_IDLE);
        assert_eq!(watcher.next_poll_interval(true), POLL_ACTIVE);
        let call = [w("zoom.exe", "Zoom Meeting")];
        watcher.poll(&call);
        assert_eq!(watcher.next_poll_interval(true), POLL_ACTIVE);
        watcher.poll(&call);
        assert_eq!(watcher.next_poll_interval(false), POLL_ACTIVE, "solange Call aktiv/entprellt bleibt 3 s");
        for _ in 0..3 {
            watcher.poll(&[]);
        }
        assert_eq!(watcher.next_poll_interval(false), POLL_IDLE, "im echten Leerlauf wieder 10 s");
    }
}
