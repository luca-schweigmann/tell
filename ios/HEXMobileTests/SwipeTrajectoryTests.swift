import QuartzCore
import UIKit
import XCTest
@testable import Tell

@MainActor
final class SwipeTrajectoryTests: XCTestCase {
    private var savedMajorVersion = 0

    override func setUp() async throws {
        savedMajorVersion = KeyboardLanguage.systemMajorVersion
        KeyboardLanguage.systemMajorVersion = 27
    }

    override func tearDown() async throws {
        KeyboardLanguage.systemMajorVersion = savedMajorVersion
    }

    private func makeEnglishDecoder() throws -> (SwipeDecoder, TypingDecoder.Keys, KeyboardLayout) {
        let model = try XCTUnwrap(TypingDecoderModel.bundled("en"))
        var decoder = SwipeDecoder(model: model)
        decoder.neverSuggest = TypingDecoder.NeverSuggest(
            OffensiveWords.bundled("en").blocked(allowSwearing: false), model: model
        )
        var extra = SwipeDecoder.ExtraWords()
        extra.add(
            AutocorrectEngine.englishContractions,
            cost: { SwipeDecoder.costOfContraction($0) },
            model: model,
            contractions: true
        )
        decoder.extraWords = extra
        let layout = KeyboardLayout(width: 402, language: .english)
        let keys = try XCTUnwrap(TypingDecoder.Keys(layout: layout))
        return (decoder, keys, layout)
    }

    /// Builds a realistic non-uniform-velocity human swipe through key centres, with optional
    /// start/end drift (in key pitches) and terminal ballistic flick speed vs natural 60 Hz slowdown.
    private static func humanTrajectory(
        _ word: String,
        keys: TypingDecoder.Keys,
        startOffset: CGVector = .zero,
        endOvershootPitches: CGFloat = 0,
        ballisticLift: Bool = false,
        decelerateEndFrames: Int = 0
    ) -> (points: [CGPoint], times: [TimeInterval]) {
        var centres: [CGPoint] = []
        for ch in word.lowercased() where ch != "'" {
            if let c = keys.centres[ch], centres.last != c { centres.append(c) }
        }
        guard centres.count >= 2 else { return ([], []) }
        centres[0] = CGPoint(
            x: centres[0].x + startOffset.dx * keys.pitch.width,
            y: centres[0].y + startOffset.dy * keys.pitch.height
        )
        if endOvershootPitches != 0 {
            let a = centres[centres.count - 2]
            let b = centres[centres.count - 1]
            let dx = b.x - a.x, dy = b.y - a.y
            let len = max(1, hypot(dx, dy))
            centres[centres.count - 1] = CGPoint(
                x: b.x + (dx / len) * endOvershootPitches * keys.pitch.width,
                y: b.y + (dy / len) * endOvershootPitches * keys.pitch.height
            )
        }
        var points = [centres[0]]
        var times: [TimeInterval] = [0]
        for seg in 1..<centres.count {
            let a = centres[seg - 1], b = centres[seg]
            let dist = hypot(b.x - a.x, b.y - a.y)
            let steps = max(4, Int((dist / 7.5).rounded(.up)))
            for s in 1...steps {
                let u = CGFloat(s) / CGFloat(steps)
                let pt = CGPoint(x: a.x + (b.x - a.x) * u, y: a.y + (b.y - a.y) * u)
                // Minimum-jerk human speed profile: faster mid-segment, slower at corners, fast at lift if ballistic.
                let isFinalTail = (seg == centres.count - 1 && u > 0.65)
                let dt: TimeInterval
                if isFinalTail && ballisticLift {
                    dt = 0.0045
                } else {
                    let bell = sin(.pi * Double(u))
                    dt = 0.016 - 0.009 * bell
                }
                points.append(pt)
                times.append(times[times.count - 1] + dt)
            }
        }
        if decelerateEndFrames > 0, points.count >= 2 {
            // Simulate 60 Hz thumb slowdown across the outer 0.28-pitch approach zone without a stationary hold.
            let endPt = points.removeLast()
            _ = times.removeLast()
            let prevPt = points[points.count - 1]
            for f in 1...decelerateEndFrames {
                let frac = CGFloat(f) / CGFloat(decelerateEndFrames)
                let p = CGPoint(x: prevPt.x + (endPt.x - prevPt.x) * frac, y: prevPt.y + (endPt.y - prevPt.y) * frac)
                points.append(p)
                times.append(times[times.count - 1] + 0.017)
            }
        }
        return (points, times)
    }

