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

    private static var requested = false
    /// Stand beim Start: macOS lässt die Bildschirmaufnahme erst nach einem Neustart der App greifen.
    nonisolated static let grantedAtLaunch = CGPreflightScreenCaptureAccess()

    static func readStatus() async -> ScreenCaptureStatus {
        let (current, initial) = await Task.detached(priority: .utility) {
            (CGPreflightScreenCaptureAccess(), grantedAtLaunch)
        }.value
        return ScreenCaptureStatus(granted: current, grantedAtLaunch: initial, requested: requested)
    }

    static var status: ScreenCaptureStatus { .init(granted: granted, grantedAtLaunch: grantedAtLaunch, requested: requested) }

    /// Klick auf „Erlauben“: eigenen Eintrag zurücksetzen und frisch fragen. Apples Dialog führt dann zum Schalter.
    /// Ein zweiter Klick öffnet nur noch die Liste: Den Schalter könnte der Nutzer gerade umgelegt haben.
    static func requestAndOpenSettings() {
        guard !granted else { return }
        if !requested, AppPermission.screen.reset() {
            request()
        } else {
            request()
            NSWorkspace.shared.open(settingsURL)
        }
    }

    static func request() {
        requested = true
        _ = CGRequestScreenCaptureAccess()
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
        AppPermission.accessibility.reset()
        promptAccessibility()
        DispatchQueue.main.asyncAfter(deadline: .now() + settingsOpenDelay) {
            NSWorkspace.shared.open(accessibilityURL)
        }
    }

    static func promptAccessibility() {
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    }

    /// Öffnet die Bedienungshilfen direkt ohne erneuten System-Prompt
    static func openAccessibilitySettings() {
        NSWorkspace.shared.open(accessibilityURL)
    }

    /// Notfall, falls Tell nicht in der Liste steht: das laufende App-Paket im Finder zeigen
    static func revealAppInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    }
}

/// Freigaben, die macOS an die Signatur bindet. Wechselt sie, bleibt der Schalter an, wirkt aber nicht mehr, und erneutes
/// Fragen bleibt stumm. Dann setzt Tell nur seinen eigenen Eintrag zurück und fragt neu. Das Mikrofon braucht das nicht
/// (macOS meldet „noch nicht gefragt“), Eingabeüberwachung fragt Tell nie an.
@MainActor
enum AppPermission: String, CaseIterable {
    case accessibility = "Accessibility", screen = "ScreenCapture"

    var granted: Bool { self == .screen ? CGPreflightScreenCaptureAccess() : AXIsProcessTrusted() }

    /// Ohne Bundle-ID träfe der Befehl alle Apps, darum nil.
    nonisolated func resetArguments(bundleID: String?) -> [String]? {
        guard let bundleID, !bundleID.isEmpty else { return nil }
        return ["reset", rawValue, bundleID]
    }

    /// Fasst eine gültige Freigabe nie an (Prüfung direkt davor). true = Eintrag ist weg.
    @discardableResult func reset() -> Bool {
        guard !granted, let arguments = resetArguments(bundleID: Bundle.main.bundleIdentifier) else { return false }
        let tool = Process()
        tool.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        tool.arguments = arguments
        tool.standardOutput = FileHandle.nullDevice
        tool.standardError = FileHandle.nullDevice
        do { try tool.run() } catch { return false }
        tool.waitUntilExit()
        return tool.terminationStatus == 0
    }

    /// Signatur, unter der die Freigabe zuletzt galt
    private var signatureKey: String { "permissionSignature.\(rawValue)" }

    static func rememberGranted() {
        for p in allCases where p.granted && UserDefaults.standard.string(forKey: p.signatureKey) != signature {
            UserDefaults.standard.set(signature, forKey: p.signatureKey)
        }
    }

    /// Beim Start: Galt die Freigabe unter einer anderen Signatur, einmal zurücksetzen und neu fragen. Danach gilt die
    /// neue Signatur als gefragt, also keine Schleife. Wer unter derselben Signatur abgelehnt hat, wird nicht gefragt.
    static func repairStale() {
        rememberGranted()
        for p in allCases where needsRepair(granted: p.granted, grantedUnder: UserDefaults.standard.string(forKey: p.signatureKey),
                                            signature: signature) {
            UserDefaults.standard.set(signature, forKey: p.signatureKey)
            guard p.reset() else { continue }
            switch p {
            case .screen: ScreenCaptureAccess.request()
            case .accessibility: ScreenCaptureAccess.promptAccessibility()
            }
        }
    }

    nonisolated static func needsRepair(granted: Bool, grantedUnder: String?, signature: String?) -> Bool {
        guard !granted, let grantedUnder, let signature else { return false }
        return grantedUnder != signature
    }

    /// Designated Requirement der laufenden App, genau das vergleicht macOS
    static let signature: String? = {
        var code: SecCode?, file: SecStaticCode?, requirement: SecRequirement?, text: CFString?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &file) == errSecSuccess, let file,
              SecCodeCopyDesignatedRequirement(file, [], &requirement) == errSecSuccess, let requirement,
              SecRequirementCopyString(requirement, [], &text) == errSecSuccess else { return nil }
        return text as String?
    }()
}

/// Was für die Bildschirmaufnahme noch zu tun ist
enum ScreenCaptureStatus: String, CaseIterable, Sendable {
    case allowed, missing, requested, needsRelaunch

    init(granted: Bool, grantedAtLaunch: Bool, requested: Bool) {
        if granted { self = grantedAtLaunch ? .allowed : .needsRelaunch }
        else { self = requested ? .requested : .missing }
    }

    var title: String {
        switch self {
        case .missing: return "Bildschirmaufnahme fehlt"
        case .requested: return "Bildschirmaufnahme einschalten"
        case .needsRelaunch, .allowed: return "Bildschirmaufnahme erlaubt"
        }
    }

    var hint: String {
        switch self {
        case .missing: return "Für Bildschirmfotos bei App-Shots."
        case .requested: return "Schalte Tell in der Liste ein und wähle „Beenden & erneut öffnen“."
        case .needsRelaunch, .allowed: return "Tell einmal neu öffnen, dann greift es."
        }
    }

    var action: String {
        switch self {
        case .missing: return "Erlauben"
        case .requested: return "Liste öffnen"
        case .needsRelaunch, .allowed: return "Neu öffnen"
        }
    }
}

/// Einstellungen › App-Shots: eine Zeile, ein Knopf, solange die Bildschirmaufnahme nicht greift (1-s-Takt, live).
struct ScreenCaptureAccessRows: View {
    @ObservedObject var state: AppState

    var body: some View {
        if let status = state.previewScreenCapture ?? state.settingsSurface.screen, status != .allowed {
            TellDivider()
            TellRow(title: status.title, subtitle: status.hint,
                    subtitleColor: status == .needsRelaunch ? DS.detail : DS.warning) {
                Button(status.action) {
                    if status == .needsRelaunch { state.onRelaunch() } else { ScreenCaptureAccess.requestAndOpenSettings() }
                }
                .buttonStyle(TellSecondaryButtonStyle())
            }
        }
    }
}
