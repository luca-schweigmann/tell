import Foundation

/// A dictation with nothing in it ends quietly, with no error: Done before speaking, a
/// capture too short to hold a word, a transcript with no words, or a cancel.
nonisolated enum EmptyCapture {
    /// Shorter than this is a tap, not speech (the app discards warm captures the same way).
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

    /// Whether a stopped capture is dropped as too short to hold a word. Only a normal stop is:
    /// a capture an error ended (WebKit's crash, a full disk, a lost route) keeps every frame it
    /// wrote, however short.
    static func discardsCapture(frames: Int64, sampleRate: Double, endedByError: Bool) -> Bool {
        guard frames > 0 else { return true }
        return !endedByError && isTooShort(frames: frames, sampleRate: sampleRate)
    }
}

/// A speech engine's error, which can say it heard no words.
protocol NoSpeechError: Error {
    var meansNoSpeech: Bool { get }
}
