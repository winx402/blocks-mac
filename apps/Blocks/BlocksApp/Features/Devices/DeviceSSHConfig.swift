import CryptoKit
import Darwin
import Foundation

struct DeviceSSHResolvedConfig: Equatable, Sendable {
    let alias: String?
    let host: String
    let port: Int
    let username: String?
    let identityFiles: [String]
    let identitiesOnly: Bool
    let identityAgent: String?
    let useKeychain: Bool
    var usesConfiguredRoute: Bool = false
    var configFile: URL? = nil
    var usesProxy: Bool = false
}

struct DeviceSSHHost: Equatable, Identifiable, Sendable {
    let alias: String
    let host: String
    let port: Int
    let username: String?
    let usesProxy: Bool
    var isKnownHost: Bool = false

    var id: String { isKnownHost ? "[\(host)]:\(port)" : alias }

    static func filtered(_ hosts: [Self], query: String, currentHost: String? = nil, preferredID: String? = nil) -> [Self] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let current = currentHost?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let shortName = current?.hasSuffix(".local") == true ? current.map { String($0.dropLast(6)) } : nil
        return hosts.compactMap { host -> (host: Self, alias: String, rank: Int)? in
            let alias = host.alias.lowercased()
            let address = host.host.lowercased()
            guard query.isEmpty || alias.contains(query) || address.contains(query) else { return nil }
            let rank: Int
            if !query.isEmpty {
                rank = alias.hasPrefix(query) ? 0 : (address.hasPrefix(query) ? 1 : 2)
            } else if host.id == preferredID {
                rank = 0
            } else if let current, address.trimmingCharacters(in: CharacterSet(charactersIn: ".")) == current || alias == current {
                rank = 1
            } else if let shortName, alias == shortName || alias.hasPrefix(shortName + "-") {
                // The shared name is a visual hint only. Authentication still requires a host-key match.
                rank = 2
            } else {
                rank = 3
            }
            return (host, alias, rank)
        }.sorted {
            ($0.rank, $0.alias, $0.host.alias, $0.host.port) < ($1.rank, $1.alias, $1.host.alias, $1.host.port)
        }.map(\.host)
    }
}

enum DeviceSSHConfigError: LocalizedError, Equatable, Sendable {
    case permissionRequired(URL)
    case readFailed(URL)
    case invalid
    case unsupportedRoute
    case unsupportedMatch

    var errorDescription: String? {
        switch self {
        case .permissionRequired:
            return DeviceDiscovery.message("devices.config.permission", "Choose the SSH configuration to use on this Mac.")
        case .readFailed:
            return DeviceDiscovery.message("devices.ssh.config.readFailed", "Could not read the SSH configuration.")
        case .invalid:
            return DeviceDiscovery.message("devices.ssh.config.invalid", "The SSH configuration or connection address is invalid.")
        case .unsupportedRoute:
            return DeviceDiscovery.message("devices.ssh.config.unsupportedRoute", "This SSH configuration requires a proxy. Blocks supports direct SSH connections.")
        case .unsupportedMatch:
            return DeviceDiscovery.message("devices.ssh.config.unsupportedMatch", "Blocks could not apply a Match condition in this SSH configuration.")
        }
    }
}

