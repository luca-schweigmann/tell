#if os(macOS)
import Foundation
import os
import Network
import Testing
import TellCore
import TellMeetings
import TellSync
@testable import TellMCP

private struct Switches {
    var sync = false, push = false, deviceOnly = false, incognito = false
    var locked: Bool { deviceOnly || incognito }
    var privacy: AgentPrivacy {
        var p = AgentPrivacy()
        p.deviceOnly = locked
        return p
    }
}

private final class Receiver: WebhookHTTPTransport, Sendable {
    let calls = OSAllocatedUnfairLock(initialState: [WebhookRequest]())
    let failNext = OSAllocatedUnfairLock(initialState: false)
    func send(_ request: WebhookRequest) async throws -> WebhookResponse {
        calls.withLock { $0.append(request) }
        return .init(statusCode: failNext.withLock { value in defer { value = false }; return value } ? 503 : 204)
    }
}

private struct PullPage: SyncTransport {
    let durableCursor = true
    let valid: Data
    var firstError: SyncTransportError?
    var recovered: Data?
    func list(after cursor: String?) async throws -> (items: [BlobMeta], nextCursor: String?) {
        (cursor == nil ? [BlobMeta(name: "bad", cursor: "1"), BlobMeta(name: "good", cursor: "2")] : [], nil)
    }
    func download(_ name: String) async throws -> Data {
        if name == "good" { return valid }
        if let firstError { throw firstError }
        return recovered ?? Data("bad".utf8)
    }
    func upload(_ name: String, _ data: Data) async throws { Issue.record("unexpected write") }
    func delete(names: [String]) async throws { Issue.record("unexpected delete") }
}

@Suite("Mobile bridge")
struct MobileBridgeTests {
    enum Step: Int, CaseIterable {
        case toggleSync, togglePush, toggleDevice, toggleIncognito
        case standard, password, incognito, excludedApp
        case meeting, local, point, kunde
        case sync, dispatch, retryLock, query
    }

    private func actions(_ seed: UInt64) -> [Step] {
        var s = seed
        let prefix: [Step] = [.standard, .toggleSync, .togglePush, .standard, .dispatch, .meeting, .local, .point, .kunde,
                              .password, .incognito, .excludedApp, .sync, .query, .standard, .retryLock, .toggleDevice, .dispatch]
        return prefix + (0..<14).map { _ in
            s = s &* 6364136223846793005 &+ 1442695040888963407
            return Step.allCases[Int((s >> 32) % UInt64(Step.allCases.count))]
        }
    }

