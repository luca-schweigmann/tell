import Foundation
import TellCore
import Testing
@testable import TellMeetings

struct MeetingAudioTests {
    static func syllables(_ db: Double) -> [Int16] {
        let peak = 32_768 * pow(10, db / 20) * sqrt(2)
        return (0..<48_000).map { i in
            let time = Double(i) / 16_000
            let envelope = max(0, sin(2 * .pi * 3 * time))
            return Int16((peak * envelope * sin(2 * .pi * 210 * time)).rounded())
        }
    }

    @Test(arguments: [-48, -52, -56, -58])
    func quietMeetingRecovery(db: Int) async throws {
        let root = WeakHardwareMeetingsTests.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = Meeting(id: "softaudio01", title: "", startedAt: Date(), profile: .privat,
                              consent: ConsentRecord(mode: .consentAudio, givenAt: Date(), by: .chat),
                              owner: Attendee(name: "Test"))
        let input = Self.syllables(Double(db))
        #expect(SpeechGate.pre(input) != nil)
        try WeakHardwareMeetingsTests.writeTracks(root, meeting, mic: input, system: input)
        let result = try await MeetingAudioRecovery.retranscribe(meeting, audioRoot: root, onDevice: true) { pcm in
            SpeechGate.pre(pcm) == nil ? "Stimme" : ""
        }
        #expect(result.added.map(\.role).contains(.me))
        #expect(result.added.map(\.role).contains(.them))
        let files = MeetingAudioRecovery.files(audioDirectory: MeetingAudioRecovery.directory(meeting, audioRoot: root))
        for file in files.values.flatMap({ $0 }) {
            #expect(try WavReader.read16kMono(file.path) == input)
        }
    }

    static func noise(count: Int, peak: Int) -> [Int16] {
        var seed: UInt64 = 2026
        return (0..<count).map { _ in
            seed = seed &* 6364136223846793005 &+ 1
            return Int16(Int(seed >> 32) % (2 * peak + 1) - peak)
        }
    }

    @Test func silenceRoomAndTypingStayClosed() {
        for peak in [0, 14, 90, 500] {
            let noise = Self.noise(count: 160_000, peak: peak)
            #expect(MeetingAudioLeveler.prepare(noise) == nil)
            let silence = [Int16](repeating: 0, count: 8_000)
            #expect(MeetingAudioLeveler.prepare(silence + noise + silence) == nil)
            var typing = noise
            for offset in stride(from: 2_000, to: typing.count, by: 2_173) {
                for i in offset..<min(offset + 120, typing.count) { typing[i] = 8_000 }
            }
            #expect(MeetingAudioLeveler.prepare(typing) == nil)
        }
    }

    @Test func mixedDistanceCappedGainAndLimiter() throws {
        let loud = Self.syllables(-16)
        let room = Self.noise(count: loud.count, peak: 25)
        var soft = Self.syllables(-56)
        soft[20_000] = .max
        soft[20_001] = .min
        let input = loud + room + soft
        let output = try #require(MeetingAudioLeveler.prepare(input))
        #expect(output.count == input.count)
        #expect(output.prefix(loud.count).elementsEqual(loud))
        #expect(output[48_000..<96_000].elementsEqual(room))
        let gain = pow(10.0, Double(MeetingAudioLeveler.maxGainDB) / 20)
        #expect(zip(input, output).allSatisfy { abs(Double($1)) <= abs(Double($0)) * gain + 0.5 })
        #expect(output[116_000] > 28_000 && output[116_000] < Int16.max)
        #expect(output[116_001] < -28_000 && output[116_001] > Int16.min)
        #expect(SpeechGate.pre(Array(output.suffix(16_000))) == nil)
    }

    @Test func warningFollowsRecordedTimeAcrossIrregularBuffers() {
        var meter = MeetingAudibility()
        let steps: [(Int16, Int, MeetingAudibility.Status)] = [
            (0, 127_999, .audible), (0, 1, .silent), (0, 0, .silent),
            (30_000, 1_600, .silent), (0, 1_600, .silent),
            (50, 4_799, .silent), (50, 1, .quiet),
            (160, 128_000, .quiet), (250, 4_799, .quiet), (250, 1, .audible),
            (50, 127_999, .audible), (50, 1, .quiet), (0, 128_000, .silent)
        ]
        for (amplitude, length, expected) in steps {
            for i in stride(from: 0, to: length, by: 911) {
                meter.append(Array(repeating: amplitude, count: min(length - i, 911)))
            }
            #expect(meter.status == expected)
        }
    }

    @Test(arguments: [180, 450])
    func meetingPausesFollowTheRoom(peak: Int) throws {
        let cutter = PauseCutter.meeting
        let voice = (0..<48_000).map { Int16(4_000 * sin(Double($0) * 0.1)) }
        let room = Self.noise(count: voice.count + 8_000, peak: peak)
        let input = zip(voice, room).map(+) + room.suffix(8_000)
        let index = cutter.cut(input)
        let cut = try #require(index)
        #expect((voice.count..<(voice.count + 4_800)).contains(cut))
        let buffer = MemoryOnlyAudioBuffer(blockSeconds: 12)
        buffer.append(input, t: 0)
        #expect(buffer.takeChunk(using: cutter)?.samples.count == cut)
    }

    @Test func sustainedSoundIsNotTheNoiseFloor() {
        let voice = (0..<64_000).map { Int16(110 * sin(Double($0) * 0.1)) }
        #expect(PauseCutter.meeting.cut(voice) == nil)
        let loudRoom = [Float](repeating: 0.1, count: 300) + [Float](repeating: 0.02, count: 50)
        #expect(PauseCutter.meeting.cut(frameRMS: loudRoom) == nil)
    }

    @Test func quietSpeechIsNotAPause() throws {
        let near = Self.syllables(-16)
        let quiet = Array(Self.syllables(-56).prefix(32_000))
        let index = try #require(PauseCutter.meeting.cut(near + quiet + Array(repeating: 0, count: 8_000)))
        let lastSyllable = try #require(quiet.lastIndex { $0 != 0 })
        #expect(index > near.count + lastSyllable)
    }
}
