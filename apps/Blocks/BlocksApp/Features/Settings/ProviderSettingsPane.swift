import BlocksCore
import SwiftUI

private enum ProviderDetailsFocusField: String, Hashable {
    case accountAlias = "settings.providers.details.account-alias"
    case baseURL = "settings.providers.details.base-url"
    case model = "settings.providers.details.model"
}

struct ProviderSettingsPane: View {
    @EnvironmentObject private var routeStateStore: SettingsRouteStateStore
    @EnvironmentObject private var appModel: AppModel
    @EnvironmentObject private var providerStore: ProviderStore
    @Environment(\.accessibilityVoiceOverEnabled)
    private var accessibilityVoiceOverEnabled
    @AppStorage("provider.api.keychainAccountAlias") private var apiKeychainAccountAlias = ""
    @AppStorage("provider.api.baseURL") private var storedBaseURL = ""
    @AppStorage("provider.api.modelName") private var apiModelName = ""
    @AppStorage("provider.api.secretLifecycleState") private var secretLifecycleStateRawValue = ProviderSecretLifecycleState.missing.rawValue
    @AppStorage("provider.api.storedSecretAccountAlias") private var storedSecretAccountAlias = ""
    @State private var apiBaseURLDraft = ""
    @State private var apiKeychainAccountAliasDraft = ""
    @State private var apiModelNameDraft = ""
    @State private var baseURLValidationFailed = false
    @FocusState private var focusedDetailsField: ProviderDetailsFocusField?
    @State private var secretCandidate = ""
    @State private var providerUserSecretStoreConfirmed = false
    @State private var confirmedConnectionTestAuthorization: ProviderOneTimeConnectionTestAuthorization?
    @State private var externalTransferGranted = false
    @State private var credentialSaveFailureAlias: String?
    @State private var externalTransferFeedback: SettingsFeedbackDescriptor?
    @State private var isRunningConnectionTest = false
    @State private var isRunningUserSecretGate = false
    @State private var showsUserSecretDeletionConfirmation = false
    @State private var connectionTestTask: Task<Void, Never>?
    @State private var activeConnectionTestID: UUID?
    private var secretLifecycleState: ProviderSecretLifecycleState {
        let persisted = ProviderSecretLifecycleState(
            rawValue: secretLifecycleStateRawValue
        ) ?? .missing
        if persisted.hasStoredUserSecret,
           !hasStoredSecretForCurrentAlias {
            return .missing
        }
        return persisted
    }

    private var apiBaseURL: String {
        ProviderRuntimeGate.normalizedProviderBaseURL(storedBaseURL) ?? ""
    }

    private var normalizedStoredSecretAccountAlias: String {
        ProviderSettingsPersistence.migratedStoredAccountAlias(
            lifecycleStateRawValue: secretLifecycleStateRawValue,
            storedAccountAlias: storedSecretAccountAlias,
            currentAccountAlias: apiKeychainAccountAlias
        ) ?? ""
    }

    private var hasStoredSecretForCurrentAlias: Bool {
        ProviderSettingsPersistence.hasStoredSecret(
            lifecycleStateRawValue: secretLifecycleStateRawValue,
            storedAccountAlias: normalizedStoredSecretAccountAlias,
            currentAccountAlias: apiKeychainAccountAlias
        )
    }

    private var providerConnectionReadiness: ProviderConnectionReadiness {
        ProviderConnectionReadiness.make(
            apiKeychainAccountAlias: apiKeychainAccountAlias,
            apiBaseURL: apiBaseURL,
            apiModelName: apiModelName,
            secretLifecycleState: secretLifecycleState
        )
    }

    private var cancelledAliasMigrationRecoveryNoticeState:
        ProviderCancelledAliasMigrationRecoveryNoticeState {
        providerStore.cancelledAliasMigrationRecoveryNoticeState
    }

    private var canStoreProviderUserSecret: Bool {
        !secretCandidate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !apiKeychainAccountAliasDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && providerUserSecretStoreConfirmed
            && cancelledAliasMigrationRecoveryNoticeState == .absent
    }

