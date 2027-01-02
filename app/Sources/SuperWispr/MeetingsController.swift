import AVFoundation
import AppKit
import Foundation
import TellClips
import TellCore
import TellMeetings
import TellMCP

/// Aufnahme-Schicht hinter der Meetings-Ansicht. Echt: `DualTrackCapture` (Mikrofon + Process Tap); im Selftest und
/// beim Rendern eine Attrappe. Gestartet wird nur aus `MeetingsController.start`, also nach einem Klick.
protocol MeetingCapture: AnyObject {
    func start(session: MeetingSessionState) throws
    func restartStalledTrack(_ track: CaptureRouteEvent.Track)
    func stop()
    var markers: [TimelineMarker] { get }
    /// Gerätewechsel je Spur (P0 #2), beliebiger Thread
    var onRouteEvent: (@Sendable (CaptureRouteEvent) -> Void)? { get set }
    /// Optionaler Grund, falls Systemaudio beim Start fehlte und das Meeting nur mit Mikrofon läuft.
    var systemUnavailableReason: String? { get }
}

extension MeetingCapture {
    func restartStalledTrack(_ track: CaptureRouteEvent.Track) {}
    var systemUnavailableReason: String? { nil }
}

@available(macOS 14.2, *)
extension DualTrackCapture: MeetingCapture {}

extension LocalSTT {
    func transcribeMeeting(_ pcm: [Int16], glossary: LocalGlossaryData) async throws -> String {
        let result = try await transcribe(samples: Self.floats(pcm), gate: .postOnly, timestamps: true)
        if result.text.isEmpty {
            let levels = SpeechGate.features(pcm)
            // Einen erkannten kurzen Einwurf auch bei niedriger Konfidenz behalten. Ohne
            // Wortbefund zählen erst anhaltende Sprachpegel als offene Stelle im Transkript.
            if result.gatedText?.isEmpty == false {
                if levels.longestRun < 0.08 { return "" }
            } else if levels.longestRun < SpeechGate.minSeconds || levels.loudSeconds < SpeechGate.minLoudSeconds {
                return ""
            }
        }
        let text = LocalPostprocess.process(result.gatedText ?? result.text, terms: glossary.terms, aliases: glossary.aliases)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw MeetingsError.noTranscript }
        return text
    }
}

enum MeetingsError: LocalizedError {
    case needsNewerMac, noTranscript
    var errorDescription: String? {
        switch self {
        case .needsNewerMac: "Meetings braucht macOS 14.2 oder neuer."
        case .noTranscript: "Sprache konnte nicht erkannt werden."
        }
    }
}

/// Wohin „Exportieren“ schreibt: in den Vault (`02_reference/sources/tell-meetings/`, gleiches Bundle wie Granola),
/// sonst `~/Documents/Tell Meetings`. Wird erst beim ersten Export gesucht und dann gemerkt.
enum MeetingExportLocation {
    static let defaultsKey = "meetingsExportFolder"

    static func detect(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        let docs = home.appendingPathComponent("Documents", isDirectory: true)
        let fm = FileManager.default
        let entries = ((try? fm.contentsOfDirectory(at: docs, includingPropertiesForKeys: nil)) ?? [])
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        if let vault = entries.first(where: { fm.fileExists(atPath: $0.appendingPathComponent("02_reference/sources").path) }) {
            return vault.appendingPathComponent("02_reference/sources/tell-meetings", isDirectory: true)
        }
        return docs.appendingPathComponent("Tell Meetings", isDirectory: true)
    }

    /// Ordner eines früheren Exports. Ohne Export gibt es dort nichts aufzuräumen, also auch keinen Blick nach „Dokumente“:
    /// der löst eine Systemfrage aus und hält Tell an, bis sie beantwortet ist.
    static func known(defaults: UserDefaults = .standard) -> URL? {
        defaults.string(forKey: defaultsKey).flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
    }

    static func folder(defaults: UserDefaults = .standard) -> URL {
        if let known = known(defaults: defaults) { return known }
        let u = detect()
        defaults.set(u.path, forKey: defaultsKey)
        return u
    }
}

/// Zustand der Meetings-Ansicht: Übersicht, ein offenes Meeting (bereit, läuft, fertig), Call-Hinweis, Export.
/// Harte Regel: Nur `start` (Klick auf „Starten“ oder „Notizen starten“) öffnet Mikrofon und Systemaudio.
@MainActor
final class MeetingsController: ObservableObject {
    enum Screen: Equatable { case list, document }
    enum Tab: String, CaseIterable, Identifiable { case notes, enhanced; var id: String { rawValue } }
    /// rechte Schublade (300 pt): Transkript auf Abruf oder der Follow-up-Entwurf; standardmäßig zu
    enum Drawer: Equatable { case transcript, followUp }
    enum ExportState: Equatable { case idle, done(URL), failed(String) }
    enum VideoState: Equatable {
        case off
        case starting
        /// kein eindeutiges Call-Fenster: Mensch wählt (Liste in `videoChoices`)
        case needsWindow
        case recording(window: String)
        /// Video ging nicht (Freigabe fehlt, Fenster weg, …); das Meeting läuft weiter
        case failed(String)
        var isRecording: Bool { if case .recording = self { true } else { false } }
        var isActive: Bool { switch self { case .starting, .needsWindow, .recording: true; default: false } }
    }
    struct VideoInfo: Equatable {
        var bytes: Int64
        var expiresAt: Date?
        var canExportToClips: Bool
        var lockReason: String?
    }

    typealias Transcribe = @Sendable ([Int16]) async throws -> String
    typealias MakeCapture = @MainActor (_ mic: any TrackSink, _ system: any TrackSink) throws -> any MeetingCapture

    // MARK: Zustand für die Ansicht
    @Published var screen: Screen = .list
    @Published private(set) var meeting: Meeting? { didSet { exportAllowed = nil } }
    @Published private(set) var session = MeetingSessionState()
    @Published var mode: RecordingMode = .memoryOnlyTranscript {
        // „Mit Audio“ gewählt: Platz sofort prüfen, damit die Warnung vor dem Start steht (P0 #8)
        didSet { if mode.keepsAudio && !isActive { disk = DiskSpace.evaluate(diskFree()) } }
    }
    @Published private(set) var summary: MeetingSummary?
    @Published private(set) var summarizing = false
    /// Bindet laufende Zusammenfassungen an Meeting und Revision; ein Wechsel verwirft späte Antworten.
    private var summaryGeneration = 0
    @Published var tab: Tab = .notes
    @Published var drawer: Drawer?
    /// Transkript-Schublade offen (alter Name, gleiche Bedeutung)
    var transcriptVisible: Bool {
        get { drawer == .transcript }
        set { drawer = newValue ? .transcript : (drawer == .transcript ? nil : drawer) }
    }
    @Published private(set) var finishing = false
    /// „Pausieren“ ist geklickt, Mikrofon und Systemton sind schon aus, der Text davor wird noch erkannt.
    @Published private(set) var pausing = false
    @Published private var processingStage: String?
    /// während `stop()` angefordertes Löschen (läuft, sobald der Stopp durch ist)
    private var deleteAfterStop: Set<String> = []
    @Published private(set) var exportState: ExportState = .idle
    @Published private(set) var problem: String?
    @Published private(set) var archive: [Meeting] = [] { didSet { cachedSearch = nil } }
    /// erkannter Call: nur ein Vorschlag, startet nie etwas
    @Published private(set) var suggestion: MeetingSuggestion?
    /// Zeitanker je Notizzeile (Editor-Reihenfolge in `noteIDs`)
    @Published private(set) var noteStamps: [String: NoteParagraphs.Stamp] = [:]
    private(set) var noteIDs: [String] = []
    /// zählt hoch, wenn der Editor seinen Inhalt neu aus `meeting.notes` aufbauen soll (anderes Meeting geöffnet)
    @Published private(set) var editorRevision = 0
    /// Beleg angeklickt: dieses Segment im Transkript zeigen und markieren
    @Published var focusedSegment: String?
    /// Transkript ohne vermutetes Echo, nach Zeit sortiert
    @Published private(set) var visibleSegments: [TranscriptSegment] = []
    /// Watchdog je Spur (P0 #1), nur während der Aufnahme
    /// Beide Spuren haben hörbares Signal geliefert und sind weiterhin gesund.
    @Published private(set) var liveSignal = false
    @Published private(set) var micHealth: TrackHealth = .ok
    @Published private(set) var systemHealth: TrackHealth = .ok
    /// Journal (P0 #3): Meeting-Sekunde des letzten dauerhaften Schreibens, nil = noch nichts gesichert
    @Published private(set) var savedThrough: Double?
    @Published private(set) var saveFailed = false
    /// Sekunden Audio, die noch auf die Erkennung warten (größere Spur)
    @Published private(set) var backlog: Double = 0
    /// Hot-Swap (P0 #2): Spuren, deren Gerät gerade neu verbunden wird
    @Published private(set) var reconnecting: Set<CaptureRouteEvent.Track> = []
    /// Speicherplatz-Wächter (P0 #8) am Ziel von Journal und Audio
    @Published private(set) var disk: DiskSpace.State = .unknown
    /// „Mit Audio“ wegen Platzmangel angehalten (Text läuft weiter)
    @Published private(set) var audioHalted = false
    /// Suche „Alle Meetings durchsuchen“ in der Übersicht
    @Published var searchQuery = "" { didSet { cachedSearch = nil } }
    private var cachedSearch: MeetingSearch.Result?
    /// kurz nach dem Klick auf „Marker“: Zeit des Markers (für die Bestätigung im Knopf)
    @Published private(set) var lastMoment: Double?
    /// Call-Spur bleibt still (unter −80 dBFS oder keine Frames), obwohl ein Call Ton liefern sollte (T4)
    @Published private(set) var callSilent = false
    /// Freigabe für den eigenen Agenten (D-006)
    @Published private(set) var agentShare: AgentShareState = .never
    /// Hauptschalter und „alle Meetings lesbar“ (Einstellungen › KI-Agents), gelesen in `refreshShare`
    @Published private(set) var agentsOn = false
    private var agentsReadAll = false, agentExcluded = false
    /// Strengeres Profil gewählt, aber noch nicht überall durchgesetzt (Freigabe, `tell.db`-Kopie, Audio-Ordner).
    /// Solange gesetzt, zeigt die Metazeile keinen bestätigten Schutz, sondern diesen Satz.
    @Published private(set) var protectionPending: String?
    /// Mail-Entwurf nach dem Call (T8), steht in der Schublade
    @Published private(set) var followUp: FollowUpDraft?
    /// Meeting-Sekunde, ab der gerade abgespielt wird (nur „Mit Audio“)
    @Published private(set) var playingFrom: Double?
    /// Beleg-Karte im Dokument (Klick auf Zeile oder Zahl), nil = zu
    @Published private(set) var evidenceFocus: EvidenceFocus?
    /// Meeting-Video (opt-in, nur mit `mode == .consentVideo`): Zustand für Kopf und Video-Zeile
    @Published private(set) var videoState: VideoState = .off
    /// Fenster zur Auswahl, wenn kein Call-Fenster eindeutig war (nie ein stilles Vollbild)
    @Published private(set) var videoChoices: [CallWindowCandidate] = []
    /// Fertiges Video des offenen Meetings (Größe, Ablauf) für die Karte, nil = keins auf der Platte
    @Published private(set) var videoInfo: VideoInfo?
    /// Pegel je Spur für die Mini-Pegel im Kopf (vom Audio-Thread geschrieben, von der Ansicht gelesen)
    let micLevel = MeetingLevel()
    let systemLevel = MeetingLevel()

    // MARK: Abhängigkeiten (im Selftest und Render ersetzt)
    var transcribe: Transcribe = { _ in "" }
    /// Wird direkt vor `makeCapture` aufgerufen (z. B. um den ruhenden Diktat-Vorpuffer kurz zu schließen).
    var onWillStartCapture: (() -> Void)?
    var makeCapture: MakeCapture = MeetingsController.liveCapture
    var now: () -> Date = Date.init
    private var exportAllowed: Bool?
    var archiveStore = MeetingArchive() { didSet { exportAllowed = nil } }
    /// schreibt das Journal während der Aufnahme im Hintergrund (koalesziert, D-022); Stopp, Schützen und Löschen
    /// laufen über `saveNow`/`fence`/`exclusive` in derselben Reihenfolge
    let journalWriter = MeetingJournalWriter()
    /// Fertige Meetings je Profil: Standard in `tell.db` (Geräte-Sync), Lokal (POINT/Kunde) nur in `tell-protected.db`
    var meetingDatabase = MeetingDatabase()
    /// `tell.db` hat sich geändert: Geräte-Sync anstoßen (Lokal-Meetings lösen das nie aus)
    var onSyncableChange: () -> Void = {}
    private var pendingStop: (id: String, summarize: Bool)?
    private var stopSummary: Task<Void, Never>?
    static let stopSaveNotice = "Meeting nicht gesichert. Bitte erneut sichern."
    private var pendingTranscript: String?
    var emitDeletion: (MeetingCleanup.Deletion) -> Void = { WebhookService.shared.emit(.deleted($0)) }
    var emitMeeting: (Meeting, WebhookEvent) -> Void = { WebhookService.shared.emitMeeting($0, event: $1) }
    /// „Enhance“: Apples On-Device-Modell, ohne Modell der deterministische Rückfall (Selftest: `ExtractiveEnricher`)
    var enricher: any NoteEnricher = FoundationModelsEnricher()
    /// Nur Prüfungen und Render-Läufe setzen einen eigenen Ordner
    var exportFolder: (() -> URL)?
    private var knownExportFolder: URL? { exportFolder?() ?? MeetingExportLocation.known() }
    var ownerName = NSFullUserName().isEmpty ? "Ich" : NSFullUserName()
    /// monotone Uhr für den Watchdog (Selftest: virtuelle Uhr)
    var monotonic: @Sendable () -> Double = { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9 }
    /// Freier Platz am Zielvolume (Selftest: steuerbar)
    var diskFree: () -> Int64? = { DiskSpace.free(at: TellHome.url) }
    /// Lokale Spracherkennung bereit? Ohne Modell bleibt Start gesperrt (kein Online-Ersatz, P0 #9).
    var recognitionLoading: () -> Bool = { false }
    var recognitionReady: () -> Bool = { true }
    var defaults: UserDefaults
    /// wird aufgerufen, wenn ein Start aus dem Call-Hinweis das Fenster braucht
    var onOpenWindow: () -> Void = {}
    /// Liefert die Call-Spur gerade Ton? nil = aus der Call-Erkennung (Call-App mit offenem Mikrofon läuft)
    var callAudioExpected: (() -> Bool)?
    /// Freigaben für den eigenen Agenten (Selftest: Temp-Datei)
    var agentShares = AgentShareStore()
    /// Öffnet `mailto:` in der Mail-App. Tell sendet nie selbst.
    var openURL: (URL) -> Bool = { NSWorkspace.shared.open($0) }
    /// Audio-Datei einer Spur (nur „Mit Audio“), nil = kein Audio vorhanden
    var audioFile: @MainActor (Meeting, AudioSource) -> URL? = MeetingsController.consentAudioFile
    /// Abspielen ab Meeting-Sekunde (Selftest: nur zählen, nie Ton)
    var playAudio: @MainActor (URL, Double) -> Bool = MeetingsController.playFromDisk
    /// Datei und Sekunde in der Datei zur Meeting-Sekunde einer Spur (Zeitachse neben der WAV)
    var audioLocation: @MainActor (Meeting, AudioSource, Double) -> (url: URL, offset: Double)? = MeetingsController.consentAudioLocation
    /// Fenster-Liste für das Meeting-Video (Selftest und Render: Attrappe, nie ScreenCaptureKit)
    var listVideoWindows: () async throws -> [CallWindowCandidate] = { try await ScreenCaptureWindowSource.listWindows() }
    /// Video-Aufnahme anlegen (Selftest: Attrappe)
    var makeVideoRecorder: @MainActor (URL, CallWindowCandidate, MeetingVideoAudioTap, MeetingVideoAudioTap) throws -> MeetingVideoRecorder = {
        try MeetingVideoRecorder(directory: $0, window: $1, tapMic: $2, tapSystem: $3)   // echte Quelle: ScreenCaptureKit
    }
    /// Clip-Speicher für „In TellClips öffnen“ (Selftest: Temp-Ordner)
    var clipStore: ClipStore = .standard
    /// Clip aus dem Meeting-Video ist im Verlauf (Verlauf neu laden)
    var onClipImported: (ClipPackage) -> Void = { _ in }
    /// ⌘Q wartet höchstens so lange auf die laufende Erkennung und den RAM-Puffer, der Rest bleibt als Lücke sichtbar
    var terminationLimit: Double = 8
    var stopRecognitionLimit: Double = 120
    /// So lange warten „Pausieren“ und „Stoppen“ auf einen abgebrochenen Videostart. Hängt macOS dabei, geht der Text vor.
    static let videoStartLimit = 2.0
    var chunkLimitMS = 8_000.0
    private var lastRestart: [CaptureRouteEvent.Track: Double] = [:]

