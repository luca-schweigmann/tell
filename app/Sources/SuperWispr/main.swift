import AppKit
import Darwin

// Geschlossene Subprozess-Pipes (z. B. t3-CLI) dürfen die App nie per SIGPIPE beenden.
signal(SIGPIPE, SIG_IGN)

let args = CommandLine.arguments

if TellCLI.isInvocation(args) {
    // D-014: `tell` CLI (Symlink `tell` oder Unterbefehl): headless, kein Fenster, kein NSApplication
    exit(MainActor.assumeIsolated { TellCLI.main(args) })
}
#if DEBUG || TELL_DEV
#if DEBUG
if Bundle.main.bundleIdentifier == "dev.tell.GlassProduct" { GlassLab.run() }
#endif
DevCommands.run(args)
#endif

// CoreAudio baut beim ersten Zugriff die Geräteliste auf. Das kann schon parallel zu AppKit laufen.
DispatchQueue.global(qos: .userInitiated).async { _ = AudioDevices.hardwareSnapshot() }
let app = NSApplication.shared
let controller = AppController()
app.delegate = controller
app.setActivationPolicy(.accessory)
app.run()
