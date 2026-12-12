import Darwin
import Foundation

enum DeviceSSHChallenge: Equatable, Sendable {
    case password
    case passphrase(String)
}

struct DeviceSSHLogin {
    func verify(
        _ observation: DeviceObservation,
        credentials: DeviceSSHCredentials,
        prompt: (@Sendable (DeviceSSHChallenge) async throws -> String)? = nil
    ) async throws {
        try Task.checkCancellation()
        guard !credentials.username.isEmpty, !credentials.username.hasPrefix("-"),
              !credentials.username.contains(where: { $0.isWhitespace }),
              credentials.username.unicodeScalars.allSatisfy({
                  $0.properties.generalCategory != .control && $0.properties.generalCategory != .format
              }) else { throw DeviceSSHLoginError.invalidUsername }

        var environment = ["LC_ALL": "C", "SSH_ASKPASS_REQUIRE": "never"]
        let localEnvironment = ProcessInfo.processInfo.environment
        let identityFiles: [String]
        let reply: DeviceSSHChallengeReply?
        var useKeychain = false
        var authenticationOptions: [String]
        switch credentials.method {
        case .automatic:
            let configuration = credentials.configuration
            let agent = Self.agentPath(configuration?.identityAgent, environment: localEnvironment)
            if let agent { environment["BLOCKS_SSH_AGENT"] = agent }
            let savedKey = (credentials.privateKeyPath as NSString).expandingTildeInPath
            identityFiles = configuration?.identityFiles ?? (savedKey.isEmpty ? [] : [savedKey])
            reply = prompt
            useKeychain = configuration?.useKeychain == true
            authenticationOptions = [
                "PreferredAuthentications=publickey,password", "PasswordAuthentication=yes", "PubkeyAuthentication=yes",
                agent == nil ? "IdentityAgent=none" : "IdentityAgent=${BLOCKS_SSH_AGENT}",
                "IdentitiesOnly=\(configuration?.identitiesOnly == true ? "yes" : "no")"
            ]
        case .password:
            identityFiles = ["none"]
            reply = try Self.challengeReply(secret: credentials.secret, prompt: prompt)
            guard reply != nil else { throw DeviceSSHLoginError.invalidSecret }
            authenticationOptions = [
                "PreferredAuthentications=password", "PasswordAuthentication=yes", "PubkeyAuthentication=no",
                "IdentityAgent=none"
            ]
        case .agent:
            guard let agent = localEnvironment["SSH_AUTH_SOCK"], !agent.isEmpty else {
                throw DeviceSSHLoginError.agentUnavailable
            }
            identityFiles = ["none"]
            reply = nil
            environment["SSH_AUTH_SOCK"] = agent
            authenticationOptions = [
                "PreferredAuthentications=publickey", "PasswordAuthentication=no", "PubkeyAuthentication=yes",
                "IdentityAgent=SSH_AUTH_SOCK", "IdentitiesOnly=no"
            ]
        case .privateKey:
            let path = (credentials.privateKeyPath as NSString).expandingTildeInPath
            guard path.hasPrefix("/"), !path.utf8.contains(0) else { throw DeviceSSHLoginError.privateKeyUnavailable }
            let selected = URL(fileURLWithPath: path)
            let attributes = try? selected.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey])
            guard attributes?.isRegularFile == true, FileManager.default.isReadableFile(atPath: path) else {
                throw DeviceSSHLoginError.privateKeyUnavailable
            }
            identityFiles = [path]
            reply = try Self.challengeReply(secret: credentials.secret, prompt: prompt)
            authenticationOptions = [
                "PreferredAuthentications=publickey", "PasswordAuthentication=no", "PubkeyAuthentication=yes",
                "IdentityAgent=none", "IdentitiesOnly=yes"
            ]
        }
        authenticationOptions.append("BatchMode=\(reply == nil ? "yes" : "no")")
        for (index, path) in identityFiles.enumerated() {
            if path == "none" {
                authenticationOptions.append("IdentityFile=none")
            } else {
                guard path.hasPrefix("/"), !path.utf8.contains(0) else {
                    throw DeviceSSHLoginError.privateKeyUnavailable
                }
                // SSH expands this once, preserving path characters and discovering companion public keys.
                let variable = "BLOCKS_SSH_IDENTITY_\(index)"
                environment[variable] = path
                authenticationOptions.append("IdentityFile=${\(variable)}")
            }
        }

        let target = try await DeviceDiscovery().pinnedSSHTarget(for: observation)
        try Task.checkCancellation()
        let directory = try Self.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let knownHosts = directory.appendingPathComponent("known_hosts")
        let knownHostsContent = target.keys.map { "blocks-device \($0.algorithm) \($0.publicKey)\n" }.joined()
        try Self.createFile(knownHosts, content: knownHostsContent, permissions: 0o600)
        environment["BLOCKS_SSH_KNOWN_HOSTS"] = knownHosts.path
        if reply != nil {
            guard let askpass = Bundle.main.url(forResource: "BlocksSSHAskPass", withExtension: "sh"),
                  FileManager.default.isExecutableFile(atPath: askpass.path) else {
                throw DeviceSSHLoginError.unavailable
            }
            environment["SSH_ASKPASS"] = askpass.path
            environment["SSH_ASKPASS_REQUIRE"] = "force"
        }

        let hostKeyAlgorithms = target.keys.flatMap { key in
            key.algorithm == "ssh-rsa" ? ["rsa-sha2-512", "rsa-sha2-256"] : [key.algorithm]
        }
        let options = [
            "IgnoreUnknown=UseKeychain", "AddKeysToAgent=no",
            "StrictHostKeyChecking=yes", "GlobalKnownHostsFile=/dev/null", "UserKnownHostsFile=${BLOCKS_SSH_KNOWN_HOSTS}",
            "HostKeyAlias=blocks-device", "HostKeyAlgorithms=\(Set(hostKeyAlgorithms).sorted().joined(separator: ","))",
            "VerifyHostKeyDNS=no", "CheckHostIP=no", "UpdateHostKeys=no",
            "CanonicalizeHostname=no", "ProxyCommand=none", "ProxyJump=none", "PermitLocalCommand=no",
            "ControlMaster=no", "ControlPersist=no", "ClearAllForwardings=yes",
            "ForwardAgent=no", "ForwardX11=no", "Tunnel=no",
            "KbdInteractiveAuthentication=no", "GSSAPIAuthentication=no", "HostbasedAuthentication=no",
            "NumberOfPasswordPrompts=1", "EnableEscapeCommandline=no", "ConnectTimeout=5", "ConnectionAttempts=1",
            "LogLevel=FATAL"
        ] + authenticationOptions
        let arguments = ["-F", "/dev/null", "-S", "none", "-n", "-T", "-l", credentials.username, "-p", String(target.port)]
            + options.map { "-o\($0)" }

        func connect(useKeychain: Bool) async throws {
            let socket = directory.appendingPathComponent(useKeychain ? "keychain" : "reply")
            var childEnvironment = environment
            if reply != nil { childEnvironment["BLOCKS_SSH_REPLY"] = socket.path }
            do {
                try await DeviceSSHLoginProcess().run(
                    arguments: arguments + ["-oUseKeychain=\(useKeychain ? "yes" : "no")", "--", target.address, "true"],
                    environment: childEnvironment,
                    reply: reply,
                    replySocket: socket,
                    useKeychain: useKeychain,
                    address: target.address
                )
            } catch {
                try Task.checkCancellation()
                throw error
            }
        }

        do {
            try await connect(useKeychain: useKeychain)
        } catch is DeviceSSHKeychainNeedsInteraction {
            // Apple OpenSSH saves passphrases obtained through askpass when UseKeychain is enabled.
            try await connect(useKeychain: false)
        }
        try Task.checkCancellation()
    }

    private static func challengeReply(secret: String, prompt: DeviceSSHChallengeReply?) throws -> DeviceSSHChallengeReply? {
        guard !secret.isEmpty else { return prompt }
        guard validSecret(secret) else { throw DeviceSSHLoginError.invalidSecret }
        return { _ in secret }
    }

    fileprivate static func validSecret(_ secret: String) -> Bool {
        !secret.isEmpty && secret.utf8.count <= 1023 && !secret.utf8.contains { $0 == 0 || $0 == 10 || $0 == 13 }
    }

    private static func agentPath(_ setting: String?, environment: [String: String]) -> String? {
        let value = setting ?? "SSH_AUTH_SOCK"
        let path: String?
        switch value {
        case "none":
            return nil
        case "SSH_AUTH_SOCK":
            path = environment[value]
        default:
            if value.hasPrefix("${"), value.hasSuffix("}") {
                path = environment[String(value.dropFirst(2).dropLast())]
            } else if value.hasPrefix("$") {
                path = environment[String(value.dropFirst())]
            } else {
                path = (value as NSString).expandingTildeInPath
            }
        }
        guard let path, path.hasPrefix("/"), !path.utf8.contains(0) else { return nil }
        return path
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
    case authenticationFailed
    case failed

    static func processFailure(status: Int32?, diagnostic: Data?, address: String) -> Self {
        // OpenSSH also forwards a remote command's exit status, including 255.
        guard status == 255, let diagnostic, let output = String(data: diagnostic, encoding: .utf8),
              output.last == "\n" || output.last == "\r\n" else { return .failed }
        let fields = output.dropLast().split(separator: " ", omittingEmptySubsequences: false)
        guard fields.count == 4, fields[1] == "Permission", fields[2] == "denied" else { return .failed }
        let peerSuffix = "@\(address):"
        let peer = fields[0]
        let methods = fields[3]
        guard peer.hasSuffix(peerSuffix), peer.utf8.count > peerSuffix.utf8.count,
              peer.utf8.allSatisfy({ $0 > 32 && $0 != 127 }),
              methods.hasPrefix("("), methods.hasSuffix(")."),
              methods.dropFirst().dropLast(2).utf8.allSatisfy({ byte in
                  switch byte {
                  case 44...46, 48...57, 64...90, 95, 97...122: true // Method names and commas.
                  default: false
                  }
              }) else { return .failed }
        return .authenticationFailed
    }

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
        case .authenticationFailed:
            key = "authenticationFailed"
            fallback = "SSH authentication failed. Check the username and sign-in credentials."
        case .failed:
            key = "failed"
            fallback = "SSH login verification failed. Check the credentials and whether this account can run SSH commands."
        }
        return DeviceDiscovery.message("devices.ssh.login.\(key)", fallback)
    }
}

