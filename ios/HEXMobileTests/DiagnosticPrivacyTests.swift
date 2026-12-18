import Foundation
import UIKit
import TellShared
import XCTest
@testable import Tell

@MainActor
final class DiagnosticPrivacyTests: XCTestCase {
    func testKeyboardProbeLogWriteErrorsCompleteWithoutCrashing() throws {
        let dir = try makeTempDir()
        let url = dir.appendingPathComponent("probe.log")

        let log = KeyboardProbeLog(url: url)
        log.write("first")
        log.write("second")
        let written = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(written.contains("first") && written.contains("second"))

        // Read-only file: the line is lost, the keyboard keeps running.
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path) }
        let before = try Data(contentsOf: url)
        log.write("third")
        XCTAssertEqual(try Data(contentsOf: url), before)
        XCTAssertThrowsError(try KeyboardProbeLog.append(Data("x\n".utf8), to: url))

        // A directory where the file should be, and a folder that can't be written.
        let folder = dir.appendingPathComponent("folder.log", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        KeyboardProbeLog(url: folder).write("into a directory")
        let locked = dir.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        KeyboardProbeLog(url: locked.appendingPathComponent("probe.log")).write("into a locked folder")
        XCTAssertFalse(FileManager.default.fileExists(atPath: locked.appendingPathComponent("probe.log").path))
    }

    func testPasteSuppressesPlainTextContextUntilTheFieldChanges() throws {
        let dir = try makeTempDir()
        let store = TypingLogStore(directory: dir)
        let logger = TypingLogger(store: store)
        var field = TypingLogContext(before: "Hallo ", after: "", hasText: true)
        logger.contextSource = { field }
        func info(_ trigger: String) -> TypingLogSessionInfo {
            TypingLogSessionInfo(
                trigger: trigger, surface: "full", traits: TypingLogTraits(), bounds: CGSize(width: 393, height: 262),
                safeArea: .zero, orientation: "portrait", appearance: "light", device: TypingLogSessionInfo.deviceModel,
                system: "26.0", version: "0.2.0", build: "22", locale: "de_DE",
                languages: ["de-DE"], keyboardLanguage: "de-DE", inputMode: "de-DE", fullAccess: true, settings: []
            )
        }
        logger.beginSession(info("appear"))
        field = TypingLogContext(before: "Hallo geheim-Passwort-123", after: "", hasText: true)
        logger.paste(characters: 19)
        for why in ["space", "selection", "trackpad", "suggestion"] { logger.context(why, force: true) }
        logger.endSession(reason: "replaced")
        // A new field: context is logged again.
        field = TypingLogContext(before: "Neues Feld", after: "", hasText: true)
        logger.beginSession(info("field"))
        logger.endSession(reason: "disappear")
        store.waitUntilWritten()

        let text = try TypingLogStore.days(in: dir).map { try String(contentsOf: $0.url, encoding: .utf8) }.joined()
        XCTAssertFalse(text.contains("geheim-Passwort-123"), "pasted text never lands in a context line")
        XCTAssertTrue(text.contains("\"chars\":19"))
        XCTAssertTrue(text.contains("Neues Feld"), "the next field logs its context again")
        XCTAssertTrue(text.contains("Hallo "), "context before the paste stays")
    }

    func testTypingLogListAndDeleteErrorsAreReportedNotHidden() throws {
        let dir = try makeTempDir()
        let logs = dir.appendingPathComponent("TypingLogs", isDirectory: true)
        XCTAssertEqual(TypingDataSection.typingLogState(in: logs).hasFiles, false, "no folder: no logs, no error")
        XCTAssertNil(TypingDataSection.typingLogState(in: logs).error)
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        try Data("{}\n".utf8).write(to: logs.appendingPathComponent("2026-12-04.\(TypingLogStore.fileExtension)"))
        XCTAssertFalse(TypingLogStore.days(in: logs).isEmpty)

        // A folder that can't be deleted from: the error is said, the delete action stays.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: logs.path)
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: logs.path) }
        XCTAssertEqual(TypingDataSection.deleteTypingLogs(in: logs), TypingDataSection.typingLogsNotDeleted)
        XCTAssertTrue(TypingDataSection.typingLogState(in: logs).hasFiles)
        // A folder that can't be listed is never „no logs“.
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: logs.path)
        XCTAssertThrowsError(try TypingLogStore.listDays(in: logs))
        let state = TypingDataSection.typingLogState(in: logs)
        XCTAssertTrue(state.hasFiles)
        XCTAssertEqual(state.error, TypingDataSection.typingLogsUnreadable)

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: logs.path)
        XCTAssertNil(TypingDataSection.deleteTypingLogs(in: logs))
        XCTAssertEqual(TypingDataSection.typingLogState(in: logs).hasFiles, false)
    }

    func testFeedbackPayloadContainsOnlyAllowedDiagnostics() throws {
        let diag = TellFeedbackDiagnostics(appVersion: "1.0.1 (26)", osVersion: "27.0", device: "iPhone",
                                          microphone: .denied, speechReady: true, syncConnected: false)
        XCTAssertEqual(diag.text, "Tell 1.0.1 (26)\niOS 27.0\nGerät: iPhone\nMikrofon: gesperrt\nSprachmodell: geladen\nGeräte-Sync: aus")
        for include in [false, true] {
            let payload = TellFeedbackPayload.make(kind: .idea, summary: " Idee ", details: "Beschreibung", contact: "",
                                                   includeDiagnostics: include, diagnostics: diag)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: payload.json()) as? [String: String])
            XCTAssertEqual(json, ["kind": "idea", "platform": "ios", "source": "app", "summary": "Idee",
                                  "details": "Beschreibung", "contact": "", "appVersion": include ? diag.appVersion : "",
                                  "osVersion": include ? diag.osVersion : "", "diagnostics": include ? diag.text : ""])
        }
    }

    func testFeedbackSubmissionValidatesInputAndShowsServerTicket() async {
        let model = FeedbackModel(diagnostics: .init(appVersion: "1", osVersion: "27", device: "iPhone",
                                                     microphone: .denied, speechReady: false, syncConnected: false),
                                  transport: FeedbackStub())
        model.summary = "abc"
        model.details = "12345678"
        XCTAssertFalse(model.canSend)
        model.summary = "abcd"
        model.details = "1234567 "
        XCTAssertFalse(model.canSend)
        model.details += "8"
        XCTAssertTrue(model.canSend)
        await model.submit()
        XCTAssertEqual(model.phase, .sent(id: "fb-20261207081500-1234abcd"))
    }
}

private struct FeedbackStub: FeedbackTransport {
    func send(_ request: URLRequest) async throws -> (Data, Int) {
        XCTAssertEqual(request.url?.absoluteString, "https://feedback.usetell.app/v1/feedback")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertFalse(request.httpShouldHandleCookies)
        XCTAssertEqual(request.timeoutInterval, 15)
        return (Data(#"{"ok":true,"id":"fb-20261207081500-1234abcd"}"#.utf8), 201)
    }
}