struct DeviceSSHConfig: Sendable {
    static var empty: Self {
        Self(directory: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh"), directives: [])
    }

    private let directory: URL
    private let directives: [Directive]
    private let knownHosts: [DeviceSSHHost]
    private let home: String
    let includeError: DeviceSSHConfigError?

    init(directory: URL) throws {
        guard directory.isFileURL else { throw DeviceSSHConfigError.invalid }
        let directory = directory.standardizedFileURL
        var reader = Reader(directory: directory)
        let directives = try reader.read(directory.appendingPathComponent("config"))
        let knownHosts = (try? Reader.contents(of: directory.appendingPathComponent("known_hosts")))
            .map(Self.parseKnownHosts) ?? []
        self.init(directory: directory, directives: directives, knownHosts: knownHosts, includeError: reader.includeError)
    }

    private init(directory: URL, directives: [Directive], knownHosts: [DeviceSSHHost] = [],
                 includeError: DeviceSSHConfigError? = nil) {
        self.directory = directory
        self.directives = directives
        self.knownHosts = knownHosts
        self.includeError = includeError
        home = directory.deletingLastPathComponent().path
    }

    var aliases: [String] {
        aliasCandidates.filter { evaluate($0, username: nil).isAlias }
    }

    var hosts: [DeviceSSHHost] {
        let configured = aliasCandidates.compactMap { alias -> DeviceSSHHost? in
            let settings = evaluate(alias, username: nil)
            guard settings.isAlias, let host = try? settings.host(original: alias),
                  let port = try? settings.port() else { return nil }
            return DeviceSSHHost(alias: alias, host: host, port: port, username: settings.username,
                                 usesProxy: settings.usesProxy || settings.failure == .unsupportedRoute)
        }
        var endpoints: Set<Endpoint> = []
        for host in configured {
            endpoints.insert(Endpoint(host.host, port: host.port))
            endpoints.insert(Endpoint(host.alias, port: host.port))
        }
        let suggestions = knownHosts.filter { endpoints.insert(Endpoint($0.host, port: $0.port)).inserted }
            .map { known in
                DeviceSSHHost(alias: known.alias, host: known.host, port: known.port, username: nil,
                              usesProxy: proxySettings(for: known.host, username: nil) != nil, isKnownHost: true)
            }
        return configured + suggestions
    }

    private var aliasCandidates: [String] {
        var candidates: [String] = []
        var seen: Set<String> = []
        Self.collectAliases(directives, into: &candidates, seen: &seen)
        return candidates
    }

    func resolve(_ input: String, port: Int? = nil, username: String? = nil) throws -> DeviceSSHResolvedConfig {
        let parts = input.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "@", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), let rawHost = parts.last else { throw DeviceSSHConfigError.invalid }
        let host = try Self.validatedHost(String(rawHost))
        let suppliedUsername = parts.count == 2 ? String(parts[0]) : nil
        if let suppliedUsername { _ = try Self.validatedUsername(suppliedUsername) }
        let username = try (username ?? suppliedUsername).map(Self.validatedUsername)
        let settings = evaluate(host, username: username)
        return try resolved(settings, original: host, host: settings.host(original: host), port: port ?? settings.port())
    }

    func resolveSelected(_ alias: String, port: Int? = nil, username: String? = nil) throws -> DeviceSSHResolvedConfig {
        let original = try Self.validatedHost(alias)
        let username = try username.map(Self.validatedUsername)
        let settings = evaluate(original, username: username)
        guard settings.isAlias else { throw DeviceSSHConfigError.invalid }
        // Native SSH will load the configuration again, so require a complete read.
        if let includeError { throw includeError }
        return try resolved(settings, original: original, host: settings.host(original: original),
                            port: port ?? settings.port(), usesConfiguredRoute: true)
    }

    func resolveSelected(_ choice: DeviceSSHHost, port: Int? = nil, username: String? = nil) throws -> DeviceSSHResolvedConfig {
        guard hosts.contains(choice) else { throw DeviceSSHConfigError.invalid }
        guard choice.isKnownHost else {
            return try resolveSelected(choice.alias, port: port, username: username)
        }
        let port = try Self.validatedPort(port ?? choice.port)
        let username = try username.map(Self.validatedUsername)
        let settings = evaluate(choice.host, username: username)
        guard Self.addressKey(try settings.host(original: choice.host)) == Self.addressKey(choice.host) else {
            throw DeviceSSHConfigError.invalid
        }
        if let includeError { throw includeError }
        return try resolved(settings, original: choice.host, host: choice.host, port: port, usesConfiguredRoute: true)
    }

    private func proxySettings(for host: String, username: String?) -> Settings? {
        let settings = evaluate(host, username: username)
        guard settings.usesProxy, let destination = try? settings.host(original: host),
              Self.addressKey(destination) == Self.addressKey(host) else { return nil }
        return settings
    }

