import Foundation
import QuartzCore
import SwiftUI
import TellClips
import TellCore
import TellMCP

@MainActor
final class AppState: ObservableObject {
    /// 0…1, solange das Sprachmodell einmalig heruntergeladen wird (sonst nil)
    @Published var modelDownloadProgress: Double? = nil
    /// Erster Start auf diesem Mac (oder nach macOS-Update): CoreML übersetzt das Modell einmalig (M1 Pro ca. 38 s)
    @Published var sttFirstPrepare = false
    static let firstPrepareText = "Sprachmodell wird einmalig für deinen Mac vorbereitet (ca. 30 bis 40 s) …"
    /// Sprachmodell wird gerade geladen (von der Platte oder aus dem Netz)
    @Published var sttLoading = false { didSet { if sttLoading && !oldValue { sttLoadingSince = Date() } } }
    /// Beginn des laufenden Ladens (Onboarding schätzt damit die Vorbereitung für die Neural Engine)
    var sttLoadingSince: Date?
    /// Nur die lokale Vorbereitung darf parallel zur Aufnahme laufen.
    @Published var preparingLocalSpeechModel = false
    /// Eine Aufnahme läuft gerade (Onboarding lässt dann die gewählte Taste aufleuchten)
    @Published var dictating = false
    @Published var hotkeyActive = false
    /// true = Auslöser werden verschluckt (Bedienungshilfen da), false = nur Mitlesen
    @Published var tapActive = false
    @Published var accessibility = false
    @Published var statusNote: String?
    /// Laden fehlgeschlagen, der nächste Versuch ist geplant (`ModelRetry`)
    @Published var modelRetryPlanned = false

    /// Modellordner liegt intern (nil = noch nicht geladen)
    @Published var modelsInternal: Bool?
    /// Eingabegeräte, die CoreAudio gerade sieht, und das wirklich benutzte
    @Published var inputDevices: [AudioDevices.Device] = []
    @Published var inputInUse: String?
    /// gewähltes Mikrofon fehlt, Systemstandard springt ein
    @Published var inputFellBack = false
    /// AirPods-Schutz greift: dieses Bluetooth-Mikrofon wäre Systemstandard gewesen (nil = greift nicht)
    @Published var inputAvoidedBluetooth: String?

    nonisolated static func micChoiceLabel(automatic: Bool, active: String?) -> String {
        let name = active.flatMap { $0.isEmpty ? nil : $0 } ?? "kein Mikrofon"
        return automatic ? "Automatisch · \(name)" : name
    }

    var micText: String {
        let name = inputInUse ?? "kein Mikrofon"
        let automatic = settings.inputDeviceUID.isEmpty
        if inputFellBack { return "\(name) (Rückfall)" }
        if let bt = inputAvoidedBluetooth { return "\(name) statt \(bt)" }
        return Self.micChoiceLabel(automatic: automatic, active: name)
    }

    var recognitionText: String {
        if sttReady { return "bereit" }
        if let p = modelDownloadProgress { return "lädt … \(Self.percent(p))" }
        if sttLoading, sttFirstPrepare { return "wird einmalig vorbereitet (ca. 30 bis 40 s) …" }
        return sttLoading ? "lädt …" : "nicht geladen"
    }
    var modelPlaceText: String {
        switch modelsInternal { case true?: return "intern"; case false?: return "extern"; case nil: return "unbekannt" }
    }

    var statusIsHealthy: Bool { sttReady && modelsInternal != false }

    static func percent(_ p: Double) -> String { "\(Int((max(0, min(1, p)) * 100).rounded(.down))) %" }

