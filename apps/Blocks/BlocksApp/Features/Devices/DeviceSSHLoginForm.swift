import SwiftUI

enum DeviceSSHAuthMethod: String, Codable, Sendable {
    case password, agent, privateKey
}

/// Only the non-secret settings of a completed login belong in the directory.
struct DeviceSSHLoginRecord: Codable, Equatable, Sendable {
    let username: String
    let method: DeviceSSHAuthMethod
    let privateKeyPath: String?
    let verifiedAt: Date
}

struct DeviceSSHCredentials: Sendable {
    var username = ""
    var method: DeviceSSHAuthMethod = .password
    var privateKeyPath = ""
    var secret = ""

    init(record: DeviceSSHLoginRecord? = nil) {
        guard let record else { return }
        username = record.username
        method = record.method
        privateKeyPath = record.privateKeyPath ?? ""
    }

    var isComplete: Bool {
        guard !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        switch method {
        case .password: return !secret.isEmpty
        case .agent: return true
        case .privateKey: return !privateKeyPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    func verifiedLogin(for observation: DeviceObservation) async throws -> DeviceSSHLoginRecord {
        var credentials = self
        credentials.username = username.trimmingCharacters(in: .whitespacesAndNewlines)
        try await DeviceSSHLogin().verify(observation, credentials: credentials)
        try Task.checkCancellation()
        return DeviceSSHLoginRecord(
            username: credentials.username, method: method,
            privateKeyPath: method == .privateKey ? privateKeyPath : nil,
            verifiedAt: Date()
        )
    }
}

struct DeviceSSHLoginForm: View {
    @Binding var credentials: DeviceSSHCredentials

    var body: some View {
        SettingsSection(title: L10n.string("devices.login.title")) {
            SettingsFormRow(title: L10n.string("devices.login.username")) {
                TextField(L10n.string("devices.login.username"), text: $credentials.username)
                    .labelsHidden()
                    .accessibilityIdentifier("devices.login.username")
            }
            SettingsRowDivider()
            SettingsFormRow(title: L10n.string("devices.login.method")) {
                Picker(L10n.string("devices.login.method"), selection: $credentials.method) {
                    Text(L10n.string("devices.login.password")).tag(DeviceSSHAuthMethod.password)
                    Text(L10n.string("devices.login.privateKey")).tag(DeviceSSHAuthMethod.privateKey)
                    Text("SSH Agent").tag(DeviceSSHAuthMethod.agent)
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
            if credentials.method != .agent {
                SettingsRowDivider()
                let label = L10n.string(credentials.method == .password ? "devices.login.password" : "devices.login.passphrase")
                SettingsFormRow(title: label, detail: L10n.string("devices.login.once")) {
                    SecureField(label, text: $credentials.secret)
                        .labelsHidden()
                        .accessibilityIdentifier("devices.login.secret")
                }
            }
        }
        .textFieldStyle(.roundedBorder)
        .onChange(of: credentials.method) { _, _ in credentials.secret = "" }
    }
}

struct DeviceSSHVerifyPage: View {
    @ObservedObject var model: DeviceManagementModel
    @State private var entry: DeviceServiceEntry
    let colorHex: String
    let onBack: () -> Void

    @State private var credentials: DeviceSSHCredentials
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
            DeviceSSHLoginForm(credentials: $credentials)
                .disabled(task != nil || !isCurrent)
            if !isCurrent {
                SettingsSectionNote(text: L10n.string("devices.identity.review.stale"))
            } else if let errorMessage {
                SettingsInlineFeedback(kind: .error, title: L10n.string("devices.login.failed"), detail: errorMessage)
                    .accessibilityIdentifier("devices.login.error")
            }
        } actions: {
            if task != nil { ProgressView().controlSize(.small) }
            Button(L10n.string("common.cancel"), action: onBack)
            Button(L10n.string("devices.login.verify"), action: verify)
                .keyboardShortcut(.defaultAction)
                .disabled(!credentials.isComplete || task != nil || !isCurrent)
                .accessibilityIdentifier("devices.login.submit")
        }
        .onDisappear {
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
                result = try await credentials.verifiedLogin(for: entry.observation)
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = error.localizedDescription
                do {
                    try model.invalidateSSHLogin(for: entry)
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
