import AppKit
import CoreGraphics
import Foundation
import TellCore

/// Reine Logik des Onboardings (ohne Fenster, im Selftest geprüft): Schritte, Auto-Weiter, Modell-Vorbereitung,
/// AirPods-Schutz und Tastenwahl mit App-Shot-Kopplung. Die Tell CLI liegt in den Einstellungen.

/// Die vier Schritte, jeder eine klare Handlung.
enum OnboardingStep: Int, CaseIterable, Comparable, Sendable {
    case welcome, permissions, key, done

    static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
    var next: OnboardingStep? { OnboardingStep(rawValue: rawValue + 1) }
    var previous: OnboardingStep? { OnboardingStep(rawValue: rawValue - 1) }

    /// Wo das Onboarding beim Öffnen beginnt: beim ersten fehlenden Pflicht-Recht, sonst beim offenen Schritt des letzten
    /// Laufs (`resume`), sonst vorn. Schritt 2 ist mit erteilter Freigabe erledigt.
    static func start(mic: Bool, accessibility: Bool, resume: OnboardingStep? = nil) -> OnboardingStep {
        if !mic { return .welcome }
        if !accessibility { return .permissions }
        return resume == .permissions ? .key : resume ?? .welcome
    }

    /// Öffnet der App-Start das Onboarding? Ein offener Schritt heißt: Tell endete, bevor das Fenster geschlossen wurde.
    static func opensAtLaunch(shown: Bool, allGranted: Bool, hotkeyActive: Bool, openStep: OnboardingStep?) -> Bool {
        !shown || !allGranted || !hotkeyActive || openStep != nil
    }
}

/// Zustandsmaschine für Schritt 2: wird Bedienungshilfen erlaubt, während der Schritt sichtbar ist, hakt er ab und
/// gleitet nach `confirmDelay` weiter. War das Recht schon beim Ankommen da, bleibt der Schritt stehen (kein Sprung).
struct OnboardingFlow: Equatable, Sendable {
    /// Freigaben werden geprüft, solange das Fenster sichtbar ist
    static let pollInterval: TimeInterval = 0.4
    /// Haken bleibt kurz stehen, dann geht es weiter
    static let confirmDelay: TimeInterval = 0.6

    private(set) var step: OnboardingStep
    /// Zeitpunkt, ab dem der Haken steht (nil = keine Bestätigung läuft)
    private(set) var confirmingSince: TimeInterval?
    /// letzter gesehener Stand von Bedienungshilfen (nil = in diesem Schritt noch nichts gesehen)
    private var lastAccessibility: Bool?

    init(step: OnboardingStep = .welcome) { self.step = step }

    var isConfirming: Bool { confirmingSince != nil }

    mutating func go(to s: OnboardingStep) {
        step = s
        confirmingSince = nil
        lastAccessibility = nil
    }

    /// Neuer Stand der Freigabe (alle `pollInterval`). true = die Bestätigung hat gerade begonnen.
    @discardableResult
    mutating func observe(accessibility: Bool, now: TimeInterval) -> Bool {
        defer { lastAccessibility = accessibility }
        guard step == .permissions else { return false }
        if !accessibility { confirmingSince = nil; return false }
        guard lastAccessibility == false, confirmingSince == nil else { return false }
        confirmingSince = now
        return true
    }

    /// Takt nach der Bestätigung. true = automatisch zum nächsten Schritt gewechselt.
    @discardableResult
    mutating func tick(now: TimeInterval) -> Bool {
        guard step == .permissions, let since = confirmingSince, now - since >= Self.confirmDelay else { return false }
        go(to: .key)
        lastAccessibility = true
        return true
    }
}

/// Bereitschaft des Sprachmodells im Fuß: das Laden startet beim Öffnen, der Nutzer geht derweil durch die Schritte.
/// Auf einem frischen M1 Pro dauert die erste Vorbereitung für die Neural Engine gemessen rund 38 s, danach 0,27 s.
enum OnboardingWarmup: Equatable, Sendable {
    case downloading(Double)
    case preparing(Double)
    case ready
    case waiting

