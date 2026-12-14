import Foundation
import Testing
import TellMCP
@testable import SuperWispr

/// Passwort-Apps sind fest geschützt: auch in Beständen, deren gespeicherte Liste sie nicht (mehr) enthält.
@MainActor
@Suite("Passwort-Apps")
struct PasswordAppsTests {
    @Test("Altbestand ohne Passwort-Apps: weiter ausgeschlossen, Liste unverändert, auch nach Neustart", arguments: [[], ["com.example.Vault"]])
    func oldProfile(stored: [String]) throws {
        let suite = "tell-password-apps-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(stored, forKey: "excludedApps")
        for _ in 0..<2 {
            let settings = Settings(defaults: defaults)
            for id in MCPAccessSettings.passwordApps {
                #expect(settings.isExcluded(id) && settings.isExcluded(id.uppercased()), "\(id)")
                #expect(Settings.isExcluded(id, in: []), "\(id) in der Pipeline")
            }
            #expect(settings.excludedApps == stored)
            #expect(!settings.isExcluded("com.apple.Notes") && !settings.isExcluded(nil))
        }
    }

    @Test("Über Tell nennt jedes mitgelieferte Modell und Paket mit Lizenz")
    func credits() {
        let text = AboutTell.credits.joined(separator: "\n")
        for name in ["Parakeet TDT v3", "CC-BY-4.0", "Cohere Transcribe", "cohere-metal", "FluidAudio", "Sparkle"] {
            #expect(text.contains(name), "\(name)")
        }
    }
}
