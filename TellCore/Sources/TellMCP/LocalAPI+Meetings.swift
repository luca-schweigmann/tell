#if os(macOS)
import Foundation
import TellCore
import TellMeetings

enum MeetingOperation: String, CaseIterable {
    case list = "list_meetings", status = "get_recording_status", search = "search_meetings"
    case detail = "get_meeting", transcript = "get_transcript", mark = "add_meeting_marker"

    case update = "update_meeting", importMeeting = "import_meeting"

    var scope: APIScope {
        switch self {
        case .mark: .markers
        case .update, .importMeeting: .writeMeetings
        default: .meetings
        }
    }

    var required: [String] {
        switch self {
        case .list, .status: []
        case .update: ["id"]
        case .importMeeting: ["external_source_id", "title"]
        default: parameters.keys.sorted()
        }
    }

    var parameters: APIObject {
        let string = ["type": "string", "minLength": 1] as APIObject
        switch self {
        case .status: return [:]
        case .list: return ["folder": string, "tag": string]
        case .update, .importMeeting: return writeParameters
        case .detail, .transcript: return ["id": string]
        case .search: return ["q": string]
        case .mark: return ["id": string, "ts_sec": ["type": "number", "minimum": 0] as APIObject,
                            "text": ["type": "string", "minLength": 1, "maxLength": 500] as APIObject]
        }
    }

    var tool: APIObject {
        let schema: APIObject = ["type": "object", "properties": parameters, "required": required,
                                 "additionalProperties": false]
        let annotations: APIObject = scope != .meetings ? ["readOnlyHint": false, "destructiveHint": false,
                                                     "idempotentHint": true, "openWorldHint": false] : MCPServer.readOnly
        return ["name": rawValue, "inputSchema": schema, "annotations": annotations]
    }
}

extension LocalAPI {
    func meetingOperation(_ op: MeetingOperation, args: APIObject, identity: APIIdentity, mcp: MCPServer) throws -> APIObject {
        if op.scope == .writeMeetings { return try writeMeeting(op, args, identity: identity, mcp: mcp) }
        guard Set(args.keys).isSubset(of: op.parameters.keys), Set(op.required).isSubset(of: args.keys)
        else { throw APIError.invalid }
        switch op {
        case .list:
            guard args.values.allSatisfy({ ($0 as? String)?.isEmpty == false }) else { throw APIError.invalid }
            let folder = (args["folder"] as? String)?.lowercased()
            let tag = (args["tag"] as? String)?.lowercased()
            return ["meetings": try mcp.filtered([:]).filter { m in
                (folder == nil || m.folders.contains { $0.lowercased() == folder }) &&
                (tag == nil || m.tags.contains { $0.lowercased() == tag })
            }.map(header)]
        case .update, .importMeeting: throw APIError.invalid
        case .status:
            var recording = false, processing = false
            for meeting in mcp.visibleMeetings() {
                if archive.isProcessing(meeting.id) { processing = true }
                else if meeting.endedAt == nil { recording = true }
            }
            return ["recording": recording, "processing": processing]
        case .search:
            guard let q = args["q"] as? String else { throw APIError.invalid }
            let terms = q.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
            guard !terms.isEmpty else { throw APIError.invalid }
            var hits = [APIObject]()
            for m in try mcp.filtered([:]) {
                func consider(_ field: String, _ ts: Double, _ text: String) {
                    let folded = text.lowercased()
                    guard terms.allSatisfy(folded.contains) else { return }
                    hits.append(["meeting_id": m.id, "field": field, "ts_sec": ts, "quote": text])
                }
                consider("title", 0, m.title)
                for s in m.segments where hits.count < 50 { consider("transcript", s.t0, s.text) }
                for n in m.notes where hits.count < 50 { consider("note", n.typedAtOffset, n.text) }
                for marker in m.markers where marker.kind == .highlight && hits.count < 50 {
                    consider("marker", marker.t, marker.detail)
                }
                if hits.count == 50 { break }
            }
            return ["count": hits.count, "hits": hits]
        case .detail, .transcript, .mark:
            guard let id = args["id"] as? String, MeetingID.isSafe(id),
                  case .granted(let m) = mcp.access(id, tool: "tell_get_meeting") else { throw APIError.missing }
            if op == .mark { return try addMarker(id, args, mcp: mcp) }
            let segments: [APIObject] = m.segments.map {
                ["segment_id": $0.id, "ts_sec": $0.t0, "end_sec": $0.t1, "speaker": $0.attribution.label, "text": $0.text]
            }
            if op == .transcript { return ["id": id, "segments": segments] }
            var result = header(m)
            result["segments"] = segments
            let encoder = JSONEncoder()
            encoder.keyEncodingStrategy = .convertToSnakeCase
            encoder.dateEncodingStrategy = .iso8601
            result["attendees"] = try JSONSerialization.jsonObject(with: encoder.encode(m.attendees))
            let notes = try JSONSerialization.jsonObject(with: encoder.encode(m.agentNotes)) as? [APIObject]
            result["agent_notes"] = notes?.map { $0.filter { $0.key != "owner_token_id" } }
            result["calendar_event_id"] = m.calendarEventId
            result["calendar_event_title"] = m.calendarEventTitle
            result["recurring_series_id"] = m.recurringSeriesId
            result["external_source_id"] = m.externalSourceId
            result["notes"] = m.notes.map { ["id": $0.id, "text": $0.text, "anchor_sec": $0.typedAtOffset] as APIObject }
            result["markers"] = m.markers.filter { $0.kind == .highlight }.map { ["ts_sec": $0.t, "text": $0.detail] as APIObject }
            return result
        }
    }

    private func header(_ m: Meeting) -> APIObject {
        let notice = m.resultNotice
        let phase = archive.isProcessing(m.id) ? "transcribing" : m.endedAt == nil ? "recording" : notice?.phase.rawValue
        let ready = phase == "ready" ? notice?.changedAtMS : nil
        return ["id": m.id, "title": m.title, "folders": m.folders, "tags": m.tags,
                "source": m.externalSourceId == nil ? "capture" : "import", "privacy": "standard", "started": m.startedAt.timeIntervalSince1970,
                "duration_sec": (m.endedAt ?? Date()).timeIntervalSince(m.startedAt),
                "finished": m.endedAt != nil && phase != "transcribing",
                "phase": phase as Any? ?? NSNull(), "ready_at_ms": ready as Any? ?? NSNull()]
    }
}
#endif
