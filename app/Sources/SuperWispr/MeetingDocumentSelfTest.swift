import AppKit
import SwiftUI
import TellCore
import TellMeetings

/// Meeting-Dokument (T4), verdichtete Notizen mit Belegen (T5), Follow-up (T8), Agent-Freigabe und Deep-Link.
/// Headless: keine Fenster, keine Tasten, kein Mikrofon. Der Kopf wird offscreen gemessen.
extension MeetingsSelfTest {
    final class Probe: TrackSink, @unchecked Sendable {
        var frames = 0
        func append(_ samples: [Int16], t: Double) { frames += samples.count }
    }

    static func document(report: (String, Bool, String) -> Void, make: () -> MeetingsController, archive: URL, root: URL,
                         clock: Clock, captures: () -> [MeetingsRenderer.FakeCapture]) async {
        // 20) Eine Spalte höchstens 600 pt, Kopf = genau eine Kopfzeile und eine Metazeile
        let c = make()
        c.agentShares = AgentShareStore(url: root.appendingPathComponent("shares-a.json"))
        c.newMeeting()
        c.setProfile(.point)
        // Kopf-Aufbau aus dem Quelltext (AppKit-Layout geht im Selftest nicht, der Renderer misst die Pixel)
        var headerRows = -1, metaRows = -1, otherRows = -1
        let sourceDir = Tell40SelfTest.sourceDirectory   // nil außerhalb eines Quell-Checkouts: Kopf-Zählung übersprungen
        if let dir = sourceDir,
           let text = try? String(contentsOf: dir.appendingPathComponent("MeetingDocument.swift"), encoding: .utf8),
           let a = text.range(of: "struct MeetingHeaderView"), let b = text.range(of: "struct MeetingMetaRow") {
            let header = String(text[a.lowerBound..<b.lowerBound])
            headerRows = header.components(separatedBy: ".frame(height: MeetingLayout.titleRow)").count - 1
            metaRows = header.components(separatedBy: "MeetingMetaRow(meetings: meetings).frame(height: MeetingLayout.metaRow)").count - 1
            otherRows = header.components(separatedBy: "VStack(").count - 1
        }
        let expected = MeetingHeaderView.height
        let window = MeetingLayout.window.width
        let columns = [MeetingLayout.columnWidth(available: window),
                       MeetingLayout.columnWidth(available: window - MeetingLayout.drawerWidth - 1),
                       MeetingLayout.columnWidth(available: 620)]
        report("Meeting-Dokument (T4): eine zentrierte Spalte ≤ 600 pt (980 pt Fenster, mit Schublade 300 pt, Hauptfenster 620 pt), Kopf misst genau 1 Kopfzeile + 1 Metazeile",
               columns.allSatisfy { $0 <= MeetingLayout.columnMax && $0 >= 300 } && columns[0] == 600 && MeetingLayout.drawerWidth == 300
               && (sourceDir == nil || (headerRows == 1 && metaRows == 1 && otherRows == 1)) && expected < 110,
               (sourceDir == nil ? "Quelltext übersprungen (kein Repo) · " : "") + "Spalten \(columns.map { Int($0) }), Kopfzeilen \(headerRows), Metazeilen \(metaRows), Stapel \(otherRows), Kopf \(Int(expected)) pt")

        // 21) Metazeile: eine Zeile Wörter, genau ein Primär-Knopf je Zustand, kein „Nur Text (RAM)“, „Gesichert bis“ erst ab 5 s
        let before = (c.meta, c.primaryTitle)
        _ = c.start()
        let recTitle = c.primaryTitle
        c.commit()
        let fresh = c.meta
        _ = c.editorChanged([.init(id: nil, text: "Budget 50 Euro")])
        clock.advance(4)
        let at4 = c.meta.status
        clock.advance(2)
        let at6 = c.meta.status
        c.commit()
        await c.stop()
        let after = (c.meta, c.primaryTitle)
        let lines = [before.0, fresh, after.0].map(\.text)
        report("Meeting-Metazeile (T4/U5): eine Zeile („Lokal“, nach dem Call „1 min, Lokal“), Primär Starten/Stoppen/Follow-up, kein „Nur Text (RAM)“, „Gesichert bis“ erst nach 5 s Rückstand",
               lines.allSatisfy { !$0.contains("\n") && !$0.contains("RAM") && !$0.contains("Nur Text") }
               && before.0.text == "Lokal" && before.1 == "Starten" && recTitle == "Stoppen" && fresh.status == nil
               && at4 == nil && (at6 ?? "").hasPrefix("Gesichert bis") && after.1 == "Follow-up" && after.0.duration != nil
               && after.0.text.hasSuffix("Lokal"),
               "\(lines), 4 s „\(at4 ?? "-")“, 6 s „\(at6 ?? "-")“")

        // 22) Transkript standardmäßig zu: neu, Start, Stopp, Öffnen; Klick auf `Transkript` öffnet die Schublade
        let d = make()
        d.newMeeting()
        let closedNew = d.drawer == nil
        _ = d.start()
        let closedStart = d.drawer == nil
        d.toggleTranscript()
        let opens = d.drawer == .transcript && d.transcriptVisible
        d.toggleTranscript()
        await d.stop()
        let closedStop = d.drawer == nil
        d.open(SyntheticMeeting.make())
        let closedOpen = d.drawer == nil
        d.toggleTranscript(); d.toggleTranscript()
        report("Meeting-Transkript (T4): standardmäßig zugeklappt (neu, Start, Stopp, Öffnen), `Transkript` öffnet und schließt die rechte Schublade",
               closedNew && closedStart && opens && closedStop && closedOpen && d.drawer == nil,
               "neu \(closedNew), Start \(closedStart), auf \(opens), Stopp \(closedStop), Öffnen \(closedOpen)")

        // 23) Call-Spur stumm, obwohl ein Call läuft: `Call` orange und „Call-Ton kommt nicht an“ in < 21 s
        let e = make()
        e.callAudioExpected = { true }
        e.newMeeting()
        _ = e.start()
        guard let cap = captures().last else { report("Call stumm: Attrappe fehlt", false, ""); return }
        var warnAt: Double?
        for step in 1...100 {
            cap.mic.append(speech(0.25), t: Double(step) * 0.25)
            if step > 40 { cap.system.append(zeros(0.25), t: Double(step) * 0.25) }   // ab 10 s digitale Nullen
            clock.advance(0.25)
            e.checkTracks()
            if warnAt == nil, e.callSilent { warnAt = Double(step) * 0.25 }
        }
        let warnMeta = e.meta
        let single = e.trackNotice == nil
        for step in 1...4 {
            cap.system.append(speech(0.25), t: 25 + Double(step) * 0.25)
            cap.mic.append(speech(0.25), t: 25 + Double(step) * 0.25)
            clock.advance(0.25)
            e.checkTracks()
        }
        let recovered = !e.callSilent && e.meta.status != "Call-Ton kommt nicht an" && !e.meta.warns
        await e.stop()
        let f = make()
        f.callAudioExpected = { false }
        f.newMeeting()
        _ = f.start()
        for _ in 1...100 { captures().last?.mic.append(speech(0.25), t: 0); clock.advance(0.25); f.checkTracks() }
        let quietWithoutCall = !f.callSilent
        await f.stop()
        report("Meeting Call stumm (T4): Call-Spur ohne Frames bzw. unter −80 dBFS bei laufendem Call → `Call` orange und „Call-Ton kommt nicht an“ in < 21 s, kein zweiter Hinweis, erholt sich, ohne Call keine Warnung",
               (warnAt ?? 99) <= 21 && (warnAt ?? 0) >= 19 && warnMeta.status == "Call-Ton kommt nicht an" && warnMeta.warns && single
               && recovered && quietWithoutCall,
               "Warnung nach \(warnAt ?? -1) s, Meta „\(warnMeta.text)“, erholt \(recovered), ohne Call ruhig \(quietWithoutCall)")

        // 24) Agent-Freigabe (D-006) über den Controller: freigeben, widerrufen; POINT bleibt lokal
        let storeURL = root.appendingPathComponent("shares-b.json")
        let g = make()
        g.agentShares = AgentShareStore(url: storeURL)
        g.newMeeting()
        g.setProfile(.privat)
        let notBeforeStart = !g.shareWithAgent()
        _ = g.start()
        let shared = g.shareWithAgent() && g.isSharedWithAgent && AgentShareStore(url: storeURL).isShared(g.meeting?.id ?? "")
        let menuShared = g.shareMenuTitle
        let metaShared = g.meta.status
        let revoked = g.revokeAgentShare()
        var revokedState = false
        if case .revoked = AgentShareStore(url: storeURL).state(g.meeting?.id ?? "") { revokedState = true }
        await g.stop()
        let p = make()
        p.agentShares = AgentShareStore(url: storeURL)
        p.newMeeting()
        p.setProfile(.point)
        _ = p.start()
        let pointLocal = !p.canShareWithAgent && !p.shareWithAgent() && p.shareMenuTitle == "Lokal: nur auf diesem Mac"
        await p.stop()
        report("Meeting Agent-Freigabe (D-006/U5): erst ab Start, „Für meinen Agenten freigeben“ trägt ein, „Zugriff widerrufen“ wirkt sofort, ein Lokal-Profil zeigt nur „Lokal: nur auf diesem Mac“",
               notBeforeStart && shared && menuShared == "Zugriff widerrufen" && metaShared == "für deinen Agenten freigegeben"
               && revoked && revokedState && !g.isSharedWithAgent && g.shareMenuTitle == "Für meinen Agenten freigeben" && pointLocal,
               "vorher \(notBeforeStart), frei \(shared), Menü „\(menuShared)“, widerrufen \(revokedState), lokal \(pointLocal)")

        // 25) Deep-Link `tell://meeting/<id>/<seg>`: öffnet, Transkript auf, Segment markiert, Abspielen nur mit Audio
        var withAudio = SyntheticMeeting.make(profile: .privat)
        withAudio.id = "link-audio"
        withAudio.consent = ConsentRecord(mode: .consentAudio, givenAt: Date(timeIntervalSince1970: 1_796_400_000), by: .chat)
        var textOnly = SyntheticMeeting.make(profile: .privat)
        textOnly.id = "link-text"
        let h = make()
        h.archiveStore.save(withAudio)
        h.archiveStore.save(textOnly)
        var played: [Double] = []
        h.audioFile = { m, _ in m.consent.mode == .consentAudio ? URL(fileURLWithPath: "/dev/null") : nil }
        h.playAudio = { _, t in played.append(t); return true }
        h.audioLocation = { m, _, t in m.consent.mode == .consentAudio ? (URL(fileURLWithPath: "/dev/null"), t) : nil }
        let seg = withAudio.segments[min(3, withAudio.segments.count - 1)]
        func link(_ id: String) -> AgentShareStore.Link? {
            URL(string: AgentShareStore.quoteLink(meeting: id, segment: seg.id, revision: 1)).flatMap(AgentShareStore.parse)
        }
        let openedAudio = link("link-audio").map { h.open(link: $0) } ?? false
        let audioOK = openedAudio && h.meeting?.id == "link-audio" && h.screen == .document && h.drawer == .transcript
            && h.focusedSegment == seg.id && played == [seg.t0] && h.playingFrom == seg.t0
        let openedText = link("link-text").map { h.open(link: $0) } ?? false
        let textOK = openedText && h.meeting?.id == "link-text" && h.drawer == .transcript && h.focusedSegment == seg.id && played.count == 1
        let unknown = !(link("gibt-es-nicht").map { h.open(link: $0) } ?? true)
        report("Meeting Deep-Link (D-006): open(link:) öffnet das Meeting, klappt das Transkript auf, markiert das Segment, spielt nur mit Audio ab \(MeetingTime.label(seg.t0)), unbekannte ID bleibt zu",
               audioOK && textOK && unknown,
               "Audio \(audioOK) (gespielt \(played)), Text \(textOK), unbekannt \(unknown)")

        // 26) Follow-up (T8): 3 bis 6 Zeilen, jede Zahl und Zusage mit Beleg, `In Mail öffnen` = genau ein mailto, nichts gesendet
        let k = make()
        var opened: [URL] = []
        k.openURL = { opened.append($0); return true }
        var yoga = SyntheticMeeting.make(profile: .privat)
        yoga.title = "Yoga-Kurs Planung mit Sam"
        yoga.attendees = [SyntheticMeeting.owner, Attendee(name: "Sam Beispiel", email: "sam@example.com")]
        k.open(yoga)
        await k.showFollowUp()
        let draft = k.followUp
        let draftLines = draft?.lines ?? []
        let evidenced = draftLines.allSatisfy { l in
            let spans = NumberGuard.numberSpans(l.text)
            return HybridSynthesizer.numberLinks(in: l.text, evidence: l.evidence).count == spans.count
                && ((l.kind != .todo && spans.isEmpty) || !l.evidence.isEmpty)
        }
        let noneBeforeClick = opened.isEmpty
        k.openFollowUpInMail()
        let mail = opened.first
        report("Follow-up (T8): Entwurf in der Schublade an Sam, \(draftLines.count) Zeilen mit Beleg je Zahl und Zusage, `In Mail öffnen` übergibt genau einen mailto-Entwurf, Tell sendet nichts",
               k.drawer == .followUp && (FollowUpDraft.minLines...FollowUpDraft.maxLines).contains(draftLines.count) && evidenced
               && draft?.greeting == "Hallo Sam," && draft?.subject == "Follow-up: Yoga-Kurs Planung mit Sam" && noneBeforeClick
               && opened.count == 1 && mail?.scheme == "mailto" && mail?.absoluteString.hasPrefix("mailto:sam@example.com?subject=") == true,
               "Zeilen \(draftLines.map(\.text)), geöffnet \(opened.map { String($0.absoluteString.prefix(48)) })")

        // 27) Jede Zahl im ergänzten Dokument öffnet ihren Beleg (Zeile und Zahl), 0 Zahlen ohne Quelle
        var total = 0, linked = 0, wrong = 0, cards = 0
        var unlinkedNotes: [String] = []
        for m in [SyntheticMeeting.make(), withAudio] {
            guard let s = try? await HybridSynthesizer(enricher: ExtractiveEnricher()).synthesize(m) else { wrong += 1; continue }
            let model = MeetingNotesModel.make(s, meeting: m)
            k.open(m)
            for row in model.rows {
                let spans = NumberGuard.numberSpans(row.text)
                if row.kind == .note {
                    // Lucas eigene Zahl: Quelle ist Luca; verlinkt, wenn das Transkript sie wörtlich trägt
                    if row.links.count < spans.count { unlinkedNotes.append(row.text) }
                    continue
                }
                total += spans.count
                linked += row.links.count
                for (j, l) in row.links.enumerated() {
                    let value = NumberGuard.numberSpans(l.text).first?.value
                    if !NumberGuard.numberSpans(l.evidence.quote).contains(where: { $0.value == value }) { wrong += 1 }
                    guard let hit = model.link(for: MeetingNotesModel.linkURL(row: row.id, index: j)), hit.link == l else { wrong += 1; continue }
                    k.showEvidence(hit.link.evidence, anchor: hit.row.id, number: hit.link.text)
                    if k.evidenceFocus?.evidence == l.evidence && k.focusedSegment == l.evidence.segmentId { cards += 1 }
                    k.closeEvidence()
                }
            }
        }
        report("Meeting-Belege (T5): jede Zahl in Ergänzungen, Lücken und offenen Punkten ist klickbar und öffnet genau ihren Beleg (gleicher Wert im Originalsatz), 0 Zahlen ohne Quelle",
               total > 0 && linked == total && cards == total && wrong == 0,
               "Zahlen \(total), verlinkt \(linked), Karten \(cards), falsch \(wrong), eigene Zahlen ohne Transkript \(unlinkedNotes.count)")

        // 28) Transkript-Absätze je Sprecher, kurze Antworten (< 3 Wörter) hängen am vorigen Block
        func segment(_ id: String, _ speaker: String, _ t0: Double, _ t1: Double, _ text: String) -> TranscriptSegment {
            let source: AudioSource = speaker == "owner" ? .microphone : .system(process: nil)
            return TranscriptSegment(id: id, source: source,
                                     attribution: SpeakerAttribution(speakerId: speaker, label: speaker, status: .unknown, evidence: "Test"),
                                     t0: t0, t1: t1, text: text)
        }
        let groups = MeetingTranscriptGroups.make([
            segment("a", "owner", 0, 4, "Wir starten den Kurs am zwölften Januar."),
            segment("b", "system-A", 4.4, 5, "Ja, genau."),
            segment("c", "owner", 5.5, 9, "Dann brauchen wir die Flyer bis Freitag."),
            segment("d", "system-A", 12, 16, "Die Hallenmiete bleibt bei dreihundert Euro."),
            segment("e", "owner", 16.5, 17, "Super."),
        ])
        report("Meeting-Transkript (T4): Absätze je Sprecher, „Ja, genau.“ und „Super.“ hängen am vorigen Block statt eigene Blöcke zu öffnen",
               groups.count == 2 && groups[0].ids == ["a", "b", "c"] && groups[0].parts[1].role == .them && groups[1].ids == ["d", "e"],
               "\(groups.map(\.ids))")

        // 29) Mini-Pegel: dieselbe dB-Kurve wie die Pille, Pegel aus dem Audio-Pfad, stumme Spur fällt auf 0
        let level = MeetingLevel()
        let probe = Probe()
        let tap = MeetingLevelTap(probe, level: level, clock: { clock.now })
        let amp = 0.05
        tap.append((0..<1_600).map { Int16(sin(Double($0) * 0.3) * amp * 32_767) }, t: 0)
        let rms = Float(amp / 2.0.squareRoot())
        let live = level.perceptual(now: clock.now)
        let stale = level.perceptual(now: clock.now + MeetingLevel.staleAfter + 0.01)
        let curve = abs(AudioCapture.perceptualLevel(rms: pow(10, -28 / 20)) - pow(0.5, 0.82)) < 0.001
        report("Meeting Mini-Pegel (T4): RMS je Block → 20·log10 → (dB+46)/36 → ^0,82 wie die Pille, Block geht weiter an die Senke, ohne Frames nach 0,35 s flach, höchstens 30 Bilder/s",
               probe.frames == 1_600 && abs(live - AudioCapture.perceptualLevel(rms: rms)) < 0.01 && live > 0.3 && stale == 0 && curve
               && MeetingLevelMeter.fps <= 30 && MeetingLevelMeter.barCount == 5 && MeetingLevelMeter.height == 14,
               String(format: "Pegel %.2f, danach %.2f", live, stale))
    }
}