    func direct(host: String, port: Int, username: String? = nil) throws -> DeviceSSHResolvedConfig {
        let host = try Self.validatedHost(host)
        let port = try Self.validatedPort(port)
        let username = try username.map(Self.validatedUsername)
        let matches = try matching(host: host, port: port, username: username, ignoreFailures: true)
        if matches.count == 1, let match = matches.first {
            // A direct connection can reuse unambiguous credentials, never the alias's route.
            return DeviceSSHResolvedConfig(
                alias: nil, host: host, port: port, username: match.username, identityFiles: match.identityFiles,
                identitiesOnly: match.identitiesOnly, identityAgent: match.identityAgent, useKeychain: match.useKeychain
            )
        }
        return DeviceSSHResolvedConfig(alias: nil, host: host, port: port, username: username, identityFiles: [],
                                       identitiesOnly: false, identityAgent: nil, useKeychain: false)
    }

    func matching(host: String, port: Int) throws -> [DeviceSSHResolvedConfig] {
        let target = try Self.validatedHost(host)
        let port = try Self.validatedPort(port)
        return try matching(host: target, port: port, username: nil, ignoreFailures: false)
    }

    private func matching(host target: String, port: Int, username: String?,
                          ignoreFailures: Bool) throws -> [DeviceSSHResolvedConfig] {
        let targetKey = Self.addressKey(target)
        var results: [DeviceSSHResolvedConfig] = []
        var defaults: DeviceSSHResolvedConfig?
        var failure: DeviceSSHConfigError?
        for original in [target] + aliasCandidates.filter({ $0 != target }) {
            let settings = evaluate(original, username: username)
            guard original == target || settings.isAlias else { continue }
            guard settings.hasOptions || settings.isAlias else { continue }
            let destination = try? settings.host(original: original)
            guard destination.map(Self.addressKey) == targetKey else {
                if original == target && destination == nil { failure = .invalid }
                continue
            }
            do {
                let configuredPort = try settings.port()
                guard configuredPort == port || (original == target && settings.values[.port] == nil) else { continue }
                // Borrow authentication settings while keeping the scanned or saved endpoint.
                let config = try resolved(settings, original: original, host: target, port: port)
                if settings.isAlias {
                    results.append(config)
                } else {
                    defaults = config
                }
            } catch let error as DeviceSSHConfigError {
                if failure == nil || error == .unsupportedRoute { failure = error }
            }
        }
        if !results.isEmpty { return results }
        if !ignoreFailures, let failure { throw failure }
        return defaults.map { [$0] } ?? []
    }

    private func resolved(_ settings: Settings, original: String, host: String, port: Int,
                          usesConfiguredRoute: Bool = false) throws -> DeviceSSHResolvedConfig {
        if !usesConfiguredRoute && settings.usesProxy { throw DeviceSSHConfigError.unsupportedRoute }
        if let failure = settings.failure { throw failure }
        let port = try Self.validatedPort(port)
        let username = try settings.username.map(Self.validatedUsername)
        let configuredHost = try settings.host(original: original)
        let tokens = Self.pathTokens(home: home, host: configuredHost, original: original, port: port, username: username)
        var seen: Set<String> = []
        let identities = try settings.identityFiles.map { value in
            value == "none" ? value : try Self.path(value, directory: directory, tokens: tokens)
        }.filter { seen.insert($0).inserted }
        let agent = try settings.values[.identityAgent].map { value in
            if value == "none" || value == "SSH_AUTH_SOCK"
                || value.range(of: #"^\$(?:\{[a-zA-Z_][a-zA-Z0-9_]*\}|[a-zA-Z_][a-zA-Z0-9_]*)$"#, options: .regularExpression) != nil {
                return value
            }
            return try Self.path(value, directory: directory, tokens: tokens)
        }
        return DeviceSSHResolvedConfig(
            alias: settings.isAlias || usesConfiguredRoute ? original : nil,
            host: host,
            port: port,
            username: username,
            identityFiles: identities,
            identitiesOnly: try settings.flag(.identitiesOnly),
            identityAgent: agent,
            useKeychain: try settings.flag(.useKeychain),
            usesConfiguredRoute: usesConfiguredRoute,
            configFile: usesConfiguredRoute ? directory.appendingPathComponent("config") : nil,
            usesProxy: settings.usesProxy
        )
    }

