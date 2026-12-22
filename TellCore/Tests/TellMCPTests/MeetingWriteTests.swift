#if os(macOS)
import Foundation
import os
import Testing
import TellCore
import TellMeetings
@testable import TellMCP

private extension APIFixture {
    func patch(_ token: String, _ args: APIObject, id: String = "sample") async throws -> HTTPResponse {
        let post = try request("/v1/meetings/" + id, token, body: args)
        return await api.handle(HTTPRequest(method: "PATCH", target: post.target, headers: post.headers, body: post.body),
                                authority: post.headers["host"]!)
    }
}

final class RetryProbe: WebhookHTTPTransport, Sendable {
    let count = OSAllocatedUnfairLock(initialState: 0)
    let clock = OSAllocatedUnfairLock(initialState: Date())
    func send(_ request: WebhookRequest) async throws -> WebhookResponse {
        let envelope = try JSONDecoder().decode(WebhookEnvelope.self, from: request.body)
        #expect(envelope.payloadMode == .idOnly && envelope.data == ["resource": .string("meeting")])
        count.withLock { $0 += 1 }
        return WebhookResponse(statusCode: 503)
    }

    func dispatcher(_ f: APIFixture, outbox: WebhookOutbox? = nil, dns: @escaping WebhookHostResolver = { _ in ["93.184.216.34"] }) -> WebhookDispatcher {
        let endpoint = WebhookEndpoint(id: "probe", url: "https://hooks.example.org", events: [.meetingCreated, .meetingUpdated, .meetingDeleted],
                                       payloadMode: .inline, enabled: true, secretRef: "ref")
        return WebhookDispatcher(outbox: outbox ?? f.api.hooks.outbox, secrets: InMemoryWebhookSecretStore(["ref": Data(repeating: 9, count: 32)]),
            transport: self, config: { WebhookConfig(sourceDevice: "test", endpoints: [endpoint]) },
            access: { MCPAccessSettings.load(from: f.listsURL) }, privacy: { f.privacy.load() }, archive: f.archive,
            agents: { f.access.load() }, resolver: dns, now: { self.clock.withLock { $0 } })
    }
}

struct MeetingWriteTests {
    enum Action {
        case selected(Bool), human, markerOnly
        case create(APIFixture.Profile), patch(String, Bool), importKey(String, Bool), device, read, delete, retry(Bool)
    }

