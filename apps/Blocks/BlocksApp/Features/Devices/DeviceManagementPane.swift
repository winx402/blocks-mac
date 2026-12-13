import AppKit
import Combine
import SwiftUI

@MainActor
struct DeviceManagementPane: View {
    @StateObject private var model = DeviceManagementModel.shared
    @StateObject private var windowVisibility = DeviceManagementWindowVisibility()
    @State private var sheet: DeviceManagementRoute?
    @State private var isPresented = false

    var body: some View {
        VStack(alignment: .leading, spacing: BlocksVisualTokens.Spacing.lg) {
            SettingsPageHeader(mode: .devices, compact: true) {
                HStack(spacing: BlocksVisualTokens.Spacing.sm) {
                    statusCheckButton
                    Button(action: openAdd) {
                        Label(L10n.string("devices.cards.add"), systemImage: "plus")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(model.storageError != nil)
                    .accessibilityLabel(L10n.string("devices.add.title"))
                    .accessibilityIdentifier("devices.add")
                }
            }
            CurrentAirPlayDisplay(monitor: model.airPlay)
            if model.hasUnidentifiedControl {
                Label(LinkCopy.text("control.active"), systemImage: "keyboard")
                    .font(.callout).foregroundStyle(.secondary)
                    .accessibilityIdentifier("devices.control.unassigned")
            }
            if let error = model.storageError {
                SettingsInlineFeedback(kind: .error, title: L10n.string("devices.directory.error"), detail: error)
            } else {
                if model.profiles.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "laptopcomputer.and.iphone")
                            .font(.system(size: 34, weight: .light)).foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        Text(L10n.string("devices.cards.empty")).font(.headline)
                    }
                    .frame(maxWidth: .infinity, minHeight: 180)
                    .blocksSurface(.section, cornerRadius: BlocksVisualTokens.CornerRadius.large)
                } else {
                    HStack(spacing: 8) {
                        Text(L10n.string("devices.saved"))
                            .font(.headline).accessibilityHeading(.h2)
                        Text(model.profiles.count, format: .number)
                            .font(.caption.monospacedDigit().weight(.medium))
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .background(.secondary.opacity(0.12), in: Capsule())
                    }
                    DeviceReachabilityTimeline(expirations: model.reachabilityExpirationDates(for: model.entries)) { now in
                        let conflicts = Set(model.pendingReviews.filter(\.hasSSHIdentityConflict).flatMap(\.candidateEntryIDs))
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 230), spacing: 16)], spacing: 16) {
                            ForEach(model.profiles) { profile in
                                let entries = model.savedEntries(for: profile.id)
                                let name = model.displayName(for: profile)
                                let status = DeviceStatusIndicator(result: model.deviceStatus(for: entries, profileID: profile.id, now: now))
                                let hasSSHIdentityConflict = entries.contains { conflicts.contains($0.id) }
                                let activity = model.activities(for: profile).first.map { LinkCopy.text($0.titleKey) }
                                let summary = hasSSHIdentityConflict
                                    ? L10n.format("devices.entry.fact", status.summary, L10n.string("devices.identity.review"))
                                    : status.summary
                                Button {
                                    present(.profile(profile.id))
                                } label: {
                                    DeviceSavedCard(
                                        profile: profile, name: name, entries: entries, status: status,
                                        hasSSHIdentityConflict: hasSSHIdentityConflict, activity: activity
                                    )
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(L10n.format("devices.details.accessibility", name))
                                .help(L10n.format("devices.entry.fact", name, summary))
                                .accessibilityValue([summary, activity, profile.hasHandoff ? LinkCopy.text("handoff.support") : nil].compactMap { $0 }.joined(separator: " · "))
                                .accessibilityIdentifier("devices.card." + profile.id.uuidString)
                            }
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .sheet(isPresented: isShowingSheet) {
            DeviceManagementFlow(model: model, route: $sheet)
                .allowsQuitWhenIdle()
        }
        .background {
            DeviceProviderBridge(model: model)
            MainWindowAttachmentObserver(onAttach: windowVisibility.attach, onDetach: windowVisibility.detach)
                .frame(width: 0, height: 0)
        }
        .onReceive(DeviceManagementWindowVisibility.notifications) { notification in
            windowVisibility.handle(notification)
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)
            .merge(with: NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification))) { _ in
                if isPresented && windowVisibility.isVisible { model.requestSystemRefresh() }
            }
        .onReceive(windowVisibility.$isVisible) { isVisible in
            model.monitorReachability(in: reachabilityScope(isVisible: isVisible))
        }
        .onChange(of: reachabilityScope(isVisible: windowVisibility.isVisible), initial: true) { _, scope in
            model.monitorReachability(in: scope)
            if scope != nil { model.requestSystemRefresh() }
        }
        .task { await model.watchTerminalSessions() }
        .task(id: isPresented && windowVisibility.isVisible) {
            model.airPlay.showLiveDisplays(isPresented && windowVisibility.isVisible)
            await model.watchInteractions(visible: isPresented && windowVisibility.isVisible)
        }
        .onAppear {
            isPresented = true
            model.airPlay.start()
        }
        .onDisappear {
            isPresented = false
            model.airPlay.showLiveDisplays(false)
            model.monitorReachability(in: nil)
        }
    }

    private var isShowingSheet: Binding<Bool> {
        Binding(get: { sheet != nil }, set: { if !$0 { sheet = nil } })
    }

    private func reachabilityScope(isVisible: Bool) -> DeviceReachabilityScope? {
        guard isPresented, isVisible, model.storageError == nil, model.scanState != .scanning else { return nil }
        let scope: DeviceReachabilityScope
        switch sheet {
        case .add: return nil
        case .profile(let id): scope = .profile(id)
        case nil: scope = .directory
        }
        return model.profiles.isEmpty ? nil : scope
    }

    private var canCheckStatus: Bool {
        !model.isCheckingReachability && reachabilityScope(isVisible: windowVisibility.isVisible) == .directory
    }

    private var statusCheckButton: some View {
        let title = L10n.string("devices.status.check")
        let hint = statusCheckHint
        let isChecking = model.isCheckingReachability

        return Button(action: checkStatus) {
            HStack(spacing: 5) {
                Group {
                    if isChecking {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .frame(width: 14, height: 14)
                .accessibilityHidden(true)
                Text(title)
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.large)
        .disabled(!canCheckStatus)
        .help(hint)
        .accessibilityHint(isChecking ? "" : hint)
        .accessibilityValue(isChecking ? L10n.string("devices.status.checking") : "")
        .accessibilityIdentifier("devices.status.check")
    }

    private var statusCheckHint: String {
        if model.isCheckingReachability {
            return L10n.string("devices.status.checking")
        }
        if model.storageError != nil {
            return L10n.string("devices.status.check.unavailable")
        }
        if model.profiles.isEmpty {
            return L10n.string("devices.status.check.noAddresses")
        }
        if model.scanState == .scanning {
            return L10n.string("devices.scanning")
        }
        return L10n.string("devices.status.check.help")
    }

    private func checkStatus() {
        guard canCheckStatus else { return }
        Task { await model.refreshInteractions() }
        model.airPlay.refresh()
        model.requestReachabilityCheck()
    }

    private func openAdd() {
        present(.add)
    }

    private func present(_ route: DeviceManagementRoute) {
        model.monitorReachability(in: nil)
        sheet = route
    }
}

private enum DeviceManagementRoute {
    case add
    case profile(UUID)
}

@MainActor
private struct DeviceManagementFlow: View {
    @ObservedObject var model: DeviceManagementModel
    @Binding var route: DeviceManagementRoute?

    var body: some View {
        switch route {
        case .add:
            DeviceAddHub(model: model) { id in
                route = .profile(id)
            }
        case .profile(let id):
            DeviceDetailsSheet(model: model, profileID: Binding(
                get: {
                    if case .profile(let selectedID) = route { return selectedID }
                    return id
                },
                set: { route = .profile($0) }
            ))
        case nil:
            EmptyView()
        }
    }
}

@MainActor
private final class DeviceManagementWindowVisibility: ObservableObject {
    @Published private(set) var isVisible = false
    private weak var window: NSWindow?

    static let notifications = Publishers.MergeMany([
        NSWindow.didBecomeKeyNotification,
        NSWindow.didChangeOcclusionStateNotification,
        NSWindow.didDeminiaturizeNotification,
        NSWindow.didEndSheetNotification,
        NSWindow.didMiniaturizeNotification,
        NSWindow.willCloseNotification,
        NSApplication.didHideNotification,
        NSApplication.didUnhideNotification
    ].map { NotificationCenter.default.publisher(for: $0) })

    func attach(_ window: NSWindow) {
        self.window = window
        updateAfterAttachmentChange()
    }

    func detach(_ window: NSWindow) {
        guard self.window === window else { return }
        self.window = nil
        updateAfterAttachmentChange()
    }

    func handle(_ notification: Notification) {
        guard let window else { return }
        if let changedWindow = notification.object as? NSWindow,
           changedWindow !== window, changedWindow !== window.attachedSheet { return }
        if notification.name == NSWindow.willCloseNotification, notification.object as? NSWindow === window {
            setVisible(false)
            return
        }
        updateVisibility()
    }

    private func updateAfterAttachmentChange() {
        // Attachment callbacks may occur during a SwiftUI view update.
        Task { [weak self] in self?.updateVisibility() }
    }

    private func updateVisibility() {
        guard let window, window.isVisible, !window.isMiniaturized, !NSApp.isHidden else {
            setVisible(false)
            return
        }
        setVisible(window.occlusionState.contains(.visible) || window.attachedSheet?.occlusionState.contains(.visible) == true)
    }

    private func setVisible(_ visible: Bool) {
        guard isVisible != visible else { return }
        isVisible = visible
    }
}

private struct DeviceSavedCard: View {
    @Environment(\.colorScheme) private var colorScheme

    let profile: DeviceProfile
    let name: String
    let entries: [DeviceServiceEntry]
    let status: DeviceStatusIndicator
    let hasSSHIdentityConflict: Bool
    let activity: String?

    var body: some View {
        let appearance = DeviceCardStyle.appearance(for: profile, entries: entries)
        let tint = DeviceCardStyle.color(hex: appearance.colorHex)
        let observation = entries.first?.observation
        let cornerRadius = BlocksVisualTokens.CornerRadius.large
        let shape = RoundedRectangle(cornerRadius: cornerRadius)

        VStack(alignment: .leading, spacing: BlocksVisualTokens.Spacing.sm) {
            HStack(alignment: .top, spacing: BlocksVisualTokens.Spacing.sm) {
                DeviceCardEmblem(appearance: appearance, size: 42)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: BlocksVisualTokens.Spacing.xs) {
                        Text(name)
                            .font(.headline)
                            .lineLimit(1)
                        status.fixedSize(horizontal: true, vertical: false)
                    }

                    Text(activity ?? DeviceCardStyle.product(appearance)?.shortName ?? observation.map { $0.address ?? $0.name } ?? "")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1, reservesSpace: true)
                        .truncationMode(.middle)
                }
                .padding(.vertical, 3)
            }
            HStack(spacing: 5) {
                ForEach(DeviceServiceKind.allCases.filter { kind in entries.contains { $0.observation.kind == kind } }, id: \.self) { kind in
                    Text(kind == .ssh ? "SSH" : "AirPlay")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .frame(minHeight: 18)
                        .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: BlocksVisualTokens.CornerRadius.small))
                }
                if profile.hasHandoff { CapabilityLabel() }
                if hasSSHIdentityConflict {
                    Spacer(minLength: 0)
                    Image(systemName: "exclamationmark.triangle")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.orange)
                        .help(L10n.string("devices.identity.review"))
                        .accessibilityHidden(true)
                }
            }
            .frame(minHeight: 18)
            Divider()
            HStack {
                Text(L10n.format("devices.cards.addressCount", String(entries.count)))
                Spacer(minLength: BlocksVisualTokens.Spacing.xs)
                Image(systemName: "arrow.right")
                    .accessibilityHidden(true)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(BlocksVisualTokens.Spacing.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DeviceCardStyle.gradient(hex: appearance.colorHex, surface: .card, scheme: colorScheme), in: shape)
        .blocksSurface(.section, cornerRadius: cornerRadius)
        .overlay {
            shape.strokeBorder(tint.opacity(colorScheme == .dark ? 0.42 : 0.34))
                .allowsHitTesting(false)
        }
        .contentShape(shape)
    }
}

