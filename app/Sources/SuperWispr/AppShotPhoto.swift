import AppKit
import CoreGraphics
import ScreenCaptureKit

/// Ein Foto im Speicher. Rohpixel kommen nie auf die Platte: gesichert wird erst das fertig verpixelte Bild.
struct AppShotPhoto: @unchecked Sendable {
    var image: CGImage
    /// Aufgenommene Fläche in globalen CG-Koordinaten (oben links)
    var bounds: CGRect
    /// true = einzelnes Fenster, false = Bildschirm
    var isWindow: Bool

    enum Failure: Error, Equatable, Sendable {
        case denied, excluded, secure, unreadable, failed(String)

        var reason: String {
            switch self {
            case .secure: "Passwortfeld"
            case .unreadable: "Feld nicht lesbar"
            case .excluded: "ausgeschlossene App"
            case .denied: "Freigabe fehlt"
            case .failed: "Foto fehlgeschlagen"
            }
        }
    }

    struct Target: Sendable {
        var window: CGWindowID?
        var display: CGRect?
        /// Lage des Fensters beim Auslösen, für Rahmen und Kontext, bevor das Foto da ist
        var windowBounds: CGRect?
        var bounds: CGRect? { windowBounds ?? display }
    }

    struct Filter {
        let ownPID: pid_t
        let excluded: [String]
        let ownWindows: Set<CGWindowID>

        func excludesApp(pid: pid_t, bundleID: String) -> Bool {
            pid == ownPID || Settings.isExcluded(bundleID, in: excluded)
        }

        func includesOwnWindow(pid: pid_t, bundleID: String, id: CGWindowID, layer: Int) -> Bool {
            pid == ownPID && layer == 0 && ownWindows.contains(id) && !Settings.isExcluded(bundleID, in: excluded)
        }
    }

    static let timeoutMs: Double = 4_000

    /// Für jedes Foto neu filtern, damit auch gerade geöffnete ausgeschlossene Apps fehlen.
    /// Vom Tell-Prozess dürfen nur reguläre Fenster ins Bild.
    static func take(_ target: Target, excluded: [String],
                     preflight: @Sendable () -> Bool = { CGPreflightScreenCaptureAccess() }) async -> Result<AppShotPhoto, Failure> {
        guard preflight() else { return .failure(.denied) }
        let r = await LocalSTT.withBudget(ms: timeoutMs) { await capture(target, excluded: excluded) }
        if case .done(let out) = r { return out }
        return .failure(.failed("Bildschirmaufnahme antwortet nicht"))
    }

    private static func capture(_ target: Target, excluded: [String]) async -> Result<AppShotPhoto, Failure> {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let policy = Filter(ownPID: getpid(), excluded: excluded, ownWindows: await ContextCapture.ownWindowIDs)
            func visibleTellWindow(_ w: SCWindow) -> Bool {
                guard let app = w.owningApplication else { return false }
                return policy.includesOwnWindow(pid: app.processID, bundleID: app.bundleIdentifier, id: w.windowID, layer: w.windowLayer)
            }
            if let id = target.window, let w = content.windows.first(where: { $0.windowID == id }) {
                guard let app = w.owningApplication, !Settings.isExcluded(app.bundleIdentifier, in: excluded),
                      app.processID != policy.ownPID || visibleTellWindow(w) else { return .failure(.excluded) }
                let filter = SCContentFilter(desktopIndependentWindow: w)
                if let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config(filter, w.frame.size)) {
                    return .success(AppShotPhoto(image: image, bounds: w.frame, isWindow: true))
                }
            }
            // Fenster weg oder kein Fenster gewünscht: der Bildschirm
            let rect = target.display
            guard let display = content.displays.first(where: { d in rect.map { d.frame.contains(CGPoint(x: $0.midX, y: $0.midY)) } ?? false })
                    ?? content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else {
                return .failure(.failed("Kein Bildschirm"))
            }
            let hidden = content.applications.filter { policy.excludesApp(pid: $0.processID, bundleID: $0.bundleIdentifier) }
            let visible = content.windows.filter(visibleTellWindow)
            // Auch beim Fenster-Fallback und bei einer fremden Vordergrund-App
            // können Tell-Fenster auf dem tatsächlich aufgenommenen Display liegen.
            for window in visible where window.frame.intersects(display.frame) {
                let check = await ContextCapture.OwnWindows.walk(visible: display.frame, wantsText: false, windowID: window.windowID)
                if check.secure { return .failure(.secure) }
            }
            let filter = SCContentFilter(display: display, excludingApplications: hidden, exceptingWindows: visible)
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config(filter, display.frame.size))
            return .success(AppShotPhoto(image: image, bounds: display.frame, isWindow: false))
        } catch {
            return .failure(CGPreflightScreenCaptureAccess() ? .failed(error.localizedDescription) : .denied)
        }
    }

    private static func config(_ filter: SCContentFilter, _ size: CGSize) -> SCStreamConfiguration {
        let c = SCStreamConfiguration()
        let scale = CGFloat(filter.pointPixelScale)
        c.width = max(1, Int((size.width * scale).rounded()))
        c.height = max(1, Int((size.height * scale).rounded()))
        c.showsCursor = false
        c.captureResolution = .best
        c.ignoreShadowsSingleWindow = true
        c.scalesToFit = false
        return c
    }

    /// Fast dasselbe Bild? Grob verkleinert verglichen, für den automatischen Endzustand.
    func looksLike(_ other: AppShotPhoto) -> Bool {
        guard image.width == other.image.width, image.height == other.image.height,
              let a = Self.thumbprint(image), let b = Self.thumbprint(other.image) else { return false }
        let changed = zip(a, b).filter { abs(Int($0) - Int($1)) > 10 }.count
        return changed * 200 < a.count   // unter 0,5 %
    }

    private static func thumbprint(_ image: CGImage) -> [UInt8]? {
        let w = 96, h = 64
        var px = [UInt8](repeating: 0, count: w * h)
        let ok = px.withUnsafeMutableBytes { buf -> Bool in
            guard let c = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            c.interpolationQuality = .medium
            c.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return ok ? px : nil
    }

    /// Dasselbe Bild als PNG im Speicher, entpackt erst beim Zeichnen. Verlustfrei.
    func packed() -> AppShotPhoto? {
        guard let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]),
              let source = CGImageSourceCreateWithData(png as CFData, nil),
              let small = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        return AppShotPhoto(image: small, bounds: bounds, isWindow: isWindow)
    }

    func thumbnail(width: CGFloat) -> CGImage? {
        let w = Int(width), h = max(1, Int(width * CGFloat(image.height) / CGFloat(max(1, image.width))))
        guard let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        c.interpolationQuality = .medium
        c.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return c.makeImage()
    }
}

extension FieldSafety {
    var photoBlock: AppShotPhoto.Failure? {
        switch self {
        case .safe: nil
        case .sensitive: .secure
        case .unreadable: .unreadable
        }
    }
}
