@preconcurrency import AVFoundation
import AppKit
import Combine
import ServiceManagement
import os
import SwiftUI
import TellClips
import TellCore
import TellMeetings
import TellMCP

enum TerminationPlan: Equatable {
    case finishRecording, waitForTrailingCapture, finishCaptureForRecovery, none
}

@MainActor
final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let state = AppState()
    private let settings = Settings.shared
    private let hud = HUDController()
    private let monitor = TriggerMonitor()
    private let permissions = PermissionsWindowController()
    private lazy var updater: AppUpdater = {
        let updater = AppUpdater()
        updater.captureBusy = { [weak self] in
            guard let self else { return true }
            return self.recordingActive || self.capture.isRecording || self.hasPendingDictation
                || self.micTestTask != nil || self.state.meetings.hasTerminationWork || self.clips.isActive
        }
        return updater
    }()
    private var statusItem: NSStatusItem!
    private let statusMenu = NSMenu()
    private lazy var mainWindow = MainWindowController(state: state)
    /// Einstellungen im eigenen Fenster (⌘,), merkt den letzten Reiter
    private lazy var settingsWindow = SettingsWindowController(state: state)
    private var meetingHint: MeetingHintPanelController?
    private var micTestTask: Task<Void, Never>?
    private var menuBarObservation: Any?
    /// ein Mikrofon-Objekt für alle Diktate (Spool, Formatwechsel, Vorpuffer)
    private let capture = AudioCapture()
    private var spool: RecordingSpool?
    private let store = DictationStore.shared
    private struct Session {
        var candidates: [DictationProfile] = []
        var overrideID: UUID?
        var profile: DictationProfile?
        var hotkeyID: UUID?
        var mode: Mode
        var app: String?
        var ctx: DictationContext
        var element: AXUIElement?
        var terms: [String]
        var rawMode: Bool
        var rewrite: Bool
        var boostTerms: [String]
        /// „Direkt an T3“: Text geht als Nachricht an einen T3-Chat statt an den Cursor
        var t3 = false
        var id = 0
        /// Kontext wird nach dem Pillen-Start abseits des Main-Threads gelesen
        var ctxTask: Task<(DictationContext, AXRef?), Never>?
        var ctxApplied = false
        var followsPending = false
        /// Erkennung schon beim Sprechen (ab 25 s)
        var stream: StreamingASR?
        /// Vor-Erkennung am Sprechende (unter 25 s)
        var speculation: SpeculativeASR?
        var timings = DictationTimings()
        /// Generation der Aufnahme in `AudioCapture`, beim Start gemerkt: eine verspätete Stopp-Aufgabe nimmt nie das
        /// Audio der nächsten Aufnahme
        var captureGeneration: Int?
        /// Schnelle Feldprüfung (AXSecureTextField/Secure Input) nach dem Aufnahmestart. Bis ihr Ergebnis feststeht,
        /// liegt das Audio nur im RAM; ein geschütztes Feld bekommt nie einen SSD-Spool.
        var fieldCheckTask: Task<Bool, Never>?
        /// Token für „Diktat nicht ins Meeting“ (nil = aus)
        var dictationExclusionToken: Int?
        /// Beim Start privat (Inkognito oder ausgeschlossene App vorne): gilt bis zum Speichern, auch für App-Shots
        var privateStart = false
        var deviceOnly = false
        /// Beim Start war eine ausgeschlossene App vorne (Passwort-Manager): kein Bild, kein Bildschirm-/Feldtext
        var excludedStart = false
        /// Voice-Edit: beim Lesen gebundenes Ziel (App/PID, Feld, Auswahlbereich, Ausgangstext)
        var voiceEditTarget: VoiceEditTarget?
        /// Spool konnte nicht angelegt werden: Aufnahme läuft im RAM weiter, Abschluss versucht Rettungs-Spool
        var spoolFailed = false
    }
    private var session: Session?
    private var sessionCounter = 0
    private var dictationExclusionCounter = 0
    /// Beendete Aufnahmen/Erkennungen/Übergaben (für ⌘Q, `followsPending`, Menü)
    private var pendingDictations = 0
    private var hasPendingDictation: Bool { pendingDictations > 0 }
    /// Nur Ziel-Paste + Cursor-Anpassung sind seriell geordnet; die Tickets werden in Loslass-Reihenfolge vergeben.
    private let pasteGate = DeliveryGate()
    /// Ein späteres Ergebnis darf nur das HUD steuern, solange keine neue Aufnahme läuft und keine spätere Sitzung begonnen hat.
    nonisolated static func isCurrentSession(id: Int, recordingActive: Bool, sessionCounter: Int) -> Bool {
        !recordingActive && (id == 0 || sessionCounter == id)
    }
    /// Normale Diktate sichern auf der SSD; Inkognito/ausgeschlossene Apps und ein geschütztes Feld schreiben nie Audio.
    nonisolated static func shouldCreateDictationSpool(privateStart: Bool, secure: Bool) -> Bool {
        !privateStart && !secure
    }
    /// Muss ⌘Q/Beenden aufs Diktat warten (aktive Aufnahme oder laufende Erkennung/Übergabe)?
    nonisolated static func hasDictationTerminationWork(recordingActive: Bool, captureRecording: Bool, queuePending: Bool) -> Bool {
        recordingActive || captureRecording || queuePending
    }
    /// Laufende T3-/App-Shot-Aufnahme: offene Chats, gewähltes Ziel und die Bilder
    private struct T3Run {
        var threads: [T3Thread]
        var index: Int
        var clipboardMode = false
        let shots: AppShotSession
        /// nach dem Loslassen: fertige Bilder mit ihrem Kontext
        var result: Task<AppShotResult, Never>?
        var target: T3Thread { threads[index] }
    }
    private var t3Run: T3Run?
    private let drawOverlay = AppShotDrawOverlay()
    private let shotStrip = AppShotStrip()
    /// Videos (Bildschirm, Kamera, Stimme): eigenes Feature, teilt sich nur die Zeichenfläche mit dem App-Shot
    private lazy var clips = ClipsController(drawOverlay: drawOverlay)
    private var videoBag: Set<AnyCancellable> = []
    /// Tell-Fenster war vor der Video-Aufnahme offen: beim Abbrechen wieder zeigen
    private var reopenAfterVideo = false
    private var t3HintTask: Task<Void, Never>?
    private let watcher = AutoLearnWatcher()
    private let repaste = RepasteHotkey()
    private var lastPasted: String?
    /// Diktat-Rettung (P0 #5): nicht eingefügtes Diktat, bis der Nutzer es bewusst einfügt
    private let rescueBuffer = RescueBuffer()
    /// Audio-Wahrheit (D-008): Wächter der laufenden Aufnahme, Prüftakt auf dem Main-Actor
    private var watchdog = AudioWatchdog()
    private var watchdogTimer: Timer?
    /// Störung in der zuletzt beendeten Aufnahme (Trace `mic_fault`)
    private var lastMicFault = false
    private var recordingActive = false {
        didSet {
            if state.dictating != recordingActive { state.dictating = recordingActive }
            if recordingActive { modelMaintenance?.cancel() }
            else { scheduleModelMaintenance() }
        }
    }
    /// läuft nur, solange eine Berechtigung fehlt oder der Tap aus ist
    private var permTimer: Timer?
    private var permObservers: [NSObjectProtocol] = []
    /// D-011: zuletzt aktiver Coding-Agent (nur Ereignisse, kein Takt)
    private var agentTracker = CodingAgentTracker()
    /// letzte Neural-Engine-Nutzung (Diktat oder Anwärmen) und letzte Zustandsprüfung
    private var lastANEUse = Date()
    private var lastStatusCheck = Date.distantPast

    func applicationDidFinishLaunching(_ notification: Notification) {
        #if DEBUG || TELL_DEV
        VMStage.seed()
        #endif
        MainMenu.install(target: self, openSettings: #selector(openSettingsAction(_:)), openSearch: #selector(openSearchAction(_:)),
                         openSection: #selector(openSectionAction(_:)), closeWindows: #selector(closeWindowsAction(_:)))
        setupStatusItem()
        // Hotkey sofort registrieren, bevor Cleanup-Jobs oder Modellwartezeit den Start aufhalten.
        configureHotkey()
        DockPresence.shared.dictating = { [weak self] in self.map { $0.recordingActive || $0.hasPendingDictation } ?? false }
        _ = ScreenCaptureAccess.grantedAtLaunch   // vor jedem Klick festhalten
        state.updater = updater   // vor jedem Fenster; ohne Update-Feed bleibt er untätig
        settings.recordFirstUseIfNeeded()   // D-013: lokal, nur der Zeitpunkt des ersten Starts
        WebhookService.shared.resumeIfNeeded()   // offene Wiederholungen nach dem Neustart; ohne webhooks.json nur ein Dateitest
        state.onOpenMain = { [weak self] in self?.openMainWindow() }
        state.onOpenSettings = { [weak self] in self?.openSettingsWindow() }
        state.onMicTest = { [weak self] in self?.toggleMicTest() }
        state.onStopMicTest = { [weak self] in
            guard let self, self.micTestTask != nil, self.state.firstSentence.phase != .listening else { return }
            self.endMicTest(then: self.capture.stopEngineWhenIdle)
        }
        state.firstSentence.startMeter = { [weak self] in
            guard let self, !self.recordingActive, !self.capture.isRecording, self.micTestTask == nil,
                  AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return nil }
            self.startMicTest(seconds: 120)
            guard self.micTestTask != nil, let id = self.capture.recordingGeneration else { return nil }
            return (self.capture, id)
        }
        state.firstSentence.stopMeter = { [weak self] id in
            guard let self, self.micTestTask != nil, !self.recordingActive, self.capture.recordingGeneration == id else { return }
            self.endMicTest(then: self.stopEngineIfIdle)
        }
        state.onWarmModel = { [weak self] in
            guard let self, !self.state.sttReady else { return }
            Task { await self.loadLocalSTT() }
        }
        state.onPermissionsChanged = { [weak self] in self?.tickPermissions() }
        state.onPreviewHUD = { [weak self] in self?.hud.preview() }
        state.onPreviewArrow = { [weak self] in if let self { ArrowShot.shared.demo(from: hud.arrowOrigin) } }
        hud.model.onCancel = { [weak self] in
            guard let self, self.recordingActive else { return }
            self.monitor.forceIdle()
            self.abortRecording()
        }
        hud.model.onT3Cycle = { [weak self] in self?.cycleT3Thread() }
        hud.model.onT3Camera = { [weak self] in self?.t3Run?.shots.toggleShots() }
        // abgebrochene Clips (Absturz, Strom) als `partial` in den Verlauf retten
        Task.detached(priority: .utility) { _ = ClipStore.standard.recoverPartials() }
        clips.micName = { [weak self] in self?.settings.inputDeviceName ?? "Mikrofon" }
        clips.onFinished = { [weak self] clip, fresh in
            guard let self else { return }
            self.state.clipsRevision += 1
            guard fresh else { return }
            self.reopenAfterVideo = false
            self.state.videoHighlight = clip.id
            // wie erwartet nach „Stoppen“: das Video liegt offen da, bereit zum Schneiden und Teilen. Nie mitten ins Diktat.
            if !self.recordingActive { self.openMainWindow(section: .videos) }
        }
        clips.onDismissed = { [weak self] in
            guard let self, self.reopenAfterVideo else { return }
            self.reopenAfterVideo = false
            self.openMainWindow()
        }
        clips.$phase.sink { [weak self] phase in
            let activity: VideoActivity = switch phase {
            case .idle: .idle
            case .recording: .recording
            case .setup, .pickingRegion, .starting, .finishing: .preparing
            }
            Task { @MainActor in if self?.state.videoActivity != activity { self?.state.videoActivity = activity } }
        }.store(in: &videoBag)
        state.onVideo = { [weak self] in self?.toggleVideo() }
        clips.onMessage = { [weak self] text in
            guard let self, !self.recordingActive else { return }
            self.hud.show(.message(text), hideAfter: 3)
        }
        state.onShowPermissions = { [weak self] in self?.showPermissionsWindow() }
        state.onQuit = { NSApp.terminate(nil) }
        state.onRelaunch = { [weak self] in self?.relaunchApp() }
        state.onRepaste = { [weak self] in self?.repasteLast() }
        state.bindRescue(rescueBuffer) { [weak self] id in
            guard let self, case .rescued(_, let shown, _) = self.hud.model.phase, shown == id else { return }
            self.hud.hide()
        }
        state.onRescueInsert = { [weak self] id in self?.insertRescuedFromHistory(id) }
        state.onRescueCopy = { [weak self] id in self?.copyRescuedFromHistory(id) }
        state.repasteTitle = { [weak self] in
            guard let self else { return "Letztes Diktat einfügen" }
            if let item = self.rescueBuffer.current() {
                if item.reason.copyOnly { return "Diktat zum Kopieren anzeigen" }
                return item.isPrivate ? "Privates Diktat einfügen" : "Gesichertes Diktat einfügen"
            }
            return self.rescueBuffer.shortcut == .unavailable ? "Kein Diktat zum Einfügen" : "Letztes Diktat einfügen"
        }
        hud.model.onRescue = { [weak self] id, choice in
            guard let self, !self.recordingActive else { return }
            switch choice {
            case .alreadyThere:
                if self.rescueBuffer.dismiss(id: id) { self.hud.hide() }
            case .recover:
                self.recoverDictation(buttonID: id)
            }
        }
        AgentSettings.settle()
        state.agents.onChange = { [weak self] in
            self?.state.meetings.refreshShare()
            self?.state.clipsRevision += 1
            self?.state.historyRevision += 1
            WebhookService.shared.resumeIfNeeded()
        }
        state.onRetranscribe = { [weak self] url in self?.retranscribe(url) }
        state.onDownloadCtcModel = { [weak self] in self?.downloadCtcModel() }
        state.onGlossaryChanged = { [weak self] in
            self?.reloadGlossaryCache()
            self?.state.deviceSync.scheduleSync()
        }
        // Geräte-Sync: zusammengeführten Stand neu laden (nicht über onGlossaryChanged, sonst Abgleich-Schleife)
        state.deviceSync.onApplied = { [weak self] in
            self?.reloadGlossaryCache()
            self?.state.reloadSnippets()
        }
        state.deviceSync.onMeetingsApplied = { [weak self] c in self?.state.meetings.applySynced(upserted: c.upserted, deleted: c.deleted) }
        state.deviceSync.recordMeetingDeletes = { [weak self] ids in try self?.state.meetings.recordSyncDeletes(ids) }
        state.meetings.onSyncableChange = { [weak self] in self?.state.deviceSync.scheduleSync() }
        state.deviceSync.start()
        lastPasted = store.last()?.text
        capture.onInputLost = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                if self.state.firstSentence.phase == .listening { self.stopMicTest(); return }
                guard self.recordingActive else { return }
                self.monitor.forceIdle()
                self.finishRecording(sendEnter: false)   // kein Eingang mehr: verarbeiten, was da ist
            }
        }
        // läuft auf der Capture-Queue: UserDefaults statt Settings (Main-Actor), Warm-Fenster aus der Lock-Box.
        // Nach Ablauf des Fensters, auf Akku, im Stromsparmodus, bei Bildschirm aus, gesperrter Sitzung oder im
        // Ruhezustand baut kein CoreAudio-Ereignis den Eingang wieder auf.
        let warmBox = warmUntilBox, idleBox = idleStateBox
        capture.stayWarm = {
            let mode = AudioCapture.PreRoll(rawValue: UserDefaults.standard.string(forKey: "preRoll") ?? "") ?? .warm
            return PreRollPolicy.shouldStayWarm(mode: mode, isBluetooth: AudioCapture.activeInputIsBluetooth(),
                                                onBattery: PreRollPolicy.onBattery(), lowPowerMode: PreRollPolicy.lowPowerMode(),
                                                displayInactive: idleBox.withLock { $0.any },
                                                now: Date(), warmUntil: warmBox.withLock { $0 })
        }
        capture.onDeviceChange = { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.refreshMic() } }
        }
        refreshMic()
        micObservation = settings.$inputDeviceUID.dropFirst().removeDuplicates().sink { [weak self] uid in
            guard let self else { return }
            self.settings.inputDeviceName = self.state.inputDevices.first { $0.uid == uid }?.name ?? ""
            DispatchQueue.main.async { MainActor.assumeIsolated {
                self.capture.preferenceChanged()   // umschalten (nie mitten im Diktat)
                self.applyPreRoll()                // Bluetooth-Regel gilt für das neue Gerät
                self.refreshMic()
            } }
        }
        avoidBluetoothObservation = settings.$avoidBluetoothMic.dropFirst().removeDuplicates().sink { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated {
                self?.capture.preferenceChanged()
                self?.applyPreRoll()
                self?.refreshMic()
            } }
        }
        observeSleep()
        preRollObservation = settings.$preRoll.dropFirst().sink { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.applyPreRoll() } }
        }
        applyPreRoll()
        let cleanup = Task.detached(priority: .utility) {
            _ = RecordingStore.recoverOrphans()
            _ = RecordingStore.recoverOrphans(in: DeviceHistory.directory)
            RecordingStore.prune()
        }
        Task { @MainActor [weak self] in
            await cleanup.value
            self?.refreshRecordings()
        }
        MacProfiles.shared.start = { [weak self] id in
            guard let self else { return }
            if !recordingActive { beginRecording(hotkey: id) }
            else if session?.hotkeyID == id { finishRecording(sendEnter: false) }
        }
        MacProfiles.shared.reload()
        repaste.register { [weak self] in MainActor.assumeIsolated { self?.repasteLast() } }
        state.onDownloadCohere = { [weak self] in self?.downloadCohere() }
        state.onCancelCohereDownload = { [weak self] in self?.cohereDownload?.cancel() }
        let paths = CohereModelPaths.standard
        let upgrade = CohereUpgrade.begin(.standard, supported: CohereUpgrade.supported, metal4: CohereSTT.metal4Available,
                                          metalInstalled: paths.metalComplete, coreMLInstalled: paths.coreMLComplete,
                                          parakeetInstalled: !LocalSTT.usableCandidates(SuperWisprHome.asrModelCandidates,
                                                                                        target: LocalSTT.downloadTarget).isEmpty)
        if upgrade != nil { settings.reloadFromDefaults() } // vor dem Beobachter, keine manuelle Wahl schreiben
        let initialChoice = settings.asrChoiceID
        // Auch Meetings und Clips können ein Modell nachladen oder nach einer Frist verlieren.
        let modelChanged: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in await self?.refreshASRStatus() }
        }
        Task {
            await CohereSTT.shared.observeReadiness(modelChanged)
            await LocalSTT.shared.observeReadiness(modelChanged)
            await LocalSTT.shared.useSettings()
            await loadLocalSTT(preferFallback: upgrade?.loadParakeetFirst == true)
            if upgrade?.download == true, settings.asrChoiceID == initialChoice, settings.asrEngine == .cohereNano,
               CohereUpgrade.usesDefault(.standard, supported: CohereUpgrade.supported) {
                downloadCohere(automatic: true)
            }
        }
        observeASREngine()
        reloadGlossaryCache()
        setupMeetings()
        // Vokabel-Boosting: CTC-Modell bei Bedarf einmalig laden (offline: still ohne Boosting weiter)
        boostObservation = settings.$vocabularyBoost.removeDuplicates().sink { [weak self] on in
            guard on else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.downloadCtcModelIfNeeded() } }
        }
        // Warm halten ohne Dauer-Timer: beim Tastendruck (`warmOnIntent`), verdeckt vom Sprechen
        // Berechtigungen: nur pollen, solange etwas fehlt; sonst bei Ereignissen prüfen (App-Wechsel, Aufwachen, Tap aus)
        observePermissionEvents()
        observeCodingAgents()
        updatePermissionPolling()
        settingsObservation = settings.$triggers.dropFirst().sink { [weak self] config in
            self?.monitor.config = config
        }
        observeCLI()
        TellSounds.shared.live = true   // E34: Töne nur im laufenden GUI-Betrieb, Engine entsteht beim ersten Ton

        #if DEBUG || TELL_DEV
        VMStage.shared.start(.init(open: { [weak self] in self?.openMainWindow() },
                                   close: { [weak self] in self?.mainWindow.window?.performClose(nil) },
                                   pill: { [weak self] on in on ? self?.hud.show(.recording(mode: .default, locked: true)) : self?.hud.hide() }))
        #endif

        // Zustand ohne Takt: beim Tastendruck (wenn älter als 60 s), beim Aufwachen und beim Öffnen des Fensters

        Self.migrateLoginItemToTell()

        // Stiller Start (App-Tausch nachts) oder Anmeldeobjekt: kein Fenster, kein Aktivieren
        if Settings.consumeQuietLaunch() { return }
        if !recordingActive { AppPermission.repairStale() }
        let loginLaunch = Self.launchedAsLoginItem()
        // Onboarding verlangt nur Mikrofon + Bedienungshilfen (aktiver Tap); Bildschirmaufnahme erst beim ersten App-Shot
        let allGranted = PermissionsModel.allGranted(mic: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
                                                     accessibility: AXIsProcessTrusted())
        if !settings.onboardingShown || !allGranted || !state.hotkeyActive {
            settings.onboardingShown = true
            showPermissionsWindow()
        } else if !loginLaunch {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                self?.openMainWindow()
            }
        }
    }

    /// Klick aufs Dock-Symbol oder erneuter Start über Spotlight/Finder: das offene Fenster (auch minimiert), sonst das Hauptfenster.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !DockPresence.shared.reopen() { openMainWindow() }
        return false   // sonst holt macOS zusätzlich ein minimiertes Fenster
    }

    /// Umzug SuperWispr.app → Tell.app (3.7.0): das Anmeldeobjekt zeigt noch auf den alten Pfad.
    /// Einmal neu registrieren, nur wenn es vorher an war; Merker erst nach Erfolg.
    private static func migrateLoginItemToTell() {
        let key = "loginItemMigratedToTell"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        let svc = SMAppService.mainApp
        guard svc.status == .enabled || svc.status == .requiresApproval else {
            UserDefaults.standard.set(true, forKey: key)
            return
        }
        try? svc.unregister()
        do {
            try svc.register()
            UserDefaults.standard.set(true, forKey: key)
            NSLog("Tell: Anmeldeobjekt auf %@ umgestellt", Bundle.main.bundlePath)
        } catch {
            NSLog("Tell: Anmeldeobjekt neu registrieren fehlgeschlagen: %@", error.localizedDescription)
        }
    }

    /// Start als Anmeldeobjekt (kein Fenster aufpoppen lassen)
    private static func launchedAsLoginItem() -> Bool {
        guard let e = NSAppleEventManager.shared().currentAppleEvent else { return false }
        return e.eventID == kAEOpenApplication
            && e.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    }

    /// ⌘Q/Beenden mit laufendem Meeting oder Diktat: Beenden aufschieben, bis Erkennung und RAM-Puffer abgeschlossen und
    /// der Stand gesichert ist (Meeting begrenzt durch `terminationLimit`, Diktat wartet auf WAV-Abschluss und Text).
    /// Scheitert das Sichern eines Meetings, bleibt Tell offen.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Auch bei einem Aufnahmestart zwischen Installationsfreigabe und Beenden schützen. Abmelden, Neustart und
        // Ausschalten nennen einen Grund, „Beenden“ oben kommt von Luca: beides gilt immer.
        let reason = NSAppleEventManager.shared().currentAppleEvent?.attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason))
        if reason == nil, !quitAsked, state.updater?.blocksTermination == true { return .terminateCancel }
        let meetings = state.meetings
        guard !terminating else { return .terminateCancel }
        let dictation = hasDictationTerminationWork
        guard dictation || meetings.hasTerminationWork else { return .terminateNow }
        terminating = true
        Task { @MainActor in
            let dictationOK = await self.prepareDictationForTermination()
            let meetingOK = await meetings.prepareForTermination()
            let ok = dictationOK && meetingOK
            self.terminating = false
            if !ok { meetings.onOpenWindow() }
            NSApp.reply(toApplicationShouldTerminate: ok)
        }
        return .terminateLater
    }

    /// Diktat vor dem Beenden sauber abschließen: Aufnahme stoppen, WAV auf die SSD schreiben, laufende Erkennung/
    /// Übergabe abwarten (höchstens 8 s; ein noch nicht versiegelter Spool wird beim nächsten Start gerettet).
    private var hasDictationTerminationWork: Bool {
        Self.hasDictationTerminationWork(recordingActive: recordingActive, captureRecording: capture.isRecording,
                                         queuePending: hasPendingDictation)
    }

    /// Was beim Beenden mit einer laufenden bzw. im 35-ms-Nachlauf steckenden Aufnahme passiert.
    nonisolated static func terminationPlan(recordingActive: Bool, captureRecording: Bool, pendingDictation: Bool) -> TerminationPlan {
        if recordingActive { return .finishRecording }
        if captureRecording { return pendingDictation ? .waitForTrailingCapture : .finishCaptureForRecovery }
        return .none
    }

    /// Liefert die noch nicht gespeicherten Samples einer verwaisten Aufnahme als Rettungs-Spool (nie verwerfen).
    private func recoverTrailingCapture() async -> [Int16] {
        guard capture.isRecording, let gen = capture.recordingGeneration else { return [] }
        let (samples, spooled) = capture.finishForRecovery(generation: gen)
        guard !spooled, !samples.isEmpty else { return samples }
        let dir = state.deviceSync.deviceOnly ? DeviceHistory.directory : RecordingStore.dir
        await Task.detached(priority: .userInitiated) {
            guard let made = RecordingStore.newSpool(in: dir) else { return }
            made.append(samples)
            _ = made.finish()
        }.value
        return samples
    }

    private func prepareDictationForTermination() async -> Bool {
        if micTestTask != nil { stopMicTest() }
        switch Self.terminationPlan(recordingActive: recordingActive, captureRecording: capture.isRecording,
                                    pendingDictation: hasPendingDictation) {
        case .finishRecording:
            monitor.forceIdle()
            finishRecording(sendEnter: false)
        case .finishCaptureForRecovery:
            // Niemals cancel(): Audio im Nachlauf geordnet stoppen, Spool abschließen und für Recovery erhalten.
            _ = await recoverTrailingCapture()
        case .waitForTrailingCapture, .none:
            break
        }
        let deadline = Date().addingTimeInterval(8)
        while hasPendingDictation, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        // Nachlauf nach Deadline notfalls stoppen, aber Samples/WAV sichern statt cancel() zu rufen.
        if capture.isRecording { _ = await recoverTrailingCapture() }
        if let sp = spool {
            _ = sp.finalize()
            spool = nil
        }
        return true
    }

    /// ⌘Q/Beenden wartet gerade auf das Sichern von Meeting oder Diktat
    private var terminating = false
    private var quitAsked = false

    func applicationWillTerminate(_ notification: Notification) {
        if micTestTask != nil { stopMicTest() }
        if recordingActive {   // letzte defensive Sicherung, falls das Beenden nicht über `applicationShouldTerminate` lief
            if let token = session?.dictationExclusionToken { state.meetings.endDictationExclusion(token: token) }
            let gen = capture.recordingGeneration
            let samples = gen.map { capture.finishForRecovery(generation: $0).samples } ?? []
            if let sp = spool {
                _ = sp.finalize()
                spool = nil
            } else if !samples.isEmpty {
                let dir = state.deviceSync.deviceOnly ? DeviceHistory.directory : RecordingStore.dir
                if let made = RecordingStore.newSpool(in: dir) {
                    made.append(samples)
                    _ = made.finish()
                }
            }
        }
        state.meetings.saveBeforeExit()   // letzte synchrone Sicherung: Notizen, Text und wartende Journal-Writes
        capture.stopEngine()
        TellSounds.shared.stop()
        powerSourceObserver?.invalidate(); powerSourceObserver = nil
        monitor.stop()
    }

    private var settingsObservation: Any?
    private var micObservation: Any?
    private var avoidBluetoothObservation: Any?
    private var cliObservers: [NSObjectProtocol] = []

    // MARK: tell CLI (D-014)

    /// `tell config/trigger/mic/dictionary/snippet` hat geschrieben: alles live neu laden, ohne Neustart.
    /// `tell status/doctor` fragt nach dem Zustand: Statusdatei frisch schreiben (Rechte kennt nur diese App).
    private func observeCLI() {
        cliObservers = TellCLIBridge.observe(
            onChange: { [weak self] _ in MainActor.assumeIsolated { self?.applyCLIChange() } },
            onStatusRequest: { [weak self] in Task { @MainActor in await self?.refreshASRStatus(writeStatus: true) } })
        writeAppStatus()
    }

    private func applyCLIChange() {
        state.historyRevision += 1
        // Auslöser → Hotkey-Tap, Mikrofon und AirPods-Schutz → Umschalten, Vorpuffer, Menüleiste: die bestehenden
        // Combine-Beobachter feuern (dieselben wie bei einer Änderung in den Einstellungen)
        settings.reloadFromDefaults()
        reloadGlossaryCache()
        state.reloadSnippets()
        writeAppStatus()
    }

    private func writeAppStatus() {
        AppPermission.rememberGranted()
        let info = Bundle.main.infoDictionary
        TellAppStatus(pid: getpid(), version: info?["CFBundleShortVersionString"] as? String, build: info?["CFBundleVersion"] as? String,
                      bundleID: Bundle.main.bundleIdentifier, updatedAt: Date().timeIntervalSince1970,
                      microphone: TellAppStatus.micString(AVCaptureDevice.authorizationStatus(for: .audio)),
                      accessibility: AXIsProcessTrusted(), inputMonitoring: CGPreflightListenEventAccess(),
                      screenRecording: CGPreflightScreenCaptureAccess(), hotkeyActive: monitor.isRunning,
                      tapActive: monitor.mode == .active, modelLoaded: state.activeASRName != nil, micInUse: state.inputInUse,
                      asrEngine: state.activeASRName)
            .write(home: SuperWisprHome.url)
    }

    /// Geräteliste + wirklich benutztes Mikrofon für Einstellungen und Statuszeile
    private func refreshMic() {
        state.inputDevices = AudioDevices.inputs()
        let c = AudioDevices.current()
        state.inputInUse = capture.activeDevice?.name ?? c.device?.name
        state.inputFellBack = c.fellBack
        state.inputAvoidedBluetooth = c.avoidedBluetooth?.name
        state.micAuthorized = Self.micAuthorization()
    }

    private static func micAuthorization() -> Bool? {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return nil
        default: return false
        }
    }
    private var preRollObservation: Any?

    // MARK: Menüleiste (NSMenu) + Hauptfenster

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.target = self
        statusItem.button?.action = #selector(statusItemClicked(_:))
        statusItem.button?.setAccessibilityTitle("Tell")
        statusMenu.delegate = self
        statusMenu.autoenablesItems = false
        statusItem.menu = statusMenu
        statusItem.isVisible = settings.showMenuBarIcon
        menuBarObservation = settings.$showMenuBarIcon.dropFirst().removeDuplicates().sink { [weak self] on in
            self?.statusItem.isVisible = on
        }
        updateIcon()
    }

    /// Ruhe: Template-Symbol + Menü. Aufnahme: Vermilion, Menü abgehängt -> Klick stoppt und verarbeitet.
    private func updateIcon() {
        guard let button = statusItem.button else { return }
        button.image = MenuBarIcon.image(recording: recordingActive)
        button.contentTintColor = nil
        statusItem.menu = recordingActive ? nil : statusMenu
    }

    /// Nur während der Aufnahme erreichbar (sonst öffnet das Menü): stoppen und verarbeiten, nie verwerfen.
    @objc private func statusItemClicked(_ sender: Any?) {
        if recordingActive { monitor.forceIdle(); finishRecording(sendEnter: false) }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === statusMenu else { return }
        refreshMic()
        refreshRecordings()
        populateStatusMenu(menu, state: state)
    }

    func populateStatusMenu(_ menu: NSMenu, state: AppState) {
        menu.removeAllItems()

        let status = NSMenuItem(title: state.menuStatusLine, action: nil, keyEquivalent: "")
        status.isEnabled = false
        if state.menuStatusIsWarning {
            status.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Hinweis")?
                .withSymbolConfiguration(.init(paletteColors: [.systemOrange]))
        }
        menu.addItem(status)
        if state.needsPermission {
            menu.addItem(item("Berechtigungen prüfen …", #selector(menuShowPermissions(_:))))
        }

        let micItem = NSMenuItem(title: "Mikrofon", action: nil, keyEquivalent: "")
        let mics = NSMenu(title: "Mikrofon")
        mics.autoenablesItems = false
        let autoTitle = AppState.micChoiceLabel(automatic: true, active: state.inputInUse)
            + (state.inputAvoidedBluetooth.map { " statt \($0)" } ?? "")
        let sys = item(autoTitle, #selector(menuPickMic(_:)))
        sys.representedObject = ""
        sys.state = settings.inputDeviceUID.isEmpty ? .on : .off
        mics.addItem(sys)
        if !state.inputDevices.isEmpty { mics.addItem(.separator()) }
        for d in state.inputDevices {
            let m = item(d.name, #selector(menuPickMic(_:)))
            m.representedObject = d.uid
            m.state = settings.inputDeviceUID == d.uid ? .on : .off
            mics.addItem(m)
        }
        if !settings.inputDeviceUID.isEmpty, !state.inputDevices.contains(where: { $0.uid == settings.inputDeviceUID }) {
            let missing = NSMenuItem(title: "\(settings.inputDeviceName.isEmpty ? "Gewähltes Mikrofon" : settings.inputDeviceName): nicht angeschlossen",
                                     action: nil, keyEquivalent: "")
            missing.isEnabled = false
            missing.state = .on
            mics.addItem(missing)
        }
        micItem.submenu = mics
        menu.addItem(micItem)

        let incognito = item("Inkognito-Modus", #selector(menuToggleIncognito(_:)))
        incognito.state = settings.incognitoMode ? .on : .off
        incognito.toolTip = "Kein Verlauf, keine gesicherte Aufnahme, kein Lernen, keine Spur in der Zwischenablage"
        menu.addItem(incognito)

        let repasteItem = item(state.repasteTitle(), #selector(menuRepaste(_:)), key: "v")
        repasteItem.keyEquivalentModifierMask = [.control, .option]
        repasteItem.isEnabled = rescueBuffer.shortcut != .unavailable
        menu.addItem(repasteItem)
        let saved = rescueBuffer.menuEntries()
        if !saved.isEmpty {
            let group = NSMenuItem(title: "Gesicherte Diktate (\(saved.count))", action: nil, keyEquivalent: "")
            let choices = NSMenu(title: group.title)
            choices.autoenablesItems = false
            let header = NSMenuItem(title: "Zum Kopieren auswählen, neueste zuerst", action: nil, keyEquivalent: "")
            header.isEnabled = false
            choices.addItem(header)
            for entry in saved {
                let button = item(entry.title, #selector(menuCopySaved(_:)))
                button.representedObject = entry.id
                choices.addItem(button)
            }
            group.submenu = choices
            menu.addItem(group)
        }

        // A recovery entry is meaningful only for recordings still awaiting delivery.
        // Already delivered audio remains reachable from History and its More menu.
        let pending = state.recordings.filter { !$0.done }
        if !pending.isEmpty {
            let title = "Nicht eingefügte Diktate"
            let group = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let choices = NSMenu(title: title)
            choices.autoenablesItems = false
            for recording in pending {
                let button = item(RecordingsMenu.title(recording), #selector(menuRetranscribe(_:)))
                button.representedObject = recording.url
                choices.addItem(button)
            }
            group.submenu = choices
            menu.addItem(group)
        }
        if !state.recordings.isEmpty {
            let again = item("Letzte Aufnahme erneut umwandeln", #selector(menuRetranscribe(_:)))
            menu.addItem(again)
        }

        let video = item(clips.phase == .recording ? "Video stoppen" : "Video aufnehmen …", #selector(menuToggleVideo(_:)))
        video.isEnabled = clips.phase == .idle || clips.phase == .recording
        menu.addItem(video)

        menu.addItem(.separator())
        menu.addItem(item("Tell öffnen …", #selector(openMainWindowAction(_:))))
        menu.addItem(item("Einstellungen …", #selector(openSettingsAction(_:)), key: ","))
        if updater.isAvailable {
            if let status = updater.checkStatus {
                let note = NSMenuItem(title: status, action: nil, keyEquivalent: "")
                note.isEnabled = false
                menu.addItem(note)
            }
            let update = item(updater.checkTitle, #selector(menuCheckForUpdates(_:)))
            update.isEnabled = updater.canCheckForUpdates || updater.availableVersion != nil
            menu.addItem(update)
            if let title = updater.pendingAction { menu.addItem(item(title, #selector(menuShowPendingUpdate(_:)))) }
        }
        let quit = item("Tell beenden", #selector(menuQuit(_:)), key: "q")
        quit.keyEquivalentModifierMask = [.command, .option]   // ⌘Q schließt nur Fenster
        menu.addItem(quit)
    }

    private func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let m = NSMenuItem(title: title, action: action, keyEquivalent: key)
        m.target = self
        m.isEnabled = true
        return m
    }

    @objc private func menuPickMic(_ sender: NSMenuItem) {
        guard let uid = sender.representedObject as? String else { return }
        settings.inputDeviceUID = uid   // Beobachter schaltet sofort um (nie mitten im Diktat)
    }
    @objc private func menuCopySaved(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        handleRecovery(rescueBuffer.copySaved(id: id, copy: delivery.copy))
    }

    @objc private func menuRepaste(_ sender: Any?) { repasteLast() }
    @objc private func menuToggleIncognito(_ sender: Any?) {
        settings.incognitoMode.toggle()
        state.objectWillChange.send()
        hud.show(.info(settings.incognitoMode ? "Inkognito an, nichts wird gespeichert" : "Inkognito aus"), hideAfter: 1.6)
    }
    @objc private func menuToggleVideo(_ sender: Any?) { toggleVideo() }
    @objc private func menuRetranscribe(_ sender: NSMenuItem) { retranscribe(sender.representedObject as? URL) }
    @objc private func menuShowPermissions(_ sender: Any?) { showPermissionsWindow() }
    @objc private func menuQuit(_ sender: Any?) { quitAsked = true; NSApp.terminate(nil); quitAsked = false }
    @objc private func menuShowPendingUpdate(_ sender: Any?) { updater.showPendingUpdate() }
    @objc private func menuCheckForUpdates(_ sender: Any?) { updater.checkForUpdates() }
    /// `tell://…`: Meeting-Zitat (`tell://meeting/<id>/<seg>?rev=<n>`) oder Bereich (`tell://verlauf`, `tell://einstellungen/datenschutz`)
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls { openTellURL(url) }
    }

    private func openTellURL(_ url: URL) {
        guard url.scheme == AgentShareStore.linkScheme else { return }
        if let link = AgentShareStore.parse(url) {
            openMainWindow(section: .meetings)
            if !state.meetings.open(link: link), let p = state.meetings.problem { hud.show(.message(p), hideAfter: 3) }
            return
        }
        let path = ([url.host].compactMap { $0 } + url.pathComponents.filter { $0 != "/" }).joined(separator: "/")
        guard let route = MainRoute(path: path) else { openMainWindow(); return }
        if case .section(.videos) = route {
            // `tell://video/aufnehmen` öffnet nur die Leiste, aufgenommen wird erst nach „Starten“
            if ["aufnehmen", "record"].contains(url.lastPathComponent.lowercased()) { presentVideo(); return }
            state.videoHighlight = UUID(uuidString: url.lastPathComponent)
        }
        if case .section(let s) = route { openMainWindow(section: s) } else { state.open(route) }
    }

    @objc func openSectionAction(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String, let section = MainSection(rawValue: id) else { return }
        openMainWindow(section: section)
    }

    @objc func openMainWindowAction(_ sender: Any?) { openMainWindow() }
    /// „Einstellungen …“ (⌘, im App-Menü): eigenes Fenster auf dem zuletzt offenen Reiter, anfangs „Allgemein“
    @objc func openSettingsAction(_ sender: Any?) { openSettingsWindow() }
    /// „Fenster schließen“ (⌘Q): alles zu, Tell läuft oben weiter. Beim ersten Mal sagt die Pille das einmal.
    @objc func closeWindowsAction(_ sender: Any?) {
        // „Über Tell“ und das Update-Fenster: wie ihr roter Knopf
        for w in NSApp.windows where w.isVisible && w.styleMask.isSuperset(of: [.titled, .closable]) && !DockPresence.shared.open.contains(w) {
            w.performClose(nil)
        }
        guard DockPresence.shared.closeAll(), !settings.keepsRunningHintShown, !DockPresence.shared.dictating() else { return }
        settings.keepsRunningHintShown = true
        hud.show(.info(settings.showMenuBarIcon ? "Tell läuft oben weiter." : "Tell läuft im Hintergrund weiter."), hideAfter: 3)
    }
    /// „Suchen …“ (⌘K): Hauptfenster nach vorne, darüber die Trefferliste
    @objc func openSearchAction(_ sender: Any?) {
        if SettingsWindowController.handleFind((sender as? NSMenuItem)?.keyEquivalent, in: NSApp.keyWindow) { return }
        openMainWindow()
        state.search.present()
    }

    /// Meetings: echte Erkennung (Neural Engine, lokal), Recovery nach Absturz, Audio-Fristen, Call-Hinweis.
    private func setupMeetings() {
        let m = state.meetings
        m.transcribe = { pcm in
            let o = try await LocalSTT.shared.transcribe(samples: LocalSTT.floats(pcm), timestamps: true)
            let g = LocalGlossaryStore.shared.load()
            return LocalPostprocess.process(o.text, terms: g.terms, aliases: g.aliases)
        }
        m.recognitionReady = { [weak self] in
            guard let self, self.state.sttReady else { return false }
            self.warmOnIntent()
            return true
        }
        m.onWillStartCapture = { [weak self] in self?.stopEngineIfIdle() }
        m.onOpenWindow = { [weak self] in self?.openMainWindow(section: .meetings) }
        // erst abgebrochene `.wav.part` heilen, dann Fristen anwenden (die sonst auch Teildateien löschen) und Meetings holen
        MeetingsController.recoverAudioOrphans()
        MeetingsController.sweepAudio()
        let recovered = m.recoverAfterLaunch()
        if !recovered.isEmpty { NSLog("Tell Meetings: %d Meeting(s) nach Absturz wiederhergestellt", recovered.count) }
        meetingHint = MeetingHintPanelController(meetings: m)
        m.startCallDetection()
        state.calendar.start()
    }

    private func openMainWindow(section: MainSection? = nil) {
        refreshMic()
        mainWindow.showAndFocus(section: section)
        refreshStatus()
    }

    /// Einstellungsfenster (⌘,, Sidebar, Deep-Links wie `state.open(.privacy)`); Reiter steht in `state.settingsTab`
    private func openSettingsWindow() {
        refreshMic()
        state.refreshAppleIntelligence()
        settingsWindow.showAndFocus()
        refreshStatus()
    }

    // MARK: Mikrofon-Test (4 s, nur auf Klick)

    /// Öffnet das gewählte Mikrofon für 4 s nur zum Pegel-Anzeigen (keine Sicherung, kein Diktat).
    private func toggleMicTest() {
        if micTestTask != nil { stopMicTest(); return }
        startMicTest(seconds: 4)
    }

    private func startMicTest(seconds: Double) {
        guard !recordingActive else { return }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            state.statusNote = "Mikrofon nicht erlaubt"; showPermissionsWindow(); return
        }
        let meter = state.micMeter
        capture.onMeter = { level, _ in Task { @MainActor in meter.push(level) } }
        do { try capture.begin(spool: nil, usePreRoll: false) } catch {
            state.statusNote = "Mikrofon nicht verfügbar"; return
        }
        meter.level = 0
        meter.testing = true
        refreshMic()
        micTestTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.stopMicTest()
        }
    }

    private func stopMicTest() {
        if state.firstSentence.phase == .listening {
            state.firstSentence.finish(ready: state.sttReady)
        } else {
            endMicTest(then: afterCapture)
        }
    }

    private func endMicTest(then finish: () -> Void) {
        micTestTask?.cancel()
        micTestTask = nil
        state.micMeter.testing = false
        state.micMeter.level = 0
        guard !recordingActive else { return }   // ein Diktat hat übernommen: nichts anfassen
        _ = capture.cancel()
        capture.onMeter = nil
        finish()
    }

    private func showPermissionsWindow() {
        permissions.show(
            state: state,
            onDone: { [weak self] in self?.openMainWindow() },
            onRelaunch: { [weak self] in self?.relaunchApp() }
        )
    }

    private func relaunchApp() {
        let appPath = Bundle.main.bundlePath
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "sleep 0.4; open -n \"$1\"", "--", appPath]
        try? task.run()
        NSApp.terminate(nil)
    }

    // MARK: Hotkey / Aufnahme

    /// Tap/Auslöser sofort beim Start registrieren; Cleanup-Jobs und Modellladen laufen danach asynchron.
    private func configureHotkey() {
        monitor.config = settings.triggers
        monitor.onAction = { [weak self] in self?.handle($0) }
        monitor.takesPaste = AppShotPaste.shared.wants
        monitor.onPasteTaken = { AppShotPaste.shared.take() }
        state.onRecordTrigger = { [weak self] cb in
            guard let cb else { self?.monitor.recordNext(nil); return }
            nonisolated(unsafe) let deliver = cb
            self?.monitor.recordNext { t in
                DispatchQueue.main.async { MainActor.assumeIsolated { deliver(t) } }
            }
        }
        monitor.onTapDisabled = { [weak self] in self?.tickPermissions() }
        tickPermissions()
    }

    private func tickPermissions() {
        if !recordingActive { monitor.startHotkeyIfPossible() }
        // nur bei echter Änderung schreiben: jeder @Published-Write lässt SwiftUI neu rechnen
        if state.hotkeyActive != monitor.isRunning { state.hotkeyActive = monitor.isRunning }
        if state.tapActive != (monitor.mode == .active) { state.tapActive = monitor.mode == .active }
        if state.accessibility != Paster.accessibilityTrusted { state.accessibility = Paster.accessibilityTrusted }
        let mic = Self.micAuthorization()
        if state.micAuthorized != mic { state.micAuthorized = mic }
        updatePermissionPolling()
    }

    /// Hebel 7: Der 1-s-Takt läuft nur, solange etwas fehlt (Onboarding, entzogene Freigabe, Tap aus).
    /// Sind Mikrofon, Bedienungshilfen und der aktive Tap da, schläft die App bis zum nächsten Ereignis.
    private func updatePermissionPolling() {
        let needed = Self.needsPermissionPoll(accessibility: AXIsProcessTrusted(), mic: Self.micAuthorization(), tap: monitor.mode)
        if needed, permTimer == nil {
            permTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tickPermissions() }
            }
        } else if !needed, let t = permTimer {
            t.invalidate(); permTimer = nil
        }
    }

    /// Rein, testbar: 1-s-Takt nur, solange Bedienungshilfen, Mikrofon oder der aktive Tap fehlen
    nonisolated static func needsPermissionPoll(accessibility: Bool, mic: Bool?, tap: TriggerMonitor.TapMode) -> Bool {
        !accessibility || mic != true || tap != .active
    }

    /// Ereignisse statt Takt: Rückkehr aus den Systemeinstellungen (App-Wechsel), Tell wird aktiv, Aufwachen.
    private func observeCodingAgents() {
        noteActivated(NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
        // D-011 für Clips: dasselbe Ziel und derselbe Schalter wie beim App-Shot
        ClipAgentBridge.lastAgent = { [weak self] in self?.agentTracker.target(isAvailable: CodingAgentDelivery.isAvailable) }
        ClipAgentBridge.enabled = { [weak self] in self?.settings.appShotToLastAgent ?? false }
        permObservers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            let id = (n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
            MainActor.assumeIsolated { self?.noteActivated(id) }
        })
    }

    private func noteActivated(_ bundleID: String?) {
        agentTracker.activated(bundleID)
        AppShotPaste.shared.refresh(NSWorkspace.shared.frontmostApplication)
        let name = CodingAgentTracker.name(agentTracker.last)
        if state.lastCodingAgent != name { state.lastCodingAgent = name }
    }

    private func observePermissionEvents() {
        let ws = NSWorkspace.shared.notificationCenter
        let check: @Sendable (Notification) -> Void = { [weak self] _ in MainActor.assumeIsolated { self?.tickPermissions() } }
        permObservers.append(ws.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main, using: check))
        permObservers.append(ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main, using: check))
        permObservers.append(NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil,
                                                                    queue: .main, using: check))
    }

    private var modelMaintenance: Task<Void, Never>?

    private var modelBusy: Bool {
        recordingActive || capture.isRecording || hasPendingDictation || micTestTask != nil
            || state.meetings.hasTerminationWork || clips.isActive || state.sttLoading
            || catchupTask != nil || !pendingWhileLoading.isEmpty || cohereDownload != nil
    }

    /// Nach dem Wechsel zuerst die Zweitmodelle abbauen, nach 15 Minuten
    /// ohne Arbeit auch Cohere. Keine periodische GPU-Aktivität zum Warmhalten.
    private func scheduleModelMaintenance() {
        modelMaintenance?.cancel()
        modelMaintenance = nil
        guard !recordingActive, settings.asrEngine == .cohereNano, state.cohereBackend != nil else { return }
        modelMaintenance = Task { [weak self] in
            while let self, !Task.isCancelled {
                if !self.modelBusy {
                    if await LocalSTT.shared.releaseFallbackIfIdle() {
                        self.state.ctcLoaded = await LocalSTT.shared.ctcLoaded
                        break
                    }
                    // Die Bereitschaft kann schon vor dem Ende von prepareEngine
                    // eintreffen. Bei einem echten Rückfall Parakeet behalten.
                    if await LocalSTT.shared.cohereFallback != nil { break }
                }
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
            while !Task.isCancelled {
                let wait = await LocalSTT.shared.idleRemaining()
                do { try await Task.sleep(for: max(wait, .seconds(30))) } catch { return }
                guard let self, self.settings.asrEngine == .cohereNano, self.state.cohereBackend != nil else { return }
                guard !self.modelBusy else { continue }
                if await LocalSTT.shared.unloadIfIdle() { return }
            }
        }
    }

    /// Bei einer Absicht sofort nachladen. Das Mikrofon wartet niemals darauf.
    /// Den zusätzlichen Warmlauf nur für bereits geladene Modelle starten.
    private func warmOnIntent() {
        let warm = Date().timeIntervalSince(lastANEUse) > 120
        lastANEUse = Date()
        scheduleModelMaintenance()
        Task.detached(priority: .userInitiated) {
            await LocalSTT.shared.resumeOnIntent(warm: warm)
        }
    }

    /// Zustand beim Tastendruck nachholen, wenn die letzte Prüfung älter als 60 s ist (blockiert nichts)
    private func refreshStatusIfStale() {
        guard Date().timeIntervalSince(lastStatusCheck) > 60 else { return }
        refreshStatus()
    }

    /// Ohne T3 Code gibt es nur den universellen Weg über die Zwischenablage.
    private var t3Delivery: T3DeliveryMode { state.t3Installed ? settings.t3DeliveryMode : .clipboard }

    private func handle(_ a: TriggerEngine.Action) {
        if state.firstSentence.phase == .listening {
            if case .cancel = a { state.firstSentence.reset() }
            monitor.forceIdle()
            return
        }
        switch a {
        case .start: if !recordingActive { beginRecording() }
        case .startT3: if !recordingActive { beginRecording(t3: true) }
        case .t3CycleThread: cycleT3Thread()
        case .t3ToggleScreenshot: t3Run?.shots.toggleShots()
        case .t3Delete: t3Run?.shots.delete()
        case .t3UndoDraw: drawOverlay.undo()
        case .t3RedoDraw: drawOverlay.redo()
        case .t3ClearDraw: drawOverlay.clear()
        case .t3CaptureFrame: t3Run?.shots.nextPhoto()
        case .t3ToggleBlur: t3Run?.shots.toggleBlur()
        case .t3ToggleDrawPause: t3Run?.shots.tapCommand()
        case .t3CommandTap: t3Run?.shots.tapCommand()
        case .toggleVideo: toggleVideo()
        case .lock:
            if let s = session, !s.t3 { hud.show(.recording(mode: s.mode, locked: true)) }
        case .stop(let send): finishRecording(sendEnter: send, tapUptime: monitor.lastActionUptime)
        case .armCancel(let deadline): hud.armCancel(until: deadline)
        case .discard, .cancel: abortRecording()
        }
    }

    /// Start verweigert (keine Sicherung möglich): klare Meldung, Sitzung und Tasten-Monitor zurück in den Leerlauf
    private func refuseStart(_ message: String, log: String) {
        NSLog("SuperWispr: %@", log)
        hud.show(.message(message), hideAfter: 3.5)
        session = nil
        monitor.forceIdle()
    }

    /// Privat-Entscheidung des Starts bis zum Speichern halten: Inkognito jetzt, oder beim Start privat und nicht schon
    /// über die Ausschlussliste erkannt (die Pipeline meldet dann `.excludedApp`)
    private func privateAtStart(_ s: Session) -> Bool {
        settings.incognitoMode || (s.privateStart && !settings.isExcluded(s.app))
    }

    private func beginRecording(t3: Bool = false, hotkey: UUID? = nil) {
        HistoryAudio.shared.stop()
        if t3, state.deviceSync.deviceOnly {
            hud.show(.info("App-Shots sind im Geräteschutz aus"), hideAfter: 1.6)
            return
        }
        if t3, clips.isActive {
            monitor.forceIdle()
            hud.show(.info("App-Shot geht nach dem Video"), hideAfter: 1.6)
            return
        }
        // T3: offene Chats lesen (nur lesend, ~5 ms), bevor das Mikrofon startet. Keine Chats -> nichts aufnehmen.
        var threads: [T3Thread] = []
        if t3 {
            if t3Delivery == .clipboard {
                threads = [T3Thread(id: "", title: "App-Shot")]
            } else {
                let t0 = Date()
                switch T3Bridge.openThreads() {
                case .success(let list): threads = list
                case .failure(let e): NSLog("SuperWispr: %@", e.description)
                }
                NSLog("SuperWispr: T3-Chats %d in %.1f ms", threads.count, Date().timeIntervalSince(t0) * 1000)
                guard !threads.isEmpty else {
                    hud.show(.message("Keine offenen T3-Chats gefunden"), hideAfter: 2.5)
                    monitor.forceIdle()
                    return
                }
            }
        }
        if micTestTask != nil {   // Test läuft: sauber beenden, Diktat bekommt das Mikrofon
            micTestTask?.cancel(); micTestTask = nil
            state.micMeter.testing = false
            _ = capture.cancel()
        }
        watcher.stop()
        let keyDown = mach_absolute_time()
        let frontApp = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        guard AVCaptureDevice.authorizationStatus(for: .audio) != .denied else {
            hud.show(.message("Mikrofon nicht erlaubt"), hideAfter: 2)
            session = nil
            monitor.forceIdle()
            return
        }
        warmOnIntent()
        let hudRef = hud
        capture.onMeter = { [weak self] level, peak in
            let t = CACurrentMediaTime()
            Task { @MainActor in
                hudRef.push(level: level)
                self?.audioFrame(peak: peak, at: t)
            }
        }
        capture.onColdStart = { ms in LatencyLog.coldStart(ms: ms) }
        capture.onUnevenBlocks = { LatencyLog.unevenBlocks($0) }
        let front = FrontApp.current()
        var base = DictationContext(bundleID: front?.bundleID ?? frontApp, appName: front?.name)
        if ContextCapture.isSecureInputRelevantNow(pid: front?.pid, bundleID: front?.bundleID) { base.secure = true }
        // Inkognito / Passwort-Manager / Secure Input vorne: Audio nie auf die Platte (nur im Speicher).
        let excludedStart = settings.isExcluded(frontApp) || settings.isExcluded(front?.bundleID)
        let privateStart = settings.incognitoMode || excludedStart
        let expectSpool = Self.shouldCreateDictationSpool(privateStart: privateStart, secure: base.secure)
        // Ein normales Diktat startet nie ohne Sicherung auf der SSD (AGENTS.md: kein Diktat geht verloren): lieber
        // sichtbar nicht starten als still nur im Speicher aufnehmen. Der Spool selbst entsteht erst nach der
        // schnellen Passwortfeld-Prüfung; bis dahin puffert AudioCapture nur im RAM.
        if expectSpool {
            guard RecordingLimits.freeBytes() >= RecordingLimits.minFreeBytes else {
                refuseStart("Zu wenig Speicherplatz: Aufnahme nicht gestartet", log: "Platte fast voll, Aufnahme nicht gestartet")
                return
            }
        }
        var exclusionToken: Int?
        if settings.leaveDictationOutOfMeetings {
            dictationExclusionCounter += 1
            let token = dictationExclusionCounter
            state.meetings.beginDictationExclusion(token: token)
            exclusionToken = token
        }
        do { try capture.begin(spool: nil, keyDown: keyDown, usePreRoll: preRollActive, startEngine: false) } catch {
            if let token = exclusionToken { state.meetings.endDictationExclusion(token: token) }
            hud.show(.message("Mikrofon nicht verfügbar"), hideAfter: 2)
            session = nil
            monitor.forceIdle()
            return
        }
        spool = nil
        // 1) Pille sofort (Mikro läuft schon, die ersten Silben gehen nie verloren); Feldprüfung und Kontext laufen parallel
        sessionCounter += 1
        let id = sessionCounter
        if !t3 { permissions.beginTestField(id) }
        var s = makeSession(ctx: base, element: nil, t3: t3)
        if !t3 {
            s.candidates = MacProfiles.shared.profiles
            s.overrideID = hotkey ?? MacProfiles.shared.selected
            s.hotkeyID = hotkey
            resolveProfile(&s)
        }
        s.id = id
        s.followsPending = hasPendingDictation
        s.captureGeneration = capture.recordingGeneration
        s.dictationExclusionToken = exclusionToken
        s.privateStart = privateStart
        s.deviceOnly = state.deviceSync.deviceOnly
        // Die Bundle-ID aus `FrontApp` zählt schon oben als Ausschluss (Passwort-Manager).
        s.excludedStart = excludedStart
        let fieldCheck: Task<Bool, Never>? = expectSpool ? Task.detached(priority: .userInitiated) {
            await ContextCapture.secureNow(pid: front?.pid, bundleID: front?.bundleID)
        } : nil
        s.fieldCheckTask = fieldCheck
        let appShotBlocked = s.excludedStart
        recordingActive = true
        if settings.arrowShot { ArrowShot.shared.cancel() }   // legt das Panel schon jetzt an, nicht erst beim Loslassen
        TellSounds.shared.play(.recordStart, settings: settings)
        startWatchdog()
        hud.resetLevels()
        hud.model.badge = badge(for: s)
        if t3 {
            let last = UserDefaults.standard.string(forKey: T3Bridge.lastThreadKey)
            let opts = AppShotSession.Options(excluded: settings.excludedApps, wholeDisplay: settings.t3ShotScope == .display,
                                              cursor: settings.t3CursorMarker, zoom: settings.t3AutoZoom,
                                              rich: settings.t3RichContext, draw: settings.t3DrawEnabled)
            // Passwortfeld oder ausgeschlossene App vorne: kein Bild, kein Kontext, für die ganze Aufnahme
            let locked = base.secure ? "Passwortfeld" : (appShotBlocked ? "Ausgeschlossene App" : nil)
            let cap = capture
            let shots = AppShotSession(options: opts, overlay: drawOverlay, locked: locked, system: .init(now: { cap.recordedSeconds }))
            t3Run = T3Run(threads: threads, index: T3Bridge.initialIndex(threads, lastID: last),
                          clipboardMode: t3Delivery == .clipboard, shots: shots)
            hud.model.t3Hint = nil
            // Die ersten drei App-Shots mit Stift: Tasten-Legende unter der Pille, danach nie wieder
            hud.model.appShotLegend = opts.draw && locked == nil && settings.consumeAppShotHint()
            shots.onFreeMode = { [weak self] in self?.monitor.t3FreeMode = $0 }
            shots.onHint = { [weak self] in self?.flashT3Hint($0) }
            shots.onChange = { [weak self] in self?.showT3Recording() }
            shots.start(withPhoto: settings.t3ScreenshotDefault)
            showT3Recording()
        } else {
            t3Run = nil
            hud.model.appShotLegend = false
            hud.show(.recording(mode: s.mode, locked: false), sessionID: s.id)
        }
        startLimitWatch(spooling: expectSpool)
        updateIcon()
        // 2) Kontext abseits des Main-Threads (Electron/Chrome brauchen 20 bis 80 ms), Passwortfeld/Secure Input immer prüfen
        // ausgeschlossene Apps (Passwort-Manager): kein Bildschirm-/Feldtext, nur Passwortfeld-Prüfung
        let deep = settings.contextEnabled && Paster.accessibilityTrusted && !s.excludedStart
        let task = Task.detached(priority: .userInitiated) { () -> (DictationContext, AXRef?) in
            var (ctx, ref) = deep ? await ContextCapture.captureWithElement(app: front) : (base, nil)
            if ctx.bundleID == nil { ctx.bundleID = base.bundleID }
            if !deep {
                ctx.secure = await ContextCapture.secureNow(pid: front?.pid, bundleID: front?.bundleID)
            } else if !ctx.secure, await ContextCapture.secureNow(pid: front?.pid, bundleID: front?.bundleID) {
                ctx = DictationContext(bundleID: ctx.bundleID); ctx.secure = true; ref = nil
            }
            return (ctx, ref)
        }
        s.ctxTask = task
        // 3) lange Diktate: ab 8 s Stücke an Sprechpausen schon während des Sprechens erkennen
        let usesDefault = s.profile == nil && !(deep && s.candidates.contains { !$0.domains.isEmpty })
        if usesDefault, StreamingASR.enabled, let gen = capture.recordingGeneration {
            let cap = capture
            let stream = StreamingASR(read: { cap.snapshotSamples(from: $0, generation: gen) },
                                      ready: { await LocalSTT.shared.streamingReady },
                                      transcribe: { [timings = s.timings] pcm in
                                          try await LocalSTT.$streamTimings.withValue(timings) {
                                              try await LocalSTT.shared.pieces(samples: pcm)
                                          }
                                      },
                                      readRange: { cap.snapshotSamples(in: $0, generation: gen) },
                                      sampleCount: { cap.sampleCount(generation: gen) })
            stream.enabled = LocalSTT.allowsStreaming(rewrite: s.rewrite, boostTerms: s.boostTerms, engine: settings.asrEngine)
            stream.start()
            s.stream = stream
        }
        // 4) Vor-Erkennung am Sprechende: bei Parakeet ab 250 ms Stille, bei Cohere Metal 4 engeres Stille-Fenster
        if usesDefault, SpeculativeASR.enabled, !t3, let gen = capture.recordingGeneration {
            let cap = capture
            let specProfile = SpeculationProfile.forBackend(state.cohereBackend)
            let spec = SpeculativeASR(read: { cap.snapshotSamples(from: $0, generation: gen) },
                                      ready: { await LocalSTT.shared.isReady },
                                      transcribe: { pcm, terms in
                                          try await LocalSTT.shared.transcribe(samples: LocalSTT.floats(pcm), boostTerms: terms,
                                                                               gate: SpeechGate.enabled ? .postOnly : .off)
                                      },
                                      profile: specProfile)
            spec.boostTerms = s.boostTerms
            spec.start()
            s.speculation = spec
        }
        refreshStatusIfStale()
        session = s
        // Kalter AUHAL-Start läuft nach dem ersten HUD-Frame im Hintergrund (Main-Thread blockiert nie).
        capture.startEngineAsync { [weak self] error in
            guard let error else { return }
            let message = error.localizedDescription
            Task { @MainActor [weak self] in
                guard let self, self.recordingActive, let cur = self.session, cur.id == id else { return }
                if let token = cur.dictationExclusionToken { self.state.meetings.endDictationExclusion(token: token) }
                _ = self.capture.finishForRecovery(generation: cur.captureGeneration)
                self.stopLimitWatch()
                self.stopWatchdog()
                self.session = nil
                self.recordingActive = false
                self.updateIcon()
                self.hud.show(.message("Mikrofon nicht verfügbar"), hideAfter: 2)
                self.monitor.forceIdle()
                self.afterCapture()
                NSLog("SuperWispr: Mikrofonstart fehlgeschlagen (%@)", message)
            }
        }
        if let fieldCheck {
            let deviceDir = state.deviceSync.deviceOnly ? DeviceHistory.directory : RecordingStore.dir
            Task { @MainActor [weak self] in
                let secure = await fieldCheck.value
                guard let self, let cur = self.session, cur.id == id, self.recordingActive else { return }
                if secure {
                    // Passwortfeld/Feld nicht sicher: sofort als geschützt markieren, nichts auf die SSD schreiben.
                    self.session?.ctx.secure = true
                    cur.stream?.stop()
                    cur.speculation?.cancel()
                    if let gen = cur.captureGeneration, let old = self.capture.detachSpool(generation: gen) {
                        old.discard()
                        self.spool = nil
                    }
                    if let now = self.session { self.hud.model.badge = self.badge(for: now) }
                    return
                }
                guard self.spool == nil, !(self.session?.ctx.secure ?? true), let gen = cur.captureGeneration else { return }
                guard let made = RecordingStore.newSpool(in: deviceDir) else {
                    // Spool nicht anlegbar: Aufnahme läuft im RAM weiter, Abschluss versucht einen Rettungs-Spool;
                    // Text geht später in jedem Fall über Pipeline/Rescue-Puffer verlorenfrei weiter.
                    if self.session?.id == id { self.session?.spoolFailed = true }
                    NSLog("SuperWispr: Spool konnte nicht angelegt werden, Aufnahme läuft im RAM weiter")
                    return
                }
                if self.capture.attachSpool(made, generation: gen) {
                    self.spool = made
                } else {
                    made.discard()
                }
            }
        }
        Task { [weak self] in
            let r = await task.value
            guard let self, let cur = self.session, cur.id == id, !cur.ctxApplied else { return }
            let next = self.applyContext(r, to: cur)
            self.session = next
            self.hud.model.badge = self.badge(for: next)
        }
    }

    /// Gelesenen Kontext in die Sitzung übernehmen und Vorarbeit anstoßen (Boost-Sitzung).
    private func resolveProfile(_ s: inout Session) {
        s.profile = DictationProfile.resolve(s.candidates, override: s.overrideID, domain: s.ctx.domain, bundleID: s.app)
        guard let profile = s.profile else { return }
        s.rewrite = false
        if !profile.vocabularySet.isEmpty {
            s.boostTerms = !s.ctx.secure && LocalSTT.ctcModelAvailable() ? profile.vocabularySet : []
        }
    }

    private func applyContext(_ r: (DictationContext, AXRef?), to s: Session) -> Session {
        var n = makeSession(ctx: r.0, element: r.1?.element, t3: s.t3)
        n.candidates = s.candidates
        n.overrideID = s.overrideID
        n.hotkeyID = s.hotkeyID
        resolveProfile(&n)
        n.timings = s.timings
        n.followsPending = s.followsPending
        n.id = s.id; n.ctxTask = s.ctxTask; n.stream = s.stream; n.speculation = s.speculation; n.ctxApplied = true
        n.captureGeneration = s.captureGeneration; n.dictationExclusionToken = s.dictationExclusionToken
        n.fieldCheckTask = s.fieldCheckTask
        n.privateStart = s.privateStart; n.deviceOnly = s.deviceOnly; n.excludedStart = s.excludedStart
        n.spoolFailed = s.spoolFailed
        n.voiceEditTarget = s.voiceEditTarget
        // Passwortfeld beim Start bleibt Passwortfeld, auch wenn der spätere Kontext-Lesevorgang es nicht mehr sieht
        if s.ctx.secure { n.ctx.secure = true }
        if n.rewrite, let element = r.1?.element {
            n.voiceEditTarget = VoiceEditTarget.capture(element: element, app: n.app, selectedText: r.0.selectedText ?? "")
        }
        if n.ctx.secure, !s.ctx.secure, recordingActive, let gen = s.captureGeneration,
           let old = capture.detachSpool(generation: gen) {
            old.discard()
            spool = nil
        }
        n.speculation?.boostTerms = n.boostTerms   // Parakeet braucht beim Loslassen dieselben Begriffe
        // Umschreiben braucht das ganze Audio; Parakeet-Boosting ebenfalls, Cohere streamt trotz aktivem Glossar weiter
        // (Glossar/Begriffe werden am Ende in der Pipeline auf den ganzen Text angewendet).
        n.stream?.enabled = LocalSTT.allowsStreaming(rewrite: n.rewrite, boostTerms: n.boostTerms, engine: settings.asrEngine)
        if !n.boostTerms.isEmpty, settings.asrEngine == .parakeet || state.parakeetReady {
            let t = n.boostTerms
            Task { await LocalSTT.shared.prepareBoost(terms: t); self.state.ctcLoaded = await LocalSTT.shared.ctcLoaded }
        }
        return n
    }

    private func badge(for s: Session) -> ContextBadge {
        if s.t3 { return .none }
        return s.rewrite ? .selection : (ModeTable.isTerminal(s.app) ? .raw : (s.ctx.hasContext ? .context : .none))
    }

    /// `t3`: Nachricht an T3 (Modus wie in T3 Code, immer Roh-Politur, nie Umschreiben der Auswahl).
    /// Bildschirm-Begriffe der vorderen App gelten trotzdem (Snapping auf das, worüber Luca spricht).
    private func makeSession(ctx: DictationContext, element: AXUIElement?, allowRewrite: Bool = true, t3: Bool = false) -> Session {
        let app = ctx.bundleID
        let rawMode = ModeTable.isTerminal(app)
        let mode = t3 ? ModeTable.mode(for: "com.t3tools.t3code", domain: nil) : ModeTable.mode(for: app, domain: ctx.domain)
        // Umschreiben nur mit Apple Intelligence, sonst ersetzt das Diktat die Auswahl wie jede Eingabe
        let canRewrite = settings.polishEngine != .fastOnly && AppleIntelligence.isAvailable
        let rewrite = Self.wantsVoiceEdit(ctx: ctx, t3: t3, allowRewrite: allowRewrite, rawMode: rawMode, canRewrite: canRewrite)
        let terms = ctx.secure ? [] : ContextText.terms(from: ctx)
        // ohne CTC-Modell auf der Platte bringt Boosting nichts, würde aber das Streaming langer Diktate abschalten
        let boostTerms = settings.vocabularyBoost && !ctx.secure && LocalSTT.ctcModelAvailable() ? glossaryTerms + terms : []
        return Session(mode: mode, app: app, ctx: ctx, element: element, terms: terms,
                       rawMode: t3 || rawMode || !localModelPolish, rewrite: rewrite,
                       boostTerms: boostTerms, t3: t3)
    }

    /// Rein, testbar: Voice-Edit (Auswahl umschreiben) nur bei editierbarer Auswahl, nie bei T3, Terminal, Passwortfeld.
    nonisolated static func wantsVoiceEdit(ctx: DictationContext, t3: Bool, allowRewrite: Bool, rawMode: Bool, canRewrite: Bool) -> Bool {
        !t3 && allowRewrite && ctx.canVoiceEdit && !rawMode && !ctx.secure && canRewrite
    }

    /// Nicht-Roh-Politur (Stufe 0 mit Selbstkorrektur-Regel, Apple Intelligence nur für ungelöste Selbstkorrekturen):
    /// ausdrücklich gewählt, oder `.auto` laut `LocalPolisher.autoUsesModelPolish` (test400-Messung entscheidet).
    private var localModelPolish: Bool {
        switch settings.polishEngine {
        case .appleIntelligence: return true
        case .auto: return LocalPolisher.autoUsesModelPolish
        case .fastOnly: return false
        }
    }

    /// Vorpuffer an? Einstellung warm/immer, nie bei Bluetooth-Eingang (CoreAudio-Transporttyp).
    private var preRollActive: Bool {
        settings.preRoll != .off && !AudioCapture.activeInputIsBluetooth()
    }
    /// Ende des Warm-Fensters; auch von der Capture-Queue gelesen (`capture.stayWarm`), deshalb in einer Lock-Box
    private let warmUntilBox = OSAllocatedUnfairLock(initialState: Date.distantPast)
    private var warmUntil: Date {
        get { warmUntilBox.withLock { $0 } }
        set { warmUntilBox.withLock { $0 = newValue } }
    }
    /// Bildschirm aus / Sitzung inaktiv / Ruhezustand; wie `warmUntilBox` auch von der Capture-Queue gelesen
    private let idleStateBox = OSAllocatedUnfairLock(initialState: PreRollPolicy.IdleState())
    private var warmTimerTask: Task<Void, Never>?
    private var powerSourceObserver: PowerSourceObserver?

    /// Vorpuffer-Modus bei der aktuellen Strom- und Bildschirmlage (Akku/Stromsparmodus/Bildschirm aus, `PreRollPolicy`).
    private var effectivePreRoll: AudioCapture.PreRoll {
        PreRollPolicy.effectiveMode(settings.preRoll, onBattery: PreRollPolicy.onBattery(), lowPowerMode: PreRollPolicy.lowPowerMode(),
                                    displayInactive: idleStateBox.withLock { $0.any })
    }

    /// Engine nur stoppen, wenn weder ein Diktat noch dessen Nachlauf läuft: `recordingActive` ist schon `false`,
    /// während `capture.endAdaptive()` noch die 35 ms Nachlauf sammelt. Danach stoppt `afterCapture()` selbst.
    private func stopEngineIfIdle() {
        guard !recordingActive, !capture.isRecording else { return }
        capture.stopEngine()
    }

    /// Nach jedem Diktat: aus (Kaltstart beim nächsten), 60 s warm am Netzteil, oder immer an.
    /// Auf Akku oder im Stromsparmodus ist `.warm` aus: kein Mikrofon hält den Mac wach.
    private func afterCapture() {
        guard !recordingActive else { return }   // nächstes Diktat läuft schon
        warmTimerTask?.cancel(); warmTimerTask = nil
        let mode = effectivePreRoll
        guard mode != .off, capture.activeDevice?.bluetooth == false else {
            warmUntil = .distantPast
            capture.stopEngineWhenIdle()
            return
        }
        if mode == .warm {
            let window = PreRollPolicy.warmWindowAC
            warmUntil = Date().addingTimeInterval(window)
            warmTimerTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(window))
                guard !Task.isCancelled, let self, !self.recordingActive else { return }
                self.warmUntil = .distantPast
                self.stopEngineIfIdle()
            }
        }
    }

    /// Einstellung geändert, Start, Aufwachen, Netzteil/Stromsparmodus gewechselt: Engine passend an/aus.
    private func applyPreRoll() {
        guard !recordingActive else { return }
        let micOK = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        switch effectivePreRoll {
        case .always where micOK && preRollActive:
            if !capture.isRunning { capture.startEngineAsync() }
        case .warm where micOK && preRollActive && Date() < warmUntil:
            if !capture.isRunning { capture.startEngineAsync() }
        default:
            warmTimerTask?.cancel(); warmTimerTask = nil
            warmUntil = .distantPast
            stopEngineIfIdle()
        }
    }

    /// Leerlauf (Ruhezustand, Bildschirm aus, Sitzung inaktiv): Warm-Fenster beenden, Mikrofon und Töne aus.
    /// Eine laufende Aufnahme (auch freihändig über viele Minuten) und ihr Nachlauf werden nie abgeschnitten: dann
    /// bleibt der Eingang an, `afterCapture()` stoppt ihn danach (der Leerlauf-Zustand gilt dann schon).
    private func enterIdle() {
        warmTimerTask?.cancel(); warmTimerTask = nil
        warmUntil = .distantPast
        stopEngineIfIdle()
        TellSounds.shared.stop()
    }

    /// Leerlauf-Grund setzen/löschen. Gesetzt: alles aus. Gelöscht: Vorpuffer neu bewerten (öffnet nur, wenn kein
    /// anderer Grund mehr gilt).
    private func setIdle(_ reason: PreRollPolicy.IdleState.Reason, _ on: Bool) {
        idleStateBox.withLock { $0.set(reason, on) }
        if on { enterIdle() } else { applyPreRoll() }
    }

    private var sleepObservers: [NSObjectProtocol] = []
    private var powerObservers: [NSObjectProtocol] = []

    private func observeSleep() {
        let nc = NSWorkspace.shared.notificationCenter
        sleepObservers.append(nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.recordingActive { self.monitor.forceIdle(); self.finishRecording(sendEnter: false) }  // nichts verlieren
                // stoppt sofort ohne Aufnahme; sonst nach dem Nachlauf über `afterCapture()` (Ruhezustand gilt schon)
                self.setIdle(.system, true)
            }
        })
        // Bildschirm aus / Sitzung inaktiv: `willSleep` kommt im Leerlauf nie, solange `coreaudiod` eine
        // PreventUserIdleSystemSleep-Zusicherung hält. Deshalb schon hier alles Audio freigeben und den Zustand
        // merken: weder ein Diktat-Ende noch ein Netzteil-/Geräte-Ereignis öffnet den Eingang, solange er gilt.
        let idleReasons: [(Notification.Name, PreRollPolicy.IdleState.Reason, Bool)] = [
            (NSWorkspace.screensDidSleepNotification, .screen, true),
            (NSWorkspace.screensDidWakeNotification, .screen, false),
            (NSWorkspace.sessionDidResignActiveNotification, .session, true),
            (NSWorkspace.sessionDidBecomeActiveNotification, .session, false),
        ]
        for (name, reason, on) in idleReasons {
            sleepObservers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.setIdle(reason, on) }   // beim Aufwachen startet nur `.always` wieder
            })
        }
        sleepObservers.append(nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                AudioDevices.invalidate()
                self?.setIdle(.system, false)
                self?.refreshStatus()
                self?.state.deviceSync.syncAfterWake()
            }
        })
        // Stromsparmodus und Netzteil ab/an: Netzteil ziehen stoppt einen warmen Eingang sofort
        powerObservers.append(NotificationCenter.default.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil,
                                                                     queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyPreRoll() }
        })
        powerSourceObserver = PowerSourceObserver { [weak self] in self?.applyPreRoll() }
    }

    /// Video-Taste, Menüpunkt oder Knopf unter „Videos“: Leiste öffnen, Leiste wieder schließen, laufende Aufnahme stoppen.
    private func toggleVideo() {
        switch clips.phase {
        case .recording: Task { await clips.stop() }
        case .setup: clips.cancelSetup()
        case .pickingRegion, .starting, .finishing: break
        case .idle: presentVideo()
        }
    }

    private func presentVideo() {
        guard !recordingActive, !clips.isActive else { return }
        let front = NSWorkspace.shared.frontmostApplication
        let window = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier
            ? nil : ContextCapture.frontWindowInfo(pid: front?.processIdentifier)?.id
        // Das Tell-Fenster stünde im Bild: solange weg, danach wieder da
        reopenAfterVideo = mainWindow.isOpen
        if reopenAfterVideo { mainWindow.window?.orderOut(nil) }
        clips.presentSetup(preferWindow: window)
    }

    private func abortRecording() {
        t3Run?.shots.cancel()   // abgebrochen: die Bilder lagen nur im Speicher
        shotStrip.close()
        t3Run = nil
        hud.model.t3Hint = nil
        session?.stream?.stop()
        session?.speculation?.cancel()
        let ending = session
        let exclusionToken = ending?.dictationExclusionToken
        let samples = capture.cancel()
        if let exclusionToken { state.meetings.endDictationExclusion(token: exclusionToken) }
        stopLimitWatch()
        stopWatchdog()
        let sp = spool
        let pendingCheck = ending?.fieldCheckTask
        let privateStart = settings.incognitoMode || (ending?.privateStart ?? true)
        let secure = ending?.ctx.secure ?? true
        let deviceDir = (state.deviceSync.deviceOnly || (ending?.deviceOnly ?? false)) ? DeviceHistory.directory : RecordingStore.dir
        spool = nil; session = nil
        recordingActive = false
        updateIcon()
        hud.hide()
        afterCapture()
        Task { [weak self] in
            let saved = await Self.saveAbortedRecording(samples, spool: sp, privateStart: privateStart,
                                                        secure: secure, pendingCheck: pendingCheck, in: deviceDir)
            if saved != nil { self?.refreshRecordings() }
        }
    }

    nonisolated static func saveAbortedRecording(_ samples: [Int16], spool: RecordingSpool?, privateStart: Bool,
                                                secure: Bool, pendingCheck: Task<Bool, Never>?, in directory: URL) async -> URL? {
        guard shouldCreateDictationSpool(privateStart: privateStart, secure: secure),
              Double(samples.count) / 16_000 > RecordingStore.keepAbortedAbove else {
            spool?.discard()
            return nil
        }
        if let pendingCheck, await pendingCheck.value {
            spool?.discard()
            return nil
        }
        if let spool { return spool.finalize() }
        return saveBufferedAudio(samples, in: directory).url
    }

    /// Der Live-Spool verwirft einen einzelnen Block über seinem RAM-Limit vollständig.
    nonisolated private static func saveBufferedAudio(_ samples: [Int16], in directory: URL) -> RecordingSpool.Finalized {
        guard let spool = RecordingStore.newSpool(in: directory) else {
            return RecordingSpool.Finalized(url: nil, lostSamples: samples.count)
        }
        samples.withUnsafeBufferPointer { buffer in
            let limit = RecordingSpool.maxPendingSamples
            for start in stride(from: 0, to: buffer.count, by: limit) {
                let end = min(start + limit, buffer.count)
                spool.append(UnsafeBufferPointer(rebasing: buffer[start..<end]))
                if end < buffer.count { spool.flushNow() }
            }
        }
        return spool.finish()
    }

    private func finishRecording(sendEnter: Bool, note: String? = nil, tapUptime: TimeInterval? = nil) {
        // Hebel 1: ab dem echten Loslassen im Tap-Thread messen (inklusive Wartezeit auf den Main-Thread)
        let now = ProcessInfo.processInfo.systemUptime
        let clock = PhaseClock(keyUp: tapUptime.map { min($0, now) } ?? now)
        clock.mark(.main, at: now)
        let keyUp = clock.keyUpDate
        guard recordingActive, var s = session else { return }
        s.stream?.stop()
        s.speculation?.stop()
        let sp = spool
        let streaming = s.stream?.usesSilenceCut ?? false
        let profile = s.speculation?.profile ?? .standard
        let observed = s.speculation?.stopActivity
        // Schon während AX-Zielprüfung, Ton und HUD laufen Nachlauf und WAV-Abschluss.
        // Die Generation bindet auch einen verspäteten Task an genau dieses Diktat.
        let stop = Task.detached(priority: .userInitiated) { [capture, generation = s.captureGeneration] in
            let result = await capture.endAdaptive(streaming: streaming, profile: profile,
                                                   generation: generation, observed: observed, keyUp: clock.keyUp)
            clock.mark(.audioStop)
            return result
        }
        if let token = s.dictationExclusionToken {
            Task { [weak self] in
                _ = await stop.value
                self?.state.meetings.endDictationExclusion(token: token)
            }
        }
        let timings = s.timings
        let pendingFieldCheck = s.fieldCheckTask
        let delayedSpool = sp == nil
            && Self.delayedSpoolRequired(fieldCheckPending: pendingFieldCheck != nil, spoolFailed: s.spoolFailed)
            && Self.shouldCreateDictationSpool(privateStart: s.privateStart || privateAtStart(s), secure: s.ctx.secure)
        let spoolDir = state.deviceSync.deviceOnly ? DeviceHistory.directory : RecordingStore.dir
        let finalizing: Task<RecordingSpool.Finalized, Never>? = {
            if let sp {
                return Task.detached(priority: .userInitiated) {
                    _ = await stop.value
                    let start = DictationTimings.now
                    defer { timings.finish(.wav_ms, since: start) }
                    return sp.finish()
                }
            }
            guard delayedSpool else { return nil }
            return Task.detached(priority: .userInitiated) {
                let (samples, _) = await stop.value
                if let check = pendingFieldCheck {
                    let secure = await check.value
                    guard !secure else { return RecordingSpool.Finalized(url: nil, lostSamples: 0) }
                }
                let start = DictationTimings.now
                defer { timings.finish(.wav_ms, since: start) }
                return Self.saveBufferedAudio(samples, in: spoolDir)
            }
        }()
        // Unabhängig von AX, Vor-Erkennung und älteren Aufträgen sofort schützen; einmal aktiv bleibt der Schutz für dieses Diktat.
        s.deviceOnly = s.deviceOnly || state.deviceSync.deviceOnly
        let protectedRecording = Task { [sp, deviceOnly = s.deviceOnly] in
            let finalized = await finalizing?.value
            let url = finalized?.url ?? sp?.partURL.deletingPathExtension()
            return protectRecordingIfNeeded(url, deviceOnly: deviceOnly || state.deviceSync.deviceOnly)
        }
        stopLimitWatch()
        stopWatchdog()
        let appAtKeyUp = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        // Beim Weiterdiktieren kann der Cursor aus dem Startkontext inzwischen veraltet sein.
        // Für einzelne öffentliche Diktate keine zusätzliche Abfrage. T3 hat sein eigenes Ziel.
        let bindField = sendEnter || s.followsPending || privateAtStart(s) || s.excludedStart || settings.isExcluded(appAtKeyUp)
        let returnTarget = bindField && !s.t3 && settings.pasteEnabled ? ReturnTarget.capture() : nil
        spool = nil; session = nil
        recordingActive = false
        TellSounds.shared.play(.recordStop, settings: settings)
        updateIcon()
        let shots = s.t3 ? t3Run?.shots : nil
        var run = s.t3 ? t3Run : nil
        run?.result = shots?.finish()
        shotStrip.close()
        t3Run = nil
        hud.model.t3Hint = nil
        if let run {
            hud.show(note.map { .working($0) } ?? (run.clipboardMode ? .processing(mode: .default) : .sendingT3(target: run.target.shortTitle, inComposer: settings.t3DeliveryMode == .composer)))
        } else {
            let arrowOrigin = hud.arrowOrigin
            hud.show(note.map { .working($0) } ?? .processing(mode: s.mode))
            // Experiment: nur ein einzelnes, normales Diktat in eine erlaubte App. Wartet auf nichts, hält nichts auf.
            if settings.arrowShot, settings.pasteEnabled, note == nil, !s.rewrite, !s.followsPending, !s.ctx.secure, !s.excludedStart,
               !settings.isExcluded(appAtKeyUp), Date().timeIntervalSince(recordingStarted) > 0.5,
               let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier {
                ArrowShot.shared.fire(from: arrowOrigin, pid: pid)
            }
        }
        pendingDictations += 1
        let ticket = pasteGate.reserve()   // Ticket in Loslass-Reihenfolge: nur Ziel-Paste/Cursor sind seriell
        Task { [self] in
            defer { finishPendingDictation(ticket) }
            let (samples, tailMs) = await stop.value
            if let check = s.fieldCheckTask {
                let secure = await check.value
                if secure { s.ctx.secure = true }
            }
            afterCapture()
            // sehr kurzer Druck: Kontext (Auswahl, Passwortfeld) abwarten (meist längst da); bei Timeout secure prüfen
            if !s.ctxApplied, let t = s.ctxTask {
                if case .done(let r) = await LocalSTT.withBudget(ms: 400, { await t.value }) {
                    s = applyContext(r, to: s)
                    if s.id == sessionCounter { hud.model.badge = badge(for: s) }
                } else if ContextCapture.secureNow() {
                    s.ctx.secure = true
                }
            }
            guard samples.count > 16_000 / 10 else {   // < 100 ms Audio
                s.speculation?.cancel()
                if let recordingURL = await protectedRecording.value { try? FileManager.default.removeItem(at: recordingURL) }
                if s.id == sessionCounter { hud.hide(); if settings.arrowShot { ArrowShot.shared.cancel() } }
                refreshRecordings(); return
            }
            // Vor-Erkennung: stand der Text beim Loslassen schon fest (keine Sprache seit dem Lauf), keine zweite Erkennung
            let specStart = DictationTimings.now
            let hit = await s.speculation?.take(final: samples, terms: s.boostTerms)
            if s.speculation != nil { timings.finish(.spec_ms, since: specStart) }
            let spec = s.speculation.map { (hit: hit, runs: $0.runs) }
            // Stille-Schnitt: der reguläre Einzeldurchgang erkennt wie die Vor-Erkennung genau [0, Sprechende + 250 ms)
            let cut = s.speculation?.finalCut
            let audio = cut.map { Array(samples[..<$0]) } ?? samples
            // lange Diktate: nur der Rest nach dem letzten Schnitt wird jetzt erkannt (nil = volle Erkennung)
            let streamed = hit == nil ? await s.stream?.finish(samples: samples) : nil
            if let st = streamed {
                NSLog("SuperWispr: Streaming %d Stücke, Rest %.1f s in %.0f ms", st.chunks, st.tailSeconds, st.tailMs)
            }
            let final = s
            var pipeline = await makePipeline(profile: final.profile)
            if let profile = final.profile {
                pipeline.dictationProfile = profile
                pipeline.saveSnippet = nil
            }
            let gate = pasteGate
            pipeline.waitForPasteTurn = { await gate.wait(ticket) }
            pipeline.finishPasteTurn = { gate.release(ticket) }
            if hit == nil, streamed == nil, finalizing != nil {
                pipeline.preRecognize(audio, terms: final.boostTerms, clock: clock)
            }
            // Zwischenlassen der WAV nicht vor das Einfügen legen: der Text wird vor `paste` gespeichert, die
            // WAV wird danach (bzw. vor `recordingIntact`/Löschen) abgeschlossen und ggf. in den Geräteschutz verschoben.
            let initialURL: URL?
            if let sp {
                initialURL = sp.partURL.deletingPathExtension()
            } else if delayedSpool {
                initialURL = await protectedRecording.value
            } else {
                initialURL = nil
            }
            if let finalizing { pipeline.recordingIntact = DictationPipeline.spoolIntact(finalizing) }
            pipeline.recordingFinalized = { _ = await protectedRecording.value }
            pipeline.recordingResolvedURL = { fallback in (await protectedRecording.value) ?? fallback }
            if let run {
                await processT3(samples: samples, s: final, run: run, recording: initialURL,
                                streamed: streamed, pipeline: pipeline, clock: clock, tailMs: tailMs)
            } else {
                await process(samples: streamed == nil ? audio : samples, s: final, recording: initialURL, sendEnter: sendEnter,
                              keyUp: keyUp, note: note,
                              streamed: streamed, clock: clock, spec: spec, tailMs: tailMs, pipeline: pipeline,
                              appAtKeyUp: appAtKeyUp, returnTarget: returnTarget)
            }
        }
    }

    private func finishPendingDictation(_ ticket: DeliveryTicket) {
        pasteGate.release(ticket)
        pendingDictations = max(0, pendingDictations - 1)
    }

    /// Spool fehlt: bei laufender Feldprüfung oder nach Spool-Fehler im Abschluss einen Rettungs-Spool versuchen.
    nonisolated static func delayedSpoolRequired(fieldCheckPending: Bool, spoolFailed: Bool) -> Bool {
        fieldCheckPending || spoolFailed
    }

    // MARK: Grenzen: 25 min, freier Platz

    private var limitTimer: Timer?
    private var recordingStarted = Date()

    /// Verschiebt eine abgeschlossene WAV in den geschützten Gerätespeicher, falls „Nur auf diesem Gerät“ aktiv wurde.
    private func protectRecordingIfNeeded(_ recording: URL?, deviceOnly: Bool) -> URL? {
        guard deviceOnly, let rec = recording, !DeviceHistory.protected(rec) else { return recording }
        let fm = FileManager.default
        guard fm.fileExists(atPath: rec.path) else { return recording }
        try? fm.createDirectory(at: DeviceHistory.directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var dest = DeviceHistory.directory.appendingPathComponent(rec.lastPathComponent)
        if fm.fileExists(atPath: dest.path) {
            let stem = rec.deletingPathExtension().lastPathComponent
            let ext = rec.pathExtension
            let suffix = UUID().uuidString.prefix(8).lowercased()
            dest = DeviceHistory.directory.appendingPathComponent(ext.isEmpty ? "\(stem)-\(suffix)" : "\(stem)-\(suffix).\(ext)")
        }
        return (try? fm.moveItem(at: rec, to: dest)) != nil ? dest : recording
    }

    private func startLimitWatch(spooling: Bool) {
        recordingStarted = Date()
        limitTimer?.invalidate()
        limitTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.recordingActive else { return }
                // Platte bleibt voll: sauber stoppen und ehrlich melden, statt weiter Audio im RAM zu stapeln
                if let sp = self.spool, sp.persistentlyFailing {
                    self.monitor.forceIdle()
                    self.finishRecording(sendEnter: false, note: "Speicher voll, Aufnahme gestoppt")
                    return
                }
                let free = spooling ? RecordingLimits.freeBytes() : Int64.max
                if let reason = RecordingLimits.stopReason(elapsed: Date().timeIntervalSince(self.recordingStarted), freeBytes: free) {
                    self.monitor.forceIdle()
                    self.finishRecording(sendEnter: false, note: reason)
                }
            }
        }
    }

    private func stopLimitWatch() { limitTimer?.invalidate(); limitTimer = nil }

    private func process(samples: [Int16], s: Session, recording: URL?, sendEnter: Bool, keyUp: Date, note: String? = nil,
                         streamed: StreamingASR.Result? = nil, clock: PhaseClock? = nil,
                         spec: (hit: SpeculativeASR.Hit?, runs: Int)? = nil, tailMs: Int? = nil,
                         pipeline: DictationPipeline, appAtKeyUp: String? = nil,
                         returnTarget: ReturnTarget? = nil, keepRecording: Bool = false) async {
        let seconds = Double(samples.count) / 16_000
        let current: @MainActor () -> Bool = { [weak self, id = s.id] in
            guard let self else { return false }
            return Self.isCurrentSession(id: id, recordingActive: self.recordingActive, sessionCounter: self.sessionCounter)
        }
        if current() {
            if let note {
                hud.show(.working("\(note) · Wandle um … \(RecordingStore.duration(seconds))"))
            } else {
                let duration = seconds > 30 && streamed == nil ? RecordingStore.duration(seconds) : nil
                hud.show(.processing(mode: s.mode, duration: duration))
            }
        }
        var s = s
        s.deviceOnly = s.deviceOnly || state.deviceSync.deviceOnly || DeviceHistory.protected(recording)
        let req = DictationRequest(mode: s.mode, app: s.app, ctx: s.ctx, terms: s.terms, rawMode: s.rawMode,
                                   rewrite: s.rewrite, boostTerms: s.boostTerms, sendEnter: sendEnter, recording: recording,
                                   expressiveVoice: s.profile?.formatting != false && settings.expressiveVoice && !ModeTable.isTerminal(s.app),
                                   incognito: privateAtStart(s), clock: clock, timings: s.timings, appAtKeyUp: appAtKeyUp,
                                   keepRecording: keepRecording, voiceEditTarget: s.voiceEditTarget,
                                   requiresVoiceEditTarget: s.rewrite)
        var pipeline = pipeline
        if s.deviceOnly {
            pipeline.history = DeviceHistory.history
            pipeline.store = DeviceHistory.backup
            pipeline.saveSnippet = nil
            DictationDelivery(settings, deviceOnly: true).wire(&pipeline, rescues: rescueBuffer)
        }
        if let profile = s.profile, profile.delivery != .pasteAndCopy {
            let locked = s.deviceOnly
            pipeline.deviceOnly = locked
            pipeline.profileDelivery = { [weak self] text, id in
                guard let self, let app = FrontApp.current()?.bundleID,
                      !settings.incognitoMode, settings.protectionListsReadable,
                      !settings.isExcluded(app), !settings.isExcluded(req.app), !settings.isExcluded(req.appAtKeyUp),
                      !ContextCapture.secureNow() else { return false }
                let deviceOnly = locked || state.deviceSync.deviceOnly || AgentPrivacyStore().load().deviceOnly
                guard profile.delivery.permitted(privateContext: false, deviceOnly: deviceOnly) else { return false }
                switch profile.delivery {
                case .clipboardOnly: return DictationDelivery(settings, deviceOnly: deviceOnly).copy(text, false)
                case .webhookEvent:
                    guard let id else { return false }
                    return WebhookService.shared.queueProfileDictation(id: id)
                case .localCommand:
                    guard let hook = LocalHook.configured(for: profile) else { return false }
                    do { try hook.launch(text); return true } catch { return false }
                case .pasteAndCopy: return false
                }
            }
        }
        pipeline.returnTarget = returnTarget
        pipeline.followsPending = s.followsPending && settings.contextEnabled && s.element != nil && !s.excludedStart
        if settings.pasteEnabled, s.id != 0 {
            pipeline.originalFieldFocused = { [element = s.element, hadSelection = s.ctx.hasSelection] in
                // Erst wenn jemand schon weiterdiktiert, muss auch der ältere Auftrag
                // ein noch passendes Ziel haben. Nie eine neue Markierung überschreiben.
                guard !hadSelection, let now = ContextCapture.focusedElement(),
                      returnTarget != nil || element.map({ CFEqual($0, now) }) == true else { return false }
                return ContextCapture.selectedRange(of: now)?.length == 0
            }
        }
        pipeline.stillCurrent = current
        pipeline.onStatus = { [weak self] text in if current() { self?.hud.show(.working(text)) } }
        let prose = s.mode != .code && !s.t3 && !s.rewrite && !ModeTable.isTerminal(s.app)
        let out = await LocalPostprocess.$backtrackEnabled.withValue(prose) {
            await pipeline.run(samples: samples, req, recognized: streamed.map { ($0.text, $0.tailMs) },
                               speculated: spec?.hit?.output)
        }
        var resolvedReq = req
        resolvedReq.recording = await Self.resolvedRecording(req.recording, pipeline: pipeline)
        s.deviceOnly = s.deviceOnly || DeviceHistory.protected(resolvedReq.recording)
        lastANEUse = Date()
        Task { [weak self] in await self?.refreshASRStatus() }
        present(out, req: resolvedReq, s: s, keyUp: keyUp, audioSeconds: seconds, streamed: streamed, clock: clock, spec: spec, tailMs: tailMs)
        refreshRecordings()
    }

    /// Löst den finalen Pfad der gesicherten Aufnahme auf (nach dem parallelen Abschluss und einer möglichen
    /// Verschiebung in den Geräteschutz), damit `markDone`, Rettung und „erneut umwandeln“ immer die tatsächlich
    /// vorhandene WAV treffen und keine unzugestellte Datei liegen bleibt.
    static func resolvedRecording(_ recording: URL?, pipeline: DictationPipeline) async -> URL? {
        guard let recording else { return nil }
        return await pipeline.recordingResolvedURL(recording) ?? recording
    }

    /// Einstellungen von jetzt, nie zwischengespeichert: Ein Schalter wirkt ab dem nächsten Einfügen.
    private var delivery: DictationDelivery { DictationDelivery(settings, deviceOnly: state.deviceSync.deviceOnly) }

    /// Echte Abhängigkeiten der Pipeline: Neural Engine (falls geladen), Einfügen per Cmd-V, Textspeicher, Verlauf.
    private func makePipeline(profile: DictationProfile? = nil) async -> DictationPipeline {
        let localReady = await LocalSTT.shared.isReady
        let ready = localReady || profile?.sttEngine == .appleSpeech || profile?.sttEngine == .parakeet
        let delivery = delivery
        let local: DictationPipeline.LocalTranscribe = { pcm, terms in
            if let profile {
                return try await LocalSTT.shared.recognizeProfile(pcm, profile: profile, terms: terms)
            }
            return try await LocalSTT.shared.transcribe(samples: LocalSTT.floats(pcm), boostTerms: terms,
                                                 gate: SpeechGate.enabled ? .postOnly : .off)   // Pegel prüft die Pipeline
        }
        let enter: @MainActor () -> Void = { Paster.sendReturn() }
        var p = DictationPipeline(local: ready ? local : nil, paste: { await delivery.paste($0) }, sendReturn: enter)
        delivery.wire(&p, rescues: rescueBuffer)
        p.history = DictationHistory.shared
        let g = LocalGlossaryStore.shared.load()
        p.glossary = (g.terms, g.aliases)
        p.polisher = LocalPolisher(engine: settings.polishEngine, terms: g.terms, aliases: g.aliases)
        // Hebel 6: Apple Intelligence hängt nie unbegrenzt im Wartepfad. `.auto` (nur Selbstkorrekturen, die die Regel
        // nicht löst) bekommt 150 ms ab Politur-Start, sonst Stufe 0. Ausdrücklich gewählt: höchstens 800 ms
        // (warm 543 bis 629 ms), statt bisher 2,5 s.
        p.polisher?.budgetMs = settings.polishEngine == .appleIntelligence ? LocalPolisher.chosenBudgetMs : LocalPolisher.feltBudgetMs
        p.excludedApps = settings.excludedApps
        p.snippets = SnippetStore.shared.active
        p.fillPlaceholders = { text in
            SnippetEngine.fillPlaceholders(text, clipboard: { NSPasteboard.general.string(forType: .string) })
        }
        p.saveSnippet = { [weak self] trigger, text in
            let prev = SnippetStore.shared.active.first { SnippetEngine.key($0.trigger) == SnippetEngine.key(SnippetEngine.cleanTrigger(trigger)) }
            let r = SnippetStore.shared.upsert(trigger: trigger, text: text)
            if case .invalid = r {} else { self?.snippetUndo = prev; self?.state.reloadSnippets() }
            return r
        }
        p.store = store
        p.frontApp = { NSWorkspace.shared.frontmostApplication?.bundleIdentifier }
        p.secureNow = { ContextCapture.secureNow() }
        p.onStatus = { [weak self] text in self?.hud.show(.working(text)) }
        p.waitForLocal = { [weak self] timeout in
            await self?.kickLocalSTTLoad()
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if await LocalSTT.shared.isReady { return local }
                try? await Task.sleep(for: .milliseconds(50))
            }
            return nil
        }
        return p
    }

    private func kickLocalSTTLoad() {
        if !state.sttReady, Date().timeIntervalSince(lastSTTAttempt) > 5 { Task { await loadLocalSTT() } }
    }

    private func present(_ out: DictationOutcome, req: DictationRequest, s: Session, keyUp: Date,
                         audioSeconds: Double, streamed: StreamingASR.Result?, clock: PhaseClock? = nil,
                         spec: (hit: SpeculativeASR.Hit?, runs: Int)? = nil, tailMs: Int? = nil) {
        let current = Self.isCurrentSession(id: s.id, recordingActive: recordingActive, sessionCounter: sessionCounter)
        if current, settings.arrowShot {
            if case .pasted(.pasted) = out.kind { ArrowShot.shared.land() } else { ArrowShot.shared.cancel() }
        }
        // bis eingefügt (nicht bis die Erfolgsanzeige steht), ab echtem Loslassen
        let ms = clock.map { $0.ms(.inserted) ?? $0.elapsedMs } ?? Int((Date().timeIntervalSince(keyUp) * 1000).rounded())
        // Private Rettung bleibt ausschließlich im zeitlich begrenzten Puffer, nie in lastPasted.
        if current, !out.text.isEmpty, out.kind != .rewriteUnavailable, out.privacy == nil { lastPasted = out.text }
        if current, case .pasted = out.kind {
            rescueBuffer.didDeliver(isPrivate: out.privacy != nil)
            state.lastLatencyMs = ms
            state.lastDictationAt = Date()
            state.lastDictationEngine = out.recognitionEngine
        }
        if current, out.kind == .pasted(.pasted) {
            if let own = Bundle.main.bundleIdentifier, out.insertedApp == own, !out.appSwitched, !out.sent {
                permissions.confirmTestField(s.id, inserted: out.text, latency: ms)
            }
            TellSounds.shared.play(TellSounds.afterPaste(rewrite: req.rewrite, polishTier: out.polishTier), settings: settings)
        }
        state.lastPolishTier = out.polishTier
        state.lastGuardFallbackReason = out.guardFallbackReason
        if let reason = out.guardFallbackReason { NSLog("Tell: lokale Politur zurück auf Stufe 0 (%@)", reason) }
        switch out.kind {
        case .rescued(let reason):
            showRescued(reason, current: current)
            if let r = req.recording, out.privacy == nil { RecordingStore.markDone(r) }   // Text steht im Verlauf und im Puffer
            return
        case .snippetSaved(let trigger, let id):
            if let r = req.recording { RecordingStore.markDone(r) }
            guard current else { return }
            let undo = snippetUndo
            hud.model.onAction = { [weak self] in
                guard let self else { return }
                if let undo { SnippetStore.shared.upsert(trigger: undo.trigger, text: undo.text) } else { SnippetStore.shared.remove(id: id) }
                self.state.reloadSnippets()
                self.hud.show(.info("Rückgängig gemacht"), hideAfter: 1.2)
            }
            hud.show(.confirm(text: "Snippet gespeichert: \(trigger)", action: "Rückgängig"), hideAfter: 5)
            return
        default: break
        }
        if case .routed = out.kind, let recording = req.recording { RecordingStore.markDone(recording) }
        if case .sttFailed = out.kind, s.profile == nil, !state.sttReady, out.privacy == nil, out.recordingKept, let rec = req.recording {
            pendingWhileLoading.enqueue(url: rec, app: req.app, mode: req.mode.rawValue)
            if current { hud.show(.message("Sprachmodell lädt noch. Aufnahme gesichert, wird automatisch nachgeholt."), hideAfter: 4) }
        } else if !current {
            // Der neue Aufnahmezustand bleibt sichtbar. Speicherung und Abschluss unten laufen weiter.
        } else if let msg = out.hudMessage {
            hud.show(.message(msg), hideAfter: out.kind == .nothingRecognized ? 2.5 : 4)
        } else if out.kind == .pasted(.pasted), !out.sent, let decision = decision(for: out) {
            hud.model.onAction = { [weak self] in self?.revert(out, to: decision.replacement, done: decision.doneText) }
            hud.show(.decided(label: decision.label, action: decision.action), hideAfter: decision.hold)
        } else {
            hud.show(out.sent ? .sent(ms: ms) : .done(ms: ms), hideAfter: HUDController.successHold)
        }
        // D-007: nach dem Voice-Edit bleibt der neue Text markiert, damit „noch kürzer“ direkt weiterarbeitet
        if current, req.rewrite, out.kind == .pasted(.pasted), !out.sent, !out.text.isEmpty {
            let text = out.text, app = out.insertedApp ?? req.app
            let generation = sessionCounter
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(80))
                guard self?.sessionCounter == generation else { return }
                TextReplacer.selectJustInserted(text, app: app, proof: out.insertionProof)
            }
        }
        // Webhooks: nur gespeicherte, nicht private Diktate; ohne `webhooks.json` ist das ein Dateitest (WebhookService)
        if !s.deviceOnly, !state.deviceSync.deviceOnly, !settings.incognitoMode, out.privacy == nil, let id = out.id {
            if s.profile == nil { WebhookService.shared.emitDictation(id: id) }
            state.deviceSync.shareDictation(id: id)
        }
        guard case .pasted(let result) = out.kind else { return }
        var trace = LatencyLog.Trace(
            audio_s: LatencyLog.Trace.round1(audioSeconds), after_keyup_ms: ms, stt_ms: Int(out.sttMs.rounded()),
            polish_ms: out.polishMs.map { Int($0.rounded()) }, mode: req.rewrite ? "rewrite" : req.mode.rawValue,
            raw: req.rawMode, context: req.ctx.hasContext, stt: out.recognitionEngine ?? "unknown",
            streaming: streamed != nil, stream_chunks: streamed?.chunks ?? 0,
            stream_tail_ms: streamed.map { Int($0.tailMs.rounded()) },
            mic: nil, context_terms: req.terms.count, snapped: out.snapped,
            form: req.rewrite ? nil : out.form.rawValue, form_changed: out.formOriginal != nil, snippet: out.snippetHits.count,
            mic_fault: lastMicFault)
        if let clock { trace.apply(clock) }
        trace.spec_hit = spec.map { $0.hit != nil }
        trace.spec_runs = spec?.runs
        trace.tail_ms = tailMs
        trace.stream_prepared = streamed?.prepared
        trace.stream_silence_cut = streamed?.silenceCut
        if out.privacy == nil, let line = s.timings.line(trace, engine: out.recognitionEngine, appShot: false) {
            LatencyLog.write(line + "\n")
        }
        guard out.privacy == nil else { RecordingStore.prune(); return }   // privat: Aufnahme schon gelöscht, nie lernen
        if result == .pasted, let r = req.recording { RecordingStore.markDone(r) }
        if !s.deviceOnly, current, result == .pasted, !req.rewrite, !out.sent, !req.ctx.secure, settings.autoLearn {
            startAutoLearn(id: out.id, pasted: out.text, s: s, appSwitched: out.appSwitched)
        }
        RecordingStore.prune()
    }

    // MARK: Audio-Wahrheit

    private func startWatchdog() {
        watchdog = AudioWatchdog(start: CACurrentMediaTime())
        hud.setAudio(.waiting)
        watchdogTimer?.invalidate()
        watchdogTimer = Timer.scheduledTimer(withTimeInterval: AudioWatchdog.tickInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.recordingActive else { return }
                if self.watchdog.tick(at: CACurrentMediaTime()) { self.hud.setAudio(self.watchdog.state) }
            }
        }
    }

    private func audioFrame(peak: Int16, at t: CFTimeInterval) {
        guard recordingActive, watchdogTimer != nil else { return }
        if watchdog.frame(at: t, peak: peak) { hud.setAudio(watchdog.state) }
    }

    private func stopWatchdog() {
        watchdogTimer?.invalidate(); watchdogTimer = nil
        capture.onMeter = nil
        lastMicFault = watchdog.sawFault || watchdog.state.isFault
        hud.setAudio(.live)
    }

    // MARK: Diktat-Rettung, Wörtlich, Original

    /// Vorheriger Stand eines per Stimme überschriebenen Snippets (für `Rückgängig`)
    private var snippetUndo: Snippet?

    static func rescuePhase(_ reason: RescueReason, current: Bool, in buffer: RescueBuffer) -> HUDPhase? {
        guard current, let item = buffer.current(), item.reason == reason else { return nil }
        return .rescued(reason, id: item.id, privateUntil: item.privateUntil)
    }

    private func showRescued(_ reason: RescueReason, current: Bool = true) {
        guard let phase = Self.rescuePhase(reason, current: current && !recordingActive, in: rescueBuffer) else { return }
        hud.show(phase, hideAfter: 8)
    }

    private func recoverDictation(buttonID: UUID? = nil) {
        handleRecovery(rescueBuffer.recover(buttonID: buttonID, copy: delivery.copy))
    }

    private func handleRecovery(_ action: RescueBuffer.Action) {
        switch action {
        case .unavailable: hud.show(.info("Diktat nicht mehr verfügbar"), hideAfter: 2)
        case .offerCopy: if let item = rescueBuffer.current() { showRescued(item.reason) }
        case .copied(let isPrivate):
            hud.show(.info(isPrivate ? "Privat kopiert für 30 Sekunden" : "Kopiert. Nur einfügen, falls Text fehlt."), hideAfter: 3)
        case .copyFailed: hud.show(.message("Kopieren fehlgeschlagen. Text bleibt gesichert."), hideAfter: 4)
        case .insert(let item): insertRescued(item)
        }
    }

    private var rescueInProgress = false

    /// Karte im Verlauf: Einfügen bzw. Kopieren des gewählten Puffer-Eintrags (auch nach einem Wechsel des Kurzbefehls)
    private func insertRescuedFromHistory(_ id: UUID) {
        guard let item = rescueBuffer.insertableCard(id: id) else { return }
        insertRescued(item)
    }

    private func copyRescuedFromHistory(_ id: UUID) {
        handleRecovery(rescueBuffer.copyCard(id: id, copy: delivery.copy))
    }

    private func insertRescued(_ item: RescueBuffer.Item) {
        guard !rescueInProgress else { return }
        if ContextCapture.secureNow() { hud.show(.message("Passwortfeld, nicht eingefügt"), hideAfter: 2); return }
        rescueInProgress = true
        let wasActive = NSApp.isActive
        if wasActive { NSApp.hide(nil) }
        Task {
            defer { rescueInProgress = false }
            if wasActive { try? await Task.sleep(for: .milliseconds(250)) }
            guard rescueBuffer.item(id: item.id) != nil, !ContextCapture.secureNow() else { return }
            let r = await delivery.paste(item.text, isPrivate: item.isPrivate)
            guard rescueBuffer.item(id: item.id) != nil else { return }
            switch r {
            case .pasted:
                _ = rescueBuffer.take(id: item.id)
                if !item.isPrivate { lastPasted = item.text }
                hud.show(.done(ms: 0), hideAfter: HUDController.successHold)
            case .sentUnconfirmed:
                // ⌘V gesendet, nur nicht per AX lesbar: ruhig abschließen, Text bleibt still im Puffer
                rescueBuffer.updateReason(id: item.id, to: .notDelivered)
                hud.show(.done(ms: 0), hideAfter: HUDController.successHold)
            case .notDelivered, .clipboardChanged, .privateCopyRequired:
                guard let reason = r.rescueReason else { return }
                rescueBuffer.updateReason(id: item.id, to: reason)
                showRescued(reason)
            case .clipboardOnly:
                _ = rescueBuffer.take(id: item.id)
                hud.show(.clipboard, hideAfter: 1.2)
            }
        }
    }

    private struct Decision { var label: String; var action: String; var replacement: String; var doneText: String; var hold: TimeInterval }

    /// Was Tell nach dem Einfügen kurz zeigt: Snippet (→ `Wörtlich`) vor Form (→ `Original`); nichts geändert = nil.
    private func decision(for out: DictationOutcome) -> Decision? {
        if let first = out.snippetHits.first, let literal = out.literal {
            let more = out.snippetHits.count > 1 ? " +\(out.snippetHits.count - 1)" : ""
            return Decision(label: "Snippet: \(first.trigger)\(more)", action: "Wörtlich", replacement: literal,
                            doneText: "Wörtlich eingefügt", hold: 5)
        }
        if let original = out.formOriginal, out.form != .standard, out.form != .code {
            return Decision(label: out.form.pillLabel, action: "Original", replacement: original, doneText: "Original eingefügt", hold: 3)
        }
        return nil
    }

    /// 1-Klick-Rücknahme: den eben eingefügten Text exakt ersetzen (nur mit positivem Einfügebeleg, dass er noch
    /// unverändert an derselben Stelle steht). Sonst nichts ersetzen und sicheres Kopieren anbieten.
    private func revert(_ out: DictationOutcome, to replacement: String, done: String) {
        hud.model.onAction = nil
        let isPrivate = out.privacy != nil
        let delivery = delivery
        var quiet = delivery
        quiet.keepInClipboard = false   // eingefügt wird oft nur das fehlende Ende
        Task { [quiet, weak self] in
            let ok = await TextReplacer.replaceJustInserted(out.text, with: replacement, app: out.insertedApp,
                                                            proof: out.insertionProof) { text in
                await quiet.paste(text, isPrivate: isPrivate, verify: false)
            }
            guard let self else { return }
            if ok {
                if !isPrivate { lastPasted = replacement }
                hud.show(.info(done), hideAfter: 1.2)
                guard !isPrivate else { return }
                // Electron liest ⌘V verzögert: erst danach liegt der ganze Text wie eingestellt in der Zwischenablage
                try? await Task.sleep(for: .milliseconds(Paster.restoreDelay(setting: settings.restoreDelayMs, app: FrontApp.current()) + 50))
                delivery.keep(replacement)
            } else {
                let copyDelivery = delivery
                hud.model.onAction = { [weak self] in
                    let copied = copyDelivery.copy(replacement, isPrivate)
                    self?.hud.model.onAction = nil
                    self?.hud.show(.info(copied ? (isPrivate ? "Privat kopiert für 30 Sekunden" : "Kopiert. Noch nicht eingefügt.")
                                                 : "Kopieren fehlgeschlagen"), hideAfter: 2.5)
                }
                hud.show(.decided(label: "Text geändert, nichts ersetzt", action: "Kopieren"), hideAfter: 5)
            }
        }
    }

    // MARK: Direkt an T3

    private func showT3Recording() {
        guard let run = t3Run else { return }
        let shots = run.shots, base = run.clipboardMode ? "" : run.target.shortTitle
        hud.show(.recordingT3(target: shots.pillTarget(base), withScreenshot: shots.count > 0, screenPermMissing: shots.denied),
                 sessionID: session?.id ?? sessionCounter)
        shotStrip.update(shots, beside: hud.pillScreenRect, on: hud.pillScreen, legend: hud.model.appShotLegend)
    }

    private var t3Recording: Bool { recordingActive && session?.t3 == true && t3Run != nil }

    /// Tab oder Klick auf den Chip: nächster offener Chat (nur in Composer-/Direkt-Modus), gemerkt für das nächste Mal.
    private func cycleT3Thread() {
        guard t3Recording, var run = t3Run, !run.clipboardMode, run.threads.count > 1 else { return }
        run.index = (run.index + 1) % run.threads.count
        UserDefaults.standard.set(run.target.id, forKey: T3Bridge.lastThreadKey)
        t3Run = run
        showT3Recording()
    }

    private func flashT3Hint(_ text: String) {
        t3HintTask?.cancel()
        withAnimation(DS.Motion.respecting(DS.Motion.pillMorph)) { hud.model.t3Hint = text }
        t3HintTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.2))
            guard !Task.isCancelled, let self else { return }
            withAnimation(DS.Motion.respecting(DS.Motion.pillMorph)) { self.hud.model.t3Hint = nil }
        }
    }

    /// Gleiche Erkennung wie beim Diktat (Neural Engine, Streaming, SpeechGate, Roh-Politur mit
    /// Bildschirm-Begriffen und Wiederholungsschutz). Standard: öffnet den gewählten T3-Chat und legt Text + Kontext + Bild
    /// in den Composer (ohne abzuschicken); optional direkt per `t3 thread send`. Bei `keepInClipboard` landet das
    /// Transkript zusätzlich ohne Transient-Marker auf dem Pasteboard (für Raycast Clipboard History).
    private func processT3(samples: [Int16], s: Session, run: T3Run, recording: URL?,
                           streamed: StreamingASR.Result?, pipeline: DictationPipeline, clock: PhaseClock, tailMs: Int) async {
        let seconds = Double(samples.count) / 16_000
        let target = run.target
        let delivery: T3DeliveryMode = state.deviceSync.deviceOnly ? .clipboard : t3Delivery
        let keepInClipboard = settings.keepInClipboard
        let toLastAgent = !state.deviceSync.deviceOnly && settings.appShotToLastAgent && delivery == .clipboard
        let richContext = settings.t3RichContext
        let current: @MainActor () -> Bool = { [weak self, id = s.id] in
            guard let self else { return false }
            return Self.isCurrentSession(id: id, recordingActive: self.recordingActive, sessionCounter: self.sessionCounter)
        }
        @MainActor func showIfCurrent(_ phase: HUDPhase, hideAfter: TimeInterval? = nil) {
            guard current() else { return }
            hud.show(phase, hideAfter: hideAfter)
        }
        showIfCurrent(delivery == .clipboard ? .processing(mode: .default) : .sendingT3(target: target.shortTitle, inComposer: delivery == .composer))
        // ohne Cursor-Text (nichts an einen Satz anpassen): der Text geht nie ins Feld vorne. Das Passwortfeld-Merkmal
        // der Sitzung bleibt: dann weder Verlauf noch WAV, der Text landet im flüchtigen Rettungs-Puffer.
        var pctx = DictationContext(bundleID: s.ctx.bundleID, appName: s.ctx.appName)
        pctx.secure = s.ctx.secure
        // `.chat`: Ein App-Shot ist eine Chat-Nachricht (T3 steht in der Modus-Tabelle als `.code`, was „Energie & Dehnung“
        // abschalten würde). Am Text ändert der Modus im Roh-Modus sonst nichts.
        let protectedShot = s.deviceOnly || state.deviceSync.deviceOnly || DeviceHistory.protected(recording)
        let req = DictationRequest(mode: .chat, app: s.app, ctx: pctx, terms: s.terms, rawMode: true, rewrite: false,
                                   boostTerms: s.boostTerms, sendEnter: false, recording: recording,
                                   expressiveVoice: settings.expressiveVoice,
                                   incognito: privateAtStart(s), clock: clock, timings: s.timings)
        var pipeline = pipeline
        if protectedShot {
            pipeline.history = DeviceHistory.history
            pipeline.store = DeviceHistory.backup
            pipeline.saveSnippet = nil
        }
        pipeline.frontApp = { nil }
        // Secure Input und ausgeschlossene Apps gelten wie beim Diktat (`makePipeline`): ein privater App-Shot speichert
        // weder Text noch WAV. Zugestellt wird er trotzdem über den eigenen T3-Weg (Inkognito heißt: nichts speichern).
        pipeline.onStatus = { [weak self] text in if current() { self?.hud.show(.working(text)) } }
        let box = T3SendBox()
        box.words = streamed.map { $0.words.map { .init(text: $0.text, start: $0.t) } } ?? []
        pipeline.onRecognized = { o in
            if box.words.isEmpty { box.words = AppShotReferences.words(pieces: o.pieces, times: o.tokens.map { ($0.start, $0.end) }) }
        }
        // Schon jetzt einsammeln, neben der Spracherkennung: der fertige Text soll nicht noch auf Bilder oder Kontext warten
        let collecting = Task { [drawing = run.result] in await AppShotMessage.collect(await drawing?.value ?? AppShotResult(), graceMs: 600) }
        @MainActor func deliverShot(_ text: String, policy: AppShotDelivery.ClipboardPolicy) async -> PasteResult {
            if protectedShot || self.state.deviceSync.deviceOnly {
                Paster.copyOnly(text, concealed: true)
                return .clipboardOnly
            }
            var got = await collecting.value
            // Passwortfeld erst beim Nachlesen erkannt: kein Bild und kein Kontext
            if s.ctx.secure { got = .init(result: AppShotResult(duration: got.result.duration, missingImage: "Passwortfeld")) }
            let items = got.items, only = got.only, result = got.result
            let words = box.words
            let pkg = AppShotMessage.package(text: text, words: words, items: items, only: only, result: result, detail: richContext)
            box.package = pkg
            let files = AppShotDelivery.write(result) { [only] names, notes in
                guard pkg.hasDocument else { return nil }
                var items = items
                for i in items.indices { items[i].fileNames = names[items[i].number] ?? [] }
                let doc = AppShotMessage.document(pkg.annotated, words: words, items: items, only: only, date: Date())
                return notes.isEmpty ? doc : doc + "\n" + notes.map { "- \($0)" }.joined(separator: "\n") + "\n"
            }
            let d = AppShotDelivery(pkg, files: files, clipboardPolicy: policy)
            switch delivery {
            case .clipboard:
                if toLastAgent {
                    box.agent = await d.send(to: self.agentTracker.target(isAvailable: CodingAgentDelivery.isAvailable))
                    box.seen = d.seen
                }
                else { await d.copy() }
                return .pasted
            case .directSend:
                // Die t3-CLI nimmt keine Anhänge: das Dokument geht in die Nachricht, Bilder als Pfad
                let f = await files.value
                let r = await T3Bridge.send(threadID: target.id, message: AppShotMessage.inline(pkg, files: f.urls))
                box.result = r
                if r == .ok {
                    if policy == .keep { await d.copy() }
                    return .pasted
                }
                await d.copy()   // nie verlieren
                return .clipboardOnly
            case .composer:
                let cr = T3Bridge.openInComposer(threadID: target.id, message: pkg.message)
                box.composer = cr
                guard cr == .opened else { await d.copy(); return .clipboardOnly }
                box.attached = await d.attachInT3(restoreDelayMs: Paster.restoreDelay(setting: self.settings.restoreDelayMs, app: FrontApp.current()))
                return .pasted
            }
        }
        AppShotDelivery.wire(&pipeline, keepInClipboard: keepInClipboard, deliver: deliverShot)
        let out = await pipeline.run(samples: samples, req, recognized: streamed.map { ($0.text, $0.tailMs) })
        let finalRecording = await Self.resolvedRecording(req.recording, pipeline: pipeline)
        Task { [weak self] in await self?.refreshASRStatus() }
        let ms = clock.ms(.inserted) ?? clock.elapsedMs
        if out.privacy == nil {
            if !protectedShot, let id = out.id, let row = DictationHistory.shared.row(id: id) {
                try? AgentPrivacyStore().update { $0.appShots[id] = row.ts }
            }
            if let fm = box.package?.message, !fm.isEmpty { lastPasted = fm }
            else if !out.text.isEmpty { lastPasted = out.text }
        }
        let count = box.package?.imageCount ?? 0
        switch out.kind {
        case .pasted(.pasted):
            if delivery != .clipboard { UserDefaults.standard.set(target.id, forKey: T3Bridge.lastThreadKey) }
            if delivery == .clipboard, case .textOnly(let agent)? = box.agent {
                showIfCurrent(.info("Text in \(agent), \(AppShotChipMode.shots(count)) mit ⌘V"), hideAfter: 5)
            } else if delivery == .composer, box.attached == false {
                showIfCurrent(.info("Text in T3 Code, \(AppShotChipMode.shots(count)) mit ⌘V"), hideAfter: 5)
            } else if delivery == .clipboard, box.agent == .clipboardChanged {
                showIfCurrent(.info("Zwischenablage geändert. App-Shot nicht eingefügt"), hideAfter: 3.5)
            } else if run.shots.denied, count == 0 {
                // Nie still ohne Bild: ruhiger Hinweis mit 1 Klick in die Freigabe (Tell steht danach in der Liste)
                let hint = Settings.screenCaptureMissingHint(clipboard: delivery == .clipboard)
                hud.model.onAction = { [weak self] in
                    self?.hud.model.onAction = nil
                    self?.hud.hide()
                    if ScreenCaptureAccess.status == .needsRelaunch { self?.relaunchApp() } else { ScreenCaptureAccess.requestAndOpenSettings() }
                }
                showIfCurrent(.decided(label: hint.label, action: hint.action), hideAfter: 6)
            } else if let why = box.package?.missingImage {
                showIfCurrent(.info("Ohne Bild: \(why)"), hideAfter: 3.5)
            } else if delivery == .clipboard, case .pasted(let agent)? = box.agent {
                // „Eingefügt“ nur, wenn der Text im Feld steht. Sonst sagen, was sicher ist
                if box.seen == true { showIfCurrent(.sentT3(target: agent, withScreenshot: count > 0, inComposer: true), hideAfter: DS.t3SentHold) }
                else { showIfCurrent(.info("App-Shot an \(agent) übergeben, auch kopiert"), hideAfter: 3.5) }
            } else if delivery == .clipboard, case .clipboardOnly(let agent)? = box.agent {
                showIfCurrent(.info("In Zwischenablage (⌘V in \(agent))"), hideAfter: 3.5)
            } else if delivery == .clipboard, case .notFrontmost(let agent)? = box.agent {
                showIfCurrent(.message("App-Shot kopiert, \(agent) kam nicht nach vorn. ⌘V"), hideAfter: 3.5)
            } else if delivery == .clipboard {
                showIfCurrent(.copiedAppShot(withScreenshot: count > 0), hideAfter: DS.t3SentHold)
            } else {
                showIfCurrent(.sentT3(target: target.shortTitle, withScreenshot: count > 0, inComposer: delivery == .composer), hideAfter: DS.t3SentHold)
            }
            if let r = finalRecording { RecordingStore.markDone(r) }
        case .pasted(.clipboardOnly):
            if box.composer == .openedClipboardOnly {
                UserDefaults.standard.set(target.id, forKey: T3Bridge.lastThreadKey)
                showIfCurrent(.message("In T3 geöffnet, zu lang für Link. ⌘V"), hideAfter: 4)
            } else {
                if case .error(let e) = box.result { NSLog("SuperWispr: T3 senden fehlgeschlagen: %@", e) }
                if case .error(let e) = box.composer { NSLog("SuperWispr: T3 Composer fehlgeschlagen: %@", e) }
                showIfCurrent(.message("T3 nicht erreichbar, Text in Zwischenablage"), hideAfter: 4)
            }
        case .rescued(let reason):
            showRescued(reason, current: current())
        case .nothingRecognized:
            showIfCurrent(.message(out.hudMessage ?? "Nichts erkannt"), hideAfter: 2.5)
        default:
            // Passwortfeld/Secure Input: Text liegt nur im flüchtigen Rettungs-Puffer, Bilder werden nie geschrieben
            showIfCurrent(.message(out.hudMessage ?? (out.recordingKept ? "Aufnahme gesichert, im Menü erneut umwandeln" : "Nicht eingefügt")), hideAfter: 4)
        }
        if case .pasted = out.kind {
            rescueBuffer.didDeliver(isPrivate: out.privacy != nil)
            var trace = LatencyLog.Trace(
                audio_s: LatencyLog.Trace.round1(seconds), after_keyup_ms: ms, stt_ms: Int(out.sttMs.rounded()),
                polish_ms: out.polishMs.map { Int($0.rounded()) }, mode: "t3", raw: true, context: s.ctx.hasContext,
                stt: out.recognitionEngine ?? "unknown", streaming: streamed != nil, stream_chunks: streamed?.chunks ?? 0,
                stream_tail_ms: streamed.map { Int($0.tailMs.rounded()) },
                mic: nil, context_terms: req.terms.count, snapped: out.snapped)
            trace.apply(clock)
            trace.tail_ms = tailMs
            trace.stream_prepared = streamed?.prepared
            trace.stream_silence_cut = streamed?.silenceCut
            if out.privacy == nil, let line = s.timings.line(trace, engine: out.recognitionEngine, appShot: true) {
                LatencyLog.write(line + "\n")
            }
        }
        RecordingStore.prune()
        refreshRecordings()
    }

    // MARK: Gesicherte Aufnahmen

    private func refreshRecordings() {
        RecordingStore.prune(in: DeviceHistory.directory)
        state.recordings = RecordingStore.menuList(DeviceHistory.recordings)
        state.historyRevision += 1
    }

    /// „Letzte Aufnahme erneut umwandeln“: ganze Pipeline auf einer gesicherten Datei, Einfügen wie ⌃⌥V.
    private func retranscribe(_ url: URL?) {
        guard let url = url ?? RecordingStore.retranscribeCandidate(DeviceHistory.recordings)?.url,
              let pcm = try? WavReader.read16kMono(url.path), !pcm.isEmpty else {
            hud.show(.message("Keine gesicherte Aufnahme"), hideAfter: 1.5); return
        }
        let wasActive = NSApp.isActive
        if wasActive { NSApp.hide(nil) }   // Fokus zurück an die App davor, dorthin wird eingefügt
        Task { [weak self] in
            guard let self else { return }
            if wasActive { try? await Task.sleep(for: .milliseconds(250)) }
            let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            var ctx = DictationContext(bundleID: front)
            ctx.secure = ContextCapture.secureNow()
            let s = self.makeSession(ctx: ctx, element: nil, allowRewrite: false)
            let recording = self.protectRecordingIfNeeded(url, deviceOnly: self.state.deviceSync.deviceOnly)
            self.pendingDictations += 1
            let ticket = self.pasteGate.reserve()
            defer { self.finishPendingDictation(ticket) }
            var pipeline = await self.makePipeline()
            let gate = self.pasteGate
            pipeline.waitForPasteTurn = { await gate.wait(ticket) }
            pipeline.finishPasteTurn = { gate.release(ticket) }
            await self.process(samples: pcm, s: s, recording: recording, sendEnter: false, keyUp: Date(),
                               pipeline: pipeline, keepRecording: true)
        }
    }

    /// Nach dem Einfügen beobachten, ob der Nutzer im Feld korrigiert; gelernt wird ins Glossar (Boosting + Schreibweise
    /// sofort). Mit Verlaufszeile wie früher der Daemon (`/autolearn`: Erkennung → Korrektur, nur vom Nutzer geänderte
    /// Wörter), sonst aus den Wortpaaren des Watchers.
    private func startAutoLearn(id: Int?, pasted: String, s: Session, appSwitched: Bool = false) {
        let appAtPaste = appSwitched ? NSWorkspace.shared.frontmostApplication?.bundleIdentifier : s.app
        let mode = s.mode.rawValue
        watcher.onCorrection = { [weak self] _, corrected, pairs in
            Task { @MainActor in
                guard let self, !self.settings.incognitoMode, !self.settings.isExcluded(appAtPaste) else { return }
                let learned: [LocalGlossaryStore.Learned]
                if let id, let row = DictationHistory.shared.row(id: id), let raw = row.raw {
                    learned = LocalGlossaryStore.shared.learnCorrection(raw: raw, polished: row.text ?? pasted, corrected: corrected,
                                                                         onlyUserChanges: true, mode: mode, app: appAtPaste)
                    DictationHistory.shared.setCorrected(id: id, corrected: corrected)
                } else {
                    learned = LocalGlossaryStore.shared.learn(pairs)
                }
                guard !learned.isEmpty else { return }
                self.reloadGlossaryCache()
                let label = learned.prefix(2).map { "\($0.heard) → \($0.canonical)" }.joined(separator: ", ")
                self.hud.model.onUndo = { [weak self] in
                    LocalGlossaryStore.shared.unlearn(learned)
                    self?.reloadGlossaryCache()
                    self?.hud.show(.info("Rückgängig gemacht"), hideAfter: 1.2)
                }
                self.hud.show(.learned("Gelernt: \(label)"), hideAfter: 5)
            }
        }
        let element = appSwitched ? ContextCapture.focusedElement() : (s.element ?? ContextCapture.focusedElement())
        let sessionID = s.id
        // erst nach dem Einfügen beobachten; der Watcher sucht den eingefügten Text selbst im Feld
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, Self.autoLearnSessionIsCurrent(scheduled: sessionID, current: self.sessionCounter) else { return }
            self.watcher.isSessionCurrent = { [weak self] id in self?.sessionCounter == id }
            self.watcher.start(element: element, pasted: pasted, valueBefore: nil, bundleID: appAtPaste, sessionID: sessionID)
        }
    }

    nonisolated static func autoLearnSessionIsCurrent(scheduled: Int, current: Int) -> Bool {
        scheduled == current
    }

    private func repasteLast() {
        if rescueBuffer.current() != nil { recoverDictation(); return }
        guard rescueBuffer.shortcut == .lastPublic else {
            hud.show(.info("Kein Diktat zum Einfügen"), hideAfter: 1.8)
            return
        }
        guard let text = lastPasted ?? store.last()?.text else { hud.show(.message("Noch kein Diktat"), hideAfter: 1.2); return }
        let wasActive = NSApp.isActive
        if wasActive { NSApp.hide(nil) }   // aus dem Hauptfenster: in die App davor einfügen, nie ins eigene Fenster
        Task {
            if wasActive { try? await Task.sleep(for: .milliseconds(250)) }
            let r = await delivery.paste(text, isPrivate: settings.incognitoMode)
            switch r {
            case .pasted: hud.show(.done(ms: 0), hideAfter: HUDController.successHold)
            case .clipboardOnly: hud.show(.clipboard, hideAfter: 1.2)
            case .sentUnconfirmed:
                // ⌘V gesendet, nur nicht per AX lesbar: still sichern, ruhige Erfolgs-Pille
                rescueBuffer.keep(text, isPrivate: settings.incognitoMode, reason: .notDelivered)
                rescueBuffer.didDeliver(isPrivate: settings.incognitoMode)
                hud.show(.done(ms: 0), hideAfter: HUDController.successHold)
            case .notDelivered, .clipboardChanged, .privateCopyRequired:
                guard let reason = r.rescueReason else { return }
                rescueBuffer.keep(text, isPrivate: settings.incognitoMode, reason: reason)
                showRescued(reason)
            }
        }
    }

    private var lastSTTAttempt = Date.distantPast

    /// Lädt die aktive lokale Erkennung (beim allerersten Start auf einem fremden Mac inklusive Download).
    /// Ist Cohere 2.0 Nano gewählt und lokal installiert, startet Cohere zuerst (sofort bereit, ohne Parakeet im RAM);
    /// Parakeet lädt dann erst bei Rückfall oder Wechsel auf Standard nach.
    private func loadLocalSTT(preferFallback: Bool = false) async {
        guard !state.sttLoading else { return }   // ein Lauf zur Zeit (der Download kann Minuten dauern)
        state.sttLoading = true
        lastSTTAttempt = Date()
        defer {
            state.sttLoading = false
            state.sttFirstPrepare = false
            state.modelDownloadProgress = nil
            lastSTTAttempt = Date()
        }
        // Cohere-First: frischer Erststart mit Metal 4 ab macOS 26, sonst CoreML;
        // bei Fehler fällt Tell nahtlos auf Parakeet zurück, sodass das Onboarding nie hängt.
        if settings.asrEngine == .cohereNano, !preferFallback {
            if !AppState.cohereUsableNow {
                let parakeetOnDisk = !LocalSTT.usableCandidates(SuperWisprHome.asrModelCandidates, target: LocalSTT.downloadTarget).isEmpty
                if !parakeetOnDisk {
                    let appState = state
                    do {
                        try await CohereSTT.downloadPreferredModel(onProgress: { value in
                            Task { @MainActor in
                                guard appState.sttLoading else { return }
                                appState.modelDownloadProgress = max(appState.modelDownloadProgress ?? 0, value)
                            }
                        })
                    } catch {
                        NSLog("Tell: Cohere-Erststart-Download fehlgeschlagen (%@), falle auf Parakeet zurück", error.localizedDescription)
                    }
                }
            }
            if AppState.cohereUsableNow {
                await applyASREngine()
                if state.cohereBackend != nil {
                    state.modelsInternal = SuperWisprHome.isInternal(CohereModelPaths.standard.models)
                    return
                }
            }
        }
        state.sttFirstPrepare = LocalSTT.needsFirstPrepare(stored: UserDefaults.standard.string(forKey: LocalSTT.preparedStampKey),
                                                           current: LocalSTT.currentPrepareStamp)
        let appState = state
        do {
            try await LocalSTT.shared.loadOrDownload(allowDownload: true, onProgress: { value in
                Task { @MainActor in
                    guard appState.sttLoading else { return }   // verspätete Meldung nach dem Ende
                    appState.modelDownloadProgress = max(appState.modelDownloadProgress ?? 0, value)
                }
            })
            NSLog("SuperWispr: LocalSTT geladen aus %@", await LocalSTT.shared.describe())
            state.parakeetReady = true
            state.sttReady = true
            UserDefaults.standard.set(LocalSTT.currentPrepareStamp, forKey: LocalSTT.preparedStampKey)
            state.modelsInternal = await LocalSTT.shared.modelDir.map(SuperWisprHome.isInternal)
            state.statusNote = nil
        } catch {
            state.sttReady = false
            state.statusNote = "Sprachmodell nicht geladen. Internetverbindung prüfen, neuer Versuch in einer Minute."
            NSLog("SuperWispr: LocalSTT fehlgeschlagen: %@", error.localizedDescription)
            state.modelsInternal = SuperWisprHome.isInternal(SuperWisprHome.asrModelDir)
        }
        await applyASREngine()
    }

    // MARK: Cohere Transcribe 2.0 Nano

    private var asrObservation: Any?
    private var preparationID = UUID()
    private var cohereDownload: Task<Void, Never>?
    private var pendingWhileLoading = PendingModelCatchup()
    private var catchupTask: Task<Void, Never>?

    /// Wahl geändert (Einstellungen oder `tell config set`): Cohere laden oder freigeben
    private func observeASREngine() {
        asrObservation = settings.$asrEngine.dropFirst().removeDuplicates().sink { [weak self] selection in
            if selection == .parakeet { self?.cohereDownload?.cancel() }
            Task { @MainActor in
                self?.state.lastDictationEngine = nil
                await self?.applyASREngine() // erst nach dem Speichern (didSet)
            }
        }
    }

    /// Cohere gewählt: laden, bei Erfolg Parakeet im Leerlauf freigeben. Auch wenn Parakeet fehlt, macht
    /// ein geladenes Cohere die App diktierbereit.
    private func applyASREngine() async {
        let id = UUID()
        preparationID = id
        let selection = settings.asrEngine
        if selection == .parakeet {
            state.cohereBackend = nil
            modelMaintenance?.cancel()
        }
        state.sttReady = state.activeASRName != nil
        await LocalSTT.shared.useSettings()
        guard preparationID == id, settings.asrEngine == selection else { return }
        await LocalSTT.shared.prepareEngine()
        guard preparationID == id, settings.asrEngine == selection else { return }
        await refreshASRStatus(writeStatus: true)
        guard preparationID == id, settings.asrEngine == selection else { return }
        if state.sttReady { schedulePendingCatchup(); clips.catchUpTranscripts() }
        if selection == .parakeet, !state.sttReady, !state.sttLoading {
            Task { @MainActor [weak self] in
                guard let self, self.preparationID == id else { return }
                await self.loadLocalSTT()
            }
        }
    }

    private var statusReadID = UUID()
    private var statusRequested = false

    private func refreshASRStatus(writeStatus: Bool = false) async {
        let read = UUID()
        statusReadID = read
        statusRequested = statusRequested || writeStatus
        let choice = settings.asrChoiceID
        let error = await CohereSTT.shared.lastError
        let now = await LocalSTT.shared.readiness()
        guard read == statusReadID, choice == settings.asrChoiceID else { return }
        let selected = settings.asrEngine == .cohereNano
        let backend = selected ? now.backend : nil
        let loadError = selected && backend == nil ? error : nil
        let wasReady = state.sttReady
        if statusRequested { state.cohereInstalled = AppState.cohereUsableNow }
        if state.cohereBackend != backend {
            state.cohereBackend = backend
            scheduleModelMaintenance()
        }
        if state.parakeetReady != now.parakeet { state.parakeetReady = now.parakeet }
        if state.cohereLoadError != loadError { state.cohereLoadError = loadError }
        // Absichtlich entladen bleibt nutzbar (auch Meetings und Clips).
        // Der externe Status meldet weiterhin nur tatsächlich geladene Modelle.
        let ready = state.activeASRName != nil || (selected && now.sleeping)
        if wasReady != ready { state.sttReady = ready }
        if ready, state.statusNote?.hasPrefix("Sprachmodell nicht geladen") == true { state.statusNote = nil }
        if statusRequested {
            statusRequested = false
            writeAppStatus()
        }
        if ready && !wasReady { schedulePendingCatchup() }
    }

    /// Holen wartende Diktate automatisch nach, sobald das Sprachmodell nach dem Start bereit ist.
    /// Nie ungefragt in ein inzwischen gewechseltes Fenster einfügen: Text landet im Verlauf + Rettungs-Puffer (1 Klick / ⌃⌥V).
    private func schedulePendingCatchup() {
        guard !pendingWhileLoading.isEmpty, catchupTask == nil, state.sttReady else { return }
        catchupTask = Task { [weak self] in
            await self?.drainPendingWhileLoading()
        }
    }

    private func drainPendingWhileLoading() async {
        defer { catchupTask = nil }
        guard state.sttReady, !settings.incognitoMode else { return }
        let items = pendingWhileLoading.takeEligible()
        guard !items.isEmpty else { return }
        let glossary = LocalGlossaryStore.shared.load()
        for item in items {
            guard !settings.incognitoMode, !settings.isExcluded(item.app) else { continue }
            guard let pcm = try? WavReader.read16kMono(item.url.path), !pcm.isEmpty else { continue }
            if SpeechGate.enabled, SpeechGate.pre(pcm) != nil {
                RecordingStore.markDone(item.url)
                continue
            }
            let floats = LocalSTT.floats(pcm)
            guard let output = try? await LocalSTT.shared.transcribe(samples: floats) else { continue }
            guard !settings.incognitoMode, !settings.isExcluded(item.app) else { continue }
            let raw = StreamCut.collapseRepetitionLoops(output.text).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else {
                RecordingStore.markDone(item.url)
                continue
            }
            let polished = LocalPostprocess.process(raw, terms: glossary.terms, aliases: glossary.aliases)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !polished.isEmpty else { continue }
            let entry = DictationStore.Entry(ts: Date().timeIntervalSince1970, raw: raw, text: polished, app: item.app,
                                             mode: item.mode, stt: STTRoute.neuralEngine.rawValue,
                                             recording: item.url.lastPathComponent, status: "rescued")
            let locked = DeviceHistory.protected(item.url) || state.deviceSync.deviceOnly
            (locked ? DeviceHistory.backup : store).append(entry)
            let history = locked ? DeviceHistory.history : DictationHistory.shared
            if let id = history.record(app: item.app, mode: item.mode, raw: raw, text: polished,
                                       sttMs: output.ms, polishMs: 0), !locked {
                WebhookService.shared.emitDictation(id: id)
            }
            RecordingStore.markDone(item.url)
            DictationDelivery(settings, deviceOnly: locked)
                .rescue(polished, isPrivate: false, reason: .modelWasLoading, queuedAt: item.queuedAt, in: rescueBuffer)
        }
        RecordingStore.prune()
        refreshRecordings()
    }

    /// Einstellungen › Sprache: bevorzugtes Cohere-Modell (Metal 4 ab macOS 26, sonst CoreML) laden und aktivieren
    private func downloadCohere(automatic: Bool = false) {
        guard cohereDownload == nil else { return }
        state.cohereDownloadProgress = 0
        state.cohereDownloadError = nil
        let appState = state
        let choice = settings.asrChoiceID
        cohereDownload = Task { [weak self] in
            do {
                try await CohereSTT.downloadPreferredModel(onProgress: { v in
                    Task { @MainActor in if appState.cohereDownloadProgress != nil { appState.cohereDownloadProgress = max(appState.cohereDownloadProgress ?? 0, v) } }
                })
                appState.cohereInstalled = AppState.cohereUsableNow
                appState.cohereDownloadProgress = nil
                self?.cohereDownload = nil
                guard let self, !Task.isCancelled, self.settings.asrChoiceID == choice else { return }
                if automatic && !CohereUpgrade.usesDefault(.standard, supported: CohereUpgrade.supported) { return }
                if self.settings.asrEngine == .cohereNano {
                    if automatic { await CohereSTT.shared.promoteMetalIfAvailable() }
                    guard self.settings.asrChoiceID == choice else { return }
                    await self.applyASREngine()
                } else if !automatic {
                    self.settings.asrEngine = .cohereNano // Beobachter lädt genau einmal
                }
            } catch {
                appState.cohereDownloadProgress = nil
                self?.cohereDownload = nil
                if !Task.isCancelled {
                    appState.cohereDownloadError = error.localizedDescription
                    NSLog("Tell: Cohere-Modell nicht geladen: %@", error.localizedDescription)
                }
            }
        }
    }

    // MARK: Glossar und Zustand

    /// Glossar-Begriffe für das Vokabel-Boosting (Cache der Datei, neu nach jeder Änderung)
    private var glossaryTerms: [String] = []

    /// Glossar-Cache für Boosting und Oberfläche neu aus der Datei. Wärmt die native Nachbearbeitung im Hintergrund vor
    /// (Regeln kompiliert, Begriffs-Index gebaut): auch das erste Diktat nach dem Start bleibt unter 1 ms statt ~5 ms.
    private func reloadGlossaryCache() {
        let g = LocalGlossaryStore.shared.load()
        glossaryTerms = g.terms
        if !state.previewLocalGlossary { state.localGlossary = g }
        let terms = g.terms, aliases = g.aliases
        Task.detached(priority: .utility) {
            _ = LocalPostprocess.process("Ähm, wir testen die Cloud Code Zahlen. Bitte. Bitte. Bitte. Bitte.", terms: terms,
                                         aliases: aliases, screenTerms: ["Tell"])
        }
    }

    private var boostObservation: Any?

    /// Vokabel-Boosting an, CTC-Modell fehlt: einmalig laden (Fortschritt im Zustand, Fehler still im Zustand)
    private func downloadCtcModelIfNeeded() {
        guard settings.vocabularyBoost, !LocalSTT.ctcModelAvailable() else { state.ctcModelAvailable = LocalSTT.ctcModelAvailable(); return }
        downloadCtcModel()
    }

    private func downloadCtcModel() {
        guard state.ctcDownloadProgress == nil else { return }   // läuft schon
        state.ctcDownloadProgress = 0
        state.ctcDownloadError = nil
        let appState = state
        Task {
            let ok = (try? await LocalSTT.shared.ensureCtcModel(onProgress: { v in
                Task { @MainActor in if appState.ctcDownloadProgress != nil { appState.ctcDownloadProgress = max(appState.ctcDownloadProgress ?? 0, v) } }
            })) ?? false
            state.ctcDownloadProgress = nil
            state.ctcModelAvailable = LocalSTT.ctcModelAvailable()
            state.ctcDownloadError = ok ? nil : (await LocalSTT.shared.ctcDownloadError ?? "Download fehlgeschlagen")
            state.ctcLoaded = await LocalSTT.shared.ctcLoaded
        }
    }

    private func retryLocalSTTIfDue() {
        if !state.sttReady, !recordingActive, Date().timeIntervalSince(lastSTTAttempt) > 60 { Task { await loadLocalSTT() } }
    }

    /// Zustand nachziehen: Neural Engine nicht geladen -> höchstens jede Minute neu versuchen
    private func refreshStatus() {
        lastStatusCheck = Date()
        Task { @MainActor [weak self] in
            await self?.refreshASRStatus()
            self?.retryLocalSTTIfDue()
        }
    }
}

/// Ergebnis des T3-Sendens / Composer-Öffnens aus dem Einfüge-Schritt der Pipeline
@MainActor
private final class T3SendBox {
    var result: T3Bridge.SendResult?
    var composer: T3Bridge.ComposerResult?
    var package: AppShotPackage?
    var words: [AppShotReferences.Word] = []
    var attached: Bool?
    var seen: Bool?
    /// D-011: Ergebnis der Zustellung an den letzten Coding-Agent (nil = aus oder nicht versucht)
    var agent: CodingAgentDelivery.Outcome?
}