    /// gemessene Dauer der ersten Vorbereitung auf einem frischen M1 Pro (s)
    static let firstCompileSeconds: Double = 38

    static func phase(ready: Bool, loading: Bool, download: Double?, elapsed: TimeInterval) -> OnboardingWarmup {
        if ready { return .ready }
        if let download { return .downloading(min(1, max(0, download))) }
        if loading { return .preparing(estimate(elapsed: elapsed)) }
        return .waiting
    }

    /// Geschätzter Fortschritt der Vorbereitung: steigt ruhig, erreicht ~0,9 nach 38 s und nie ganz 1 (der Sprung
    /// auf voll kommt erst, wenn das Modell wirklich bereit ist).
    static func estimate(elapsed: TimeInterval) -> Double {
        let t = max(0, elapsed)
        return 0.95 * (1 - exp(-t / (firstCompileSeconds / 3)))
    }

    var label: String {
        switch self {
        case .downloading(let p): return "Sprachmodell lädt, \(Int((p * 100).rounded())) %"
        case .preparing: return "Sprachmodell wird vorbereitet"
        case .ready: return "Sprachmodell bereit"
        case .waiting: return "Sprachmodell startet gleich"
        }
    }

    var progress: Double? {
        switch self {
        case .downloading(let p), .preparing(let p): return p
        case .ready, .waiting: return nil
        }
    }
}

/// Nach einem Ladefehler genau ein geplanter neuer Versuch: der erste nach 60 s, danach alle 5 Minuten. Ist ein Modell
/// bereit, entfällt er sofort. `sleep` ist die Uhr (Tests setzen eine eigene ein).
@MainActor
final class ModelRetry {
    static let firstDelay: Duration = .seconds(60)
    static let laterDelay: Duration = .seconds(300)

    private let sleep: @Sendable (Duration) async throws -> Void
    private let onPlanned: (Bool) -> Void
    private var failures = 0
    private var planned: Task<Void, Never>? { didSet { onPlanned(planned != nil) } }

    init(sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
         onPlanned: @escaping (Bool) -> Void = { _ in }) {
        self.sleep = sleep
        self.onPlanned = onPlanned
    }

    /// Ersetzt einen schon geplanten Versuch, es wartet also nie mehr als einer.
    func failed(retry: @escaping @MainActor () async -> Void) {
        planned?.cancel()
        let delay = failures == 0 ? Self.firstDelay : Self.laterDelay
        failures += 1
        planned = Task { [weak self, sleep] in
            do { try await sleep(delay) } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.planned = nil   // läuft jetzt: ein neuer Fehlschlag plant den nächsten, ohne diesen abzubrechen
            await retry()
        }
    }

    func ready() {
        failures = 0
        guard let planned else { return }
        planned.cancel()
        self.planned = nil
    }
}

/// Knöpfe im Fuß von Schritt 1
struct WelcomeActions: Equatable, Sendable {
    enum Action: Equatable, Sendable { case allowMic, start, stop, discard, skip, next, finish }

    var primary: Action
    var secondary: Action?
    /// Darf Schritt 1 gerade eine neue Probe anbieten?
    var offersTrial = false
}

/// Solange das Modell lädt, geht es mit „Weiter“ voran und keine Probe beginnt. Wartet eine Probe auf das Modell oder ist
/// sie gescheitert, bleibt neben „Verwerfen“ auch „Überspringen“.
func welcomeActions(phase: FirstSentence.Phase, ready: Bool, mic: Bool) -> WelcomeActions {
    switch phase {
    case .listening: return WelcomeActions(primary: .stop, secondary: .discard)
    case .waiting, .failed: return WelcomeActions(primary: .discard, secondary: .skip)
    case .recognizing: return WelcomeActions(primary: .discard)
    case .idle, .silent, .unavailable, .result: break
    }
    if phase.hasResult { return WelcomeActions(primary: mic ? .finish : .allowMic, secondary: .discard, offersTrial: mic && ready) }
    guard mic else { return WelcomeActions(primary: .allowMic) }
    guard ready else { return WelcomeActions(primary: .next) }
    return phase == .idle ? WelcomeActions(primary: .start, secondary: .skip, offersTrial: true)
        : WelcomeActions(primary: .next, offersTrial: true)
}