    private var cancelledAliasMigrationRecoveryNotice:
        ProviderCancelledAliasMigrationRecoveryNotice? {
        guard case let .valid(notice) = cancelledAliasMigrationRecoveryNoticeState
        else { return nil }
        return notice
    }

    private var credentialFeedback: SettingsFeedbackDescriptor? {
        switch cancelledAliasMigrationRecoveryNoticeState {
        case .absent:
            return credentialSaveFailureAlias.map { alias in
                SettingsFeedbackDescriptor(
                    kind: .error,
                    title: L10n.string("settings.providerCredentialSaveFailed.title"),
                    detail: L10n.format("settings.providerCredentialSaveFailed.detail", alias)
                )
            }
        case let .valid(notice):
            return SettingsFeedbackDescriptor(
                kind: .warning,
                title: L10n.string("settings.providerCancelledAliasMigration.title"),
                detail: L10n.format(
                    "settings.providerCancelledAliasMigration.detail",
                    notice.destinationAlias
                )
            )
        case .malformed:
            return SettingsFeedbackDescriptor(
                kind: .error,
                title: L10n.string("settings.providerCancelledAliasMigrationMalformed.title"),
                detail: L10n.string("settings.providerCancelledAliasMigrationMalformed.detail")
            )
        }
    }

    private var credentialDeletionAlias: String {
        cancelledAliasMigrationRecoveryNotice?.destinationAlias
            ?? normalizedStoredSecretAccountAlias
    }

    private var connectionDestination: String {
        URL(string: apiBaseURL)?.host ?? apiBaseURL
    }

    private var openAITestConnectionReady: Bool {
        !apiKeychainAccountAlias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !apiBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !apiModelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && hasStoredSecretForCurrentAlias
    }

    private var canRunOpenAITestConnection: Bool {
        openAITestConnectionReady
            && confirmedConnectionTestAuthorization != nil
            && !isRunningConnectionTest
            && !isRunningUserSecretGate
    }

    private var testAvailabilityHint: String? {
        guard openAITestConnectionReady else { return L10n.string("settings.openAITestConnectionUnavailable") }
        guard connectionFeedback == nil else { return nil }
        return L10n.string("settings.providerAwaitingTest")
    }

    private var connectionConfigurationFingerprint: ProviderConnectionConfigurationFingerprint {
        ProviderConnectionConfigurationFingerprint(
            baseURL: apiBaseURL,
            modelName: apiModelName,
            keychainAccountAlias: apiKeychainAccountAlias,
            credentialRevision: providerStore.providerCredentialRevision
        )
    }

    private var connectionFeedback: SettingsFeedbackDescriptor? {
        if isRunningConnectionTest {
            return SettingsFeedbackDescriptor(
                kind: .information,
                title: L10n.string("settings.providerConnectionTesting.title"),
                detail: L10n.string("settings.providerConnectionTesting.detail")
            )
        }
        guard let result = providerStore.openAIConnectionLastResult else {
            return nil
        }
        return SettingsFeedbackDescriptor(
            kind: result.ok ? .success : .error,
            title: result.ok
                ? L10n.string("settings.providerConnectionSucceeded.title")
                : L10n.string("settings.providerConnectionFailed.title"),
            detail: result.status.localizedSettingsDetail
        )
    }

