import Foundation

enum SessionPresence: String, Codable, Sendable {
    case active, inactive, unknown

    static func combined(_ states: [Self]) -> Self {
        if states.contains(.active) { return .active }
        return !states.isEmpty && states.allSatisfy { $0 == .inactive } ? .inactive : .unknown
    }
}

struct ClassifiedState<Base: Equatable & Sendable>: Equatable, Sendable {
    let base: Base
    var detail: String?
    var observedAt: Date?
}

enum LinkAction: String, Codable, Hashable, Sendable {
    case observe, verify, openClient, connect, disconnect, recover, changeMode
}

enum DeviceCondition: String, Codable, Sendable { case normal, limited, suspended, unknown }

struct LinkContext: Equatable, Sendable {
    var binding: UUID
    var revision: Int
    var network: UInt64
    var generation: UInt64
}

enum SessionFact: String, Codable, Sendable {
    case targetSessionPresent, targetAbsentFromCompleteSet, unreadable

    var presence: SessionPresence {
        switch self {
        case .targetSessionPresent: .active
        case .targetAbsentFromCompleteSet: .inactive
        case .unreadable: .unknown
        }
    }
}

/// Only host observations can attest a state transition. A provider supplies a label.
struct LinkFact: Sendable {
    let context: LinkContext
    let kind: SessionFact
    let at: Date
    let validUntil: Date
}

struct LinkVariant: Hashable, Codable, Sendable {
    let id: String
    let base: SessionPresence
    let requires: SessionFact
    let label: String
}

struct LinkDefinition: Hashable, Codable, Sendable {
    let methodID: String
    let providerID: String
    let displayName: String
    let states: [LinkVariant]

    var valid: Bool {
        guard let split = providerID.lastIndex(of: ".") else { return false }
        let prefix = String(providerID[...split])
        let ids = [providerID, methodID] + states.map(\.id)
        return !prefix.hasPrefix("blocks.") && ids.allSatisfy {
            $0.hasPrefix(prefix) && $0.range(of: #"^[a-z][a-z0-9_-]*(\.[a-z][a-z0-9_-]*)+$"#, options: .regularExpression) != nil
        } && Set(states.map(\.id)).count == states.count &&
            states.allSatisfy { $0.base == $0.requires.presence && !$0.label.isEmpty } &&
            !displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func classify(_ state: String, fact: LinkFact, current: LinkContext, now: Date) -> ClassifiedState<SessionPresence> {
        guard valid, fact.context == current, fact.at <= now, now < fact.validUntil,
              let variant = states.first(where: { $0.id == state && $0.requires == fact.kind }) else {
            return .init(base: .unknown)
        }
        return .init(base: variant.base, detail: variant.id, observedAt: fact.at)
    }
}

protocol ConnectionProvider: Sendable {
    var method: LinkMethod { get }
    var actions: Set<LinkAction> { get }
}
protocol ConnectionObserver: ConnectionProvider {
    func observe(_ target: URL) -> SessionFact
}
protocol ConnectionExecutor: ConnectionProvider {
    @MainActor func open(address: String) async -> Bool
}
protocol ConnectionDiscovery: Sendable {
    func scan() async throws -> DeviceDiscoveryResult
}
extension DeviceDiscovery: ConnectionDiscovery {}

struct ConnectionPolicy {
    enum Decision: Equatable { case allow, satisfied, refresh, needsInput, blocked }
    static func decide(_ action: LinkAction, supported: Set<LinkAction>, session: SessionPresence,
                       conflict: Bool = false, authorized: Bool = true, needsInput: Bool = false,
                       condition: DeviceCondition = .normal) -> Decision {
        guard supported.contains(action), authorized else { return .blocked }
        if action == .observe { return .allow }
        guard !conflict, condition != .suspended else { return .blocked }
        switch action {
        case .connect, .recover:
            if session == .active { return .satisfied }
            if session == .unknown { return .refresh }
        case .changeMode:
            if session == .unknown { return .refresh }
            if session != .active { return .blocked }
        case .disconnect:
            if session == .inactive { return .satisfied }
            if session == .unknown { return .refresh }
        default: break
        }
        return needsInput ? .needsInput : .allow
    }
}

struct DeviceConnectionSnapshot {
    let lines: [ConnectionLine]
    let summary: DeviceStatusResult

    init(lines: [ConnectionLine], checks: [DeviceConnectionStatus], observedAt: Date?) {
        self.lines = lines
        let result = DeviceStatusResolver.resolve(checks)
        if result.kind != .connected && lines.contains(where: { $0.phase == .connected }) {
            summary = .init(.connected, at: observedAt)
        } else { summary = result }
    }
}

struct ProbeCadence {
    let scope: DeviceReachabilityScope
    var seconds: Int { scope == .directory ? 60 : 30 }
    var interval: Duration { .seconds(seconds) }

    func due(round: Int, failures: Int) -> Bool {
        let stride = min(300 / seconds, 1 << min(4, max(0, failures - 1)))
        return round.isMultiple(of: stride)
    }
}