    let settings: Settings
    /// vom AppController gesetzt; in Selftest und Renderern nil
    var updater: AppUpdater?
    var onShowPermissions: () -> Void = {}
    var onQuit: () -> Void = {}
    /// Tell beenden und neu öffnen (z. B. nachdem die Bildschirmaufnahme erlaubt wurde)
    var onRelaunch: () -> Void = {}
    var onRepaste: () -> Void = {}
    var repasteTitle: () -> String = { "Letztes Diktat einfügen" }
    var onRetranscribe: (URL?) -> Void = { _ in }
    /// Einstellungen: nächstes Ereignis als Auslöser aufnehmen (nil = abbrechen)
    var onRecordTrigger: (((Trigger) -> Void)?) -> Void = { _ in }
    /// Zählt nach jedem verarbeiteten Diktat hoch; der lokale Verlauf (Standalone) lädt dann neu
    @Published var historyRevision = 0
    /// Videos: neue oder geänderte Aufnahme
    @Published var clipsRevision = 0
    /// Videos: Stand der Aufnahme und der eine Knopf (aufnehmen oder stoppen)
    @Published var videoActivity = VideoActivity.idle
    var onVideo: () -> Void = {}
    /// Videos: diese Aufnahme aufgeklappt zeigen (frisch fertig, `tell://clip/<id>`)
    @Published var videoHighlight: UUID?
    /// neueste gesicherte Aufnahmen (für „erneut umwandeln“)
    @Published var recordings: [RecordingStore.Recording] = []
    @Published var sttReady = false

    /// Mikrofon-Freigabe (nil = noch nicht gefragt)
    @Published var micAuthorized: Bool?
    /// Hauptfenster: gewählter Sidebar-Bereich (genau vier: Verlauf, Meetings, Videos, Wörter)
    @Published var section: MainSection = .history
    /// Deep-Link-Ziel (auch alte Namen wie `.general`, `.dictionary`): Bereiche wechseln die Sidebar,
    /// Einstellungs-Ziele öffnen das ⌘,-Fenster. Lesen liefert immer den aktuellen Sidebar-Bereich.
    var mainSection: MainRoute {
        get { .section(section) }
        set { open(newValue) }
    }
    /// Einstellungsfenster: gewählter Reiter (gemerkt in `settings.settingsTab`, anfangs „Allgemein“)
    let settingsSurface = SettingsSurface()
    var settingsTab: SettingsTab {
        get { settingsSurface.tab }
        set {
            settingsSurface.tab = newValue
            if persistsSettingsTab, settings.settingsTab != newValue.rawValue { settings.settingsTab = newValue.rawValue }
        }
    }
    /// Render und Selftest: Reiterwahl nie in die echten Einstellungen schreiben
    var persistsSettingsTab = true
    /// Einstellungsfenster: Feedback-Sheet „Problem oder Idee melden“ offen (Titelleiste)
    @Published var feedbackPresented = false
    /// vom AppController gesetzt: Einstellungsfenster zeigen (Reiter steht schon in `settingsTab`)
    var onOpenSettings: () -> Void = {}
    /// Einstellungen › Allgemein: Sync-Sheet offen (Zeile „Mit iPhone … abgleichen“ oder „Sync einrichten“ im Onboarding)
    @Published var deviceSyncPresented = false

    /// Onboarding „Sync einrichten“: Einstellungen auf Allgemein, Sync-Sheet gleich offen
    func openDeviceSync() {
        deviceSyncPresented = true
        open(.settingsTab(.general))
    }

    func bindRescue(_ buffer: RescueBuffer, onDiscard: @escaping (UUID) -> Void = { _ in }) {
        buffer.onChange = { [weak self, weak buffer] in
            if let buffer { self?.updateRescue(from: buffer) }
        }
        onRescueDiscard = { [weak buffer] id in
            if buffer?.discardCard(id: id) == true { onDiscard(id) }
        }
        onRescueUnsaved = { [weak buffer] in buffer?.keep($0, isPrivate: false, reason: .saveFailed) }
        updateRescue(from: buffer)
    }

    /// Verlauf mit dem jüngsten Eintrag im RescueBuffer versorgen (nur im RAM, nie Datei oder Defaults).
    func updateRescue(from buffer: RescueBuffer) {
        let item = buffer.latest()
        if rescueItem != item { rescueItem = item }
    }

    /// Bereich wechseln oder Einstellungen öffnen (Sidebar, ⌘,, Suche, später `tell://`)
    func open(_ route: MainRoute) {
        switch route {
        case .section(let s): section = s
        case .settingsTab(let tab):
            if let tab { settingsTab = tab }
            onOpenSettings()
        }
    }

