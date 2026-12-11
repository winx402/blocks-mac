import SwiftUI

enum DeviceAddSource {
    case hub
    case review(DeviceCandidate, entryID: UUID)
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

    @State private var method: DeviceAddMethod = .nearby
    @State private var scannedEntryIDs: Set<UUID>?
    @State private var expandedNearbyGroupID: String?
    @State private var expandedSavedProfileID: UUID?
    @State private var nearbyScrollOffset: CGFloat = 0
    @State private var nearbyFocusRequest: String?
    @State private var selectedNearby: DeviceCandidate?
    @State private var host = ""
    @State private var portText = "22"
    @State private var nickname = ""
    @State private var selectedDeviceID: UUID?
    @State private var selectedEntryID: UUID?
    @State private var preparedCandidate: DeviceCandidate?
    @State private var checkTask: Task<Void, Never>?
    @State private var checkError: String?
    @State private var saveError: String?
    @FocusState private var hostFocused: Bool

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

                if isChoosingMethod {
                    methodToolbar
                }

                if let candidate {
                    candidateContent(candidate)
                } else if let selectedNearby {
                    SettingsSection(title: L10n.string("devices.entry.discovered")) {
                        DeviceEntryFacts(observation: selectedNearby.observation)
                    }
                } else if showsManualInput {
                    manualForm
                } else if isChoosingMethod {
                    DeviceNearbyIntake(
                        model: model,
                        scannedEntryIDs: $scannedEntryIDs,
                        expandedGroupID: $expandedNearbyGroupID,
                        expandedProfileID: $expandedSavedProfileID,
                        focusRequest: $nearbyFocusRequest,
                        onSelect: selectNearby
                    )
                }

                checkFeedback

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
            Button(L10n.string(!isHub || candidate?.matchedEntryID == nil ? "common.cancel" : "common.close")) {
                stopCheck()
                onCancel()
            }
            .keyboardShortcut(.cancelAction)
            .accessibilityIdentifier("devices.add.cancel")