private typealias DeviceSSHChallengeReply = @Sendable (DeviceSSHChallenge) async throws -> String

private struct DeviceSSHKeychainNeedsInteraction: Error {}

/// Owns the SSH child, its diagnostics stream, and the askpass socket on a single queue.
private final class DeviceSSHLoginProcess: @unchecked Sendable {
    private static let diagnosticLimit = 4096
    private let queue = DispatchQueue(label: "blocks.devices.ssh-login")
    private let process = Process()
    private var continuation: CheckedContinuation<Void, Error>?
    private var diagnosticReader: DispatchSourceRead?
    private var diagnostic: Data? = Data()
    private var reader: DispatchSourceRead?
    private var requestReader: DispatchSourceRead?
    private var client: Int32?
    private var request: [UInt8] = []
    private var reply: DeviceSSHChallengeReply?
    private var useKeychain = false
    private var promptTask: Task<Void, Never>?
    private var timeout: DispatchWorkItem?
    private var stoppingResult: Result<Void, Error>?
    private var cancelled = false

    func run(
        arguments: [String],
        environment: [String: String],
        reply: DeviceSSHChallengeReply?,
        replySocket: URL,
        useKeychain: Bool,
        address: String
    ) async throws {
        try Task.checkCancellation()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                queue.async {
                    guard !self.cancelled else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    self.continuation = continuation
                    self.reply = reply
                    self.useKeychain = useKeychain
                    self.start(arguments: arguments, environment: environment, replySocket: replySocket, address: address)
                }
            }
        } onCancel: {
            queue.async {
                self.cancelled = true
                self.finish(.failure(CancellationError()))
            }
        }
    }

    private func start(arguments: [String], environment: [String: String], replySocket: URL, address: String) {
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        do {
            if reply != nil { try startListening(at: replySocket) }
            let diagnosticsURL = replySocket.appendingPathExtension("diagnostics")
            let descriptor = try startDiagnostics(at: diagnosticsURL)
            // -E carries local client diagnostics. Remote stderr and authentication banners are discarded.
            process.arguments = ["-E", diagnosticsURL.path] + arguments
            process.terminationHandler = { [weak self] child in
                let status = child.terminationReason == .exit ? child.terminationStatus : nil
                self?.queue.async { [weak self] in
                    self?.childExited(status: status, diagnosticDescriptor: descriptor, address: address)
                }
            }
            try process.run()
        } catch {
            finish(.failure(DeviceSSHLoginError.unavailable))
            return
        }
        armTimeout()
    }

    private func startDiagnostics(at url: URL) throws -> Int32 {
        guard mkfifo(url.path, 0o600) == 0 else { throw DeviceSSHLoginError.unavailable }
        // Keep both ends open until SSH exits. An idle FIFO then has no spurious EOF before SSH opens it.
        let descriptor = open(url.path, O_RDWR | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw DeviceSSHLoginError.unavailable }
        let reader = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        reader.setEventHandler { [weak self] in _ = self?.readDiagnostic(from: descriptor) }
        reader.setCancelHandler { close(descriptor) }
        diagnosticReader = reader
        reader.activate()
        return descriptor
    }

    @discardableResult
    private func readDiagnostic(from descriptor: Int32) -> Bool {
        var bytes = [UInt8](repeating: 0, count: Self.diagnosticLimit)
        var count: Int
        repeat {
            count = bytes.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
        } while count < 0 && errno == EINTR
        if count < 0, errno != EAGAIN && errno != EWOULDBLOCK {
            diagnostic = nil
            diagnosticReader?.cancel()
            diagnosticReader = nil
        }
        guard count > 0 else { return false }
        if let size = diagnostic?.count, size + count <= Self.diagnosticLimit {
            diagnostic?.append(contentsOf: bytes.prefix(count))
        } else {
            // Keep draining after discarding oversized output, so SSH can still exit.
            diagnostic = nil
        }
        return true
    }

    private func childExited(status: Int32?, diagnosticDescriptor: Int32, address: String) {
        guard continuation != nil else { return }
        if let stoppingResult {
            complete(stoppingResult)
        } else if status == 0 {
            complete(.success(()))
        } else {
            if status == 255 {
                // The termination callback can arrive before the read event for the child's last log line.
                while diagnostic != nil, readDiagnostic(from: diagnosticDescriptor) {}
            }
            complete(.failure(DeviceSSHLoginError.processFailure(status: status, diagnostic: diagnostic, address: address)))
        }
    }

    private func armTimeout() {
        timeout?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.finish(.failure(DeviceSSHLoginError.timeout)) }
        timeout = work
        queue.asyncAfter(deadline: .now() + 10, execute: work)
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
        reader.setEventHandler { [weak self] in self?.acceptRequest(on: listener) }
        reader.setCancelHandler { close(listener) }
        self.reader = reader
        reader.activate()
    }

    private func acceptRequest(on listener: Int32) {
        let client = accept(listener, nil, nil)
        guard client >= 0 else { return }
        // Only the askpass helper, which execs nc as a direct child of SSH, can receive a reply.
        guard stoppingResult == nil, self.client == nil, isAskpassClient(client) else {
            close(client)
            return
        }
        guard fcntl(client, F_SETFD, FD_CLOEXEC) == 0, fcntl(client, F_SETFL, O_NONBLOCK) == 0,
              fcntl(client, F_SETNOSIGPIPE, 1) == 0 else {
            close(client)
            finish(.failure(DeviceSSHLoginError.unavailable))
            return
        }
        // The read source owns its descriptor while the original socket can stay open awaiting input.
        let readingClient = fcntl(client, F_DUPFD_CLOEXEC, 0)
        guard readingClient >= 0 else {
            close(client)
            finish(.failure(DeviceSSHLoginError.unavailable))
            return
        }
        self.client = client
        let reader = DispatchSource.makeReadSource(fileDescriptor: readingClient, queue: queue)
        reader.setEventHandler { [weak self] in self?.readChallenge(from: readingClient) }
        reader.setCancelHandler { close(readingClient) }
        requestReader = reader
        reader.activate()
    }

    private func readChallenge(from client: Int32) {
        guard stoppingResult == nil else { return }
        var buffer = [UInt8](repeating: 0, count: 128)
        let count = buffer.withUnsafeMutableBytes { recv(client, $0.baseAddress, $0.count, 0) }
        if count < 0, errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR { return }
        guard count > 0, request.count + count <= buffer.count else {
            finish(.failure(DeviceSSHLoginError.unavailable))
            return
        }
        request.append(contentsOf: buffer.prefix(count))
        guard let delimiter = request.firstIndex(of: 0) else { return }
        guard delimiter == request.count - 1, let challenge = Self.challenge(request[..<delimiter]), let reply else {
            finish(.failure(DeviceSSHLoginError.unavailable))
            return
        }
        requestReader?.cancel()
        requestReader = nil
        request.removeAll()

        if useKeychain, case .passphrase = challenge {
            finish(.failure(DeviceSSHKeychainNeedsInteraction()))
            return
        }

        timeout?.cancel()
        timeout = nil
        promptTask = Task { [weak self] in
            let result: Result<String, Error>
            do {
                try Task.checkCancellation()
                let value = try await reply(challenge)
                result = .success(value)
            } catch {
                result = .failure(error)
            }
            guard !Task.isCancelled, let self else { return }
            queue.async { self.sendReply(result) }
        }
    }

    private static func challenge(_ request: ArraySlice<UInt8>) -> DeviceSSHChallenge? {
        if request.elementsEqual("password".utf8) { return .password }
        let prefix = "key:".utf8
        guard request.starts(with: prefix) else { return nil }
        let filename = String(bytes: request.dropFirst(prefix.count), encoding: .utf8) ?? ""
        guard filename != ".", filename != "..", !filename.contains("/"),
              filename.unicodeScalars.allSatisfy({
                  $0.properties.generalCategory != .control && $0.properties.generalCategory != .format
              }) else { return .passphrase("") }
        return .passphrase(filename)
    }

    private func sendReply(_ result: Result<String, Error>) {
        guard stoppingResult == nil, let client, promptTask != nil else { return }
        promptTask = nil
        switch result {
        case .success(let value):
            guard DeviceSSHLogin.validSecret(value) else {
                finish(.failure(DeviceSSHLoginError.invalidSecret))
                return
            }
            var response = Array(value.utf8)
            defer { response.withUnsafeMutableBytes { _ = memset_s($0.baseAddress, $0.count, 0, $0.count) } }
            guard response.withUnsafeBytes({ send(client, $0.baseAddress, $0.count, 0) }) == response.count else {
                finish(.failure(DeviceSSHLoginError.unavailable))
                return
            }
            close(client)
            self.client = nil
            armTimeout()
        case .failure(let error):
            finish(.failure(error))
        }
    }

    private func isAskpassClient(_ client: Int32) -> Bool {
        var pid: pid_t = 0
        var size = socklen_t(MemoryLayout<pid_t>.size)
        guard process.isRunning, getsockopt(client, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0, pid > 0 else { return false }
        var peer = proc_bsdinfo()
        let length = Int32(MemoryLayout<proc_bsdinfo>.size)
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &peer, length) == length
            && peer.pbi_ppid == UInt32(process.processIdentifier)
    }

    private func finish(_ result: Result<Void, Error>) {
        guard continuation != nil, stoppingResult == nil else { return }
        guard process.isRunning else {
            complete(result)
            return
        }
        stoppingResult = result
        promptTask?.cancel()
        requestReader?.cancel()
        // Stop SSH before closing the socket so askpass can't turn EOF into an empty password attempt.
        process.terminate()
        queue.asyncAfter(deadline: .now() + 1) { [process] in
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }

    private func complete(_ result: Result<Void, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        process.terminationHandler = nil
        diagnosticReader?.cancel()
        diagnosticReader = nil
        diagnostic = nil
        reader?.cancel()
        reader = nil
        requestReader?.cancel()
        requestReader = nil
        if let client { close(client) }
        client = nil
        reply = nil
        promptTask?.cancel()
        promptTask = nil
        timeout?.cancel()
        timeout = nil
        continuation.resume(with: result)
    }
}