    var body: some View {
        content
            .confirmationDialog(
                L10n.string("settings.providerUserSecretDeleteConfirmationTitle"),
                isPresented: $showsUserSecretDeletionConfirmation,
                titleVisibility: .visible
            ) {
                Button(
                    L10n.string("settings.providerUserSecretDelete"),
                    role: .destructive
                ) {
                    runProviderUserSecretGate(action: .deleteStored)
                    showsUserSecretDeletionConfirmation = false
                }
                Button(L10n.string("common.cancel"), role: .cancel) {
                    showsUserSecretDeletionConfirmation = false
                }
            } message: {
                Text(
                    L10n.format(
                        "settings.providerUserSecretDeleteConfirmationDetail",
                        credentialDeletionAlias
                    )
                )
            }
            .onChange(of: connectionConfigurationFingerprint) { _, fingerprint in
                cleanupConnectionTestForRouteExit()
                providerStore.activateOpenAIConnectionConfiguration(fingerprint)
                synchronizeExternalTransferGrant()
            }
            .onAppear {
                restoreProviderDetailsDraftIfNeeded()
                synchronizeExternalTransferGrant()
                restoreDetailsFocusIfRequested()
            }
            .onChange(of: focusedDetailsField) { previousField, focusedField in
                handleDetailsFocusChange(focusedField)
                if previousField == .baseURL, focusedField != .baseURL {
                    saveProviderBaseURLDraft()
                }
                if previousField == .model, focusedField != .model {
                    saveProviderModelNameDraft()
                }
            }
            .onChange(of: routeStateStore.focusRestorationRequest?.token) { _, _ in
                restoreDetailsFocusIfRequested()
            }
            .onDisappear {
                cacheProviderDetailsDraft()
                discardSensitiveDrafts()
                cleanupConnectionTestForRouteExit()
            }
    }