/// AirPods-Schutz im Onboarding: zeigt nur an, was der gemeinsame Schutz (`Settings.avoidBluetoothMic`, Standard an,
/// `AudioDevices.resolve`) ohnehin tut. Dieselbe Logik wie Audio-Einstellungen und `tell mic`, nichts wird fest gewählt.
enum AirPodsGuard {
    /// Rein: welches Bluetooth-Headset Tell gerade meidet (nil = Schutz greift nicht oder ist aus).
    static func avoided(preferredUID: String?, systemDefault: AudioDevices.Device?, devices: [AudioDevices.Device],
                        enabled: Bool) -> AudioDevices.Device? {
        AudioDevices.resolve(preferredUID: preferredUID, devices: devices, systemDefault: systemDefault,
                             avoidBluetooth: enabled).avoidedBluetooth
    }

    /// „AirPods“ nur, wenn es wirklich welche sind
    static func headsetName(_ device: AudioDevices.Device?) -> String {
        (device?.name.localizedCaseInsensitiveContains("AirPods") ?? false) ? "AirPods" : "Kopfhörer"
    }

    static func notice(headset: String) -> String {
        "\(headset) erkannt: Tell nimmt das eingebaute Mikrofon, damit Musik und Videos nicht stocken."
    }
}

/// Tastenwahl in Schritt 3: rechte Option (Standard), die Taste links neben der 1, oder eine Maustaste.
enum OnboardingKey: String, CaseIterable, Identifiable, Sendable {
    case rightOption, caret, mouse
    var id: String { rawValue }

    /// Taste links neben der 1. ISO meldet 10 („^“), ANSI 50 („`“). Auf ISO ist 50 die Taste „<“ neben Shift, auf ANSI gibt
    /// es 10 nicht: Deshalb entscheidet die Bauform der Tastatur, nie beide Codes zugleich.
    static func caretKeyCode(ansi: Bool = Trigger.keyboardIsANSI) -> Int { ansi ? 50 : 10 }
    static let defaultMouseButton = 4

    static func of(_ t: Trigger, ansi: Bool = Trigger.keyboardIsANSI) -> OnboardingKey? {
        let caret = caretKeyCode(ansi: ansi)
        switch t {
        case .modifierOnly(61): return .rightOption
        case .key(caret, 0): return .caret
        case .mouse(_, 0): return .mouse
        default: return nil
        }
    }

    func trigger(mouseButton: Int = OnboardingKey.defaultMouseButton, ansi: Bool = Trigger.keyboardIsANSI) -> Trigger {
        switch self {
        case .rightOption: return .rightOption
        case .caret: return .key(keyCode: Self.caretKeyCode(ansi: ansi), modifiers: 0)
        case .mouse: return .mouse(button: mouseButton, modifiers: 0)
        }
    }

    /// Großes Zeichen auf der Taste
    func glyph(caretChar: String? = nil, ansi: Bool = Trigger.keyboardIsANSI) -> String {
        switch self {
        case .rightOption: return "⌥"
        case .caret: return caretChar ?? (ansi ? "`" : "^")
        case .mouse: return ""
        }
    }

    func label(mouseButton: Int?) -> String {
        switch self {
        case .rightOption: return "Rechte Option"
        case .caret: return "Links neben 1"
        case .mouse: return mouseButton.map { "Maustaste \($0)" } ?? "Maustaste"
        }
    }

