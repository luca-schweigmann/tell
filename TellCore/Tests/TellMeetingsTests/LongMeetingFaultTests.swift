import Foundation
import Testing
import TellCore
@testable import TellMeetings

@Suite("35 Minuten · synthetische 16-kHz-Spuren", .serialized)
struct LongMeetingFaultTests {
    typealias Fixtures = WeakHardwareMeetingsTests
    typealias Recovery = MeetingAudioRecovery
    let seconds = 35 * 60
    let rate = 16_000

    @Test func frozenSystemTapWithoutDeviceEvent() throws {
        let mic = MemoryOnlyAudioBuffer(blockSeconds: 12)
        let system = MemoryOnlyAudioBuffer(blockSeconds: 12)
        let healthy = TrackMeter(startedAt: 0), frozen = TrackMeter(startedAt: 0)
        var markers: [TimelineMarker] = []
        var micSamples = 0, systemSamples = 0
        let outage = 1020..<1065
        for second in 0..<seconds {
            // Der Inhalt kodiert die Sekunde. Eine Wiederholung kann keinen Verlust verdecken.
            let pcm = [Int16](repeating: Int16(1000 + second), count: rate)
            let t = Double(second)
            mic.append(pcm, t: t)
            let chunk = try #require(mic.takeBlock(force: true))
            try #require(chunk.t == t && chunk.samples == pcm)
            micSamples += chunk.samples.count
            let packet = Array(pcm.prefix(rate / 4))
            for i in 0..<4 {
                let now = t + Double(i) / 4
                healthy.record(packet, now: now, t: now)
                if !outage.contains(second) {
                    frozen.record(packet, now: now, t: now)
                    system.append(packet, t: now)
                }
            }
            let now = t + 0.75
            try #require(healthy.evaluate(now: now) == .ok)
            let health = frozen.evaluate(now: now)
            if second == 1022 {
                #expect(health == .noFrames(since: 1019.75))
            } else if second >= outage.upperBound {
                try #require(health == .ok)
            }
            for gap in frozen.takeInterruptions(now: now) {
                HotSwapTracker.recordGap(.system, start: gap.start, end: gap.end, in: &markers)
            }
            if second == 1050 {
                #expect(markers.count == 1 && markers.first?.detail == "Systemton fehlt ab 17:00 (keine Audiodaten)")
            }
            if (second + 1).isMultiple(of: 10) {
                while let block = system.takeBlock(force: true) {
                    let start = Int(block.t), end = start + block.samples.count / rate
                    try #require(!outage.overlaps(start..<end))
                    try #require(block.samples.first == Int16(1000 + start) && block.samples.last == Int16(999 + end))
                    systemSamples += block.samples.count
                }
            }
        }
        #expect(micSamples == 33_600_000 && systemSamples == (seconds - outage.count) * rate)
        #expect(mic.takeEvictions().isEmpty && system.takeEvictions().isEmpty)
        #expect(healthy.takeInterruptions(now: 2100).isEmpty)
        #expect(markers == [TimelineMarker(kind: .gap, t: 1020, detail: "Systemton fehlt von 17:00 bis 17:45 (keine Audiodaten)")])
    }

    @Test func airPodsOutAndBack() throws {
        let root = Fixtures.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let m = Fixtures.audioMeeting("routes3501")
        let disk = try ConsentAudioSink(directory: root, consent: m.consent)
        let ram = MemoryOnlyAudioBuffer(blockSeconds: 12)
        let sink = MeteredSink(TeeSink(ram, disk), meter: TrackMeter(startedAt: 0), clock: { 0 })
        var routes = CaptureRoutes(), tracker = HotSwapTracker()
        tracker.started(.microphone, device: "AirPods")
        var markers: [TimelineMarker] = []
        // 125 ms liegen unter beiden Jittergrenzen. Die explizite Route muss dennoch trennen.
        let gaps = [601 * 8..<(601 * 8 + 1), 1432 * 8..<(1435 * 8)]
        var delivered = 0, read = 0
        for tick in 0..<(seconds * 8) {
            if gaps.contains(where: { $0.lowerBound == tick }) {
                tracker.record(routes.interrupt(.microphone), in: &markers)
                sink.routeChanged()
                #expect(tracker.isInterrupted(.microphone))
            }
            if gaps.contains(where: { $0.contains(tick) }) { continue }
            if tick == gaps[0].upperBound { routes.connected(.microphone, device: nil) }
            if tick == gaps[1].upperBound { routes.connected(.microphone, device: "AirPods") }
            let t = Double(tick) / 8
            let pcm = [Int16](repeating: Int16(tick), count: rate / 8)
            sink.append(pcm, t: t)
            delivered += pcm.count
            if let event = routes.arrived(.microphone, t: t, count: pcm.count) {
                tracker.record(event, in: &markers)
                routes.connected(.microphone, device: "Späte Meldung")
            }
            if (tick + 1).isMultiple(of: 80) {
                disk.spool.flushNow()
                while let block = ram.takeBlock(force: true) {
                    let start = Int(block.t * 8)
                    let end = start + block.samples.count / (rate / 8)
                    try #require(!gaps.contains { $0.overlaps(start..<end) })
                    for j in start..<end {
                        let offset = (j - start) * (rate / 8)
                        try #require(block.samples[offset] == Int16(j))
                    }
                    read += block.samples.count
                }
            }
        }
        let result = disk.finish()
        let url = try #require(result.url)
        let track = try TrackAudio(files: [url])
        #expect(result.complete && disk.spool.writtenSamples == delivered)
        #expect(read == delivered && delivered == seconds * rate - 25 * (rate / 8))
        #expect(ram.takeEvictions().isEmpty && !tracker.isInterrupted(.microphone))
        #expect(track.spans.map(\.t) == [0, 601.125, 1435])
        #expect(track.spans.map(\.end) == [601, 1432, 2100])
        for span in track.spans {
            let first = try TrackAudio.read(span, from: span.t, to: span.t + 0.125)
            #expect(first.count == rate / 8 && first.first == Int16(span.t * 8))
        }
        for gap in sink.meter.takeInterruptions(now: 0) {
            HotSwapTracker.recordGap(.microphone, start: gap.start, end: gap.end, in: &markers)
        }
        #expect(markers.filter { $0.kind == .gap }.map(\.t) == [601, 1432])
        #expect(markers.first?.detail.contains("125 ms") == true)
        #expect(markers.filter { $0.kind == .routeChange }.map(\.t) == [601.125, 1435])
    }

