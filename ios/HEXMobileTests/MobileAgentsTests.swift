import Foundation
import TellShared
import XCTest
import SwiftUI
import UIKit
@testable import Tell

private actor MobileHTTP: WebhookHTTPTransport {
    var requests: [WebhookRequest] = []
    func send(_ request: WebhookRequest) async throws -> WebhookResponse {
        requests.append(request)
        return .init(statusCode: requests.count == 1 ? 503 : 204)
    }
}

@MainActor
final class MobileAgentsTests: DeviceStoreTestCase {
    func testSettingsRenderAndMeetingLockBeforeRetry() async throws {
        let dir = try makeTempDir()
        let sync = try makeSync(in: dir)
        let history = TellHistoryStore(directory: dir, spool: TellDictationSpool(container: dir))
        let meetings = TellMeetingStore(directory: dir)
        let http = MobileHTTP()
        let agents = MobileAgents(sync: sync.store, history: history, meetings: meetings,
                                  secrets: InMemoryWebhookSecretStore(), transport: http)
        let phone = TellCompanionStore(historyStore: history, meetingStore: meetings, glossaryStore: .init(directory: dir),
                                       snippetStore: .init(directory: dir), sync: sync, agents: agents)
        let card = UIHostingController(rootView: AgentSettingsCard(agents: agents))
        let size = card.sizeThatFits(in: CGSize(width: 402, height: 874))
        XCTAssertGreaterThan(size.height, 100)
        XCTAssertLessThanOrEqual(size.width, 402)
        agents.configure(url: "https://1.1.1.1/events", privateNetwork: false)
        let endpoint = try XCTUnwrap(agents.settings.endpoint)
        agents.update { $0.push = true }
        try phone.commitMeeting(.init(id: "locktest", title: "Ordinary", start: Date(), duration: 3, needsTranscription: true))
        for _ in 0..<150 where agents.dispatcher.outbox.log().first?.attempts != 1 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(agents.dispatcher.outbox.count(.pending), 1)
        try meetings.recordManualLock(meetingID: "locktest", label: "Lokal")
        try await Task.sleep(for: .milliseconds(1200))
        await agents.dispatcher.deliverDue()
        let calls = await http.requests
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(agents.dispatcher.outbox.count(.cancelled), 1)
        let ping = await agents.dispatcher.sendTestEvent(to: endpoint.id)
        XCTAssertTrue(ping.ok)
        let sent = await http.requests
        XCTAssertEqual(sent.last?.headers["X-Tell-Event"], "webhook.test")
        XCTAssertFalse(String(decoding: try XCTUnwrap(sent.last?.body), as: UTF8.self).contains("Ordinary"))
        try Data("{".utf8).write(to: agents.file)
        let denied = await agents.dispatcher.sendTestEvent(to: endpoint.id)
        XCTAssertFalse(denied.ok)
        let final = await http.requests
        XCTAssertEqual(final.count, 2)
    }

    func testTargetFailureAndRemoval() throws {
        let dir = try makeTempDir()
        let secrets = InMemoryWebhookSecretStore()
        let agents = MobileAgents(sync: try makeSync(in: dir).store,
            history: TellHistoryStore(directory: dir, spool: TellDictationSpool(container: dir)),
            meetings: TellMeetingStore(directory: dir), secrets: secrets, transport: MobileHTTP())
        XCTAssertTrue(agents.configure(url: "https://1.1.1.1/events", privateNetwork: false))
        let endpoint = try XCTUnwrap(agents.settings.endpoint)
        agents.update { $0.push = true }
        XCTAssertFalse(agents.configure(url: "http://localhost", privateNetwork: false))
        XCTAssertEqual(agents.settings.endpoint, endpoint)
        XCTAssertNotNil(secrets.secret(for: endpoint.secretRef))
        agents.removeTarget()
        XCTAssertNil(MobileSharing.read(agents.file).endpoint)
        XCTAssertFalse(MobileSharing.read(agents.file).push)
        XCTAssertNil(secrets.secret(for: endpoint.secretRef))
    }

    func testEditRevokesPendingDictation() async throws {
        for text in ["POINT intern", "Kunde", "Lokal", "Andere Fassung"] {
            try await assertRevoked(afterEdit: text)
        }
    }