    // MARK: Laufende Aufnahme
    private var capture: (any MeetingCapture)?
    private var micDictationGate: MeetingDictationGate?
    /// Token eines laufenden Diktats: startet ein Meeting währenddessen, ist seine Mikrofonspur sofort still.
    private var dictationExclusionToken: Int?
    private var micBuffer: MemoryOnlyAudioBuffer?
    private var systemBuffer: MemoryOnlyAudioBuffer?
    private var spools: [ConsentAudioSink] = []
    private var openSinks: [MeteredSink] = []
    /// Meeting-Sekunde, an der die laufende Aufnahme beginnt: 0 beim Start, nach „Fortsetzen“ später
    private var captureStart = 0.0
    /// Spuren, deren Zeitachse vor der letzten Pause nicht gesichert wurde. Ihre Dateien sind geschlossen, die Marke bleibt.
    private var earlierTimelineFailures: [TimelineMarker] = []
    /// Die beendete Aufnahme war kürzer als die Ausfallgrenze: Fehlender Ton ist dann kein Ausfall.
    private var captureWasBrief = false
    private let videoTapMic = MeetingVideoAudioTap(source: .microphone)
    private let videoTapSystem = MeetingVideoAudioTap(source: .system)
    private var videoRecorder: MeetingVideoRecorder?
    private weak var startingVideoRecorder: MeetingVideoRecorder?
    private var videoStartTask: Task<Void, Never>?
    private var videoFinish: Task<Void, Never>?
    /// Call-App, die beim Start erkannt war (Hinweis für die Fenster-Wahl)
    private var videoHintBundle: String?
    /// Modus vor dem Video-Opt-in, damit „Video aus“ zurückführt (Text oder Audio)
    private var modeBeforeVideo: RecordingMode = .memoryOnlyTranscript
    private var pump: Task<Void, Never>?
    private var journal: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    private var micMeter: TrackMeter?
    private var systemMeter: TrackMeter?
    /// ungesicherte Änderung seit (monotone Sekunde)
    private var dirtySince: Double?
    /// Hintergrund-Write unterwegs: ältester darin enthaltener ungesicherter Stand und letzte Ticket-Nummer
    private var inFlightSince: Double?
    private var journalTicket = 0
    private var segmentCounter = 0
    private var noteCounter = 0
    private var dismissedCall: MeetingSuggestion?
    /// Call-Erkennung und Kalender liefern getrennt, `suggestion` ist ihre Vereinigung
    private var callSuggestion: MeetingSuggestion?
    private var upcomingEvent: CalendarEventCandidate?
    /// weggeklickte oder schon mitgeschriebene Termine (je Termin-ID nie zweimal)
    private var dismissedEvents: Set<String> = []
    private var detectionTimer: Timer?
    private var callDetectionActive = false
    private var currentDetectionInterval: TimeInterval = CallDetectionCadence.idleInterval
    private var lastDetectionPollUptime: Double = -.infinity
    private var callDetectionObservers: [any NSObjectProtocol] = []
    private var detecting = false
    private var swaps = HotSwapTracker()
    private var watchdogTicks = 0
    /// Call-App mit offenem Mikrofon erkannt, während die Aufnahme läuft
    private(set) var callAppActive = false
    /// so lange darf die Call-Spur still sein, bevor `Call` orange wird
    static let callSilenceAfter = 20.0
    let cutter: PauseCutter = .meeting
    /// so oft schreibt das Journal höchstens (Änderungen sind spätestens nach 5 s dauerhaft)
    static let journalInterval: Duration = .seconds(1)
    /// ab so viel wartendem Audio zeigt die Ansicht „Text hängt … zurück“
    static let backlogWarning = 7.0
    /// so viele Erkennungsaufrufe liefen (Selftest)
    private(set) var transcribeCalls = 0

    static let profiles: [MeetingPrivacyProfile] = MeetingPrivacyProfile.publicCases

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var profile: MeetingPrivacyProfile {
        meeting?.profile ?? (MeetingPrivacyProfile(rawValue: defaults.string(forKey: "meetingsProfile") ?? "") ?? .point).publicNormalized
    }
    var isRecording: Bool { session.isRecording }
    var isPaused: Bool { session.isPaused }
    /// Aufnahme läuft oder ist pausiert: Das Meeting bleibt offen, ein zweites startet nicht.
    var isActive: Bool { session.isActive }
    var isFinished: Bool { session.phase == .finished }
    var startedAt: Date? { isActive || isFinished ? meeting?.startedAt : nil }

    /// Meeting-Sekunde jetzt (vor dem Start 0, nach dem Ende die Dauer)
    var elapsed: Double {
        guard let m = meeting, let s = startedAt else { return 0 }
        return max(0, (m.endedAt ?? now()).timeIntervalSince(s))
    }

    /// Aufgenommene Zeit ohne die Pausen, für die Uhr im Kopf und die Dauer danach
    var recorded: Double { meeting?.recorded(until: elapsed) ?? 0 }

    /// Löschen und nachträgliches Schützen über alle Ablagen, mit dauerhafter Nacharbeit (`MeetingCleanup`)
    var cleanup: MeetingCleanup {
        MeetingCleanup(archive: archiveStore, database: meetingDatabase, shares: agentShares, audioRoot: Self.audioRoot,
                       wholeArea: { AgentGate.load().agents.meetings == .on })
    }

    /// Übersicht ohne Meetings, deren Löschen noch nachgeholt wird (sie gelten als gelöscht)
    func reloadArchive() {
        writebackRefresh?.cancel()
        exportAllowed = nil
        let gone = cleanup.pendingDeletes()
        archive = archiveStore.load().filter { !gone.contains($0.id) }
    }

    /// Beim Start der App: Klartext-Journale aus Phase 2 verschlüsseln, abgebrochene Meetings wiederherstellen
    /// (Profil bleibt gebunden), Audio-Fristen anwenden.
    @discardableResult
    func recoverAfterLaunch() -> [Meeting] {
        let migrated = archiveStore.migrateLegacy()
        if migrated > 0 { NSLog("Tell Meetings: %d Journale verschlüsselt", migrated) }
        // offene Löschungen und Schutz-Umzüge zuerst: ein halb gelöschtes Meeting darf nicht zurück in `tell.db`
        let retried = cleanup.retryPending(except: isActive ? meeting?.id : nil)
        if retried.values.contains(where: \.standardChanged) { onSyncableChange() }
        if let left = retried.first(where: { !$0.value.ok }) {
            NSLog("Tell Meetings: Nacharbeit für %@ noch offen (%@)", left.key, left.value.failed.map(\.rawValue).joined(separator: ", "))
        }
        let r = archiveStore.recover(except: isActive ? meeting?.id : nil)
        sweepExpiredVideos()
        reloadArchive()
        // fertige Meetings in die Datenbank ihres Profils (idempotent, schreibt nur Änderungen). Offene Nacharbeit
        // (Schützen, Sync-Löschen) bleibt draußen: ein altes Privat-Journal käme sonst zurück nach `tell.db`.
        // Aufgabenliste unlesbar: Spiegeln ganz aussetzen (nie als „nichts offen“ werten).
        guard let held = try? cleanup.heldFromMirroring() else {
            NSLog("Tell Meetings: Nacharbeitsliste unlesbar, Spiegeln in die Datenbank ausgesetzt")
            return r
        }
        for m in archive where m.endedAt != nil && !held.contains(m.id) { mirror(m) }
        return r
    }

    /// Fertiges Meeting in `tell.db` bzw. `tell-protected.db` spiegeln. Das Journal bleibt die Quelle; scheitert die
    /// Datenbank, geht nichts verloren (nächster Start holt es nach).
    private func mirror(_ m: Meeting) {
        guard m.endedAt != nil else { return }
        do {
            if try meetingDatabase.save(m) { onSyncableChange() }
        } catch {
            NSLog("Tell Meetings: Datenbank nicht geschrieben (%@)", String(describing: error))
        }
    }

    /// Sync-Löschen dauerhaft merken (DeviceSync ruft das in der Transaktion vor dem Commit auf)
    func recordSyncDeletes(_ ids: [String]) throws {
        try cleanup.recordSyncDeletes(ids, exportFolder: knownExportFolder)
    }

    /// Geräte-Sync hat Standard-Meetings in `tell.db` geändert: ins Journal übernehmen. Das laufende (oder gerade
    /// stoppende) Meeting und ein offenes Dokument mit ungesicherter Änderung bleiben unberührt (sie gehen mit der
    /// nächsten Runde zurück). Gelöscht heißt hier dasselbe wie beim Löschen von Hand (Freigabe, Audio, Export,
    /// Journal), aber erst nach der Schutzprüfung: lokal POINT/Kunde (Journal, `tell-protected.db`, offenes Schützen)
    /// bleibt, nicht prüfbar (Journal unlesbar) wird aufgeschoben. Auch liegengebliebene Sync-Löschungen laufen hier.
    func applySynced(upserted: [String], deleted: [String]) {
        let busy = isActive || finishing || dirtySince != nil || inFlightSince != nil || retranscribing ? meeting?.id : nil
        let c = cleanup
        let queued = c.pending().filter { $0.kind == .syncDelete }.map(\.meetingID)
        for id in Set(deleted + queued).sorted() where id != busy && MeetingID.isSafe(id) {
            // Schutzprüfung und Löschen ohne Hintergrund-Write dazwischen; gelöscht heißt danach gesperrt
            let (verdict, o) = journalWriter.exclusive {
                c.applySyncDelete(id, exportFolder: knownExportFolder) { if meeting?.id == id { close() } }
            }
            if verdict == .proceed { journalWriter.fence(id) }
            if o.standardChanged { onSyncableChange() }
            if verdict == .unverifiable { NSLog("Tell Meetings: Sync-Löschen von %@ aufgeschoben (Schutz nicht prüfbar)", id) }
            if !o.ok { NSLog("Tell Meetings: Sync-Löschen von %@ unvollständig, wird nachgeholt", id) }
        }
        // Aufgabenliste unlesbar: nichts aus `tell.db` ins Journal übernehmen (kommt mit der nächsten Runde wieder)
        let held = (try? c.heldFromMirroring()) ?? Set(upserted)
        for id in upserted where id != busy && MeetingID.isSafe(id) && !held.contains(id) {
            guard let m = try? meetingDatabase.meeting(id), journalWriter.saveNow(m, archive: archiveStore) else { continue }
            if m.endedAt != nil {
                emitMeeting(m, .meetingCompleted)
                if m.resultNotice?.phase == .ready { emitMeeting(m, .transcriptReady) }
            }
            if meeting?.id == id, screen == .document, !finishing { open(m) }
        }
        reloadArchive()
    }

    // MARK: Meeting anlegen, öffnen, schließen

    /// Vorbereitetes, nie gestartetes Meeting: Titel und Stichpunkte, die jemand schon getippt hat
    private struct Draft {
        var meeting: Meeting
        var noteIDs: [String], noteStamps: [String: NoteParagraphs.Stamp], noteCounter: Int
    }
    private var draft: Draft?

    /// Jede Erkennungsgeneration gehört zu genau einer Aufnahme; späte Antworten landen nie in einem anderen Meeting.
    private var recognitionGeneration = 0
    /// Während des Abschlusses bleibt das Meeting fest; ein Deep-Link auf B öffnet erst danach.
    static let finishingNotice = "Das Meeting wird noch abgeschlossen. Gleich kannst du öffnen."
    static let pausedNotice = "Dieses Meeting ist pausiert. Stoppe es, bevor du ein neues startest."

    private func clearSummary() {
        summaryGeneration += 1
        summary = nil
        summarizing = false
    }

    private func keepDraft() {
        guard let m = meeting, session.phase == .idle else { return }
        let empty = m.title.isEmpty && notes.allSatisfy { $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        draft = empty ? nil : Draft(meeting: m, noteIDs: noteIDs, noteStamps: noteStamps, noteCounter: noteCounter)
    }

    /// Knopf „Neues Meeting“: Eine angefangene Vorbereitung geht weiter, statt still zu verschwinden.
    func newMeetingOrDraft() {
        guard !finishing else { problem = Self.finishingNotice; return }
        guard pendingStop == nil else { holdUnsaved(Self.stopSaveNotice); return }
        newMeeting()
        guard !isActive, let d = draft else { return }
        draft = nil
        var m = d.meeting
        if AgentPrivacyStore().load().deviceOnly, !m.profile.isLocalOnly { m.profile = .kunde }
        meeting = m
        noteIDs = d.noteIDs; noteStamps = d.noteStamps; noteCounter = d.noteCounter
        editorRevision += 1
        refreshShare()
    }

    func newMeeting() {
        guard pendingStop == nil else { holdUnsaved(Self.stopSaveNotice); return }
        guard !isActive, !finishing else {
            if finishing { problem = Self.finishingNotice }
            if isActive { screen = .document }
            if isPaused { problem = Self.pausedNotice }
            return
        }
        cancelRetranscribe()
        keepDraft()
        let p = AgentPrivacyStore().load().deviceOnly && !profile.isLocalOnly ? MeetingPrivacyProfile.kunde : profile
        let owner = Attendee(name: ownerName)
        meeting = Meeting(id: Self.makeID(), title: "", startedAt: now(), profile: p, consent: .memoryOnly,
                          owner: owner, attendees: [owner])
        session = MeetingSessionState()
        clearSummary()
        focusedSegment = nil
        followUp = nil
        drawer = nil
        evidenceFocus = nil
        tab = .notes
        exportState = .idle
        problem = nil
        protectionPending = nil
        videoState = .off; videoChoices = []; videoInfo = nil
        if mode.recordsVideo { mode = modeBeforeVideo }   // Video ist nie vorbelegt: jedes Meeting entscheidet neu
        noticeCopiedAt = nil
        noteIDs = []; noteStamps = [:]; noteCounter = 0; segmentCounter = 0
        visibleSegments = []
        editorRevision += 1
        refreshShare()
        screen = .document
    }

    func open(_ m: Meeting) {
        guard pendingStop == nil else { holdUnsaved(Self.stopSaveNotice); return }
        guard !isActive, !finishing else {
            if finishing { problem = Self.finishingNotice }
            return
        }
        if retranscribingMeetingID != m.id { cancelRetranscribe() }
        keepDraft()
        meeting = m
        meeting?.markMetadataSaved()
        clearSummary()
        focusedSegment = nil
        followUp = nil
        drawer = nil
        evidenceFocus = nil
        stopPlayback()
        var s = MeetingSessionState()
        try? s.userStarted(consent: .memoryOnly)   // nur Zustand „fertig“ herstellen, es läuft nichts
        s.userStopped()
        session = s
        mode = m.consent.mode
        noteIDs = m.notes.map(\.id)
        noteStamps = Dictionary(uniqueKeysWithValues: m.notes.map { ($0.id, NoteParagraphs.Stamp(typedAt: $0.typedAtOffset, editedAt: $0.editedAtOffset, text: $0.text)) })
        noteCounter = m.notes.count + 1
        exportState = .idle
        problem = nil
        protectionPending = cleanup.pending().contains { $0.meetingID == m.id && $0.kind == .protect }
            ? Self.protectionNotice(failed: []) : nil
        refreshSegments()
        refreshAudioState()
        editorRevision += 1
        tab = .enhanced
        refreshShare()
        screen = .document
        summary = m.cachedSummary
        if summary == nil {
            Task { [weak self] in
                guard self?.meeting?.id == m.id, self?.summary == nil else { return }
                await self?.refreshSummary(saveImmediately: false)
            }
        }
    }

    /// Zur Übersicht. Ungesicherter Stand (gescheitertes Sichern oder ungesicherte Änderung): nur nach erfolgreichem
    /// `commit`, sonst bleibt das Meeting offen und „Erneut sichern“ sichtbar.
    func showList() {
        guard !isActive else { return }
        if finishing { problem = Self.finishingNotice; return }
        if let m = meeting, isFinished {
            if saveFailed || dirtySince != nil || inFlightSince != nil {
                guard commit() else { holdUnsaved(Self.leaveUnsavedNotice); return }
            } else if let saved = archiveStore.meeting(m.id) { mirror(saved) }
        }
        sweepExpiredVideos()
        if let m = meeting, isFinished, let i = archive.firstIndex(where: { $0.id == m.id }) {
            archive[i] = m
        }
        refreshWriteback()
        screen = .list
    }

    /// Meeting bleibt offen, die Schublade mit „Erneut sichern“ ist sichtbar
    private func holdUnsaved(_ notice: String) {
        screen = .document
        drawer = .transcript
        problem = notice
    }

    static let leaveUnsavedNotice = "Das Meeting ist noch nicht gesichert. Tippe auf Erneut sichern."
    static let quitUnsavedNotice = "Tell bleibt offen, weil das Meeting noch nicht gesichert ist. Tippe auf Erneut sichern."

    /// Löschen heißt überall weg: Agenten-Freigabe (zuerst, damit kein Abruf mehr durchkommt), beide Datenbanken
    /// (Text genullt), Journal, Audio unter jedem Profil und das exportierte Bundle. Ein offenes Meeting wird vorher
    /// geschlossen (sonst sicherte „Zur Übersicht“ es neu). Gescheiterte Schritte bleiben als Aufgabe und laufen beim
    /// nächsten Start erneut; „gelöscht“ gilt erst, wenn alles bestätigt ist.
    @discardableResult
    func delete(_ m: Meeting) -> Bool {
        guard !(isActive && meeting?.id == m.id) else {
            problem = "Ein laufendes Meeting lässt sich erst nach dem Stoppen löschen."
            return false
        }
        // Während der Erkennung erst den Stopp abschließen. Kein Spiegeln oder Versand vor dem Löschen.
        if finishing, meeting?.id == m.id {
            deleteAfterStop.insert(m.id)
            problem = "Wird gelöscht, sobald das Meeting fertig gestoppt ist."
            return false
        }
        if retranscribingMeetingID == m.id { cancelRetranscribe() }
        if meeting?.id == m.id {
            pendingStop = nil
            pendingTranscript = nil
            deleteAfterStop.remove(m.id)
            close()
        }
        // ein laufender Hintergrund-Write ist danach fertig, jeder spätere für diese ID verworfen (nie wiederbelebt)
        journalWriter.fence(m.id)
        let o = journalWriter.exclusive { cleanup.delete(m.id, exportFolder: knownExportFolder) }
        if let proof = o.deletion { emitDeletion(proof) }
        if o.standardChanged { onSyncableChange() }
        reloadArchive()
        guard o.ok else {
            problem = "Meeting nicht vollständig gelöscht (\(Self.stepNames(o.failed))). Tell versucht es beim nächsten Start erneut."
            return false
        }
        return true
    }

    /// Offenes (fertiges) Meeting schließen, ohne es noch einmal zu sichern
    private func close() {
        stopPlayback()
        cancelRetranscribe()
        meeting = nil
        audioAvailable = false; audioSummary = .none; videoInfo = nil
        session = MeetingSessionState()
        clearSummary()
        focusedSegment = nil
        followUp = nil
        drawer = nil
        evidenceFocus = nil
        exportState = .idle
        protectionPending = nil
        dirtySince = nil
        inFlightSince = nil
        noteIDs = []; noteStamps = [:]
        visibleSegments = []
        editorRevision += 1
        refreshShare()
        screen = .list
    }

    static func stepNames(_ steps: [MeetingCleanup.Step]) -> String {
        steps.map { step -> String in
            switch step {
            case .share: "Agenten-Freigabe"
            case .database: "Datenbank"
            case .journal: "Journal"
            case .audio: "Audio"
            case .export: "Export"
            }
        }.joined(separator: ", ")
    }

    /// Teilnehmer aus dem Kalender (Empfänger des Follow-ups)
    func setAttendees(_ a: [Attendee], calendarTitle: String? = nil) {
        guard var m = meeting else { return }
        m.attendees = [m.owner] + a.filter { $0 != m.owner }
        if let calendarTitle { m.calendarEventTitle = calendarTitle }
        meeting = m
        if isActive || isFinished { markDirty() }
    }

    private var writebackRefresh: Task<Void, Never>?

    func refreshWriteback() {
        writebackRefresh?.cancel()
        let cleanup = cleanup
        writebackRefresh = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            let ticket = self?.journalTicket
            let loaded = await Task.detached(priority: .utility) {
                let gone = cleanup.pendingDeletes()
                return cleanup.archive.load().filter { !gone.contains($0.id) }
            }.value
            guard !Task.isCancelled, let self else { return }
            guard ticket == journalTicket else {
                refreshWriteback()
                return
            }
            exportAllowed = nil
            archive = loaded
            guard isFinished, var current = meeting,
                  let saved = loaded.first(where: { $0.id == current.id }),
                  current.profile == saved.profile, saved.agentRevision != nil,
                  current.agentRevision != saved.agentRevision else { return }
            current.adoptWriteback(from: saved)
            meeting = current
        }
    }

