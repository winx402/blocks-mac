import Darwin
import dnssd
import Foundation

struct DeviceDiscoveryResult: Sendable {
    let observations: [DeviceObservation]
    let issues: [String]
    let completedKinds: Set<DeviceServiceKind>

    var isComplete: Bool { completedKinds.count == DeviceServiceKind.allCases.count }
}

struct DeviceDiscovery: Sendable {
    var browseDuration: TimeInterval = 3
    var sshTimeout: TimeInterval = 5

    func airPlayReceivers() async throws -> [DeviceObservation] {
        let result = try await DeviceBonjourBrowse(kind: .airplay).run(duration: browseDuration)
        try Task.checkCancellation()
        return result.issue == nil ? result.observations : []
    }

    func advertisedTargets(_ method: LinkMethod) async throws -> (targets: [String], issue: String?) {
        guard let type = method.bonjourType else { return ([], nil) }
        let result = try await DeviceBonjourBrowse(client: method, type: type).run(duration: browseDuration)
        try Task.checkCancellation()
        return (result.targets, result.issue)
    }

    func scan() async throws -> DeviceDiscoveryResult {
        async let airPlay = DeviceBonjourBrowse(kind: .airplay).run(duration: browseDuration)
        async let ssh = DeviceBonjourBrowse(kind: .ssh).run(duration: browseDuration)
        let results = try await [airPlay, ssh]
        try Task.checkCancellation()
        return Self.browseResult(
            observations: results.flatMap(\.observations),
            issues: results.compactMap(\.issue),
            completedKinds: Set(results.filter { $0.issue == nil }.compactMap(\.kind))
        )
    }

    static func browseResult(observations: [DeviceObservation], issues: [String],
                             completedKinds: Set<DeviceServiceKind>) -> DeviceDiscoveryResult {
        // DNS-SD can remain silent while the local network prompt is pending. Expiry
        // of our timer alone cannot establish that the app was allowed to browse.
        if observations.isEmpty && issues.isEmpty {
            return DeviceDiscoveryResult(observations: [], issues: [message(
                "devices.discovery.silent",
                "No service announcements were received. Check the network and local network access, then refresh."
            )], completedKinds: [])
        }
        return DeviceDiscoveryResult(observations: observations, issues: issues, completedKinds: completedKinds)
    }

    static func message(_ key: String, _ fallback: String, _ arguments: CVarArg...) -> String {
        let localized = L10n.string(key)
        return String(format: localized == key ? fallback : localized, locale: Locale.current, arguments: arguments)
    }
}

/// A single Bonjour browse session. Its DNSServiceRefs and callbacks belong to one serial queue.
private final class DeviceBonjourBrowse: @unchecked Sendable {
    struct Result: Sendable {
        let kind: DeviceServiceKind?
        let targets: [String]
        let observations: [DeviceObservation]
        let issue: String?
    }

    private struct Instance: Hashable {
        let name: String
        let type: String
        let domain: String
        let interface: UInt32

