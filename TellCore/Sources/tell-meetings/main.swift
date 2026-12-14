import Foundation
import TellCore
import TellMCP
import TellMeetings

/// Smoke-Runner und Werkzeug für Tell Meetings.
///   tell-meetings smoke --out <ordner> [--profile point|kunde|privat|genai]
///   tell-meetings export --meeting <meeting.json> --out <ordner>
///   tell-meetings notice [--mode memoryOnlyTranscript|consentAudio|consentVideo] [--profile point]
///   tell-meetings detect                     (nur lesen: welche App nutzt gerade das Mikrofon)
///   tell-meetings capture-probe --seconds N  (echte Zwei-Spur-Aufnahme nur im RAM; braucht Mikrofon- und Systemaudio-Freigabe)
///   tell-meetings list [--json] [--include-protected] [--dir <ordner>]
///   tell-meetings show <id> [--json] [--include-protected] [--dir <ordner>]
///   tell-meetings search <wörter> [--json] [--include-protected] [--dir <ordner>]
///   tell-meetings share <id> [--dir <ordner>] [--shares <datei>]     (Meeting für Agents freigeben; POINT/Kunde nie)
///   tell-meetings revoke <id> [--shares <datei>]                      (Freigabe sofort widerrufen)
///   tell-meetings shares [--json] [--shares <datei>]                  (aktive und widerrufene Freigaben, ohne Inhalt)
///   tell-meetings quote <id> <segment> [--json] [--dir <ordner>] [--shares <datei>]   (Zitat wie `tell_quote`, nur freigegeben)
///   tell-meetings mcp [--include-protected] [--dir <ordner>] [--shares <datei>]   (MCP-Server über stdio, wie `tell-mcp`)
///   tell-meetings migrate [--dir <ordner>]                     (alte Klartext-Journale verschlüsseln)
///       `list`/`show`/`search` sind Lucas lokale Werkzeuge (alle Meetings). Der Agent-Pfad ist `tell-mcp`: nur freigegebene
///       Meetings. POINT/Kunde nur Metadaten, außer mit --include-protected (nur für lokale Empfänger, nie ein Cloud-Modell).
@main
struct TellMeetingsCLI {
    static func arg(_ name: String, _ args: [String]) -> String? {
        guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let cmd = args.first else { usage(); exit(2) }
        do {
            switch cmd {
            case "smoke": exit(try await smoke(args))
            case "export": exit(try await exportMeeting(args))
            case "notice":
                let mode = RecordingMode(rawValue: arg("--mode", args) ?? "") ?? .memoryOnlyTranscript
                let profile = MeetingPrivacyProfile(rawValue: arg("--profile", args) ?? "") ?? .point
                print(ConsentNotice.chatText(mode: mode, profile: profile))
                exit(0)
            case "detect":
                #if os(macOS)
                let usage = CoreAudioProcesses.inputUsage()
                let s = CallDetectionPolicy.suggestion(processes: usage, selfBundleID: Bundle.main.bundleIdentifier)
                print("Prozesse mit Audio: \(usage.count), davon mit Mikrofon: \(usage.filter(\.runningInput).count)")
                print(s.map { "Meeting erkannt: \($0.appName) (\($0.bundleID)) · Notizen starten? (kein Autostart)" } ?? "Kein Call erkannt")
                #endif
                exit(0)
            case "capture-probe": exit(try await captureProbe(args))
            case "list": exit(list(args))
            case "show": exit(try await show(args))
            case "search": exit(search(args))
            case "share": exit(share(args))
            case "revoke": exit(revoke(args))
            case "shares": exit(shares(args))
            case "quote": exit(quote(args))
            case "mcp": await MCPLauncher.run(Array(args.dropFirst())); exit(0)
            case "migrate":
                let n = archive(args).migrateLegacy()
                print("\(n) Klartext-Journale verschlüsselt")
                exit(0)
            default: usage(); exit(2)
            }
        } catch {
            fputs("Fehler: \(error)\n", stderr)
            exit(1)
        }
    }

