import CryptoKit
import Foundation
import TellCore

/// Ein Clip auf der Platte: `<id>.tellclip/` mit Video, Vorschaubild, Sprachspur, Manifest und (später) Transkript.
public struct ClipPackage: Sendable, Identifiable, Equatable {
    public static let pathExtension = "tellclip"
    public static let videoName = "clip.mp4"
    /// Frühere, von allen Freigaben geteilte Exportdatei. Wird nicht mehr geschrieben und beim nächsten Export entfernt.
    static let legacyShareName = "share.mp4"
    /// Jede Freigabe (Link, Teilen-Menü) bekommt ihre eigene Datei `share-<uuid>.mp4` (`ClipExporter.export`)
    public static let sharePrefix = "share-"
    public static let thumbnailName = "thumbnail.jpg"
    public static let voiceName = "voice.wav"
    public static let manifestName = "manifest.json"
    public static let transcriptName = "transcript.json"

    public let url: URL
    public var manifest: ClipManifest
    public var id: UUID { manifest.id }
    /// Profil, das das Siegel (`ClipProfileSeal`) beim Laden belegt hat. `nil` = unbelegt (kein, fremdes oder kaputtes Siegel,
    /// Schlüssel fehlt, Paket nicht über `ClipStore` geladen): dann verlässt nichts aus dem Clip diesen Mac.
    public internal(set) var sealedProfile: MeetingPrivacyProfile?
    /// Sperrmarke für POINT/Kunde im Store-Index gefunden: bleibt lokal, egal was im Manifest steht
    public internal(set) var lockMarked = false
    var loadedFrom: ClipStore?

    public var videoURL: URL { url.appendingPathComponent(Self.videoName) }
    public var thumbnailURL: URL { url.appendingPathComponent(Self.thumbnailName) }
    public var voiceURL: URL { url.appendingPathComponent(Self.voiceName) }
    public var manifestURL: URL { url.appendingPathComponent(Self.manifestName) }
    public var transcriptURL: URL { url.appendingPathComponent(Self.transcriptName) }

    public init(url: URL, manifest: ClipManifest) {
        self.url = url
        self.manifest = manifest
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.url == rhs.url && lhs.manifest == rhs.manifest
            && lhs.sealedProfile == rhs.sealedProfile && lhs.lockMarked == rhs.lockMarked
    }

    /// Vertrauenswürdige Freigabe: Manifest-Profil, Siegel und Sperrmarke müssen den Weg gemeinsam erlauben.
    /// Abspielen und Finder bleiben immer lokal erlaubt.
    public func allows(_ destination: ClipSharePolicy.Destination) -> Bool {
        guard manifest.policy.allows(destination) else { return false }
        switch destination {
        case .localPlayback, .revealInFinder: return true
        default: return !lockMarked && sealedProfile == manifest.profile
        }
    }

    /// Satz, wenn `allows` einen Weg sperrt
    public var lockReason: String {
        if let r = manifest.policy.lockReason { return r }
        return "Profil des Clips ist auf diesem Mac nicht belegt, der Clip bleibt hier."
    }

    public func transcript() -> [ClipTranscriptSegment] {
        guard let data = try? Data(contentsOf: transcriptURL) else { return [] }
        return (try? JSONDecoder().decode([ClipTranscriptSegment].self, from: data)) ?? []
    }
}

/// Lokaler Clip-Speicher unter `TellHome/Clips` (Application Support, interne SSD, nie ein synchronisierter Ordner).
/// Aufnahmen entstehen in `.partial/` und werden erst nach erfolgreichem Abschluss atomar daneben gelegt.
public struct ClipStore: Sendable {
    public enum StoreError: Error, CustomStringConvertible {
        case syncedLocation(String)
        case missing
        public var description: String {
            switch self {
            case .syncedLocation(let p): "Clip-Speicher liegt in einem synchronisierten Ordner: \(p)"
            case .missing: "Clip nicht gefunden"
            }
        }
    }

    public let root: URL
    /// Schlüssel für das Profil-Siegel. Produktiv der Schlüsselbund-Eintrag des Journals (App, CLI und `tell-mcp` teilen ihn),
    /// in Tests und Selftest ein Schlüssel im Speicher.
    public let keys: any JournalKeyStore

