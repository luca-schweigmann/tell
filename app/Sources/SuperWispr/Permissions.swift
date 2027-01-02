@preconcurrency import AVFoundation
import AppKit
import ApplicationServices
import Combine
import SwiftUI

/// Freigaben fürs Onboarding: Pflicht sind Mikrofon und Bedienungshilfen. Mit Bedienungshilfen läuft der Auslöser als
/// aktiver Event-Tap, Eingabeüberwachung braucht es dann nicht. Bildschirmaufnahme fragt das Onboarding nie: sie kommt
/// erst beim ersten App-Shot (Pille: „Bildschirm freigeben“) oder in Einstellungen › App-Shots.
@MainActor
final class PermissionsModel: ObservableObject {
    @Published var mic: AVAuthorizationStatus
    @Published var accessibility: Bool
    /// Nutzer war nach „Bedienungshilfen erlauben“ wieder zurück in Tell, aber macOS meldet noch false
    @Published var returnedWithoutAccessibility = false
    /// Wird sofort gerufen, sobald Bedienungshilfen während des Pollings auf true springt (Event-Tap starten, Fenster nach vorn)
    var onAccessibilityGranted: (() -> Void)?
    /// Offscreen-Render: fester Zustand, nie die echten Freigaben lesen
    private let preview: Bool
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []
    private var distributedObserver: NSObjectProtocol?
    private var appNapActivity: NSObjectProtocol?
    private var requestedAccessibility = false
    /// Erster Klick: Eintrag zurücksetzen, neu anmelden, Liste öffnen (Tests setzen Attrappen ein)
    var registerAccessibility: () -> Void = { ScreenCaptureAccess.requestAccessibilityAndOpenSettings() }
    /// Jeder weitere Klick: nur die Liste öffnen
    lazy var openAccessibilityList: () -> Void = { [weak self] in self?.open("Privacy_Accessibility") }

    init() {
        preview = false
        mic = AVCaptureDevice.authorizationStatus(for: .audio)
        accessibility = AXIsProcessTrusted()
    }

    init(previewMic: Bool, accessibility: Bool) {
        preview = true
        mic = previewMic ? .authorized : .notDetermined
        self.accessibility = accessibility
    }

    var allGranted: Bool { Self.allGranted(mic: mic == .authorized, accessibility: accessibility) }

    /// Was das Onboarding vorab verlangt (rein, für den Selftest): Mikrofon + Bedienungshilfen, sonst nichts.
    nonisolated static func allGranted(mic: Bool, accessibility: Bool) -> Bool { mic && accessibility }

    /// Nur bei echter Änderung schreiben (jeder Write rechnet die Ansicht neu)
    func refresh() {
        guard !preview else { return }
        let m = AVCaptureDevice.authorizationStatus(for: .audio), a = AXIsProcessTrusted()
        let becameTrusted = !accessibility && a
        if mic != m { mic = m }
        if accessibility != a { accessibility = a }
        if a, returnedWithoutAccessibility { returnedWithoutAccessibility = false }
        if becameTrusted { onAccessibilityGranted?() }
    }
    /// Prüft alle 0,4 s (.common-Mode, ohne App Nap) plus sofort bei `com.apple.accessibility.api` und App-Rückkehr.
    func startPolling() {
        guard !preview else { return }
        stopPolling()
        let t = Timer(timeInterval: OnboardingFlow.pollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        appNapActivity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep,
            reason: "Tell prüft Bedienungshilfen-Freigabe im Onboarding"
        )
        let center = NotificationCenter.default
        let ws = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.refresh()
                if self.requestedAccessibility && !self.accessibility {
                    self.returnedWithoutAccessibility = true
                }
            }
        })
        observers.append(ws.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        })
        distributedObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.accessibility.api"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refresh()
                // macOS sendet die Nachricht teils kurz bevor tccd die SQLite-Transaktion abschließt
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                    MainActor.assumeIsolated { self?.refresh() }
                }
            }
        }
    }
    func stopPolling() {
        timer?.invalidate(); timer = nil
        for o in observers {
            NotificationCenter.default.removeObserver(o)
            NSWorkspace.shared.notificationCenter.removeObserver(o)
        }
        observers.removeAll()
        if let d = distributedObserver {
            DistributedNotificationCenter.default().removeObserver(d)
            distributedObserver = nil
        }
        if let a = appNapActivity {
            ProcessInfo.processInfo.endActivity(a)
            appNapActivity = nil
        }
    }

    func requestMic() {
        if mic == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { _ in
                DispatchQueue.main.async { MainActor.assumeIsolated { self.refresh() } }
            }
        } else {
            open("Privacy_Microphone")
        }
    }
    /// Registriert Tell bei macOS (erscheint damit in der Liste) und öffnet genau die passende Seite. Ein zweiter Klick
    /// öffnet nur noch die Liste: Den Schalter könnte der Nutzer gerade umgelegt haben.
    func requestAccessibility() {
        if requestedAccessibility {
            openAccessibilityList()
        } else {
            requestedAccessibility = true
            registerAccessibility()
        }
        refresh()
    }
    private func open(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }
}

