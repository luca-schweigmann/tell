import Foundation
import XCTest
@testable import Tell

/// Emoji shortcodes (Settings › Labs): the ":name" before the cursor, the emoji the
/// bundled index names, the closing ":" of an exact name, and the cases that must not fire.
@MainActor
final class EmojiShortcodeTests: XCTestCase {
    private static var libraries: [String: EmojiLibrary] = [:]

    private func library(_ language: String = "en") throws -> EmojiLibrary {
        if let cached = Self.libraries[language] { return cached }
        let loaded = try XCTUnwrap(EmojiLibrary.load(language: language, bundle: Bundle(for: FullKeyboardView.self)))
        Self.libraries[language] = loaded
        return loaded
    }

    private func matches(_ text: String?, enabled: Bool = true, limit: Int = 3) throws -> [String] {
        let library = try library()
        return EmojiShortcode.matches(before: text, enabled: enabled, library: library, usage: [:], limit: limit)
            .map { library.entries[$0].emoji }
    }

    func testChatEmoticonShapesAreNotTokens() throws {
        let library = try library()
        for text in [":-D", ":-p", ":+1", ":-1"] {
            XCTAssertNil(EmojiShortcode.token(before: text), text)
            XCTAssertNil(EmojiShortcode.completion(before: text, library: library), text)
            XCTAssertEqual(try matches(text), [], text)
        }
    }

    func testColonInsideAWordIsNotAToken() throws {
        XCTAssertNil(EmojiShortcode.token(before: "abc:pizza"))
        XCTAssertEqual(try matches("abc:pizza"), [])
        XCTAssertEqual(try matches("abc:p"), [])
    }

    func testCompletionIsExactEvenWhenPrefixMatchesExist() throws {
        let library = try library()
        let completion = try XCTUnwrap(EmojiShortcode.completion(before: ":thumbs", library: library))
        XCTAssertEqual(library.entries[completion.entry].emoji, "👍")
    }

    // MARK: - The keyboard's own path

    func testTheClosingColonTakesTheTokenBackAndTypesTheEmoji() throws {
        let target = FixtureTextTarget()
        target.insertText(":pizza")
        let engine = FullKeyboardEngine(target: target)
        let library = try library()
        engine.emojiShortcode = { before in
            guard let completion = EmojiShortcode.completion(before: before, library: library) else { return nil }
            return EmojiShortcode.Replacement(
                token: completion.token.text,
                emoji: library.entries[completion.entry].emoji
            )
        }
        XCTAssertTrue(engine.typeEmojiShortcode(":"))
        XCTAssertEqual(target.text, "🍕")

        target.insertText(" :piz")
        XCTAssertFalse(engine.typeEmojiShortcode(":"), "a prefix is not a name typed in full")
        XCTAssertEqual(target.text, "🍕 :piz")
    }
}
