#if os(macOS)
import Foundation
import Testing
@testable import TellCore

/// Tests und Dev-Builds kommen nie an den echten Datenordner, das ausgelieferte Tell immer.
/// Anlass: Ein Testlauf überschrieb die Sperrliste in `mcp-access.json`.
struct TellHomeTests {
    private let real = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/SuperWispr").path

    @Test func testProcessNeverGetsTheRealFolder() {
        #expect(!TellHome.isShipped)
        #expect(!TellHome.url.path.hasPrefix(real))
        let own = TellHome.enclosingBundleID(of: TellHome.executablePath())
        let home = TellHome.resolve(environment: [:], bundleID: own)
        #expect(home.path != real && home.path.hasPrefix(FileManager.default.temporaryDirectory.path))
        #expect(TellHome.resolve(environment: [:], bundleID: own) == home, "ein Ordner je Prozess")
    }

    @Test(arguments: [nil, "com.apple.dt.Xcode", "de.lucaschweigmann.superwispr", "app.usetell.Tell.test", "app.usetell.tell"])
    func onlyTheShippedBundleGetsTheRealFolder(bundleID: String?) {
        #expect(TellHome.resolve(environment: [:], bundleID: bundleID).path != real)
        for path in [real, real + "/data", real.lowercased(), real + "/../SuperWispr"] {
            let home = TellHome.resolve(environment: ["SUPERWISPR_HOME": path], bundleID: bundleID).path
            #expect(!home.lowercased().hasPrefix(real.lowercased()), "\(path)")
        }
        #expect(TellHome.resolve(environment: ["SUPERWISPR_HOME": "/tmp/eigen"], bundleID: bundleID).path == "/tmp/eigen")
    }

    /// App, `tell-mcp`, `tell` im Bundle und der Symlink in `~/.local/bin` gehören zum ausgelieferten Tell.
    @Test func shippedAppAndHelpersKeepTheRealFolder() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("tellhome-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: dir) }
        let contents = dir.appendingPathComponent("Tell.app/Contents")
        for sub in ["MacOS", "Helpers"] { try fm.createDirectory(at: contents.appendingPathComponent(sub), withIntermediateDirectories: true) }
        let info = ["CFBundleIdentifier": "app.usetell.Tell", "CFBundleExecutable": "Tell", "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: contents.appendingPathComponent("Info.plist"))
        for file in ["MacOS/Tell", "Helpers/tell-mcp"] { try Data().write(to: contents.appendingPathComponent(file)) }
        try fm.createSymbolicLink(atPath: contents.appendingPathComponent("Helpers/tell").path, withDestinationPath: "../MacOS/Tell")
        let link = dir.appendingPathComponent("tell")
        try fm.createSymbolicLink(at: link, withDestinationURL: contents.appendingPathComponent("Helpers/tell"))
        for exe in [contents.appendingPathComponent("MacOS/Tell"), contents.appendingPathComponent("Helpers/tell-mcp"),
                    contents.appendingPathComponent("Helpers/tell"), link] {
            let id = TellHome.enclosingBundleID(of: exe.path)
            #expect(TellHome.resolve(environment: [:], bundleID: id).path == real, "\(exe.lastPathComponent)")
            #expect(TellHome.resolve(environment: ["SUPERWISPR_HOME": "/tmp/eigen"], bundleID: id).path == "/tmp/eigen")
        }
    }
}
#endif
