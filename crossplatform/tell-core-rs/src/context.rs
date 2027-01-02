//! Kontext-Disambiguierung für akustische Homophone, die die Erkennung allein am Klang nicht trennen kann
//! („Cloud“/„Claude“, „aufs Sport“/„aufs Board“, „Cadillac“/„Kettlebell“, „Gifts“/„GIFs“).
//!
//! Jede Regel repariert entweder eine grammatisch unmögliche Wendung („aufs Sport“) oder braucht Fachkontext plus
//! ausdrückliche Gegenregeln, damit Alltagssätze („in der Cloud“, „Cloud-Modell“, „zum Sport“, „an Bord“, „Cadillac fahren“)
//! nie kippen. Pfade/URLs bleiben unberührt.

use crate::text_kit::{is_alnum, is_space};
use fancy_regex::{Captures, Regex};
use std::sync::OnceLock;

fn rx(p: &str, ci: bool) -> Regex {
    let pattern = if ci { format!("(?i){p}") } else { p.to_string() };
    Regex::new(&pattern).unwrap_or_else(|e| panic!("Muster {p}: {e}"))
}

/// Ersetzungsvorlage mit Gruppen (`$1` im Swift-Original)
#[derive(Clone, Copy)]
enum Piece {
    Lit(&'static str),
    Group(usize),
}

fn expand(parts: &[Piece], caps: &Captures<'_>) -> String {
    let mut out = String::new();
    for p in parts {
        match p {
            Piece::Lit(s) => out.push_str(s),
            Piece::Group(i) => out.push_str(caps.get(*i).map(|m| m.as_str()).unwrap_or("")),
        }
    }
    out
}

struct Rules {
    cloud_protected: Regex,
    cloud_infra_sentence: Regex,
    claude_context: Regex,
    cloud_direct_compound: Regex,
    cloud_abo: Regex,
    anthropic_cloud: Regex,
    cloud_after_peer: Regex,
    cloud_before_peer: Regex,
    claude_evidence: Regex,
    bare_cloud: Regex,
    sentence_gap: Regex,
    aufs_sport: Regex,
    review_sport: Regex,
    bord_board: Regex,
    review_bord: Regex,
    fitness: Regex,
    car: Regex,
    gif: Regex,
    cadillacs: Regex,
    cadillac: Regex,
    gifts: Regex,
}

fn rules() -> &'static Rules {
    static R: OnceLock<Rules> = OnceLock::new();
    R.get_or_init(|| {
        let peer = r"(?:Codex|Gemini|ChatGPT|OpenAI|Anthropic|Opus|Sonnet|Haiku)";
        Rules {
            cloud_protected: rx(
                &[
                    r"(?:\b(?:iCloud|Nextcloud|OwnCloud|SoundCloud|Cloudflare|Schwarz[-\s]?cloud)\b",
                    r"|\b(?:Google|Point|AWS|Azure|Oracle|IBM|Alibaba|Lidl|Schwarz)\s+Cloud(?:\s+\w+)?",
                    r"|\bCloud[-\s]?(?:Speicher\w*|Backup\w*|Sync\w*|Server\w*|Dienst\w*|Anbieter\w*|Daten\w*|Lösung\w*|",
                    r"Modell\w*|LLM\w*|Computing|Hosting|Infrastruktur\w*|Plattform\w*|Storage|Drive|Infra\w*)\b",
                    r"|\b(?:in\s+(?:der|die)|aus\s+der|über\s+die|auf\s+der|per)\s+Cloud\b)",
                ]
                .concat(),
                true,
            ),
            cloud_infra_sentence: rx(
                r"\b(?:iCloud|Google\s+Cloud|AWS|Azure|Cloudflare|Schwarzcloud|Lidl|Backup|Speicher|Server|Hosting)\b",
                true,
            ),
            claude_context: rx(
                &[
                    r"\b(?:Anthropic|Claude|Opus|Sonnet|Haiku|Codex|Subagent\w*|Prompt\w*|",
                    r"KI-Agent\w*|Agenten?|Abo|Kontingent|Quota|Limit|Session\w*)\b",
                ]
                .concat(),
                true,
            ),
            cloud_direct_compound: rx(
                &[
                    r"\bCloud([-\s])(Code|Opus|Sonnet|Haiku|Max|Account|Accounts|Session|Sessions|Agent|Agents|Agenten|",
                    r"Chat|Chats|Limit|Limits|Prompt|Prompts|Desktop|CLI|Quota|Kontingent|Skill|Skills|Hook|Hooks|Memory|Md|MD)\b",
                ]
                .concat(),
                false,
            ),
            cloud_abo: rx(r"\bCloud(?:-Ab(?![\wäöüß])|[-\s]Abo\b)", true),
            anthropic_cloud: rx(r"\bAnthropic[-\s]Cloud\b", true),
            cloud_after_peer: rx(&format!(r"\b({peer}\s+(?:und|oder|vs\.?|statt|wie|über)\s+)Cloud\b"), false),
            cloud_before_peer: rx(&format!(r"\bCloud(\s+(?:und|oder|vs\.?|statt|wie)\s+{peer})\b"), false),
            claude_evidence: rx(r"\bClaude(?:Code)?\b", true),
            bare_cloud: rx(r"\bCloud\b", false),
            sentence_gap: rx(r"(?<=[.!?…\n])\s+", false),
            aufs_sport: rx(r"\b(aufs|ins)(\s+)Sport\b", true),
            review_sport: rx(r"\bReview([-\s])Sport\b", true),
            bord_board: rx(r"\b(im|ins|aufs|am|beim|mein|meinem|meinen|das|dem)(\s+)Bord\b", true),
            review_bord: rx(r"\bReview[-\s]Bord\b", true),
            fitness: rx(
                &[
                    r"\b(?:HYROX|Langhantel|Kurs\w*|Trainer\w*|Training\w*|Workout\w*|",
                    r"Übung\w*|Gewicht\w*|Kilo|PT|Kleingruppen\w*|Grundübung\w*|Klimmzug\w*|",
                    r"Fitness|Studio|Beckenboden|Rücken)\b",
                ]
                .concat(),
                true,
            ),
            car: rx(r"\b(?:Auto\w*|Wagen|fahren|fährt|fuhr|Motor\w*|Oldtimer|Mercedes|BMW|Porsche|SUV|Cabrio|Garage)\b", true),
            gif: rx(
                &[
                    r"\b(?:antworten|Antwort\w*|Reaktion\w*|Chat\w*|WhatsApp|Telegram|App|lustig|witzig|Spaß|",
                    r"schicken|senden|Sticker\w*|Emoji\w*)\b",
                ]
                .concat(),
                true,
            ),
            cadillacs: rx(r"\bCadillacs\b", false),
            cadillac: rx(r"\bCadillac\b", false),
            gifts: rx(r"\bGifts\b", false),
        }
    })
}