    @ViewBuilder
    private var content: some View {
        SettingsSection(title: L10n.string("settings.providerDefault")) {
            SettingsFormRow(
                title: L10n.string("settings.providerKeychainAccount")
            ) {
                TextField(L10n.string("settings.providerKeychainAccountPlaceholder"), text: $apiKeychainAccountAliasDraft)
                    .textFieldStyle(.roundedBorder)
                    .help(L10n.string("settings.providerCredentialName.detail"))
                    .focused($focusedDetailsField, equals: .accountAlias)
                    .accessibilityIdentifier(ProviderDetailsFocusField.accountAlias.rawValue)
                    .disabled(isRunningUserSecretGate)
            }

            SettingsRowDivider()

            SettingsFormRow(
                title: L10n.string("settings.providerBaseURL"),
                detail: baseURLValidationFailed
                    ? L10n.string("settings.providerConnectionFailure.address")
                    : nil
            ) {
                TextField(L10n.string("settings.providerBaseURLPlaceholder"), text: $apiBaseURLDraft)
                    .textFieldStyle(.roundedBorder)
                    .focused($focusedDetailsField, equals: .baseURL)
                    .accessibilityIdentifier(ProviderDetailsFocusField.baseURL.rawValue)
                    .onSubmit(saveProviderBaseURLDraft)
                    .onChange(of: apiBaseURLDraft) { _, _ in
                        baseURLValidationFailed = false
                        cacheProviderDetailsDraft()
                    }
            }

            SettingsRowDivider()

            SettingsFormRow(
                title: L10n.string("settings.providerModel")
            ) {
                TextField(L10n.string("settings.providerModelPlaceholder"), text: $apiModelNameDraft)
                    .textFieldStyle(.roundedBorder)
                    .focused($focusedDetailsField, equals: .model)
                    .accessibilityIdentifier(ProviderDetailsFocusField.model.rawValue)
                    .onSubmit(saveProviderModelNameDraft)
                    .onChange(of: apiModelNameDraft) { _, _ in
                        cacheProviderDetailsDraft()
                    }
            }

        }

        SettingsSection(title: L10n.string("settings.providerCredential")) {
            SettingsFormRow(
                title: L10n.string("settings.providerSecretCandidate")
            ) {
                SecureField(L10n.string("settings.providerSecretCandidatePlaceholder"), text: $secretCandidate)
                    .textFieldStyle(.roundedBorder)
                    .disabled(isRunningUserSecretGate)
            }

            SettingsRowDivider()

            SettingsFormRow(
                title: L10n.string("settings.providerUserSecretConfirmStore")
            ) {
                SettingsCheckbox(
                    L10n.string("settings.providerUserSecretConfirmStore"),
                    isOn: $providerUserSecretStoreConfirmed
                )
                .labelsHidden()
                .disabled(isRunningUserSecretGate)
            }

            SettingsRowDivider()

            SettingsActionRow(
                title: secretLifecycleState.localizedTitle
            ) {
                Button {
                    guard canStoreProviderUserSecret, !isRunningUserSecretGate else { return }
                    let alias = ProviderSettingsPersistence.normalizedAccountAlias(
                        apiKeychainAccountAliasDraft
                    )
                    let secret = secretCandidate
                    let previousAlias = normalizedStoredSecretAccountAlias
                    isRunningUserSecretGate = true
                    credentialSaveFailureAlias = nil
                    cleanupConnectionTestForRouteExit()
                    Task { @MainActor in
                        let outcome = await appModel.performProviderUserSecretGate(
                            action: .saveOrReplace,
                            accountAlias: alias,
                            secretCandidate: secret,
                            replacingAccountAlias: previousAlias.isEmpty ? nil : previousAlias
                        )
                        if outcome.operationSucceeded,
                           outcome.lifecycleRawValue == ProviderSecretLifecycleState.userSecretStored.rawValue {
                            apiKeychainAccountAliasDraft = alias
                            synchronizeExternalTransferGrant()
                            cacheProviderDetailsDraft()
                            secretCandidate = ""
                            providerUserSecretStoreConfirmed = false
                        } else {
                            credentialSaveFailureAlias = alias
                        }
                        isRunningUserSecretGate = false
                    }
                } label: {
                    Label(L10n.string("settings.providerUserSecretSave"), systemImage: "externaldrive.badge.checkmark")
                }
                .disabled(!canStoreProviderUserSecret || isRunningUserSecretGate)

                if !credentialDeletionAlias.isEmpty,
                   cancelledAliasMigrationRecoveryNoticeState != .malformed {
                    Button(role: .destructive) {
                        showsUserSecretDeletionConfirmation = true
                    } label: {
                        Label(L10n.string("settings.providerUserSecretDelete"), systemImage: "trash")
                    }
                    .disabled(isRunningUserSecretGate)
                }
            }

            if let credentialFeedback {
                SettingsRowDivider()
                SettingsFeedbackSlot(feedback: credentialFeedback)
            }
        }

        SettingsSection(title: L10n.string("settings.providerConnection")) {
            SettingsFormRow(
                title: L10n.string("settings.openAITestConnectionConfirmExternalTransfer"),
                detail: openAITestConnectionReady
                    ? L10n.format("settings.providerOneTimeTest.detail", connectionDestination)
                    : nil
            ) {
                SettingsCheckbox(
                    L10n.string("settings.openAITestConnectionConfirmExternalTransfer"),
                    isOn: Binding(
                        get: { confirmedConnectionTestAuthorization != nil },
                        set: { confirmed in
                            confirmedConnectionTestAuthorization = confirmed
                                ? ProviderOneTimeConnectionTestAuthorization()
                                : nil
                        }
                    )
                )
                .labelsHidden()
            }
            .disabled(!openAITestConnectionReady || isRunningConnectionTest || isRunningUserSecretGate)

            SettingsRowDivider()

            SettingsActionRow(
                title: L10n.string("settings.providerTestRequest"),
                detail: testAvailabilityHint
            ) {
                Button {
                    guard canRunOpenAITestConnection,
                          let authorization = confirmedConnectionTestAuthorization else { return }
                    confirmedConnectionTestAuthorization = nil
                    guard authorization.isCurrent() else { return }
                    let fingerprint = connectionConfigurationFingerprint
                    let testID = UUID()
                    connectionTestTask?.cancel()
                    providerStore.activateOpenAIConnectionConfiguration(fingerprint)
                    activeConnectionTestID = testID
                    isRunningConnectionTest = true
                    connectionTestTask = Task { @MainActor in
                        await appModel.runOpenAIConnectionTest(
                            baseURL: fingerprint.baseURL,
                            modelName: fingerprint.modelName,
                            keychainAccountAlias: fingerprint.keychainAccountAlias,
                            configurationFingerprint: fingerprint,
                            oneTimeAuthorization: authorization
                        )
                        guard !Task.isCancelled, activeConnectionTestID == testID else {
                            return
                        }
                        isRunningConnectionTest = false
                        activeConnectionTestID = nil
                        connectionTestTask = nil
                    }
                } label: {
                    Label(L10n.string("settings.openAITestConnectionRun"), systemImage: "network")
                }
                .disabled(!canRunOpenAITestConnection)
            }

            if let connectionFeedback {
                SettingsRowDivider()
                SettingsFeedbackSlot(feedback: connectionFeedback)
            }
        }

        SettingsSection(title: L10n.string("settings.providerTranslationTransfer.title")) {
            SettingsToggleRow(
                title: L10n.string("settings.providerTranslationTransfer.toggle"),
                detail: openAITestConnectionReady
                    ? L10n.format("settings.providerTranslationTransfer.detail", connectionDestination)
                    : L10n.string("settings.providerTranslationTransfer.noDestination"),
                isOn: Binding(
                    get: { externalTransferGranted },
                    set: setExternalTransferGranted
                )
            )
            .disabled((!openAITestConnectionReady && !externalTransferGranted)
                || isRunningUserSecretGate)
            if openAITestConnectionReady {
                SettingsSectionNote(text: L10n.string("settings.providerTranslationTransfer.reauthorization"))
            }
            SettingsFeedbackSlot(feedback: externalTransferFeedback)
        }

        BlocksPluginUISlotHost(
            manager: appModel.translationPluginManager,
            runtime: appModel.pluginRuntimeCoordinator,
            slot: .providerDiagnosticCard,
            context: [
                "provider_count": .int(providerStore.llmProviderProfiles.count),
                "ocr_engine_count": .int(providerStore.ocrEngineProfiles.count),
                "connection_ready": .bool(providerConnectionReadiness.ready)
            ],
            protectedContext: [
                "base_url": .string(apiBaseURL),
                "model": .string(apiModelName),
                "keychain_alias": .string(apiKeychainAccountAlias)
            ],
            requiredDataPermission: .providerMetadata
        )
    }

