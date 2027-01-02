import Foundation
import TellCore
import TellSync
import XCTest
@testable import SuperWispr

@MainActor
final class ProfileWorkflowTests: XCTestCase {
    enum Event: Equatable {
        case create, update, delete, resolve, conflict, syncDelete, reprocess
        case dictate(DeliveryAction, Int)
    }

    func testProfileStateMachine() async throws {
        for seed in 1...24 {
            var random = UInt64(seed)
            var trace: [Event] = [.create, .resolve, .update, .conflict, .syncDelete, .create, .reprocess, .delete]
            for action in DeliveryAction.allCases {
                for context in 0...4 { trace.append(.dictate(action, context)) }
            }
            let choices = trace
            for _ in 0..<16 {
                random = random &* 6364136223846793005 &+ 1
                trace.append(choices[Int(random % UInt64(choices.count))])
            }
            if let violation = try await replay(trace) {
                for index in trace.indices.reversed() {
                    var candidate = trace
                    candidate.remove(at: index)
                    if try await replay(candidate) == violation { trace = candidate }
                }
                XCTFail("seed \(seed) shrunk \(trace): \(violation)")
                return
            }
        }
    }

    private func replay(_ events: [Event]) async throws -> String? {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let mac = TellSyncStore(dir: dir.appendingPathComponent("mac"), device: "mac")
        let phone = TellSyncStore(dir: dir.appendingPathComponent("ios"), device: "ios")
        let key = SyncKey.random()
        try mac.enable(key: key)
        try phone.enable(key: key)
        let a = ProfileStore(directory: mac.dir)
        let b = ProfileStore(directory: phone.dir)
        try a.enable(true)
        try b.enable(true)
        let transport = FolderSyncTransport(dir: dir.appendingPathComponent("remote"))
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var domain = DictationProfile(name: "Web")
        domain.domains = ["example.org"]
        domain.delivery = .localCommand
        var app = DictationProfile(name: "App")
        app.bundleIDs = ["test.app"]
        let manual = DictationProfile(name: "Manuell")
        try a.save(app)
        try a.save(manual)
        var exists = false

        func sync() async throws {
            try await a.transfer(store: mac, pairedKey: key, remote: transport)
            try await b.transfer(store: phone, pairedKey: key, remote: transport)
            try await a.transfer(store: mac, pairedKey: key, remote: transport)
        }

        for event in events {
            switch event {
            case .create, .update:
                if event == .update { domain.name += "2" }
                try a.save(domain)
                try LocalHook.set("/private/forbidden-hook", for: domain, defaults: defaults)
                guard LocalHook.configured(for: domain, defaults: defaults)?.path == "/private/forbidden-hook" else {
                    return "local binding missing"
                }
                exists = true
            case .delete:
                try a.delete(domain.id)
                exists = false
            case .resolve:
                let profiles = try a.profiles()
                func selected(_ id: UUID?, _ host: String?, _ bundle: String?) -> UUID? {
                    DictationProfile.resolve(profiles.reversed(), override: id, domain: host, bundleID: bundle)?.id
                }
                if selected(manual.id, "example.org", "test.app") != manual.id { return "manual" }
                if selected(nil, "docs.EXAMPLE.org", "test.app") != (exists ? domain.id : app.id) { return "domain" }
                if selected(nil, "badexample.org", "test.app") != app.id { return "app" }
                if selected(nil, nil, nil) != nil { return "default" }
            case .conflict, .syncDelete:
                guard exists else { continue }
                try await sync()
                var other = domain
                other.name = "Telefon"
                try a.save(domain)
                if event == .syncDelete { try b.delete(domain.id) } else { try b.save(other) }
                try await sync()
                let left = try a.profiles()
                guard try left == b.profiles() else { return "divergence" }
                exists = event != .syncDelete
                if let current = left.first(where: { $0.id == domain.id }) { domain = current }
                for name in try transport.folder.list() {
                    let blob = try transport.folder.download(name)
                    let plain = try SyncEnvelope.openPayload(blob, key: key.profileKey)
                    if plain.range(of: Data("forbidden-hook".utf8)) != nil ||
                        blob.range(of: Data("forbidden-hook".utf8)) != nil { return "hook escaped" }
                }
            case .dictate(let action, let context):
                var p = domain
                p.delivery = action
                var bytes = 0
                var starts = 0
                var pipeline = DictationPipeline(paste: { _ in .pasted }, sendReturn: {})
                pipeline.dictationProfile = p
                pipeline.deviceOnly = context == 4
                pipeline.excludedApps = ["excluded.app"]
                pipeline.profileDelivery = { text, _ in
                    starts += 1
                    bytes += text.utf8.count
                    return true
                }
                let bundle = context == 3 ? "excluded.app" : "test.app"
                var ctx = DictationContext(bundleID: bundle)
                ctx.secure = context == 1
                let request = DictationRequest(mode: .default, app: bundle, ctx: ctx, terms: [], rawMode: false,
                    boostTerms: [], sendEnter: false, incognito: context == 2)
                _ = await pipeline.run(samples: [], request, recognized: ("Guten Morgen", 1))
                let expected = action != .pasteAndCopy && (context == 0 || (context == 4 && action == .clipboardOnly))
                if starts != (expected ? 1 : 0) || (bytes > 0) != expected { return "delivery" }
            case .reprocess:
                let file = dir.appendingPathComponent("original.wav")
                try WavWriter.write(samples: Array(repeating: 123, count: 1600), to: file)
                let data = try Data(contentsOf: file)
                let history = DictationHistory(url: dir.appendingPathComponent("test.db"))
                let id = try XCTUnwrap(history.record(app: nil, mode: "file", raw: "alt", text: "alt",
                                                      sttMs: nil, polishMs: nil, recording: file.lastPathComponent))
                let row = try XCTUnwrap(history.row(id: id))
                do {
                    _ = try await FileTranscription.run(file, profile: domain, original: HistoryItem(row), languages: LanguageSelection(), recognize: { _, _, _ in
                        throw CocoaError(.coderInvalidValue)
                    })
                    return "missing error"
                } catch CocoaError.coderInvalidValue {}
                if try Data(contentsOf: file) != data || history.row(id: id) != row { return "destructive failure" }
            }
            if try a.profiles().contains(where: { $0.id == domain.id }) != exists { return "presence" }
        }
        return nil
    }

