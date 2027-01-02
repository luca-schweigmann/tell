import QuartzCore
import UIKit
import XCTest
@testable import Tell

/// Deterministic accuracy, clean-word false-positive, backspace-retype, and latency benchmark
/// for HEXKeyboard tap autocorrect (`TypingDecoder` + `AutocorrectEngine` + `FullKeyboardEngine`).
@MainActor
final class AutocorrectBenchmarkTests: XCTestCase {
    private var savedMajorVersion = 0

    override func setUp() async throws {
        savedMajorVersion = KeyboardLanguage.systemMajorVersion
        KeyboardLanguage.systemMajorVersion = 27
    }

    override func tearDown() async throws {
        KeyboardLanguage.systemMajorVersion = savedMajorVersion
    }

    private struct RNG {
        private var state: UInt64
        init(seed: UInt64) { self.state = seed }
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func unit() -> Double {
            Double(next() >> 11) * 0x1.0p-53
        }
        mutating func gaussian() -> Double {
            let u1 = max(1e-12, unit())
            let u2 = unit()
            return (-2.0 * log(u1)).squareRoot() * cos(2.0 * .pi * u2)
        }
    }

    private typealias Rig = (
        target: FixtureTextTarget,
        engine: FullKeyboardEngine,
        defaults: UserDefaults,
        suiteName: String,
        advanceClock: (TimeInterval) -> Void
    )

    private func makeRig(width: CGFloat = 402, language: KeyboardLanguage = .english) throws -> Rig {
        let suiteName = "AutocorrectBench-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let target = FixtureTextTarget()
        target.autocapitalizationType = UITextAutocapitalizationType.none
        let checker = SystemTextChecker()
        checker.warmUp()
        let store = LearnedWordsStore(defaults: defaults)
        let autocorrect = AutocorrectEngine(checker: checker, learnedWords: store)
        let engine = FullKeyboardEngine(target: target, autocorrect: autocorrect)
        engine.width = width
        engine.language = language
        var now: TimeInterval = 1_000
        engine.clock = { now }
        if let model = TypingDecoderModel.bundled(language.rawValue) {
            engine.letterOdds = model
            engine.autocorrect.decoder = TypingDecoder(model: model)
        }
        engine.configureForField()
        return (target, engine, defaults, suiteName, { dt in now += dt })
    }