    func setOrganization(folders: String, tags: String) {
        guard isFinished, var m = meeting else { return }
        m.folders = folders.components(separatedBy: ",")
        m.tags = tags.components(separatedBy: ",")
        guard m.folders != meeting?.folders || m.tags != meeting?.tags else { return }
        meeting = m
        markDirty()
        if commit() { emitMeeting(m, .meetingUpdated) }
    }

    func setTitle(_ t: String) {
        guard meeting?.title != t else { return }
        meeting?.title = t
        if isActive || isFinished { markDirty() }
        if isFinished { commit() }
    }

    /// Offenen Punkt abhaken oder wieder öffnen, sofort gesichert
    func toggleDone(_ key: String) {
        guard isFinished, meeting != nil else { return }
        var done = meeting?.doneItems ?? []
        if let i = done.firstIndex(of: key) { done.remove(at: i) } else { done.append(key) }
        meeting?.doneItems = done.isEmpty ? nil : done
        commit()
    }

    /// Vor dem Start frei wählbar, während der Aufnahme und danach nur strenger (nie POINT → Privat).
    /// Strenger während oder nach der Aufnahme (Privat → POINT/Kunde) wirkt sofort und überall gleich: Freigabe
    /// widerrufen, Journal mit dem Profil sichern, `tell.db`-Kopie raus (fertig: Fassung in `tell-protected.db`, der
    /// Sync verteilt das Löschen), Audio in den Ordner des Profils (läuft die Aufnahme noch: nach dem Stopp).
    /// Scheitert ein Schritt, bleibt er als Aufgabe und die Metazeile sagt, dass der Schutz noch nicht steht.
    func setProfile(_ p: MeetingPrivacyProfile) {
        guard p.isLocalOnly || !AgentPrivacyStore().load().deviceOnly else { return }
        guard var m = meeting else { return }
        let from = m.profile
        if isActive || isFinished {
            guard m.changeProfile(to: p) else { return }
        } else {
            m.profile = p
        }
        meeting = m
        defaults.set(p.rawValue, forKey: "meetingsProfile")
        // POINT/Kunde: kein Video. Vor dem Start fällt der Opt-in zurück, im Meeting endet das Video sofort (Datei bleibt lokal)
        if !p.allowsMeetingVideo {
            if !isActive, !isFinished, mode.recordsVideo { mode = modeBeforeVideo }
            if isRecording, videoState.isActive { Task { await finishVideo(reason: "Das Profil \(p.shortTitle) erlaubt kein Bild.") } }
        }
        guard isActive || isFinished, from != m.profile else { return }
        if isActive { m.notes = notes }
        markDirty()
        let saved = commit()   // synchron nach allen älteren Hintergrund-Writes (`saveNow`)
        let o = journalWriter.exclusive { cleanup.protect(m, audioReady: !isRecording && spools.isEmpty, now: now()) }
        refreshShare()
        refreshAudioState()
        if o.standardChanged { onSyncableChange() }
        let failed = o.failed + (saved ? [] : [.journal])
        if failed.isEmpty, !o.pendingNotSaved {
            protectionPending = o.deferred.isEmpty ? nil : Self.protectionNotice(failed: [], deferredAudio: true)
        } else {
            protectionPending = Self.protectionNotice(failed: failed)
            problem = protectionPending
        }
    }

    static func protectionNotice(failed: [MeetingCleanup.Step], deferredAudio: Bool = false) -> String {
        if deferredAudio { return "Geschützt, Audio zieht nach dem Stopp um" }
        if failed.isEmpty { return "Schutz wird noch angewendet" }
        return "Schutz noch nicht vollständig (\(stepNames(failed))), Tell versucht es erneut"
    }

    func canChoose(_ p: MeetingPrivacyProfile) -> Bool {
        if !p.isLocalOnly, AgentPrivacyStore().load().deviceOnly { return false }
        guard let m = meeting, isActive || isFinished else { return true }
        return m.profile.canChange(to: p)
    }

    var canCopyNotes: Bool {
        guard !profile.isLocalOnly, !AgentPrivacyStore().load().deviceOnly else { return false }
        return !isFinished || canExportMeeting
    }

    var canExportMeeting: Bool {
        guard let m = meeting, isFinished, !saveFailed, protectionPending == nil,
              !AgentPrivacyStore().load().deviceOnly, AgentShareStore.canShare(m) else { return false }
        if let exportAllowed { return exportAllowed }
        let allowed = exportIsCurrent(m.id)
        exportAllowed = allowed
        return allowed
    }

    /// zuletzt kopierter § 201-StGB-Hinweis vor dem Start (für Einwilligungsprotokoll)
    private var noticeCopiedAt: Date?

    var noticeText: String { ConsentNotice.chatText(mode: mode, profile: profile) }

    func copyNotice(to pb: NSPasteboard = .general) {
        pb.clearContents()
        pb.setString(noticeText, forType: .string)
        noticeCopiedAt = now()
    }

    // MARK: Start und Stopp (nur auf Klick)

