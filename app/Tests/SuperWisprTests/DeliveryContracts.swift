@testable import SuperWispr
@preconcurrency import AVFoundation
import Foundation
import TellCore

/// Audio-Wahrheit (D-008), Kontext-Chamäleon, Voice-Snippets (D-007) und Diktat-Rettung (P0 #5).
/// Headless: virtuelle Uhr, Attrappen für Einfügen/Retten, Events nur gebaut, nie gesendet, kein Fenster.
@MainActor
enum DeliveryContracts {
    static func snippetsPipeline(_ report: (String, Bool, String) -> Void) async {
        let samples = [Int16](repeating: 0, count: 16_000)
        let now = Date().timeIntervalSince1970
        let link = Snippet(id: "k", trigger: "Kalender-Link", text: "https://example.com/termin", rev: 1, device: "t", updated: now)
        // mitten im Satz ersetzt, `Wörtlich` kennt die gesprochenen Wörter; die Rücknahme findet den Text am Cursor
        do {
            let r = PipelineContracts.Rig()
            var p = r.pipeline(local: { _, _ in LocalSTT.Output(text: "Hier ist mein Kalender-Link, buch dir was.", ms: 5) })
            p.snippets = [link]
            p.frontApp = { "com.apple.Notes" }
            let out = await p.run(samples: samples, r.req("com.apple.Notes", raw: true))
            let inserted = r.pasted.first ?? ""
            let field = "Notiz: " + inserted
            let at = TextReplacer.rangeOfJustInserted(inserted, value: field, cursor: (field as NSString).length)
            let changed = TextReplacer.rangeOfJustInserted(inserted, value: field + "x", cursor: (field as NSString).length + 1)
            report("Snippets in der Pipeline: mitten im Satz ersetzt, `Wörtlich` = gesprochene Wörter, Rücknahme nur bei unverändertem Feld",
                   inserted == "Hier ist mein https://example.com/termin, buch dir was." && out.snippetHits.count == 1
                   && out.literal == "Hier ist mein Kalender-Link, buch dir was." && at?.location == 7 && changed == nil,
                   "'\(inserted)' literal='\(out.literal ?? "-")'")
        }
        // Text markiert + „Speicher das als Snippet Signatur“: angelegt, nichts eingefügt, nichts umgeschrieben
        do {
            let r = PipelineContracts.Rig()
            var saved: [(String, String)] = []
            var p = r.pipeline(local: { _, _ in LocalSTT.Output(text: "Speicher das als Snippet Signatur", ms: 5) })
            p.saveSnippet = { t, x in saved.append((t, x)); return .added(Snippet(id: "s1", trigger: t, text: x, rev: 1, device: "t", updated: 0)) }
            var ctx = DictationContext(bundleID: "com.apple.mail"); ctx.selectedText = "Viele Grüße\nAlex"
            let out = await p.run(samples: samples, r.req("com.apple.mail", ctx: ctx, rewrite: true))
            report("Snippets per Stimme: markierter Text + „Speicher das als Snippet Signatur“ → angelegt, Auswahl unverändert",
                   out.kind == .snippetSaved(trigger: "Signatur", id: "s1") && saved.first?.0 == "Signatur"
                   && saved.first?.1 == "Viele Grüße\nAlex" && r.pasted.isEmpty && r.history.count() == 0,
                   "\(out.kind) verlauf=\(r.history.count())")
        }
        // Passwortfeld: Snippets werden nie expandiert (und nichts eingefügt)
        do {
            let r = PipelineContracts.Rig()
            var rescued: [String] = []
            var p = r.pipeline(local: { _, _ in LocalSTT.Output(text: "Kalender-Link", ms: 5) })
            p.snippets = [link]
            p.rescue = { t, _, _ in rescued.append(t) }
            var ctx = DictationContext(bundleID: "x"); ctx.secure = true
            _ = await p.run(samples: samples, r.req(ctx: ctx, raw: true))
            report("Snippets: im Passwortfeld nie ersetzt", rescued == ["Kalender-Link"] && r.pasted.isEmpty, "\(rescued)")
        }
    }