    private static func normalize(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    private static func percentile(_ sorted: [Double], _ p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let idx = min(sorted.count - 1, max(0, Int((Double(sorted.count - 1) * p).rounded())))
        return sorted[idx]
    }

    func testTapAutocorrectAndCleanPrecisionBenchmark() throws {
        let rig = try makeRig()
        defer { rig.defaults.removePersistentDomain(forName: rig.suiteName) }
        let engine = rig.engine
        let target = rig.target

        var rng = RNG(seed: 0x4845_585F_5441_5031)
        var tapTop1 = 0
        var tapTop3 = 0
        var tapTotal = 0
        var retypeHits = 0
        var retypeTotal = 0
        var latenciesMs: [Double] = []
        latenciesMs.reserveCapacity(1_200)

        func resetField(_ prefix: String = "") {
            while target.hasText { target.deleteBackward() }
            if !prefix.isEmpty { target.insertText(prefix) }
            engine.textDidChange()
            rig.advanceClock(1.0)
        }

        func tapPoint(_ p: CGPoint, id: Int = 1) {
            engine.touchBegan(id: id, at: p)
            engine.touchEnded(id: id, at: p)
            rig.advanceClock(0.12)
        }

        func keyCenter(_ ch: Character, in eng: FullKeyboardEngine = engine) -> CGPoint? {
            guard let key = eng.layout.key(.character(String(ch).lowercased())) else { return nil }
            return CGPoint(x: key.frame.midX, y: key.frame.midY)
        }

        let spaceKey = try XCTUnwrap(engine.layout.key(.space))
        let spaceCenter = CGPoint(x: spaceKey.frame.midX, y: spaceKey.frame.midY)

        // 1A. 600 noisy contextual words (100 six-word everyday sentences with realistic thumb jitter).
        let sentences: [[String]] = [
            ["we", "should", "meet", "before", "dinner", "tonight"],
            ["please", "send", "the", "updated", "notes", "soon"],
            ["they", "already", "finished", "building", "that", "feature"],
            ["every", "morning", "starts", "with", "fresh", "coffee"],
            ["could", "you", "check", "where", "everyone", "went"],
            ["this", "new", "keyboard", "feels", "really", "smooth"],
            ["our", "train", "leaves", "around", "seven", "tomorrow"],
            ["nothing", "beats", "walking", "through", "quiet", "streets"],
            ["make", "sure", "your", "changes", "compile", "cleanly"],
            ["several", "people", "asked", "about", "the", "schedule"],
            ["let", "me", "know", "when", "you", "arrive"],
            ["the", "weather", "turned", "surprisingly", "warm", "today"],
            ["she", "wrote", "three", "chapters", "during", "lunch"],
            ["bring", "extra", "water", "for", "the", "hike"],
            ["his", "answer", "made", "complete", "sense", "yesterday"],
            ["most", "bugs", "hide", "inside", "edge", "cases"],
            ["we", "found", "another", "faster", "route", "home"],
            ["their", "flight", "landed", "twenty", "minutes", "early"],
            ["small", "details", "matter", "more", "than", "speed"],
            ["keep", "those", "tickets", "inside", "your", "pocket"],
        ]
        for round in 0..<5 {
            for sentence in sentences {
                resetField()
                for word in sentence {
                    let prefixLen = target.text.count
                    for ch in word {
                        guard let c = keyCenter(ch) else { continue }
                        let sigmaX = 8.5 + Double(round) * 0.45
                        let sigmaY = 9.0 + Double(round) * 0.45
                        let raw = CGPoint(
                            x: c.x + CGFloat(rng.gaussian() * sigmaX),
                            y: c.y + CGFloat(rng.gaussian() * sigmaY)
                        )
                        let clamped: CGPoint
                        if let hit = engine.layout.hitTest(raw), hit.character?.first?.isLetter == true {
                            clamped = raw
                        } else {
                            clamped = CGPoint(x: (c.x + raw.x) * 0.5, y: (c.y + raw.y) * 0.5)
                        }
                        tapPoint(clamped)
                    }
                    let stripCandidates = engine.suggestions.map { Self.normalize($0.replacement) }
                    let t0 = CACurrentMediaTime()
                    tapPoint(spaceCenter)
                    latenciesMs.append((CACurrentMediaTime() - t0) * 1_000)
                    let produced = Self.normalize(String(target.text.dropFirst(prefixLen)))
                    let expected = Self.normalize(word)
                    tapTotal += 1
                    if produced == expected {
                        tapTop1 += 1
                        tapTop3 += 1
                    } else if stripCandidates.contains(expected) {
                        tapTop3 += 1
                    }
                }
            }
        }

        // 1B. 180 explicit transposition, adjacent-slip, omission, and contraction cases (3x60).
        let typoPairs: [(prev: String, typed: String, expected: String)] = [
            ("read", "teh", "the"), ("know", "taht", "that"), ("come", "wiht", "with"),
            ("good", "mornign", "morning"), ("very", "importnat", "important"), ("many", "peopel", "people"),
            ("look", "throuhg", "through"), ("something", "differnet", "different"), ("still", "workign", "working"),
            ("just", "becuase", "because"), ("did", "recieve", "receive"), ("nice", "keybaord", "keyboard"),
            ("my", "freind", "friend"), ("big", "problme", "problem"), ("send", "mesage", "message"),
            ("really", "actully", "actually"), ("pretty", "awsome", "awesome"), ("next", "chpater", "chapter"),
            ("quick", "udpate", "update"), ("clean", "chanegs", "changes"), ("small", "detials", "details"),
            ("i", "dont", "don't"), ("we", "cant", "can't"), ("they", "wont", "won't"),
            ("he", "didnt", "didn't"), ("she", "doesnt", "doesn't"), ("it", "isnt", "isn't"),
            ("glad", "youre", "you're"), ("hope", "theyre", "they're"), ("since", "ive", "i've"),
            ("think", "thats", "that's"), ("right", "theres", "there's"), ("know", "whats", "what's"),
            ("we", "shoudl", "should"), ("you", "coudl", "could"), ("they", "woudl", "would"),
            ("right", "abotu", "about"), ("going", "agian", "again"), ("right", "afetr", "after"),
            ("never", "ahve", "have"), ("from", "whcih", "which"), ("into", "thier", "their"),
            ("every", "snigle", "single"), ("under", "cnotrol", "control"), ("more", "eyars", "years"),
            ("first", "thign", "thing"), ("other", "palce", "place"), ("great", "owrk", "work"),
            ("long", "tiem", "time"), ("each", "otehr", "other"), ("only", "thsoe", "those"),
            ("even", "thoguh", "though"), ("while", "beign", "being"), ("without", "doign", "doing"),
            ("keep", "gonig", "going"), ("start", "makign", "making"), ("stop", "takign", "taking"),
            ("new", "iphnoe", "iphone"), ("on", "githbu", "github"), ("using", "opneai", "openai"),
        ]
        for pass in 0..<3 {
            for item in typoPairs {
                resetField(item.prev.isEmpty ? "" : item.prev + " ")
                let prefixLen = target.text.count
                for ch in item.typed {
                    guard let c = keyCenter(ch) else { continue }
                    let jitter = CGFloat(pass == 0 ? 0 : (pass == 1 ? 2.5 : -2.5))
                    tapPoint(CGPoint(x: c.x + jitter, y: c.y))
                }
                let stripCandidates = engine.suggestions.map { Self.normalize($0.replacement) }
                let t0 = CACurrentMediaTime()
                tapPoint(spaceCenter)
                latenciesMs.append((CACurrentMediaTime() - t0) * 1_000)
                let produced = Self.normalize(String(target.text.dropFirst(prefixLen)))
                let expected = Self.normalize(item.expected)
                tapTotal += 1
                if produced == expected {
                    tapTop1 += 1
                    tapTop3 += 1
                } else if stripCandidates.contains(expected) {
                    tapTop3 += 1
                }
            }
        }

        // 1C. 120 missed-space, bottom-row-for-space, and space-edge merge cases.
        let splitPairs: [(typed: String, expected: String)] = [
            ("inthe", "in the"), ("ofthe", "of the"), ("tothe", "to the"), ("onthe", "on the"),
            ("atthe", "at the"), ("forthe", "for the"), ("andthe", "and the"), ("fromthe", "from the"),
            ("iwant", "i want"), ("ineed", "i need"), ("ithink", "i think"), ("iknow", "i know"),
            ("lookat", "look at"), ("outof", "out of"), ("backto", "back to"), ("goingto", "going to"),
            ("wantto", "want to"), ("usedto", "used to"), ("triesto", "tries to"), ("nextto", "next to"),
            ("ofbthe", "of the"), ("inbthe", "in the"), ("onvthe", "on the"), ("atnthe", "at the"),
            ("specialchsracter", "special character"), ("goodmotning", "good morning"),
            ("seeyoutomorrow", "see you tomorrow"), ("whatdoyouthink", "what do you think"),
            ("asfarasiknow", "as far as i know"), ("thankyouverymuch", "thank you very much"),
        ]
        for _ in 0..<3 {
            for item in splitPairs {
                resetField("we said ")
                let prefixLen = target.text.count
                for ch in item.typed {
                    guard let c = keyCenter(ch) else { continue }
                    tapPoint(c)
                }
                let stripCandidates = engine.suggestions.map { Self.normalize($0.replacement) }
                let t0 = CACurrentMediaTime()
                tapPoint(spaceCenter)
                latenciesMs.append((CACurrentMediaTime() - t0) * 1_000)
                let produced = Self.normalize(String(target.text.dropFirst(prefixLen)))
                tapTotal += 1
                if produced == item.expected {
                    tapTop1 += 1
                    tapTop3 += 1
                } else if stripCandidates.contains(item.expected) {
                    tapTop3 += 1
                }
            }
        }
        let mergePairs: [(first: String, edgeUnder: Character, second: String, expected: String)] = [
            ("deli", "c", "ate", "delicate"), ("ha", "n", "ded", "handed"),
            ("be", "c", "ause", "because"), ("nu", "m", "ber", "number"),
            ("se", "v", "en", "seven"), ("ca", "b", "in", "cabin"),
            ("a", "b", "out", "about"), ("mo", "v", "ing", "moving"),
            ("co", "m", "ing", "coming"), ("le", "v", "el", "level"),
        ]
        for _ in 0..<3 {
            for item in mergePairs {
                resetField("the ")
                let prefixLen = target.text.count
                for ch in item.first { tapPoint(keyCenter(ch)!) }
                let under = engine.layout.key(.character(String(item.edgeUnder)))!.frame
                tapPoint(CGPoint(x: under.midX, y: spaceKey.hitFrame.minY + 1))
                for ch in item.second { tapPoint(keyCenter(ch)!) }
                let t0 = CACurrentMediaTime()
                tapPoint(spaceCenter)
                latenciesMs.append((CACurrentMediaTime() - t0) * 1_000)
                let produced = Self.normalize(String(target.text.dropFirst(prefixLen)))
                tapTotal += 1
                if produced == item.expected {
                    tapTop1 += 1
                    tapTop3 += 1
                }
            }
        }

        // 1D. 80 Backspace-erase-and-retype cases on compound/unlisted tokens (including ones that
        // Space initially splits or rewrites like "backpressure", "fastpath", "coldstart", "callsite").
        let retypeWords = [
            "backpressure", "fastpath", "coldstart", "callsite", "autoreload", "typecheck", "hotpaths", "headroom",
            "worktree", "runbook", "keycaps", "lockfile", "dotfiles", "webhooks", "flamegraph", "subtask",
            "sidecar", "viewports", "codebase", "toolchains",
        ]
        for _ in 0..<4 {
            for word in retypeWords {
                let subRig = try makeRig()
                defer { subRig.defaults.removePersistentDomain(forName: subRig.suiteName) }
                subRig.target.insertText("open ")
                subRig.engine.textDidChange()
                let baseLen = subRig.target.text.count
                func subTap(_ ch: Character) {
                    let f = subRig.engine.layout.key(.character(String(ch)))!.frame
                    let p = CGPoint(x: f.midX, y: f.midY)
                    subRig.engine.touchBegan(id: 1, at: p)
                    subRig.engine.touchEnded(id: 1, at: p)
                    subRig.advanceClock(0.1)
                }
                for ch in word { subTap(ch) }
                let sc = CGPoint(x: subRig.engine.layout.key(.space)!.frame.midX, y: subRig.engine.layout.key(.space)!.frame.midY)
                let dc = CGPoint(x: subRig.engine.layout.key(.delete)!.frame.midX, y: subRig.engine.layout.key(.delete)!.frame.midY)
                subRig.engine.touchBegan(id: 1, at: sc)
                subRig.engine.touchEnded(id: 1, at: sc)
                subRig.advanceClock(0.15)
                while subRig.target.text.count > baseLen {
                    subRig.engine.touchBegan(id: 1, at: dc)
                    subRig.engine.touchEnded(id: 1, at: dc)
                    subRig.advanceClock(0.08)
                }
                for ch in word { subTap(ch) }
                subRig.engine.touchBegan(id: 1, at: sc)
                subRig.engine.touchEnded(id: 1, at: sc)
                let finalWord = Self.normalize(String(subRig.target.text.dropFirst(baseLen)))
                tapTotal += 1
                retypeTotal += 1
                if finalWord == word {
                    tapTop1 += 1
                    tapTop3 += 1
                    retypeHits += 1
                }
            }
        }

        // 1E. 70 eleven-column German QWERTZ-Deutsch noisy taps.
        let deRig = try makeRig(width: 402, language: .german)
        defer { deRig.defaults.removePersistentDomain(forName: deRig.suiteName) }
        let deWords = [
            "hallo", "heute", "morgen", "danke", "bitte", "immer", "wieder", "machen", "kommen", "gehen",
            "sehen", "geben", "nehmen", "finden", "bleiben", "stehen", "liegen", "heißen", "sprechen", "tragen",
            "laufen", "kaufen", "schlafen", "arbeiten", "spielen", "lernen", "fragen", "zeigen", "glauben", "denken",
            "wasser", "fenster", "garten", "straße", "freunde",
        ]
        let deSpace = CGPoint(x: deRig.engine.layout.key(.space)!.frame.midX, y: deRig.engine.layout.key(.space)!.frame.midY)
        for pass in 0..<2 {
            for word in deWords {
                while deRig.target.hasText { deRig.target.deleteBackward() }
                deRig.target.insertText("wir ")
                deRig.engine.textDidChange()
                let baseLen = deRig.target.text.count
                for ch in word {
                    let mapped: String = ch == "ß" ? "s" : String(ch)
                    guard let k = deRig.engine.layout.key(.character(mapped)) else { continue }
                    let dx: CGFloat = pass == 0 ? 11.5 : -11.5
                    let p = CGPoint(x: k.frame.midX + dx, y: k.frame.midY + 3.0)
                    deRig.engine.touchBegan(id: 1, at: p)
                    deRig.engine.touchEnded(id: 1, at: p)
                    deRig.advanceClock(0.1)
                }
                deRig.engine.touchBegan(id: 1, at: deSpace)
                deRig.engine.touchEnded(id: 1, at: deSpace)
                let got = Self.normalize(String(deRig.target.text.dropFirst(baseLen)))
                tapTotal += 1
                if got == word {
                    tapTop1 += 1
                    tapTop3 += 1
                }
            }
        }

        // 2. Clean-Word False-Positive Safety Suite (1,050+ cases)
        let commonCleanWords = [
            "about", "above", "across", "after", "again", "against", "almost", "alone", "along", "already",
            "also", "although", "always", "among", "amount", "animal", "another", "answer", "appear", "around",
            "arrive", "article", "artist", "attack", "author", "autumn", "average", "balance", "basket", "battle",
            "beauty", "became", "because", "become", "before", "behind", "believe", "belong", "beside", "better",
            "between", "beyond", "border", "bottle", "bottom", "branch", "breath", "bridge", "bright", "broken",
            "brother", "brought", "budget", "burden", "butter", "button", "camera", "campus", "cancer", "candle",
            "canvas", "carbon", "career", "carpet", "castle", "casual", "caught", "center", "chance", "change",
            "charge", "choice", "choose", "church", "circle", "client", "closed", "closer", "coffee", "column",
            "combat", "coming", "common", "copper", "corner", "costly", "cotton", "county", "couple", "course",
            "cousin", "create", "credit", "crisis", "custom", "damage", "danger", "dealer", "debate", "decade",
            "decide", "defeat", "defend", "define", "degree", "demand", "depend", "deputy", "desert", "design",
            "desire", "detail", "device", "differ", "dinner", "direct", "doctor", "dollar", "domain", "double",
            "driven", "driver", "during", "easily", "eating", "editor", "effect", "effort", "eighth", "either",
            "eleven", "empire", "employ", "enable", "ending", "energy", "engage", "engine", "enough", "ensure",
            "entire", "entity", "equity", "escape", "estate", "ethnic", "exceed", "except", "excess", "expand",
            "expect", "expert", "export", "extend", "extent", "fabric", "facing", "factor", "failed", "fairly",
            "fallen", "family", "famous", "father", "fellow", "female", "figure", "filing", "finger", "finish",
            "fiscal", "flight", "flying", "follow", "forced", "forest", "forget", "formal", "format", "former",
            "foster", "fourth", "friend", "future", "garden", "gather", "gender", "gentle", "global", "golden",
            "ground", "growth", "guilty", "handed", "handle", "happen", "hardly", "headed", "health", "height",
        ]
        let tailAndInflectedValidWords = [
            "tallow", "saffron", "coyotes", "lanterns", "orchards", "glaciers", "walnuts", "falcons", "beacons", "harbors",
            "meadows", "canopies", "velvets", "paradox", "monolith", "runtimes", "rewrites", "compilers", "decoders", "encoders",
            "latches", "buffers", "tensors", "shaders", "kernels", "commits", "rebases", "merges", "workloads", "pipelines",
            "badgers", "sparrows", "thistles", "brambles", "pebbles", "caverns", "galleons", "tankards", "goblets", "satchels",
            "buckles", "ferries", "quarries", "pastures", "marshes", "cypress", "hemlock", "juniper", "redwood", "sycamore",
            "halibut", "mackerel", "anchovy", "herring", "haddock", "scallops", "mussels", "oysters", "lobsters", "minnows",
            "anvil", "chisel", "mallet", "trowel", "pliers", "ratchet", "gasket", "piston", "turbine", "nozzle",
            "prism", "quasar", "nebula", "pulsar", "zenith", "nadir", "vortex", "matrix", "tensor", "vector",
            "sonnet", "ballad", "stanza", "chorus", "lyrics", "tempo", "timbre", "octave", "chords", "rhythm",
            "fresco", "mosaic", "pastel", "canvas", "sketch", "carving", "pottery", "glaze", "kilns", "looms",
            "cobalt", "nickel", "quartz", "granite", "basalt", "marble", "pumice", "topaz", "garnet", "jasper",
            "fennel", "nutmeg", "cloves", "thyme", "chives", "sorrel", "turnip", "radish", "celery", "squash",
            "osprey", "magpie", "plover", "thrush", "wren", "heron", "egret", "stork", "crane", "finch",
            "otter", "beaver", "marten", "weasel", "ferret", "bobcat", "cougar", "jackal", "gazelle", "iguana",
            "tundra", "steppe", "lagoon", "atoll", "fjord", "ravine", "gorge", "butte", "mesa", "plateau",
        ]

        var cleanTotal = 0
        var cleanFalsePositives = 0

        for (passIdx, wordList) in [(0, commonCleanWords), (1, commonCleanWords)] {
            for word in wordList {
                resetField("they saw ")
                let prefixLen = target.text.count
                for (i, ch) in word.enumerated() {
                    let key = engine.layout.key(.character(String(ch)))!
                    let dx: CGFloat = passIdx == 0 ? 0 : (i % 2 == 0 ? 7.5 : -7.5)
                    let dy: CGFloat = passIdx == 0 ? 0 : (i % 3 == 0 ? 5.5 : -5.5)
                    tapPoint(CGPoint(x: key.frame.midX + dx, y: key.frame.midY + dy))
                }
                tapPoint(spaceCenter)
                let produced = Self.normalize(String(target.text.dropFirst(prefixLen)))
                cleanTotal += 1
                if produced != word { cleanFalsePositives += 1 }
            }
        }

        let drifts: [(CGFloat, CGFloat)] = [(0, 0), (13.2, 4.0), (-13.2, -4.0), (12.5, -6.5)]
        for (dx, dy) in drifts {
            for (wIdx, word) in tailAndInflectedValidWords.enumerated() {
                guard engine.autocorrect.knowsAsTyped(word) else { continue }
                resetField(wIdx % 2 == 0 ? "the " : "with ")
                let prefixLen = target.text.count
                for (i, ch) in word.enumerated() {
                    let key = engine.layout.key(.character(String(ch)))!
                    let hit = key.hitFrame
                    let px = key.frame.midX + (i == 0 ? dx : 0)
                    let py = key.frame.midY + (i == 0 ? dy : 0)
                    let p = CGPoint(
                        x: min(max(px, hit.minX + 2.5), hit.maxX - 2.5),
                        y: min(max(py, hit.minY + 2.5), hit.maxY - 2.5)
                    )
                    tapPoint(p)
                }
                tapPoint(spaceCenter)
                let produced = Self.normalize(String(target.text.dropFirst(prefixLen)))
                cleanTotal += 1
                if produced != word { cleanFalsePositives += 1 }
            }
        }

        let urlShards = [
            "user@example.com", "admin@anoma.ly", "docs@github.com", "team@swift.org", "ops@cloudflare.com",
            "https://example.com", "https://github.com/org", "https://swift.org/blog", "https://anoma.ly/hex", "https://rust-lang.org",
        ]
        for pass in 0..<50 {
            let item = urlShards[pass % urlShards.count]
            let isEmail = item.contains("@")
            let urlRig = try makeRig()
            defer { urlRig.defaults.removePersistentDomain(forName: urlRig.suiteName) }
            urlRig.target.keyboardType = isEmail ? .emailAddress : .URL
            urlRig.target.insertText(item)
            urlRig.engine.configureForField()
            let sp = CGPoint(x: urlRig.engine.layout.key(.space)!.frame.midX, y: urlRig.engine.layout.key(.space)!.frame.midY)
            urlRig.engine.touchBegan(id: 1, at: sp)
            urlRig.engine.touchEnded(id: 1, at: sp)
            urlRig.advanceClock(0.18)
            urlRig.engine.touchBegan(id: 1, at: sp)
            urlRig.engine.touchEnded(id: 1, at: sp)
            cleanTotal += 1
            if urlRig.target.text != item + "  " { cleanFalsePositives += 1 }
        }

        latenciesMs.sort()
        let tapTop1Pct = Double(tapTop1) * 100.0 / Double(max(1, tapTotal))
        let tapTop3Pct = Double(tapTop3) * 100.0 / Double(max(1, tapTotal))
        let cleanFpPct = Double(cleanFalsePositives) * 100.0 / Double(max(1, cleanTotal))
        let p50Ms = Self.percentile(latenciesMs, 0.50)
        let p95Ms = Self.percentile(latenciesMs, 0.95)

        print(String(
            format: "HEX-BENCH-TAP total=%d top1=%d (%.2f%%) top3=%d (%.2f%%) retype=%d/%d cleanTotal=%d cleanFP=%d (%.2f%%) p50_ms=%.3f p95_ms=%.3f",
            tapTotal, tapTop1, tapTop1Pct, tapTop3, tapTop3Pct, retypeHits, retypeTotal,
            cleanTotal, cleanFalsePositives, cleanFpPct, p50Ms, p95Ms
        ))

        XCTAssertGreaterThanOrEqual(tapTotal, 1_000)
        XCTAssertGreaterThanOrEqual(cleanTotal, 1_000)
        XCTAssertEqual(retypeHits, retypeTotal, "backspace-erased and retyped words must never re-correct")
        XCTAssertEqual(cleanFalsePositives, 0, "clean valid words and URLs/emails must have 0 false positives")
        XCTAssertLessThan(p95Ms, 15.0)
    }
}

extension AutocorrectBenchmarkTests {
    func testGermanTypingBenchmark() throws {
        let rig = try makeRig(language: .german)
        defer { rig.defaults.removePersistentDomain(forName: rig.suiteName) }
        let engine = rig.engine, target = rig.target
        let model = try XCTUnwrap(engine.letterOdds)
        XCTAssertEqual(model.language, "de")
        let settings = TypingJournalSettings(defaults: rig.defaults)
        engine.journal = TypingJournal(directory: nil, settings: settings)
        var times: [Double] = []
        var slow: [String] = []

        func reset(_ context: String) {
            while target.hasText { target.deleteBackward() }
            target.insertText(context)
            rig.advanceClock(1)
            engine.textDidChange()
        }

        func type(_ text: String, offset: CGFloat = 0) throws {
            for (i, ch) in text.enumerated() {
                let key = try XCTUnwrap(engine.layout.key(ch == " " ? .space : .character(String(ch))))
                let point = CGPoint(x: key.frame.midX + (i.isMultiple(of: 2) ? offset : -offset),
                                    y: key.frame.midY + offset / 2)
                let start = CACurrentMediaTime()
                engine.touchBegan(id: 1, at: point)
                engine.touchEnded(id: 1, at: point)
                let milliseconds = (CACurrentMediaTime() - start) * 1_000
                times.append(milliseconds)
                if milliseconds > 2 { slow.append(String(text.prefix(i + 1))) }
                rig.advanceClock(0.12)
            }
        }

        let clean = """
        haus auto zeit leben frage essen reise arbeit morgen bescheid
        sperrbildschirm schichtplanung tastatureinstellungen bahnsteig wochenende arbeitszeit abendessen haustür regenschirm kindergärten
        checken irgendwie halt krass mega eigenen geklappt genau ziemlich gerade
        schreibst arbeiten gelaufen gesehen meinen deine unserer unterwegs gemacht wirklich
        deployen meeting branch nice tldr check commit feature review update
        team sprint chat code link app push ticket mail test
        """.split(whereSeparator: \.isWhitespace).map(String.init)
        XCTAssertEqual(clean.count, 60)
        let dictionary = SystemTextChecker(language: "de_DE")
        let titleOnly = clean.filter { !dictionary.isWordValid($0) && dictionary.isWordValid($0.capitalized) }
        print("DE-EVAL title-only \(titleOnly), outside-model \(clean.filter { model.index(of: $0) == nil }.count)")
        for offset: CGFloat in [0, 6] {
            var changed: [String] = []
            for word in clean {
                reset("heute ")
                try type(word + " ", offset: offset)
                let expected = "heute " + word + " "
                if target.text.lowercased() != expected { changed.append("\(word) → \(target.text)") }
            }
            print("DE-EVAL offset \(offset) changed \(changed.count)/\(clean.count) \(changed)")
            XCTAssertEqual(changed, [])
        }
        let spatial = engine.autocorrect.decoder
        engine.autocorrect.decoder = nil
        let dictionaryChanges = clean.filter { word in
            guard let fix = engine.autocorrect.replacementOnSpace(beforeInput: "heute " + word, field: .text,
                                                                  autocorrectionType: .default) else { return false }
            return fix.replacement.lowercased() != word
        }
        print("DE-EVAL dictionary changed \(dictionaryChanges.count)/\(clean.count) \(dictionaryChanges)")
        XCTAssertTrue(dictionaryChanges.isEmpty)
        engine.autocorrect.decoder = spatial
        let mixed = ["meeting", "branch", "nice", "commit", "feature", "review", "update", "check"]
        let offered = mixed.filter { word in
            let prefix = "unser " + word.dropLast()
            return engine.autocorrect.suggestions(beforeInput: prefix, field: .text, autocorrectionType: .default,
                                                   predictionModel: model).contains { $0.replacement.lowercased() == word }
        }
        print("DE-EVAL completions \(offered.count)/\(mixed.count) \(offered)")
        XCTAssertGreaterThanOrEqual(offered.count, 7)
        let fixes = [("ihr seit", "hier", "seid"), ("schon seid", "jahren", "seit"),
                     ("ich hoffe das", "wir", "dass"), ("ich nehme dass", "buch", "das"),
                     ("ich sehe denn", "mann", "den"), ("es ist den", "auch", "denn"),
                     ("und wen", "ich", "wenn"), ("für wenn", "ist", "wen"),
                     ("immer wider", "und", "wieder"), ("ganz wieder", "erwarten", "wider")]
        let hits = fixes.filter { before, next, expected in
            guard let word = before.split(separator: " ").last.map(String.init) else { return false }
            return engine.autocorrect.revision(of: word, before: before, next: next, field: .text,
                                                autocorrectionType: .default) == expected
        }
        print("DE-EVAL context \(hits.count)/\(fixes.count) \(hits)")
        XCTAssertGreaterThanOrEqual(hits.count, 7)
        let phrases = [("unser", "meeting"), ("mein", "team"), ("heute", "abend"), ("bitte", "schicken")]
        for _ in 0..<3 {
            for (first, second) in phrases {
                reset("")
                try type(first + " " + second + " ")
            }
        }
        var top = 0
        for (first, second) in phrases {
            reset(first + " ")
            if engine.suggestions.first?.replacement.lowercased() == second { top += 1 }
        }
        print("DE-EVAL top1 \(top)/\(phrases.count)")
        XCTAssertEqual(top, phrases.count)
        let typos = [("tastatru", "tastatur"), ("shcicht", "schicht"), ("meteing", "meeting")]
        for (typed, meant) in typos {
            for _ in 0..<2 { engine.journal?.record(.retyped, typed: typed, final: meant, language: "de") }
        }
        engine.autocorrect.applyLearning(try XCTUnwrap(engine.journal).typingLearning)
        let corrected = typos.filter { typed, meant in
            engine.autocorrect.replacementOnSpace(beforeInput: typed, field: .text,
                                                  autocorrectionType: .default)?.replacement.lowercased() == meant
        }
        XCTAssertEqual(corrected.count, typos.count)
        print("DE-EVAL over 2 ms \(slow.count), max \(times.max() ?? 0) \(slow.prefix(12))")
        let mean = times.reduce(0, +) / Double(times.count)
        print("DE-EVAL typos \(corrected.count)/\(typos.count), keys \(times.count), mean \(mean), p95 \(Self.percentile(times.sorted(), 0.95)) ms")
    }
}

extension AutocorrectBenchmarkTests {
    /// Center taps on the German layout. The synthetic fixture fixes the exact samples
    /// (seed 293) so that model, dictionary and decoder changes see identical errors.
    private struct GermanCorpus: Decodable {
        let transpositions, omissions, duplicates, neighbors, spaces: [[String]]
        let words, sentences: [String]
    }