    private func run(_ actions: [Action]) async throws -> String? {
        let f = try APIFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let reader = try f.api.tokens.create([.meetings, .mcp])
        let writer = try f.api.tokens.create([.writeMeetings, .mcp])
        let marker = try f.api.tokens.create([.markers, .mcp])
        var profile: APIFixture.Profile? = .standard
        var locked = false
        var imports = [String: String]()
        for action in actions {
            let visible = !locked && profile == .standard
            switch action {
            case .selected(let shared):
                guard !locked else { continue }
                let id = shared ? "chosen" : "private"
                try f.save(.standard, id: id)
                let meeting = try #require(f.archive.meeting(id))
                if shared { _ = try f.shares.share(meeting).get() }
                try f.access.update { $0.meetings = .selected; $0.meetingEvents = true }
                let status = shared ? 200 : 404
                guard try await f.send("/v1/meetings/" + id, reader).status == status,
                      try await f.patch(writer, ["title": "Selected"], id: id).status == status else { return "selection" }
                let dispatcher = RetryProbe().dispatcher(f, outbox: WebhookOutbox(url: f.home.appendingPathComponent("selection.db")))
                let permit = try #require(WebhookPermit.meeting(meeting, event: .meetingUpdated))
                guard dispatcher.emit(permit) == (shared ? 1 : 0) else { return "selection event" }
                try f.setAccess(true)
            case .markerOnly:
                let fields = ["title": "Denied", "external_source_id": "denied"]
                guard try await f.patch(marker, ["title": "Denied"]).status == 403,
                      try await f.send("/v1/meetings/import", marker, body: fields).status == 403,
                      try await f.send("/mcp", marker, body: f.rpc("import_meeting", fields)).status == 403,
                      try await f.send("/mcp", marker, body: f.rpc("update_meeting", ["id": "sample", "title": "Denied"])).status == 403
                else { return "marker scope" }
            case .human:
                guard visible, var old = f.archive.meeting("sample") else { continue }
                let note = ["agent_id": "ben", "markdown": "Draft", "segment_refs": ["s01"]] as APIObject
                guard try await f.patch(writer, ["title": "Agent", "agent_notes": [note]]).status == 200 else { return "agent edit" }
                old.title = "Editor"
                old.folders = ["Folder"]
                old.tags = ["Tag"]
                guard f.archive.save(old), let saved = f.archive.meeting(old.id), saved.title == old.title,
                      saved.tags == old.tags, saved.folders == old.folders, saved.agentNotes.first?.markdown == "Draft"
                else { return "human edit" }
            case .create(let p):
                try f.save(p)
                profile = p
            case .device:
                locked.toggle()
                try f.privacy.update { $0.deviceOnly = locked }
            case .read:
                let rest = try await f.send("/v1/meetings/sample", reader)
                let rpc = try await f.send("/mcp", reader, body: f.rpc("get_meeting", ["id": "sample"]))
                if visible {
                    guard rest.status == 200, String(decoding: rpc.body, as: UTF8.self).contains("VisibleTranscript") else { return "read" }
                } else {
                    let absent = try await f.send("/mcp", reader, body: f.rpc("get_meeting", ["id": "absent"]))
                    guard rest.status == 404, rest.body.isEmpty, rpc.body == absent.body,
                          String(decoding: rpc.body, as: UTF8.self).contains("-32002") else { return "read oracle" }
                }
            case .patch(let field, let write):
                let before = f.archive.meeting("sample")
                let bytes = try? Data(contentsOf: f.archive.url("sample"))
                let note: APIObject = ["agent_id": "ben", "markdown": "Summary", "segment_refs": ["s01"]]
                let fields: APIObject = ["title": "Edited", "folders": ["A", " a "], "tags": ["X", "x"], "agent_notes": [note]]
                let response = try await f.patch(write ? writer : reader, [field: fields[field]!])
                guard response.status == (!write ? 403 : visible ? 200 : 404) else { return "PATCH status \(response.status)" }
                if !visible || !write {
                    guard response.body.isEmpty, bytes == (try? Data(contentsOf: f.archive.url("sample"))) else { return "denied write" }
                } else {
                    guard let saved = f.archive.meeting("sample"), saved.notes == before?.notes, saved.segments == before?.segments,
                          saved.profile == before?.profile else { return "human data changed" }
                    switch field {
                    case "title" where saved.title != "Edited": return "title"
                    case "folders" where saved.folders != ["A"]: return "folders"
                    case "tags" where saved.tags != ["X"]: return "tags"
                    case "agent_notes" where saved.agentNotes.map(\.segmentRefs) != [["s01"]]: return "evidence"
                    default: break
                    }
                }
            case .importKey(let key, let write):
                let result = try await f.send("/v1/meetings/import", write ? writer : reader, body: ["external_source_id": key, "title": "External"])
                guard result.status == (!write ? 403 : locked ? 404 : 200) else { return "import status \(result.status)" }
                if write && !locked {
                    let object = try JSONSerialization.jsonObject(with: result.body) as? APIObject
                    guard let id = object?["id"] as? String, imports[key] == nil || imports[key] == id else { return "identity" }
                    imports[key] = id
                }
                guard f.archive.load().filter({ $0.externalSourceId != nil }).count == imports.count else { return "duplicate" }
            case .delete:
                try f.archive.remove("sample")
                profile = nil
            case .retry(let deleted):
                guard visible, let m = f.archive.meeting("sample") else { continue }
                let probe = RetryProbe()
                let dispatcher = probe.dispatcher(f)
                let permit: WebhookPermit
                if deleted {
                    guard let proof = f.api.cleanup.delete(m.id, exportFolder: nil).deletion else { return "missing deletion" }
                    permit = .deleted(proof)
                } else {
                    guard let update = WebhookPermit.meeting(m, event: .meetingUpdated) else { return "missing update" }
                    permit = update
                }
                guard dispatcher.emit(permit) == 1, await dispatcher.deliverDue().retrying == 1 else { return "retry control" }
                try f.save(.point)
                profile = .point
                probe.clock.withLock { $0 = $0.addingTimeInterval(600) }
                guard await dispatcher.deliverDue().cancelled == 1, probe.count.withLock({ $0 }) == 1,
                      dispatcher.emit(permit) == 0 else { return "locked retry" }
                if deleted {
                    try f.save(.standard)
                    _ = try f.shares.share(try #require(f.archive.meeting("sample"))).get()
                    profile = .standard
                }
            }
        }
        return nil
    }

    @Test func writeStateMachine() async throws {
        for seed in UInt64(1)...24 {
            var state = seed
            var trace: [Action] = [.markerOnly, .selected(false), .selected(true), .human,
                                   .patch("title", false), .patch("agent_notes", true), .read, .retry(seed.isMultiple(of: 2)),
                                   .read, .patch("tags", true), .importKey("a", true), .importKey("a", true), .importKey("b", false)]
            for p in APIFixture.Profile.allCases { trace += [.create(p), .patch("folders", true), .read] }
            let pool: [Action] = [.markerOnly, .selected(false), .selected(true), .human, .device, .create(.standard), .create(.kunde), .create(.point), .create(.local),
                                  .read, .delete, .importKey("a", true), .patch("agent_notes", false),
                                  .patch("tags", true), .patch("title", true), .patch("agent_notes", true)]
            for _ in 0..<24 {
                state = state &* 6364136223846793005 &+ 1442695040888963407
                trace.append(pool[Int((state >> 32) % UInt64(pool.count))])
            }
            guard let problem = try await run(trace) else { continue }
            var priorCount: Int
            repeat {
                priorCount = trace.count
                for index in trace.indices.reversed() {
                    var candidate = trace
                    candidate.remove(at: index)
                    if try await run(candidate) == problem { trace = candidate }
                }
            } while trace.count < priorCount
            Issue.record("seed \(seed), \(problem), shrunk to \(trace)")
            return
        }
    }

    @Test func selectedEventsRequireAnActiveShare() throws {
        let f = try APIFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let dispatcher = RetryProbe().dispatcher(f)
        try f.access.update { $0.meetings = .selected; $0.meetingEvents = true }
        try f.save(.standard, id: "unshared")
        for id in ["unshared", "sample"] {
            let expected = id == "sample" ? 1 : 0
            let meeting = try #require(f.archive.meeting(id))
            for event in [WebhookEvent.meetingCreated, .meetingUpdated] {
                let permit = try #require(WebhookPermit.meeting(meeting, event: event))
                #expect(dispatcher.emit(permit) == expected)
            }
            let proof = f.api.cleanup.delete(id, exportFolder: nil).deletion
            #expect((proof.map { dispatcher.emit(.deleted($0)) } ?? 0) == expected)
        }
    }

    @Test func queuedDeletionLosesWholeAreaPermission() async throws {
        let f = try APIFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let probe = RetryProbe()
        let dispatcher = probe.dispatcher(f)
        try f.save(.standard, id: "unshared")
        let proof = try #require(f.api.cleanup.delete("unshared", exportFolder: nil).deletion)
        #expect(dispatcher.emit(.deleted(proof)) == 1)
        try f.access.update { $0.meetings = .selected; $0.meetingEvents = true }
        #expect(dispatcher.emit(.deleted(proof)) == 0)
        #expect(await dispatcher.deliverDue().cancelled == 1)
        #expect(probe.count.withLock { $0 } == 0)
    }

    @Test func staleEditorKeepsHumanMetadataAndAgentNotes() async throws {
        let f = try APIFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let token = try f.api.tokens.create([.writeMeetings])
        var old = try #require(f.archive.meeting("sample"))
        let note = ["agent_id": "one", "markdown": "Summary"]
        try #require(try await f.patch(token, ["agent_notes": [note], "title": "Agent"]).status == 200)
        old.title = "Human"
        old.tags = ["New"]
        old.folders = ["Work"]
        old.attendees = [Attendee(name: "Sam")]
        try #require(f.archive.save(old))
        let saved = try #require(f.archive.meeting(old.id))
        #expect(saved.title == old.title && saved.tags == old.tags && saved.folders == old.folders)
        #expect(saved.attendees == old.attendees)
        #expect(saved.agentNotes.map(\.markdown) == ["Summary"])
    }

    @Test func boundTokenChecksIdentityOnBothTransports() async throws {
        let f = try APIFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let token = try f.api.tokens.create([.writeMeetings, .mcp, .meetings], agentId: "ben")
        let other = try f.api.tokens.create([.writeMeetings, .mcp], agentId: "ben")
        let fields = ["agent_notes": [["agent_id": "ben", "markdown": "First"]]]
        #expect(try await f.patch(token, fields).status == 200)
        let saved = try #require(f.archive.meeting("sample"))
        #expect(saved.agentNotes.first?.ownerTokenId == String(token.prefix(36)))
        let unbound = try f.api.tokens.create([.writeMeetings])
        try f.save(.standard, id: "another")
        #expect(try await f.patch(unbound, fields, id: "another").status == 403)
        #expect(try await f.patch(token, fields, id: "another").status == 200)
        let forged = ["agent_id": "someone", "markdown": "Other"]
        #expect(try await f.patch(token, ["agent_notes": [forged]]).status == 403)
        let call = f.rpc("update_meeting", ["id": "sample", "agent_notes": fields["agent_notes"]!])
        #expect(try await f.send("/mcp", other, body: call).status == 403)
        let read = try await f.send("/v1/meetings/sample", token)
        #expect(!String(decoding: read.body, as: UTF8.self).contains(token.prefix(36)))
        let file = f.api.tokens.directory.appendingPathComponent(String(token.prefix(36)))
        var grant = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? APIObject)
        grant["agentId"] = "someone"
        try JSONSerialization.data(withJSONObject: grant).write(to: file)
        #expect(try await f.send("/v1/health", token).status == 401)
    }

