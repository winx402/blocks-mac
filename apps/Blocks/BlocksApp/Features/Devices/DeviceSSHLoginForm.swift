import SwiftUI

enum DeviceSSHAuthMethod: String, Codable, Sendable {
    case automatic, password, agent, privateKey
}

/// Only the non-secret settings of a completed login belong in the directory.
struct DeviceSSHLoginRecord: Codable, Equatable, Sendable {
    let username: String
    let method: DeviceSSHAuthMethod
    let privateKeyPath: String?
    let verifiedAt: Date
    var alias: String? = nil
    var usesProxy: Bool? = nil
    var hostID: String? = nil
}

struct DeviceSSHCredentials: Sendable {
    var username = ""
    var method: DeviceSSHAuthMethod = .automatic
    var preferredAlias: String?
    var hostID: String?
    var overridesUsername = false
    var configuration: DeviceSSHResolvedConfig?
    var privateKeyPath = ""
    var secret = ""

    init(record: DeviceSSHLoginRecord? = nil) {
        guard let record else { return }
        username = record.username
        preferredAlias = record.alias
        privateKeyPath = record.privateKeyPath ?? ""
    }

    func hasInput(comparedTo record: DeviceSSHLoginRecord?) -> Bool {
        username != (record?.username ?? "") || privateKeyPath != (record?.privateKeyPath ?? "") ||
            method != .automatic || !secret.isEmpty
    }