    private func assertRevoked(afterEdit text: String) async throws {
        let dir = try makeTempDir()
        let sync = try makeSync(in: dir)
        let history = TellHistoryStore(directory: dir, spool: TellDictationSpool(container: dir))
        let http = MobileHTTP()
        let agents = MobileAgents(sync: sync.store, history: history, meetings: TellMeetingStore(directory: dir),
                                  secrets: InMemoryWebhookSecretStore(), transport: http)
        agents.configure(url: "https://1.1.1.1/events", privateNetwork: false)
        agents.update { $0.push = true }
        var entry = TellHistoryEntry(id: "edit", text: "Original", createdAt: Date(), source: .app)
        try history.save([entry])
        agents.dictation(entry)
        for _ in 0..<100 where agents.dispatcher.outbox.log().first?.attempts != 1 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(agents.dispatcher.outbox.count(.pending), 1)
        entry.text = text
        try history.save([entry])
        try await Task.sleep(for: .milliseconds(1200))
        await agents.dispatcher.deliverDue()
        let calls = await http.requests
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(agents.dispatcher.outbox.count(.cancelled), 1)
    }

    func testNewAppDictationsOnly() async throws {
        let dir = try makeTempDir()
        let phone = try makeCompanion(in: dir)
        phone.sync.setupNewVault()
        phone.sync.relayURLString = "https://relay.test"
        let key = try XCTUnwrap(phone.sync.store.key())
        let relay = RecordingRelay()
        XCTAssertFalse(phone.agents.settings.syncDictations)
        XCTAssertFalse(phone.agents.settings.push)
        XCTAssertTrue(phone.recordDictation(text: "before", source: .app, shareable: true))
        phone.agents.update { $0.syncDictations = true }
        XCTAssertTrue(phone.recordDictation(text: "mobileText", source: .app, shareable: true))
        XCTAssertTrue(phone.recordDictation(text: "excluded", source: .keyboard))
        XCTAssertTrue(phone.recordDictation(text: "recovery", source: .app))
        XCTAssertTrue(phone.recordDictation(text: "POINT confidential", source: .app, shareable: true))
        phone.agents.update { $0.deviceOnly = true }
        XCTAssertTrue(phone.recordDictation(text: "locked", source: .app, shareable: true))
        await phone.sync.syncNow(companion: phone, httpClient: relay)
        XCTAssertEqual(relay.requestCount, 0)
        phone.agents.update { $0.deviceOnly = false }
        await phone.sync.syncNow(companion: phone, httpClient: relay)
        let lane = DictationSync(store: phone.sync.store, pairedKey: key, syncDictations: { true })
        XCTAssertEqual(relay.allBlobs().compactMap { try? lane.decode($0).text }, ["mobileText"])
        XCTAssertFalse(relay.allBlobs().contains { $0.range(of: Data("mobileText".utf8)) != nil })
        let count = relay.requestCount
        try Data("{".utf8).write(to: phone.agents.file)
        await phone.sync.syncNow(companion: phone, httpClient: relay)
        XCTAssertEqual(relay.requestCount, count)
    }

    func testSignedPushRetryLockRotationAndMeeting() async throws {
        let dir = try makeTempDir()
        let sync = try makeSync(in: dir)
        let history = TellHistoryStore(directory: dir, spool: TellDictationSpool(container: dir))
        let meetings = TellMeetingStore(directory: dir)
        let http = MobileHTTP()
        let secrets = InMemoryWebhookSecretStore()
        let agents = MobileAgents(sync: sync.store, history: history, meetings: meetings, secrets: secrets, transport: http)
        let phone = TellCompanionStore(historyStore: history, meetingStore: meetings, glossaryStore: .init(directory: dir),
                                       snippetStore: .init(directory: dir), sync: sync, agents: agents)
        for url in ["http://127.0.0.1", "https://169.254.169.254", "https://10.0.0.1"] {
            agents.configure(url: url, privateNetwork: false)
            XCTAssertNil(agents.settings.endpoint)
        }
        agents.configure(url: "https://100.64.0.10", privateNetwork: true)
        let old = try XCTUnwrap(agents.settings.endpoint)
        agents.configure(url: "https://1.1.1.1/events", privateNetwork: false)
        XCTAssertNil(secrets.secret(for: old.secretRef))
        XCTAssertFalse(agents.settings.push)
        agents.update { $0.push = true }
        let secret = try XCTUnwrap(agents.settings.endpoint.flatMap { secrets.secret(for: $0.secretRef) })
        XCTAssertTrue(phone.recordDictation(id: "same", text: "allowed", source: .app, shareable: true))
        XCTAssertTrue(phone.recordDictation(id: "same", text: "allowed", source: .app, shareable: true))
        for _ in 0..<100 where agents.dispatcher.outbox.log().first?.attempts != 1 {
            try await Task.sleep(for: .milliseconds(10))
        }
        agents.update { $0.deviceOnly = true }
        try await Task.sleep(for: .milliseconds(1200))
        await agents.dispatcher.deliverDue()
        let requests = await http.requests
        XCTAssertEqual(requests.count, 1)
        let r = try XCTUnwrap(requests.first)
        XCTAssertTrue(WebhookSigner.verify(secret: secret, timestamp: r.headers["X-Tell-Timestamp"],
                                          signature: r.headers["X-Tell-Signature-256"], body: r.body))
        agents.update { $0.deviceOnly = false }
        await agents.dispatcher.deliverDue()
        let retried = await http.requests
        XCTAssertEqual(retried.count, 2)
        XCTAssertEqual(retried.first?.body, retried.last?.body)
        for label in ["POINT", "Kunde", "Lokal"] {
            try phone.commitMeeting(.init(id: label, title: "SECRET", start: Date(), duration: 10, isLocalOnly: true, localLabel: label))
        }
        try phone.commitMeeting(.init(id: "normal", title: "Meeting", start: Date(), duration: 10,
                                      transcript: [.init(speaker: "A", timestamp: "00:00", text: "Hello")]))
        for _ in 0..<100 where agents.dispatcher.outbox.count(.delivered) != 3 {
            try await Task.sleep(for: .milliseconds(10))
        }
        let sent = await http.requests
        XCTAssertEqual(sent.count, 4)
        XCTAssertEqual(Set(sent.compactMap { $0.headers["X-Tell-Event"] }), ["dictation.created", "meeting.completed", "transcript.ready"])
        XCTAssertFalse(sent.contains { $0.body.range(of: Data("SECRET".utf8)) != nil })
    }
}

