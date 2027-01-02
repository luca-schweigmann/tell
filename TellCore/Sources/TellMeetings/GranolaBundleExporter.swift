import CryptoKit
import Foundation
import TellCore

/// Schreibt ein fertiges Meeting im selben Bundle-Format, das `06_system/scripts/granola_api_sync.py` erzeugt und Bens
/// agentische Ingestion liest: `<root>/YYYY-MM-DD - <slug> -- tm_<id>/` mit `note.json`, `metadata.md`, `summary.md`,
/// `transcript.json`, `transcript.md` (+ `notes.md` mit Lucas Zeitankern). Markdown-Aufbau 1:1 wie das Python-Skript,
/// Unterschied nur `source: tell-meetings` und die Speaker-Map im Transkript-Frontmatter.
///
/// Sicherheit: schreibt nie in einen echten Granola-Ordner (`…/sources/granola…`), veröffentlicht atomar (temporärer
/// Ordner, dann Umbenennen) und ist idempotent: gleiche Meeting-ID + gleiche Inhaltsrevision = nichts passiert.
public enum GranolaBundleExporter {
    public enum ExportError: Error, Equatable {
        case refusingGranolaFolder(String)
        case writeFailed(String)
        case protectedMeeting
    }

    public enum Outcome: Equatable, Sendable {
        case written(URL)
        case replaced(URL)
        case unchanged(URL)

        public var url: URL {
            switch self { case .written(let u), .replaced(let u), .unchanged(let u): u }
        }
    }

    public static let sourceName = "tell-meetings"

    // MARK: Granola-Bausteine (Port von granola_api_sync.py)

