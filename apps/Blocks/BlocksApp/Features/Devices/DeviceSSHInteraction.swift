import SwiftUI
import Darwin

/// A single user-initiated verification owns the questions, answers and scoped file access.
@MainActor
final class DeviceSSHInteraction: ObservableObject {
    private(set) var attemptedRoute: SSHRoute?
    struct Request: Identifiable {
        enum Field {
            case username, password, passphrase, configuration([String])
        }

        let id = UUID()
        let field: Field
        let target: String
    }

    @Published private(set) var request: Request?
    @Published private(set) var config: DeviceSSHConfig = .empty
    @Published private(set) var hosts: [DeviceSSHHost] = []
    @Published private(set) var loaded = false
    @Published private(set) var accessError: DeviceSSHConfigError?
    @Published private(set) var requestedURL: URL?
    @Published private(set) var accessHint: String?
    @Published var manual = false
    private var pending: CheckedContinuation<String, Error>?
    private var access = [URL]()
    private var loading = false
    private static let bookmarkKey = "devices.ssh.readAccess"
    private let directory: URL
    private let defaults: UserDefaults
    private let usesSandbox: Bool
    private static var userSSHDirectory: URL {
        if ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil,
           let path = getpwuid(getuid())?.pointee.pw_dir {
            return URL(fileURLWithPath: String(cString: path)).appendingPathComponent(".ssh")
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
    }

    init(
        directory: URL? = nil, defaults: UserDefaults = .standard,
        usesSandbox: Bool = ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil
    ) {
        self.directory = directory ?? Self.userSSHDirectory
        self.defaults = defaults
        self.usesSandbox = usesSandbox
    }

    deinit {
        for url in access { url.stopAccessingSecurityScopedResource() }
        pending?.resume(throwing: CancellationError())
    }

    var canGrantAccess: Bool { usesSandbox && requestedURL != nil }

    var needsSSHFolder: Bool {
        requestedURL?.standardizedFileURL.path == directory.standardizedFileURL.path
    }

    func reload() async {
        guard !loading else { return }
        loaded = false
        accessHint = nil
        await load()
    }

    private func restoreAccess() {
        guard let stored = defaults.array(forKey: Self.bookmarkKey) as? [Data] else { return }
        var bookmarks = [Data]()
        for bookmark in stored {
            var stale = false
            guard let url = try? URL(
                resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI],
                relativeTo: nil, bookmarkDataIsStale: &stale
            ), url.startAccessingSecurityScopedResource() else {
                // A temporarily unavailable volume must not erase a previous grant.
                bookmarks.append(bookmark)
                continue
            }
            access.append(url)
            if stale, let renewed = try? Self.readBookmark(url) {
                bookmarks.append(renewed)
            } else {
                bookmarks.append(bookmark)
            }
        }
        if bookmarks != stored { defaults.set(bookmarks, forKey: Self.bookmarkKey) }
    }