    /// App-Shot automatisch auf ⌘ + gewählte Taste: dieselbe Ableitung wie in den Einstellungen
    /// (`TriggerConfig.derivedAppShot`). Die rechte Option lässt sich nicht mit ⌘ koppeln, dort bleibt der Standard.
    static func appShotTrigger(for primary: Trigger) -> Trigger { TriggerConfig.derivedAppShot(for: primary) }

    /// Neue Belegung: Diktieren auf die Taste (mit ihrem Standard-Verhalten), App-Shot gekoppelt. nil = belegt.
    static func apply(_ t: Trigger, to config: TriggerConfig) -> TriggerConfig? {
        var c = config
        if c.secondary?.trigger == t { c.secondary = nil }
        guard c.collision(t, for: .primary) == nil || c.t3Quick?.trigger == t else { return nil }
        c.primary = DictationBinding(trigger: t, mode: t.defaultMode)
        let shot = appShotTrigger(for: t)
        if c.collision(shot, for: .t3Quick) == nil {
            c.t3Quick = DictationBinding(trigger: shot, mode: c.t3Quick?.mode ?? TriggerConfig.defaultT3Quick.mode)
        } else if c.t3Quick?.trigger == t {
            c.t3Quick = TriggerConfig.defaultT3Quick
        }
        return c
    }

    /// Kurzform einer Taste für Keycaps
    static func capTitle(_ t: Trigger) -> String {
        switch t {
        case .modifierOnly(61): return "Rechte ⌥"
        case .modifierOnly(let k): return Trigger.modifierKeys[k]?.name ?? t.title
        case .key(let k, let m): return Trigger.modString(m) + (Trigger.layoutCharacter(k)?.uppercased() ?? Trigger.keyName(k))
        case .mouse(let b, let m):
            let mod = Trigger.modString(m)
            return mod.isEmpty ? "Maustaste \(b)" : "\(mod) Maustaste \(b)"
        }
    }

    /// „⌘ + Maustaste 4“: App-Shot als lesbare Kombination
    static func appShotTitle(_ t: Trigger) -> String {
        switch t {
        case .key(let k, let m) where m != 0:
            return "⌘ + " + (Trigger.layoutCharacter(k)?.uppercased() ?? Trigger.keyName(k))
        case .mouse(let b, let m) where m != 0: return "⌘ + Maustaste \(b)"
        default: return t.title
        }
    }
}

/// „Mauritz-Moment“ in Schritt 3: ein Name oder Fachwort, das jede App falsch schreibt, landet direkt im echten
/// Glossar (`LocalGlossaryStore`, dieselbe Datei wie Wörter im Hauptfenster und `tell words`). Ganz optional.
enum OnboardingWord {
    enum Outcome: Equatable, Sendable {
        /// neu gemerkt
        case saved(String)
        /// stand schon im Glossar (für den Nutzer genauso „gemerkt“)
        case known(String)
        /// leer, zu lang oder Grenze erreicht
        case invalid

        var term: String? {
            switch self {
            case .saved(let t), .known(let t): return t
            case .invalid: return nil
            }
        }
    }

    /// Begriff (Schreibweise) und optional „gehört als“ speichern. Gleicht „gehört als“ dem Begriff (nur Groß/Klein),
    /// reicht der Begriff allein; sonst wird ein Alias gesetzt, der den Begriff mit anlegt.
    static func save(term: String, heard: String, in store: LocalGlossaryStore) -> Outcome {
        let t = term.trimmingCharacters(in: .whitespacesAndNewlines)
        let h = heard.trimmingCharacters(in: .whitespacesAndNewlines)
        guard LocalGlossaryStore.validTerm(t) else { return .invalid }
        let before = store.load()
        if h.isEmpty || LocalGlossaryStore.heardKey(h) == LocalGlossaryStore.heardKey(t) {
            if before.terms.contains(t) { return .known(t) }
            return store.addTerm(t) ? .saved(t) : .invalid
        }
        if before.aliases[LocalGlossaryStore.heardKey(h)] == t, before.terms.contains(t) { return .known(t) }
        return store.setAlias(heard: h, fixed: t) ? .saved(t) : .invalid
    }