/// Opus Track B (1.0.10): the Wave 1 surfaces say what to do, in both languages, on narrow iPhones.
@MainActor
final class Wave1PolishTests: DeviceStoreTestCase {
    private func makeAgents(_ secrets: InMemoryWebhookSecretStore = InMemoryWebhookSecretStore()) throws -> MobileAgents {
        let dir = try makeTempDir()
        return MobileAgents(sync: try makeSync(in: dir).store,
                            history: TellHistoryStore(directory: dir, spool: TellDictationSpool(container: dir)),
                            meetings: TellMeetingStore(directory: dir), secrets: secrets, transport: MobileHTTP())
    }

    func testUnavailableOrInvalidSharingCannotDisableIncognito() throws {
        let pin = try AppGroupPin()
        defer { pin.restore() }
        let settings = TypingJournalSettings()
        let dir = try makeTempDir()
        let sync = try makeSync(in: dir)
        let file = sync.store.dir.appendingPathComponent("sharing.json")
        let history = TellHistoryStore(directory: dir, spool: TellDictationSpool(container: dir))
        func launch() -> MobileAgents {
            MobileAgents(sync: sync.store, history: history, meetings: TellMeetingStore(directory: dir),
                         secrets: InMemoryWebhookSecretStore(), transport: MobileHTTP())
        }
        settings.incognito = true
        XCTAssertTrue(launch().settings.incognito)
        XCTAssertTrue(settings.incognito)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        let locked = launch()
        XCTAssertTrue(locked.settings.locked)
        XCTAssertTrue(settings.incognito)
        try FileManager.default.removeItem(at: file)
        let id = UUID().uuidString
        let invalid = WebhookEndpoint(id: id, url: "http://example.com/invalid", events: [.dictationCreated],
                                      payloadMode: .inline, secretRef: id)
        try MobileSharing(endpoint: invalid).save(file)
        let broken = launch()
        XCTAssertTrue(broken.settings.locked)
        XCTAssertTrue(settings.incognito)
        try MobileSharing(incognito: false).save(file)
        NotificationCenter.default.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        XCTAssertFalse(settings.incognito)
        XCTAssertFalse(locked.settings.locked)
        try MobileSharing(incognito: true).save(file)
        NotificationCenter.default.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        XCTAssertTrue(settings.incognito)
        XCTAssertTrue(broken.settings.incognito)
    }

    func testIncognitoSwitchReachesTheKeyboard() throws {
        let pin = try AppGroupPin()
        defer { pin.restore() }
        let agents = try makeAgents()
        let settings = TypingJournalSettings()
        settings.isEnabled = true
        agents.update { $0.incognito = true }
        XCTAssertFalse(settings.allowsLearning)
        XCTAssertNil(TypingJournal.sharedIfEnabled(settings: settings))
        agents.update { $0.incognito = false }
        XCTAssertTrue(settings.allowsLearning)
    }

    func testRefusedAddressSaysWhy() throws {
        let agents = try makeAgents()
        XCTAssertFalse(agents.configure(url: "http://example.com/hook", privateNetwork: false))
        XCTAssertEqual(agents.status, String(localized: "Only HTTPS addresses are allowed."))
        XCTAssertFalse(agents.configure(url: "  ", privateNetwork: false))
        XCTAssertEqual(agents.status, String(localized: "Enter the address that should receive your dictations."))
        XCTAssertFalse(agents.configure(url: "https://192.168.1.20/hook", privateNetwork: false))
        XCTAssertEqual(agents.status,
                       String(localized: "This address is in a private network. Turn on “Allow private network or tailnet” to use it."))
        XCTAssertTrue(agents.configure(url: "https://192.168.1.20/hook", privateNetwork: true))
        XCTAssertNil(agents.status)
    }

