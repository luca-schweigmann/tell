import TellCore
import Foundation
import Combine

/// Freiwillige, flüchtige Probe im Mikrofon-Schritt. Erst der ausdrückliche Start trennt den
/// Pegeltest vom gesprochenen Satz. Kein Wörterbuch, kein Lernen, kein Einfüge- oder Sendepfad.
@MainActor
final class FirstSentence: ObservableObject {
    enum Phase: Equatable {
        case idle, listening, waiting, recognizing, result(String), silent, failed, unavailable

        var hasResult: Bool { if case .result = self { return true }; return false }
    }

    @Published private(set) var phase: Phase = .idle
    var startMeter: () -> (AudioCapture, Int)? = { nil }
    var stopMeter: (Int) -> Void = { _ in }
    private var input: (capture: AudioCapture, generation: Int)?
    private var pending: [Int16] = []
    private var work: Task<Void, Never>?
    private var revision = 0
    private let recognize: DictationPipeline.LocalTranscribe

    init(recognize: @escaping DictationPipeline.LocalTranscribe = { pcm, _ in
        try await LocalSTT.shared.transcribe(samples: LocalSTT.floats(pcm), gate: .full)
    }) {
        self.recognize = recognize
    }

    static func clean(_ raw: String) -> String {
        LocalPolisher(engine: .auto, model: nil)
            .stage0(StreamCut.collapseRepetitionLoops(raw), mode: .default,
                    rawMode: !LocalPolisher.autoUsesModelPolish)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func start() {
        guard phase != .listening, phase != .recognizing, pending.isEmpty else { return }
        guard let (capture, id) = startMeter() else { phase = .unavailable; return }
        guard capture.meterBoundary(generation: id, discard: true) != nil else {
            stopMeter(id)
            phase = .unavailable
            return
        }
        input = (capture, id)
        phase = .listening
    }

    func finish(ready: Bool) {
        guard let input, phase == .listening else { return }
        self.input = nil
        let audio = input.capture.meterBoundary(generation: input.generation, discard: false)
        stopMeter(input.generation)
        guard let audio else {
            phase = .unavailable
            return
        }
        guard !audio.isEmpty else { phase = .silent; return }
        pending = audio
        phase = .waiting
        if ready { process() }
    }

    func retryWhenReady() {
        if phase == .failed { phase = .waiting }
    }

    /// Auch ein zweites Modell-bereit-Ereignis darf die Erkennung nicht erneut auslösen.
    @discardableResult
    func process() -> Task<Void, Never>? {
        guard phase == .waiting || phase == .failed, !pending.isEmpty else { return nil }
        phase = .recognizing
        let job = Task { [weak self, revision, pending, recognize] in
            guard !Task.isCancelled else { return }
            defer { if self?.revision == revision { self?.work = nil } }
            do {
                let out = try await DictationPipeline.recognizeLocal(pending, terms: [],
                    budget: { DictationPipeline.localDeadline(audioSeconds: $0) }, local: recognize)
                guard let self, self.revision == revision, !Task.isCancelled else { return }
                let text = Self.clean(out.text)
                self.pending.removeAll()
                self.phase = text.isEmpty ? .silent : .result(text)
            } catch {
                guard let self, self.revision == revision, !Task.isCancelled else { return }
                self.phase = .failed
            }
        }
        work = job
        return job
    }

    /// Verlassen, Fokusverlust oder Abbruch: auch verspätete Ergebnisse dürfen nicht wieder erscheinen.
    func reset() {
        revision += 1
        work?.cancel()
        work = nil
        if let input {
            _ = input.capture.meterBoundary(generation: input.generation, discard: true)
            stopMeter(input.generation)
        }
        input = nil
        pending.removeAll()
        phase = .idle
    }
}