    private func runProviderUserSecretGate(action: ProviderUserSecretAction, secretCandidate: String? = nil) {
        let targetAlias = action == .deleteStored
            ? credentialDeletionAlias
            : apiKeychainAccountAlias
        guard !isRunningUserSecretGate else { return }
        isRunningUserSecretGate = true
        Task { @MainActor in
            await completeProviderUserSecretGate(
                action: action,
                targetAlias: targetAlias,
                secretCandidate: secretCandidate
            )
        }
    }

    private func completeProviderUserSecretGate(
        action: ProviderUserSecretAction,
        targetAlias: String,
        secretCandidate: String?
    ) async {
        let outcome = await appModel.performProviderUserSecretGate(
            action: action,
            accountAlias: targetAlias,
            secretCandidate: secretCandidate
        )
        if outcome.operationSucceeded {
            synchronizeExternalTransferGrant()
        }
        isRunningUserSecretGate = false
    }

    private func saveProviderBaseURLDraft() {
        guard apiBaseURLDraft != apiBaseURL else { return }
        guard let savedBaseURL = ProviderSettingsPersistence.saveProviderBaseURL(
            apiBaseURLDraft
        ) else {
            baseURLValidationFailed = true
            cacheProviderDetailsDraft()
            return
        }
        baseURLValidationFailed = false
        apiBaseURLDraft = savedBaseURL
        cacheProviderDetailsDraft()
    }

    private func saveProviderModelNameDraft() {
        guard apiModelNameDraft != apiModelName else { return }
        guard let savedModelName = ProviderSettingsPersistence
            .saveProviderModelName(apiModelNameDraft) else {
            return
        }
        apiModelNameDraft = savedModelName
        synchronizeExternalTransferGrant()
        cacheProviderDetailsDraft()
    }

