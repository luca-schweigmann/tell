import Foundation

/// Kontext-Disambiguierung für akustische Homophone, die die Erkennung allein am Klang nicht trennen kann
/// („Cloud“/„Claude“, „aufs Sport“/„aufs Board“, „Cadillac“/„Kettlebell“, „Gifts“/„GIFs“).
///
/// Jede Regel repariert entweder eine grammatisch unmögliche Wendung („aufs Sport“) oder braucht Fachkontext plus
/// ausdrückliche Gegenregeln, damit Alltagssätze („in der Cloud“, „Cloud-Modell“, „zum Sport“, „an Bord“,
/// „Cadillac fahren“) nie kippen. Pfade/URLs bleiben unberührt.
public enum ContextDisambiguator {
    private static func rx(_ p: String, _ ci: Bool = false) -> NSRegularExpression {
        try! NSRegularExpression(pattern: p, options: ci ? [.caseInsensitive] : [])
    }

    // 1. Claude / Cloud
    private static let cloudProtected = rx(
        #"(?:\b(?:iCloud|Nextcloud|OwnCloud|SoundCloud|Cloudflare|Schwarz[-\s]?cloud)\b"#
        + #"|\b(?:Google|Point|AWS|Azure|Oracle|IBM|Alibaba|Lidl|Schwarz)\s+Cloud(?:\s+\w+)?"#
        + #"|\bCloud[-\s]?(?:Speicher\w*|Backup\w*|Sync\w*|Server\w*|Dienst\w*|Anbieter\w*|Daten\w*|Lösung\w*|"#
        + #"Modell\w*|LLM\w*|Computing|Hosting|Infrastruktur\w*|Plattform\w*|Storage|Drive|Infra\w*)\b"#
        + #"|\b(?:in\s+(?:der|die)|aus\s+der|über\s+die|auf\s+der|per)\s+Cloud\b)"#, true)
    private static let cloudInfraSentence = rx(
        #"\b(?:iCloud|Google\s+Cloud|AWS|Azure|Cloudflare|Schwarzcloud|Lidl|Backup|Speicher|Server|Hosting)\b"#, true)
    private static let claudeContext = rx(
        #"\b(?:Anthropic|Claude|Opus|Sonnet|Haiku|Codex|Subagent\w*|Prompt\w*|"#
        + #"KI-Agent\w*|Agenten?|Abo|Kontingent|Quota|Limit|Session\w*)\b"#, true)
    private static let cloudDirectCompound = rx(
        #"\bCloud([-\s])(Code|Opus|Sonnet|Haiku|Max|Account|Accounts|Session|Sessions|Agent|Agents|Agenten|"#
        + #"Chat|Chats|Limit|Limits|Prompt|Prompts|Desktop|CLI|Quota|Kontingent|Skill|Skills|Hook|Hooks|Memory|Md|MD)\b"#)
    private static let cloudAbo = rx(#"\bCloud(?:-Ab(?![\wäöüß])|[-\s]Abo\b)"#, true)
    private static let anthropicCloud = rx(#"\bAnthropic[-\s]Cloud\b"#, true)
    private static let peer = #"(?:Codex|Gemini|ChatGPT|OpenAI|Anthropic|Opus|Sonnet|Haiku)"#
    private static let cloudAfterPeer = rx(#"\b("# + peer + #"\s+(?:und|oder|vs\.?|statt|wie|über)\s+)Cloud\b"#)
    private static let cloudBeforePeer = rx(#"\bCloud(\s+(?:und|oder|vs\.?|statt|wie)\s+"# + peer + #")\b"#)
    private static let claudeEvidence = rx(#"\bClaude(?:Code)?\b"#, true)
    private static let bareCloud = rx(#"\bCloud\b"#)
    private static let sentenceGap = rx(#"(?<=[.!?…\n])\s+"#)

    // 2. Board / Sport / Bord
    private static let aufsSport = rx(#"\b(aufs|ins)(\s+)Sport\b"#, true)
    private static let reviewSport = rx(#"\bReview([-\s])Sport\b"#, true)
    private static let bordBoard = rx(#"\b(im|ins|aufs|am|beim|mein|meinem|meinen|das|dem)(\s+)Bord\b"#, true)
    private static let reviewBord = rx(#"\bReview[-\s]Bord\b"#, true)

    // Kontexte
    private static let fitness = rx(
        #"\b(?:HYROX|Langhantel|Kurs\w*|Trainer\w*|Training\w*|Workout\w*|"#
        + #"Übung\w*|Gewicht\w*|Kilo|PT|Kleingruppen\w*|Grundübung\w*|Klimmzug\w*|"#
        + #"Fitness|Studio|Beckenboden|Rücken)\b"#, true)
    private static let car = rx(#"\b(?:Auto\w*|Wagen|fahren|fährt|fuhr|Motor\w*|Oldtimer|Mercedes|BMW|Porsche|SUV|Cabrio|Garage)\b"#, true)
    private static let gif = rx(
        #"\b(?:antworten|Antwort\w*|Reaktion\w*|Chat\w*|WhatsApp|Telegram|App|lustig|witzig|Spaß|"#
        + #"schicken|senden|Sticker\w*|Emoji\w*)\b"#, true)

    private static let cadillacs = rx(#"\bCadillacs\b"#), cadillac = rx(#"\bCadillac\b"#)
    private static let gifts = rx(#"\bGifts\b"#)

    /// `screenTerms`: Begriffe vom Bildschirm (steht dort „Claude“, darf ein nacktes „Cloud“ kippen).
    /// `changed`: Bezeichnungen der Regeln, die den Text verändert haben (je einmal).
    public static func apply(_ input: String, screenTerms: [String] = []) -> (text: String, changed: [String]) {
        guard !input.isEmpty else { return (input, []) }
        var text = input
        var rec: [String] = []
        var lowered = (source: input, low: input.lowercased())
        func low() -> String {
            if lowered.source != text { lowered = (text, text.lowercased()) }
            return lowered.low
        }

        if low().contains("cloud") {
            for (r, t, label) in [(anthropicCloud, "Anthropic Claude", "Claude"),
                                  (cloudAbo, "Claude-Abo", "Claude-Abo"), (cloudDirectCompound, "Claude$1$2", "Claude"),
                                  (cloudAfterPeer, "$1Claude", "Claude"), (cloudBeforePeer, "Claude$1", "Claude")] {
                text = sub(r, t, text, protectedBy: cloudProtected, &rec, label)
            }
            // nacktes „Cloud“ → „Claude“ nur mit KI-Kontext (Text oder Bildschirm) und nie in einem Infrastruktur-Satz
            let screenHasClaude = screenTerms.contains { first(claudeEvidence, $0) }
            if text.contains("Cloud"), screenHasClaude || first(claudeContext, text) {
                let ns = text as NSString
                let gaps = sentenceGap.matches(in: text, range: NSRange(location: 0, length: ns.length)).map(\.range)
                var rebuilt = "", cursor = 0, changed = false
                for idx in 0...gaps.count {
                    let end = idx < gaps.count ? gaps[idx].location : ns.length
                    var sent = ns.substring(with: NSRange(location: cursor, length: end - cursor))
                    if sent.contains("Cloud"), !first(cloudInfraSentence, sent) {
                        let new = sub(bareCloud, "Claude", sent, protectedBy: cloudProtected, &rec, "Claude")
                        if new != sent { sent = new; changed = true }
                    }
                    rebuilt += sent
                    if idx < gaps.count { rebuilt += ns.substring(with: gaps[idx]); cursor = gaps[idx].location + gaps[idx].length }
                }
                if changed { text = rebuilt }
            }
        }
        // 2. „aufs Sport“ / „ins Sport“ ist für „der Sport“ grammatisch unmöglich
        if low().contains("sport") {
            text = sub(aufsSport, "$1$2Board", text, &rec, "Board")
            text = sub(reviewSport, "Review-Board", text, &rec, "Review-Board")
        }
        if low().contains("bord") {
            text = sub(reviewBord, "Review-Board", text, &rec, "Review-Board")
            text = sub(bordBoard, "$1$2Board", text, &rec, "Board")
        }
        // 3. Kettlebell statt Cadillac (Fitness-Kontext, kein Auto-Kontext)
        if low().contains("cadillac"), first(fitness, text), !first(car, text) {
            text = sub(cadillacs, "Kettlebells", text, &rec, "Kettlebells")
            text = sub(cadillac, "Kettlebell", text, &rec, "Kettlebell")
        }
        // 4. GIFs statt Gifts (Chat / Reaktion)
        if low().contains("gifts"), first(gif, text) { text = sub(gifts, "GIFs", text, &rec, "GIFs") }
        return (text, rec)
    }

    public static func apply(_ text: String) -> String { apply(text, screenTerms: []).text }

    // MARK: Werkzeuge

    private static func first(_ r: NSRegularExpression, _ s: String) -> Bool {
        r.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) != nil
    }

    private static func spans(_ r: NSRegularExpression, _ s: String) -> [NSRange] {
        r.matches(in: s, range: NSRange(location: 0, length: (s as NSString).length)).map(\.range)
    }

    private static func sub(_ r: NSRegularExpression, _ template: String, _ text: String, _ rec: inout [String], _ label: String) -> String {
        sub(r, template, text, protectedBy: nil, &rec, label)
    }

    /// `_sub_unprotected`: nur außerhalb geschützter Bereiche (`protectedBy`, auf dem aktuellen Text) und außerhalb von
    /// Pfaden/URLs ersetzen. Die geschützten Bereiche werden nur gesucht, wenn die Regel überhaupt trifft.
    private static func sub(_ r: NSRegularExpression, _ template: String, _ text: String, protectedBy: NSRegularExpression?,
                            _ rec: inout [String], _ label: String) -> String {
        let ns = text as NSString
        let matches = r.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        let protected = protectedBy.map { spans($0, text) } ?? []
        var out = "", cursor = 0
        for m in matches {
            let s = m.range.location, e = m.range.location + m.range.length
            let group = ns.substring(with: m.range)
            var replacement = group
            if !protected.contains(where: { s < $0.location + $0.length && e > $0.location }), !inPath(ns, s, e) {
                replacement = r.replacementString(for: m, in: text, offset: 0, template: template)
                if replacement != group, !rec.contains(label) { rec.append(label) }
            }
            out += ns.substring(with: NSRange(location: cursor, length: s - cursor)) + replacement
            cursor = e
        }
        return out + ns.substring(from: cursor)
    }

    /// `_in_path` auf UTF-16 (alle geprüften Zeichen liegen in der BMP)
    static func inPath(_ ns: NSString, _ start: Int, _ end: Int) -> Bool {
        func ch(_ i: Int) -> Unicode.Scalar? {
            guard i >= 0, i < ns.length else { return nil }
            return Unicode.Scalar(ns.character(at: i))
        }
        let before = start > 0 ? ch(start - 1) : nil
        if let before, "./\\@_~#$=".unicodeScalars.contains(before) { return true }
        if before == "-" {
            let lo = max(0, start - 2), hi = start - 1
            if !(lo < hi && (lo..<hi).allSatisfy { ch($0).map(TextKit.isAlnum) ?? false }) { return true }
        }
        let a1 = ch(end), a2 = ch(end + 1)
        if a1 == ".", let a2, TextKit.isAlnum(a2) { return true }
        if let a1, "/\\@_".unicodeScalars.contains(a1), let a2, !TextKit.isSpace(a2) { return true }
        return false
    }
}
