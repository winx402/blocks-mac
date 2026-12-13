import SwiftUI

enum DeviceAddSource {
    case hub
    case supplement(UUID, DeviceConnectionSelection)
    case review(DeviceCandidate, entryID: UUID)
}

struct DeviceConnectionSelection {
    let name: String
    let candidates: [DeviceCandidate]
    let host: String
    var checked: Set<String>
    var manualSSH: Bool

    var canEnterSSH: Bool {
        !candidates.contains { $0.observation.kind == .ssh }
    }

    init(name: String, candidates: [DeviceCandidate], host: String? = nil, manualSSH: Bool = false) {
        self.name = name
        self.candidates = candidates
        self.host = host ?? candidates.first?.observation.host ?? ""
        self.checked = Set(candidates.prefix(1).map(\.id))
        self.manualSSH = manualSSH
    }
}

enum DeviceIntakeLayout {
    static let preferredHeight: CGFloat = 540
}

@MainActor
struct DeviceAddForm: View {
    @Environment(\.colorScheme) private var colorScheme

    @ObservedObject var model: DeviceManagementModel
    let source: DeviceAddSource
    let colorHex: String?
    let onCancel: () -> Void
    let onSaved: (UUID) -> Void

    @State private var customName = ""
    @State private var suggestions = Set<String>()
    @State private var method: DeviceAddMethod = .nearby
    @State private var scannedEntryIDs: Set<UUID>?
    @State private var selection: DeviceConnectionSelection?
    @State private var selectedGroupID: String?
    @State private var nearbyScrollOffset: CGFloat = 0
    @State private var nearbyFocusRequest: String?
    @State private var selectedNearby: DeviceCandidate?
    @State private var host = ""
    @State private var portText = ""
    @State private var nickname = ""
    @State private var selectedDeviceID: UUID?
    @State private var selectedEntryID: UUID?
    @State private var preparedCandidate: DeviceCandidate?
    @StateObject private var interaction = DeviceSSHInteraction()
    @State private var credentials = DeviceSSHCredentials()
    @State private var checkTask: Task<Void, Never>?
    @State private var checkError: String?
    @State private var saveError: String?
    @State private var selectedHost: DeviceSSHHost?
    @State private var hostSearch = ""

    init(
        model: DeviceManagementModel,
        source: DeviceAddSource,
        colorHex: String? = nil,
        onCancel: @escaping () -> Void,
        onSaved: @escaping (UUID) -> Void
    ) {
        self.model = model
        self.source = source
        self.colorHex = colorHex
        self.onCancel = onCancel
        self.onSaved = onSaved
        if case .supplement(let id, let options) = source {
            _selection = State(initialValue: options)
            _selectedDeviceID = State(initialValue: id)
            _host = State(initialValue: options.host)
        }
    }