    // MARK: Diktat-Rettung

    static func rescue(_ report: (String, Bool, String) -> Void) async {
        let samples = [Int16](repeating: 0, count: 16_000)
        let ane: DictationPipeline.LocalTranscribe = { _, _ in LocalSTT.Output(text: "Das ist mein langes Diktat.", ms: 5) }
        final class Sink { var rescued: [(String, Bool, RescueReason)] = []; var clipboard: [String] = [] }
        func rig() -> (PipelineContracts.Rig, DictationPipeline, Sink) {
            let r = PipelineContracts.Rig(), sink = Sink()
            var p = r.pipeline(local: ane)
            p.rescue = { t, priv, why in sink.rescued.append((t, priv, why)) }
            p.copyOnly = { sink.clipboard.append($0) }
            p.copyPrivately = { sink.clipboard.append($0) }
            p.pastePrivately = { t in r.pasted.append(t); return r.pasteResult }
            return (r, p, sink)
        }

        // 1) Puffer: genau einmal, privat verfällt nach 10 min, leer zählt nicht
        let buf = RescueBuffer()
        let t0 = Date()
        buf.keep("geheim", isPrivate: true, reason: .secureField, now: t0)
        let fresh = buf.current(now: t0.addingTimeInterval(599))?.text
        let expired = buf.current(now: t0.addingTimeInterval(601))
        buf.keep("normal", isPrivate: false, reason: .appSwitched, now: t0)
        let old = buf.current(now: t0.addingTimeInterval(86_400))?.text
        let once = buf.take()?.text, twice = buf.take()
        buf.keep("   ", isPrivate: false, reason: .notDelivered)
        report("Rettungs-Puffer: genau einmal einfügbar, privat nach 10 min weg, normal bleibt, Leeres zählt nicht",
               fresh == "geheim" && expired == nil && old == "normal" && once == "normal" && twice == nil && buf.current() == nil, "")

        // 2) Passwortfeld: gerettet, NIE in der System-Zwischenablage, kein Einfügen, kein Return, nichts gespeichert
        do {
            let (r, p, sink) = rig()
            var ctx = DictationContext(bundleID: "com.apple.Safari"); ctx.secure = true
            let out = await p.run(samples: samples, r.req("com.apple.Safari", ctx: ctx, raw: true, enter: true))
            report("Rettung: Passwortfeld → Rettungs-Puffer (privat), nie Zwischenablage, kein Einfügen, kein Return, 0 Einträge",
                   out.kind == .rescued(.secureField) && sink.rescued.count == 1 && sink.rescued[0].1 && sink.clipboard.isEmpty
                   && r.pasted.isEmpty && r.enters == 0 && r.store.all().isEmpty && !r.audioKept,
                   "\(out.kind) clip=\(sink.clipboard.count)")
        }
        // 3) Inkognito + Secure Input erst beim Einfügen: ebenso nie Zwischenablage
        do {
            let (r, p0, sink) = rig()
            var p = p0; p.secureNow = { true }
            var q = r.req("com.apple.Notes", raw: true); q.incognito = true
            let out = await p.run(samples: samples, q)
            report("Rettung: Inkognito + Secure Input beim Einfügen → Puffer, nie Zwischenablage",
                   out.kind == .rescued(.secureField) && sink.clipboard.isEmpty && sink.rescued.first?.1 == true && r.pasted.isEmpty, "\(out.kind)")
        }
        // 4) nach dem Loslassen App gewechselt: nicht ins falsche Ziel, kein Return, Text im Verlauf + Puffer
        do {
            let (r, p0, sink) = rig()
            var p = p0; p.frontApp = { "com.apple.Safari" }
            var q = r.req("com.apple.Notes", raw: true, enter: true); q.appAtKeyUp = "com.apple.Notes"
            let out = await p.run(samples: samples, q)
            // während des Sprechens gewechselt (beim Loslassen schon vorne): wie bisher dort einfügen
            let (r2, p2a, _) = rig()
            var p2 = p2a; p2.frontApp = { "com.apple.Safari" }
            var q2 = r2.req("com.apple.Notes", raw: true); q2.appAtKeyUp = "com.apple.Safari"
            let out2 = await p2.run(samples: samples, q2)
            report("Rettung: App nach dem Loslassen gewechselt → gerettet (kein falsches Ziel, kein Return); beim Sprechen gewechselt → eingefügt",
                   out.kind == .rescued(.appSwitched) && r.pasted.isEmpty && r.enters == 0 && sink.rescued.first?.0 == "Das ist mein langes Diktat."
                   && r.store.last()?.status == "rescued" && out2.kind == .pasted(.pasted) && r2.pasted.count == 1,
                   "\(out.kind) / \(out2.kind)")
        }
        // 5) ⌘V nachweislich ohne Wirkung: gerettet, kein zweiter Versuch, kein Return
        do {
            let (r, p, sink) = rig()
            r.pasteResult = .notDelivered
            let out = await p.run(samples: samples, r.req("com.apple.Notes", raw: true, enter: true))
            report("Rettung: Einfügen kam nicht an → genau ein Versuch, gerettet, kein Return",
                   out.kind == .rescued(.notDelivered) && r.pasted.count == 1 && r.enters == 0 && sink.rescued.count == 1, "\(out.kind)")
        }
        // 6) Rücknahme/Markieren: Bereich exakt links vom Cursor (UTF-16, Umlaute/Emoji), Anhängsel, ⇧←-Events nur gebaut
        let value = "Grüße 👋 an Jörg. Bin da"
        let r1 = TextReplacer.rangeOfJustInserted("Bin da", value: value, cursor: (value as NSString).length)
        let r2 = TextReplacer.rangeOfJustInserted("👋 an Jörg", value: "Grüße 👋 an Jörg", cursor: ("Grüße 👋 an Jörg" as NSString).length)
        let ev = TextReplacer.shiftLeftEvents(count: 3)
        report("Rücknahme & Markierung (D-007): Text links vom Cursor exakt gefunden, Anhängsel erkannt, ⇧← als eigene Events",
               r1 == NSRange(location: (value as NSString).length - 6, length: 6) && r2?.length == ("👋 an Jörg" as NSString).length
               && TextReplacer.appendOnly(from: "Bin da", to: "Bin da.") == "." && TextReplacer.appendOnly(from: "a", to: "b") == nil
               && ev.count == 6 && ev.allSatisfy { Paster.isOwn($0) && $0.flags.contains(.maskShift) },
               "\(String(describing: r1)) \(String(describing: r2)) events=\(ev.count)")
    }

