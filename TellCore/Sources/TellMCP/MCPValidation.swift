import CoreFoundation
import Foundation
import TellClips
import TellCore
import TellMeetings

/// Normalize only documented arguments. The schemas remain canonical; compatibility aliases never grant access.
enum MCPValidation {
    struct Failure: Error {
        let tool: String
        let category: String
        let param: String?
        let message: String
    }

    static let filters = ["since": ["from", "after", "start_date"],
                          "until": ["to", "before", "end_date"],
                          "limit": ["max_results", "count", "top_k"]]
    static let searches = ["query": ["q", "search", "term"], "fields": ["field"]]
    static let aliases: [String: [String: [String]]] = [
        "tell_get_meeting": ["id": ["meeting_id", "meetingId", "meetingID"],
                             "include_transcript": ["includeTranscript", "transcript"]],
        "tell_quote": ["meeting_id": ["meetingId", "id"], "segment_id": ["segmentId", "ref_id", "refId", "segment"]],
        "tell_list_meetings": filters, "tell_list_clips": filters,
        "tell_search_meetings": filters.merging(searches) { a, _ in a },
        "tell_search_clips": filters.merging(searches) { a, _ in a },
        "tell_get_clip_frame": ["clip_id": ["clipId", "id"], "timestamp_s": ["timestamp", "t", "time_s", "seconds", "second"],
                                "max_width": ["maxWidth", "width"]],
        "tell_get_clip": ["clip_id": ["clipId", "id"]],
        "tell_search_dictations": ["query": ["q", "search", "term"], "since": filters["since"]!, "until": filters["until"]!,
                                   "limit": ["max_results", "count", "top_k"]],
    ]

    static var toolNames: [String] { MCPServer.tools.compactMap { $0["name"] as? String }.sorted() }
    static func schema(_ tool: String) -> [String: Any]? {
        MCPServer.tools.first { $0["name"] as? String == tool }?["inputSchema"] as? [String: Any]
    }
    static func properties(_ tool: String) -> [String: Any] { schema(tool)?["properties"] as? [String: Any] ?? [:] }

    // Arbitrary caller-supplied key names can themselves contain personal data. Only known keys may be logged.
    static var logKeys: Set<String> {
        Set(toolNames.flatMap { Array(properties($0).keys) } +
            aliases.values.flatMap { $0.values.flatMap { $0 } } +
            ["playback", "include_protected", "protected", "revision", "name", "arguments"])
    }

    static func hint(_ tool: String, frameExample: String? = nil) -> String {
        guard schema(tool) != nil else {
            return "Gültige Parameter für tools/call: name, arguments. Gültige Tools: \(toolNames.joined(separator: ", ")). Beispiel: {\"name\":\"tell_list_meetings\",\"arguments\":{}}"
        }
        let props = properties(tool)
        let allowed = props.keys.sorted().map { key -> String in
            let p = props[key] as? [String: Any] ?? [:]
            let values = (p["enum"] as? [String]) ?? (p["items"] as? [String: Any])?["enum"] as? [String]
            if let values { return "\(key) (\(values.joined(separator: ", ")))" }
            if key == "since" || key == "until" {
                return "\(key) (ISO 8601: YYYY-MM-DD oder YYYY-MM-DDTHH:MM:SSZ" + (["tell_search_dictations", "tell_search"].contains(tool) ? ", oder relativ wie 24h, 7d" : "") + ")"
            }
            if key == "include_transcript" { return "\(key) (true, false)" }
            if key == "timestamp_s" { return "\(key) (Sekunden ab Ausschnitt-Beginn, ≥ 0)" }
            if let min = p["minimum"] as? Int, let max = p["maximum"] as? Int { return "\(key) (\(min) bis \(max))" }
            return key
        }
        let example = exampleArguments(tool, frameExample: frameExample)
        return "Gültige Parameter: \(allowed.isEmpty ? "keine" : allowed.joined(separator: ", ")). Beispiel: \(example)"
    }

    static func exampleArguments(_ tool: String, frameExample: String? = nil) -> String {
        switch tool {
        case "tell_get_meeting": #"{"id":"<meeting_id>"}"#
        case "tell_quote": #"{"meeting_id":"<id>","segment_id":"s02"}"#
        case "tell_search_meetings", "tell_search_clips": #"{"query":"Begriff"}"#
        case "tell_get_clip_frame": frameExample ?? #"{"clip_id":"<uuid>","timestamp_s":1.5}"#
        case "tell_get_clip": #"{"clip_id":"<uuid>"}"#
        case "tell_search_dictations": #"{"query":"Begriff","since":"7d","limit":10}"#
        default: "{}"
        }
    }