    private func restoreProviderDetailsDraftIfNeeded() {
        guard let draft = routeStateStore.providerDetailsDraft(
            for: SettingsViewMode.providerConfigurationToken
        ) else {
            apiBaseURLDraft = apiBaseURL
            apiKeychainAccountAliasDraft = apiKeychainAccountAlias
            apiModelNameDraft = apiModelName
            return
        }
        apiBaseURLDraft = draft.apiBaseURLDraft
        baseURLValidationFailed = draft.baseURLValidationFailed
        apiKeychainAccountAliasDraft = draft.accountAliasDraft
        apiModelNameDraft = draft.modelNameDraft
    }

    private func handleDetailsFocusChange(
        _ focusedField: ProviderDetailsFocusField?
    ) {
        let routeToken = SettingsViewMode.providerConfigurationToken
        if let focusedField {
            routeStateStore.recordFocusTarget(
                focusedField.rawValue,
                for: .providers,
                routeToken: routeToken
            )
            return
        }
        Task { @MainActor in
            await Task.yield()
            guard appModel.selectedSection.settingsViewMode == .providers,
                  focusedDetailsField == nil else {
                return
            }
            routeStateStore.clearFocusTarget(
                for: .providers,
                routeToken: routeToken
            )
        }
    }

    private func restoreDetailsFocusIfRequested() {
        guard let request = routeStateStore.focusRestorationRequest,
              request.mode == .providers else {
            return
        }
        routeStateStore.consumeFocusRestorationRequest(request)
        guard
              routeStateStore.shouldRestoreFocus(
                  for: request,
                  mode: .providers,
                  routeToken: SettingsViewMode.providerConfigurationToken,
                  voiceOverEnabled: accessibilityVoiceOverEnabled
              ),
              let field = ProviderDetailsFocusField(rawValue: request.target) else {
            return
        }
        Task { @MainActor in
            await Task.yield()
            guard appModel.selectedSection == .providers,
                  focusedDetailsField == nil else {
                return
            }
            focusedDetailsField = field
        }
    }

    private func cacheProviderDetailsDraft() {
        guard baseURLValidationFailed
                || apiBaseURLDraft != apiBaseURL
                || apiKeychainAccountAliasDraft != apiKeychainAccountAlias
                || apiModelNameDraft != apiModelName else {
            routeStateStore.clearProviderDetailsDraft(
                for: SettingsViewMode.providerConfigurationToken
            )
            return
        }
        routeStateStore.updateProviderDetailsDraft(
            ProviderDetailsRouteDraft(
                apiBaseURLDraft: apiBaseURLDraft,
                accountAliasDraft: apiKeychainAccountAliasDraft,
                modelNameDraft: apiModelNameDraft,
                baseURLValidationFailed: baseURLValidationFailed
            ),
            for: SettingsViewMode.providerConfigurationToken
        )
    }

    private func discardSensitiveDrafts() {
        secretCandidate = ""
        providerUserSecretStoreConfirmed = false
        showsUserSecretDeletionConfirmation = false
        apiKeychainAccountAliasDraft = apiKeychainAccountAlias
    }

    private func cleanupConnectionTestForRouteExit() {
        connectionTestTask?.cancel()
        connectionTestTask = nil
        activeConnectionTestID = nil
        isRunningConnectionTest = false
        confirmedConnectionTestAuthorization = nil
        providerStore.deactivateOpenAIConnectionConfiguration()
    }

