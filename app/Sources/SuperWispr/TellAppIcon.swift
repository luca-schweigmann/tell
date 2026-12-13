import AppKit
import SwiftUI

/// Das eine echte Tell-App-Icon für das Onboarding (Schritt 1, die Miniatur in Schritt 2 und Schritt 4).
/// Im fertigen `.app` das Bundle-Icon (`NSApplication.shared.applicationIconImage`, bringt Rand und Schatten mit);
/// headless und im Entwickler-Build `app/Resources/AppIcon-master-1024.png` in der macOS-Squircle-Maske
/// (Inhalt 824 von 1024 pt, Eckradius 185,4 pt wie die Apple-Icon-Vorlage). Nie nachgezeichnet.
enum TellAppIconSource {
    static let masterPath = "Resources/AppIcon-master-1024.png"
    /// Anteil der Icon-Fläche am Raster (macOS-Vorlage: 824 von 1024)
    static let contentRatio: CGFloat = 824.0 / 1024.0
    /// Eckradius relativ zur Icon-Fläche (185,4 von 824)
    static let cornerRatio: CGFloat = 185.4 / 824.0

    /// Läuft Tell als echtes App-Paket?
    static var inBundle: Bool { Bundle.main.bundleURL.pathExtension == "app" }

    /// Bundle-Icon der laufenden App (nil außerhalb eines App-Pakets)
    @MainActor static var bundleIcon: NSImage? { inBundle ? NSApplication.shared.applicationIconImage : nil }

    /// Master-PNG aus dem Checkout (einmal geladen)
    #if DEBUG || TELL_DEV
    @MainActor static let master: NSImage? = DevCheckout.app.flatMap {
        NSImage(contentsOf: $0.appendingPathComponent(masterPath))
    }
    #else
    @MainActor static let master: NSImage? = nil
    #endif
}

/// Anzeige des echten App-Icons in einer quadratischen Rasterfläche `size` (wie Finder und Dock). Jeder Pfad skaliert
/// das Bild ausdrücklich (`resizable` + `aspectRatio(.fit)`), rahmt es auf `size` und schneidet ab: im echten `.app`
/// bringt `applicationIconImage` 128 pt und mehr mit, das darf nie über Titel und Nachbarzeilen laufen.
struct TellAppIcon: View {
    var size: CGFloat

    var body: some View {
        Group {
            if let bundle = TellAppIconSource.bundleIcon {
                Image(nsImage: bundle).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
                    .frame(width: size, height: size)
                    .clipped()
            } else if let master = TellAppIconSource.master {
                let inner = size * TellAppIconSource.contentRatio
                let shape = RoundedRectangle(cornerRadius: inner * TellAppIconSource.cornerRatio, style: .continuous)
                Image(nsImage: master)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: inner, height: inner)
                    .clipShape(shape)
                    .overlay(shape.strokeBorder(Color.white.opacity(0.18), lineWidth: max(0.5, inner / 160)))
                    .shadow(color: .black.opacity(0.28), radius: inner / 40, y: inner / 80)
                    .shadow(color: .black.opacity(0.18), radius: inner / 12, y: inner / 28)
                    .frame(width: size, height: size)
            } else {
                Image(nsImage: NSApplication.shared.applicationIconImage).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
                    .frame(width: size, height: size)
                    .clipped()
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
