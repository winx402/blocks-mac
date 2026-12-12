import AppKit
import SwiftUI

struct DataAuditSettingsPane: View {
    @EnvironmentObject private var appModel: AppModel
    @EnvironmentObject private var clipboardStore: ClipboardStore
    @EnvironmentObject private var providerStore: ProviderStore
    @EnvironmentObject private var permissionStore: PermissionStore
    @State private var showsClearAuditConfirmation = false
    @State private var showsDiagnosticEventScope = false
    @State private var isRecoveringClipboardStorage = false
    @State private var clipboardRecoveryStatus: SettingsRowStatus?
    @State private var diagnosticsExportStatus: SettingsRowStatus?
    @State private var diagnosticsExportGeneration = 0
    @State private var diagnosticsExportTask: Task<Void, Never>?
    @State private var isExportingDiagnostics = false

    var body: some View {
        content
            .onDisappear(perform: cancelDiagnosticsExport)
    }

    private var repositoryStateSummary: ClipboardRepositoryStateSummary {
        clipboardStore.repositoryStateSummary()
    }

    private var clipboardStorageDetail: String? {
        if clipboardStore.requiresRestartToOpenRepository {
            return L10n.string("settings.dataAudit.clipboardStorage.openFailed")
        }
        if repositoryStateSummary.state == .unavailable {
            return repositoryStateSummary.detail
        }
        return nil
    }

    @ViewBuilder
    private var content: some View {
        SettingsSection(
            title: L10n.string("settings.dataAudit.auditSummary")
        ) {
            SettingsFormRow(
                title: L10n.string("settings.providerAuditSummary"),
                detail: L10n.string("settings.dataAudit.detail")
            ) {
                Text(providerStore.providerAuditEvents.isEmpty
                    ? L10n.string("settings.providerAuditEmpty")
                    : L10n.format("settings.providerAuditCount", providerStore.providerAuditEvents.count))
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
            }

            ForEach(Array(providerStore.providerAuditEvents.prefix(6))) { event in
                SettingsRowDivider()
                ProviderAuditRow(event: event)
            }
        }

        SettingsSection(
            title: L10n.string("settings.dataAudit.localData")
        ) {
            SettingsFormRow(
                title: L10n.string("settings.dataAudit.clipboardIndex")
            ) {
                Text("\(clipboardStore.records.count)")
                    .fontDesign(.monospaced)
                    .foregroundStyle(.secondary)
            }

            SettingsRowDivider()

            SettingsFormRow(
                title: L10n.string("settings.clipboardStorage"),
                detail: clipboardStorageDetail
            ) {
                if isRecoveringClipboardStorage {
                    ProgressView().controlSize(.small)
                } else if clipboardStore.requiresRestartToOpenRepository {
                    Button(L10n.string("settings.dataAudit.clipboardStorage.reopenAction")) {
                        reopenClipboardStorage()
                    }
                } else if repositoryStateSummary.state == .unavailable {
                    Button(L10n.string("common.retry")) {
                        retryClipboardStorage()
                    }
                } else {
                    Text(repositoryStateSummary.title)
                        .foregroundStyle(.secondary)
                }
            }
            if let clipboardRecoveryStatus {
                SettingsRowDivider()
                DataAuditFeedbackRow(status: clipboardRecoveryStatus)
            }
        }

        SettingsSection(
            title: L10n.string("diagnostics.export.section")
        ) {
            SettingsFormRow(
                title: L10n.string("diagnostics.export.title"),
                detail: L10n.string("diagnostics.export.detail")
            ) {
                Button(L10n.string("diagnostics.export.button")) {
                    exportDiagnostics()
                }
                .disabled(isExportingDiagnostics)
            }

            SettingsRowDivider()
            SettingsReadOnlyRow(
                title: L10n.string("diagnostics.export.includes.title"),
                detail: L10n.string("diagnostics.export.includes"),
                minHeight: 0
            )
            SettingsReadOnlyRow(
                title: L10n.string("diagnostics.export.excludes.title"),
                detail: L10n.string("diagnostics.export.excludes"),
                minHeight: 0
            )
            SettingsReadOnlyRow(
                title: L10n.string("diagnostics.export.restart.title"),
                detail: L10n.string("diagnostics.export.restart"),
                minHeight: 0
            )

            DisclosureGroup(isExpanded: $showsDiagnosticEventScope) {
                SettingsSectionNote(text: L10n.string("diagnostics.export.eventScope.detail"))
            } label: {
                Text(L10n.string("diagnostics.export.eventScope.title"))
                    .font(.body)
            }
            .padding(.vertical, BlocksVisualTokens.Spacing.sm)

            if let diagnosticsExportStatus {
                SettingsRowDivider()
                DataAuditFeedbackRow(status: diagnosticsExportStatus)
            }
        }
        SettingsSection(title: L10n.string("settings.dangerZone")) {
            SettingsDangerRow(
                title: L10n.string("settings.providerAuditClearConfirmAction"),
                detail: L10n.string("settings.providerAuditClearDetail"),
                actionTitle: L10n.string("settings.providerAuditClear"),
                action: { showsClearAuditConfirmation = true }
            )
            .disabled(providerStore.providerAuditEvents.isEmpty)
        }
        .confirmationDialog(
            L10n.string("settings.providerAuditClearConfirmTitle"),
            isPresented: $showsClearAuditConfirmation,
            titleVisibility: .visible
        ) {
            Button(L10n.string("settings.providerAuditClearConfirmAction"), role: .destructive) {
                appModel.clearProviderAuditEvents()
            }
            Button(L10n.string("common.cancel"), role: .cancel) {}
        } message: {
            Text(
                L10n.format(
                    "settings.providerAuditClearConfirmMessage",
                    providerStore.providerAuditEvents.count
                )
            )
        }
    }

