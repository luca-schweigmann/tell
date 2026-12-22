// swift-tools-version: 6.0
import PackageDescription

// TellCore: AppKit-freier Kern für Tell Mac, Tell iOS und Tell Meetings.
// - TellCore      Text-Nachbearbeitung, Guards, Glossar, Modi, Sprach-Gate, Spool/WAV, Privacy-Profile (nur Foundation/Accelerate)
// - TellMeetings  Meeting-Modell, Einwilligung (§ 201 StGB), Hybrid-Notizen, NumberGuard, Granola-kompatibler Export,
//                 Zwei-Spur-Aufnahme (nur macOS 14.2+: CoreAudio Process Tap + AVAudioEngine), Suche
// - TellMCP       lokaler MCP-Server (stdio, JSON-RPC 2.0) für Agents: Meetings und Clips, Privacy-Guard für POINT/Kunde
// - TellSync      Ende-zu-Ende-verschlüsselter Geräte-Sync (D-017, Zero-Knowledge, 12 Wörter, Transport austauschbar):
//                 Replikat-Speicher, Tell Relay, BYO S3/R2/WebDAV/Ordner, Bonjour-Peer im LAN; kein iCloud (Foundation, CryptoKit, Network)
// - TellClips     Clips („wie Loom, nur besser“, D-012): Datenmodell, Geometrie, Kamera-Box, Auto-Zoom, Mixer,
//                 CoreImage/Metal-Compositor, AVAssetWriter H.264/AAC, Clip-Pakete, Trim-Export (ohne ScreenCaptureKit)
let package = Package(
    name: "TellCore",
    platforms: [.macOS(.v14), .iOS(.v18)],
    products: [
        .library(name: "TellCore", targets: ["TellCore"]),
        .library(name: "TellMeetings", targets: ["TellMeetings"]),
        .library(name: "TellMCP", targets: ["TellMCP"]),
        .library(name: "TellSync", targets: ["TellSync"]),
        .library(name: "TellClips", targets: ["TellClips"]),
        .executable(name: "tell-meetings", targets: ["tell-meetings"]),
        .executable(name: "tell-mcp", targets: ["tell-mcp"]),
        .executable(name: "tell-text", targets: ["tell-text"]),
        .executable(name: "tell-clips", targets: ["tell-clips"]),
    ],
    targets: [
        .target(name: "TellCore", path: "Sources/TellCore"),
        .target(name: "TellMeetings", dependencies: ["TellCore"], path: "Sources/TellMeetings"),
        .target(name: "TellMCP", dependencies: ["TellMeetings", "TellCore", "TellClips", "TellSync"], path: "Sources/TellMCP"),
        .target(name: "TellSync", dependencies: ["TellCore"], path: "Sources/TellSync"),
        .target(name: "TellClips", dependencies: ["TellCore"], path: "Sources/TellClips"),
        .executableTarget(name: "tell-clips", dependencies: ["TellClips", "TellCore"], path: "Sources/tell-clips"),
        .executableTarget(name: "tell-meetings", dependencies: ["TellMeetings", "TellCore", "TellMCP"], path: "Sources/tell-meetings"),
        .executableTarget(name: "tell-mcp", dependencies: ["TellMCP", "TellMeetings", "TellCore", "TellClips"], path: "Sources/tell-mcp"),
        // Paritäts- und Tempo-Messung der nativen Nachbearbeitung über JSONL (Release-Gate bench/real/run_native.sh, docs/native-swift.md)
        .executableTarget(name: "tell-text", dependencies: ["TellCore"], path: "Sources/tell-text"),
        .testTarget(name: "TellCoreTests", dependencies: ["TellCore"], path: "Tests/TellCoreTests", exclude: ["Fixtures"]),
        .testTarget(name: "TellMeetingsTests", dependencies: ["TellMeetings", "TellCore"], path: "Tests/TellMeetingsTests"),
        .testTarget(name: "TellMCPTests", dependencies: ["TellMCP", "TellMeetings", "TellCore", "TellClips", "TellSync"], path: "Tests/TellMCPTests"),
        // TellMeetings nur für den opt-in Live-Relay-E2E (Meeting-Modell, echte lokale Synthese)
        .testTarget(name: "TellSyncTests", dependencies: ["TellSync", "TellMeetings", "TellCore"], path: "Tests/TellSyncTests"),
        .testTarget(name: "TellClipsTests", dependencies: ["TellClips", "TellCore"], path: "Tests/TellClipsTests"),
    ],
    swiftLanguageModes: [.v6]
)