    private static func readBookmark(_ url: URL) throws -> Data {
        try url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                             includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    func load() async {
        guard !loaded, !loading else { return }
        loading = true
        defer { loading = false }
        if usesSandbox && access.isEmpty { restoreAccess() }
        let folder = directory
        do {
            let result = try await Task.detached(priority: .userInitiated) {
                let parsed = try DeviceSSHConfig(directory: folder)
                return (parsed, parsed.hosts)
            }.value
            config = result.0
            hosts = result.1
            accessError = nil
            requestedURL = nil
            if case .permissionRequired(let url) = config.includeError {
                requestedURL = url
            } else if let error = config.includeError {
                accessHint = error.localizedDescription
            }
        } catch DeviceSSHConfigError.permissionRequired(let url) {
            // Access to ~/.ssh is optional. Keep the direct host and interactive login usable.
            config = .empty
            hosts = []
            accessError = nil
            requestedURL = url.standardizedFileURL.path == folder.appendingPathComponent("config").standardizedFileURL.path
                ? folder : url
        } catch {
            config = .empty
            hosts = []
            requestedURL = nil
            accessError = (error as? DeviceSSHConfigError) ?? .readFailed(folder)
        }
        loaded = true
    }

    func grantAccess() {
        guard canGrantAccess, let target = requestedURL, !loading else { return }
        accessHint = nil
        let panel = NSOpenPanel()
        panel.showsHiddenFiles = true
        panel.canChooseDirectories = needsSSHFolder || target.hasDirectoryPath
        panel.canChooseFiles = !panel.canChooseDirectories
        panel.allowsMultipleSelection = false
        panel.directoryURL = panel.canChooseDirectories ? target : target.deletingLastPathComponent()
        panel.nameFieldStringValue = target.lastPathComponent
        panel.message = L10n.format("devices.config.grantDetail", target.path)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard acceptsSelection(url) else {
            accessHint = L10n.format("devices.config.selectExact", target.path)
            return
        }

        if url.startAccessingSecurityScopedResource() { access.append(url) }
        do {
            let bookmark = try Self.readBookmark(url)
            var stored = defaults.array(forKey: Self.bookmarkKey) as? [Data] ?? []
            stored.removeAll { data in
                var stale = false
                let previous = try? URL(resolvingBookmarkData: data, options: [.withSecurityScope, .withoutUI],
                                        relativeTo: nil, bookmarkDataIsStale: &stale)
                return previous?.standardizedFileURL.path == url.standardizedFileURL.path
            }
            stored.append(bookmark)
            defaults.set(stored, forKey: Self.bookmarkKey)
        } catch {
            accessHint = L10n.string("devices.config.temporary")
        }
        loaded = false
        Task {
            await load()
            if requestedURL == target {
                accessHint = L10n.format("devices.config.stillBlocked", target.path)
            }
        }
    }

    func acceptsSelection(_ url: URL) -> Bool {
        guard let target = requestedURL else { return false }
        return target.standardizedFileURL.path == url.standardizedFileURL.path
            || target.resolvingSymlinksInPath().path == url.resolvingSymlinksInPath().path
    }

    func skipConfiguration() {
        requestedURL = nil
        accessHint = nil
        config = .empty
        hosts = []
        accessError = nil
        manual = true
    }

    func resolve(_ input: String, port: Int?) throws -> DeviceSSHResolvedConfig {
        if let accessError { throw accessError }
        if requestedURL != nil { return try DeviceSSHConfig.empty.resolve(input, port: port) }
        return try config.resolve(input, port: port)
    }

    /// Only a choice or an exact alias entered by the user may opt into a configured route.
    func manualTarget(_ input: String, selected: DeviceSSHHost?, port: Int?) throws -> DeviceSSHResolvedConfig {
        if let accessError { throw accessError }
        let parts = input.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "@", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), let name = parts.last else { throw DeviceSSHConfigError.invalid }
        let user = parts.count == 2 ? String(parts[0]) : nil
        if let selected, selected.alias == name {
            return try config.resolveSelected(selected, port: port, username: user)
        }
        if let exact = hosts.first(where: { !$0.isKnownHost && $0.alias == name }) {
            return try config.resolveSelected(exact, port: port, username: user)
        }
        if let choice = hosts.first(where: { $0.isKnownHost && $0.alias == name && $0.port == (port ?? 22) }) {
            return try config.resolveSelected(choice, port: port, username: user)
        }
        return try resolve(input, port: port)
    }

    func loginTarget(for observation: DeviceObservation, selection: DeviceSSHHost?) throws -> DeviceSSHResolvedConfig {
        guard let host = observation.host, let port = observation.port else { throw DeviceSSHProbeError.missingAddress }
        if let selection { return try config.resolveSelected(selection) }
        return try config.direct(host: host, port: port)
    }