    private func exportDiagnostics() {
        guard !isExportingDiagnostics else { return }
        let panel = NSSavePanel()
        panel.title = L10n.string("diagnostics.export.panelTitle")
        panel.nameFieldStringValue = DiagnosticsExportService.suggestedFilename
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let destinationURL = panel.url else {
            return
        }
        diagnosticsExportGeneration &+= 1
        let generation = diagnosticsExportGeneration
        let report = DiagnosticsExportService.makeReport(
            permissionSnapshot: permissionStore.permissionSnapshot,
            providerAuditEvents: providerStore.providerAuditEvents
        )
        isExportingDiagnostics = true
        diagnosticsExportStatus = SettingsRowStatus(
            kind: .information,
            message: L10n.string("diagnostics.export.inProgress")
        )
        diagnosticsExportTask = Task { [report, destinationURL] in
            do {
                try await DiagnosticsExportService.writeReport(
                    report,
                    to: destinationURL
                )
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled,
                      generation == diagnosticsExportGeneration else {
                    return
                }
                isExportingDiagnostics = false
                diagnosticsExportStatus = SettingsRowStatus(
                    kind: .error,
                    message: L10n.string("diagnostics.export.failed")
                )
                return
            }
            guard !Task.isCancelled,
                  generation == diagnosticsExportGeneration else {
                return
            }
            isExportingDiagnostics = false
            diagnosticsExportStatus = SettingsRowStatus(
                kind: .success,
                message: L10n.string("diagnostics.export.succeeded")
            )
        }
    }

    private func retryClipboardStorage() {
        isRecoveringClipboardStorage = true
        clipboardRecoveryStatus = nil
        Task { @MainActor in
            let recovered = await clipboardStore.retryRepositoryRead()
            isRecoveringClipboardStorage = false
            clipboardRecoveryStatus = .init(
                kind: recovered ? .success : .error,
                message: L10n.string(recovered
                    ? "settings.dataAudit.clipboardStorage.recovered"
                    : "settings.dataAudit.clipboardStorage.readFailed")
            )
        }
    }

    private func reopenClipboardStorage() {
        isRecoveringClipboardStorage = true
        clipboardRecoveryStatus = nil
        appModel.restartApplication { result in
            if case .failed = result {
                isRecoveringClipboardStorage = false
                clipboardRecoveryStatus = .init(
                    kind: .error,
                    message: L10n.string("settings.dataAudit.clipboardStorage.reopenFailed")
                )
            }
        }
    }

    private func cancelDiagnosticsExport() {
        diagnosticsExportGeneration &+= 1
        diagnosticsExportTask?.cancel()
        diagnosticsExportTask = nil
        isExportingDiagnostics = false
        diagnosticsExportStatus = nil
    }

}

private struct DataAuditFeedbackRow: View {
    let status: SettingsRowStatus

    var body: some View {
        Label {
            Text(status.message)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: status.kind.systemImage)
                .foregroundStyle(status.kind == .information ? Color.secondary : status.kind.color)
                .accessibilityHidden(true)
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, BlocksVisualTokens.Spacing.sm)
    }
}

struct ProviderAuditRow: View {
    let event: ProviderAuditEvent
    @State private var showsTechnicalDetails = false

    private var presentation: ProviderAuditPresentation {
        ProviderAuditPresentation(event: event)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsRowShell(
                title: presentation.title,
                detail: presentation.detail,
                minHeight: 58
            ) {
                HStack(spacing: BlocksVisualTokens.Spacing.xs) {
                    Text(event.createdAt, style: .time)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)

                    BlocksCompactIconButton(
                        systemImage: "info.circle",
                        label: L10n.string("settings.providerAuditDetails"),
                        isSelected: showsTechnicalDetails
                    ) {
                        showsTechnicalDetails.toggle()
                    }
                }
            }

            if showsTechnicalDetails {
                VStack(alignment: .leading, spacing: BlocksVisualTokens.Spacing.xxs) {
                    LabeledContent(L10n.string(event.errorCode == nil ? "settings.providerAuditConfirmation" : "providerAudit.errorCode")) {
                        Text(presentation.technicalDetail)
                            .fontDesign(.monospaced)
                    }
                    LabeledContent(L10n.string("settings.providerAuditID")) {
                        Text(ProviderAuditID.display(event.auditID))
                            .fontDesign(.monospaced)
                            .textSelection(.enabled)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.bottom, BlocksVisualTokens.Spacing.sm)
                .transition(.opacity)
            }

            ForEach(presentation.warnings, id: \.self) { warning in
                Label(warning, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 6)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .blocksAnimation(.reveal, value: showsTechnicalDetails)
    }

}