    /// `⌘K`: reine Trefferliste über Verlauf, Meetings, Videos und Wörter
    let search = CommandSearchModel()
    /// Gerettetes Diktat aus dem RAM-Puffer für die ruhige Karte im Verlauf (private Texte nie auf Platte).
    @Published var rescueItem: RescueBuffer.Item?
    /// Karte im Verlauf: Einfügen bzw. Kopieren über den AppController
    var onRescueInsert: (UUID) -> Void = { _ in }
    var onRescueDiscard: (UUID) -> Void = { _ in }
    var onRescueCopy: (UUID) -> Void = { _ in }
    /// Erkannter Text einer Datei, der nicht gespeichert werden konnte
    var onRescueUnsaved: (String) -> Void = { _ in }
    /// Verlauf: Eintrag, zu dem die Suche gesprungen ist (kurz hervorgehoben)
    @Published var historyHighlight: Int?
    /// Wörter: gewähltes Segment und Eintrag, zu dem die Suche gesprungen ist (`WordEntry.id` bzw. Snippet-ID)
    @Published var wordsSegment: WordsSegment = .dictionary
    @Published var wordsHighlight: String?

    /// Seite „KI-Agents“: was Agents lesen dürfen (Render setzen einen Beispielzustand)
    var agents = AgentSettings()
    /// D-011: Name des zuletzt aktiven Coding-Agents (nil = noch keiner seit dem Start)
    @Published var lastCodingAgent: String?

    init(settings: Settings = .shared, deviceSync: DeviceSync? = nil) {
        self.settings = settings
        settingsSurface.tab = SettingsTab(stored: settings.settingsTab)
        self.deviceSync = deviceSync ?? DeviceSync(settings: settings)
        search.state = self
    }
    /// Live-Pegel für den Mikrofon-Test (eigenes Objekt: schnelle Updates zeichnen nicht das ganze Fenster neu)
    let micMeter = MicMeter()
    let firstSentence = FirstSentence()
    var onMicTest: () -> Void = {}
    var onStopMicTest: () -> Void = {}

    func dismissMicTest() {
        guard settingsSurface.testsMic else { return }
        settingsSurface.testsMic = false
        if micMeter.testing { onStopMicTest() }
    }

    // Eine bereits eingereihte Taste kann nach Abbruch oder Neustart noch eintreffen.
    func recordSettingsTrigger(_ receive: @escaping (Trigger) -> Void) -> UUID {
        let attempt = UUID()
        settingsSurface.recordingTrigger = attempt
        onRecordTrigger { [weak self] trigger in
            guard let self, self.settingsSurface.recordingTrigger == attempt else { return }
            self.settingsSurface.recordingTrigger = nil
            receive(trigger)
        }
        return attempt
    }

    func resetSettingsPage(closing: Bool = false) {
        settingsSurface.topic = nil
        dismissMicTest()
        if closing || settingsSurface.recordingTrigger != nil {
            settingsSurface.recordingTrigger = nil
            onRecordTrigger(nil)
        }
    }

    /// Onboarding: Sprachmodell jetzt vorbereiten (still im Hintergrund, mehrfach aufrufbar)
    var onWarmModel: () -> Void = {}
    /// Onboarding: Bedienungshilfen wurden gerade erkannt (Event-Tap sofort aktivieren, statt auf den 1-s-Takt zu warten)
    var onPermissionsChanged: () -> Void = {}
    var onPreviewHUD: () -> Void = {}
    var onPreviewArrow: () -> Void = {}
    var onOpenMain: () -> Void = {}
    /// Offscreen-Renders: feste Beispieldaten statt echter Daten
    var previewHistory: [HistoryItem]?
    /// Liest die Agent-Freigaben. Tests zählen hier die Lesezugriffe.
    var loadAgentPrivacy: () -> AgentPrivacy = { AgentPrivacyStore().load() }
    /// Offscreen-Render (D-013): verdiente Einladung mit dieser Minutenzahl zeigen, ohne Einstellungen zu lesen oder zu schreiben
    var previewEarnedInviteMinutes: Int?
    /// Offscreen-Renders: feste Clip-Pakete statt `ClipStore.standard`
    var previewClips: [ClipPackage]?
    /// Offscreen-Renders: dieses Video ist aufgeklappt
    var previewExpandedClip: UUID?
    /// Offscreen-Render: Oberfläche wie auf einem Mac mit/ohne T3 Code (nil = echte Prüfung)
    var previewT3Installed: Bool?
    /// Offscreen-Render: fester Stand der Bildschirmaufnahme (nil = echte Prüfung)
    @Published var previewScreenCapture: ScreenCaptureStatus?
    /// Offscreen-Render: Zustand der tell-CLI-Zeile fest statt aus `~/.local/bin`
    var previewCLIState: CLIInstaller.State?
    /// T3-spezifische Oberfläche nur, wenn T3 Code wirklich installiert ist
    var t3Installed: Bool { previewT3Installed ?? T3Bridge.isT3Installed }

