import AppKit
import BlocksCore
import SwiftUI

struct PermissionSettingsPane: View {
    @EnvironmentObject private var appModel: AppModel
    @EnvironmentObject private var permissionStore: PermissionStore
    @State private var diagnosticsExpanded = false
    @State private var permissionHelpExpanded = false
    @State private var recoveryPresented = false
    @State private var selectionHelperSetupPresented = false
    @State private var recoveryRestartPresentationGate = PermissionRecoveryRestartPresentationGate()

    var body: some View {
        content
            .onAppear {
                presentRecoveryIfEligible()
                presentRequestedHelperSetup()
            }
            .onChange(of: appModel.selectionHelperSetupRequestID) { _, _ in
                presentRequestedHelperSetup()
            }
            .onDisappear { recoveryRestartPresentationGate.cancelPendingRestart() }
            .onChange(of: permissionStore.recoveryState) { _, state in
                if !PermissionRecoveryRestartPresentationGate.canPresentRecoverySheet(for: state) {
                    recoveryPresented = false
                } else if state?.stage == .restartFailed {
                    presentRecoveryIfEligible()
                }
            }
            .sheet(isPresented: $recoveryPresented, onDismiss: recoverySheetDidDismiss) {
                PermissionRecoveryView(onRestartRequested: requestRestartAfterRecoveryDismissal)
                    .environmentObject(permissionStore)
            }
            .sheet(isPresented: $selectionHelperSetupPresented) {
                if let controller = appModel.selectionHelperSettingsController {
                    SelectionHelperSetupView(controller: controller)
                }
            }
    }

    @ViewBuilder
    private var content: some View {
        SettingsSection(title: "") {
            PermissionDiagnosticRow(
                diagnostic: permissionStore.permissionSnapshot.screenRecording,
                requestAction: appModel.requestScreenRecordingPermissionAssist,
                recoveryAction: { beginRecovery(.screenRecording) }
            )
            SettingsRowDivider()
            PermissionDiagnosticRow(
                diagnostic: permissionStore.permissionSnapshot.accessibility,
                requestAction: appModel.requestAccessibilityPermissionAssist,
                recoveryAction: { beginRecovery(.accessibility) }
            )
            if let controller = appModel.selectionHelperSettingsController {
                SettingsRowDivider()
                SelectionHelperPermissionStatusRow(controller: controller) {
                    selectionHelperSetupPresented = true
                }
            }
            SettingsRowDivider()
            PermissionDiagnosticRow(
                diagnostic: permissionStore.permissionSnapshot.inputMonitoring,
                requestAction: { permissionStore.requestInputMonitoringPermissionAssist() },
                recoveryAction: { beginRecovery(.inputMonitoring) }
            )
        }

        HStack(spacing: SettingsLayout.rowSpacing) {
            Button {
                permissionHelpExpanded.toggle()
            } label: {
                Label(
                    L10n.string("settings.permissionHelpDisclosure"),
                    systemImage: permissionHelpExpanded ? "chevron.down" : "chevron.right"
                )
            }
            .buttonStyle(.plain)
            .accessibilityValue(L10n.string(
                permissionHelpExpanded ? "settings.permissionHelp.expanded" : "settings.permissionHelp.collapsed"
            ))

            Spacer(minLength: 0)
            Button {
                appModel.refreshPermissionState()
            } label: {
                Label(L10n.string("settings.permissionRefresh"), systemImage: "arrow.clockwise")
            }
            .help(L10n.string("settings.permissionOverview.refreshHint"))
            .accessibilityHint(L10n.string("settings.permissionOverview.refreshHint"))
        }
        .padding(.horizontal, SettingsLayout.sectionContentHorizontalInset)

        if permissionHelpExpanded {
            SettingsSection(title: "") {
                PermissionDragDropCard()
                HStack {
                    Spacer()
                    Button {
                        appModel.revealCurrentAppInFinder()
                    } label: {
                        Label(L10n.string("settings.permissionShowInFinder"), systemImage: "folder")
                    }
                }
                .padding(.bottom, SettingsLayout.rowVerticalPadding)

                SettingsRowDivider()
                DisclosureGroup(isExpanded: $diagnosticsExpanded) {
                    VStack(spacing: BlocksVisualTokens.Spacing.md) {
                        PermissionDiagnosticCard(diagnostic: permissionStore.permissionSnapshot.screenRecording)
                        Divider()
                        PermissionDiagnosticCard(diagnostic: permissionStore.permissionSnapshot.accessibility)
                        Divider()
                        PermissionDiagnosticCard(diagnostic: permissionStore.permissionSnapshot.inputMonitoring)
                        Divider()
                        LabeledContent(L10n.string("settings.permissionDiagnostic.postEvents")) {
                            if let allowed = permissionStore.permissionSnapshot.postEventAccessGranted {
                                Text(L10n.string(allowed ? "settings.granted" : "settings.permissionOverview.notDetected"))
                            } else {
                                Text(L10n.string("settings.permissionDiagnostic.notChecked"))
                            }
                        }
                        LabeledContent(L10n.string("settings.permissionRecovery.sample")) {
                            Text(permissionStore.permissionSnapshot.capturedAt, style: .time)
                        }
                        LabeledContent("PID") {
                            Text(permissionStore.permissionSnapshot.sampledProcessID.map(String.init) ?? "—")
                        }
                    }
                    .padding(.vertical, BlocksVisualTokens.Spacing.sm)
                } label: {
                    Label(
                        L10n.string("settings.permissionDiagnostics.disclosure"),
                        systemImage: "stethoscope"
                    )
                    .font(.subheadline.weight(.medium))
                }
                .padding(.vertical, SettingsLayout.rowVerticalPadding)
            }
        }
    }

