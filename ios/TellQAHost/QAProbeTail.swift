import Foundation
import Observation
import os

/// Live tail of Tell's keyboard probe log in the shared App Group plus this process's memory.
@MainActor
@Observable
final class QAProbeTail {
    nonisolated static let appGroup = "group.app.usetell.tell"
    static let maxLines = 40

    private(set) var tail = "–"
    private(set) var memory = "–"

    private let logURL = FileManager.default
        .containerURL(forSecurityApplicationGroupIdentifier: QAProbeTail.appGroup)?
        .appendingPathComponent("keyboard-capture-probe.log")

    func run() async {
        while !Task.isCancelled {
            refresh()
            try? await Task.sleep(for: .seconds(2))
        }
    }

    func refresh() {
        memory = Self.memoryLine()
        guard let logURL else {
            tail = "App Group \(Self.appGroup) nicht verfügbar"
            return
        }
        guard let data = try? Data(contentsOf: logURL), let text = String(data: data, encoding: .utf8) else {
            tail = "Noch kein keyboard-capture-probe.log"
            return
        }
        // Device services cannot read the root of an App Group on recent iOS.
        // Export only timing and memory readings, never free-form messages or audio routes.
        if ProcessInfo.processInfo.arguments.contains("--qa-export-metrics") {
            let metrics = text.split(whereSeparator: \.isNewline).compactMap { line -> String? in
                guard let stamp = line.prefixMatch(of: #/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z /#) else { return nil }
                let timing = line.firstMatch(of: #/(?:first audio|warm start: recorder running) [+-]?\d+ ms after touch-down(?: \((?:(?:start|web view|page|script|devices|getUserMedia|held microphone|microphone|audio|started|first buffer) [+-]?\d*(?:, )?)+\))?/#)
                let completion = line.firstMatch(of: #/(?:inserted [0-9]+ ms after release|transcribed in [0-9]+[.][0-9]+ s)/#)
                let focus = line.firstMatch(of: #/(?:first signal [+-]?\d+ ms|playback activation failed|asked the audio the capture interrupted to resume|other audio already playing at release|web capture started in \d+ ms)/#)
                let memory = line.firstMatch(of: #/\[footprint [\d.]+ MB, peak [\d.]+ MB, headroom [\d.]+ MB\]/#)
                let readings = [timing?.output, completion?.output, focus?.output, memory?.output].compactMap { $0 }
                return readings.isEmpty ? nil : String(stamp.output) + readings.joined(separator: " ")
            }
            try? metrics.suffix(400).joined(separator: "\n").write(
                to: URL.cachesDirectory.appendingPathComponent("keyboard-metrics.log"), atomically: true, encoding: .utf8
            )
            return
        }
        tail = text.split(whereSeparator: \.isNewline).suffix(Self.maxLines).joined(separator: "\n")
    }

    /// QA only. Allowlisted transitions since the test began, never transcript or device names.
    static func holdEvents(since start: TimeInterval) -> String {
        guard let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)?
            .appendingPathComponent("keyboard-capture-probe.log"),
            let text = try? String(contentsOf: url, encoding: .utf8) else { return "no log" }
        let cutoff = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: start))
        return text.split(whereSeparator: \.isNewline).suffix(180).compactMap { line -> String? in
            guard line.prefix(20) >= cutoff[...] else { return nil }
            let event = line.firstMatch(of: #/microphone (?:held [0-9]+ s|not held: (?:other audio was playing|no strip to show it in|Bluetooth route|Low Power Mode|Sofortstart is off)|hold ended(?: in the page)?: (?:time|muted|ended|stop|other audio started|Bluetooth route|typing|keyboard hidden|memory warning|Sofortstart off or Low Power Mode))/#)
            if let event { return String(event.output) }
            // Only fixed labels and timings. Never export error details, device names or text.
            if let processor = line.firstMatch(of: #/audio processor: (?:worklet|script processor)/#) { return String(processor.output) }
            if let stop = line.firstMatch(of: #/page stop: hold asked [0-9]+ ms, drained (?:true|false), context (?:running|suspended|closed|interrupted|none|-), track (?:live|ended|none|-)(?: muted)?, holding (?:true|false)/#) { return String(stop.output) }
            if let action = line.firstMatch(of: #/touch-down capture (?:kept|discarded) after [0-9]+ ms|web capture started in [0-9]+ ms|capture timed out|capture process ended|WebKit capture process ended|FAILED at touch-down|FAILED:|capture silent for [0-9]+ s|capture interrupted|ended quietly|cancelled|context (?:running|interrupted|suspended|closed), track (?:live|muted|ended)|stopped after [0-9.]+ s, frames=[0-9]+|NotAllowedError|NotReadableError|InvalidStateError/#) {
                return String(action.output)
            }
            if line.contains("held microphone's own audio") { return "held microphone's own audio" }
            if let plan = line.firstMatch(of: #/cold start (?:(?:over music|quiet):(?: [a-z]+ [+-][0-9]+)+|page [+-][0-9]+)/#) { return String(plan.output) }
            if let first = line.firstMatch(of: #/first audio [+-]?[0-9]+ ms after touch-down \((?:(?:start|web view|page|script|devices|getUserMedia|held microphone|microphone|audio|started|first buffer) [+-]?[0-9-]*(?:, )?)+\)/#),
               !line.contains(", held microphone ") { return String(first.output) }
            let status = line.firstMatch(of: #/(?:live: (?:skipped, short of memory|stopped, short of memory|stopped for a memory warning|none for this dictation|stopped after [0-9.]+ s, first words (?:none|[0-9]+ ms))|ended quietly: no speech|no text: (?:too quiet|loud enough)|warm start: recorder running [+-]?[0-9]+ ms after touch-down|inserted [0-9]+ ms after release|first audio [+-]?[0-9]+ ms after touch-down)/#)
            if let status, line.contains("first audio "), line.contains(", held microphone ") {
                return "reused microphone, " + String(status.output)
            }
            return status.map { String($0.output) }
        }.joined(separator: ", ")
    }

    /// When, and how many seconds, the last warm dictation heard and wrote: numbers only.
    static func lastWarmLength() -> String? {
        guard let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)?
            .appendingPathComponent("keyboard-capture-probe.log"),
            let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return text.matches(of: #/\S+Z warm dictation: heard [\d.]+ s, wrote [\d.]+ s/#).last.map { String($0.output) }
    }

    static func memoryLine() -> String {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        let footprint = result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
        let available = Double(os_proc_available_memory()) / 1_048_576
        return String(format: "footprint %.1f MB · headroom %.1f MB", footprint, available)
    }
}