    /// Irgendeine Berechtigung fehlt so, dass Diktieren nicht sauber geht
    var needsPermission: Bool { !hotkeyActive || !accessibility || micAuthorized == false }

    /// Menüleiste: eine ruhige Zeile, Warnung nur bei echtem Handlungsbedarf
    var menuStatusLine: String {
        if micAuthorized == false { return "Mikrofon nicht erlaubt" }
        if !hotkeyActive { return "Taste aus: Berechtigung fehlt" }
        if !accessibility { return "Einfügen braucht Bedienungshilfen" }
        let mic = inputInUse ?? "kein Mikrofon"
        if inputFellBack { return "Bereit · \(mic) (Ersatz)" }
        if !sttReady, let p = modelDownloadProgress { return "Sprachmodell lädt … \(Self.percent(p))" }
        if sttFirstPrepare, !sttReady { return Self.firstPrepareText }
        if !sttReady { return "Startet … · \(mic)" }
        return "Bereit · \(mic)"
    }
    var menuStatusIsWarning: Bool { needsPermission || inputFellBack }

    // MARK: Tell 4.0 (Glossar, Politur, Vokabel-Modell, Privatsphäre)

    /// Glossar aus `LocalGlossaryStore` (`<home>/data/glossary.json`), die App besitzt die Datei
    @Published var localGlossary = LocalGlossaryData() {
        didSet { cachedWords = nil }
    }

    /// Wörterbuch und ⌘K teilen dieselbe Sortierung, auch während der Eingabe.
    private var cachedWords: [WordEntry]?
    var wordEntries: [WordEntry] {
        if let cachedWords { return cachedWords }
        let entries = WordList.entries(localGlossary)
        cachedWords = entries
        return entries
    }

    /// CTC-Modell fürs Vokabel-Boosting liegt auf der Platte / ist geladen
    @Published var ctcModelAvailable = LocalSTT.ctcModelAvailable()
    @Published var ctcLoaded = false
    /// 0…1 während des einmaligen Vokabel-Modell-Downloads (sonst nil)
    @Published var ctcDownloadProgress: Double? = nil
    @Published var ctcDownloadError: String?
    /// Apple Intelligence (Stufe 1 des LocalPolisher) auf diesem Mac nutzbar + Statuszeile
    @Published var appleIntelligenceAvailable = AppleIntelligence.isAvailable
    @Published var appleIntelligenceStatus = AppleIntelligence.statusText
    /// letztes Diktat: Politur-Stufe und ggf. Grund für den Rückfall auf Stufe 0 (Diagnose in den Einstellungen)
    @Published var lastPolishTier: LocalPolisher.Tier?
    @Published var lastGuardFallbackReason: String?

    /// Dauer des letzten eingefügten Diktats (Taste los → Text da) und wann es ankam; nil = noch keins seit dem Start
    @Published var lastLatencyMs: Int?
    @Published var lastDictationAt: Date?