    private func beginRecovery(_ kind: PermissionDiagnosticKind) {
        permissionStore.beginPermissionRecovery(for: kind)
        // An in-flight store can reject begin without changing its selected
        // permission. Decide from the actual state, never the requested kind.
        presentRecoveryIfEligible()
    }

    private func presentRequestedHelperSetup() {
        guard !recoveryPresented,
              permissionStore.recoveryState?.isInFlight != true,
              let requestID = appModel.selectionHelperSetupRequestID,
              appModel.consumeSelectionHelperSetupRequest(requestID) else { return }
        selectionHelperSetupPresented = true
    }

    private func presentRecoveryIfEligible() {
        recoveryPresented = PermissionRecoveryRestartPresentationGate.canPresentRecoverySheet(
            for: permissionStore.recoveryState
        )
    }

    private func requestRestartAfterRecoveryDismissal() {
        guard recoveryPresented,
              recoveryRestartPresentationGate.requestRestart(for: permissionStore.recoveryState) else { return }
        recoveryPresented = false
    }

    private func recoverySheetDidDismiss() {
        guard recoveryRestartPresentationGate.consumeDismissedRestart(
            currentState: permissionStore.recoveryState
        ) else {
            permissionStore.cancelPermissionRecovery()
            presentRequestedHelperSetup()
            return
        }
        // Setting the binding alone is not proof that AppKit ended this sheet.
        // Only its real dismissal callback may enter the existing restart flow.
        permissionStore.restartPermissionRecovery()
        // Immediate rejection can round-trip restartFailed -> restarting ->
        // restartFailed before SwiftUI's onChange observes a different value.
        if permissionStore.recoveryState?.stage == .restartFailed { presentRecoveryIfEligible() }
    }
}

private struct SelectionHelperPermissionStatusRow: View {
    @ObservedObject var controller: SelectionHelperSettingsController
    let onShowSetup: () -> Void

