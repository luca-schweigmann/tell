import os
import UIKit
import XCTest
@testable import Tell

/// Record typing logs: line format, day files, the skip rule, and a real full keyboard
/// typing through the logger.
@MainActor
final class TypingLogTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TypingLogTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private static var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    /// 2026-11-19 12:00:00 UTC.
    private static let noon: TimeInterval = 1_795_089_600

    private func event(_ type: String, at seconds: TimeInterval, seq: Int = 1, fields: [TypingLogField] = [], detail: TypingLogEvent.Detail? = nil) -> TypingLogEvent {
        TypingLogEvent(type: type, wallMS: Int64(seconds * 1000), monoMS: 5_000.25, session: "s1", seq: seq, fields: fields, detail: detail)
    }

    private func lines(_ url: URL) throws -> [[String: Any]] {
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(text.isEmpty || text.hasSuffix("\n"), "every line ends in a newline")
        return try text.split(separator: "\n").map { line in
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], String(line))
        }
    }

    func testStringsAreEscapedAndNumbersNeverUseExponents() throws {
        let tricky = "a \"quote\" \\ back\nslash\ttab\u{1} é 👍🏽"
        let line = TypingLogEncoder.line(event("edit", at: Self.noon, fields: [
            TypingLogField("inserted", .string(tricky)),
            TypingLogField("tiny", .number(0.0004, places: 3)),
            TypingLogField("small", .number(-0.05, places: 3)),
            TypingLogField("nan", .number(.nan, places: 2)),
            TypingLogField("nested", .object([TypingLogField("list", .strings(["x", "y"]))])),
        ]))
        XCTAssertFalse(line.dropLast().contains("\n"), "one physical line")
        XCTAssertTrue(line.contains(#""tiny":0,"small":-0.05,"nan":null"#), line)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        XCTAssertEqual(object["inserted"] as? String, tricky)
        XCTAssertEqual((object["nested"] as? [String: Any])?["list"] as? [String], ["x", "y"])
    }

    func testADayStopsAtItsCapWithOneCapLineEvenAcrossProcesses() throws {
        let cap = 4096
        let padding = TypingLogField("pad", .string(String(repeating: "x", count: 200)))
        let store = TypingLogStore(directory: directory, cap: cap, calendar: Self.utc)
        store.append((1...40).map { event("edit", at: Self.noon + Double($0), seq: $0, fields: [padding]) })
        store.waitUntilWritten()

        let url = try XCTUnwrap(TypingLogStore.days(in: directory).first).url
        var parsed = try lines(url)
        XCTAssertEqual(parsed.last?["type"] as? String, "cap_reached")
        XCTAssertEqual(parsed.filter { $0["type"] as? String == "cap_reached" }.count, 1)
        let firstDropped = try XCTUnwrap(parsed.last?["seq"] as? Int)
        XCTAssertEqual(firstDropped, parsed.count, "seq names the first event not written")
        var size = try XCTUnwrap(try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int)
        XCTAssertLessThanOrEqual(size, cap)

        // Another process (a new keyboard) opening the capped file writes nothing more.
        let later = TypingLogStore(directory: directory, cap: cap, calendar: Self.utc)
        later.append([event("edit", at: Self.noon + 100, seq: 1, fields: [TypingLogField("tiny", .int(1))])])
        later.waitUntilWritten()
        parsed = try lines(url)
        XCTAssertEqual(parsed.last?["type"] as? String, "cap_reached")
        size = try XCTUnwrap(try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int)
        XCTAssertLessThanOrEqual(size, cap)

        // The next day starts again.
        later.append([event("edit", at: Self.noon + 86_400, seq: 2)])
        later.waitUntilWritten()
        XCTAssertEqual(TypingLogStore.days(in: directory).count, 2)
    }

    func testPruneKeepsTodayAndThirteenDaysBefore() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let names = ["2026-11-19", "2026-11-06", "2026-11-05", "2026-10-01"].map { "\($0).ndjson" } + ["notes.txt", "2026-1-1.ndjson"]
        for name in names {
            FileManager.default.createFile(atPath: directory.appendingPathComponent(name).path, contents: Data("{}\n".utf8))
        }
        TypingLogStore.prune(in: directory, now: Date(timeIntervalSince1970: Self.noon), calendar: Self.utc)
        let left = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        XCTAssertEqual(left, ["2026-1-1.ndjson", "2026-11-06.ndjson", "2026-11-19.ndjson", "notes.txt"])
    }

    // MARK: - What is never logged

    func testPasswordCodeAndCardFieldsAreSkippedEverythingElseIsLogged() {
        for type in [UITextContentType.password, .newPassword, .oneTimeCode, .creditCardNumber, .creditCardSecurityCode, .creditCardExpiration,
                     .username, .emailAddress, .URL, .telephoneNumber] {
            XCTAssertEqual(TypingLogPrivacy.skipReason(isSecure: false, textContentType: type), "textContentType:\(type.rawValue)")
        }
        XCTAssertEqual(TypingLogPrivacy.skipReason(isSecure: true, textContentType: nil), "secureTextEntry")
        for type in [nil, UITextContentType.name, .fullStreetAddress] {
            XCTAssertNil(TypingLogPrivacy.skipReason(isSecure: false, textContentType: type), "\(String(describing: type))")
        }
        var noAutocorrect = TypingLogTraits()
        noAutocorrect.autocorrection = "no"
        XCTAssertNil(noAutocorrect.skipReason, "fields with autocorrection off are still logged")
        XCTAssertNil(TypingLogger.sharedIfEnabled(settings: TypingLogSettings(defaults: nil)), "no logger while the experiment is off")
    }

    func testTypingLogsTurnOffOnceAndKeepWhatTheyRecorded() throws {
        let name = "TypingLogMigration-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let store = TypingLogStore(directory: directory)
        let logger = TypingLogger(store: store)
        logger.contextSource = { TypingLogContext(before: "", after: "", hasText: false) }
        logger.beginSession(Self.info(TypingLogTraits()))
        logger.endSession(reason: "disappear")
        store.waitUntilWritten()
        let recorded = TypingLogStore.days(in: directory).count
        XCTAssertGreaterThan(recorded, 0)

        let settings = TypingLogSettings(defaults: defaults)
        settings.isEnabled = true
        settings.turnOffOnce()
        XCTAssertFalse(settings.isEnabled, "the migration turns it off")
        XCTAssertEqual(TypingLogStore.days(in: directory).count, recorded, "the logs already recorded stay")
        settings.isEnabled = true
        settings.turnOffOnce()
        XCTAssertTrue(settings.isEnabled, "turned back on after the migration, it stays on")

        let neverOn = TypingLogSettings(defaults: nil)
        neverOn.turnOffOnce()
        XCTAssertFalse(neverOn.isEnabled)
    }

    func testASkippedFieldWritesOneLineAndNothingElse() throws {
        let store = TypingLogStore(directory: directory)
        let logger = TypingLogger(store: store)
        logger.contextSource = { TypingLogContext(before: "hunter", after: "", hasText: true) }
        var traits = TypingLogTraits()
        traits.textContentType = UITextContentType.password.rawValue
        logger.beginSession(Self.info(traits))
        XCTAssertFalse(logger.isRecording)
        logger.edit("insert", [TypingLogField("inserted", .string("2"))])
        logger.context("space")
        logger.touch(.began, id: 1, sample: TypingLogTouchSample(point: .zero, timestamp: 1), key: nil)
        logger.endSession(reason: "disappear")
        store.waitUntilWritten()

        let parsed = try lines(XCTUnwrap(TypingLogStore.days(in: directory).first).url)
        XCTAssertEqual(parsed.count, 1)
        XCTAssertEqual(parsed[0]["type"] as? String, "skipped")
        XCTAssertEqual(parsed[0]["reason"] as? String, "textContentType:password")
        XCTAssertFalse(try String(contentsOf: TypingLogStore.days(in: directory)[0].url, encoding: .utf8).contains("hunter"))
    }

    func testLogDirectoryAndFilesAreExcludedFromBackupAndProtected() throws {
        let store = TypingLogStore(directory: directory, calendar: Self.utc)
        store.append([event("start", at: Self.noon)])
        store.waitUntilWritten()

        let dirValues = try URL(fileURLWithPath: directory.path).resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(dirValues.isExcludedFromBackup, true)
        XCTAssertEqual(try protection(of: directory), .completeUntilFirstUserAuthentication)

        let fileURL = try XCTUnwrap(TypingLogStore.days(in: directory).first).url
        let fileValues = try URL(fileURLWithPath: fileURL.path).resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(fileValues.isExcludedFromBackup, true)

        XCTAssertEqual(try protection(of: fileURL), .completeUntilFirstUserAuthentication)
    }

    func testAnExistingUnprotectedDayFileIsSecuredBeforeItIsWritten() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("2026-11-19.ndjson")
        XCTAssertTrue(FileManager.default.createFile(
            atPath: url.path, contents: Data("{}\n".utf8), attributes: [.protectionKey: FileProtectionType.none]
        ))
        XCTAssertFalse(try isExcluded(url))

        // The Simulator protects every file, so the call itself shows that an existing one is upgraded.
        let secured = OSAllocatedUnfairLock(initialState: [String]())
        let store = TypingLogStore(directory: directory, calendar: Self.utc, requireFileProtection: { target in
            if target.pathExtension == TypingLogStore.fileExtension {
                let content = try String(contentsOf: target, encoding: .utf8)
                secured.withLock { $0.append(content) }
            }
            try TypingLogStore.requireFileProtection(target)
        })
        store.append([event("start", at: Self.noon)])
        store.waitUntilWritten()

        XCTAssertEqual(secured.withLock { $0 }, ["{}\n"], "before the first new line")
        XCTAssertEqual(try protection(of: url), .completeUntilFirstUserAuthentication)
        XCTAssertTrue(try isExcluded(url))
        XCTAssertEqual(try lines(url).count, 2, "the old line stays")
    }

    func testNothingIsWrittenWhileTheExclusionOrTheProtectionFails() throws {
        let existing = TypingLogStore(directory: directory, calendar: Self.utc)
        existing.append([event("start", at: Self.noon)])
        existing.waitUntilWritten()
        let url = try XCTUnwrap(TypingLogStore.days(in: directory).first).url
        let before = try Data(contentsOf: url)

        let fail: @Sendable (URL) throws -> Void = { _ in throw CocoaError(.fileWriteUnknown) }
        let stores = [
            TypingLogStore(directory: directory, calendar: Self.utc, requireBackupExcluded: fail),
            TypingLogStore(directory: directory, calendar: Self.utc, requireBackupExcluded: { url in
                if url.pathExtension == TypingLogStore.fileExtension { try fail(url) } // only the day file
            }),
            TypingLogStore(directory: directory, calendar: Self.utc, requireFileProtection: fail),
            TypingLogStore(directory: directory, calendar: Self.utc, requireFileProtection: { target in
                if target.pathExtension == TypingLogStore.fileExtension { try fail(target) } // only the day file
            }),
            TypingLogStore(directory: directory, calendar: Self.utc, requireFileProtection: { target in
                if target.pathExtension.isEmpty { try fail(target) } // only the directory
            }),
        ]
        for store in stores {
            store.append([event("edit", at: Self.noon + 1), event("edit", at: Self.noon + 86_400)])
            store.waitUntilWritten()
            XCTAssertEqual(try Data(contentsOf: url), before, "an existing day")
            XCTAssertEqual(TypingLogStore.days(in: directory).map(\.bytes).reduce(0, +), before.count, "and a new one")
        }
    }

    private func protection(of url: URL) throws -> URLFileProtection? {
        try URL(fileURLWithPath: url.path).resourceValues(forKeys: [.fileProtectionKey]).fileProtection
    }

    private func isExcluded(_ url: URL) throws -> Bool {
        try URL(fileURLWithPath: url.path).resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true
    }

    private static func info(_ traits: TypingLogTraits = TypingLogTraits()) -> TypingLogSessionInfo {
        TypingLogSessionInfo(
            trigger: "appear", surface: "full", traits: traits, bounds: CGSize(width: 393, height: 262),
            safeArea: .zero, orientation: "portrait", appearance: "light", device: TypingLogSessionInfo.deviceModel,
            system: UIDevice.current.systemVersion, version: "0.2.0", build: "1", locale: "en_US",
            languages: ["en-US"], keyboardLanguage: "en-US", inputMode: "en-US", fullAccess: true, settings: []
        )
    }
}