    private func failure(_ steps: [Step]) async throws -> String? {
        let f = try APIFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let auth = try f.api.tokens.create(Set(APIScope.allCases))
        let state = OSAllocatedUnfairLock(initialState: Switches())
        let phone = TellSyncStore(dir: f.home.appendingPathComponent("phone"), device: "phone",
                                  deviceOnly: { state.withLock { $0.locked } })
        let reader = AgentSyncBridge(home: f.home, api: f.api, locked: { state.withLock { $0.locked } })
        let key = SyncKey.random()
        try phone.enable(key: key)
        try reader.store.enable(key: key)
        let lane = DictationSync(store: phone, pairedKey: key, syncDictations: { state.withLock { $0.sync } })
        let relay = FolderTransport(dir: f.home.appendingPathComponent("relay"))
        let bridge = AgentDictationBridge(home: f.home, store: reader.store, key: key, incognito: { state.withLock { $0.locked } })
        let receiver = Receiver()
        let secrets = InMemoryWebhookSecretStore()
        let secret = generateWebhookSecret()
        _ = secrets.setSecret(secret, for: "key")
        let endpoint = WebhookEndpoint(id: "mobile", url: "https://1.1.1.1/hook",
            events: [.dictationCreated, .meetingCompleted, .transcriptReady], payloadMode: .inline, secretRef: "key")
        let clock = OSAllocatedUnfairLock(initialState: Date())
        let outbox = WebhookOutbox(url: f.home.appendingPathComponent("hooks.db"))
        let dictations = OSAllocatedUnfairLock(initialState: [String: SyncDictation]())
        let storedMeetings = OSAllocatedUnfairLock(initialState: [String: Meeting]())
        let hooks = WebhookDispatcher(outbox: outbox, secrets: secrets, transport: receiver,
            config: { .init(endpoints: state.withLock { $0.push } ? [endpoint] : []) },
            access: { .init(dictations: true) }, privacy: { state.withLock { $0.privacy } },
            archive: f.archive, agents: { f.access.load() },
            mobile: .init(privateNetwork: { false }, permits: { resource, id, event, text in
                guard state.withLock({ $0.push && !$0.locked }) else { return false }
                switch resource {
                case .dictation:
                    guard let item = dictations.withLock({ $0[id] }), text == .string(item.text) else { return false }
                    return WebhookPermit.dictation(item, access: .init(dictations: true))?.event == event
                case .meeting:
                    guard let meeting = storedMeetings.withLock({ $0[id] }) else { return false }
                    return WebhookPermit.meeting(meeting, event: event) != nil
                case .clip: return false
                }
            }), now: { clock.withLock { $0 } })
        var expected = Set<String>(), imported = Set<String>(), meetings = [SyncMeeting]()
        var seenMeeting = false
        for (index, action) in steps.enumerated() {
            let before = state.withLock { $0 }
            let count = receiver.calls.withLock { $0.count }
            switch action {
            case .toggleSync: state.withLock { $0.sync.toggle() }
            case .togglePush: state.withLock { $0.push.toggle() }
            case .toggleDevice: state.withLock { $0.deviceOnly.toggle() }
            case .toggleIncognito: state.withLock { $0.incognito.toggle() }
            case .standard, .password, .incognito, .excludedApp:
                let context: SyncDictation.Context = switch action {
                case .standard: .standard
                case .password: .password
                case .incognito: .incognito
                default: .excludedApp
                }
                let eligible = action == .standard && !before.locked
                let text = eligible ? "MobileText\(index)X" : "SECRET\(index)"
                if let item = SyncDictation(id: UUID(), text: text, createdAt: Date().timeIntervalSince1970,
                                             sourceDevice: index.isMultiple(of: 2) ? .iPhone : .android, context: context) {
                    if eligible { dictations.withLock { $0[item.id.uuidString] = item } }
                    try lane.enqueue(item)
                    if let permit = WebhookPermit.dictation(item, access: .init(dictations: true)) {
                        let queued = hooks.emit(permit)
                        if queued != (eligible && before.push ? 1 : 0) || hooks.emit(permit) != 0 { return "permit" }
                    }
                }
                if eligible && before.sync { expected.insert(text) }
            case .meeting, .local, .point, .kunde:
                let profile: MeetingPrivacyProfile = action == .meeting ? .privat : action == .point ? .point : .kunde
                var m = SyntheticMeeting.make(profile: profile)
                m.id = "m\(index)"
                m.title = action == .meeting && !before.locked ? "MobileMeeting" : "SECRETmeeting"
                m.endedAt = Date()
                m.resultNotice = MeetingResultNotice(meeting: m, at: Date())
                if !before.locked { storedMeetings.withLock { [m] in $0[m.id] = m } }
                if let permit = WebhookPermit.meeting(m, event: .meetingCompleted) { hooks.emit(permit) }
                if !before.locked {
                    meetings.append(.init(id: m.id, title: m.title, started: m.startedAt.timeIntervalSince1970,
                                          profile: profile, meta: MeetingDatabase.record(m).meta))
                    try phone.stage(local: SyncSnapshot(meetings: meetings))
                }
            case .sync:
                try await lane.push(to: relay) { item in
                    state.withLock { $0.sync && !$0.locked } && dictations.withLock { $0[item.id.uuidString] == item }
                }
                try await bridge.transfer(via: relay, push: false, cursor: f.home.appendingPathComponent("cursor")) { _ in }
                try await reader.pullMeetings(key: key, remote: phone.blobs)
                if !before.locked {
                    if before.sync { imported = expected }
                    seenMeeting = meetings.contains { $0.title == "MobileMeeting" }
                }
            case .dispatch:
                await hooks.deliverDue()
            case .retryLock:
                receiver.failNext.withLock { $0 = true }
                await hooks.deliverDue()
                let attempts = receiver.calls.withLock { $0.count }
                state.withLock { $0.deviceOnly = true }
                clock.withLock { $0.addTimeInterval(6) }
                await hooks.deliverDue()
                if attempts != receiver.calls.withLock({ $0.count }) { return "locked retry" }
            case .query: break
            }
            let current = state.withLock { $0 }
            try f.privacy.update { $0.deviceOnly = current.deviceOnly; $0.syncDictations = current.sync }
            f.incognito.withLock { $0 = current.incognito }
            var actual = Set<String>()
            for folder in [lane.pending, relay] {
                for name in try folder.list() {
                    let bytes = try folder.download(name)
                    if bytes.range(of: Data("MobileText".utf8)) != nil || (try? SyncEnvelope.open(bytes, key: key)) != nil { return "cleartext or wrong vault" }
                    actual.insert(try lane.decode(bytes).text)
                }
            }
            if actual != expected { return "TSB1 opt-in" }
            for name in try phone.blobs.list() {
                let bundle = try SyncEnvelope.open(phone.blobs.download(name), key: key)
                if bundle.records.contains(where: { $0.payload?.range(of: Data("SECRET".utf8)) != nil }) { return "meeting blob" }
            }
            for body in outbox.due(at: .distantFuture).map(\.body) where body.range(of: Data("SECRET".utf8)) != nil { return "outbox" }
            let requests = receiver.calls.withLock { $0 }
            if before.locked && requests.count != count { return "locked webhook" }
            for r in requests {
                if r.url.scheme != "https" || r.body.range(of: Data("SECRET".utf8)) != nil
                    || !WebhookSigner.verify(secret: secret, timestamp: r.headers["X-Tell-Timestamp"],
                                              signature: r.headers["X-Tell-Signature-256"], body: r.body, now: clock.withLock { $0 }) {
                    return "signature or body"
                }
            }
            if action == .dispatch, before.push, !before.locked, index == 4, requests.count != 1 { return "delivery" }
            let paths = ["/v1/dictations", "/v1/meetings", "tell_search_dictations", "tell_list_meetings", "tell_search"]
            for path in paths {
                let res = try await path.hasPrefix("/") ? f.send(path, auth) : f.send("/mcp", auth, body: f.rpc(path))
                let text = String(decoding: res.body, as: UTF8.self)
                if text.contains("SECRET") || current.locked && text.contains("Mobile") { return "privacy \(path)" }
                if !current.locked {
                    if !path.contains("meetings"), !imported.allSatisfy(text.contains) { return "missing text \(path)" }
                    if path.contains("meetings"), seenMeeting && !text.contains("MobileMeeting") { return "missing meeting \(path)" }
                }
            }
        }
        return nil
    }