    func verify(_ observation: DeviceObservation, credentials: DeviceSSHCredentials) async throws -> DeviceSSHLoginRecord {
        try Task.checkCancellation()
        attemptedRoute = nil
        guard let host = observation.host, let port = observation.port else { throw DeviceSSHProbeError.missingAddress }
        var login = credentials
        let address = login.configuration?.alias ?? observation.address ?? host
        if login.method == .automatic {
            if let accessError { throw accessError }
            if login.configuration == nil {
                let matches = try config.matching(host: host, port: port)
                if let alias = login.preferredAlias, let selected = matches.first(where: { $0.alias == alias }) {
                    login.configuration = selected
                } else if matches.count > 1 {
                    let labels = matches.map { option in
                        let label = option.alias ?? option.host
                        return option.username.map { "\(label) · \($0)" } ?? label
                    }
                    let index = try await ask(.configuration(labels), target: address)
                    guard let i = Int(index), matches.indices.contains(i) else { throw CancellationError() }
                    login.configuration = matches[i]
                } else {
                    login.configuration = matches.first
                }
            }
            if !login.overridesUsername, let configuration = login.configuration {
                if let user = configuration.username {
                    login.username = user
                } else if login.username.isEmpty, configuration.usesConfiguredRoute {
                    login.username = NSUserName()
                }
            }
        }
        if login.method != .automatic, !login.overridesUsername, let user = login.configuration?.username {
            login.username = user
        }
        if login.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            login.username = try await ask(.username, target: address)
        }
        login.username = login.username.trimmingCharacters(in: .whitespacesAndNewlines)
        let account = "\(login.username)@\(address)"
        try Task.checkCancellation()
        let target: DeviceObservation
        if let route = login.configuration, !route.usesConfiguredRoute,
           route.host != host || route.port != port {
            // An explicit known_hosts address can differ from the saved Bonjour name.
            // Keep the original host keys so it cannot authenticate a different device.
            target = DeviceObservation(
                kind: .ssh, name: observation.name, host: route.host, port: route.port, model: observation.model,
                evidence: observation.evidence, source: observation.source, observedAt: observation.observedAt
            )
        } else {
            target = observation
        }
        attemptedRoute = SSHRoute(user: login.username, hostID: login.hostID, alias: login.configuration?.alias)
        try await DeviceSSHLogin().verify(target, credentials: login) { [weak self] challenge in
            guard let self else { throw CancellationError() }
            switch challenge {
            case .password: return try await self.ask(.password, target: account)
            case .passphrase(let file): return try await self.ask(.passphrase, target: file.isEmpty ? account : "\(account) · \(file)")
            }
        }
        try Task.checkCancellation()
        return DeviceSSHLoginRecord(
            username: login.username, method: login.method,
            privateKeyPath: login.method == .privateKey || (login.method == .automatic && login.configuration == nil && !login.privateKeyPath.isEmpty)
                ? login.privateKeyPath : nil,
            verifiedAt: Date(), alias: login.configuration?.alias,
            usesProxy: login.configuration?.usesProxy == true ? true : nil, hostID: login.hostID
        )
    }

    private func ask(_ field: Request.Field, target: String) async throws -> String {
        try Task.checkCancellation()
        guard pending == nil else { throw CancellationError() }
        let question = Request(field: field, target: target)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending = continuation
                request = question
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                if self?.request?.id == question.id { self?.cancel() }
            }
        }
    }

    func answer(_ value: String, for id: UUID) {
        guard request?.id == id else { return }
        let continuation = pending
        pending = nil
        request = nil
        continuation?.resume(returning: value)
    }

    func cancel() {
        let continuation = pending
        pending = nil
        request = nil
        continuation?.resume(throwing: CancellationError())
    }
}

struct DeviceSSHQuestion: View {
    @ObservedObject var interaction: DeviceSSHInteraction
    let request: DeviceSSHInteraction.Request
    @State private var value = ""
    @FocusState private var focused: Bool

    private var label: String {
        switch request.field {
        case .username: L10n.string("devices.login.username")
        case .password: L10n.string("devices.login.password")
        case .passphrase: L10n.string("devices.config.unlock")
        case .configuration: L10n.string("devices.config.choose")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: BlocksVisualTokens.Spacing.md) {
            Text(request.target).font(.headline).textSelection(.enabled)
            SettingsSection(title: label) {
                switch request.field {
                case .configuration(let options):
                    ForEach(options.indices, id: \.self) { index in
                        Button(options[index]) {
                            interaction.answer(String(index), for: request.id)
                        }
                        .frame(maxWidth: .infinity, minHeight: SettingsLayout.rowMinHeight, alignment: .leading)
                    }
                case .username:
                    TextField(label, text: $value)
                        .labelsHidden().focused($focused)
                        .accessibilityIdentifier("devices.prompt.username")
                        .padding(.vertical, BlocksVisualTokens.Spacing.sm)
                case .password, .passphrase:
                    SecureField(label, text: $value)
                        .labelsHidden().focused($focused)
                        .accessibilityIdentifier("devices.prompt.secret")
                        .padding(.vertical, BlocksVisualTokens.Spacing.sm)
                    SettingsSectionNote(text: L10n.string("devices.login.once"))
                }
            }
            if case .configuration = request.field {
                EmptyView()
            } else {
                Button(L10n.string("devices.add.continue")) { interaction.answer(value, for: request.id) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(value.isEmpty)
                    .accessibilityIdentifier("devices.prompt.continue")
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .textFieldStyle(.roundedBorder)
        .task { focused = true }
        .onDisappear { value = "" }
    }
}
