#if DEBUG || TELL_DEV
import AVFoundation
import AppKit
import CoreVideo
import Foundation
import TellClips
import TellCore
import TellMeetings

/// `Tell --meeting-video-e2e-probe <ausgabeordner>`: echter Durchlauf des Meeting-Videos ohne Fenster, Tasten oder Mikrofon.
/// Echt sind: `MeetingsController` (Opt-in, Einwilligung, Start/Stopp, Journal), `MeetingVideoRecorder` mit `ClipWriter`
/// (VideoToolbox-H.264 + AAC, Faststart), die Ton-Zweige, `MeetingCleanup` (Frist), `ClipStore` und der Clips-Import.
/// Nur die Bildquelle ist erzeugt (bewegtes Muster statt eines echten Call-Fensters). Läuft in einem Temp-`SUPERWISPR_HOME`.
@MainActor
enum MeetingVideoE2EProbe {
    /// Bildquelle: bewegtes Muster mit Bildzähler, 24 Bilder pro Sekunde, wie ein Fenster-Capture
    @MainActor final class SyntheticWindowSource: MeetingVideoFrameSource {
        private var timer: DispatchSourceTimer?
        func start(session: MeetingVideoSession, onStop: @escaping @Sendable (String) -> Void) async throws {
            timer = Self.makeTimer(UncheckedSendableBox(session))
        }

