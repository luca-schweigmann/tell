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
            return self.recordingActive || self.capture.isRecording || self.queue.hasPending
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
        /// Beim Start privat (Inkognito oder ausgeschlossene App vorne): gilt bis zum Speichern, auch für App-Shots
        var privateStart = false
        var deviceOnly = false
        /// Beim Start war eine ausgeschlossene App vorne (Passwort-Manager): kein Bild, kein Bildschirm-/Feldtext
        var excludedStart = false
    }
    private var session: Session?
    private var sessionCounter = 0
    /// Laufende T3-/App-Shot-Aufnahme: offene Chats, gewähltes Ziel, Bildschirmfoto, Mausposition, Live-Stift
    private struct T3Run {
        var threads: [T3Thread]
        var index: Int
        var windowID: CGWindowID? = nil
        var windowBounds: CGRect? = nil
        var displayRect: CGRect? = nil
        var mouseCG: CGPoint? = nil
        var clipboardMode = false
        var shotArmed = false
        var permMissing = false
        var shotTask: Task<T3Bridge.ShotResult, Never>?
        /// gesetzt, wenn das Fensterfoto auf den ganzen Bildschirm zurückgefallen ist (andere Bezugsfläche)
        var shotFallback = ShotFallback()
        var drawing = AppShotDrawing()
        /// mit der Leertaste abgeschlossene Bilder; das aktuelle ist `shotTask` + Live-Zeichnung (zusammen höchstens 4)
        var completedFrames: [FrameCapture] = []
        /// Schwärzungen verworfener Bilder (S): ihr Text bleibt trotzdem verdeckt
        var carriedBlurRects: [CGRect] = []
        /// Text unter jeder Schwärzung, direkt beim Ziehen gelesen (später kann dort schon etwas anderes stehen)
        var blurReads: [(rect: CGRect, task: Task<[String], Never>)] = []
        var frameCaptureInFlight = false
        var targetPID: pid_t? = nil
        /// App-Shot aus einer ausgeschlossenen App gestartet: weder Bildschirmfoto noch Accessibility-Lesen
        var excluded = false
        /// Zeitpunkt, wann per ⌘-Tipp in den Scroll-/Klick-Modus gewechselt wurde (nil = Zeichen-Modus)
        var scrollModeEnteredAt: Date? = nil
        var target: T3Thread { threads[index] }

        /// Alle Bilder in Aufnahmereihenfolge, auch das aktuelle (ohne Foto: `shotTask` nil, Zeichnung zählt trotzdem)
        var allDrawings: [AppShotDrawing] { completedFrames.map(\.drawing) + [drawing] }
        var allBlurRects: [CGRect] { carriedBlurRects + allDrawings.flatMap(\.blurRects) }
        var allShotTasks: [Task<T3Bridge.ShotResult, Never>] {
            completedFrames.map(\.shotTask) + (shotTask.map { [$0] } ?? [])
        }
        var capturedFrames: [FrameCapture] {
            completedFrames + (shotTask.map {
                [FrameCapture(shotTask: $0, bounds: windowBounds ?? displayRect, fallbackBounds: displayRect,
                              fallback: shotFallback, drawing: drawing, mouseCG: mouseCG)]
            } ?? [])
        }
    }
    private struct FrameCapture {
        var shotTask: Task<T3Bridge.ShotResult, Never>
        var bounds: CGRect?
        var fallbackBounds: CGRect?
        var fallback: ShotFallback
        var drawing: AppShotDrawing
        var mouseCG: CGPoint?
    }
    private var t3Run: T3Run?
    private let drawOverlay = AppShotDrawOverlay()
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
                         closeWindows: #selector(closeWindowsAction(_:)))
        setupStatusItem()
        DockPresence.shared.dictating = { [weak self] in self.map { $0.recordingActive || $0.queue.hasPending } ?? false }
        _ = ScreenCaptureAccess.grantedAtLaunch   // vor jedem Klick festhalten
        state.updater = updater   // vor jedem Fenster; ohne Update-Feed bleibt er untätig
        settings.recordFirstUseIfNeeded()   // D-013: lokal, nur der Zeitpunkt des ersten Starts
        WebhookService.shared.resumeIfNeeded()   // offene Wiederholungen nach dem Neustart; ohne webhooks.json nur ein Dateitest
        state.onOpenMain = { [weak self] in self?.openMainWindow() }
        state.onOpenSettings = { [weak self] in self?.openSettingsWindow() }
        state.onMicTest = { [weak self] in self?.toggleMicTest() }
        state.firstSentence.startMeter = { [weak self] in
            guard let self, !self.recordingActive, !self.capture.isRecording, self.micTestTask == nil,
                  AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return nil }
            self.startMicTest(seconds: 120)
            guard self.micTestTask != nil, let id = self.capture.recordingGeneration else { return nil }
            return (self.capture, id)
        }
        state.firstSentence.stopMeter = { [weak self] id in
            guard let self, self.micTestTask != nil, !self.recordingActive, self.capture.recordingGeneration == id else { return }
            self.endMicTest(warm: false)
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
        hud.model.onT3Camera = { [weak self] in self?.toggleT3Screenshot() }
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
        let rescued = RecordingStore.recoverOrphans() + RecordingStore.recoverOrphans(in: DeviceHistory.directory)
        RecordingStore.prune()
        refreshRecordings()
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

        monitor.config = settings.triggers
        monitor.onAction = { [weak self] in self?.handle($0) }
        drawOverlay.onBlurCommitted = { [weak self] rect in self?.readBlurredText(rect) }
        state.onRecordTrigger = { [weak self] cb in
            guard let cb else { self?.monitor.recordNext(nil); return }
            nonisolated(unsafe) let deliver = cb
            self?.monitor.recordNext { t in
                DispatchQueue.main.async { MainActor.assumeIsolated { deliver(t) } }
            }
        }
        startHotkeyIfPossible()
        // Berechtigungen: nur pollen, solange etwas fehlt; sonst bei Ereignissen prüfen (App-Wechsel, Aufwachen, Tap aus)
        monitor.onTapDisabled = { [weak self] in self?.tickPermissions() }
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
        if !rescued.isEmpty {
            hud.show(.info("Aufnahme von vorhin gesichert, im Menü umwandeln"), hideAfter: 5)
        }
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

    /// ⌘Q mit laufendem oder ungesichertem Meeting: Beenden aufschieben, bis Erkennung und RAM-Puffer abgeschlossen und
    /// der Stand gesichert ist (begrenzt durch `terminationLimit`). Scheitert das Sichern, bleibt Tell offen.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Auch bei einem Aufnahmestart zwischen Installationsfreigabe und Beenden schützen. Abmelden, Neustart und
        // Ausschalten nennen einen Grund, „Beenden“ oben kommt vom Nutzer: beides gilt immer.
        let reason = NSAppleEventManager.shared().currentAppleEvent?.attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason))
        if reason == nil, !quitAsked, state.updater?.blocksTermination == true { return .terminateCancel }
        let meetings = state.meetings
        guard !terminating else { return .terminateCancel }
        guard meetings.hasTerminationWork else { return .terminateNow }
        terminating = true
        Task { @MainActor in
            let ok = await meetings.prepareForTermination()
            self.terminating = false
            if !ok { meetings.onOpenWindow() }
            NSApp.reply(toApplicationShouldTerminate: ok)
        }
        return .terminateLater
    }

    /// ⌘Q wartet gerade auf das Sichern des Meetings
    private var terminating = false
    private var quitAsked = false

    func applicationWillTerminate(_ notification: Notification) {
        if micTestTask != nil { stopMicTest() }
        if recordingActive { _ = capture.cancel(); spool?.finalize() }   // Aufnahme bleibt gesichert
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
        let sys = item(state.inputAvoidedBluetooth.map { _ in "Systemstandard: \(state.micText)" } ?? "Systemstandard",
                       #selector(menuPickMic(_:)))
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
            let missing = NSMenuItem(title: "\(settings.inputDeviceName.isEmpty ? "Gewähltes Mikrofon" : settings.inputDeviceName) – nicht angeschlossen",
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

        let recItem = NSMenuItem(title: "Aufnahmen retten", action: nil, keyEquivalent: "")
        let recs = NSMenu(title: "Aufnahmen retten")
        recs.autoenablesItems = false
        let again = item("Letzte Aufnahme erneut umwandeln", #selector(menuRetranscribe(_:)))
        again.isEnabled = !state.recordings.isEmpty
        recs.addItem(again)
        for section in RecordingsMenu.sections(state.recordings) {
            recs.addItem(.separator())
            let header = NSMenuItem(title: section.title, action: nil, keyEquivalent: "")
            header.isEnabled = false
            recs.addItem(header)
            for r in section.items {
                let m = item(RecordingsMenu.title(r), #selector(menuRetranscribe(_:)))
                m.representedObject = r.url
                recs.addItem(m)
            }
        }
        recItem.submenu = recs
        menu.addItem(recItem)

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
        let quit = item("Beenden", #selector(menuQuit(_:)), key: "q")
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
        openMainWindow()
        state.search.present()
    }

    /// Meetings: echte Erkennung (Neural Engine, lokal), Recovery nach Absturz, Audio-Fristen, Call-Hinweis.
    private func setupMeetings() {
        let m = state.meetings
        m.transcribe = { pcm in
            let o = try await LocalSTT.shared.transcribe(samples: LocalSTT.floats(pcm))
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
        capture.onLevel = { level in Task { @MainActor in meter.push(level) } }
        do { try capture.begin(spool: nil, usePreRoll: false) } catch {
            state.statusNote = "Mikrofon nicht verfügbar: \(error.localizedDescription)"; return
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
            endMicTest(warm: true)
        }
    }

    private func endMicTest(warm: Bool) {
        micTestTask?.cancel()
        micTestTask = nil
        state.micMeter.testing = false
        state.micMeter.level = 0
        guard !recordingActive else { return }   // ein Diktat hat übernommen: nichts anfassen
        _ = capture.cancel()
        capture.onLevel = nil
        if warm { afterCapture() } else { stopEngineIfIdle() }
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

    /// Aktiver Tap (Auslöser verschlucken) braucht Bedienungshilfen; sonst nur Mitlesen (Eingabeüberwachung).
    private func startHotkeyIfPossible() {
        let wantActive = AXIsProcessTrusted()
        if monitor.mode != (wantActive ? .active : .listenOnly) {
            if !monitor.start(active: wantActive), wantActive { _ = monitor.start(active: false) }
        }
        state.hotkeyActive = monitor.isRunning
        state.tapActive = monitor.mode == .active
        state.accessibility = Paster.accessibilityTrusted
    }

    private func tickPermissions() {
        let wantActive = AXIsProcessTrusted()
        if !monitor.isRunning || (wantActive && monitor.mode != .active) || (!wantActive && monitor.mode == .active) {
            if !recordingActive { startHotkeyIfPossible() }
        }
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
        recordingActive || capture.isRecording || queue.hasPending || micTestTask != nil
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
        case .t3ToggleScreenshot: toggleT3Screenshot()
        case .t3UndoDraw: drawOverlay.undo()
        case .t3RedoDraw: drawOverlay.redo()
        case .t3ClearDraw: drawOverlay.clear()
        case .t3CaptureFrame: captureT3Frame()
        case .t3ToggleBlur: toggleT3Blur()
        case .t3ToggleDrawPause: toggleT3DrawPause()
        case .t3CommandTap: handleT3CommandTap()
        case .toggleVideo: toggleVideo()
        case .lock:
            if let s = session, !s.t3 { hud.show(.recording(mode: s.mode, locked: true)) }
        case .stop(let send): finishRecording(sendEnter: send, tapUptime: monitor.lastActionUptime)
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

    /// App-Shot: Bildschirmfoto und Accessibility-Lesen nie in ausgeschlossenen Apps (beim Start oder jetzt vorne)
    private func appShotBlocked(_ run: T3Run?) -> Bool {
        (run?.excluded ?? false) || settings.isExcluded(NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
    }

    private func beginRecording(t3: Bool = false) {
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
        capture.onLevel = { level in Task { @MainActor in hudRef.push(level: level) } }
        capture.onPeak = { [weak self] peak in
            let t = CACurrentMediaTime()
            Task { @MainActor in self?.audioFrame(peak: peak, at: t) }
        }
        capture.onColdStart = { ms in LatencyLog.coldStart(ms: ms) }
        capture.onUnevenBlocks = { LatencyLog.unevenBlocks($0) }
        // Inkognito / Passwort-Manager vorne: Audio nie auf die Platte (nur im Speicher)
        let excludedStart = settings.isExcluded(frontApp)
        let privateStart = settings.incognitoMode || excludedStart
        // Ein normales Diktat startet nie ohne Sicherung auf der SSD (AGENTS.md: kein Diktat geht verloren): lieber
        // sichtbar nicht starten als still nur im Speicher aufnehmen
        var sp: RecordingSpool?
        if !privateStart {
            guard RecordingLimits.freeBytes() >= RecordingLimits.minFreeBytes else {
                refuseStart("Zu wenig Speicherplatz: Aufnahme nicht gestartet", log: "Platte fast voll, Aufnahme nicht gestartet")
                return
            }
            guard let made = RecordingStore.newSpool(in: state.deviceSync.deviceOnly ? DeviceHistory.directory : RecordingStore.dir) else {
                refuseStart("Aufnahme konnte nicht gesichert werden", log: "Spool nicht anlegbar, Aufnahme nicht gestartet")
                return
            }
            sp = made
        }
        do { try capture.begin(spool: sp, keyDown: keyDown, usePreRoll: preRollActive) } catch {
            sp?.discard()
            hud.show(.message("Mikrofon nicht verfügbar"), hideAfter: 2)
            session = nil
            monitor.forceIdle()
            return
        }
        spool = sp
        // 1) Pille sofort (Mikro läuft schon, die ersten Silben gehen nie verloren); Kontext kommt gleich nach
        let front = FrontApp.current()
        sessionCounter += 1
        let id = sessionCounter
        if !t3 { permissions.beginTestField(id) }
        var base = DictationContext(bundleID: front?.bundleID ?? frontApp, appName: front?.name)
        if ContextCapture.isSecureInputRelevantNow(pid: front?.pid, bundleID: front?.bundleID) { base.secure = true }
        var s = makeSession(ctx: base, element: nil, t3: t3)
        s.id = id
        s.followsPending = queue.hasPending
        s.captureGeneration = capture.recordingGeneration
        s.privateStart = privateStart
        s.deviceOnly = state.deviceSync.deviceOnly
        // auch die Bundle-ID aus `FrontApp` zählt (kann von `NSWorkspace` abweichen)
        s.excludedStart = excludedStart || settings.isExcluded(front?.bundleID)
        let appShotBlocked = s.excludedStart
        recordingActive = true
        if settings.arrowShot { ArrowShot.shared.cancel() }   // legt das Panel schon jetzt an, nicht erst beim Loslassen
        TellSounds.shared.play(.recordStart, settings: settings)
        startWatchdog()
        hud.resetLevels()
        hud.model.badge = badge(for: s)
        let mouseCG = t3 ? ContextCapture.currentMouseCGPoint() : nil
        let displayRect = t3 ? T3Bridge.activeDisplayRect() : nil
        let winInfo = (t3 && !appShotBlocked && settings.t3ShotScope == .window && !T3Bridge.isT3App(front?.bundleID))
            ? ContextCapture.frontWindowInfo(pid: front?.pid) : nil
        if t3 {
            let last = UserDefaults.standard.string(forKey: T3Bridge.lastThreadKey)
            t3Run = T3Run(threads: threads, index: T3Bridge.initialIndex(threads, lastID: last),
                          windowID: winInfo?.id, windowBounds: winInfo?.bounds, displayRect: displayRect,
                          mouseCG: mouseCG, clipboardMode: t3Delivery == .clipboard, targetPID: front?.pid,
                          excluded: appShotBlocked)
            hud.model.t3Hint = nil
            // ausgeschlossene App vorne (Passwort-Manager): nie ein Bildschirmfoto
            let wantShot = settings.t3ScreenshotDefault && !base.secure && !appShotBlocked && CGPreflightScreenCaptureAccess()
            if settings.t3DrawEnabled, !base.secure {
                // Erst unsichtbar anlegen, wenn direkt Foto 1 geknipst wird – nach ~80 ms poppt der rote Rahmen auf
                drawOverlay.begin(frameBounds: winInfo?.bounds ?? displayRect, initiallyHidden: wantShot)
                // Die ersten drei App-Shots mit Stift: Tasten-Legende unter der Pille, danach nie wieder
                hud.model.appShotLegend = settings.consumeAppShotHint()
            } else {
                hud.model.appShotLegend = false
            }
            if settings.t3ScreenshotDefault, !base.secure, !appShotBlocked { armT3Screenshot() }
            showT3Recording()
        } else {
            t3Run = nil
            hud.model.appShotLegend = false
            hud.show(.recording(mode: s.mode, locked: false))
        }
        startLimitWatch(spooling: sp != nil)
        updateIcon()
        // 2) Kontext abseits des Main-Threads (Electron/Chrome brauchen 20–80 ms), Passwortfeld/Secure Input immer prüfen
        // ausgeschlossene Apps (Passwort-Manager): kein Bildschirm-/Feldtext, nur Passwortfeld-Prüfung
        let deep = settings.contextEnabled && Paster.accessibilityTrusted && !s.excludedStart
        // App-Shot-Tiefenkontext (Maus-Ziel, AX-Baum, Aside) nur außerhalb ausgeschlossener Apps
        let appShotDeep = t3 && settings.t3RichContext && !s.excludedStart
        let mouseRefBounds = winInfo?.bounds ?? displayRect
        let task = Task.detached(priority: .userInitiated) { () -> (DictationContext, AXRef?) in
            var (ctx, ref) = deep ? ContextCapture.captureWithElement(app: front, appShot: appShotDeep) : (base, nil)
            if ctx.bundleID == nil { ctx.bundleID = base.bundleID }
            if !deep {
                ctx.secure = ContextCapture.secureNow(pid: front?.pid, bundleID: front?.bundleID)
            } else if !ctx.secure, ContextCapture.secureNow(pid: front?.pid, bundleID: front?.bundleID) {
                ctx = DictationContext(bundleID: ctx.bundleID); ctx.secure = true; ref = nil
            }
            if appShotDeep, !ctx.secure, let mouseCG {
                ctx.mouseTarget = ContextCapture.captureMouseTarget(cgPoint: mouseCG, referenceBounds: mouseRefBounds, pid: front?.pid)
            }
            if appShotDeep, !ctx.secure {
                // Tiefenkontext läuft neben der Aside-Diagnose, damit sich die Wartezeiten nicht addieren
                let seen = ctx
                async let deepSnapshot: DeepAppSnapshot? = Task.detached(priority: .userInitiated) {
                    DeepAppContext.capture(app: front, ctx: seen, axApp: front.map { AXUIElementCreateApplication($0.pid) })
                }.value
                if AsideBridge.isAsideBundle(ctx.bundleID) {
                    ctx.adopt(aside: AsideBridge.captureActiveTab(timeout: 1.5))
                }
                ctx.deepContext = await deepSnapshot
            }
            return (ctx, ref)
        }
        s.ctxTask = task
        // 3) lange Diktate: ab 8 s Stücke an Sprechpausen schon während des Sprechens erkennen
        if StreamingASR.enabled, let gen = capture.recordingGeneration {
            let cap = capture
            let stream = StreamingASR(read: { cap.snapshotSamples(from: $0, generation: gen) },
                                      ready: { await LocalSTT.shared.streamingReady },
                                      transcribe: { [timings = s.timings] pcm in
                                          try await LocalSTT.$streamTimings.withValue(timings) {
                                              try await LocalSTT.shared.pieces(samples: pcm)
                                          }
                                      })
            stream.enabled = s.boostTerms.isEmpty
            stream.start()
            s.stream = stream
        }
        // 4) Vor-Erkennung am Sprechende: bei Parakeet ab 250 ms Stille, bei Cohere Metal 4 engeres Stille-Fenster
        if SpeculativeASR.enabled, !t3, let gen = capture.recordingGeneration {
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
        Task { [weak self] in
            let r = await task.value
            guard let self, let cur = self.session, cur.id == id, !cur.ctxApplied else { return }
            let next = self.applyContext(r, to: cur)
            self.session = next
            self.hud.model.badge = self.badge(for: next)
        }
    }

    /// Gelesenen Kontext in die Sitzung übernehmen und Vorarbeit anstoßen (Boost-Sitzung).
    private func applyContext(_ r: (DictationContext, AXRef?), to s: Session) -> Session {
        var n = makeSession(ctx: r.0, element: r.1?.element, t3: s.t3)
        n.timings = s.timings
        n.followsPending = s.followsPending
        n.id = s.id; n.ctxTask = s.ctxTask; n.stream = s.stream; n.speculation = s.speculation; n.ctxApplied = true
        n.captureGeneration = s.captureGeneration; n.privateStart = s.privateStart; n.deviceOnly = s.deviceOnly; n.excludedStart = s.excludedStart
        // Passwortfeld beim Start bleibt Passwortfeld, auch wenn der spätere Kontext-Lesevorgang es nicht mehr sieht
        if s.ctx.secure { n.ctx.secure = true }
        n.speculation?.boostTerms = n.boostTerms   // Parakeet braucht beim Loslassen dieselben Begriffe
        // Anweisung zum Umschreiben oder Vokabel-Boosting (braucht das ganze Audio): in einem Stück erkennen
        n.stream?.enabled = !n.rewrite && n.boostTerms.isEmpty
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
            if !capture.isRunning { try? capture.startEngine() }
        case .warm where micOK && preRollActive && Date() < warmUntil:
            if !capture.isRunning { try? capture.startEngine() }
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
        if t3Run != nil { _ = drawOverlay.finish() }   // nie den Stift einer laufenden Video-Aufnahme beenden
        t3Run?.allShotTasks.forEach(discardT3Shot)   // abgebrochen: nie ein Bildschirmfoto liegen lassen
        t3Run = nil
        hud.model.t3Hint = nil
        session?.stream?.stop()
        session?.speculation?.cancel()
        let samples = capture.cancel()
        stopLimitWatch()
        stopWatchdog()
        let sp = spool
        spool = nil; session = nil
        recordingActive = false
        updateIcon()
        hud.hide()
        afterCapture()
        // Abgebrochene Aufnahmen über 3 s bleiben gesichert
        if Double(samples.count) / 16_000 > RecordingStore.keepAbortedAbove { sp?.finalize(); refreshRecordings() } else { sp?.discard() }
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
        let timings = s.timings
        let finalizing = sp.map { spool in
            Task.detached(priority: .userInitiated) {
                _ = await stop.value
                let start = DictationTimings.now
                defer { timings.finish(.wav_ms, since: start) }
                return spool.finish()
            }
        }
        // Unabhängig von AX, Vor-Erkennung und älteren Aufträgen sofort schützen.
        let protectedRecording = Task { [deviceOnly = s.deviceOnly || state.deviceSync.deviceOnly] in
            _ = await finalizing?.value
            return protectRecordingIfNeeded(sp?.partURL.deletingPathExtension(), deviceOnly: deviceOnly || state.deviceSync.deviceOnly)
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
        let drawn = drawOverlay.finish()   // Overlay sofort weg, damit AX-Hit-Test das echte UI darunter trifft
        var run = s.t3 ? t3Run : nil
        run?.drawing = drawn
        // Wenn Luca per ⌘ ein Foto gesichert hat, dann > 0,6 s gescrollt/geklickt hat und direkt beendet:
        // aktuellen Stand automatisch noch als Nachher-Foto mitschießen (solange Platz bis maxFrames ist).
        if var r = run, r.shotTask == nil, !r.completedFrames.isEmpty, r.completedFrames.count < AppShotPipeline.maxFrames,
           let entered = r.scrollModeEnteredAt, Date().timeIntervalSince(entered) >= 0.6,
           !s.ctx.secure, !ContextCapture.secureNow(), !appShotBlocked(r), CGPreflightScreenCaptureAccess() {
            let frontNow = FrontApp.current()
            let rectNow = T3Bridge.activeDisplayRect()
            let winNow = settings.t3ShotScope == .window && !T3Bridge.isT3App(frontNow?.bundleID)
                ? ContextCapture.frontWindowInfo(pid: frontNow?.pid) : nil
            let fb = ShotFallback()
            let finalTask = Task.detached(priority: .userInitiated) {
                await T3Bridge.capture(rect: rectNow, windowID: winNow?.id, onWindowFallback: { fb.mark() })
            }
            r.windowID = winNow?.id
            r.windowBounds = winNow?.bounds
            r.displayRect = rectNow
            r.shotFallback = fb
            r.shotTask = finalTask
            r.shotArmed = true
            r.drawing = AppShotDrawing()
            run = r
        }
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
        queue.enqueue { [self] in
            let (samples, tailMs) = await stop.value
            afterCapture()
            // sehr kurzer Druck: Kontext (Auswahl, Passwortfeld) abwarten (meist längst da); bei Timeout secure prüfen
            if !s.ctxApplied, let t = s.ctxTask {
                // App-Shot aus Aside: die Diagnose (Frist 1,5 s) darf auch nach einem kurzen Tipp noch fertig werden;
                // sonst braucht der Tiefenkontext eines App-Shots etwas mehr als ein normales Diktat
                let waitMs: Double = s.t3 ? (AsideBridge.isAsideBundle(s.app) ? 1600 : 900) : 400
                if case .done(let r) = await LocalSTT.withBudget(ms: waitMs, { await t.value }) {
                    s = applyContext(r, to: s)
                    if s.id == sessionCounter { hud.model.badge = badge(for: s) }
                } else if ContextCapture.secureNow() {
                    s.ctx.secure = true
                }
            }
            // Stroke-/Pin-aware AX-Kontext: nach dem Ausblenden des Overlays echte UI-Elemente unter den Markierungen lesen
            if let run, !s.ctx.secure, !appShotBlocked(run), settings.t3RichContext {
                let targets = AppShotDrawing.markedSampleTargets(run.allDrawings)
                if !targets.isEmpty {
                    let refBounds = run.windowBounds ?? run.displayRect
                    let targetPID = run.targetPID
                    s.ctx.markedTargets = await Task.detached(priority: .userInitiated) {
                        ContextCapture.captureMarkedTargets(targets, referenceBounds: refBounds, pid: targetPID)
                    }.value
                }
            }
            // Instant-Blur auch für Text: was unter einer Schwärzung steht, fliegt aus allem, was mitgeschickt wird.
            // Zuletzt, damit auch die gerade gelesenen Markierungs-Ziele erfasst sind.
            if let run, !s.ctx.secure, !run.excluded {
                let rects = run.allBlurRects
                if !rects.isEmpty {
                    var secrets: [String] = []
                    for read in run.blurReads where rects.contains(read.rect) { secrets += await read.task.value }
                    // frisch gelesen wird nur, wenn vorne keine ausgeschlossene App steht
                    if !appShotBlocked(run) { secrets += await Task.detached(priority: .userInitiated) { ContextCapture.captureTextsInRects(rects) }.value }
                    ContextCapture.redactBlurred(&s.ctx, secrets: secrets)
                }
            }
            guard samples.count > 16_000 / 10 else {   // < 100 ms Audio
                s.speculation?.cancel()
                if let recordingURL = await protectedRecording.value { try? FileManager.default.removeItem(at: recordingURL) }
                run?.allShotTasks.forEach(discardT3Shot)
                if s.id == sessionCounter { hud.hide(); if settings.arrowShot { ArrowShot.shared.cancel() } }
                refreshRecordings(); return nil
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
            // Nur Erkennung auf dem vollständigen PCM darf den WAV-Abschluss überholen.
            // Bei parallelen Diktaten bleibt auch der reguläre Modelllauf seriell.
            return {
                var pipeline = await self.makePipeline()
                if hit == nil, streamed == nil, finalizing != nil {
                    pipeline.preRecognize(audio, terms: final.boostTerms, clock: clock)
                }
                let protectedURL = await protectedRecording.value
                if let finalizing { pipeline.recordingIntact = DictationPipeline.spoolIntact(finalizing) }
                if let run {
                    await self.processT3(samples: samples, s: final, run: run, recording: protectedURL,
                                         streamed: streamed, pipeline: pipeline, clock: clock, tailMs: tailMs)
                } else {
                    await self.process(samples: streamed == nil ? audio : samples, s: final, recording: protectedURL, sendEnter: sendEnter,
                                       keyUp: keyUp, note: note,
                                       streamed: streamed, clock: clock, spec: spec, tailMs: tailMs, pipeline: pipeline,
                                       appAtKeyUp: appAtKeyUp, returnTarget: returnTarget)
                }
            }
        }
    }

    /// Diktate werden in Aufnahme-Reihenfolge fertig: ein späteres kurzes wartet, bis das frühere lange eingefügt ist.
    private let queue = SerialQueue()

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
            guard let self, !self.recordingActive else { return false }
            return id == 0 || self.sessionCounter == id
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
        let recording = protectRecordingIfNeeded(recording, deviceOnly: s.deviceOnly)
        let req = DictationRequest(mode: s.mode, app: s.app, ctx: s.ctx, terms: s.terms, rawMode: s.rawMode,
                                   rewrite: s.rewrite, boostTerms: s.boostTerms, sendEnter: sendEnter, recording: recording,
                                   expressiveVoice: settings.expressiveVoice && !ModeTable.isTerminal(s.app),
                                   incognito: privateAtStart(s), clock: clock, timings: s.timings, appAtKeyUp: appAtKeyUp,
                                   keepRecording: keepRecording)
        var pipeline = pipeline
        if s.deviceOnly {
            pipeline.history = DeviceHistory.history
            pipeline.store = DeviceHistory.backup
            pipeline.saveSnippet = nil
            DictationDelivery(settings, deviceOnly: true).wire(&pipeline, rescues: rescueBuffer)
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
        lastANEUse = Date()
        Task { [weak self] in await self?.refreshASRStatus() }
        present(out, req: req, s: s, keyUp: keyUp, audioSeconds: seconds, streamed: streamed, clock: clock, spec: spec, tailMs: tailMs)
        refreshRecordings()
    }

    /// Einstellungen von jetzt, nie zwischengespeichert: Ein Schalter wirkt ab dem nächsten Einfügen.
    private var delivery: DictationDelivery { DictationDelivery(settings, deviceOnly: state.deviceSync.deviceOnly) }

    /// Echte Abhängigkeiten der Pipeline: Neural Engine (falls geladen), Einfügen per Cmd-V, Textspeicher, Verlauf.
    private func makePipeline() async -> DictationPipeline {
        let ready = await LocalSTT.shared.isReady
        let delivery = delivery
        let local: DictationPipeline.LocalTranscribe = { pcm, terms in
            try await LocalSTT.shared.transcribe(samples: LocalSTT.floats(pcm), boostTerms: terms,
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
        // (warm 543–629 ms), statt bisher 2,5 s.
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
        let current = !recordingActive && (s.id == 0 || sessionCounter == s.id)
        if current, settings.arrowShot {
            if case .pasted(.pasted) = out.kind { ArrowShot.shared.land() } else { ArrowShot.shared.cancel() }
        }
        // bis eingefügt (nicht bis die Erfolgsanzeige steht), ab echtem Loslassen
        let ms = clock.map { $0.ms(.inserted) ?? $0.elapsedMs } ?? Int((Date().timeIntervalSince(keyUp) * 1000).rounded())
        // Private Rettung bleibt ausschließlich im zeitlich begrenzten Puffer, nie in lastPasted.
        if !out.text.isEmpty, out.kind != .rewriteUnavailable, out.privacy == nil { lastPasted = out.text }
        if case .pasted = out.kind {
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
            if current { showRescued(reason) }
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
        if case .sttFailed = out.kind, !state.sttReady, out.privacy == nil, out.recordingKept, let rec = req.recording {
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
            hud.show(out.sent ? .sent(ms: ms) : .done(ms: ms), hideAfter: out.sent ? 0.75 : 1.05)   // 1,05 s: Treffer-Animation läuft aus
        }
        // D-007: nach dem Voice-Edit bleibt der neue Text markiert, damit „noch kürzer“ direkt weiterarbeitet
        if current, req.rewrite, out.kind == .pasted(.pasted), !out.sent, !out.text.isEmpty {
            let text = out.text, app = out.insertedApp ?? req.app
            let generation = sessionCounter
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(80))
                guard self?.sessionCounter == generation else { return }
                TextReplacer.selectJustInserted(text, app: app)
            }
        }
        // Webhooks: nur gespeicherte, nicht private Diktate; ohne `webhooks.json` ist das ein Dateitest (WebhookService)
        if !s.deviceOnly, out.privacy == nil, let id = out.id { WebhookService.shared.emitDictation(id: id) }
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
        capture.onPeak = nil
        lastMicFault = watchdog.sawFault || watchdog.state.isFault
        hud.setAudio(.live)
    }

    // MARK: Diktat-Rettung, Wörtlich, Original

    /// Vorheriger Stand eines per Stimme überschriebenen Snippets (für `Rückgängig`)
    private var snippetUndo: Snippet?

    private func showRescued(_ reason: RescueReason) {
        guard let item = rescueBuffer.current(), item.reason == reason, !recordingActive else { return }
        hud.show(.rescued(reason, id: item.id, privateUntil: item.privateUntil), hideAfter: 8)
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

    private func insertRescued(_ item: RescueBuffer.Item) {
        guard !rescueInProgress else { return }
        if ContextCapture.secureNow() { hud.show(.message("Passwortfeld, nicht eingefügt"), hideAfter: 2); return }
        rescueInProgress = true
        let wasActive = NSApp.isActive
        if wasActive { NSApp.hide(nil) }
        Task {
            defer { rescueInProgress = false }
            if wasActive { try? await Task.sleep(for: .milliseconds(250)) }
            guard rescueBuffer.current()?.id == item.id, !ContextCapture.secureNow() else { return }
            let r = await delivery.paste(item.text, isPrivate: item.isPrivate)
            guard rescueBuffer.current()?.id == item.id else { return }
            switch r {
            case .pasted:
                _ = rescueBuffer.take()
                if !item.isPrivate { lastPasted = item.text }
                hud.show(.done(ms: 0), hideAfter: 1.05)
            case .notDelivered, .clipboardChanged, .privateCopyRequired:
                guard let reason = r.rescueReason else { return }
                rescueBuffer.updateReason(id: item.id, to: reason)
                showRescued(reason)
            case .clipboardOnly:
                _ = rescueBuffer.take()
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

    /// 1-Klick-Rücknahme: den eben eingefügten Text exakt ersetzen (nur, wenn er noch unverändert am Cursor steht).
    private func revert(_ out: DictationOutcome, to replacement: String, done: String) {
        hud.model.onAction = nil
        let isPrivate = out.privacy != nil
        let delivery = delivery
        var quiet = delivery
        quiet.keepInClipboard = false   // eingefügt wird oft nur das fehlende Ende
        Task { [quiet] in
            let ok = await TextReplacer.replaceJustInserted(out.text, with: replacement, app: out.insertedApp) { text in
                await quiet.paste(text, isPrivate: isPrivate, verify: false)
            }
            if ok, !isPrivate { lastPasted = replacement }
            hud.show(ok ? .info(done) : .message("Text wurde geändert, nichts ersetzt"), hideAfter: ok ? 1.2 : 2.5)
            guard ok, !isPrivate else { return }
            // Electron liest ⌘V verzögert: erst danach liegt der ganze Text wie eingestellt in der Zwischenablage
            try? await Task.sleep(for: .milliseconds(Paster.restoreDelay(setting: settings.restoreDelayMs, app: FrontApp.current()) + 50))
            delivery.keep(replacement)
        }
    }

    // MARK: Direkt an T3

    private func showT3Recording() {
        guard let run = t3Run else { return }
        let saved = run.completedFrames.count
        let activeNum = saved + 1
        let label: String
        // T13: Modus als Glyphe (Präfix), Bilder als Wort, kein Emoji, keine Punktkette; ⌘ erklärt die Legende
        let shots = AppShotChipMode.shots(saved + (run.shotTask != nil ? 1 : 0))
        if run.clipboardMode {
            if drawOverlay.isActive && drawOverlay.drawPaused {
                label = AppShotChipMode.label(.free, saved > 0 ? "Frei bedienen, \(AppShotChipMode.shots(saved))" : "Frei bedienen")
            } else if drawOverlay.isActive {
                label = AppShotChipMode.label(.draw, "Bild \(activeNum)")
            } else if saved > 0 {
                label = "App-Shot, \(shots)"
            } else {
                label = "App-Shot"
            }
        } else {
            let base = run.target.shortTitle
            if drawOverlay.isActive && drawOverlay.drawPaused {
                label = AppShotChipMode.label(.free, saved > 0 ? "\(base), \(AppShotChipMode.shots(saved))" : base)
            } else if drawOverlay.isActive {
                label = AppShotChipMode.label(.draw, "\(base), Bild \(activeNum)")
            } else if saved > 0 {
                label = "\(base), \(shots)"
            } else {
                label = base
            }
        }
        hud.show(.recordingT3(target: label, withScreenshot: run.shotArmed, screenPermMissing: run.permMissing))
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

    /// S oder Klick auf die Kamera: Bildschirmfoto an (sofort aufnehmen) / aus (alle Bilder verwerfen).
    private func toggleT3Screenshot() {
        guard t3Recording, let run = t3Run else { return }
        if run.shotArmed {
            run.allShotTasks.forEach(discardT3Shot)
            t3Run?.carriedBlurRects += run.completedFrames.flatMap(\.drawing.blurRects)
            t3Run?.completedFrames = []
            t3Run?.shotArmed = false
            t3Run?.shotTask = nil
        } else {
            armT3Screenshot()
        }
        showT3Recording()
    }

    /// Ohne Freigabe bleibt der App-Shot beim Text. Die Pille bietet danach „Bildschirm freigeben“ an.
    private func armT3Screenshot() {
        guard t3Run != nil, t3Run?.frameCaptureInFlight == false else { return }
        guard !appShotBlocked(t3Run) else { flashT3Hint("Ausgeschlossene App, kein Bild"); return }
        guard CGPreflightScreenCaptureAccess() else {
            t3Run?.permMissing = true
            t3Run?.shotArmed = false
            flashT3Hint("Ohne Bild, Freigabe fehlt")
            return
        }
        snapT3Shot()
    }

    /// Neues Foto als aktuelles Bild. Die Bezugsfläche wird jedes Mal frisch gelesen (anderes Fenster, anderer Monitor),
    /// sonst säßen Markierungen und Blur daneben. Ist das Zeichen-Overlay offen, verschwindet es für die Aufnahme.
    private func snapT3Shot(done: (@MainActor () -> Void)? = nil) {
        guard let run = t3Run else { return }
        guard !appShotBlocked(run) else {   // letzte Sperre vor jedem Bildschirmfoto
            if drawOverlay.isActive { drawOverlay.setHiddenTemporarily(false) }
            flashT3Hint("Ausgeschlossene App, kein Bild")
            return
        }
        let front = FrontApp.current()
        let rect = T3Bridge.activeDisplayRect()
        let window = settings.t3ShotScope == .window && !T3Bridge.isT3App(front?.bundleID)
            ? ContextCapture.frontWindowInfo(pid: front?.pid) : nil
        let winID = window?.id
        let fallback = ShotFallback()
        let hideOverlay = drawOverlay.isActive
        let wasVisible = hideOverlay && !drawOverlay.drawPaused
        if hideOverlay { drawOverlay.setHiddenTemporarily(true) }
        let task = Task.detached(priority: .userInitiated) {
            if wasVisible { try? await Task.sleep(for: .milliseconds(25)) }   // Fenster-Server: Overlay/Rahmen wirklich weg
            return await T3Bridge.capture(rect: rect, windowID: winID, onWindowFallback: { fallback.mark() })
        }
        t3Run?.windowID = winID
        t3Run?.windowBounds = window?.bounds
        t3Run?.displayRect = rect
        t3Run?.targetPID = front?.pid ?? t3Run?.targetPID
        if !run.completedFrames.isEmpty || hideOverlay { t3Run?.mouseCG = ContextCapture.currentMouseCGPoint() }
        t3Run?.shotFallback = fallback
        t3Run?.permMissing = false
        t3Run?.shotArmed = true
        t3Run?.shotTask = task
        t3Run?.frameCaptureInFlight = hideOverlay
        // `sessionCounter` statt `session?.id`: das erste Foto entsteht, bevor die Sitzung gesetzt ist
        let id = sessionCounter
        Task { [weak self] in
            let r = await task.value
            guard let self, self.sessionCounter == id, self.t3Run != nil else { return }   // Aufnahme schon vorbei
            if hideOverlay {
                self.drawOverlay.activeFrameBounds = window?.bounds ?? rect
                self.drawOverlay.setHiddenTemporarily(false)
                self.t3Run?.frameCaptureInFlight = false
            }
            guard self.t3Run?.shotTask == task else { return }
            switch r {
            case .saved:
                done?()
                return
            case .screenRecordingDenied:
                self.t3Run?.permMissing = true
                self.flashT3Hint("Ohne Bild, Freigabe fehlt")
            case .failed(let e):
                NSLog("Tell: Bildschirmfoto fehlgeschlagen: %@", e)
                self.flashT3Hint("Bildschirmfoto fehlgeschlagen, ohne Bild")
            }
            self.t3Run?.shotArmed = false
            self.t3Run?.shotTask = nil
            self.showT3Recording()
        }
    }

    /// Leertaste: aktuelles Bild samt Zeichnung abschließen und das nächste knipsen (Vorher/Nachher, höchstens 4).
    private func captureT3Frame() {
        guard t3Recording, let run = t3Run, let s = session, !run.frameCaptureInFlight else { return }
        // frisch prüfen: nach dem Durchklicken kann jetzt ein Passwortfeld vorne sein
        guard !s.ctx.secure, !ContextCapture.secureNow() else { flashT3Hint("Passwortfeld, kein Bild"); return }
        guard !appShotBlocked(run) else { flashT3Hint("Ausgeschlossene App, kein Bild"); return }
        guard run.completedFrames.count < AppShotPipeline.maxFrames - 1 else {
            flashT3Hint("Höchstens \(AppShotPipeline.maxFrames) Frames")
            return
        }
        guard CGPreflightScreenCaptureAccess() else { armT3Screenshot(); showT3Recording(); return }
        if let current = run.shotTask {
            t3Run?.completedFrames.append(FrameCapture(
                shotTask: current, bounds: run.windowBounds ?? run.displayRect, fallbackBounds: run.displayRect,
                fallback: run.shotFallback, drawing: drawOverlay.drawing, mouseCG: run.mouseCG))
            drawOverlay.clear()
        }   // ohne aktuelles Foto (Bild war aus): dies wird das erste, die Zeichnung bleibt
        let number = (t3Run?.completedFrames.count ?? 0) + 1
        let next = drawOverlay.isActive ? "Weiter zeichnen oder Enter" : "Weiter oder Enter"
        snapT3Shot { [weak self] in
            self?.flashT3Hint("Frame \(number) geknipst, \(next)")
            self?.showT3Recording()
        }
    }

    private func toggleT3Blur() {
        guard t3Recording, drawOverlay.isActive else { return }
        drawOverlay.blurMode.toggle()
        flashT3Hint(drawOverlay.blurMode ? "Blur-Modus an (⌥/B)" : "Stift-Modus")
    }

    private func toggleT3DrawPause() {
        guard t3Recording, drawOverlay.isActive else { return }
        drawOverlay.drawPaused.toggle()
        t3Run?.scrollModeEnteredAt = drawOverlay.drawPaused ? Date() : nil
        showT3Recording()
        flashT3Hint(drawOverlay.drawPaused ? "Scrollen/Klicken aktiv (⌘ = zeichnen)" : "Live-Stift aktiv")
    }

    /// 1× kurz ⌘ tippen (Lucas Multi-Frame- & Scroll-Flow):
    /// - Im Zeichen-Modus: friert das aktuelle Bild inkl. Zeichnung als Frame ein, leert den Stift, blendet Overlay/Rahmen aus
    ///   (`orderOut`) → App ist 100 % frei klick- und scrollbar.
    /// - Im App-Bedien-Modus: knipst den neuen Bildschirmausschnitt, holt Overlay + roten Rahmen sofort wieder vor (`orderFrontRegardless`)
    ///   → erster Mauszug zeichnet direkt auf Bild 2/3/4.
    private func handleT3CommandTap() {
        guard t3Recording, let run = t3Run, let s = session, !run.frameCaptureInFlight else { return }
        guard drawOverlay.isActive else { captureT3Frame(); return }
        if !drawOverlay.drawPaused {
            guard !s.ctx.secure, !ContextCapture.secureNow() else { flashT3Hint("Passwortfeld, kein Bild"); return }
            if let current = run.shotTask, run.completedFrames.count < AppShotPipeline.maxFrames {
                t3Run?.completedFrames.append(FrameCapture(
                    shotTask: current, bounds: run.windowBounds ?? run.displayRect, fallbackBounds: run.displayRect,
                    fallback: run.shotFallback, drawing: drawOverlay.drawing, mouseCG: run.mouseCG))
                drawOverlay.clear()
                t3Run?.shotTask = nil
            }
            drawOverlay.drawPaused = true
            t3Run?.scrollModeEnteredAt = Date()
            hud.model.t3Hint = nil
            showT3Recording()
        } else {
            guard !s.ctx.secure, !ContextCapture.secureNow() else { flashT3Hint("Passwortfeld, kein Bild"); return }
            guard !appShotBlocked(run) else { flashT3Hint("Ausgeschlossene App, kein Bild"); return }
            guard run.completedFrames.count < AppShotPipeline.maxFrames else {
                flashT3Hint("Höchstens \(AppShotPipeline.maxFrames) Bilder")
                return
            }
            guard CGPreflightScreenCaptureAccess() else { armT3Screenshot(); showT3Recording(); return }
            // Ohne Flackern: erst für screencapture verborgen lassen, dann Zeichen-Modus scharfschalten;
            // nach ~80 ms erscheint der rote Rahmen exakt einmal ums neue Zielfenster.
            drawOverlay.setHiddenTemporarily(true)
            drawOverlay.drawPaused = false
            t3Run?.scrollModeEnteredAt = nil
            hud.model.t3Hint = nil
            snapT3Shot { [weak self] in
                self?.showT3Recording()
            }
        }
    }

    /// Gleich beim Ziehen mitlesen, was unter der neuen Schwärzung steht (das Overlay liegt noch darüber,
    /// darum gezielt in der App des Fensters darunter).
    private func readBlurredText(_ rect: CGRect) {
        guard t3Recording, session?.ctx.secure == false, !appShotBlocked(t3Run) else { return }
        let pid = ContextCapture.windowOwnerPID(at: CGPoint(x: rect.midX, y: rect.midY))
            ?? NSWorkspace.shared.frontmostApplication?.processIdentifier
        guard let pid, !settings.isExcluded(NSRunningApplication(processIdentifier: pid)?.bundleIdentifier) else { return }
        t3Run?.blurReads.append((rect, Task.detached(priority: .userInitiated) {
            ContextCapture.captureTextsInRects([rect], pid: pid)
        }))
    }

    private func discardT3Shot(_ task: Task<T3Bridge.ShotResult, Never>?) {
        guard let task else { return }
        Task.detached { if case .saved(let url) = await task.value { try? FileManager.default.removeItem(at: url) } }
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
        let drawCursor = settings.t3CursorMarker
        let autoZoom = settings.t3AutoZoom
        hud.show(delivery == .clipboard ? .processing(mode: .default) : .sendingT3(target: target.shortTitle, inComposer: delivery == .composer))
        // ohne Cursor-Text (nichts an einen Satz anpassen): der Text geht nie ins Feld vorne. Das Passwortfeld-Merkmal
        // der Sitzung bleibt: dann weder Verlauf noch WAV, der Text landet im flüchtigen Rettungs-Puffer.
        var pctx = DictationContext(bundleID: s.ctx.bundleID, appName: s.ctx.appName)
        pctx.secure = s.ctx.secure
        // `.chat`: Ein App-Shot ist eine Chat-Nachricht (T3 steht in der Modus-Tabelle als `.code`, was „Energie & Dehnung“
        // abschalten würde). Am Text ändert der Modus im Roh-Modus sonst nichts.
        let protectedShot = s.deviceOnly || state.deviceSync.deviceOnly || DeviceHistory.protected(recording)
        let recording = protectRecordingIfNeeded(recording, deviceOnly: protectedShot)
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
        pipeline.pastePrivately = nil
        let ctx = s.ctx
        let captured = run.capturedFrames
        // Bilder sofort fertigstellen (parallel zur Erkennung): so verschwinden unverpixelte Pixel auch dann von der
        // Platte, wenn die Erkennung scheitert und nie eingefügt wird.
        let shots = Task.detached(priority: .userInitiated) { () -> AppShotPipeline.Output in
            var frames: [AppShotPipeline.Frame] = []
            for frame in captured {
                guard case .saved(let url) = await frame.shotTask.value else { continue }
                if ctx.secure {   // Passwortfeld/Secure Input: kein Bildschirmfoto mitschicken
                    try? FileManager.default.removeItem(at: url)
                    continue
                }
                frames.append(AppShotPipeline.Frame(url: url, bounds: frame.fallback.used ? frame.fallbackBounds : frame.bounds,
                                                    drawing: frame.drawing, mouseCG: frame.mouseCG))
            }
            return AppShotPipeline.process(frames: frames, autoZoom: autoZoom, drawCursor: drawCursor)
        }
        let box = T3SendBox()
        pipeline.paste = { text in
            let images = await shots.value
            if protectedShot || self.state.deviceSync.deviceOnly {
                AppShotPipeline.discard(images)
                Paster.copyOnly(text, concealed: true)
                return .clipboardOnly
            }
            let shotURL = images.imageURL
            let pngData = images.pngData
            let packetURL = richContext ? T3Bridge.writeContextPacket(context: ctx, screenshotPath: shotURL?.path,
                                                                      extraFramePaths: images.framePaths,
                                                                      zoomPath: images.zoomPath) : nil
            box.shot = shotURL?.path

            switch delivery {
            case .clipboard:
                // Multi-Representation Pasteboard: 1× ⌘V in T3 Code fügt Bild-Thumbnail UND Text+Kontext gleichzeitig ein!
                // `formattedMessage` landet zusätzlich in `lastPasted` (⌃⌥V für Apps, die bei ⌘V nur das Bild nehmen).
                let msg = T3Bridge.formatMessage(text: text, context: ctx, screenshotPath: nil, contextPacketPath: packetURL?.path)
                box.formattedMessage = msg
                let clipboardCount = Paster.writeAppShot(text: msg, pngData: pngData, to: NSPasteboard.general, transient: false)
                if toLastAgent {
                    let target = await MainActor.run { self.agentTracker.target(isAvailable: CodingAgentDelivery.isAvailable) }
                    box.agent = await CodingAgentDelivery.deliver(to: target, text: msg, pngData: pngData,
                                                                  clipboardCount: clipboardCount)
                }
                return .pasted
            case .directSend:
                let msg = T3Bridge.formatMessage(text: text, context: ctx, screenshotPath: shotURL?.path, contextPacketPath: packetURL?.path)
                let r = await T3Bridge.send(threadID: target.id, message: msg)
                box.result = r
                if r == .ok {
                    if keepInClipboard { _ = Paster.writeAppShot(text: text, pngData: pngData, to: NSPasteboard.general, transient: false) }
                    return .pasted
                }
                _ = Paster.writeAppShot(text: msg, pngData: pngData, to: NSPasteboard.general, transient: false)   // nie verlieren
                return .clipboardOnly
            case .composer:
                let msg = T3Bridge.formatMessage(text: text, context: ctx, screenshotPath: nil, contextPacketPath: packetURL?.path)
                let cr = T3Bridge.openInComposer(threadID: target.id, message: msg)
                box.composer = cr
                switch cr {
                case .opened:
                    if let shotURL {
                        let pasted = await T3Bridge.pasteImageIntoT3Composer(pngURL: shotURL, restoreText: keepInClipboard ? text : nil)
                        box.imageAttached = pasted
                    } else if keepInClipboard {
                        _ = Paster.write(text, to: NSPasteboard.general, transient: false)
                    }
                    return .pasted
                case .openedClipboardOnly:
                    _ = Paster.writeAppShot(text: msg, pngData: pngData, to: NSPasteboard.general, transient: false)
                    return .clipboardOnly
                case .error:
                    _ = Paster.writeAppShot(text: msg, pngData: pngData, to: NSPasteboard.general, transient: false)
                    return .clipboardOnly
                }
            }
        }
        let out = await pipeline.run(samples: samples, req, recognized: streamed.map { ($0.text, $0.tailMs) })
        Task { [weak self] in await self?.refreshASRStatus() }
        let images = await shots.value
        let ms = clock.ms(.inserted) ?? clock.elapsedMs
        if out.privacy == nil {
            if !protectedShot, let id = out.id, let row = DictationHistory.shared.row(id: id) {
                try? AgentPrivacyStore().update { $0.appShots[id] = row.ts }
            }
            if let fm = box.formattedMessage, !fm.isEmpty { lastPasted = fm }
            else if !out.text.isEmpty { lastPasted = out.text }
        }
        switch out.kind {
        case .pasted(.pasted):
            if delivery != .clipboard { UserDefaults.standard.set(target.id, forKey: T3Bridge.lastThreadKey) }
            if delivery == .clipboard, case .imageOnly(let agent)? = box.agent {
                hud.show(.info("Nur Bild an \(agent) gesendet"), hideAfter: 3.5)
            } else if delivery == .clipboard, box.agent == .clipboardChanged {
                hud.show(.info("Zwischenablage geändert. App-Shot nicht eingefügt"), hideAfter: 3.5)
            } else if run.permMissing, box.shot == nil {
                // Nie still ohne Bild: ruhiger Hinweis mit 1 Klick in die Freigabe (Tell steht danach in der Liste)
                let hint = Settings.screenCaptureMissingHint(clipboard: delivery == .clipboard)
                hud.model.onAction = { [weak self] in
                    self?.hud.model.onAction = nil
                    self?.hud.hide()
                    if ScreenCaptureAccess.status == .needsRelaunch { self?.relaunchApp() } else { ScreenCaptureAccess.requestAndOpenSettings() }
                }
                hud.show(.decided(label: hint.label, action: hint.action), hideAfter: 6)
            } else if delivery == .clipboard, case .pasted(let agent)? = box.agent {
                hud.show(.sentT3(target: agent, withScreenshot: box.shot != nil, inComposer: true), hideAfter: DS.t3SentHold)
            } else if delivery == .clipboard, case .clipboardOnly(let agent)? = box.agent {
                hud.show(.info("In Zwischenablage (⌘V in \(agent))"), hideAfter: 3.5)
            } else if delivery == .clipboard, case .notFrontmost(let agent)? = box.agent {
                hud.show(.message("App-Shot kopiert, \(agent) kam nicht nach vorn. ⌘V"), hideAfter: 3.5)
            } else if delivery == .clipboard {
                hud.show(.copiedAppShot(withScreenshot: box.shot != nil), hideAfter: DS.t3SentHold)
            } else {
                hud.show(.sentT3(target: target.shortTitle, withScreenshot: box.shot != nil, inComposer: delivery == .composer), hideAfter: DS.t3SentHold)
            }
            if let r = recording { RecordingStore.markDone(r) }
        case .pasted(.clipboardOnly):
            if box.composer == .openedClipboardOnly {
                UserDefaults.standard.set(target.id, forKey: T3Bridge.lastThreadKey)
                hud.show(.message("In T3 geöffnet, zu lang für Link. ⌘V"), hideAfter: 4)
            } else {
                if case .error(let e) = box.result { NSLog("SuperWispr: T3 senden fehlgeschlagen: %@", e) }
                if case .error(let e) = box.composer { NSLog("SuperWispr: T3 Composer fehlgeschlagen: %@", e) }
                hud.show(.message("T3 nicht erreichbar, Text in Zwischenablage"), hideAfter: 4)
            }
        case .rescued(let reason):
            AppShotPipeline.discard(images)
            showRescued(reason)
        case .nothingRecognized:
            AppShotPipeline.discard(images)
            hud.show(.message(out.hudMessage ?? "Nichts erkannt"), hideAfter: 2.5)
        default:
            // Passwortfeld/Secure Input: Text liegt nur im flüchtigen Rettungs-Puffer, Bilder bleiben nie liegen
            if out.privacy == .secure { AppShotPipeline.discard(images) }
            hud.show(.message(out.hudMessage ?? (out.recordingKept ? "Aufnahme gesichert, im Menü erneut umwandeln" : "Nicht eingefügt")), hideAfter: 4)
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
        Task {
            if wasActive { try? await Task.sleep(for: .milliseconds(250)) }
            let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            var ctx = DictationContext(bundleID: front)
            ctx.secure = ContextCapture.secureNow()
            let s = makeSession(ctx: ctx, element: nil, allowRewrite: false)
            await queue.run {
                await self.process(samples: pcm, s: s, recording: url, sendEnter: false, keyUp: Date(),
                                   pipeline: self.makePipeline(), keepRecording: true)
            }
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
        // erst nach dem Einfügen beobachten; der Watcher sucht den eingefügten Text selbst im Feld
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.watcher.start(element: element, pasted: pasted, valueBefore: nil, bundleID: appAtPaste)
        }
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
            case .pasted: hud.show(.done(ms: 0), hideAfter: 1.05)
            case .clipboardOnly: hud.show(.clipboard, hideAfter: 1.2)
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
            state.statusNote = "Sprachmodell nicht geladen – Internetverbindung prüfen, neuer Versuch in einer Minute: \(error.localizedDescription)"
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
        var recoveredCount = 0
        let glossary = LocalGlossaryStore.shared.load()
        for item in items {
            guard !settings.incognitoMode, !settings.isExcluded(item.app) else { continue }
            guard let pcm = try? WavReader.read16kMono(item.url.path), !pcm.isEmpty else { continue }
            let floats = LocalSTT.floats(pcm)
            if SpeechGate.enabled, SpeechGate.pre(floats) != nil {
                RecordingStore.markDone(item.url)
                continue
            }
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
            recoveredCount += 1
        }
        RecordingStore.prune()
        refreshRecordings()
        guard recoveredCount > 0, !recordingActive else { return }
        if rescueBuffer.current()?.reason == .modelWasLoading {
            showRescued(.modelWasLoading)
        } else if !hud.isVisible {
            hud.show(.info("\(recoveredCount) im Tell-Menü nachgeholt"), hideAfter: 3)
        }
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

/// Vom Aufnahme-Thread gesetzt: Statt des Fensters wurde der ganze Bildschirm fotografiert.
private final class ShotFallback: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func mark() { lock.withLock { flag = true } }
    var used: Bool { lock.withLock { flag } }
}

/// Ergebnis des T3-Sendens / Composer-Öffnens aus dem Einfüge-Schritt der Pipeline
@MainActor
private final class T3SendBox {
    var result: T3Bridge.SendResult?
    var composer: T3Bridge.ComposerResult?
    var shot: String?
    var formattedMessage: String?
    var imageAttached = false
    /// D-011: Ergebnis der Zustellung an den letzten Coding-Agent (nil = aus oder nicht versucht)
    var agent: CodingAgentDelivery.Outcome?
}