    static func usage() {
        print("Nutzung: tell-meetings smoke --out <ordner> [--profile privat] | export --meeting <m.json> --out <ordner> | notice | detect | capture-probe --seconds 5 | list [--json] | show <id> [--json] [--include-protected] | search <wörter> [--json] | share <id> | revoke <id> | shares [--json] | quote <id> <segment> [--json] | mcp [--include-protected] | migrate  (Freigabe-Datei: --shares <datei>)")
    }

    static func smoke(_ args: [String]) async throws -> Int32 {
        guard let out = arg("--out", args) else { usage(); return 2 }
        let root = URL(fileURLWithPath: (out as NSString).expandingTildeInPath, isDirectory: true)
        let profile = MeetingPrivacyProfile(rawValue: arg("--profile", args) ?? "") ?? .privat
        var meeting = SyntheticMeeting.make(profile: profile)
        meeting.title = MeetingTitle.make(current: meeting.title, calendarTitle: meeting.calendarEventTitle,
                                          attendees: meeting.attendees, owner: meeting.owner, segments: meeting.segments)
        let t0 = Date()
        let summary = try await HybridSynthesizer().synthesize(meeting)
        let ms = Date().timeIntervalSince(t0) * 1000
        let first = try GranolaBundleExporter.export(meeting, summary: summary, to: root)
        let second = try GranolaBundleExporter.export(meeting, summary: summary, to: root)
        let merged = TurnMerger.merge(meeting.segments)

        var fails = 0
        func check(_ name: String, _ ok: Bool, _ detail: String = "") {
            if !ok { fails += 1 }
            print("\(ok ? "PASS" : "FAIL") \(name)\(detail.isEmpty ? "" : " – \(detail)")")
        }
        let bundle = first.url
        let files = Set((try? FileManager.default.contentsOfDirectory(atPath: bundle.path)) ?? [])
        check("Bundle-Dateien wie Granola + notes.md", files == ["note.json", "metadata.md", "summary.md", "transcript.json", "transcript.md", "notes.md"],
              files.sorted().joined(separator: ", "))
        check("Ordnername YYYY-MM-DD - slug -- tm_<id>", bundle.lastPathComponent.range(of: #"^\d{4}-\d{2}-\d{2} - .+ -- tm_synthetic-0001$"#, options: .regularExpression) != nil,
              bundle.lastPathComponent)
        check("Zweiter Export ist idempotent", second == .unchanged(bundle), "\(second)")
        check("Echo markiert, nichts gelöscht", merged.count == meeting.segments.count && merged.filter(\.isSuspectedEcho).map(\.id) == ["s03"])
        check("Gleichzeitiges „ja“ bleibt zwei Äußerungen", !merged.contains { ($0.id == "s04" || $0.id == "s05") && $0.isSuspectedEcho })
        check("Eigene Notizen in Reihenfolge und Wortlaut", summary.bullets.map(\.original) == meeting.notes.map(\.text))
        check("Späte Notiz findet Beleg im ganzen Meeting", summary.bullets.last?.scope == .global)
        let allClaims = summary.bullets.flatMap(\.claims)
        let violations = allClaims.flatMap { NumberGuard.verify($0, segments: merged, notes: meeting.notes) }
        check("NumberGuard: 0 unbelegte Zahlen in der Ausgabe", violations.isEmpty, violations.map(\.description).joined(separator: "; "))
        let trap = EvidencedClaim(text: "Beschluss: 15 Euro pro Stunde", kind: .decision,
                                  evidence: [Evidence(segment: merged.first { $0.id == "s02" }!, quote: SyntheticMeeting.budgetSentence)])
        check("NumberGuard: „Beschluss: 15 Euro“ fällt durch", NumberGuard.verify(trap, segments: merged) == [.claimBinding("15 Euro")])
        check("To-dos nur aus Notiz und Zusage", summary.todos.count == 2)
        check("Nicht notiertes Thema erkannt", summary.gaps.contains { $0.segmentIds.contains("s09") })
        check("Sprechender Titel", meeting.title != "New note", meeting.title)
        let audio = ((try? FileManager.default.subpathsOfDirectory(atPath: root.path)) ?? []).filter { $0.hasSuffix(".wav") || $0.hasSuffix(".part") }
        check("Kein Audio im Export", audio.isEmpty)
        print(String(format: "Synthese %.1f ms · Bundle: %@", ms, bundle.path))
        print(fails == 0 ? "ERGEBNIS: OK" : "ERGEBNIS: \(fails) FAIL")
        return fails == 0 ? 0 : 1
    }

    static func archive(_ args: [String]) -> MeetingArchive {
        if let d = arg("--dir", args) { return MeetingArchive(dir: URL(fileURLWithPath: (d as NSString).expandingTildeInPath, isDirectory: true)) }
        return MeetingArchive()
    }

    static func shareStore(_ args: [String]) -> AgentShareStore {
        if let f = arg("--shares", args) { return AgentShareStore(url: URL(fileURLWithPath: (f as NSString).expandingTildeInPath)) }
        return AgentShareStore()
    }

    /// Positionsargumente nach dem Befehl (ohne Flags und deren Werte)
    static func positional(_ args: [String]) -> [String] {
        var out: [String] = [], i = 1
        while i < args.count {
            if ["--dir", "--shares", "--glossary"].contains(args[i]) { i += 2; continue }
            if !args[i].hasPrefix("--") { out.append(args[i]) }
            i += 1
        }
        return out
    }

    static func share(_ args: [String]) -> Int32 {
        guard let id = positional(args).first else { usage(); return 2 }
        guard let m = archive(args).meeting(id) else { fputs("Kein Meeting mit ID \(id)\n", stderr); return 1 }
        if let access = AgentAccessStore().recorded(), !access.enabled || access.meetings == .off {
            fputs("\(id): Meetings sind für Agents aus. Einschalten in Tell unter Einstellungen › KI-Agents.\n", stderr)
            return 1
        }
        switch shareStore(args).share(m) {
        case .success(let s):
            print("\(id): für Agents freigegeben (Revision \(s.revision)). Widerruf: tell-meetings revoke \(id)")
            return 0
        case .failure(.protectedProfile):
            fputs("\(id): bleibt lokal: Profil \(m.profile.rawValue) lässt sich nicht für Agents freigeben (gilt für alle Lokal-Profile).\n", stderr)
            return 1
        case .failure(.saveFailed):
            fputs("\(id): Freigabe konnte nicht gespeichert werden (\(shareStore(args).url.path)).\n", stderr)
            return 1
        }
    }

    static func revoke(_ args: [String]) -> Int32 {
        guard let id = positional(args).first else { usage(); return 2 }
        let store = shareStore(args)
        if case .never = store.state(id) { print("\(id): war nie freigegeben"); return 0 }
        guard store.revoke(id) else { fputs("\(id): Widerruf konnte nicht gespeichert werden (\(store.url.path)).\n", stderr); return 1 }
        print("\(id): Freigabe widerrufen, gilt sofort (auch für laufende tell-mcp-Prozesse)")
        return 0
    }

    static func shares(_ args: [String]) -> Int32 {
        let all = shareStore(args).all()
        let iso = ISO8601DateFormatter()
        if args.contains("--json") {
            let rows = all.map { s -> [String: Any] in
                ["meeting": s.meetingID, "state": s.isActive ? "shared" : "revoked", "shared_at": iso.string(from: s.sharedAt),
                 "revoked_at": s.revokedAt.map { iso.string(from: $0) } as Any? ?? NSNull(), "revision": s.revision]
            }
            FileHandle.standardOutput.write(MeetingAgentJSON.data(["schema": 1, "kind": "meeting.shares", "shares": rows]))
        } else if all.isEmpty {
            print("Keine Freigaben")
        } else {
            for s in all {
                let state = s.revokedAt.map { "widerrufen \(iso.string(from: $0))" } ?? "aktiv seit \(iso.string(from: s.sharedAt))"
                print("\(s.meetingID)  \(state)  Revision \(s.revision)")
            }
        }
        return 0
    }

    static func quote(_ args: [String]) -> Int32 {
        let p = positional(args)
        guard p.count >= 2 else { usage(); return 2 }
        guard let m = archive(args).meeting(p[0]) else { fputs("Kein Meeting mit ID \(p[0])\n", stderr); return 1 }
        let store = shareStore(args), gate = AgentGate.load()
        guard gate.meeting(m, store.record(m.id)), let rev = store.revision(for: m, wholeArea: gate.agents.meetings == .on) else {
            if case .revoked = store.state(m.id) { fputs("\(m.id): Freigabe widerrufen (access_revoked)\n", stderr) }
            else { fputs("\(m.id): nicht freigegeben (tell-meetings share \(m.id))\n", stderr) }
            return 1
        }
        guard let seg = m.segment(p[1]) else { fputs("Kein Segment \(p[1]) in \(m.id)\n", stderr); return 1 }
        let q = MeetingAgentJSON.quote(m, segment: seg, revision: rev)
        if args.contains("--json") {
            FileHandle.standardOutput.write(MeetingAgentJSON.data(q))
        } else {
            print("\(q["speaker_label"] as? String ?? "") \(MeetingTime.label(seg.t0)): \(seg.text)")
            print(q["playback"] as? String ?? "")
        }
        return 0
    }

    static func list(_ args: [String]) -> Int32 {
        let include = args.contains("--include-protected")
        let meetings = archive(args).load()
        if args.contains("--json") {
            let out: [String: Any] = ["schema": MeetingAgentJSON.schema, "meetings": meetings.map { MeetingAgentJSON.header($0, includeProtected: include) }]
            FileHandle.standardOutput.write(MeetingAgentJSON.data(out))
        } else {
            for m in meetings {
                let h = MeetingAgentJSON.header(m, includeProtected: include)
                let title = (h["title"] as? String) ?? "(geschützt)"
                print("\(m.id)  \(m.startedAt.formatted(date: .abbreviated, time: .shortened))  \(m.profile.rawValue)  \(title)")
            }
        }
        return 0
    }

    static func search(_ args: [String]) -> Int32 {
        var words: [String] = []
        var i = 1
        while i < args.count {
            if args[i] == "--dir" || args[i] == "--shares" { i += 2; continue }
            if args[i].hasPrefix("--") { i += 1; continue }
            words.append(args[i]); i += 1
        }
        guard !words.isEmpty else { usage(); return 2 }
        let include = args.contains("--include-protected")
        let r = MeetingSearch.search(words.joined(separator: " "), in: archive(args).load(), includeProtected: include)
        if args.contains("--json") {
            let hits = r.hits.map { h -> [String: Any] in
                ["meeting_id": h.meetingId, "meeting_title": h.meetingTitle, "field": h.field.rawValue, "ref_id": h.refId as Any? ?? NSNull(),
                 "t": h.t as Any? ?? NSNull(), "speaker": h.speaker as Any? ?? NSNull(), "quote": h.snippet]
            }
            FileHandle.standardOutput.write(MeetingAgentJSON.data(["schema": MeetingAgentJSON.schema, "hits": hits, "withheld_meetings": r.withheldMeetings]))
        } else {
            for h in r.hits { print("\(h.meetingId)  \(h.t.map(MeetingTime.label) ?? "     ")  \(h.speaker ?? h.field.rawValue): \(h.snippet)") }
            if r.withheldMeetings > 0 { print("(\(r.withheldMeetings) geschützte Meetings nicht durchsucht, --include-protected)") }
        }
        return 0
    }

    static func show(_ args: [String]) async throws -> Int32 {
        guard args.count > 1, !args[1].hasPrefix("--") else { usage(); return 2 }
        guard let m = archive(args).meeting(args[1]) else { fputs("Kein Meeting mit ID \(args[1])\n", stderr); return 1 }
        let include = args.contains("--include-protected")
        let summary = MeetingAgentJSON.isProtected(m.profile) && !include ? nil : try await HybridSynthesizer().synthesize(m)
        let full = MeetingAgentJSON.full(m, summary: summary, includeProtected: include)
        if args.contains("--json") {
            FileHandle.standardOutput.write(MeetingAgentJSON.data(full))
        } else if full["withheld"] as? Bool == true {
            print("\(m.id): Profil \(m.profile.rawValue), Inhalt geschützt (--include-protected nur für lokale Empfänger)")
        } else {
            print("# \(m.title)")
            for b in summary?.bullets ?? [] {
                print("- \(b.original)")
                for c in b.claims { print("    \(c.text) [\(c.evidence.map { MeetingTime.label($0.t0) }.joined(separator: ", "))]") }
            }
        }
        return 0
    }

    static func exportMeeting(_ args: [String]) async throws -> Int32 {
        guard let m = arg("--meeting", args), let out = arg("--out", args) else { usage(); return 2 }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        var meeting = try dec.decode(Meeting.self, from: Data(contentsOf: URL(fileURLWithPath: (m as NSString).expandingTildeInPath)))
        meeting.title = MeetingTitle.make(current: meeting.title, calendarTitle: meeting.calendarEventTitle,
                                          attendees: meeting.attendees, owner: meeting.owner, segments: meeting.segments)
        let summary = try await HybridSynthesizer().synthesize(meeting)
        let r = try GranolaBundleExporter.export(meeting, summary: summary,
                                                 to: URL(fileURLWithPath: (out as NSString).expandingTildeInPath, isDirectory: true))
        print("\(r) · \(summary.bullets.count) Notizen · \(summary.unsure.count) unsicher · \(summary.gaps.count) Lücken")
        return 0
    }

    static func captureProbe(_ args: [String]) async throws -> Int32 {
        #if os(macOS)
        guard #available(macOS 14.2, *) else { print("Process Tap braucht macOS 14.2+"); return 1 }
        let seconds = Double(arg("--seconds", args) ?? "5") ?? 5
        let micBuf = MemoryOnlyAudioBuffer(), sysBuf = MemoryOnlyAudioBuffer()
        let t0 = ProcessInfo.processInfo.systemUptime
        let clock: @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime }
        let micMeter = TrackMeter(startedAt: t0), sysMeter = TrackMeter(startedAt: t0)
        var session = MeetingSessionState()
        try session.userStarted(consent: .memoryOnly)   // der Aufruf dieses Befehls ist der Klick
        let capture = DualTrackCapture(micSink: MeteredSink(micBuf, meter: micMeter, clock: clock),
                                       systemSink: MeteredSink(sysBuf, meter: sysMeter, clock: clock))
        try capture.start(session: session)
        try await Task.sleep(for: .seconds(seconds))
        let now = ProcessInfo.processInfo.systemUptime
        let micState = micMeter.evaluate(now: now), sysState = sysMeter.evaluate(now: now)
        capture.stop()
        func line(_ name: String, _ m: TrackMeter, _ h: TrackHealth) -> String {
            let state: String
            switch h {
            case .ok: state = "Signal"
            case .noFrames: state = "keine Daten"
            case .silent(_, let zeros): state = zeros ? "nur digitale Nullen" : "still (unter -80 dBFS)"
            }
            return String(format: "%@: %.1f s Frames, %.1f s hörbar, Spitze %.3f, %@", name,
                          Double(m.frames) / 16_000, Double(m.audibleFrames) / 16_000, m.peak, state)
        }
        print(line("Mikrofon", micMeter, micState))
        print(line("Systemaudio", sysMeter, sysState))
        print(String(format: "Tap-Format %.0f Hz, %d Kanäle", capture.system.format.mSampleRate, capture.system.format.mChannelsPerFrame))
        micBuf.purge(); sysBuf.purge()
        print("Audio verworfen, nichts auf Platte geschrieben.")
        // Erfolg nur mit hörbarem Signal auf beiden Spuren: Samples aus lauter Nullen zählen nicht (Reliability P0 #1)
        return micMeter.heardSignal && sysMeter.heardSignal ? 0 : 1
        #else
        return 1
        #endif
    }
}