    static func failure(_ tool: String, _ category: String, _ param: String? = nil) -> Failure {
        let safeTool = toolNames.contains(tool) ? tool : "unknown"
        if param == "arguments" && category == "invalid_type" {
            let exampleTool = safeTool == "unknown" ? "tell_list_meetings" : safeTool
            let inner = exampleArguments(exampleTool)
            return Failure(tool: safeTool, category: category, param: param,
                           message: "arguments muss ein JSON-Objekt sein. Gültige Parameter für tools/call: name, arguments. Beispiel: {\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"\(exampleTool)\",\"arguments\":\(inner)}}")
        }
        let reason: String = switch category {
        case "unknown_tool": "Unbekanntes Tool."
        case "missing_param": "\(param ?? "Parameter") fehlt."
        case "invalid_enum": "\(param ?? "Parameter") hat keinen gültigen Wert."
        case "invalid_date": "\(param ?? "Datum") ist kein gültiges ISO-8601-Datum."
        case "invalid_playback": "playback enthält keine passende Tell-Adresse oder widerspricht den IDs."
        default: "\(param ?? "Parameter") hat einen ungültigen Typ oder Wert."
        }
        return Failure(tool: safeTool, category: category, param: param,
                       message: "\(reason) \(hint(tool))")
    }

    static func normalize(_ tool: String, _ supplied: [String: Any]) throws -> [String: Any] {
        guard let schema = schema(tool) else { throw failure(tool, "unknown_tool") }
        let props = properties(tool)
        if tool == "tell_search", supplied.keys.contains(where: { props[$0] == nil }) {
            throw failure(tool, "unknown_param")
        }
        let now = Date()
        var args = supplied.filter { props[$0.key] != nil }
        for (key, names) in aliases[tool] ?? [:] where args[key] == nil {
            args[key] = names.compactMap { supplied[$0] }.first
        }
        try derivePlayback(tool, supplied: supplied, args: &args)

        for key in (schema["required"] as? [String] ?? []) where args[key] == nil {
            throw failure(tool, "missing_param", key)
        }
        for key in args.keys.sorted() {
            guard let value = args[key] else { continue }
            let invalid = failure(tool, "invalid_type", key)
            switch key {
            case "id", "meeting_id", "segment_id", "clip_id", "query", "app":
                guard let s = value as? String else { throw invalid }
                guard !trim(s).isEmpty else { throw failure(tool, "missing_param", key) }
            case "include_transcript":
                if let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() {
                    args[key] = n.boolValue
                } else if let s = value as? String, ["true", "false"].contains(trim(s).lowercased()) {
                    args[key] = trim(s).lowercased() == "true"
                } else { throw invalid }
            case "limit", "max_width":
                guard let n = integer(value) else { throw invalid }
                if tool == "tell_search", !(1...50).contains(n) { throw invalid }
                args[key] = n
            case "timestamp_s":
                guard let n = seconds(value), n.isFinite, n >= 0 else { throw invalid }
                args[key] = n
            case "since", "until":
                guard let s = value as? String else { throw invalid }
                // Diktate nehmen zusätzlich relative Angaben (24h, 7d); jede ungültige Angabe wird abgelehnt, nie ignoriert
                let parsed = ["tell_search_dictations", "tell_search"].contains(tool) ? AgentDictations.bound(s, isUntil: key == "until", now: now)
                    : dateBound(s, endOfDay: key == "until")
                guard let bound = parsed else { throw failure(tool, "invalid_date", key) }
                args[key] = bound.date
                if key == "until", bound.exclusive { args["_until_exclusive"] = true }
            case "profile", "format", "style", "type":
                guard let s = value as? String else { throw invalid }
                let values = (props[key] as? [String: Any])?["enum"] as? [String] ?? []
                var input = trim(s)
                if key == "profile", let legacy = MeetingPrivacyProfile(rawValue: input.lowercased()),
                   legacy.capabilities.networkAllowlist.isEmpty { input = "device_only" }
                if key == "format", input.lowercased() == "jpg" { input = "jpeg" }
                func comparable(_ value: String) -> String {
                    let lower = value.lowercased()
                    if key == "style", lower == "warm_stone" { return "warmstone" }
                    if key == "profile" {
                        return lower.replacingOccurrences(of: "ä", with: "ae").replacingOccurrences(of: "ö", with: "oe")
                            .replacingOccurrences(of: "ü", with: "ue").replacingOccurrences(of: "ß", with: "ss")
                    }
                    return lower
                }
                guard let match = values.first(where: { comparable($0) == comparable(input) }) else {
                    throw failure(tool, "invalid_enum", key)
                }
                args[key] = match
            case "fields":
                let fields: [String]
                if let s = value as? String { fields = s.components(separatedBy: ",") }
                else if let list = value as? [String] { fields = list }
                else { throw invalid }
                let synonyms = ["notes": "note", "notiz": "note", "notizen": "note", "highlights": "highlight",
                                "titel": "title", "transkript": "transcript", "markers": "marker",
                                "markierung": "marker", "markierungen": "marker"]
                let normalized = fields.map { field in
                    let s = trim(field).lowercased()
                    return synonyms[s] ?? s
                }
                let values = ((props[key] as? [String: Any])?["items"] as? [String: Any])?["enum"] as? [String] ?? []
                guard normalized.allSatisfy(values.contains) else { throw failure(tool, "invalid_enum", key) }
                args[key] = normalized
            default: break
            }
        }
        if tool == "tell_search", let a = args["since"] as? Date, let b = args["until"] as? Date,
           a > b || (a == b && args["_until_exclusive"] as? Bool == true) { throw failure(tool, "invalid_date", "until") }
        return args
    }