    @Test func stateMachine() async throws {
        for seed in UInt64(1)...24 {
            var plan = actions(seed)
            guard let reason = try await failure(plan) else { continue }
            var i = 0
            while i < plan.count {
                var smaller = plan
                smaller.remove(at: i)
                if try await failure(smaller) == reason { plan = smaller; i = 0 } else { i += 1 }
            }
            Issue.record("seed \(seed) \(reason), shrunk \(plan)")
            return
        }
    }

    @Test func mixedDNSAndRevocationAfterResolution() async throws {
        let receiver = Receiver()
        let secrets = InMemoryWebhookSecretStore()
        _ = secrets.setSecret(generateWebhookSecret(), for: "key")
        let ep = WebhookEndpoint(id: "id", url: "https://agent.example/events", events: [.dictationCreated], secretRef: "key")
        let locked = OSAllocatedUnfairLock(initialState: false)
        let dispatcher = WebhookDispatcher(secrets: secrets, transport: receiver, config: { .init(endpoints: [ep]) },
            privacy: {
                var p = AgentPrivacy()
                p.deviceOnly = locked.withLock { $0 }
                return p
            }, mobile: .init(privateNetwork: { false }, permits: { _, _, _, _ in false }),
            resolver: { _ in ["1.1.1.1", "169.254.169.254"] })
        let offline = WebhookDispatcher(secrets: secrets, transport: receiver, config: { .init(endpoints: [ep]) },
            mobile: .init(privateNetwork: { false }, permits: { _, _, _, _ in false }), resolver: { _ in [] })
        #expect(await offline.sendTestEvent(to: ep.id).error == "dns_failed")
        let blocked = await dispatcher.sendTestEvent(to: ep.id)
        #expect(blocked.error == "target_blocked")
        #expect(receiver.calls.withLock { $0.isEmpty })
        let publicOnly = WebhookDispatcher(secrets: secrets, transport: receiver, config: { .init(endpoints: [ep]) },
            privacy: {
                var p = AgentPrivacy()
                p.deviceOnly = locked.withLock { $0 }
                return p
            }, mobile: .init(privateNetwork: { false }, permits: { _, _, _, _ in false }), resolver: { _ in ["1.1.1.1"] })
        let accepted = await publicOnly.sendTestEvent(to: ep.id)
        #expect(accepted.ok)
        let request = try #require(receiver.calls.withLock { $0.first })
        #expect(request.pinnedAddress == "1.1.1.1")
        #expect(request.stillAllowed?() == true)
        locked.withLock { $0 = true }
        #expect(request.stillAllowed?() == false)
        #expect(PinnedWebhook.failure(for: .ready, allowed: request.stillAllowed) == .revoked)
    }

