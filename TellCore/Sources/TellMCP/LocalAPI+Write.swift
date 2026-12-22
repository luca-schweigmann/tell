#if os(macOS)
import CryptoKit
import Foundation
import TellCore
import TellMeetings

extension MeetingOperation {
    var writeParameters: APIObject {
        let string: APIObject = ["type": "string", "minLength": 1]
        let number: APIObject = ["type": "number", "minimum": 0]
        func array(_ item: APIObject) -> APIObject { ["type": "array", "items": item] }
        func objects(_ properties: APIObject, _ required: [String]) -> APIObject {
            array(["type": "object", "properties": properties, "required": required, "additionalProperties": false])
        }
        var fields: APIObject = [
            "title": string, "folders": array(string), "tags": array(string),
            "attendees": objects(["name": string, "email": string, "company": string, "role": string], ["name"]),
            "agent_notes": objects(["id": string, "agent_id": string, "template_id": string, "title": string,
                                    "markdown": string, "segment_refs": array(string)], ["agent_id", "markdown"])
        ]
        if self == .update { fields["id"] = string }
        else {
            fields["external_source_id"] = string
            fields["started"] = number
            fields["duration_sec"] = number
            fields["calendar_event_title"] = string
            fields["calendar_event_id"] = string
            fields["recurring_series_id"] = string
            fields["segments"] = objects(["segment_id": string, "ts_sec": number, "end_sec": number,
                                          "text": string, "speaker": string], ["text", "ts_sec", "end_sec"])
        }
        return fields
    }
}

private struct MeetingWrite: Decodable {
    struct Note: Decodable {
        let id, templateId, title: String?
        let agentId, markdown: String
        let segmentRefs: [String]?
    }
    struct Segment: Decodable {
        let segmentId, speaker: String?
        let tsSec, endSec: Double
        let text: String
    }
    let title, externalSourceId, calendarEventId, calendarEventTitle, recurringSeriesId: String?
    let started, durationSec: Double?
    let folders, tags: [String]?
    let attendees: [Attendee]?
    let agentNotes: [Note]?
    let segments: [Segment]?

    static func parse(_ args: APIObject, op: MeetingOperation, policy: AgentGate) throws -> Self {
        let filter = AgentDictations.ProtectionFilter(access: policy.lists)
        func check(_ value: Any, _ schema: APIObject) throws {
            switch schema["type"] as? String {
            case "object":
                guard let object = value as? APIObject, let properties = schema["properties"] as? APIObject,
                      let required = schema["required"] as? [String], Set(required).isSubset(of: object.keys)
                else { throw APIError.invalid }
                for (key, field) in object {
                    guard let spec = properties[key] as? APIObject else { throw APIError.invalid }
                    try check(field, spec)
                }
            case "array":
                guard let items = value as? [Any], let spec = schema["items"] as? APIObject else { throw APIError.invalid }
                for item in items { try check(item, spec) }
            case "string":
                guard let text = value as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      !text.utf8.contains(0), !filter.isProtected(text) else { throw APIError.invalid }
            case "number":
                guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                      (0...253402300799).contains(n.doubleValue) else { throw APIError.invalid }
            default: throw APIError.invalid
            }
        }
        guard args.count > 1, let schema = op.tool["inputSchema"] as? APIObject else { throw APIError.invalid }
        try check(args, schema)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let input = try decoder.decode(Self.self, from: JSONSerialization.data(withJSONObject: args))
        guard (input.folders?.count ?? 0) <= 32, (input.tags?.count ?? 0) <= 32,
              (input.attendees?.count ?? 0) <= 100, (input.agentNotes?.count ?? 0) <= 32 else { throw APIError.invalid }
        return input
    }

    func imported(id: String) throws -> Meeting {
        guard let title, let externalSourceId else { throw APIError.invalid }
        let start = started.map(Date.init(timeIntervalSince1970:)) ?? Date()
        var ids = Set<String>()
        let transcript = try (segments ?? []).enumerated().map { index, s in
            let key = s.segmentId ?? String(format: "s%03d", index + 1)
            guard ids.insert(key).inserted, s.endSec >= s.tsSec else { throw APIError.invalid }
            let attribution = SpeakerAttribution(speakerId: s.speaker ?? "unknown", label: s.speaker ?? "Unbekannt",
                                                 status: .unknown, evidence: "Import")
            return TranscriptSegment(id: key, source: .room, attribution: attribution, t0: s.tsSec, t1: s.endSec, text: s.text)
        }
        let end = transcript.map(\.t1).max() ?? 0
        let duration = durationSec ?? end
        guard duration >= end, start.timeIntervalSince1970 + duration <= 253402300799 else { throw APIError.invalid }
        var meeting = Meeting(id: id, title: title, startedAt: start, endedAt: start.addingTimeInterval(duration),
                              profile: .privat, consent: .memoryOnly, owner: Attendee(name: "Ich"),
                              calendarEventTitle: calendarEventTitle, segments: transcript)
        meeting.externalSourceId = externalSourceId
        meeting.calendarEventId = calendarEventId
        meeting.recurringSeriesId = recurringSeriesId
        meeting.resultNotice = MeetingResultNotice(meeting: meeting, at: Date())
        return meeting
    }

