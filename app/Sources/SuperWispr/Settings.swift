import Foundation
import SwiftUI
import TellCore
import TellMCP

/// Bereich für das App-Shot-Bildschirmfoto: nur aktives Fenster (wie Codex App-Shots) oder ganzer aktiver Monitor.
enum T3ShotScope: String, CaseIterable, Identifiable, Sendable {
    case window, display
    var id: String { rawValue }
    var title: String {
        switch self {
        case .window: return "Aktives Fenster"
        case .display: return "Aktiver Bildschirm"
        }
    }
}

/// Wohin ein App-Shot (⌘ + Maustaste 3) geht.
enum T3DeliveryMode: String, CaseIterable, Identifiable, Sendable {
    case clipboard, composer, directSend
    var id: String { rawValue }
    var title: String {
        switch self {
        case .clipboard: return "In Zwischenablage (⌘V)"
        case .composer: return "In T3-Composer öffnen"
        case .directSend: return "Direkt an T3 senden"
        }
    }
}

/// Wer poliert den erkannten Text. Immer der `LocalPolisher` in der App (Stufe 0 deterministisch in Swift, Stufe 1
/// Apple Intelligence mit `ContentGuard`). Ein gespeichertes „daemon“ (Tell ≤ 5.0) wird beim Laden zu `.auto`.
enum PolishEngine: String, CaseIterable, Codable, Sendable, Identifiable {
    case auto, fastOnly, appleIntelligence
    var id: String { rawValue }
    var title: String {
        switch self {
        case .auto: return "Automatisch"
        case .fastOnly: return "Nur schnell"
        case .appleIntelligence: return "Apple Intelligence"
        }
    }

    /// Eine Zeile unter der Auswahl: was diese Wahl mit dem Text macht
    var helper: String {
        switch self {
        case .auto: return "Entfernt Füllwörter und schreibt deine Wörter richtig, ohne Wartezeit."
        case .fastOnly: return "Wie Automatisch, nur nie mit Apple Intelligence."
        case .appleIntelligence: return "Glättet jedes Diktat auf diesem Mac, ohne zu kürzen."
        }
    }
}

@MainActor
final class Settings: ObservableObject {
    static let shared = Settings()
    /// Passwort-Manager: dort nie Verlauf, Aufnahme, Lernen oder Bildschirmkontext. Fest, siehe `isExcluded`.
    static let defaultExcludedApps = MCPAccessSettings.passwordApps

    private let d: UserDefaults
    private var isReloading = false

