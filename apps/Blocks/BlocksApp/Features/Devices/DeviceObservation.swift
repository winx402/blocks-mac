import Foundation

enum DeviceServiceKind: String, Codable, CaseIterable, Sendable {
    case airplay
    case ssh
}

struct DeviceIdentityEvidence: Hashable, Codable, Sendable {
    let kind: String
    let value: String
}

/// An observation describes what one source saw. Its list identifier is not a device identity.
struct DeviceObservation: Hashable, Identifiable, Codable, Sendable {
    let kind: DeviceServiceKind
    let name: String
    let host: String?
    let port: Int?
    let model: String?
    let evidence: [DeviceIdentityEvidence]
    let source: String
    let observedAt: Date
    let discoveryInstance: String?

    init(kind: DeviceServiceKind, name: String, host: String?, port: Int?, model: String?,
         evidence: [DeviceIdentityEvidence], source: String, observedAt: Date,
         discoveryInstance: String? = nil) {
        self.kind = kind
        self.name = name
        self.host = host
        self.port = port
        self.model = model
        self.evidence = evidence
        self.source = source
        self.observedAt = observedAt
        self.discoveryInstance = discoveryInstance
    }

    var id: String {
        var fields = [kind.rawValue, source]
        if let discoveryInstance {
            fields.append(discoveryInstance)
        } else {
            fields.append(contentsOf: [name, host ?? "", port.map(String.init) ?? ""])
        }
        return fields.map { "\($0.utf8.count):\($0)" }.joined()
    }
}
