import Foundation

public enum DeliveryAction: String, Codable, CaseIterable, Sendable {
    case pasteAndCopy, clipboardOnly, webhookEvent, localCommand

    public func permitted(privateContext: Bool, deviceOnly: Bool) -> Bool {
        switch self {
        case .pasteAndCopy: true
        case .clipboardOnly: !privateContext
        case .webhookEvent, .localCommand: !privateContext && !deviceOnly
        }
    }
}

/// Portable preferences only. The executable and authorization to run it live on the Mac.
public struct DictationProfile: Identifiable, Codable, Equatable, Sendable {
    public enum Engine: String, Codable, CaseIterable, Sendable {
        case standard, parakeet, cohere, appleSpeech
    }
    public let id: UUID
    public var name: String
    public var sttEngine: Engine = .standard
    public var language = "auto"
    public var vocabularySet: [String] = []
    public var fillersOff = true
    public var formatting = true
    public var bundleIDs: [String] = []
    public var domains: [String] = []
    public var hotkey: Int?
    public var delivery: DeliveryAction = .pasteAndCopy

    public init(id: UUID = UUID(), name: String) {
        self.id = id
        self.name = name
    }

    public func process(_ raw: String, terms: [String], aliases: [String: String], screen: [String] = []) -> String {
        guard formatting else { return fillersOff ? LocalPostprocess.stripFillers(raw) : raw }
        return LocalPostprocess.process(raw, terms: vocabularySet.isEmpty ? terms : vocabularySet,
                                        aliases: vocabularySet.isEmpty ? aliases : [:], screenTerms: screen, fillers: fillersOff)
    }

    private static func domainKey(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "."))).lowercased()
    }

    private static func bundleKey(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    public mutating func normalizeRules() {
        domains = domains.map(Self.domainKey).filter { !$0.isEmpty }
        bundleIDs = bundleIDs.map(Self.bundleKey).filter { !$0.isEmpty }
    }

    /// nil inherits the device's existing settings. UUID order makes overlapping rules stable across devices.
    public static func resolve(_ profiles: [Self], override: UUID?, domain: String?, bundleID: String?) -> Self? {
        let ordered = profiles.sorted { $0.id.uuidString < $1.id.uuidString }
        if let override, let chosen = ordered.first(where: { $0.id == override }) { return chosen }
        if let host = domain.map(domainKey), !host.isEmpty {
            var best: (profile: Self, length: Int)?
            for profile in ordered {
                for rule in profile.domains.lazy.map(domainKey) where !rule.isEmpty {
                    if (host == rule || host.hasSuffix("." + rule)), rule.count > (best?.length ?? 0) {
                        best = (profile, rule.count)
                    }
                }
            }
            if let best { return best.profile }
        }
        guard let bundleID = bundleID.map(bundleKey), !bundleID.isEmpty else { return nil }
        return ordered.first { $0.bundleIDs.contains { bundleKey($0) == bundleID } }
    }
}