        var source: String {
            "bonjour:\(type.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")))/\(domain.lowercased())"
        }
        var locator: String { "\(source)/\(interface)/\(name)" }
    }

    private let kind: DeviceServiceKind?
    private let serviceType: String
    private let client: LinkMethod?
    private var advertised: [Instance: String] = [:]
    private let queue = DispatchQueue(label: "blocks.devices.bonjour")
    private var continuation: CheckedContinuation<Result, Error>?
    private var browser: DNSServiceRef?
    private var entries: [Instance: DeviceObservation] = [:]
    private var resolvers: [DNSServiceRef: Instance] = [:]
    private var cancelled = false

    init(kind: DeviceServiceKind) {
        self.kind = kind
        client = nil
        serviceType = kind == .airplay ? "_airplay._tcp" : "_ssh._tcp"
    }

    init(client: LinkMethod, type: String) {
        self.client = client
        kind = nil
        serviceType = type
    }

    func run(duration: TimeInterval) async throws -> Result {
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    guard !self.cancelled else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    self.continuation = continuation
                    self.start(duration: duration)
                }
            }
        } onCancel: {
            queue.async {
                self.cancelled = true
                self.finish()
            }
        }
    }

    private func start(duration: TimeInterval) {
        let type = serviceType
        var ref: DNSServiceRef?
        let code = DNSServiceBrowse(
            &ref, 0, 0, type, "local.",
            { _, flags, interface, code, name, type, domain, context in
                guard let context else { return }
                let session = Unmanaged<DeviceBonjourBrowse>.fromOpaque(context).takeUnretainedValue()
                guard code == kDNSServiceErr_NoError else {
                    session.finish(code: code)
                    return
                }
                guard let name, let type, let domain else { return }
                let instance = Instance(
                    name: String(cString: name), type: String(cString: type),
                    domain: String(cString: domain), interface: interface
                )
                session.serviceChanged(instance, added: flags & UInt32(kDNSServiceFlagsAdd) != 0)
            },
            Unmanaged.passUnretained(self).toOpaque()
        )
        guard code == kDNSServiceErr_NoError, let ref else { finish(code: code); return }
        browser = ref
        let queueCode = DNSServiceSetDispatchQueue(ref, queue)
        guard queueCode == kDNSServiceErr_NoError else { finish(code: queueCode); return }
        queue.asyncAfter(deadline: .now() + duration) { [weak self] in self?.finish() }
    }

    private func serviceChanged(_ instance: Instance, added: Bool) {
        guard added else {
            advertised.removeValue(forKey: instance)
            entries.removeValue(forKey: instance)
            if let ref = resolvers.first(where: { $0.value == instance })?.key {
                resolvers.removeValue(forKey: ref)
                DNSServiceRefDeallocate(ref)
            }
            return
        }
        guard entries[instance] == nil, advertised[instance] == nil, !resolvers.values.contains(instance) else { return }
        if let kind { entries[instance] = observation(kind: kind, for: instance) }
        var ref: DNSServiceRef?
        let code = DNSServiceResolve(
            &ref, 0, instance.interface, instance.name, instance.type, instance.domain,
            { ref, _, _, code, _, host, port, txtLength, txtRecord, context in
                guard let context, let ref else { return }
                let session = Unmanaged<DeviceBonjourBrowse>.fromOpaque(context).takeUnretainedValue()
                session.resolved(ref, code: code, host: host, port: port, txtLength: txtLength, txtRecord: txtRecord)
            },
            Unmanaged.passUnretained(self).toOpaque()
        )
        guard code == kDNSServiceErr_NoError, let ref else { return }
        resolvers[ref] = instance
        if DNSServiceSetDispatchQueue(ref, queue) != kDNSServiceErr_NoError {
            resolvers.removeValue(forKey: ref)
            DNSServiceRefDeallocate(ref)
        }
    }

    private func resolved(
        _ ref: DNSServiceRef,
        code: DNSServiceErrorType,
        host: UnsafePointer<CChar>?,
        port: UInt16,
        txtLength: UInt16,
        txtRecord: UnsafePointer<UInt8>?
    ) {
        guard let instance = resolvers.removeValue(forKey: ref) else { return }
        defer { DNSServiceRefDeallocate(ref) }
        guard code == kDNSServiceErr_NoError, let host else { return }
        let target = String(cString: host)
        let address = target.isEmpty || target == "." ? nil : target
        let port = Int(UInt16(bigEndian: port))
        guard let kind else {
            if let client, let address {
                advertised[instance] = client.advertisedAddress(address, port: port)
            }
            return
        }
        entries[instance] = observation(
            kind: kind, for: instance,
            host: address,
            port: port == 0 ? nil : port,
            model: Self.txtValue("model", length: txtLength, record: txtRecord),
            deviceID: Self.txtValue("deviceid", length: txtLength, record: txtRecord)
        )
    }

    private func observation(
        kind: DeviceServiceKind, for instance: Instance,
        host: String? = nil,
        port: Int? = nil,
        model: String? = nil,
        deviceID: String? = nil
    ) -> DeviceObservation {
        let evidence = kind == .airplay ? Self.airPlayEvidence(deviceID) : []
        return DeviceObservation(
            kind: kind, name: instance.name, host: host, port: port, model: model,
            evidence: evidence, source: instance.source, observedAt: Date(), discoveryInstance: instance.locator
        )
    }

    private static func txtValue(_ key: String, length: UInt16, record: UnsafePointer<UInt8>?) -> String? {
        guard let record, length > 0 else { return nil }
        var valueLength: UInt8 = 0
        guard let bytes = TXTRecordGetValuePtr(length, record, key, &valueLength), valueLength > 0,
              let value = String(data: Data(bytes: bytes, count: Int(valueLength)), encoding: .utf8) else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func airPlayEvidence(_ deviceID: String?) -> [DeviceIdentityEvidence] {
        guard let identifier = deviceID?.uppercased() else { return [] }
        let octets = identifier.split(separator: ":", omittingEmptySubsequences: false)
        guard octets.count == 6, octets.allSatisfy({ $0.count == 2 && $0.allSatisfy(\.isHexDigit) }),
              identifier != "00:00:00:00:00:00", identifier != "FF:FF:FF:FF:FF:FF" else { return [] }
        return [DeviceIdentityEvidence(kind: "airplay.deviceid", value: identifier)]
    }

    private func finish(code: DNSServiceErrorType? = nil) {
        guard let continuation else { return }
        self.continuation = nil
        if let browser {
            DNSServiceRefDeallocate(browser)
            self.browser = nil
        }
        resolvers.keys.forEach(DNSServiceRefDeallocate)
        resolvers.removeAll()

        if cancelled {
            continuation.resume(throwing: CancellationError())
            return
        }

        let service = client?.name ?? (kind == .airplay ? "AirPlay" : "SSH")
        let issue: String?
        switch code.map(Int.init) {
        case kDNSServiceErr_PolicyDenied, kDNSServiceErr_NoAuth:
            issue = DeviceDiscovery.message(
                "devices.discovery.permissionDenied",
                "Local network access for %@ is restricted. Allow Blocks in System Settings → Privacy & Security → Local Network and refresh.",
                service
            )
        case let code?:
            issue = DeviceDiscovery.message(
                "devices.discovery.unavailable", "%@ discovery was unavailable (Bonjour error %d).", service, Int32(code)
            )
        case nil where entries.values.contains(where: { $0.host == nil || $0.port == nil }):
            issue = DeviceDiscovery.message(
                "devices.discovery.resolveIncomplete", "Some %@ service details could not be resolved.", service
            )
        case nil:
            issue = nil
        }
        let loopback = if_nametoindex("lo0")
        let observations = entries.filter { instance, entry in
            guard entry.host != nil, entry.port != nil else { return true }
            // A local advertisement can appear on loopback and the LAN. On two LAN links,
            // collapse duplicates only when the receiver provides the same stable identity.
            return !entries.contains { other, candidate in
                let preferOther = other.interface != loopback &&
                    (instance.interface == loopback || (!entry.evidence.isEmpty && other.interface < instance.interface))
                return preferOther && instance.name == other.name && instance.source == other.source
                    && entry.host == candidate.host && entry.port == candidate.port
                    && entry.model == candidate.model && entry.evidence == candidate.evidence
            }
        }.values.sorted { ($0.name, $0.id) < ($1.name, $1.id) }
        continuation.resume(returning: Result(kind: kind, targets: Set(advertised.values).sorted(), observations: observations, issue: issue))
    }
}

extension LinkMethod {
    var bonjourType: String? {
        switch self {
        case .vnc: "_rfb._tcp"
        case .smb: "_smb._tcp"
        case .webdav: "_webdavs._tcp"
        case .sftp: "_sftp-ssh._tcp"
        default: nil
        }
    }

    /// Ignore arbitrary TXT parameters. Never treat a service label as an authenticated identity.
    func advertisedAddress(_ host: String, port: Int) -> String? {
        guard bonjourType != nil, (1...65535).contains(port) else { return nil }
        let base = host.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
        guard !base.isEmpty, base.unicodeScalars.allSatisfy({
            CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-")).contains($0)
        }) else { return nil }
        let target = base + ":" + String(port)
        guard LinkDestination.url(method: self, address: target + (mountable ? "/check" : "")) != nil else { return nil }
        return target + (mountable ? "/" : "")
    }
}