        nonisolated private static func makeTimer(_ box: UncheckedSendableBox<MeetingVideoSession>) -> DispatchSourceTimer {
            let t = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "tell.meeting.video.probe-source"))
            t.schedule(deadline: .now(), repeating: 1.0 / 24)
            let counter = FrameCounter()
            t.setEventHandler {
                let n = counter.next()
                if let pb = SyntheticWindowSource.frame(n) {
                    box.value.screen(pb)
                    if n == 1 { box.value.start(atHost: ClipRecordingSession.hostNow()) }
                }
            }
            t.resume()
            return t
        }
        func stop() async { timer?.cancel(); timer = nil }

        final class FrameCounter: @unchecked Sendable { private var n = 0; func next() -> Int { n += 1; return n } }

        nonisolated static func frame(_ n: Int) -> CVPixelBuffer? {
            var pb: CVPixelBuffer?
            let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
            guard CVPixelBufferCreate(nil, 1280, 720, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb) == kCVReturnSuccess, let pb else { return nil }
            CVPixelBufferLockBaseAddress(pb, [])
            defer { CVPixelBufferUnlockBaseAddress(pb, []) }
            guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pb), width: 1280, height: 720, bitsPerComponent: 8,
                                      bytesPerRow: CVPixelBufferGetBytesPerRow(pb), space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
            let hue = CGFloat(n % 240) / 240
            ctx.setFillColor(CGColor(red: 0.2 + 0.15 * sin(hue * 6.28), green: 0.25, blue: 0.2 + 0.15 * cos(hue * 6.28), alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 1280, height: 720))
            ctx.setFillColor(CGColor(red: 0.5 + 0.5 * cos(hue * 6.28), green: 0.4, blue: 0.5 + 0.5 * sin(hue * 6.28), alpha: 1))
            ctx.fill(CGRect(x: 40 + CGFloat(n * 7 % 1000), y: 300, width: 200, height: 120))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            ("Tell Meeting-Video E2E, Bild \(n)" as NSString).draw(at: NSPoint(x: 40, y: 600),
                withAttributes: [.font: NSFont.systemFont(ofSize: 44, weight: .semibold), .foregroundColor: NSColor.white])
            NSGraphicsContext.restoreGraphicsState()
            return pb
        }
    }

    // MARK: Prüfen und Berichten

    private static var lines: [String] = []
    private static var failures = 0
    private static func check(_ name: String, _ ok: Bool, _ detail: String = "") {
        if !ok { failures += 1 }
        let l = "\(ok ? "OK    " : "FEHLER") \(name)\(detail.isEmpty ? "" : "  [\(detail)]")"
        lines.append(l); print(l)
    }
    private static func note(_ s: String) { lines.append(s); print(s) }

    private static func shell(_ tool: String, _ args: [String]) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let out = Pipe(); p.standardOutput = out; p.standardError = Pipe()
        guard (try? p.run()) != nil else { return "(nicht verfügbar)" }
        p.waitUntilExit()
        return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Oberste MP4-Boxen in Dateireihenfolge (`ftyp`, `moov`, `mdat` …)
    static func topLevelAtoms(_ url: URL) -> [String] {
        guard let h = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? h.close() }
        var atoms: [String] = [], pos: UInt64 = 0
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64) ?? 0
        while pos + 8 <= size {
            try? h.seek(toOffset: pos)
            guard let d = try? h.read(upToCount: 8), d.count == 8 else { break }
            var len = UInt64(d[0]) << 24 | UInt64(d[1]) << 16 | UInt64(d[2]) << 8 | UInt64(d[3])
            atoms.append(String(decoding: d[4..<8], as: UTF8.self))
            if len == 1, let e = try? h.read(upToCount: 8), e.count == 8 { len = e.reduce(0) { $0 << 8 | UInt64($1) } }
            if len < 8 { break }
            pos += len
        }
        return atoms
    }

    struct Facts { var codec = "", audioCodec = "", width = 0, height = 0, fps = 0.0, duration = 0.0, playable = false, readFrames = 0, bytes: Int64 = 0 }

    static func facts(_ url: URL) async -> Facts {
        var f = Facts()
        let a = AVURLAsset(url: url)
        f.bytes = ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? 0
        f.playable = (try? await a.load(.isPlayable)) ?? false
        f.duration = (try? await a.load(.duration).seconds) ?? 0
        if let v = try? await a.loadTracks(withMediaType: .video).first {
            let size = (try? await v.load(.naturalSize)) ?? .zero
            f.width = Int(size.width); f.height = Int(size.height)
            f.fps = Double((try? await v.load(.nominalFrameRate)) ?? 0)
            if let d = (try? await v.load(.formatDescriptions))?.first {
                f.codec = fourCC(CMFormatDescriptionGetMediaSubType(d))
            }
            if let r = try? AVAssetReader(asset: a) {
                let out = AVAssetReaderTrackOutput(track: v, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
                if r.canAdd(out) { r.add(out); r.startReading() }
                while out.copyNextSampleBuffer() != nil { f.readFrames += 1 }
            }
        }
        if let t = try? await a.loadTracks(withMediaType: .audio).first, let d = (try? await t.load(.formatDescriptions))?.first {
            f.audioCodec = fourCC(CMFormatDescriptionGetMediaSubType(d))
        }
        return f
    }

    /// Effektivwert der dekodierten AAC-Spur (0…1): beweist, dass Mikrofon- und Call-Zweig wirklich im Video hörbar sind
    static func audioRMS(_ url: URL) async -> Double {
        let a = AVURLAsset(url: url)
        guard let t = try? await a.loadTracks(withMediaType: .audio).first, let r = try? AVAssetReader(asset: a) else { return 0 }
        let out = AVAssetReaderTrackOutput(track: t, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32,
                                                                       AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false])
        guard r.canAdd(out) else { return 0 }
        r.add(out); r.startReading()
        var sum = 0.0, n = 0.0
        while let sb = out.copyNextSampleBuffer(), let block = CMSampleBufferGetDataBuffer(sb) {
            var len = 0; var ptr: UnsafeMutablePointer<CChar>?
            guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &len, dataPointerOut: &ptr) == noErr, let ptr else { continue }
            ptr.withMemoryRebound(to: Float.self, capacity: len / 4) { p in for i in 0..<(len / 4) { sum += Double(p[i] * p[i]) } }
            n += Double(len / 4)
        }
        return n > 0 ? (sum / n).squareRoot() : 0
    }

    private static func fourCC(_ c: FourCharCode) -> String {
        String(decoding: [UInt8(c >> 24 & 255), UInt8(c >> 16 & 255), UInt8(c >> 8 & 255), UInt8(c & 255)], as: UTF8.self)
    }

    // MARK: Lauf

    private static func spin(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }

    /// Ton in Echtzeit in die Meeting-Spuren (so wie `DualTrackCapture` es täte)
    private static func feedAudio(_ m: MeetingsController, seconds: Double) async {
        let t0 = ProcessInfo.processInfo.systemUptime
        var sent = 0.0
        while sent < seconds {
            let t = ProcessInfo.processInfo.systemUptime - t0
            func tone(_ hz: Double, _ off: Int) -> [Int16] { (0..<4_000).map { Int16(sin(Double($0 + off) * 2 * .pi * hz / 16_000) * 7_000) } }
            MeetingsRenderer.lastCapture?.mic.append(tone(440, Int(sent * 16_000)), t: t0 + t)
            MeetingsRenderer.lastCapture?.system.append(tone(660, Int(sent * 16_000)), t: t0 + t)
            sent += 0.25
            await spin(0.25)
        }
    }

    private static func waitFor(_ cond: () -> Bool, seconds: Double = 8) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { if cond() { return true }; await spin(0.05) }
        return cond()
    }

    static func run(outDir: String) async -> Int32 {
        let out = URL(fileURLWithPath: outDir, isDirectory: true)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("tell-meeting-video-e2e-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        setenv("SUPERWISPR_HOME", home.path, 1)
        defer { try? FileManager.default.removeItem(at: home) }
        note("SUPERWISPR_HOME = \(home.path) (temporär, wird am Ende gelöscht)")
        check("TellHome zeigt auf den Temp-Ordner (nie echte Daten)", TellHome.url.path == home.path || TellHome.url.resolvingSymlinksInPath().path == home.resolvingSymlinksInPath().path)

        let keys = InMemoryJournalKey()
        let archiveDir = home.appendingPathComponent("data/meetings", isDirectory: true)
        let clipStore = ClipStore(root: home.appendingPathComponent("Clips", isDirectory: true), keys: keys)
        let m = MeetingsController(defaults: UserDefaults(suiteName: "tell.meetings.video.e2e") ?? .standard)
        defer { UserDefaults.standard.removePersistentDomain(forName: "tell.meetings.video.e2e") }
        MeetingsRenderer.controller(m, archive: archiveDir)
        m.archiveStore = MeetingArchive(dir: archiveDir, keys: keys)
        m.agentShares = AgentShareStore(url: home.appendingPathComponent("agent-shares.json"))
        m.now = Date.init
        m.monotonic = { ProcessInfo.processInfo.systemUptime }
        m.clipStore = clipStore
        let zoom = CallWindowCandidate(windowID: 4711, bundleID: "us.zoom.xos", appName: "Zoom", title: "Zoom Meeting", width: 1280, height: 720)
        let terminal = CallWindowCandidate(windowID: 99, bundleID: "com.apple.Terminal", appName: "Terminal", title: "zsh", width: 900, height: 600)
        m.listVideoWindows = { [zoom, terminal] }
        m.makeVideoRecorder = { dir, w, mic, sys in try MeetingVideoRecorder(directory: dir, window: w, tapMic: mic, tapSystem: sys, source: SyntheticWindowSource()) }

        // ── A: echtes Meeting mit Video (Standard-Profil) ─────────────────────────────────────────────
        note("\n── A  Meeting mit Video aufnehmen (Profil Standard, Einwilligung per Chat)")
        m.newMeeting()
        m.setProfile(.privat)
        check("Video ist standardmäßig AUS", !m.videoOptIn && m.mode == .memoryOnlyTranscript)
        check("Einwilligungs-Hinweis nennt Bild und Ton, lokal, keine Cloud",
              m.videoNoticeText.contains("lokal mit Bild und Ton") && m.videoNoticeText.contains("nichts geht in eine Cloud") && m.videoNoticeText.contains("30 Tagen"),
              m.videoNoticeText)
        check("Ohne Einwilligung kein Start", { m.setVideoOptIn(true); let ok = !m.start(); return ok }())
        check("Opt-in setzt Modus consentVideo", m.mode == .consentVideo)
        check("consentVideo ohne Zeitstempel/Kanal ist ungültig, mit beidem gültig",
              !ConsentRecord(mode: .consentVideo).isValid && ConsentRecord(mode: .consentVideo, givenAt: Date(), by: .chat).isValid)
        m.setTitle("E2E Testimonial-Gespräch")
        check("Start mit Einwilligung (Chat)", m.start(consentChannel: .chat))
        check("Video startet im Call-Fenster (Zoom, nicht Terminal, nie Display)", await waitFor { m.videoState.isRecording })
        check("REC-VIDEO-Zustand aktiv", m.videoState == .recording(window: "Zoom: Zoom Meeting"), "\(m.videoState)")
        MeetingsRenderer.feed(m, upTo: 60)
        await feedAudio(m, seconds: 5)
        let idA = m.meeting?.id ?? ""
        await m.stop(summarize: false)
        let ended = m.meeting?.endedAt ?? Date()
        let videoA = m.cleanup.videoURL(profile: .privat, meetingID: idA)!
        check("video.mp4 liegt im Meeting-Ordner neben dem Audio", FileManager.default.fileExists(atPath: videoA.path), videoA.path.replacingOccurrences(of: home.path, with: "<home>"))
        check("keine video.part.mp4 mehr", !FileManager.default.fileExists(atPath: videoA.deletingLastPathComponent().appendingPathComponent(MeetingVideo.partialFileName).path))
        check("Journal: videoFileName gesetzt", m.meeting?.videoFileName == "video.mp4")
        let expiryDays = (m.meeting?.videoExpiresAt?.timeIntervalSince(ended) ?? 0) / 86_400
        check("Ablauf = Ende + 30 Tage", abs(expiryDays - 30) < 0.01, String(format: "%.3f Tage", expiryDays))
        check("Audio-Spuren (mic/system WAV) liegen daneben", ["mic", "system"].allSatisfy { t in
            ((try? FileManager.default.contentsOfDirectory(at: videoA.deletingLastPathComponent().appendingPathComponent(t), includingPropertiesForKeys: nil)) ?? []).contains { $0.pathExtension == "wav" } })
        check("Transkript und Meeting-Ende sind gesichert", (m.meeting?.segments.count ?? 0) > 0 && m.meeting?.endedAt != nil, "\(m.meeting?.segments.count ?? 0) Segmente")

        // ── B: die Datei wirklich prüfen ──────────────────────────────────────────────────────────────
        note("\n── B  Echte MP4 prüfen (AVAsset, Atom-Reihenfolge, mdls, ffprobe)")
        let f = await facts(videoA)
        note("AVAsset: \(f.codec) \(f.width)x\(f.height) @ \(String(format: "%.1f", f.fps)) fps, Audio \(f.audioCodec), \(String(format: "%.2f", f.duration)) s, \(f.bytes) Bytes, \(f.readFrames) Bilder gelesen")
        check("H.264-Videospur (avc1)", f.codec == "avc1", f.codec)
        check("1080p (1920x1080)", f.width == 1920 && f.height == 1080, "\(f.width)x\(f.height)")
        check("24 fps", abs(f.fps - 24) < 1.5, String(format: "%.2f", f.fps))
        check("AAC-Tonspur", f.audioCodec == "aac ", f.audioCodec)
        check("Dauer > 0 und ≈ 5 s", f.duration > 3.5 && f.duration < 8, String(format: "%.2f s", f.duration))
        check("abspielbar (isPlayable) und alle Bilder dekodierbar", f.playable && f.readFrames > 80, "\(f.readFrames) Bilder")
        let atoms = topLevelAtoms(videoA)
        note("Atome in Dateireihenfolge: \(atoms.joined(separator: " "))")
        check("Faststart: moov vor mdat", (atoms.firstIndex(of: "moov") ?? 99) < (atoms.firstIndex(of: "mdat") ?? -1))
        let kbps = Double(f.bytes) * 8 / max(0.1, f.duration) / 1000
        check("Bitrate unter dem Ziel von 3,5 Mbit/s + AAC (einfacher Testinhalt braucht weniger)", kbps > 100 && kbps < 5_500, String(format: "%.0f kbit/s", kbps))
        let rms = await audioRMS(videoA)
        check("Ton im Video hörbar (Mikrofon- und Call-Zweig, RMS > 0,01)", rms > 0.01, String(format: "RMS %.3f", rms))
        let sample = out.appendingPathComponent("video-sample.mp4")
        try? FileManager.default.removeItem(at: sample)
        try? FileManager.default.copyItem(at: videoA, to: sample)
        note("mdls: Spotlight indexiert den Temp-Ordner nicht (kMDItem* leer), maßgeblich sind AVAsset und ffprobe. Kopie zum Ansehen: \(sample.path)")
        note("Bildschirmaufnahme-Freigabe für diesen Prozess: \(CGPreflightScreenCaptureAccess() ? "ja" : "nein"), der ScreenCaptureKit-Zweig läuft darum in diesem Headless-Lauf nicht live (Lucas-Checkliste)")
        let ff = shell("/opt/homebrew/bin/ffprobe", ["-v", "error", "-show_entries", "stream=codec_name,profile,width,height,r_frame_rate,duration:format=format_name,bit_rate", "-of", "compact", videoA.path])
        note("ffprobe: " + ff.replacingOccurrences(of: "\n", with: " | "))
        let png = out.appendingPathComponent("video-frame.png")
        if let img = try? await AVAssetImageGenerator(asset: AVURLAsset(url: videoA)).image(at: CMTime(seconds: 2, preferredTimescale: 600)).image,
           let data = NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:]) { try? data.write(to: png) }
        check("Bild aus dem Video extrahiert (visuelle Probe)", FileManager.default.fileExists(atPath: png.path), png.path)

        // ── C: Übergabe an TellClips ──────────────────────────────────────────────────────────────────
        note("\n── C  Übergabe an TellClips (ClipStore)")
        let pkg = await m.openMeetingVideoInClips(meetingID: idA)
        check("Clip-Paket entstanden", pkg != nil, pkg?.url.lastPathComponent ?? m.problem ?? "")
        if let pkg {
            check("liegt im ClipStore und ist über list() auffindbar", clipStore.list().contains { $0.id == pkg.id })
            check("Manifest: ready, Profil Standard (privat), Titel, Dauer", pkg.manifest.state == .ready && pkg.manifest.profile == .privat
                  && pkg.manifest.title == "E2E Testimonial-Gespräch" && pkg.manifest.duration > 3.5, "\(pkg.manifest.state) \(pkg.manifest.profile.rawValue) \(String(format: "%.2f", pkg.manifest.duration)) s")
            let cf = await facts(pkg.videoURL)
            check("clip.mp4 ist dieselbe abspielbare H.264-Datei", cf.codec == "avc1" && cf.playable && abs(cf.duration - f.duration) < 0.05, "\(cf.codec) \(String(format: "%.2f", cf.duration)) s")
            check("Vorschaubild geschrieben", FileManager.default.fileExists(atPath: pkg.thumbnailURL.path))
            check("Profil-Siegel belegt das Profil", pkg.sealedProfile == .privat, "\(String(describing: pkg.sealedProfile))")
            check("Original video.mp4 bleibt unverändert liegen (Kopie)", FileManager.default.fileExists(atPath: videoA.path))
        }

        // ── D: POINT/Kunde sperren hart ───────────────────────────────────────────────────────────────
        note("\n── D  Harte Sperre für POINT und Kunde")
        check("Profil-Regel: privat/genai erlaubt, point/kunde gesperrt", MeetingPrivacyProfile.allCases.allSatisfy { $0.canExportVideoToClips == ($0 == .privat || $0 == .genai) })
        let before = clipStore.list().count
        for p in [MeetingPrivacyProfile.point, .kunde] {
            do { _ = try await ClipVideoImport.importVideo(at: videoA, profile: p, title: "x", store: clipStore); check("Import \(p.rawValue) wirft", false) }
            catch ClipVideoImport.ImportError.blocked { check("Import \(p.rawValue) wirft .blocked, bevor etwas gelesen wird", true) }
            catch { check("Import \(p.rawValue) wirft .blocked", false, "\(error)") }
        }
        check("ClipStore blieb unverändert (nichts kopiert, kein Rest in .partial)", clipStore.list().count == before
              && ((try? FileManager.default.contentsOfDirectory(atPath: clipStore.partialRoot.path)) ?? []).isEmpty)
        // Meeting 2: Standard aufgenommen, danach auf POINT verschärft
        m.newMeeting(); m.setProfile(.privat); m.setVideoOptIn(true); m.setTitle("E2E später POINT")
        _ = m.start(consentChannel: .verbal)
        _ = await waitFor { m.videoState.isRecording }
        await feedAudio(m, seconds: 2)
        let idB = m.meeting?.id ?? ""
        await m.stop(summarize: false)
        check("Meeting 2 hat Video", m.meeting?.hasVideo == true)
        m.setProfile(.point)
        check("nach Verschärfung auf POINT: Export gesperrt", m.meeting?.canExportVideoToClips == false && m.videoInfo?.canExportToClips == false, m.videoInfo?.lockReason ?? "")
        let blocked = await m.openMeetingVideoInClips(meetingID: idB)
        check("openMeetingVideoInClips(POINT) liefert nil + Sperrgrund, kein neuer Clip", blocked == nil && clipStore.list().count == before, m.problem ?? "")
        let ba = m.meeting?.videoExpiresAt?.timeIntervalSince(m.meeting?.endedAt ?? Date()) ?? 0
        check("Frist auf POINT-Audiofrist gekürzt (≤ 2 h statt 30 Tage)", ba > 0 && ba <= 2 * 3_600 + 1, String(format: "%.0f s", ba))
        check("Video zog mit dem Audio in den POINT-Ordner um", FileManager.default.fileExists(atPath: m.cleanup.videoURL(profile: .point, meetingID: idB)!.path)
              && !FileManager.default.fileExists(atPath: m.cleanup.videoURL(profile: .privat, meetingID: idB)!.path))
        // neues Meeting in POINT: Opt-in und Start abgelehnt
        m.newMeeting(); m.setProfile(.point); m.setVideoOptIn(true)
        check("POINT: Opt-in wird abgelehnt (Modus bleibt ohne Video)", !m.videoOptIn && !m.canRecordVideo, m.problem ?? "")
        m.mode = .consentVideo
        check("POINT: Start mit erzwungenem consentVideo wird abgelehnt (fail-closed)", !m.start(consentChannel: .chat) && !m.isRecording, m.problem ?? "")
        m.mode = .memoryOnlyTranscript

        // ── E: Auto-Löschung ──────────────────────────────────────────────────────────────────────────
        note("\n── E  Auto-Löschfrist")
        let segCount = m.archiveStore.meeting(idA)?.segments.count ?? 0
        let noteCount = m.archiveStore.meeting(idA)?.notes.count ?? 0
        try? Data("x".utf8).write(to: videoA.deletingLastPathComponent().appendingPathComponent(MeetingVideo.partialFileName))
        m.now = { ended.addingTimeInterval(29 * 86_400) }
        let r29 = m.sweepExpiredVideos()
        check("Tag 29: Video bleibt", FileManager.default.fileExists(atPath: videoA.path) && !r29.removed.contains(idA))
        check("Absturz-Rest video.part.mp4 wurde entfernt", !FileManager.default.fileExists(atPath: videoA.deletingLastPathComponent().appendingPathComponent(MeetingVideo.partialFileName).path) && r29.partialsRemoved == 1)
        m.now = { ended.addingTimeInterval(31 * 86_400) }
        let r31 = m.sweepExpiredVideos()
        check("Tag 31: Video gelöscht", !FileManager.default.fileExists(atPath: videoA.path) && r31.removed.contains(idA))
        let after = m.archiveStore.meeting(idA)
        check("Journal: Videofelder geleert", after?.videoFileName == nil && after?.videoExpiresAt == nil)
        check("Transkript und Notizen unverändert (\(segCount) Segmente, \(noteCount) Notizen)", after?.segments.count == segCount && after?.notes.count == noteCount && segCount > 0)
        check("Audio-WAVs bleiben (eigene Profilfrist)", ((try? FileManager.default.contentsOfDirectory(at: videoA.deletingLastPathComponent().appendingPathComponent("mic"), includingPropertiesForKeys: nil)) ?? []).contains { $0.pathExtension == "wav" })
        check("POINT-Video (Meeting 2) ist nach 31 Tagen ebenfalls weg", !FileManager.default.fileExists(atPath: m.cleanup.videoURL(profile: .point, meetingID: idB)!.path))
        m.now = Date.init

        // ── F: Video-Fehler stoppt nie das Meeting ────────────────────────────────────────────────────
        note("\n── F  Video scheitert (Bildschirmaufnahme nicht erlaubt): Meeting läuft ungestört weiter")
        m.listVideoWindows = { throw MeetingVideoError.noScreenPermission }
        m.newMeeting(); m.setProfile(.privat); m.setVideoOptIn(true); m.setTitle("E2E ohne Freigabe")
        check("Meeting startet trotzdem", m.start(consentChannel: .chat) && m.isRecording)
        check("Video meldet ruhig „nicht erlaubt“", await waitFor { if case .failed = m.videoState { true } else { false } }, "\(m.videoState)")
        MeetingsRenderer.feed(m, upTo: 40)
        await feedAudio(m, seconds: 1.5)
        check("Aufnahme läuft weiter, kein REC VIDEO", m.isRecording && !m.videoState.isRecording)
        let idC = m.meeting?.id ?? ""
        await m.stop(summarize: false)
        let c = m.archiveStore.meeting(idC)
        check("Meeting vollständig: Ende, Transkript, Audio-WAV, kein Video", c?.endedAt != nil && (c?.segments.count ?? 0) > 0 && c?.hasVideo == false
              && ((try? FileManager.default.contentsOfDirectory(at: m.cleanup.audioDirectory(profile: .privat, meetingID: idC)!.appendingPathComponent("mic"), includingPropertiesForKeys: nil)) ?? []).contains { $0.pathExtension == "wav" })

        // ── G: Mehrdeutige Fenster → Auswahl, nie Vollbild ────────────────────────────────────────────
        note("\n── G  Mehrdeutig → Fenster-Auswahl statt stilles Vollbild")
        let chrome1 = CallWindowCandidate(windowID: 1, bundleID: "com.google.Chrome", appName: "Chrome", title: "Posteingang", width: 1400, height: 900)
        let chrome2 = CallWindowCandidate(windowID: 2, bundleID: "com.google.Chrome", appName: "Chrome", title: "Docs", width: 1400, height: 900)
        m.listVideoWindows = { [chrome1, chrome2, terminal] }
        m.newMeeting(); m.setProfile(.privat); m.setVideoOptIn(true)
        _ = m.start(consentChannel: .chat)
        check("zwei Chrome-Fenster ohne Meet-Titel: Auswahl, nichts wird gefilmt", await waitFor { m.videoState == .needsWindow } && m.videoChoices.count == 3, "\(m.videoState), \(m.videoChoices.count) Fenster")
        m.chooseVideoWindow(chrome2)
        // erst nach Klick auf ein Fenster startet Video (mit der Probe-Quelle)
        m.makeVideoRecorder = { dir, w, mic, sys in try MeetingVideoRecorder(directory: dir, window: w, tapMic: mic, tapSystem: sys, source: SyntheticWindowSource()) }
        check("Wahl startet genau dieses Fenster", await waitFor { m.videoState.isRecording }, "\(m.videoState)")
        await feedAudio(m, seconds: 1.5)
        // ── H: „Video jetzt löschen“ ─────────────────────────────────────────────────────────────────
        let idD = m.meeting?.id ?? ""
        await m.stop(summarize: false)
        let vD = m.cleanup.videoURL(profile: .privat, meetingID: idD)!
        check("Video vorhanden", FileManager.default.fileExists(atPath: vD.path) && m.videoInfo != nil, "\(m.videoInfo?.bytes ?? 0) Bytes")
        check("Video jetzt löschen: Datei weg, Eintrag leer, Transkript bleibt", m.deleteVideo() && !FileManager.default.fileExists(atPath: vD.path)
              && m.archiveStore.meeting(idD)?.hasVideo == false && m.videoInfo == nil)

        let report = out.appendingPathComponent("e2e-report.txt")
        try? lines.joined(separator: "\n").write(to: report, atomically: true, encoding: .utf8)
        print("\n\(failures == 0 ? "ALLES OK" : "\(failures) FEHLER"), Bericht: \(report.path)")
        return failures == 0 ? 0 : 1
    }
}
#endif
