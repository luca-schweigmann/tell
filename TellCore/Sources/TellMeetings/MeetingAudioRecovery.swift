import Foundation
import TellCore

/// Nachträgliche Erkennung aus dem gesicherten Einwilligungs-Audio (`audio/<profil>/<id>/{mic,system}/*.wav`).
///
/// Füllt Stellen, an denen das Live-Transkript fehlt (Erkennung gescheitert, Absturz, RAM-Grenze). Regeln:
/// - nur ein Erkenner auf diesem Gerät (`onDevice`); POINT/Kunde lehnen alles andere ab, bevor ein Byte gelesen wird
/// - Ergebnis ist ein Delta: nur die in diesem Lauf neu erkannten Segmente und die Lücken-Marken, die jetzt vollständig
///   geprüft sind. `apply` fügt das in den *aktuellen* Stand ein (nie den alten zurückschreiben: ein inzwischen per
///   Sync gelöschtes Segment bliebe sonst nicht gelöscht). Profil, Einwilligung, Notizen, Zeitanker und Titel bleiben.
/// - Sprecherrolle aus der Spur: `mic` = Du (vermutet) oder Raum, `system` = Gegenüber
/// - Audio wird in Fenstern gestreamt (höchstens `cutter.maxChunk` Sekunden im Speicher), nie die ganze Datei
/// - Zeitachse: `AudioTimeline` neben der WAV (je Abschnitt Meeting-Sekunde des ersten Samples). Altdaten ohne
///   Zeitachse beginnen bei 0 und schließen lückenlos an; nach einem Geräteausfall ist das nicht mehr sicher, dort
///   wird nichts nachgetragen (`uncertainAfter`), und keine Marke, die in diesen unsicheren Rest reicht, gilt als gelöst.
/// - Abbruch (`Task.cancel`) beendet nach dem laufenden Stück; Erkanntes bleibt, der Rest bleibt offen. Gescheiterte und
///   unbearbeitete Stellen ohne offene Marke bekommen eine eigene „Text fehlt“-Marke (`opened`), damit der Knopf bleibt.
public enum MeetingAudioRecovery {
    public typealias Transcribe = @Sendable ([Int16]) async throws -> String
    /// Fortschritt 0…1 (gelesene Sekunden / offene Sekunden)
    public typealias Progress = @Sendable (Double) -> Void

    public enum Failure: Error, Equatable, LocalizedError {
        /// geschütztes Profil und kein Erkenner auf diesem Gerät
        case notOnDevice(MeetingPrivacyProfile)
        /// keine lesbaren WAV-Samples unter `mic` oder `system`
        case noAudio
        case unsafeID

        public var errorDescription: String? {
            switch self {
            case .notOnDevice: "Dieses Profil erlaubt das Nachtragen nur mit der Erkennung auf diesem Mac."
            case .noAudio: "Für dieses Meeting liegt kein gesichertes Audio vor."
            case .unsafeID: "Ungültige Meeting-ID."
            }
        }
    }

    public struct Outcome: Sendable {
        /// nur die in diesem Lauf neu erkannten Segmente
        public var added: [TranscriptSegment]
        /// offene Lücken-Marken des Ausgangsstands, die jetzt auf jeder betroffenen Spur ganz geprüft sind
        public var resolved: [TimelineMarker]
        /// neue offene Marken für gescheiterte oder (Abbruch) unbearbeitete Stellen, die keine offene Marke abdeckt
        public var opened: [TimelineMarker] = []
        public var failedChunks: Int
        /// Sekunden Audio, die gelesen und erkannt wurden
        public var seconds: Double
        /// abgebrochen: der Rest bleibt offen und lässt sich erneut nachtragen
        public var cancelled: Bool
        /// Altdaten ohne Zeitachse nach einem Geräteausfall: ab dieser Meeting-Sekunde nichts nachgetragen
        public var uncertainAfter: Double?
    }

