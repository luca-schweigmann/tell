import AVFAudio
import UIKit
import XCTest
@testable import Tell

/// Build 45: the last four spec gaps from the Build 44 audit (`docs/PRODUCT-SPEC.md`).
@MainActor
final class TellSpecCompleteTests: XCTestCase {
    // MARK: Keyboard wave (§2)

    func testHarmonicBarsCarrySignalVermilionFromTheFirstStartingFrame() {
        // Before Build 45 the weight was 0 outside `.recording`: a grey wave on every tap.
        let centre = TellVoiceWaveView.harmonicVermilionWeight(phase: .starting, core: 0, starting: 1, u: 0)
        XCTAssertGreaterThanOrEqual(centre, 0.85, "the starting core is warm vermilion at once")
        let shoulder = TellVoiceWaveView.harmonicVermilionWeight(phase: .starting, core: 0, starting: 1, u: 0.5)
        XCTAssertGreaterThan(shoulder, 0.5)
        XCTAssertEqual(TellVoiceWaveView.harmonicVermilionWeight(phase: .starting, core: 0, starting: 1, u: 1), 0,
                       "edges stay System Ink")
        XCTAssertEqual(TellVoiceWaveView.harmonicVermilionWeight(phase: .idle, core: 1, starting: 0, u: 0), 0,
                       "idle never glows")
        XCTAssertEqual(TellVoiceWaveView.harmonicVermilionWeight(phase: .recording, core: 0.9, starting: 0, u: 0), 0.9,
                       accuracy: 0.0001, "recording keeps its measured core")

        // `.starting` is fully shown from frame 1 (`primeStarting`), so the first frame is warm.
        let wave = TellVoiceWaveView(style: TellVoiceWaveStyle.resolved())
        wave.phase = .starting
        let firstFrame = TellVoiceWaveView.harmonicVermilionWeight(phase: .starting, core: 0, starting: wave.startingMix, u: 0)
        XCTAssertGreaterThanOrEqual(firstFrame, 0.85)
        wave.tearDown()

        XCTAssertGreaterThan(TellVoiceWaveView.harmonicSheenAlpha(vermilionWeight: 1, isDark: false), 0.2, "glass light edge")
        XCTAssertGreaterThan(TellVoiceWaveView.harmonicSheenAlpha(vermilionWeight: 1, isDark: true), 0.2)
        XCTAssertEqual(TellVoiceWaveView.harmonicSheenAlpha(vermilionWeight: 0, isDark: true), 0, "grey bars stay matte")
    }

    func testNormalSpeechAtMinus20dBFSMovesInTheMiddleAcrossTheWholeWidth() {
        let wave = TellVoiceWaveView(style: TellVoiceWaveStyle.resolved())
        wave.hostFades = true
        wave.phase = .recording
        let dt: Float = 1 / 60
        var tallest: [Float] = [], envelope: [Float] = []
        // Speech around −20 dBFS: syllables between −26 and −14 dBFS, four per second.
        for frame in 0..<(60 * 3) {
            let syllable = 0.5 + 0.5 * sin(2 * Float.pi * 4 * Float(frame) * dt)
            wave.debugStep(dt: dt, loudnessDB: -26 + 12 * syllable)
            if frame > 60 {
                tallest.append(wave.debugTallestBar)
                envelope.append(wave.debugVoiceEnvelope)
            }
        }
        // The tallest bar is a max over a wave that travels outward, so its valleys stay shallow;
        // the syllables themselves show in the envelope every bar follows.
        let top = tallest.max() ?? 0, low = tallest.min() ?? 0
        XCTAssertGreaterThan(low, 0.25, "normal speech never lies dead")
        XCTAssertLessThan(top, 0.85, "normal speech never sticks flat at the top")
        XCTAssertGreaterThan(top - low, 0.06, "the tallest bar still moves with the syllables")
        XCTAssertGreaterThan((envelope.max() ?? 0) - (envelope.min() ?? 0), 0.12, "syllables open visible valleys")

        // The edges breathe too: at least 28 % of the centre, not five thin strokes in the middle.
        let level = TellVoiceLevel.normalized(dBFS: Float(-20))
        let centre = TellVoiceWaveView.harmonicLiveLevel(level: level, u: 0)
        let edge = TellVoiceWaveView.harmonicLiveLevel(level: level, u: 1)
        let shoulder = TellVoiceWaveView.harmonicLiveLevel(level: level, u: 0.6)
        XCTAssertEqual(centre, level, accuracy: 0.0001)
        // Build 44 tapered to 0.22 + 0.78 · e^(−2.35 u²): 0.29 at the edge, 0.56 at u = 0.6.
        XCTAssertGreaterThanOrEqual(edge / centre, 0.40)
        XCTAssertGreaterThanOrEqual(shoulder / centre, 0.65)
        XCTAssertLessThanOrEqual(TellVoiceWaveView.harmonicLiveLevel(level: 1.4, u: 0), 1, "no overshoot")
        wave.tearDown()
    }