    /// Diktieren (Haupt- + Zweitauslöser), Senden, Shift/Enter-Senden
    @Published var triggers: TriggerConfig { didSet { if !isReloading { triggers.save(d) } } }
    @Published var pasteEnabled: Bool { didSet { if !isReloading { d.set(pasteEnabled, forKey: "pasteEnabled") } } }
    @Published var keepInClipboard: Bool { didSet { if !isReloading { d.set(keepInClipboard, forKey: "keepInClipboard") } } }
    @Published var restoreDelayMs: Int { didSet { if !isReloading { d.set(restoreDelayMs, forKey: "restoreDelayMs") } } }
    @Published var contextEnabled: Bool { didSet { if !isReloading { d.set(contextEnabled, forKey: "contextEnabled") } } }
    @Published var autoLearn: Bool { didSet { if !isReloading { d.set(autoLearn, forKey: "autoLearn") } } }
    /// „Energie & Dehnung“: gehaltene Ausrufe aus der Stimme übernehmen („Let's gooo!“), nie im Terminal/Code
    @Published var expressiveVoice: Bool { didSet { if !isReloading { d.set(expressiveVoice, forKey: "expressiveVoice") } } }
    /// Vokabel-Boosting auf der Neural Engine (Glossar + Begriffe am Cursor). Aus, bis echte Stimme gemessen ist.
    /// Mikrofon warm halten, damit die erste Silbe nie fehlt (Bluetooth nie)
    @Published var preRoll: AudioCapture.PreRoll { didSet { if !isReloading { d.set(preRoll.rawValue, forKey: "preRoll") } } }
    @Published var vocabularyBoost: Bool { didSet { if !isReloading { d.set(vocabularyBoost, forKey: "vocabularyBoost") } } }
    /// Erkennung: Parakeet oder Cohere 2.0 Nano. Nie gewählt: Cohere, sobald ein Cohere-Modell auf der Platte liegt.
    private(set) var asrChoiceID = UUID()
    @Published var asrEngine: ASREngine {
        didSet {
            asrChoiceID = UUID()
            if !isReloading { d.set(asrEngine.rawValue, forKey: ASREngine.defaultsKey) }
        }
    }
    /// Nur Cohere: bereinigt (Standard) oder wörtlich
    @Published var cohereMode: CohereTranscriptMode { didSet { if !isReloading { d.set(cohereMode.rawValue, forKey: CohereTranscriptMode.defaultsKey) } } }
    /// Diktiersprachen: automatisch (Standard), eine feste oder mehrere
    @Published var languages: LanguageSelection { didSet { if !isReloading { d.set(languages.stored, forKey: CohereLanguage.defaultsKey) } } }
    /// Gewähltes Mikrofon als stabile CoreAudio-UID ("" = Systemstandard) + Name für „nicht angeschlossen“
    @Published var inputDeviceUID: String { didSet { if !isReloading { d.set(inputDeviceUID, forKey: AudioDevices.defaultsKey) } } }
    @Published var inputDeviceName: String { didSet { if !isReloading { d.set(inputDeviceName, forKey: "inputDeviceName") } } }
    /// AirPods-Schutz: bei Systemstandard nie ein Bluetooth-Mikrofon, wenn ein internes oder USB-Mikrofon da ist
    @Published var avoidBluetoothMic: Bool { didSet { if !isReloading { d.set(avoidBluetoothMic, forKey: AudioDevices.avoidBluetoothKey) } } }
    /// E34: Bestätigungstöne bei Start, Stopp und Einfügen (Standard an), Material Studio, Keramik oder Holz
    @Published var soundEffects: Bool { didSet { if !isReloading { d.set(soundEffects, forKey: "soundEffects") } } }
    @Published var soundTheme: SoundTheme { didSet { if !isReloading { d.set(soundTheme.rawValue, forKey: "soundTheme") } } }
    /// Snap-Anker der Aufnahme-Pille (Standard oben mittig)
    @Published var hudAnchor: HUDAnchor { didSet { if !isReloading { d.set(hudAnchor.rawValue, forKey: "hudAnchor") } } }
    /// Bildschirm der Pille (`NSScreen.localizedName`), "" = immer der Bildschirm mit der Maus.
    /// Ziehen auf einen anderen Bildschirm setzt ihn; ist er nicht angeschlossen, gilt wieder der aktive Bildschirm.
    @Published var hudScreenName: String { didSet { if !isReloading { d.set(hudScreenName, forKey: "hudScreenName") } } }
    /// Symbol in der Menüleiste (aus: SuperWispr öffnet man über Spotlight/Programme)
    @Published var showMenuBarIcon: Bool { didSet { if !isReloading { d.set(showMenuBarIcon, forKey: "showMenuBarIcon") } } }
    /// „Direkt an T3“: Bildschirmfoto gleich beim Start anhängen (Standard an; S schaltet es je Nachricht um)
    @Published var t3ScreenshotDefault: Bool { didSet { if !isReloading { d.set(t3ScreenshotDefault, forKey: "t3ScreenshotDefault") } } }
    /// Bereich des App-Shot-Bildes (Standard: aktives Fenster; schlägt die Fensteraufnahme fehl, bleibt das Bild aus)
    @Published var t3ShotScope: T3ShotScope { didSet { if !isReloading { d.set(t3ShotScope.rawValue, forKey: "t3ShotScope") } } }
    /// Dezenter Fokus-Ring an der Mausposition auf dem App-Shot-Screenshot (wenn nicht gezeichnet wurde)
    @Published var t3CursorMarker: Bool { didSet { if !isReloading { d.set(t3CursorMarker, forKey: "t3CursorMarker") } } }
    /// D-011: App-Shot zusätzlich in den Composer des zuletzt aktiven Coding-Agents einfügen (Zwischenablage bleibt)
    @Published var appShotToLastAgent: Bool { didSet { if !isReloading { d.set(appShotToLastAgent, forKey: "appShotToLastAgent") } } }
    /// Live-Stift direkt während des App-Shot-Diktats (Links-Ziehen malt, Klick setzt Pin ①②③)
    @Published var t3DrawEnabled: Bool { didSet { if !isReloading { d.set(t3DrawEnabled, forKey: "t3DrawEnabled") } } }
    /// Auto-Detail-Lupe: markierte Stellen zusätzlich 2× unter dem Bild (nur Einzelbild)
    @Published var t3AutoZoom: Bool { didSet { if !isReloading { d.set(t3AutoZoom, forKey: "t3AutoZoom") } } }
    /// Tiefenkontext beim App-Shot (volle URL, Datei/Repo, Mausziel-Element, Auswahl & AX-Fenstertext als lokales Paket)
    @Published var t3RichContext: Bool { didSet { if !isReloading { d.set(t3RichContext, forKey: "t3RichContext") } } }
    /// Ziel eines App-Shots: Standard „In Zwischenablage (⌘V)“ (Bild + Text gleichzeitig, kein Fokus-Klau)
    @Published var t3DeliveryMode: T3DeliveryMode { didSet { if !isReloading { d.set(t3DeliveryMode.rawValue, forKey: "t3DeliveryMode") } } }
    /// Alt-Schlüssel für Abwärtskompatibilität (gespiegelt in `t3DeliveryMode`)
    @Published var t3SendDirectly: Bool { didSet { if !isReloading { d.set(t3SendDirectly, forKey: "t3SendDirectly") } } }

