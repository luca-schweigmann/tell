import AVFAudio
import Foundation
import TellShared

/// What a speech engine wrote, checked against the recording's own sound (`InventedWords`): words
/// nobody said are dropped, and a recording with nothing in it ends as "no speech" rather than
/// going to the next engine to guess at the same noise. Never by what a word is, and whatever is
/// in doubt stays.
nonisolated enum SpeechCheck {
    /// An engine wrote nothing (or only an invented word) for a recording that sounds like
    /// speech. Not a `NoSpeechError`: the recording is kept and can be tried again.
    struct NotUnderstood: Error {}

    /// `NotUnderstood`, and quieter than any engine needs (`RecordingLevel`): speaking up helps,
    /// trying the same again doesn't.
    struct TooQuiet: HexDescribedError {
        var errorDescription: String? { String(localized: "Too quiet. Speak closer to the microphone.") }
    }

    /// An engine wrote in a script none of the chosen languages uses: it understood nothing, and
    /// a second guess in another language only invents words. Nothing is inserted, no other
    /// engine is asked, and the recording is kept. Logs get `description`, never what was written.
    struct ForeignScript: HexDescribedError, CustomStringConvertible {
        /// For meetings, which keep what they heard.
        let text: String
        let description: String
        var errorDescription: String? { String(localized: "Not understood. Your recording is kept.") }
    }

    /// `text` as it is, or `ForeignScript`: the rule every platform shares (`TranscriptionResult`).
    static func understood(_ text: String, languages: LanguageSelection = CohereNanoSettings().expectedLanguages) throws -> String {
        guard !text.isEmpty else { return text }
        let result = TranscriptionResult.judge(text, languages: languages, speech: { true })
        if result.status == .notUnderstood { throw ForeignScript(text: text, description: result.reason ?? "") }
        return text
    }

    /// Parakeet's `first` text of `url`, or what a second pass split at the pauses finds when too
    /// little came back for its length (`PauseRerun`: a sentence is often lost where the language
    /// changes). Whatever goes wrong in it, or if it takes longer than its budget and `limit`
    /// (seconds), `first` stays; `timedOut` says the manager may still be busy with it.
    static func completed(
        _ first: String,
        by manager: AsrManager,
        from url: URL,
        limit: Double = .infinity,
        languages: LanguageSelection = CohereNanoSettings().expectedLanguages
    ) async throws -> PauseRerun.Rerun {
        guard let file = try? AVAudioFile(forReading: url), file.fileFormat.sampleRate > 0,
              PauseRerun.isNeeded(text: first, seconds: Double(file.length) / file.fileFormat.sampleRate, languages: languages),
              let samples = try? AudioConverter().resampleAudioFile(url) else { return PauseRerun.Rerun(text: first) }
        let budget = min(PauseRerun.budget(audioSeconds: Double(samples.count) / 16_000), limit)
        let layers = await manager.decoderLayerCount
        return try await PauseRerun.complete(first, samples: samples, languages: languages, budget: budget) { piece in
            var state = TdtDecoderState.make(decoderLayers: layers)
            return try await manager.transcribe(piece, decoderState: &state).text
        }
    }

    /// Punctuation alone (Apple wrote "." for a recording at -83 dB): no word, so no text.
    static func isOnlyPunctuation(_ text: String) -> Bool {
        text.contains { !$0.isWhitespace } && text.allSatisfy { $0.isPunctuation || $0.isWhitespace }
    }

    /// `text` without what an engine made up for a recording without any speech; punctuation
    /// alone is none.
    static func heard(_ text: String, in url: URL) async -> String {
        if isOnlyPunctuation(text) { return "" }
        return await Task.detached(priority: .userInitiated) {
            InventedWords.isInvented(text, from: url) ? "" : text
        }.value
    }

    /// Whether the recording surely holds no speech, so no other engine need try it.
    static func isSilent(_ url: URL) async -> Bool {
        await Task.detached(priority: .userInitiated) { InventedWords.isInvented("", from: url) }.value
    }

    /// Only confirmed silence permits deletion. A short, faint word can fall between
    /// confirmed silence and confident speech. Keep that recording, and any unreadable one.
    static func emptyError(_ noSpeech: any Error, for url: URL) async -> any Error {
        let silent = await Task.detached(priority: .userInitiated) {
            guard let audio = InventedWords.Audibility(url: url) else { return false }
            guard audio.holdsNoSpeech else { return false }
            // Only on empty results: quiet syllables can stay below the ordinary
            // speech threshold. Don't silently discard repeated, sustained peaks.
            return !hasFaintBursts(audio.excess)
        }.value
        if silent { return noSpeech }
        return await notUnderstood(url)
    }

    /// Each frame is 20 ms of energy above the floor in two frequency bands.
    /// Require two separate 60 ms bursts. A single click or steady noise is not enough.
    static func hasFaintBursts(_ excess: [Float]) -> Bool {
        var run = 0, bursts = 0
        for level in excess {
            run = level > 6 ? run + 1 : 0
            if run == 3 { bursts += 1 }
            if bursts == 2 { return true }
        }
        return false
    }

    /// Why a recording that sounds like speech gave no text. The level goes to the diagnostics,
    /// nothing that was said does.
    static func notUnderstood(_ url: URL) async -> any Error {
        guard let level = await Task.detached(priority: .userInitiated, operation: { RecordingLevel.loudest(in: url) }).value else {
            return NotUnderstood()
        }
        let tooQuiet = level < RecordingLevel.enough
        KeyboardProbeLog.shared.write(String(
            format: "no text: %@, loudest %.0f dB, enough from %.0f dB",
            tooQuiet ? "too quiet" : "loud enough", level, RecordingLevel.enough
        ))
        return tooQuiet ? TooQuiet() : NotUnderstood()
    }
}
