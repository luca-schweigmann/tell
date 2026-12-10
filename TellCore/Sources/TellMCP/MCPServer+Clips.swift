import CoreGraphics
import Foundation
import TellClips
import TellCore
import TellMeetings

/// Clip-Tools des MCP-Servers: auflisten, durchsuchen, framegenaues Einzelbild mit Zitat.
///
/// Privacy-Schloss (D-012): POINT und Kunde dürfen nie über MCP hinaus (`ClipSharePolicy.mcp`). Ohne Startflag gibt es
/// solche Clips für den Agenten nicht (keine Liste, keine Suche, kein Zähler, `not_found`). Mit `--include-protected`
/// erscheinen sie nur als Metadaten ohne Titel; Suche und Bild bleiben trotzdem gesperrt (`local_only`), auch für lokale
/// Empfänger, weil Bild und Transkript eines Kunden-Clips nie in einen Agent-Kontext gehören. Maßgeblich ist das Profil-Siegel
/// (`ClipProfileSeal`): fehlt es, passt es nicht zum Manifest oder liegt eine Sperrmarke vor, gilt der Clip als geschützt.
/// Das Bild-Tool prüft Siegel, Sperrmarke und Manifest auf der Platte noch einmal, bevor es die Videodatei öffnet.
/// Zeiten sind Sekunden ab Ausschnitt-Beginn: Herausgeschnittenes kommt weder als Bild noch als Zitat heraus.
extension MCPServer {
    static let clipToolNames: Set<String> = ["tell_list_clips", "tell_search_clips", "tell_get_clip_frame"]
    static let clipSchema = "tell.clips.agent/v1"
    static let localOnly = "local_only", outOfRange = "out_of_range", noFrame = "no_frame"

    enum ClipAccess: Equatable { case full, metadataOnly, hidden }

    /// Voll nur mit belegtem Profil (Siegel passt, keine Sperrmarke) und gesiegeltem Transkript (SHA-256 im Siegel): ein auf
    /// „privat“ umgeschriebenes Manifest oder ein untergeschobenes `transcript.json` reicht nicht. Das Video prüft das Bild-Tool.
    func clipAccess(_ p: ClipPackage) -> ClipAccess {
        if p.allows(.mcp), ClipProfileSeal.denial(p, for: .mcp, files: [ClipPackage.transcriptName]) == nil { return .full }
        return config.includeProtected ? .metadataOnly : .hidden
    }

    static var clipTools: [[String: Any]] { [
        [
            "name": "tell_list_clips",
            "title": "Clips auflisten",
            "description": "Listet die eigenen Tell-Clips (Bildschirmvideos mit Markierungen), neueste zuerst: ID, Titel, Länge des Ausschnitts, Datum, Zahl der Markierungen und Klicks, Profil, Markierungen mit Zeit und Zitat. Clips mit Lokal-Profil fehlen (mit Startflag nur als Metadaten ohne Titel, withheld = true).",
            "inputSchema": ["type": "object", "additionalProperties": false,
                            "properties": filterProps.merging(["limit": ["type": "integer", "minimum": 1, "maximum": 200, "default": 20]]) { a, _ in a }],
            "annotations": readOnly,
        ],
        [
            "name": "tell_search_clips",
            "title": "In Clips suchen",
            "description": "Volltextsuche über Titel, lokale Transkripte und Markierungs-Zitate der Clips (ohne Groß-/Kleinschreibung und Akzente, alle Wörter in derselben Stelle). Treffer: clip_id, field, t (Sekunde ab Ausschnitt-Beginn), wörtliches quote, marker_number, playback (tell://clip/…). Clips mit Lokal-Profil werden nie durchsucht.",
            "inputSchema": ["type": "object", "additionalProperties": false, "required": ["query"],
                            "properties": filterProps.merging([
                                "query": ["type": "string", "minLength": 1, "description": "Suchwörter, z. B. \"Preis Badge\""],
                                "fields": ["type": "array", "items": ["type": "string", "enum": ["title", "transcript", "marker"]],
                                           "description": "Nur in diesen Feldern suchen (Standard: alle)"],
                                "limit": ["type": "integer", "minimum": 1, "maximum": 200, "default": 20],
                            ]) { a, _ in a }],
            "annotations": readOnly,
        ],
        [
            "name": "tell_get_clip_frame",
            "title": "Clip-Bild an einer Stelle",
            "description": "Framegenaues Einzelbild eines Clips an timestamp_s (Sekunde ab Ausschnitt-Beginn, 0 bis duration_s) als JPEG oder PNG, mit den eingezeichneten Markierungen (Pfeil, Pin, Rahmen), dazu das wörtliche Zitat an dieser Stelle und die nächste Markierung. Lokal-Profil: Fehler local_only bzw. not_found, nie Bilddaten.",
            "inputSchema": ["type": "object", "additionalProperties": false, "required": ["clip_id", "timestamp_s"],
                            "properties": [
                                "clip_id": ["type": "string", "description": "Clip-ID aus tell_list_clips oder tell_search_clips"],
                                "timestamp_s": ["type": "number", "minimum": 0, "description": "Sekunde ab Ausschnitt-Beginn (t eines Treffers oder einer Markierung)"],
                                "format": ["type": "string", "enum": ["jpeg", "png"], "default": "jpeg"],
                                "max_width": ["type": "integer", "minimum": 160, "maximum": 1920, "default": 1280],
                                "style": ["type": "string", "enum": ClipStudioStyle.allCases.map(\.rawValue), "default": "original",
                                          "description": "original = Bild wie aufgenommen; obsidian/warmStone = Studio-Look wie beim Teilen"],
                            ]],
            "annotations": readOnly,
        ],
    ] }