/// Ergebnis: Text und die Bezeichnungen der Regeln, die den Text verändert haben (je einmal)
pub struct Disambiguated {
    pub text: String,
    pub changed: Vec<String>,
}

/// `screen_terms`: Begriffe vom Bildschirm (steht dort „Claude“, darf ein nacktes „Cloud“ kippen).
pub fn apply(input: &str, screen_terms: &[String]) -> Disambiguated {
    if input.is_empty() {
        return Disambiguated { text: input.to_string(), changed: vec![] };
    }
    let r = rules();
    let mut text = input.to_string();
    let mut rec: Vec<String> = Vec::new();
    use Piece::{Group as G, Lit as L};

    if text.to_lowercase().contains("cloud") {
        let steps: [(&Regex, &[Piece], &str); 5] = [
            (&r.anthropic_cloud, &[L("Anthropic Claude")], "Claude"),
            (&r.cloud_abo, &[L("Claude-Abo")], "Claude-Abo"),
            (&r.cloud_direct_compound, &[L("Claude"), G(1), G(2)], "Claude"),
            (&r.cloud_after_peer, &[G(1), L("Claude")], "Claude"),
            (&r.cloud_before_peer, &[L("Claude"), G(1)], "Claude"),
        ];
        for (re, template, label) in steps {
            text = sub(re, template, &text, Some(&r.cloud_protected), &mut rec, label);
        }
        // nacktes „Cloud“ → „Claude“ nur mit KI-Kontext (Text oder Bildschirm) und nie in einem Infrastruktur-Satz
        let screen_has_claude = screen_terms.iter().any(|t| first(&r.claude_evidence, t));
        if text.contains("Cloud") && (screen_has_claude || first(&r.claude_context, &text)) {
            let gaps: Vec<(usize, usize)> = r.sentence_gap.find_iter(&text).flatten().map(|m| (m.start(), m.end())).collect();
            let mut rebuilt = String::new();
            let mut cursor = 0usize;
            let mut changed = false;
            for idx in 0..=gaps.len() {
                let end = if idx < gaps.len() { gaps[idx].0 } else { text.len() };
                let mut sent = text[cursor..end].to_string();
                if sent.contains("Cloud") && !first(&r.cloud_infra_sentence, &sent) {
                    let new = sub(&r.bare_cloud, &[L("Claude")], &sent, Some(&r.cloud_protected), &mut rec, "Claude");
                    if new != sent {
                        sent = new;
                        changed = true;
                    }
                }
                rebuilt.push_str(&sent);
                if idx < gaps.len() {
                    rebuilt.push_str(&text[gaps[idx].0..gaps[idx].1]);
                    cursor = gaps[idx].1;
                }
            }
            if changed {
                text = rebuilt;
            }
        }
    }
    // 2. „aufs Sport“ / „ins Sport“ ist für „der Sport“ grammatisch unmöglich
    if text.to_lowercase().contains("sport") {
        text = sub(&r.aufs_sport, &[G(1), G(2), L("Board")], &text, None, &mut rec, "Board");
        text = sub(&r.review_sport, &[L("Review-Board")], &text, None, &mut rec, "Review-Board");
    }
    if text.to_lowercase().contains("bord") {
        text = sub(&r.review_bord, &[L("Review-Board")], &text, None, &mut rec, "Review-Board");
        text = sub(&r.bord_board, &[G(1), G(2), L("Board")], &text, None, &mut rec, "Board");
    }
    // 3. Kettlebell statt Cadillac (Fitness-Kontext, kein Auto-Kontext)
    if text.to_lowercase().contains("cadillac") && first(&r.fitness, &text) && !first(&r.car, &text) {
        text = sub(&r.cadillacs, &[L("Kettlebells")], &text, None, &mut rec, "Kettlebells");
        text = sub(&r.cadillac, &[L("Kettlebell")], &text, None, &mut rec, "Kettlebell");
    }
    // 4. GIFs statt Gifts (Chat / Reaktion)
    if text.to_lowercase().contains("gifts") && first(&r.gif, &text) {
        text = sub(&r.gifts, &[L("GIFs")], &text, None, &mut rec, "GIFs");
    }
    Disambiguated { text, changed: rec }
}

