import Foundation
import Observation

/// The 3-step onboarding flow: speak, keyboard, practice. One continuous message, no style page.
enum OnboardingStep: Int, CaseIterable, Equatable, Sendable {
    case speak = 0
    case keyboard = 1
    case practice = 2

    /// Number of segments shown in the top progress indicator.
    static let progressSegmentCount = 3

    /// Stable persisted identifier for `UserDefaults` (`onboarding.page`).
    var storageValue: String {
        switch self {
        case .speak: "speak"
        case .keyboard: "keyboard"
        case .practice: "practice"
        }
    }

    /// Maps both current and legacy saved onboarding pages so returning users resume cleanly.
    /// The retired style page and the retired "incomplete" page resume at the keyboard step.
    init?(saved: String) {
        switch saved {
        case "speak", "setup", "welcome", "demo":
            self = .speak
        case "keyboard", "permissions", "allow", "word", "waiting", "preferences", "incomplete", "ready":
            self = .keyboard
        case "practice", "try":
            self = .practice
        default:
            return nil
        }
    }

    /// Active index in the 3-segment progress indicator.
    var progressIndex: Int { rawValue }
}

/// The 3 quick dictation language choices on the style screen, backed by `LanguageSettings`.
enum OnboardingLanguageChoice: String, CaseIterable, Equatable, Sendable {
    case automatic
    case german
    case english

    /// Stored BCP-47 dictation language identifier (`nil` for Automatic).
    var dictationLanguageIdentifier: String? {
        switch self {
        case .automatic: nil
        case .german: "de-DE"
        case .english: "en-US"
        }
    }

    /// Maps an existing `LanguageSettings.dictationLanguage` value into the matching menu item.
    init(dictationLanguage: String?) {
        guard let dictationLanguage, !dictationLanguage.isEmpty else {
            self = .automatic
            return
        }
        let code = Locale(identifier: dictationLanguage).language.languageCode?.identifier.lowercased()
        switch code {
        case "de": self = .german
        case "en": self = .english
        default: self = .automatic
        }
    }

    var localizationKey: String {
        switch self {
        case .automatic: OnboardingCopy.languageAutomaticKey
        case .german: OnboardingCopy.languageGermanKey
        case .english: OnboardingCopy.languageEnglishKey
        }
    }

    /// Persists the chosen language straight into `LanguageSettings`.
    func apply(to settings: LanguageSettings) {
        settings.chooseDictationLanguage(dictationLanguageIdentifier)
    }
}

/// The 3 calm writing-style options on the style screen, backed by `KeyboardBridge.style`.
enum OnboardingStyleChoice: String, CaseIterable, Equatable, Sendable {
    case polished
    case casual
    case notes

    var dictationStyle: DictationStyle {
        switch self {
        case .polished: .polished
        case .casual: .casual
        case .notes: .notes
        }
    }

    init?(style: DictationStyle) {
        switch style {
        case .polished: self = .polished
        case .casual: self = .casual
        case .notes: self = .notes
        case .verbatim: return nil
        }
    }

    var titleKey: String {
        switch self {
        case .polished: OnboardingCopy.stylePolishedTitleKey
        case .casual: OnboardingCopy.styleCasualTitleKey
        case .notes: OnboardingCopy.styleNotesTitleKey
        }
    }

    /// The user's own sentence in this style. Never a canned example: when the formatter
    /// returns nothing, the sentence stays exactly as spoken.
    func version(of sentence: String, language: String?) -> String {
        let formatted = TranscriptFormatter.format(sentence, style: dictationStyle, language: language)
        return formatted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? sentence : formatted
    }

    /// True when another style writes this sentence exactly the same, so the screen can say so
    /// instead of pretending a switch changed something.
    func soundsLikeAnother(_ sentence: String, language: String?) -> Bool {
        let mine = version(of: sentence, language: language)
        return Self.allCases.contains { $0 != self && $0.version(of: sentence, language: language) == mine }
    }

    /// Persists the chosen writing style straight into `KeyboardBridge`.
    @MainActor func apply(to bridge: KeyboardBridge) {
        bridge.style = dictationStyle
    }
}

/// Deterministic state for Screen 1 ("Sprich einfach.").
enum FirstSpeakPhase: Equatable, Sendable {
    case needsMic
    case ready
    case listening
    case transcribing
    case result(String)
    case silent
    case failed
    case micDenied
}

/// Single deterministic guidance line for the practice step ("Auf deiner Tastatur").
/// Replaces scattered UI booleans so exactly one instruction is shown at any moment.
enum PracticeGuidance: Equatable, Sendable {
    case switchWithGlobe
    case enableFullAccess
    /// Some third-party keyboard is up and silent: Tell without Full Access or another one (Gboard,
    /// SwiftKey). iOS doesn't say which, so the globe hint and „Open Settings“ show together.
    case unknownKeyboard
    case tapTellKey
    /// Words typed with the Tell keyboard: it is set up, but nothing was dictated yet. Never a hit.
    case keyboardSetUp
    /// The Tell key ran but heard nothing since the practice began.
    case nothingHeard
    case hit(String)