    public init(root: URL, keys: any JournalKeyStore) {
        self.root = root
        self.keys = keys
    }

    public static var standard: ClipStore {
        ClipStore(root: TellHome.url.appendingPathComponent("Clips", isDirectory: true), keys: KeychainJournalKey())
    }

    public var partialRoot: URL { root.appendingPathComponent(".partial", isDirectory: true) }

    /// iCloud Drive, Dropbox, Google Drive & Co.: dort darf ein POINT-/Kunden-Clip nie entstehen
    public static func isSyncedLocation(_ url: URL) -> Bool {
        let p = url.standardizedFileURL.path
        let markers = ["/Library/Mobile Documents/", "/Library/CloudStorage/", "/iCloud Drive/", "/Dropbox/", "/Google Drive/", "/OneDrive"]
        return markers.contains { p.contains($0) }
    }

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    /// Leeres Paket in `.partial/` für eine neue Aufnahme. POINT/Kunde bekommen ab hier ihre Sperrmarke und ihr Siegel.
    public func makePartial(id: UUID, profile: MeetingPrivacyProfile) throws -> URL {
        if ClipSharePolicy(profile: profile).isOfflineOnly, Self.isSyncedLocation(root) {
            throw StoreError.syncedLocation(root.path)
        }
        let dir = partialRoot.appendingPathComponent("\(id.uuidString).\(ClipPackage.pathExtension)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try ClipProfileSeal.write(id: id, profile: profile, in: dir, store: self)
        return dir
    }

    /// Manifest schreiben und das Profil siegeln: für Pakete, die nicht über eine Aufnahme entstehen (Selftest, Fixtures).
    /// Liefert das Paket so, wie `load` es sieht.
    @discardableResult
    /// Video und Transkript, die schon im Ordner liegen, bindet das Siegel mit (SHA-256); später dazugelegte Dateien nicht.
    public func register(_ manifest: ClipManifest, in dir: URL) throws -> ClipPackage {
        try writeManifest(manifest, in: dir)
        try ClipProfileSeal.write(id: manifest.id, profile: manifest.profile, in: dir, store: self)
        guard let p = load(dir) else { throw StoreError.missing }
        return p
    }

    public func writeManifest(_ manifest: ClipManifest, in dir: URL) throws {
        let data = try Self.encoder.encode(manifest)
        try data.write(to: dir.appendingPathComponent(ClipPackage.manifestName), options: .atomic)
    }

    /// Erst jetzt wird der Clip sichtbar: Manifest schreiben, Siegel an das fertige Video binden, Ordner atomar aus
    /// `.partial/` verschieben. Ein fertiger Clip am Ziel wird nie gelöscht oder ersetzt: liegt dort schon ein Paket mit
    /// derselben UUID, bekommt die neue Aufnahme eine frische UUID (Manifest, Siegel und Sperrmarke ziehen mit), beide bleiben.
    public func finalize(partial dir: URL, manifest: ClipManifest) throws -> ClipPackage {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        var m = manifest
        var source = dir
        for _ in 0..<8 {
            let dest = root.appendingPathComponent("\(m.id.uuidString).\(ClipPackage.pathExtension)", isDirectory: true)
            if !fm.fileExists(atPath: dest.path) {
                try writeManifest(m, in: source)
                // Das Profil stammt aus dem Siegel von `makePartial`, nie aus dem Manifest. Fehlt die Bindung, bleibt sie fehlend.
                try? ClipProfileSeal.reseal(id: m.id, in: source, store: self)
                do {
                    // `moveItem` ersetzt nie ein vorhandenes Ziel: gewinnt ein anderer Schreiber das Rennen, kommt ein Fehler
                    try fm.moveItem(at: source, to: dest)
                    guard let p = load(dest) else { throw StoreError.missing }
                    return p
                } catch where fm.fileExists(atPath: dest.path) {
                    // Ziel ist inzwischen belegt: neue UUID, nichts überschrieben
                }
            }
            (source, m) = try reassignID(partial: source, manifest: m)
        }
        throw StoreError.missing
    }

    /// Partial-Paket auf eine frische UUID umziehen (in `.partial/`), Siegel und Sperrmarke für die neue ID setzen
    private func reassignID(partial dir: URL, manifest: ClipManifest) throws -> (URL, ClipManifest) {
        let fm = FileManager.default
        let old = manifest.id
        var m = manifest
        m.id = UUID()
        let profile = ClipProfileSeal.verify(id: old, in: dir, store: self)
        let next = dir.deletingLastPathComponent()
            .appendingPathComponent("\(m.id.uuidString).\(ClipPackage.pathExtension)", isDirectory: true)
        try fm.moveItem(at: dir, to: next)
        try writeManifest(m, in: next)
        if let profile {
            try ClipProfileSeal.write(id: m.id, profile: profile, in: next, store: self)
        } else {
            // unbelegt bleibt unbelegt; altes Siegel passt ohnehin nicht zur neuen ID
            try? fm.removeItem(at: next.appendingPathComponent(ClipProfileSeal.sealName))
        }
        // Sperrmarke der alten ID (POINT/Kunde) gilt auch für die neue ID
        if ClipProfileSeal.isLockMarked(id: old, root: root) || m.policy.isOfflineOnly {
            try ClipProfileSeal.writeLock(id: m.id, profile: profile ?? m.profile, root: root)
        }
        return (next, m)
    }

    /// Alle fertigen Clips, neueste zuerst
    public func list() -> [ClipPackage] {
        guard let dirs = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        else { return [] }
        return dirs.filter { $0.pathExtension == ClipPackage.pathExtension }
            .compactMap(load)
            .sorted { $0.manifest.createdAt > $1.manifest.createdAt }
    }

    public func load(_ dir: URL) -> ClipPackage? {
        guard let id = Self.packageID(dir), let m = Self.readManifest(dir), m.id == id else { return nil }
        var p = ClipPackage(url: dir, manifest: m)
        p.sealedProfile = ClipProfileSeal.verify(id: id, in: dir, store: self)
        p.lockMarked = ClipProfileSeal.isLockMarked(id: id, root: root)
        p.loadedFrom = self
        return p
    }

    fileprivate static func packageID(_ dir: URL) -> UUID? {
        guard dir.pathExtension == ClipPackage.pathExtension else { return nil }
        return UUID(uuidString: dir.deletingPathExtension().lastPathComponent)
    }

    /// Nur das Manifest auf der Platte (ohne Siegelprüfung)
    static func readManifest(_ dir: URL) -> ClipManifest? {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent(ClipPackage.manifestName)) else { return nil }
        return try? decoder.decode(ClipManifest.self, from: data)
    }