    static func trim(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }

    static func integer(_ value: Any) -> Int? {
        if let s = value as? String { return Int(trim(s)) }
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        return Int(n.stringValue) ?? Int(exactly: n.doubleValue)
    }

    static func seconds(_ value: Any) -> Double? {
        if let s = value as? String {
            let parts = trim(s).replacingOccurrences(of: ",", with: ".").components(separatedBy: ":")
            if parts.count == 1 { return Double(parts[0]) }
            guard (2...3).contains(parts.count), let lastPart = parts.last, let last = Double(lastPart), last >= 0, last < 60 else { return nil }
            var minutes = 0.0
            for (i, part) in parts.dropLast().enumerated() {
                guard let n = Int(part), n >= 0, (i == 0 || n < 60) else { return nil }
                minutes = minutes * 60 + Double(n)
            }
            return minutes * 60 + last
        }
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        return n.doubleValue
    }

    struct DateBound: Equatable {
        let date: Date
        let exclusive: Bool
    }

    static func date(_ value: String, endOfDay: Bool) -> Date? {
        dateBound(value, endOfDay: endOfDay)?.date
    }

    static func dateBound(_ value: String, endOfDay: Bool) -> DateBound? {
        let s = trim(value)
        let day = String(s.prefix(10))
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withFullDate]
        f.timeZone = TimeZone(secondsFromGMT: 0)
        guard day.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil,
              let start = f.date(from: day), f.string(from: start) == day else { return nil }
        if s == day {
            return endOfDay ? DateBound(date: start.addingTimeInterval(86_400), exclusive: true)
                : DateBound(date: start, exclusive: false)
        }
        guard s.range(of: #"^\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}:\d{2}(\.\d+)?(Z|[+-]\d{2}:?\d{2})$"#,
                      options: .regularExpression) != nil else { return nil }
        let iso = s.replacingOccurrences(of: " ", with: "T")
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: iso) { return DateBound(date: d, exclusive: false) }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: iso).map { DateBound(date: $0, exclusive: false) }
    }

    /// Strict single-decode path parser for `tell://meeting/...` and `tell://clip/...` links.
    /// Rejects empty path segments, extra trailing segments, fragments, or decoded slashes.
    private static func strictPathSegments(of components: URLComponents, allowedCounts: ClosedRange<Int>) -> [String]? {
        guard components.fragment == nil else { return nil }
        let rawPath = components.percentEncodedPath
        guard rawPath.hasPrefix("/") else { return nil }
        let rawParts = rawPath.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        guard allowedCounts.contains(rawParts.count) else { return nil }
        var decoded: [String] = []
        decoded.reserveCapacity(rawParts.count)
        for part in rawParts {
            guard !part.isEmpty,
                  let value = String(part).removingPercentEncoding,
                  !value.isEmpty,
                  !value.contains("/") else { return nil }
            decoded.append(value)
        }
        return decoded
    }

    /// Only IDs and timestamps are derived from links. In particular, rev is never used as authorization or returned revision.
    static func derivePlayback(_ tool: String, supplied: [String: Any], args: inout [String: Any]) throws {
        let keys: [String] = switch tool {
        case "tell_get_meeting": ["id"]
        case "tell_quote": ["meeting_id", "segment_id"]
        case "tell_get_clip_frame", "tell_get_clip": ["clip_id"]
        default: []
        }
        guard !keys.isEmpty else { return }
        let invalid = failure(tool, "invalid_playback", "playback")
        var links: [String] = []
        for key in keys {
            if let s = args[key] as? String, s.hasPrefix("tell://") {
                links.append(s)
                args[key] = nil
            }
        }
        if let value = supplied["playback"] {
            guard let s = value as? String else { throw failure(tool, "invalid_type", "playback") }
            links.append(s)
        }
        for link in links {
            guard let url = URL(string: link),
                  let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  c.scheme == "tell" else { throw invalid }
            func fill(_ key: String, _ value: String) throws {
                if let existing = args[key] {
                    guard let s = existing as? String,
                          s == value || (key == "clip_id" && UUID(uuidString: s) == UUID(uuidString: value)) else { throw invalid }
                } else { args[key] = value }
            }
            if tool == "tell_get_clip_frame" || tool == "tell_get_clip" {
                guard c.host == "clip",
                      let parts = strictPathSegments(of: c, allowedCounts: 1...1),
                      let id = UUID(uuidString: parts[0]) else { throw invalid }
                try fill("clip_id", id.uuidString)
                if tool == "tell_get_clip_frame", args["timestamp_s"] == nil { args["timestamp_s"] = c.queryItems?.first { $0.name == "t" }?.value }
            } else {
                let allowedCounts = tool == "tell_quote" ? (2...2) : (1...2)
                guard c.host == "meeting",
                      let parts = strictPathSegments(of: c, allowedCounts: allowedCounts) else { throw invalid }
                try fill(keys[0], parts[0])
                if tool == "tell_quote" { try fill("segment_id", parts[1]) }
            }
        }
    }
}
