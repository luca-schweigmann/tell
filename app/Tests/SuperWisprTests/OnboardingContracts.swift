@testable import SuperWispr
import AppKit
import CoreGraphics
import Foundation
import TellCore
@MainActor
enum OnboardingContracts {
    static func run(report: (String, Bool, String) -> Void) async {
        autoAdvance(report)
        warmup(report)
        airPods(report)
        keys(report)
        await mauritz(report)
    }

    private static func autoAdvance(_ report: (String, Bool, String) -> Void) {
        // Freigabe kommt, während Schritt 2 sichtbar ist: Haken, nach 0,6 s weiter zu Schritt 3
        var f = OnboardingFlow(step: .permissions)
        let seen = f.observe(accessibility: false, now: 0)
        let began = f.observe(accessibility: true, now: 1.0)
        let early = f.tick(now: 1.3)
        let late = f.tick(now: 1.0 + OnboardingFlow.confirmDelay)
        let flowOK = !seen && began && !early && late && f.step == .key && !f.isConfirming

        report("Freigabe erkannt", flowOK, "")
        // Schon erlaubt beim Ankommen: kein Sprung
        var g = OnboardingFlow(step: .permissions)
        let already = g.observe(accessibility: true, now: 0)
        let stay = !already && !g.tick(now: 5) && g.step == .permissions

        // Freigabe wieder entzogen während der Bestätigung: kein Weiter
        var h = OnboardingFlow(step: .permissions)
        h.observe(accessibility: false, now: 0); h.observe(accessibility: true, now: 1); h.observe(accessibility: false, now: 1.2)
        let revoked = !h.tick(now: 2) && h.step == .permissions && !h.isConfirming

        report("Entzug während der Bestätigung", revoked, "")
        // Anderer Schritt: Freigabe-Takte bewirken nichts; Start beim ersten fehlenden Pflicht-Recht
        var w = OnboardingFlow(step: .welcome)
        w.observe(accessibility: false, now: 0)
        let other = !w.observe(accessibility: true, now: 1) && !w.tick(now: 3) && w.step == .welcome
        let start = OnboardingStep.start(mic: false, accessibility: false) == .welcome
            && OnboardingStep.start(mic: true, accessibility: false) == .permissions
            && OnboardingStep.start(mic: true, accessibility: true) == .welcome
        report("Onboarding Auto-Weiter: Haken bei neuer Freigabe, nach 0,6 s Schritt 3, kein Sprung wenn schon erlaubt, Abbruch bei Entzug, Takt 0,4 s",
               flowOK && stay && revoked && other && start && OnboardingFlow.pollInterval == 0.4 && OnboardingFlow.confirmDelay == 0.6,
               "weiter=\(flowOK) bleibt=\(stay) entzogen=\(revoked) andererSchritt=\(other) start=\(start)")
    }

    private static func warmup(_ report: (String, Bool, String) -> Void) {
        let e0 = OnboardingWarmup.estimate(elapsed: 0), e38 = OnboardingWarmup.estimate(elapsed: 38)
        let e120 = OnboardingWarmup.estimate(elapsed: 600)
        let mono = stride(from: 0.0, through: 60, by: 1).map(OnboardingWarmup.estimate).adjacentPairs().allSatisfy { $0 < $1 }
        let phases = OnboardingWarmup.phase(ready: true, loading: true, download: 0.3, elapsed: 5) == .ready
            && OnboardingWarmup.phase(ready: false, loading: true, download: 0.42, elapsed: 5) == .downloading(0.42)
            && OnboardingWarmup.phase(ready: false, loading: true, download: nil, elapsed: 0) == .preparing(0)
            && OnboardingWarmup.phase(ready: false, loading: false, download: nil, elapsed: 0) == .waiting
        report("Onboarding Modell-Vorbereitung: Schätzung steigt ruhig (38 s ≈ 0,9, nie voll vor bereit), Download vor Vorbereitung, bereit gewinnt",
               e0 == 0 && e38 > 0.85 && e38 < 0.95 && e120 < 0.951 && mono && phases,
               String(format: "0 s %.2f, 38 s %.2f, 10 min %.3f", e0, e38, e120))
    }

