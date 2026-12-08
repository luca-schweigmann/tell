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
                    r"|\b(?:Google|AWS|Azure|Oracle|IBM|Alibaba|Lidl|Schwarz)\s+Cloud(?:\s+\w+)?",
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
        let screen_has_claude = screen_terms.iter().any(|t| t.to_lowercase().contains("claude"));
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
