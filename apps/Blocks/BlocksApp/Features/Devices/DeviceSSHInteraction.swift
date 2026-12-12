import SwiftUI
import Darwin

/// A single user-initiated verification owns the questions, answers and scoped file access.
@MainActor
final class DeviceSSHInteraction: ObservableObject {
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
    @Published private(set) var loaded = false
    @Published private(set) var accessError: DeviceSSHConfigError?
    @Published var manual = false
    private var pending: CheckedContinuation<String, Error>?
    private var access = [URL]()
    private var loading = false
    private static let bookmarkKey = "devices.ssh.readAccess"
    private static var directory: URL {
        if ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil,
           let path = getpwuid(getuid())?.pointee.pw_dir {
            return URL(fileURLWithPath: String(cString: path)).appendingPathComponent(".ssh")
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
    }

    deinit {
        for url in access { url.stopAccessingSecurityScopedResource() }
        pending?.resume(throwing: CancellationError())
    }

    func load() async {
        guard !loaded, !loading else { return }
        loading = true
        defer { loading = false }
        if access.isEmpty {
            let bookmarks = UserDefaults.standard.array(forKey: Self.bookmarkKey) as? [Data] ?? []
            for bookmark in bookmarks {
                var stale = false
                if let url = try? URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI],
                                      relativeTo: nil, bookmarkDataIsStale: &stale),
                   url.startAccessingSecurityScopedResource() {
                    access.append(url)
                }
            }
        }
        let directory = Self.directory
        do {
            let result = try await Task.detached(priority: .userInitiated) {
                try DeviceSSHConfig(directory: directory)
            }.value
            config = result
            accessError = nil
        } catch {
            accessError = (error as? DeviceSSHConfigError) ?? .readFailed(directory)
        }
        loaded = true
    }

    var requestedURL: URL? {
        if case let .readFailed(url) = accessError {
            return url.path == Self.directory.appendingPathComponent("config").path ? Self.directory : url
        }
        return nil
    }

    func grantAccess() {
        guard let target = requestedURL else { return }
        let panel = NSOpenPanel()
        panel.showsHiddenFiles = true
        panel.canChooseDirectories = true
        panel.canChooseFiles = target.path != Self.directory.path
        panel.allowsMultipleSelection = false
        panel.directoryURL = target.deletingLastPathComponent()
        panel.nameFieldStringValue = target.lastPathComponent
        panel.message = L10n.format("devices.config.grantDetail", target.path)
        guard panel.runModal() == .OK, let url = panel.url,
              url.standardizedFileURL.path == target.standardizedFileURL.path else { return }
        if url.startAccessingSecurityScopedResource() { access.append(url) }
        if let bookmark = try? url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                                                 includingResourceValuesForKeys: nil, relativeTo: nil) {
            var stored = UserDefaults.standard.array(forKey: Self.bookmarkKey) as? [Data] ?? []
            if !stored.contains(bookmark) { stored.append(bookmark) }
            UserDefaults.standard.set(stored, forKey: Self.bookmarkKey)
        }
        loaded = false
        Task { await load() }
    }

    func skipConfiguration() {
        config = .empty
        accessError = nil
        manual = true
    }

    func resolve(_ input: String, port: Int?) throws -> DeviceSSHResolvedConfig {
        if let accessError { throw accessError }
        return try config.resolve(input, port: port)
    }

    func verify(_ observation: DeviceObservation, credentials: DeviceSSHCredentials) async throws -> DeviceSSHLoginRecord {
        try Task.checkCancellation()
        guard let host = observation.host, let port = observation.port else { throw DeviceSSHProbeError.missingAddress }
        var login = credentials
        let address = observation.address ?? host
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
                } else if login.username.isEmpty {
                    login.username = NSUserName()
                }
            }
        }
        if login.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            login.username = try await ask(.username, target: address)
        }
        login.username = login.username.trimmingCharacters(in: .whitespacesAndNewlines)
        let account = "\(login.username)@\(address)"
        try Task.checkCancellation()
        try await DeviceSSHLogin().verify(observation, credentials: login) { [weak self] challenge in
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
            verifiedAt: Date(), alias: login.configuration?.alias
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
