import Foundation

/// Stable per configured route, never derived from a label or a transient address.
struct ConfiguredLink: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let methodID: String
    var options: LinkOptions
    var revision: Int = 0
    var extensionMethod: LinkDefinition?
    var packageHash: String?

    init(_ method: LinkMethod, options: LinkOptions, id: UUID = UUID()) {
        self.id = id
        self.methodID = method.id
        self.options = options
        if case .provided(let definition) = method { extensionMethod = definition }
    }
}

extension DeviceProfile {
    func instances(_ method: LinkMethod) -> [ConfiguredLink] {
        (configuredLinks ?? []).filter { $0.methodID == method.id }
    }

    var ownsOtherLinks: Bool {
        controlPeer != nil || configuredLinks?.isEmpty == false
    }

    mutating func migrateLinks() {
        guard configuredLinks == nil else { return }
        let legacy = LinkMethod.allCases.compactMap { method -> ConfiguredLink? in
            guard method.service == nil, method != .control, let value = linkOptions?[method.id] else { return nil }
            return ConfiguredLink(method, options: value)
        }
        if !legacy.isEmpty { configuredLinks = legacy }
    }

    mutating func editLink(_ value: LinkOptions?, method: LinkMethod, replacing original: ConfiguredLink?, provider: LinkContribution? = nil) throws {
        var links = configuredLinks ?? []
        if let original {
            guard original.methodID == method.id, let index = links.firstIndex(of: original) else {
                throw DeviceDirectoryError.staleConfirmation
            }
            if let value {
                links[index].revision += 1
                links[index].options = value
            } else { links.remove(at: index) }
        } else if let value {
            links.append(.init(method, options: value))
        } else { throw DeviceDirectoryError.staleConfirmation }

        if case .provided(let definition) = method, let value {
            guard let provider, provider.definition == definition,
                  let i = links.firstIndex(where: { $0.methodID == method.id }),
                  value.shortcuts.isEmpty else { throw DeviceDirectoryError.staleConfirmation }
            if provider.source != "manual" {
                let source: LinkMethod = provider.source == "smb" ? .smb : .webdav
                guard LinkDestination.url(method: source, address: value.address) != nil else { throw DeviceDirectoryError.invalidDirectory }
            }
            links[i].packageHash = provider.packageHash
            links[i].extensionMethod = definition
        }
        let candidates = links.filter { $0.methodID == method.id }
        if let value {
            let others = instances(method).filter { $0.id != original?.id }
            if method.scheme != nil {
                guard let target = LinkDestination.url(method: method, address: value.address) else {
                    throw DeviceDirectoryError.invalidDirectory
                }
                if others.contains(where: {
                    guard let existing = LinkDestination.url(method: method, address: $0.options.address) else { return false }
                    return LinkDestination.matches(existing, configured: target)
                }) { throw DeviceDirectoryError.entryAlreadySaved }
            } else if !others.isEmpty { throw DeviceDirectoryError.entryAlreadySaved }
        }
        configuredLinks = links.isEmpty ? nil : links
        // Keep the original single-target API as the default instance for existing callers.
        var legacy = linkOptions ?? [:]
        legacy[method.id] = candidates.first?.options
        linkOptions = legacy.isEmpty ? nil : legacy
    }
}

struct MountObserver: ConnectionObserver {
    let method: LinkMethod
    let sources: [URL]?
    var complete = true
    var actions: Set<LinkAction> { [.observe, .openClient] }

    func observe(_ target: URL) -> SessionFact {
        guard let sources else { return .unreadable }
        return sources.contains { LinkDestination.matches($0, configured: target) }
            ? .targetSessionPresent : (complete ? .targetAbsentFromCompleteSet : .unreadable)
    }
}

struct SSHRoute: Equatable, Sendable {
    let user: String
    let hostID: String?
    let alias: String?

    func matches(_ login: DeviceSSHLoginRecord) -> Bool {
        user == login.username && hostID == login.hostID && alias == login.alias
    }
}

struct SSHAccount: Identifiable, Equatable, Codable, Sendable {
    var id = UUID()
    var login: DeviceSSHLoginRecord
    var invalid = false

    func matches(_ other: DeviceSSHLoginRecord) -> Bool {
        SSHRoute(user: login.username, hostID: login.hostID, alias: login.alias).matches(other)
    }
}

@MainActor protocol ConnectionVerifier {
    func verify(_ observation: DeviceObservation, credentials: DeviceSSHCredentials) async throws -> DeviceSSHLoginRecord
}

extension DeviceSSHInteraction: ConnectionVerifier {}
