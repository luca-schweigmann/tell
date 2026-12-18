import Foundation
import Testing
@testable import TellCore

/// Eigenständige Prüfungen des Pakets (die Mac-App prüft dieselben Typen zusätzlich im `--selftest`).
@Suite("TellCore Text")
struct CoreTextTests {
    @Test func fillersAndGlossary() {
        #expect(LocalPostprocess.process("Ähm, das ist äh wichtig.") == "Das ist wichtig.")
        #expect(LocalPostprocess.process("wir deployen auf versel", terms: ["Vercel"], aliases: ["versel": "Vercel"]) == "wir deployen auf Vercel")
        #expect(LocalPostprocess.process("500 hm bergauf") == "500 hm bergauf")
    }

    @Test func fillersProtectNamesAndEmailLocalParts() {
        for keep in ["Frau Ehm kommt später.", "Herr Ehm, bitte kurz warten.",
                     "Schreib an hm+tag@example.com", "Schreib an ähm+tag@example.com",
                     "Mail an tag+hm+probe@example.com", "Lokalpart hm+tag ohne At"] {
            #expect(LocalPostprocess.process(keep) == keep, "\(keep)")
        }
        #expect(LocalPostprocess.process("Ähm, das ist wichtig.") == "Das ist wichtig.")
        #expect(LocalPostprocess.process("Öhm, das war knapp.") == "Das war knapp.")
        #expect(LocalPostprocess.process("Das war ähm sehr gut.") == "Das war sehr gut.")
    }

    @Test func contentGuardNumbersAndNegation() {
        #expect(ContentGuard.numbers("1.500 Euro und 20 %") == ["1500", "20"])
        #expect(ContentGuard.guardViolation(raw: "das ist nicht gut", polished: "das ist gut") == "negation")
        #expect(ContentGuard.guardViolation(raw: "wir brauchen 15 Stück", polished: "wir brauchen 50 Stück") == "number")
    }

    /// Live-Hinweis 29.11.: „Let's goooo“ in T3 Code kam als „go“ an, weil T3 Code als Editor (`.code`) galt
    @Test func expressiveVoiceModeT3CodeIsChat() {
        #expect(ModeTable.mode(for: "com.t3tools.t3code") == .code)
        #expect(ExpressiveVoice.mode(.code, bundleID: "com.t3tools.t3code") == .chat)
        #expect(ExpressiveVoice.mode(.code, bundleID: "com.mitchellh.ghostty") == .code)
        #expect(ExpressiveVoice.mode(.code, bundleID: "com.microsoft.VSCode") == .code)
        #expect(ExpressiveVoice.mode(.email, bundleID: "com.t3tools.t3code") == .email)
        #expect(ExpressiveVoice.mode(.code, bundleID: nil) == .code)
    }

    @Test func modes() {
        #expect(ModeTable.mode(for: "com.apple.mail") == .email)
        #expect(ModeTable.mode(for: "com.google.Chrome", domain: "app.slack.com") == .chat)
        #expect(ModeTable.isTerminal("com.mitchellh.ghostty"))
    }

    @Test func wavRoundTrip() throws {
        let samples: [Int16] = [0, 1000, -1000, 32_767, -32_768]
        let data = WavWriter.data(samples: samples)
        let h = try #require(WavWriter.readHeader(data))
        #expect(h.sampleRate == 16_000 && h.channels == 1 && h.dataBytes == 10)
    }
}
