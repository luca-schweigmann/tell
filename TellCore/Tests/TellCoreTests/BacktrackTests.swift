import Testing
@testable import TellCore

struct BacktrackTests {
    private func process(_ s: String, terms: [String] = []) -> String {
        LocalPostprocess.$backtrackEnabled.withValue(true) { LocalPostprocess.process(s, terms: terms) }
    }

    @Test func weekdays() {
        #expect(process("Donnerstag, nee Freitag") == "Freitag")
        #expect(process("Termin am Dienstag, ähm nein, lieber Mittwoch um 13:15.") == "Termin am Mittwoch um 13:15.")
        #expect(process("Wir kommen am Montag, nee am Dienstag.") == "Wir kommen am Dienstag.")
        #expect(process("Den Release Montag – sorry, Freitag deployen.") == "Den Release Freitag deployen.")
        #expect(process("Donnerstag, nee Freitag. Ja, das passt!") == "Freitag. Ja, das passt!")
    }

    @Test func repeatedStart() {
        #expect(process("Mach das, ähm nein, mach lieber einen Test.") == "Mach lieber einen Test.")
        #expect(process("Mach, ähm nein, mach lieber einen Test.") == "Mach lieber einen Test.")
        #expect(process("Fertig. Ich möchte, nee, ich möchte morgen starten.") == "Fertig. Ich möchte morgen starten.")
        #expect(process("Check, sorry, check bitte den Build.") == "Check bitte den Build.")
    }

    @Test func noFreeDeletion() {
        for raw in ["Frau Donnerstag, nee Freitag", "Nicht am Donnerstag, nee Freitag", "Am 17. Donnerstag, nee Freitag", "Nicht Donnerstag, nee Freitag", "Kein Donnerstag, nee Freitag",
                    "12, nein 13", "Schick Jo 17 Euro, nein, schick Li 18 Euro.",
                    "Mach das nicht, nein, mach lieber nichts.", "Mach das, nein, mach es nicht.",
                    "Kommst du? Nein, morgen.", "Das geht nie. Nein, das geht jetzt.",
                    "Donnerstag, nee Freitag, nein Montag", "pfad/Donnerstag, nee Freitag.txt",
                    "Donnerstag, nee Freitagabend", "Montag, nein\nDienstag", "Mach, nein, mach",
                    "Montag nein, Dienstag ja.", "Am Montag nein, am Dienstag ja",
                    "Freitag sorry, Samstag schon", "Donnerstag nein, Freitag passt.",
                    "Montag nein, Dienstag doch.", "Am Montag nein, am Dienstag okay.",
                    "Montag nein, Dienstag gut.", "Montag nein, Dienstag klar.",
                    "Montag nein, Dienstag eventuell.", "Montag nein, Dienstag – ja.",
                    "Montag nein, Dienstag\nja", "Montag nein, Dienstag\u{00A0}ja",
                    "Montag nein Dienstag ja", "Montag, nein, Dienstag ja."] {
            #expect(process(raw) == raw)
        }
        #expect(process("Donnerstag, nee Freitag", terms: ["Team Donnerstag"]) == "Donnerstag, nee Freitag")
        #expect(LocalPostprocess.$backtrackEnabled.withValue(false) {
            LocalPostprocess.process("Donnerstag, nee Freitag")
        } == "Donnerstag, nee Freitag")
    }

    @Test func longDictationKeepsBothEnds() {
        let head = String(repeating: "Der Build 43 geht nicht an Jo.\n", count: 500)
        let tail = String(repeating: "Li darf 17 Euro nie vergessen.\n", count: 500) + "Ende."
        #expect(process(head + "Donnerstag, nee Freitag.\n" + tail) == head + "Freitag.\n" + tail)
    }
}

extension BacktrackTests {
    @Test func typedCorrections() {
        for (raw, expected) in [
            ("Wir starten um 14 Uhr, nee 15 Uhr.", "Wir starten um 15 Uhr."),
            ("Um 09:30 Uhr – sorry, 10:15 Uhr bitte.", "Um 10:15 Uhr bitte."),
            ("drei, sorry vier", "vier"), ("Drei, sorry vier Plätze.", "Vier Plätze."),
            ("Buche 12, nee 13 Plätze.", "Buche 13 Plätze."),
            ("Schick das an Max, nee an Tim.", "Schick das an Tim."),
            ("An Max, nee an Tim.", "An Tim."),
            ("Schreib in Slack, sorry in Mail.", "Schreib in Mail."),
            ("Nicht jetzt. Um 14 Uhr, nee 15 Uhr. Ja, passt.", "Nicht jetzt. Um 15 Uhr. Ja, passt.")
        ] {
            #expect(process(raw) == expected)
            #expect(ContentGuard.guardViolation(raw: raw, polished: expected) == nil)
        }
    }

    @Test func typedCorrectionsProtectContent() {
        for raw in [
            "um 14 Uhr nein, 15 Uhr ja.", "um 14 Uhr, nee 15 Uhr – ja.", "um 14 Uhr, nee 15 Uhr passt.",
            "Nicht um 14 Uhr, nee 15 Uhr.", "um 14 Uhr, nee 15 Uhr doch nicht.", "drei, sorry vier aber nicht fünf",
            "drei sorry, vier", "drei, sorry vier, nee fünf", "drei, sorry\nvier", "drei, sorry vier Uhr",
            "um 14 Uhr, nee 25 Uhr", "um 14 Uhr, nee 15", "um 14, nee 15 Uhr", "12, nein 13",
            "3, sorry 4 Euro", "3, sorry 4,50", "v1.3, nee 4", "drei, sorry Tim", "an Max, nee in Mail",
            "an Max, nee an Montag", "in Slack, sorry in Tim", "an Max, nee an Tim ja", "an Max, nee an Tim\nschon",
            "an Max, nee an Tim.txt", "Nicht an Max, nee an Tim", "in Slack, sorry in Mail oder anderswo."
        ] {
            #expect(process(raw) == raw)
        }
        #expect(process("an Max, nee an Tim", terms: ["Team Max"]) == "an Max, nee an Tim")
        #expect(process("14 Uhr, nee 15 Uhr", terms: ["Projekt14"]) == "15 Uhr")
        #expect(process("14 Uhr, nee 15 Uhr", terms: ["14"]) == "14 Uhr, nee 15 Uhr")
        #expect(LocalPostprocess.$backtrackEnabled.withValue(false) {
            LocalPostprocess.process("an Max, nee an Tim")
        } == "an Max, nee an Tim")
    }
}
