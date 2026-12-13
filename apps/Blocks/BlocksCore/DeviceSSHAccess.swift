import CryptoKit
import Darwin
import Foundation

/// Read-only projection of saved device capabilities. The CLI never imports a
/// legacy directory, migrates the database, or creates a new device on a typo.
public struct DeviceSSHAccess {
    public enum Failure: Error {
        case unavailable, ambiguous, needsVerification, identityReview, invalidRoute
    }

    public struct Login: Decodable, Sendable {
        public let username: String
        public let alias: String?
        public let method: String
        public let privateKeyPath: String?
        public let usesProxy: Bool?
        public let hostID: String?
        public let verifiedAt: Date
    }

    struct Account: Decodable {
        let id: UUID
        let login: Login
        let invalid: Bool
    }

    struct ConfiguredLink: Decodable { let methodID: String }

    struct Profile: Decodable {
        let id: UUID
        let nickname: String?
        let fallbackName: String?
        let controlPeer: String?
        let configuredLinks: [ConfiguredLink]?
    }

    struct Evidence: Decodable {
        let kind: String
        let value: String
    }

    struct Observation: Decodable {
        let name: String
        let kind: String
        let host: String?
        let port: Int?
        let evidence: [Evidence]
    }

    struct Entry: Decodable {
        let id: UUID
        let deviceID: UUID
        let observation: Observation
        let sshLogin: Login?
        let sshLoginInvalidated: Bool?
        let accounts: [Account]?
    }

    struct Review: Decodable { let candidateEntryIDs: [UUID] }

    public struct Route {
        public let entry: UUID
        public let device: UUID
        public let host: String
        public let port: Int
        public let login: Login
        public let pins: [String]
    }

    public struct Summary: Encodable {
        public let id: UUID
        public let name: String
        public let methods: [String]
        public let ssh: [Access]
    }

    public struct Access: Encodable {
        public let id: UUID
        public let accounts: [String]
        public let canConnect: Bool
        public let needsIdentityReview: Bool
        public let activeSessions: Int
    }

    private let profiles: [Profile]
    private let entries: [Entry]
    private let conflicts: Set<UUID>

    public init(environment: StorageEnvironment) throws {
        let db = try SQLiteConnection(url: environment.databaseURL, readOnly: true)
        defer { db.close() }
        try db.execute("BEGIN DEFERRED")
        defer { try? db.execute("ROLLBACK") }
        let decoder = JSONDecoder()
        func read<T: Decodable>(_ sql: String, as: T.Type) throws -> [T] {
            try db.withStatement(sql) { stmt in
                var results: [T] = []
                while try stmt.step() {
                    guard let bytes = stmt.columnData(0) else { throw Failure.unavailable }
                    results.append(try decoder.decode(T.self, from: bytes))
                }
                return results
            }
        }
        profiles = try read("SELECT payload FROM device_profiles ORDER BY position", as: Profile.self)
        entries = try read("SELECT payload FROM device_service_entries ORDER BY position", as: Entry.self)
        conflicts = Set(try read("SELECT payload FROM device_ssh_reviews", as: Review.self).flatMap(\.candidateEntryIDs))
    }

    private func name(_ profile: Profile) -> String {
        let services = entries.filter { $0.deviceID == profile.id }
        let names = [profile.nickname] + services.flatMap { [Optional($0.observation.name), $0.observation.host] }
            + [profile.fallbackName]
        return names.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? profile.id.uuidString
    }

    private func logins(_ entry: Entry) -> [Login] {
        var available = (entry.accounts ?? []).filter { !$0.invalid }.map(\.login)
        if let login = entry.sshLogin, entry.sshLoginInvalidated != true {
            available.removeAll { $0.username == login.username && $0.hostID == login.hostID && $0.alias == login.alias }
            available.insert(login, at: 0)
        }
        return available
    }

