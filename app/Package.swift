// swift-tools-version: 6.0
import PackageDescription
import Foundation

let package = Package(
    name: "SuperWispr",
    platforms: [.macOS(.v14)],
    dependencies: [
        // Parakeet TDT v3 auf der Neural Engine (CoreML), ~55 MB RAM statt 1,6 GB in MLX
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.8"),
        // Auto-Update; startet nur im öffentlichen Build mit Feed und EdDSA-Schlüssel (Updater.swift)
        .package(url: "https://github.com/sparkle-project/Sparkle.git", exact: "2.11.0"),
        // AppKit-freier Kern (auch für Tell iOS und Tell Meetings)
        .package(path: "../TellCore"),
    ],
    targets: [
        // Cohere Transcribe 2.0 Nano auf Metal, vendored (MIT, Resources/Licenses/CohereMetal-LICENSE.txt) aus
        // github.com/bradleyfarquharson/cohere-metal, Commit 03ee5b8c0597c8bd414875944ddacbac96985d58 (nur das
        // Bibliotheks-Target ohne die Bench-/Kalibrier-Dateien Probe, Engine+Calibrate und Audio, ohne die Beam-Suche und
        // ohne den ultrakompakten Modus). Änderungen:
        // Kernel-Quellen über `KernelSource` statt `Bundle.module`, macOS-15-Guard in `NeuralEncoder`,
        // zwei Fehlertexte sagen „ANE“ (Design-Lint), Tokenmaske für erlaubte Schriften (`allowedScripts`, `TOKEN_MASK`)
        // nach der Regel aus TellCore.
        // Die Metal-4-Kernel laufen ab macOS 26 (`GPU.init` prüft), das Paket baut weiter für macOS 14.
        .target(
            name: "CohereMetal",
            dependencies: [.product(name: "TellCore", package: "TellCore")],
            path: "Sources/CohereMetal",
            resources: [.copy("Kernels.metal"), .copy("Alignment.metal")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "SuperWispr",
            dependencies: [
                "CohereMetal",
                .product(name: "FluidAudio", package: "FluidAudio"),
                .product(name: "Sparkle", package: "Sparkle"),
                .product(name: "TellCore", package: "TellCore"),
                .product(name: "TellMeetings", package: "TellCore"),
                .product(name: "TellMCP", package: "TellCore"),
                // Geräte-Sync (opt-in, E2EE, 12 Wörter): Tell Relay, eigener Ordner, Bonjour im WLAN
                .product(name: "TellSync", package: "TellCore"),
                .product(name: "TellClips", package: "TellCore"),
            ],
            path: "Sources/SuperWispr",
            swiftSettings: ProcessInfo.processInfo.environment["TELL_DEV_TOOLS"] == "1" ? [.define("TELL_DEV")] : []
        ),
        .testTarget(name: "SuperWisprTests", dependencies: ["SuperWispr"])
    ],
    swiftLanguageModes: [.v6]
)
