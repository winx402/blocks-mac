import BlocksCore
import Combine
import Foundation

enum PrivacyPolicyAvailability: Equatable {
    case loading
    case ready
    case failed
}

/// Atomically admits a live capture's database transaction against privacy
/// revocation. A token is valid only while the gate remains open for its
/// generation; revocation closes the gate under the same lock that protects
/// admitted insert and retention work.
struct PrivacyCaptureAdmissionToken: @unchecked Sendable {
    fileprivate let gate: PrivacyCaptureAdmissionGate
    let generation: Int

    func withAuthorizedAdmission<Result>(
        _ operation: () throws -> Result
    ) rethrows -> Result? {
        try gate.withAuthorizedAdmission(
            expectedGeneration: generation,
            operation
        )
    }
}

final class PrivacyCaptureAdmissionGate: @unchecked Sendable {
    private let lock = NSLock()
    private var generation = 0
    private var isClosed = true

    func invalidate(generation: Int) {
        lock.withLock {
            self.generation = generation
            isClosed = true
        }
    }

    func open(generation: Int) {
        lock.withLock {
            guard self.generation == generation else { return }
            isClosed = false
        }
    }

    func token(generation: Int) -> PrivacyCaptureAdmissionToken? {
        lock.withLock {
            guard !isClosed, self.generation == generation else { return nil }
            return PrivacyCaptureAdmissionToken(gate: self, generation: generation)
        }
    }

    func withAuthorizedAdmission<Result>(
        expectedGeneration: Int,
        _ operation: () throws -> Result
    ) rethrows -> Result? {
        lock.lock()
        defer { lock.unlock() }
        guard !isClosed, generation == expectedGeneration else { return nil }
        return try operation()
    }
}

protocol PrivacyPolicyStoring: Sendable {
    func snapshot() throws -> PrivacyPolicySnapshot
    func savePolicy(subject: PrivacyPolicySubject, policy: PrivacyPolicyStatus) throws
}

extension PrivacyPolicyRepository: PrivacyPolicyStoring {
    func savePolicy(subject: PrivacyPolicySubject, policy: PrivacyPolicyStatus) throws {
        try applyPolicy(subject: subject, policy: policy)
    }
}

@MainActor
final class PrivacyStore: ObservableObject {
    struct PolicyCommand: Identifiable {
        let id = UUID()
        let subject: PrivacyPolicySubject
        let policy: PrivacyPolicyStatus
        let appID: String
        let affectedApps: [PrivacyAppInstance]
    }

    @Published private(set) var apps: [PrivacyAppInstance] = []
    @Published private(set) var policySnapshot = PrivacyPolicySnapshot()
    @Published private(set) var capturePolicyAvailability: PrivacyPolicyAvailability = .loading
    @Published private(set) var privacyCaptureAuthorizationGeneration = 0
    @Published private(set) var isScanningApps = false
    @Published private(set) var appScanFailed = false
    @Published private(set) var pendingConfirmation: PolicyCommand?
    @Published private(set) var inFlightMutation: PolicyCommand?
    @Published private(set) var failedMutation: PolicyCommand?
    @Published var searchQuery = ""
    @Published var policyFilter: PrivacyPolicyStatus?
    @Published var identityFilter: PrivacyIdentityIssue?

    private var repository: (any PrivacyPolicyStoring)?
    private let openRepository: (@Sendable () throws -> any PrivacyPolicyStoring)?
    private let scanner: PrivacyAppScanning
    private let iconProvider: AppIconProviding
    private var hasLoadedApps = false
    private var scannedAppsByBundleID: [String: [PrivacyAppInstance]] = [:]
    private var scanRequestID: UUID?
    private var scanWorkItem: DispatchWorkItem?
    private let captureAdmissionGate = PrivacyCaptureAdmissionGate()

    convenience init(
        scanner: PrivacyAppScanning = PrivacyAppScanner(),
        iconProvider: AppIconProviding = SystemAppIconProvider()
    ) {
        self.init(repository: nil, scanner: scanner, iconProvider: iconProvider) {
            try PrivacyPolicyRepository(database: AppDatabase.open())
        }
    }

    init(
        repository: (any PrivacyPolicyStoring)?,
        scanner: PrivacyAppScanning = PrivacyAppScanner(),
        iconProvider: AppIconProviding = SystemAppIconProvider(),
        openRepository: (@Sendable () throws -> any PrivacyPolicyStoring)? = nil
    ) {
        self.repository = repository
        self.scanner = scanner
        self.iconProvider = iconProvider
        self.openRepository = openRepository
        loadPolicySnapshot()
    }