    // MARK: Passwortfeld-Fokus-Guard (Live-Bug 02.12.: inaktives Browser-Fenster blockiert nicht mehr)

    static func secureFocusGuard(_ report: (String, Bool, String) -> Void) {
        let chrome = "com.google.Chrome"
        let safari = "com.apple.Safari"
        let t3 = "com.t3tools.t3code"
        let terminal = "com.apple.Terminal"
        let secAgent = "com.apple.SecurityAgent"

        // 1) Echtes AXSecureTextField blockiert immer (auch ohne Secure Event Input)
        let axDirect = ContextCapture.evaluateSecure(
            focusedRole: "AXTextField", focusedSubrole: "AXSecureTextField",
            secureInputEnabled: false, secureInputOwnerPID: nil, frontPID: 100, frontBundleID: chrome
        ) && ContextCapture.evaluateSecure(
            focusedRole: "AXSecureTextField", focusedSubrole: nil,
            secureInputEnabled: false, secureInputOwnerPID: nil, frontPID: 100, frontBundleID: t3
        )
        report("Passwortfeld-Guard: echtes AXSecureTextField blockiert immer", axDirect, "")

        // 2) Lucas Live-Bug: Twilio-Login im Browser links hält globales Secure Input (PID 200), Cursor ist rechts in T3 Code (PID 100)
        let crossAppAllowed = !ContextCapture.evaluateSecure(
            focusedRole: "AXTextArea", focusedSubrole: nil,
            secureInputEnabled: true, secureInputOwnerPID: 200, secureInputOwnerBundleID: chrome,
            frontPID: 100, frontBundleID: t3
        ) && !ContextCapture.evaluateSecure(
            focusedRole: nil, focusedSubrole: nil,
            secureInputEnabled: true, secureInputOwnerPID: 200, secureInputOwnerBundleID: safari,
            frontPID: 100, frontBundleID: t3
        )
        report("Passwortfeld-Guard: fremdes Fenster mit offenem Passwortfeld blockiert andere App nicht", crossAppAllowed, "")

        // 3) Zwei Fenster desselben Browsers (PID 100): Twilio links, normales Eingabefeld rechts → erlaubt; Passwortfeld/nil/AXWebArea → blockiert
        let sameBrowser = !ContextCapture.evaluateSecure(
            focusedRole: "AXTextArea", focusedSubrole: nil,
            secureInputEnabled: true, secureInputOwnerPID: 100, secureInputOwnerBundleID: chrome,
            frontPID: 100, frontBundleID: chrome
        ) && !ContextCapture.evaluateSecure(
            focusedRole: "AXTextField", focusedSubrole: nil,
            secureInputEnabled: true, secureInputOwnerPID: 100, secureInputOwnerBundleID: safari,
            frontPID: 100, frontBundleID: safari
        ) && ContextCapture.evaluateSecure(
            focusedRole: "AXTextField", focusedSubrole: "AXSecureTextField",
            secureInputEnabled: true, secureInputOwnerPID: 100, secureInputOwnerBundleID: chrome,
            frontPID: 100, frontBundleID: chrome
        ) && ContextCapture.evaluateSecure(
            focusedRole: nil, focusedSubrole: nil,
            secureInputEnabled: true, secureInputOwnerPID: 100, secureInputOwnerBundleID: chrome,
            frontPID: 100, frontBundleID: chrome
        ) && ContextCapture.evaluateSecure(
            focusedRole: "AXWebArea", focusedSubrole: nil,
            secureInputEnabled: true, secureInputOwnerPID: 100, secureInputOwnerBundleID: chrome,
            frontPID: 100, frontBundleID: chrome
        )
        report("Passwortfeld-Guard: gleicher Browser → normales Textfeld frei, Passwortfeld/ohne AX fail-closed", sameBrowser, "")

        // 4) Fail-Closed-Schutz: Terminal sudo-Prompt, macOS SecurityAgent-Modal, unbekannter Besitzer → immer blockiert
        let failClosed = ContextCapture.evaluateSecure(
            focusedRole: "AXTextArea", focusedSubrole: nil,
            secureInputEnabled: true, secureInputOwnerPID: 100, secureInputOwnerBundleID: terminal,
            frontPID: 100, frontBundleID: terminal
        ) && ContextCapture.evaluateSecure(
            focusedRole: "AXTextArea", focusedSubrole: nil,
            secureInputEnabled: true, secureInputOwnerPID: 200, secureInputOwnerBundleID: secAgent,
            frontPID: 100, frontBundleID: t3
        ) && ContextCapture.evaluateSecure(
            focusedRole: "AXTextArea", focusedSubrole: nil,
            secureInputEnabled: true, secureInputOwnerPID: nil, secureInputOwnerBundleID: nil,
            frontPID: 100, frontBundleID: t3
        )
        report("Passwortfeld-Guard: Terminal sudo, SecurityAgent-Dialog & unbekannter Besitzer bleiben gesperrt", failClosed, "")
    }
}
