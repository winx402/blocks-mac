import Darwin
import Foundation

struct DeviceSSHLogin {
    func verify(_ observation: DeviceObservation, credentials: DeviceSSHCredentials) async throws {
        try Task.checkCancellation()
        guard !credentials.username.isEmpty, !credentials.username.hasPrefix("-"),
              !credentials.username.contains(where: { $0.isWhitespace }),
              credentials.username.unicodeScalars.allSatisfy({
                  $0.properties.generalCategory != .control && $0.properties.generalCategory != .format
              }) else { throw DeviceSSHLoginError.invalidUsername }

        var environment = ["LC_ALL": "C", "SSH_ASKPASS_REQUIRE": "never"]
        let keyFile: URL?
        let secret: String?
        var authenticationOptions: [String]
        switch credentials.method {
        case .password:
            guard !credentials.secret.isEmpty else { throw DeviceSSHLoginError.invalidSecret }
            keyFile = nil
            secret = credentials.secret
            environment["BLOCKS_SSH_ASKPASS_METHOD"] = "password"
            authenticationOptions = [
                "PreferredAuthentications=password", "PasswordAuthentication=yes", "PubkeyAuthentication=no",
                "IdentityAgent=none", "IdentityFile=none", "BatchMode=no"
            ]
        case .agent:
            guard let agent = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"], !agent.isEmpty else {
                throw DeviceSSHLoginError.agentUnavailable
            }
            keyFile = nil
            secret = nil
            environment["SSH_AUTH_SOCK"] = agent
            authenticationOptions = [
                "PreferredAuthentications=publickey", "PasswordAuthentication=no", "PubkeyAuthentication=yes",
                "IdentityAgent=SSH_AUTH_SOCK", "IdentityFile=none", "IdentitiesOnly=no", "BatchMode=yes"
            ]
        case .privateKey:
            let path = (credentials.privateKeyPath as NSString).expandingTildeInPath
            guard path.hasPrefix("/"), !path.utf8.contains(0) else { throw DeviceSSHLoginError.privateKeyUnavailable }
            let selected = URL(fileURLWithPath: path)
            let attributes = try? selected.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey])
            guard attributes?.isRegularFile == true, FileManager.default.isReadableFile(atPath: path) else {
                throw DeviceSSHLoginError.privateKeyUnavailable
            }
            keyFile = selected
            secret = credentials.secret.isEmpty ? nil : credentials.secret
            environment["BLOCKS_SSH_ASKPASS_METHOD"] = "privateKey"
            authenticationOptions = [
                "PreferredAuthentications=publickey", "PasswordAuthentication=no", "PubkeyAuthentication=yes",
                "IdentityAgent=none", "IdentitiesOnly=yes", "BatchMode=\(secret == nil ? "yes" : "no")"
            ]
        }
        if let secret, secret.utf8.count > 1023 || secret.utf8.contains(where: { $0 == 0 || $0 == 10 || $0 == 13 }) {
            throw DeviceSSHLoginError.invalidSecret
        }

        let target = try await DeviceDiscovery().pinnedSSHTarget(for: observation)
        try Task.checkCancellation()
        let directory = try Self.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let knownHosts = directory.appendingPathComponent("known_hosts")
        let knownHostsContent = target.keys.map { "blocks-device \($0.algorithm) \($0.publicKey)\n" }.joined()
        try Self.createFile(knownHosts, content: knownHostsContent, permissions: 0o600)
        environment["BLOCKS_SSH_KNOWN_HOSTS"] = knownHosts.path
        if let keyFile {
            let identity = directory.appendingPathComponent("identity")
            // The link lets SSH open exactly the selected path without interpreting its characters as config tokens.
            do {
                try FileManager.default.createSymbolicLink(at: identity, withDestinationURL: keyFile)
            } catch {
                throw DeviceSSHLoginError.privateKeyUnavailable
            }
            environment["BLOCKS_SSH_IDENTITY"] = identity.path
            authenticationOptions.append("IdentityFile=${BLOCKS_SSH_IDENTITY}")
        }

        let replySocket = directory.appendingPathComponent("reply")
        if secret != nil {
            guard let askpass = Bundle.main.url(forResource: "BlocksSSHAskPass", withExtension: "sh"),
                  FileManager.default.isExecutableFile(atPath: askpass.path) else {
                throw DeviceSSHLoginError.unavailable
            }
            environment["BLOCKS_SSH_REPLY"] = replySocket.path
            environment["SSH_ASKPASS"] = askpass.path
            environment["SSH_ASKPASS_REQUIRE"] = "force"
        }

        let hostKeyAlgorithms = target.keys.flatMap { key in
            key.algorithm == "ssh-rsa" ? ["rsa-sha2-512", "rsa-sha2-256"] : [key.algorithm]
        }
        let options = [
            "IgnoreUnknown=UseKeychain", "UseKeychain=no", "AddKeysToAgent=no",
            "StrictHostKeyChecking=yes", "GlobalKnownHostsFile=/dev/null", "UserKnownHostsFile=${BLOCKS_SSH_KNOWN_HOSTS}",
            "HostKeyAlias=blocks-device", "HostKeyAlgorithms=\(Set(hostKeyAlgorithms).sorted().joined(separator: ","))",
            "VerifyHostKeyDNS=no", "CheckHostIP=no", "UpdateHostKeys=no",
            "CanonicalizeHostname=no", "ProxyCommand=none", "ProxyJump=none", "PermitLocalCommand=no",
            "ControlMaster=no", "ControlPersist=no", "ClearAllForwardings=yes",
            "ForwardAgent=no", "ForwardX11=no", "Tunnel=no",
            "KbdInteractiveAuthentication=no", "GSSAPIAuthentication=no", "HostbasedAuthentication=no",
            "NumberOfPasswordPrompts=1", "EnableEscapeCommandline=no", "ConnectTimeout=5", "ConnectionAttempts=1"
        ] + authenticationOptions
        let arguments = ["-F", "/dev/null", "-S", "none", "-n", "-T", "-l", credentials.username, "-p", String(target.port)]
            + options.map { "-o\($0)" }
            + ["--", target.address, "true"]
        try await DeviceSSHLoginProcess().run(arguments: arguments, environment: environment, secret: secret, replySocket: replySocket)
        try Task.checkCancellation()
    }

    private static func makeTemporaryDirectory() throws -> URL {
        var template = FileManager.default.temporaryDirectory.appendingPathComponent("blocks-ssh.XXXXXX").path.utf8CString
        let path = template.withUnsafeMutableBufferPointer { buffer in
            mkdtemp(buffer.baseAddress).map { String(cString: $0) }
        }
        guard let path else { throw DeviceSSHLoginError.unavailable }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    private static func createFile(_ url: URL, content: String, permissions: Int) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: Data(content.utf8), attributes: [
            .posixPermissions: permissions
        ]) else { throw DeviceSSHLoginError.unavailable }
    }
}