    public func package(id: UUID) -> ClipPackage? {
        load(root.appendingPathComponent("\(id.uuidString).\(ClipPackage.pathExtension)", isDirectory: true))
    }

    /// Trim, Titel, Transkript-Status ändern (Datei bleibt, nur das Manifest). Schreibt das ganze Manifest aus dem Speicher;
    /// für Änderungen an einem Clip, an dem gleichzeitig noch etwas läuft (Transkription, Editor), `modify` nehmen.
    public func update(_ package: ClipPackage) throws {
        try Self.manifestLock.withLock { try writeManifest(package.manifest, in: package.url) }
    }

    /// Ein Lese-Ändern-Schreiben je Manifest zur Zeit (Editor, Transkription, Selftest im selben Prozess)
    static let manifestLock = NSLock()

    /// Manifest atomar ändern: frisch von der Platte lesen, `change` anwenden, zurückschreiben. ID und Profil bleiben, wie
    /// sie auf der Platte stehen. So überschreibt ein veralteter Stand im Speicher nie Trim, Titel oder Transkript-Status,
    /// die inzwischen jemand anderes gesichert hat.
    @discardableResult
    public func modify(_ package: ClipPackage, _ change: (inout ClipManifest) throws -> Void) throws -> ClipPackage {
        try Self.manifestLock.withLock {
            guard let id = Self.packageID(package.url), var m = Self.readManifest(package.url), m.id == id else { throw StoreError.missing }
            let profile = m.profile
            try change(&m)
            m.id = id
            m.profile = profile
            try writeManifest(m, in: package.url)
        }
        guard let p = load(package.url) else { throw StoreError.missing }
        return p
    }

    /// Transkript sichern und das Siegel neu an den Inhalt binden (legales Update). Ohne gültiges Siegel bleibt der Clip unbelegt.
    public func saveTranscript(_ segments: [ClipTranscriptSegment], for package: ClipPackage) throws {
        try Self.manifestLock.withLock {
            try Self.encoder.encode(segments).write(to: package.transcriptURL, options: .atomic)
            try? ClipProfileSeal.reseal(id: package.id, in: package.url, store: self)
        }
    }