    // MARK: Tell 4.0

    /// Wer poliert (Standard `.auto`, s. `PolishEngine`)
    @Published var polishEngine: PolishEngine { didSet { if !isReloading { d.set(polishEngine.rawValue, forKey: "polishEngine") } } }
    /// Experiment: Pfeil schießt an die Einfügestelle (`ArrowShot`), Standard aus
    @Published var arrowShot: Bool { didSet { if !isReloading { d.set(arrowShot, forKey: "arrowShot") } } }
    /// Inkognito: kein Verlauf, keine gesicherte Aufnahme, kein Auto-Lernen, kein Daemon, Einfügen ohne Spur in der
    /// Zwischenablage (Direct AX, sonst Transient + Concealed und Wiederherstellen)
    @Published var incognitoMode: Bool { didSet { if !isReloading { d.set(incognitoMode, forKey: "incognitoMode") } } }
    /// Bundle-IDs, in denen jedes Diktat wie Inkognito läuft (Standard: Passwort-Manager)
    @Published var excludedApps: [String] { didSet { if !isReloading { d.set(excludedApps, forKey: "excludedApps"); AgentDictationAccess.refresh(self) } } }
    /// Frei benennbare lokale Etiketten unter „Lokal“ (zusätzlich zu POINT & Kunde; bleiben 100 % offline)
    @Published var customLocalLabels: [String] { didSet { if !isReloading { d.set(customLocalLabels, forKey: "customLocalLabels"); AgentDictationAccess.refresh(self) } } }
    /// Standard-Schutzprofil für neue Clips (gespiegelt in `clips.profile`, kompatibel mit `ClipOptions`)
    @Published var clipsDefaultProfile: MeetingPrivacyProfile { didSet { if !isReloading { d.set(clipsDefaultProfile.rawValue, forKey: "clips.profile") } } }
    /// Standard-Auto-Zoom für neue Clips (gespiegelt in `clips.autoZoom`)
    @Published var clipsDefaultAutoZoom: Bool { didSet { if !isReloading { d.set(clipsDefaultAutoZoom, forKey: "clips.autoZoom") } } }
    /// Standard-Schutzprofil für neue Meetings (gespiegelt in `meetingsProfile`)
    @Published var meetingsDefaultProfile: MeetingPrivacyProfile { didSet { if !isReloading { d.set(meetingsDefaultProfile.rawValue, forKey: "meetingsProfile") } } }
    /// „Leave dictation out of meetings“: Während eines Diktats bleibt die Meeting-Mikrofonspur still (Standard an).
    @Published var leaveDictationOutOfMeetings: Bool { didSet { if !isReloading { d.set(leaveDictationOutOfMeetings, forKey: "leaveDictationOutOfMeetings") } } }

