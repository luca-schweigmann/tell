import Combine
import Foundation

/// The words heard so far while a dictation records, shown over the keys while it does:
/// `settled` words the recogniser won't change again, then the `tentative` tail it still may.
nonisolated struct LiveTranscript: Equatable, Sendable {
    var settled = ""
    var tentative = ""

    init(settled: String = "", tentative: String = "") {
        self.settled = settled
        self.tentative = tentative
    }

    /// Both parts as one line, one space between them unless either already has one.
    var text: String {
        settled + tentativeJoined
    }

    /// The tentative words as they follow the settled ones.
    var tentativeJoined: String {
        guard let last = settled.last, let first = tentative.first,
              !last.isWhitespace, !first.isWhitespace,
              !LiveTranscript.joinsWithoutSpace(last, first) else { return tentative }
        return " " + tentative
    }

    var isEmpty: Bool {
        settled.allSatisfy(\.isWhitespace) && tentative.allSatisfy(\.isWhitespace)
    }

    /// Chinese and Japanese run on without spaces; a mark never takes one before it.
    static func joinsWithoutSpace(_ last: Character, _ first: Character) -> Bool {
        if first.isPunctuation { return true }
        guard let a = last.unicodeScalars.first?.value, let b = first.unicodeScalars.first?.value else { return false }
        func written(_ v: UInt32) -> Bool {
            (0x3041...0x30FF).contains(v) || (0x3400...0x4DBF).contains(v)
                || (0x4E00...0x9FFF).contains(v) || (0xF900...0xFAFF).contains(v) || (0x3000...0x303F).contains(v)
        }
        return written(a) || written(b)
    }
}

