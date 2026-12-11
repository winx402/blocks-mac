import BlocksCore
import SwiftUI

struct ClipboardSettingsPane: View {
    @EnvironmentObject private var appModel: AppModel
    @EnvironmentObject private var routeStateStore: SettingsRouteStateStore
    @EnvironmentObject private var clipboardStore: ClipboardStore
    @AppStorage("clipboard.panel.position") private var clipboardPanelPositionRawValue = FloatingPanelPosition.bottom.rawValue
    @AppStorage("clipboard.policy.cleanupMode") private var clipboardCleanupModeRawValue = ClipboardCleanupMode.count.rawValue
    @AppStorage("clipboard.policy.retention") private var clipboardPolicyRetentionRawValue = ClipboardRetentionPolicy.days30.rawValue
    @AppStorage("clipboard.policy.maxItems") private var clipboardPolicyMaxItems = 500
    @AppStorage("clipboard.policy.preserveFavorite") private var clipboardPolicyPreserveFavorite = true
    @AppStorage(ClipboardPanelSettings.Keys.filterClearDelay) private var clipboardFilterClearDelayRawValue = ClipboardFilterClearDelay.seconds30.rawValue
    @AppStorage(ClipboardPanelSettings.Keys.rememberSearch) private var clipboardFilterRememberSearch = false
    @AppStorage(ClipboardPanelSettings.Keys.showActiveFilterLabels) private var clipboardFilterShowActiveLabels = true
    @AppStorage(ClipboardPanelSettings.Keys.itemFontSize) private var clipboardItemFontSizeRawValue = Double(ClipboardPanelSettings.defaultItemFontSize)
    @State private var clearUnfavoritedConfirmationPresented = false
    @SceneStorage("settings.clipboard.tagManagement.newTagDraft")
    private var tagManagementNewTagDraft = ""

    private static let rootRouteToken = "root"
    private static let tagManagementRouteToken = "tags"

    let showPrivacySection: Bool

    init(showPrivacySection: Bool = false) {
        self.showPrivacySection = showPrivacySection
    }

    private var clipboardPanelPosition: Binding<FloatingPanelPosition> {
        Binding {
            FloatingPanelPosition(rawValue: clipboardPanelPositionRawValue) ?? .bottom
        } set: { position in
            clipboardPanelPositionRawValue = position.rawValue
        }
    }

    private var routeToken: Binding<String> {
        routeStateStore.secondaryRouteBinding(
            for: .clipboard,
            default: Self.rootRouteToken
        )
    }

    private var showsTagManagement: Bool {
        routeToken.wrappedValue == Self.tagManagementRouteToken
    }

    private func setTagManagementVisible(_ isVisible: Bool) {
        routeToken.wrappedValue = isVisible
            ? Self.tagManagementRouteToken
            : Self.rootRouteToken
    }

    private var clipboardFilterClearDelay: Binding<ClipboardFilterClearDelay> {
        Binding {
            ClipboardFilterClearDelay(rawValue: clipboardFilterClearDelayRawValue) ?? .seconds30
        } set: { delay in
            clipboardFilterClearDelayRawValue = delay.rawValue
        }
    }

    private var clipboardCleanupMode: ClipboardCleanupMode {
        ClipboardCleanupMode(rawValue: clipboardCleanupModeRawValue) ?? .count
    }

    private var clipboardPolicyRetention: ClipboardRetentionPolicy {
        ClipboardRetentionPolicy(rawValue: clipboardPolicyRetentionRawValue) ?? .days30
    }

    private var cleanupModeDraft: ClipboardCleanupMode {
        clipboardStore.cleanupSettingsDraft?.cleanupMode ?? clipboardCleanupMode
    }

    private var cleanupRetentionDraft: ClipboardRetentionPolicy {
        clipboardStore.cleanupSettingsDraft?.retentionPolicy ?? clipboardPolicyRetention
    }

    private var cleanupMaxItemsDraft: Int {
        clipboardStore.cleanupSettingsDraft?.maxItems ?? clipboardPolicyMaxItems
    }

    private var cleanupPreserveFavoriteDraft: Bool {
        clipboardStore.cleanupSettingsDraft?.preserveFavorite ?? clipboardPolicyPreserveFavorite
    }

    private var cleanupModeSelection: Binding<ClipboardCleanupMode> {
        Binding(
            get: { cleanupModeDraft },
            set: { applyClipboardCleanupPolicy(cleanupMode: $0) }
        )
    }

    private var cleanupRetentionSelection: Binding<ClipboardRetentionPolicy> {
        Binding(
            get: { cleanupRetentionDraft },
            set: { applyClipboardCleanupPolicy(retentionPolicy: $0) }
        )
    }