    func apply(to meeting: inout Meeting, identity: APIIdentity) throws {
        if let title { meeting.title = title }
        if let tags { meeting.tags = tags }
        if let folders { meeting.folders = folders }
        if let attendees { meeting.attendees = attendees }
        guard let agentNotes else { return }
        let valid = Set(meeting.segments.map(\.id))
        var seen = Set<String>()
        for entry in agentNotes {
            guard !meeting.agentNotes.contains(where: { $0.agentId == entry.agentId && $0.ownerTokenId != identity.tokenId })
            else { throw APIError.forbidden }
            let id = entry.id ?? LocalAPI.digest([entry.agentId, entry.templateId ?? ""])
            let refs = entry.segmentRefs ?? []
            guard seen.insert(id).inserted, Set(refs).count == refs.count, Set(refs).isSubset(of: valid) else { throw APIError.invalid }
            let note = AgentNote(id: id, agentId: entry.agentId, templateId: entry.templateId,
                                 title: entry.title ?? entry.agentId, markdown: entry.markdown,
                                 segmentRefs: refs, updatedAt: Date(), ownerTokenId: identity.tokenId)
            if let index = meeting.agentNotes.firstIndex(where: { $0.id == id }) {
                let previous = meeting.agentNotes[index]
                guard previous.ownerTokenId == identity.tokenId else { throw APIError.forbidden }
                guard previous.agentId == entry.agentId else { throw APIError.invalid }
                if previous.title == note.title, previous.markdown == note.markdown,
                   previous.templateId == note.templateId, previous.segmentRefs == refs { continue }
                meeting.agentNotes[index] = note
            } else { meeting.agentNotes.append(note) }
        }
        guard meeting.agentNotes.count <= 32 else { throw APIError.invalid }
        var total = 2 + max(0, meeting.agentNotes.count - 1)
        for note in meeting.agentNotes {
            let size = try MeetingArchive.encoder.encode(note).count
            total += size
            guard size <= 16 * 1024, total <= 128 * 1024 else { throw APIError.invalid }
        }
    }
}

extension LocalAPI {
    fileprivate static func digest(_ values: [String]) -> String {
        SHA256.hash(data: Data(values.joined(separator: "\0").utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func writeMeeting(_ op: MeetingOperation, _ args: APIObject, identity: APIIdentity, mcp: MCPServer) throws -> APIObject {
        let policy = mcp.gate()
        guard policy.isOpen(.meetings) else { throw APIError.missing }
        let id: String
        if op == .update {
            guard let key = args["id"] as? String, MeetingID.isSafe(key),
                  case .granted = mcp.access(key, tool: "tell_get_meeting") else { throw APIError.missing }
            id = key
        } else {
            guard policy.agents.meetings == .on else { throw APIError.missing }
            guard let key = args["external_source_id"] as? String else { throw APIError.invalid }
            id = "import-" + Self.digest([key])
        }
        let input = try MeetingWrite.parse(args, op: op, policy: policy)
        try tokens.authorizeNotes(Set(input.agentNotes?.map(\.agentId) ?? []), for: identity)
        var changed = false
        do {
            let saved = try archive.editStandard(id) { current in
                let shares = try base.shares.checkedRecords()
                guard policy == gate(shares: shares), policy == mcp.gate(),
                      try !cleanup.heldFromMirroring().contains(id), try !cleanup.database.hasProtectedCopy(id)
                else { throw APIError.missing }
                var meeting: Meeting
                if let current {
                    guard policy.meeting(current, shares[id]) else { throw APIError.missing }
                    if op == .importMeeting {
                        guard current.externalSourceId == input.externalSourceId else { throw APIError.missing }
                        return nil
                    }
                    guard current.endedAt != nil, !archive.isProcessing(id) else { throw APIError.conflict }
                    meeting = current
                } else {
                    guard op == .importMeeting, shares[id] == nil, try cleanup.database.meeting(id) == nil
                    else { throw APIError.missing }
                    meeting = try input.imported(id: id)
                }
                try input.apply(to: &meeting, identity: identity)
                guard policy.meeting(meeting, shares[id]) else { throw APIError.missing }
                if let current, current.attendees == meeting.attendees, current.agentNotes == meeting.agentNotes,
                   current.title == meeting.title, current.tags == meeting.tags, current.folders == meeting.folders {
                    return nil
                }
                changed = true
                return meeting
            }
            guard let saved else { throw APIError.missing }
            try cleanup.mirrorStandard(id) { current in
                let shares = try base.shares.checkedRecords()
                return policy == gate(shares: shares) && policy == mcp.gate() && policy.meeting(current, shares[id])
            }
            if changed {
                if home == TellHome.url {
                    DistributedNotificationCenter.default().postNotificationName(
                        .init("app.usetell.Tell.meetingsChanged"), object: nil, userInfo: nil, deliverImmediately: true)
                }
                if op == .importMeeting, let permit = WebhookPermit.meeting(saved, event: .meetingCreated) {
                    hooks.emit(permit)
                }
            }
            return ["id": id, "ok": true]
        } catch let error as APIError { throw error }
        catch { throw APIError.missing }
    }
}
#endif