pub fn apply_text(text: &str) -> String {
    apply(text, &[]).text
}

// MARK: Bildschirm-Begriffe

/// Höchstzahl Bildschirm-Begriffe je Diktat (die Nachbearbeitung nutzt davon ohnehin nur die ersten 18 neuen)
pub const MAX_SCREEN_TERMS: usize = 200;

/// Kandidaten-Begriffe aus sichtbaren Beschriftungen des aktiven Fensters (UI-Automation-Namen, nie Feldinhalte):
/// markenartige Wörter mit Großbuchstaben im Inneren („GitHub“, „iPhone“, „PDF“), Ziffern-Buchstaben-Mischungen („Q4“
/// bleibt außen vor, „GPT5“ nicht) oder innerem Punkt („Next.js“). Häufigste zuerst, ohne Dubletten, höchstens 200.
pub fn terms_from_screen_text<S: AsRef<str>>(texts: &[S]) -> Vec<String> {
    let mut order: Vec<String> = Vec::new();
    let mut count: std::collections::HashMap<String, (usize, usize)> = std::collections::HashMap::new();
    for t in texts {
        for raw in t.as_ref().split(|c: char| !(is_alnum(c) || c == '.' || c == '-' || c == '_' || c == '+' || c == '#')) {
            let w = raw.trim_matches(|c: char| matches!(c, '.' | '-' | '_'));
            if w.chars().count() < 3 || w.chars().count() > 40 || !brand_like(w) {
                continue;
            }
            let key = w.to_lowercase();
            let n = order.len();
            let e = count.entry(key).or_insert_with(|| (0, n));
            if e.0 == 0 {
                order.push(w.to_string());
            }
            e.0 += 1;
        }
    }
    order.sort_by_key(|w| {
        let (n, first) = count[&w.to_lowercase()];
        (std::cmp::Reverse(n), first)
    });
    order.truncate(MAX_SCREEN_TERMS);
    order
}

