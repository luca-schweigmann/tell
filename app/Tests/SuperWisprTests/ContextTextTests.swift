import XCTest
@testable import SuperWispr

final class ContextTextTests: XCTestCase {
    func testNamesOutrankNoisyScreenAndRespectLimit() {
        var ctx = DictationContext()
        ctx.before = "Hallo Tim, bitte frag Ben."
        ctx.windowTitle = "Lia Sommer — Signal"
        ctx.screenSnippet = (1...40).map { "Proj\($0)X" }.joined(separator: " · ") + "\nVon: Yara Wolf <y@example.org>"
        XCTAssertEqual(ContextText.terms(from: ctx, limit: 3), ["Tim", "Lia", "Yara"])
        let terms = ContextText.terms(from: ctx)
        XCTAssertEqual(terms.count, 18)
        XCTAssertTrue(terms.contains("Ben"))
        XCTAssertTrue(ContextText.terms(from: ctx, limit: 0).isEmpty)
        ctx.secure = true
        XCTAssertTrue(ContextText.terms(from: ctx).isEmpty)
    }

    func testAddressAndCursorEvidence() {
        var ctx = DictationContext()
        ctx.before = "Hallo Max, bitte frag Kai zu Claude und Supabase."
        ctx.after = "Liebe Zoë, schreib Tom."
        ctx.windowTitle = "Telegram – Lia"
        ctx.screenSnippet = "From: Ben <ben@example.org>\nAn: Tim\nHallo Max,"
        let terms = ContextText.terms(from: ctx)
        for word in ["Max", "Kai", "Claude", "Supabase", "Zoë", "Tom", "Lia", "Ben", "Tim"] {
            XCTAssertTrue(terms.contains(word), word)
        }
        XCTAssertEqual(terms.filter { $0 == "Max" }.count, 1)
    }

    func testNoAddressNoiseOrSentenceFragments() {
        var ctx = DictationContext()
        ctx.before = "Heute ist Montag. Hallo Team, danke für die Nachricht. Liebe Grüße. Frag @Tim oder /Max.txt."
        ctx.after = "Hallo Zusammen, guten Morgen."
        ctx.windowTitle = "Posteingang"
        ctx.screenSnippet = "An: Kunden\nVon: Support\nDatei bearbeiten"
        XCTAssertEqual(ContextText.terms(from: ctx), [])
    }

    func testExistingSelftestPriorityAndBound() {
        var ctx = DictationContext()
        ctx.before = "Hallo Alex, schick mir die ACME Cloud Zahlen"
        ctx.windowTitle = "Gmail – Posteingang"
        ctx.screenSnippet = (1...40).map { "Proj\($0)X" }.joined(separator: " · ")
        let terms = ContextText.terms(from: ctx)
        XCTAssertEqual(terms.first, "ACME")
        XCTAssertTrue(terms.contains("ACME Cloud Zahlen"))
        XCTAssertTrue(terms.contains("Alex"))
        XCTAssertEqual(terms.count, 18)
    }
}