    /// Wirkt wie ein Vorname (je Teil groß, Rest klein, z. B. Mauritz, Müller-Lüdenscheidt): dann „ich bin …“.
    /// GraphQL, SAP oder iPhone bekommen einen neutralen Satz.
    static func looksLikeName(_ w: String) -> Bool {
        guard !w.isEmpty, !w.contains(where: \.isWhitespace) else { return false }
        return w.split(separator: "-", omittingEmptySubsequences: false).allSatisfy { part in
            guard let first = part.first, first.isUppercase, part.count >= 2 else { return false }
            return part.dropFirst().allSatisfy { $0.isLetter && $0.isLowercase }
        }
    }
}

/// Nur das Ergebnis dieser Aufnahme im eigenen Probefeld bestätigen. Der Zeitpunkt des letzten
/// Diktats in einer beliebigen App und manuelle Eingaben sind kein Beleg.
struct OnboardingTestField {
    var text = "" { didSet { ms = nil } }
    private(set) var ms: Int?
    private var start: (id: Int, text: String)?

    mutating func begin(_ id: Int) {
        ms = nil
        start = (id, text)
    }

    mutating func confirm(_ id: Int, inserted: String, latency: Int) {
        guard let start, start.id == id else { return }
        self.start = nil
        guard !inserted.isEmpty, text == start.text + inserted else { return }
        ms = latency
    }
}

/// Alle Sätze des Onboardings an einer Stelle (Selftest: 0 Gedankenstriche, 0 Textwände).
enum OnboardingCopy {
    static let welcomeTitle = "Sprich einfach."
    static let welcomeSubtitle = "Diktiere direkt am Cursor. Deine Stimme bleibt auf deinem Mac."
    static let micTitle = "Mikrofon"
    static let micBefore = "Für deinen ersten Satz."
    static let micHint = "Sag diesen Satz oder deinen eigenen."
    static let sampleSpoken = "Ich bringe ähm die Unterlagen morgen mit."
    static let sampleLabel = "Aus deinem Satz wird Text."
    static let trialStart = "Probe starten"
    static let trialSkip = "Überspringen"
    static let trialContinue = "Für andere Apps einrichten"
    static let trialStop = "Probe beenden"
    static let trialAgain = "Neue Probe starten"
    static let trialListening = "Sprich jetzt."
    static let trialLocal = "Ohne Verlauf. Beim Fensterwechsel endet die Probe."
    static let trialQueued = "Dein Satz wartet auf das Sprachmodell. Bleib in diesem Fenster."
    static let trialOffline = "Das Sprachmodell fehlt. Lade es erneut oder verwirf deine Probe."
    static let trialWorking = "Tell schreibt deinen Satz."
    static let trialResult = "Dein Probesatz"
    static let trialDiscard = "Verwerfen"
    static let trialRetry = "Erneut versuchen"
    static let trialSilent = "Ich habe keine Sprache erkannt."
    static let trialNoMic = "Das Mikrofon ist gerade nicht verfügbar."
    static let trialFailed = "Erkennung fehlgeschlagen. Dein Satz ist noch im Speicher."
    static let trialDone = "Nur bis zum Fensterwechsel."
    static let micAllow = "Mikrofon erlauben"
    static let micChange = "Ändern"

    static let permissionsTitle = "Eine Freigabe"
    static let permissionsSubtitle = "Damit Tell deine Taste hört und direkt am Cursor schreibt."
    static let accessibilityTitle = "Bedienungshilfen"
    static let accessibilityAllow = "Bedienungshilfen erlauben"
    static let accessibilityGranted = "Bedienungshilfen erlaubt"
    static let appName = "Tell"
    static let notListed = "Tell nicht in der Liste?"
    static let notListedDetail = "Zieh Tell direkt in die Bedienungshilfen."
    static let dragBadge = "Tell hier greifen und rüberziehen"
    static let diskImageWarning = "Zieh Tell zuerst in Programme, damit macOS die Freigabe dauerhaft merkt."
    static let recheck = "Erneut prüfen"
    static let revealInFinder = "Tell im Finder zeigen"
    static let openSettings = "Einstellungen öffnen"
    static let granted = "Erlaubt"

