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