    func callClip(_ name: String, _ args: [String: Any]) async throws -> [String: Any] {
        switch name {
        case "tell_list_clips": return toolResult(try listClips(args))
        case "tell_search_clips": return toolResult(try searchClips(args))
        case "tell_get_clip_frame": return try await clipFrame(args)
        default: throw MCPValidation.failure(name, "unknown_tool")
        }
    }

    // MARK: Hilfen

    func clipError(code: String, clip: String, text: String? = nil, frameExample: String? = nil,
                   tool: String = "tell_get_clip_frame") -> [String: Any] {
        let human = text ?? (code == Self.localOnly
            ? "Clip bleibt auf diesem Mac. Kein Bild, kein Transkript über MCP; einen freigegebenen, ungeschützten Clip wählen."
            : "Kein zugänglicher Clip gefunden. IDs liefert tell_list_clips.")
        return ["content": [["type": "text", "text": "\(code): \(human) \(MCPValidation.hint(tool, frameExample: frameExample))"]], "isError": true,
                "structuredContent": ["error": code, "clip": clip]]
    }

    static func r1(_ t: Double) -> Double { (max(0, t) * 10).rounded() / 10 }

    /// Zitate, die wörtlich durch einen ganz im Ausschnitt liegenden Transkript-Abschnitt belegt sind
    static func allowedQuotes(_ p: ClipPackage, segments: [ClipTranscriptSegment]) -> Set<String> {
        Set(ClipTranscript.contained(segments, in: p.manifest.trim)
            .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
    }

    func filteredClips(_ args: [String: Any], access wanted: Set<ClipAccess>) throws -> [(ClipPackage, ClipAccess)] {
        let p = (args["profile"] as? String).flatMap(MeetingPrivacyProfile.init(rawValue:)), from = args["since"] as? Date, to = args["until"] as? Date
        let untilExclusive = args["_until_exclusive"] as? Bool == true
        return config.clips().compactMap { c -> (ClipPackage, ClipAccess)? in
            let a = clipAccess(c)
            guard wanted.contains(a) else { return nil }
            let m = c.manifest
            let withinUntil = to.map { untilExclusive ? m.createdAt < $0 : m.createdAt <= $0 } ?? true
            guard p == nil || m.profile == p, from.map({ m.createdAt >= $0 }) ?? true, withinUntil else { return nil }
            return (c, a)
        }.sorted { $0.0.manifest.createdAt > $1.0.manifest.createdAt }
    }

    /// `segments`: gegen das Siegel geprüftes Transkript (Pflicht für `.full`; `transcript.json` wird hier nie gelesen)
    func clipHeader(_ p: ClipPackage, access: ClipAccess, segments: [ClipTranscriptSegment] = []) -> [String: Any] {
        let m = p.manifest
        let shared = m.trimmedForShare()
        let state: String = switch m.state {
        case .ready: "ready"
        case .recording: "recording"
        case .partial: "partial"
        }
        var d: [String: Any] = [
            "id": m.id.uuidString, "profile": m.profile.rawValue, "created_at": ISO8601DateFormatter().string(from: m.createdAt),
            "duration_s": Self.r1(shared.duration), "marker_count": shared.markers.count,
            "click_count": shared.clicks.filter(\.isInsideCanvas).count, "source": m.source.kind.rawValue, "state": state,
            "width": m.pixelWidth, "height": m.pixelHeight, "withheld": access != .full,
        ]
        guard access == .full else {
            d["title"] = NSNull()
            d["withheld_reason"] = "Profil \(m.profile.rawValue): bleibt auf diesem Mac, nur Metadaten (kein Titel, kein Bild, kein Transkript)"
            return d
        }
        d["title"] = m.displayTitle
        d["transcript"] = m.transcript.rawValue
        d["studio_style"] = m.studioStyle.rawValue
        d["playback"] = ClipMoment.reference(clip: m.id, time: 0)
        let allowed = Self.allowedQuotes(p, segments: segments)
        d["markers"] = shared.markers.enumerated().map { i, mk -> [String: Any] in
            var o: [String: Any] = ["number": i + 1, "t": Self.r1(mk.time), "time": ClipManifest.durationText(mk.time), "kind": mk.kind.rawValue,
                                    "point": ["x": (mk.point.x * 1000).rounded() / 1000, "y": (mk.point.y * 1000).rounded() / 1000],
                                    "playback": ClipMoment.reference(clip: m.id, time: mk.time)]
            if let q = mk.quote?.trimmingCharacters(in: .whitespacesAndNewlines), allowed.contains(q) { o["quote"] = q }
            return o
        }
        return d
    }

    // MARK: Tools

    func listClips(_ args: [String: Any]) throws -> [String: Any] {
        let all = try filteredClips(args, access: [.full, .metadataOnly])
        let n = Self.limit(args["limit"], default: 20)
        return ["schema": Self.clipSchema, "total": all.count, "clips": all.prefix(n).compactMap { p, a -> [String: Any]? in
            guard a == .full else { return clipHeader(p, access: a) }
            // Zitate nur aus den einmal gelesenen, gesiegelten Bytes; passen sie inzwischen nicht mehr: wie ein geschützter Clip
            if let segments = ClipProfileSeal.sealedTranscript(p, for: .mcp) { return clipHeader(p, access: .full, segments: segments) }
            return config.includeProtected ? clipHeader(p, access: .metadataOnly) : nil
        }]
    }

    func searchClips(_ args: [String: Any]) throws -> [String: Any] {
        guard let q = args["query"] as? String else { throw MCPValidation.failure("tell_search_clips", "missing_param", "query") }
        let fields = Set(args["fields"] as? [String] ?? ["title", "transcript", "marker"])
        let words = MeetingSearch.fold(q).split(whereSeparator: \.isWhitespace).map(String.init)
        func hit(_ text: String) -> Bool {
            let f = MeetingSearch.fold(text)
            return words.allSatisfy { f.contains($0) }
        }
        let limit = Self.limit(args["limit"], default: 20)
        let iso = ISO8601DateFormatter()
        var out: [[String: Any]] = []
        // nur voll sichtbare Clips werden überhaupt gelesen: kein Treffer, kein Zähler verrät einen POINT-/Kunde-Clip
        search: for (p, _) in try filteredClips(args, access: [.full]) {
            afterClipAccessForTesting?(p)
            // Transkript genau einmal lesen und aus den gegen das Siegel geprüften Bytes suchen; passt es nicht: Clip auslassen
            guard let segments = ClipProfileSeal.sealedTranscript(p, for: .mcp) else { continue }
            let m = p.manifest
            func add(_ field: String, _ quote: String, t: Double?, marker: Int? = nil) -> Bool {
                var d: [String: Any] = ["clip_id": m.id.uuidString, "clip_title": m.displayTitle, "created_at": iso.string(from: m.createdAt),
                                        "profile": m.profile.rawValue, "field": field, "quote": String(quote.prefix(400))]
                if let t {
                    d["t"] = Self.r1(t)
                    d["time"] = ClipManifest.durationText(t)
                    d["playback"] = ClipMoment.reference(clip: m.id, time: t)
                }
                if let marker { d["marker_number"] = marker }
                out.append(d)
                return out.count >= limit
            }
            if fields.contains("title"), hit(m.displayTitle), add("title", m.displayTitle, t: nil) { break search }
            if fields.contains("transcript") {
                for s in ClipTranscript.contained(segments, in: m.trim) where hit(s.text) {
                    if add("transcript", s.text, t: s.start) { break search }
                }
            }
            if fields.contains("marker") {
                let allowed = Self.allowedQuotes(p, segments: segments)
                for (i, mk) in m.trimmedForShare().markers.enumerated() {
                    guard let qt = mk.quote?.trimmingCharacters(in: .whitespacesAndNewlines), allowed.contains(qt), hit(qt) else { continue }
                    if add("marker", qt, t: mk.time, marker: i + 1) { break search }
                }
            }
        }
        return ["query": q, "count": out.count, "hits": out]
    }

    func clipFrame(_ args: [String: Any]) async throws -> [String: Any] {
        guard let id = args["clip_id"] as? String else { throw MCPValidation.failure("tell_get_clip_frame", "missing_param", "clip_id") }
        guard let t = args["timestamp_s"] as? Double else { throw MCPValidation.failure("tell_get_clip_frame", "missing_param", "timestamp_s") }
        let format = args["format"] as? String ?? "jpeg"
        let style = (args["style"] as? String).flatMap(ClipStudioStyle.init(rawValue:)) ?? .original
        let maxWidth = min(1920, max(160, (args["max_width"] as? Int) ?? 1280))
        guard let uuid = UUID(uuidString: id), let p = config.clips().first(where: { $0.id == uuid }) else {
            return clipError(code: Self.notFound, clip: id)
        }
        switch clipAccess(p) {
        case .hidden: return clipError(code: Self.notFound, clip: id)
        case .metadataOnly: return clipError(code: Self.localOnly, clip: id)
        case .full: break
        }
        guard let segments = ClipProfileSeal.sealedTranscript(p, for: .mcp) else { return clipError(code: Self.localOnly, clip: id) }
        let image: CGImage
        do {
            image = try await ClipFrameGrab.image(p, at: t, style: style, maxWidth: maxWidth, destination: .mcp)
        } catch let e as ClipFrameGrab.GrabError {
            switch e {
            case .localOnly: return clipError(code: Self.localOnly, clip: id)
            case .outOfRange(_, let length):
                return clipError(code: Self.outOfRange, clip: id, text: "timestamp_s liegt außerhalb des Ausschnitts (0 bis \(length) s).",
                                 frameExample: #"{"clip_id":"<uuid>","timestamp_s":0}"#)
            case .notPlayable, .noFrame: return clipError(code: Self.noFrame, clip: id, text: "Kein Bild verfügbar. Einen anderen abspielbaren Clip oder Zeitpunkt wählen.")
            }
        }
        let data = format == "png" ? ClipFrameGrab.pngData(image) : ClipThumbnail.jpegData(image, quality: 0.85)
        guard let data else { return clipError(code: Self.noFrame, clip: id, text: "Bild ließ sich nicht kodieren.") }
        let mime = format == "png" ? "image/png" : "image/jpeg"
        let m = p.manifest
        let moment = ClipMoment.at(p, time: t, segments: segments)
        var payload: [String: Any] = [
            "schema": Self.clipSchema, "clip_id": m.id.uuidString, "title": m.displayTitle, "t": Self.r1(moment.time),
            "time": ClipManifest.durationText(moment.time), "duration_s": Self.r1(m.trim.length), "width": image.width, "height": image.height,
            "mime_type": mime, "bytes": data.count, "style": style.rawValue, "playback": ClipMoment.reference(clip: m.id, time: moment.time),
        ]
        if let q = moment.quote { payload["quote"] = q }
        if let mk = moment.marker, let n = moment.markerNumber {
            payload["marker"] = ["number": n, "kind": mk.kind.rawValue, "t": Self.r1(mk.time),
                                 "point": ["x": (mk.point.x * 1000).rounded() / 1000, "y": (mk.point.y * 1000).rounded() / 1000]]
        }
        let text = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted]))
            .map { String(decoding: $0, as: UTF8.self) } ?? ""
        return ["content": [["type": "image", "data": data.base64EncodedString(), "mimeType": mime], ["type": "text", "text": text]],
                "structuredContent": payload, "isError": false]
    }
}