    private func evaluate(_ original: String, username: String?) -> Settings {
        var settings = Settings(usernameOverride: username)
        settings.apply(directives, to: original, within: .yes)
        return settings
    }

    private static func collectAliases(_ directives: [Directive], into aliases: inout [String], seen: inout Set<String>) {
        for directive in directives {
            switch directive {
            case .host(let patterns):
                for pattern in patterns where !pattern.contains(where: { "!?*".contains($0) }) {
                    if let host = try? validatedHost(pattern), host == pattern, seen.insert(host).inserted {
                        aliases.append(host)
                    }
                }
            case .include(let included):
                collectAliases(included, into: &aliases, seen: &seen)
            default:
                break
            }
        }
    }

    private struct Endpoint: Hashable {
        let address: String
        let port: Int

        init(_ host: String, port: Int) {
            address = addressKey(host)
            self.port = port
        }
    }

    private static func parseKnownHosts(_ contents: String) -> [DeviceSSHHost] {
        var hosts: [DeviceSSHHost] = []
        for line in contents.split(whereSeparator: \.isNewline) {
            var fields = line.split(whereSeparator: \.isWhitespace).makeIterator()
            guard let first = fields.next() else { continue }
            let names = first == "@cert-authority" ? fields.next() : first
            guard let names, !names.hasPrefix("#"), !names.hasPrefix("@"),
                  fields.next() != nil, fields.next() != nil else { continue }
            for name in names.split(separator: ",") {
                guard let (host, port) = knownHostAddress(name) else { continue }
                hosts.append(DeviceSSHHost(alias: host, host: host, port: port, username: nil,
                                           usesProxy: false, isKnownHost: true))
            }
        }
        return hosts
    }

    private static func knownHostAddress(_ name: Substring) -> (host: String, port: Int)? {
        guard !name.hasPrefix("|"), !name.contains(where: { "!?*".contains($0) }) else { return nil }
        if name.hasPrefix("[") {
            guard let end = name.firstIndex(of: "]") else { return nil }
            let suffix = name[name.index(after: end)...]
            let digits = suffix.dropFirst()
            guard suffix.first == ":", digits.utf8.allSatisfy({ (48...57).contains($0) }),
                  let port = Int(digits), (try? validatedPort(port)) != nil,
                  let host = try? validatedHost(String(name[name.index(after: name.startIndex)..<end])) else { return nil }
            return (host, port)
        }
        guard let host = try? validatedHost(String(name)) else { return nil }
        return (host, 22)
    }

    private static func validatedHost(_ input: String) throws -> String {
        do { return try DeviceDiscovery.sshHost(input) }
        catch { throw DeviceSSHConfigError.invalid }
    }

    private static func validatedPort(_ port: Int) throws -> Int {
        guard (1...65535).contains(port) else { throw DeviceSSHConfigError.invalid }
        return port
    }

    private static func validatedUsername(_ username: String) throws -> String {
        guard !username.isEmpty, !username.hasPrefix("-"),
              !username.contains(where: { $0.isWhitespace || $0 == "@" }),
              username.unicodeScalars.allSatisfy({
                  $0.properties.generalCategory != .control && $0.properties.generalCategory != .format
              }) else { throw DeviceSSHConfigError.invalid }
        return username
    }

    private static func addressKey(_ host: String) -> String {
        let parts = host.split(separator: "%", maxSplits: 1)
        if let address = parts.first, address.contains(":") {
            var buffer = in6_addr()
            var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            if inet_pton(AF_INET6, String(address), &buffer) == 1,
               inet_ntop(AF_INET6, &buffer, &text, socklen_t(text.count)) != nil {
                let scope = parts.count == 2 ? "%" + parts[1] : ""
                return String(decoding: text.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self) + scope
            }
        }
        return (host.hasSuffix(".") ? String(host.dropLast()) : host).lowercased()
    }

