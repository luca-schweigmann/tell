import AppKit
@preconcurrency import ApplicationServices
import CoreGraphics
import SwiftUI

/// Freigaben an einer Stelle: erst bei macOS anmelden (trägt Tell in die Liste ein), dann den passenden Bereich der
/// Systemeinstellungen öffnen. Gleicher Weg für Onboarding, Pille, Einstellungen und Hinweise.
@MainActor
enum ScreenCaptureAccess {
    static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!
    static let accessibilityURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!

    static var granted: Bool { CGPreflightScreenCaptureAccess() }

    /// 1 Klick: `CGRequestScreenCaptureAccess` (Vor-Registrierung, Tell steht danach in der Liste), dann Einstellungen.
    static func requestAndOpenSettings() {
        _ = CGRequestScreenCaptureAccess()
        NSWorkspace.shared.open(settingsURL)
    }

    /// Verzögerung zwischen TCC-Registrierung und Systemeinstellungen (damit `tccd` Tell vor dem Laden der Liste einträgt)
    static let settingsOpenDelay: TimeInterval = 0.35

    /// Laufendes App-Paket für Drag-and-Drop direkt in die Systemeinstellungen
    static var appBundleURL: URL { Bundle.main.bundleURL }

    /// Läuft Tell aus einem schreibgeschützten DMG oder unter App Translocation (macOS speichert Bedienungshilfen dort nicht dauerhaft)?
    static var isRunningFromDiskImage: Bool {
        let url = Bundle.main.bundleURL
        let readOnly = (try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly) ?? false
        return isTranslocatedOrReadOnly(bundlePath: url.path, volumeIsReadOnly: readOnly)
    }

    /// Rein, testbar: erkennt schreibgeschützte Disk-Images und Gatekeeper-AppTranslocation
    nonisolated static func isTranslocatedOrReadOnly(bundlePath: String, volumeIsReadOnly: Bool = false) -> Bool {
        volumeIsReadOnly || bundlePath.contains("/AppTranslocation/")
    }

    /// Bedienungshilfen: `AXIsProcessTrustedWithOptions` mit Prompt trägt Tell.app in die Liste ein, dann kurz danach
    /// genau diese Seite öffnen, damit `tccd` den Eintrag fertig geschrieben hat.
    static func requestAccessibilityAndOpenSettings() {
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        DispatchQueue.main.asyncAfter(deadline: .now() + settingsOpenDelay) {
            NSWorkspace.shared.open(accessibilityURL)
        }
    }

    /// Öffnet die Bedienungshilfen direkt ohne erneuten System-Prompt
    static func openAccessibilitySettings() {
        NSWorkspace.shared.open(accessibilityURL)
    }

    /// Notfall, falls Tell nicht in der Liste steht: das laufende App-Paket im Finder zeigen (zum Hinzufügen per Plus)
    static func revealAppInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    }
}

/// Live-Status einer Freigabe, solange die Karte sichtbar ist (1-s-Takt, beim Verschwinden aus).
/// `grantedAfterOpen`: Recht kam erst während die Karte offen war, Bildschirmaufnahme greift dann erst nach Neustart.
@MainActor
final class PermissionPoller: ObservableObject {
    @Published private(set) var granted: Bool
    @Published private(set) var grantedAfterOpen = false
    private let check: () -> Bool
    private var timer: Timer?

    init(check: @escaping () -> Bool) {
        self.check = check
        granted = check()
    }

    func start() {
        refresh()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    func stop() { timer?.invalidate(); timer = nil }

    func refresh() {
        let now = check()
        if now, !granted { grantedAfterOpen = true }
        granted = now
    }

    /// Rein, testbar: Übergang fehlt → erlaubt heißt „erlaubt, einmal neu öffnen“
    nonisolated static func needsReopen(before: Bool, after: Bool) -> Bool { !before && after }
}

/// Einstellungen › App-Shots: Bildschirmaufnahme fehlt (eine Zeile, ein Knopf) oder kam gerade dazu (einmal neu öffnen).
struct ScreenCaptureAccessRows: View {
    @ObservedObject var state: AppState
    @StateObject private var poller: PermissionPoller

    init(state: AppState) {
        self.state = state
        let fixed = state.previewScreenCaptureGranted
        _poller = StateObject(wrappedValue: PermissionPoller(check: { fixed ?? ScreenCaptureAccess.granted }))
    }

    var body: some View {
        Group {
            if !poller.granted {
                TellDivider()
                TellRow(title: "Bildschirmaufnahme fehlt", subtitle: "Für Bildschirmfotos bei App-Shots.",
                        subtitleColor: DS.warning) {
                    Button("Erlauben") { ScreenCaptureAccess.requestAndOpenSettings() }
                }
            } else if poller.grantedAfterOpen {
                TellDivider()
                TellRow(title: "Bildschirmaufnahme erlaubt", subtitle: "Tell einmal beenden und neu öffnen, dann greift es.") {
                    Button("Neu öffnen") { state.onRelaunch() }
                }
            }
        }
        .onAppear { if state.previewScreenCaptureGranted == nil { poller.start() } }
        .onDisappear { poller.stop() }
    }
}