fn brand_like(w: &str) -> bool {
    let letters = w.chars().filter(|c| c.is_alphabetic()).count();
    if letters < 2 {
        return false;
    }
    let inner_upper = w.chars().skip(1).any(|c| c.is_uppercase());
    let digit = w.chars().any(|c| c.is_ascii_digit());
    let inner_dot = w.trim_end_matches('.').contains('.');
    inner_upper || (digit && letters >= 2) || inner_dot
}

// MARK: Kontext-Chamäleon

/// Form je Ziel-App (Port von `ContextChameleon.swift`): dieselben Wörter, nur Satzzeichen, Zeilen und gesprochene
/// Form-Befehle ändern sich, nie ein Inhaltswort.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum StyleProfile {
    #[default]
    Standard,
    /// Slack, Teams, WhatsApp …: einzelner Satz ohne Schlusspunkt, „neue Zeile“ wird Umbruch
    Chat,
    /// Outlook, Thunderbird: Anrede auf eigener Zeile
    Mail,
    /// Editoren und IDEs: unverändert
    Code,
    /// Konsole: kein Schlusspunkt
    Terminal,
    /// Obsidian, Notion, OneNote: „erstens … zweitens“ wird Liste, „Überschrift X“ Markdown-Überschrift
    Notes,
}

impl StyleProfile {
    /// Windows-Programmname (`slack.exe`) → Form
    pub fn for_app(exe: &str) -> Self {
        let e = exe.trim().to_ascii_lowercase();
        let e = e.rsplit(['\\', '/']).next().unwrap_or(&e).trim_end_matches(".exe");
        match e {
            "slack" | "teams" | "ms-teams" | "msteams" | "discord" | "whatsapp" | "whatsapp.root" | "telegram" | "signal" | "element" | "mattermost" => Self::Chat,
            "outlook" | "olk" | "thunderbird" | "hxoutlook" | "mailspring" => Self::Mail,
            "windowsterminal" | "wt" | "cmd" | "powershell" | "pwsh" | "conhost" | "wezterm-gui" | "alacritty" | "mintty" | "putty" => Self::Terminal,
            "code" | "cursor" | "devenv" | "idea64" | "rider64" | "pycharm64" | "zed" | "sublime_text" | "notepad++" => Self::Code,
            "obsidian" | "notion" | "onenote" | "logseq" => Self::Notes,
            _ => Self::Standard,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Standard => "standard",
            Self::Chat => "chat",
            Self::Mail => "mail",
            Self::Code => "code",
            Self::Terminal => "terminal",
            Self::Notes => "notes",
        }
    }