    /// Ende der Hintergrund-Transkription: Transkript sichern, dann nur Transkript-Status und Marker-Zitate auf dem
    /// aktuellen Manifest der Platte setzen. Trim, Titel, Look und Profil, die inzwischen gesichert wurden, bleiben.
    @discardableResult
    public func applyTranscript(_ segments: [ClipTranscriptSegment], to package: ClipPackage) throws -> ClipPackage {
        try saveTranscript(segments, for: package)
        return try modify(package) { m in
            m.markers = ClipTranscript.annotate(m.markers, with: segments)
            m.transcript = .ready
        }
    }

    /// Nur den Transkript-Status setzen (z. B. `.unavailable` ohne lokales Modell), Rest des Manifests wie auf der Platte
    @discardableResult
    public func setTranscriptState(_ state: ClipTranscriptState, for package: ClipPackage) throws -> ClipPackage {
        try modify(package) { $0.transcript = state }
    }

    public func delete(_ package: ClipPackage) throws {
        try FileManager.default.removeItem(at: package.url)
    }

    /// Nach Absturz übrig gebliebene Aufnahmen: als Teilaufnahme sichtbar machen statt still zu verlieren
    @discardableResult
    public func recoverPartials() -> [ClipPackage] {
        guard let dirs = try? FileManager.default.contentsOfDirectory(at: partialRoot, includingPropertiesForKeys: nil) else { return [] }
        var out: [ClipPackage] = []
        for dir in dirs where dir.pathExtension == ClipPackage.pathExtension {
            guard var pkg = load(dir) else { continue }
            let hasVideo = FileManager.default.fileExists(atPath: pkg.videoURL.path)
            guard hasVideo else { try? FileManager.default.removeItem(at: dir); continue }
            pkg.manifest.state = .partial(reason: "Aufnahme wurde unterbrochen")
            if let fin = try? finalize(partial: dir, manifest: pkg.manifest) { out.append(fin) }
        }
        return out
    }
}

/// Vertrauenswürdige Bindung des Aufnahmeprofils und der Inhaltsdateien an die Clip-ID (Astra P1 #1, deepsec P1).
/// Wer `manifest.json` auf der Platte auf „privat“ umschreibt oder ein fremdes `clip.mp4`/`transcript.json` ins Paket legt,
/// öffnet damit nichts:
/// - `profile.seal` im Paket: HMAC-SHA256 über Schema, Clip-ID, Profil und die SHA-256 von `clip.mp4` und `transcript.json`
///   (jeweils, sofern beim Siegeln vorhanden). Der Schlüssel ist per HKDF aus dem Schlüsselbund-Schlüssel abgeleitet und
///   liegt nie auf der Platte; ein Siegel aus einem anderen Clip passt nicht (ID im Tag).
/// - POINT/Kunde zusätzlich `.locks/<id>.lock` im Store-Index (außerhalb des Pakets): solange sie da ist, bleibt der Clip
///   lokal, auch wenn Manifest und Siegel ausgetauscht werden.
/// Fehlt das Siegel, passt es nicht, fehlt der Schlüssel oder weicht eine Inhaltsdatei ab: fail-closed, nur Abspielen und Finder.
/// Das Profil ist ab der Aufnahme fest; neu gesiegelt wird nur beim Abschluss der Aufnahme und beim Transkript-Update,
/// immer mit dem Profil aus dem bisherigen, gültigen Siegel.
public enum ClipProfileSeal {
    public static let sealName = "profile.seal"
    public static let locksName = ".locks"
    static let schema = "tell.clip.profile-seal/v2"
    /// Dateien, deren Inhalt das Siegel bindet
    public static let boundFiles = [ClipPackage.videoName, ClipPackage.transcriptName]

    static func key(_ keys: any JournalKeyStore) -> SymmetricKey? {
        guard let k = keys.key() else { return nil }
        return HKDF<SHA256>.deriveKey(inputKeyMaterial: k, info: Data(schema.utf8), outputByteCount: 32)
    }