    /// Was an Audio liegt (für den Knopf, ohne Erkennung): gecacht vom Aufrufer, nie je Render lesen
    public struct AudioSummary: Sendable, Equatable {
        public var hasAudio: Bool
        /// späteste Meeting-Sekunde mit Audio über beide Spuren
        public var end: Double
        /// Nur tatsächlich lesbare Spuren. Eine kürzere oder fehlende Spur erbt nie das Ende der anderen.
        var endsByTrack: [String: Double] = [:]
        public static let none = AudioSummary(hasAudio: false, end: 0)
    }

    public static let tracks = ["mic", "system"]
    static let rate = 16_000

    public static func timelineFailure(_ track: CaptureRouteEvent.Track) -> TimelineMarker {
        TimelineMarker(kind: .gap, t: 0, detail: "\(HotSwapTracker.name(track)) – Zeitachse nicht gespeichert")
    }

    private static func readableFiles(_ m: Meeting, audioRoot: URL) -> [String: [URL]] {
        var result = files(audioDirectory: directory(m, audioRoot: audioRoot))
        // Nach einem fehlgeschlagenen atomaren Ersatz kann noch die alte, gültige Zeitachse da sein.
        for track in tracks where m.markers.contains(timelineFailure(track == "mic" ? .microphone : .system)) {
            result[track] = []
        }
        return result
    }

    public static func directory(_ m: Meeting, audioRoot: URL) -> URL {
        audioRoot.appendingPathComponent(m.profile.rawValue, isDirectory: true).appendingPathComponent(m.id, isDirectory: true)
    }