    var body: some View {
        SettingsStatusRow(
            title: L10n.string("translation.selectionHelper.title"),
            detail: nil,
            status: status
        ) {
            actions
        }
        .onAppear {
            controller.refresh(allowLaunch: false)
        }
        .task {
            // Workspace notifications can be coalesced or arrive without a
            // usable terminated-app identity. Reconcile while this row exists;
            // passive checks never restart a Helper deliberately quit by users.
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                guard !Task.isCancelled else { return }
                controller.refresh(allowLaunch: false)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.string("translation.selectionHelper.title"))
        .accessibilityValue(readyDetail ?? stateDetail)
        .help(readyDetail ?? stateDetail)
    }

    private var status: SettingsRowStatus {
        SettingsRowStatus(kind: feedbackKind, message: stateDetail)
    }

    private var feedbackKind: SettingsInlineFeedbackKind {
        switch controller.state {
        case .ready:
            .success
        case .checking, .connecting:
            .information
        case .notInstalled, .notRunning, .notPaired,
             .missingAccessibilityPermission, .versionOutdated:
            .warning
        case .installationConflict, .connectionFailed:
            .error
        }
    }

    private var stateDetail: String {
        let suffix: String
        switch controller.state {
        case .checking:
            suffix = "checking"
        case .notInstalled:
            suffix = "notInstalled"
        case .notRunning:
            suffix = "notRunning"
        case .installationConflict:
            suffix = "installationConflict"
        case .notPaired:
            suffix = "notPaired"
        case .connecting:
            suffix = "connecting"
        case .missingAccessibilityPermission:
            suffix = "missingPermission"
        case .ready:
            suffix = "connected"
        case .versionOutdated:
            suffix = "outdated"
        case .connectionFailed:
            suffix = "connectionFailed"
        }
        return L10n.string("translation.selectionHelper.state.\(suffix)")
    }

    private var readyDetail: String? {
        guard case let .ready(version) = controller.state else { return nil }
        return L10n.format("translation.selectionHelper.state.ready", version)
    }

    @ViewBuilder
    private var actions: some View {
        switch controller.state {
        case .checking, .connecting:
            ProgressView()
                .controlSize(.small)
                .accessibilityLabel(L10n.string("translation.selectionHelper.connecting"))
        case .notInstalled:
            Button(L10n.string("translation.selectionHelper.download")) {
                controller.openDownloadPage()
            }
        case .notRunning, .notPaired:
            Button(L10n.string("translation.selectionHelper.setup.connect"), action: onShowSetup)
        case .missingAccessibilityPermission:
            Button(L10n.string("translation.selectionHelper.permissionSettings"), action: onShowSetup)
        case .connectionFailed:
            Button(L10n.string("translation.selectionHelper.connectionDetails"), action: onShowSetup)
        case .versionOutdated:
            Button(L10n.string("translation.selectionHelper.update")) {
                controller.openDownloadPage()
            }
        case .ready, .installationConflict:
            Button(L10n.string("translation.selectionHelper.recheck")) {
                controller.refresh(allowLaunch: false)
            }
        }
    }
}