    @Test func noteOwnerAndAtomicLimits() async throws {
        let f = try APIFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let writer = try f.api.tokens.create([.writeMeetings])
        let other = try f.api.tokens.create([.writeMeetings, .mcp])
        func note(_ i: Int, _ text: String) -> [String: String] {
            ["id": "n\(i)", "agent_id": "one", "markdown": text]
        }
        #expect(try await f.patch(writer, ["agent_notes": [note(0, "First")]]).status == 200)
        for i in [0, 1] {
            #expect(try await f.patch(other, ["agent_notes": [note(i, "Other")]]).status == 403)
        }
        let large = String(repeating: "ü", count: 8193)
        let invalid: [APIObject] = [
            ["agent_notes": [note(0, large)]],
            ["folders": Array(repeating: "A", count: 33)],
            ["tags": Array(repeating: "A", count: 33)],
            ["attendees": Array(repeating: ["name": "Sam"], count: 101)],
            ["agent_notes": (1...32).map { note($0, "More") }],
            ["agent_notes": (1...9).map { note($0, String(repeating: "a", count: 15000)) }]
        ]
        for fields in invalid {
            #expect(try await f.patch(writer, fields).status == 400)
        }
        let saved = try #require(f.archive.meeting("sample"))
        #expect(saved.agentNotes.count == 1 && saved.agentNotes.first?.markdown == "First")
        let text = String(repeating: "a", count: 15000)
        for start in [1, 5] {
            let batch = (start..<(start + 4)).map { note($0, text) }
            #expect(try await f.patch(writer, ["agent_notes": batch]).status == 200)
        }
        #expect(try await f.patch(writer, ["agent_notes": [note(9, text)], "title": "Rejected"]).status == 400)
        #expect(f.archive.meeting("sample")?.title == saved.title)
        #expect(f.archive.meeting("sample")?.agentNotes.count == 9)
    }