    @Test func macOptInAndPhoneImportReplay() async throws {
        let f = try APIFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let key = SyncKey.random()
        let store = TellSyncStore(dir: f.home.appendingPathComponent("sync"), device: "Mac")
        try store.enable(key: key)
        let bridge = AgentDictationBridge(home: f.home, store: store, key: key, incognito: { false })
        let history = DictationHistory(url: f.home.appendingPathComponent("data/history.db"))
        let lane = DictationSync(store: store, pairedKey: key, syncDictations: { true })
        let relay = FolderTransport(dir: f.home.appendingPathComponent("relay"))
        let cursor = f.home.appendingPathComponent("cursor")
        for row in history.search() { try bridge.enqueue(row) }
        #expect(try lane.pending.list().isEmpty)
        try f.privacy.update { $0.syncDictations = true }
        let row = try #require(history.search("VisibleDictation").first)
        #expect(history.setCorrected(id: row.id, corrected: "  VisibleDictation\n"))
        for row in history.search() { try bridge.enqueue(row) }
        try await bridge.transfer(via: relay, push: true, cursor: cursor) { _ in Issue.record("self import") }
        let names = try relay.list()
        #expect(try names.map { try lane.decode(relay.download($0)).text } == ["VisibleDictation"])
        let phone = try #require(SyncDictation(id: UUID(), text: "new mobile text", createdAt: 100,
                                                sourceDevice: .iPhone, context: .standard))
        try lane.enqueue(phone)
        try await lane.push(to: relay) { $0 == phone }
        try await bridge.transfer(via: relay, push: false, cursor: cursor) { _ in }
        let imported = try #require(history.search(phone.text).first)
        #expect(history.delete(id: imported.id))
        try await bridge.transfer(via: relay, push: false, cursor: cursor) { _ in Issue.record("resurrection") }
        #expect(history.search(phone.text).isEmpty)
        try f.corrupt(.mcpAccess)
        for row in history.search() { try bridge.enqueue(row) }
        #expect(try lane.pending.list().isEmpty)
    }

    /// Written as raw JSON like a foreign client would, so the test does not depend on the enum it checks.
    @Test func androidDictationReachesHistoryOnceAndUnknownSourceWaits() async throws {
        let f = try APIFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let key = SyncKey.random()
        let store = TellSyncStore(dir: f.home.appendingPathComponent("sync"), device: "Mac")
        try store.enable(key: key)
        try f.privacy.update { $0.syncDictations = true }
        let bridge = AgentDictationBridge(home: f.home, store: store, key: key, incognito: { false })
        let relay = FolderTransport(dir: f.home.appendingPathComponent("relay"))
        func upload(_ source: String, _ text: String) throws {
            let id = UUID().uuidString
            let payload = try JSONSerialization.data(withJSONObject: ["id": id, "text": text, "createdAt": 100, "sourceDevice": source])
            let record = SyncRecord(key: .init(kind: .dictation, id: id), version: .init(counter: 1, device: source), payload: payload, op: id)
            try relay.upload(SyncEngine.randomName(), SyncEnvelope.seal(ChangeBundle(id: id, device: source, records: [record]), key: key.dictationKey))
        }
        for source in ["android", "iPhone", "mac", "watch"] { try upload(source, "Text von \(source)") }
        let rows = OSAllocatedUnfairLock(initialState: [DictationHistory.Row]())
        for _ in 0..<2 {
            try await bridge.transfer(via: relay, push: false, cursor: f.home.appendingPathComponent("cursor")) { row in
                rows.withLock { $0.append(row) }
            }
        }
        #expect(rows.withLock { Set($0.map { "\($0.app ?? ""): \($0.text ?? "")" }) } == ["android: Text von android", "iPhone: Text von iPhone"])
        #expect(rows.withLock { $0.count } == 2)
        let history = DictationHistory(url: f.home.appendingPathComponent("data/history.db"))
        #expect(history.search("Text von android").map(\.ts) == [100])
        let auth = try f.api.tokens.create(Set(APIScope.allCases))
        let response = try await f.send("/v1/dictations", auth)
        #expect(String(decoding: response.body, as: UTF8.self).contains("Text von android"))
    }

    @Test func pullPastPermanentErrors() async throws {
        let f = try APIFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let key = SyncKey.random()
        let store = TellSyncStore(dir: f.home.appendingPathComponent("sync"), device: "test")
        try store.enable(key: key)
        let lane = DictationSync(store: store, pairedKey: key, syncDictations: { true })
        let item = try #require(SyncDictation(id: UUID(), text: "valid", createdAt: 1, sourceDevice: .iPhone, context: .standard))
        try lane.enqueue(item)
        let blob = try lane.pending.download(#require(lane.pending.list().first))
        let cursor = f.home.appendingPathComponent("cursor")
        await #expect(throws: SyncTransportError.http(503)) {
            try await lane.pull(from: PullPage(valid: blob, firstError: .http(503)), cursorURL: cursor) { _ in Issue.record() }
        }
        #expect(!FileManager.default.fileExists(atPath: cursor.path))
        for error: SyncTransportError? in [nil, .notFound, .tooLarge] {
            let url = f.home.appendingPathComponent(UUID().uuidString)
            let received = OSAllocatedUnfairLock(initialState: [SyncDictation]())
            try await lane.pull(from: PullPage(valid: blob, firstError: error), cursorURL: url) { value in
                received.withLock { $0.append(value) }
            }
            #expect(received.withLock { $0 } == [item])
            #expect(try String(contentsOf: url, encoding: .utf8) == "2")
        }
    }

    @Test func unavailableBlobIsRetriedBehindCursor() async throws {
        let f = try APIFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let key = SyncKey.random()
        let store = TellSyncStore(dir: f.home.appendingPathComponent("sync"), device: "test")
        try store.enable(key: key)
        let lane = DictationSync(store: store, pairedKey: key, syncDictations: { true })
        let item = try #require(SyncDictation(id: UUID(), text: "retry", createdAt: 1, sourceDevice: .iPhone, context: .standard))
        try lane.enqueue(item)
        let blob = try lane.pending.download(#require(lane.pending.list().first))
        let cursor = f.home.appendingPathComponent("cursor")
        try await lane.pull(from: PullPage(valid: Data(), firstError: .http(423)), cursorURL: cursor) { _ in Issue.record() }
        #expect(try String(contentsOf: cursor, encoding: .utf8) == "2")
        let received = OSAllocatedUnfairLock(initialState: [SyncDictation]())
        for _ in 0..<2 {
            try await lane.pull(from: PullPage(valid: Data(), recovered: blob), cursorURL: cursor) { value in
                received.withLock { $0.append(value) }
            }
        }
        #expect(received.withLock { $0 } == [item])
    }

    @Test func revokedAndCorruptPendingAreDiscarded() async throws {
        let f = try APIFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let key = SyncKey.random()
        let store = TellSyncStore(dir: f.home.appendingPathComponent("sync"), device: "test")
        try store.enable(key: key)
        let enabled = OSAllocatedUnfairLock(initialState: true)
        let lane = DictationSync(store: store, pairedKey: key, syncDictations: { enabled.withLock { $0 } })
        let remote = FolderTransport(dir: f.home.appendingPathComponent("remote"))
        for text in ["revoked", "valid"] {
            try lane.enqueue(#require(SyncDictation(id: UUID(), text: text, createdAt: 1, sourceDevice: .mac, context: .standard)))
        }
        try lane.pending.upload(SyncEngine.randomName(), Data("broken".utf8))
        enabled.withLock { $0 = false }
        try await lane.push(to: remote) { _ in false }
        #expect(try lane.pending.list().count == 3)
        enabled.withLock { $0 = true }
        try await lane.push(to: remote) { $0.text == "valid" }
        #expect(try lane.pending.list().isEmpty)
        #expect(try remote.list().map { try lane.decode(remote.download($0)).text } == ["valid"])
    }

    @Test func meetingPullHonorsPrivacyLocks() async throws {
        let f = try APIFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let key = SyncKey.random()
        let bridge = AgentSyncBridge(home: f.home, api: f.api, locked: { false })
        try bridge.store.enable(key: key)
        let phone = TellSyncStore(dir: f.home.appendingPathComponent("phone"), device: "phone")
        try phone.enable(key: key)
        func meeting(_ id: String, _ profile: MeetingPrivacyProfile) -> SyncMeeting {
            .init(id: id, title: id, started: 100, profile: profile, meta: nil)
        }
        try phone.stage(local: .init(meetings: [meeting("held", .privat), meeting("maclock", .privat), meeting("open", .privat)]))
        let reader = TellSyncStore(dir: bridge.store.dir.appendingPathComponent("bridge/" + key.vaultID + "/local"), device: "reader")
        try reader.enable(key: key)
        try reader.stage(local: .init(meetings: [meeting("held", .point)]))
        try bridge.store.stage(local: .init(meetings: [meeting("maclock", .kunde)]))
        let blob = try phone.blobs.download(#require(phone.blobs.list().first))
        try await bridge.pullMeetings(key: key, remote: PullPage(valid: blob))
        let replica = reader.loadReplica(key: key).replica
        #expect(try SyncExport.snapshotStrict(of: replica).meetings.map(\.id) == ["open"])
        #expect(try String(contentsOf: reader.dir.appendingPathComponent("cursor"), encoding: .utf8) == "2")
    }

    @Test func pinnedHostAndConnectionStates() {
        #expect(PinnedWebhook.hostHeader("2606:4700::1111", port: 8443) == "[2606:4700::1111]:8443")
        #expect(PinnedWebhook.hostHeader("[2606:4700::1111]", port: 443) == "[2606:4700::1111]")
        #expect(PinnedWebhook.hostHeader("example.org", port: 443) == "example.org")
        #expect(PinnedWebhook.failure(for: .waiting(.posix(.ECONNREFUSED)), allowed: { true }) == .network)
        #expect(PinnedWebhook.failure(for: .ready, allowed: { false }) == .revoked)
        #expect(PinnedWebhook.failure(for: .ready, allowed: { true }) == nil)
    }

    @Test func targets() {
        #expect(WebhookTargetValidator.mobileTarget("HTTPS://192.0.3.1", privateNetwork: false) != nil)
        for ip in ["192.0.0.1", "192.0.2.1"] {
            #expect(!WebhookTargetValidator.mobileAddress(ip, privateNetwork: true))
        }
        for host in ["127.0.0.1", "[::1]", "[::ffff:10.1.2.3]", "[fd00::1]", "169.254.169.254", "100.100.100.200", "168.63.129.16"] {
            #expect(WebhookTargetValidator.mobileTarget("https://" + host, privateNetwork: true) == nil)
        }
        for host in ["10.0.0.1", "172.16.2.3", "192.168.2.4", "100.64.0.1", "100.127.255.255"] {
            #expect(WebhookTargetValidator.mobileTarget("https://" + host, privateNetwork: false) == nil)
            #expect(WebhookTargetValidator.mobileTarget("https://" + host, privateNetwork: true) != nil)
        }
        #expect(WebhookTargetValidator.mobileTarget("http://127.0.0.1", privateNetwork: true) == nil)
    }
}
#endif