struct DeviceReachabilityTimeline<Content: View>: View {
    let expirations: [Date]
    @ViewBuilder let content: (Date) -> Content

    var body: some View {
        let now = Date.now
        let upcoming = Set(expirations).filter { $0 > now }.sorted()
        TimelineView(.explicit([now] + upcoming)) { context in
            content(max(context.date, .now))
        }
    }
}

struct DeviceStatusIndicator: View {
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

    let result: DeviceStatusResult
    var showTitle = false

    private var appearance: (key: String, color: Color) {
        switch result.kind {
        case .connected: ("devices.status.connected", .blue)
        case .reachable: ("devices.status.reachable", .green)
        case .unreachable: ("devices.status.unreachable", .red)
        case .unknown: ("devices.status.unknown", .gray)
        }
    }

    private var title: String { L10n.string(appearance.key) }

    var summary: String {
        let timestamp = result.at.map {
            let style = Date.FormatStyle(date: .abbreviated, time: .shortened, locale: L10n.languageDisplayLocale)
            let key = result.kind == .connected ? "devices.status.connectionTimestamp" : "devices.status.timestamp"
            return L10n.format(key, $0.formatted(style))
        } ?? L10n.string("devices.status.noCheckTime")
        return L10n.format("devices.entry.fact", title, timestamp)
    }