    static func message(id: UUID, profile: MeetingPrivacyProfile, content: [String: String]) -> Data {
        let files = boundFiles.map { "\($0)=\(content[$0] ?? "-")" }.joined(separator: "|")
        return Data("\(schema)|\(id.uuidString.lowercased())|\(profile.rawValue)|\(files)".utf8)
    }

    static func tag(id: UUID, profile: MeetingPrivacyProfile, content: [String: String], key: SymmetricKey) -> String {
        Data(HMAC<SHA256>.authenticationCode(for: message(id: id, profile: profile, content: content), using: key)).base64EncodedString()
    }

    struct Seal: Codable {
        var schema: String
        var id: UUID
        var profile: MeetingPrivacyProfile
        /// Dateiname -> SHA-256 (hex); nur Dateien, die beim Siegeln da waren
        var content: [String: String]
        var tag: String
    }

    /// SHA-256 (hex) einer Datei, gestreamt (auch ein 20-Minuten-Video kommt nie ganz in den Speicher). `nil` = fehlt.
    static func sha256(of url: URL) -> String? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        var hasher = SHA256()
        do {
            // `nil` oder leer = Dateiende; ein Lesefehler ergibt keinen Hash
            while let chunk = try h.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        } catch {
            return nil
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Hashes der gebundenen Dateien, die gerade im Ordner liegen
    static func contentHashes(in dir: URL) -> [String: String] {
        var out: [String: String] = [:]
        for name in boundFiles {
            let url = dir.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: url.path), let h = sha256(of: url) else { continue }
            out[name] = h
        }
        return out
    }

    public static func lockURL(id: UUID, root: URL) -> URL {
        root.appendingPathComponent(locksName, isDirectory: true).appendingPathComponent("\(id.uuidString.lowercased()).lock")
    }

    public static func isLockMarked(id: UUID, root: URL) -> Bool {
        FileManager.default.fileExists(atPath: lockURL(id: id, root: root).path)
    }

