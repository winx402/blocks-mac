import AppKit
import SwiftUI

@MainActor
struct DeviceDetailsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var model: DeviceManagementModel
    @Binding private var profileID: UUID
    @State private var page: Page = .profile
    @State private var expandedEntries: Set<UUID> = []
    @State private var profileOffset: CGFloat = 0
    @State private var returnFocus: ProfileFocus?
    @FocusState private var focusedAction: ProfileFocus?
    private let size: CGSize

    fileprivate enum ProfileFocus: Hashable {
        case menu
        case addConnection
        case login(UUID)
        case move(UUID)
        case review(entryID: UUID, candidateID: String)
    }

    private enum Page {
        case profile
        case addConnection(DeviceConnectionSelection)
        case appearance
        case rename
        case delete
        case login(DeviceServiceEntry)
        case move(DeviceServiceEntry)
        case review(DeviceCandidate, entryID: UUID)
    }

    init(model: DeviceManagementModel, profileID: Binding<UUID>) {
        self.model = model
        _profileID = profileID
        let screen = NSApp.keyWindow?.screen ?? NSApp.mainWindow?.screen ?? NSScreen.main
        let visibleFrame = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1024, height: 768)
        size = CGSize(
            width: min(630, max(1, visibleFrame.width - 48)),
            height: min(548, max(1, visibleFrame.height - 96))
        )
    }

    var body: some View {
        Group {
            if let profile = model.profiles.first(where: { $0.id == profileID }) {
                pageContent(profile)
            }
        }
        .frame(width: size.width, height: size.height)
        .background {
            DeviceDetailsEscapeHandler(action: handleEscape)
                .frame(width: 0, height: 0)
        }
    }

    private func handleEscape() {
        if case .profile = page {
            dismiss()
        } else {
            showProfile()
        }
    }

    @ViewBuilder
    private func pageContent(_ profile: DeviceProfile) -> some View {
        let entries = model.savedEntries(for: profile.id)
        let name = model.displayName(for: profile)
        let appearance = DeviceCardStyle.appearance(for: profile, entries: entries)
        let canSave = model.storageError == nil

        switch page {
        case .profile:
            profilePage(profile: profile, entries: entries, name: name, appearance: appearance)
        case .addConnection(let selection):
            DeviceAddForm(
                model: model,
                source: .supplement(profile.id, selection),
                colorHex: appearance.colorHex,
                onCancel: showProfile,
                onSaved: { id in
                    returnFocus = nil
                    openProfile(id)
                    model.requestReachabilityCheck()
                }
            )
        case .appearance:
            DeviceAppearanceEditor(
                name: name,
                appearance: appearance,
                canSave: canSave,
                onCancel: showProfile
            ) { appearance in
                try model.setAppearance(appearance, for: profile.id)
                showProfile()
            }
        case .rename:
            DeviceProfileRenamePage(
                profile: profile,
                colorHex: appearance.colorHex,
                canSave: canSave,
                onCancel: showProfile
            ) { nickname in
                try model.rename(profile.id, nickname: nickname)
                showProfile()
            }
        case .delete:
            DeviceProfileDeletePage(
                name: name,
                entryCount: entries.count,
                colorHex: appearance.colorHex,
                canSave: canSave,
                onCancel: showProfile
            ) {
                try model.deleteProfile(profile.id)
                dismiss()
            }
        case .login(let entry):
            DeviceSSHVerifyPage(model: model, entry: entry, colorHex: appearance.colorHex, onBack: showProfile)
        case .move(let entry):
            DeviceEntryOwnershipPage(
                model: model,
                entry: entry,
                owner: profile,
                colorHex: appearance.colorHex,
                onCancel: showProfile,
                onMoved: openProfile
            )
        case .review(let candidate, let entryID):
            DeviceAddForm(
                model: model,
                source: .review(candidate, entryID: entryID),
                colorHex: appearance.colorHex,
                onCancel: showProfile,
                onSaved: openProfile
            )
        }
    }

    private func profilePage(
        profile: DeviceProfile,
        entries: [DeviceServiceEntry],
        name: String,
        appearance: DeviceAppearance
    ) -> some View {
        DeviceProfilePage(
            title: L10n.string("devices.profile.title"),
            colorHex: appearance.colorHex,
            navigation: .close { dismiss() },
            scrollRestoration: ("devices.details.profile.\(profile.id)", $profileOffset)
        ) {
            Menu {
                Button {
                    showPage(.appearance, from: .menu)
                } label: {
                    Label(L10n.string("devices.profile.appearance.edit"), systemImage: "paintpalette")
                }
                .accessibilityIdentifier("devices.details.appearance")

                Button {
                    showPage(.rename, from: .menu)
                } label: {
                    Label(L10n.string("devices.profile.rename"), systemImage: "pencil")
                }
                .accessibilityIdentifier("devices.details.rename")

                Divider()

                Button(role: .destructive) {
                    showPage(.delete, from: .menu)
                } label: {
                    Label(L10n.string("devices.delete.confirm.action"), systemImage: "trash")
                }
                .accessibilityIdentifier("devices.details.delete")
            } label: {
                Label(L10n.string("devices.profile.actions"), systemImage: "ellipsis")
                    .labelStyle(.iconOnly)
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 22, height: 22)
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(model.storageError != nil)
            .help(L10n.string("devices.profile.actions"))
            .accessibilityLabel(L10n.string("devices.profile.actions"))
            .accessibilityIdentifier("devices.details.menu")
            .focused($focusedAction, equals: .menu)
        } content: {
            DeviceProfileBanner(name: name, appearance: appearance)

            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.string("devices.profile.connections"))
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)

                if entries.isEmpty {
                    Text(L10n.string("devices.profile.connections.empty"))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .blocksSurface(.section)
                        .accessibilityIdentifier("devices.details.entries.empty")
                    LabeledContent(L10n.string("devices.details.createdAt"),
                                   value: profile.createdAt.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    DeviceReachabilityTimeline(expirations: model.reachabilityExpirationDates(for: entries)) { now in
                        VStack(spacing: 0) {
                            ForEach(entries) { entry in
                                let isExpanded = expandedEntries.contains(entry.id)
                                if entry.id != entries.first?.id {
                                    Divider()
                                }
                                DeviceConnectionRow(
                                    entry: entry,
                                    status: model.connectionStatus(for: entry, now: now),
                                    identityReviews: model.pendingReviews.filter {
                                        $0.hasSSHIdentityConflict && $0.candidateEntryIDs.contains(entry.id)
                                    },
                                    isExpanded: isExpanded,
                                    canMove: model.storageError == nil,
                                    onToggle: { toggleEntry(entry.id) },
                                    onLogin: { showPage(.login(entry), from: .login(entry.id)) },
                                    onMove: { showPage(.move(entry), from: .move(entry.id)) },
                                    onReview: { showPage(.review($0, entryID: entry.id), from: .review(entryID: entry.id, candidateID: $0.id)) },
                                    profileFocus: $focusedAction
                                )
                            }
                        }
                    }
                    .blocksSurface(.section)
                }
            }

            DeviceAvailableConnections(
                model: model, profileID: profile.id, name: name, entries: entries,
                onSelect: { showPage(.addConnection($0), from: .addConnection) }
            )
            .focused($focusedAction, equals: .addConnection)
        } actions: {
            EmptyView()
        }
        .task {
            guard let returnFocus else { return }
            await Task.yield()
            focusedAction = returnFocus
            self.returnFocus = nil
        }
    }

    private func showPage(_ nextPage: Page, from action: ProfileFocus) {
        returnFocus = action
        page = nextPage
    }

    private func toggleEntry(_ id: UUID) {
        if !expandedEntries.insert(id).inserted {
            expandedEntries.remove(id)
        }
    }

    private func showProfile() {
        page = .profile
    }

    private func openProfile(_ id: UUID) {
        if profileID != id {
            profileID = id
            expandedEntries.removeAll()
            profileOffset = 0
            returnFocus = .menu
        }
        showProfile()
    }
}

