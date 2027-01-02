import AVFoundation
import SwiftUI
import TellCore
import UniformTypeIdentifiers

extension HistoryItem {
    static func linked(_ rows: [DictationHistory.Row]) -> [HistoryItem] {
        // Nur alte Zeilen ohne Dateinamen brauchen die JSONL-Sicherung.
        lazy var normal = DictationStore.shared.all()
        lazy var local = DeviceHistory.backup.all()
        lazy var recordings = Dictionary(grouping: DeviceHistory.recordings, by: { $0.url.lastPathComponent })
        return rows.map { row in
            var item = HistoryItem(row)
            if item.recording == nil {
                let matches = (row.id < 0 ? local : normal).filter { $0.ts == row.ts && $0.raw == row.raw && $0.text == row.text }
                if matches.count == 1 { item.recording = matches.first?.recording }
            }
            if let name = item.recording, name.hasSuffix(".wav") {
                let done = String(name.dropLast(4)) + ".done.wav"
                item.audioURL = [name, done].flatMap { recordings[$0] ?? [] }
                    .first { DeviceHistory.protected($0.url) == (row.id < 0) }?.url
            }
            return item
        }
    }
}

@MainActor
final class HistoryAudio: ObservableObject {
    static let shared = HistoryAudio()
    @Published private(set) var active: Int?
    @Published private(set) var playing = false
    @Published private(set) var elapsed = 0.0
    @Published private(set) var duration = 0.0
    @Published private(set) var busy = false
    @Published var problem: String?
    private var player: AVAudioPlayer?
    private var progress: Task<Void, Never>?

    func toggle(id: Int, url: URL, muted: Bool = false) {
        do {
            if active != id {
                stop()
                let next = try AVAudioPlayer(contentsOf: url)
                if muted { next.volume = 0 }
                player = next
                active = id
                duration = next.duration
            }
            guard let player else { return }
            if playing {
                player.pause()
                playing = false
                progress?.cancel()
                return
            }
            guard player.play() else { throw FileTranscription.Failure.unreadable }
            playing = true
            progress = Task { [weak self] in
                while !Task.isCancelled {
                    guard player.isPlaying else { self?.stop(); return }
                    self?.elapsed = player.currentTime
                    try? await Task.sleep(for: .milliseconds(200))
                }
            }
        } catch {
            stop()
            problem = error.localizedDescription
        }
    }

    func stopIfMissing(from rows: [HistoryItem]) {
        if let active, !rows.contains(where: { $0.id == active && $0.audioURL != nil }) { stop() }
    }

    func stop() {
        progress?.cancel()
        progress = nil
        player?.stop()
        player = nil
        active = nil
        playing = false
        elapsed = 0
        duration = 0
    }

    /// Was gerade verarbeitet wird, als ein ruhiger Satz über dem Verlauf (nil = nichts)
    @Published private(set) var status: String?
    private var job: Task<Void, Never>?

    static func status(file: String, index: Int, count: Int) -> String {
        count > 1 ? "\(index + 1) von \(count): „\(file)“ wird transkribiert …" : "„\(file)“ wird transkribiert …"
    }

    /// Ein Fehler je Datei mit Namen, damit bei mehreren Dateien klar ist, welche fehlte
    static func failure(file: String, _ error: Error) -> String {
        "„\(file)“: \(error.localizedDescription)"
    }