enum DeviceSSHLoginError: LocalizedError, Equatable {
    case invalidUsername
    case invalidSecret
    case privateKeyUnavailable
    case agentUnavailable
    case missingHostKey
    case hostKeyChanged
    case unavailable
    case timeout
    case failed

    var errorDescription: String? {
        let key: String
        let fallback: String
        switch self {
        case .invalidUsername:
            key = "invalidUsername"
            fallback = "Enter a valid SSH username."
        case .invalidSecret:
            key = "invalidSecret"
            fallback = "Enter a password or passphrase of up to 1,023 UTF-8 bytes on one line."
        case .privateKeyUnavailable:
            key = "privateKeyUnavailable"
            fallback = "Select a readable SSH private key file."
        case .agentUnavailable:
            key = "agentUnavailable"
            fallback = "Blocks could not find your SSH agent. Start the agent and make its socket available to Blocks."
        case .missingHostKey:
            key = "missingHostKey"
            fallback = "Check the SSH host key before verifying login."
        case .hostKeyChanged:
            key = "hostKeyChanged"
            fallback = "The SSH host key differs from the one you checked. Verify the device's identity and check its key again."
        case .unavailable:
            key = "unavailable"
            fallback = "Blocks could not start the SSH login check."
        case .timeout:
            key = "timeout"
            fallback = "The SSH login check timed out."
        case .failed:
            key = "failed"
            fallback = "SSH login verification failed. Check the credentials and whether this account can run SSH commands."
        }
        return DeviceDiscovery.message("devices.ssh.login.\(key)", fallback)
    }
}

