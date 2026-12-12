import CryptoKit
import Darwin
import dnssd
import Foundation

extension DeviceDiscovery {
    func probeConfiguredSSH(
        _ config: DeviceSSHResolvedConfig,
        matching expected: Set<DeviceIdentityEvidence>? = nil
    ) async throws -> DeviceObservation {
        let route = try DeviceSSHConfiguredRoute(config)
        let target = try await route.target(username: nil, timeout: sshTimeout, matching: expected)
        return DeviceObservation(
            kind: .ssh,
            name: route.alias,
            host: target.address,
            port: target.port,
            model: nil,
            evidence: target.keys.map(\.evidence),
            source: "ssh-config",
            observedAt: Date()
        )
    }

    func probeSSH(host: String, port: Int = 22) async throws -> DeviceObservation {
        let host = try Self.sshHost(host)
        return try await probeSSH(
            DeviceObservation(
                kind: .ssh,
                name: host,
                host: host,
                port: port,
                model: nil,
                evidence: [],
                source: "manual",
                observedAt: Date()
            )
        )
    }

    func probeSSH(_ observation: DeviceObservation) async throws -> DeviceObservation {
        try Task.checkCancellation()
        guard observation.kind == .ssh, let address = observation.host, let port = observation.port else {
            throw DeviceSSHProbeError.missingAddress
        }
        let host = try Self.sshHost(address)
        guard (1...65535).contains(port) else { throw DeviceSSHProbeError.invalidPort }
        let target = try await sshTarget(host: host, port: port, observation: observation)

        return DeviceObservation(
            kind: .ssh,
            name: observation.name,
            host: host,
            port: port,
            model: observation.model,
            evidence: Array(Set(target.keys.map(\.evidence))).sorted { ($0.kind, $0.value) < ($1.kind, $1.value) },
            source: observation.source,
            observedAt: Date(),
            discoveryInstance: observation.discoveryInstance
        )
    }

    func pinnedSSHTarget(for observation: DeviceObservation) async throws -> DeviceSSHVerifiedTarget {
        try Task.checkCancellation()
        guard observation.kind == .ssh, let address = observation.host, let port = observation.port else {
            throw DeviceSSHProbeError.missingAddress
        }
        let host = try Self.sshHost(address)
        guard (1...65535).contains(port) else { throw DeviceSSHProbeError.invalidPort }
        let expected = Set(observation.evidence.filter { $0.kind.hasPrefix("ssh.") })
        guard !expected.isEmpty else { throw DeviceSSHLoginError.missingHostKey }
        return try await sshTarget(host: host, port: port, observation: observation, matching: expected)
    }