    /// `channel` braucht nur „Mit Audio“: wie die anderen zugestimmt haben.
    @discardableResult
    func start(consentChannel channel: ConsentRecord.Channel? = nil) -> Bool {
        guard pendingStop == nil else { holdUnsaved(Self.stopSaveNotice); return false }
        guard !finishing else {
            problem = Self.finishingNotice
            return false
        }
        guard !isPaused else {
            problem = Self.pausedNotice
            return false
        }
        cancelRetranscribe()
        if meeting == nil || isFinished { newMeeting() }
        guard var m = meeting, !isActive else { return false }
        if AgentPrivacyStore().load().deviceOnly, !m.profile.isLocalOnly {
            m.profile = .kunde
            meeting = m
        }
        let consent: ConsentRecord
        switch mode {
        case .memoryOnlyTranscript:
            let given = channel != nil ? now() : noticeCopiedAt
            let by: ConsentRecord.Channel = channel ?? (noticeCopiedAt != nil ? .chat : .none)
            consent = ConsentRecord(mode: .memoryOnlyTranscript, givenAt: given, by: by, noticeText: noticeText)
        case .consentAudio, .consentVideo:
            consent = ConsentRecord(mode: mode, givenAt: channel == nil ? nil : now(), by: channel ?? .none, noticeText: noticeText)
        }
        var s = session
        do { try s.userStarted(consent: consent) } catch {
            problem = consent.mode.recordsVideo ? "Mit Bild und Ton geht nur, wenn alle zugestimmt haben."
                                                : "Mit Audio geht nur, wenn alle zugestimmt haben."
            return false
        }
        // Video nie in Profilen ohne Video-Erlaubnis (POINT/Kunde): kein stilles Herabstufen, der Start wird abgelehnt
        if consent.mode.recordsVideo, !m.profile.allowsMeetingVideo {
            problem = "Video gibt es nur im Profil Standard. \(m.profile.shortTitle) bleibt ohne Bild."
            return false
        }
        guard readyToRecord(consent.mode) else { return false }
        m.consent = consent
        guard let tracks = makeTracks(for: m, at: 0) else { return false }
        m.startedAt = now()
        m.endedAt = nil
        m.resultNotice = nil
        m.notes = notes
        m.clearVideo()
        m.videoRetentionDays = consent.mode.recordsVideo ? MeetingVideo.defaultRetentionDays : nil
        // Ohne gesicherte ID, Einwilligung und Profil ließen sich verwaiste Dateien nicht zuordnen.
        guard journalWriter.exclusive({ !journalWriter.isFenced(m.id) && archiveStore.begin(m) }) else {
            discardSpools()
            problem = "Aufnahme nicht gestartet. Tell konnte das Meeting nicht sichern."
            return false
        }
        guard let cap = openCapture(tracks, meetingID: m.id, session: s) else {
            do { try journalWriter.exclusive { try archiveStore.remove(m.id) } }
            catch {
                problem = "Start fehlgeschlagen. Der leere Eintrag ließ sich nicht entfernen."
                if meeting?.id == m.id { meeting = nil }
            }
            return false
        }
        meeting = m
        problem = cap.systemUnavailableReason.map { Self.describeSystemUnavailable($0) }
        videoInfo = nil
        videoState = .off
        videoChoices = []
        videoHintBundle = suggestion?.bundleID
        // der Termin, zu dem gerade mitgeschrieben wird, meldet sich nach dem Stopp nicht noch einmal
        if let e = upcomingEvent { dismissedEvents.insert(e.id) }
        upcomingEvent = nil
        callSuggestion = nil
        suggestion = nil
        drawer = nil
        followUp = nil
        evidenceFocus = nil
        lastMoment = nil
        tab = .notes
        savedThrough = 0; saveFailed = false
        dirtySince = nil; inFlightSince = nil
        journalTicket += 1
        run(tracks, capture: cap, session: s)
        journal = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.journalInterval)
                guard let self, self.isActive else { return }
                if self.dirtySince != nil { self.commitInBackground() }
            }
        }
        // Video: Meeting läuft schon; Fehler hier betreffen nur das Video
        if consent.mode.recordsVideo { beginVideo() }
        if draft?.meeting.id == meeting?.id { draft = nil }
        if let started = meeting {
            emitMeeting(started, .meetingCreated)
            emitMeeting(started, .meetingStarted)
        }
        return true
    }

    /// Erkennung bereit und genug Platz für Journal und Audio (P0 #8)? Sonst nennt `problem` den Grund.
    private func readyToRecord(_ mode: RecordingMode) -> Bool {
        guard recognitionReady() || recognitionLoading() else {
            problem = "Die Spracherkennung lädt noch. Gleich kannst du starten."
            return false
        }
        disk = DiskSpace.evaluate(diskFree())
        if case .critical(let b) = disk {
            problem = mode.keepsAudio && !isPaused
                ? "Zu wenig Speicher für Audio (\(DiskSpace.label(b))). Wähle Nur Text oder mach Platz frei."
                : "Speicher fast voll (\(DiskSpace.label(b))). Mach Platz frei, damit Notizen gesichert werden."
            return false
        }
        return true
    }

    /// Puffer, Messung und Senken einer Aufnahme. Start und jedes „Fortsetzen“ bekommen eigene.
    private struct Tracks {
        let start: Double
        let micBuffer, systemBuffer: MemoryOnlyAudioBuffer
        let micMeter, systemMeter: TrackMeter
        let micGate: MeetingDictationGate
        let mic, system: MeteredSink
    }

    private func makeTracks(for m: Meeting, at start: Double) -> Tracks? {
        // Zwei Minuten je Spur (zusammen 7,7 MB PCM). Die Erkennung liest weiterhin kurze Stücke.
        let mic = MemoryOnlyAudioBuffer(blockSeconds: 12, capacitySeconds: 120)
        let system = MemoryOnlyAudioBuffer(blockSeconds: 12, capacitySeconds: 120)
        let t0 = monotonic()
        let mMeter = TrackMeter(startedAt: t0), sMeter = TrackMeter(startedAt: t0)
        var micSink: any TrackSink = mic, systemSink: any TrackSink = system
        let consent = m.consent
        spools = []
        if consent.mode.keepsAudio {
            do {
                let dir = Self.audioDirectory(profile: m.profile, meetingID: m.id)
                let a = try ConsentAudioSink(directory: dir.appendingPathComponent("mic", isDirectory: true), consent: consent)
                spools = [a]
                let b = try ConsentAudioSink(directory: dir.appendingPathComponent("system", isDirectory: true), consent: consent)
                spools.append(b)
                micSink = TeeSink(mic, a); systemSink = TeeSink(system, b)
                // Zweig für das Video: tut nichts, bis ein Video läuft
                if consent.mode.recordsVideo { micSink = TeeSink(micSink, videoTapMic); systemSink = TeeSink(systemSink, videoTapSystem) }
            } catch {
                discardSpools()
                problem = "Audio-Ordner ließ sich nicht anlegen."
                return nil
            }
        }
        micLevel.reset(); systemLevel.reset()
        let micGate = MeetingDictationGate(micSink)
        if let token = dictationExclusionToken { micGate.begin(token) }
        return Tracks(
            start: start, micBuffer: mic, systemBuffer: system, micMeter: mMeter, systemMeter: sMeter, micGate: micGate,
            mic: MeteredSink(MeetingLevelTap(micGate, level: micLevel, clock: monotonic), meter: mMeter, start: start, clock: monotonic),
            system: MeteredSink(MeetingLevelTap(systemSink, level: systemLevel, clock: monotonic), meter: sMeter, start: start, clock: monotonic))
    }

    /// Mikrofon und Systemton öffnen. Scheitert das, bleiben keine Dateien dieser Aufnahme liegen.
    private func openCapture(_ tracks: Tracks, meetingID: String, session s: MeetingSessionState) -> (any MeetingCapture)? {
        do {
            onWillStartCapture?()
            let cap = try makeCapture(tracks.mic, tracks.system)
            let generation = recognitionGeneration + 1
            cap.onRouteEvent = { [weak self] e in
                Task { @MainActor in
                    // Eine Meldung von vor der Pause gehört nicht in die nächste Aufnahme.
                    guard let self, self.meeting?.id == meetingID, self.recognitionGeneration == generation else { return }
                    var e = e
                    e.t += tracks.start
                    self.handleRoute(e)
                }
            }
            try cap.start(session: s)
            return cap
        } catch {
            discardSpools()
            problem = Self.describe(error)
            return nil
        }
    }

    private func run(_ tracks: Tracks, capture cap: any MeetingCapture, session s: MeetingSessionState) {
        recognitionGeneration += 1
        recognizing = [:]
        session = s
        capture = cap
        captureStart = tracks.start
        earlierTimelineFailures = [.microphone, .system].map(MeetingAudioRecovery.timelineFailure)
            .filter { meeting?.markers.contains($0) == true }
        openSinks = [tracks.mic, tracks.system]
        lastRestart = [:]
        lastTextGap = [:]
        micDictationGate = tracks.micGate
        micBuffer = tracks.micBuffer; systemBuffer = tracks.systemBuffer
        micMeter = tracks.micMeter
        systemMeter = cap.systemUnavailableReason == nil ? tracks.systemMeter : nil
        if systemMeter == nil, spools.count == 2 { spools.removeLast().discard() }
        micHealth = .ok; systemHealth = .ok
        liveSignal = false
        callSilent = false
        reconnecting = []
        swaps = HotSwapTracker()
        audioHalted = false
        watchdogTicks = 0
        pump = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, self.isRecording else { return }
                await self.drain(force: false)
            }
        }
        // eigener Takt, unabhängig von der Erkennung (die kann hängen)
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self, self.isRecording else { return }
                self.checkTracks()
            }
        }
    }

    // MARK: Pause

    /// Mikrofon und Systemton gehen sofort aus. Was davor gesagt wurde, wird noch erkannt und gesichert, dann ist der
    /// RAM leer. Notizen und Transkript bleiben bedienbar, das Meeting bleibt offen.
    func pause() async {
        guard !finishing, let meetingID = meeting?.id, session.userPaused() else { return }
        let generation = recognitionGeneration
        // „Stoppen“ und ⌘Q dürfen mitten in der Pause übernehmen.
        func stillPausing() -> Bool { session.isPaused && generation == recognitionGeneration && meeting?.id == meetingID }
        pausing = true
        let running = pump
        pump?.cancel()
        watchdog?.cancel(); watchdog = nil
        let end = stopCapture()
        meeting?.notes = notes
        meeting?.pause(at: end)
        commit()
        announce("Aufnahme pausiert")
        await finishVideo(reason: nil)
        guard stillPausing() else { return }
        await finishRecognition(after: running, limit: stopRecognitionLimit, meetingID: meetingID, generation: generation)
        guard stillPausing() else { return }
        endRecording()
        commit()
        pausing = false
    }

    /// Nimmt im selben Meeting weiter auf, mit derselben Einwilligung. false = Es bleibt pausiert, `problem` nennt den Grund.
    @discardableResult
    func resume() -> Bool {
        var s = session
        guard !pausing, !finishing, var m = meeting, s.userResumed(), readyToRecord(m.consent.mode) else { return false }
        m.notes = notes
        guard let start = m.resume(at: elapsed), let tracks = makeTracks(for: m, at: start),
              let cap = openCapture(tracks, meetingID: m.id, session: s) else { return false }
        meeting = m
        problem = cap.systemUnavailableReason.map { Self.describeSystemUnavailable($0) }
        run(tracks, capture: cap, session: s)
        commit()
        announce("Aufnahme läuft weiter")
        if m.consent.mode.recordsVideo {
            if m.hasVideo { problem = (problem ?? "Text und Ton laufen weiter.") + " Das Video endet mit der Pause." } else { beginVideo() }
        }
        return true
    }

    /// Mikrofon und Systemton aus, je Aufnahme genau einmal. Zuerst schließen die Senken: Was die Geräte beim Abschalten
    /// noch liefern, kommt nirgends mehr an. Ab da fehlt der Ton mit Absicht, Ausfälle zählen deshalb nur bis dahin.
    /// Rückgabe: Meeting-Sekunde, an der die Aufnahme endet.
    @discardableResult
    private func stopCapture() -> Double {
        guard let cap = capture else { return elapsed }
        capture = nil
        let closed = monotonic()
        // Wer nach wenigen Augenblicken pausiert oder kurz nach „Fortsetzen“ stoppt, hat nichts verloren.
        captureWasBrief = (isPaused || captureStart > 0) && elapsed - captureStart < TrackMeter.failAfter
        let end = openSinks.map { $0.close() }.reduce(elapsed, max)
        videoRecorder?.stopReceiving()
        startingVideoRecorder?.stopReceiving()
        cap.stop()
        meeting?.markers += cap.markers.map { TimelineMarker(kind: $0.kind, t: captureStart + $0.t, detail: $0.detail) }
        collectInterruptions(now: closed)
        return end
    }

    /// Nach der letzten Erkennung einer Aufnahme: RAM überschreiben, Audiodateien schließen, Anzeige zurücksetzen.
    private func endRecording() {
        pump = nil
        micBuffer?.purge(); systemBuffer?.purge()
        micBuffer = nil; systemBuffer = nil
        openSinks = []
        finishSpools()
        // während der Aufnahme strenger geworden: Audio jetzt (Dateien sind geschlossen) in den Ordner des Profils
        if let id = meeting?.id,
           let r = journalWriter.exclusive({ cleanup.retryPending(only: id, kinds: [.protect]) }).first?.value {
            if r.standardChanged { onSyncableChange() }
            protectionPending = r.ok ? nil : Self.protectionNotice(failed: r.failed)
        }
        micDictationGate = nil
        micMeter = nil; systemMeter = nil
        micHealth = .ok; systemHealth = .ok
        liveSignal = false
        callSilent = false
        backlog = 0
        reconnecting = []
    }

    /// Hinweis „Notizen starten“ (Klick): immer „Nur Text“, das aktuelle Profil, Fenster auf. Ein Kalendertermin gibt
    /// Titel und Teilnehmer vor.
    func startFromSuggestion() {
        guard !isActive else {
            if isPaused { problem = Self.pausedNotice }
            onOpenWindow()
            return
        }
        guard !finishing else { problem = Self.finishingNotice; onOpenWindow(); return }
        guard pendingStop == nil else { holdUnsaved(Self.stopSaveNotice); onOpenWindow(); return }
        let event = suggestion?.event
        newMeeting()
        if let event {
            meeting?.title = event.title
            setAttendees(event.participants, calendarTitle: event.title)
            meeting?.calendarEventId = event.id
            meeting?.recurringSeriesId = event.recurringSeriesId
        }
        mode = .memoryOnlyTranscript
        start()
        onOpenWindow()
    }

    private func discardSpools() {
        spools.forEach { $0.discard() }
        spools = []
    }

    private func updateTimelineFailures() {
        for (i, sink) in spools.enumerated() {
            let failure = MeetingAudioRecovery.timelineFailure(i == 0 ? .microphone : .system)
            let failed = sink.timelineWriteFailed || earlierTimelineFailures.contains(failure)
            guard let m = meeting, m.markers.contains(failure) != failed else { continue }
            if failed { meeting?.markers.append(failure) }
            else { meeting?.markers.removeAll { $0 == failure } }
            markDirty()
        }
    }

    func checkpointBeforeSleep() {
        guard isActive else { return }
        for sink in spools { sink.checkpoint() }
        updateTimelineFailures()
        if isRecording { collectInterruptions(now: monotonic()) }
        commit()
    }

    /// Nach dem Ende der Quellen, vor dem letzten Journal. Der Text kann vollständig sein,
    /// obwohl nur der Anfang einer Tonspur auf der Platte steht.
    private func finishSpools() {
        let sinks = spools
        spools = []
        guard !sinks.isEmpty, var m = meeting else { return }
        var warnings: [TimelineMarker] = []
        for (index, sink) in sinks.enumerated() {
            let result = sink.finish()
            let track: CaptureRouteEvent.Track = index == 0 ? .microphone : .system
            let failure = MeetingAudioRecovery.timelineFailure(track)
            m.markers.removeAll { $0 == failure }
            if sink.timelineWriteFailed || earlierTimelineFailures.contains(failure) { warnings.append(failure) }
            guard !result.complete else { continue }
            let label = HotSwapTracker.name(track)
            let detail: String
            var t = captureStart
            if result.url == nil {
                detail = "\(label) nicht sicher gespeichert"
            } else if sink.spool.droppedSamples > 0 {
                detail = "\(label) nur teilweise gespeichert"
            } else {
                let count = sink.spool.writtenSamples
                if let section = sink.currentTimeline.sections.last(where: { $0.sample <= count }) {
                    t = section.t + Double(count - section.sample) / AudioTimeline.rate
                }
                detail = "\(label) ab \(MeetingTime.label(t)) nicht gespeichert"
            }
            warnings.append(TimelineMarker(kind: .gap, t: t, detail: detail))
        }
        if let micMeter, micMeter.frames == 0 && (systemMeter?.frames ?? 0) == 0, !captureWasBrief {
            warnings.append(TimelineMarker(kind: .gap, t: captureStart, detail: "Keine Audiodaten empfangen"))
        }
        guard !warnings.isEmpty || m.markers != meeting?.markers else { return }
        m.markers += warnings
        meeting = m
        markDirty()
    }

    /// „Leave dictation out of meetings“: blendet die Mikrofonspur für genau dieses Diktat aus (gleiche Sample-Länge,
    /// nur Nullen). Das Token verhindert, dass ein verspätetes Ende ein neueres Diktat wieder hörbar macht.
    func beginDictationExclusion(token: Int) {
        dictationExclusionToken = token
        micDictationGate?.begin(token)
    }

    func endDictationExclusion(token: Int) {
        guard dictationExclusionToken == token else { return }
        dictationExclusionToken = nil
        micDictationGate?.end(token)
    }

    private var recordingWarning: String? {
        guard isFinished, let meeting else { return nil }
        let warnings = meeting.markers.filter {
            $0.kind == .gap && ($0.detail.hasPrefix("Systemton fehlt ") || $0.detail.hasPrefix("Mikrofon fehlt ")
                || $0.detail == "Keine Audiodaten empfangen" || $0.detail.hasPrefix("Audio angehalten ab ")
                || (($0.detail.hasPrefix("Mikrofon ") || $0.detail.hasPrefix("Systemton ")) && $0.detail.hasSuffix("gespeichert")))
        }
        if warnings.count > 1 { return "Audio unvollständig. Details im Transkript." }
        return warnings.first?.detail
    }

    /// Auch ein hängender Erkenner darf den Stopp nicht dauerhaft blockieren.
    func stop(summarize: Bool = true, drainLimit: Double? = nil) async {
        guard isActive, var m = meeting else { return }
        let meetingID = m.id
        let generation = recognitionGeneration
        let activity = archiveStore.processingLease(meetingID)
        defer { activity?.finish() }
        finishing = true
        processingStage = "Schritt 1 von 2: Audio sichern"
        defer { processingStage = nil }
        session.userStopped()
        pausing = false
        let running = recognitionWork ?? pump
        pump?.cancel(); pump = nil
        journal?.cancel(); journal = nil
        watchdog?.cancel(); watchdog = nil
        stopCapture()
        await finishVideo(reason: nil)
        guard generation == recognitionGeneration else { return }
        guard meeting?.id == meetingID else { finishing = false; return }
        processingStage = "Schritt 2 von 2: Transkript ergänzen"
        await finishRecognition(after: running, limit: drainLimit ?? stopRecognitionLimit, meetingID: meetingID, generation: generation)
        guard generation == recognitionGeneration else { return }
        guard meeting?.id == meetingID else { finishing = false; return }
        endRecording()
        guard let current = meeting, current.id == meetingID else { finishing = false; return }
        m = current
        m.endedAt = now()
        if m.hasVideo { m.attachVideo(finishedAt: m.endedAt ?? now()) }   // Ablauf zählt ab dem Ende (Profil von jetzt)
        m.notes = NoteParagraphs.notes(ids: noteIDs, stamps: noteStamps)
        m.title = MeetingTitle.make(current: m.title, calendarTitle: m.calendarEventTitle, attendees: m.attendees,
                                    owner: m.owner, segments: m.segments)
        m.resultNotice = MeetingResultNotice(meeting: m, at: now())
        meeting = m
        callAppActive = false
        pendingStop = (m.id, summarize)
        pendingTranscript = m.id
        guard commit() else {
            finishing = false
            holdUnsaved(Self.stopSaveNotice)
            return
        }
        await stopSummary?.value
        stopSummary = nil
    }

    // Consume the transition before notifying observers. A summary can itself commit a title.
    private func finalizeStop(_ finished: Meeting) {
        guard let pending = pendingStop, pending.id == finished.id else { return }
        pendingStop = nil
        finishing = false
        if deleteAfterStop.contains(finished.id) {
            pendingTranscript = nil
            return finishStop(deleting: finished)
        }
        if problem == Self.stopSaveNotice || problem == Self.pausedNotice { problem = nil }
        tab = .enhanced
        refreshShare()
        refreshAudioState()
        writebackRefresh?.cancel()
        archive.removeAll { $0.id == finished.id }
        archive.insert(finished, at: 0)
        emitMeeting(finished, .meetingCompleted)
        if finished.resultNotice?.phase != .ready { emitMeeting(finished, .meetingFailed) }
        emitPendingTranscript(finished)
        stopSummary = pending.summarize ? Task { [weak self] in
            guard let self, self.meeting?.id == finished.id else { return }
            await self.refreshSummary()
        } : nil
    }

    private func emitPendingTranscript(_ finished: Meeting) {
        guard pendingTranscript == finished.id else { return }
        pendingTranscript = nil
        if finished.resultNotice?.phase == .ready, MeetingAudioRecovery.transcriptReady(finished) {
            emitMeeting(finished, .transcriptReady)
        }
    }

    func acknowledgeResult() {
        guard !finishing, meeting?.resultNotice?.acknowledged == false else { return }
        meeting?.resultNotice?.acknowledged = true
        if !commit() { meeting?.resultNotice?.acknowledged = false }
        else { reloadArchive() }
    }

    /// Während des Stopps gelöscht: Aufnahme-Reste abräumen, nichts mehr sichern, dann wie von Hand löschen
    private func finishStop(deleting m: Meeting) {
        pendingStop = nil
        pendingTranscript = nil
        deleteAfterStop.remove(m.id)
        capture = nil
        micDictationGate = nil
        micMeter = nil; systemMeter = nil
        micHealth = .ok; systemHealth = .ok
        liveSignal = false
        callSilent = false
        callAppActive = false
        backlog = 0
        reconnecting = []
        finishing = false
        problem = nil
        delete(m)
    }

    /// Laufende Erkennung der Pumpe abwarten, dann den RAM-Puffer ganz erkennen. Mit `limit` höchstens so lange: was
    /// dann noch nicht erkannt ist (laufendes Stück, Rest im Puffer), bleibt als Lücke sichtbar, nie still verloren.
    private func finishRecognition(after running: Task<Void, Never>?, limit: Double, meetingID: String, generation: Int) async {
        let phase = session.phase
        let work = Task { @MainActor [weak self] in
            await running?.value
            await self?.drain(force: true, meetingID: meetingID, generation: generation)
        }
        recognitionWork = work
        defer { if recognitionWork == work { recognitionWork = nil } }
        if await ChunkedPolish.withDeadline(ms: max(1, limit * 1000), { await work.value }) != nil { return }
        // Ein Stopp während der Pause wartet auf dieselbe Arbeit und hat seine eigene Frist.
        guard session.phase == phase else { return }
        running?.cancel()
        work.cancel()
        markUnfinishedRecognitionAsGaps(meetingID: meetingID, generation: generation)
    }

    /// Laufende Erkennungsstücke und ungesicherte RAM-Pufferreste bei Fristablauf als Lücken vermerken.
    private func markUnfinishedRecognitionAsGaps(meetingID: String? = nil, generation: Int? = nil) {
        if let meetingID, meeting?.id != meetingID { return }
        if let generation, generation != recognitionGeneration { return }
        let cause = isPaused ? Self.pauseGapCause : Self.quitGapCause
        for c in recognizing.values.sorted(by: { $0.t0 < $1.t0 }) {
            recordGap(t0: c.t0, t1: c.t1, source: c.source, cause: cause)
        }
        for task in activeRecognition.values { task.cancel() }
        recognizing = [:]
        let tracks: [(MemoryOnlyAudioBuffer?, AudioSource)] = [(micBuffer, .microphone), (systemBuffer, .system(process: nil))]
        for (buffer, source) in tracks {
            guard let buffer else { continue }
            for e in buffer.takeEvictions() { recordGap(t0: e.t0, t1: e.t1, source: source) }
            while let chunk = buffer.takeBlock(force: true) {
                guard MeetingAudioLeveler.forRecognition(chunk.samples) != nil else { continue }
                recordGap(t0: chunk.t, t1: chunk.t + Double(chunk.samples.count) / 16_000, source: source, cause: cause)
            }
        }
    }

    static let quitGapCause = "beim Beenden nicht mehr erkannt"
    static let pauseGapCause = "vor der Pause nicht mehr erkannt"

    /// Stücke, deren Erkennung gerade läuft (⌘Q mit Frist: als Lücke vermerken, späte Antwort verwerfen), gebunden an
    /// Meeting und Generation.
    private var recognizing: [Int: (t0: Double, t1: Double, source: AudioSource, meetingID: String, generation: Int)] = [:]
    private var recognizeKey = 0
    private var recognitionWork: Task<Void, Never>?
    private var activeRecognition: [Int: Task<String?, Never>] = [:]

    /// Ein zweiter Versuch auch für leere Antworten. Ein hängender Decoder behält seinen Platz
    /// bis er wirklich endet, damit sich bei einem Defekt keine PCM-Kopien im Speicher stapeln.
    private func recognize(_ samples: [Int16], liveKey: Int? = nil) async -> String? {
        for attemptIndex in 0..<2 {
            if let liveKey, recognizing[liveKey] == nil { return nil }
            if liveKey == nil && attemptIndex > 0 && Task.isCancelled { return nil }
            // Ein langsamer Decoder kann trotz Abbruch noch laufen. Beim Pausieren und Stoppen gilt
            // die gemeinsame Frist von finishRecognition auch für den nächsten Block.
            while activeRecognition.count >= 2, finishing || pausing, let liveKey, recognizing[liveKey] != nil {
                do { try await Task.sleep(for: .milliseconds(20)) } catch { return nil }
            }
            guard activeRecognition.count < 2 else { return nil }
            transcribeCalls += 1
            let task = Task { [transcribe] in try? await transcribe(samples) }
            let attempt = transcribeCalls
            activeRecognition[attempt] = task
            let result = await ChunkedPolish.withDeadline(ms: chunkLimitMS) { await task.value }
            guard let result else {
                task.cancel()
                Task { [weak self] in
                    _ = await task.value
                    self?.activeRecognition[attempt] = nil
                }
                continue
            }
            activeRecognition[attempt] = nil
            // "" steht für erfolgreich geprüfte Nicht-Sprache, nil für einen Erkennungsfehler.
            if result == "" { return "" }
            if let text = result?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty { return text }
        }
        return nil
    }

    /// RAM-Puffer an Pausen abholen, erkennen, als Segment anhängen. Audio ist danach überschrieben.
    /// `meetingID`/`generation` binden den Lauf an das Meeting; nach jedem `await` wird erneut geprüft.
    func drain(force: Bool, meetingID: String? = nil, generation: Int? = nil) async {
        guard let targetID = meetingID ?? meeting?.id else { return }
        let gen = generation ?? recognitionGeneration
        guard meeting?.id == targetID, recognitionGeneration == gen else { return }
        let tracks: [(MemoryOnlyAudioBuffer?, AudioSource)] = [(micBuffer, .microphone), (systemBuffer, .system(process: nil))]
        for (buffer, source) in tracks {
            for e in buffer?.takeEvictions() ?? [] { recordGap(t0: e.t0, t1: e.t1, source: source) }
        }
        while recognitionLoading(), !recognitionReady() {
            guard force else { return }
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
        }
        guard meeting?.id == targetID, recognitionGeneration == gen, !Task.isCancelled else { return }
        for (buffer, source) in tracks {
            guard let buffer else { continue }
            if !force, activeRecognition.count >= 2 { return }
            while let chunk = force ? buffer.takeBlock(force: true) : buffer.takeChunk(using: cutter) {
                guard let speech = MeetingAudioLeveler.forRecognition(chunk.samples) else { continue }
                guard meeting?.id == targetID, recognitionGeneration == gen else { return }
                recognizeKey += 1
                let key = recognizeKey
                recognizing[key] = (chunk.t, chunk.t + Double(chunk.samples.count) / 16_000, source, targetID, gen)
                guard let text = await recognize(speech, liveKey: key) else {
                    guard recognizing.removeValue(forKey: key) != nil else { continue }
                    guard meeting?.id == targetID, recognitionGeneration == gen else { continue }
                    // Text fehlt hier: als Lücke markieren (nie still verlieren). „Audio lokal gesichert“ nur, wenn die
                    // Spur diese Stelle nachweislich in der Datei hat.
                    let t1 = chunk.t + Double(chunk.samples.count) / 16_000
                    recordGap(t0: chunk.t, t1: t1, source: source,
                              cause: audioConfirmed(source, through: t1) ? "Erkennung fehlgeschlagen, Audio lokal gesichert" : "Erkennung fehlgeschlagen")
                    if !force, activeRecognition.count >= 2 { return }
                    continue
                }
                // beim Beenden schon als Lücke vermerkt: späte Antwort verwerfen
                guard recognizing.removeValue(forKey: key) != nil else { continue }
                // Meeting gewechselt oder neue Generation: späte Antwort gehört nicht mehr hierher.
                guard meeting?.id == targetID, recognitionGeneration == gen else { continue }
                if text.isEmpty { continue }
                append(source: source, t0: chunk.t, t1: chunk.t + Double(chunk.samples.count) / 16_000, text: text,
                       meetingID: targetID, generation: gen)
            }
        }
    }

    func append(source: AudioSource, t0: Double, t1: Double, text: String,
                meetingID: String? = nil, generation: Int? = nil) {
        guard var m = meeting else { return }
        if let meetingID, m.id != meetingID { return }
        if let generation, generation != recognitionGeneration { return }
        segmentCounter += 1
        let attribution: SpeakerAttribution
        switch source {
        case .microphone: attribution = SpeakerAttribution(speakerId: "owner", label: m.owner.name, status: .ownerAssumed, evidence: "Mikrofonspur")
        case .system: attribution = SpeakerAttribution(speakerId: "system-A", label: "Gegenüber", status: .unknown, evidence: "Systemaudio")
        case .room: attribution = SpeakerAttribution(speakerId: "room", label: "Raum", status: .unknown, evidence: "Raum-Aufnahme")
        }
        let seg = TranscriptSegment(id: String(format: "s%03d", segmentCounter), source: source, attribution: attribution,
                                    t0: t0, t1: t1, text: text)
        let i = m.segments.firstIndex { $0.t0 > t0 } ?? m.segments.endIndex
        m.segments.insert(seg, at: i)
        meeting = m
        refreshSegments()
        markDirty()
    }

    /// Steht das Audio dieser Spur bis `t1` wirklich in der Datei? (Spool jetzt schreiben, dann zählen)
    private func audioConfirmed(_ source: AudioSource, through t1: Double) -> Bool {
        let i = source == .microphone || source == .room ? 0 : 1
        guard spools.indices.contains(i), !spools[i].isHalted else { return false }
        spools[i].checkpoint()
        guard !spools[i].timelineWriteFailed else { return false }
        let spool = spools[i].spool
        return !spool.writeFailed && captureStart + Double(spool.writtenSamples) / 16_000 >= t1 - 0.05
    }

    private var lastTextGap: [CaptureRouteEvent.Track: (marker: TimelineMarker, end: Double, cause: String?)] = [:]

    /// RAM-Grenze erreicht (Audio verdrängt) oder Erkennung gescheitert: Zeitraum bleibt als Lücke sichtbar. Die Spur
    /// steht in der Marke, damit die Nachtranskription genau diese Spur prüft.
    private func recordGap(t0: Double, t1: Double, source: AudioSource, cause: String? = nil) {
        guard var m = meeting else { return }
        let track: CaptureRouteEvent.Track = source == .microphone || source == .room ? .microphone : .system
        // Wiederholtes Addieren kleiner Puffer kann knapp unter einer vollen Sekunde landen.
        let rate = AudioTimeline.rate
        var start = (t0 * rate).rounded() / rate
        var end = (t1 * rate).rounded() / rate
        if let previous = lastTextGap[track], previous.cause == cause,
           start <= previous.end, end >= previous.marker.t,
           let index = m.markers.lastIndex(of: previous.marker) {
            start = min(start, previous.marker.t)
            end = max(end, previous.end)
            m.markers.remove(at: index)
        }
        let text = "Text fehlt von \(MeetingTime.label(start)) bis \(MeetingTime.label(end))"
        let span = text + MeetingAudioRecovery.gapLabel(track)
        let marker = TimelineMarker(kind: .gap, t: start, detail: cause.map { "\(span) (\($0))" } ?? span)
        lastTextGap[track] = (marker, end, cause)
        m.markers.append(marker)
        meeting = m
        problem = text + "."
        markDirty()
    }

    // MARK: Journal (P0 #3) und Watchdog (P0 #1)

    private func markDirty() { if dirtySince == nil { dirtySince = monotonic() } }

    /// Aktuellen Stand (Text, Notizen, Zeitanker, Profil, Modus) jetzt dauerhaft sichern: synchron, nach allen älteren
    /// Hintergrund-Writes, ein wartender älterer Stand wird verworfen (Stopp, Schützen, Titel, fertige Meetings).
    @discardableResult
    func commit() -> Bool {
        exportAllowed = nil
        guard var m = meeting else { return false }
        if isActive { m.notes = notes }
        let through = elapsed
        journalTicket += 1
        let ok = journalWriter.saveNow(m, archive: archiveStore)
        if ok {
            if isFinished, let saved = archiveStore.meeting(m.id) {
                m.adoptWriteback(from: saved)
                m.markMetadataSaved()
                meeting = m
            }
            savedThrough = max(savedThrough ?? 0, through)
            dirtySince = nil
            inFlightSince = nil
            saveFailed = false
            if !isActive {
                if !deleteAfterStop.contains(m.id) { mirror(m) }
                if pendingStop?.id == m.id { finalizeStop(m) }
                else { emitPendingTranscript(m) }
            }
        } else {
            saveFailed = true
            markDirty()   // nicht verloren: der nächste Takt (oder „Erneut sichern“) schreibt den Stand erneut
        }
        return ok
    }

    /// Journal-Takt während der Aufnahme: Schnappschuss nehmen (billig, Copy-on-Write) und im Hintergrund schreiben.
    /// JSON, AES-GCM und fsync laufen nie auf dem Main-Thread; kommt der nächste Takt vor dem Write, zählt nur er.
    func commitInBackground() {
        guard var m = meeting else { return }
        if isActive { m.notes = notes }
        let through = elapsed
        let since = dirtySince ?? monotonic()
        inFlightSince = min(inFlightSince ?? since, since)
        dirtySince = nil
        journalTicket += 1
        let ticket = journalTicket
        let id = m.id
        journalWriter.enqueue(m, archive: archiveStore) { [weak self] result in
            Task { @MainActor in self?.journalWritten(result, meetingID: id, ticket: ticket, through: through, since: since) }
        }
    }

    /// Rückmeldung eines Hintergrund-Writes. Zuerst aussortieren, was nicht mehr zählt: anderes (oder kein) Meeting
    /// offen, oder ein neuerer Write (Takt oder `commit`) wurde seitdem ausgelöst. Sonst setzte ein verspätetes
    /// „geschrieben“ `saveFailed` zurück, obwohl der neuere Stand gescheitert ist.
    private func journalWritten(_ result: MeetingJournalWriter.Result, meetingID: String, ticket: Int, through: Double, since: Double) {
        guard meeting?.id == meetingID, ticket == journalTicket else { return }
        switch result {
        case .written:
            savedThrough = max(savedThrough ?? 0, through)
            saveFailed = false
            inFlightSince = nil
        case .failed:
            saveFailed = true
            // zur Wiederholung vormerken: der nächste Takt schreibt den Stand erneut
            dirtySince = min(dirtySince ?? since, since)
            inFlightSince = nil
        case .superseded, .fenced:
            break
        }
    }

    /// Muss ⌘Q warten (`applicationShouldTerminate` → `.terminateLater`)?
    var hasTerminationWork: Bool {
        isActive || finishing || retranscribeTask != nil || dirtySince != nil || inFlightSince != nil || saveFailed
    }

    /// ⌘Q (`applicationShouldTerminate`, `.terminateLater`): nichts Ungesichertes verlieren, auch in „Nur Text“, wo das
    /// Audio nur im RAM liegt. Laufendes Nachtragen abbrechen und sein Teilergebnis übernehmen. Laufendes Meeting regulär
    /// stoppen: laufende Erkennung abwarten, RAM-Puffer ganz erkennen (zusammen höchstens `terminationLimit`, der Rest
    /// wird Lücke), Audio und Zeitachse abschließen. Dann `commit` + `flush`. false = nicht gesichert: Tell bleibt offen,
    /// das Meeting bleibt offen, „Erneut sichern“ sichtbar.
    func prepareForTermination() async -> Bool {
        let deadline = Date().addingTimeInterval(terminationLimit)
        func left() -> Double { max(0.05, deadline.timeIntervalSinceNow) }
        if let run = retranscribeTask {
            run.cancel()
            _ = await ChunkedPolish.withDeadline(ms: left() * 1000) { _ = await run.value }
        }
        while finishing, Date() < deadline { try? await Task.sleep(for: .milliseconds(20)) }
        if finishing {
            // laufender Stopp-Drain hängt über die Frist hinaus: offene Stücke und Pufferrest als Lücken sichern
            // ⌘Q übernimmt den Abschluss. Der alte Stopp darf nach einem verspäteten
            // Erkennungsergebnis weder erneut sichern noch das nächste Meeting verändern.
            recognitionGeneration += 1
            markUnfinishedRecognitionAsGaps()
            micBuffer?.purge(); systemBuffer?.purge()
            micBuffer = nil; systemBuffer = nil
            finishSpools()
            if let id = meeting?.id,
               let r = journalWriter.exclusive({ cleanup.retryPending(only: id, kinds: [.protect]) }).first?.value {
                if r.standardChanged { onSyncableChange() }
                protectionPending = r.ok ? nil : Self.protectionNotice(failed: r.failed)
            }
            if var m = meeting {
                if m.endedAt == nil {
                    m.endedAt = now()
                    pendingStop = (m.id, false)
                    pendingTranscript = m.id
                }
                m.resultNotice = MeetingResultNotice(meeting: m, at: now())
                micDictationGate = nil
                m.notes = NoteParagraphs.notes(ids: noteIDs, stamps: noteStamps)
                meeting = m
                markDirty()
            }
        } else if isActive {
            await stop(summarize: false, drainLimit: left())
        }
        let ok = saveBeforeExit()
        finishing = false
        if !ok { holdUnsaved(Self.quitUnsavedNotice) }
        return ok
    }

    /// Letzte Sicherung, synchron (auch `applicationWillTerminate`). Läuft die Aufnahme noch (Beenden ohne Rückfrage),
    /// Audio und Zeitachse abschließen; der nächste Start stellt das Meeting als „wiederhergestellt“ her. Ungesicherten
    /// Stand ins Journal, dann jeden noch wartenden Hintergrund-Schnappschuss schreiben.
    /// Rückgabe: der letzte Stand ist gesichert (oder es gab nichts zu sichern).
    @discardableResult
    func saveBeforeExit() -> Bool {
        var ok = true
        if isActive {
            stopCapture()
            finishSpools()
        }
        if meeting != nil, isActive || finishing || dirtySince != nil || inFlightSince != nil || saveFailed { ok = commit() }
        journalWriter.flush()
        return ok
    }

    /// „Erneut sichern“ nach einem gescheiterten Schreiben (fertiges Meeting)
    @discardableResult
    func retrySave() -> Bool {
        let ok = commit()
        if ok, [Self.stopSaveNotice, Self.unsavedNotice, Self.leaveUnsavedNotice, Self.quitUnsavedNotice].contains(problem) { problem = nil }
        return ok
    }

    static let unsavedNotice = "Der nachgetragene Text ist noch nicht gesichert. Tippe auf Erneut sichern."

    /// Ältester ungesicherter Stand in Sekunden (Selftest: muss ≤ 5 s bleiben). Ein Write unterwegs zählt als ungesichert.
    var unsavedAge: Double {
        let oldest = [dirtySince, inFlightSince].compactMap { $0 }.min()
        return oldest.map { monotonic() - $0 } ?? 0
    }

    func checkTracks() {
        let now = monotonic()
        // Speicher alle 5 s (jeder 20. Takt), nicht im Audio-Pfad
        if watchdogTicks % 20 == 0 { checkDisk() }
        watchdogTicks += 1
        updateTimelineFailures()
        if let m = micMeter { let h = m.evaluate(now: now); if h != micHealth { micHealth = h; announce(trackWarning(.me, h)) } }
        if let s = systemMeter { let h = s.evaluate(now: now); if h != systemHealth { systemHealth = h; announce(trackWarning(.them, h)) } }
        collectInterruptions(now: now)
        let tracks: [(CaptureRouteEvent.Track, TrackMeter?)] = [(.microphone, micMeter), (.system, systemMeter)]
        for (track, meter) in tracks {
            guard meter?.isStalled(now: now) == true, isRecording, !finishing,
                  track != .system || capture?.systemUnavailableReason == nil,
                  now - (lastRestart[track] ?? -.infinity) >= 5 else { continue }
            lastRestart[track] = now
            capture?.restartStalledTrack(track)
        }
        let seconds = max(micBuffer?.bufferedSeconds ?? 0, systemBuffer?.bufferedSeconds ?? 0)
        let warning = seconds >= Self.backlogWarning ? seconds.rounded() : 0
        if warning != backlog { backlog = warning }
        let heard = micMeter?.heardSignal == true && systemMeter?.heardSignal == true
            && micHealth == .ok && systemHealth == .ok && reconnecting.isEmpty
        if heard != liveSignal { liveSignal = heard }
        // Call-Spur still, obwohl ein Call läuft: nach 20 s wird `Call` orange (Pause im Gespräch ist kürzer)
        let silentSince: Double? = switch systemHealth {
        case .silent(let since, _): since
        case .noFrames(let since): since
        case .ok: nil
        }
        let expected = callAudioExpected?() ?? callAppActive
        let mute = systemMeter != nil && expected && silentSince.map { now - $0 >= Self.callSilenceAfter } == true
        if mute != callSilent {
            callSilent = mute
            if mute { announce("Call-Ton kommt nicht an") }
        }
    }

    /// P0 #8: freien Platz bewerten. Unter der Reserve hält „Mit Audio“ das Schreiben an, Text läuft weiter.
    func checkDisk() {
        let d = DiskSpace.evaluate(diskFree())
        if d != disk { disk = d }
        if case .critical = d, !spools.isEmpty, !audioHalted {
            for s in spools { s.haltWriting() }
            audioHalted = true
            guard var m = meeting else { return }
            m.markers.append(TimelineMarker(kind: .gap, t: elapsed, detail: "Audio angehalten ab \(MeetingTime.label(elapsed)) (Speicher fast voll), Text läuft weiter"))
            meeting = m
            markDirty()
            announce(DiskSpace.notice(d, recordingAudio: true))
        }
    }

    // MARK: Hot-Swap (P0 #2)

    private func collectInterruptions(now: Double) {
        guard var m = meeting else { return }
        let tracks: [(CaptureRouteEvent.Track, TrackMeter?)] = [(.microphone, micMeter), (.system, systemMeter)]
        for (track, meter) in tracks {
            for gap in meter?.takeInterruptions(now: now) ?? [] {
                HotSwapTracker.recordGap(track, start: captureStart + gap.start, end: gap.end.map { captureStart + $0 }, in: &m.markers)
            }
        }
        if m.markers != meeting?.markers { meeting = m; markDirty() }
    }

    /// Gerät einer Spur weg oder gewechselt: die andere Spur läuft weiter, die Lücke steht exakt im Transkript.
    func handleRoute(_ e: CaptureRouteEvent) {
        guard isRecording else { return }
        switch e.phase {
        case .lost:
            reconnecting.insert(e.track)
            announce("\(HotSwapTracker.name(e.track)) getrennt, Tell verbindet neu")
        case .restored:
            reconnecting.remove(e.track)
            announce("\(HotSwapTracker.name(e.track)) wieder verbunden")
        case .retrying: break
        }
        guard var m = meeting else { return }
        swaps.record(e, in: &m.markers)
        guard m.markers != meeting?.markers else { return }
        meeting = m
        markDirty()
    }

    /// Speicher-Zeile für die Kopfleiste: vor dem Start nur bei „Mit Audio“, während der Aufnahme immer
    var diskNotice: (text: String, urgent: Bool)? {
        let audio: Bool
        if isRecording { audio = !spools.isEmpty && !audioHalted } else if !isFinished && mode.keepsAudio { audio = true } else { return nil }
        guard let t = DiskSpace.notice(disk, recordingAudio: audio || audioHalted) else { return nil }
        if case .critical = disk { return (t, true) }
        return (t, false)
    }

    /// Lücken, Marker und Pausen für die Transkript-Spalte
    var timelineMarkers: [TimelineMarker] {
        (meeting?.markers ?? []).filter { $0.kind == .gap || $0.kind == .highlight || $0.isPause || $0.isResume }.sorted { $0.t < $1.t }
    }

    // MARK: Marker

    /// 1 Klick im laufenden Meeting: Marker auf der Meeting-Zeit, sofort ins Journal
    @discardableResult
    func markMoment() -> TimelineMarker? {
        guard isRecording, var m = meeting else { return nil }
        let t = elapsed
        // Doppelklick innerhalb von 2 s zählt einmal
        if let last = m.markers.last(where: { $0.kind == .highlight }), t - last.t < 2 { return nil }
        let marker = TimelineMarker(kind: .highlight, t: t, detail: "")
        m.markers.append(marker)
        meeting = m
        lastMoment = t
        markDirty()
        commit()
        announce("Marker bei \(MeetingTime.label(t)) gesetzt")
        return marker
    }

    // MARK: Suche

    /// Treffer über alle Meetings (lokal: auch POINT und Kunde, die App ist der Besitzer)
    var searchResult: MeetingSearch.Result {
        if let cachedSearch { return cachedSearch }
        let result = MeetingSearch.search(searchQuery, in: archive, includeProtected: true, limit: 40, acrossTranscript: true)
        cachedSearch = result
        return result
    }

    /// Treffer anklicken: Meeting öffnen und die Stelle im Transkript zeigen
    func open(_ hit: MeetingSearch.Hit) {
        guard let m = archive.first(where: { $0.id == hit.meetingId }) ?? archiveStore.meeting(hit.meetingId) else { return }
        open(m)
        if hit.field == .transcript, let id = hit.refId {
            transcriptVisible = true
            focusedSegment = id
        } else if hit.field == .note || hit.field == .highlight {
            tab = .notes
        }
    }

    /// Ruhiger Satz je Spurzustand (nil = alles gut)
    func trackWarning(_ role: SpeakerRole, _ h: TrackHealth) -> String? {
        switch (role, h) {
        case (_, .ok): return nil
        case (.me, .noFrames), (.room, .noFrames): return "Mikrofon liefert keine Daten"
        case (.me, .silent), (.room, .silent): return "Mikrofon liefert nur Stille"
        case (.them, .noFrames): return "Systemton liefert keine Daten"
        case (.them, .silent): return "Systemton gerade still"
        }
    }

    var systemLevelWarning: Bool {
        if case .noFrames = systemHealth { return true }
        return callSilent
    }

    /// Die eine Zeile, die die Kopfleiste zeigt (Mikrofon zuerst, es ist die eigene Stimme)
    var trackNotice: (text: String, urgent: Bool, role: SpeakerRole)? {
        guard isRecording else { return nil }
        if reconnecting.contains(.microphone) { return ("Mikrofon getrennt, Tell verbindet das neue Gerät", true, .me) }
        if reconnecting.contains(.system) { return ("Tonausgabe gewechselt, Tell verbindet neu", true, .them) }
        if let t = trackWarning(.me, micHealth) { return (t, true, .me) }
        if !callSilent, case .noFrames = systemHealth, capture?.systemUnavailableReason == nil {
            return ("Systemton liefert keine Daten", true, .them)
        }
        return nil
    }

    private func announce(_ text: String?) {
        guard let text, let app = NSApp else { return }
        NSAccessibility.post(element: app, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    private func refreshSegments() {
        visibleSegments = TurnMerger.effective(TurnMerger.merge(meeting?.segments ?? []))
    }

    // MARK: Notizen

    /// Editor meldet seine Absätze; Rückgabe: ID je Absatz (der Editor setzt sie als Attribut).
    func editorChanged(_ paragraphs: [NoteParagraphs.Paragraph]) -> [String] {
        let t = isActive || isFinished ? elapsed : 0
        let r = NoteParagraphs.reconcile(paragraphs, stamps: noteStamps, now: t) { [self] in
            repeat { noteCounter += 1 } while noteStamps["n\(noteCounter)"] != nil
            return "n\(noteCounter)"
        }
        noteIDs = r.ids
        if r.stamps != noteStamps { noteStamps = r.stamps; markDirty() }
        if isFinished, var m = meeting {
            let updated = NoteParagraphs.notes(ids: r.ids, stamps: r.stamps)
            guard m.notes != updated else { return r.ids }
            clearSummary()
            followUp = nil
            evidenceFocus = nil
            exportState = .idle
            m.notes = updated
            meeting = m
            commit()
        }
        return r.ids
    }

    var notes: [MeetingNote] { NoteParagraphs.notes(ids: noteIDs, stamps: noteStamps) }

    func refreshSummary(saveImmediately: Bool = true) async {
        guard var m = meeting, isFinished else { return }
        let meetingID = m.id
        summaryGeneration += 1
        let revision = summaryGeneration
        summarizing = true
        defer {
            if summaryGeneration == revision { summarizing = false }
        }
        if MeetingTitle.isPlaceholder(m.title) {
            let better = MeetingTitle.make(current: m.title, calendarTitle: m.calendarEventTitle,
                                           attendees: m.attendees, owner: m.owner, segments: m.segments)
            if better != m.title {
                m.title = better
                meeting = m
                markDirty()
                commit()
            }
        }
        let result = try? await HybridSynthesizer(interactive: enricher).synthesize(m)
        guard !Task.isCancelled, meeting?.id == meetingID, summaryGeneration == revision else { return }
        guard let result, var current = meeting, current.segments == m.segments, current.notes == m.notes else { return }
        summary = result
        guard result.provisional != true else { return }
        current.cachedSummary = result
        meeting = current
        if saveImmediately {
            let store = archiveStore
            _ = await Task.detached(priority: .utility) { [current] in
                store.cacheSummary(result, for: current)
            }.value
        }
    }

    func reveal(_ segmentId: String) {
        drawer = .transcript
        focusedSegment = segmentId
    }

    struct EvidenceFocus: Equatable {
        /// Zeile im Dokument, unter der die Karte steht
        var anchor: String
        var evidence: Evidence
        /// angeklickte Zahl (wird im Originalsatz hervorgehoben)
        var number: String?
    }

    /// Beleg-Karte öffnen (gleiche Zeile und Zahl noch einmal: schließen). Ist das Transkript offen, scrollt es mit.
    func showEvidence(_ e: Evidence, anchor: String, number: String? = nil) {
        let f = EvidenceFocus(anchor: anchor, evidence: e, number: number)
        if evidenceFocus == f { evidenceFocus = nil; return }
        evidenceFocus = f
        focusedSegment = e.segmentId
    }

    func closeEvidence() { evidenceFocus = nil }

    /// Transkript-Schublade auf und zu (Knopf `Transkript`)
    func toggleTranscript() { drawer = drawer == .transcript ? nil : .transcript }

    /// Zuletzt gehörter Satz für die Zeile ganz unten
    var lastHeard: TranscriptSegment? { visibleSegments.last }

    func selectTab(_ t: Tab) {
        tab = t
        if t == .enhanced, summary == nil, !summarizing { Task { await refreshSummary() } }
    }

    // MARK: Export

    var canExport: Bool { canExportMeeting }

    private func exportIsCurrent(_ id: String) -> Bool {
        archiveStore.exportableMeeting(id) != nil && (try? meetingDatabase.hasProtectedCopy(id)) == false
    }

    // Open buttons and menus may outlive the cached display state.
    func mayExportCurrentMeeting() -> Bool {
        guard let m = meeting, isFinished, !saveFailed, protectionPending == nil,
              !AgentPrivacyStore().load().deviceOnly, AgentShareStore.canShare(m) else { return false }
        let allowed = exportIsCurrent(m.id)
        exportAllowed = allowed
        return allowed
    }

    func exportWithSummary() async {
        guard let id = meeting?.id, mayExportCurrentMeeting() else { return }
        if summary == nil { await refreshSummary() }
        if meeting?.id == id { export() }
    }

    func export() {
        guard mayExportCurrentMeeting() else {
            exportState = .failed("Dieses Meeting bleibt auf diesem Mac.")
            return
        }
        guard let m = meeting, let s = summary, isFinished else { return }
        do {
            let r = try GranolaBundleExporter.export(m, summary: s, to: exportFolder?() ?? MeetingExportLocation.folder())
            exportState = .done(r.url)
            if journalWriter.saveNow(m, archive: archiveStore) { mirror(m) }
        } catch {
            exportState = .failed("Export ging nicht: \(error.localizedDescription)")
        }
    }

    func revealExport() {
        if case .done(let u) = exportState { NSWorkspace.shared.activateFileViewerSelecting([u]) }
    }

    // MARK: Kopf und Metazeile (T4): eine Zeile Wörter statt Steuer-Chips

    struct MetaLine: Equatable {
        /// nach dem Call: „37 min“
        var duration: String?
        /// Profil-Wort mit Menü dahinter: „POINT, nur lokal“
        var profile: String
        /// nur bei echtem Zustand: „Call-Ton kommt nicht an“, „Gesichert bis 01:20“
        var status: String?
        var warns = false
        var text: String { [duration, profile, status].compactMap { $0 }.joined(separator: ", ") }
    }

    /// Profil in Worten (einheitliche Datenschutz-Sprache: Standard vs. Lokal)
    var profileWords: String {
        var w = profile.unifiedTitle
        if isFinished && !audioAvailable { return w }
        if mode.recordsVideo { w += ", Bild und Ton werden behalten" } else if mode == .consentAudio { w += ", Audio wird behalten" }
        return w
    }

    var meta: MetaLine {
        var m = MetaLine(duration: isFinished ? MeetingFormat.duration(recorded) : nil, profile: profileWords)
        if let p = protectionPending { m.status = p; m.warns = true; return m }
        if finishing, let processingStage { m.status = processingStage; return m }
        if pausing { m.status = "Text wird ergänzt"; return m }
        if isActive {
            if let i = spools.firstIndex(where: { $0.timelineWriteFailed }) {
                m.status = MeetingAudioRecovery.timelineFailure(i == 0 ? .microphone : .system).detail
                m.warns = true
            } else if callSilent { m.status = "Call-Ton kommt nicht an"; m.warns = true }
            else if saveFailed { m.status = "Speichern angehalten"; m.warns = true }
            else if backlog >= Self.backlogWarning { m.status = "Text hängt \(Int(backlog.rounded())) s zurück" }
            else if unsavedAge > Self.saveLagNotice, let t = savedThrough { m.status = "Gesichert bis \(MeetingTime.label(t))" }
        } else if saveFailed {
            m.status = "Nicht gesichert"; m.warns = true
        } else if let warning = recordingWarning {
            m.status = warning; m.warns = true
        }
        if m.status == nil, let result = meeting?.resultNotice, result.phase == .ready {
            let time = Date(timeIntervalSince1970: Double(result.changedAtMS) / 1000)
            m.status = "Transkript fertig " + time.formatted(date: .abbreviated, time: .standard)
        }
        if m.status == nil, isSharedWithAgent { m.status = "für deinen Agenten freigegeben" }
        return m
    }

    /// „Gesichert bis“ erscheint erst, wenn die Sicherung so weit hinterherhängt
    static let saveLagNotice = 5.0

    /// Genau ein Primär-Knopf je Zustand
    var primaryTitle: String {
        if isActive { return finishing ? "Wird fertig" : "Stoppen" }
        return isFinished ? "Follow-up" : "Starten"
    }

    /// Text im Freigabe-Menü
    var shareMenuTitle: String {
        guard canShareWithAgent else { return "Agenten haben keinen Zugriff" }
        return isSharedWithAgent ? "Zugriff widerrufen" : "Für meinen Agenten freigeben"
    }

    // MARK: Follow-up (T8): nur Entwurf, Tell sendet nie

    /// Entwurf bauen und in der Schublade zeigen
    func showFollowUp() async {
        guard canExportMeeting, let m = meeting, isFinished else { return }
        if summary == nil { await refreshSummary() }
        guard let s = summary, let current = meeting, current.id == m.id, mayExportCurrentMeeting() else { return }
        followUp = FollowUpDraft.make(meeting: current, summary: s)
        drawer = .followUp
    }

    /// `In Mail öffnen`: übergibt nur einen `mailto:`-Entwurf an die Mail-App
    @discardableResult
    func openFollowUpInMail() -> Bool {
        guard mayExportCurrentMeeting(), let u = followUp?.mailto else { return false }
        return openURL(u)
    }

    /// `Kopieren`: nur per Klick
    func copyFollowUp(to pb: NSPasteboard = .general) {
        guard mayExportCurrentMeeting(), let d = followUp else { return }
        pb.clearContents()
        pb.setString("\(d.subject)\n\n\(d.body)", forType: .string)
    }

    // MARK: Agent-Freigabe (D-006)

    /// POINT und Kunde bleiben lokal, nie freigebbar
    var canShareWithAgent: Bool { meeting.map(AgentShareStore.canShare) ?? false }
    var isSharedWithAgent: Bool {
        if agentsReadAll { return canShareWithAgent && !agentExcluded }
        if case .shared = agentShare { return true } else { return false }
    }

    func refreshShare() {
        agentShare = meeting.map { agentShares.state($0.id) } ?? .never
        let access = AgentAccessStore().load()
        agentsOn = access.enabled
        agentsReadAll = access.enabled && access.meetings == .on
        agentExcluded = meeting.flatMap { agentShares.record($0.id) }?.isExcluded == true
    }

    /// Freigeben: erst sichern (der Agent liest das Journal), dann eintragen. Vor dem Start gibt es nichts zu lesen.
    @discardableResult
    func shareWithAgent() -> Bool {
        guard let m = meeting, isActive || isFinished, AgentShareStore.canShare(m) else { return false }
        commit()
        guard (try? AgentSettings.openForSingle(.meetings)) != nil else { return false }
        let ok: Bool
        if case .success = agentShares.share(m, at: now()) { ok = true } else { ok = false }
        refreshShare()
        if ok { announce("Für deinen Agenten freigegeben") }
        return ok
    }

    /// Widerruf wirkt sofort: jeder weitere Abruf des Agenten bekommt `access_revoked`
    @discardableResult
    func revokeAgentShare() -> Bool {
        guard let m = meeting else { return false }
        let ok = agentsReadAll ? agentShares.exclude(m, at: now()) : agentShares.revoke(m.id, at: now())
        refreshShare()
        if ok { announce("Zugriff widerrufen") }
        return ok
    }

    // MARK: Belege abspielen (nur „Mit Audio“)

    /// Liegt Audio zum offenen Meeting? Gecacht (`refreshAudioState`), nie je Render im Dateisystem nachsehen.
    func hasAudio() -> Bool { audioAvailable }

    @Published private(set) var audioAvailable = false
    /// Audio-Köpfe des offenen Meetings (Ende über beide Spuren), für das Angebot „aus Audio nachtragen“
    private(set) var audioSummary: MeetingAudioRecovery.AudioSummary = .none

    /// Audio-Stand neu lesen: beim Öffnen, nach dem Stopp, nach dem Schützen (Ordner zieht um), nach dem Nachtragen.
    /// Liest nur Verzeichnis und WAV-Köpfe, einmal je Anlass.
    func refreshAudioState() {
        refreshVideoInfo()
        guard let m = meeting, m.consent.mode.keepsAudio, !isActive else {
            audioAvailable = false; audioSummary = .none; return
        }
        audioAvailable = audioFile(m, .microphone) != nil || audioFile(m, .system(process: nil)) != nil
        audioSummary = audioAvailable ? MeetingAudioRecovery.summary(m, audioRoot: Self.audioRoot) : .none
    }

    // MARK: Nachtranskription aus dem Audio (D-022)

    /// Meeting, dessen Audio gerade nachgetragen wird (nil = keins)
    @Published private(set) var retranscribingMeetingID: String?
    /// Fortschritt 0…1 des laufenden Nachtragens
    @Published private(set) var retranscribeProgress: Double = 0
    private var retranscribeTask: Task<Int?, Never>?

    /// läuft das Nachtragen für das offene Meeting
    var retranscribing: Bool { retranscribingMeetingID != nil && retranscribingMeetingID == meeting?.id }

    /// Fertiges „Mit Audio“-Meeting, dem Text fehlt (offene Lücke, kein Transkript, oder abgestürzt mit längerem Audio)
    var canRetranscribe: Bool {
        guard let m = meeting, isFinished, !finishing, !retranscribing else { return false }
        return MeetingAudioRecovery.canRecover(m, audio: audioSummary)
    }

    /// Fehlende Stellen aus `audio/<profil>/<id>/{mic,system}` neu erkennen, mit Tells Erkennung auf diesem Mac (auch
    /// POINT/Kunde, nie Cloud). Nur neue Segmente kommen dazu, in den Stand von jetzt: Notizen, Titel, Profil, Zeitanker
    /// und was inzwischen per Sync gelöscht wurde, bleiben. Abbrechbar (`cancelRetranscribe`, Öffnen, Start, Löschen).
    /// Rückgabe: neue Segmente, nil = nichts gemacht.
    @discardableResult
    func retranscribeFromAudio() async -> Int? {
        guard let m = meeting, isFinished, !finishing, m.consent.mode.keepsAudio else { return nil }
        // ein abgebrochener Lauf übernimmt noch sein Teilergebnis: nie zwei Läufe auf demselben Stand
        guard retranscribeTask == nil else {
            if retranscribingMeetingID != m.id { problem = "Das vorige Nachtragen endet gerade. Gleich kannst du es erneut versuchen." }
            return nil
        }
        guard recognitionReady() else {
            problem = "Die Spracherkennung lädt noch. Gleich kannst du es erneut versuchen."
            return nil
        }
        problem = nil
        let activity = archiveStore.processingLease(m.id)
        defer { activity?.finish() }
        retranscribingMeetingID = m.id
        retranscribeProgress = 0
        let task = Task { [weak self] () -> Int? in await self?.runRetranscribe(m) }
        retranscribeTask = task
        let n = await task.value
        if retranscribeTask == task { retranscribingMeetingID = nil; retranscribeTask = nil }
        if n != nil { refreshAudioState() }
        return n
    }

    /// Laufendes Nachtragen beenden; Erkanntes wird eingetragen, der Rest bleibt offen. Der Lauf bleibt registriert, bis
    /// er wirklich endet und sein Teilergebnis auf dem MainActor übernommen hat (`retranscribeFromAudio` gibt ihn frei).
    func cancelRetranscribe() {
        retranscribeTask?.cancel()
    }

    private func runRetranscribe(_ m: Meeting) async -> Int? {
        let id = m.id
        let progress: MeetingAudioRecovery.Progress = { [weak self] p in
            Task { @MainActor in if self?.retranscribingMeetingID == id { self?.retranscribeProgress = p } }
        }
        let r: MeetingAudioRecovery.Outcome
        do {
            r = try await MeetingAudioRecovery.retranscribe(m, audioRoot: Self.audioRoot, onDevice: true, progress: progress) { [weak self] samples in
                guard let text = await self?.recognize(samples) else { throw MeetingsError.noTranscript }
                return text
            }
        } catch MeetingAudioRecovery.Failure.notOnDevice(let p) {
            problem = "\(p.shortTitle): Nachtragen nur mit der Erkennung auf diesem Mac."
            return nil
        } catch {
            problem = (error as? LocalizedError)?.errorDescription ?? "Nachtragen ging nicht."
            return nil
        }
        // inzwischen geschlossen, ein anderes Meeting offen oder gelöscht: nichts zurückschreiben
        guard var cur = meeting, cur.id == id, !journalWriter.isFenced(id) else { return nil }
        if !r.added.isEmpty || !r.resolved.isEmpty || !r.opened.isEmpty {
            let wasReady = cur.resultNotice?.phase == .ready
            cur = MeetingAudioRecovery.apply(r, to: cur)
            cur.resultNotice = MeetingResultNotice(meeting: cur, at: now())
            if !wasReady { pendingTranscript = cur.id }
            meeting = cur
            refreshSegments()
            markDirty()
            guard commit() else {
                // ungesicherter Stand bleibt sichtbar und vorgemerkt, „Erneut sichern“ schreibt ihn
                problem = Self.unsavedNotice
                return r.added.count
            }
        }
        problem = Self.retranscribeNotice(r)
        if !r.added.isEmpty { await refreshSummary() }
        return r.added.count
    }

    /// Ehrliche Rückmeldung nach dem Nachtragen, nil = alles nachgetragen
    static func retranscribeNotice(_ r: MeetingAudioRecovery.Outcome) -> String? {
        var parts: [String] = []
        if r.cancelled {
            parts.append(r.added.isEmpty ? "Nachtragen abgebrochen, die Lücken bleiben offen." : "Nachtragen abgebrochen. Erkanntes ist eingetragen, der Rest bleibt offen.")
        } else if r.failedChunks > 0 {
            let places = r.failedChunks == 1 ? "an einer Stelle" : "an \(r.failedChunks) Stellen"
            parts.append(r.added.isEmpty ? "Die Erkennung im Audio ging \(places) nicht." : "Die Erkennung im Audio ging \(places) nicht, der Rest ist nachgetragen.")
        } else if r.added.isEmpty {
            parts.append("In den Lücken war keine Sprache zu erkennen.")
        }
        if let t = r.uncertainAfter {
            parts.append("Nach dem Gerätewechsel bei \(MeetingTime.label(t)) ist unklar, wo das Audio liegt. Dort trägt Tell nichts ein.")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// Ab dem Beginn des Belegs abspielen (Spur des Sprechers). false = kein Audio, dann bleibt es beim Textbeleg.
    @discardableResult
    func play(_ e: Evidence) -> Bool {
        guard let m = meeting else { return false }
        let source = m.segment(e.segmentId)?.source ?? (e.speakerId == "owner" ? .microphone : .system(process: nil))
        guard let hit = audioLocation(m, source, e.t0) ?? audioLocation(m, .microphone, e.t0) else { return false }
        let ok = playAudio(hit.url, hit.offset)
        playingFrom = ok ? e.t0 : nil
        return ok
    }

    func stopPlayback() {
        Self.player?.stop()
        Self.player = nil
        playingFrom = nil
    }

    private static var player: AVAudioPlayer?

    static func playFromDisk(_ url: URL, _ t: Double) -> Bool {
        guard let p = try? AVAudioPlayer(contentsOf: url) else { return false }
        p.currentTime = max(0, min(t, p.duration - 0.1))
        player?.stop()
        player = p
        return p.play()
    }

    /// Meeting-Sekunde → Datei und Dateiposition (Abschnitt aus `timeline.json`, Altdaten ab 0 aneinander)
    static func consentAudioLocation(_ m: Meeting, _ source: AudioSource, _ t: Double) -> (url: URL, offset: Double)? {
        MeetingAudioRecovery.locate(m, track: source == .microphone || source == .room ? "mic" : "system", at: t, audioRoot: audioRoot)
    }

    /// erste fertige WAV-Datei der Spur unter `data/meetings/audio/<profil>/<id>/<spur>`
    static func consentAudioFile(_ m: Meeting, _ source: AudioSource) -> URL? {
        let track = source == .microphone || source == .room ? "mic" : "system"
        return MeetingAudioRecovery.locate(m, track: track, at: 0, audioRoot: audioRoot)?.url
    }

    // MARK: Deep-Link (`tell://meeting/<id>/<seg>?rev=<n>`)

    /// Öffnet das Meeting, klappt die Transkript-Schublade auf und hebt das Segment hervor. Mit Audio spielt es ab
    /// dieser Stelle, ohne Audio zeigt es nur die Stelle. Während einer Aufnahme nur das laufende Meeting.
    @discardableResult
    func open(link: AgentShareStore.Link) -> Bool {
        if finishing, meeting?.id != link.meeting {
            problem = Self.finishingNotice
            return false
        }
        if isActive, meeting?.id != link.meeting {
            problem = "Während der Aufnahme bleibt dieses Meeting offen."
            return false
        }
        if meeting?.id != link.meeting || !(isActive || isFinished) {
            reloadArchive()
            guard let m = archive.first(where: { $0.id == link.meeting }) ?? archiveStore.meeting(link.meeting) else {
                problem = "Dieses Meeting gibt es auf diesem Mac nicht."
                return false
            }
            open(m)
            guard meeting?.id == link.meeting else { return false }
        }
        screen = .document
        drawer = .transcript
        onOpenWindow()
        guard let id = link.segment, let m = meeting, let seg = m.segment(id) else { return true }
        // vermutetes Echo zeigt auf das Original, das im Transkript steht
        var target = seg
        for f in seg.flags { if case .suspectedEcho(let of) = f, let o = m.segment(of) { target = o } }
        focusedSegment = target.id
        if hasAudio() { play(Evidence(segment: target, quote: target.text)) }
        return true
    }

    // MARK: Call-Erkennung (nur Vorschlag)

    /// Prozessliste auswerten. Darf `suggestion` setzen, nie eine Aufnahme starten.
    func observe(processes: [(bundleID: String, runningInput: Bool)], selfBundleID: String? = Bundle.main.bundleIdentifier,
                 window: CallDetectionPolicy.Window? = nil) {
        if let d = dismissedCall, !processes.contains(where: {
            $0.runningInput && CallDetectionPolicy.applicationID($0.bundleID) == d.bundleID
        }) { dismissedCall = nil }
        let call = CallDetectionPolicy.suggestion(processes: processes, selfBundleID: selfBundleID,
                                                  window: window, dismissed: isActive ? nil : dismissedCall)
        // Ein weggeklickter Meet-Tab unterdrückt keinen Zoom-Call im selben Browser.
        guard !isActive else {
            callAppActive = call != nil
            if let call { dismissedCall = call }
            callSuggestion = nil
            if suggestion != nil { suggestion = nil }
            return
        }
        callSuggestion = call
        updateSuggestion()
    }

    /// Kalendertermine auswerten (lokal gelesen, `LocalCalendarMonitor`). Darf `suggestion` setzen, nie eine Aufnahme
    /// starten (§ 201 StGB): Mikrofon und Systemaudio öffnen sich erst mit dem Klick auf „Notizen starten“.
    func observe(events: [CalendarEventCandidate]) {
        upcomingEvent = isActive ? nil : CalendarDetectionPolicy.evaluateUpcoming(events: events, now: now(), dismissed: dismissedEvents)
        updateSuggestion()
    }

    /// Call und Termin zu einem Hinweis: Call-App mit Termin-Titel, sonst der Termin allein
    private func updateSuggestion() {
        guard !isActive else { return }
        var s = callSuggestion ?? upcomingEvent.map(MeetingSuggestion.init(event:))
        s?.event = upcomingEvent
        if s != suggestion { suggestion = s }
    }

    func dismissSuggestion() {
        if let callSuggestion { dismissedCall = callSuggestion }
        if let e = suggestion?.event { dismissedEvents.insert(e.id) }
        callSuggestion = nil
        upcomingEvent = nil
        suggestion = nil
    }

    /// Adaptiver Poll-Takt für die CoreAudio-Call-Erkennung:
    /// - 3 s bei laufender Aufnahme, aktivem/weggeklicktem Call-Hinweis oder Call-Kandidat im Vordergrund
    /// - 9 s wenn eine native Hintergrund-Call-App läuft (Zoom, Teams, Webex, FaceTime, WhatsApp, Discord)
    /// - 15 s im echten Leerlauf (kein Kandidat vorne, keine native Call-App aktiv)
    enum CallDetectionCadence {
        static let activeInterval: TimeInterval = 3
        static let backgroundCandidateInterval: TimeInterval = 9
        static let idleInterval: TimeInterval = 15

        /// Native Call-Apps, die auch im Hintergrund (ohne Fensterfokus) einen Call-Vorschlag auslösen können.
        /// Browser und Slack lösen laut `CallDetectionPolicy` nur im Vordergrund aus.
        static let backgroundCallBundles: Set<String> = [
            "us.zoom.xos",
            "com.microsoft.teams2", "com.microsoft.teams",
            "com.cisco.webexmeetingsapp", "Cisco-Systems.Spark",
            "com.apple.FaceTime",
            "net.whatsapp.WhatsApp", "desktop.WhatsApp",
            "com.hnc.Discord",
        ]

        static func hasBackgroundCallCandidate(runningBundleIDs: some Sequence<String>) -> Bool {
            runningBundleIDs.contains { backgroundCallBundles.contains($0) }
        }

        static func interval(isRecording: Bool, hasActiveOrDismissedCall: Bool,
                             frontmostIsCandidate: Bool, hasBackgroundCandidate: Bool) -> TimeInterval {
            if isRecording || hasActiveOrDismissedCall || frontmostIsCandidate {
                return activeInterval
            }
            if hasBackgroundCandidate {
                return backgroundCandidateInterval
            }
            return idleInterval
        }
    }

    /// Adaptiv die Prozessliste lesen (öffnet kein Gerät): 3 s bei Kandidat/Call, 9 s mit Hintergrund-Call-App, 15 s im Leerlauf.
    /// App-Wechsel auf einen Kandidaten weckt sofort wieder auf 3 s auf. Nur in der laufenden App, nie im Selftest oder Render.
    func startCallDetection() {
        stopCallDetection()
        callDetectionActive = true
        let ws = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.didLaunchApplicationNotification] {
            callDetectionObservers.append(ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.handleCallDetectionAppChange() }
            })
        }
        scheduleNextCallDetectionPoll(after: currentCallDetectionInterval(frontmost: MeetingDetector.frontmost()))
    }

    func stopCallDetection() {
        callDetectionActive = false
        detectionTimer?.invalidate()
        detectionTimer = nil
        let ws = NSWorkspace.shared.notificationCenter
        for token in callDetectionObservers { ws.removeObserver(token) }
        callDetectionObservers.removeAll()
    }

    private func currentCallDetectionInterval(frontmost: MeetingDetector?) -> TimeInterval {
        let activeCall = callSuggestion != nil || dismissedCall != nil || callAppActive
        if isActive || activeCall || frontmost != nil {
            return CallDetectionCadence.activeInterval
        }
        let runningIDs = NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier)
        let hasBackground = CallDetectionCadence.hasBackgroundCallCandidate(runningBundleIDs: runningIDs)
        return CallDetectionCadence.interval(
            isRecording: false,
            hasActiveOrDismissedCall: false,
            frontmostIsCandidate: false,
            hasBackgroundCandidate: hasBackground
        )
    }

    private func scheduleNextCallDetectionPoll(after interval: TimeInterval) {
        guard callDetectionActive else { return }
        detectionTimer?.invalidate()
        currentDetectionInterval = interval
        let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollProcesses() }
        }
        timer.tolerance = min(interval * 0.25, 2.0)
        detectionTimer = timer
    }

    private func handleCallDetectionAppChange() {
        guard callDetectionActive else { return }
        let desired = currentCallDetectionInterval(frontmost: MeetingDetector.frontmost())
        guard desired < currentDetectionInterval else { return }
        let elapsed = monotonic() - lastDetectionPollUptime
        if elapsed >= desired {
            guard !detecting else { return }
            detectionTimer?.invalidate()
            detectionTimer = nil
            currentDetectionInterval = desired
            pollProcesses()
        } else {
            scheduleNextCallDetectionPoll(after: max(0.25, desired - elapsed))
        }
    }

    private func pollProcesses() {
        guard !detecting else { return }
        detecting = true
        let front = MeetingDetector.frontmost()
        Task.detached(priority: .utility) { [weak self] in
            let usage = CoreAudioProcesses.inputUsage()
            let evidence = front?.window(using: usage)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.detecting = false
                self.lastDetectionPollUptime = self.monotonic()
                let currentFront = MeetingDetector.frontmost()
                self.observe(processes: usage, window: front == currentFront ? evidence : nil)
                self.scheduleNextCallDetectionPoll(after: self.currentCallDetectionInterval(frontmost: currentFront))
            }
        }
    }

    // MARK: Hilfen

    static func makeID() -> String { String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)).lowercased() }

    static var audioRoot: URL { TellHome.url.appendingPathComponent("data/meetings/audio", isDirectory: true) }

    /// Audio-Ordner `audio/<profil>/<id>`. Eine ID, die einen Pfad bilden könnte, landet in einem leeren Platzhalter
    /// statt außerhalb (Start lehnt sie ohnehin ab, `MeetingID.isSafe`).
    static func audioDirectory(profile: MeetingPrivacyProfile, meetingID: String) -> URL {
        audioRoot.appendingPathComponent(profile.rawValue, isDirectory: true)
            .appendingPathComponent(MeetingID.isSafe(meetingID) ? meetingID : "_invalid", isDirectory: true)
    }

    /// Nach einem Absturz liegengebliebene `.wav.part` unter `audio/<profil>/<id>/{mic,system}` abschließen. Läuft beim
    /// Start vor der Frist-Löschung und vor der Meeting-Wiederherstellung. Rückgabe: geheilte Dateien.
    @discardableResult
    static func recoverAudioOrphans() -> [URL] {
        let root = TellHome.url.appendingPathComponent("data/meetings/audio", isDirectory: true)
        let fm = FileManager.default
        var healed: [URL] = []
        for p in MeetingPrivacyProfile.allCases {
            for meeting in (try? fm.contentsOfDirectory(at: root.appendingPathComponent(p.rawValue, isDirectory: true), includingPropertiesForKeys: nil)) ?? [] {
                for track in ["mic", "system"] {
                    healed += RecordingStore.recoverOrphans(in: meeting.appendingPathComponent(track, isDirectory: true))
                }
            }
        }
        if !healed.isEmpty { NSLog("Tell Meetings: %d abgebrochene Audiodateien abgeschlossen", healed.count) }
        return healed
    }

    /// Einwilligungs-Audio nach Profilfrist löschen (beim Start der App und nach jedem Meeting).
    static func sweepAudio(now: Date = Date()) {
        let root = TellHome.url.appendingPathComponent("data/meetings/audio", isDirectory: true)
        for p in MeetingPrivacyProfile.allCases {
            let dir = root.appendingPathComponent(p.rawValue, isDirectory: true)
            for meeting in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] {
                for track in ["mic", "system"] {
                    let d = AudioRetention.sweep(directory: meeting.appendingPathComponent(track), profile: p,
                                                 meetingTitle: meeting.lastPathComponent, now: now)
                    if d.files > 0 { NSLog("Tell Meetings: %@", d.logLine) }
                }
            }
        }
    }

    static func liveCapture(mic: any TrackSink, system: any TrackSink) throws -> any MeetingCapture {
        guard #available(macOS 14.2, *) else { throw MeetingsError.needsNewerMac }
        // globaler Tap (alles außer Tell): Browser-Calls spielen Ton oft aus Hilfsprozessen ab
        let inner = DualTrackCapture(micSink: mic, systemSink: system, target: .global)
        // Gemeinsamer Mikrofon-Entscheider wie Diktat und Clips: AirPods bleiben in Stereo, nie HFP
        return RoutedMeetingCapture(inner: inner, route: CaptureRoute.current(for: .meetings))
    }

    /// Reine Planung für Meetings (testbar): dieselbe Entscheidung wie Diktat und Clips.
    static func microphoneChoice(preferredUID: String?, devices: [AudioDevices.Device], systemDefault: AudioDevices.Device?,
                                 avoidBluetooth: Bool = true) -> AudioDevices.Choice {
        CaptureRoute.resolve(for: .meetings, preferredUID: preferredUID, devices: devices,
                             systemDefault: systemDefault, avoidBluetooth: avoidBluetooth)
    }

    static func describe(_ error: Error) -> String {
        let text = "\(error)"
        if text.contains("Process Tap") { return "Systemaudio fehlt. Erlaube Tell die Systemaudioaufnahme in den Datenschutz-Einstellungen." }
        if text.contains("561017449") || text.lowercased().contains("microphone") { return "Mikrofon ist nicht freigegeben." }
        if text.contains("-10875") { return "Mikrofon konnte nicht geöffnet werden. Prüfe dein Eingangsgerät in den Einstellungen." }
        return "Aufnahme ging nicht: \(error.localizedDescription)"
    }

    static func describeSystemUnavailable(_ raw: String) -> String {
        if raw.contains("Process Tap") {
            return "Nur Mikrofon aktiv. Systemaudio ist noch nicht erlaubt."
        }
        return "Nur Mikrofon aktiv. Systemaudio konnte nicht geöffnet werden."
    }
}