            primaryAction
        }
        .textFieldStyle(.roundedBorder)
        .onDisappear(perform: stopCheck)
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
        isHub && selectedNearby == nil && candidate == nil
    }

    private var showsManualInput: Bool {
        isChoosingMethod && method == .manual
    }

    private var methodToolbar: some View {
        DeviceAddMethodPicker(selection: Binding(get: { method }, set: chooseMethod))
            .frame(maxWidth: .infinity)
            .overlay(alignment: .trailing) {
                if method == .nearby && model.storageError == nil {
                    let title = L10n.string("devices.add.rescan")
                    Button {
                        expandedNearbyGroupID = nil
                        expandedSavedProfileID = nil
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
        return L10n.string(isSSH ? "devices.addSSH" : "devices.addEntry")
    }

    private var checkedPort: Int? {
        let input = portText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard input.utf8.allSatisfy({ (48...57).contains($0) }),
              let port = Int(input), (1...65_535).contains(port) else { return nil }
        return port
    }

    private var canBeginCheck: Bool {
        guard isHub, checkTask == nil, model.storageError == nil else { return false }
        if showsManualInput {
            return !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && checkedPort != nil
        }
        return selectedNearby?.observation.kind == .ssh
    }

    private var manualForm: some View {
        SettingsSection(title: L10n.string("devices.address")) {
            SettingsFormRow(title: L10n.string("devices.host")) {
                TextField(L10n.string("devices.host"), text: $host, prompt: Text("mac.local"))
                    .labelsHidden()
                    .focused($hostFocused)
                    .accessibilityIdentifier("devices.ssh.host")
            }
            SettingsRowDivider()
            SettingsFormRow(title: L10n.string("devices.port")) {
                TextField(L10n.string("devices.port"), text: $portText, prompt: Text("22"))
                    .labelsHidden()
                    .accessibilityIdentifier("devices.ssh.port")
            }
            if checkedPort == nil {
                SettingsSectionNote(text: L10n.string("devices.port.invalid"))
            }
        }
        .disabled(checkTask != nil)
        .onAppear { hostFocused = true }
        .onChange(of: host) { _, _ in checkError = nil }
        .onChange(of: portText) { _, _ in checkError = nil }
    }

    @ViewBuilder
    private var checkFeedback: some View {
        if checkTask != nil {
            HStack(spacing: BlocksVisualTokens.Spacing.sm) {
                ProgressView().controlSize(.small)
                Text(L10n.string("devices.ssh.checking")).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("devices.ssh.checking")
        }
        if let checkError {
            SettingsInlineFeedback(kind: .error, title: L10n.string("devices.ssh.checkFailed"), detail: checkError)
                .accessibilityIdentifier("devices.ssh.checkError")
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
        if relatedEntries.isEmpty {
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
            SettingsInlineFeedback(
                kind: .warning,
                title: candidate.reviewStatus.message,
                detail: L10n.string(candidate.conflictingEvidence ? "devices.ownership.conflict" : "devices.ownership.weak")
            )
        }

        if let matchedID = candidate.matchedEntryID,
           let entry = model.entries.first(where: { $0.id == matchedID }) {
            SettingsInlineFeedback(
                kind: .success,
                title: L10n.string("devices.entry.saved"),
                detail: L10n.format("devices.entry.saved.detail", ownerName(for: entry))
            )
        } else if candidate.hasAmbiguousSSHIdentity {
            SettingsInlineFeedback(
                kind: .error,
                title: L10n.string("devices.ssh.checkFailed"),
                detail: L10n.string("devices.identity.inconclusive")
            )
        } else {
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
            SettingsInlineFeedback(
                kind: .warning,
                title: L10n.string("devices.identity.review"),
                detail: L10n.string("devices.identity.changed")
            )
            .accessibilityIdentifier("devices.ssh.identityConflict")

            if !isCurrentReview(candidate) {
                SettingsSectionNote(text: L10n.string("devices.identity.review.stale"))
            }

            HStack(alignment: .top, spacing: BlocksVisualTokens.Spacing.sm) {
                SettingsSection(title: L10n.string("devices.identity.saved")) {
                    if isHub && relatedEntries.count > 1 { entryPicker(relatedEntries) }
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
        if let candidate, candidate.matchedEntryID == nil {
            if candidate.hasSSHIdentityConflict {
                Button(L10n.string("devices.identity.replace.action")) {
                    guard let entry = chosenEntry(for: candidate) else { return }
                    save { try model.confirm(candidate, replacing: entry.id) }
                }
                .disabled(!canSave(candidate) || chosenEntry(for: candidate) == nil || !isCurrentReview(candidate))
                .accessibilityIdentifier("devices.confirmEntry")
            } else if !candidate.hasAmbiguousSSHIdentity {
                if let selectedDeviceID {
                    Button(L10n.string("devices.add.link")) {
                        save { try model.associate(candidate, with: selectedDeviceID) }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave(candidate) || !model.profiles.contains(where: { $0.id == selectedDeviceID }))
                    .accessibilityIdentifier("devices.link")
                } else {
                    Button(L10n.string("common.save")) {
                        save { try model.save(candidate, nickname: nickname) }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave(candidate))
                    .accessibilityIdentifier("devices.saveNew")
                }
            }
        } else if candidate == nil && isSSH && (showsManualInput || checkError != nil) {
            Button(L10n.string(checkError == nil ? "devices.add.continue" : "common.retry"), action: beginCheck)
                .keyboardShortcut(.defaultAction)
                .disabled(!canBeginCheck)
                .accessibilityIdentifier("devices.add.continue")
        }
    }

    private func confirmSameEntry(_ candidate: DeviceCandidate, entry: DeviceServiceEntry) -> some View {
        SettingsSection(title: L10n.string("devices.entry.useSaved")) {
            SettingsActionRow(title: ownerName(for: entry), detail: L10n.string("devices.entry.useSaved.detail")) {
                Button(L10n.string("devices.entry.useSaved.action")) {
                    save { try model.confirm(candidate, replacing: entry.id) }
                }
                .disabled(!canSave(candidate))
                .accessibilityIdentifier("devices.confirmEntry")
            }
        }
    }

    private var saveOptions: some View {
        SettingsSection(title: L10n.string("devices.ownership.title")) {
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
                    TextField(L10n.string("devices.nickname"), text: $nickname, prompt: Text(candidate?.observation.name ?? ""))
                        .labelsHidden()
                        .accessibilityIdentifier("devices.nickname")
                }
            }
        }
        .onChange(of: selectedDeviceID) { _, _ in saveError = nil }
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
        self.method = method
    }

    private func goBack() {
        stopCheck()
        if isHub {
            nearbyFocusRequest = selectedNearby?.id
            clearReview()
            selectedNearby = nil
        } else {
            onCancel()
        }
    }

    private func selectNearby(_ candidate: DeviceCandidate) {
        clearReview()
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
        if showsManualInput, let checkedPort {
            let host = host
            operation = { try await model.probeSSH(host: host, port: checkedPort) }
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
        checkTask = nil
    }

    private func clearReview() {
        preparedCandidate = nil
        nickname = ""
        selectedDeviceID = nil
        selectedEntryID = nil
        checkError = nil
        saveError = nil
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