struct PermissionDiagnosticCard: View {
    let diagnostic: PermissionDiagnosticSnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: systemImage)
                .font(.headline)
            LabeledContent(L10n.string("settings.permissionDiagnostic.status")) {
                Text(diagnostic.granted ? L10n.string("settings.granted") : L10n.string("settings.missing"))
            }
            LabeledContent(L10n.string("settings.permissionDiagnostic.bundleID")) {
                Text(diagnostic.bundleID)
                    .textSelection(.enabled)
            }
            LabeledContent(L10n.string("settings.permissionDiagnostic.appPath")) {
                Text(diagnostic.appPath)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            LabeledContent(L10n.string("settings.permissionDiagnostic.signature")) {
                Text(signatureText)
                    .textSelection(.enabled)
            }
            LabeledContent(L10n.string("settings.permissionDiagnostic.teamID")) {
                Text(diagnostic.teamID ?? L10n.string("settings.permissionDiagnostic.none"))
                    .textSelection(.enabled)
            }
            if diagnostic.kind == .screenRecording {
                LabeledContent(L10n.string("settings.permissionDiagnostic.usageDescription")) {
                    Text(diagnostic.hasUsageDescription ? L10n.string("settings.present") : L10n.string("settings.missing"))
                }
            }
            LabeledContent(L10n.string("settings.permissionDiagnostic.recommendedAction")) {
                Text(recommendedActionText)
                    .foregroundStyle(diagnostic.granted ? .secondary : .primary)
            }
            LabeledContent(L10n.string("settings.permissionDiagnostic.identityIssue")) {
                Text(identityIssueText)
                    .foregroundStyle(diagnostic.identityIssue == .none ? Color.secondary : Color.orange)
            }
            if !diagnostic.matchingRunningAppPaths.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.string("settings.permissionDiagnostic.runningPaths"))
                        .font(.caption.weight(.semibold))
                    ForEach(diagnostic.matchingRunningAppPaths, id: \.self) { path in
                        Text(path)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    }
                }
            }
            if let command = diagnostic.manualTCCResetCommand {
                Text(L10n.string("settings.permissionRecovery.manualOnly"))
                    .fixedSize(horizontal: false, vertical: true)
                Text(command)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .accessibilityLabel(L10n.string("settings.permissionRecovery.commandAccessibility"))
                Text(L10n.string("settings.permissionRecovery.consequence"))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.caption)
        .padding(.vertical, BlocksVisualTokens.Spacing.xs)
    }

    private var title: String {
        switch diagnostic.kind {
        case .screenRecording:
            L10n.string("settings.screenRecording")
        case .accessibility:
            L10n.string("permission.assist.blocksAccessibility.title")
        case .inputMonitoring:
            L10n.string("permission.assist.inputMonitoring.title")
        }
    }

    private var systemImage: String {
        switch diagnostic.kind {
        case .screenRecording:
            "record.circle"
        case .accessibility:
            "figure.wave"
        case .inputMonitoring:
            "keyboard"
        }
    }

    private var signatureText: String {
        switch diagnostic.signatureKind {
        case "adhoc":
            return L10n.string("settings.permissionDebugAdHoc")
        case "signed-no-team":
            return L10n.string("settings.permissionDebugCertificateWithoutTeam")
        case "signed":
            return L10n.format("settings.permissionDebugTeamID", diagnostic.teamID ?? "-")
        default:
            return diagnostic.signatureKind
        }
    }

    private var recommendedActionText: String {
        switch diagnostic.recommendedAction {
        case .granted:
            L10n.string("settings.permissionActionGranted")
        case .requestInSystemSettings:
            L10n.string("settings.permissionActionRequest")
        case .reopenApp:
            L10n.string("settings.permissionActionReopen")
        case .stableSigningRecommended:
            L10n.string("settings.permissionActionStableSigning")
        case .signingOrIdentityMismatch:
            L10n.string("settings.permissionActionSigningOrIdentityMismatch")
        }
    }

    private var identityIssueText: String {
        switch diagnostic.identityIssue {
        case .none:
            L10n.string("settings.permissionIdentityIssue.none")
        case .adHocSigned:
            L10n.string("settings.permissionIdentityIssue.adHocSigned")
        case .missingUsageDescription:
            L10n.string("settings.permissionIdentityIssue.missingUsageDescription")
        case .signingOrIdentityMismatch:
            L10n.string("settings.permissionIdentityIssue.signingOrIdentityMismatch")
        }
    }
}

struct PermissionDiagnosticRow: View {
    let diagnostic: PermissionDiagnosticSnapshot
    let requestAction: () -> Void
    var recoveryAction: () -> Void = {}