/// Tell-Marke (Apfel mit Pfeil) für helle und dunkle Flächen: Pfeil in Textfarbe, Apfel in Signal Vermilion.
struct TellLogo: View {
    var size: CGFloat = 32
    /// false = Apfel in Schriftfarbe: Vermilion bleibt dem Zuhören vorbehalten
    var accent = true
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let ink = (scheme == .dark ? NSColor.white : NSColor.black).withAlphaComponent(0.88).cgColor
        Canvas { ctx, _ in
            ctx.withCGContext { cg in TellMark.draw(in: cg, unit: size / 18, ink: ink, apple: accent ? DS.vermilionNS.cgColor : ink) }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// App-Kachel wie das echte App-Icon (Variante A „Vermilion & Obsidian“): Signal-Vermilion-Lack im Apple-Squircle mit
/// Tahoe-Specular-Rand, matter Obsidian-Apfel, Elfenbein-Pfeil mit Finne im 45°-Schuss. Vektor, scharf in jeder Größe.
struct TellAppTile: View {
    var size: CGFloat = 60
    var mark: CGFloat = 42

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * DS.tileCornerRatio, style: .continuous)
        ZStack {
            shape.fill(LinearGradient(colors: DS.tileLacquer, startPoint: .topLeading, endPoint: .bottomTrailing))
            // weiches Licht von oben links, wie die Lackschicht des Icons
            shape.fill(RadialGradient(colors: [.white.opacity(0.16), .white.opacity(0)], center: .topLeading,
                                      startRadius: 0, endRadius: size * 0.9))
            TellTileMark(size: mark)
            shape.strokeBorder(DS.tileRim, lineWidth: max(0.5, size / 80))
        }
        .frame(width: size, height: size)
        .compositingGroup()
        .shadow(color: .black.opacity(0.22), radius: max(0.5, size / 60), y: max(0.25, size / 120))
        .shadow(color: .black.opacity(0.16), radius: size / 6, y: size / 12)
        .accessibilityHidden(true)
    }
}

/// The permission tile uses the same cutout as the status item.
struct TellTileMark: View {
    var size: CGFloat

    var body: some View {
        Canvas { ctx, _ in
            let ink = NSColor.black.cgColor
            ctx.withCGContext { TellMark.draw(in: $0, unit: size / 18, ink: ink, apple: ink) }
        }
        .frame(width: size, height: size)
    }
}

@MainActor
final class PermissionsWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private weak var boundState: AppState?
    private let model = PermissionsModel()
    private let flow = OnboardingModel()
    private var stepObservation: AnyCancellable?
    /// Tell endet gerade: Schließt dabei auch das Fenster, bleibt der offene Schritt für den nächsten Start gespeichert.
    private var preserveOpenStepOnClose = false

    /// Öffnet das Onboarding beim ersten fehlenden Pflicht-Recht (erster Start: vorn, nach einem Neustart: offener Schritt) und startet sofort still die
    /// Vorbereitung des Sprachmodells, damit es beim Live-Diktat in Schritt 3 schon warm ist.
    func show(state: AppState, onDone: @escaping () -> Void, onRelaunch: @escaping () -> Void) {
        bind(state)
        model.onAccessibilityGranted = { [weak self] in
            self?.boundState?.onPermissionsChanged()
            if self?.window?.isVisible == true {
                if let window = self?.window { DockPresence.shared.show(window) }
            }
        }
        model.refresh()
        state.onWarmModel()
        if window == nil {
            let root = OnboardingView(
                model: model,
                state: state,
                flow: flow,
                onDone: { [weak self] in
                    self?.stopActiveTasks()
                    self?.window?.close()
                    onDone()
                },
                onRelaunch: { [weak self] in self?.relaunch(onRelaunch) }
            )
            let w = NSWindow(contentViewController: NSHostingController(rootView: root))
            PermissionsWindowController.style(w)
            w.delegate = self
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        if window?.isVisible != true {
            let start = OnboardingStep.start(mic: model.mic == .authorized, accessibility: model.accessibility,
                                             resume: state.settings.onboardingOpenStep)
            flow.flow.go(to: start)
        }
        stepObservation = flow.$flow.map(\.step).removeDuplicates().sink { [weak state] step in
            state?.settings.onboardingOpenStep = step
        }
        model.startPolling()
        if let window { DockPresence.shared.show(window) }
    }

    /// Neues Anzeigen: Ab hier beendet Schließen das Onboarding wieder.
    func bind(_ state: AppState) {
        boundState = state
        preserveOpenStepOnClose = false
    }

    /// Kehrt `action` zurück, wurde das Beenden abgebrochen. Dann gilt Schließen wieder als Ende des Onboardings.
    func relaunch(_ action: () -> Void) {
        preserveOpenStepOnClose = true
        defer { preserveOpenStepOnClose = false }
        action()
    }

    func preserveOpenStepForTermination() { preserveOpenStepOnClose = true }

    func close() {
        stopActiveTasks()
        window?.close()
    }

    func beginTestField(_ id: Int) {
        guard window?.isKeyWindow == true, flow.flow.step == .key else { return }
        flow.testField.begin(id)
    }

    func confirmTestField(_ id: Int, inserted: String, latency: Int) {
        guard window?.isKeyWindow == true, flow.flow.step == .key else { return }
        flow.testField.confirm(id, inserted: inserted, latency: latency)
    }

    func windowDidResignKey(_ notification: Notification) {
        boundState?.firstSentence.reset()
    }

    func windowWillClose(_ notification: Notification) {
        stopActiveTasks()
        stepObservation = nil
        if !preserveOpenStepOnClose { boundState?.settings.onboardingOpenStep = nil }
        if let window { DockPresence.shared.closed(window) }
    }

    private func stopActiveTasks() {
        model.stopPolling()
        flow.testField = OnboardingTestField()
        boundState?.firstSentence.reset()
        flow.mouseRecordID = nil
        if flow.recordingMouse {
            flow.recordingMouse = false
            boundState?.onRecordTrigger(nil)
        }
    }

    /// Gemeinsame Fenster-Optik (echtes Fenster und Offscreen-Render): Titelleiste transparent, Fläche läuft durch.
    static func style(_ w: NSWindow) {
        w.title = "Tell"
        w.styleMask = [.titled, .closable, .fullSizeContentView]
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.setContentSize(OnboardingView.size)
    }
}