private struct DeviceAvailableConnections: View {
    @ObservedObject var model: DeviceManagementModel
    let profileID: UUID
    let name: String
    let entries: [DeviceServiceEntry]
    let onSelect: (DeviceConnectionSelection) -> Void

    @State private var observations: [DeviceCandidate] = []
    @State private var discoveryFailed = false
    @State private var isScanning = false

    var body: some View {
        let saved = Set(entries.map(\.observation.kind))
        let missing = Set(DeviceServiceKind.allCases).subtracting(saved)
        let available = model.availableConnections(for: profileID, from: observations)
            .filter { missing.contains($0.observation.kind) }
        let manual = missing.contains(.ssh) && !available.contains { $0.observation.kind == .ssh }
        let shouldDiscover = !entries.isEmpty && !missing.isEmpty
        VStack(alignment: .leading, spacing: 0) {
            if isScanning {
                ProgressView(L10n.string("devices.connections.searching"))
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if !available.isEmpty || manual || discoveryFailed {
                VStack(alignment: .leading, spacing: BlocksVisualTokens.Spacing.sm) {
                    Text(L10n.string("devices.connections.available"))
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                    VStack(spacing: 0) {
                        ForEach(available) { item in
                            addRow(title: item.observation.protocolName,
                                   detail: item.observation.address,
                                   id: item.observation.kind.rawValue) {
                                onSelect(DeviceConnectionSelection(name: name, candidates: [item]))
                            }
                        }
                        if manual {
                            if !available.isEmpty { Divider() }
                            addRow(title: L10n.string("devices.connections.manualSSH"), detail: nil, id: "manual") {
                                onSelect(DeviceConnectionSelection(
                                    name: name, candidates: [],
                                    host: entries.first?.observation.host, manualSSH: true
                                ))
                            }
                        }
                    }
                    .blocksSurface(.section)
                    if discoveryFailed {
                        Text(L10n.string("devices.discovery.partial")).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .disabled(model.storageError != nil)
        .task(id: profileID) {
            observations = []
            discoveryFailed = false
            guard shouldDiscover, model.storageError == nil else { return }
            isScanning = true
            defer { isScanning = false }
            do {
                let result = try await model.discoverConnections()
                if !Task.isCancelled { observations = result }
            } catch {
                if !Task.isCancelled { discoveryFailed = true }
            }
        }
    }

    private func addRow(title: String, detail: String?, id: String, action: @escaping () -> Void) -> some View {
        BlocksInteractiveRowButton(action: action) {
            HStack(spacing: BlocksVisualTokens.Spacing.md) {
                Image(systemName: "plus.circle").foregroundStyle(.tint).frame(width: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.callout.weight(.semibold))
                    if let detail { Text(detail).font(.caption.monospaced()).foregroundStyle(.secondary) }
                }
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(.secondary)
            }
            .padding(10)
            .contentShape(Rectangle())
        }
        .accessibilityIdentifier("devices.details.add." + id)
    }
}

private struct DeviceDetailsEscapeHandler: NSViewRepresentable {
    let action: () -> Void

    func makeNSView(context: Context) -> KeyView {
        KeyView()
    }

    func updateNSView(_ view: KeyView, context: Context) {
        view.action = action
    }

    static func dismantleNSView(_ view: KeyView, coordinator: Void) {
        view.stopMonitoring()
    }

    final class KeyView: NSView {
        var action: (() -> Void)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopMonitoring()
            guard window != nil else { return }
            // Handle Escape before the sheet can dismiss itself from a text field.
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window,
                      event.window === window, event.keyCode == 53,
                      event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
                      (window.firstResponder as? NSTextInputClient)?.hasMarkedText() != true else { return event }
                if !event.isARepeat { self.action?() }
                return nil
            }
        }

        func stopMonitoring() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }
    }
}

enum DeviceProfileNavigation {
    case close(() -> Void)
    case back(() -> Void)
}

struct DeviceProfilePage<HeaderActions: View, Content: View, Actions: View>: View {
    @Environment(\.colorScheme) private var colorScheme