    private static func matches(_ patterns: [String], value: String) -> Bool {
        var positive = false
        for pattern in patterns {
            let negated = pattern.hasPrefix("!")
            let wildcard = negated ? String(pattern.dropFirst()) : pattern
            // Host supports * and ?, whereas filename globs also use character classes.
            let escaped = wildcard.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "[", with: "\\[")
            if fnmatch(escaped, value, 0) == 0 {
                if negated { return false }
                positive = true
            }
        }
        return positive
    }

    private static func pathTokens(home: String, host: String? = nil, original: String? = nil,
                                   port: Int? = nil, username: String? = nil) -> [Character: String] {
        var hostnameBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let hostname = gethostname(&hostnameBuffer, hostnameBuffer.count) == 0
            ? String(decoding: hostnameBuffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
            : "localhost"
        let localUser = NSUserName()
        var tokens: [Character: String] = [
            "%": "%", "d": home, "i": String(getuid()), "l": hostname,
            "L": String(hostname.prefix { $0 != "." }), "u": localUser
        ]
        if let host, let original, let port {
            let user = username ?? localUser
            tokens["h"] = host
            tokens["n"] = original
            tokens["k"] = original
            tokens["j"] = ""
            tokens["p"] = String(port)
            tokens["r"] = user
            tokens["C"] = SHA256.hash(data: Data((hostname + host + String(port) + user).utf8))
                .map { String(format: "%02x", $0) }.joined()
        }
        return tokens
    }

    private static func expandTokens(_ value: String, tokens: [Character: String]) throws -> String {
        var result = ""
        var characters = value.makeIterator()
        while let character = characters.next() {
            guard character == "%" else { result.append(character); continue }
            guard let next = characters.next(), let token = tokens[next] else { throw DeviceSSHConfigError.invalid }
            result += token
        }
        return result
    }

    private static func path(_ value: String, directory: URL, tokens: [Character: String]) throws -> String {
        var value = try expandTokens(value, tokens: tokens)
        let home = directory.deletingLastPathComponent().path
        let environment = ProcessInfo.processInfo.environment
        while let start = value.range(of: "${") {
            guard let close = value[start.upperBound...].firstIndex(of: "}") else { throw DeviceSSHConfigError.invalid }
            let name = String(value[start.upperBound..<close])
            guard let replacement = name == "HOME" ? home : environment[name],
                  !replacement.contains("${") else { throw DeviceSSHConfigError.invalid }
            value.replaceSubrange(start.lowerBound...close, with: replacement)
        }
        if value == "~" || value.hasPrefix("~/") {
            value = home + value.dropFirst()
        } else if value.hasPrefix("~") {
            let expanded = (value as NSString).expandingTildeInPath
            guard expanded.hasPrefix("/") else { throw DeviceSSHConfigError.invalid }
            value = expanded
        }
        guard !value.isEmpty, !value.utf8.contains(0), !value.contains(where: \.isNewline) else {
            throw DeviceSSHConfigError.invalid
        }
        return value.hasPrefix("/") ? value : directory.path + "/" + value
    }

    private enum Option: String, Sendable {
        case hostName = "hostname"
        case user, port
        case identityFile = "identityfile"
        case identityAgent = "identityagent"
        case identitiesOnly = "identitiesonly"
        case useKeychain = "usekeychain"
        case proxyJump = "proxyjump"
        case proxyCommand = "proxycommand"

        var isProxy: Bool { self == .proxyJump || self == .proxyCommand }
    }

    private enum Directive: Sendable {
        case host([String])
        case match([String])
        case include([Self])
        case includeFailure(DeviceSSHConfigError)
        case option(Option, String)
    }

    private enum Condition {
        case yes, no, unknown
    }

    private struct Settings {
        let usernameOverride: String?
        var values: [Option: String] = [:]
        var identityFiles: [String] = []
        var isAlias = false
        var failure: DeviceSSHConfigError?

        var username: String? { usernameOverride ?? values[.user] }
        var hasOptions: Bool { !values.isEmpty || !identityFiles.isEmpty || failure != nil }
        var usesProxy: Bool { [values[.proxyCommand], values[.proxyJump]].compactMap { $0 }.contains { $0.lowercased() != "none" } }

        func host(original: String) throws -> String {
            guard let host = values[.hostName] else { return original }
            return try validatedHost(expandTokens(host, tokens: ["h": original, "%": "%"]))
        }

        func port() throws -> Int {
            guard let value = values[.port] else { return 22 }
            guard let port = Int(value) else { throw DeviceSSHConfigError.invalid }
            return try validatedPort(port)
        }

        func flag(_ option: Option) throws -> Bool {
            switch values[option]?.lowercased() {
            case nil, "no": return false
            case "yes": return true
            default: throw DeviceSSHConfigError.invalid
            }
        }

        mutating func apply(_ directives: [Directive], to original: String, within parent: Condition) {
            guard parent != .no else { return }
            var active = parent
            for directive in directives {
                switch directive {
                case .host(let patterns):
                    active = matches(patterns, value: original) ? parent : .no
                    if active == .yes, patterns.contains(original) { isAlias = true }
                case .match(let criteria):
                    active = match(criteria, original: original, within: parent)
                case .include(let included):
                    apply(included, to: original, within: active)
                case .includeFailure(let error):
                    if active != .no, failure == nil { failure = error }
                case .option(let option, let value):
                    apply(option, value: value, when: active)
                }
            }
        }

        private mutating func apply(_ option: Option, value: String, when active: Condition) {
            guard active != .no, values[option] == nil else { return }
            if option == .proxyJump, values[.proxyCommand] != nil { return }
            if option == .proxyCommand, let jump = values[.proxyJump], jump.lowercased() != "none" { return }
            if active == .unknown {
                if option.isProxy, value.lowercased() != "none" {
                    failure = .unsupportedRoute
                } else if failure == nil {
                    failure = .unsupportedMatch
                }
            } else if option == .identityFile {
                identityFiles.append(value)
            } else {
                values[option] = value
            }
        }

        private func match(_ criteria: [String], original: String, within parent: Condition) -> Condition {
            var result = parent
            var arguments = criteria.makeIterator()
            while let criterion = arguments.next() {
                let negated = criterion.hasPrefix("!")
                let type = (negated ? String(criterion.dropFirst()) : criterion).lowercased()
                let argument = ["all", "canonical", "final"].contains(type) ? nil : arguments.next()
                let value: String?
                switch type {
                case "all":
                    if negated { return .no }
                    continue
                case "host": value = try? host(original: original)
                case "originalhost": value = original
                case "user": value = username ?? NSUserName()
                case "localuser": value = NSUserName()
                default: value = nil
                }
                if let value, let argument {
                    let patterns = argument.split(separator: ",").map(String.init)
                    if matches(patterns, value: value) == negated { return .no }
                } else {
                    // Evaluating exec, network, or second-pass criteria could change the route.
                    result = .unknown
                }
            }
            return result
        }
    }

    private struct Reader {
        let directory: URL
        private(set) var includeError: DeviceSSHConfigError?
        private var active: Set<String> = []
        private var fileCount = 0
        private static let maxBytes = 1_048_576

        init(directory: URL) { self.directory = directory }

        mutating func read(_ url: URL) throws -> [Directive] {
            let canonical = url.resolvingSymlinksInPath().path
            guard active.count < 16, fileCount < 256, active.insert(canonical).inserted else {
                throw DeviceSSHConfigError.invalid
            }
            defer { active.remove(canonical) }
            fileCount += 1
            let contents = try Self.contents(of: url)
            var directives: [Directive] = []
            for line in contents.split(whereSeparator: \.isNewline) {
                if let directive = try parse(line) { directives.append(directive) }
            }
            return directives
        }

        static func contents(of url: URL) throws -> String {
            let descriptor = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
            guard descriptor >= 0 else {
                let code = errno
                if code == ENOENT { return "" }
                if code == EACCES || code == EPERM { throw DeviceSSHConfigError.permissionRequired(url) }
                throw DeviceSSHConfigError.readFailed(url)
            }
            let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            defer { try? file.close() }
            var metadata = stat()
            guard fstat(descriptor, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG,
                  metadata.st_size <= Self.maxBytes else { throw DeviceSSHConfigError.readFailed(url) }
            let data: Data
            do { data = try file.read(upToCount: Self.maxBytes + 1) ?? Data() }
            catch CocoaError.fileReadNoPermission { throw DeviceSSHConfigError.permissionRequired(url) }
            catch { throw DeviceSSHConfigError.readFailed(url) }
            guard data.count <= Self.maxBytes, let contents = String(data: data, encoding: .utf8),
                  !contents.utf8.contains(0) else { throw DeviceSSHConfigError.readFailed(url) }
            return contents
        }

        private mutating func parse(_ line: Substring) throws -> Directive? {
            let line = line.drop(while: \.isWhitespace)
            let keyword = line.prefix { !$0.isWhitespace && $0 != "=" && $0 != "#" }.lowercased()
            let option = Option(rawValue: keyword)
            guard option != nil || ["host", "match", "include"].contains(keyword) else { return nil }
            var rest = line.dropFirst(keyword.count).drop(while: \.isWhitespace)
            if rest.first == "=" { rest = rest.dropFirst() }
            let arguments = try Self.arguments(rest)
            guard !arguments.isEmpty else { throw DeviceSSHConfigError.invalid }
            switch keyword {
            case "host":
                return .host(arguments)
            case "match":
                return .match(arguments)
            case "include":
                var included: [Directive] = []
                for argument in arguments {
                    do {
                        for url in try includeURLs(argument) {
                            do {
                                // Each file has its own Host/Match scope and retains the parent's condition.
                                included.append(.include(try read(url)))
                            } catch {
                                included.append(includeFailure(error))
                            }
                        }
                    } catch {
                        included.append(includeFailure(error))
                    }
                }
                return .include(included)
            default:
                guard let option, arguments.count == 1 || option == .proxyCommand else { throw DeviceSSHConfigError.invalid }
                return .option(option, arguments.joined(separator: " "))
            }
        }

        private mutating func includeFailure(_ error: Error) -> Directive {
            let error = (error as? DeviceSSHConfigError) ?? .invalid
            if case .permissionRequired = error {
                if case .permissionRequired = includeError { return .includeFailure(error) }
                includeError = error
            } else if includeError == nil {
                includeError = error
            }
            return .includeFailure(error)
        }

        private static func arguments(_ value: Substring) throws -> [String] {
            var arguments: [String] = []
            var argument = ""
            var quote: Character?
            var escaped = false
            var started = false
            for character in value {
                if escaped {
                    if !character.isWhitespace, !["\\", "\"","'", "#"].contains(character) { argument.append("\\") }
                    argument.append(character)
                    escaped = false
                } else if character == "\\" {
                    escaped = true
                    started = true
                } else if let delimiter = quote {
                    if character == delimiter { quote = nil } else { argument.append(character) }
                } else if character == "\"" || character == "'" {
                    quote = character
                    started = true
                } else if character == "#" {
                    break
                } else if character.isWhitespace {
                    if started {
                        arguments.append(argument)
                        argument = ""
                        started = false
                    }
                } else {
                    argument.append(character)
                    started = true
                }
            }
            guard quote == nil, !escaped else { throw DeviceSSHConfigError.invalid }
            if started { arguments.append(argument) }
            return arguments
        }

        private func includeURLs(_ value: String) throws -> [URL] {
            let home = directory.deletingLastPathComponent().path
            let absolute = try path(value, directory: directory, tokens: pathTokens(home: home))
            guard absolute.contains(where: { "*?[".contains($0) }) else { return [URL(fileURLWithPath: absolute)] }
            var matches = glob_t()
            defer { globfree(&matches) }
            let result = glob(absolute, GLOB_ERR | GLOB_NOSORT | GLOB_LIMIT, nil, &matches)
            if result == GLOB_NOMATCH { return [] }
            guard result == 0, let paths = matches.gl_pathv else {
                let code = errno
                let prefix = absolute.prefix { !"*?[".contains($0) }
                let folder = (String(prefix) as NSString).deletingLastPathComponent
                let url = URL(fileURLWithPath: folder, isDirectory: true)
                if code == EACCES || code == EPERM { throw DeviceSSHConfigError.permissionRequired(url) }
                throw DeviceSSHConfigError.readFailed(url)
            }
            return (0..<Int(matches.gl_pathc)).compactMap { paths[$0].map { String(cString: $0) } }
                .sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
                .map { URL(fileURLWithPath: $0) }
        }
    }
}