    static func writeLock(id: UUID, profile: MeetingPrivacyProfile, root: URL) throws {
        let fm = FileManager.default
        let lock = lockURL(id: id, root: root)
        try fm.createDirectory(at: lock.deletingLastPathComponent(), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        try Data("\(schema)|locked|\(id.uuidString.lowercased())|\(profile.rawValue)\n".utf8).write(to: lock, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: lock.path)
    }

    /// Siegel ins Paket, bei POINT/Kunde zuerst die Sperrmarke. Ohne Schlüssel: Fehler (dann entsteht kein teilbarer Clip).
    static func write(id: UUID, profile: MeetingPrivacyProfile, in dir: URL, store: ClipStore) throws {
        if ClipSharePolicy(profile: profile).isOfflineOnly { try writeLock(id: id, profile: profile, root: store.root) }
        guard let key = key(store.keys) else { throw JournalCipher.Failure.keyUnavailable }
        let content = contentHashes(in: dir)
        let seal = Seal(schema: schema, id: id, profile: profile, content: content,
                        tag: tag(id: id, profile: profile, content: content, key: key))
        let url = dir.appendingPathComponent(sealName)
        try ClipStore.encoder.encode(seal).write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// Legales Inhalts-Update: Profil aus dem gültigen Siegel übernehmen, aktuelle Inhaltsdateien neu binden.
    /// Ohne gültiges Siegel: Fehler, nichts wird belegt.
    static func reseal(id: UUID, in dir: URL, store: ClipStore) throws {
        guard let profile = verify(id: id, in: dir, store: store) else { throw JournalCipher.Failure.keyUnavailable }
        try write(id: id, profile: profile, in: dir, store: store)
    }

    static func readSeal(id: UUID, in dir: URL, store: ClipStore) -> Seal? {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent(sealName)),
              let seal = try? ClipStore.decoder.decode(Seal.self, from: data),
              seal.schema == schema, seal.id == id,
              let given = Data(base64Encoded: seal.tag),
              let key = key(store.keys) else { return nil }
        let ok = HMAC<SHA256>.isValidAuthenticationCode(given, authenticating: message(id: id, profile: seal.profile, content: seal.content),
                                                        using: key)
        return ok ? seal : nil
    }

    /// Profil, das das Siegel für genau diese ID belegt, sonst `nil` (ohne die Inhaltsdateien zu lesen)
    static func verify(id: UUID, in dir: URL, store: ClipStore) -> MeetingPrivacyProfile? {
        readSeal(id: id, in: dir, store: store)?.profile
    }

    /// Liegen genau die gesiegelten Inhaltsdateien im Paket? Eine Datei ohne Hash im Siegel (untergeschoben) oder mit
    /// abweichendem Hash gilt als fremd, ebenso eine gesiegelte Datei, die fehlt.
    static func contentMatches(_ seal: Seal, in dir: URL, files: [String] = boundFiles) -> Bool {
        files.allSatisfy { name in
            let url = dir.appendingPathComponent(name)
            let present = FileManager.default.fileExists(atPath: url.path)
            switch (seal.content[name], present) {
            case (nil, false): return true
            case (let want?, true): return sha256(of: url) == want
            default: return false
            }
        }
    }

    static let foreignContent = "Dateien im Clip-Paket passen nicht zum Siegel dieses Macs, der Clip bleibt hier."

    /// Prüfung direkt vor einer Inhaltsfreigabe: Manifest, Siegel, Sperrmarke und Inhalts-Hashes frisch von der Platte lesen.
    /// `files` = welche gebundenen Dateien die Freigabe braucht (Standard: Video und Transkript). `nil` = frei, sonst der Grund.
    public static func denial(_ package: ClipPackage, for destination: ClipSharePolicy.Destination,
                              files: [String] = boundFiles) -> String? {
        guard package.allows(destination) else { return package.lockReason }
        guard let id = ClipStore.packageID(package.url), let disk = ClipStore.readManifest(package.url) else {
            return "Clip-Paket auf diesem Mac nicht lesbar."
        }
        guard disk.policy.allows(destination) else { return disk.policy.lockReason ?? package.lockReason }
        guard disk.id == id, id == package.id, disk.profile == package.manifest.profile else {
            return "Profil des Clips passt nicht zum Paket auf diesem Mac."
        }
        if destination == .localPlayback || destination == .revealInFinder { return nil }
        guard let store = package.loadedFrom, let seal = readSeal(id: id, in: package.url, store: store), seal.profile == disk.profile else {
            return package.lockReason
        }
        if isLockMarked(id: id, root: store.root) {
            return "Dieser Clip ist auf diesem Mac gesperrt und bleibt hier."
        }
        guard contentMatches(seal, in: package.url, files: files) else { return foreignContent }
        return nil
    }

    /// Transkript für eine Inhaltsfreigabe: `transcript.json` wird genau einmal gelesen, genau diese Bytes werden gegen den
    /// Hash im Siegel geprüft und aus genau diesen Bytes dekodiert (kein zweites Öffnen, das eine ausgetauschte Datei
    /// liefern könnte). `nil` = gesperrt (Profil, Siegel, Sperrmarke oder Bytes passen nicht).
    public static func sealedTranscript(_ package: ClipPackage, for destination: ClipSharePolicy.Destination) -> [ClipTranscriptSegment]? {
        guard denial(package, for: destination, files: []) == nil, let store = package.loadedFrom,
              let seal = readSeal(id: package.id, in: package.url, store: store), seal.profile == package.manifest.profile else { return nil }
        let url = package.transcriptURL
        let data: Data?
        do { data = try Data(contentsOf: url) } catch {
            // fehlt sicher: kein Transkript; sonst (unlesbar) gesperrt
            guard (error as NSError).code == NSFileReadNoSuchFileError else { return nil }
            data = nil
        }
        switch (seal.content[ClipPackage.transcriptName], data) {
        case (nil, nil): return []
        case (let want?, let bytes?):
            guard SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == want else { return nil }
            return (try? JSONDecoder().decode([ClipTranscriptSegment].self, from: bytes)) ?? []
        default: return nil
        }
    }
}

extension ClipManifest {
    /// Was beim Teilen mitgeht: nur der getrimmte Ausschnitt, alle Zeiten neu bezogen
    public func trimmedForShare() -> ClipManifest {
        var m = self
        let t = trim
        m.duration = t.length
        m.markers = markers.trimmed(to: t)
        m.clicks = clicks.trimmed(to: t)
        m.cursor = cursor.trimmed(to: t)
        m.drawing = drawing.trimmed(to: t)
        m.camera = camera?.trimmed(to: t)
        m.trim = ClipTrim(duration: t.length)
        return m
    }
}