    pub fn parse(s: &str) -> Option<Self> {
        Some(match s.trim().to_ascii_lowercase().as_str() {
            "standard" => Self::Standard,
            "chat" => Self::Chat,
            "mail" => Self::Mail,
            "code" => Self::Code,
            "terminal" => Self::Terminal,
            "notes" => Self::Notes,
            _ => return None,
        })
    }
}

/// Text in die Form der Ziel-App bringen
pub fn chameleon(text: &str, p: StyleProfile) -> String {
    if text.is_empty() {
        return String::new();
    }
    match p {
        StyleProfile::Standard | StyleProfile::Code => text.to_string(),
        StyleProfile::Chat => drop_final_period_if_single_sentence(&line_commands(text)),
        StyleProfile::Terminal => drop_final_period_if_single_sentence(text),
        StyleProfile::Mail => mail_layout(&line_commands(text)),
        StyleProfile::Notes => numbered_list(&line_commands(text)),
    }
}

const ABBREVIATIONS: [&str; 15] = ["usw.", "bzw.", "ca.", "etc.", "z.", "b.", "d.", "h.", "ggf.", "inkl.", "evtl.", "vgl.", "nr.", "dr.", "str."];

/// Ein Satz ohne inneres Satzende: Schlusspunkt weg. „…“, „?“, „!“ und Abkürzungen („usw.“) bleiben.
pub fn drop_final_period_if_single_sentence(t: &str) -> String {
    let s = t.trim_matches([' ', '\t']);
    if !s.ends_with('.') || s.ends_with("..") || s.ends_with('…') {
        return t.to_string();
    }
    let body = &s[..s.len() - 1];
    static INNER: OnceLock<Regex> = OnceLock::new();
    let inner = INNER.get_or_init(|| rx(r"[.!?]\s+\p{Lu}", false));
    if first(inner, body) || body.contains('\n') {
        return t.to_string();
    }
    if let Some(last) = body.split(' ').next_back() {
        if ABBREVIATIONS.contains(&format!("{}.", last.to_lowercase()).as_str()) {
            return t.to_string();
        }
    }
    body.to_string()
}

/// „neue Zeile“ → Umbruch, „neuer Absatz“ → Leerzeile; Satzzeichen davor fallen weg, danach groß weiter
pub fn line_commands(t: &str) -> String {
    static R: OnceLock<[Regex; 3]> = OnceLock::new();
    let [any, para, line] = R.get_or_init(|| {
        [
            rx(r"\bneue[rn]?\s+(zeile|absatz)\b", true),
            rx(r"[,;]?\s*\bneue[rn]?\s+absatz\b[.,:;]?\s*", true),
            rx(r"[,;]?\s*\bneue\s+zeile\b[.,:;]?\s*", true),
        ]
    });
    if !first(any, t) {
        return t.to_string();
    }
    let out = para.replace_all(t, "\n\n");
    let out = line.replace_all(&out, "\n");
    let mut res = String::with_capacity(out.len());
    let mut up = false;
    for ch in out.chars() {
        if ch == '\n' {
            up = true;
            res.push(ch);
            continue;
        }
        if up && ch.is_alphabetic() {
            res.extend(ch.to_uppercase());
            up = false;
            continue;
        }
        if !ch.is_whitespace() {
            up = false;
        }
        res.push(ch);
    }
    res.trim().to_string()
}

fn upper_first(s: &str) -> String {
    let mut c = s.chars();
    c.next().map(|f| f.to_uppercase().chain(c).collect()).unwrap_or_default()
}