    private static func airPods(_ report: (String, Bool, String) -> Void) {
        let airpods = AudioDevices.Device(id: 81, uid: "AirPods-UID", name: "AirPods Pro von Alex", bluetooth: true, transport: .bluetooth)
        let mac = AudioDevices.Device(id: 90, uid: "BuiltIn-UID", name: "MacBook Pro-Mikrofon", bluetooth: false, transport: .builtIn)
        let rode = AudioDevices.Device(id: 70, uid: "RODE-UID", name: "RØDE PodMic USB", bluetooth: false, transport: .usb)
        let avoided = AirPodsGuard.avoided(preferredUID: "", systemDefault: airpods, devices: [airpods, rode, mac], enabled: true)
        let used = AudioDevices.resolve(preferredUID: "", devices: [airpods, rode, mac], systemDefault: airpods, avoidBluetooth: true).device
        let chosen = AirPodsGuard.avoided(preferredUID: rode.uid, systemDefault: airpods, devices: [airpods, rode, mac], enabled: true)
        let wired = AirPodsGuard.avoided(preferredUID: nil, systemDefault: rode, devices: [airpods, rode, mac], enabled: true)
        let off = AirPodsGuard.avoided(preferredUID: "", systemDefault: airpods, devices: [airpods, rode, mac], enabled: false)
        let onlyBT = AirPodsGuard.avoided(preferredUID: "", systemDefault: airpods, devices: [airpods], enabled: true)
        report("Bluetooth vermeiden", avoided == airpods && used == rode, "")
        report("Eigene Auswahl respektieren", chosen == nil && wired == nil, "")
        report("Bluetooth ohne Alternative", off == nil && onlyBT == nil, "")
    }
    private static func keys(_ report: (String, Bool, String) -> Void) {
        let cmd = CGEventFlags.maskCommand.rawValue
        let base = TriggerConfig()
        let opt = OnboardingKey.apply(.rightOption, to: base)
        let caret = OnboardingKey.apply(OnboardingKey.caret.trigger(ansi: false), to: base)
        let grave = OnboardingKey.apply(OnboardingKey.caret.trigger(ansi: true), to: base)
        let mouse = OnboardingKey.apply(.mouse(button: 4, modifiers: 0), to: base)
        let blocked = OnboardingKey.apply(.modifierOnly(keyCode: 54), to: base)   // rechte ⌘ gehört Talk-to-Mac
        let ok = opt?.primary == DictationBinding(trigger: .rightOption, mode: .hold) && opt?.t3Quick?.trigger == TriggerConfig.defaultT3Quick.trigger
            && caret?.primary.trigger == .key(keyCode: 10, modifiers: 0) && caret?.t3Quick?.trigger == .key(keyCode: 10, modifiers: cmd)
            && mouse?.primary == DictationBinding(trigger: .mouse(button: 4, modifiers: 0), mode: .auto)
            && mouse?.t3Quick?.trigger == .mouse(button: 4, modifiers: cmd) && blocked == nil
            && OnboardingKey.of(.rightOption) == .rightOption && OnboardingKey.of(.mouse(button: 5, modifiers: 0)) == .mouse
            && OnboardingKey.of(.key(keyCode: 10, modifiers: 0), ansi: false) == .caret
            && grave?.primary.trigger == .key(keyCode: 50, modifiers: 0) && grave?.t3Quick?.trigger == .key(keyCode: 50, modifiers: cmd)
            && OnboardingKey.of(.key(keyCode: 50, modifiers: 0), ansi: true) == .caret
            // ISO: 50 ist „<“ neben Shift. ANSI: Code 10 gibt es nicht.
            && OnboardingKey.of(.key(keyCode: 50, modifiers: 0), ansi: false) == nil
            && OnboardingKey.of(.key(keyCode: 10, modifiers: 0), ansi: true) == nil
            && OnboardingKey.caret.glyph(ansi: false) == "^" && OnboardingKey.caret.glyph(ansi: true) == "`"
            && OnboardingKey.caret.glyph(caretChar: "§", ansi: true) == "§"
        report("Trigger und Kollision", ok, "")
    }
    /// „Mauritz-Moment“: Begriff und „gehört als“ landen im echten Glossar-Format, über AppState im selben Store wie
    /// Wörter. Läuft komplett in einem Temp-Ordner (`SUPERWISPR_HOME`), das echte Application Support bleibt unberührt.
    private static func mauritz(_ report: (String, Bool, String) -> Void) async {
        let home = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tell-onboarding-word-\(UUID().uuidString)", isDirectory: true)
        let old = ProcessInfo.processInfo.environment["SUPERWISPR_HOME"]
        setenv("SUPERWISPR_HOME", home.path, 1)
        defer {
            if let old { setenv("SUPERWISPR_HOME", old, 1) } else { unsetenv("SUPERWISPR_HOME") }
            try? FileManager.default.removeItem(at: home)
        }
        let realHome = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/SuperWispr").path
        let isolated = LocalGlossaryStore.shared.url.path.hasPrefix(home.path) && !LocalGlossaryStore.shared.url.path.hasPrefix(realHome)
        guard isolated else {
            report("Onboarding Mauritz-Moment: Glossar isoliert im Temp-Ordner", false, "Store zeigt nicht in den Temp-Ordner, Test abgebrochen")
            return
        }

        // rein, mit eigenem Store: nur Begriff, Begriff + „gehört als“, schon da, leer, Groß/Klein gleich
        let store = LocalGlossaryStore(url: home.appendingPathComponent("probe/glossary.json"))
        let nameOnly = OnboardingWord.save(term: "  Mauritz ", heard: "", in: store)
        let again = OnboardingWord.save(term: "Mauritz", heard: "", in: store)
        let withHeard = OnboardingWord.save(term: "Ehmann", heard: "Emann", in: store)
        let aliasAgain = OnboardingWord.save(term: "Ehmann", heard: "emann", in: store)
        let sameCase = OnboardingWord.save(term: "Acme", heard: "acme", in: store)
        let empty = OnboardingWord.save(term: "   ", heard: "Moritz", in: store)
        let tooLong = OnboardingWord.save(term: String(repeating: "x", count: LocalGlossaryStore.maxTermLength + 1), heard: "", in: store)
        let g = store.load()
        let pure = nameOnly == .saved("Mauritz") && again == .known("Mauritz") && withHeard == .saved("Ehmann")
            && aliasAgain == .known("Ehmann") && sameCase == .saved("Acme") && empty == .invalid && tooLong == .invalid
            && g.terms == ["Mauritz", "Ehmann", "Acme"] && g.aliases == ["emann": "Ehmann"]

        // echter Weg der Ansicht: AppState → LocalGlossaryStore.shared → dieselbe Datei, die Wörter anzeigt
        let state = AppState()
        var changed = 0
        state.onGlossaryChanged = { changed += 1 }
        let viaState = await state.rememberOnboardingWord("Mauritz", heard: "Moritz")
        let viaStateAgain = await state.rememberOnboardingWord("Mauritz", heard: "Moritz")
        let shared = LocalGlossaryStore.shared.load()
        let wired = viaState == .saved("Mauritz") && viaStateAgain == .known("Mauritz") && changed == 1
            && shared.terms == ["Mauritz"] && shared.aliases == ["moritz": "Mauritz"]
            && state.localGlossary == shared && WordList.entries(state.localGlossary).contains { $0.term == "Mauritz" }
        let mode = (try? FileManager.default.attributesOfItem(atPath: LocalGlossaryStore.shared.url.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0
        report("Glossar und Aliase", pure, "")
        report("AppState", wired, "")
        report("Dateischutz", mode == 0o600, "")
    }
}
private extension Array {
    func adjacentPairs() -> [(Element, Element)] { count < 2 ? [] : (1..<count).map { (self[$0 - 1], self[$0]) } }
}