    func testLocalHookReceivesLiteralStdinOnly() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let executable = dir.appendingPathComponent("Test hook")
        let output = executable.appendingPathExtension("input")
        let script = "#!/bin/sh\n[ \"$#\" -eq 0 ] || exit 2\n/bin/cat > \"$0.input\"\n"
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        var profile = DictationProfile(name: "Test")
        profile.delivery = .localCommand
        let text = "Hallo $HOME, \"Welt\".\n$(echo Test) – äöü"
        try LocalHook(profile: profile, path: executable.path).launch(text)
        for _ in 0..<100 {
            if (try? Data(contentsOf: output)) == Data(text.utf8) { return }
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTFail("Programm erhielt den Text nicht unverändert über stdin.")
    }

    func testPlayerPauseSwitchAndStop() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: file) }
        try WavWriter.write(samples: Array(repeating: 0, count: 32_000), to: file)
        let audio = HistoryAudio()
        audio.toggle(id: 1, url: file, muted: true)
        XCTAssertTrue(audio.playing)
        XCTAssertEqual(audio.duration, 2, accuracy: 0.01)
        audio.toggle(id: 1, url: file)
        XCTAssertFalse(audio.playing)
        audio.toggle(id: 2, url: file, muted: true)
        XCTAssertEqual(audio.active, 2)
        audio.stop()
        XCTAssertNil(audio.active)
        XCTAssertFalse(audio.playing)
    }

    func testPlayerStopsWhenAudioOrRowDisappears() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: file) }
        try WavWriter.write(samples: Array(repeating: 0, count: 32_000), to: file)
        var row = HistoryItem(id: 3, ts: nil, app: nil, mode: nil, raw: nil, text: nil)
        let audio = HistoryAudio()
        for removed in [false, true] {
            row.audioURL = file
            audio.toggle(id: row.id, url: file, muted: true)
            audio.stopIfMissing(from: [row])
            XCTAssertEqual(audio.active, row.id)
            row.audioURL = nil
            audio.stopIfMissing(from: removed ? [] : [row])
            XCTAssertNil(audio.active)
            XCTAssertFalse(audio.playing)
            XCTAssertEqual(audio.duration, 0)
            audio.stop()
        }
    }

    func testEmptyAppleSpeechSkipsAnalyzer() async throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Requires macOS 26") }
        var profile = DictationProfile(name: "Apple")
        profile.sttEngine = .appleSpeech
        profile.language = "zxx"
        let result = try await LocalSTT.shared.recognizeProfile([], profile: profile, terms: [])
        XCTAssertEqual(result.engine, "appleSpeech")
        XCTAssertEqual(result.text, "")
        XCTAssertEqual(result.ms, 0)
    }

    func testImportRejectsOversizeAndNonRegularTargetsAndLimitsDecodedSamples() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let file = dir.appendingPathComponent("sample.wav")
        let link = dir.appendingPathComponent("link.wav")
        try WavWriter.write(samples: Array(repeating: 45, count: 1600), to: file)
        try fm.createSymbolicLink(at: link, withDestinationURL: file)
        let valid = try await FileTranscription.decode(link, sampleLimit: 1600)
        XCTAssertEqual(valid.count, 1600)
        do {
            _ = try await FileTranscription.decode(link, sampleLimit: 1599)
            XCTFail("accepted too many samples")
        } catch FileTranscription.Failure.tooLong {}
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 2_147_483_649)
        try handle.close()
        do {
            _ = try await FileTranscription.decode(link)
            XCTFail("accepted oversized file")
        } catch FileTranscription.Failure.tooLarge {}
        try fm.removeItem(at: file)
        try fm.createDirectory(at: file, withIntermediateDirectories: false)
        do {
            _ = try await FileTranscription.decode(link)
            XCTFail("accepted directory")
        } catch FileTranscription.Failure.unsupported {}
    }

    func testImportFailuresRemoveOnlyNewAudio() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let source = dir.appendingPathComponent("original.wav")
        try WavWriter.write(samples: Array(repeating: 321, count: 1600), to: source)
        let bytes = try Data(contentsOf: source)
        let unavailable = DictationHistory(url: dir)
        enum Fault: CaseIterable { case sync, dropped, database, reprocess, incognito, lateIncognito }
        for fault in Fault.allCases {
            let row = HistoryItem(id: 1, ts: nil, app: nil, mode: nil, raw: nil, text: nil)
            do {
                _ = try await FileTranscription.run(source, profile: nil, original: fault == .reprocess ? row : nil,
                    languages: LanguageSelection(), incognito: {
                        if fault == .lateIncognito {
                            return (try? fm.contentsOfDirectory(atPath: dir.path).contains { $0.hasSuffix(".done.wav") }) == true
                        }
                        return fault == .incognito
                    }, makeSpool: { _ in
                        XCTAssertNotEqual(fault, .incognito)
                        let spool = try RecordingSpool(directory: dir)
                        if fault == .sync { spool.synchronizeFile = { _ in throw CocoaError(.fileWriteUnknown) } }
                        if fault == .dropped { spool.pendingCap = 100 }
                        return spool
                    }, historyOverride: unavailable) { _, _, _ in
                        LocalSTT.Output(text: "Test", ms: 1)
                    }
                XCTFail("unexpected success: \(fault)")
            } catch FileTranscription.Failure.history where fault != .incognito && fault != .lateIncognito {
            } catch FileTranscription.Failure.privateMode where fault == .incognito || fault == .lateIncognito {}
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: dir.path), ["original.wav"], "\(fault)")
            XCTAssertEqual(try Data(contentsOf: source), bytes)
        }
    }

    /// `tell transcribe` mit `cohere-language de,en` ließ eine russische Stimme durch: Geprüft wurde gegen `.standard` statt
    /// gegen die Einstellungen der CLI (Kunststimmen-E2E, 24.12.2026).
    @MainActor
    func testTranscribeCommandUsesTheLanguagesOfItsOwnSettings() async throws {
        let suiteName = "test.transcribe.languages.\(UUID().uuidString)"
        nonisolated(unsafe) let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(suiteName)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            suite.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: dir)
        }
        let file = dir.appendingPathComponent("milena.wav")
        try WavWriter.write(samples: Array(repeating: 321, count: 1600), to: file)
        let cap = CLIContracts.Capture()
        let env = CLIContracts.makeEnv(suite: suite, suiteName: suiteName, home: dir, root: dir, cap: cap)
        for (languages, message) in [("de,en", FileTranscription.Failure.notUnderstood), ("auto", .privateMode)] {
            suite.set(languages, forKey: CohereLanguage.defaultsKey)
            suite.set(false, forKey: "incognitoMode")
            cap.out.removeAll()
            let code = await TellCLI.transcribe(["transcribe", file.path, "--json"], env: env) { _, _, _ in
                // Inkognito ab jetzt: Nach der Schriftprüfung ist Schluss, der Test schreibt nie in einen Verlauf
                suite.set(true, forKey: "incognitoMode")
                return LocalSTT.Output(text: "Спасибо за внимание", ms: 1)
            }
            let reply = cap.out.joined()
            XCTAssertEqual(code, 1, languages)
            XCTAssertTrue(reply.contains(try XCTUnwrap(message.errorDescription)), "\(languages): \(reply)")
        }
        await LocalSTT.shared.configure(engine: { .parakeet })
        XCTAssertTrue(cap.notified.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["milena.wav"])
    }

    func testHookPruningAndCanonicalPath() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let keep = DictationProfile(name: "Keep")
        let orphan = DictationProfile(name: "Orphan")
        for profile in [keep, orphan] { try LocalHook.set("/bin/cat", for: profile, defaults: defaults) }
        LocalHook.removeOrphans(profiles: [keep], defaults: defaults)
        XCTAssertNil(LocalHook.configured(for: orphan, defaults: defaults))
        XCTAssertTrue(try XCTUnwrap(LocalHook.configured(for: keep, defaults: defaults)).valid)
        XCTAssertFalse(LocalHook(profile: keep, path: "/bin/../bin/cat").valid)
    }

    func testHookLimitsConcurrencyAndReleasesSlots() async throws {
        let executable = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: executable) }
        try Data("#!/bin/sh\nexec /bin/sleep 1\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let hook = LocalHook(profile: DictationProfile(name: "Test"), path: executable.path)
        for _ in 0..<4 { try hook.launch("") }
        XCTAssertThrowsError(try hook.launch(""))
        for _ in 0..<60 {
            try await Task.sleep(for: .milliseconds(50))
            if (try? LocalHook(profile: hook.profile, path: "/usr/bin/true").launch("")) != nil { return }
        }
        XCTFail("Die beendeten Programme haben keinen Platz freigegeben.")
    }

    func testHookStripsEnvironmentAndKillsUnresponsiveReader() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = dir.appendingPathComponent("hook")
        let pidFile = dir.appendingPathComponent("pid")
        let body = """
        #!/bin/sh
        trap '' TERM
        [ -z "$TELL_TEST_HOOK_PRIVATE" ] || touch "$0.leak"
        echo $$ > "$(dirname "$0")/pid"
        exec /bin/sleep 8
        """
        try Data(body.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        setenv("TELL_TEST_HOOK_PRIVATE", "test", 1)
        defer { unsetenv("TELL_TEST_HOOK_PRIVATE") }
        let hook = LocalHook(profile: DictationProfile(name: "Hook"), path: script.path)
        try hook.launch(String(repeating: "x", count: 1_000_000), timeout: 0.5)
        for _ in 0..<40 where !FileManager.default.fileExists(atPath: pidFile.path) {
            try await Task.sleep(for: .milliseconds(25))
        }
        let pid = try XCTUnwrap(Int32(try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .newlines)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: script.path + ".leak"))
        for _ in 0..<90 where kill(pid, 0) == 0 { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(kill(pid, 0), -1)
    }

    func testRealFileReprocessing() async throws {
        guard let path = ProcessInfo.processInfo.environment["TELL_PROFILE_FIXTURE"] else {
            throw XCTSkip("Run with the synthetic voice fixture and local Parakeet.")
        }
        let source = URL(fileURLWithPath: path)
        var profile = DictationProfile(id: UUID(uuidString: "0E5EE7F9-B097-42D5-919E-B004AFD44C16")!, name: "Deutsch")
        profile.sttEngine = .parakeet
        profile.language = "de"
        try MacProfiles.shared.store.save(profile)
        let first = try await FileTranscription.run(source, profile: nil, languages: LanguageSelection())
        let bytes = try Data(contentsOf: first.audio)
        let row = try XCTUnwrap(DictationHistory.shared.row(id: first.id))
        let linked = try XCTUnwrap(HistoryItem.linked([row]).first)
        let url = try XCTUnwrap(linked.audioURL)
        let second = try await FileTranscription.run(url, profile: profile, original: linked, languages: LanguageSelection())
        XCTAssertNotEqual(first.id, second.id)
        XCTAssertEqual(try Data(contentsOf: first.audio), bytes)
        XCTAssertEqual(DictationHistory.shared.row(id: first.id), row)
        XCTAssertEqual(first.source, second.source)
        XCTAssertTrue(first.text.contains("Berlin"))
        XCTAssertTrue(second.text.contains("Berlin"))
    }
}
