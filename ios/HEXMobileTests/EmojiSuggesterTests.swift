import QuartzCore
import XCTest
@testable import Tell

/// The emoji panel's ranking: the index, context suggestions, search, the strip's emoji for a
/// finished word, your history, and the 60 hand-written sentences behind the README's numbers.
@MainActor
final class EmojiSuggesterTests: XCTestCase {
    private static var libraries: [String: EmojiLibrary] = [:]

    private func library(_ language: String = "en") throws -> EmojiLibrary {
        if let cached = Self.libraries[language] { return cached }
        let loaded = try XCTUnwrap(EmojiLibrary.load(language: language, bundle: Bundle(for: FullKeyboardView.self)))
        Self.libraries[language] = loaded
        return loaded
    }

    func testBundledCacheReusesInstanceAcrossPresentationsAndEvictsOnMemoryWarning() throws {
        EmojiLibrary.evictCached()
        let bundle = Bundle(for: FullKeyboardView.self)
        let first = try XCTUnwrap(EmojiLibrary.bundled(language: "en", bundle: bundle))
        let second = try XCTUnwrap(EmojiLibrary.bundled(language: "en", bundle: bundle))
        XCTAssertTrue(first === second, "presentations in the same language share one EmojiLibrary")
        let fallback = try XCTUnwrap(EmojiLibrary.bundled(language: "fr", bundle: bundle))
        XCTAssertTrue(first === fallback, "languages using the English index share the cached English instance")
        let spanishFallback = try XCTUnwrap(EmojiLibrary.bundled(language: "es", bundle: bundle))
        XCTAssertTrue(first === spanishFallback, "the shipped keyboard supports DE/EN; Spanish falls back to English")
        let german = try XCTUnwrap(EmojiLibrary.bundled(language: "de", bundle: bundle))
        XCTAssertFalse(first === german)
        XCTAssertEqual(german.language, "de")
        EmojiLibrary.evictCached()
        let afterWarning = try XCTUnwrap(EmojiLibrary.bundled(language: "de", bundle: bundle))
        XCTAssertFalse(german === afterWarning, "a memory warning releases the cached library")
    }

    func testSearchTypingGoesToTheQueryNotTheField() {
        let field = FixtureTextTarget(text: "Hi ")
        let routed = EmojiRoutedTarget(document: field)
        var returned = false
        routed.onSearchReturn = { returned = true }
        routed.query = ""
        routed.insertText("ca")
        routed.insertText("t")
        routed.deleteBackward()
        XCTAssertEqual(routed.query, "ca")
        XCTAssertEqual(routed.autocorrectionType, .no)
        routed.insertText("\n")
        XCTAssertTrue(returned)
        XCTAssertEqual(field.documentContextBeforeInput, "Hi ")
        routed.query = nil
        routed.insertText("🍕")
        XCTAssertEqual(field.documentContextBeforeInput, "Hi 🍕")
    }

    /// Paging past every emoji keeps a bounded set of bitmaps, reuses what it has, and leaves
    /// the process about where it started (drawn as text it grew by about 90 MB).
    func testDrawingEveryEmojiStaysWithinTheRenderersLimit() throws {
        let library = try library()
        let renderer = EmojiGlyphRenderer(byteLimit: 1 << 20, rendersPerFont: 32)
        let before = Self.footprint()
        for (index, entry) in library.entries.enumerated() {
            XCTAssertNotNil(renderer.glyph(for: entry.emoji, size: 29, scale: 3), entry.emoji)
            XCTAssertLessThanOrEqual(renderer.cachedBytes, 1 << 20)
            // The panel draws a screen at a time and its run loop drains between them.
            if index % 40 == 39 { RunLoop.current.run(until: Date()) }
        }
        let grown = Self.footprint() - before
        XCTAssertLessThan(grown, 12, "drawing every emoji grew the process by \(grown) MB")
        XCTAssertGreaterThan(renderer.fontsMade, library.entries.count / 32 - 1)
        let last = try XCTUnwrap(library.entries.last?.emoji)
        let renders = renderer.renders
        let first = renderer.glyph(for: last, size: 29, scale: 3)
        XCTAssertTrue(first === renderer.glyph(for: last, size: 29, scale: 3))
        XCTAssertEqual(renderer.renders, renders, "a cached emoji was drawn again")
        renderer.purge()
        XCTAssertEqual(renderer.cachedBytes, 0)
        XCTAssertEqual(renderer.cachedCount, 0)
    }