    /// - Parameters:
    ///   - dictated: a new keyboard insert (consumed once) arrived and the field really changed.
    ///   - heardNothing: the keyboard reported an empty dictation after the practice began.
    ///   - fullAccessTimedOut: only ever set while the Tell keyboard itself was on screen,
    ///     so the Apple keyboard never sends anyone to the Full Access guide.
    static func resolve(
        text: String,
        dictated: Bool,
        typedWithTell: Int,
        fullAccess: KeyboardFullAccess,
        keyboardShown: Bool,
        fullAccessTimedOut: Bool,
        unknownKeyboard: Bool = false,
        heardNothing: Bool = false
    ) -> Self {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if dictated, !trimmed.isEmpty { return .hit(trimmed) }
        if fullAccess == .off || (fullAccess == .unconfirmed && fullAccessTimedOut) {
            return .enableFullAccess
        }
        if fullAccess == .unconfirmed, unknownKeyboard { return .unknownKeyboard }
        if heardNothing { return .nothingHeard }
        if OnboardingPractice.typedEnough(text: text, typedWithTell: typedWithTell) { return .keyboardSetUp }
        if fullAccess == .on, keyboardShown { return .tapTellKey }
        return .switchWithGlobe
    }
}

/// Centralized localization keys and German copy reference used by onboarding and copy-gate tests.
/// Source language of `Localizable.xcstrings` is English; every key carries explicit DE + EN entries.
enum OnboardingCopy {
    static let speakHeadlineKey = "Just speak."
    static let speakSubcopyKey = "Tell uses your microphone. Your voice stays on this iPhone."
    static let trySayingLabelKey = "Try saying"
    static let suggestionSentenceKey = "“I’ll be there in five minutes.”"
    static let recognizedLocallyKey = "Recognized on your iPhone"
    static let recognizingKey = "Recognizing…"
    static let silentHintKey = "I didn’t hear anything."
    static let micDeniedTitleKey = "Microphone is off."
    static let micDeniedBodyKey = "Turn on the microphone for Tell in Settings."
    static let continueKey = "Continue"
    static let speakKey = "Speak"
    static let doneKey = "Done"
    static let speakAgainKey = "Speak again"
    static let skipKey = "Skip"
    static let keyboardHeadlineKey = "In your messages, too."
    static let laterKey = "Later"
    static let allowFullAccessKey = "Allow Full Access"
    static let fullAccessTrustKey = "Full Access connects the keyboard and the app. Your voice stays on this iPhone."
    static let keyboardsMissingBodyKey = "Can’t find Keyboards? Close Settings and open Apps › Tell again."
    static let openSettingsKey = "Open Settings"
    static let languageSectionKey = "Language"
    static let languageAutomaticKey = "Automatic"
    static let languageGermanKey = "German"
    static let languageEnglishKey = "English"
    static let stylePolishedTitleKey = "Polished"
    static let styleCasualTitleKey = "Casual"
    static let practiceHeadlineKey = "On your keyboard"
    static let practicePlaceholderKey = "Your message…"
    static let enableFullAccessKey = "Allow full access to dictate"
    static let tapTellKeyKey = "Tap “Dictate” and speak."
    static let hitHeadlineKey = "Nailed it."
    static let hitSubcopyKey = "You can do the same in Messages and Mail."
    static let wordCorrectionChipKey = "Correct and remember a word"
    static let getStartedKey = "Get started"
    static let correctionSheetTitleKey = "Remember word"
    static let correctSpellingLabelKey = "Correct spelling"
    static let correctSpellingPromptKey = "e.g. Mauritz"
    static let heardAsLabelKey = "Heard as (optional)"
    static let heardAsPromptKey = "e.g. Moritz"
    static let rememberKey = "Remember"
    static let cancelKey = "Cancel"
    static let invalidWordHintKey = "Enter a single word or name, up to 64 characters."
    static let incompleteMicRowKey = "Turn on the microphone"
    static let preparingKey = "Getting speech recognition ready"
    static let waitHintKey = "You can set up the keyboard while you wait."
    static let failedKey = "Please say that again."
    static let retryKey = "Try again"
    static let styleNotesTitleKey = "Notes"
    static let keyboardsKey = "Keyboards"
    static let allowKey = "Choose “Allow”, then return to Tell at the top left."
    static let continueToTryKey = "Continue to try"
    static let switchWithGlobeKey = "Hold the globe at the bottom left and choose Tell."
    static let setupTitleKey = "Switch to Tell"
    static let setupDoneKey = "Tell is ready"
    static let keyboardAddedKey = "Keyboard added"
    static let keyboardReadyKey = "Keyboard ready"
    static let micReadyKey = "Microphone on"
    static let setupActionKey = "Set up keyboard"
    static let missingTitleKey = "The Tell keyboard is off"
    static let missingBodyKey = "Turn it back on to dictate in other apps."
    static let modelFailureKey = "Speech recognition isn’t ready yet."
    static let checkFieldKey = "Try the Tell keyboard"

