#if compiler(>=6.3)
import Foundation
import TellCore
import TellMeetings
import Testing
@testable import SuperWispr

struct MeetingLifecycleModelTests {
    private enum Step: CaseIterable {
        case audio, highlight, disconnect, mic, airPods, bluetooth, sleep, wake
        case dictate, stopDictation, lowStorage, tryRelease
    }

    private enum Failure: Error {
        case start, journal, state, privacy, highlight, audio, completion
    }

    @Test func seededLifecycle() async throws {
        _ = try await #require(processExitsWith: .success) {
            try await Self.runSeeds()
        }
    }

    @MainActor private static func runSeeds() async throws {
        for seed in 1...25 {
            let profile: MeetingPrivacyProfile = seed == 25 ? .privat : seed.isMultiple(of: 2) ? .point : .kunde
            var rng = UInt64(seed)
            var steps: [Step] = [.highlight, .dictate, .audio, .stopDictation, .disconnect, .airPods, .audio]
            for _ in 0..<24 {
                rng = rng &* 6364136223846793005 &+ 1
                steps.append(Step.allCases[Int(rng >> 32) % Step.allCases.count])
            }
            steps += [.wake, .bluetooth, .sleep, .wake, .mic, .audio, .lowStorage, .audio, .tryRelease]
            do {
                try await exercise(steps, profile: profile)
            } catch let failure as Failure {
                for i in steps.indices.reversed() {
                    var shorter = steps
                    shorter.remove(at: i)
                    do { try await exercise(shorter, profile: profile) }
                    catch let error as Failure where error == failure { steps = shorter }
                    catch { continue }
                }
                throw NSError(domain: "seed \(seed), \(failure), \(steps)", code: seed)
            }
        }
    }

    private static func cHomeIsEmpty() -> Bool { !FileManager.default.fileExists(atPath: TellHome.url.appendingPathComponent("data/meetings").path) }

    @MainActor private static func exercise(_ steps: [Step], profile: MeetingPrivacyProfile) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        guard setenv("SUPERWISPR_HOME", root.path, 1) == 0, TellHome.url.path == root.path else { throw Failure.start }
        WebhookService.shared = .preview(endpoints: [], delivery: [:])
        guard cHomeIsEmpty() else { throw Failure.journal }
        let suite = "tell.lifecycle.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let clock = MeetingsContracts.Clock(0)
        let c = MeetingsController(defaults: UserDefaults(suiteName: suite)!)
        c.archiveStore = MeetingArchive(keys: InMemoryJournalKey())
        c.monotonic = { clock.now }
        c.now = { Date(timeIntervalSince1970: 1_800_000_000 + clock.now) }
        c.diskFree = { 50_000_000_000 }
        c.ownerName = "Test"
        c.enricher = ExtractiveEnricher()
        c.recognitionReady = { true }
        c.transcribe = { _ in "Synthetic" }
        var capture: FakeMeetingCapture?
        c.makeCapture = { mic, system in
            let source = FakeMeetingCapture(mic: mic, system: system)
            capture = source
            return source
        }
        c.newMeeting()
        c.mode = .consentAudio
        c.setProfile(profile)
        guard c.start(consentChannel: .chat), let source = capture, let id = c.meeting?.id else { throw Failure.start }
        let pcm = MeetingsContracts.speech(0.25)
        var mic = [Int16](), system = [Int16]()
        var disconnected = false, asleep = false, halted = false, dictating = false
        var marks = [Double]()
        for step in [.audio] + steps {
            switch step {
            case .audio where !asleep:
                source.system.append(pcm, t: clock.now)
                if !halted { system += pcm }
                if !disconnected {
                    source.mic.append(pcm, t: clock.now)
                    if !halted { mic += dictating ? [Int16](repeating: 0, count: pcm.count) : pcm }
                }
                clock.advance(0.25)
            case .highlight:
                c.markMoment()
                if clock.now - (marks.last ?? -10) >= 2 { marks.append(clock.now) }
            case .sleep, .disconnect:
                disconnected = true
                c.handleRoute(.init(track: .microphone, phase: .lost, t: clock.now))
                if step == .sleep {
                    asleep = true
                    c.handleRoute(.init(track: .system, phase: .lost, t: clock.now))
                    clock.advance(8)
                }
            case .wake, .mic, .airPods, .bluetooth:
                if step == .wake {
                    asleep = false
                    c.handleRoute(.init(track: .system, phase: .restored, t: clock.now))
                }
                if !asleep && disconnected {
                    disconnected = false
                    c.handleRoute(.init(track: .microphone, phase: .restored, t: clock.now, device: String(describing: step)))
                }
            case .dictate:
                dictating = true
                c.beginDictationExclusion(token: 1)
            case .stopDictation:
                dictating = false
                c.endDictationExclusion(token: 1)
            case .lowStorage:
                halted = true
                c.diskFree = { 0 }
                c.checkDisk()
            case .tryRelease: c.setProfile(.privat)
            case .audio: break
            }
            guard c.isRecording, c.audioHalted == halted, c.reconnecting.contains(.microphone) == disconnected,
                  c.reconnecting.contains(.system) == asleep else { throw Failure.state }
            guard c.commit(), let saved = c.archiveStore.meeting(id), saved.endedAt == nil else { throw Failure.journal }
            guard saved.profile == profile, AgentShareStore.canShare(saved) == (profile == .privat) else { throw Failure.privacy }
            guard saved.markers.filter({ $0.kind == .highlight }).map(\.t) == marks else { throw Failure.highlight }
        }
        await c.stop(summarize: false)
        await c.stop(summarize: false)
        guard c.isFinished, !c.finishing, source.stopped == 1, let saved = c.archiveStore.meeting(id),
              saved.endedAt != nil, saved.profile == profile, c.archiveStore.recover().isEmpty else { throw Failure.completion }
        guard c.canExportMeeting == (profile == .privat) else { throw Failure.privacy }
        let dir = MeetingAudioRecovery.directory(saved, audioRoot: MeetingsController.audioRoot)
        let files = MeetingAudioRecovery.files(audioDirectory: dir)
        for (track, samples) in [("mic", mic), ("system", system)] {
            guard let urls = files[track], urls.count == 1, try WavReader.read16kMono(urls[0].path) == samples else {
                throw Failure.audio
            }
        }
    }
}
#endif