    /// Offscreen-Render: festes Glossar statt Datei (nie laden, nie schreiben)
    var previewLocalGlossary = false
    /// Voice-Snippets (D-007) für das Wörterbuch; `previewSnippets` = fester Beispielzustand (Render, nie Datei)
    @Published var snippets: [Snippet] = []
    var previewSnippets = false
    /// Offscreen-Render: Trefferflächen eingefärbt zeigen (Beleg für die volle Zeilenbreite)
    var previewHitboxes = false
    /// Render/Selftest: Meetings-Ansicht mit Beispielzustand (Start ohne geladenes Modell erlaubt)
    var previewMeetings = false
    /// Meetings (Granola-Ersatz): Übersicht, laufendes Meeting, Call-Hinweis
    let meetings = MeetingsController()
    /// Termin-Hinweis aus dem lokalen Kalender (nur nach Freigabe, startet nie eine Aufnahme)
    lazy var calendar = LocalCalendarMonitor(meetings: meetings)
    /// Geräte-Sync für Wörterbuch, Snippets und Standard-Meetings (opt-in, Standard aus, E2EE über TellSync)
    let deviceSync: DeviceSync

    /// vom AppController gesetzt: Vokabel-Modell laden (1-Klick-Button), Glossar hat sich geändert (Cache + Boosting neu)
    var onDownloadCtcModel: () -> Void = {}
    var onGlossaryChanged: () -> Void = {}

    // MARK: Cohere Transcribe 2.0 Nano

    /// Ein Cohere-Modell liegt auf der Platte (Metal ab macOS 26 oder CoreML)
    @Published var cohereInstalled = AppState.cohereUsableNow
    /// Einzeln geladene Modelle. Ein fehlendes Cohere sagt nichts über Parakeet aus.
    @Published var parakeetReady = false
    /// Nur im Arbeitsspeicher, ohne Text oder Verweis auf ein Diktat.
    @Published var lastDictationEngine: String?
    @Published var cohereBackend: CohereBackend?
    /// 0…1 während des Downloads (sonst nil)
    @Published var cohereDownloadProgress: Double? = nil
    @Published var cohereDownloadError: String?
    /// Ladefehler der gewählten Cohere-Erkennung
    @Published var cohereLoadError: String?
    var onDownloadCohere: () -> Void = {}
    var onCancelCohereDownload: () -> Void = {}

    /// Mindestens ein Cohere-Weg läuft auf diesem macOS
    static var cohereUsableNow: Bool {
        let p = CohereModelPaths.standard
        return !CohereSTT.backends(metal: p.metalComplete, coreML: p.coreMLComplete, metal4: CohereSTT.metal4Available).isEmpty
    }

    /// Was gerade erkennt (für `tell status`)
    var activeASRName: String? {
        Self.activeEngine(selected: settings.asrEngine, backend: cohereBackend, parakeetReady: parakeetReady)
    }

    static func activeEngine(selected: ASREngine, backend: CohereBackend?, parakeetReady: Bool) -> String? {
        if selected == .cohereNano, let backend { return backend.statusName }
        return parakeetReady ? LocalSTT.parakeetName : nil
    }

    /// Bequeme Bindungen für die Oberfläche (Quelle bleibt `settings`, dort auch `$settings.…` binden)
    var incognitoMode: Bool {
        get { settings.incognitoMode }
        set { settings.incognitoMode = newValue; objectWillChange.send() }
    }
    var polishEngine: PolishEngine {
        get { settings.polishEngine }
        set { settings.polishEngine = newValue; objectWillChange.send() }
    }
    var excludedApps: [String] {
        get { settings.excludedApps }
        set { settings.excludedApps = newValue; objectWillChange.send() }
    }

    func refreshAppleIntelligence() {
        appleIntelligenceAvailable = AppleIntelligence.isAvailable
        appleIntelligenceStatus = AppleIntelligence.statusText
    }

    /// Glossar neu aus der Datei lesen
    func reloadLocalGlossary() async {
        guard !previewLocalGlossary else { return }
        localGlossary = LocalGlossaryStore.shared.load()
    }

    /// Onboarding („Mauritz-Moment“): Begriff ins echte Glossar, danach wie jede Änderung neu laden und synchronisieren
    func rememberOnboardingWord(_ term: String, heard: String) async -> OnboardingWord.Outcome {
        let result = OnboardingWord.save(term: term, heard: heard, in: .shared)
        if case .saved = result { await glossaryDidChange() }
        return result
    }

