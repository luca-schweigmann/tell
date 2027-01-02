import Foundation
import SwiftUI

extension DictationController {
    // MARK: - Launch Fixtures for Simulator Verification (`--snap-state <name>`)

    static func applyLaunchFixtureIfPresent(to controller: DictationController) -> Bool {
        let args = ProcessInfo.processInfo.arguments
        guard let flagIndex = args.firstIndex(of: "--snap-state"),
              flagIndex + 1 < args.count else {
            return false
        }
        let scene = args[flagIndex + 1]
        controller.engine = .appleSpeech
        controller.transcriptionLanguage = "Deutsch"
        controller.transcriptionLanguageID = "de-DE"
        controller.keyboardBridge.setModelInstalled(true)
        controller.isModelReady = true

        switch scene {
        case "onboarding-waiting", "setup-sheet-model":
            controller.isModelReady = false
            controller.modelPreparation = ModelPreparationProgress(
                fractionCompleted: 0.55, detail: String(localized: String.LocalizationValue(OnboardingCopy.preparingKey)), isLongRunning: true
            )
            controller.applyFixturePhase(.preparingModel)
        case _ where scene.hasPrefix("build13-"):
            controller.applyFixturePhase(.ready)
            controller.warmDuration = .fifteenMinutes
            controller.setWarmSession(.cold)
        case "setup", "setup-sheet", "setup-sheet-keyboard", "setup-sheet-ready", "setup-sheet-denied", "setup-sheet-microphone", "setup-sheet-noaccess", "paste-setting",
             "keyboard-missing":
            controller.applyFixturePhase(.ready)
            controller.warmDuration = .fifteenMinutes
            controller.setWarmSession(.cold)
        case _ where scene.hasPrefix("onboarding-") || scene.hasPrefix("settings-"):
            controller.applyFixturePhase(.ready)
            controller.warmDuration = .fifteenMinutes
            controller.setWarmSession(.cold)

        case "ready":
            controller.applyFixturePhase(.ready)
            controller.warmDuration = .off
            controller.setWarmSession(.cold)
            controller.transcript = "Meet at ten on Thursday and bring the updated design notes."

        case "recording":
            controller.applyFixturePhase(.recording)
            controller.warmDuration = .fifteenMinutes
            controller.audioLevel = 0.74
            controller.loudnessDB = -31.0
            controller.recordingDuration = 6.4
            controller.applyFixtureWarmSession(remaining: 14 * 60 + 54)

        case "handoff-listening":
            controller.applyFixturePhase(.recording)
            controller.audioLevel = 0.68
            controller.loudnessDB = -32.5
            controller.recordingDuration = 3.2
            controller.applyFixtureWarmSession(remaining: 14 * 60 + 57)
            Task { @MainActor in
                let start = Date().timeIntervalSince1970 - 3.0
                var simTime: Float = 0.0
                while !Task.isCancelled {
                    controller.loudnessDB = DotScopeSimulation.demoLoudness(at: simTime) + 4.5
                    controller.recordingDuration = Date().timeIntervalSince1970 - start
                    simTime += 0.033
                    try? await Task.sleep(for: .milliseconds(33))
                }
            }

        // `recording-tour`: the same take in the History, recorder and Done included.
        case "handoff-tour", "recording-tour":
            controller.applyFixturePhase(.recording)
            controller.audioLevel = 0.68
            controller.loudnessDB = -32.0
            controller.recordingDuration = 0.0
            controller.applyFixtureWarmSession(remaining: 14 * 60 + 58)
            Task { @MainActor in
                let boot = Date().timeIntervalSince1970
                var simTime: Float = 0.0
                while !Task.isCancelled {
                    let elapsed = Date().timeIntervalSince1970 - boot
                    if elapsed < 3.4 {
                        if controller.phase != .recording {
                            withAnimation(HexMotion.stage) {
                                controller.applyFixturePhase(.recording)
                            }
                        }
                        controller.loudnessDB = DotScopeSimulation.demoLoudness(at: simTime) + 4.5
                        controller.recordingDuration = elapsed
                        simTime += 0.033
                    } else if elapsed < 4.7 {
                        if controller.phase != .transcribing {
                            withAnimation(HexMotion.stage) {
                                controller.applyFixturePhase(.transcribing)
                            }
                        }
                        controller.loudnessDB = -120.0
                    } else {
                        if controller.phase != .ready {
                            withAnimation(HexMotion.stage) {
                                controller.applyFixturePhase(.ready)
                            }
                        }
                    }
                    try? await Task.sleep(for: .milliseconds(33))
                }
            }

        default:
            return false
        }
        return true
    }

    private func applyFixtureWarmSession(remaining: TimeInterval) {
        setWarmSession(.warm(expiresAt: Date().timeIntervalSince1970 + remaining), remaining: remaining)
    }
}
