import AppKit
import AVFoundation
import TellCore
import XCTest
@testable import SuperWispr

/// Optional, nur über voice-mlrun mit isolierten Kopien der synthetischen v3-Clips und
/// dem vorhandenen Benchmarkmodell. Keine Geräte, kein Profil, kein Download, keine Transkripte im Bericht.
@MainActor
final class RapidVoiceProbe: XCTestCase {
    private func feed(_ pcm: [Int16], to input: AudioCapture) throws {
        let fmt = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let audio = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(pcm.count)))
        audio.frameLength = audio.frameCapacity
        let channel = try XCTUnwrap(audio.floatChannelData?[0])
        for (i, sample) in pcm.enumerated() { channel[i] = Float(sample) / 32768 }
        input.ingest(audio)
    }

    private func tokens(_ text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    func testExistingSyntheticSpeech() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["TELL_RAPID_FIXTURE"], path.contains("/.build/rapid-voice."),
              env["SUPERWISPR_HOME"]?.contains("/.build/echo-probe.") == true else {
            throw XCTSkip("Nur explizit mit isolierter synthetischer Stimme")
        }
        let root = URL(fileURLWithPath: path)
        let stt = LocalSTT.shared
        do { try await stt.load(modelDir: root.appendingPathComponent("parakeet-ultra")) }
        catch { return XCTFail("Isoliertes Benchmarkmodell konnte nicht laden") }
        var standalone = 0, same = 0, extra = 0, exact = 0, starts = 0, asSpoken = 0
        for i in 0..<6 {
            let previous = try WavReader.read16kMono(root.appendingPathComponent("\((i+1)%6).wav").path)
            let pcm = try WavReader.read16kMono(root.appendingPathComponent("\(i).wav").path)
            let reference = try String(contentsOf: root.appendingPathComponent("\(i).reference"), encoding: .utf8)
            // Die synthetische Stimme spricht zwei technische Begriffe ausgeschrieben.
            // Das Schreibziel und den tatsächlich synthetisierten Wortlaut getrennt zählen.
            let utterance = reference.replacingOccurrences(of: "kubectl", with: "kube control")
                .replacingOccurrences(of: "pnpm", with: "p n p m")
            let input = AudioCapture(observeDevices: false)
            input.simulateRunning = true
            let trial = FirstSentence()
            trial.startMeter = { input.recordingGeneration.map { (input, $0) } }
            trial.stopMeter = { _ in _ = input.cancel() }
            try input.begin(spool: nil, usePreRoll: false, startEngine: false)
            trial.start()
            try feed(pcm, to: input)
            trial.finish(ready: false)
            let task = try XCTUnwrap(trial.process())
            await task.value
            guard case .result(let text) = trial.phase, !text.isEmpty else { return XCTFail("Leere Probe") }
            standalone += 1
            if tokens(text) == tokens(reference) { exact += 1 }
            if tokens(text) == tokens(utterance) { asSpoken += 1 }
            trial.reset()

            // A loslassen, sobald die letzte Silbe endet. B beginnt 80 ms vor dem nächsten Tastendruck.
            let last = try XCTUnwrap(previous.lastIndex { abs(Int($0)) > 500 })
            try input.begin(spool: nil, usePreRoll: true, startEngine: false)
            try feed(Array(previous[...last]), to: input)
            _ = await input.end(tailMs: 0)
            let early = 1280
            try feed(Array(pcm.prefix(early)), to: input)
            let pre = try input.begin(spool: nil, usePreRoll: true, startEngine: false)
            try feed(Array(pcm.dropFirst(early)), to: input)
            let samples = await input.end(tailMs: 0)
            // Wie im Alltag entsteht der Kontext vor dem Einfügen von A. Anschließend läuft B
            // durch die echte Pipeline bis in das fensterlose eigene Textfeld.
            let field = NSTextView(frame: .zero)
            field.allowsUndo = false
            let rig = PipelineContracts.Rig()
            var pipeline = rig.pipeline(local: { samples, _ in
                try await stt.transcribe(samples: LocalSTT.floats(samples), gate: .full)
            })
            pipeline.speechGate = true
            pipeline.polisher = LocalPolisher(engine: .auto, model: nil)
            pipeline.followsPending = true
            let request = rig.req(raw: !LocalPolisher.autoUsesModelPolish)
            field.insertText("A.", replacementRange: field.selectedRange())
            pipeline.returnTarget = ReturnTarget(focused: { true }, state: {
                (field.string, CFRange(location: field.selectedRange().location, length: 0))
            })
            var writes = 0
            pipeline.paste = { value in
                let range = field.selectedRange()
                let probe = DeliveryProbe(before: field.string, range: CFRange(location: range.location, length: range.length),
                                          text: value, read: { field.string })
                return await Paster.attemptDirect(probe: probe) {
                    writes += 1
                    field.insertText(value, replacementRange: range)
                    return true
                }
            }
            let output = await pipeline.run(samples: samples, request)
            XCTAssertTrue(output.kind == .pasted(.pasted) && field.window == nil && writes == 1 && rig.enters == 0)
            XCTAssertTrue(field.string.hasPrefix("A. ") && field.string == "A." + output.text)
            if tokens(output.text) == tokens(text) { same += 1 }
            if tokens(output.text).first == tokens(reference).first { starts += 1 }
            if pre > early { extra += 1 }
        }
        print("RAPID_TRIAL \(standalone) RAPID_REFERENCE \(exact) RAPID_SPOKEN \(asSpoken) RAPID_START \(starts) RAPID_SAME \(same) RAPID_OVERLAP \(extra)")
        XCTAssertEqual(extra, 0)
        XCTAssertEqual(same, 6)
    }
}