    var body: some View {
        HStack(spacing: BlocksVisualTokens.Spacing.xs) {
            DeviceStatusDot(color: appearance.color)
            if differentiateWithoutColor || showTitle {
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityHidden(!showTitle)
        .accessibilityLabel(title)
    }
}

struct DeviceStatusDot: View {
    let color: Color

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 7, height: 7)
            .accessibilityHidden(true)
    }
}

extension DeviceManagementModel {
    func savedEntries(for profileID: UUID) -> [DeviceServiceEntry] {
        entries.filter { $0.deviceID == profileID }.sorted { first, second in
            first.observation.observedAt > second.observation.observedAt
        }
    }

    func displayName(for profile: DeviceProfile) -> String {
        if let nickname = usableDisplayName(profile.nickname) {
            return nickname
        }
        let entries = savedEntries(for: profile.id)
        for entry in entries {
            if let name = usableDisplayName(entry.observation.name) ?? usableDisplayName(entry.observation.host) {
                return name
            }
        }
        if let fallbackName = usableDisplayName(profile.fallbackName) {
            return fallbackName
        }
        return L10n.string(entries.isEmpty ? "devices.profile.empty" : "devices.unnamed")
    }

    private func usableDisplayName(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }
        return value
    }

    func deviceChoiceLabel(_ profile: DeviceProfile) -> String {
        let name = displayName(for: profile)
        let matchingNames = profiles.filter { $0.id != profile.id && displayName(for: $0) == name }
        guard !matchingNames.isEmpty else { return name }

        func distinguishingDetail(_ profile: DeviceProfile) -> String {
            guard let observation = savedEntries(for: profile.id).first?.observation else {
                return profile.createdAt.formatted(date: .abbreviated, time: .shortened)
            }
            return "\(observation.address ?? observation.entrySummary) · \(observation.lastSeen)"
        }

        var detail = distinguishingDetail(profile)
        if matchingNames.contains(where: { distinguishingDetail($0) == detail }) {
            detail += " · \(profile.id.uuidString.prefix(8))"
        }
        return L10n.format("devices.ownership.choiceDetail", name, detail)
    }
}

