import Foundation

/// Datenordner von Tell, plattformunabhängig. macOS: `~/Library/Application Support/SuperWispr/` (interne SSD, nie eine
/// externe Platte). iOS: Application Support im App-Container. Override auf beiden: `SUPERWISPR_HOME` (Selftests, Benches).
/// Modell- und Daemon-Pfade bleiben in der Mac-App (`SuperWisprHome`), weil sie FluidAudio bzw. Python kennen.
///
/// Den echten Ordner bekommt auf dem Mac nur das ausgelieferte Tell (Programm im Bundle `app.usetell.Tell`, also auch `tell`
/// und `tell-mcp`). Tests und Werkzeuge schreiben in einen Temp-Ordner je Prozess, „Tell Dev“ in einen eigenen, der bleibt.
public enum TellHome {
    public static var url: URL {
        let environment = ProcessInfo.processInfo.environment
        #if os(macOS)
        return resolve(environment: environment, bundleID: bundleID)
        #else
        if let home = override(environment) { return home }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return base.appendingPathComponent("Tell", isDirectory: true)
        #endif
    }

    private static func override(_ environment: [String: String]) -> URL? {
        guard let path = environment["SUPERWISPR_HOME"], !path.isEmpty else { return nil }
        return URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
    }

    #if os(macOS)
    static let shippedBundleID = "app.usetell.Tell"
    /// Selbst gebaute Apps (`build-app.sh`, Testlauf von `package-dmg.sh`): ihre Diktate müssen einen Neustart überstehen
    static let devBundleIDs: Set<String> = ["de.lucaschweigmann.superwispr", "app.usetell.Tell.test"]

    /// true nur im ausgelieferten Tell samt Helfern
    public static var isShipped: Bool { bundleID == shippedBundleID }

    private static let bundleID = enclosingBundleID(of: executablePath())
    private static var support: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
    }
    static var shippedURL: URL { support.appendingPathComponent("SuperWispr", isDirectory: true) }

    static func resolve(environment: [String: String], bundleID: String?) -> URL {
        let shipped = bundleID == shippedBundleID
        // Auch ein ausdrücklich gesetzter Pfad führt Tests und Dev-Builds nicht in den echten Ordner.
        if let home = override(environment), shipped || !isInside(home, shippedURL) { return home }
        if shipped { return shippedURL }
        if let bundleID, devBundleIDs.contains(bundleID) { return support.appendingPathComponent("Tell Dev", isDirectory: true) }
        return temporary
    }

    private static let temporary: URL = {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tell-isoliert-\(UUID().uuidString)", isDirectory: true)
        FileHandle.standardError.write(Data("Tell-Test oder Dev-Werkzeug: Daten liegen in \(url.path). Eigener Ordner: SUPERWISPR_HOME=<leerer Ordner>.\n".utf8))
        return url
    }()

    /// Groß/Klein zählt nicht (APFS), Symlinks werden aufgelöst
    private static func isInside(_ url: URL, _ root: URL) -> Bool {
        func path(_ u: URL) -> String { u.standardizedFileURL.resolvingSymlinksInPath().path.lowercased() }
        return (path(url) + "/").hasPrefix(path(root) + "/")
    }

    /// Echter Pfad des laufenden Binaries (Symlinks wie `~/.local/bin/tell` aufgelöst)
    public static func executablePath() -> String {
        var size: UInt32 = 4096
        var buf = [CChar](repeating: 0, count: Int(size))
        guard _NSGetExecutablePath(&buf, &size) == 0 else { return CommandLine.arguments.first ?? "tell" }
        return URL(fileURLWithPath: String(cString: buf)).resolvingSymlinksInPath().path
    }

    /// `.app`-Ordner, in dem das Binary liegt (nil im Entwickler-Build)
    public static func enclosingApp(_ executable: String) -> URL? {
        var u = URL(fileURLWithPath: executable)
        while u.path != "/" && !u.path.isEmpty {
            if u.pathExtension == "app" { return u }
            u = u.deletingLastPathComponent()
        }
        return nil
    }

    static func enclosingBundleID(of executable: String) -> String? {
        enclosingApp(URL(fileURLWithPath: executable).resolvingSymlinksInPath().path).flatMap { Bundle(url: $0)?.bundleIdentifier }
    }
    #endif
}