    /// Fertige WAV-Dateien je Spur, nach Namen (= Startzeit) sortiert
    public static func files(audioDirectory dir: URL) -> [String: [URL]] {
        var out: [String: [URL]] = [:]
        for t in tracks {
            let d = dir.appendingPathComponent(t, isDirectory: true)
            out[t] = ((try? FileManager.default.contentsOfDirectory(at: d, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.pathExtension == "wav" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        }
        return out
    }

    /// Liest nur WAV-Köpfe und Zeitachsen (wenige Bytes je Datei)
    public static func summary(_ m: Meeting, audioRoot: URL) -> AudioSummary {
        guard m.consent.mode.keepsAudio, m.consent.isValid, MeetingID.isSafe(m.id) else { return .none }
        let byTrack = readableFiles(m, audioRoot: audioRoot)
        var ends: [String: Double] = [:]
        for track in tracks {
            if let audio = try? TrackAudio(files: byTrack[track] ?? []), !audio.spans.isEmpty {
                ends[track] = audio.end
            }
        }
        guard let end = ends.values.max() else { return .none }
        return AudioSummary(hasAudio: true, end: end, endsByTrack: ends)
    }

    /// Belegwiedergabe: Datei und Sekunde in der Datei zur Meeting-Sekunde `t` einer Spur. Mit `AudioTimeline` der
    /// Abschnitt, der `t` enthält (liegt `t` in einem Ausfall: der nächste Abschnitt), ohne Zeitachse ab 0 aneinander.
    /// nil = kein lesbares Audio auf der Spur.
    public static func locate(_ m: Meeting, track: String, at t: Double, audioRoot: URL) -> (url: URL, offset: Double)? {
        guard m.consent.mode.keepsAudio, m.consent.isValid, MeetingID.isSafe(m.id),
              let audio = try? TrackAudio(files: readableFiles(m, audioRoot: audioRoot)[track] ?? []),
              let s = audio.spans.first(where: { t < $0.end }) ?? audio.spans.last else { return nil }
        if s.legacy, let cut = firstOutage(m, track: track), t >= cut { return nil }
        let local = min(max(0, t - s.t), Double(s.count) / Double(rate))
        return (s.url, Double(s.first) / Double(rate) + local)
    }

    /// Auch eine verlorene Spur ohne nachholbares Audio verhindert „Transkript fertig“.
    public static func transcriptReady(_ meeting: Meeting) -> Bool {
        meeting.endedAt != nil && !meeting.segments.isEmpty
            && !meeting.markers.contains { $0.kind == .gap && !$0.detail.hasSuffix(recoveredSuffix) }
    }

    /// Lücken-Marke, die noch auf Text wartet: „Text fehlt …“ oder das Ende eines abgestürzten Meetings
    public static func isOpenGap(_ marker: TimelineMarker) -> Bool {
        marker.kind == .gap && !marker.detail.hasSuffix(recoveredSuffix)
            && (marker.detail.hasPrefix("Text fehlt") || marker.detail == MeetingArchive.recoveredMarker)
    }

    /// Lohnt der Knopf? Kein Transkript (und noch nie nachgetragen), eine offene „Text fehlt“-Marke, oder ein
    /// abgestürztes Meeting mit ungeprüftem Audio hinter dem letzten Text derselben Spur.
    public static func canRecover(_ m: Meeting, audio: AudioSummary) -> Bool {
        guard m.consent.mode.keepsAudio, m.consent.isValid, audio.hasAudio else { return false }
        if m.segments.isEmpty, !m.markers.contains(where: { $0.detail.hasSuffix(recoveredSuffix) }) { return true }
        return m.markers.contains { marker in
            guard isOpenGap(marker) else { return false }
            guard marker.detail == MeetingArchive.recoveredMarker else { return true }
            // Die Archivmarke datiert das letzte Lebenszeichen, auch eine Notiz. Sie belegt
            // weder Mikrofon- noch Systemtext. Stille klärt erst der lokale Nachtrag.
            if audio.endsByTrack.isEmpty { return audio.end > marker.t + minTail }
            return audio.endsByTrack.contains { track, end in
                let lastText = spans(of: m.segments, track: track).map(\.1).max() ?? 0
                return end > lastText + minTail
            }
        }
    }

    /// so viel Audio hinter dem letzten Text einer Spur muss liegen, damit Nachtragen angeboten wird
    public static let minTail = 2.0

    /// Spur einer Lücken-Marke („Text fehlt … · Mikrofon“), nil = unbekannt (Altdaten: beide Spuren prüfen)
    public static func gapLabel(_ track: CaptureRouteEvent.Track) -> String { " · \(HotSwapTracker.name(track))" }

    static func track(of marker: TimelineMarker) -> String? {
        if marker.detail.contains(gapLabel(.microphone)) { return "mic" }
        if marker.detail.contains(gapLabel(.system)) { return "system" }
        return nil
    }

    /// Erster Geräteausfall einer Spur (Hot-Swap-Marken), ab da passt die Altdaten-Zeitachse nicht mehr
    static func firstOutage(_ m: Meeting, track: String) -> Double? {
        let name = HotSwapTracker.name(track == "mic" ? .microphone : .system)
        return m.markers.filter {
            ($0.kind == .gap && $0.detail.hasPrefix(name + " fehlt "))
                || ($0.kind == .routeChange && $0.detail.hasPrefix(name + ":"))
        }.map(\.t).min()
    }

    /// Fehlende Segmente aus dem Audio nachtragen. `audioRoot/<profil>/<id>` wird aus dem Meeting selbst gebildet,
    /// damit nie Audio eines anderen Profils gelesen wird.
    public static func retranscribe(_ m: Meeting, audioRoot: URL, onDevice: Bool,
                                    cutter: PauseCutter = .meeting,
                                    progress: Progress? = nil, transcribe: Transcribe) async throws -> Outcome {
        guard MeetingID.isSafe(m.id) else { throw Failure.unsafeID }
        // POINT/Kunde: nur auf diesem Gerät (Profilregel, `cloudLLM == .never` heißt auch kein Cloud-Erkenner)
        if m.profile.capabilities.cloudLLM == .never, !onDevice { throw Failure.notOnDevice(m.profile) }
        guard m.consent.mode.keepsAudio, m.consent.isValid else { throw Failure.noAudio }
        let byTrack = readableFiles(m, audioRoot: audioRoot)

        var audio: [String: TrackAudio] = [:]
        var uncertainAfter: Double?
        for track in tracks {
            // Eine kaputte Zeitachse darf die gesunde Gegenspur nicht blockieren.
            guard !m.markers.contains(timelineFailure(track == "mic" ? .microphone : .system)),
                  var a = try? TrackAudio(files: byTrack[track] ?? []) else {
                audio[track] = TrackAudio.unreadable
                uncertainAfter = 0
                continue
            }
            if a.hasLegacy, let cut = firstOutage(m, track: track) {
                // `clipLegacy` merkt sich den unsicheren Rest (`uncertain`) getrennt vom lesbaren Ende
                a.clipLegacy(after: cut)
                uncertainAfter = min(uncertainAfter ?? cut, cut)
            }
            audio[track] = a
        }
        // Ein WAV-Kopf allein ist keine Aufnahme. Unsichere Altdaten bleiben als solche erkennbar.
        guard audio.values.contains(where: { !$0.spans.isEmpty || $0.uncertain != nil }) else { throw Failure.noAudio }

        // Arbeit: je Spur die Stellen ohne Segment, an denen Audio liegt (nie über eine Lücke im Audio hinweg)
        struct Work { var track: String; var span: TrackAudio.Span; var a: Double; var b: Double }
        var work: [Work] = []
        for track in tracks {
            guard let a = audio[track], !a.spans.isEmpty else { continue }
            let have = spans(of: m.segments, track: track)
            for (x, y) in uncovered(have, duration: a.end) {
                for s in a.spans {
                    let lo = max(x, s.t), hi = min(y, s.end)
                    if hi - lo >= minimumChunk { work.append(Work(track: track, span: s, a: lo, b: hi)) }
                }
            }
        }
        let total = max(0.001, work.reduce(0) { $0 + $1.b - $1.a })
        var done = 0.0
        var used = Set(m.segments.map(\.id))
        var counter = 0
        var added: [TranscriptSegment] = []
        var failed = 0
        var seconds = 0.0
        var cancelled = false
        // je Spur: geprüft (Text, leer oder Stille) und gescheitert, für die Marken-Prüfung
        var checked: [String: [(Double, Double)]] = [:]
        var failedSpans: [String: [(Double, Double)]] = [:]
        // abgebrochen: ab hier unbearbeitet (laufendes Stück und alle folgenden)
        var pending: [String: [(Double, Double)]] = [:]
        func leaveOpen(from t: Double, item i: Int) {
            cancelled = true
            if work[i].b - t >= minimumChunk { pending[work[i].track, default: []].append((t, work[i].b)) }
            for r in work[(i + 1)...] { pending[r.track, default: []].append((r.a, r.b)) }
        }
        progress?(0)
        // Raumaufnahmen liegen ebenfalls unter mic. Keinen unbekannten Sprecher als Besitzer ausgeben.
        let micSource: AudioSource = m.segments.contains { $0.source == .room } ? .room : .microphone
        outer: for (i, w) in work.enumerated() {
            let source: AudioSource = w.track == "mic" ? micSource : .system(process: nil)
            var t = w.a
            while w.b - t >= minimumChunk {
                if Task.isCancelled { leaveOpen(from: t, item: i); break outer }
                let windowEnd = min(w.b, t + cutter.maxChunk)
                let window = try TrackAudio.read(w.span, from: t, to: windowEnd)
                guard !window.isEmpty else { break }
                let cut = windowEnd < w.b ? (cutter.cut(window) ?? window.count) : window.count
                let chunk = Array(window.prefix(max(Self.rate / 10, cut)))
                let t1 = t + Double(chunk.count) / Double(rate)
                let start = t
                t = t1
                done += t1 - start
                progress?(min(1, done / total))
                seconds += t1 - start
                guard let speech = MeetingAudioLeveler.forRecognition(chunk) else {
                    checked[w.track, default: []].append((start, t1))
                    continue
                }
                // Nur die Zeitanker eingrenzen. Die Erkennung braucht auch die leisen Ränder und den Rauschboden.
                let (lead, tail) = speechBounds(chunk, cutter: cutter)
                let s0 = start + Double(lead) / Double(rate), s1 = start + Double(tail) / Double(rate)
                let text: String
                do { text = try await transcribe(speech).trimmingCharacters(in: .whitespacesAndNewlines) } catch {
                    if Task.isCancelled { leaveOpen(from: start, item: i); break outer }
                    failed += 1
                    failedSpans[w.track, default: []].append((start, t1))
                    continue
                }
                checked[w.track, default: []].append((start, t1))
                guard !text.isEmpty else { continue }
                var id: String
                repeat { counter += 1; id = String(format: "r%04d", counter) } while used.contains(id)
                used.insert(id)
                added.append(TranscriptSegment(id: id, source: source, attribution: attribution(source, owner: m.owner),
                                               t0: s0, t1: s1, text: text))
            }
        }
        let after = m.segments + added
        let resolved = m.markers.filter { marker in
            isOpenGap(marker) && isResolved(marker, segments: after, pauses: m.pauses, checked: checked, failed: failedSpans, audio: audio)
        }
        let stillOpen = m.markers.filter { isOpenGap($0) && !resolved.contains($0) }
        let opened = openGaps(failedSpans, cause: "Erkennung im Audio fehlgeschlagen", covered: stillOpen)
            + openGaps(pending, cause: "Nachtragen abgebrochen", covered: stillOpen)
        return Outcome(added: added, resolved: resolved, opened: opened, failedChunks: failed, seconds: seconds,
                       cancelled: cancelled, uncertainAfter: uncertainAfter)
    }

    /// Je Spur zusammenhängende Zeiträume, die keine offene Marke `covered` abdeckt, als neue „Text fehlt“-Marke
    static func openGaps(_ spans: [String: [(Double, Double)]], cause: String, covered: [TimelineMarker]) -> [TimelineMarker] {
        var out: [TimelineMarker] = []
        for track in tracks {
            var merged: [(Double, Double)] = []
            for (a, b) in (spans[track] ?? []).sorted(by: { $0.0 < $1.0 }) {
                if let last = merged.last, a - last.1 < 0.5 { merged[merged.count - 1].1 = max(last.1, b) } else { merged.append((a, b)) }
            }
            let cover = covered.filter { (self.track(of: $0) ?? track) == track }.map { marker -> (Double, Double) in
                (marker.t, marker.detail == MeetingArchive.recoveredMarker ? .infinity : (gapEnd(marker.detail) ?? marker.t + 1))
            }
            let label = gapLabel(track == "mic" ? .microphone : .system)
            for (a, b) in merged {
                for (lo, hi) in residual(a, b, minus: cover) where hi - lo >= minimumChunk {
                    out.append(TimelineMarker(kind: .gap, t: lo,
                                              detail: "Text fehlt von \(MeetingTime.label(lo)) bis \(MeetingTime.label(hi))\(label) (\(cause))"))
                }
            }
        }
        return out
    }

    /// Delta in den aktuellen Stand einfügen: neue Segmente dazu (ID frei gewählt, falls inzwischen belegt), jede
    /// gelöste Marke einzeln gegen den Ausgangsstand gesucht und markiert. Alles andere bleibt, wie es jetzt ist.
    public static func apply(_ o: Outcome, to current: Meeting) -> Meeting {
        var out = current
        var used = Set(out.segments.map(\.id))
        var counter = 0
        // Ein erneut zugestelltes Delta darf nach einer ID-Kollision oder einer
        // Textkorrektur nicht dasselbe Stück ein zweites Mal einfügen.
        struct Interval: Hashable {
            let source: AudioSource
            let start: Double
            let end: Double
            init(_ s: TranscriptSegment) { source = s.source; start = s.t0; end = s.t1 }
        }
        var present = Set(out.segments.map(Interval.init))
        for var s in o.added where present.insert(Interval(s)).inserted {
            while used.contains(s.id) { counter += 1; s.id = String(format: "r%04d-%d", counter, used.count) }
            used.insert(s.id)
            out.segments.append(s)
        }
        out.segments.sort { $0.t0 == $1.t0 ? $0.id < $1.id : $0.t0 < $1.t0 }
        for marker in o.opened where !out.markers.contains(marker) { out.markers.append(marker) }
        var open = o.resolved
        for i in out.markers.indices {
            guard let k = open.firstIndex(of: out.markers[i]) else { continue }
            open.remove(at: k)
            out.markers[i].detail += recoveredSuffix
        }
        return out
    }

    /// Marke gelöst, wenn auf jeder betroffenen Spur ihr Zeitraum ganz von Segmenten oder geprüften Stücken bedeckt
    /// ist, kein gescheitertes Stück und kein unsicherer Rest (Altdaten nach Geräteausfall) hineinreicht und nur Reste
    /// unter `maxSliver` übrig sind. In einer Pause fehlt der Ton mit Absicht.
    static func isResolved(_ marker: TimelineMarker, segments: [TranscriptSegment], pauses: MeetingPauses,
                           checked: [String: [(Double, Double)]], failed: [String: [(Double, Double)]],
                           audio: [String: TrackAudio]) -> Bool {
        let crash = marker.detail == MeetingArchive.recoveredMarker
        let relevant = track(of: marker).map { [$0] } ?? tracks.filter { !(audio[$0]?.spans.isEmpty ?? true) || audio[$0]?.uncertain != nil }
        guard !relevant.isEmpty else { return false }
        for track in relevant {
            guard let a = audio[track] else { return false }
            let lo = marker.t
            // Absturz-Ende reicht bis zum letzten Audio, auch in den unsicheren Rest (nicht nur bis zum lesbaren Ende)
            let hi = crash ? max(a.end, a.uncertain?.1 ?? 0) : (gapEnd(marker.detail) ?? marker.t + 1)
            if let u = a.uncertain, lo < u.1, hi > u.0 { return false }
            guard hi > lo else { continue }
            if (failed[track] ?? []).contains(where: { $0.0 < hi && $0.1 > lo }) { return false }
            // Liegt in einer Pause doch Audio, ging „Fortgesetzt“ beim Absturz verloren. Dieses Audio muss geprüft sein.
            let recorded = a.spans.map { ($0.t, $0.end) }
            let paused = pauses.intervals.flatMap { residual($0.start, $0.end ?? .infinity, minus: recorded) }
            let have = spans(of: segments, track: track) + (checked[track] ?? []) + paused
            if residual(lo, hi, minus: have).contains(where: { $0.1 - $0.0 >= maxSliver }) { return false }
        }
        return true
    }

    /// Reste darunter gelten nicht als offen (Sekunden-Rundung der Marke, Ränder der Stücke)
    static let maxSliver = 1.5

    static func spans(of segments: [TranscriptSegment], track: String) -> [(Double, Double)] {
        segments.filter {
            switch $0.source {
            case .microphone, .room: track == "mic"
            case .system: track == "system"
            }
        }.map { ($0.t0, $0.t1) }
    }

    /// `[lo, hi]` ohne die Zeiträume `cover`
    static func residual(_ lo: Double, _ hi: Double, minus cover: [(Double, Double)]) -> [(Double, Double)] {
        var out: [(Double, Double)] = []
        var cursor = lo
        for (a, b) in cover.sorted(by: { $0.0 < $1.0 }) where b > cursor && a < hi {
            if a > cursor { out.append((cursor, a)) }
            cursor = max(cursor, b)
            if cursor >= hi { break }
        }
        if cursor < hi { out.append((cursor, hi)) }
        return out
    }

    /// Ende einer Lücken-Marke aus „Text fehlt von 00:05 bis 00:11 …“ (Sekunde, aufgerundet), nil = nicht lesbar
    static func gapEnd(_ detail: String) -> Double? {
        guard let r = detail.range(of: " bis ") else { return nil }
        let label = detail[r.upperBound...].prefix { $0.isNumber || $0 == ":" }
        let parts = label.split(separator: ":").compactMap { Double($0) }
        guard (2...3).contains(parts.count) else { return nil }
        return parts.reduce(0) { $0 * 60 + $1 } + 1
    }

    /// Erstes und letztes Sample mit Sprache (10-ms-Rahmen über der Ruheschwelle)
    static func speechBounds(_ s: [Int16], cutter: PauseCutter) -> (Int, Int) {
        let rms = cutter.frameRMS(s)
        guard let first = rms.firstIndex(where: { $0 >= cutter.quietRMS }), let last = rms.lastIndex(where: { $0 >= cutter.quietRMS }) else {
            return (0, s.count)
        }
        return (first * PauseCutter.frame, min(s.count, (last + 1) * PauseCutter.frame))
    }

    public static let recoveredSuffix = " · aus Audio nachgetragen"

    static func attribution(_ source: AudioSource, owner: Attendee) -> SpeakerAttribution {
        switch source {
        case .microphone: SpeakerAttribution(speakerId: "owner", label: owner.name, status: .ownerAssumed, evidence: "Mikrofonspur (Audio)")
        case .system: SpeakerAttribution(speakerId: "system-A", label: "Gegenüber", status: .unknown, evidence: "Systemaudio (Audio)")
        case .room: SpeakerAttribution(speakerId: "room", label: "Raum", status: .unknown, evidence: "Raum-Aufnahme")
        }
    }

    private static let minimumChunk = 0.08

    /// Bis an die Segmentgrenzen lesen, damit auch ein kurzes „Ja“ am Anfang oder Ende erhalten bleibt.
    static func uncovered(_ spans: [(Double, Double)], duration: Double) -> [(Double, Double)] {
        residual(0, duration, minus: spans).filter { $0.1 - $0.0 >= minimumChunk }
    }
}

/// Die 16-kHz-Mono-WAV-Dateien einer Spur als Abschnitte auf der Meeting-Zeitachse, fensterweise gelesen (nie ganz im
/// Speicher). Mit `AudioTimeline` exakt, ohne (Altdaten) ab 0 lückenlos aneinandergereiht.
struct TrackAudio {
    struct Span {
        var url: URL
        var dataOffset: UInt64
        /// erstes Sample des Abschnitts in der Datei
        var first: Int
        var count: Int
        /// Meeting-Sekunde des ersten Samples
        var t: Double
        /// ohne Zeitachse angenommen (Altdaten)
        var legacy: Bool
        var end: Double { t + Double(count) / Double(MeetingAudioRecovery.rate) }
    }

    private(set) var spans: [Span] = []
    /// Altdaten nach einem Geräteausfall: dieser Zeitraum liegt in der Datei, aber seine Lage ist unbekannt (nie geprüft)
    private(set) var uncertain: (Double, Double)?
    /// lesbares Ende (ohne unsicheren Rest)
    var end: Double { spans.map(\.end).max() ?? 0 }
    var hasLegacy: Bool { spans.contains(where: \.legacy) }

    private init() { uncertain = (0, .infinity) }
    static let unreadable = TrackAudio()

    init(files urls: [URL]) throws {
        var cursor = 0.0
        for u in urls {
            guard let (offset, samples) = try Self.header(u), samples > 0 else { continue }
            if let timeline = AudioTimeline.read(for: u) {
                guard timeline.sections.first?.sample == 0,
                      timeline.sections.allSatisfy({ $0.t.isFinite && $0.t >= 0 }),
                      zip(timeline.sections, timeline.sections.dropFirst()).allSatisfy({ $0.sample < $1.sample }) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                let sections = timeline.sections.filter { $0.sample < samples }
                for (i, s) in sections.enumerated() {
                    let next = i + 1 < sections.count ? sections[i + 1].sample : samples
                    guard next > s.sample else { continue }
                    spans.append(Span(url: u, dataOffset: offset, first: s.sample, count: next - s.sample, t: s.t, legacy: false))
                }
            } else {
                // Nur ein wirklich fehlendes Sidecar ist eine Altaufnahme.
                guard try !MeetingArchive.exists(AudioTimeline.url(for: u)) else { throw CocoaError(.fileReadCorruptFile) }
                spans.append(Span(url: u, dataOffset: offset, first: 0, count: samples, t: cursor, legacy: true))
            }
            cursor = max(cursor, spans.last?.end ?? cursor)
        }
        spans.sort { $0.t < $1.t }
    }

    /// Altdaten nur bis `t` gelten lassen (danach ist ihre Lage auf der Zeitachse unbekannt)
    mutating func clipLegacy(after t: Double) {
        let legacyEnd = spans.filter(\.legacy).map(\.end).max() ?? t
        if legacyEnd > t { uncertain = (min(uncertain?.0 ?? t, t), max(uncertain?.1 ?? legacyEnd, legacyEnd)) }
        spans = spans.compactMap { s in
            guard s.legacy, s.end > t else { return s }
            guard s.t < t else { return nil }
            var c = s
            c.count = Int((t - s.t) * Double(MeetingAudioRecovery.rate))
            return c.count > 0 ? c : nil
        }
    }

    /// Kopf lesen (nur die ersten Bytes): 16 bit, 16 kHz, mono, sonst nicht verwenden. Rückgabe: Datenbeginn, Samples
    static func header(_ u: URL) throws -> (UInt64, Int)? {
        let h = try FileHandle(forReadingFrom: u)
        defer { try? h.close() }
        let fileSize = try h.seekToEnd()
        try h.seek(toOffset: 0)
        guard let head = try h.read(upToCount: 4096), head.count >= 12,
              String(decoding: head[0..<4], as: UTF8.self) == "RIFF" else { return nil }
        func u16(_ o: Int) -> Int { Int(head[o]) | Int(head[o + 1]) << 8 }
        func u32(_ o: Int) -> Int { u16(o) | u16(o + 2) << 16 }
        var i = 12, rate = 0, channels = 0, bits = 0
        while i + 8 <= head.count {
            let id = String(decoding: head[i..<i + 4], as: UTF8.self)
            let size = u32(i + 4)
            if id == "fmt ", i + 24 <= head.count { channels = u16(i + 10); rate = u32(i + 12); bits = u16(i + 22) }
            if id == "data" {
                guard rate == MeetingAudioRecovery.rate, channels == 1, bits == 16 else { return nil }
                // Größe aus der Datei, falls der Kopf (abgebrochene Datei) nicht stimmt
                let available = Int(fileSize) - (i + 8)
                let bytes = size > 0 && size <= available ? size : available
                return (UInt64(i + 8), max(0, bytes / 2))
            }
            i += 8 + size + (size & 1)
        }
        return nil
    }

    /// Samples eines Abschnitts zwischen zwei Meeting-Sekunden
    static func read(_ s: Span, from t0: Double, to t1: Double) throws -> [Int16] {
        let r = Double(MeetingAudioRecovery.rate)
        let a = max(0, Int(((t0 - s.t) * r).rounded())), b = min(s.count, Int(((t1 - s.t) * r).rounded()))
        guard b > a else { return [] }
        let h = try FileHandle(forReadingFrom: s.url)
        defer { try? h.close() }
        try h.seek(toOffset: s.dataOffset + UInt64((s.first + a) * 2))
        guard let d = try h.read(upToCount: (b - a) * 2) else { return [] }
        return d.withUnsafeBytes { Array($0.bindMemory(to: Int16.self).prefix(d.count / 2)) }
    }
}