    private func sshTarget(
        host: String,
        port: Int,
        observation: DeviceObservation,
        matching expected: Set<DeviceIdentityEvidence>? = nil
    ) async throws -> DeviceSSHVerifiedTarget {
        let deadline = DispatchTime.now() + sshTimeout
        var ipv4 = in_addr()
        let addresses: [String]
        if host.contains(":") || inet_pton(AF_INET, host, &ipv4) == 1 {
            addresses = [host]
        } else {
            let interface = observation.discoveryInstance.flatMap {
                $0.split(separator: "/", maxSplits: 3).dropFirst(2).first.flatMap { UInt32($0) }
            } ?? 0
            addresses = try await DeviceSSHHostLookup().run(
                host: host, interface: interface, timeout: min(2, sshTimeout)
            )
        }

        // Each exchange uses one numeric address, so DNS cannot mix keys from different hosts.
        let candidates = Array(addresses.prefix(4))
        var failure = DeviceSSHProbeError.noKeys
        var sawDifferentKey = false
        for (index, address) in candidates.enumerated() {
            try Task.checkCancellation()
            let now = DispatchTime.now()
            guard now < deadline else {
                failure = .timeout
                break
            }
            let remaining = Double(deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000_000
            let timeout = remaining / Double(candidates.count - index)
            do {
                let output = try await DeviceSSHKeyScan().run(host: address, port: port, timeout: timeout)
                try Task.checkCancellation()
                let keys = DeviceSSHHostKey.parse(output.keys)
                let matchingKeys = expected.map { expected in keys.filter { expected.contains($0.evidence) } } ?? keys
                if !matchingKeys.isEmpty {
                    return DeviceSSHVerifiedTarget(address: address, port: port, keys: matchingKeys)
                }
                sawDifferentKey = sawDifferentKey || !keys.isEmpty
                let diagnostic = output.diagnostics.lowercased()
                if diagnostic.contains("connection refused") {
                    failure = .refused
                } else if diagnostic.contains("timed out") {
                    failure = .timeout
                }
            } catch let error as DeviceSSHProbeError where error == .timeout {
                failure = error
            }
        }
        if sawDifferentKey { throw DeviceSSHLoginError.hostKeyChanged }
        throw failure
    }

    static func sshHost(_ input: String) throws -> String {
        guard let first = input.firstIndex(where: { !$0.isWhitespace }),
              let last = input.lastIndex(where: { !$0.isWhitespace }) else {
            throw DeviceSSHProbeError.invalidHost
        }
        let host = String(input[first...last])
        guard host.unicodeScalars.allSatisfy({
            $0.properties.generalCategory != .control && $0.properties.generalCategory != .format
        }) else { throw DeviceSSHProbeError.invalidHost }

        let address = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        if address.utf8.contains(58) {
            let pieces = address.split(separator: "%", omittingEmptySubsequences: false)
            var buffer = in6_addr()
            guard let literal = pieces.first, Darwin.inet_pton(AF_INET6, String(literal), &buffer) == 1,
                  pieces.count == 1 || (pieces.count == 2 && Self.validHostLabel(pieces[1])) else {
                throw DeviceSSHProbeError.invalidHost
            }
            return address
        }

        // Validate ASCII input directly. Only internationalized names require IDNA conversion.
        guard host == address else { throw DeviceSSHProbeError.invalidHost }
        let dnsName: String
        if host.utf8.allSatisfy({ $0 < 128 }) {
            dnsName = host
        } else {
            var components = URLComponents()
            components.host = host
            guard let encoded = components.encodedHost else { throw DeviceSSHProbeError.invalidHost }
            dnsName = encoded
        }
        let suffixless = dnsName.hasSuffix(".") ? dnsName.dropLast() : dnsName[...]
        let labels = suffixless.split(separator: ".", omittingEmptySubsequences: false)
        // Accept only one DNS name or IPv4 address. Lists, paths, CIDRs and URI syntax are invalid.
        guard !labels.isEmpty, suffixless.utf8.count <= 253, labels.allSatisfy(Self.validHostLabel) else {
            throw DeviceSSHProbeError.invalidHost
        }
        return dnsName
    }

    private static func validHostLabel(_ label: Substring) -> Bool {
        guard (1...63).contains(label.utf8.count), label.first != "-", label.last != "-" else { return false }
        return label.utf8.allSatisfy { byte in
            switch byte {
            case 48...57, 65...90, 97...122, 45, 95: true
            default: false
            }
        }
    }

    static func sshFingerprints(_ output: String) -> [DeviceIdentityEvidence] {
        Array(Set(DeviceSSHHostKey.parse(output).map(\.evidence))).sorted { ($0.kind, $0.value) < ($1.kind, $1.value) }
    }
}

struct DeviceSSHVerifiedTarget: Sendable {
    let address: String
    let port: Int
    let keys: [DeviceSSHHostKey]
}

struct DeviceSSHHostKey: Hashable, Sendable {
    let algorithm: String
    let publicKey: String
    let evidence: DeviceIdentityEvidence

    static let supportedAlgorithms = [
        "ssh-ed25519", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521", "ssh-rsa"
    ]

    static func negotiationAlgorithms(for algorithm: String) -> [String] {
        algorithm == "ssh-rsa" ? ["rsa-sha2-512", "rsa-sha2-256"] : [algorithm]
    }

    static func parse(_ output: String) -> [Self] {
        var keys: Set<Self> = []
        for line in output.split(whereSeparator: \.isNewline) where !line.hasPrefix("#") {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count == 3, supportedAlgorithms.contains(String(fields[1])),
                  let key = Data(base64Encoded: String(fields[2])),
                  key.starts(with: [0, 0, 0, UInt8(fields[1].utf8.count)] + Array(fields[1].utf8)),
                  key.count > 4 + fields[1].utf8.count else { continue }
            let digest = Data(SHA256.hash(data: key)).base64EncodedString()
                .trimmingCharacters(in: CharacterSet(charactersIn: "="))
            keys.insert(Self(
                algorithm: String(fields[1]),
                publicKey: key.base64EncodedString(),
                evidence: DeviceIdentityEvidence(kind: "ssh.\(fields[1])", value: "SHA256:\(digest)")
            ))
        }
        return keys.sorted { ($0.algorithm, $0.publicKey) < ($1.algorithm, $1.publicKey) }
    }
}

enum DeviceSSHProbeError: LocalizedError, Equatable {
    case invalidHost
    case invalidPort
    case missingAddress
    case unavailable
    case timeout
    case resolveFailed
    case refused
    case noKeys
    case configuredRouteFailed

