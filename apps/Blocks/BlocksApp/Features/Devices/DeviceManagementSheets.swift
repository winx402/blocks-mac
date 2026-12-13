import AppKit
import SwiftUI

@MainActor
struct DeviceDetailsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var model: DeviceManagementModel
    @Binding private var profileID: UUID
    @State private var page: Page = .profile
    @AppStorage("devices.localIdentity.v1") private var localData = Data()
    @State private var pickingProduct = false
    @State private var fromCatalog = false
    @State private var featureError: String?
    @State private var profileOffset: CGFloat = 0
    @State private var returnFocus: ProfileFocus?
    @FocusState private var focusedAction: ProfileFocus?
    private let size: CGSize

    fileprivate enum ProfileFocus: Hashable {
        case menu
        case activity
        case entry(UUID)
        case history
        case control
        case addConnection
        case login(UUID)
        case move(UUID)
        case review(entryID: UUID, candidateID: String)
    }

    private enum Page {
        case profile
        case localAppearance
        case catalog
        case method(LinkMethod)
        case connection(UUID)
        case technology
        case capabilities
        case history
        case control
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
            height: min(590, max(1, visibleFrame.height - 96))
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
        if pickingProduct { pickingProduct = false; return }
        if case .profile = page {
            dismiss()
        } else {
            back()
        }
    }

    private func back() {
        if fromCatalog {
            fromCatalog = false
            page = .catalog
        } else { showProfile() }
    }

    private func openMethod(_ method: LinkMethod, catalog: Bool = false) {
        fromCatalog = catalog
        if method == .control { page = .control }
        else if let kind = method.service {
            let matches = model.savedEntries(for: profileID).filter { $0.observation.kind == kind }
            if matches.count == 1 { page = .connection(matches[0].id) }
            else { page = .method(method) }
        } else { page = .method(method) }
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
        case .localAppearance:
            let local = LocalDeviceIdentity.displayed(localData)
            DeviceAppearanceEditor(name: local.name, appearance: local.appearance, canSave: true,
                                   onCancel: showProfile, isLocal: true,
                                   detected: HardwareCatalog.shared.product(HardwareCatalog.localModel),
                                   pickingProduct: $pickingProduct) { style, displayName in
                localData = try JSONEncoder().encode(LocalDeviceIdentity(name: displayName, appearance: style))
                showProfile()
            }
        case .catalog:
            subpage(GraphText.get("catalog"), appearance) {
                LinkSuggestionsView(model: model, profile: profile) { openMethod($0, catalog: true) }
                ForEach(model.providers, id: \.definition.methodID) { provider in
                    let saved = profile.configuredLinks?.first { $0.methodID == provider.definition.methodID }
                    Button(provider.definition.displayName) {
                        openMethod(.provided(provider.definition), catalog: true)
                    }.help(saved == nil ? GraphText.get("add") : GraphText.get("manage"))
                }
                DeviceMethodCatalog(configured: profile.methods(entries: entries),
                                    suggestions: ConnectionSuggestions.suggested(profile, entries: entries)) {
                    openMethod($0, catalog: true)
                }
            }
        case .method(let method):
            subpage(method.name, appearance) {
                if case .provided(let definition) = method {
                    PluginConnectionEditor(model: model, profile: profile, definition: definition, onExit: showProfile)
                } else if let kind = method.service {
                    let matches = entries.filter { $0.observation.kind == kind }
                    if matches.isEmpty {
                        DeviceAvailableConnections(model: model, profileID: profile.id, name: name, entries: entries,
                                                   requested: kind, onSelect: { page = .addConnection($0) })
                    } else {
                        ForEach(matches) { entry in entryView(entry, presentation: .summary) }
                    }
                } else {
                    ConfiguredLinkEditor(model: model, profile: profile, method: method, onExit: showProfile)
                        .id(method)
                }
            }
        case .control:
            subpage(LinkCopy.text("control"), appearance) {
                ControlDetail(model: model, profile: profile)
                DeviceLinkOptionsView(model: model, profileID: profile.id, method: .control, onExit: showProfile)
            }
        case .history:
            subpage(L10n.string("devices.airplay.history"), appearance) {
                DeviceHistoryView(entries: entries, controls: profile.controlHistory ?? [])
            }
        case .capabilities:
            subpage(LinkCopy.text("capabilities"), appearance) {
                VStack(alignment: .leading, spacing: 12) {
                    Toggle(LinkCopy.text("handoff.support"), isOn: Binding(
                        get: { profile.hasHandoff },
                        set: { value in
                            do { try model.setHandoff(value, for: profile.id); featureError = nil }
                            catch { featureError = error.localizedDescription }
                        }
                    )).toggleStyle(.switch).accessibilityIdentifier("devices.handoff.support")
                    Text(LinkCopy.text("handoff.help")).font(.callout).foregroundStyle(.secondary)
                    if let featureError { Text(featureError).foregroundStyle(.red) }
                }.padding(16).blocksSurface(.section)
                FeatureRow(icon: "keyboard", tint: .purple, title: LinkCopy.text("control"),
                           value: LinkCopy.text(model.linkedControl(profile) ? "control.sharing" : profile.controlPeer == nil ? "control.unbound" : "control.bound")) {
                    showPage(.control, from: .menu)
                }.blocksSurface(.section)
            }
        case .technology:
            subpage(LinkCopy.text("technical"), appearance) {
                if let product = DeviceCardStyle.product(appearance) {
                    VStack(alignment: .leading, spacing: 10) {
                        LabeledContent(HardwareText.label("model"), value: product.displayName)
                        LabeledContent(HardwareText.label("source"), value: HardwareText.label(appearance.hardware?.source == .product ? "manual" : "auto"))
                        LabeledContent(HardwareText.label("identifier"), value: product.id).textSelection(.enabled)
                    }.padding(16).blocksSurface(.section)
                }
                ForEach(entries) { entry in
                    entryView(entry, presentation: .technical)
                }
                if entries.isEmpty {
                    LabeledContent(L10n.string("devices.details.createdAt"),
                                   value: profile.createdAt.formatted(date: .abbreviated, time: .shortened))
                }
            }
        case .connection(let id):
            let entry = entries.first { $0.id == id }
            subpage(entry?.observation.kind == .ssh ? L10n.string("devices.profile.connections.ssh") : "AirPlay", appearance) {
                if let entry {
                    entryView(entry, presentation: .details)
                    DeviceLinkOptionsView(model: model, profileID: profile.id,
                                          method: entry.observation.kind == .airplay ? .airplay : .ssh,
                                          onExit: showProfile)
                    if entry.observation.kind == .airplay {
                        Button { showPage(.history, from: .history) } label: {
                            Label(L10n.string("devices.airplay.history"), systemImage: "clock.arrow.circlepath")
                        }.buttonStyle(.link)
                    }
                }
            }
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
                onCancel: showProfile,
                fallbackIcon: DeviceCardStyle.fallback(entries.map(\.observation)),
                detected: DeviceCardStyle.detected(entries),
                pickingProduct: $pickingProduct
            ) { appearance, _ in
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

    private func subpage<Content: View>(_ title: String, _ appearance: DeviceAppearance,
                                        @ViewBuilder content: @escaping () -> Content) -> some View {
        DeviceProfilePage(title: title, colorHex: appearance.colorHex, navigation: .back(back)) {
            EmptyView()
        } content: { content() } actions: { EmptyView() }
    }

    private func entryView(_ entry: DeviceServiceEntry, presentation: DeviceConnectionRow.Presentation) -> some View {
        DeviceConnectionRow(
            model: model,
            entry: entry,
            status: model.connectionStatus(for: entry),
            identityReviews: model.pendingReviews.filter {
                $0.hasSSHIdentityConflict && $0.candidateEntryIDs.contains(entry.id)
            },
            presentation: presentation,
            canMove: model.storageError == nil,
            onToggle: { showPage(.connection(entry.id), from: .entry(entry.id)) },
            onLogin: { showPage(.login(entry), from: .entry(entry.id)) },
            onMove: { showPage(.move(entry), from: .menu) },
            onReview: { showPage(.review($0, entryID: entry.id), from: .entry(entry.id)) },
            profileFocus: $focusedAction
        )
    }

    private func profilePage(
        profile: DeviceProfile,
        entries: [DeviceServiceEntry],
        name: String,
        appearance: DeviceAppearance
    ) -> some View {
        let local = LocalDeviceIdentity.displayed(localData)
        let count = model.connectionLines(for: profile).filter { $0.phase == .connected }.count
        return DeviceProfilePage(
            title: name,
            colorHex: appearance.colorHex,
            navigation: .close { dismiss() },
            scrollRestoration: ("devices.details.profile.\(profile.id)", $profileOffset)
        ) {
            if profile.hasHandoff { CapabilityLabel() }
            DeviceReachabilityTimeline(expirations: model.reachabilityExpirationDates(for: entries)) { now in
                DeviceStatusIndicator(result: model.deviceStatus(for: entries, profileID: profile.id, now: now), showTitle: true)
            }
            if count > 1 { Text("· \(count)").font(.callout).foregroundStyle(.secondary) }
            Menu {
                Button { showPage(.localAppearance, from: .menu) } label: {
                    Label(GraphText.get("editLocal"), systemImage: "desktopcomputer")
                }.accessibilityIdentifier("devices.details.localAppearance")
                Button { showPage(.catalog, from: .menu) } label: {
                    Label(GraphText.get("catalog"), systemImage: "point.3.connected.trianglepath.dotted")
                }
                Button { showPage(.capabilities, from: .menu) } label: {
                    Label(LinkCopy.text("capabilities"), systemImage: "square.grid.2x2")
                }.accessibilityIdentifier("devices.details.capabilities")
                Button { showPage(.technology, from: .menu) } label: {
                    Label(LinkCopy.text("technical"), systemImage: "info.circle")
                }.accessibilityIdentifier("devices.details.technical")
                Divider()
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
            DeviceReachabilityTimeline(expirations: model.reachabilityExpirationDates(for: entries)) { now in
                DeviceOverview(model: model, profile: profile, local: local, appearance: appearance,
                               lines: model.connectionLines(for: profile, now: now),
                               onEdit: { showPage($0 ? .localAppearance : .appearance, from: .menu) },
                               onOpen: { openMethod($0) },
                               onAdd: { showPage(.catalog, from: .addConnection) },
                               history: { showPage(.history, from: .history) })
            }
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

    private func showProfile() {
        fromCatalog = false
        page = .profile
    }

    private func openProfile(_ id: UUID) {
        if profileID != id {
            profileID = id
            featureError = nil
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
    let requested: DeviceServiceKind
    let onSelect: (DeviceConnectionSelection) -> Void

    @State private var observations: [DeviceCandidate] = []
    @State private var discoveryFailed = false
    @State private var isScanning = false

    var body: some View {
        let saved = Set(entries.map(\.observation.kind))
        let missing = Set([requested]).subtracting(saved)
        let available = (entries.isEmpty ? observations.filter { $0.matchedEntryID == nil && $0.candidateEntryIDs.isEmpty } : model.availableConnections(for: profileID, from: observations))
            .filter { missing.contains($0.observation.kind) }
        let manual = missing.contains(.ssh) && !available.contains { $0.observation.kind == .ssh }
        let shouldDiscover = !missing.isEmpty
        VStack(alignment: .leading, spacing: 0) {
            if isScanning {
                ProgressView(L10n.string("devices.connections.searching"))
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if available.isEmpty && !manual {
                Text(GraphText.get("notFound")).foregroundStyle(.secondary)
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
                        .lineLimit(1).truncationMode(.middle)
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
    enum Presentation { case summary, details, technical }
    @ObservedObject var model: DeviceManagementModel
    let entry: DeviceServiceEntry
    let status: DeviceConnectionStatus
    let identityReviews: [DeviceCandidate]
    let presentation: Presentation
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
        switch presentation {
        case .summary:
            let detail = model.savedEntries(for: entry.deviceID).filter { $0.observation.kind == observation.kind }.count > 1
            FeatureRow(icon: observation.kind == .ssh ? "terminal" : "airplayvideo",
                       tint: observation.kind == .ssh ? .gray : .blue,
                       title: serviceTitle, value: identityWarning ?? title,
                       detail: detail ? observation.name : nil,
                       active: status.session == .connected, action: onToggle)
                .help(summary)
                .accessibilityIdentifier("devices.details.entry")
        case .details:
            VStack(alignment: .leading, spacing: 12) {
                if observation.kind == .airplay {
                    AirPlayDetails(model: model, monitor: model.airPlay, entry: entry)
                } else {
                        if entry.validSSHLogin != nil && identityReviews.isEmpty {
                            DeviceTerminalButton(entry: entry)
                        }
                        fact("devices.status.session", value: L10n.string(sessionKey))
                        Text(L10n.string("devices.ssh.sessionScope")).font(.caption).foregroundStyle(.secondary)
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
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16).blocksSurface(.section)
        case .technical:
            VStack(alignment: .leading, spacing: 10) {
                    Text(serviceTitle).font(.headline)
                    fact("devices.profile.serviceName", value: observation.name)
                    fact("devices.address", value: address)
                    if entry.addedSource != nil { fact("devices.profile.addedSource", value: addedSourceLabel) }
                    fact("devices.status.serviceReachability", value: serviceReachability)
                    DeviceEntryEvidence(observation: observation)
                    Button(L10n.string("devices.profile.changeAssignment"), action: onMove)
                        .disabled(!canMove)
                        .accessibilityLabel(L10n.format("devices.ownership.move.accessibility", observation.name))
                        .accessibilityIdentifier("devices.details.moveEntry")
                        .focused(profileFocus, equals: .move(entry.id))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16).blocksSurface(.section)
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
        LabeledContent(L10n.string(key)) { Text(value).textSelection(.enabled) }
            .font(.callout)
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
        .protectsSheetWork(normalizedNickname != profile.nickname)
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
    private var isLastEntry: Bool { !owner.ownsOtherLinks && model.savedEntries(for: owner.id).count == 1 }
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
        .protectsSheetWork(selectedID != nil || emptyPolicy != nil || nickname != entry.observation.name)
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
