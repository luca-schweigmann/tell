import Foundation
import Testing
@testable import TellCore

@Suite("GermanHybridNumberRepair")
struct GermanHybridNumberRepairTests {
    @Test func repairsUnambiguousOnesAndTensHybrids() {
        #expect(LocalPostprocess.process("8undzwanzig") == "28")
        #expect(LocalPostprocess.process("4undzwanzig") == "24")
        #expect(LocalPostprocess.process("3unddreißig") == "33")
        #expect(LocalPostprocess.process("1unddreißig") == "31")
        #expect(LocalPostprocess.process("9undneunzig") == "99")
    }

    @Test func repairsBaseWithFollowingTensUnambiguously() {
        #expect(LocalPostprocess.process("15.800 achtundzwanzig") == "15.828")
        #expect(LocalPostprocess.process("15.800 8undzwanzig") == "15.828")
        #expect(LocalPostprocess.process("15.800 4undzwanzig") == "15.824")
    }

    @Test func repairsMagnitudeHybrids() {
        #expect(LocalPostprocess.process("2hundert") == "200")
        #expect(LocalPostprocess.process("15tausend") == "15.000")
    }

    @Test func leavesAmbiguousHybridWithoutLivePreviewUntouched() {
        #expect(LocalPostprocess.process("mach 15.8undzwanzig") == "mach 15.8undzwanzig")
        #expect(LocalPostprocess.process("15.8hundert") == "15.8hundert")
    }

    @Test func usesCleanLivePreviewNumberForAmbiguousHybrid() {
        let raw = "Wieso können wir nicht aber 15.8undzwanzig machen?"
        #expect(GermanHybridNumberRepair.repair(
            raw,
            livePreview: "Wieso können wir nicht aber 15.824 machen?"
        ) == "Wieso können wir nicht aber 15.824 machen?")
        #expect(GermanHybridNumberRepair.repair(
            raw,
            livePreview: "Wieso können wir nicht aber 15.828 machen?"
        ) == "Wieso können wir nicht aber 15.828 machen?")
        #expect(GermanHybridNumberRepair.repair(
            "Das sind 15.8hundert",
            livePreview: "Das sind 15.800"
        ) == "Das sind 15.800")
    }

    @Test func livePreviewLeavesAddressesUntouched() {
        for text in ["Mail an info@2hundert.de bitte", "Mail an https://2hundert.de bitte"] {
            #expect(GermanHybridNumberRepair.repair(text, livePreview: "Mail an 200 bitte") == text)
        }
        #expect(GermanHybridNumberRepair.repair("Das sind 15.8hundert€", livePreview: "Das sind 15.800") == "Das sind 15.800€")
    }

    @Test func leavesNormalWordsAndNumbersUntouched() {
        let sentence = "8fach, 80er, 2mal, 3D, 4K und 15.824 bleiben."
        #expect(LocalPostprocess.process(sentence) == sentence)
        for token in ["8fach", "80er", "2mal", "3D", "4K", "15.824"] {
            #expect(GermanHybridNumberRepair.repair(token) == token)
        }
    }

    @Test func removesBareUmlautHesitationAtSentenceStart() {
        #expect(LocalPostprocess.process("ä Wieso können wir nicht aber 15.824 machen?")
            == "Wieso können wir nicht aber 15.824 machen?")
        #expect(LocalPostprocess.process("ä, Wieso können wir nicht?") == "Wieso können wir nicht?")
        #expect(LocalPostprocess.process("Das war gut. ä Danach weiter.") == "Das war gut. Danach weiter.")
        #expect(LocalPostprocess.process("ö Das ist komisch.") == "Das ist komisch.")
        #expect(LocalPostprocess.process("Das ist, ä, komisch.") == "Das ist, komisch.")
    }

    @Test func keepsRealUmlautLetterMentions() {
        for text in [
            "Der Buchstabe Ä bleibt.",
            "mit ä und ö",
            "das ä in Käse",
            "Das Ä steht für Änderung.",
            "ein ä und ein ö",
            "dem ä folgt ein ö",
            "a, ä und ö",
        ] {
            #expect(LocalPostprocess.process(text) == text, "\(text)")
            #expect(LocalPostprocess.stripFillers(text) == text, "\(text)")
        }
    }
}
