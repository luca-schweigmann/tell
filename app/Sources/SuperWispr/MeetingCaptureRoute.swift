import CoreAudio
import Foundation
import TellMeetings

/// Hüllt die echte `DualTrackCapture`-Mikrospur (AVAudioEngine öffnet den Systemstandard-Eingang) in den
/// gemeinsamen `CaptureRoute`-Entscheider. Für die Dauer des Meetings wird der System-Eingang auf das gewählte
/// Gerät (z. B. USB oder Built-in statt AirPods) umgestellt und danach wieder zurückgelegt. So bleibt die
/// AirPods-Ausgabe im Stereo-Profil (A2DP), statt ins Telefonprofil (HFP) zu fallen.
final class RoutedMeetingCapture: MeetingCapture, @unchecked Sendable {
    private let inner: any MeetingCapture
    private let route: AudioDevices.Choice
    private let lock = NSLock()
    private var appliedID: AudioDeviceID?
    private var restoreID: AudioDeviceID?

    init(inner: any MeetingCapture, route: AudioDevices.Choice) {
        self.inner = inner
        self.route = route
    }

    deinit { restoreDefaultIfNeeded() }

    var markers: [TimelineMarker] { inner.markers }
    var systemUnavailableReason: String? { inner.systemUnavailableReason }
    var onRouteEvent: (@Sendable (CaptureRouteEvent) -> Void)? {
        get { inner.onRouteEvent }
        set { inner.onRouteEvent = newValue }
    }

    func start(session: MeetingSessionState) throws {
        applyRouteToSystemDefault()
        do {
            try inner.start(session: session)
        } catch {
            restoreDefaultIfNeeded()
            throw error
        }
    }

    func restartStalledTrack(_ track: CaptureRouteEvent.Track) {
        inner.restartStalledTrack(track)
    }

    func stop() {
        inner.stop()
        restoreDefaultIfNeeded()
    }

    /// Setzt den CoreAudio-Systemeingang nur, wenn die gemeinsame Entscheidung ein anderes Gerät verlangt.
    private func applyRouteToSystemDefault() {
        guard let target = route.device?.id else { return }
        lock.lock()
        defer { lock.unlock() }
        guard restoreID == nil else { return }
        let current = CaptureRoute.systemDefaultDeviceID()
        guard current != target else { return }
        if CaptureRoute.setSystemDefaultInput(target) == noErr {
            appliedID = target
            restoreID = current
        }
    }

    /// Stellt den früheren Systemeingang nur wieder her, wenn er noch von uns gesetzt ist (nie eine manuelle
    /// Nutzeränderung während des Meetings überschreiben).
    private func restoreDefaultIfNeeded() {
        lock.lock()
        let previous = restoreID
        let applied = appliedID
        restoreID = nil
        appliedID = nil
        lock.unlock()
        guard let previous, let applied, CaptureRoute.systemDefaultDeviceID() == applied else { return }
        CaptureRoute.setSystemDefaultInput(previous)
    }
}