/// A recogniser's results as one transcript: a final result settles its words and the latest
/// volatile one is the tentative tail (Apple's `SpeechTranscriber` replaces its volatile
/// result each time and never revisits a final one).
nonisolated struct LiveTranscriptAccumulator {
    /// The settled text joined so far: each final result is appended once, never rejoined
    /// from all earlier finals (that was quadratic with many short segments).
    private var settledText = ""
    private(set) var transcript = LiveTranscript()

    @discardableResult
    mutating func apply(_ text: String, isFinal: Bool) -> LiveTranscript {
        if isFinal {
            let piece = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !piece.isEmpty {
                settledText = LiveTranscript(settled: settledText, tentative: piece).text
            }
            transcript = LiveTranscript(settled: settledText, tentative: "")
        } else {
            transcript.tentative = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return transcript
    }

    /// Final results back to back, as Apple writes them, trimmed at both ends.
    static func joined(_ segments: [String]) -> String {
        var text = ""
        for segment in segments {
            let piece = segment.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !piece.isEmpty else { continue }
            text = LiveTranscript(settled: text, tentative: piece).text
        }
        return text
    }
}

/// A live source's audio on its way to the recogniser. A recogniser that stalls can't fill the
/// keyboard's memory: at most `limit` chunks wait.
nonisolated struct LiveAudioQueue<Chunk: Sendable>: Sendable {
    let chunks: AsyncStream<Chunk>
    private let continuation: AsyncStream<Chunk>.Continuation

    /// 256 chunks of 21 ms (`KeyboardWebCapture.processorFrames`) are 5 s, about 1 MB at most.
    init(limit: Int = 256) {
        (chunks, continuation) = AsyncStream.makeStream(of: Chunk.self, bufferingPolicy: .bufferingOldest(limit))
    }

    /// Returns `true` only when the chunk was actually enqueued (not dropped or terminated).
    func add(_ chunk: Chunk) -> Bool {
        if case .enqueued = continuation.yield(chunk) { return true }
        return false
    }

    func finish() {
        continuation.finish()
    }
}

/// Where live words come from while the keyboard records: Apple's speech recognition fed as
/// the audio arrives today, the keyboard's speech model later. `append` takes the capture's
/// 16-bit mono chunks; `stop` frees it at once and reports nothing more.
@MainActor
protocol LiveTranscriptSource: AnyObject {
    var onUpdate: ((LiveTranscript) -> Void)? { get set }
    /// The source gave up (no model, no memory, an error): the preview goes and the dictation
    /// goes on as without it.
    var onFailure: ((String) -> Void)? { get set }
    func append(_ pcm: Data)
    func stop()
}

/// A live source that can finish its analyzer at release and reuse its final results
/// (`LiveSinglePass.run`). Sources that can't simply fall back to the file pass.
@MainActor
protocol LiveSinglePassFinishing: LiveTranscriptSource {
    func finalizeSinglePass(audioURL: URL) async -> Swift.Result<DictationAlternatives.Resolution, LiveSinglePass.Failure>
}

/// A live source that can be started before WebKit reports its first audio and handed to
/// the capture's `AudioSink` once it does (`LiveDictationPrewarm`).
@MainActor
protocol LiveDictationPrewarmSource: AnyObject {
    var isStopped: Bool { get }
    func stop()
}

/// Owns one live source prewarmed at touch-down, in parallel to the audio session and
/// `getUserMedia`. Once the capture reports audio the source is taken without stopping;
/// an abandoned capture or a source that already gave up stops cleanly and falls back to
/// the file pass.
@MainActor
final class LiveDictationPrewarm {
    enum Taken {
        case none
        case prepared(any LiveDictationPrewarmSource)
        case unavailable
    }

    private var entry: (jobID: String, source: any LiveDictationPrewarmSource)?

    var hasPrewarm: Bool { entry != nil }
    var jobID: String? { entry?.jobID }

    /// Keeps `source` for `jobID`. A source still waiting for an earlier job is stopped first.
    func install(_ source: any LiveDictationPrewarmSource, for jobID: String) {
        entry?.source.stop()
        entry = (jobID, source)
    }

    /// Hands the prewarmed source for `jobID` to the capture sink. `.unavailable` means a
    /// source was started but had already stopped or failed before audio arrived: the
    /// dictation uses the file pass, never a second live attempt.
    func take(for jobID: String) -> Taken {
        guard let current = entry, current.jobID == jobID else { return .none }
        entry = nil
        guard !current.source.isStopped else {
            current.source.stop()
            return .unavailable
        }
        return .prepared(current.source)
    }

    /// Stops and drops the prewarmed source, optionally only when it belongs to `jobID`.
    func cancel(for jobID: String? = nil) {
        guard let current = entry, jobID == nil || current.jobID == jobID else { return }
        entry = nil
        current.source.stop()
    }
}

/// What the keyboard shows while it records: nil while no live source runs (the keys stay as
/// they are), else the words so far. The preview and Type as I speak read it; changing it
/// never refreshes the rest of the keyboard.
@MainActor
final class LiveDictationText: ObservableObject {
    @Published private(set) var transcript: LiveTranscript?
    /// Settings › Dictation's two switches as this dictation started.
    private(set) var showsPreview = false
    private(set) var typesIntoField = false
    /// Counts dictations, so what follows the words can tell a new one from the last.
    private(set) var dictation = 0
    /// Whether Type as I speak could type in the field the keyboard is in now (`KeyboardLiveTyping`).
    var fieldTakesTyping: () -> Bool = { true }

    /// A source started: the preview shows, empty until the first words.
    func begin(showsPreview: Bool, typesIntoField: Bool) {
        self.showsPreview = showsPreview
        self.typesIntoField = typesIntoField
        dictation += 1
        transcript = LiveTranscript()
    }

    func update(_ next: LiveTranscript) {
        guard transcript != nil, next != transcript else { return }
        transcript = next
    }

    func end() {
        if transcript != nil { transcript = nil }
    }
}

/// Settings › Dictation's live-words switch, in the App Group so the keyboard reads it: Show
/// what I say (the words over the keys, opt-in). Typing live words into the host field was
/// removed in Build 35: it could delete host text with a truncated context or duplicate words
/// after a cursor move. An older "into field" choice now shows safely in the keyboard preview,
/// and live words never touch the field before the final `insertText`.
nonisolated struct LiveDictationSettings {
    static let previewKey = "settings.liveDictationPreview"
    /// Retained for migration only; live typing into the field is permanently disabled.
    static let typingKey = "settings.liveDictationTyping"
    static let leftoverKey = "liveDictation.leftover"

    private let defaults: UserDefaults?

    init(defaults: UserDefaults? = UserDefaults(suiteName: KeyboardBridge.appGroup)) {
        self.defaults = defaults
    }

    var showsPreview: Bool {
        get { defaults?.object(forKey: Self.previewKey) as? Bool ?? false }
        nonmutating set { defaults?.set(newValue, forKey: Self.previewKey) }
    }

    /// Type as I speak is permanently off, whatever an old build stored: live words stay in
    /// the keyboard's preview and the final text goes in once through `insertText()`.
    var typesIntoField: Bool {
        get { false }
        nonmutating set { defaults?.set(false, forKey: Self.typingKey) }
    }

    /// Whether an earlier build had turned on typing live words into the field; those people
    /// keep live words, now safely in the keyboard preview.
    var legacyTypesIntoField: Bool {
        defaults?.object(forKey: Self.typingKey) as? Bool ?? false
    }

    /// Either switch (including a migrated old one) needs live words while recording.
    var wantsLiveWords: Bool { showsPreview || legacyTypesIntoField }

    /// Live words only ever render in the keyboard preview; never in the host field.
    func liveWords(translating: Bool, fieldTakesTyping: Bool) -> (showsPreview: Bool, typesIntoField: Bool) {
        (showsPreview || legacyTypesIntoField, false)
    }

    /// The words Type as I speak typed in a field whose keyboard hid before the dictation went
    /// in (an app gone to the background takes no edits), and when: the held text replaces them
    /// where the field still ends with them. A new dictation clears them.
    var leftover: (text: String, at: TimeInterval)? {
        get {
            guard let stored = defaults?.dictionary(forKey: Self.leftoverKey),
                  let text = stored["text"] as? String, let at = stored["at"] as? Double else { return nil }
            return (text, at)
        }
        nonmutating set {
            if let newValue {
                defaults?.set(["text": newValue.text, "at": newValue.at], forKey: Self.leftoverKey)
            } else {
                defaults?.removeObject(forKey: Self.leftoverKey)
            }
        }
    }
}

/// One concise correction Apple's recogniser offered for part of a dictation: the exact text it
/// heard (`original`) and the word or number span that replaces it (`replacement`).
nonisolated struct DictationAlternative: Codable, Equatable, Sendable {
    let original: String
    let replacement: String

    init(original: String, replacement: String) {
        self.original = original
        self.replacement = replacement
    }
}

/// One result's alternatives. Older payloads have no ID and only match unkeyed callers.
nonisolated struct KeyboardPendingAlternatives: Codable, Equatable, Sendable {
    let resultID: String?
    let alternatives: [DictationAlternative]
    let createdAt: TimeInterval
    /// Long enough for cleanup/formatting after release; a stale entry never outlives one dictation.
    static let lifetime: TimeInterval = 30

    init(alternatives: [DictationAlternative], resultID: String? = nil, createdAt: TimeInterval = Date().timeIntervalSince1970) {
        self.resultID = resultID
        self.alternatives = alternatives
        self.createdAt = createdAt
    }
}

/// Pure, fast (< 3 ms) extraction and resolution of Apple Speech `alternativeTranscriptions`:
/// keeps only real word/number differences (never case or whitespace duplicates), lets the
/// person's vocabulary win automatically, and caps the result at two concise alternatives.
nonisolated enum DictationAlternatives {
    static let maximumCount = 2
    private static let currencySymbols: Set<Character> = ["€", "$", "£", "¥", "₽", "₹", "%", "‰"]
    private static let connectors: Set<Character> = [",", ".", "'", "’", "-", "_"]

    struct Resolution: Equatable, Sendable {
        let text: String
        let alternatives: [DictationAlternative]
    }

    private struct Token {
        let text: String
        let range: Range<String.Index>
        let key: String
    }

    /// Extracts up to `limit` meaningful differences between `primary` and Apple's other
    /// transcriptions. Case, whitespace and punctuation-only differences are dropped, and a
    /// number stays with its currency/unit ("15,50 €" vs "15,50 Euro").
    static func extract(primary: String, alternatives: [String], limit: Int = maximumCount) -> [DictationAlternative] {
        guard limit > 0, !primary.isEmpty else { return [] }
        let primaryTokens = tokens(primary)
        guard !primaryTokens.isEmpty else { return [] }
        let primaryKeys = primaryTokens.map(\.key)
        var result: [DictationAlternative] = []
        var seen = Set<String>()
        for raw in alternatives {
            let other = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !other.isEmpty, other != primary else { continue }
            let otherTokens = tokens(other)
            guard !otherTokens.isEmpty, otherTokens.map(\.key) != primaryKeys else { continue }
            guard let candidate = difference(
                primary: primary, primaryTokens: primaryTokens,
                alternative: other, alternativeTokens: otherTokens
            ) else { continue }
            guard isMeaningful(candidate) else { continue }
            let key = candidate.original + "\u{1F}" + candidate.replacement
            guard seen.insert(key).inserted else { continue }
            result.append(candidate)
            if result.count == limit { break }
        }
        return result
    }

    /// Resolves raw recogniser transcriptions: applies a personal-dictionary winner to the text
    /// automatically and returns the remaining one or two real alternatives.
    static func resolve(primary: String, alternatives: [String], dictionary: [String] = []) -> Resolution {
        let candidates = extract(primary: primary, alternatives: alternatives, limit: 8)
        return resolve(insertedText: primary, candidates: candidates, dictionary: dictionary)
    }

    /// Resolves pre-extracted candidates against the final inserted text. A candidate whose
    /// replacement exactly matches the person's vocabulary (and whose original does not) is
    /// applied automatically; the remaining candidates are re-anchored to `insertedText`.
    static func resolve(
        insertedText: String,
        candidates: [DictationAlternative],
        dictionary: [String] = []
    ) -> Resolution {
        var text = insertedText
        var remaining: [DictationAlternative] = []
        for candidate in prepare(candidates, for: text) {
            let replacementTerm = dictionaryMatch(in: candidate.replacement, dictionary: dictionary)
            let originalMatches = dictionaryMatch(in: candidate.original, dictionary: dictionary) != nil
            if let replacementTerm, !originalMatches,
               let applied = applying(
                   DictationAlternative(original: candidate.original, replacement: replacementTerm),
                   to: text
               ) {
                text = applied
                continue
            }
            if remaining.count < maximumCount { remaining.append(candidate) }
        }
        return Resolution(text: text, alternatives: prepare(remaining, for: text))
    }

    /// Keeps each alternative only when its original wording still appears exactly once as a
    /// whole phrase in `insertedText`, adapting capitals to the final text. A candidate the
    /// pipeline reformatted past recognition is dropped rather than guessed.
    static func prepare(_ alternatives: [DictationAlternative], for insertedText: String) -> [DictationAlternative] {
        guard !insertedText.isEmpty else { return [] }
        var result: [DictationAlternative] = []
        var seen = Set<String>()
        for alternative in alternatives {
            let original = alternative.original.trimmingCharacters(in: .whitespacesAndNewlines)
            let replacement = alternative.replacement.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !original.isEmpty, !replacement.isEmpty,
                  let range = uniqueRange(of: original, in: insertedText) else { continue }
            let actualOriginal = String(insertedText[range])
            let actualReplacement = actualOriginal == original
                ? replacement
                : DictationCorrections.matchCase(replacement, like: actualOriginal)
            guard isMeaningful(DictationAlternative(original: actualOriginal, replacement: actualReplacement)) else { continue }
            let key = actualOriginal + "\u{1F}" + actualReplacement
            guard seen.insert(key).inserted else { continue }
            result.append(DictationAlternative(original: actualOriginal, replacement: actualReplacement))
            if result.count == maximumCount { break }
        }
        return result
    }

    /// Replaces the whole-word occurrence of `alternative.original` in `text`, if it is unique.
    static func applying(_ alternative: DictationAlternative, to text: String) -> String? {
        guard let range = uniqueRange(of: alternative.original, in: text) else { return nil }
        let actualOriginal = String(text[range])
        let replacement = actualOriginal == alternative.original
            ? alternative.replacement
            : DictationCorrections.matchCase(alternative.replacement, like: actualOriginal)
        var next = text
        next.replaceSubrange(range, with: replacement)
        return next
    }

    /// The single whole-word occurrence of `part` in `text` (ignoring case), or nil when missing
    /// or repeated: replacing one of several matches would be a guess.
    static func uniqueRange(of part: String, in text: String) -> Range<String.Index>? {
        guard !part.isEmpty, !text.isEmpty else { return nil }
        var found: Range<String.Index>?
        var searchStart = text.startIndex
        while searchStart < text.endIndex,
              let range = text.range(of: part, options: [.caseInsensitive], range: searchStart..<text.endIndex) {
            let beforeOK: Bool
            if range.lowerBound == text.startIndex {
                beforeOK = true
            } else {
                beforeOK = !isWordCharacter(text[text.index(before: range.lowerBound)])
            }
            let afterOK: Bool
            if range.upperBound == text.endIndex {
                afterOK = true
            } else {
                afterOK = !isWordCharacter(text[range.upperBound])
            }
            if beforeOK && afterOK {
                guard found == nil else { return nil }
                found = range
            }
            let next = text.index(after: range.lowerBound)
            guard next > searchStart else { break }
            searchStart = next
        }
        return found
    }

    private static func difference(
        primary: String,
        primaryTokens: [Token],
        alternative: String,
        alternativeTokens: [Token]
    ) -> DictationAlternative? {
        let pCount = primaryTokens.count
        let aCount = alternativeTokens.count
        var prefix = 0
        while prefix < pCount, prefix < aCount,
              primaryTokens[prefix].key == alternativeTokens[prefix].key { prefix += 1 }
        var suffix = 0
        while suffix < pCount - prefix, suffix < aCount - prefix,
              primaryTokens[pCount - 1 - suffix].key == alternativeTokens[aCount - 1 - suffix].key {
            suffix += 1
        }
        var pStart = prefix
        var pEnd = pCount - suffix
        var aStart = prefix
        var aEnd = aCount - suffix
        guard pStart < pEnd, aStart < aEnd else { return nil }

        // Keep a number with its currency/unit: "15,50 €" -> "15,50 Euro", not just "€".
        while pStart > 0, aStart > 0,
              primaryTokens[pStart - 1].key == alternativeTokens[aStart - 1].key,
              primaryTokens[pStart - 1].text.contains(where: { $0.isNumber })
                || alternativeTokens[aStart - 1].text.contains(where: { $0.isNumber }) {
            pStart -= 1
            aStart -= 1
        }
        while pEnd < pCount, aEnd < aCount,
              primaryTokens[pEnd].key == alternativeTokens[aEnd].key,
              isCurrencySymbol(primaryTokens[pEnd].text),
              primaryTokens[pEnd - 1].text.contains(where: { $0.isNumber })
                || alternativeTokens[aEnd - 1].text.contains(where: { $0.isNumber }) {
            pEnd += 1
            aEnd += 1
        }
        guard pStart < pEnd, aStart < aEnd else { return nil }
        let pRange = primaryTokens[pStart].range.lowerBound..<primaryTokens[pEnd - 1].range.upperBound
        let aRange = alternativeTokens[aStart].range.lowerBound..<alternativeTokens[aEnd - 1].range.upperBound
        return DictationAlternative(
            original: String(primary[pRange]),
            replacement: String(alternative[aRange])
        )
    }

    private static func tokens(_ text: String) -> [Token] {
        var tokens: [Token] = []
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            if character.isLetter || character.isNumber {
                let start = index
                var end = text.index(after: index)
                while end < text.endIndex {
                    let current = text[end]
                    if current.isLetter || current.isNumber {
                        end = text.index(after: end)
                    } else if connectors.contains(current) {
                        let next = text.index(after: end)
                        if next < text.endIndex,
                           text[next].isLetter || text[next].isNumber {
                            end = text.index(after: end)
                        } else {
                            break
                        }
                    } else {
                        break
                    }
                }
                let token = String(text[start..<end])
                tokens.append(Token(text: token, range: start..<end, key: token.lowercased()))
                index = end
            } else if currencySymbols.contains(character) {
                let end = text.index(after: index)
                let token = String(text[index..<end])
                tokens.append(Token(text: token, range: index..<end, key: token.lowercased()))
                index = end
            } else {
                index = text.index(after: index)
            }
        }
        return tokens
    }

    private static func isMeaningful(_ alternative: DictationAlternative) -> Bool {
        let original = normalized(alternative.original)
        let replacement = normalized(alternative.replacement)
        return !original.isEmpty && !replacement.isEmpty && original != replacement
    }

    private static func normalized(_ text: String) -> String {
        text.lowercased().filter { !$0.isWhitespace }
    }

    private static func isWordCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber
    }

    private static func isCurrencySymbol(_ text: String) -> Bool {
        text.count == 1 && currencySymbols.contains(text.first!)
    }

    /// The listed vocabulary term matching `text` exactly (ignoring capitals, spaces and
    /// punctuation), preserving the dictionary's own spelling.
    private static func dictionaryMatch(in text: String, dictionary: [String]) -> String? {
        let key = VocabularySpelling.normalizedKey(text)
        guard key.count >= 2 else { return nil }
        return dictionary.first { VocabularySpelling.normalizedKey($0) == key }
    }
}