    /// Wie oft die Tasten-Legende unter der App-Shot-Pille schon gezeigt wurde (nur die ersten `appShotHintLimit` Male)
    static let appShotHintLimit = 3
    @Published var appShotHintCount: Int { didSet { if !isReloading { d.set(appShotHintCount, forKey: "appShotHintCount") } } }
    /// Zuletzt offener Reiter im Einstellungsfenster (`SettingsTab.rawValue`); ⌘, kehrt dorthin zurück
    var settingsTab: String { didSet { if !isReloading { d.set(settingsTab, forKey: "settingsTab") } } }

    /// D-013: erster Start von Tell (Unix-Sekunden, 0 = noch nie). Basis für „7 Tage seit dem ersten Mal“.
    @Published var firstUseTimestamp: TimeInterval { didSet { if !isReloading { d.set(firstUseTimestamp, forKey: "firstUseTimestamp") } } }
    /// D-013: die verdiente Einladung wurde beantwortet (`Zeigen` oder `Nein danke`) und kommt nie wieder
    @Published var earnedInviteDismissed: Bool { didSet { if !isReloading { d.set(earnedInviteDismissed, forKey: "earnedInviteDismissed") } } }

    /// Erster Start: Zeitpunkt einmal merken, später nie überschreiben
    func recordFirstUseIfNeeded(now: Date = Date()) {
        if firstUseTimestamp <= 0 { firstUseTimestamp = now.timeIntervalSince1970 }
    }

    /// Beim Start eines App-Shots mit Stift: true = Legende dieses Mal zeigen (zählt mit, höchstens `appShotHintLimit`).
    func consumeAppShotHint() -> Bool {
        guard appShotHintCount < Settings.appShotHintLimit else { return false }
        appShotHintCount += 1
        return true
    }

    /// App-Shot ohne Bild, weil die Freigabe fehlt: Pillenzeile + 1-Klick-Aktion (öffnet Systemeinstellungen)
    nonisolated static func screenCaptureMissingHint(clipboard: Bool) -> (label: String, action: String) {
        (clipboard ? "Kopiert ohne Bild" : "Im Composer ohne Bild", "Bildschirm freigeben")
    }

    /// App gehört zu den ausgeschlossenen (Groß/Klein egal)
    func isExcluded(_ bundleID: String?) -> Bool { Settings.isExcluded(bundleID, in: excludedApps) }

    nonisolated static func isExcluded(_ bundleID: String?, in list: [String]) -> Bool {
        guard let id = bundleID?.lowercased(), !id.isEmpty else { return false }
        // Passwort-Apps zählen immer, auch wenn ein alter Stand sie aus der Liste genommen hat
        return (MCPAccessSettings.passwordApps + list).contains { $0.lowercased() == id }
    }

    /// `--quiet-launch` oder UserDefaults `quietLaunch` (gilt für genau einen Start und wird dabei zurückgesetzt).
    static func consumeQuietLaunch() -> Bool {
        let d = UserDefaults.standard
        let once = d.bool(forKey: "quietLaunch")
        if once { d.removeObject(forKey: "quietLaunch") }
        return once || CommandLine.arguments.contains("--quiet-launch")
    }

    /// Der Hinweis „Tell läuft oben weiter.“ kommt genau einmal, beim ersten ⌘Q
    var keepsRunningHintShown: Bool {
        get { d.bool(forKey: "keepsRunningHintShown") }
        set { d.set(newValue, forKey: "keepsRunningHintShown") }
    }
    var onboardingShown: Bool {
        get { d.bool(forKey: "onboardingShown") }
        set { d.set(newValue, forKey: "onboardingShown") }
    }
    /// Schritt des offenen Onboardings. Schließen löscht ihn, nach „Tell neu starten“ oder einem Neustart geht es dort weiter.
    var onboardingOpenStep: OnboardingStep? {
        get { (d.object(forKey: "onboardingOpenStep") as? Int).flatMap(OnboardingStep.init(rawValue:)) }
        set {
            if let newValue { d.set(newValue.rawValue, forKey: "onboardingOpenStep") } else { d.removeObject(forKey: "onboardingOpenStep") }
        }
    }