    let title: String
    var subtitle: String? = nil
    let colorHex: String
    let navigation: DeviceProfileNavigation
    var scrollRestoration: (id: String, offset: Binding<CGFloat>)? = nil
    @ViewBuilder var headerActions: HeaderActions
    @ViewBuilder var content: Content
    @ViewBuilder var actions: Actions

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                if case .back(let action) = navigation {
                    navigationButton("common.back", systemImage: "chevron.backward", action: action)
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                        .accessibilityIdentifier("devices.details.back")
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.title2.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    if let subtitle {
                        Text(subtitle)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: 6) {
                    headerActions
                    if case .close(let action) = navigation {
                        navigationButton("common.close", systemImage: "xmark", action: action)
                            .keyboardShortcut(.cancelAction)
                            .accessibilityIdentifier("devices.details.close")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    content
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
                .background {
                    if let scrollRestoration {
                        SettingsScrollPositionBridge(
                            restorationID: scrollRestoration.id,
                            offset: scrollRestoration.offset
                        )
                        .frame(width: 0, height: 0)
                    }
                }
            }

            if Actions.self != EmptyView.self {
                Divider()
                HStack(spacing: 8) {
                    Spacer()
                    actions
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            DeviceCardStyle.gradient(hex: colorHex, surface: .panel, scheme: colorScheme)
                .allowsHitTesting(false)
        }
        .blocksBackground(.content)
    }

    private func navigationButton(_ key: String, systemImage: String, action: @escaping () -> Void) -> some View {
        let label = L10n.string(key)
        return Button(action: action) {
            Label(label, systemImage: systemImage)
                .labelStyle(.iconOnly)
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 22, height: 22)
        }
        .fixedSize()
        .help(label)
        .accessibilityLabel(label)
    }

}

private struct DeviceConnectionRow: View {
    let entry: DeviceServiceEntry
    let status: DeviceConnectionStatus
    let identityReviews: [DeviceCandidate]
    let isExpanded: Bool
    let canMove: Bool
    let onToggle: () -> Void
    let onLogin: () -> Void
    let onMove: () -> Void
    let onReview: (DeviceCandidate) -> Void
    let profileFocus: FocusState<DeviceDetailsSheet.ProfileFocus?>.Binding