    @Test func importAndBackgroundEditReachDatabase() async throws {
        let f = try APIFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let token = try f.api.tokens.create([.writeMeetings])
        let fields = ["external_source_id": "background", "title": "Imported"]
        let response = try await f.send("/v1/meetings/import", token, body: fields)
        let object = try JSONSerialization.jsonObject(with: response.body) as? APIObject
        let id = try #require(object?["id"] as? String)
        let db = f.api.cleanup.database
        #expect(try db.meeting(id)?.title == "Imported")
        #expect(try await f.patch(token, ["title": "Edited"], id: id).status == 200)
        #expect(try db.meeting(id)?.title == "Edited")
        try f.privacy.update { $0.deviceOnly = true }
        #expect(try await f.patch(token, ["title": "Hidden"], id: id).status == 404)
        #expect(try db.meeting(id)?.title == "Edited")
    }

    @Test func heldOrProtectedMeetingsStayOutOfStandardDatabase() async throws {
        let f = try APIFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let writer = try f.api.tokens.create([.writeMeetings])
        let db = f.api.cleanup.database
        try f.save(.standard, id: "held")
        try f.api.cleanup.recordSyncDeletes(["held"], exportFolder: nil)
        var protected = try #require(f.archive.meeting("sample"))
        protected.profile = .point
        try db.save(protected)
        for id in ["sample", "held"] {
            #expect(try await f.patch(writer, ["title": "Denied"], id: id).status == 404)
            #expect(try !db.hasStandardCopy(id))
        }
        #expect(try db.hasProtectedCopy("sample"))
    }

