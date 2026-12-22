#if os(macOS)
import CryptoKit
import Darwin
import Foundation
import TellCore

enum APIScope: String, Codable, CaseIterable, Sendable {
    case meetings = "read:meetings"
    case writeMeetings = "write:meetings"
    case markers = "write:markers"
    case dictations = "read:dictations"
    case vocabulary = "read:vocabulary"
    case clips = "read:clips"
    case mcp
}

struct APIIdentity: Sendable, Equatable {
    let tokenId: String
    let agentId: String?
    let scopes: Set<APIScope>
}

struct LocalAPITokenStore: Sendable {
    struct Grant: Codable {
        let scopes: Set<APIScope>
        let verifier: Data
        let agentId: String?

        static func message(_ id: String, _ scopes: Set<APIScope>, _ agentId: String?) -> Data {
            var message = ([id] + scopes.map(\.rawValue).sorted()).joined(separator: ",")
            if let agentId { message += "\0" + agentId }
            return Data(message.utf8)
        }
    }

    let directory: URL
    init(home: URL = TellHome.url) {
        directory = home.appendingPathComponent("agent-api", isDirectory: true)
    }

    private func checkDirectory() throws {
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_uid == geteuid(),
              info.st_mode & (S_IFMT | 0o777) == (S_IFDIR | 0o700) else { throw CocoaError(.fileReadNoPermission) }
    }

    func publish(_ data: Data, name: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try checkDirectory()
        let tmp = directory.appendingPathComponent(".\(UUID().uuidString)")
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close(); unlink(tmp.path) }
        try file.write(contentsOf: data)
        try file.synchronize()
        guard rename(tmp.path, directory.appendingPathComponent(name).path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    // The public UUID selects a single verifier. Only the client receives the random HMAC key.
    func create(_ scopes: Set<APIScope>, agentId: String? = nil) throws -> String {
        if let agentId {
            guard !agentId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  agentId.utf8.count <= 256, !agentId.utf8.contains(0) else { throw APIError.invalid }
        }
        guard !scopes.isEmpty else { throw APIError.invalid }
        let id = UUID().uuidString
        let secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64EncodedString() }
        let key = SymmetricKey(data: Data(secret.utf8))
        let mac = HMAC<SHA256>.authenticationCode(for: Grant.message(id, scopes, agentId), using: key)
        try publish(JSONEncoder().encode(Grant(scopes: scopes, verifier: Data(mac), agentId: agentId)), name: id)
        return id + "." + secret
    }

    func revoke(_ id: UUID) throws {
        try checkDirectory()
        try FileManager.default.removeItem(at: directory.appendingPathComponent(id.uuidString))
    }

    func authenticate(_ header: String?) -> APIIdentity? {
        guard let header, header.hasPrefix("Bearer "), header.utf8.count == 88,
              let dot = header.firstIndex(of: "."),
              let id = UUID(uuidString: String(header.dropFirst(7).prefix(upTo: dot)))?.uuidString,
              header.distance(from: header.startIndex, to: dot) == 43, header.utf8.allSatisfy({ $0 < 128 }),
              (try? checkDirectory()) != nil, let grant = readGrant(id),
              HMAC<SHA256>.isValidAuthenticationCode(grant.verifier,
                  authenticating: Grant.message(id, grant.scopes, grant.agentId),
                  using: SymmetricKey(data: Data(header.suffix(44).utf8))) else { return nil }
        return APIIdentity(tokenId: id, agentId: grant.agentId, scopes: grant.scopes)
    }

    func authorizeNotes(_ agentIds: Set<String>, for identity: APIIdentity) throws {
        guard !agentIds.isEmpty else { return }
        if let bound = identity.agentId {
            guard agentIds == [bound] else { throw APIError.forbidden }
            return
        }
        // Ungebundene Alt-Tokens dürfen keinen explizit vergebenen Agentennamen beanspruchen.
        try checkDirectory()
        for id in try FileManager.default.contentsOfDirectory(atPath: directory.path) where UUID(uuidString: id) != nil {
            guard let grant = readGrant(id) else { throw APIError.forbidden }
            if let reserved = grant.agentId, agentIds.contains(reserved) { throw APIError.forbidden }
        }
    }

    private func readGrant(_ id: String) -> Grant? {
        let fd = open(directory.appendingPathComponent(id).path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_size <= 4096,
              info.st_mode & (S_IFMT | 0o777) == (S_IFREG | 0o600),
              let data = try? file.readToEnd(), let grant = try? JSONDecoder().decode(Grant.self, from: data),
              !grant.scopes.isEmpty else { return nil }
        return grant
    }
}
#endif