/// Owns the SSH child and its one-response askpass socket on a single queue.
private final class DeviceSSHLoginProcess: @unchecked Sendable {
    private let queue = DispatchQueue(label: "blocks.devices.ssh-login")
    private let process = Process()
    private var continuation: CheckedContinuation<Void, Error>?
    private var reader: DispatchSourceRead?
    private var secret: [UInt8]?
    private var cancelled = false

    func run(arguments: [String], environment: [String: String], secret: String?, replySocket: URL) async throws {
        try Task.checkCancellation()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                queue.async {
                    guard !self.cancelled else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    self.continuation = continuation
                    self.start(arguments: arguments, environment: environment, secret: secret, replySocket: replySocket)
                }
            }
        } onCancel: {
            queue.async {
                self.cancelled = true
                self.finish(.failure(CancellationError()))
            }
        }
    }

    private func start(arguments: [String], environment: [String: String], secret: String?, replySocket: URL) {
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = arguments
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [weak self] child in
            let succeeded = child.terminationReason == .exit && child.terminationStatus == 0
            self?.queue.async { [weak self] in
                self?.finish(succeeded ? .success(()) : .failure(DeviceSSHLoginError.failed))
            }
        }

        do {
            if let secret {
                self.secret = Array(secret.utf8)
                try startListening(at: replySocket)
            }
            try process.run()
        } catch {
            finish(.failure(DeviceSSHLoginError.unavailable))
            return
        }
        queue.asyncAfter(deadline: .now() + 10) { [weak self] in
            self?.finish(.failure(DeviceSSHLoginError.timeout))
        }
    }

    private func startListening(at url: URL) throws {
        var address = sockaddr_un()
        var path = url.path.utf8CString
        guard path.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw DeviceSSHLoginError.unavailable }
        withUnsafeMutableBytes(of: &address.sun_path) { destination in
            path.withUnsafeMutableBytes { destination.copyBytes(from: $0) }
        }
        address.sun_family = sa_family_t(AF_UNIX)
        let addressSize = socklen_t(MemoryLayout<sockaddr_un>.size)
        address.sun_len = UInt8(addressSize)

        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listener >= 0 else { throw DeviceSSHLoginError.unavailable }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listener, $0, addressSize) == 0
            }
        }
        guard bound, fcntl(listener, F_SETFD, FD_CLOEXEC) == 0,
              fcntl(listener, F_SETFL, O_NONBLOCK) == 0, listen(listener, 1) == 0 else {
            close(listener)
            throw DeviceSSHLoginError.unavailable
        }

        let reader = DispatchSource.makeReadSource(fileDescriptor: listener, queue: queue)
        reader.setEventHandler { [weak self] in self?.reply(to: listener) }
        reader.setCancelHandler { close(listener) }
        self.reader = reader
        reader.activate()
    }

    private func reply(to listener: Int32) {
        let client = accept(listener, nil, nil)
        guard client >= 0 else { return }
        defer { close(client) }
        // Only a direct child of the SSH process can take the single response.
        guard isAskpassClient(client), var response = secret else { return }
        secret = nil
        reader?.cancel()
        reader = nil
        defer { response.withUnsafeMutableBytes { _ = memset_s($0.baseAddress, $0.count, 0, $0.count) } }

        guard fcntl(client, F_SETFD, FD_CLOEXEC) == 0, fcntl(client, F_SETFL, O_NONBLOCK) == 0,
              fcntl(client, F_SETNOSIGPIPE, 1) == 0,
              response.withUnsafeBytes({ send(client, $0.baseAddress, $0.count, 0) }) == response.count else {
            finish(.failure(DeviceSSHLoginError.unavailable))
            return
        }
    }

    private func isAskpassClient(_ client: Int32) -> Bool {
        var pid: pid_t = 0
        var size = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(client, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0, pid > 0 else { return false }
        var peer = proc_bsdinfo()
        let length = Int32(MemoryLayout<proc_bsdinfo>.size)
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &peer, length) == length
            && peer.pbi_ppid == UInt32(process.processIdentifier)
    }

    private func finish(_ result: Result<Void, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        process.terminationHandler = nil
        reader?.cancel()
        reader = nil
        secret?.withUnsafeMutableBytes { _ = memset_s($0.baseAddress, $0.count, 0, $0.count) }
        secret = nil
        if process.isRunning {
            process.terminate()
            queue.asyncAfter(deadline: .now() + 1) { [process] in
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }
        continuation.resume(with: result)
    }
}