extension DeviceCandidate {
    var hasSSHIdentityConflict: Bool {
        observation.kind == .ssh && conflictingEvidence && !candidateEntryIDs.isEmpty
    }

    var reviewStatus: SettingsRowStatus {
        let key = hasSSHIdentityConflict ? "devices.identity.review" : "devices.ownership.review"
        return SettingsRowStatus(kind: .warning, message: L10n.string(key))
    }
}

extension DeviceObservation {
    var protocolName: String {
        switch kind {
        case .airplay: "AirPlay"
        case .ssh: "SSH"
        }
    }

    var entrySummary: String {
        switch kind {
        case .airplay:
            if let model, !model.isEmpty {
                let label = HardwareCatalog.shared.product(model)?.shortName ?? model
                return L10n.format("devices.airplay.summary", label)
            }
            return protocolName
        case .ssh:
            return "\(protocolName) · \(address ?? L10n.string("devices.address.unavailable"))"
        }
    }

    var address: String? {
        guard let host, !host.isEmpty else { return nil }
        guard let port else { return host }
        let displayHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return "\(displayHost):\(port)"
    }

    var lastSeen: String {
        observedAt.formatted(date: .abbreviated, time: .shortened)
    }

    var sourceLabel: String {
        if source == "manual" {
            return L10n.string("devices.source.manual")
        }
        let bonjourPrefix = "bonjour:"
        if source.hasPrefix(bonjourPrefix) {
            return "Bonjour · \(source.dropFirst(bonjourPrefix.count))"
        }
        return source
    }
}
