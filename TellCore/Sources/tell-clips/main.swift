import CoreGraphics
import Foundation
import TellClips
import TellCore

// tell-clips: Headless-Beleg der Clip-Pipeline ohne Bildschirm, Kamera oder Mikrofon.
//   tell-clips synth <ordner> [--seconds 6] [--trim 1.0:5.0] [--zoom] [--camera-only] [--profile point]
// Schreibt ein echtes Clip-Paket (clip.mp4 H.264/AAC, Vorschaubild, Sprachspur, Manifest) und bei --trim/--zoom share.mp4.

func usage() -> Never {
    print("Nutzung: tell-clips synth <ordner> [--seconds 6] [--trim a:b] [--zoom] [--camera-only] [--profile point|kunde|privat|genai]")
    exit(2)
}

let args = CommandLine.arguments
guard args.count >= 3, args[1] == "synth" else { usage() }
let dir = URL(fileURLWithPath: args[2], isDirectory: true)
func value(_ flag: String) -> String? {
    guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
    return args[i + 1]
}

var script = ClipSynth.Script()
script.seconds = value("--seconds").flatMap(Double.init) ?? 6
script.flashes = [1.0, script.seconds / 2, script.seconds - 1.2]
script.title = "Preis springt zurück"
if let p = value("--profile").flatMap(MeetingPrivacyProfile.init(rawValue:)) { script.profile = p }
if args.contains("--camera-only") {
    script.source = .cameraOnly
} else {
    var bubble = CameraBoxLayout(size: .medium, shape: .circle, center: CGPoint(x: 0, y: 1))
    bubble = bubble.clamped(in: CGSize(width: script.width, height: script.height))
    script.camera = bubble
    var full = bubble
    full.fullscreen = true
    var big = bubble
    big.size = .large
    big.shape = .roundedRect
    // mitten in der Aufnahme auf Kamera-Vollbild und glatt zurück, später größer und eckig
    script.cameraChanges = [(1.6, full), (2.6, bubble), (script.seconds - 2, big)]
}
script.marks = [
    (1.2, [.arrow(start: CGPoint(x: 0.55, y: 0.45), end: CGPoint(x: 0.40, y: 0.74))]),
    (2.0, [.arrow(start: CGPoint(x: 0.55, y: 0.45), end: CGPoint(x: 0.40, y: 0.74)),
           .stroke((0..<40).map { i in
               let a = Double(i) / 39 * 2 * .pi
               return CGPoint(x: 0.75 + 0.07 * cos(a), y: 0.30 + 0.1 * sin(a))
           })]),
    (script.seconds - 1.5, []),
]
script.clicks = [(1.1, CGPoint(x: 0.40, y: 0.74)), (3.0, CGPoint(x: 0.78, y: 0.30))]
script.autoZoomOnClick = args.contains("--zoom")

let store = ClipStore(root: dir, keys: KeychainJournalKey())   // derselbe Siegel-Schlüssel wie App und tell-mcp
var exitCode: Int32 = 0
do {
        let t0 = Date()
        var pkg = try await ClipSynth.record(script, store: store)
        let recordMs = Date().timeIntervalSince(t0) * 1000
        var exported: ClipExporter.Result?
        if let trim = value("--trim") {
            let parts = trim.split(separator: ":").compactMap { Double($0) }
            if parts.count == 2 {
                pkg.manifest.trim = ClipTrim(start: parts[0], end: parts[1], duration: pkg.manifest.duration)
                try store.update(pkg)
            }
        }
        if value("--trim") != nil || script.autoZoomOnClick {
            exported = try await ClipExporter.export(pkg)
        }
        let share = pkg.manifest.trimmedForShare()
        let summary: [String: Any] = [
            "package": pkg.url.path,
            "video": pkg.videoURL.path,
            "share": exported?.url.path ?? NSNull(),
            "duration": pkg.manifest.duration,
            "pixels": "\(pkg.manifest.pixelWidth)x\(pkg.manifest.pixelHeight)",
            "markers": pkg.manifest.markers.count,
            "clicks": pkg.manifest.clicks.count,
            "cameraChanges": (pkg.manifest.camera?.changes.count ?? 1) - 1,
            "allowCloudUpload": pkg.manifest.allowCloudUpload,
            "trim": [pkg.manifest.trim.start, pkg.manifest.trim.end],
            "shareMarkers": share.markers.map { ["t": $0.time, "kind": $0.kind.rawValue] },
            "recordMs": Int(recordMs),
            "zoomed": exported?.zoomed ?? false,
        ]
        let data = try JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted, .sortedKeys])
        print(String(decoding: data, as: UTF8.self))
} catch {
    print("Fehler: \(error)")
    exitCode = 1
}
exit(exitCode)