    func testBarsFollowASyllableOnsetWithoutDoubleSmoothing() {
        let wave = TellVoiceWaveView(style: TellVoiceWaveStyle.resolved())
        wave.hostFades = true
        wave.phase = .recording
        let dt: Float = 1 / 120
        for _ in 0..<240 { wave.debugStep(dt: dt, loudnessDB: -20) }
        let steady = wave.debugTallestBar

        let fresh = TellVoiceWaveView(style: TellVoiceWaveStyle.resolved())
        fresh.hostFades = true
        fresh.phase = .recording
        for _ in 0..<60 { fresh.debugStep(dt: dt, loudnessDB: -120) }
        // 100 ms after the onset the bars stand at most of their height (one shared attack).
        for _ in 0..<12 { fresh.debugStep(dt: dt, loudnessDB: -20) }
        // A second follow with `TellVoiceLevel`'s own constants stayed near 65 % here.
        XCTAssertGreaterThan(fresh.debugTallestBar, steady * 0.75, "onset reaches the bars within 100 ms")
        wave.tearDown()
        fresh.tearDown()
    }

    // MARK: „Jetzt bereit“ subtitle (§3)

    func testReadyNowOffLineNamesMusicAndInstantStartInBothLanguages() throws {
        let appBundle = Bundle(for: DictationController.self)
        let de = try XCTUnwrap(appBundle.path(forResource: "de", ofType: "lproj").flatMap(Bundle.init(path:)))
        let en = try XCTUnwrap(appBundle.path(forResource: "en", ofType: "lproj").flatMap(Bundle.init(path:)))
        let key = TellIntroCopy.readyNowOffKey
        let german = de.localizedString(forKey: key, value: "__MISSING__", table: nil)
        let english = en.localizedString(forKey: key, value: "__MISSING__", table: nil)
        XCTAssertEqual(german, "Aus · Einschalten, damit Musik durchläuft & Sofortstart klappt")
        XCTAssertEqual(english, "Off · Turn on to keep music playing & start instantly")

        let dictation = DictationController.shared
        if !dictation.keyboardSessionEnabled {
            XCTAssertEqual(InstantStartStatus.verlaufLine(dictation), String(localized: String.LocalizationValue(key)))
        }

        // History row: inset list (2 × 16), row padding (2 × 16), apple target with spacing (36)
        // and the switch with its gap (63) leave 212 pt at 375 pt and 277 pt at 440 pt. At the
        // default text size the line fits in two lines; larger sizes wrap further (no line limit).
        let font = UIFont.preferredFont(forTextStyle: .footnote, compatibleWith: UITraitCollection(preferredContentSizeCategory: .large))
        for screen in [CGFloat(375), 440] {
            let width = screen - 32 - 32 - 36 - 63
            let size = UIContentSizeCategory.large
            for text in [german, english] {
                let box = (text as NSString).boundingRect(
                    with: CGSize(width: width, height: .greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin, .usesFontLeading],
                    attributes: [.font: font], context: nil
                )
                let lines = Int((box.height / font.lineHeight).rounded())
                XCTAssertLessThanOrEqual(lines, 2, "\(text) at \(size.rawValue) needs \(lines) lines")
            }
        }
    }

    // MARK: Microphone (Hex parity, §3)

    func testExplicitBluetoothAsksForHighQualityRecordingAndDefaultNeverDoes() throws {
        guard #available(iOS 26.0, *) else { throw XCTSkip("full-bandwidth Bluetooth needs iOS 26") }
        let bluetooth = MicrophoneRoute.categoryOptions(allowingBluetooth: true)
        let standard = MicrophoneRoute.categoryOptions(allowingBluetooth: false)
        XCTAssertTrue(bluetooth.contains(.bluetoothHighQualityRecording), "AirPods record in full bandwidth")
        XCTAssertTrue(bluetooth.contains(.allowBluetoothHFP), "HFP stays the fallback for other headsets")
        XCTAssertTrue(bluetooth.contains(.mixWithOthers))
        XCTAssertFalse(standard.contains(.bluetoothHighQualityRecording))
        XCTAssertFalse(standard.contains(.allowBluetoothHFP))
        // Automatic and iPhone stay exactly as Build 42 shipped them.
        XCTAssertEqual(standard, [.mixWithOthers, .allowBluetoothA2DP, .defaultToSpeaker])

        XCTAssertEqual(MicrophoneRoute.fallbackOptions(bluetooth),
                       [.mixWithOthers, .allowBluetoothHFP, .allowBluetoothA2DP, .defaultToSpeaker])
        XCTAssertNil(MicrophoneRoute.fallbackOptions(standard), "the default path has nothing to fall back from")
        XCTAssertFalse(MicrophoneChoice.automatic.allowsBluetooth)
        XCTAssertFalse(MicrophoneChoice.iPhone.allowsBluetooth)
    }
}
