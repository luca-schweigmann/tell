import Foundation

/// Whether the keyboard dictates by itself, in its own process with Hex closed (iOS 26,
/// `KeyboardLocalDictation`). Not before iOS 26, and not while it can't: it couldn't get its
/// speech model (`LanguageSettings.keyboardNeedsHex`), or is short of memory. Which speech model
/// is picked never stops it: the keyboard dictates the multilingual model's languages too, with
/// Apple's speech recognition until it has that model loaded.
nonisolated struct KeyboardSelfDictation {
    enum Reason: String {
        case memory
        case speechModel
        /// Hex found Apple has no speech model for the language on this iPhone.
        case languageUnavailable
        /// WebKit has no microphone or no audio here (`KeyboardCaptureAvailability`): Lockdown
        /// Mode turns both off, so no model helps. Tell records without WebKit and still works.
        case webCapture
        /// Hex saw the keyboard open it for a dictation, whatever the keyboard's reason.
        case openedHex
    }

    static let handedToHexKey = "keyboard.handedDictationToHex"
    static let handedToHexAtKey = "keyboard.handedDictationToHexAt"
    /// How long one dictation the keyboard handed to Hex counts, unless the keyboard dictates by
    /// itself sooner: a week, as memory runs short with how the iPhone
    /// is used (older 4 GB models, many apps open), which comes back from one day to the next.
    static let recentWindow: TimeInterval = 7 * 24 * 60 * 60
    static let firstVersion = 26
    /// Build 37 D1: how long an already-running in-keyboard transcription may keep finishing
    /// after the keyboard hid (`KeyboardLocalDictation.requestTranscriptionFinishBuffer`), so
    /// short/medium dictations still write their durable draft before iOS freezes the extension.
    static let transcriptionFinishBuffer: TimeInterval = 3.0

    private let defaults: UserDefaults?

    init(defaults: UserDefaults? = TellAppGroup.sharedGroupDefaults) {
        self.defaults = defaults
    }

    /// Why dictation went to the app instead of the keyboard.
    func recordHandedToHex(_ reason: Reason, at now: Date = Date()) {
        defaults?.set(reason.rawValue, forKey: Self.handedToHexKey)
        defaults?.set(now.timeIntervalSince1970, forKey: Self.handedToHexAtKey)
    }

    /// Written by Hex as the keyboard opens it for a dictation, for any reason (one the keyboard
    /// didn't record, such as a dictation it couldn't start), keeping the keyboard's reason.
    func recordOpenedHex(at now: Date = Date()) {
        recordHandedToHex(handedToHex?.reason ?? .openedHex, at: now)
    }

    /// The keyboard finished a dictation by itself again.
    func clearHandedToHex() {
        guard defaults?.object(forKey: Self.handedToHexKey) != nil else { return }
        defaults?.removeObject(forKey: Self.handedToHexKey)
        defaults?.removeObject(forKey: Self.handedToHexAtKey)
    }

    var handedToHex: (reason: Reason, at: Date)? {
        guard let raw = defaults?.string(forKey: Self.handedToHexKey), let reason = Reason(rawValue: raw),
              let at = defaults?.object(forKey: Self.handedToHexAtKey) as? Double else { return nil }
        return (reason, Date(timeIntervalSince1970: at))
    }

    /// Why the keyboard can't dictate in its own process, or nil when it dictates by itself.
    /// From iOS 26, with `includeRecentHandoff` false (the keyboard's own question), only
    /// `webCapture`, `speechModel`, `languageUnavailable` or `memory`.
    /// A missing Apple speech model (`keyboardNeedsHex`) doesn't send dictation to Hex while the
    /// keyboard has its own Parakeet model for the language (`KeyboardParakeetPlan.modelChoice`:
    /// Multilingual downloaded and within the keyboard's limit, or English's): before, German
    /// with the multilingual model opened Hex on every dictation (Hex #2526).
    /// `ownSpeechModel` is read only when it matters.
    func handoffReason(
        osMajorVersion: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
        now: Date = Date(),
        hasMemoryToStart: Bool = true,
        includeRecentHandoff: Bool = true,
        ownSpeechModel: (() -> Bool)? = nil
    ) -> Reason? {
        guard osMajorVersion >= Self.firstVersion else { return .openedHex }
        if includeRecentHandoff,
           let handed = handedToHex,
           now.timeIntervalSince(handed.at) < Self.recentWindow {
            return handed.reason
        }
        if KeyboardCaptureAvailability(defaults: defaults).isUnavailable { return .webCapture }
        let languages = LanguageSettings(defaults: defaults)
        if languages.keyboardNeedsHex(now: now) {
            let defaults = defaults
            let hasOwnModel = ownSpeechModel ?? { Self.hasOwnSpeechModel(defaults: defaults) }
            if !hasOwnModel() {
                return languages.keyboardLanguageUnavailable ? .languageUnavailable : .speechModel
            }
        }
        if !hasMemoryToStart || Self.simulatesShortMemory(defaults) {
            return .memory
        }
        return nil
    }

    /// The keyboard transcribes the language with its own Parakeet model, Apple's speech model
    /// or not: the plan picks one (`KeyboardParakeetPlan.modelChoice`) and the keyboard last
    /// said that very model is loaded (`KeyboardParakeetSettings.KeyboardState.ready`). While it
    /// is still preparing, the keyboard falls back to Apple's recognition, which needs Hex.
    static func hasOwnSpeechModel(
        plan: KeyboardParakeetPlan,
        state: KeyboardParakeetSettings.KeyboardState?,
        stateIsMultilingual: Bool
    ) -> Bool {
        guard let choice = plan.modelChoice, state == .ready else { return false }
        return choice.model.isMultilingual == stateIsMultilingual
    }

    static func hasOwnSpeechModel(defaults: UserDefaults?) -> Bool {
        let settings = KeyboardParakeetSettings(defaults: defaults)
        return hasOwnSpeechModel(
            plan: KeyboardParakeetPlan.current(defaults: defaults),
            state: settings.keyboardState?.state,
            stateIsMultilingual: settings.keyboardStateIsMultilingual
        )
    }

    /// Simulator builds only: the App Group's `simulator.keyboardMemoryShort` stands in for an
    /// iPhone short of keyboard memory, which a simulator never is, for screenshots and recordings.
    static func simulatesShortMemory(_ defaults: UserDefaults?) -> Bool {
        #if targetEnvironment(simulator)
        defaults?.bool(forKey: "simulator.keyboardMemoryShort") == true
        #else
        false
        #endif
    }
}