    @Test func persistentWriteFailureKeepsLiveAudioAndOnlyTheDurablePrefix() throws {
        let root = Fixtures.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let m = Fixtures.audioMeeting("full3501")
        let disk = try ConsentAudioSink(directory: root, consent: m.consent)
        let ram = MemoryOnlyAudioBuffer()
        let sink = TeeSink(ram, disk)
        let boundary = UInt64(44 + 1800 * rate * 2)
        disk.spool.writeChunk = { file, data in
            if try file.offset() >= boundary { throw POSIXError(.ENOSPC) }
            try file.write(contentsOf: data)
        }
        var delivered = 0
        for start in stride(from: 0, to: seconds, by: 20) {
            let block = [Int16](repeating: Int16(start), count: 20 * rate)
            sink.append(block, t: Double(start))
            disk.spool.flushNow()
            let live = try #require(ram.takeBlock(force: true))
            try #require(live.t == Double(start) && live.samples == block)
            delivered += live.samples.count
        }
        #expect(disk.spool.persistentlyFailing && disk.spool.pendingSamples == RecordingSpool.maxPendingSamples)
        let result = disk.finish()
        let url = try #require(result.url)
        #expect(!result.complete && result.lostSamples == 300 * rate)
        #expect(disk.finish() == result)
        #expect(try TrackAudio(files: [url]).end == 1800)
        #expect(delivered == seconds * rate && ram.takeEvictions().isEmpty)
    }

    @Test func partialWriteRetryAndCrash() async throws {
        let root = Fixtures.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let live = Fixtures.seg("live", mic: true, 0, 2070, "Anfang")
        let crash = TimelineMarker(kind: .gap, t: 2070, detail: MeetingArchive.recoveredMarker)
        let m = Fixtures.audioMeeting("retry3501", segments: [live], markers: [crash])
        let dir = Recovery.directory(m, audioRoot: root).appendingPathComponent("mic")
        let disk = try ConsentAudioSink(directory: dir, consent: m.consent)
        let boundary = UInt64(44 + 1050 * rate * 2)
        // Erzwingt einen echten Teil-Write vor ENOSPC. Erst mit dem nächsten Block
        // kann der vollständige Puffer erneut geschrieben werden, unabhängig vom Timer.
        let block = Fixtures.silence(30)
        disk.spool.writeChunk = { file, data in
            if try file.offset() == boundary && data.count == block.count * 2 {
                try file.write(contentsOf: data.prefix(101))
                throw POSIXError(.ENOSPC)
            }
            try file.write(contentsOf: data)
        }
        for start in stride(from: 0, to: seconds, by: 30) {
            var samples = block
            samples[0] = Int16(start)
            if start == 2070 { samples.replaceSubrange(rate..<(rate * 3), with: Fixtures.tone(2, amp: 6000)) }
            disk.append(samples, t: Double(start))
            disk.spool.flushNow()
            if start == 1050 {
                #expect(disk.spool.writeFailed && disk.spool.writtenSamples == 1050 * rate)
                #expect(disk.spool.pendingSamples == 30 * rate)
            }
            if start == 1080 { #expect(!disk.spool.writeFailed && disk.spool.writtenSamples == 1110 * rate) }
        }
        #expect(disk.spool.droppedSamples == 0)
        disk.spool.simulateCrash()
        let healed = RecordingStore.recoverOrphans(in: dir)
        try #require(healed.count == 1)
        #expect(RecordingStore.recoverOrphans(in: dir).isEmpty)
        let track = try TrackAudio(files: healed)
        let span = try #require(track.spans.first)
        #expect(track.end == 2100 && span.count == 33_600_000)
        for t in stride(from: 0, to: seconds, by: 30) {
            let head = try TrackAudio.read(span, from: Double(t), to: Double(t) + 0.01)
            try #require(head.first == Int16(t))
        }
        let delta = try await Recovery.retranscribe(m, audioRoot: root, onDevice: true) { _ in "Ende" }
        try #require(delta.added.count == 1 && delta.resolved == [crash])
        let done = Recovery.apply(delta, to: m)
        #expect(done.segments.count == 2 && done.segments.first == live)
        #expect(Recovery.apply(delta, to: done).segments == done.segments)
        let retry = try await Recovery.retranscribe(done, audioRoot: root, onDevice: true) { _ in
            Issue.record("Doppelte Erkennung")
            return ""
        }
        #expect(retry.added.isEmpty && retry.resolved.isEmpty)
    }
}