    static let keyTitle = "Deine Taste"
    static let keySubtitle = "Halte sie gedrückt und sprich. Beim Loslassen steht der Text da."
    static let keyMouseWaiting = "Drück jetzt die Maustaste, die du nehmen willst."
    static let keyPressNow = "Drück sie jetzt"
    static let cursorHint = "Tell schreibt immer dort, wo dein Cursor steht."
    static let systemDefault = "Systemstandard"
    static let tryPrompt = "Probier es gleich hier aus."
    static let tryPlaceholder = "Hier landet dein Satz"
    /// Probefeld nach dem „Mauritz-Moment“: der gemerkte Begriff im Beispielsatz
    static func tryPlaceholder(word: String?) -> String {
        guard let w = word?.trimmingCharacters(in: .whitespacesAndNewlines), !w.isEmpty else { return tryPlaceholder }
        return OnboardingWord.looksLikeName(w) ? "Sag etwa: Hallo, ich bin \(w)" : "Sag einen Satz mit \(w)"
    }
    static let wordTitle = "Wie heißt du, oder welches Wort schreibt jede App falsch?"
    static let wordPlaceholder = "etwa Mauritz oder Firmenname"
    static let heardPlaceholder = "gehört als"
    static let wordSave = "Merken"
    static let wordSaved = "Gemerkt. Sag es gleich im Probefeld, weitere Begriffe pflegst du jederzeit unter Wörter."
    static let wordFailed = "Ließ sich nicht merken. Unter Wörter klappt es jederzeit."
    static let restartTitle = "Einmal kurz neu starten"
    static let restartDetail = "Starte Tell neu, damit macOS deine Taste freischaltet."

    static let notReadyTitle = "Noch nicht bereit"
    static let grantMissing = "Gehe zurück und prüfe die Freigaben."
    static let retryLoad = "Modell neu laden"
    static let modelMissing = "Lade das Sprachmodell erneut, um zu diktieren."
    static let modelRetrying = "Keine Verbindung? Tell versucht es gleich erneut."
    static let close = "Schließen"
    static let doneTitle = "Alles bereit"
    static let doneSubtitle = "Tell wartet leise oben in der Menüleiste auf deine Taste."
    /// Zusammenfassung in einer Zeile: Taste oben, Mikrofon darunter
    static func micLine(_ name: String) -> String { "Mikrofon: \(name)" }
    static let featuresTitle = "Was Tell alles kann"
    /// Vier Zeilen im Abschluss: Symbol, Titel, eine kurze Zeile
    static let features: [(symbol: String, title: String, detail: String)] = [
        ("waveform", "Überall diktieren", "Taste halten, lokal & privat"),
        ("character.book.closed", "Wörter & Snippets", "Namen, Fachbegriffe & Textbausteine"),
        ("person.2.wave.2", "Meetings & Videos", "Gespräche mitschreiben, Bildschirm aufnehmen"),
        ("arrow.triangle.2.circlepath", "Geräte-Sync", "Ende-zu-Ende per QR-Code\nmit iPhone, Windows & Linux"),
    ]
    static let syncSetup = "Sync einrichten"
    static let finish = "Los geht’s"
    static let next = "Weiter"
    static let back = "Zurück"
    static let later = "Später"
    static let relaunch = "Tell neu starten"