    private var observation: DeviceObservation { entry.observation }
    private var address: String { observation.address ?? L10n.string("devices.address.unavailable") }
    private var serviceTitle: String {
        observation.kind == .ssh ? L10n.string("devices.profile.connections.ssh") : observation.protocolName
    }
    private var identityWarning: String? {
        identityReviews.isEmpty ? nil : L10n.string("devices.identity.review")
    }

    var body: some View {
        let appearance = statusAppearance
        let title = L10n.string(appearance.key)
        let summary = identityWarning.map { L10n.format("devices.entry.fact", title, $0) } ?? title
        let expansion = L10n.string(isExpanded ? "devices.profile.expanded" : "devices.profile.collapsed")

        VStack(alignment: .leading, spacing: 0) {
            Button(action: onToggle) {
                HStack(spacing: 10) {
                    Image(systemName: observation.kind == .ssh ? "terminal" : "link")
                        .font(.system(size: 15, weight: .medium))
                        .frame(width: 34, height: 34)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: BlocksVisualTokens.CornerRadius.control))
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(serviceTitle)
                            .font(.callout.weight(.semibold))
                        Text(address)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(address)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    if let identityWarning {
                        Label(identityWarning, systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .accessibilityHidden(true)
                    }

                    HStack(spacing: BlocksVisualTokens.Spacing.xs) {
                        DeviceStatusDot(color: appearance.color)
                        Text(title)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .accessibilityHidden(true)

                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.format("devices.entry.fact", serviceTitle, address))
            .help(summary)
            .accessibilityValue(L10n.format("devices.entry.fact", summary, expansion))
            .accessibilityIdentifier("devices.details.entry")

            if isExpanded {
                Divider()
                    .padding(.horizontal, 10)

                VStack(alignment: .leading, spacing: 8) {
                    fact("devices.profile.serviceName", value: observation.name)
                    fact("devices.address", value: address)
                    fact("devices.profile.addedSource", value: addedSourceLabel)
                    fact("devices.status.serviceReachability", value: serviceReachability)
                    fact("devices.status.session", value: L10n.string(sessionKey))
                    if observation.kind == .ssh {
                        fact("devices.login.verification", value: L10n.string(verificationKey))
                        if let login = entry.sshLogin {
                            if let alias = login.alias { fact("devices.config.host", value: alias) }
                            fact("devices.login.username", value: login.username)
                            fact("devices.login.method", value: authenticationMethod(login.method))
                            let style = Date.FormatStyle(date: .abbreviated, time: .standard, locale: L10n.languageDisplayLocale)
                            fact("devices.login.lastSuccess", value: login.verifiedAt.formatted(style))
                        } else {
                            fact("devices.login.method", value: L10n.string("devices.login.verification.unverified"))
                        }
                        if identityReviews.isEmpty {
                            Button(L10n.string(verifyActionKey), action: onLogin)
                                .focused(profileFocus, equals: .login(entry.id))
                                .accessibilityIdentifier("devices.details.verifyLogin")
                        }
                    }
                    ForEach(identityReviews, id: \.observation) { review in
                        Button(action: { onReview(review) }) {
                            Label(reviewTitle(review), systemImage: "exclamationmark.triangle")
                        }
                        .accessibilityHint(L10n.format("devices.identity.review.accessibility", address))
                        .focused(profileFocus, equals: .review(entryID: entry.id, candidateID: review.id))
                        .accessibilityIdentifier("devices.details.reviewSSHIdentity")
                    }
                    DeviceEntryEvidence(observation: observation)
                    Button(L10n.string("devices.profile.changeAssignment"), action: onMove)
                        .disabled(!canMove)
                        .accessibilityLabel(L10n.format("devices.ownership.move.accessibility", observation.name))
                        .accessibilityIdentifier("devices.details.moveEntry")
                    .focused(profileFocus, equals: .move(entry.id))
                        .padding(.top, 2)
                }
                .padding(12)
            }
        }
    }

    private var statusAppearance: (key: String, color: Color) {
        switch (status.session, status.reachability.kind, status.availability, status.verification) {
        case (.connected, _, _, _): ("devices.status.connected", .blue)
        case (.connecting, _, _, _): ("devices.status.connecting", .gray)
        case (_, .unreachable, _, _): ("devices.status.unreachable", .red)
        case (_, _, .available, _): ("devices.status.available", .green)
        case (_, _, _, .failed): ("devices.status.authenticationFailed", .red)
        case (_, .reachable, _, _): ("devices.status.reachable", .green)
        default: ("devices.status.unknown", .gray)
        }
    }

    private var serviceReachability: String {
        let key = switch status.reachability.kind {
        case .reachable: "devices.status.reachable"
        case .unreachable: "devices.status.unreachable"
        case .unknown: "devices.status.unknown"
        }
        let title = L10n.string(key)
        guard status.session != .connected, let checkedAt = status.reachability.at else { return title }
        let style = Date.FormatStyle(date: .abbreviated, time: .shortened, locale: L10n.languageDisplayLocale)
        let timestamp = L10n.format("devices.status.timestamp", checkedAt.formatted(style))
        return L10n.format("devices.entry.fact", title, timestamp)
    }

    private var sessionKey: String {
        switch status.session {
        case .connected: "devices.status.connected"
        case .connecting: "devices.status.connecting"
        case .disconnected: "devices.status.disconnected"
        }
    }

    private var verificationKey: String {
        switch status.verification {
        case .succeeded: "devices.login.verification.succeeded"
        case .failed: "devices.login.verification.failed"
        case .unverified: "devices.login.verification.unverified"
        case .expired: "devices.login.verification.expired"
        }
    }

    private var verifyActionKey: String {
        entry.sshLogin == nil && status.verification == .unverified ? "devices.login.verify" : "devices.login.reverify"
    }

    private func authenticationMethod(_ method: DeviceSSHAuthMethod) -> String {
        switch method {
        case .automatic: L10n.string("devices.config.automatic")
        case .password: L10n.string("devices.login.password")
        case .agent: "SSH Agent"
        case .privateKey: L10n.string("devices.login.privateKey")
        }
    }

    private func reviewTitle(_ review: DeviceCandidate) -> String {
        let title = L10n.string("devices.identity.review.action")
        guard identityReviews.count > 1 else { return title }
        return L10n.format("devices.identity.review.address", title, review.observation.address ?? address, review.observation.lastSeen)
    }

    private var addedSourceLabel: String {
        guard let source = entry.addedSource, !source.isEmpty else {
            return L10n.string("devices.profile.source.unrecorded")
        }
        if source == "ssh-config" { return L10n.string("devices.hosts.source") }
        if source == "manual" {
            return L10n.string("devices.source.manual")
        }
        if source.hasPrefix("bonjour:") {
            return L10n.string("devices.profile.source.bonjour")
        }
        return source
    }

    private func fact(_ key: String, value: String) -> some View {
        Text(L10n.format("devices.entry.fact", L10n.string(key), value))
            .font(.callout)
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
    }
}

private struct DeviceProfileRenamePage: View {
    let profile: DeviceProfile
    let colorHex: String
    let canSave: Bool
    let onCancel: () -> Void
    let onSave: (String?) throws -> Void