    private var cleanupMaxItemsSelection: Binding<Int> {
        Binding(
            get: { cleanupMaxItemsDraft },
            set: { applyClipboardCleanupPolicy(maxItems: $0) }
        )
    }

    private var cleanupPreserveFavoriteSelection: Binding<Bool> {
        Binding(
            get: { cleanupPreserveFavoriteDraft },
            set: { applyClipboardCleanupPolicy(preserveFavorite: $0) }
        )
    }

    private var clipboardItemFontSize: Binding<Double> {
        Binding {
            Double(ClipboardPanelSettings.clampItemFontSize(CGFloat(clipboardItemFontSizeRawValue)))
        } set: { value in
            clipboardItemFontSizeRawValue = Double(ClipboardPanelSettings.clampItemFontSize(CGFloat(value)))
        }
    }

    private func applyClipboardCleanupPolicy(
        cleanupMode: ClipboardCleanupMode? = nil,
        retentionPolicy: ClipboardRetentionPolicy? = nil,
        maxItems: Int? = nil,
        preserveFavorite: Bool? = nil
    ) {
        appModel.previewClipboardCleanupPolicy(
            cleanupMode: cleanupMode ?? cleanupModeDraft,
            retentionPolicy: retentionPolicy ?? cleanupRetentionDraft,
            maxItems: maxItems ?? cleanupMaxItemsDraft,
            preserveFavorite: preserveFavorite ?? cleanupPreserveFavoriteDraft,
            completion: { _ in }
        )
    }

    @ViewBuilder
    private var cleanupFeedback: some View {
        switch clipboardStore.cleanupMutationState {
        case .previewing:
            SettingsActionRow(
                title: L10n.string("clipboard.cleanup.previewing"),
                detail: nil
            ) {
                ProgressView().controlSize(.small)
                Button(L10n.string("common.cancel"), action: appModel.cancelClipboardCleanupPolicyPreview)
            }
        case .awaitingConfirmation:
            if let confirmation = clipboardStore.cleanupConfirmation {
                SettingsActionRow(
                    title: L10n.string(confirmation.wasRecalculated
                        ? "clipboard.cleanup.recalculated"
                        : "clipboard.policy.confirm.title"),
                    detail: L10n.format("clipboard.policy.confirm.message", confirmation.deleteCount)
                ) {
                    Button(L10n.string("clipboard.policy.confirm.keep"), action: appModel.cancelClipboardCleanupPolicyPreview)
                    Button(L10n.string("clipboard.policy.confirm.delete"), role: .destructive) {
                        appModel.confirmClipboardCleanupPolicy(token: confirmation.token) { _ in }
                    }
                }
            }
        case .applying:
            if clipboardStore.cleanupSettingsDraft != nil {
                cleanupProgressRow
            }
        case .committed:
            switch clipboardStore.cleanupFeedback {
            case let .policyCommitted(count):
                SettingsFeedbackSlot(feedback: SettingsFeedbackDescriptor(
                    kind: .success,
                    title: L10n.format("clipboard.cleanup.policySaved", count),
                    detail: ""
                ))
            case let .previewFailed(draft), let .applyFailed(draft):
                SettingsActionRow(
                    title: L10n.string(clipboardStore.cleanupFeedback == .previewFailed(draft)
                        ? "clipboard.cleanup.previewFailed"
                        : "clipboard.cleanup.applyFailed"),
                    detail: L10n.string("clipboard.cleanup.policyRetry")
                ) {
                    Button(L10n.string("common.retry")) {
                        applyClipboardCleanupPolicy(
                            cleanupMode: draft.cleanupMode,
                            retentionPolicy: draft.retentionPolicy,
                            maxItems: draft.maxItems,
                            preserveFavorite: draft.preserveFavorite
                        )
                    }
                }
            case .clearCommitted, .clearFailed, nil:
                EmptyView()
            }
        }
    }

    private var cleanupProgressRow: some View {
        SettingsFormRow(title: L10n.string("clipboard.cleanup.applying")) {
            ProgressView().controlSize(.small)
        }
    }

    @ViewBuilder
    private var clearFeedback: some View {
        if clipboardStore.cleanupMutationState == .applying, clipboardStore.cleanupSettingsDraft == nil {
            cleanupProgressRow
        }
        switch clipboardStore.cleanupFeedback {
        case let .clearCommitted(count):
            SettingsFeedbackSlot(feedback: SettingsFeedbackDescriptor(
                kind: .success,
                title: L10n.format("clipboard.cleanup.cleared", count),
                detail: ""
            ))
        case .clearFailed:
            SettingsFeedbackSlot(feedback: SettingsFeedbackDescriptor(
                kind: .error,
                title: L10n.string("clipboard.cleanup.clearFailed"),
                detail: L10n.string("clipboard.cleanup.clearRetry")
            ))
        default:
            EmptyView()
        }
    }

