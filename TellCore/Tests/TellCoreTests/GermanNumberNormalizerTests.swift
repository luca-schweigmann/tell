import Foundation
import Testing
@testable import TellCore

@Suite("GermanNumberNormalizer")
struct GermanNumberNormalizerTests {
    @Test func decimalEuroPadsSingleFractionDigit() {
        #expect(GermanNumberNormalizer.normalize("drei Komma fünf Euro") == "3,50 €")
        #expect(GermanNumberNormalizer.normalize("zwölf Komma neun neun Euro") == "12,99 €")
        #expect(GermanNumberNormalizer.normalize("drei Komma fünf null Euro") == "3,50 €")
    }

    @Test func otherUnitsKeepSpokenFractionDigits() {
        #expect(GermanNumberNormalizer.normalize("zwei Komma fünf Prozent") == "2,5 %")
        #expect(GermanNumberNormalizer.normalize("null Komma fünf Sekunden") == "0,5 Sekunden")
        #expect(GermanNumberNormalizer.normalize("eins Komma fünf Stunden") == "1,5 Stunden")
        #expect(GermanNumberNormalizer.normalize("eins Komma acht Meter") == "1,8 Meter")
    }

    @Test func hundredsSeparateAndJoined() {
        #expect(GermanNumberNormalizer.normalize("zwei hundert Euro") == "200 €")
        #expect(GermanNumberNormalizer.normalize("zweihundert Euro") == "200 €")
        #expect(GermanNumberNormalizer.normalize("einhundertfünfundzwanzig Euro") == "125 €")
        #expect(GermanNumberNormalizer.normalize("hundert Euro") == "100 €")
    }

    @Test func thousandsAndCompositeSpans() {
        #expect(GermanNumberNormalizer.normalize("drei tausend fünfhundert Euro") == "3.500 €")
        #expect(GermanNumberNormalizer.normalize("dreitausendfünfhundert Euro") == "3.500 €")
        #expect(GermanNumberNormalizer.normalize("fünfzehn tausend achthundert achtundzwanzig Euro") == "15.828 €")
        #expect(GermanNumberNormalizer.normalize("fünfzehntausend achthundert vierundzwanzig Euro") == "15.824 €")
        #expect(GermanNumberNormalizer.normalize("fünfzehn tausend achthundert vierundzwanzig Euro") == "15.824 €")
    }

    @Test func onesTensTeensAndCompounds() {
        #expect(GermanNumberNormalizer.normalize("null Euro") == "0 €")
        #expect(GermanNumberNormalizer.normalize("sieben Minuten") == "7 Minuten")
        #expect(GermanNumberNormalizer.normalize("fünfzehn Euro") == "15 €")
        #expect(GermanNumberNormalizer.normalize("dreißig Euro") == "30 €")
        #expect(GermanNumberNormalizer.normalize("dreissig Euro") == "30 €")
        #expect(GermanNumberNormalizer.normalize("einundzwanzig Minuten") == "21 Minuten")
        #expect(GermanNumberNormalizer.normalize("zweiundzwanzig Prozent") == "22 %")
        #expect(GermanNumberNormalizer.normalize("zwei und zwanzig Euro") == "22 €")
    }