    func transcribe(_ urls: [URL], profile: DictationProfile?, item: HistoryItem? = nil, state: AppState) {
        guard !busy else { problem = "Eine Datei wird bereits verarbeitet."; return }
        stop()
        busy = true
        job = Task {
            defer {
                busy = false
                status = nil
                job = nil
            }
            for (index, url) in urls.enumerated() {
                if Task.isCancelled { break }
                status = Self.status(file: item?.sourceFile ?? url.lastPathComponent, index: index, count: urls.count)
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                do {
                    guard !state.settings.incognitoMode else { throw FileTranscription.Failure.privateMode }
                    let result = try await FileTranscription.run(url, profile: profile, original: item,
                        languages: state.settings.languages, incognito: { state.settings.incognitoMode })
                    state.historyRevision += 1
                    state.historyHighlight = result.id
                } catch is CancellationError {
                    break
                } catch {
                    if Task.isCancelled { break }
                    if case FileTranscription.Failure.history(let text) = error { state.onRescueUnsaved(text) }
                    problem = Self.failure(file: url.lastPathComponent, error)
                }
            }
        }
    }

    /// Abbrechen: die laufende Datei bricht beim nächsten Stück ab, nichts Halbes landet im Verlauf
    func cancel() {
        job?.cancel()
    }
}

struct HistoryImport: View {
    @ObservedObject var state: AppState
    @ObservedObject private var audio = HistoryAudio.shared
    @ObservedObject private var model = MacProfiles.shared
    @State private var selecting = false

    static let alertTitle = "Datei nicht transkribiert"

    var body: some View {
        HStack(spacing: DS.Clip.gap) {
            if audio.busy {
                ProgressView().controlSize(.small)
                Text(audio.status ?? "Wird transkribiert …")
                    .font(DS.Typo.rowSubtitle)
                    .foregroundStyle(DS.detail)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Button("Abbrechen") { audio.cancel() }
                    .buttonStyle(MeetingQuietButtonStyle())
            } else {
                Button("Datei transkribieren …", systemImage: "waveform.badge.plus") { selecting = true }
                    .buttonStyle(MeetingQuietButtonStyle())
                    .help("Audio oder Video (MP3, M4A, WAV, MOV, MP4) in Text verwandeln. Du kannst Dateien auch hierher ziehen.")
            }
            Spacer(minLength: DS.Clip.gap)
            if !model.profiles.isEmpty {
                Picker("Profil", selection: $model.selected) {
                    Text("Automatisch").tag(UUID?.none)
                    ForEach(model.profiles) { Text($0.name).tag(Optional($0.id)) }
                }
                .fixedSize()
                .controlSize(.small)
                .disabled(audio.busy)
            }
        }
        .frame(minHeight: 24)
        .padding(.horizontal, DS.pageHorizontal)
        .padding(.bottom, DS.History.inset)
        .fileImporter(isPresented: $selecting, allowedContentTypes: FileTranscription.extensions.compactMap {
            UTType(filenameExtension: $0)
        }, allowsMultipleSelection: true) { result in
            do {
                audio.transcribe(try result.get(), profile: model.profiles.first { $0.id == model.selected }, state: state)
            } catch { audio.problem = error.localizedDescription }
        }
        .alert(Self.alertTitle, isPresented: Binding(get: { audio.problem != nil }, set: { _ in audio.problem = nil })) {
            Button("OK") { audio.problem = nil }
        } message: { Text(audio.problem ?? "") }
    }
}

/// Ein fester Ausschnitt pro Zeitabschnitt. Auch für lange WAVs höchstens 32 × 2048 Frames lesen.
/// Fensterbreite, Abspielposition und Aufklappanimation verändern die Messpunkte nicht.
enum HistoryWaveform {
    static let count = 32

    static func peaks(url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let length = file.length
        guard length > 0, let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 2048),
              let channels = buffer.floatChannelData else { return [] }
        var peaks = [Float]()
        for index in 0..<count {
            try Task.checkCancellation()
            let center = length * Int64(2 * index + 1) / Int64(2 * count)
            let frames = min(2048, max(1, length / Int64(count)))
            file.framePosition = max(0, center - frames / 2)
            try file.read(into: buffer, frameCount: AVAudioFrameCount(frames))
            var peak: Float = 0
            for channel in 0..<Int(buffer.format.channelCount) {
                for sample in UnsafeBufferPointer(start: channels[channel], count: Int(buffer.frameLength)) {
                    peak = max(peak, abs(sample))
                }
            }
            peaks.append(min(1, peak))
        }
        return peaks
    }
}