    func testPastedAddressIsTrimmedBeforeSaving() throws {
        let agents = try makeAgents()
        XCTAssertTrue(agents.configure(url: " https://1.1.1.1/events\n", privateNetwork: false))
        XCTAssertEqual(agents.settings.endpoint?.url, "https://1.1.1.1/events")
    }

    func testTestPingResultReadsAsASentence() {
        XCTAssertEqual(MobileAgents.testMessage(ok: true, httpCode: 204, error: nil), String(localized: "Test arrived."))
        XCTAssertEqual(MobileAgents.testMessage(ok: false, httpCode: 401, error: "http_401"),
                       String(localized: "Test failed: the address answered with HTTP \(401)."))
        XCTAssertEqual(MobileAgents.testMessage(ok: false, httpCode: nil, error: "device_only"),
                       String(localized: "Test not sent: everything stays on this iPhone right now."))
        XCTAssertEqual(MobileAgents.testMessage(ok: false, httpCode: nil, error: "timeout"),
                       String(localized: "Test failed: the address couldn’t be reached."))
    }

    /// 1.0.10 showed the whole card in German under English: every string now has both.
    func testAgentStringsExistInGermanAndEnglish() throws {
        let keys = [
            "Everything only on this iPhone", "Incognito", "Share dictations with your Mac", "Agent webhook",
            "Send to this address", "Copy key", "Remove webhook?", "Create a new key?", "Only HTTPS addresses are allowed.",
            "Sync is paused: everything stays on this iPhone.", "Your Mac’s profiles appear in History and in the keyboard.",
        ]
        let de = try XCTUnwrap(Bundle.main.path(forResource: "de", ofType: "lproj").flatMap(Bundle.init(path:)))
        let en = try XCTUnwrap(Bundle.main.path(forResource: "en", ofType: "lproj").flatMap(Bundle.init(path:)))
        for key in keys {
            XCTAssertEqual(en.localizedString(forKey: key, value: "∅", table: nil), key, key)
            let german = de.localizedString(forKey: key, value: "∅", table: nil)
            XCTAssertNotEqual(german, "∅", key)
            XCTAssertNotEqual(german, key, key)
        }
    }

    func testWebhookCardFitsANarrowIPhoneInEveryState() throws {
        let agents = try makeAgents()
        for width: CGFloat in [375, 402] {
            for scheme in [UIUserInterfaceStyle.light, .dark] {
                let card = UIHostingController(rootView: AgentSettingsCard(agents: agents, isPaired: false))
                card.overrideUserInterfaceStyle = scheme
                XCTAssertLessThanOrEqual(card.sizeThatFits(in: CGSize(width: width, height: 2000)).width, width)
            }
        }
        XCTAssertTrue(agents.configure(url: "https://1.1.1.1/a-very-long-path/that-keeps-going/and-going/events", privateNetwork: false))
        agents.update { $0.deviceOnly = true }
        let locked = UIHostingController(rootView: AgentSettingsCard(agents: agents))
        XCTAssertLessThanOrEqual(locked.sizeThatFits(in: CGSize(width: 375, height: 2000)).width, 375)
    }

    func testProfileMenuFallsBackToTheDefaultProfile() {
        let work = DictationProfile(id: UUID(), name: "Arbeit")
        let choices = TellProfileChoice.all([work])
        XCTAssertEqual(choices.map(\.id), ["", work.id.uuidString])
        XCTAssertEqual(choices.first?.name, String(localized: "Default profile"))
        XCTAssertEqual(TellProfileChoice.selected(work.id.uuidString, in: choices).name, "Arbeit")
        // The Mac deleted the selected profile: the menu shows what dictation now uses.
        XCTAssertEqual(TellProfileChoice.selected(UUID().uuidString, in: choices).id, "")
    }

    func testMeetingPeopleStayOnOneLine() {
        XCTAssertNil(TellMeetingPeople.summary([]))
        XCTAssertNil(TellMeetingPeople.summary([" ", "anna@example.com"]))
        XCTAssertEqual(TellMeetingPeople.summary(["Anna", "Ben"]), "Anna, Ben")
        XCTAssertEqual(TellMeetingPeople.summary(["Anna", "Ben", "Carla", "Dario", "Eda", "ben@example.com"]),
                       "Anna, Ben, Carla +2")
    }
}