    static let guideAddKey = "Tap Keyboards. Turn on Tell, then Allow Full Access."
    static let guideAllowKey = "Tell is on. Turn on Allow Full Access."
    static let guideReadyKey = "Tell and full access are on."
    static let personalSampleKey = "I’ll bring the coffee. We can start at nine."
    static let tryOnKeyboardKey = "Try it on the keyboard"
    static let soundsSameKey = "With this sentence, both sound the same."
    static let whatTellStoresKey = "What Tell stores ›"
    static let openKeyboardsStepKey = "Open Keyboards"
    static let turnOnTellStepKey = "Turn on Tell"
    static let testHereKey = "Test the keyboard here"
    static let practiceHintKey = "Try “Shall I bring you a coffee?”"
    static let keyboardSetUpKey = "Keyboard set up. Now try the Tell key."
    static let nothingHeardKey = "Nothing heard yet. Hold the key while you speak."
    static let copyMessageKey = "Copy message"
    static let tapWordHintKey = "Tap a word to correct it."
    static let tellActiveAllowAccessKey = "Tell is active. Turn on “Allow Full Access”."
    static let openFullAccessSettingsKey = "Open Full Access in Settings"
    static let fullAccessPathKey = "Apps › Tell › Keyboards"
    static let allLocalizationKeys = [
        tellActiveAllowAccessKey,
        fullAccessPathKey,
        openFullAccessSettingsKey,
        tryOnKeyboardKey,
        soundsSameKey,
        whatTellStoresKey,
        openKeyboardsStepKey,
        turnOnTellStepKey,
        testHereKey,
        practiceHintKey,
        keyboardSetUpKey,
        nothingHeardKey,
        copyMessageKey,
        tapWordHintKey,
        personalSampleKey,
        guideReadyKey,
        guideAllowKey,
        guideAddKey,
        speakHeadlineKey,
        speakSubcopyKey,
        trySayingLabelKey,
        suggestionSentenceKey,
        recognizedLocallyKey,
        recognizingKey,
        silentHintKey,
        micDeniedTitleKey,
        micDeniedBodyKey,
        continueKey,
        speakKey,
        doneKey,
        speakAgainKey,
        skipKey,
        keyboardHeadlineKey,
        laterKey,
        allowFullAccessKey,
        fullAccessTrustKey,
        keyboardsMissingBodyKey,
        openSettingsKey,
        languageSectionKey,
        languageAutomaticKey,
        languageGermanKey,
        languageEnglishKey,
        stylePolishedTitleKey,
        styleCasualTitleKey,
        practiceHeadlineKey,
        practicePlaceholderKey,
        enableFullAccessKey,
        tapTellKeyKey,
        hitHeadlineKey,
        hitSubcopyKey,
        wordCorrectionChipKey,
        getStartedKey,
        correctionSheetTitleKey,
        correctSpellingLabelKey,
        correctSpellingPromptKey,
        heardAsLabelKey,
        heardAsPromptKey,
        rememberKey,
        cancelKey,
        invalidWordHintKey,
        incompleteMicRowKey,
        preparingKey,
        waitHintKey,
        failedKey,
        retryKey,
        styleNotesTitleKey,
        keyboardsKey,
        allowKey,
        continueToTryKey,
        switchWithGlobeKey,
        setupTitleKey,
        setupDoneKey,
        keyboardAddedKey,
        keyboardReadyKey,
        micReadyKey,
        setupActionKey,
        missingTitleKey,
        missingBodyKey,
        modelFailureKey,
        checkFieldKey,
    ]

