import Foundation

/// Tell: where the `.metal` sources are. `Bundle.module` traps with `fatalError` when the resource bundle is missing,
/// and inside an `.app` it only looks at the bundle's root folder (not signable) and at the build folder of the machine
/// that compiled it. Tell ships the bundle in `Contents/Resources` and reports a missing one as an ordinary error, so
/// the caller can fall back to another recognizer.
public enum KernelSource {
    static let bundleName = "SuperWispr_CohereMetal.bundle"

    /// `Contents/Resources` of the app, or the folder of the executable (`swift build` and `swift test` output).
    public static func url(_ name: String) -> URL? {
        let bases = [Bundle.main.resourceURL, Bundle.main.executableURL?.deletingLastPathComponent()]
        for base in bases.compactMap({ $0 }) {
            let bundle = base.appendingPathComponent(bundleName, isDirectory: true)
            for url in [bundle.appendingPathComponent("\(name).metal"),
                        bundle.appendingPathComponent("Contents/Resources/\(name).metal")]
            where FileManager.default.fileExists(atPath: url.path) {
                return url
            }
        }
        return nil
    }
}
