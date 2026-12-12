import Darwin
import Foundation

/// Only an explicitly selected local alias may use the system SSH configuration.
struct DeviceSSHConfiguredRoute {
    let alias: String
    private let config: DeviceSSHResolvedConfig

    init(_ config: DeviceSSHResolvedConfig) throws {
        guard config.usesConfiguredRoute, let alias = config.alias,
              (try? DeviceDiscovery.sshHost(alias)) == alias else {
            throw DeviceSSHProbeError.configuredRouteFailed
        }
        guard (1...65535).contains(config.port) else { throw DeviceSSHProbeError.invalidPort }
        self.alias = alias
        self.config = config
    }

    var environment: [String: String] {
        // A proxy or jump client may rely on the user's PATH or SSH agent.
        var result = ProcessInfo.processInfo.environment
        // Finder-launched apps often inherit only the system directories.
        var paths = (result["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":").map(String.init)
        for path in ["/opt/homebrew/bin", "/usr/local/bin", FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin").path]
            where !paths.contains(path) {
            paths.append(path)
        }
        result["PATH"] = paths.joined(separator: ":")
        result["LC_ALL"] = "C"
        result["SSH_ASKPASS_REQUIRE"] = "never"
        result.removeValue(forKey: "SSH_ASKPASS_PROMPT")
        result.removeValue(forKey: "BLOCKS_SSH_REPLY")
        result.removeValue(forKey: "BLOCKS_SSH_KNOWN_HOSTS")
        result.removeValue(forKey: "BLOCKS_SSH_CONFIGURED_ROUTE")
        return result
    }

    func arguments(username: String?, options: [String], usePrivateKnownHosts: Bool = true) throws -> [String] {
        var arguments = ["-S", "none", "-n", "-T", "-p", String(config.port)]
        if let file = config.configFile {
            guard file.isFileURL, file.path.hasPrefix("/"), !file.path.utf8.contains(0) else {
                throw DeviceSSHProbeError.configuredRouteFailed
            }
            let defaultConfig = getpwuid(getuid())?.pointee.pw_dir.map { String(cString: $0) + "/.ssh/config" }
            if file.standardizedFileURL.path != defaultConfig {
                arguments += ["-F", file.path]
            }
        }
        if let username {
            // A configured ProxyCommand can expand %r into a shell argument.
            guard !username.isEmpty, !username.hasPrefix("-"), username.utf8.allSatisfy({ byte in
                switch byte {
                case 43, 45...46, 48...57, 64...90, 95, 97...122: true
                default: false
                }
            }) else { throw DeviceSSHLoginError.invalidUsername }
            arguments += ["-l", username]
        }
        let restrictedOptions = [
            "IgnoreUnknown=UseKeychain", "AddKeysToAgent=no",
            "KnownHostsCommand=none", "VerifyHostKeyDNS=no", "CheckHostIP=no", "UpdateHostKeys=no",
            "HashKnownHosts=no", "CanonicalizeHostname=no", "PermitLocalCommand=no", "RemoteCommand=none",
            "ControlMaster=no", "ControlPersist=no", "ClearAllForwardings=yes",
            "ForwardAgent=no", "ForwardX11=no", "Tunnel=no", "ForkAfterAuthentication=no",
            "KbdInteractiveAuthentication=no", "GSSAPIAuthentication=no", "HostbasedAuthentication=no",
            "NumberOfPasswordPrompts=1", "EnableEscapeCommandline=no", "EscapeChar=none",
            "ConnectTimeout=5", "ConnectionAttempts=1"
        ]
        let knownHostsOptions = usePrivateKnownHosts
            ? ["GlobalKnownHostsFile=/dev/null", "UserKnownHostsFile=${BLOCKS_SSH_KNOWN_HOSTS}"] : []
        return arguments + (restrictedOptions + knownHostsOptions + options).map { "-o\($0)" }
    }

    func pinnedTarget(for observation: DeviceObservation, username: String?, timeout: TimeInterval) async throws -> DeviceSSHVerifiedTarget {
        guard observation.kind == .ssh, observation.host != nil, observation.port != nil else {
            throw DeviceSSHProbeError.missingAddress
        }
        return try await target(username: username, timeout: timeout,
                                matching: Set(observation.evidence.filter { $0.kind.hasPrefix("ssh.") }))
    }

    func target(username: String?, timeout: TimeInterval, matching expected: Set<DeviceIdentityEvidence>?) async throws -> DeviceSSHVerifiedTarget {
        try Task.checkCancellation()
        let supported = DeviceSSHHostKey.supportedAlgorithms
        let expectedAlgorithms = supported.filter { algorithm in
            expected?.contains { $0.kind == "ssh.\(algorithm)" } == true
        }
        if expected != nil, expectedAlgorithms.isEmpty { throw DeviceSSHLoginError.missingHostKey }

        // A server may expose multiple host keys. Try each saved algorithm before declaring
        // a mismatch, then check other algorithms if every saved type disappeared.
        let remainingAlgorithms = supported.filter { !expectedAlgorithms.contains($0) }
        var offers = expectedAlgorithms.map { [$0] }
        if !remainingAlgorithms.isEmpty { offers.append(remainingAlgorithms) }
        let deadline = DispatchTime.now() + timeout
        var sawDifferentKey = false
        for algorithms in offers {
            if sawDifferentKey, algorithms == remainingAlgorithms { break }
            let keys: [DeviceSSHHostKey]
            do {
                keys = try await probe(username: username ?? config.username, algorithms: algorithms, deadline: deadline)
            } catch DeviceSSHProbeError.noKeys {
                continue
            }
            let matching = expected.map { values in keys.filter { values.contains($0.evidence) } } ?? keys
            if !matching.isEmpty {
                return DeviceSSHVerifiedTarget(address: config.host, port: config.port, keys: matching)
            }
            sawDifferentKey = true
        }
        if sawDifferentKey { throw DeviceSSHLoginError.hostKeyChanged }
        throw DeviceSSHProbeError.noKeys
    }

    private func probe(username: String?, algorithms: [String], deadline: DispatchTime) async throws -> [DeviceSSHHostKey] {
        let directory = try DeviceSSHLogin.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let knownHosts = directory.appendingPathComponent("known_hosts")
        try DeviceSSHLogin.createFile(knownHosts, content: "", permissions: 0o600)
        var environment = self.environment
        environment["BLOCKS_SSH_KNOWN_HOSTS"] = knownHosts.path

        let offered = algorithms.flatMap(DeviceSSHHostKey.negotiationAlgorithms(for:))
        let probeOptions = [
            "BatchMode=yes", "SessionType=none",
            "PreferredAuthentications=none", "PasswordAuthentication=no", "PubkeyAuthentication=no",
            "IdentityFile=none", "UseKeychain=no",
            "HostKeyAlgorithms=\(offered.joined(separator: ","))", "FingerprintHash=sha256", "LogLevel=DEBUG1"
        ]

        // Honor any existing local trust first, with both the user's and system's files read-only.
        let trust = try arguments(username: username, options: probeOptions + ["StrictHostKeyChecking=yes"],
                                  usePrivateKnownHosts: false)
        let fingerprint = try await DeviceSSHLoginProcess().run(
            arguments: trust + ["--", alias], environment: self.environment, reply: nil,
            replySocket: directory.appendingPathComponent("trust"), useKeychain: false,
            operation: .hostKeyProbe(timeout: try remainingTime(until: deadline), allowsUnknownHost: true)
        )

        // Accept the public key only into the disposable file, then require the same key
        // from a completed key exchange. Neither invocation uses target credentials.
        let capture = try arguments(username: username, options: probeOptions + ["StrictHostKeyChecking=accept-new"])
        _ = try await DeviceSSHLoginProcess().run(
            arguments: capture + ["--", alias], environment: environment, reply: nil,
            replySocket: directory.appendingPathComponent("probe"), useKeychain: false,
            operation: .hostKeyProbe(timeout: try remainingTime(until: deadline), allowsUnknownHost: false)
        )
        try Task.checkCancellation()
        let keys = DeviceSSHHostKey.parse(try String(contentsOf: knownHosts, encoding: .utf8))
        guard !keys.isEmpty else { throw DeviceSSHProbeError.noKeys }
        let consistent = keys.filter { $0.evidence.value == fingerprint }
        guard !consistent.isEmpty else { throw DeviceSSHLoginError.hostKeyChanged }
        return consistent
    }

    private func remainingTime(until deadline: DispatchTime) throws -> TimeInterval {
        let now = DispatchTime.now()
        guard now < deadline else { throw DeviceSSHProbeError.timeout }
        return Double(deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000_000
    }
}