    private func typeGerman(_ word: String, after context: String, in rig: Rig) throws -> String {
        while rig.target.hasText { rig.target.deleteBackward() }
        if !context.isEmpty { rig.target.insertText(context) }
        rig.advanceClock(1)
        rig.engine.textDidChange()
        for ch in word + " " {
            let key = try XCTUnwrap(rig.engine.layout.key(ch == " " ? .space : .character(String(ch))))
            let point = CGPoint(x: key.frame.midX, y: key.frame.midY)
            rig.engine.touchBegan(id: 1, at: point)
            rig.engine.touchEnded(id: 1, at: point)
            rig.advanceClock(0.12)
        }
        XCTAssertTrue(rig.target.text.hasPrefix(context))
        return rig.target.text.dropFirst(context.count).trimmingCharacters(in: .whitespaces).lowercased()
    }

    func testGermanTypoAndCleanPrecision() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "german-typing", withExtension: "json"))
        let corpus = try JSONDecoder().decode(GermanCorpus.self, from: Data(contentsOf: url))
        func score(_ cases: [[String]]) throws -> Int {
            let rig = try makeRig(language: .german)
            defer { rig.defaults.removePersistentDomain(forName: rig.suiteName) }
            XCTAssertEqual(cases.count, 300)
            var hits = 0
            for row in cases {
                guard row.count == 3 else {
                    XCTFail("Expected context, typed, intended")
                    return 0
                }
                if try typeGerman(row[1], after: row[0], in: rig) == row[2] { hits += 1 }
            }
            return hits
        }
        let edits = try [corpus.transpositions, corpus.omissions, corpus.duplicates, corpus.neighbors].map(score)
        let spaces = try score(corpus.spaces)
        print("DE-EVAL edits \(edits), spaces \(spaces), total \(edits.reduce(0, +) + spaces)/1500")
        XCTAssertGreaterThanOrEqual(edits.reduce(0, +), 970)
        XCTAssertGreaterThanOrEqual(spaces, 222)

        XCTAssertEqual(corpus.words.count, 150)
        XCTAssertEqual(corpus.sentences.count, 211)
        for (context, inputs) in [("ich sah ", corpus.words), ("", corpus.sentences)] {
            let rig = try makeRig(language: .german)
            defer { rig.defaults.removePersistentDomain(forName: rig.suiteName) }
            for input in inputs {
                XCTAssertEqual(try typeGerman(input, after: context, in: rig), input)
            }
        }
    }

    func testGermanSlipsDoNotBecomePersonalPredictions() throws {
        let rig = try makeRig(language: .german)
        defer { rig.defaults.removePersistentDomain(forName: rig.suiteName) }
        rig.engine.journal = TypingJournal(directory: nil, settings: TypingJournalSettings(defaults: rig.defaults))
        for (typed, expected) in [("vieleicht", "vielleicht"), ("warscheinlich", "wahrscheinlich"),
                                  ("villeicht", "vielleicht"), ("undauch", "und auch"), ("wennich", "wenn ich"),
                                  ("immernoch", "immer noch"), ("keineahnung", "keine ahnung"),
                                  ("gesehenn", "gesehen"), ("hats", "hast"), ("hire", "hier")] {
            XCTAssertEqual(try typeGerman(typed, after: "", in: rig), expected, typed)
            XCTAssertEqual(rig.engine.autocorrect.learnedWords.usage.frequency(typed), 0, typed)
        }
        for _ in 0..<2 {
            XCTAssertEqual(try typeGerman("das war warscheinlich", after: "", in: rig), "das war wahrscheinlich")
        }
        XCTAssertNil(rig.engine.autocorrect.learnedWords.usage.followers(after: "war")["warscheinlich"])
        _ = try typeGerman("ich will", after: "", in: rig)
        XCTAssertFalse(rig.engine.suggestions.contains { $0.replacement.lowercased() == "be" })
        _ = try typeGerman("will", after: "i ", in: rig)
        XCTAssertTrue(rig.engine.suggestions.contains { $0.replacement.lowercased() == "be" })
        XCTAssertEqual(try typeGerman("hire", after: "we ", in: rig), "hire")
        XCTAssertEqual(try typeGerman("hats", after: "many ", in: rig), "hats")

        let partner = AutocorrectEngineTests.StubChecker()
        partner.valid = ["hire", "hats", "we", "many"]
        rig.engine.autocorrect.setPartner(.english, available: ["de_DE", "en_US"], checker: partner)
        XCTAssertNotNil(rig.engine.autocorrect.workingPartner)
        XCTAssertEqual(try typeGerman("hire", after: "bin ", in: rig), "hier")
        XCTAssertEqual(try typeGerman("hats", after: "du ", in: rig), "hast")
        XCTAssertEqual(try typeGerman("hire", after: "we ", in: rig), "hire")
    }

    func testGermanRevertWithLearningDisabledOrIncognito() throws {
        for incognito in [true, false] {
            let rig = try makeRig(language: .german)
            defer { rig.defaults.removePersistentDomain(forName: rig.suiteName) }
            let settings = TypingJournalSettings(defaults: rig.defaults)
            settings.isEnabled = incognito
            settings.incognito = incognito
            rig.engine.journal = TypingJournal(directory: nil, settings: settings)
            for (typed, fixed) in [("nihct", "nicht"), ("fuer", "für")] {
                XCTAssertEqual(try typeGerman(typed, after: "das ist ", in: rig), fixed)
                rig.advanceClock(1)
                rig.engine.deleteBackward()
                rig.engine.revertCorrection()
                XCTAssertEqual(rig.target.text, "das ist " + typed)
                let space = try XCTUnwrap(rig.engine.layout.key(.space))
                let center = CGPoint(x: space.frame.midX, y: space.frame.midY)
                rig.engine.touchBegan(id: 1, at: center)
                rig.engine.touchEnded(id: 1, at: center)
                XCTAssertEqual(rig.target.text, "das ist " + typed + " ")
            }
            XCTAssertTrue(rig.defaults.dictionaryRepresentation().keys.filter(LearnedWordsStore.isScopedKey).isEmpty)
        }
    }
}
