import Foundation

/// Budgets für schwache Macs (D-022: 8-GB-M1-Air, gedrosselte CPU). Eine Stelle, rein und testbar: Speicher und
/// Wärmezustand rein, Grenzen raus.
public struct DeviceBudget: Sendable, Equatable {
    public static let gib: UInt64 = 1 << 30
    public static let mib = 1 << 20

    public var physicalMemory: UInt64
    public var thermal: ProcessInfo.ThermalState
    public var lowPower: Bool

    public init(physicalMemory: UInt64, thermal: ProcessInfo.ThermalState = .nominal, lowPower: Bool = false) {
        self.physicalMemory = physicalMemory; self.thermal = thermal; self.lowPower = lowPower
    }

    public static var current: DeviceBudget {
        let p = ProcessInfo.processInfo
        return DeviceBudget(physicalMemory: p.physicalMemory, thermal: p.thermalState, lowPower: p.isLowPowerModeEnabled)
    }

    /// 8 GB oder weniger, heiß oder Stromsparmodus
    public var isWeak: Bool { physicalMemory <= 8 * Self.gib || thermal.rawValue >= ProcessInfo.ThermalState.serious.rawValue || lowPower }

    // MARK: Bild-Cache (Clip-Poster und Filmstreifen)

    /// Byte-Grenze: 8 GB → 48 MiB, 16 GB → 96 MiB, mehr → 128 MiB
    public var frameCacheCostLimit: Int {
        if physicalMemory <= 8 * Self.gib { return 48 * Self.mib }
        if physicalMemory <= 16 * Self.gib { return 96 * Self.mib }
        return 128 * Self.mib
    }

    /// Einträge (Poster und Filmstreifen zusammen)
    public var frameCacheCountLimit: Int { physicalMemory <= 8 * Self.gib ? 64 : 160 }

    /// Echte Kosten eines entpackten Bildes (RGBA, 4 Byte je Pixel)
    public static func imageCost(width: Int, height: Int) -> Int { max(1, width) * max(1, height) * 4 }

    // MARK: Lange Politur

    /// Gesamtbudget für ein gestückeltes Langdiktat. Heiß (`.critical`): gar kein Modell, alles Stufe 0.
    public func longPolishBudgetMs(pieces: Int, pieceBudgetMs: Double) -> Double {
        if thermal == .critical { return 0 }
        let cap: Double = isWeak ? 4_000 : 8_000
        return min(cap, Double(max(1, pieces)) * pieceBudgetMs)
    }
}

/// Wann Tell die vorherige Zwischenablage nach einem ⌘V zurücklegt.
///
/// Electron-, Chromium- und Browser-Apps lesen das Pasteboard nach ⌘V verzögert (oft 200–350 ms auf schwachen Macs).
/// Kommt die alte Zwischenablage zu früh zurück, fügen sie den alten Inhalt ein. Für sie gilt deshalb mindestens
/// `slowReaderMs`, native Apps bleiben bei der Einstellung (Standard 150 ms). Zurückgelegt wird nur, wenn die
/// Zwischenablage noch Tells eigener Stand ist (`changeCount` gleich): hat der Nutzer inzwischen kopiert, bleibt das.
public enum ClipboardRestorePolicy {
    /// Mindestfenster für langsame Leser
    public static let slowReaderMs = 380
    /// mehr als das wartet Tell nie (die alte Zwischenablage soll zügig zurück sein)
    public static let maxMs = 1_000

    /// Bekannte Electron/Chromium/Browser-Apps (kleingeschrieben)
    public static let slowReaders: Set<String> = [
        // Browser
        "com.google.chrome", "com.google.chrome.canary", "com.google.chrome.beta", "company.thebrowser.browser",
        "company.thebrowser.dia", "com.brave.browser", "com.brave.browser.beta", "com.microsoft.edgemac",
        "com.operasoftware.opera", "com.vivaldi.vivaldi", "com.apple.safari", "org.mozilla.firefox", "app.zen-browser.zen",
        // Electron
        "com.tinyspeck.slackmacgap", "com.microsoft.vscode", "com.microsoft.vscodeinsiders", "com.todesktop.230313mzl4w4u92",
        "notion.id", "com.hnc.discord", "com.linear", "com.figma.desktop", "md.obsidian", "com.microsoft.teams2",
        "net.whatsapp.whatsapp", "com.spotify.client", "com.anthropic.claudefordesktop", "com.openai.chat", "com.exafunction.windsurf",
    ]

    /// Erst die Liste (billig), dann der Framework-Blick (`chromiumFramework` wird nur dann ausgewertet)
    public static func isSlowReader(bundleID: String?, chromiumFramework: @autoclosure () -> Bool) -> Bool {
        bundleID.map { slowReaders.contains($0.lowercased()) } == true || chromiumFramework()
    }

    /// Wartezeit vor dem Zurücklegen: native Apps die Einstellung, langsame Leser mindestens 380 ms (auch bei
    /// Einstellung 0, sonst fügen sie die alte Zwischenablage ein), nie über 1 s.
    public static func delayMs(setting: Int, bundleID: String?, chromiumFramework: @autoclosure () -> Bool) -> Int {
        let base = min(max(0, setting), maxMs)
        guard isSlowReader(bundleID: bundleID, chromiumFramework: chromiumFramework()) else { return base }
        return max(base, slowReaderMs)
    }

    /// Nur zurücklegen, wenn die Zwischenablage noch genau Tells Stand ist
    public static func shouldRestore(currentChangeCount: Int, ours: Int) -> Bool { ours >= 0 && currentChangeCount == ours }
}