    private func setExternalTransferGranted(_ isGranted: Bool) {
        externalTransferFeedback = nil
        guard isGranted else {
            let durablyRevoked = ProviderSettingsPersistence
                .revokeExternalTransferGrant()
            externalTransferGranted = false
            if !durablyRevoked {
                externalTransferFeedback = SettingsFeedbackDescriptor(
                    kind: .error,
                    title: L10n.string("settings.providerExternalTransferRevocationFailed.title"),
                    detail: L10n.string("settings.providerExternalTransferRevocationFailed.detail")
                )
            }
            return
        }
        let authorizationIntent = ProviderSettingsPersistence
            .captureExternalTransferAuthorizationIntent()
        guard openAITestConnectionReady,
              let target = ProviderSettingsPersistence
                  .currentExternalTransferTarget(),
              ProviderSettingsPersistence.issueExternalTransferGrant(
                  for: target,
                  authorizationIntent: authorizationIntent
              ) else {
            externalTransferGranted = false
            externalTransferFeedback = SettingsFeedbackDescriptor(
                kind: .error,
                title: L10n.string("settings.providerTranslationTransfer.saveFailed"),
                detail: L10n.string("settings.providerTranslationTransfer.saveFailed.detail")
            )
            return
        }
        externalTransferGranted = true
    }

    private func synchronizeExternalTransferGrant() {
        externalTransferGranted = ProviderSettingsPersistence.hasCurrentExternalTransferGrant()
    }

}

struct ProviderConnectionReadiness {
    let ready: Bool
    let summary: String

    static func make(
        apiKeychainAccountAlias: String,
        apiBaseURL: String,
        apiModelName: String,
        secretLifecycleState: ProviderSecretLifecycleState
    ) -> ProviderConnectionReadiness {
        let hasAlias = !apiKeychainAccountAlias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasBaseURL = ProviderRuntimeGate.normalizedProviderBaseURL(apiBaseURL) != nil
        let hasModel = !apiModelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let dryRunReady = hasAlias && hasBaseURL && hasModel && secretLifecycleState.hasStoredUserSecret
        return ProviderConnectionReadiness(
            ready: dryRunReady,
            summary: dryRunReady
                ? L10n.string("settings.providerConnectionReadyDryRun")
                : L10n.string("settings.providerConnectionBlockedAPI")
        )
    }
}

enum ProviderSecretLifecycleState: String {
    case missing
    case testSecretSaved = "test_secret_saved"
    case testSecretRotated = "test_secret_rotated"
    case placeholderSaved = "placeholder_saved"
    case placeholderUpdated = "placeholder_updated"
    case deletedVerified = "deleted_verified"
    case userSecretStored = "user_secret_stored"
    case userSecretDeletedVerified = "user_secret_deleted_verified"

    var localizedTitle: String {
        switch self {
        case .missing:
            L10n.string("settings.providerSecretMissing")
        case .testSecretSaved, .testSecretRotated, .placeholderSaved,
             .placeholderUpdated, .deletedVerified,
             .userSecretDeletedVerified:
            L10n.string("settings.providerSecretMissing")
        case .userSecretStored:
            L10n.string("settings.providerUserSecretStored")
        }
    }

    var hasStoredUserSecret: Bool {
        switch self {
        case .userSecretStored:
            true
        case .missing, .testSecretSaved, .testSecretRotated, .placeholderSaved, .placeholderUpdated, .deletedVerified, .userSecretDeletedVerified:
            false
        }
    }
}

extension OpenAIConnectionStatus {
    var localizedSettingsDetail: String {
        switch self {
        case .success:
            L10n.string("settings.providerConnectionSucceeded.detail")
        case .missingConfiguration:
            L10n.string("settings.providerConnectionBlockedAPI")
        case .confirmationRequired:
            L10n.string("settings.providerConnectionFailure.confirmation")
        case .missingSecret, .unauthorized, .forbidden:
            L10n.string("settings.providerConnectionFailure.credential")
        case .invalidBaseURL:
            L10n.string("settings.providerConnectionFailure.address")
        case .rateLimited:
            L10n.string("settings.providerConnectionFailure.rateLimit")
        case .timeout, .networkError:
            L10n.string("settings.providerConnectionFailure.network")
        case .serverError, .invalidResponse, .httpError:
            L10n.string("settings.providerConnectionFailure.service")
        case .unsupportedCapability:
            L10n.string("settings.providerConnectionFailure.capability")
        }
    }
}