    /// „Rechte ⌥ halten“ oder „Maustaste 4 klicken oder halten“
    static func keyUsage(_ t: Trigger) -> String {
        OnboardingKey.capTitle(t) + (t.defaultMode == .hold ? " halten" : " klicken oder halten")
    }
    static let keyHoldHint = "Halten zum Sprechen, zweimal tippen für längere Texte."
    /// Zeile unter den Tasten: bei rechter ⌥ die Bedienung (kein ⌘ + Maustaste 3 für Trackpad-Nutzer), sonst die
    /// Bildschirmfoto-Taste (⌘ + gewählte Taste)
    static func keyHint(primary: Trigger, shot: Trigger) -> String {
        guard !primary.isModifierOnly else { return keyHoldHint }
        return "Mit \(OnboardingKey.appShotTitle(shot)) hängst du beim Sprechen ein Bildschirmfoto an."
    }
    static func waiting(granted: Bool, hotkey: Bool) -> String {
        if !granted { return "Erst die Freigaben, dann geht es los." }
        if !hotkey { return "Gleich bereit. Deine Taste wird aktiviert." }
        return "Gleich bereit. Das Sprachmodell wird vorbereitet."
    }
    static func confirmation(ms: Int?) -> String {
        guard let ms, ms > 0 else { return "Geschrieben, auf deinem Mac" }
        return "In \(ms) ms geschrieben, auf deinem Mac"
    }

    /// Jeder sichtbare Satz (für den Selftest)
    static var all: [String] {
        [welcomeTitle, welcomeSubtitle, micTitle, micBefore, micHint, micAllow, micChange, permissionsTitle, permissionsSubtitle,
         accessibilityTitle, accessibilityAllow, accessibilityGranted, notListed, notListedDetail, dragBadge, diskImageWarning, recheck, revealInFinder, openSettings, granted,
         sampleSpoken, sampleLabel, trialSkip, trialContinue, trialStart, trialStop, trialAgain, trialListening, trialLocal, trialQueued, trialWorking,
         trialOffline, notReadyTitle, grantMissing, retryLoad, modelMissing, modelRetrying, close,
         trialResult, trialDiscard, trialRetry, trialSilent, trialNoMic, trialFailed, trialDone,
         keyTitle, keySubtitle, keyMouseWaiting, keyPressNow, cursorHint, systemDefault, tryPrompt, tryPlaceholder, restartTitle, restartDetail, doneTitle, doneSubtitle,
         finish, next, back, later, relaunch, keyHoldHint,
         wordTitle, wordPlaceholder, heardPlaceholder, wordSave, wordSaved, wordFailed,
         tryPlaceholder(word: "Mauritz"), tryPlaceholder(word: "Fachbegriff"), micLine("MacBook Pro-Mikrofon"), featuresTitle, syncSetup,
         AirPodsGuard.notice(headset: "AirPods"), keyHint(primary: .rightOption, shot: TriggerConfig.defaultT3Quick.trigger),
         keyHint(primary: OnboardingKey.caret.trigger(), shot: OnboardingKey.appShotTrigger(for: OnboardingKey.caret.trigger())),
         keyHint(primary: .mouse(button: 4, modifiers: 0), shot: .mouse(button: 4, modifiers: CGEventFlags.maskCommand.rawValue)),
         waiting(granted: false, hotkey: false), waiting(granted: true, hotkey: false), waiting(granted: true, hotkey: true),
         confirmation(ms: 142)]
            + features.flatMap { [$0.title, $0.detail] }
            + OnboardingWarmup.allLabels
    }

    /// Textwand-Grenze: höchstens 16 Wörter je Satzgruppe, höchstens 2 Sätze
    static func isWall(_ s: String) -> Bool {
        let words = s.split(whereSeparator: \.isWhitespace).count
        let sentences = s.split(whereSeparator: { ".!?".contains($0) }).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.count
        return words > 16 || sentences > 2
    }

    static func hasDash(_ s: String) -> Bool { s.contains("—") || s.contains("–") || s.contains(" - ") || s.contains("--") }
}

extension OnboardingWarmup {
    static var allLabels: [String] {
        [OnboardingWarmup.downloading(0.42), .preparing(0.5), .ready, .waiting].map(\.label)
    }
}