/// What one keyboard dictation's speech engine returned, with the engine name for logging.
nonisolated struct KeyboardTranscriptResult: Equatable, Sendable {
    let text: String
    let language: SpeechLanguage
    let engine: String
    var alternatives: [DictationAlternative] = []
}

/// The one-pass live path: when Apple's live transcriber already decoded the whole recording,
/// finishing the input ends the analyzer and reuses its final results without reading the WAV
/// through a second SpeechAnalyzer. Any doubt hands the dictation to the existing file pass.
nonisolated enum LiveSinglePass {
    /// Hard guard from release to a finished live transcript; longer and the file pass takes over.
    static let timeout: Duration = .milliseconds(400)

    enum Failure: String, Error, Equatable, Sendable {
        case unavailable = "unavailable"
        case notReady = "not-ready"
        case timeout = "timeout"
        case streamGap = "stream-gap"
        case memoryWarning = "memory-warning"
        case interrupted = "interrupted"
        case captureError = "capture-error"
        case empty = "empty"
        case twoLanguage = "two-language"
        case keyboardModel = "keyboard-model"
        case error = "error"

        /// The reason a live source gave up during the recording, for the fallback log.
        static func liveFailure(for reason: String) -> Failure {
            if reason.localizedCaseInsensitiveContains("fell behind") { return .streamGap }
            if reason.localizedCaseInsensitiveContains("not ready") { return .notReady }
            if reason.localizedCaseInsensitiveContains("memory") { return .memoryWarning }
            if reason.localizedCaseInsensitiveContains("failed") { return .error }
            return .unavailable
        }
    }

    /// Whether the single-pass live path must stand aside for this dictation: a keyboard model
    /// the person explicitly chose is enabled and actively ready to transcribe, or Labs ›
    /// Two-language dictation is on. Nil on the default settings (both model opt-ins off):
    /// Apple Speech's live analyzer finishes the recording in one pass. The readiness closures
    /// are only asked when the matching opt-in is on.
    static func standAsideReason(
        defaults: UserDefaults,
        cohereWillTranscribe: () -> Bool,
        parakeetWillTranscribe: () -> Bool
    ) -> Failure? {
        if TwoLanguageDictationSettings(defaults: defaults).isEnabled { return .twoLanguage }
        if CohereNanoSettings(defaults: defaults).isEnabled, cohereWillTranscribe() { return .keyboardModel }
        if KeyboardParakeetSettings(defaults: defaults).isEnabled, parakeetWillTranscribe() { return .keyboardModel }
        return nil
    }

    enum Source: Equatable, Sendable {
        case liveSinglePass
        case fileFallback(Failure)

        /// `KeyboardProbeLog`'s source field.
        var logValue: String {
            switch self {
            case .liveSinglePass: "live-single-pass"
            case .fileFallback(let failure): "file-fallback (\(failure.rawValue))"
            }
        }
    }

    struct Outcome<Value: Sendable>: Sendable {
        let value: Value
        let source: Source
    }

    /// Runs the live finalizer under `timeout`, falling back to `file` for every failure:
    /// timeout, an invalidated stream, an empty/error result, or a live source that cannot finish.
    static func run<Value: Sendable>(
        timeout: Duration = LiveSinglePass.timeout,
        invalidated: Failure? = nil,
        live: @escaping @Sendable () async -> Swift.Result<Value, Failure>,
        onTimeout: @escaping @Sendable () async -> Void = {},
        file: @escaping @Sendable () async throws -> Value
    ) async throws -> Outcome<Value> {
        if let invalidated {
            return Outcome(value: try await file(), source: .fileFallback(invalidated))
        }
        let attempt = await withHardTimeout(
            timeout,
            operation: live,
            onTimeout: { Task { await onTimeout() } }
        )
        switch attempt {
        case .timedOut:
            return Outcome(value: try await file(), source: .fileFallback(.timeout))
        case .finished(.success(let value)):
            return Outcome(value: value, source: .liveSinglePass)
        case .finished(.failure(let failure)):
            return Outcome(value: try await file(), source: .fileFallback(failure))
        }
    }
}