    @Test func partialDetailsAndEarlyImportScope() async throws {
        let f = try APIFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let token = try f.api.tokens.create([.markers, .mcp])
        let denied = try await f.send("/v1/meetings/import?test=1", token, body: [:], extra: ["content-type": "text/plain"])
        #expect(denied.status == 403)
        let data = try MeetingArchive.encoder.encode(try #require(f.archive.meeting("sample")))
        var raw = try #require(JSONSerialization.jsonObject(with: data) as? APIObject)
        raw["details"] = ["externalSourceId": "old"]
        let restored = try MeetingArchive.decoder.decode(Meeting.self, from: JSONSerialization.data(withJSONObject: raw))
        #expect(restored.folders.isEmpty && restored.tags.isEmpty && restored.agentNotes.isEmpty)
        #expect(restored.externalSourceId == "old")
    }

    @Test func rejectedChangesAndLockedReimport() async throws {
        let f = try APIFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let token = try f.api.tokens.create([.writeMeetings, .mcp])
        let url = "/v1/meetings/import"
        let fields: APIObject = ["title": "Workshop", "external_source_id": "granola-1"]
        let result = try await f.send("/mcp", token, body: f.rpc("import_meeting", fields))
        #expect(String(decoding: result.body, as: UTF8.self).contains("import-"))
        let imported = try #require(f.archive.load().first(where: { $0.externalSourceId != nil }))
        try f.save(.kunde, id: imported.id)
        #expect(try await f.send(url, token, body: fields).status == 404)
        #expect(f.archive.meeting(imported.id)?.profile == .kunde)
        for key in ["notes", "privateNotes", "privacy", "profile", "transcript", "source"] {
            #expect(try await f.patch(token, [key: "standard"]).status == 400)
            #expect(try await f.send(url, token, body: fields.merging([key: "standard"]) { _, new in new }).status == 400)
        }
        for word in ["Lokal", "POINT", "Kunde"] {
            #expect(try await f.send(url, token, body: ["external_source_id": "new", "title": word]).status == 400)
        }
        #expect(try await f.patch(token, ["agent_notes": [["agent_id": "ben", "markdown": "A", "segment_refs": ["missing"]] as APIObject]]).status == 400)
        f.incognito.withLock { $0 = true }
        #expect(try await f.patch(token, ["title": "Edited"]).status == 404)
        f.incognito.withLock { $0 = false }
    }

    @Test(arguments: APIFixture.ConfigFile.allCases)
    func corruptConfig(_ file: APIFixture.ConfigFile) async throws {
        let f = try APIFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let token = try f.api.tokens.create([.writeMeetings, .meetings])
        let m = try #require(f.archive.meeting("sample"))
        let probe = RetryProbe()
        let dispatcher = probe.dispatcher(f)
        let permit = try #require(WebhookPermit.meeting(m, event: .meetingUpdated))
        #expect(dispatcher.emit(permit) == 1)
        try f.corrupt(file)
        #expect(try await f.patch(token, ["title": "Edited"]).status == 404)
        #expect(try await f.send("/v1/meetings/sample", token).status == 404)
        #expect(try await f.send("/v1/meetings/import", token, body: ["title": "Test", "external_source_id": "abc"]).status == 404)
        #expect(dispatcher.emit(permit) == 0)
        _ = await dispatcher.deliverDue()
        #expect(probe.count.withLock { $0 } == 0)
    }

    @Test func compatibilityAndConcurrentImport() async throws {
        let f = try APIFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let token = try f.api.tokens.create([.writeMeetings])
        var old = try #require(f.archive.meeting("sample"))
        #expect(old.agentNotes.isEmpty && old.tags.isEmpty && old.folders.isEmpty && old.calendarEventId == nil)
        let input = ["agent_id": "one", "markdown": "Summary"]
        #expect(try await f.patch(token, ["agent_notes": [input], "title": "Updated"]).status == 200)
        old.notes[0].text = "edited by the user"
        try #require(f.archive.save(old))
        let saved = try #require(f.archive.meeting(old.id))
        let restored = try #require(MeetingDatabase.meeting(MeetingDatabase.record(saved)))
        #expect(restored.notes == old.notes && restored.title == "Updated")
        #expect(restored.agentNotes.map(\.markdown) == ["Summary"])
        let ids = try await withThrowingTaskGroup(of: String.self) { tasks in
            for _ in 0..<8 {
                tasks.addTask {
                    let response = try await f.send("/v1/meetings/import", token, body: ["title": "One", "external_source_id": "parallel"])
                    let result = try JSONSerialization.jsonObject(with: response.body) as? [String: Any]
                    return try #require(result?["id"] as? String)
                }
            }
            var ids = Set<String>()
            for try await id in tasks { ids.insert(id) }
            return ids
        }
        #expect(ids.count == 1)
        #expect(f.archive.load().filter { $0.externalSourceId == "parallel" }.count == 1)
    }

    @Test func writeEventsAndExclusions() async throws {
        let f = try APIFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let probe = RetryProbe()
        let hooks = probe.dispatcher(f)
        let api = LocalAPI(home: f.home, archive: f.archive, config: f.config, hooks: hooks, incognito: { false })
        let token = try api.tokens.create([.writeMeetings, .mcp])
        for _ in 0..<2 {
            let update = f.rpc("update_meeting", ["id": "sample", "title": "New"])
            let create = f.rpc("import_meeting", ["external_source_id": "event", "title": "New"])
            for call in [update, create] {
                let request = try f.request("/mcp", token, body: call)
                let response = await api.handle(request, authority: "127.0.0.1:10000")
                #expect(response.status == 200)
            }
        }
        #expect(hooks.outbox.log().map(\.event).sorted() == ["meeting.created"])
        let sample = try #require(f.archive.meeting("sample"))
        #expect(hooks.emit(try #require(.meeting(sample, event: .meetingUpdated))) == 1)
        try #require(f.shares.exclude(sample))
        #expect(try await f.patch(token, ["title": "Denied"]).status == 404)
        #expect(f.api.cleanup.delete(sample.id, exportFolder: nil).deletion == nil)
        let run = await hooks.deliverDue()
        #expect(run.cancelled == 1 && run.retrying == 1)
        #expect(probe.count.withLock { $0 } == 1)
        for p in [APIFixture.Profile.point, .kunde, .local] {
            try f.save(p, id: "locked")
            #expect(f.api.cleanup.delete("locked", exportFolder: nil).deletion == nil)
        }
    }

    @Test func lockDuringDNS() async throws {
        for deleted in [false, true] {
            let f = try APIFixture()
            defer { try? FileManager.default.removeItem(at: f.home) }
            let probe = RetryProbe()
            let dispatcher = probe.dispatcher(f) { _ in
                try? f.privacy.update { $0.deviceOnly = true }
                return ["93.184.216.34"]
            }
            let m = try #require(f.archive.meeting("sample"))
            let permit: WebhookPermit
            if deleted { permit = .deleted(try #require(f.api.cleanup.delete(m.id, exportFolder: nil).deletion)) }
            else { permit = try #require(.meeting(m, event: .meetingUpdated)) }
            #expect(dispatcher.emit(permit) == 1)
            #expect(await dispatcher.deliverDue().cancelled == 1)
            #expect(probe.count.withLock { $0 } == 0)
        }
    }
}
#endif