    var body: some View {
        SettingsSheetScaffold(
            navigation: {
                if !isChoosingMethod {
                    let label = L10n.string("common.back")
                    Button {
                        goBack()
                    } label: {
                        Label(label, systemImage: "chevron.backward")
                            .labelStyle(.iconOnly)
                    }
                    .buttonStyle(.bordered)
                    .help(label)
                    .accessibilityLabel(label)
                    .accessibilityIdentifier("devices.add.back")
                }
            },
            title: title,
            systemImage: isChoosingMethod ? (isSSH ? "terminal" : "display") : nil,
            preferredHeight: DeviceIntakeLayout.preferredHeight,
            backgroundStyle: colorHex.map { hex in
                AnyShapeStyle(DeviceCardStyle.gradient(hex: hex, surface: .panel, scheme: colorScheme))
            }
        ) {
            VStack(alignment: .leading, spacing: SettingsLayout.sectionSpacing) {
                if let error = model.storageError {
                    SettingsInlineFeedback(kind: .error, title: L10n.string("devices.directory.error"), detail: error)
                }

                if isChoosingMethod && interaction.request == nil {
                    methodToolbar
                }

                if let request = interaction.request {
                    DeviceSSHQuestion(interaction: interaction, request: request).id(request.id)
                } else if let candidate {
                    candidateContent(candidate)
                        .disabled(checkTask != nil)
                } else if let selection {
                    connectionOptions(selection)
                        .disabled(checkTask != nil)
                } else if let selectedNearby {
                    SettingsSection(title: L10n.string("devices.entry.discovered")) {
                        DeviceEntryFacts(observation: selectedNearby.observation)
                    }
                } else if isChoosingMethod && method == .custom {
                    CustomDeviceForm(name: $customName, choices: $suggestions)
                } else if showsManualInput {
                    manualForm
                    DeviceSSHConfigNotice(interaction: interaction)
                } else if isChoosingMethod {
                    DeviceNearbyIntake(
                        model: model,
                        scannedEntryIDs: $scannedEntryIDs,
                        focusRequest: $nearbyFocusRequest,
                        onSelect: selectNearby,
                        onOpenProfile: onSaved
                    )
                }

                if let saveError {
                    SettingsInlineFeedback(kind: .error, title: L10n.string("devices.saveFailed"), detail: saveError)
                        .accessibilityIdentifier("devices.add.saveError")
                }
            }
            .background {
                let showsNearby = isChoosingMethod && method == .nearby
                SettingsScrollPositionBridge(
                    restorationID: showsNearby ? "devices.add.nearby" : "devices.add.form",
                    offset: showsNearby ? $nearbyScrollOffset : .constant(0)
                )
                .frame(width: 0, height: 0)
            }
        } actions: {
            if checkTask != nil && interaction.request == nil {
                ProgressView().controlSize(.small)
                    .accessibilityLabel(L10n.string("devices.ssh.checking"))
                    .accessibilityIdentifier("devices.ssh.checking")
            } else if let checkError {
                Label(checkError, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.primary)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("devices.ssh.checkError")
            }
            Button(L10n.string(!isHub || candidate?.matchedEntryID == nil ? "common.cancel" : "common.close")) {
                stopCheck()
                onCancel()
            }
            .keyboardShortcut(.cancelAction)
            .accessibilityIdentifier("devices.add.cancel")

            if interaction.request == nil { primaryAction }
        }
        .protectsSheetWork(hasPendingInput)
        .task(id: wantsSSH) {
            if wantsSSH { await interaction.load() }
        }
        .textFieldStyle(.roundedBorder)
        .onDisappear {
            stopCheck()
            credentials.secret = ""
        }
    }

    private var hasPendingInput: Bool {
        if checkTask != nil || interaction.request != nil || !customName.isEmpty || !suggestions.isEmpty ||
            !nickname.isEmpty || !portText.isEmpty || selectedEntryID != nil || selectedHost != nil ||
            credentials.hasInput(comparedTo: nil) { return true }
        if isHub && selectedDeviceID != nil { return true }
        guard let selection else { return !host.isEmpty }
        let defaults: DeviceConnectionSelection
        if case .supplement(_, let initial) = source {
            defaults = initial
        } else {
            defaults = DeviceConnectionSelection(name: selection.name, candidates: selection.candidates)
        }
        return host != defaults.host || selection.checked != defaults.checked || selection.manualSSH != defaults.manualSSH
    }

    private var candidate: DeviceCandidate? {
        if case .review(let review, _) = source { return review }
        return preparedCandidate
    }

    private var isHub: Bool {
        if case .hub = source { return true }
        return false
    }

    private var isChoosingMethod: Bool {
        isHub && selectedNearby == nil && candidate == nil && selection == nil
    }

    private var showsManualInput: Bool {
        isChoosingMethod && method == .manual
    }