    /// `slugify(text, max_len=80)`
    public static func slugify(_ text: String, maxLength: Int = 80) -> String {
        var t = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        t = t.replacingOccurrences(of: #"[\\/:*?"<>|#\[\]]+"#, with: " ", options: .regularExpression)
        t = t.replacingOccurrences(of: #"\s+"#, with: "-", options: .regularExpression)
        t = t.replacingOccurrences(of: #"-+"#, with: "-", options: .regularExpression)
        t = t.trimmingCharacters(in: CharacterSet(charactersIn: "-._ "))
        let base = t.isEmpty ? "untitled" : t
        return String(base.prefix(maxLength)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    /// `json.dumps(value, ensure_ascii=False)` für Strings
    static func jsonString(_ s: String) -> String {
        let enc = JSONEncoder(); enc.outputFormatting = [.withoutEscapingSlashes]
        return String(decoding: (try? enc.encode(s)) ?? Data("\"\"".utf8), as: UTF8.self)
    }

    /// Granola-Form `2026-03-29T16:05:31.069Z` (UTC, Millisekunden)
    static func isoString(_ d: Date) -> String {
        // auf Millisekunden runden (der Formatter schneidet ab: 31,8 s würde sonst „.799“)
        let ms = (d.timeIntervalSince1970 * 1000).rounded()
        return Date(timeIntervalSince1970: ms / 1000 + 0.0001)
            .formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true, timeZone: TimeZone(identifier: "UTC")!))
    }

    /// `raw_frontmatter(note, kind, page_type=…, extra_lines=…)`
    static func rawFrontmatter(title: String, id: String, date: String, kind: String, pageType: String = "source",
                               extra: [String] = []) -> String {
        var lines = [
            "---",
            "title: \(jsonString(title + " — " + kind))",
            "type: \(pageType)",
            "source: \(sourceName)",
            "source_id: \(jsonString(id))",
            "status: raw",
            "created: \(jsonString(date))",
            "date: \(jsonString(date))",
            "timezone: \"Europe/Berlin\"",
        ]
        lines += extra
        lines += ["---", ""]
        return lines.joined(separator: "\n")
    }

    static func yamlList(_ field: String, _ values: [String]) -> [String] {
        let cleaned = values.filter { !$0.isEmpty }
        return cleaned.isEmpty ? [] : ["\(field):"] + cleaned.map { "  - \(jsonString($0))" }
    }

    // MARK: Sprecher

    /// Label im Transkript (wie Granolas `diarization_label`): Mikrofon bleibt „Mikrofon“, System-Sprecher „Speaker A“ …
    static func exportLabel(_ a: SpeakerAttribution, source: AudioSource) -> String {
        if a.speakerId == "owner" { return "Mikrofon" }
        if a.speakerId.hasPrefix("system-") { return "Speaker " + a.speakerId.dropFirst("system-".count) }
        if a.speakerId.hasPrefix("room-") { return "Raum " + a.speakerId.dropFirst("room-".count) }
        return a.speakerId
    }

    /// Frontmatter-Zeilen mit Speaker-Map (Granola-„manual“-Format, das Bens Ingestion schon versteht)
    static func speakerLines(_ meeting: Meeting) -> [String] {
        var seen: [String: SpeakerAttribution] = [:]
        var order: [String] = []
        for s in meeting.segments {
            let l = exportLabel(s.attribution, source: s.source)
            if seen[l] == nil { order.append(l) }
            seen[l] = s.attribution
        }
        let mapped = order.filter { seen[$0]!.status != .unknown }
        let unknown = order.filter { seen[$0]!.status == .unknown }
        let allConfirmed = !order.isEmpty && order.allSatisfy { seen[$0]!.status == .confirmed }
        var lines = ["speaker_identity: \(allConfirmed ? "mapped" : (mapped.isEmpty ? "anonymous" : "partially_mapped"))"]
        if !mapped.isEmpty {
            lines.append("speaker_map:")
            lines += mapped.map { "  \(jsonString($0)): \(jsonString(seen[$0]!.label))" }
            lines.append("speaker_map_evidence:")
            lines += mapped.map { "  - \(jsonString("\($0): \(seen[$0]!.status.rawValue), \(seen[$0]!.evidence)"))" }
        }
        if !unknown.isEmpty {
            lines.append("speaker_map_unknown:")
            lines += unknown.map { "  - \(jsonString($0))" }
        }
        lines.append("speaker_map_review: \(allConfirmed ? "done" : "needs-review")")
        return lines
    }

    // MARK: Inhalte

    static func transcriptItems(_ meeting: Meeting) -> [[String: Any]] {
        meeting.segments.sorted { $0.t0 == $1.t0 ? $0.id < $1.id : $0.t0 < $1.t0 }.map { s in
            var item: [String: Any] = [
                "speaker": ["source": s.source.granolaSource,
                            "diarization_label": exportLabel(s.attribution, source: s.source) + (s.isSuspectedEcho ? " (Echo?)" : "")],
                "text": s.text,
                "start_time": isoString(meeting.startedAt.addingTimeInterval(s.t0)),
                "end_time": isoString(meeting.startedAt.addingTimeInterval(s.t1)),
            ]
            var tm: [String: Any] = ["segment_id": s.id, "speaker_id": s.attribution.speakerId,
                                     "attribution_status": s.attribution.status.rawValue, "offset_start": s.t0, "offset_end": s.t1]
            let echo = s.flags.compactMap { if case .suspectedEcho(let of) = $0 { of } else { nil } }
            if !echo.isEmpty { tm["suspected_echo_of"] = echo }
            item["tell_meetings"] = tm
            return item
        }
    }

    public static func summaryMarkdown(_ summary: MeetingSummary, meeting: Meeting) -> String {
        func label(_ e: Evidence) -> String {
            let seg = meeting.segment(e.segmentId)
            let who = seg.map { exportLabel($0.attribution, source: $0.source) } ?? e.speakerId
            return "[\(TextTools.stamp(e.t0)), \(who)]"
        }
        var md = summary.bullets.isEmpty ? [] : ["## Deine Notizen", ""]
        for b in summary.bullets {
            md.append("### \(b.original)")
            md.append("")
            if b.claims.isEmpty {
                md.append("_Kein passender Beleg im Transkript._")
            } else {
                for c in b.claims {
                    let tag = c.kind == .decision ? "**Entscheidung:** " : ""
                    md.append("- \(tag)\(c.text) \(c.evidence.first.map(label) ?? "")")
                }
                if b.scope == .global { md.append("- _Beleg liegt außerhalb des Zeitfensters der Notiz._") }
            }
            md.append("")
        }
        for (kind, title) in [(EvidencedClaim.Kind.decision, "Entscheidungen"), (.fact, "Überblick")] {
            let lines = summary.overview.filter { $0.kind == kind }
            guard !lines.isEmpty else { continue }
            md += ["## " + title, ""]
            for line in lines { md.append("- \(line.text) \(line.evidence.first.map(label) ?? "")") }
            md.append("")
        }
        if !summary.todos.isEmpty {
            md += ["## To-dos", ""]
            for t in summary.todos {
                let src: String
                if case .userNote = t.origin { src = "(deine Notiz)" } else { src = t.evidence.first.map(label) ?? "" }
                md.append("- [ ] \(t.text) \(src)")
            }
            md.append("")
        }
        if !summary.gaps.isEmpty, !summary.bullets.isEmpty || summary.overview.isEmpty {
            md += ["## Nicht in deinen Notizen", ""]
            for g in summary.gaps {
                md.append("- [\(TextTools.stamp(g.t0))–\(TextTools.stamp(g.t1))] \(g.keywords.joined(separator: ", ")): „\(g.excerpt.quote)“")
            }
            md.append("")
        }
        if !summary.unsure.isEmpty {
            md += ["## Unsicher (nicht belegt, nicht übernommen)", ""]
            md.append("\(summary.unsure.count) Aussagen ausgelassen.")
            md.append("")
        }
        return md.joined(separator: "\n")
    }

    static func summaryText(_ summary: MeetingSummary) -> String {
        let notes = summary.bullets.map { b in
            ([b.original] + b.claims.map { "  - " + $0.text }).joined(separator: "\n")
        }
        return (notes + summary.overview.map(\.text) + summary.todos.filter { $0.origin == .transcript }.map(\.text))
            .joined(separator: "\n")
    }

    static func notesMarkdown(_ meeting: Meeting, header: String) -> String {
        var md = [header + "# Notizen", ""]
        for n in meeting.notes {
            md.append("- [\(TextTools.stamp(n.typedAtOffset))] \(n.text)")
        }
        md.append("")
        return md.joined(separator: "\n")
    }

    /// Stabile Inhaltsrevision: ändert sich nur, wenn Transkript, Notizen, Titel, Profil oder Zusammenfassung sich ändern.
    static func contentRevision(_ meeting: Meeting, summaryMarkdown: String) -> String {
        let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]; enc.dateEncodingStrategy = .secondsSince1970
        var payload = (try? enc.encode(meeting.segments)) ?? Data()
        payload += (try? enc.encode(meeting.notes)) ?? Data()
        payload += Data((meeting.title + "|" + meeting.profile.rawValue + "|" + summaryMarkdown).utf8)
        return SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
    }

    public static func noteDictionary(_ meeting: Meeting, summary: MeetingSummary, exportedAt: Date) -> [String: Any] {
        let summaryMD = summaryMarkdown(summary, meeting: meeting)
        var calendar: Any = NSNull()
        if let t = meeting.calendarEventTitle {
            calendar = ["event_title": t, "organiser": NSNull(), "scheduled_start_time": isoString(meeting.startedAt),
                        "scheduled_end_time": meeting.endedAt.map(isoString) ?? NSNull()] as [String: Any]
        }
        let speakers: [[String: Any]] = Dictionary(grouping: meeting.segments, by: { exportLabel($0.attribution, source: $0.source) })
            .sorted { $0.key < $1.key }
            .map { label, segs in
                let a = segs[0].attribution
                return ["label": label, "speaker_id": a.speakerId, "name": a.label, "status": a.status.rawValue, "evidence": a.evidence]
            }
        var consent: [String: Any] = ["mode": meeting.consent.mode.rawValue, "by": meeting.consent.by.rawValue]
        consent["given_at"] = meeting.consent.givenAt.map(isoString) ?? NSNull()
        let tm: [String: Any] = [
            "schema_version": Meeting.schemaVersion,
            "source": sourceName,
            "meeting_id": meeting.id,
            "profile": meeting.profile.rawValue,
            "consent": consent,
            "audio_exported": false,
            "content_revision": contentRevision(meeting, summaryMarkdown: summaryMD),
            "speakers": speakers,
            "notes": meeting.notes.map { n -> [String: Any] in
                ["id": n.id, "text": n.text, "typed_at_offset": n.typedAtOffset, "edited_at_offset": n.editedAtOffset ?? NSNull(),
                 "typed_at": isoString(meeting.startedAt.addingTimeInterval(n.typedAtOffset))]
            },
            "enricher": summary.enricher,
            "guard_version": summary.guardVersion,
            "unsure_claims": summary.unsure.count,
            "suspected_echo_segments": meeting.segments.filter(\.isSuspectedEcho).count,
        ]
        var owner: [String: Any] = ["name": meeting.owner.name]
        owner["email"] = meeting.owner.email ?? NSNull()
        return [
            "id": "tm_" + meeting.id,
            "object": "note",
            "title": meeting.title,
            "created_at": isoString(meeting.startedAt),
            "updated_at": isoString(exportedAt),
            "owner": owner,
            "attendees": meeting.attendees.map { a -> [String: Any] in ["name": a.name, "email": a.email ?? NSNull()] },
            "calendar_event": calendar,
            "folder_membership": [["id": "tmf_" + meeting.profile.rawValue, "name": meeting.profile.folderName, "object": "folder",
                                   "parent_folder_id": NSNull(), "space_id": NSNull()] as [String: Any]],
            "space_membership": [] as [Any],
            "summary_markdown": summaryMD,
            "summary_text": summaryText(summary),
            "transcript": transcriptItems(meeting),
            "web_url": NSNull(),
            "tell_meetings": tm,
        ]
    }

    // MARK: Markdown wie granola_api_sync.py

    static func py(_ v: Any?) -> String {
        switch v {
        case nil, is NSNull: "None"
        case let s as String: s
        default: "\(v!)"
        }
    }

    static func metadataMarkdown(_ note: [String: Any], date: String) -> String {
        let title = note["title"] as? String ?? "Untitled"
        let id = note["id"] as? String ?? ""
        let folders = note["folder_membership"] as? [[String: Any]] ?? []
        let attendees = note["attendees"] as? [[String: Any]] ?? []
        let owner = note["owner"] as? [String: Any] ?? [:]
        let folderNames = folders.map { $0["name"] as? String ?? "" }.joined(separator: ", ")
        let attendeeNames = attendees.map { ($0["name"] as? String) ?? ($0["email"] as? String) ?? "" }.joined(separator: ", ")
        var lines = [
            rawFrontmatter(title: title, id: id, date: date, kind: "Metadata"),
            "# Granola Metadata",
            "",
            "- id: `\(id)`",
            "- title: \(title)",
            "- created_at: \(py(note["created_at"]))",
            "- updated_at: \(py(note["updated_at"]))",
            "- web_url: \(py(note["web_url"]))",
            "- owner: \(py(owner["name"])) <\(py(owner["email"]))>",
            "- folders: \(folderNames.isEmpty ? "none" : folderNames)",
            "- attendees: \(attendeeNames.isEmpty ? "none" : attendeeNames)",
        ]
        if let cal = note["calendar_event"] as? [String: Any], !cal.isEmpty {
            lines += ["", "## Calendar",
                      "- event_title: \(py(cal["event_title"]))",
                      "- organiser: \(py(cal["organiser"]))",
                      "- scheduled_start_time: \(py(cal["scheduled_start_time"]))",
                      "- scheduled_end_time: \(py(cal["scheduled_end_time"]))"]
        }
        lines.append("")
        return lines.joined(separator: "\n")
    }

    /// `transcript_to_markdown` über den „manual frontmatter“-Zweig (Speaker-Map vorhanden)
    static func transcriptMarkdown(_ note: [String: Any], date: String, manual: [String]) -> String {
        let title = note["title"] as? String ?? "Untitled"
        let id = note["id"] as? String ?? ""
        let transcript = note["transcript"] as? [[String: Any]] ?? []
        guard !transcript.isEmpty else { return "" }
        let attendees = (note["attendees"] as? [[String: Any]] ?? []).compactMap { ($0["name"] as? String) ?? ($0["email"] as? String) }
        let needsIdentity = !manual.contains { $0.hasPrefix("speaker_identity:") }
        let extra = ["conversation_facts:", "  eligible: true", "  source_format: granola-speaker-iso-range"]
            + (needsIdentity ? ["speaker_identity: mapped"] : []) + manual + yamlList("attendees", attendees)
        var lines = [rawFrontmatter(title: title, id: id, date: date, kind: "Transcript", pageType: "conversation", extra: extra),
                     "# Transcript", ""]
        for item in transcript {
            let sp = item["speaker"] as? [String: Any] ?? [:]
            let label = (sp["diarization_label"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? (sp["source"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "speaker"
            var stamp = ""
            if let s = item["start_time"] {
                stamp = " [\(py(s))"
                if let e = item["end_time"] { stamp += "–\(py(e))" }
                stamp += "]"
            }
            let text = (item["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { lines.append("**\(label)**\(stamp): \(text)") }
        }
        lines.append("")
        return lines.joined(separator: "\n\n")
    }

    // MARK: Schreiben

    static func pythonJSON(_ object: Any, sortKeys: Bool) throws -> Data {
        var opts: JSONSerialization.WritingOptions = [.prettyPrinted, .withoutEscapingSlashes]
        if sortKeys { opts.insert(.sortedKeys) }
        var d = try JSONSerialization.data(withJSONObject: object, options: opts)
        d.append(0x0A)
        return d
    }

    public static func isGranolaFolder(_ url: URL) -> Bool {
        let p = url.standardizedFileURL.resolvingSymlinksInPath().path.lowercased()
        return p.contains("/sources/granola")
    }

    /// Exportiertes Bundle eines gelöschten Meetings entfernen (Ordner `… -- tm_<id>` in `root`, auch nach Titelwechsel).
    /// Nie in einem echten Granola-Ordner. Rückgabe: entfernte Ordner. Wirft, wenn `root` nicht lesbar ist oder ein
    /// Bundle bleibt (dann behält `MeetingCleanup` die Aufgabe).
    @discardableResult
    public static func removeExport(meetingID: String, from root: URL) throws -> Int {
        let urls = try exportURLs(meetingID: meetingID, in: root)
        for url in urls { try FileManager.default.removeItem(at: url) }
        return urls.count
    }

    /// Vorhandene Bundles eines Meetings in `root` (leer für unsichere IDs, echte Granola-Ordner und einen fehlenden
    /// `root`). Jeder andere Lesefehler (Rechte, Volume weg) wird geworfen: ein unlesbarer Ordner ist nicht „aufgeräumt“.
    public static func exportURLs(meetingID: String, in root: URL) throws -> [URL] {
        guard !isGranolaFolder(root), MeetingID.isSafe(meetingID) else { return [] }
        let suffix = " -- tm_\(meetingID)"
        let children: [URL]
        do {
            children = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        } catch where isMissing(error) {
            return []
        }
        return children.filter { $0.lastPathComponent.hasSuffix(suffix) }
    }

    /// Nur „gibt es nicht“ (ENOENT) zählt als leer
    static func isMissing(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain, ns.code == NSFileReadNoSuchFileError || ns.code == NSFileNoSuchFileError { return true }
        if ns.domain == NSPOSIXErrorDomain, ns.code == Int(ENOENT) { return true }
        return (ns.userInfo[NSUnderlyingErrorKey] as? NSError).map { $0.domain == NSPOSIXErrorDomain && $0.code == Int(ENOENT) } ?? false
    }

    /// Exportiert `meeting` nach `root`. Vorhandenes Bundle gleicher ID wird ersetzt (neue Revision) oder in Ruhe gelassen.
    @discardableResult
    public static func export(_ meeting: Meeting, summary: MeetingSummary, to root: URL, exportedAt: Date = Date()) throws -> Outcome {
        guard AgentShareStore.canShare(meeting) else { throw ExportError.protectedMeeting }
        guard !isGranolaFolder(root) else { throw ExportError.refusingGranolaFolder(root.path) }
        guard MeetingID.isSafe(meeting.id) else { throw ExportError.writeFailed(meeting.id) }
        var meeting = meeting
        meeting.segments = TurnMerger.merge(meeting.segments)   // Echo-Markierung auch im Export (idempotent)
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let note = noteDictionary(meeting, summary: summary, exportedAt: exportedAt)
        let id = note["id"] as! String
        let date = String((note["created_at"] as! String).prefix(10))
        let final = root.appendingPathComponent("\(date) - \(slugify(meeting.title)) -- \(id)", isDirectory: true)
        let revision = (note["tell_meetings"] as! [String: Any])["content_revision"] as! String

        // Dedupe über die stabile ID (auch wenn sich der Titel und damit der Ordnername geändert hat)
        let existing = ((try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasSuffix(" -- \(id)") }
        if let old = existing.first,
           let data = try? Data(contentsOf: old.appendingPathComponent("note.json")),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           (obj["tell_meetings"] as? [String: Any])?["content_revision"] as? String == revision,
           old.lastPathComponent == final.lastPathComponent {
            return .unchanged(final)
        }

        let tmp = root.appendingPathComponent(".\(id).tmp-\(UUID().uuidString.prefix(8))", isDirectory: true)
        do {
            try fm.createDirectory(at: tmp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            func write(_ name: String, _ data: Data) throws {
                let u = tmp.appendingPathComponent(name)
                guard fm.createFile(atPath: u.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
                    throw ExportError.writeFailed(name)
                }
            }
            try write("note.json", pythonJSON(note, sortKeys: true))
            try write("metadata.md", Data(metadataMarkdown(note, date: date).utf8))
            let summaryMD = note["summary_markdown"] as! String
            try write("summary.md", Data((rawFrontmatter(title: meeting.title, id: id, date: date, kind: "Summary")
                + summaryMD.replacingOccurrences(of: #"\s+$"#, with: "", options: .regularExpression) + "\n").utf8))
            let transcript = note["transcript"] as! [[String: Any]]
            try write("transcript.json", pythonJSON(transcript, sortKeys: false))
            let tmd = transcriptMarkdown(note, date: date, manual: speakerLines(meeting))
            if !tmd.isEmpty { try write("transcript.md", Data(tmd.utf8)) }
            try write("notes.md", Data(notesMarkdown(meeting, header: rawFrontmatter(title: meeting.title, id: id, date: date, kind: "Notes")).utf8))
        } catch {
            try? fm.removeItem(at: tmp)
            throw error
        }

        if let old = existing.first {
            let trash = root.appendingPathComponent(".\(id).old-\(UUID().uuidString.prefix(8))", isDirectory: true)
            try fm.moveItem(at: old, to: trash)
            do { try fm.moveItem(at: tmp, to: final) } catch { try? fm.moveItem(at: trash, to: old); throw error }
            try? fm.removeItem(at: trash)
            for extra in existing.dropFirst() { try? fm.removeItem(at: extra) }
            return .replaced(final)
        }
        try fm.moveItem(at: tmp, to: final)
        return .written(final)
    }
}