    static let expectedGermanCopy: [String: String] = [
        tellActiveAllowAccessKey: "Tell ist aktiv. Schalte „Vollen Zugriff erlauben“ ein.",
        fullAccessPathKey: "Apps › Tell › Tastaturen",
        openFullAccessSettingsKey: "Vollzugriff in Einstellungen öffnen",
        tryOnKeyboardKey: "Auf der Tastatur ausprobieren",
        soundsSameKey: "Bei diesem Satz klingt beides gleich.",
        whatTellStoresKey: "Was Tell speichert ›",
        openKeyboardsStepKey: "Tastaturen öffnen",
        turnOnTellStepKey: "Tell einschalten",
        testHereKey: "Tastatur hier testen",
        practiceHintKey: "Sag „Soll ich Kaffee mitbringen?“",
        keyboardSetUpKey: "Tastatur eingerichtet. Probiere jetzt die Tell-Taste.",
        nothingHeardKey: "Noch nichts gehört. Halte die Taste beim Sprechen gedrückt.",
        copyMessageKey: "Nachricht kopieren",
        tapWordHintKey: "Tippe zum Korrigieren auf ein Wort.",
        personalSampleKey: "Ich bringe Kaffee mit. Wir können um neun starten.",
        guideReadyKey: "Tell und voller Zugriff sind an.",
        guideAllowKey: "Tell ist an. Schalte „Vollen Zugriff erlauben“ ein.",
        guideAddKey: "Tippe auf „Tastaturen“. Schalte „Tell“ und dann „Vollen Zugriff erlauben“ ein.",
        speakHeadlineKey: "Sprich einfach.",
        speakSubcopyKey: "Tell nutzt dein Mikrofon. Deine Stimme bleibt auf dem iPhone.",
        trySayingLabelKey: "Sag zum Beispiel",
        suggestionSentenceKey: "„Bin in fünf Minuten da.“",
        recognizedLocallyKey: "Auf deinem iPhone erkannt",
        recognizingKey: "Wird erkannt…",
        silentHintKey: "Ich habe nichts gehört.",
        micDeniedTitleKey: "Mikrofon ist deaktiviert.",
        micDeniedBodyKey: "Aktiviere das Mikrofon für Tell in den Einstellungen.",
        continueKey: "Weiter",
        speakKey: "Sprechen",
        doneKey: "Fertig",
        speakAgainKey: "Nochmal sprechen",
        skipKey: "Überspringen",
        keyboardHeadlineKey: "Auch in deinen Nachrichten.",
        laterKey: "Später",
        allowFullAccessKey: "Vollen Zugriff erlauben",
        fullAccessTrustKey: "Vollzugriff verbindet Tastatur und App. Deine Stimme bleibt auf dem iPhone.",
        keyboardsMissingBodyKey: "„Tastaturen“ fehlt? Schließe die Einstellungen und öffne Apps › Tell erneut.",
        openSettingsKey: "Einstellungen öffnen",
        languageSectionKey: "Sprache",
        languageAutomaticKey: "Automatisch",
        languageGermanKey: "Deutsch",
        languageEnglishKey: "Englisch",
        stylePolishedTitleKey: "Ausformuliert",
        styleCasualTitleKey: "Locker",
        practiceHeadlineKey: "Auf deiner Tastatur",
        practicePlaceholderKey: "Deine Nachricht …",
        enableFullAccessKey: "Voller Zugriff fürs Diktieren",
        tapTellKeyKey: "Tippe auf „Diktieren“ und sprich.",
        hitHeadlineKey: "Treffer.",
        hitSubcopyKey: "In Nachrichten und Mail geht es genauso.",
        wordCorrectionChipKey: "Wort korrigieren und merken",
        getStartedKey: "Loslegen",
        correctionSheetTitleKey: "Wort merken",
        correctSpellingLabelKey: "Richtig geschrieben",
        correctSpellingPromptKey: "z. B. Mauritz",
        heardAsLabelKey: "Gehört als (optional)",
        heardAsPromptKey: "z. B. Moritz",
        rememberKey: "Merken",
        cancelKey: "Abbrechen",
        invalidWordHintKey: "Ein Wort oder Name in einer Zeile, höchstens 64 Zeichen.",
        incompleteMicRowKey: "Mikrofon einschalten",
        preparingKey: "Spracherkennung wird vorbereitet",
        waitHintKey: "Du kannst schon die Tastatur einrichten.",
        failedKey: "Sag das bitte noch einmal.",
        retryKey: "Nochmal versuchen",
        styleNotesTitleKey: "Notizen",
        keyboardsKey: "Tastaturen",
        allowKey: "Wähle „Erlauben“ und kehre oben links zu Tell zurück.",
        continueToTryKey: "Weiter zum Ausprobieren",
        switchWithGlobeKey: "Halte unten links die Weltkugel gedrückt und wähle Tell.",
        setupTitleKey: "Zu Tell wechseln",
        setupDoneKey: "Tell ist bereit",
        keyboardAddedKey: "Tastatur hinzugefügt",
        keyboardReadyKey: "Tastatur bereit",
        micReadyKey: "Mikrofon an",
        setupActionKey: "Tastatur einrichten",
        missingTitleKey: "Die Tell-Tastatur ist aus",
        missingBodyKey: "Schalte sie wieder ein, um in anderen Apps zu diktieren.",
        modelFailureKey: "Die Spracherkennung ist noch nicht bereit.",
        checkFieldKey: "Tell-Tastatur testen",
    ]

    static let forbiddenTechnicalTerms: [String] = [
        "parakeet",
        "cohere",
        "denglisch",
        "onnx",
        "coreml",
        "webkit",
    ]
}

/// Explicit Swift 6 state machine driving the 3-step onboarding flow.
@MainActor
@Observable
final class OnboardingStateMachine {
    /// Grace window before the practice step suggests Full Access. Only counted while the
    /// Tell keyboard itself is on screen, never for the Apple keyboard.
    static let fullAccessGrace: Duration = .milliseconds(1500)
    /// A third-party keyboard under the practice field that stays silent this long is either Tell
    /// without Full Access (iOS blocks the shared group, so no report can arrive) or another one.
    static let extensionWithoutReportGrace: TimeInterval = 0.45
    /// Short, haptic pause before the keyboard step moves on by itself (confirmed Full Access
    /// or the return from Settings with Tell listed).
    static let keyboardAdvanceDelay: Duration = .milliseconds(300)
    /// Focus delay when the practice step opens so the keyboard settles smoothly.
    static let practiceFocusDelay: Duration = .milliseconds(350)

    private(set) var step: OnboardingStep
    private(set) var firstSpeak: FirstSpeakPhase
    private(set) var skippedMicrophone = false
    private(set) var skippedKeyboard = false
    /// Set by „Später“: onboarding ends and the app opens on History. No extra page.
    private(set) var leftForLater = false
    /// Set when the user opened Settings from the keyboard screen. Persisted briefly in `UserDefaults`
    /// (`OnboardingProgress.openedSettingsOnKeyboard`) so an iOS background kill during the
    /// Settings switch doesn't lose the fact that the user already visited Settings.
    private(set) var openedSettingsOnKeyboardScreen = false
    private(set) var didReturnFromSettingsOnKeyboard = false
    private(set) var keyboardReturnedWithoutAdding = false
    @ObservationIgnored private let defaults: UserDefaults

    /// The user's sentence from step 1, in the style they picked. Never discarded.
    private(set) var sentence: String?

    // Practice inputs feeding `practiceGuidance` deterministically.
    var practiceText: String
    /// The field's text when the practice began: a keyboard insert must change it to count.
    private(set) var practiceBaseline: String
    private(set) var practiceInserted: Bool
    private(set) var practiceTypedWithTell: Int = 0
    private(set) var practiceFullAccess: KeyboardFullAccess
    private(set) var practiceKeyboardShown: Bool
    private(set) var practiceFullAccessTimedOut: Bool
    /// A third-party keyboard stayed silent for `extensionWithoutReportGrace`; it may not be Tell.
    private(set) var practiceUnknownKeyboard = false
    private(set) var practiceHeardNothing = false
    /// Seconds since 1970 when the practice began; older empty dictations don't count.
    private(set) var practiceStartedAt: TimeInterval
    /// Since when a third-party keyboard sits under the field without a report from Tell.
    @ObservationIgnored private(set) var practiceSilentExtensionSince: TimeInterval?