// MARK: - Meeting-Video (opt-in, nur das Call-Fenster, lokal)

extension MeetingsController {
    var videoOptIn: Bool { mode.recordsVideo }
    /// Profile ohne Netz-Allowlist (POINT, Kunde) filmen nie
    var canRecordVideo: Bool { profile.allowsMeetingVideo }

    /// Opt-in vor dem Start (Standard AUS, nie Auto-Start). Video braucht Ton mit Einwilligung: der Modus wird `consentVideo`.
    func setVideoOptIn(_ on: Bool) {
        guard !isActive, !isFinished else { return }
        if on {
            guard profile.allowsMeetingVideo else {
                problem = "Video gibt es nur im Profil Standard. \(profile.shortTitle) bleibt ohne Bild."
                return
            }
            if !mode.recordsVideo { modeBeforeVideo = mode }
            mode = .consentVideo
        } else if mode.recordsVideo {
            mode = modeBeforeVideo
        }
    }

    /// Fertiger Satz für den Call-Chat (Bild und Ton), 1 Klick; zählt als Einwilligung per Chat im Protokoll
    var videoNoticeText: String {
        ConsentNotice.chatText(mode: .consentVideo, profile: profile, videoRetentionDays: meeting?.videoRetentionDays ?? MeetingVideo.defaultRetentionDays)
    }