    var body: some View {
        HStack(alignment: .center, spacing: SettingsLayout.rowSpacing) {
            VStack(alignment: .leading, spacing: BlocksVisualTokens.Spacing.xxs) {
                Text(title)
                    .font(.body)
                    .accessibilityHeading(.h2)
                    .fixedSize(horizontal: false, vertical: true)
                    .settingsGeometryProbe("row.\(title)")
                Label {
                    Text(statusText)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: diagnostic.granted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(diagnostic.granted ? Color.green : Color.orange)
                }
                .font(.callout.weight(.medium))
                .help(purpose)
                .accessibilityHint(purpose)
                if !diagnostic.granted, diagnostic.recommendedAction == .reopenApp {
                    Text(diagnostic.recommendedAction.localizedPrimaryRowDetail)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(minWidth: SettingsLayout.labelMinimumWidth, maxWidth: .infinity, alignment: .leading)

            if !diagnostic.granted {
                SettingsValueColumn {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: BlocksVisualTokens.Spacing.sm) {
                            permissionActions
                        }
                        .fixedSize(horizontal: true, vertical: false)

                        VStack(alignment: .trailing, spacing: BlocksVisualTokens.Spacing.xs) {
                            permissionActions
                        }
                        .fixedSize(horizontal: true, vertical: false)
                    }
                    .settingsGeometryProbe("value.\(title)")
                }
            }
        }
        .padding(.vertical, SettingsLayout.rowVerticalPadding)
        .frame(minHeight: 56)
        .settingsGeometryProbe("rowShell.\(title)")
    }

    @ViewBuilder
    private var permissionActions: some View {
        let requestTitle = L10n.string("settings.permissionRequestAccess")
        let recoveryTitle = L10n.string("settings.permissionAccessNotWorking")
        Button(requestTitle, action: requestAction)
            .accessibilityLabel(L10n.format("settings.permissionActionFor", title, requestTitle))
            .help(purpose)
            .accessibilityHint(purpose)
        Button(recoveryTitle, action: recoveryAction)
            .accessibilityLabel(L10n.format("settings.permissionActionFor", title, recoveryTitle))
    }

    private var statusText: String {
        L10n.string(diagnostic.granted ? "settings.granted" : "settings.permissionOverview.notDetected")
    }

    private var purpose: String {
        switch diagnostic.kind {
        case .screenRecording:
            L10n.string("settings.permissionOverview.screenRecordingPurpose")
        case .accessibility:
            L10n.string("settings.permissionOverview.accessibilityPurpose")
        case .inputMonitoring:
            PermissionAssistKind.inputMonitoring.detail
        }
    }

    private var title: String {
        switch diagnostic.kind {
        case .screenRecording:
            L10n.string("settings.screenRecording")
        case .accessibility:
            L10n.string("permission.assist.blocksAccessibility.title")
        case .inputMonitoring:
            L10n.string("permission.assist.inputMonitoring.title")
        }
    }
}

extension PermissionRecommendedAction {
    var localizedPrimaryRowDetail: String {
        switch self {
        case .granted:
            L10n.string("settings.permissionActionGranted")
        case .requestInSystemSettings:
            L10n.string("settings.permissionActionRequest")
        case .reopenApp:
            L10n.string("settings.permissionActionReopen")
        case .stableSigningRecommended, .signingOrIdentityMismatch:
            // Keep signing, bundle identity and TCC diagnostics inside the
            // explicit help disclosure. The primary permission row should
            // describe the user action instead of exposing build internals.
            L10n.string("settings.permissionActionRequest")
        }
    }
}

struct PermissionDragDropCard: View {
    var detail: String = L10n.string("settings.permissionDrag.detail")

    private var appURL: URL {
        Bundle.main.bundleURL
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(nsImage: NSApplication.shared.applicationIconImage)
                .resizable()
                .frame(width: 42, height: 42)
                .clipShape(
                    RoundedRectangle(
                        cornerRadius: BlocksVisualTokens.CornerRadius.control,
                        style: .continuous
                    )
                )
                .onDrag {
                    NSItemProvider(object: appURL as NSURL)
                }
                .accessibilityLabel(L10n.string("settings.permissionDrag.title"))

            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.string("settings.permissionDrag.title"))
                    .font(.subheadline.weight(.semibold))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)
        }
        .padding(.vertical, BlocksVisualTokens.Spacing.sm)
    }
}