/// Gesprochene Anrede („Hallo Jana, …“) auf eine eigene Zeile mit Leerzeile danach
pub fn mail_layout(t: &str) -> String {
    static R: OnceLock<Regex> = OnceLock::new();
    let greeting = R.get_or_init(|| {
        rx(r"^((?:hallo|hi|hey|moin|servus|liebe[rs]?|sehr\s+geehrte[rs]?|guten\s+(?:morgen|tag|abend)|dear|hello)\b[^,.!?\n]{0,40}),\s+", true)
    });
    match greeting.captures(t).ok().flatten() {
        Some(c) => {
            let whole = c.get(0).expect("Gruppe 0");
            format!("{},\n\n{}", &c[1], upper_first(&t[whole.end()..]))
        }
        None => t.to_string(),
    }
}

const ORDINALS: [&str; 10] = ["erstens", "zweitens", "drittens", "viertens", "fünftens", "sechstens", "siebtens", "achtens", "neuntens", "zehntens"];

/// „Erstens A, zweitens B“ → nummerierte Liste (ab zwei Punkten), „Überschrift X.“ → „# X“
pub fn numbered_list(t: &str) -> String {
    static H: OnceLock<Regex> = OnceLock::new();
    let heading = H.get_or_init(|| rx(r"^(?:überschrift)[:,]?\s+([^\n.:!?]+)[.:!?]?\s*", true));
    let t = match heading.captures(t).ok().flatten() {
        Some(c) => {
            let rest = t[c.get(0).expect("Gruppe 0").end()..].trim();
            format!("# {}{}", upper_first(&c[1]), if rest.is_empty() { String::new() } else { format!("\n{rest}") })
        }
        None => t.to_string(),
    };
    let mut hits: Vec<(usize, usize)> = Vec::new();
    for word in ORDINALS {
        let from = hits.last().map(|h| h.1).unwrap_or(0);
        let r = rx(&format!(r"\b{word}\b[,:]?\s*"), true);
        match r.find_from_pos(&t, from).ok().flatten() {
            Some(m) => hits.push((m.start(), m.end())),
            None => break,
        }
    }
    if hits.len() < 2 {
        return t;
    }
    let mut items = Vec::new();
    for (i, (_, start)) in hits.iter().enumerate() {
        let end = hits.get(i + 1).map(|h| h.0).unwrap_or(t.len());
        let mut item = t[*start..end].trim_matches(|c: char| c.is_whitespace() || c == ',' || c == ';').to_string();
        if item.ends_with('.') && !item.ends_with("..") {
            item.pop();
        }
        items.push(format!("{}. {}", i + 1, upper_first(&item)));
    }
    let mut intro = t[..hits[0].0].trim().to_string();
    if intro.ends_with([',', ';']) {
        intro.pop();
    }
    let heading_intro = intro.lines().last().is_some_and(|l| l.starts_with('#'));
    if !intro.is_empty() && !heading_intro && !intro.ends_with([':', '.', '!', '?']) {
        intro.push(':');
    }
    format!("{}{}", if intro.is_empty() { String::new() } else { format!("{intro}\n") }, items.join("\n"))
}

#[cfg(test)]
mod chameleon_tests {
    use super::*;

    #[test]
    fn chat_drops_single_final_period_and_honours_line_commands() {
        let p = StyleProfile::for_app(r"C:\Program Files\Slack\slack.exe");
        assert_eq!(p, StyleProfile::Chat);
        assert_eq!(chameleon("Bin gleich da.", p), "Bin gleich da");
        assert_eq!(chameleon("Bin da. Komm rein.", p), "Bin da. Komm rein.");
        assert_eq!(chameleon("Siehe usw.", p), "Siehe usw.");
        assert_eq!(chameleon("Hallo, neue Zeile wie gehts?", p), "Hallo\nWie gehts?");
        assert_eq!(chameleon("Bin gleich da.", StyleProfile::for_app("WINWORD.EXE")), "Bin gleich da.");
    }