    var visibleApps: [PrivacyAppInstance] {
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return apps.filter { app in
            if let policyFilter, app.policyStatus != policyFilter {
                return false
            }
            if let identityFilter, app.identityIssue != identityFilter {
                return false
            }
            guard !trimmed.isEmpty else {
                return true
            }
            if trimmed.contains(FileManager.default.homeDirectoryForCurrentUser.path.lowercased()) {
                return false
            }
            let fields = [
                app.displayName,
                app.bundleIdentifier ?? "",
                app.sourceDirectory.rawValue,
                app.pathSummary,
                app.policyStatus.rawValue,
                app.identityIssue.rawValue,
            ]
            return fields.contains { $0.lowercased().contains(trimmed) }
        }
        .sorted { lhs, rhs in
            if lhs.displayName == rhs.displayName {
                return lhs.pathSummary < rhs.pathSummary
            }
            return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }
    }

    var restrictedRuleCount: Int {
        policySnapshot.restrictedBundleIDs.count + policySnapshot.restrictedAppPathHashes.count
    }

    var canCaptureClipboard: Bool {
        capturePolicyAvailability == .ready && inFlightMutation == nil
    }

    var captureAdmissionToken: PrivacyCaptureAdmissionToken? {
        guard canCaptureClipboard else { return nil }
        return captureAdmissionGate.token(
            generation: privacyCaptureAuthorizationGeneration
        )
    }

    var mutationState: PrivacyPolicyMutationState {
        if inFlightMutation != nil { return .saving }
        if failedMutation != nil { return .failed }
        return .pending
    }

    func loadAppsIfNeeded() {
        guard !hasLoadedApps, !isScanningApps else {
            return
        }
        loadApps()
    }

    func loadApps() {
        scanWorkItem?.cancel()
        isScanningApps = true
        appScanFailed = false
        let requestID = UUID()
        scanRequestID = requestID
        let scanner = scanner
        let iconProvider = iconProvider
        let workItem = DispatchWorkItem { [weak self] in
            do {
                let scanned = try scanner.scan(roots: PrivacyAppScanner.defaultRoots(), maxDepth: 2)
                let resolved = scanned.map { app -> PrivacyAppInstance in
                    var app = app
                    app.iconState = iconProvider.iconState(for: app)
                    return app
                }
                DispatchQueue.main.async {
                    guard let self, self.scanRequestID == requestID else {
                        return
                    }
                    self.scannedAppsByBundleID = Dictionary(
                        grouping: resolved.filter { $0.bundleIdentifier?.isEmpty == false },
                        by: { PrivacySubjectResolver.canonicalIdentifier(type: .bundleID, identifier: $0.bundleIdentifier ?? "") }
                    )
                    self.apps = self.applySnapshot(to: resolved)
                    self.hasLoadedApps = true
                    self.isScanningApps = false
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self, self.scanRequestID == requestID else {
                        return
                    }
                    self.isScanningApps = false
                    self.appScanFailed = true
                }
            }
        }
        scanWorkItem = workItem
        DispatchQueue.global(qos: .userInitiated).async(execute: workItem)
    }

    func reloadSnapshot() {
        guard capturePolicyAvailability != .loading, inFlightMutation == nil else { return }
        loadPolicySnapshot()
    }

    private func loadPolicySnapshot(completing command: PolicyCommand? = nil) {
        advancePrivacyCaptureAuthorizationGeneration()
        capturePolicyAvailability = .loading
        let existingRepository = repository
        let openRepository = openRepository
        guard existingRepository != nil || openRepository != nil else {
            capturePolicyAvailability = .failed
            return
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let openedRepository = existingRepository ?? (try? openRepository?())
            let snapshot = try? openedRepository?.snapshot()
            DispatchQueue.main.async {
                guard let self else { return }
                guard self.inFlightMutation?.id == command?.id else { return }
                self.repository = openedRepository
                if let snapshot {
                    self.policySnapshot = snapshot
                    self.apps = self.applySnapshot(to: self.apps)
                }
                self.inFlightMutation = nil
                self.capturePolicyAvailability = snapshot == nil ? .failed : .ready
                self.advancePrivacyCaptureAuthorizationGeneration()
                self.openPrivacyCaptureAdmissionIfAuthorized()
            }
        }
    }