    var errorDescription: String? {
        let key: String
        let fallback: String
        switch self {
        case .invalidHost:
            key = "invalidHost"
            fallback = "Enter a single host name or IP address."
        case .invalidPort:
            key = "invalidPort"
            fallback = "Enter a port between 1 and 65535."
        case .missingAddress:
            key = "missingAddress"
            fallback = "The SSH service did not provide a host and port. Refresh or enter its address manually."
        case .unavailable:
            key = "unavailable"
            fallback = "Blocks could not start the SSH host key check."
        case .timeout:
            key = "timeout"
            fallback = "The SSH host key check timed out."
        case .resolveFailed:
            key = "resolveFailed"
            fallback = "The SSH host name could not be resolved."
        case .refused:
            key = "refused"
            fallback = "The SSH server refused the connection. Check the address and port."
        case .noKeys:
            key = "noKeys"
            fallback = "No supported SSH host key was received. Check that SSH is available at this address and port."
        case .configuredRouteFailed:
            key = "configuredRouteFailed"
            fallback = "Blocks could not check the host key through this SSH configuration. Verify that the alias and any jump hosts work in Terminal."
        }
        return DeviceDiscovery.message("devices.ssh.\(key)", fallback)
    }
}

/// Resolves the chosen name, scoped to the advertised link when applicable.
private final class DeviceSSHHostLookup: @unchecked Sendable {
    private let queue = DispatchQueue(label: "blocks.devices.ssh-dns")
    private var continuation: CheckedContinuation<[String], Error>?
    private var lookup: DNSServiceRef?
    private var addresses: [String] = []
    private var cancelled = false

    func run(host: String, interface: UInt32, timeout: TimeInterval) async throws -> [String] {
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    guard !self.cancelled else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    self.continuation = continuation
                    self.start(host: host, interface: interface, timeout: timeout)
                }
            }
        } onCancel: {
            queue.async {
                self.cancelled = true
                self.finish()
            }
        }
    }

    private func start(host: String, interface: UInt32, timeout: TimeInterval) {
        var ref: DNSServiceRef?
        let code = DNSServiceGetAddrInfo(
            &ref, 0, interface, UInt32(kDNSServiceProtocol_IPv4 | kDNSServiceProtocol_IPv6), host,
            { _, flags, interface, code, _, address, _, context in
                guard let context else { return }
                let query = Unmanaged<DeviceSSHHostLookup>.fromOpaque(context).takeUnretainedValue()
                if code == kDNSServiceErr_NoError, flags & UInt32(kDNSServiceFlagsAdd) != 0, let address {
                    query.receive(address, interface: interface)
                } else if code != kDNSServiceErr_NoError && code != kDNSServiceErr_NoSuchRecord {
                    query.finish()
                }
            },
            Unmanaged.passUnretained(self).toOpaque()
        )
        guard code == kDNSServiceErr_NoError, let ref else { finish(); return }
        lookup = ref
        guard DNSServiceSetDispatchQueue(ref, queue) == kDNSServiceErr_NoError else { finish(); return }
        queue.asyncAfter(deadline: .now() + timeout) { [weak self] in self?.finish() }
    }

    private func receive(_ address: UnsafePointer<sockaddr>, interface: UInt32) {
        var numericHost = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(
            address, socklen_t(address.pointee.sa_len), &numericHost,
            socklen_t(numericHost.count), nil, 0, NI_NUMERICHOST
        ) == 0 else { return }
        var host = String(cString: numericHost)
        if address.pointee.sa_family == AF_INET6 && interface != 0 && !host.contains("%") {
            let isLinkLocal = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                let bytes = $0.pointee.sin6_addr.__u6_addr.__u6_addr8
                return bytes.0 == 0xFE && bytes.1 & 0xC0 == 0x80
            }
            if isLinkLocal { host += "%\(interface)" }
        }
        guard !addresses.contains(host) else { return }
        addresses.append(host)
        if addresses.count == 1 {
            // Collect the other address family if its reply arrives shortly after the first.
            queue.asyncAfter(deadline: .now() + .milliseconds(200)) { [weak self] in self?.finish() }
        }
    }

    private func finish() {
        guard let continuation else { return }
        self.continuation = nil
        if let lookup {
            DNSServiceRefDeallocate(lookup)
            self.lookup = nil
        }
        if cancelled {
            continuation.resume(throwing: CancellationError())
        } else if addresses.isEmpty {
            continuation.resume(throwing: DeviceSSHProbeError.resolveFailed)
        } else {
            continuation.resume(returning: addresses)
        }
    }
}

