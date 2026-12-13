import Foundation

enum DeviceReachabilityKind: Equatable, Sendable { case unknown, reachable, unreachable }

struct DeviceReachabilityResult: Equatable, Sendable {
    let kind: DeviceReachabilityKind
    let at: Date?

    init(_ kind: DeviceReachabilityKind, at: Date? = nil) {
        self.kind = kind
        self.at = at
    }
}

enum DeviceConnectionAvailability: Sendable { case available, unavailable, unverified }
enum DeviceSessionState: Sendable { case disconnected, connecting, connected }
enum DeviceVerificationState: Sendable { case unverified, succeeded, failed, expired }

struct DeviceConnectionSession: Identifiable, Sendable {
    let id: UUID
    let entryID: UUID
    private(set) var connectedAt: Date?

    init(id: UUID = UUID(), entryID: UUID) {
        self.id = id
        self.entryID = entryID
    }

    mutating func connected(at date: Date) {
        if connectedAt == nil { connectedAt = date }
    }
}

struct DeviceConnectionStatus: Equatable, Sendable {
    let reachability: DeviceReachabilityResult
    let availability: DeviceConnectionAvailability
    let session: DeviceSessionState
    let verification: DeviceVerificationState

    static let unknown = Self(
        reachability: .init(.unknown), availability: .unverified, session: .disconnected, verification: .unverified
    )
}

struct DeviceStatusResult: Equatable, Sendable {
    enum Kind: Sendable { case connected, reachable, unreachable, unknown }
    let kind: Kind
    let at: Date?

    init(_ kind: Kind, at: Date? = nil) {
        self.kind = kind
        self.at = at
    }
}

/// A port test, a verified service response and an authenticated session are different observations.
enum DeviceProtocolStatusMapper {
    static let lifetime: TimeInterval = 300

    static func serviceCheck(
        for entry: DeviceServiceEntry, tcp: DeviceReachabilityResult, ssh: DeviceObservation?
    ) -> DeviceReachabilityResult {
        switch entry.observation.kind {
        case .airplay:
            return tcp
        case .ssh:
            guard tcp.kind == .reachable else { return tcp }
            guard let ssh, DeviceDirectory.matchesSSHIdentity(ssh, of: entry) else { return .init(.unknown) }
            return .init(.reachable, at: ssh.observedAt)
        }
    }

    static func map(
        entry: DeviceServiceEntry, service: DeviceReachabilityResult?, session: DeviceConnectionSession?, now: Date, since: Date = .distantPast
    ) -> DeviceConnectionStatus {
        var response = service.flatMap { isRecent($0.at, at: now) ? $0 : nil } ?? DeviceReachabilityResult(.unknown)
        var verification = DeviceVerificationState.unverified
        if entry.observation.kind == .ssh {
            // Both a successful login and an explicit authentication rejection prove
            // that the pinned server replied. Only the former proves usability.
            let success = entry.validSSHLogin?.verifiedAt
            let failure = entry.sshAuthenticationFailedAt
            if let date = failure ?? success, date <= now, date >= since {
                if isRecent(date, at: now) {
                    verification = failure == nil ? .succeeded : .failed
                    if date > (response.at ?? .distantPast) {
                        response = DeviceReachabilityResult(.reachable, at: date)
                    }
                } else {
                    verification = .expired
                }
            }
        }

        let availability: DeviceConnectionAvailability
        let state: DeviceSessionState
        if let connectedAt = session?.connectedAt {
            state = .connected
            availability = .available
            response = .init(.reachable, at: connectedAt)
        } else {
            state = session == nil ? .disconnected : .connecting
            if response.kind == .unreachable || verification == .failed {
                availability = .unavailable
            } else {
                availability = verification == .succeeded ? .available : .unverified
            }
        }
        return DeviceConnectionStatus(
            reachability: response, availability: availability, session: state, verification: verification
        )
    }

    private static func isRecent(_ date: Date?, at now: Date) -> Bool {
        guard let date else { return false }
        let age = now.timeIntervalSince(date)
        return age >= 0 && age < lifetime
    }
}

/// Device summaries depend only on confirmed sessions and service responses.
enum DeviceStatusResolver {
    static func resolve(_ connections: [DeviceConnectionStatus]) -> DeviceStatusResult {
        let active = connections.filter { $0.session == .connected }
        if !active.isEmpty {
            return .init(.connected, at: active.compactMap(\.reachability.at).max())
        }
        let services = connections.map(\.reachability)
        let responding = services.filter { $0.kind == .reachable }
        if !responding.isEmpty {
            return .init(.reachable, at: responding.compactMap(\.at).max())
        }
        if !services.isEmpty && services.allSatisfy({ $0.kind == .unreachable }) {
            return .init(.unreachable, at: services.compactMap(\.at).max())
        }
        return .init(.unknown, at: services.compactMap(\.at).max())
    }
}
