import Foundation
import XCTest
@testable import Tell

/// Build 39 showed the bars at the top for ordinary speech. Conversation now moves in the
/// middle, emphasis reaches the top, and the bars dance with syllables instead of sticking.
@MainActor
final class TellVoiceLevelTests: XCTestCase {
    func testConversationStaysInTheMiddleAndOnlyEmphasisReachesTheTop() {
        for rms in stride(from: 0.06, through: 0.14, by: 0.01) {
            let level = TellVoiceLevel.normalized(rms: rms)
            XCTAssertGreaterThanOrEqual(level, 0.30, "RMS \(rms)")
            XCTAssertLessThanOrEqual(level, 0.70, "RMS \(rms)")
            XCTAssertLessThan(level, 0.95, "conversation must not saturate (RMS \(rms))")
        }
        for rms in [0.45, 0.6, 0.8, 1.0] {
            let level = TellVoiceLevel.normalized(rms: rms)
            XCTAssertGreaterThanOrEqual(level, 0.85, "RMS \(rms)")
            XCTAssertLessThanOrEqual(level, 1.0, "RMS \(rms)")
        }
        // −26 to −14 dBFS spans 0.32 to 0.68; −8 to 0 dBFS spans 0.82 to 1.
        XCTAssertEqual(TellVoiceLevel.normalized(dBFS: -26.0), 0.32, accuracy: 0.01)
        XCTAssertEqual(TellVoiceLevel.normalized(dBFS: -14.0), 0.68, accuracy: 0.01)
        XCTAssertGreaterThanOrEqual(TellVoiceLevel.normalized(dBFS: -8.0), 0.82)
        XCTAssertEqual(TellVoiceLevel.normalized(dBFS: 0.0), 1.0, accuracy: 0.0001)
    }

    func testNoiseFloorRestsCalmAndTheCurveNeverFallsBack() {
        for rms in [0.0, 0.0001, 0.001, 0.003] {
            let level = TellVoiceLevel.normalized(rms: rms)
            XCTAssertGreaterThanOrEqual(level, 0.08, "RMS \(rms)")
            XCTAssertLessThanOrEqual(level, 0.12, "RMS \(rms)")
        }
        XCTAssertEqual(TellVoiceLevel.normalized(dBFS: -.infinity), 0.08, accuracy: 0.0001)
        XCTAssertEqual(TellVoiceLevel.normalized(dBFS: .nan), 0.08, accuracy: 0.0001)
        var previous = 0.0
        for db in stride(from: -120.0, through: 6.0, by: 0.1) {
            let level = TellVoiceLevel.normalized(dBFS: db)
            XCTAssertGreaterThanOrEqual(level, previous - 1e-9, "monotone at \(db) dBFS")
            XCTAssertLessThanOrEqual(level, 1.0)
            previous = level
        }
    }

    /// The keyboard measures RMS of the delivered PCM. A half-scale sine is −9 dBFS RMS, not
    /// its −6 dBFS peak.
    func testKeyboardMeterReadsRMSOfThePCMNotItsPeak() {
        var samples: [Int16] = []
        for n in 0..<1024 {
            let phase = Double(n) * 2 * Double.pi * 1000 / 16000
            let value: Double = 0.5 * sin(phase) * 32767
            samples.append(Int16(value.rounded()))
        }
        let data = samples.withUnsafeBufferPointer { (buffer: UnsafeBufferPointer<Int16>) in Data(buffer: buffer) }
        let rms = TellVoiceLevel.rms(int16: data)
        XCTAssertEqual(rms, 0.5 / 2.0.squareRoot(), accuracy: 0.005)
        XCTAssertEqual(TellVoiceLevel.dBFS(rms: rms), -9.03, accuracy: 0.1)
        XCTAssertEqual(TellVoiceLevel.rms(int16: Data()), 0)
        XCTAssertEqual(TellVoiceLevel.dBFS(rms: 0), -120)
    }

    func testFastAttackAndSoftRelease() {
        var rise = TellVoiceLevel.Follower()
        for _ in 0..<45 { rise.step(toward: 1, dt: 0.001) }
        XCTAssertEqual(rise.value, 1 - exp(-1), accuracy: 0.01, "one time constant after 45 ms")
        var fall = TellVoiceLevel.Follower(value: 1)
        for _ in 0..<45 { fall.step(toward: 0, dt: 0.001) }
        XCTAssertGreaterThan(fall.value, 0.7, "release is softer than attack")
        for _ in 45..<140 { fall.step(toward: 0, dt: 0.001) }
        XCTAssertEqual(fall.value, exp(-1), accuracy: 0.01, "one time constant after 140 ms")
    }

    /// The recording bars (keyboard strip, 52 pt mini bar, History) at conversational volume:
    /// syllables of −18 dBFS RMS with −34 dBFS valleys, four per second.
    func testRecordingBarsDanceWithHeadroomAtNormalVolume() {
        let wave = TellVoiceWaveView(style: TellVoiceWaveStyle.resolved())
        wave.hostFades = true
        wave.phase = .recording
        let dt: Float = 1 / 60
        var envelope: [Float] = [], bars: [Float] = []
        for frame in 0..<(60 * 4) {
            let t = Float(frame) * dt
            let syllable = 0.5 + 0.5 * sin(2 * Float.pi * 4 * t)
            wave.debugStep(dt: dt, loudnessDB: -34 + 16 * syllable)
            guard t > 1 else { continue }
            envelope.append(wave.debugVoiceEnvelope)
            bars.append(wave.debugTallestBar)
        }
        let top = envelope.max() ?? 0, valley = envelope.min() ?? 0
        XCTAssertLessThan(top, 0.75, "normal speech keeps headroom")
        XCTAssertGreaterThan(top, 0.40, "normal speech is clearly visible")
        XCTAssertGreaterThan(top - valley, 0.12, "syllables open visible valleys")
        XCTAssertLessThan(bars.max() ?? 1, 0.95, "no bar sticks at the top")

        let loud = TellVoiceWaveView(style: TellVoiceWaveStyle.resolved())
        loud.hostFades = true
        loud.phase = .recording
        for _ in 0..<60 { loud.debugStep(dt: dt, loudnessDB: -5) }
        XCTAssertGreaterThan(loud.debugVoiceEnvelope, 0.85, "emphasis reaches the top")
        loud.tearDown()
        wave.tearDown()
    }
}
