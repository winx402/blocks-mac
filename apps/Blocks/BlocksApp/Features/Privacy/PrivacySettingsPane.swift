import BlocksCore
import SwiftUI

struct PrivacySettingsPane: View {
    @EnvironmentObject private var appModel: AppModel

    var body: some View {
        PrivacySettingsPaneContent(store: appModel.privacyStore)
            .onAppear {
                appModel.privacyStore.loadAppsIfNeeded()
            }
    }
}

private struct PrivacySettingsPaneContent: View {
    @ObservedObject var store: PrivacyStore

    var body: some View {
        let visibleApps = store.visibleApps

        SettingsSection(title: "") {
            switch store.capturePolicyAvailability {
            case .loading:
                SettingsFormRow(title: L10n.string("privacy.rules.loading")) {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                }
                SettingsRowDivider()
            case .failed:
                SettingsActionRow(
                    title: L10n.string("privacy.capturePolicy.title"),
                    detail: L10n.string("privacy.capturePolicy.unavailable")
                ) {
                    Button(L10n.string("privacy.rules.retry"), action: store.reloadSnapshot)
                }
                SettingsRowDivider()
            case .ready:
                EmptyView()
            }

            if let failed = store.failedMutation {
                SettingsActionRow(
                    title: L10n.string("privacy.rules.saveFailed"),
                    detail: L10n.format("privacy.rules.saveFailed.detail",
                                        failed.subject.displayName ?? failed.subject.identifier,
                                        failed.policy.shortTitle)
                ) {
                    Button(L10n.string("privacy.retry")) { store.retryLastMutation(id: failed.id) }
                        .disabled(!store.canCaptureClipboard || store.pendingConfirmation != nil)
                }
                SettingsRowDivider()
            }

            SettingsFormRow(title: L10n.string("privacy.search.title")) {
                TextField(L10n.string("privacy.search.placeholder"), text: $store.searchQuery)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 220)
                    .accessibilityLabel(L10n.string("privacy.search.title"))
            }

            SettingsRowDivider()

            SettingsFormRow(title: L10n.string("privacy.filters.title")) {
                HStack(spacing: 8) {
                    Picker(L10n.string("privacy.filter.policy"), selection: $store.policyFilter) {
                        Text(L10n.string("privacy.filter.all")).tag(PrivacyPolicyStatus?.none)
                        ForEach(PrivacyPolicyStatus.allCases) { policy in
                            Text(policy.shortTitle).tag(PrivacyPolicyStatus?.some(policy))
                        }
                    }
                    .pickerStyle(.menu)

                    Picker(L10n.string("privacy.filter.identity"), selection: $store.identityFilter) {
                        Text(L10n.string("privacy.filter.all")).tag(PrivacyIdentityIssue?.none)
                        ForEach(PrivacyIdentityIssue.allCases) { issue in
                            Text(issue.shortTitle).tag(PrivacyIdentityIssue?.some(issue))
                        }
                    }
                    .pickerStyle(.menu)
                }
            }
        }

        SettingsSection(title: L10n.string("privacy.discoveredApps")) {
            SettingsSectionNote(text: L10n.string("privacy.capturePolicy.scope"))
            SettingsRowDivider()
            SettingsActionRow(
                title: scanTitle
            ) {
                if store.isScanningApps {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                } else {
                    Button(L10n.string("privacy.refresh"), action: store.loadApps)
                }
            }

            if visibleApps.isEmpty {
                if !store.isScanningApps && !store.appScanFailed {
                    SettingsRowDivider()
                    if store.apps.isEmpty {
                        SettingsFormRow(title: L10n.string("privacy.empty.noApps")) {
                            EmptyView()
                        }
                    } else {
                        SettingsActionRow(title: L10n.string("privacy.empty.noMatches")) {
                            Button(L10n.string("privacy.filters.clear")) {
                                store.searchQuery = ""
                                store.policyFilter = nil
                                store.identityFilter = nil
                            }
                        }
                    }
                }
            } else {
                SettingsRowDivider()
                LazyVStack(spacing: 0) {
                    ForEach(visibleApps) { app in
                        PrivacyAppRowView(
                            app: app,
                            isSaving: store.inFlightMutation?.appID == app.id,
                            policyMenuEnabled: store.canChoosePolicy(for: app),
                            setPolicy: { store.setPolicy(for: app, policy: $0) }
                        )
                        if app.id != visibleApps.last?.id {
                            SettingsRowDivider()
                        }
                    }
                }
            }

        }
        .sheet(item: Binding(
            get: { store.pendingConfirmation },
            set: { _ in }
        )) { command in
            PrivacyDuplicatePolicyConfirmation(store: store, command: command)
                .allowsQuitWhenIdle()
                .interactiveDismissDisabled()
                .onDisappear { store.cancelPendingMutation(id: command.id) }
        }
    }

    private var scanTitle: String {
        if store.isScanningApps { return L10n.string("privacy.scan.inProgress") }
        if store.appScanFailed { return L10n.string("privacy.scan.failed") }
        return L10n.string("privacy.scan.title")
    }
}

private extension PrivacyPolicyStatus {
    var shortTitle: String {
        switch self {
        case .defaultPolicy:
            return L10n.string("privacy.policy.default")
        case .allowed:
            return L10n.string("privacy.policy.allowed")
        case .restricted:
            return L10n.string("privacy.policy.restricted")
        }
    }
}

private extension PrivacyIdentityIssue {
    var shortTitle: String {
        switch self {
        case .none:
            return L10n.string("privacy.identity.verified")
        case .duplicateBundleID:
            return L10n.string("privacy.identity.duplicateBundle")
        case .missingBundleID:
            return L10n.string("privacy.identity.missingBundle")
        case .unreadableBundle:
            return L10n.string("privacy.identity.unreadable")
        case .unsupported:
            return L10n.string("privacy.identity.unsupported")
        }
    }
}


private struct PrivacyDuplicatePolicyConfirmation: View {
    @ObservedObject var store: PrivacyStore
    let command: PrivacyStore.PolicyCommand

    var body: some View {
        SettingsSheetScaffold(
            title: L10n.string("privacy.duplicate.confirm"),
            detail: L10n.format("privacy.duplicate.scope", command.subject.identifier, command.policy.shortTitle),
            preferredHeight: 380
        ) {
            VStack(alignment: .leading, spacing: BlocksVisualTokens.Spacing.sm) {
                ForEach(command.affectedApps) { app in
                    VStack(alignment: .leading) {
                        Text(app.displayName)
                        Text(app.pathSummary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        } actions: {
            Button(L10n.string("common.cancel")) { store.cancelPendingMutation(id: command.id) }
                .keyboardShortcut(.cancelAction)
            Button(L10n.string("privacy.duplicate.apply")) { store.confirmPendingMutation(id: command.id) }
                .keyboardShortcut(.defaultAction)
                .disabled(!store.canCaptureClipboard)
        }
    }
}
