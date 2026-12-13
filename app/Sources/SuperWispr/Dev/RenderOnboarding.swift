#if DEBUG || TELL_DEV
import AppKit
import SwiftUI

/// `SuperWispr --render-onboarding <ordner>`: alle vier Onboarding-Schritte offscreen (nie gezeigt), hell und dunkel,
/// Retina 2×, mit festem Beispielzustand. Zusätzlich das Auto-Weiter (grüner Haken) in Schritt 2
/// und der „Mauritz-Moment“ in Schritt 3 (Eingabe, gemerkt).
@MainActor
enum OnboardingRenderer {
    struct Shot {
        var name: String
        var step: OnboardingStep
        var mic: Bool
        var accessibility: Bool
        var preview: OnboardingPreview
        var ready = true
    }

    static let fileNames: [OnboardingStep: String] = [
        .welcome: "1-willkommen-mikrofon", .permissions: "2-rechte", .key: "3-taste-live-diktat", .done: "4-fertig",
    ]

    static func shots() -> [Shot] {
        let device = "MacBook Pro-Mikrofon"
        // Sprechen: ruhiger Anlauf, dann Silben mit Spitzen (fest, kein Zufall)
        let speech: [Float] = (0..<DS.Onboard.meterBars).map { i in
            let x = Float(i) / Float(DS.Onboard.meterBars - 1)
            let env = min(1, x * 2.2)
            let syll = pow(abs(sin(Float(i) * 0.52)), 1.4) * (0.62 + 0.38 * cos(Float(i) * 0.21))
            return max(0.02, env * (0.08 + 0.82 * syll))
        }
        var base = OnboardingPreview(device: device)
        base.trigger = .rightOption
        base.appShot = TriggerConfig.defaultT3Quick.trigger

        var welcome = base
        welcome.levels = speech
        welcome.trial = .listening
        welcome.airPods = "AirPods"
        welcome.warmup = .preparing(OnboardingWarmup.estimate(elapsed: 9))

        var perms = base
        perms.warmup = .preparing(OnboardingWarmup.estimate(elapsed: 21))

        var confirm = perms
        confirm.confirming = true
        confirm.warmup = .preparing(OnboardingWarmup.estimate(elapsed: 27))

        var help = perms
        help.notListedOpen = true

        var key = base
        key.dictating = true
        key.testText = "Hallo Alex, ich schicke dir das Angebot heute Nachmittag."
        key.testMs = 142
        key.warmup = .ready

        // „Mauritz-Moment“: Begriff eingetippt, dann gemerkt (Probefeld zeigt ihn im Beispielsatz)
        var wordDraft = base
        wordDraft.testText = ""
        wordDraft.wordDraft = "Mauritz"
        wordDraft.heardDraft = "Moritz"
        wordDraft.warmup = .ready

        var wordSaved = base
        wordSaved.testText = ""
        wordSaved.savedWord = "Mauritz"
        wordSaved.warmup = .ready

        var done = base
        done.warmup = .ready

        var failed = base
        failed.trial = .failed
        var result = base
        result.trial = .result(String(repeating: "Ich schicke dir den überarbeiteten Entwurf morgen nach dem Gespräch. ", count: 10))

        return [
            Shot(name: "1a-ohne-mikrofon", step: .welcome, mic: false, accessibility: false, preview: base),
            Shot(name: "1b-fehler", step: .welcome, mic: true, accessibility: false, preview: failed),
            Shot(name: "1c-langer-satz", step: .welcome, mic: true, accessibility: false, preview: result),
            Shot(name: "4b-ohne-freigabe", step: .done, mic: true, accessibility: false, preview: done),
            Shot(name: fileNames[.welcome]!, step: .welcome, mic: true, accessibility: false, preview: welcome),
            Shot(name: fileNames[.permissions]!, step: .permissions, mic: true, accessibility: false, preview: perms),
            Shot(name: "2b-rechte-auto-weiter", step: .permissions, mic: true, accessibility: true, preview: confirm),
            Shot(name: "2c-rechte-nicht-in-liste", step: .permissions, mic: true, accessibility: false, preview: help),
            Shot(name: fileNames[.key]!, step: .key, mic: true, accessibility: true, preview: key),
            Shot(name: "3b-taste-wort-eingabe", step: .key, mic: true, accessibility: true, preview: wordDraft),
            Shot(name: "3c-taste-wort-gemerkt", step: .key, mic: true, accessibility: true, preview: wordSaved),
            Shot(name: fileNames[.done]!, step: .done, mic: true, accessibility: true, preview: done),
        ]
    }

    static func view(_ s: Shot, state: AppState) -> OnboardingView {
        state.sttReady = s.ready
        state.inputInUse = s.preview.device
        return OnboardingView(model: PermissionsModel(previewMic: s.mic, accessibility: s.accessibility), state: state,
                              flow: OnboardingModel(step: s.step, preview: s.preview), onDone: {}, onRelaunch: {})
    }

    static func snapshot(_ s: Shot, dark: Bool) -> Data? {
        SettingsRenderer.snapshot(view(s, state: SettingsRenderer.sampleState()), size: OnboardingView.size, dark: dark,
                                  styleMask: [.titled, .closable, .fullSizeContentView], style: PermissionsWindowController.style)
    }

    static func run(dir path: String) -> Int32 {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let dir = URL(fileURLWithPath: path, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var ok = true
        for dark in [false, true] {
            for s in shots() {
                let url = dir.appendingPathComponent("\(s.name)-\(dark ? "dunkel" : "hell").png")
                let done = snapshot(s, dark: dark).map { (try? $0.write(to: url)) != nil } ?? false
                print("\(done ? "OK" : "FEHLER") \(url.path)")
                ok = ok && done
            }
        }
        return ok ? 0 : 1
    }
}
#endif