/// Invalidation remembered while recording: the first reason wins, and any reason rules the
/// single-pass path out in favor of the file pass.
nonisolated struct LiveSinglePassState: Equatable, Sendable {
    private(set) var invalidation: LiveSinglePass.Failure?

    init(invalidation: LiveSinglePass.Failure? = nil) {
        self.invalidation = invalidation
    }

    mutating func invalidate(_ failure: LiveSinglePass.Failure) {
        guard invalidation == nil else { return }
        invalidation = failure
    }
}

private nonisolated enum HardTimeoutOutcome<Value: Sendable>: Sendable {
    case finished(Value)
    case timedOut
}

private nonisolated final class HardTimeoutBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<HardTimeoutOutcome<Value>, Never>?

    init(_ continuation: CheckedContinuation<HardTimeoutOutcome<Value>, Never>) {
        self.continuation = continuation
    }

    func complete(_ value: Value) {
        lock.lock()
        defer { lock.unlock() }
        guard let continuation else { return }
        self.continuation = nil
        continuation.resume(returning: .finished(value))
    }

    /// Returns true when the timeout won; a late operation result is then ignored.
    func timedOut() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let continuation else { return false }
        self.continuation = nil
        continuation.resume(returning: .timedOut)
        return true
    }
}

/// A timeout that returns on time even when the operation ignores cancellation: the operation
/// keeps running in its own task, is cancelled, and its late result is dropped.
private nonisolated func withHardTimeout<Value: Sendable>(
    _ timeout: Duration,
    operation: @escaping @Sendable () async -> Value,
    onTimeout: @escaping @Sendable () -> Void = {}
) async -> HardTimeoutOutcome<Value> {
    return await withCheckedContinuation { (continuation: CheckedContinuation<HardTimeoutOutcome<Value>, Never>) in
        let box = HardTimeoutBox(continuation)
        let work = Task {
            let value = await operation()
            box.complete(value)
        }
        Task {
            try? await Task.sleep(for: timeout)
            guard box.timedOut() else { return }
            work.cancel()
            onTimeout()
        }
    }
}