    func copyVideoNotice(to pb: NSPasteboard = .general) {
        pb.clearContents()
        pb.setString(videoNoticeText, forType: .string)
        noticeCopiedAt = now()
    }

    /// Fenster suchen und starten. Eindeutiges Call-Fenster: sofort; sonst `needsWindow` mit Liste. Nie Vollbild.
    func beginVideo() {
        // Ein zweites Video überschriebe das `video.mp4` von vor der Pause.
        guard isRecording, let m = meeting, m.consent.mode.recordsVideo, m.profile.allowsMeetingVideo, videoRecorder == nil,
              !m.hasVideo, videoState != .starting else { return }
        videoState = .starting
        videoStartTask = Task { [weak self] in await self?.resolveVideoWindow() }
    }

    private func resolveVideoWindow() async {
        do {
            let all = try await listVideoWindows()
            guard isRecording, !Task.isCancelled else { return }
            switch CallWindowPolicy.pick(from: all, preferredBundleID: videoHintBundle, excluding: Bundle.main.bundleIdentifier) {
            case .window(let w): await startVideo(window: w)
            case .choose(let list): videoChoices = list; videoState = .needsWindow
            case .none: videoState = .failed("Kein Fenster gefunden. Öffne den Call und suche erneut.")
            }
        } catch {
            if !Task.isCancelled { videoFailed(error) }
        }
    }