/// Runs one targeted SSH key exchange. The output reader, deadline and cancellation share a queue.
private final class DeviceSSHKeyScan: @unchecked Sendable {
    struct Output: Sendable {
        let keys: String
        let diagnostics: String
    }

    private enum Stream: Hashable {
        case keys, diagnostics
    }

    private let queue = DispatchQueue(label: "blocks.devices.ssh-keyscan")
    private let process = Process()
    private let keys = Pipe()
    private let diagnostics = Pipe()
    private var readers: [Stream: DispatchSourceRead] = [:]
    private var output: [Stream: Data] = [:]
    private var continuation: CheckedContinuation<Output, Error>?
    private var exited = false
    private var cancelled = false

    func run(host: String, port: Int, timeout: TimeInterval) async throws -> Output {
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    guard !self.cancelled else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    self.continuation = continuation
                    self.start(host: host, port: port, timeout: timeout)
                }
            }
        } onCancel: {
            queue.async {
                self.cancelled = true
                self.finish(.failure(CancellationError()))
            }
        }
    }

    private func start(host: String, port: Int, timeout: TimeInterval) {
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keyscan")
        process.arguments = ["-v", "-T", String(Int(ceil(timeout)) + 1), "-p", String(port), "-t", "rsa,ecdsa,ed25519", "--", host]
        process.environment = ["LC_ALL": "C"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = keys
        process.standardError = diagnostics
        process.terminationHandler = { [weak self] _ in
            guard let self else { return }
            self.queue.async {
                self.exited = true
                self.completeIfFinished()
            }
        }

        guard startReading(keys, stream: .keys), startReading(diagnostics, stream: .diagnostics) else {
            finish(.failure(DeviceSSHProbeError.unavailable))
            return
        }
        do {
            try process.run()
        } catch {
            finish(.failure(DeviceSSHProbeError.unavailable))
            return
        }
        queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
            self?.finish(.failure(DeviceSSHProbeError.timeout))
        }
    }

    private func startReading(_ pipe: Pipe, stream: Stream) -> Bool {
        let handle = pipe.fileHandleForReading
        let descriptor = handle.fileDescriptor
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) >= 0 else { return false }
        let reader = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        reader.setEventHandler { [weak self] in self?.readOutput(descriptor, stream: stream) }
        reader.setCancelHandler { try? handle.close() }
        readers[stream] = reader
        reader.activate()
        return true
    }

    private func readOutput(_ descriptor: Int32, stream: Stream) {
        var bytes = [UInt8](repeating: 0, count: 4096)
        let count = Darwin.read(descriptor, &bytes, bytes.count)
        if count == 0 {
            readers.removeValue(forKey: stream)?.cancel()
            completeIfFinished()
        } else if count > 0, (output[stream]?.count ?? 0) + count <= 64 * 1024 {
            output[stream, default: Data()].append(contentsOf: bytes.prefix(count))
        } else if count > 0 || (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
            finish(.failure(DeviceSSHProbeError.noKeys))
        }
    }

    private func completeIfFinished() {
        guard readers.isEmpty, exited else { return }
        finish(.success(Output(
            keys: String(decoding: output[.keys] ?? Data(), as: UTF8.self),
            diagnostics: String(decoding: output[.diagnostics] ?? Data(), as: UTF8.self)
        )))
    }

    private func finish(_ result: Result<Output, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        process.terminationHandler = nil
        if process.isRunning {
            process.terminate()
            queue.asyncAfter(deadline: .now() + 1) { [process] in
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }
        readers.values.forEach { $0.cancel() }
        readers.removeAll()
        continuation.resume(with: result)
    }
}