    var isComplete: Bool {
        method != .privateKey || !privateKeyPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

struct DeviceSSHConfigNotice: View {
    @ObservedObject var interaction: DeviceSSHInteraction
    var body: some View {
        if let target = interaction.requestedURL, !interaction.canGrantAccess {
            SettingsSectionNote(text: L10n.format("devices.config.checkPermission", target.path))
        } else if let target = interaction.requestedURL {
            let primary = interaction.needsSSHFolder
            let title = L10n.string(primary ? "devices.config.useLocal" : "devices.config.useInclude")
            let detail = primary ? L10n.string("devices.config.optional")
                : L10n.format("devices.config.includeDetail", target.path)
            SettingsSection(title: "") {
                SettingsActionRow(title: title, detail: detail) {
                    Button(L10n.string(primary ? "devices.config.chooseFolder" : "devices.config.allow"),
                           action: interaction.grantAccess)
                        .accessibilityIdentifier("devices.config.grant")
                }
                if let hint = interaction.accessHint {
                    SettingsSectionNote(text: hint)
                }
            }
        } else if let error = interaction.accessError {
            Label(error.localizedDescription, systemImage: "exclamationmark.triangle").font(.callout)
            Button(L10n.string("devices.config.manual"), action: interaction.skipConfiguration)
        } else if let hint = interaction.accessHint {
            SettingsSectionNote(text: hint)
        }
    }
}

struct DeviceSSHLoginForm: View {
    @Binding var credentials: DeviceSSHCredentials
    @ObservedObject var interaction: DeviceSSHInteraction
    var usesConfiguredRoute = false

    var body: some View {
        if interaction.accessError != nil {
            DeviceSSHConfigNotice(interaction: interaction)
        } else if interaction.requestedURL != nil {
            fields
                .textFieldStyle(.roundedBorder)
            DeviceSSHConfigNotice(interaction: interaction)
        } else {
            DisclosureGroup(isExpanded: $interaction.manual) {
                fields
            } label: {
                HStack {
                    Text(L10n.string("devices.config.options"))
                        .accessibilityIdentifier("devices.login.options")
                    Spacer()
                    if !interaction.manual {
                        Text(summary).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                }
            }
            .textFieldStyle(.roundedBorder)
            if let hint = interaction.accessHint { SettingsSectionNote(text: hint) }
        }
    }

    private var summary: String {
        switch credentials.method {
        case .automatic: credentials.configuration?.alias ?? L10n.string("devices.config.automatic")
        case .password: L10n.string("devices.login.password")
        case .privateKey: L10n.string("devices.login.privateKey")
        case .agent: "SSH Agent"
        }
    }

    private var fields: some View {
        SettingsSection(title: "") {
            SettingsFormRow(title: L10n.string("devices.login.username")) {
                TextField(L10n.string("devices.login.username"), text: Binding(
                    get: { credentials.username },
                    set: {
                        credentials.username = $0
                        credentials.overridesUsername = !$0.isEmpty
                    }
                ), prompt: Text(credentials.configuration?.username ?? L10n.string(
                    interaction.requestedURL == nil ? "devices.config.automatic" : "devices.config.usernameHint"
                )))
                    .labelsHidden()
                    .accessibilityIdentifier("devices.login.username")
            }
            SettingsRowDivider()
            SettingsFormRow(title: L10n.string("devices.login.method")) {
                Picker(L10n.string("devices.login.method"), selection: $credentials.method) {
                    Text(L10n.string("devices.config.automatic")).tag(DeviceSSHAuthMethod.automatic)
                    Text(L10n.string("devices.login.password")).tag(DeviceSSHAuthMethod.password)
                    if !usesConfiguredRoute && credentials.configuration?.usesConfiguredRoute != true {
                        Text(L10n.string("devices.login.privateKey")).tag(DeviceSSHAuthMethod.privateKey)
                        Text("SSH Agent").tag(DeviceSSHAuthMethod.agent)
                    }
                }
                .labelsHidden()
                .accessibilityIdentifier("devices.login.method")
            }
            if credentials.method == .privateKey {
                SettingsRowDivider()
                SettingsFormRow(title: L10n.string("devices.login.privateKey")) {
                    HStack {
                        TextField(L10n.string("devices.login.privateKey"), text: $credentials.privateKeyPath)
                            .labelsHidden()
                            .accessibilityIdentifier("devices.login.path")
                        Button {
                            let picker = NSOpenPanel()
                            picker.canChooseDirectories = false
                            picker.showsHiddenFiles = true
                            picker.allowsMultipleSelection = false
                            picker.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
                            if picker.runModal() == .OK, let url = picker.url {
                                credentials.privateKeyPath = url.path
                            }
                        } label: {
                            Label(L10n.string("devices.login.chooseKey"), systemImage: "folder")
                                .labelStyle(.iconOnly)
                        }
                        .help(L10n.string("devices.login.chooseKey"))
                    }
                }
            }
        }
    }
}

struct DeviceSSHVerifyPage: View {
    @ObservedObject var model: DeviceManagementModel
    @State private var entry: DeviceServiceEntry
    let colorHex: String
    let onBack: () -> Void

    @StateObject private var interaction = DeviceSSHInteraction()
    @State private var credentials: DeviceSSHCredentials
    @State private var search = ""
    @State private var selectedHost: DeviceSSHHost?
    @State private var task: Task<Void, Never>?
    @State private var errorMessage: String?

    init(model: DeviceManagementModel, entry: DeviceServiceEntry, colorHex: String, onBack: @escaping () -> Void) {
        self.model = model
        _entry = State(initialValue: entry)
        self.colorHex = colorHex
        self.onBack = onBack
        _credentials = State(initialValue: DeviceSSHCredentials(record: entry.sshLogin))
    }

    private var isCurrent: Bool {
        model.entries.contains(entry) && !model.pendingReviews.contains { $0.candidateEntryIDs.contains(entry.id) }
    }

    var body: some View {
        DeviceProfilePage(
            title: L10n.string("devices.login.verify"), subtitle: entry.observation.address,
            colorHex: colorHex, navigation: .back(onBack)
        ) {
            EmptyView()
        } content: {
            if let request = interaction.request {
                DeviceSSHQuestion(interaction: interaction, request: request).id(request.id)
            } else if task != nil || !interaction.loaded {
                ProgressView(L10n.string("devices.ssh.checking"))
            } else {
                if let accounts = entry.accounts, accounts.count > 1 {
                    Menu(GraphText.get("accounts")) {
                        ForEach(accounts) { account in
                            let record = account.login
                            Button(record.username + " · " + (record.alias ?? entry.observation.name)) {
                                selectedHost = interaction.hosts.first { $0.id == (record.hostID ?? record.alias) }
                                search = selectedHost?.id ?? ""
                                credentials = DeviceSSHCredentials(record: record)
                                credentials.overridesUsername = true
                            }
                            .disabled(record.hostID != nil && !interaction.hosts.contains { $0.id == record.hostID })
                        }
                    }.fixedSize()
                }
                DeviceSSHHostPicker(
                    interaction: interaction, query: $search, selection: $selectedHost,
                    current: entry.observation, preferredID: entry.sshLogin?.hostID ?? entry.sshLogin?.alias
                ) {
                    errorMessage = nil
                    credentials = DeviceSSHCredentials(record: entry.sshLogin)
                }
                .disabled(!isCurrent)
                DeviceSSHLoginForm(
                    credentials: $credentials, interaction: interaction,
                    usesConfiguredRoute: selectedHost != nil
                )
                .disabled(!isCurrent)
            }
            if !isCurrent {
                SettingsSectionNote(text: L10n.string("devices.identity.review.stale"))
            } else if let errorMessage {
                SettingsInlineFeedback(kind: .error, title: L10n.string("devices.login.failed"), detail: errorMessage)
                    .accessibilityIdentifier("devices.login.error")
            }
        } actions: {
            Button(L10n.string("common.cancel"), action: onBack)
            if task == nil && interaction.request == nil {
                Button(L10n.string("devices.login.verify"), action: verify)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!credentials.isComplete || !isCurrent || !interaction.loaded || interaction.accessError != nil
                              || (!search.isEmpty && selectedHost == nil))
                    .accessibilityIdentifier("devices.login.submit")
            }
        }
        .protectsSheetWork(task != nil || interaction.request != nil || credentials.hasInput(comparedTo: entry.sshLogin))
        .task { await interaction.load() }
        .onChange(of: interaction.loaded) { _, loaded in
            guard loaded, search.isEmpty else { return }
            if let previous = entry.sshLogin?.hostID ?? entry.sshLogin?.alias {
                selectedHost = interaction.hosts.first { $0.id == previous }
            }
        }
        .onDisappear {
            interaction.cancel()
            task?.cancel()
            credentials.secret = ""
        }
    }

    private func verify() {
        guard isCurrent, task == nil else { return }
        errorMessage = nil
        task = Task {
            defer { task = nil }
            let result: DeviceSSHLoginRecord
            do {
                var login = credentials
                login.hostID = selectedHost?.id
                login.configuration = try interaction.loginTarget(for: entry.observation, selection: selectedHost)
                result = try await interaction.verify(entry.observation, credentials: login)
            } catch {
                guard !Task.isCancelled else { return }
                guard !(error is CancellationError) else { return }
                if selectedHost != nil, (error as? DeviceSSHLoginError) == .hostKeyChanged {
                    errorMessage = L10n.string("devices.hosts.wrongDevice")
                    return
                }
                errorMessage = error.localizedDescription
                if error is DeviceSSHConfigError || (error as? DeviceSSHProbeError) == .configuredRouteFailed { return }
                do {
                    let rejected = (error as? DeviceSSHLoginError) == .authenticationFailed
                    if let route = interaction.attemptedRoute, let current = entry.sshLogin, !route.matches(current) {
                        if rejected { try model.rejectAccount(route, for: entry) }
                    } else if interaction.attemptedRoute != nil {
                        try model.invalidateSSHLogin(for: entry, authenticationRejected: rejected)
                    }
                    if let updated = model.entries.first(where: { $0.id == entry.id }) {
                        entry = updated
                    }
                } catch { errorMessage = error.localizedDescription }
                return
            }
            guard !Task.isCancelled, isCurrent else { return }
            do {
                try model.recordSSHLogin(result, for: entry)
                onBack()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