    @Test func germanThousandsDotRuleFromFourDigits() {
        #expect(GermanNumberNormalizer.normalize("tausend Euro") == "1.000 €")
        #expect(GermanNumberNormalizer.normalize("zweitausend Euro") == "2.000 €")
        #expect(GermanNumberNormalizer.normalize("fünfzehntausend Euro") == "15.000 €")
        #expect(GermanNumberNormalizer.normalize("zweihunderttausend Euro") == "200.000 €")
        #expect(
            GermanNumberNormalizer.normalize("neunhundertneunundneunzigtausendneunhundertneunundneunzig Euro")
                == "999.999 €"
        )
    }

    @Test func allSupportedUnits() {
        #expect(GermanNumberNormalizer.normalize("zwei Prozent") == "2 %")
        #expect(GermanNumberNormalizer.normalize("zwei Euro") == "2 €")
        #expect(GermanNumberNormalizer.normalize("zwei Cent") == "2 Cent")
        #expect(GermanNumberNormalizer.normalize("zwei Minuten") == "2 Minuten")
        #expect(GermanNumberNormalizer.normalize("zwei Minute") == "2 Minute")
        #expect(GermanNumberNormalizer.normalize("zwei Stunden") == "2 Stunden")
        #expect(GermanNumberNormalizer.normalize("zwei Stunde") == "2 Stunde")
        #expect(GermanNumberNormalizer.normalize("zwei Uhr") == "2 Uhr")
        #expect(GermanNumberNormalizer.normalize("zwei Grad") == "2 Grad")
        #expect(GermanNumberNormalizer.normalize("zwei Meter") == "2 Meter")
        #expect(GermanNumberNormalizer.normalize("zwei Kilometer") == "2 Kilometer")
        #expect(GermanNumberNormalizer.normalize("zwei Kilogramm") == "2 Kilogramm")
        #expect(GermanNumberNormalizer.normalize("zwei Gramm") == "2 Gramm")
        #expect(GermanNumberNormalizer.normalize("zwei Sekunden") == "2 Sekunden")
        #expect(GermanNumberNormalizer.normalize("zwei Sekunde") == "2 Sekunde")
    }

    @Test func leavesNormalSpokenCommaAloneForPunctuationStage() {
        #expect(GermanNumberNormalizer.normalize("Hallo Komma wie geht es dir") == "Hallo Komma wie geht es dir")
        #expect(
            GermanNumberNormalizer.normalize("Hallo Komma wir brauchen zwei Komma fünf Prozent")
                == "Hallo Komma wir brauchen 2,5 %"
        )
        #expect(
            GermanNumberNormalizer.normalize("Hallo Komma drei Komma fünf Euro")
                == "Hallo Komma 3,50 €"
        )
    }

    @Test func leavesFormattedNumbersAndCodesUntouched() {
        let samples = [
            "15.828", "3,50 €", "50 %", "12:30", "B2B", "A8", "3D", "4K",
            "iPhone 13", "8fach", "80er", "15.8undzwanzig",
        ]
        for sample in samples {
            #expect(GermanNumberNormalizer.normalize(sample) == sample, "\(sample)")
        }
        let sentence = "15.828 und 3,50 € und 50 % um 12:30 mit B2B A8 3D 4K iPhone 13 8fach 80er."
        #expect(GermanNumberNormalizer.normalize(sentence) == sentence)
    }

    @Test func articlesAreNotNumbers() {
        #expect(GermanNumberNormalizer.normalize("ein paar Minuten") == "ein paar Minuten")
        #expect(GermanNumberNormalizer.normalize("eine Minute bitte") == "eine Minute bitte")
        #expect(GermanNumberNormalizer.normalize("eine Stunde") == "eine Stunde")
        #expect(GermanNumberNormalizer.normalize("ein Euro") == "1 €")
    }

    @Test func unknownWordBeforeNumberDoesNotCausePartialConversion() {
        #expect(GermanNumberNormalizer.normalize("irgendwas drei Komma fünf Euro") == "irgendwas 3,50 €")
        #expect(GermanNumberNormalizer.normalize("Kontext drei tausend fünfhundert Euro") == "Kontext 3.500 €")
        #expect(GermanNumberNormalizer.normalize("Brot und drei Euro") == "Brot und 3 €")
        #expect(GermanNumberNormalizer.normalize("zwei hundert Euro sind teuer") == "200 € sind teuer")
    }

    @Test func collapsesRepeatedCommasBetweenDigits() {
        #expect(LocalPostprocess.process("3,,50 €") == "3,50 €")
        #expect(LocalPostprocess.stripFillers("3,,50 €") == "3,50 €")
        #expect(GermanNumberNormalizer.normalize("3,,50 €") == "3,50 €")
        #expect(GermanNumberNormalizer.normalize("3,,,50 €") == "3,50 €")
        #expect(LocalPostprocess.process("Warte,, kurz") == "Warte,, kurz")
        #expect(LocalPostprocess.process("Hallo,,, wie geht's") == "Hallo,,, wie geht's")
        #expect(LocalPostprocess.process("…,, weiter") == "…,, weiter")
    }

    @Test func malformedSpansStayCompletelyUnchanged() {
        for text in [
            "zwei Komma Euro",
            "drei Komma Euro",
            "eins Komma zwei Komma drei Euro",
            "drei fünfzig Euro",
            "null hundert Euro",
            "zwei tausend drei hundert vier hundert Euro",
        ] {
            #expect(GermanNumberNormalizer.normalize(text) == text, "\(text)")
        }
    }
}