    var body: some View {
        Group {
            if showPrivacySection {
                privacyContent
            } else {
                content
            }
        }
        .confirmationDialog(
            L10n.string("clipboard.policy.clearUnfavorited"),
            isPresented: $clearUnfavoritedConfirmationPresented,
            titleVisibility: .visible
        ) {
            Button(L10n.string("clipboard.policy.clearUnfavorited"), role: .destructive) {
                // The confirmation can outlive the row that opened it. Recheck
                // at submission time so a pending/active policy mutation is
                // neither queued nor reported as a generic clear failure.
                guard clipboardStore.cleanupMutationState == .idle else {
                    return
                }
                appModel.clearUnfavoritedClipboardSummaries()
            }
            .disabled(clipboardStore.cleanupMutationState != .idle)
            Button(L10n.string("common.cancel"), role: .cancel) {}
        } message: {
            Text(L10n.string("clipboard.policy.clearUnfavorited.confirmation"))
        }
    }

    private var pendingAttachmentCleanupFeedback: SettingsFeedbackDescriptor? {
        Self.pendingAttachmentCleanupFeedback(count: clipboardStore.pendingAttachmentCleanupCount)
    }

    static func pendingAttachmentCleanupFeedback(count: Int) -> SettingsFeedbackDescriptor? {
        guard count > 0 else { return nil }
        return SettingsFeedbackDescriptor(
            kind: .warning,
            title: L10n.format("clipboard.sidecarCleanup.pending.title", count),
            detail: L10n.format("clipboard.sidecarCleanup.pending.detail", count)
        )
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: BlocksVisualTokens.Spacing.xl) {
            if showsTagManagement {
                ClipboardTagManagementSection(
                    tagStore: clipboardStore.tagStore,
                    newTagName: $tagManagementNewTagDraft
                )
            } else {
                clipboardPreferences
            }
        }
        .navigationTitle(
            showsTagManagement
                ? L10n.string("settings.clipboardTags")
                : L10n.string("settings.clipboard.title")
        )
    }

    @ViewBuilder
    private var clipboardPreferences: some View {
        SettingsSection(title: L10n.string("settings.clipboard.feature")) {
            SettingsFormRow(
                title: L10n.string("settings.clipboard.feature.enabled"),
                detail: L10n.string("settings.clipboard.feature.enabled.detail")
            ) {
                SettingsBooleanSwitch(L10n.string("settings.clipboard.feature.enabled"), isOn: Binding(
                    get: { appModel.featureAvailabilityStore.clipboardEnabled },
                    set: { appModel.setClipboardFeatureEnabled($0) }
                ))
            }
        }

        SettingsSection(
            title: L10n.string("settings.clipboardPolicy")
        ) {
            Group {
                SettingsSegmentedRow(
                    title: L10n.string("settings.clipboardPolicyCleanupMethod"),
                    selection: cleanupModeSelection,
                    controlWidth: 220
                ) {
                    ForEach(ClipboardCleanupMode.allCases) { mode in
                        Text(mode.localizedTitle).tag(mode)
                    }
                }

                SettingsRowDivider()

                if cleanupModeDraft == .time {
                    SettingsFormRow(
                        title: L10n.string("settings.clipboardPolicyRetention"),
                        detail: L10n.string("settings.clipboardPolicyRetentionDetail")
                    ) {
                        Picker(L10n.string("settings.clipboardPolicyRetention"), selection: cleanupRetentionSelection) {
                            ForEach(ClipboardRetentionPolicy.allCases) { policy in
                                Text(policy.localizedTitle).tag(policy)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                    }
                } else {
                    SettingsFormRow(
                        title: L10n.string("settings.clipboardPolicyMaxItemsLabel"),
                        detail: L10n.string("settings.clipboardPolicyMaxItemsDetail")
                    ) {
                        Picker(L10n.string("settings.clipboardPolicyMaxItemsLabel"), selection: cleanupMaxItemsSelection) {
                            Text("200").tag(200)
                            Text("500").tag(500)
                            Text("1000").tag(1000)
                            Text("2000").tag(2000)
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                    }
                }

                SettingsRowDivider()

                SettingsFormRow(
                    title: L10n.string("settings.clipboardPolicyPreserveFavorite"),
                    detail: appModel.clipboardPolicySummary(
                        cleanupMode: cleanupModeDraft,
                        retentionPolicy: cleanupRetentionDraft,
                        maxItems: cleanupMaxItemsDraft,
                        preserveFavorite: cleanupPreserveFavoriteDraft
                    ) + "\n" + L10n.string("settings.clipboardPolicyProtectedDetail")
                ) {
                    SettingsBooleanSwitch(
                        L10n.string("settings.clipboardPolicyPreserveFavorite"),
                        isOn: cleanupPreserveFavoriteSelection
                    )
                }

            }
            .disabled(clipboardStore.cleanupMutationInProgress || !appModel.featureAvailabilityStore.clipboardEnabled)

            cleanupFeedback
            SettingsFeedbackSlot(feedback: pendingAttachmentCleanupFeedback)
        }

        Group {
            SettingsSection(
                title: L10n.string("settings.clipboardPanelDisplay")
            ) {
                SettingsSliderRow(
                    title: L10n.string("settings.clipboardPanelItemFontSize"),
                    detail: L10n.string("settings.clipboardPanelItemFontSizeDetail"),
                    value: clipboardItemFontSize,
                    range: Double(ClipboardPanelSettings.minItemFontSize)...Double(ClipboardPanelSettings.maxItemFontSize),
                    valueText: L10n.format("clipboard.panel.fontPoints", Int(clipboardItemFontSize.wrappedValue)),
                    step: 1
                )

                SettingsRowDivider()

                SettingsFormRow(
                    title: L10n.string("settings.clipboardPanelPosition"),
                    detail: L10n.string("settings.clipboardPanelPositionNote")
                ) {
                    Picker(L10n.string("settings.clipboardPanelPosition"), selection: clipboardPanelPosition) {
                        ForEach(FloatingPanelPosition.allCases) { position in
                            Text(position.localizedTitle)
                                .tag(position)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                }
            }

            SettingsSection(
                title: L10n.string("settings.clipboardFilterBehavior")
            ) {
                SettingsFormRow(
                    title: L10n.string("settings.clipboardFilterClearDelay"),
                    detail: L10n.string("settings.clipboardFilterBehaviorNote")
                ) {
                    Picker(L10n.string("settings.clipboardFilterClearDelay"), selection: clipboardFilterClearDelay) {
                        ForEach(ClipboardFilterClearDelay.allCases) { delay in
                            Text(delay.localizedTitle)
                                .tag(delay)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                }

                SettingsRowDivider()

                SettingsFormRow(
                    title: L10n.string("settings.clipboardFilterRememberSearch"),
                    detail: L10n.string("settings.clipboardFilterRememberSearchDetail")
                ) {
                    SettingsBooleanSwitch(
                        L10n.string("settings.clipboardFilterRememberSearch"),
                        isOn: $clipboardFilterRememberSearch
                    )
                }

                SettingsRowDivider()

                SettingsFormRow(
                    title: L10n.string("settings.clipboardFilterShowActiveLabels"),
                    detail: L10n.string("settings.clipboardFilterShowActiveLabelsDetail")
                ) {
                    SettingsBooleanSwitch(
                        L10n.string("settings.clipboardFilterShowActiveLabels"),
                        isOn: $clipboardFilterShowActiveLabels
                    )
                }
            }

            SettingsSection(title: "") {
                SettingsNavigationRow(
                    title: L10n.string("settings.clipboardTags"),
                    detail: L10n.string("settings.clipboardTags.detail"),
                    value: String(clipboardStore.tagStore.tags.count),
                    action: { setTagManagementVisible(true) }
                )
                .id(SettingsSecondaryRouteAnchor.clipboardTags)
            }

            SettingsSection(title: L10n.string("settings.dangerZone")) {
                SettingsDangerRow(
                    title: L10n.string("clipboard.policy.clearUnfavorited"),
                    detail: L10n.string("clipboard.policy.clearUnfavorited.detail"),
                    actionTitle: L10n.string("clipboard.policy.clearUnfavorited"),
                    action: { clearUnfavoritedConfirmationPresented = true }
                )
                .disabled(clipboardStore.cleanupMutationState != .idle)
                clearFeedback
            }
        }
        .disabled(!appModel.featureAvailabilityStore.clipboardEnabled)

        SettingsSection(title: "") {
            SettingsNavigationRow(
                title: L10n.string("menu.clipboardPrivacy"),
                detail: L10n.string("settings.clipboardPrivacyEntryNote"),
                action: { appModel.selectedSection = .clipboardPrivacy }
            )
        }
    }

    @ViewBuilder
    private var privacyContent: some View {
        PrivacySettingsPane()
    }
}