    /// Verlauf-Wortkorrektur „Korrigieren und merken“: Begriff und gehörten Alias ins echte Glossar schreiben.
    @discardableResult
    func rememberWordFix(term: String, heard: String) async -> Bool {
        guard WordFix.remember(term: term, heard: heard, in: .shared) else { return false }
        await glossaryDidChange()
        return true
    }

    /// Begriff hinzufügen/entfernen, Alias setzen/entfernen (direkt in der Datei). true = geändert.
    @discardableResult
    func addGlossaryTerm(_ term: String) async -> Bool {
        let t = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, LocalGlossaryStore.shared.addTerm(t) else { return false }
        await glossaryDidChange()
        return true
    }

    @discardableResult
    func removeGlossaryTerm(_ term: String) async -> Bool {
        guard LocalGlossaryStore.shared.removeTerm(term) else { return false }
        await glossaryDidChange()
        return true
    }

    @discardableResult
    func setGlossaryAlias(heard: String, fixed: String) async -> Bool {
        guard LocalGlossaryStore.shared.setAlias(heard: heard, fixed: fixed) else { return false }
        await glossaryDidChange()
        return true
    }

    @discardableResult
    func removeGlossaryAlias(heard: String) async -> Bool {
        guard LocalGlossaryStore.shared.removeAlias(heard: heard) else { return false }
        await glossaryDidChange()
        return true
    }

    /// Gelernte Korrektur vergessen (Alias weg, Begriff bleibt)
    @discardableResult
    func forgetGlossaryAlias(heard: String, fixed: String) async -> Bool {
        await removeGlossaryAlias(heard: heard)
    }

    /// Glossar (Begriffe + Korrekturen) als `glossary.json` sichern, zum Mitnehmen auf einen anderen Mac, ohne Cloud.
    func exportGlossary(to url: URL) -> Bool {
        guard let data = LocalGlossaryStore.exportData(localGlossary) else { return false }
        return (try? data.write(to: url, options: .atomic)) != nil
    }

    /// `glossary.json` einlesen und dazumischen (Bestehendes bleibt). nil = Datei ist kein Glossar.
    func importGlossary(from url: URL) async -> LocalGlossaryStore.MergeResult? {
        guard let data = try? Data(contentsOf: url), let incoming = LocalGlossaryStore.parse(data) else { return nil }
        let result = LocalGlossaryStore.shared.merge(incoming)
        await glossaryDidChange()
        return result
    }

    // MARK: Voice-Snippets

    func reloadSnippets() {
        guard !previewSnippets else { return }
        snippets = SnippetStore.shared.active
    }

    @discardableResult
    func addSnippet(trigger: String, text: String) -> SnippetStore.AddResult {
        let r = SnippetStore.shared.upsert(trigger: trigger, text: text)
        reloadSnippets()
        deviceSync.scheduleSync()
        return r
    }

    func removeSnippet(_ s: Snippet) -> Bool {
        let ok = SnippetStore.shared.remove(id: s.id)
        reloadSnippets()
        deviceSync.scheduleSync()
        return ok
    }

    /// `snippets.json` sichern (mit Löschmarkern, damit ein Abgleich auf dem anderen Gerät Löschungen übernimmt)
    func exportSnippets(to url: URL) -> Bool {
        guard let data = SnippetStore.exportData(SnippetStore.shared.load()) else { return false }
        return (try? data.write(to: url, options: .atomic)) != nil
    }

    func importSnippets(_ file: SnippetFile) -> SnippetStore.MergeResult {
        let r = SnippetStore.shared.merge(file)
        reloadSnippets()
        deviceSync.scheduleSync()
        return r
    }

    private func glossaryDidChange() async {
        await reloadLocalGlossary()
        onGlossaryChanged()
    }
}

/// Pegel 0…1 und ob der Mikrofon-Test läuft
@MainActor
final class MicMeter: ObservableObject {
    @Published var level: Float = 0
    @Published var testing = false
    private var lastFrame: CFTimeInterval = 0

    func push(_ l: Float) {
        let now = CACurrentMediaTime()
        guard now - lastFrame >= 1.0 / 30 else { return }
        lastFrame = now
        level = level * 0.4 + max(0, min(1, l)) * 0.6
    }
}
