import CryptoKit
import Foundation
import SystemConfiguration

enum AirPlayNetwork {
    // Do not persist SSIDs, raw network signatures, gateway addresses or MACs.
    // A default route alone (e.g. 192.168.1.1) cannot identify a home network.
    static func current() -> String? {
        guard let global = SCDynamicStoreCopyValue(nil, "State:/Network/Global/IPv4" as CFString) as? [String: Any],
              let service = global["PrimaryService"] as? String,
              let interface = global["PrimaryInterface"] as? String, interface.hasPrefix("en"),
              let ipv4 = SCDynamicStoreCopyValue(nil, ("State:/Network/Service/" + service + "/IPv4") as CFString)
                as? [String: Any],
              ipv4["InterfaceName"] as? String == interface,
              let router = global["Router"] as? String, ipv4["Router"] as? String == router,
              ipv4["ARPResolvedIPAddress"] as? String == router,
              let mac = ipv4["ARPResolvedHardwareAddress"] as? String else { return nil }
        return fingerprint(router: router, hardware: mac)
    }

    static func fingerprint(router: String, hardware: String) -> String? {
        let fields = hardware.split(separator: ":", omittingEmptySubsequences: false)
        guard fields.count == 6, fields.allSatisfy({ (1...2).contains($0.count) && $0.allSatisfy(\.isHexDigit) })
        else { return nil }
        let bytes = fields.compactMap { UInt8($0, radix: 16) }
        guard !router.isEmpty, bytes.count == 6, bytes.contains(where: { $0 != 0 }), bytes[0] & 1 == 0 else { return nil }
        return Data(SHA256.hash(data: Data(router.utf8) + Data(bytes))).base64EncodedString()
    }
}

struct AirPlayEvent: Codable, Equatable, Sendable, Identifiable {
    enum Kind: String, Codable, Sendable {
        case receivingScreen, receivingWindow
        case modeRequested, modeTargetChanged, modeRejected, modeUnconfirmed
        case detected, observationRestored, modeChanged, endedUnknown, unreadable, sleep, wake, networkChanged
        case bound, unbound, connectRequested, disconnectRequested, disconnected
        case wakeMissing, recoveryStarted, recoveryStopped, restored, modeDiffers
        case receiverVerified, timeout, unavailable, permission, ambiguous, unsupported, cancelled
    }

    let id: UUID
    let time: Date
    let kind: Kind
    let mode: AirPlayMode?
    let network: String?
    let sessionID: UUID?

    init(_ kind: Kind, time: Date, mode: AirPlayMode? = nil, network: String? = nil, sessionID: UUID? = nil) {
        self.id = UUID()
        self.time = time
        self.kind = kind
        self.mode = mode
        self.network = network
        self.sessionID = sessionID
    }
}

extension AirPlayRecord {
    mutating func append(_ event: AirPlayEvent) {
        if event.kind == .detected { lastSeen = event.time }
        events.append(event)
        if events.count > 60 { events.removeFirst(events.count - 60) }
    }
}