    /// A hit needs a fresh keyboard insert and a field that really changed.
    var practiceDictated: Bool {
        practiceInserted && Self.normalized(practiceText) != Self.normalized(practiceBaseline)
    }

    var practiceGuidance: PracticeGuidance {
        PracticeGuidance.resolve(
            text: practiceText,
            dictated: practiceDictated,
            typedWithTell: practiceTypedWithTell,
            fullAccess: practiceFullAccess,
            keyboardShown: practiceKeyboardShown,
            fullAccessTimedOut: practiceFullAccessTimedOut,
            unknownKeyboard: practiceUnknownKeyboard,
            heardNothing: practiceHeardNothing
        )
    }

    init(
        initialStep: OnboardingStep = .speak,
        microphoneGranted: Bool = false,
        microphoneDenied: Bool = false,
        fullAccess: KeyboardFullAccess = .unconfirmed,
        practiceText: String = "",
        practiceDictated: Bool = false,
        practiceKeyboardShown: Bool = false,
        practiceFullAccessTimedOut: Bool = false,
        practiceStartedAt: TimeInterval = Date().timeIntervalSince1970,
        defaults: UserDefaults = .standard
    ) {
        self.step = initialStep
        if microphoneGranted {
            self.firstSpeak = .ready
        } else if microphoneDenied {
            self.firstSpeak = .micDenied
        } else {
            self.firstSpeak = .needsMic
        }
        self.sentence = OnboardingProgress.savedSentence(defaults: defaults)
        self.practiceText = practiceText
        // A fixture that starts on a hit has no earlier text to compare with.
        self.practiceBaseline = practiceDictated ? "" : practiceText
        self.practiceInserted = practiceDictated
        self.practiceFullAccess = fullAccess
        self.practiceKeyboardShown = practiceKeyboardShown
        self.practiceFullAccessTimedOut = practiceFullAccessTimedOut
        self.practiceStartedAt = practiceStartedAt
        self.defaults = defaults
        self.openedSettingsOnKeyboardScreen = OnboardingProgress.openedSettingsOnKeyboard(defaults: defaults)
    }

    private static func normalized(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Navigation

    func move(to next: OnboardingStep) {
        guard step != next else { return }
        step = next
    }

    /// „Später“ on any step: onboarding ends, nothing is left half-open.
    func later() {
        leftForLater = true
        if step == .keyboard { skippedKeyboard = true }
        clearOpenedSettingsOnKeyboardScreen()
    }

    // MARK: - Step 1 transitions

    func syncMicrophoneStatus(granted: Bool, denied: Bool) {
        if granted {
            skippedMicrophone = false
            switch firstSpeak {
            case .needsMic, .micDenied:
                firstSpeak = .ready
            default:
                break
            }
        } else if denied {
            switch firstSpeak {
            case .needsMic, .ready, .listening, .silent, .failed:
                firstSpeak = .micDenied
            default:
                break
            }
        }
    }

    /// The first dictation opens the microphone only with the speech model ready. A language
    /// change prepares the next model while the old one still counts as loaded, so
    /// `.preparingModel` blocks too.
    static func canStartFirstSpeak(modelReady: Bool, phase: DictationController.Phase) -> Bool {
        modelReady && phase != .preparingModel
    }

    /// The first step waits for the model. A failed preparation doesn't wait: „Speak“ retries it.
    static func waitsForModel(_ phase: DictationController.Phase) -> Bool {
        phase == .preparingModel || phase == .modelRequired
    }

    /// A tap that starts the first dictation: permission just granted, „Speak“ or „Try again“.
    /// Without the model it only prepares it and returns nil: the step shows the waiting view, then
    /// „Speak“, and the microphone never opens by itself. Returns the attempt otherwise.
    func startFirstSpeak(_ dictation: DictationController) -> UInt64? {
        if dictation.primaryActionPreparesModel, dictation.engine != .undecided {
            dictation.prepareModel()
        }
        let modelReady = Self.canStartFirstSpeak(modelReady: dictation.isModelReady, phase: dictation.phase)
        retryFirstSpeak(microphoneGranted: true, microphoneDenied: false, modelReady: modelReady)
        guard modelReady else { return nil }
        dictation.transcript = ""
        dictation.startRecording()
        followDictation(dictation.phase, transcript: dictation.transcript, microphoneDenied: false)
        return dictation.attemptID
    }

    func microphonePromptFinished(granted: Bool) {
        if granted {
            skippedMicrophone = false
            firstSpeak = .listening
        } else {
            firstSpeak = .micDenied
        }
    }

    func beginListening() {
        firstSpeak = .listening
    }

    func beginTranscribing() {
        firstSpeak = .transcribing
    }

    /// The one mapping from the dictation's phase to the first step. Called on every phase change
    /// and right after `startRecording()`: a start that fails like the one before leaves the phase
    /// at the same `.failed`, which no change observer ever reports.
    func followDictation(_ phase: DictationController.Phase, transcript: String, microphoneDenied: Bool) {
        switch phase {
        case .requestingPermission:
            break
        case .recording:
            if firstSpeak != .listening { beginListening() }
        case .transcribing:
            if firstSpeak != .transcribing { beginTranscribing() }
        case .ready, .modelRequired, .preparingModel, .failed:
            guard firstSpeak == .listening || firstSpeak == .transcribing else { return }
            if microphoneDenied {
                firstSpeak = .micDenied
            } else if case .failed = phase, transcript.isEmpty {
                failFirstSpeak()
            } else {
                completeFirstSpeak(transcript: transcript)
            }
        }
    }

    /// An empty result never replaces a sentence the user already said.
    func completeFirstSpeak(transcript: String?) {
        let trimmed = transcript?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            firstSpeak = .silent
        } else {
            firstSpeak = .result(trimmed)
            chooseSentence(trimmed)
        }
    }