private struct HistoryProgress: View {
    let url: URL
    let progress: Double
    @State private var peaks: [Float] = []

    var body: some View {
        Group {
            if peaks.isEmpty {
                ProgressView(value: progress).opacity(progress > 0 ? 1 : 0)
            } else {
                Canvas { context, _ in
                    for (i, peak) in peaks.enumerated() {
                        let height = 2 + (CGFloat(peak).squareRoot() * 14).rounded()
                        let bar = CGRect(x: CGFloat(i * 3), y: (16 - height) / 2, width: 2, height: height)
                        let played = Double(i + 1) <= progress * Double(peaks.count)
                        context.fill(Path(roundedRect: bar, cornerRadius: DS.History.waveformCornerRadius),
                                     with: .color(played ? .accentColor : DS.detail.opacity(0.6)))
                    }
                }
                .accessibilityRepresentation { ProgressView(value: progress) }
            }
        }
        .frame(width: 96, height: 16)
        .task(id: url) {
            let reader = Task.detached(priority: .utility) { try? HistoryWaveform.peaks(url: url) }
            let result = await withTaskCancellationHandler { await reader.value } onCancel: { reader.cancel() }
            if !Task.isCancelled { peaks = result ?? [] }
        }
    }
}

struct HistoryAudioControls: View {
    let item: HistoryItem
    let url: URL
    let state: AppState
    @ObservedObject private var audio = HistoryAudio.shared
    @ObservedObject private var model = MacProfiles.shared

    static let reprocessTitle = "Neu verarbeiten"
    static let reprocessHelp = "Die Aufnahme noch einmal erkennen lassen. Der neue Text kommt als eigener Eintrag dazu, dieser bleibt."

    var body: some View {
        let active = audio.active == item.id
        let playing = active && audio.playing
        HStack(spacing: DS.Clip.gap) {
            Button(playing ? "Pause" : "Aufnahme abspielen", systemImage: playing ? "pause.fill" : "play.fill") {
                audio.toggle(id: item.id, url: url)
            }
            .labelStyle(.iconOnly)
            .buttonStyle(MeetingQuietButtonStyle())
            .frame(width: 22)
            // Feste Breite: Fortschritt und Zeit erscheinen, ohne dass der Rest der Zeile springt
            HStack(spacing: DS.Clip.gap) {
                HistoryProgress(url: url, progress: active ? min(1, audio.elapsed / max(audio.duration, 0.01)) : 0)
                    .id(url)
                Text(active ? "\(Self.time(audio.elapsed)) / \(Self.time(audio.duration))" : "")
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .frame(width: 78, alignment: .leading)
            }
            .accessibilityHidden(!active)
            if let name = item.sourceFile {
                Text(name).lineLimit(1).truncationMode(.middle).help(name)
            }
            Spacer(minLength: DS.Clip.gap)
            Menu(Self.reprocessTitle) {
                Button("Wie in den Einstellungen") { run(nil) }
                if !model.profiles.isEmpty {
                    Section("Mit Profil") {
                        ForEach(model.profiles) { profile in
                            Button(profile.name) { run(profile) }
                        }
                    }
                }
            }
            .menuStyle(.button)
            .buttonStyle(.borderless)
            .fixedSize()
            .disabled(audio.busy)
            .help(Self.reprocessHelp)
        }
        .font(DS.Typo.rowSubtitle)
        .controlSize(.small)
        .foregroundStyle(DS.detail)
        .padding(.leading, DS.History.editorInset)
    }

    private func run(_ profile: DictationProfile?) {
        audio.transcribe([url], profile: profile, item: item, state: state)
    }

    static func time(_ seconds: Double) -> String {
        let s = max(0, Int(seconds.isFinite ? seconds : 0))
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}