/// Whether the keyboard's WebKit page can record at all, kept in the App Group so the next tap
/// and the next keyboard say so at once instead of failing through the capture. A verdict counts
/// only on the iOS version it was taken on: an update may lift the restriction.
nonisolated struct KeyboardCaptureAvailability {
    static let availableKey = "keyboard.webCaptureAvailable"
    static let checkedOnKey = "keyboard.webCaptureCheckedOn"

    private let defaults: UserDefaults?
    private let osVersion: String

    init(
        defaults: UserDefaults? = TellAppGroup.sharedGroupDefaults,
        osVersion: String = KeyboardCaptureAvailability.currentOSVersion
    ) {
        self.defaults = defaults
        self.osVersion = osVersion
    }

    var isUnavailable: Bool {
        defaults?.object(forKey: Self.availableKey) as? Bool == false
            && defaults?.string(forKey: Self.checkedOnKey) == osVersion
    }

    func record(available: Bool) {
        // Nothing stored means available: only the exception is written.
        guard !available else { return forget() }
        defaults?.set(false, forKey: Self.availableKey)
        defaults?.set(osVersion, forKey: Self.checkedOnKey)
    }

    func forget() {
        guard defaults?.object(forKey: Self.availableKey) != nil else { return }
        defaults?.removeObject(forKey: Self.availableKey)
        defaults?.removeObject(forKey: Self.checkedOnKey)
    }

    static var currentOSVersion: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
    }
}
