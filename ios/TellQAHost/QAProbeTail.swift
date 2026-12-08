import Foundation
import Observation
import os

/// Live tail of Tell's keyboard probe log in the shared App Group plus this process's memory.
@MainActor
@Observable
final class QAProbeTail {
    static let appGroup = "group.app.usetell.tell"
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
        tail = text.split(whereSeparator: \.isNewline).suffix(Self.maxLines).joined(separator: "\n")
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