    public func list(sessions: [DeviceSSHSession]) -> [Summary] {
        profiles.map { profile in
            let services = entries.filter { $0.deviceID == profile.id }
            var methods = Set(services.map(\.observation.kind))
            if profile.controlPeer != nil { methods.insert("control") }
            methods.formUnion((profile.configuredLinks ?? []).map(\.methodID))
            let ssh = services.filter { $0.observation.kind == "ssh" }.map { entry in
                Access(id: entry.id, accounts: Array(Set(logins(entry).map(\.username))).sorted(),
                       canConnect: (try? route(entry, account: nil)) != nil,
                       needsIdentityReview: conflicts.contains(entry.id),
                       activeSessions: sessions.filter { $0.entry == entry.id && $0.device == profile.id }.count)
            }
            return Summary(id: profile.id, name: name(profile), methods: methods.sorted(), ssh: ssh)
        }
    }

    public func resolve(_ selector: String, account: String? = nil) throws -> Route {
        guard !selector.isEmpty else { throw Failure.unavailable }
        let candidates: [Entry]
        if let id = UUID(uuidString: selector) {
            candidates = entries.filter { ($0.id == id || $0.deviceID == id) && $0.observation.kind == "ssh" }
        } else {
            let matched = profiles.filter { name($0).caseInsensitiveCompare(selector) == .orderedSame }
            guard matched.count <= 1 else { throw Failure.ambiguous }
            guard let profile = matched.first else { throw Failure.unavailable }
            candidates = entries.filter { $0.deviceID == profile.id && $0.observation.kind == "ssh" }
        }
        guard candidates.count == 1, let entry = candidates.first else {
            throw candidates.isEmpty ? Failure.unavailable : Failure.ambiguous
        }
        return try route(entry, account: account)
    }

    private func route(_ entry: Entry, account: String?) throws -> Route {
        guard !conflicts.contains(entry.id) else { throw Failure.identityReview }
        let login: Login
        if let account {
            let matches = logins(entry).filter { $0.username == account }
            guard matches.count <= 1 else { throw Failure.ambiguous }
            guard let found = matches.first else { throw Failure.needsVerification }
            login = found
        } else {
            guard let primary = entry.sshLogin, entry.sshLoginInvalidated != true else { throw Failure.needsVerification }
            login = primary
        }
        let obs = entry.observation
        guard let host = obs.host, let port = obs.port, (1...65535).contains(port),
              Self.validToken(host), Self.validToken(login.username, user: true),
              login.alias.map({ Self.validToken($0) }) ?? (login.usesProxy != true),
              ["automatic", "agent", "password", "privateKey"].contains(login.method)
        else { throw Failure.invalidRoute }
        let pins = obs.evidence.compactMap { key -> String? in
            guard key.kind.hasPrefix("ssh."), key.value.hasPrefix("SHA256:") else { return nil }
            let algorithm = String(key.kind.dropFirst(4))
            let hash = key.value.dropFirst(7)
            guard Self.algorithms.contains(algorithm), hash.utf8.count == 43,
                  Data(base64Encoded: String(hash) + "=")?.count == 32 else { return nil }
            return algorithm + ":" + key.value
        }
        guard !pins.isEmpty else { throw Failure.needsVerification }
        return Route(entry: entry.id, device: entry.deviceID, host: host, port: port, login: login, pins: pins)
    }

    private static let algorithms = ["ssh-ed25519", "ssh-rsa", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521"]

    static func validToken(_ value: String, user: Bool = false) -> Bool {
        let allowed = user ? "._+-@" : "._-:"
        return !value.isEmpty && !value.hasPrefix("-") && value.utf8.count < 256 &&
            value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || allowed.contains($0)) }
    }

    /// OpenSSH supplies the server's public key before it sends credentials.
    /// Only a key with the exact previously verified fingerprint is returned.
    public static func knownHost(algorithm: String, key: String, pins: [String]) -> String? {
        guard algorithms.contains(algorithm), let data = Data(base64Encoded: key),
              data.starts(with: [0, 0, 0, UInt8(algorithm.utf8.count)] + Array(algorithm.utf8)) else { return nil }
        let digest = Data(SHA256.hash(data: data)).base64EncodedString().trimmingCharacters(in: CharacterSet(charactersIn: "="))
        guard pins.contains(algorithm + ":SHA256:" + digest) else { return nil }
        return "* \(algorithm) \(data.base64EncodedString())"
    }
}