    func affectedApps(for app: PrivacyAppInstance) -> [PrivacyAppInstance] {
        guard let bundleID = app.bundleIdentifier, !bundleID.isEmpty else { return [app] }
        let canonicalID = PrivacySubjectResolver.canonicalIdentifier(type: .bundleID, identifier: bundleID)
        return scannedAppsByBundleID[canonicalID] ?? [app]
    }

    func canChoosePolicy(for app: PrivacyAppInstance) -> Bool {
        guard capturePolicyAvailability == .ready, pendingConfirmation == nil else { return false }
        guard let inFlight = inFlightMutation else { return true }
        return inFlight.subject.id != PrivacySubjectResolver.subject(from: app).id
            && affectedApps(for: app).count > 1
    }

    func setPolicy(for app: PrivacyAppInstance, policy: PrivacyPolicyStatus) {
        guard canChoosePolicy(for: app) else { return }
        let affectedApps = affectedApps(for: app)
        let command = PolicyCommand(
            subject: PrivacySubjectResolver.subject(from: app),
            policy: policy,
            appID: app.id,
            affectedApps: affectedApps
        )
        if affectedApps.count > 1 {
            pendingConfirmation = command
        } else {
            performMutation(command)
        }
    }

    func confirmPendingMutation(id: UUID) {
        guard canCaptureClipboard, let command = pendingConfirmation, command.id == id else { return }
        guard let app = apps.first(where: { $0.id == command.appID }),
              PrivacySubjectResolver.subject(from: app).id == command.subject.id else {
            pendingConfirmation = nil
            return
        }
        let currentApps = affectedApps(for: app)
        if Set(currentApps.map(\.id)) != Set(command.affectedApps.map(\.id)) {
            pendingConfirmation = PolicyCommand(
                subject: command.subject,
                policy: command.policy,
                appID: command.appID,
                affectedApps: currentApps
            )
            return
        }
        pendingConfirmation = nil
        performMutation(command)
    }

    func retryLastMutation(id: UUID) {
        guard canCaptureClipboard, pendingConfirmation == nil,
              let command = failedMutation, command.id == id else { return }
        performMutation(command)
    }

    func cancelPendingMutation(id: UUID) {
        guard pendingConfirmation?.id == id else { return }
        pendingConfirmation = nil
    }

    private func performMutation(_ command: PolicyCommand) {
        guard canCaptureClipboard, let repository else { return }
        inFlightMutation = command
        if failedMutation?.subject.id == command.subject.id {
            failedMutation = nil
        }
        advancePrivacyCaptureAuthorizationGeneration()
        DispatchQueue.global(qos: .userInitiated).async { [weak self, repository] in
            do {
                try repository.savePolicy(subject: command.subject, policy: command.policy)
                DispatchQueue.main.async {
                    guard let self, self.inFlightMutation?.id == command.id else { return }
                    self.loadPolicySnapshot(completing: command)
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self, self.inFlightMutation?.id == command.id else { return }
                    self.failedMutation = command
                    self.inFlightMutation = nil
                    self.advancePrivacyCaptureAuthorizationGeneration()
                    self.openPrivacyCaptureAdmissionIfAuthorized()
                }
            }
        }
    }

    private func applySnapshot(to apps: [PrivacyAppInstance]) -> [PrivacyAppInstance] {
        apps.map { app in
            var resolved = app
            let subject = PrivacySubjectResolver.subject(from: app)
            if policySnapshot.restrictedAppPathHashes.contains(app.pathHash) {
                resolved.policyStatus = .restricted
            } else if policySnapshot.allowedAppPathHashes.contains(app.pathHash) {
                resolved.policyStatus = .allowed
            } else if subject.type == .bundleID,
                      policySnapshot.restrictedBundleIDs.contains(subject.identifier) {
                resolved.policyStatus = .restricted
            } else if subject.type == .bundleID,
                      policySnapshot.allowedBundleIDs.contains(subject.identifier) {
                resolved.policyStatus = .allowed
            } else {
                resolved.policyStatus = .defaultPolicy
            }
            return resolved
        }
    }

    private func advancePrivacyCaptureAuthorizationGeneration() {
        privacyCaptureAuthorizationGeneration &+= 1
        captureAdmissionGate.invalidate(
            generation: privacyCaptureAuthorizationGeneration
        )
    }

    private func openPrivacyCaptureAdmissionIfAuthorized() {
        guard canCaptureClipboard else { return }
        captureAdmissionGate.open(
            generation: privacyCaptureAuthorizationGeneration
        )
    }

}