    private var methodToolbar: some View {
        DeviceAddMethodPicker(selection: Binding(get: { method }, set: { chooseMethod($0) }))
            .frame(maxWidth: .infinity)
            .overlay(alignment: .trailing) {
                if method == .nearby && model.storageError == nil {
                    let title = L10n.string("devices.add.rescan")
                    Button {
                        nearbyScrollOffset = 0
                        scannedEntryIDs = nil
                    } label: {
                        Label(title, systemImage: "arrow.clockwise")
                            .labelStyle(.iconOnly)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help(title)
                    .keyboardShortcut("r", modifiers: .command)
                    .disabled(scannedEntryIDs == nil)
                    .accessibilityLabel(title)
                    .accessibilityIdentifier("devices.refresh")
                }
            }
    }

    private var isSSH: Bool {
        if let candidate { return candidate.observation.kind == .ssh }
        if let selectedNearby { return selectedNearby.observation.kind == .ssh }
        return method == .manual
    }

    private var title: String {
        if isChoosingMethod { return L10n.string("devices.add.title") }
        if let candidate, !candidate.hasAmbiguousSSHIdentity {
            if candidate.needsConfirmation { return candidate.reviewStatus.message }
            return L10n.string(candidate.matchedEntryID == nil ? "devices.add.saveTitle" : "devices.entry.saved")
        }
        if let selection { return selection.name }
        return L10n.string(isSSH ? "devices.addSSH" : "devices.addEntry")
    }

    private var wantsSSH: Bool {
        isSSH || selection.map(includesSSH) == true
    }

    private var checkedPort: Int? {
        let input = portText.trimmingCharacters(in: .whitespacesAndNewlines)
        if input.isEmpty {
            let alias = host.split(separator: "@").last.map(String.init)
            let configuredPort = interaction.hosts.first { !$0.isKnownHost && $0.alias == alias }?.port
            return selectedHost?.port ?? configuredPort ?? (try? interaction.resolve(host, port: nil).port) ?? 22
        }
        guard input.utf8.allSatisfy({ (48...57).contains($0) }),
              let port = Int(input), (1...65_535).contains(port) else { return nil }
        return port
    }

    private var canBeginCheck: Bool {
        guard isHub, checkTask == nil, model.storageError == nil else { return false }
        if showsManualInput {
            guard interaction.loaded, interaction.accessError == nil else { return false }
            return !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && checkedPort != nil
        }
        return selectedNearby?.observation.kind == .ssh
    }

    @ViewBuilder
    private func connectionOptions(_ options: DeviceConnectionSelection) -> some View {
        let manualAllowed = options.canEnterSSH && !hasSavedSSH
        SettingsSection(title: L10n.string("devices.profile.connections")) {
            ForEach(options.candidates) { choice in
                if choice.id != options.candidates.first?.id { SettingsRowDivider() }
                Toggle(isOn: Binding(get: { options.checked.contains(choice.id) }, set: { enabled in
                    if enabled { selection?.checked.insert(choice.id) }
                    else {
                        selection?.checked.remove(choice.id)
                        if choice.observation.kind == .ssh {
                            selectedHost = nil
                            hostSearch = ""
                            credentials = DeviceSSHCredentials()
                        }
                    }
                    clearSelectionErrors()
                })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(choice.observation.protocolName)
                        if let address = choice.observation.address {
                            Text(address).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .toggleStyle(.checkbox)
                .frame(minHeight: SettingsLayout.rowMinHeight)
                .accessibilityIdentifier("devices.connections." + choice.observation.kind.rawValue)
            }
            if manualAllowed {
                if !options.candidates.isEmpty { SettingsRowDivider() }
                SettingsCheckbox(L10n.string("devices.connections.manualSSH"), isOn: Binding(
                    get: { options.manualSSH }, set: {
                        selection?.manualSSH = $0
                        if !$0 { credentials = DeviceSSHCredentials() }
                        clearSelectionErrors()
                    }
                ))
                .frame(maxWidth: .infinity, minHeight: SettingsLayout.rowMinHeight, alignment: .leading)
                .accessibilityIdentifier("devices.connections.manual")
            }
        }
        if manualAllowed && options.manualSSH {
            manualForm
        } else if let ssh = options.candidates.first(where: { $0.observation.kind == .ssh && options.checked.contains($0.id) }) {
            DeviceSSHHostPicker(
                interaction: interaction, query: $hostSearch, selection: $selectedHost,
                current: ssh.observation
            ) {
                credentials = DeviceSSHCredentials()
                clearSelectionErrors()
            }
        }
        if includesSSH(options) { loginForm }
        if isHub { saveOptions }
    }

    private var loginForm: some View {
        DeviceSSHLoginForm(
            credentials: $credentials, interaction: interaction,
            usesConfiguredRoute: selectedHost != nil
        )
        .disabled(checkTask != nil)
    }

    private func includesSSH(_ options: DeviceConnectionSelection) -> Bool {
        (options.manualSSH && !hasSavedSSH) || options.candidates.contains {
            $0.observation.kind == .ssh && options.checked.contains($0.id)
        }
    }

    private func needsLogin(_ candidate: DeviceCandidate) -> Bool {
        candidate.observation.kind == .ssh && candidate.matchedEntryID == nil && !candidate.conflictingEvidence
    }

    private var hasSavedSSH: Bool {
        guard let selectedDeviceID else { return false }
        return model.savedEntries(for: selectedDeviceID).contains { $0.observation.kind == .ssh }
    }

    private func clearSelectionErrors() {
        checkError = nil
        saveError = nil
    }

    private func canSaveSelection(_ options: DeviceConnectionSelection) -> Bool {
        guard model.storageError == nil, checkTask == nil else { return false }
        if includesSSH(options) && (!credentials.isComplete || !interaction.loaded || interaction.accessError != nil) { return false }
        if includesSSH(options) && !hostSearch.isEmpty && selectedHost == nil { return false }
        if options.manualSSH && !hasSavedSSH {
            return checkedPort != nil && !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return !options.checked.isEmpty
    }

    private func saveSelection(_ options: DeviceConnectionSelection) {
        guard canSaveSelection(options) else { return }
        clearSelectionErrors()
        let manualPort = options.manualSSH && !hasSavedSSH ? checkedPort : nil
        let target = selectedDeviceID
        let usingOnlyManualSSH = options.checked.isEmpty && manualPort != nil
        let name = usingOnlyManualSSH && nickname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? options.name : nickname
        checkTask = Task {
            defer { if !Task.isCancelled { checkTask = nil } }
            var ready: [DeviceCandidate] = []
            do {
                for choice in options.candidates where options.checked.contains(choice.id) {
                    try Task.checkCancellation()
                    if choice.observation.kind == .ssh {
                        let route = try interaction.loginTarget(for: choice.observation, selection: selectedHost)
                        credentials.hostID = selectedHost?.id
                        credentials.configuration = route
                        // A nearby entry has no trusted SSH key yet. Probe the chosen route itself.
                        if route.usesConfiguredRoute {
                            ready.append(try await model.probeConfiguredSSH(route))
                        } else if selectedHost != nil {
                            ready.append(try await model.probeSSH(host: route.host, port: route.port))
                        } else {
                            ready.append(try await model.prepare(choice))
                        }
                    } else {
                        ready.append(choice)
                    }
                }
                if manualPort != nil {
                    try Task.checkCancellation()
                    ready.append(try await probeManualHost())
                }
            } catch {
                if !Task.isCancelled { checkError = error.localizedDescription }
                return
            }
            guard !Task.isCancelled else { return }
            if let existing = ready.first(where: { $0.matchedEntryID != nil || $0.needsConfirmation }) {
                if let entryID = existing.matchedEntryID, let entry = model.entries.first(where: { $0.id == entryID }) {
                    saveError = L10n.format("devices.connections.duplicate", ownerName(for: entry))
                } else if existing.hasSSHIdentityConflict {
                    preparedCandidate = existing
                } else {
                    saveError = L10n.string("devices.ownership.weak")
                }
                return
            }
            let login: DeviceSSHLoginRecord?
            if let ssh = ready.first(where: { $0.observation.kind == .ssh }) {
                do {
                    login = try await interaction.verify(ssh.observation, credentials: credentials)
                } catch {
                    if !Task.isCancelled { checkError = error.localizedDescription }
                    return
                }
            } else {
                login = nil
            }
            guard !Task.isCancelled else { return }
            save { try model.saveConnections(ready, to: target, nickname: name, sshLogin: login) }
        }
    }

    private func probeManualHost() async throws -> DeviceCandidate {
        let port = portText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : checkedPort
        let target = try interaction.manualTarget(host, selected: selectedHost, port: port)
        let result: DeviceCandidate
        if target.usesConfiguredRoute {
            result = try await model.probeConfiguredSSH(target)
        } else {
            result = try await model.probeSSH(host: target.host, port: target.port)
        }
        try Task.checkCancellation()
        credentials.hostID = selectedHost?.id
        credentials.configuration = target
        if !credentials.overridesUsername { credentials.username = target.username ?? "" }
        return result
    }

    private var manualForm: some View {
        VStack(alignment: .leading, spacing: BlocksVisualTokens.Spacing.sm) {
            DeviceSSHHostPicker(interaction: interaction, query: $host, selection: $selectedHost) {
                credentials = DeviceSSHCredentials()
                if selectedHost != nil { portText = "" }
                clearSelectionErrors()
            }
            SettingsFormRow(title: L10n.string("devices.port")) {
                TextField(L10n.string("devices.port"), text: $portText, prompt: Text(String(checkedPort ?? 22)))
                    .labelsHidden()
                    .accessibilityIdentifier("devices.ssh.port")
            }
            if checkedPort == nil {
                SettingsSectionNote(text: L10n.string("devices.port.invalid"))
            }
        }
        .disabled(checkTask != nil)
        .onChange(of: portText) { _, _ in
            credentials.configuration = nil
            clearSelectionErrors()
        }
    }

    @ViewBuilder
    private func candidateContent(_ candidate: DeviceCandidate) -> some View {
        if candidate.hasSSHIdentityConflict {
            identityConflict(candidate)
        } else {
            ordinaryCandidateContent(candidate)
        }
    }

    @ViewBuilder
    private func ordinaryCandidateContent(_ candidate: DeviceCandidate) -> some View {
        let relatedEntries = savedEntries(for: candidate)
        let chosenEntry = chosenEntry(for: candidate)
        if relatedEntries.isEmpty, needsLogin(candidate), let address = candidate.observation.address {
            Text(address)
                .font(.body.monospaced())
                .textSelection(.enabled)
        } else if relatedEntries.isEmpty {
            SettingsSection(title: L10n.string("devices.entry.discovered")) {
                DeviceEntryFacts(observation: candidate.observation)
            }
        } else {
            HStack(alignment: .top, spacing: BlocksVisualTokens.Spacing.sm) {
                SettingsSection(title: L10n.string("devices.entry.discovered")) {
                    DeviceEntryFacts(observation: candidate.observation)
                }
                SettingsSection(title: L10n.string("devices.entry.suggested")) {
                    if relatedEntries.count > 1 {
                        entryPicker(relatedEntries)
                    }
                    if let chosenEntry {
                        DeviceEntryFacts(observation: chosenEntry.observation, owner: ownerName(for: chosenEntry))
                    }
                }
            }
            SettingsSectionNote(
                text: L10n.string(candidate.conflictingEvidence ? "devices.ownership.conflict" : "devices.ownership.weak")
            )
        }

        if let matchedID = candidate.matchedEntryID,
           let entry = model.entries.first(where: { $0.id == matchedID }) {
            SettingsSectionNote(
                text: L10n.format("devices.entry.saved.detail", ownerName(for: entry))
            )
        } else if candidate.hasAmbiguousSSHIdentity {
            SettingsInlineFeedback(
                kind: .error,
                title: L10n.string("devices.ssh.checkFailed"),
                detail: L10n.string("devices.identity.inconclusive")
            )
        } else {
            if needsLogin(candidate) { loginForm }
            if let chosenEntry {
                confirmSameEntry(candidate, entry: chosenEntry)
            }
            saveOptions
        }
    }

    private func identityConflict(_ candidate: DeviceCandidate) -> some View {
        let relatedEntries = savedEntries(for: candidate)
        let savedEntry = chosenEntry(for: candidate)

        return VStack(alignment: .leading, spacing: SettingsLayout.sectionSpacing) {
            Label(
                L10n.string("devices.identity.changed"),
                systemImage: "exclamationmark.triangle"
            )
            .font(.callout)
            .foregroundStyle(.primary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("devices.ssh.identityConflict")

            if !isCurrentReview(candidate) {
                SettingsSectionNote(text: L10n.string("devices.identity.review.stale"))
            }

            HStack(alignment: .top, spacing: BlocksVisualTokens.Spacing.sm) {
                SettingsSection(title: L10n.string("devices.identity.saved")) {
                    if (isHub || selection != nil) && relatedEntries.count > 1 { entryPicker(relatedEntries) }
                    if let savedEntry {
                        DeviceEntryFacts(observation: savedEntry.observation, owner: ownerName(for: savedEntry))
                    }
                }
                SettingsSection(title: L10n.string("devices.identity.detected")) {
                    DeviceEntryFacts(observation: candidate.observation)
                }
            }
        }
    }

    private func entryPicker(_ entries: [DeviceServiceEntry]) -> some View {
        Picker(L10n.string("devices.entry.select"), selection: $selectedEntryID) {
            Text(L10n.string("devices.entry.select.placeholder")).tag(nil as UUID?)
            ForEach(entries) { entry in
                Text(savedEntryLabel(entry)).tag(Optional(entry.id))
            }
        }
        .labelsHidden()
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, SettingsLayout.rowVerticalPadding)
    }

    @ViewBuilder
    private var primaryAction: some View {
        if isChoosingMethod && method == .custom {
            Button(L10n.string("common.save")) {
                save { try model.addCustomDevice(name: customName, methods: suggestions) }
            }.keyboardShortcut(.defaultAction)
                .disabled(customName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("devices.custom.save")
        } else if candidate == nil, let selection {
            let action = includesSSH(selection) ? "devices.login.save" : (isHub ? "common.save" : "devices.connections.add")
            Button(L10n.string(action)) {
                saveSelection(selection)
            }
            .keyboardShortcut(.defaultAction)
            .disabled(!canSaveSelection(selection))
            .accessibilityIdentifier("devices.connections.save")
        } else if let candidate, candidate.matchedEntryID == nil {
            if candidate.hasSSHIdentityConflict {
                Button(L10n.string("devices.identity.replace.action")) {
                    guard let entry = chosenEntry(for: candidate) else { return }
                    save { try model.confirm(candidate, replacing: entry.id) }
                }
                .disabled(!canSave(candidate) || chosenEntry(for: candidate) == nil || !isCurrentReview(candidate))
                .accessibilityIdentifier("devices.confirmEntry")
            } else if !candidate.hasAmbiguousSSHIdentity {
                if let selectedDeviceID {
                    Button(L10n.string(needsLogin(candidate) ? "devices.login.save" : "devices.add.link")) {
                        verifiedSave(candidate) { try model.associate(candidate, with: selectedDeviceID, sshLogin: $0) }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave(candidate) || !model.profiles.contains(where: { $0.id == selectedDeviceID }))
                    .accessibilityIdentifier("devices.link")
                } else {
                    Button(L10n.string(needsLogin(candidate) ? "devices.login.save" : "common.save")) {
                        verifiedSave(candidate) { try model.save(candidate, nickname: nickname, sshLogin: $0) }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave(candidate))
                    .accessibilityIdentifier("devices.saveNew")
                }
            }
        } else if let entryID = candidate?.matchedEntryID, let entry = model.entries.first(where: { $0.id == entryID }) {
            Button(L10n.string("devices.profile.title")) { onSaved(entry.deviceID) }
                .accessibilityIdentifier("devices.login.openProfile")
        } else if candidate == nil && isSSH && (showsManualInput || checkError != nil) {
            Button(L10n.string(checkError == nil ? "devices.add.continue" : "common.retry"), action: beginCheck)
                .keyboardShortcut(.defaultAction)
                .disabled(!canBeginCheck)
                .accessibilityIdentifier("devices.add.continue")
        }
    }

    private func confirmSameEntry(_ candidate: DeviceCandidate, entry: DeviceServiceEntry) -> some View {
        SettingsSection(title: "") {
            SettingsActionRow(title: ownerName(for: entry), detail: L10n.string("devices.entry.useSaved.detail")) {
                Button(L10n.string(needsLogin(candidate) ? "devices.login.confirm" : "devices.entry.useSaved.action")) {
                    verifiedSave(candidate) { try model.confirm(candidate, replacing: entry.id, sshLogin: $0) }
                }
                .disabled(!canSave(candidate))
                .accessibilityIdentifier("devices.confirmEntry")
            }
        }
    }

    private var saveOptions: some View {
        SettingsSection(title: "") {
            SettingsFormRow(title: L10n.string("devices.add.saveTo")) {
                Picker(L10n.string("devices.add.saveTo"), selection: $selectedDeviceID) {
                    Text(L10n.string("devices.ownership.move.create")).tag(nil as UUID?)
                    if !model.profiles.isEmpty {
                        Section(L10n.string("devices.ownership.link")) {
                            ForEach(model.profiles) { profile in
                                Text(model.deviceChoiceLabel(profile)).tag(Optional(profile.id))
                            }
                        }
                    }
                }
                .labelsHidden()
                .accessibilityIdentifier("devices.linkTarget")
            }
            if selectedDeviceID == nil {
                SettingsRowDivider()
                SettingsFormRow(
                    title: L10n.string("devices.nickname"),
                    detail: L10n.string("devices.nickname.new")
                ) {
                    TextField(L10n.string("devices.nickname"), text: $nickname, prompt: Text(selection?.name ?? candidate?.observation.name ?? ""))
                        .labelsHidden()
                        .accessibilityIdentifier("devices.nickname")
                }
            }
        }
        .onChange(of: selectedDeviceID) { _, _ in
            clearSelectionErrors()
            if hasSavedSSH, selection?.manualSSH == true {
                selection?.manualSSH = false
                credentials = DeviceSSHCredentials()
            }
        }
        .onChange(of: nickname) { _, _ in saveError = nil }
    }

    private func savedEntries(for candidate: DeviceCandidate) -> [DeviceServiceEntry] {
        model.entries.filter { candidate.candidateEntryIDs.contains($0.id) }
    }

    private func chosenEntry(for candidate: DeviceCandidate) -> DeviceServiceEntry? {
        let entries = savedEntries(for: candidate)
        if case .review(_, let entryID) = source { return entries.first(where: { $0.id == entryID }) }
        if entries.count == 1 { return entries.first }
        return entries.first { $0.id == selectedEntryID }
    }

    private func savedEntryLabel(_ entry: DeviceServiceEntry) -> String {
        L10n.format("devices.entry.saved.label", ownerName(for: entry), entry.observation.name, entry.observation.entrySummary)
    }

    private func ownerName(for entry: DeviceServiceEntry) -> String {
        model.profiles.first(where: { $0.id == entry.deviceID }).map(model.displayName(for:))
            ?? entry.observation.name
    }

    private func canSave(_ candidate: DeviceCandidate) -> Bool {
        guard checkTask == nil, model.storageError == nil else { return false }
        if needsLogin(candidate) && (!credentials.isComplete || !interaction.loaded || interaction.accessError != nil) { return false }
        return candidate.observation.kind != .ssh || candidate.observation.hasSSHFingerprint
    }

    private func isCurrentReview(_ candidate: DeviceCandidate) -> Bool {
        guard candidate.isHistoricalReview else { return true }
        return model.pendingReviews.contains {
            $0.observation == candidate.observation && $0.candidateEntryIDs == candidate.candidateEntryIDs
        }
    }

    private func chooseMethod(_ method: DeviceAddMethod) {
        guard method != self.method else { return }
        stopCheck()
        clearReview()
        selectedHost = nil
        hostSearch = ""
        self.method = method
    }

    private func goBack() {
        stopCheck()
        if selection != nil, preparedCandidate != nil {
            preparedCandidate = nil
            selectedEntryID = nil
            return
        }
        if isHub {
            if scannedEntryIDs != nil { scannedEntryIDs = model.matchedEntryIDs }
            nearbyFocusRequest = selectedGroupID
            selectedGroupID = nil
            if selection != nil {
                selection = nil
                selectedHost = nil
                hostSearch = ""
                host = ""
                portText = ""
            }
            clearReview()
            selectedNearby = nil
        } else {
            onCancel()
        }
    }

    private func selectNearby(_ group: DeviceNearbyResults.CandidateGroup) {
        guard let candidate = group.candidates.first else { return }
        clearReview()
        selectedHost = nil
        hostSearch = ""
        selectedGroupID = group.id
        if !candidate.needsConfirmation {
            let options = DeviceConnectionSelection(name: group.name, candidates: group.candidates)
            selection = options
            host = options.host
            portText = ""
            return
        }
        selectedNearby = candidate
        if candidate.observation.kind == .ssh && !candidate.observation.hasSSHFingerprint {
            beginCheck()
        } else {
            preparedCandidate = candidate
        }
    }

    private func beginCheck() {
        guard canBeginCheck else { return }
        clearReview()

        let operation: () async throws -> DeviceCandidate
        if showsManualInput {
            operation = { try await probeManualHost() }
        } else if let selectedNearby {
            operation = { try await model.prepare(selectedNearby) }
        } else {
            return
        }

        checkTask = Task {
            do {
                let checked = try await operation()
                guard !Task.isCancelled else { return }
                preparedCandidate = checked
                checkTask = nil
            } catch {
                guard !Task.isCancelled else { return }
                checkError = error.localizedDescription
                checkTask = nil
            }
        }
    }

    private func stopCheck() {
        checkTask?.cancel()
        interaction.cancel()
        checkTask = nil
    }

    private func clearReview() {
        preparedCandidate = nil
        credentials = DeviceSSHCredentials()
        nickname = ""
        selectedDeviceID = nil
        selectedEntryID = nil
        checkError = nil
        saveError = nil
    }

    private func verifiedSave(
        _ candidate: DeviceCandidate, action: @escaping (DeviceSSHLoginRecord?) throws -> UUID
    ) {
        guard canSave(candidate) else { return }
        guard needsLogin(candidate) else {
            save { try action(nil) }
            return
        }
        clearSelectionErrors()
        checkTask = Task {
            defer { if !Task.isCancelled { checkTask = nil } }
            do {
                let login = try await interaction.verify(candidate.observation, credentials: credentials)
                guard !Task.isCancelled else { return }
                save { try action(login) }
            } catch {
                if !Task.isCancelled { checkError = error.localizedDescription }
            }
        }
    }

    private func save(_ action: () throws -> UUID) {
        do {
            let profileID = try action()
            onSaved(profileID)
        } catch {
            saveError = error.localizedDescription
        }
    }
}

private extension DeviceCandidate {
    var hasAmbiguousSSHIdentity: Bool {
        observation.kind == .ssh && conflictingEvidence && candidateEntryIDs.isEmpty
    }
}

extension DeviceObservation {
    var hasSSHFingerprint: Bool {
        evidence.contains { $0.kind.hasPrefix("ssh.") && $0.value.hasPrefix("SHA256:") }
    }
}