    @State private var nickname = ""
    @State private var errorMessage: String?
    @FocusState private var nameFocused: Bool

    var body: some View {
        DeviceProfilePage(title: L10n.string("devices.profile.rename"), colorHex: colorHex, navigation: .back(onCancel)) {
            EmptyView()
        } content: {
            SettingsSection(title: L10n.string("devices.nickname")) {
                TextField(L10n.string("devices.nickname"), text: $nickname)
                    .textFieldStyle(.roundedBorder)
                    .focused($nameFocused)
                    .accessibilityIdentifier("devices.details.nickname")
            }
            if let errorMessage {
                SettingsInlineFeedback(kind: .error, title: L10n.string("devices.saveFailed"), detail: errorMessage)
            }
        } actions: {
            Button(L10n.string("common.cancel"), action: onCancel)
                .keyboardShortcut(.cancelAction)
            Button(L10n.string("common.save"), action: save)
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!canSave || normalizedNickname == profile.nickname)
                .accessibilityIdentifier("devices.details.save")
        }
        .onAppear {
            nickname = profile.nickname ?? ""
            nameFocused = true
        }
    }

    private var normalizedNickname: String? {
        let value = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private func save() {
        do {
            try onSave(normalizedNickname)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private struct DeviceProfileDeletePage: View {
    let name: String
    let entryCount: Int
    let colorHex: String
    let canSave: Bool
    let onCancel: () -> Void
    let onDelete: () throws -> Void

    @State private var errorMessage: String?

    var body: some View {
        DeviceProfilePage(
            title: L10n.format("devices.delete.confirm.title", name),
            colorHex: colorHex,
            navigation: .back(onCancel)
        ) {
            EmptyView()
        } content: {
            Text(L10n.format("devices.delete.confirm.message", entryCount.formatted()))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(.red.opacity(0.07), in: RoundedRectangle(cornerRadius: BlocksVisualTokens.Layout.settingsGroupCornerRadius))
            if let errorMessage {
                SettingsInlineFeedback(kind: .error, title: L10n.string("devices.delete.failed"), detail: errorMessage)
                    .accessibilityIdentifier("devices.delete.error")
            }
        } actions: {
            Button(L10n.string("common.cancel"), role: .cancel, action: onCancel)
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("devices.delete.cancel")
            Button(L10n.string("devices.delete.confirm.action"), role: .destructive, action: delete)
                .disabled(!canSave)
                .accessibilityIdentifier("devices.delete.confirm")
        }
    }

    private func delete() {
        do {
            try onDelete()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

@MainActor
private struct DeviceEntryOwnershipPage: View {
    @ObservedObject var model: DeviceManagementModel
    let entry: DeviceServiceEntry
    let owner: DeviceProfile
    let colorHex: String
    let onCancel: () -> Void
    let onMoved: (UUID) -> Void

    @State private var mode: Mode = .existing
    @State private var selectedID: UUID?
    @State private var nickname = ""
    @State private var emptyPolicy: DeviceEmptyProfilePolicy?
    @State private var errorMessage: String?

    private enum Mode {
        case existing
        case new
    }

    private var alternatives: [DeviceProfile] { model.profiles.filter { $0.id != owner.id } }
    private var isLastEntry: Bool { model.savedEntries(for: owner.id).count == 1 }
    private var normalizedName: String { nickname.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var destination: DeviceOwnershipDestination? {
        switch mode {
        case .existing:
            guard let selectedID, alternatives.contains(where: { $0.id == selectedID }) else { return nil }
            return .existing(selectedID)
        case .new:
            return normalizedName.isEmpty ? nil : .newProfile(nickname: normalizedName)
        }
    }

    var body: some View {
        DeviceProfilePage(
            title: L10n.string("devices.profile.changeAssignment"),
            subtitle: L10n.format("devices.entry.fact", model.displayName(for: owner), entry.observation.entrySummary),
            colorHex: colorHex,
            navigation: .back(onCancel)
        ) {
            EmptyView()
        } content: {
            HStack(spacing: 8) {
                targetButton(.existing, key: "devices.profile.move.existing")
                    .disabled(alternatives.isEmpty)
                targetButton(.new, key: "devices.ownership.move.create")
            }

            if mode == .existing {
                Picker(L10n.string("devices.ownership.move.destination"), selection: $selectedID) {
                    Text(L10n.string("devices.profile.move.chooseExisting")).tag(nil as UUID?)
                    ForEach(alternatives) { profile in
                        Text(model.deviceChoiceLabel(profile)).tag(Optional(profile.id))
                    }
                }
                .accessibilityIdentifier("devices.move.destination")
            } else {
                let label = L10n.string("devices.profile.move.newName")
                VStack(alignment: .leading, spacing: 6) {
                    Text(label)
                    TextField(label, text: $nickname)
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel(label)
                        .accessibilityIdentifier("devices.move.nickname")
                }
            }

            if isLastEntry {
                VStack(alignment: .leading, spacing: 8) {
                    let title = L10n.format("devices.profile.move.lastAddress", model.displayName(for: owner))
                    Text(title).font(.headline)
                        .accessibilityAddTraits(.isHeader)
                    policyButton(.archive, key: "devices.profile.move.archive")
                    policyButton(.keep, key: "devices.profile.move.keep")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: BlocksVisualTokens.Layout.settingsGroupCornerRadius))
            }

            if let errorMessage {
                SettingsInlineFeedback(
                    kind: .error,
                    title: L10n.string("devices.ownership.move.failed"),
                    detail: errorMessage
                )
            }
        } actions: {
            Button(L10n.string("common.cancel"), action: onCancel)
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("devices.move.cancel")
            Button(
                L10n.string(mode == .new ? "devices.profile.move.createAndMove" : "devices.ownership.move.confirm"),
                action: move
            )
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(destination == nil || (isLastEntry && emptyPolicy == nil) || model.storageError != nil)
            .accessibilityIdentifier("devices.move.confirm")
        }
        .onAppear {
            mode = alternatives.isEmpty ? .new : .existing
            nickname = entry.observation.name
        }
        .onChange(of: selectedID) { _, _ in errorMessage = nil }
        .onChange(of: nickname) { _, _ in errorMessage = nil }
        .onChange(of: emptyPolicy) { _, _ in errorMessage = nil }
    }

    private func targetButton(_ target: Mode, key: String) -> some View {
        Button {
            mode = target
            errorMessage = nil
        } label: {
            Label(L10n.string(key), systemImage: mode == target ? "largecircle.fill.circle" : "circle")
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(
                    mode == target ? Color.accentColor.opacity(0.13) : Color.primary.opacity(0.04),
                    in: RoundedRectangle(cornerRadius: BlocksVisualTokens.CornerRadius.control)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(mode == target ? .isSelected : [])
    }

    private func policyButton(_ policy: DeviceEmptyProfilePolicy, key: String) -> some View {
        Button {
            emptyPolicy = policy
        } label: {
            Label(L10n.string(key), systemImage: emptyPolicy == policy ? "largecircle.fill.circle" : "circle")
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(emptyPolicy == policy ? .isSelected : [])
        .accessibilityIdentifier(policy == .archive ? "devices.move.archive" : "devices.move.keep")
    }

    private func move() {
        guard let destination, !isLastEntry || emptyPolicy != nil else { return }
        do {
            let target = try model.move(
                entryID: entry.id,
                from: owner.id,
                to: destination,
                emptyPolicy: isLastEntry ? emptyPolicy : nil
            )
            onMoved(target)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

struct DeviceEntryFacts: View {
    let observation: DeviceObservation
    var owner: String? = nil
    var status: SettingsRowStatus? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: BlocksVisualTokens.Spacing.xs) {
            Text(observation.name)
                .font(.body.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
            if let owner {
                fact(L10n.string("devices.entry.owner"), value: owner)
            }
            Text(observation.protocolName)
                .font(.callout)
                .foregroundStyle(.secondary)
            if let status {
                Label(status.message, systemImage: status.kind.systemImage)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(status.kind == .information ? Color.secondary : status.kind.color)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let address = observation.address {
                fact(L10n.string("devices.address"), value: address)
            }
            if let model = observation.model, !model.isEmpty {
                fact(L10n.string("devices.model"), value: model)
            }
            fact(L10n.string("devices.source"), value: observation.sourceLabel)
            fact(L10n.string("devices.lastSeen"), value: observation.lastSeen)
            DeviceEntryEvidence(observation: observation)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, BlocksVisualTokens.Spacing.sm)
    }

    private func fact(_ title: String, value: String) -> some View {
        Text(L10n.format("devices.entry.fact", title, value))
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }
}

private struct DeviceEntryEvidence: View {
    let observation: DeviceObservation

    var body: some View {
        if observation.kind != .ssh && !observation.evidence.isEmpty {
            VStack(alignment: .leading, spacing: BlocksVisualTokens.Spacing.xxs) {
                ForEach(Array(observation.evidence.enumerated()), id: \.offset) { _, item in
                    Text(evidenceLabel(item.kind))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Text(item.value)
                        .font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func evidenceLabel(_ kind: String) -> String {
        if kind == "airplay.deviceid" {
            return L10n.string("devices.evidence.airplayID")
        }
        return kind
    }
}
