import Testing
@testable import TellCore

struct ContextResolverTests {
    @Test func evidenceIsCurrentAndIndependentOfGlossary() {
        let terms = ["Claude", "Tim"]
        let extra = (1...18).map { "Tech\($0)" }
        let k = LocalPostprocess.knownTerms(glossary: terms, screen: extra + ["Extra", "CLAUDE", "Claude", " Tim", "tim"])
        #expect(k.known == terms + extra)
        #expect(k.screen == extra + terms)
        let raw = "Frag Cloud."
        #expect(LocalPostprocess.process(raw, terms: terms, screenTerms: ["Claude"]) == "Frag Claude.")
        #expect(LocalPostprocess.process(raw, terms: terms, screenTerms: ["CLAUDE"]) == "Frag Claude.")
        #expect(LocalPostprocess.process(raw, terms: terms, aliases: ["klod": "Claude"]) == raw)
        #expect(LocalPostprocess.process(raw, terms: terms, screenTerms: ["Claudette"]) == raw)
        for text in ["Google Cloud", "In der Cloud", "Point Cloud", "Cloud-Backup", "Cloud und Server", "foo/Cloud.txt"] {
            #expect(LocalPostprocess.process(text, terms: terms, screenTerms: ["Claude"]) == text)
        }
    }

    @Test func screenBreaksFuzzyTieWithoutLoweringThresholds() {
        let terms = ["Maier", "Meyer"]
        #expect(LocalPostprocess.process("Frag Meier", terms: terms) == "Frag Maier")
        #expect(LocalPostprocess.process("Frag Meier", terms: terms, screenTerms: ["Meyer"]) == "Frag Meyer")
        #expect(LocalPostprocess.process("Frag Maier", terms: terms, screenTerms: ["Meyer"]) == "Frag Maier")
    }

    @Test func shortNamesRequireOneCurrentHomophone() {
        for (spoken, name) in [("Timm", "Tim"), ("Thom", "Tom"), ("Maks", "Max"), ("Liah", "Lia"),
                               ("Benn", "Ben"), ("Kay", "Kai"), ("Fynn", "Finn"), ("Luka", "Luca")] {
            let raw = "Frag \(spoken)!"
            #expect(LocalPostprocess.process(raw, terms: [name]) == raw)
            #expect(LocalPostprocess.process(raw, screenTerms: [name]) == "Frag \(name)!")
            #expect(LocalPostprocess.process(raw, terms: [name], screenTerms: [name]) == "Frag \(name)!")
            #expect(LocalPostprocess.process(raw, terms: [spoken], screenTerms: [name]) == raw)
        }
        #expect(LocalPostprocess.process("Frag Tiem", aliases: ["tiem": "Timm"], screenTerms: ["Tim"]) == "Frag Timm")
        #expect(LocalPostprocess.process("Frag Thim", screenTerms: ["Tim", "Timm"]) == "Frag Thim")
        #expect(LocalPostprocess.process("Frag Thim", terms: ["Timm"], screenTerms: ["Tim"]) == "Frag Thim")
        #expect(LocalPostprocess.process("Frag Timm", aliases: ["timm": "Thomas"], screenTerms: ["Tim"]) == "Frag Thomas")
    }

    @Test func shortNamesLeaveOrdinaryWordsAndIdentifiersUntouched() {
        let screen = ["Tim", "Tom", "Max", "Ben", "Lia", "Kai", "Lena", "Finn", "Luis", "Jan"]
        for text in ["Bin im Team, dem Mann beim Tor ist der Ton zu laut.", "Den Tee bitte bis Mai zum See.",
                     "Man mag kein Eis. Ein Teil vom Bett.", "Tipp, Hut, Tisch, Kamm, Geld und Brot.",
                     "timm TIMM @Timm /Timm Timm@example.org Timm.swift Timm-Test --Timm T-I-M-M"] {
            #expect(LocalPostprocess.process(text, screenTerms: screen) == text)
        }
    }
}