    /// `defaults`: eigene Suite im Selftest (alte Einstellungen ohne die neuen Schlüssel); sonst `Settings.shared`.
    init(defaults: UserDefaults = .standard) {
        d = defaults
        triggers = TriggerConfig.load(d)
        pasteEnabled = d.object(forKey: "pasteEnabled") as? Bool ?? true
        keepInClipboard = d.object(forKey: "keepInClipboard") as? Bool ?? true
        restoreDelayMs = d.object(forKey: "restoreDelayMs") as? Int ?? 150
        contextEnabled = d.object(forKey: "contextEnabled") as? Bool ?? true
        autoLearn = d.object(forKey: "autoLearn") as? Bool ?? true
        expressiveVoice = d.object(forKey: "expressiveVoice") as? Bool ?? true
        vocabularyBoost = d.object(forKey: "vocabularyBoost") as? Bool ?? false
        let cohere = CohereConfig.current(d)
        asrEngine = cohere.engine
        cohereMode = cohere.mode
        languages = cohere.languages
        inputDeviceUID = d.string(forKey: AudioDevices.defaultsKey) ?? ""
        inputDeviceName = d.string(forKey: "inputDeviceName") ?? ""
        avoidBluetoothMic = d.object(forKey: AudioDevices.avoidBluetoothKey) as? Bool ?? true
        soundEffects = d.object(forKey: "soundEffects") as? Bool ?? true
        soundTheme = SoundTheme(rawValue: d.string(forKey: "soundTheme") ?? "") ?? .studio
        preRoll = AudioCapture.PreRoll(rawValue: d.string(forKey: "preRoll") ?? "") ?? .warm
        hudAnchor = HUDAnchor(rawValue: d.string(forKey: "hudAnchor") ?? "") ?? .default
        hudScreenName = d.string(forKey: "hudScreenName") ?? ""
        showMenuBarIcon = d.object(forKey: "showMenuBarIcon") as? Bool ?? true
        t3ScreenshotDefault = d.object(forKey: "t3ScreenshotDefault") as? Bool ?? true
        t3ShotScope = T3ShotScope(rawValue: d.string(forKey: "t3ShotScope") ?? "") ?? .window
        t3CursorMarker = d.object(forKey: "t3CursorMarker") as? Bool ?? true
        appShotToLastAgent = d.object(forKey: "appShotToLastAgent") as? Bool ?? true
        t3DrawEnabled = d.object(forKey: "t3DrawEnabled") as? Bool ?? true
        t3AutoZoom = d.object(forKey: "t3AutoZoom") as? Bool ?? true
        t3RichContext = d.object(forKey: "t3RichContext") as? Bool ?? true
        t3SendDirectly = d.object(forKey: "t3SendDirectly") as? Bool ?? false
        t3DeliveryMode = T3DeliveryMode(rawValue: d.string(forKey: "t3DeliveryMode") ?? "") ?? .clipboard
        // Neue Schlüssel: fehlen sie (bestehende Installation), gilt der Standard; nichts Bestehendes wird überschrieben
        polishEngine = PolishEngine(rawValue: d.string(forKey: "polishEngine") ?? "") ?? .auto
        arrowShot = d.object(forKey: "arrowShot") as? Bool ?? false
        incognitoMode = d.object(forKey: "incognitoMode") as? Bool ?? false
        excludedApps = (d.array(forKey: "excludedApps") as? [String]) ?? Settings.defaultExcludedApps
        customLocalLabels = (d.array(forKey: "customLocalLabels") as? [String]) ?? []
        clipsDefaultProfile = (MeetingPrivacyProfile(rawValue: d.string(forKey: "clips.profile") ?? "") ?? .privat).publicNormalized
        clipsDefaultAutoZoom = d.object(forKey: "clips.autoZoom") as? Bool ?? false
        meetingsDefaultProfile = (MeetingPrivacyProfile(rawValue: d.string(forKey: "meetingsProfile") ?? "") ?? .point).publicNormalized
        leaveDictationOutOfMeetings = d.object(forKey: "leaveDictationOutOfMeetings") as? Bool ?? true
        appShotHintCount = max(0, d.integer(forKey: "appShotHintCount"))
        settingsTab = d.string(forKey: "settingsTab") ?? ""
        firstUseTimestamp = max(0, d.double(forKey: "firstUseTimestamp"))
        earnedInviteDismissed = d.bool(forKey: "earnedInviteDismissed")
    }

