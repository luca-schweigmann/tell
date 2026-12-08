// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SuperWispr",
    platforms: [.macOS(.v14)],
    dependencies: [
        // Parakeet TDT v3 auf der Neural Engine (CoreML), ~55 MB RAM statt 1,6 GB in MLX
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.3"),
        // Auto-Update; startet nur im öffentlichen Build mit Feed und EdDSA-Schlüssel (Updater.swift)
        .package(url: "https://github.com/sparkle-project/Sparkle.git", exact: "2.10.1"),
        // AppKit-freier Kern (auch für Tell iOS und Tell Meetings)
        .package(path: "../TellCore"),
    ],
    targets: [
        .executableTarget(
            name: "SuperWispr",
            dependencies: [
                .product(name: "FluidAudio", package: "FluidAudio"),
                .product(name: "Sparkle", package: "Sparkle"),
                .product(name: "TellCore", package: "TellCore"),
                .product(name: "TellMeetings", package: "TellCore"),
                .product(name: "TellMCP", package: "TellCore"),
                // Geräte-Sync (opt-in, E2EE, 12 Wörter): Tell Relay, eigener Ordner, Bonjour im WLAN
                .product(name: "TellSync", package: "TellCore"),
                .product(name: "TellClips", package: "TellCore"),
            ],
            path: "Sources/SuperWispr"
        )
    ],
    swiftLanguageModes: [.v6]
)