    private static func footprint() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }

    // MARK: - Quality

    private struct Sentence: Decodable {
        let text: String
        let accept: [String]
    }

    private struct Fixture: Decodable {
        let dev: [Sentence]
        let heldOut: [Sentence]
        let blind: [Sentence]
    }

    private static func plain(_ emoji: String) -> String {
        String(String.UnicodeScalarView(emoji.unicodeScalars.filter {
            $0.value != 0xFE0F && !(0x1F3FB...0x1F3FF).contains($0.value)
        }))
    }

    /// How many sentences get a sensible emoji in the top five, with the words' own emoji
    /// (CLDR and Hex's chat words) and then with Apple's word embedding added. The README
    /// quotes these; the floors catch a ranking that got worse.
    func testSentencesGetASensibleEmojiInTheTopFive() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "emoji-context-sentences", withExtension: "json"))
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
        let library = try library()

        let start = CACurrentMediaTime()
        let semantic = EmojiSemanticIndex(language: "en", vocabulary: library.vocabulary)
        let built = CACurrentMediaTime() - start
        let neighbors: EmojiSuggester.Neighbors? = semantic.map { index in { index.neighbors(of: $0) } }

        func score(_ sentences: [Sentence], _ neighbors: EmojiSuggester.Neighbors?) -> (hits: Int, top1: Int, ms: Double) {
            var hits = 0
            var top1 = 0
            let begin = CACurrentMediaTime()
            for sentence in sentences {
                let context = EmojiContext(before: sentence.text + " ", stopwords: library.stopwords)
                let top = EmojiSuggester.suggestions(context: context, library: library, neighbors: neighbors, limit: 5, fill: false)
                    .map { Self.plain(library.entries[$0].emoji) }
                let accepted = Set(sentence.accept.map(Self.plain))
                if top.contains(where: accepted.contains) { hits += 1 }
                if let first = top.first, accepted.contains(first) { top1 += 1 }
            }
            return (hits, top1, (CACurrentMediaTime() - begin) * 1000 / Double(max(1, sentences.count)))
        }
        let devWords = score(fixture.dev, nil)
        let heldWords = score(fixture.heldOut, nil)
        let blindWords = score(fixture.blind, nil)
        let devSemantic = score(fixture.dev, neighbors)
        let heldSemantic = score(fixture.heldOut, neighbors)
        let blindSemantic = score(fixture.blind, neighbors)
        print("EMOJI_QUALITY words: dev \(devWords.hits)/30 (top-1 \(devWords.top1)), held-out \(heldWords.hits)/30 (top-1 \(heldWords.top1)), blind \(blindWords.hits)/\(fixture.blind.count) (top-1 \(blindWords.top1)), \(String(format: "%.2f", heldWords.ms)) ms a sentence")
        print("EMOJI_QUALITY words + embeddings: dev \(devSemantic.hits)/30 (top-1 \(devSemantic.top1)), held-out \(heldSemantic.hits)/30 (top-1 \(heldSemantic.top1)), blind \(blindSemantic.hits)/\(fixture.blind.count) (top-1 \(blindSemantic.top1)), \(String(format: "%.2f", heldSemantic.ms)) ms a sentence, index built in \(String(format: "%.0f", built * 1000)) ms (\(semantic?.vocabularySize ?? 0) words)")
        XCTAssertGreaterThanOrEqual(devWords.hits, 28)
        XCTAssertGreaterThanOrEqual(heldWords.hits, 27)
        XCTAssertGreaterThanOrEqual(blindWords.hits, 35)
    }
}