    #[test]
    fn mail_and_notes_layouts() {
        assert_eq!(chameleon("Hallo Jana, anbei die Zahlen.", StyleProfile::Mail), "Hallo Jana,\n\nAnbei die Zahlen.");
        assert_eq!(
            chameleon("Einkauf erstens Milch, zweitens Brot.", StyleProfile::Notes),
            "Einkauf:\n1. Milch\n2. Brot"
        );
        assert_eq!(chameleon("Überschrift Wochenplan.", StyleProfile::Notes), "# Wochenplan");
    }

    #[test]
    fn screen_terms_keep_brand_like_words_only() {
        let t = terms_from_screen_text(&["GitHub Pull Requests – mein-projekt", "Datei Bearbeiten Ansicht", "Next.js GitHub iPhone", "GPT5 ok"]);
        assert_eq!(t[0], "GitHub", "häufigster Begriff zuerst: {t:?}");
        assert!(t.contains(&"Next.js".to_string()) && t.contains(&"iPhone".to_string()) && t.contains(&"GPT5".to_string()), "{t:?}");
        assert!(!t.iter().any(|w| w == "Datei" || w == "Bearbeiten" || w == "ok"), "{t:?}");
    }
}

// MARK: Werkzeuge

fn first(r: &Regex, s: &str) -> bool {
    r.is_match(s).unwrap_or(false)
}

fn spans(r: &Regex, s: &str) -> Vec<(usize, usize)> {
    r.find_iter(s).flatten().map(|m| (m.start(), m.end())).collect()
}

/// `_sub_unprotected`: nur außerhalb geschützter Bereiche (`protected_by`, auf dem aktuellen Text) und außerhalb von
/// Pfaden/URLs ersetzen. Die geschützten Bereiche werden nur gesucht, wenn die Regel überhaupt trifft.
fn sub(r: &Regex, template: &[Piece], text: &str, protected_by: Option<&Regex>, rec: &mut Vec<String>, label: &str) -> String {
    let matches: Vec<Captures<'_>> = r.captures_iter(text).flatten().collect();
    if matches.is_empty() {
        return text.to_string();
    }
    let protected = protected_by.map(|p| spans(p, text)).unwrap_or_default();
    let mut out = String::new();
    let mut cursor = 0usize;
    for m in &matches {
        let whole = m.get(0).expect("Gruppe 0");
        let (s, e) = (whole.start(), whole.end());
        let mut replacement = whole.as_str().to_string();
        if !protected.iter().any(|(ps, pe)| s < *pe && e > *ps) && !in_path(text, s, e) {
            replacement = expand(template, m);
            if replacement != whole.as_str() && !rec.iter().any(|x| x == label) {
                rec.push(label.to_string());
            }
        }
        out.push_str(&text[cursor..s]);
        out.push_str(&replacement);
        cursor = e;
    }
    out.push_str(&text[cursor..]);
    out
}

/// Das Swift-Original arbeitet auf UTF-16-Einheiten und sieht Zeichen außerhalb der BMP nicht als Skalar
fn bmp(c: Option<char>) -> Option<char> {
    c.filter(|c| (*c as u32) <= 0xFFFF)
}

/// `_in_path`
pub(crate) fn in_path(text: &str, start: usize, end: usize) -> bool {
    let mut before_it = text[..start].chars().rev();
    let before = bmp(before_it.next());
    if let Some(b) = before {
        if "./\\@_~#$=".contains(b) {
            return true;
        }
    }
    if before == Some('-') {
        let prev2 = bmp(before_it.next());
        if !prev2.map(is_alnum).unwrap_or(false) {
            return true;
        }
    }
    let mut after_it = text[end..].chars();
    let a1 = bmp(after_it.next());
    let a2 = bmp(after_it.next());
    if a1 == Some('.') {
        if let Some(a2) = a2 {
            if is_alnum(a2) {
                return true;
            }
        }
    }
    if let (Some(a1), Some(a2)) = (a1, a2) {
        if "/\\@_".contains(a1) && !is_space(a2) {
            return true;
        }
    }
    false
}
