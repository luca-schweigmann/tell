import AppKit
import Darwin

// Geschlossene Subprozess-Pipes (z. B. t3-CLI) dürfen die App nie per SIGPIPE beenden.
signal(SIGPIPE, SIG_IGN)

let args = CommandLine.arguments

if TellCLI.isInvocation(args) {
    // D-014: `tell` CLI (Symlink `tell` oder Unterbefehl): headless, kein Fenster, kein NSApplication
    let words = Array(args.dropFirst())
    if words.first(where: { $0 != "--json" }) == "transcribe", !words.contains("--help"), !words.contains("-h") {
        Task { @MainActor in
            var env = TellCLI.Env.live()
            // Keep model diagnostics out of the machine-readable result.
            let output = FileHandle(fileDescriptor: dup(STDOUT_FILENO), closeOnDealloc: true)
            dup2(STDERR_FILENO, STDOUT_FILENO)
            env.stdout = { output.write(Data(($0 + "\n").utf8)) }
            exit(await TellCLI.transcribe(words, env: env))
        }
        dispatchMain()
    }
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