    func chooseVideoWindow(_ w: CallWindowCandidate) {
        guard isRecording, videoRecorder == nil, videoState != .starting else { return }
        videoState = .starting
        videoStartTask = Task { [weak self] in await self?.startVideo(window: w) }
    }

    private func startVideo(window w: CallWindowCandidate) async {
        guard isRecording, !Task.isCancelled, let m = meeting, m.profile.allowsMeetingVideo, videoRecorder == nil else { return }
        do {
            let rec = try makeVideoRecorder(Self.audioDirectory(profile: m.profile, meetingID: m.id), w, videoTapMic, videoTapSystem)
            startingVideoRecorder = rec
            defer { if startingVideoRecorder === rec { startingVideoRecorder = nil } }
            rec.onInterrupted = { [weak self, weak rec] reason in
                Task { @MainActor in
                    guard let self, let rec else { return }
                    if self.videoRecorder === rec {
                        await self.finishVideo(reason: "Video beendet: \(reason). Das Aufgenommene ist gesichert.")
                    } else if self.startingVideoRecorder === rec {
                        rec.stopReceiving()
                    }
                }
            }
            try await rec.start()
            // während des Starts gestoppt oder Profil strenger: gar nicht erst behalten
            guard isRecording, !Task.isCancelled, meeting?.profile.allowsMeetingVideo == true else { await rec.cancel(); return }
            videoRecorder = rec
            videoChoices = []
            if let reason = rec.stopReason {
                videoStartTask = nil
                await finishVideo(reason: "Video beendet: \(reason). Das Aufgenommene ist gesichert.")
                return
            }
            videoState = .recording(window: w.label)
            announce("Video-Aufnahme läuft")
        } catch {
            if !Task.isCancelled { videoFailed(error) }
        }
    }