    func retryFirstSpeak(microphoneGranted: Bool, microphoneDenied: Bool, modelReady: Bool = true) {
        if microphoneGranted {
            firstSpeak = modelReady ? .listening : .ready
        } else if microphoneDenied {
            firstSpeak = .micDenied
        } else {
            firstSpeak = .needsMic
        }
    }

    var firstSentence: String? {
        if case .result(let text) = firstSpeak { return text }
        return nil
    }

    /// The version the user sees under their sentence (style and language applied).
    func chooseSentence(_ text: String) {
        let trimmed = Self.normalized(text)
        guard !trimmed.isEmpty else { return }
        sentence = trimmed
        OnboardingProgress.saveSentence(trimmed, defaults: defaults)
    }

    func failFirstSpeak() { firstSpeak = .failed }

    /// Step 1 goes straight to the keyboard, or to the practice when the keyboard already works.
    func advanceFromSpeak(microphoneGranted: Bool, keyboardReady: Bool = false) {
        skippedMicrophone = !microphoneGranted
        if keyboardReady {
            enterPractice()
        } else {
            step = .keyboard
        }
    }

    // MARK: - Keyboard

    func markOpenedSettingsFromKeyboard() {
        openedSettingsOnKeyboardScreen = true
        didReturnFromSettingsOnKeyboard = false
        OnboardingProgress.setOpenedSettingsOnKeyboard(true, defaults: defaults)
    }

    /// Called when the app returns to foreground on the keyboard screen.
    func returnedFromSettingsOnKeyboard(keyboardAdded: Bool) {
        if openedSettingsOnKeyboardScreen {
            didReturnFromSettingsOnKeyboard = true
        }
        if keyboardAdded {
            skippedKeyboard = false
            keyboardReturnedWithoutAdding = false
        } else if openedSettingsOnKeyboardScreen {
            keyboardReturnedWithoutAdding = true
        }
    }

    /// Moves on by itself once Tell is listed and either iOS confirmed Full Access or the user
    /// just came back from Settings. iOS reports Full Access only after the keyboard opened in a
    /// real text field, which happens on the practice step, never here: waiting for `.on` kept
    /// new users waiting on the setup screen. The practice step opens its field at once
    /// and either confirms Tell or asks for the missing switch within `extensionWithoutReportGrace`.
    func canAutoAdvanceFromKeyboard(keyboardAdded: Bool, fullAccess: KeyboardFullAccess) -> Bool {
        guard keyboardAdded else { return false }
        return fullAccess == .on || didReturnFromSettingsOnKeyboard
    }

    func advanceFromKeyboardConfirmed() {
        skippedKeyboard = false
        keyboardReturnedWithoutAdding = false
        clearOpenedSettingsOnKeyboardScreen()
        enterPractice()
    }

    private func clearOpenedSettingsOnKeyboardScreen() {
        openedSettingsOnKeyboardScreen = false
        didReturnFromSettingsOnKeyboard = false
        OnboardingProgress.setOpenedSettingsOnKeyboard(false, defaults: defaults)
    }

    // MARK: - Step 3 transitions

    /// The practice field starts with the user's own sentence, ready to be continued by voice.
    private func enterPractice() {
        step = .practice
        if Self.normalized(practiceText).isEmpty, let sentence {
            practiceText = sentence
        }
        practiceBaseline = practiceText
        practiceInserted = false
        practiceTypedWithTell = 0
        practiceHeardNothing = false
        practiceStartedAt = Date().timeIntervalSince1970
    }

    func updatePracticeEnvironment(fullAccess: KeyboardFullAccess, keyboardShown: Bool) {
        practiceFullAccess = fullAccess
        practiceKeyboardShown = keyboardShown
        if fullAccess == .on {
            practiceFullAccessTimedOut = false
            practiceUnknownKeyboard = false
        }
    }

    /// The keyboard's last insert when the practice opened is old news: it never counts.
    func notePracticeBaselineResult(_ resultID: String?) {
        guard let resultID else { return }
        OnboardingProgress.consumeResult(resultID, defaults: defaults)
    }

    /// A keyboard insert counts once: an ID already consumed (here or in an earlier launch) is ignored.
    func notePracticeDictationInserted(resultID: String) {
        guard OnboardingProgress.consumeResult(resultID, defaults: defaults) else { return }
        practiceInserted = true
        practiceHeardNothing = false
    }

    /// The keyboard reported an empty dictation (`lastEmptyDictationAt`, seconds since 1970).
    func notePracticeEmptyDictation(at time: TimeInterval?) {
        guard let time, time > practiceStartedAt, !practiceDictated else { return }
        practiceHeardNothing = true
    }

