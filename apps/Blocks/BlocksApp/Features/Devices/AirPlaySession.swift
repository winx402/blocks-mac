import Foundation

enum AirPlayMode: String, Codable, Sendable {
    case mirror, extended, unknown
}

struct AirPlayDisplay: Equatable, Sendable, Identifiable {
    let id: UUID
    let name: String
    let mode: AirPlayMode
    let markedAirPlay: Bool
    let active: Bool
    var markedSidecar: Bool = false

    static func normalized(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping.lowercased()
    }

    // A name can suggest a pairing, never prove one. A saved binding also
    // requires the original display UUID, a unique target and a live display.
    static func candidate(for entry: DeviceServiceEntry, among entries: [DeviceServiceEntry],
                          displays: [Self]) -> Self? {
        let name = normalized(entry.observation.name)
        guard entry.observation.kind == .airplay, !name.isEmpty,
              entries.filter({ $0.observation.kind == .airplay && normalized($0.observation.name) == name })
                .map(\.id) == [entry.id] else { return nil }
        let matches = displays.filter { normalized($0.name) == name }
        guard matches.count == 1, let display = matches.first, display.active, !display.markedSidecar,
              displays.filter({ $0.id == display.id }).count == 1,
              !entries.contains(where: { $0.id != entry.id && $0.airPlay?.displayID == display.id })
        else { return nil }
        return display
    }
}

struct AirPlayRecord: Codable, Equatable, Sendable {
    var displayID: UUID?
    var allowedNetwork: String?
    var lastSeen: Date?
    var events: [AirPlayEvent] = []
}

struct AirPlaySession: Equatable, Sendable, Identifiable {
    let id: UUID
    let displayID: UUID
    let observedAt: Date
    var mode: AirPlayMode

    static func resolve(previous: Self?, display: AirPlayDisplay?, binding: UUID?, now: Date) -> Self? {
        guard let display, display.active, display.id == binding else { return nil }
        if var previous, previous.displayID == display.id {
            previous.mode = display.mode
            return previous
        }
        return Self(id: UUID(), displayID: display.id, observedAt: now, mode: display.mode)
    }
}
