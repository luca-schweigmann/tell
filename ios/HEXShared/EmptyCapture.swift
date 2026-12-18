import Foundation

/// A dictation with nothing in it ends quietly, with no error: Done before speaking, a
/// recording without any audio, a transcript with no words, or a cancel.
nonisolated enum EmptyCapture {
    /// A short normal stop is not a failed tap: "Ja" can take well under 300 ms, so a capture
    /// with audio always reaches recognition. Kept for callers that profile very short audio.
    static let minimumDuration: TimeInterval = 0.30

    static func isTooShort(frames: Int64, sampleRate: Double) -> Bool {
        guard sampleRate > 0, frames > 0 else { return true }
        return Double(frames) / sampleRate < minimumDuration
    }

    /// Errors that mean nothing was said, or that the person stopped it: the dictation ends
    /// without a message. Whether its recording may go is `deletesRecording`.
    static func endsQuietly(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        return meansNoSpeech(error)
    }

    /// The engine heard no words.
    static func meansNoSpeech(_ error: Error) -> Bool {
        (error as? NoSpeechError)?.meansNoSpeech ?? false
    }

    /// Whether a recording whose transcription threw may be deleted: only when the person
    /// cancelled it on purpose or the engine heard no words. A technical cancellation (a
    /// watchdog's timeout, a task torn down) keeps it queued for the next try.
    static func deletesRecording(after error: Error, cancelledByUser: Bool) -> Bool {
        cancelledByUser || meansNoSpeech(error)
    }

    /// The engine heard words, but the steps after it (word replacements, Clean up what I say,
    /// a translation) left nothing to insert. Only hesitations and punctuation may vanish that
    /// way; any other word means a step took too much, so the recording stays for Tell's list
    /// of kept recordings instead of being deleted with its text.
    static func cleanupEmptiedSpeech(heard: String, formatted: String, language: String?) -> Bool {
        guard formatted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        let words = TranscriptFormatter.format(heard, style: .polished, language: language)
        return words.contains { $0.isLetter || $0.isNumber }
    }

    /// Whether a stopped capture is dropped. Only a capture with no audio at all is dropped:
    /// a regular short stop with even a few frames ("Ja") may hold a word and goes to
    /// recognition; an error-ended capture (WebKit's crash, a full disk, a lost route) keeps
    /// every frame it wrote as well.
    static func discardsCapture(frames: Int64, sampleRate: Double, endedByError: Bool) -> Bool {
        frames <= 0
    }
}

/// A speech engine's error, which can say it heard no words.
protocol NoSpeechError: Error {
    var meansNoSpeech: Bool { get }
}