    func testHumanLiftDecelerationNeverSpawnsSpuriousDoubleLetters() throws {
        let (en, keys, _) = try makeEnglishDecoder()
        // Real 60 Hz human deceleration before lifting on "the", "there", "to", "son", "of" must not
        // misread as "three", "too", "soon", or "off".
        let cases: [(prev: String?, word: String, rival: String)] = [
            (nil, "the", "three"),
            (nil, "there", "three"),
            ("strength", "to", "too"),
            ("a", "son", "soon"),
            ("kind", "of", "off"),
        ]
        for item in cases {
            let (pts, times) = Self.humanTrajectory(item.word, keys: keys, decelerateEndFrames: 4)
            let got = en.decode(pts, times: times, keys: keys, previous: item.prev, startsSentence: item.prev == nil).map(\.text)
            XCTAssertEqual(got.first?.lowercased(), item.word, "60 Hz deceleration on \(item.word) got \(got)")
            XCTAssertNotEqual(got.first?.lowercased(), item.rival)
        }
    }

    func testBallisticOvershootAndContextualBigramTiesResolveCleanly() throws {
        let (en, keys, _) = try makeEnglishDecoder()

        // Ballistic thumb overshoot past final key with prose context ("downside was", "intention to", "in the").
        let wasStroke = Self.humanTrajectory("was", keys: keys, endOvershootPitches: 0.72, ballisticLift: true)
        XCTAssertEqual(en.decode(wasStroke.points, times: wasStroke.times, keys: keys, previous: "city").first?.text, "was")

        let theStroke = Self.humanTrajectory("the", keys: keys, startOffset: CGVector(dx: 0.45, dy: 0.25), ballisticLift: true)
        XCTAssertEqual(en.decode(theStroke.points, times: theStroke.times, keys: keys, previous: "in").first?.text, "the")

        // Geometric midpoint tie between "our" and "out" resolved in opposite directions by preceding word.
        let rKey = try XCTUnwrap(keys.centres["r"])
        let tKey = try XCTUnwrap(keys.centres["t"])
        var ourOutPts = SwipePath.through("ou", keys: keys)
        ourOutPts.append(CGPoint(x: 0.5 * (rKey.x + tKey.x), y: 0.5 * (rKey.y + tKey.y)))
        XCTAssertEqual(en.decode(ourOutPts, keys: keys, previous: "in").first?.text, "our")
        XCTAssertEqual(en.decode(ourOutPts, keys: keys, previous: "find").first?.text, "out")

        let thisPts = SwipePath.through("this", keys: keys, offset: CGVector(dx: keys.pitch.width * 0.22, dy: 0))
        XCTAssertEqual(en.decode(thisPts, keys: keys, previous: "to").first?.text, "this")

        let totPts = SwipePath.through("tot", keys: keys)
        XCTAssertEqual(en.decode(totPts, keys: keys, previous: "the").first?.text, "tot")
    }

    func testSentenceStartContractionsAndSinglePassConfigureWords() throws {
        let suite = "SwipeHumanEval-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let target = FixtureTextTarget()
        target.autocapitalizationType = .sentences
        let ac = AutocorrectEngine(checker: SystemTextChecker(), learnedWords: LearnedWordsStore(defaults: defaults))
        ac.setVocabulary(["zephyrword"])
        let engine = FullKeyboardEngine(target: target, autocorrect: ac)
        engine.width = 402
        engine.configureForField()
        let swipe = SwipeTyping(engine: engine, model: try XCTUnwrap(TypingDecoderModel.bundled("en")))

        XCTAssertTrue(engine.swipeStartsSentence)
        target.insertText("Hello ")
        engine.textDidChange()
        XCTAssertFalse(engine.swipeStartsSentence)
        target.insertText("world.")
        engine.textDidChange()
        XCTAssertTrue(engine.swipeStartsSentence)

        let imPts = SwipePath.through("im", keys: engine.swipeKeys)
        let startCands = swipe.decoder.decode(imPts, keys: engine.swipeKeys, startsSentence: true, limit: 8)
        let midCands = swipe.decoder.decode(imPts, keys: engine.swipeKeys, startsSentence: false, limit: 8)
        let startMargin = try XCTUnwrap(startCands.first { $0.text == "in" }?.cost) - XCTUnwrap(startCands.first { $0.text == "I'm" }?.cost)
        let midMargin = try XCTUnwrap(midCands.first { $0.text == "in" }?.cost) - XCTUnwrap(midCands.first { $0.text == "I'm" }?.cost)
        XCTAssertGreaterThan(startMargin, midMargin + 1.0)
        XCTAssertEqual(swipe.decoder.decode(SwipePath.through("zephyrword", keys: engine.swipeKeys), keys: engine.swipeKeys).first?.text, "zephyrword")
    }
}
