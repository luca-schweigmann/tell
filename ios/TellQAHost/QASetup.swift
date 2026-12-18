import Foundation

/// What a test sets up before the Tell keyboard opens.
///
/// - `--qa-set settings.keyboardHaptics=false` (any number of them): a setting in the App Group,
///   where Tell's own switch writes it. `=` with nothing behind it removes it again.
/// - `--qa-full-access on`: the report Tell's keyboard leaves when it runs with Full Access, just
///   now (`KeyboardBridge.recordFullAccess`). `gone` removes it.
/// - `--qa-load`: keeps every processor core busy for as long as the host runs, as a game or a
///   download does while someone dictates.
enum QASetup {
    static func apply() {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        let group = UserDefaults(suiteName: QAProbeTail.appGroup)
        for (option, setting) in zip(arguments, arguments.dropFirst()) where option == "--qa-set" {
            let parts = setting.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 2 else { continue }
            switch parts[1] {
            case "": group?.removeObject(forKey: parts[0])
            case "true": group?.set(true, forKey: parts[0])
            case "false": group?.set(false, forKey: parts[0])
            default: group?.set(parts[1], forKey: parts[0])
            }
        }
        if let option = arguments.firstIndex(of: "--qa-full-access"), option + 1 < arguments.count {
            fullAccess(on: arguments[option + 1] == "on", group: group)
        }
        guard arguments.contains("--qa-load") else { return }
        for _ in 0..<ProcessInfo.processInfo.activeProcessorCount + 2 {
            let thread = Thread {
                var x = 1.0
                while x > 0 { x = (x * 1.000_1).truncatingRemainder(dividingBy: 1_000) + 1 }
            }
            thread.qualityOfService = .userInitiated
            thread.start()
        }
        #endif
    }

    /// "list: on|off|unknown, full access: on|unconfirmed". Full Access counts only when Tell's
    /// keyboard said so since `opened`; without it the keyboard may be unable to say anything.
    static func keyboardState(since opened: TimeInterval) -> String {
        struct Report: Decodable { let at: TimeInterval }
        let list = UserDefaults.standard.stringArray(forKey: "AppleKeyboards")
            .map { $0.contains("app.usetell.Tell.keyboard") ? "on" : "off" } ?? "unknown"
        let report = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: QAProbeTail.appGroup)
            .flatMap { try? Data(contentsOf: $0.appendingPathComponent("BridgeIPC/keyboard.fullAccessOn")) }
            .flatMap { try? JSONDecoder().decode(Report.self, from: $0) }
        return "list: \(list), full access: \((report?.at ?? 0) >= opened ? "on" : "unconfirmed")"
    }

    #if DEBUG
    /// In both places Tell reads, the file first.
    private static func fullAccess(on: Bool, group: UserDefaults?) {
        let key = "keyboard.fullAccessOn"
        let folder = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: QAProbeTail.appGroup)?
            .appendingPathComponent("BridgeIPC", isDirectory: true)
        guard let folder else { return }
        let file = folder.appendingPathComponent(key)
        guard on else {
            try? FileManager.default.removeItem(at: file)
            group?.removeObject(forKey: key)
            return
        }
        let now = Date().timeIntervalSince1970
        let report = Data(#"{"at":\#(now),"isOn":true,"launchedAt":\#(now)}"#.utf8)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? report.write(to: file, options: .atomic)
        group?.set(report, forKey: key)
    }
    #endif
}
