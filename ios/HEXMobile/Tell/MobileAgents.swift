import CryptoKit
import Foundation
import TellShared
import UIKit

nonisolated struct MobileSharing: Codable, Equatable, Sendable {
    var syncDictations = false
    var push = false
    var deviceOnly = false
    var incognito = false
    var privateNetwork = false
    var endpoint: WebhookEndpoint?
    var locked: Bool { deviceOnly || incognito }

    static func read(_ file: URL, mirroringTo keyboard: TypingJournalSettings? = nil) -> Self {
        do {
            let state = try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
            if let endpoint = state.endpoint {
                guard endpoint.id == endpoint.secretRef, UUID(uuidString: endpoint.id) != nil,
                      WebhookTargetValidator.mobileTarget(endpoint.url, privateNetwork: state.privateNetwork) != nil
                else { throw CocoaError(.fileReadCorruptFile) }
            } else if state.push { throw CocoaError(.fileReadCorruptFile) }
            keyboard?.incognito = state.incognito
            return state
        }
        // A cold launch while locked cannot read the protected file. Its fallback
        // is never evidence that the user switched off incognito.
        catch CocoaError.fileReadNoSuchFile { return Self(incognito: keyboard?.incognito ?? false) }
        catch { return Self(deviceOnly: true, incognito: keyboard?.incognito ?? false) }
    }

    func save(_ file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: file, options: [.atomic, .completeFileProtection])
    }

    var config: WebhookConfig {
        guard push, !locked, let endpoint, endpoint.enabled, endpoint.id == endpoint.secretRef,
              WebhookTargetValidator.mobileTarget(endpoint.url, privateNetwork: privateNetwork) != nil else { return .init() }
        return .init(sourceDevice: "iPhone", endpoints: [endpoint])
    }

    var access: AgentAccess {
        var access = AgentAccess()
        access.enabled = !config.endpoints.isEmpty
        access.dictations = access.enabled ? .on : .off
        access.meetings = access.enabled ? .on : .off
        return access
    }
}

extension TellMeeting {
    nonisolated var agentMeeting: Meeting? {
        guard !isLocalOnly, localLabel == nil, SyncReplica.isSyncable(syncProfile), MeetingID.isSafe(id),
              let duration, duration.isFinite, duration >= 0 else { return nil }
        let end = start.addingTimeInterval(duration)
        guard (0...253402300799).contains(end.timeIntervalSince1970) else { return nil }
        let segments = TellMeetingSync.segments(for: self).map {
            TellDatabase.Segment(index: $0.index, start: $0.start, end: $0.end, speaker: $0.speaker, text: $0.text)
        }
        guard segments.allSatisfy({ $0.start >= 0 && $0.end >= $0.start && $0.end < 1e10 }),
              var m = MeetingDatabase.meeting(.init(id: id, title: title, started: start.timeIntervalSince1970,
                    profile: (syncProfile ?? .privat).rawValue, meta: nil, segments: segments, notes: [])) else { return nil }
        m.endedAt = end
        m.attendees = attendees ?? people.map { Attendee(name: $0) }
        m.calendarEventId = calendarEventId
        m.calendarEventTitle = calendarEventTitle
        m.recurringSeriesId = recurringSeriesId
        if !needsTranscription && !isPartial { m.resultNotice = MeetingResultNotice(meeting: m, at: end) }
        return m
    }
}

@MainActor @Observable
final class MobileAgents {
    let file: URL
    let secrets: any WebhookSecretStore
    let dispatcher: WebhookDispatcher
    private let sync: TellSyncStore
    private(set) var settings: MobileSharing
    private(set) var last: WebhookOutbox.Entry?
    var status: String?
    private var pump: Task<Void, Never>?
    private var requested = false
    private var sleeper: Task<Void, Never>?

    nonisolated static func id(_ key: String) -> UUID {
        SHA256.hash(data: Data(key.utf8)).withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }

    nonisolated static func match(_ id: String, history: TellHistoryStore) -> TellHistoryEntry? {
        history.load().first { $0.source == .app && Self.id($0.id).uuidString == id }
    }