    private func videoFailed(_ error: Error) {
        NSLog("Tell Meetings: Video nicht gestartet (%@)", String(describing: error))
        videoState = .failed(Self.describeVideo(error))
    }

    static func describeVideo(_ error: Error) -> String {
        if let e = error as? MeetingVideoError { return e.description }
        let text = "\(error)"
        if text.contains("-3801") || text.lowercased().contains("declined") { return MeetingVideoError.noScreenPermission.description }
        return "Video ging nicht: \(error.localizedDescription)"
    }

    /// Video beenden (Klick oder Meeting-Ende, Fenster zu, Profil strenger). Datei wird `video.mp4`, Ablauf zählt ab jetzt.
    /// Das Meeting bleibt davon unberührt. Ein Start, der noch läuft, bricht ab und räumt auf, bevor es hier weitergeht.
    func finishVideo(reason: String?) async {
        videoRecorder?.stopReceiving()
        startingVideoRecorder?.stopReceiving()
        startingVideoRecorder = nil
        if let start = videoStartTask {
            start.cancel()
            _ = await ChunkedPolish.withDeadline(ms: Self.videoStartLimit * 1000) { await start.value }
            if videoStartTask == start { videoStartTask = nil }
        }
        guard let rec = videoRecorder else {
            await videoFinish?.value
            if videoState.isActive { videoState = .off }
            videoChoices = []
            return
        }
        videoRecorder = nil
        let work = Task { await saveVideo(rec, reason: reason) }
        videoFinish = work
        await work.value
        videoFinish = nil
    }

    private func saveVideo(_ rec: MeetingVideoRecorder, reason: String?) async {
        do {
            let f = try await rec.finish()
            meeting?.attachVideo(retentionDays: meeting?.videoRetentionDays, finishedAt: now())
            markDirty()
            videoState = .off
            if let why = reason ?? f.interruption { problem = why }
            announce("Video gespeichert")
        } catch {
            NSLog("Tell Meetings: Video nicht gespeichert (%@)", String(describing: error))
            videoState = .failed("Das Video ließ sich nicht speichern. Text und Ton sind gesichert.")
        }
    }

    func stopVideo() { Task { await finishVideo(reason: nil) } }

    // MARK: Karte im fertigen Meeting

    func refreshVideoInfo() {
        guard let m = meeting, m.hasVideo, !isActive,
              let url = cleanup.videoURL(profile: m.profile, meetingID: m.id),
              let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber else { videoInfo = nil; return }
        videoInfo = VideoInfo(bytes: size.int64Value, expiresAt: m.videoExpiresAt, canExportToClips: m.canExportVideoToClips,
                              lockReason: m.profile.canExportVideoToClips ? nil : ClipSharePolicy(profile: m.profile).lockReason)
    }

    /// „Video jetzt löschen“: nur die Videodatei, Transkript, Notizen und Audio bleiben
    @discardableResult
    func deleteVideo() -> Bool {
        guard var m = meeting, isFinished, !finishing, m.hasVideo else { return false }
        let c = cleanup
        var ok = c.removeVideoFiles(profile: m.profile, meetingID: m.id)
        for p in MeetingPrivacyProfile.allCases where p != m.profile { ok = c.removeVideoFiles(profile: p, meetingID: m.id) && ok }
        guard ok else { problem = "Das Video ließ sich nicht löschen."; return false }
        m.clearVideo()
        meeting = m
        markDirty()
        commit()
        refreshVideoInfo()
        announce("Video gelöscht")
        return true
    }

    /// Fertiges Video als lokales Clip-Paket in TellClips. Gesperrte Profile (POINT/Kunde) werfen vor jedem Dateizugriff.
    @discardableResult
    func openMeetingVideoInClips(meetingID: String) async -> ClipPackage? {
        guard let m = meeting?.id == meetingID ? meeting : archiveStore.meeting(meetingID) else {
            problem = "Dieses Meeting gibt es auf diesem Mac nicht."
            return nil
        }
        guard m.hasVideo else { problem = "Zu diesem Meeting liegt kein Video."; return nil }
        guard m.profile.canExportVideoToClips else {
            problem = ClipSharePolicy(profile: m.profile).lockReason ?? "Dieses Profil lässt keine Kopie unter Videos zu."
            return nil
        }
        guard let url = cleanup.videoURL(profile: m.profile, meetingID: m.id), FileManager.default.fileExists(atPath: url.path) else {
            problem = "Die Videodatei liegt nicht mehr auf diesem Mac."
            return nil
        }
        do {
            let pkg = try await ClipVideoImport.importVideo(at: url, profile: m.profile, title: m.title.isEmpty ? "Meeting-Video" : m.title,
                                                             createdAt: m.startedAt, store: clipStore)
            problem = nil
            onClipImported(pkg)
            announce("Kopie liegt unter Videos")
            return pkg
        } catch {
            problem = (error as? ClipVideoImport.ImportError)?.description ?? "Video ließ sich nicht öffnen: \(error.localizedDescription)"
            return nil
        }
    }

    /// Abgelaufene Videos löschen (Start der App, Rückkehr zur Übersicht). Transkript und Notizen bleiben.
    @discardableResult
    func sweepExpiredVideos() -> MeetingCleanup.VideoSweep {
        let running = isActive || finishing ? meeting?.id : nil
        let c = cleanup
        let r = journalWriter.exclusive { c.sweepExpiredVideos(now: now(), except: running) }
        if r.standardChanged { onSyncableChange() }
        if r.partialsRemoved > 0 { NSLog("Tell Meetings: %d unvollständige Videos entfernt", r.partialsRemoved) }
        if !r.failed.isEmpty { NSLog("Tell Meetings: %d abgelaufene Videos ließen sich nicht löschen, nächster Versuch folgt", r.failed.count) }
        if let id = meeting?.id, r.removed.contains(id), running == nil {
            meeting?.clearVideo()
            refreshVideoInfo()
        }
        return r
    }
}