    /// A timeout applies to one keyboard presentation. After a Settings trip
    /// the text field must be able to load Tell and receive a fresh report.
    func beginPracticeCheck() {
        practiceFullAccessTimedOut = false
        practiceUnknownKeyboard = false
        practiceSilentExtensionSince = nil
    }

    /// Tell's keyboard without Full Access can't write to the shared group, so `isKeyboardShown`
    /// and the Full Access report never arrive while it sits right there under the field. The
    /// field's own input mode (public `UIResponder.textInputMode`) still says a third-party keyboard
    /// is up, but not which one: after `extensionWithoutReportGrace` of silence the step offers both
    /// ways out (`.unknownKeyboard`) and never claims Tell is active.
    func notePracticeKeyboardMode(
        extensionActive: Bool,
        tellReported: Bool,
        now: TimeInterval = Date().timeIntervalSince1970
    ) {
        guard extensionActive, !tellReported, practiceFullAccess != .on, !practiceDictated else {
            practiceSilentExtensionSince = nil
            if practiceUnknownKeyboard { practiceUnknownKeyboard = false }
            return
        }
        let since = practiceSilentExtensionSince ?? now
        practiceSilentExtensionSince = since
        if now - since >= Self.extensionWithoutReportGrace, !practiceUnknownKeyboard {
            practiceUnknownKeyboard = true
        }
    }

    /// „Open Settings“ as the practice step's main button.
    var practiceShowsSettingsButton: Bool {
        practiceGuidance == .enableFullAccess || practiceGuidance == .unknownKeyboard
    }

    /// A quiet way to Settings under every practice hint while Full Access isn't confirmed.
    /// Never a dead end: only a hit or confirmed Full Access removes it, or the main button
    /// (`practiceShowsSettingsButton`) replaces it.
    var practiceShowsSettingsLink: Bool {
        guard practiceFullAccess != .on, !practiceShowsSettingsButton else { return false }
        if case .hit = practiceGuidance { return false }
        return true
    }

    /// Only the Tell keyboard on screen can time out Full Access; the Apple keyboard never does.
    func notePracticeFullAccessTimedOut(tellKeyboardShown: Bool) {
        guard practiceFullAccess != .on, tellKeyboardShown else { return }
        practiceFullAccessTimedOut = true
    }

    func handlePracticeTextChange(from old: String, to new: String, tellKeyboardShown: Bool) {
        let total = OnboardingPractice.words(in: new)
        if new.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { practiceInserted = false }
        guard total > 0 else {
            practiceTypedWithTell = 0
            return
        }
        practiceTypedWithTell = min(practiceTypedWithTell, total)
        guard new.count > old.count else { return }
        practiceHeardNothing = false
        if tellKeyboardShown {
            practiceTypedWithTell = min(total, practiceTypedWithTell + OnboardingPractice.wordsAdded(from: old, to: new))
        }
    }
}

/// Typing with the Tell keyboard proves it is set up; only a dictation it inserted is a hit.
enum OnboardingPractice {
    static let wordsToCount = 3

    /// `wordsToCount` words typed while Tell's keyboard was on screen: never words from
    /// iOS's dictation or another keyboard, and never enough for „Treffer.“
    static func typedEnough(text: String, typedWithTell: Int) -> Bool {
        min(typedWithTell, words(in: text)) >= wordsToCount
    }

    /// The words a change of the field's text added (none for a deletion).
    static func wordsAdded(from old: String, to new: String) -> Int {
        max(0, words(in: new) - words(in: old))
    }

    /// Words as the language splits them, so Chinese counts without spaces.
    static func words(in text: String) -> Int {
        var count = 0
        text.enumerateSubstrings(in: text.startIndex..., options: [.byWords, .substringNotRequired]) { _, _, _, _ in
            count += 1
        }
        return count
    }
}

/// First-run progress in the app's own UserDefaults: `"onboarding.completed"` once done
/// or skipped, and `"onboarding.page"` so a quit part-way resumes on the same step.
@MainActor
enum OnboardingProgress {
    static let completedKey = "onboarding.completed"
    static let pageKey = "onboarding.page"
    /// Short-lived the keyboard screen progress: set when Settings is opened from the keyboard screen and cleared
    /// when that screen is left, so a background kill in Settings doesn't forget it.
    static let openedSettingsOnKeyboardKey = "onboarding.openedSettingsOnKeyboard"
    /// Set only by a real dictation the Tell keyboard inserted, separate from `completedKey`
    /// (which „Später“ also sets).
    static let keyboardActivatedKey = "onboarding.keyboardActivated"
    /// The user's step-1 sentence, kept until onboarding ends so a relaunch doesn't lose it.
    static let sentenceKey = "onboarding.sentence"
    /// The last keyboard result the practice consumed, so one insert never counts twice.
    static let consumedResultKey = "onboarding.consumedResultID"

    /// The step to open at launch, decided once per process.
    static let launchStep: OnboardingStep? = decideLaunchStep(defaults: .standard)

    static func decideLaunchStep(
        defaults: UserDefaults,
        alreadySetUp: Bool? = nil
    ) -> OnboardingStep? {
        if OnboardingFixture.isSnapshot {
            return OnboardingFixture.current?.step
        }
        if defaults.bool(forKey: completedKey) {
            return nil
        }
        if let saved = defaults.string(forKey: pageKey).flatMap(OnboardingStep.init(saved:)) {
            return saved
        }
        // Someone whose keyboard and microphone already work (an earlier build) never sees it.
        let isReady: Bool
        if let alreadySetUp {
            isReady = alreadySetUp
        } else {
            let monitor = KeyboardSetupMonitor()
            isReady = monitor.keyboardReady && monitor.microphone == .granted
        }
        if isReady {
            defaults.set(true, forKey: completedKey)
            return nil
        }
        return .speak
    }