    init(sync: TellSyncStore, history: TellHistoryStore, meetings: TellMeetingStore,
         secrets: any WebhookSecretStore = KeychainWebhookSecretStore(),
         transport: any WebhookHTTPTransport = URLSessionWebhookTransport()) {
        self.sync = sync
        self.secrets = secrets
        let file = sync.dir.appendingPathComponent("sharing.json")
        self.file = file
        settings = MobileSharing.read(file, mirroringTo: TypingJournalSettings())
        let outbox = WebhookOutbox(url: sync.dir.appendingPathComponent("webhooks.db"))
        last = outbox.log(limit: 1).first
        dispatcher = WebhookDispatcher(outbox: outbox, secrets: secrets, transport: transport,
            config: { MobileSharing.read(file).config },
            access: { MCPAccessSettings(dictations: MobileSharing.read(file).push, protectedLabels: ["POINT", "Lokal"]) },
            privacy: {
                var p = AgentPrivacy()
                p.deviceOnly = MobileSharing.read(file).locked
                return p
            }, agents: { MobileSharing.read(file).access },
            mobile: .init(privateNetwork: { MobileSharing.read(file).privateNetwork }, permits: { resource, id, event, text in
                guard !MobileSharing.read(file).locked else { return false }
                switch resource {
                case .dictation:
                    guard event == .dictationCreated, let entry = Self.match(id, history: history),
                          let (value, _) = Self.shareable(entry) else { return false }
                    return text == .string(value.text)
                case .meeting:
                    guard let locks = try? meetings.loadLockedIDs(), locks[id] == nil,
                          let removed = try? meetings.loadRemovedIDs(), !removed.contains(id),
                          let stored = try? meetings.loadRawStandardThrowing().first(where: { $0.id == id }),
                          let meeting = stored.agentMeeting else { return false }
                    return WebhookPermit.meeting(meeting, event: event) != nil
                case .clip: return false
                }
            }))
        NotificationCenter.default.addObserver(self, selector: #selector(reloadSettings),
                                               name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
    }

    @objc private func reloadSettings() {
        settings = MobileSharing.read(file, mirroringTo: TypingJournalSettings())
    }

    func update(_ change: (inout MobileSharing) -> Void) {
        var next = MobileSharing.read(file, mirroringTo: TypingJournalSettings())
        change(&next)
        do {
            try next.save(file)
            reloadSettings()
            status = nil
        } catch { status = String(localized: "Couldn’t save the change.") }
    }

    @discardableResult
    func configure(url: String, privateNetwork: Bool) -> Bool {
        let url = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard WebhookTargetValidator.mobileTarget(url, privateNetwork: privateNetwork) != nil else {
            status = Self.rejectionMessage(for: url, privateNetwork: privateNetwork)
            return false
        }
        let ref = UUID().uuidString
        guard secrets.setSecret(generateWebhookSecret(), for: ref) else {
            status = String(localized: "The keychain is locked. Unlock your iPhone and try again.")
            return false
        }
        let old = settings.endpoint
        update {
            $0.privateNetwork = privateNetwork
            $0.endpoint = WebhookEndpoint(id: ref, url: url, events: [.dictationCreated, .meetingCompleted, .transcriptReady],
                                          payloadMode: .inline, secretRef: ref)
            $0.push = false
        }
        guard settings.endpoint?.id == ref else {
            secrets.removeSecret(for: ref)
            return false
        }
        if let old { secrets.removeSecret(for: old.secretRef) }
        return true
    }

    func removeTarget() {
        guard let old = settings.endpoint else { return }
        update {
            $0.push = false
            $0.endpoint = nil
            $0.privateNetwork = false
        }
        guard settings.endpoint == nil else { return }
        sleeper?.cancel()
        if !secrets.removeSecret(for: old.secretRef) {
            status = String(localized: "Webhook removed. Its key couldn’t be deleted from the keychain.")
        }
    }

    nonisolated private static func shareable(_ entry: TellHistoryEntry) -> (SyncDictation, WebhookPermit)? {
        guard entry.source == .app,
              let value = SyncDictation(id: id(entry.id), text: entry.text,
                    createdAt: entry.createdAt.timeIntervalSince1970, sourceDevice: .iPhone, context: .standard),
              let permit = WebhookPermit.dictation(value, access: .init(dictations: true, protectedLabels: ["POINT", "Lokal"]))
        else { return nil }
        return (value, permit)
    }

    func dictation(_ entry: TellHistoryEntry) {
        let current = MobileSharing.read(file)
        guard !current.locked, current.syncDictations || current.push,
              let (value, permit) = Self.shareable(entry) else { return }
        if current.syncDictations, let key = sync.key() {
            do { try DictationSync(store: sync, pairedKey: key, syncDictations: { [file] in
                let state = MobileSharing.read(file)
                return state.syncDictations && !state.locked
            }).enqueue(value) } catch { status = String(localized: "Dictation saved only on this iPhone.") }
        }
        if current.push, dispatcher.emit(permit) > 0 { resume() }
    }

    func completed(_ stored: TellMeeting) {
        let current = MobileSharing.read(file)
        guard !current.locked, current.push, let m = stored.agentMeeting else { return }
        for event in [WebhookEvent.meetingCompleted, .transcriptReady] {
            if let permit = WebhookPermit.meeting(m, event: event), dispatcher.emit(permit) > 0 { resume() }
        }
    }

    /// Why an address was refused, in words a person can act on.
    nonisolated static func rejectionMessage(for url: String, privateNetwork: Bool) -> String {
        let lowered = url.lowercased()
        if lowered.isEmpty { return String(localized: "Enter the address that should receive your dictations.") }
        if lowered.hasPrefix("http://") { return String(localized: "Only HTTPS addresses are allowed.") }
        if !privateNetwork, WebhookTargetValidator.mobileTarget(url, privateNetwork: true) != nil {
            return String(localized: "This address is in a private network. Turn on “Allow private network or tailnet” to use it.")
        }
        return String(localized: "Enter a full HTTPS address, such as https://example.com/tell.")
    }

    /// What a test ping's result means, for the line under the button.
    nonisolated static func testMessage(ok: Bool, httpCode: Int?, error: String?) -> String {
        if ok { return String(localized: "Test arrived.") }
        if let httpCode { return String(localized: "Test failed: the address answered with HTTP \(httpCode).") }
        switch error {
        case "device_only": return String(localized: "Test not sent: everything stays on this iPhone right now.")
        case "endpoint_unknown": return String(localized: "Turn on sending to test the address.")
        default: return String(localized: "Test failed: the address couldn’t be reached.")
        }
    }

    func resume() {
        guard !MobileSharing.read(file).config.endpoints.isEmpty else { return }
        requested = true
        sleeper?.cancel()
        guard pump == nil else { return }
        pump = Task {
            defer { pump = nil }
            repeat {
                requested = false
                await dispatcher.deliverDue()
                last = dispatcher.outbox.log(limit: 1).first
                if requested { continue }
                guard !MobileSharing.read(file).config.endpoints.isEmpty,
                      let next = dispatcher.outbox.nextAttempt() else { return }
                let delay = Task<Void, Never> { try? await Task.sleep(for: .seconds(max(0.1, next.timeIntervalSinceNow))) }
                sleeper = delay
                await delay.value
                sleeper = nil
            } while !Task.isCancelled
        }
    }
}
