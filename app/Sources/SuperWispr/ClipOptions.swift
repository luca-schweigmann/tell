import AppKit
import Combine
import ScreenCaptureKit
import TellClips
import TellCore

/// Einstellungen der nächsten Clip-Aufnahme (Setup-Karte). Merkt sich die letzte Wahl, nie Inhalte.
@MainActor
final class ClipOptions: ObservableObject {
    struct DisplayOption: Identifiable, Equatable {
        var id: CGDirectDisplayID
        var name: String
        /// globale CG-Koordinaten (Punkte, oben links)
        var frame: CGRect
        var scale: CGFloat
    }

    struct WindowOption: Identifiable, Equatable {
        var id: CGWindowID
        var title: String
        var appName: String
        var bundleID: String?
        var frame: CGRect
        var label: String { title.isEmpty ? appName : "\(appName): \(title)" }
    }

    @Published var kind: ClipSource.Kind
    @Published var displayID: CGDirectDisplayID?
    @Published var windowID: CGWindowID?
    /// gewählter Bereich in globalen CG-Koordinaten
    @Published var region: CGRect?
    @Published var microphone: Bool
    @Published var systemAudio: Bool
    @Published var camera: Bool
    @Published var cameraSize: CameraBoxLayout.Size
    @Published var cameraShape: CameraBoxLayout.Shape
    @Published var profile: MeetingPrivacyProfile
    @Published var autoZoom: Bool

    @Published var displays: [DisplayOption] = []
    @Published var windows: [WindowOption] = []
    @Published var screenPermission = true

    private let defaults: UserDefaults
    private var bag: Set<AnyCancellable> = []

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        kind = ClipSource.Kind(rawValue: defaults.string(forKey: "clips.kind") ?? "") ?? .window
        microphone = defaults.object(forKey: "clips.mic") as? Bool ?? true
        systemAudio = defaults.object(forKey: "clips.system") as? Bool ?? false
        camera = defaults.object(forKey: "clips.camera") as? Bool ?? true
        cameraSize = CameraBoxLayout.Size(rawValue: defaults.string(forKey: "clips.cameraSize") ?? "") ?? .medium
        cameraShape = CameraBoxLayout.Shape(rawValue: defaults.string(forKey: "clips.cameraShape") ?? "") ?? .circle
        profile = (MeetingPrivacyProfile(rawValue: defaults.string(forKey: "clips.profile") ?? "") ?? .privat).publicNormalized
        autoZoom = defaults.object(forKey: "clips.autoZoom") as? Bool ?? false
        $kind.dropFirst().sink { [weak self] in self?.defaults.set($0.rawValue, forKey: "clips.kind") }.store(in: &bag)
        $microphone.dropFirst().sink { [weak self] in self?.defaults.set($0, forKey: "clips.mic") }.store(in: &bag)
        $systemAudio.dropFirst().sink { [weak self] in self?.defaults.set($0, forKey: "clips.system") }.store(in: &bag)
        $camera.dropFirst().sink { [weak self] in self?.defaults.set($0, forKey: "clips.camera") }.store(in: &bag)
        $cameraSize.dropFirst().sink { [weak self] in self?.defaults.set($0.rawValue, forKey: "clips.cameraSize") }.store(in: &bag)
        $cameraShape.dropFirst().sink { [weak self] in self?.defaults.set($0.rawValue, forKey: "clips.cameraShape") }.store(in: &bag)
        $profile.dropFirst().sink { [weak self] in self?.defaults.set($0.rawValue, forKey: "clips.profile") }.store(in: &bag)
        $autoZoom.dropFirst().sink { [weak self] in self?.defaults.set($0, forKey: "clips.autoZoom") }.store(in: &bag)
    }

    var selectedDisplay: DisplayOption? { displays.first { $0.id == displayID } ?? displays.first }
    var selectedWindow: WindowOption? { windows.first { $0.id == windowID } ?? windows.first }

    /// Startklar? (Bereich braucht eine Auswahl, Fenster ein Fenster)
    var canStart: Bool {
        switch kind {
        case .display: selectedDisplay != nil && screenPermission
        case .window: selectedWindow != nil && screenPermission
        case .region: region != nil && screenPermission
        case .camera: true
        }
    }

    /// Kurzer Satz unter dem Start-Knopf
    var summary: String {
        var parts: [String] = []
        if microphone { parts.append("Mikrofon") }
        if systemAudio { parts.append("Systemton") }
        if camera || kind == .camera { parts.append("Kamera") }
        let audio = parts.isEmpty ? "ohne Ton" : parts.joined(separator: ", ")
        return ClipSharePolicy(profile: profile).isOfflineOnly ? "\(audio), bleibt auf diesem Mac" : audio
    }

    /// Displays und Fenster frisch lesen (ScreenCaptureKit). Ohne Freigabe bleibt die Liste leer.
    func refresh() async {
        // Standard-Schutz und Auto-Zoom aus den Einstellungen gelten sofort, nicht erst nach einem Neustart
        profile = (MeetingPrivacyProfile(rawValue: defaults.string(forKey: "clips.profile") ?? "") ?? profile).publicNormalized
        autoZoom = defaults.object(forKey: "clips.autoZoom") as? Bool ?? autoZoom
        screenPermission = CGPreflightScreenCaptureAccess()
        guard screenPermission else { return }
        guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true) else { return }
        let me = Bundle.main.bundleIdentifier
        displays = content.displays.map { d in
            let screen = NSScreen.screens.first { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == d.displayID }
            return DisplayOption(id: d.displayID, name: screen?.localizedName ?? "Display \(d.displayID)",
                                 frame: CGDisplayBounds(d.displayID), scale: screen?.backingScaleFactor ?? 2)
        }
        windows = content.windows
            .filter { w in
                w.isOnScreen && w.windowLayer == 0 && w.frame.width >= 160 && w.frame.height >= 120
                    && w.owningApplication?.bundleIdentifier != me && w.owningApplication != nil
            }
            .map { w in
                WindowOption(id: w.windowID, title: w.title ?? "", appName: w.owningApplication?.applicationName ?? "App",
                             bundleID: w.owningApplication?.bundleIdentifier, frame: w.frame)
            }
        if displayID == nil || !displays.contains(where: { $0.id == displayID }) { displayID = displays.first?.id }
        if windowID == nil || !windows.contains(where: { $0.id == windowID }) { windowID = windows.first?.id }
    }

    /// Fenster bevorzugen, das beim Aufruf vorne war
    func prefer(windowID id: CGWindowID?) {
        guard let id, windows.contains(where: { $0.id == id }) else { return }
        windowID = id
    }
}