    static func save(_ step: OnboardingStep, defaults: UserDefaults = .standard) {
        guard !OnboardingFixture.isSnapshot else { return }
        defaults.set(false, forKey: completedKey)
        defaults.set(step.storageValue, forKey: pageKey)
        if step != .keyboard {
            defaults.removeObject(forKey: openedSettingsOnKeyboardKey)
        }
    }

    static func complete(defaults: UserDefaults = .standard) {
        guard !OnboardingFixture.isSnapshot else { return }
        defaults.set(true, forKey: completedKey)
        defaults.removeObject(forKey: pageKey)
        defaults.removeObject(forKey: openedSettingsOnKeyboardKey)
        defaults.removeObject(forKey: sentenceKey)
    }

    static func markKeyboardActivated(defaults: UserDefaults = .standard) {
        guard !OnboardingFixture.isSnapshot else { return }
        defaults.set(true, forKey: keyboardActivatedKey)
    }

    static func keyboardActivated(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: keyboardActivatedKey)
    }

    static func savedSentence(defaults: UserDefaults = .standard) -> String? {
        defaults.string(forKey: sentenceKey)
    }

    static func saveSentence(_ sentence: String, defaults: UserDefaults = .standard) {
        guard !OnboardingFixture.isSnapshot else { return }
        defaults.set(sentence, forKey: sentenceKey)
    }

    /// Returns true the first time an ID is seen; the same ID never counts again.
    @discardableResult
    static func consumeResult(_ resultID: String, defaults: UserDefaults = .standard) -> Bool {
        guard defaults.string(forKey: consumedResultKey) != resultID else { return false }
        defaults.set(resultID, forKey: consumedResultKey)
        return true
    }

    static func openedSettingsOnKeyboard(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: openedSettingsOnKeyboardKey)
    }

    static func setOpenedSettingsOnKeyboard(_ opened: Bool, defaults: UserDefaults = .standard) {
        guard !OnboardingFixture.isSnapshot else { return }
        if opened {
            defaults.set(true, forKey: openedSettingsOnKeyboardKey)
        } else {
            defaults.removeObject(forKey: openedSettingsOnKeyboardKey)
        }
    }
}

/// `"--snap-state onboarding-<state>"` on Simulator, plus `"onboarding-tour"` for automated
/// recordings. Kept compatible with `KeyboardSetupMonitor.refresh` and `KeyboardSpeechPreparation`.
enum OnboardingFixture: String {
    case start = "onboarding-speak-start"
    case transcribing = "onboarding-transcribing"
    case result = "onboarding-result"
    case denied = "onboarding-denied"
    case listening = "onboarding-listening"
    case personal = "onboarding-style-personal"
    case returned = "onboarding-keyboard-returned"
    case access = "onboarding-keyboard-access"
    case added = "onboarding-keyboard-added"
    case speak = "onboarding-speak"
    case setup = "onboarding-setup"
    case demo = "onboarding-demo"
    case keyboard = "onboarding-keyboard"
    case permissions = "onboarding-permissions"
    case permissionsDone = "onboarding-permissions-done"
    case preferences = "onboarding-preferences"
    case word = "onboarding-word"
    case wordSaved = "onboarding-word-saved"
    case waiting = "onboarding-waiting"
    case failed = "onboarding-failed"
    case tryKeyboard = "onboarding-try"
    case tryDone = "onboarding-try-done"
    case tryEmpty = "onboarding-try-empty"
    case tryOff = "onboarding-try-off"
    case incomplete = "onboarding-incomplete"
    case ready = "onboarding-ready"
    case tour = "onboarding-tour"

    static let isSnapshot = ProcessInfo.processInfo.arguments.contains("--snap-state")

    /// Pages move on by themselves once a step is done, except in still snapshots.
    static var autoAdvances: Bool { !isSnapshot }

    static let current: OnboardingFixture? = {
        let args = ProcessInfo.processInfo.arguments
        guard let idx = args.firstIndex(of: "--snap-state"), idx + 1 < args.count else { return nil }
        return OnboardingFixture(rawValue: args[idx + 1])
    }()

    var showsHit: Bool {
        switch self {
        case .word, .wordSaved, .ready, .tryDone: true
        default: false
        }
    }

    var step: OnboardingStep {
        switch self {
        case .speak, .start, .transcribing, .setup, .demo, .tour, .result, .denied, .listening, .waiting, .failed,
             .preferences, .personal: .speak
        case .keyboard, .permissions, .permissionsDone, .returned, .added, .access, .incomplete: .keyboard
        case .ready, .word, .wordSaved, .tryKeyboard, .tryDone, .tryEmpty, .tryOff: .practice
        }
    }

    /// Tour timeline constants kept compatible with `KeyboardSetupMonitor`.
    enum Tour {
        static let leadIn = 2.0
        static let keyboardAdded = 8.0
        static let microphoneAllowed = 3.5
        static let toPreferences = 4.5
        static let toPractice = 10.2
        static let fullAccess = 10.0
        static let text = 11.5
        static let done = 14.0

        @MainActor static var start: Date?

        @MainActor static var elapsed: TimeInterval {
            start.map { Date().timeIntervalSince($0) } ?? 0
        }
    }
}