    /// Live-Reload (`tell` CLI): alle Werte frisch aus den UserDefaults lesen und nur echte Änderungen zuweisen, damit
    /// genau die betroffenen Beobachter feuern (Auslöser → Hotkey-Tap, Mikrofon → Umschalten, Menüleiste, Vorpuffer).
    /// Gibt die Namen der geänderten Felder zurück.
    @discardableResult
    func reloadFromDefaults() -> [String] {
        guard !isReloading else { return [] }
        let f = Settings(defaults: d)
        isReloading = true
        defer { isReloading = false }
        var changed: [String] = []
        func take<T: Equatable>(_ name: String, _ kp: ReferenceWritableKeyPath<Settings, T>) {
            if self[keyPath: kp] != f[keyPath: kp] { self[keyPath: kp] = f[keyPath: kp]; changed.append(name) }
        }
        take("triggers", \.triggers)
        take("pasteEnabled", \.pasteEnabled)
        take("keepInClipboard", \.keepInClipboard)
        take("restoreDelayMs", \.restoreDelayMs)
        take("contextEnabled", \.contextEnabled)
        take("autoLearn", \.autoLearn)
        take("expressiveVoice", \.expressiveVoice)
        take("preRoll", \.preRoll)
        take("vocabularyBoost", \.vocabularyBoost)
        take("asrEngine", \.asrEngine)
        take("cohereMode", \.cohereMode)
        take("cohereLanguage", \.languages)
        take("inputDeviceUID", \.inputDeviceUID)
        take("inputDeviceName", \.inputDeviceName)
        take("avoidBluetoothMic", \.avoidBluetoothMic)
        take("soundEffects", \.soundEffects)
        take("soundTheme", \.soundTheme)
        take("hudAnchor", \.hudAnchor)
        take("hudScreenName", \.hudScreenName)
        take("showMenuBarIcon", \.showMenuBarIcon)
        take("t3ScreenshotDefault", \.t3ScreenshotDefault)
        take("t3ShotScope", \.t3ShotScope)
        take("t3CursorMarker", \.t3CursorMarker)
        take("appShotToLastAgent", \.appShotToLastAgent)
        take("t3DrawEnabled", \.t3DrawEnabled)
        take("t3AutoZoom", \.t3AutoZoom)
        take("t3RichContext", \.t3RichContext)
        take("t3DeliveryMode", \.t3DeliveryMode)
        take("t3SendDirectly", \.t3SendDirectly)
        take("polishEngine", \.polishEngine)
        take("arrowShot", \.arrowShot)
        take("incognitoMode", \.incognitoMode)
        take("excludedApps", \.excludedApps)
        take("customLocalLabels", \.customLocalLabels)
        take("clipsDefaultProfile", \.clipsDefaultProfile)
        take("clipsDefaultAutoZoom", \.clipsDefaultAutoZoom)
        take("meetingsDefaultProfile", \.meetingsDefaultProfile)
        take("leaveDictationOutOfMeetings", \.leaveDictationOutOfMeetings)
        // `isReloading` unterdrückt die didSet-Spiegelung: die MCP-Sperrliste hier ausdrücklich nachziehen; ist eine der
        // Listen in den Defaults unlesbar, sperrt `refresh` den Diktatzugang für Agents (fail-closed)
        isReloading = false
        if changed.contains("excludedApps") || changed.contains("customLocalLabels") || !protectionListsReadable {
            AgentDictationAccess.refresh(self)
        }
        return changed
    }

    /// Ausgeschlossene Apps und eigene Lokal-Labels sind in den Defaults entweder nicht gesetzt oder eine Liste aus Texten
    var protectionListsReadable: Bool {
        func readable(_ key: String) -> Bool { d.object(forKey: key) == nil || d.object(forKey: key) is [String] }
        return readable("excludedApps") && readable("customLocalLabels")
    }
}
