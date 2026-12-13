import BlocksCore
import Foundation

struct DeviceAppearance: Codable, Equatable {
    var icon: String
    var colorHex: String
    var emoji: String? = nil
    var hardware: HardwareChoice? = nil

    static func isValidCustomGlyph(_ glyph: String) -> Bool {
        guard !glyph.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
            return false
        }
        let trimmed = glyph.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        guard trimmed.count == 1 else { return false }
        return trimmed.unicodeScalars.contains { scalar in
            guard !scalar.properties.isDefaultIgnorableCodePoint, scalar != "\u{2800}" else { return false }
            switch scalar.properties.generalCategory {
            case .format, .unassigned, .nonspacingMark, .spacingMark, .enclosingMark:
                return false
            default:
                return true
            }
        }
    }
}

struct DeviceProfile: Codable, Equatable, Identifiable {
    let id: UUID
    var nickname: String?
    let createdAt: Date
    var fallbackName: String? = nil
    var appearance: DeviceAppearance? = nil
    var linkOptions: [String: LinkOptions]? = nil
    var suggestedMethods: [String]? = nil
    var ignoredSuggestions: [String]? = nil
    var configuredLinks: [ConfiguredLink]? = nil
    var controlPeer: String? = nil
    var controlAutoLinkDisabled: Bool? = nil
    var controlHistory: [ControlHistoryItem]? = nil
    var handoffSupported: Bool? = nil
}

struct DeviceServiceEntry: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    var deviceID: UUID
    var observation: DeviceObservation
    let addedSource: String?
    var sshLogin: DeviceSSHLoginRecord?
    var accounts: [SSHAccount]? = nil
    var airPlay: AirPlayRecord?
    fileprivate var sshLoginInvalidated: Bool?
    fileprivate(set) var sshAuthenticationFailedAt: Date?

    init(
        id: UUID, deviceID: UUID, observation: DeviceObservation, addedSource: String? = nil,
        sshLogin: DeviceSSHLoginRecord? = nil
    ) {
        self.id = id
        self.deviceID = deviceID
        self.observation = observation
        self.addedSource = addedSource
        self.sshLogin = sshLogin
    }

    var validSSHLogin: DeviceSSHLoginRecord? {
        sshLoginInvalidated == true ? nil : sshLogin
    }

    fileprivate mutating func remember(_ login: DeviceSSHLoginRecord) {
        var list = accounts ?? []
        if let prior = sshLogin, !list.contains(where: { $0.matches(prior) }) {
            list.append(.init(login: prior, invalid: validSSHLogin == nil))
        }
        if let index = list.firstIndex(where: { $0.matches(login) }) {
            list[index].login = login
            list[index].invalid = false
        } else { list.append(.init(login: login)) }
        accounts = list
    }

    fileprivate mutating func invalidateSSHLogin() {
        if let accounts { self.accounts = accounts.map { var item = $0; item.invalid = true; return item } }
        sshAuthenticationFailedAt = nil
        if sshLogin != nil { sshLoginInvalidated = true }
    }
}

enum DeviceOwnershipDestination: Hashable {
    case existing(UUID)
    case newProfile(nickname: String?)
}

enum DeviceEmptyProfilePolicy: String, Codable, Hashable {
    case archive
    case keep
}

struct DeviceLifecycleEvent: Codable, Equatable {
    enum Kind: String, Codable {
        case created, associated, configured, moved, archived, deleted
    }

    let kind: Kind
    let transactionID: UUID
    let recordedAt: Date
    let sourceProfileID: UUID?
    let targetProfileID: UUID?
    let entryIDs: [UUID]
    let emptyPolicy: DeviceEmptyProfilePolicy?

    init(
        _ kind: Kind, transactionID: UUID = UUID(), recordedAt: Date = Date(),
        sourceProfileID: UUID? = nil, targetProfileID: UUID? = nil,
        entryIDs: [UUID] = [], emptyPolicy: DeviceEmptyProfilePolicy? = nil
    ) {
        self.kind = kind
        self.transactionID = transactionID
        self.recordedAt = recordedAt
        self.sourceProfileID = sourceProfileID
        self.targetProfileID = targetProfileID
        self.entryIDs = entryIDs
        self.emptyPolicy = emptyPolicy
    }
}

enum DeviceMatchReason: Equatable {
    case conflictingEvidence
    case insufficientEvidence
}

enum DeviceDiscoveryMatch: Equatable {
    case matched(entryID: UUID)
    case nearby(DeviceObservation)
    case needsConfirmation(
        observation: DeviceObservation,
        candidateEntryIDs: [UUID],
        reason: DeviceMatchReason
    )
}

enum DeviceDirectoryError: LocalizedError {
    case invalidDirectory
    case storageChanged
    case deviceNotFound
    case entryNotFound
    case staleConfirmation
    case staleOwnership
    case noConnectionsSelected
    case entryAlreadySaved
    case sshFingerprintRequired
    case conflictingIdentityEvidence
    case sameOwnershipDestination
    case emptyProfilePolicyRequired
    case newProfileNameRequired
    case retainedProfileNameRequired
    case invalidAppearanceIcon
    case invalidAppearanceColor
    case invalidAppearanceEmoji

    var errorDescription: String? {
        switch self {
        case .invalidDirectory: L10n.string("devices.directory.invalidDirectory")
        case .storageChanged: L10n.string("devices.directory.storageChanged")
        case .deviceNotFound: L10n.string("devices.directory.deviceNotFound")
        case .entryNotFound: L10n.string("devices.directory.entryNotFound")
        case .staleConfirmation: L10n.string("devices.directory.staleConfirmation")
        case .staleOwnership: L10n.string("devices.directory.staleOwnership")
        case .noConnectionsSelected: L10n.string("devices.directory.noConnectionsSelected")
        case .entryAlreadySaved: L10n.string("devices.directory.entryAlreadySaved")
        case .sshFingerprintRequired: L10n.string("devices.directory.sshFingerprintRequired")
        case .conflictingIdentityEvidence: L10n.string("devices.directory.conflictingIdentityEvidence")
        case .sameOwnershipDestination: L10n.string("devices.directory.sameOwnershipDestination")
        case .emptyProfilePolicyRequired: L10n.string("devices.directory.emptyProfilePolicyRequired")
        case .newProfileNameRequired: L10n.string("devices.directory.newProfileNameRequired")
        case .retainedProfileNameRequired: L10n.string("devices.directory.retainedProfileNameRequired")
        case .invalidAppearanceIcon: L10n.string("devices.directory.invalidAppearanceIcon")
        case .invalidAppearanceColor: L10n.string("devices.directory.invalidAppearanceColor")
        case .invalidAppearanceEmoji: L10n.string("devices.directory.invalidAppearanceEmoji")
        }
    }
}

struct DeviceDirectory {
    private typealias Repository = DeviceDirectoryRepository

    private struct SSHReview: Codable, Equatable {
        let observation: DeviceObservation
        let candidateEntryIDs: [UUID]

        var match: DeviceDiscoveryMatch {
            .needsConfirmation(
                observation: observation, candidateEntryIDs: candidateEntryIDs, reason: .conflictingEvidence
            )
        }
    }

    private struct Snapshot: Codable, Equatable {
        let version: Int
        var profiles: [DeviceProfile]
        var entries: [DeviceServiceEntry]
        var sshReviews: [SSHReview]?
        var lifecycleEvents: [DeviceLifecycleEvent]?

        static let empty = Self(version: 1, profiles: [], entries: [])

        var isValid: Bool {
            let profileIDs = Set(profiles.map(\.id))
            let entryIDs = Set(entries.map(\.id))
            return version == Self.empty.version
                && profileIDs.count == profiles.count
                && entryIDs.count == entries.count
                && entries.allSatisfy { profileIDs.contains($0.deviceID) }
                && (sshReviews ?? []).allSatisfy { review in
                    !review.candidateEntryIDs.isEmpty && entryIDs.isSuperset(of: review.candidateEntryIDs)
                }
        }

        mutating func record(_ event: DeviceLifecycleEvent) {
            if lifecycleEvents == nil { lifecycleEvents = [] }
            lifecycleEvents?.append(event)
        }

        func records(
            replaceDirectory: Bool = true, replaceReviews: Bool = true, after eventCount: Int = 0
        ) throws -> Repository.Records {
            let encoder = JSONEncoder()
            return try Repository.Records(
                profiles: replaceDirectory ? profiles.map {
                    try .init(id: $0.id, payload: encoder.encode($0))
                } : [],
                entries: replaceDirectory ? entries.map {
                    try .init(id: $0.id, profileID: $0.deviceID, payload: encoder.encode($0))
                } : [],
                sshReviews: replaceReviews ? (sshReviews ?? []).map { try encoder.encode($0) } : [],
                lifecycleEvents: (lifecycleEvents ?? []).dropFirst(eventCount).map { try encoder.encode($0) }
            )
        }

        static func fromRecords(_ records: Repository.Records) throws -> Self {
            let decoder = JSONDecoder()
            var snapshot = Self.empty
            do {
                snapshot.profiles = try records.profiles.map { record in
                    let profile = try decoder.decode(DeviceProfile.self, from: record.payload)
                    guard profile.id == record.id else { throw DeviceDirectoryError.invalidDirectory }
                    return profile
                }
                snapshot.entries = try records.entries.map { record in
                    let entry = try decoder.decode(DeviceServiceEntry.self, from: record.payload)
                    guard entry.id == record.id, entry.deviceID == record.profileID else {
                        throw DeviceDirectoryError.invalidDirectory
                    }
                    return entry
                }
                if !records.sshReviews.isEmpty {
                    snapshot.sshReviews = try records.sshReviews.map { try decoder.decode(SSHReview.self, from: $0) }
                }
                if !records.lifecycleEvents.isEmpty {
                    snapshot.lifecycleEvents = try records.lifecycleEvents.map { try decoder.decode(DeviceLifecycleEvent.self, from: $0) }
                }
            } catch {
                throw DeviceDirectoryError.invalidDirectory
            }
            guard snapshot.isValid else { throw DeviceDirectoryError.invalidDirectory }
            return snapshot
        }
    }

    private struct Identity: Hashable {
        let kind: String
        let source: String?
        let value: String

        func conflicts(with other: Self) -> Bool {
            kind == other.kind && source == other.source && value != other.value
        }
    }

    private let repository: Repository
    private var revision: Int
    private var snapshot: Snapshot

    var profiles: [DeviceProfile] { snapshot.profiles }
    var entries: [DeviceServiceEntry] { snapshot.entries }
    var lifecycleEvents: [DeviceLifecycleEvent] { snapshot.lifecycleEvents ?? [] }
    var pendingSSHReviews: [DeviceObservation] { (snapshot.sshReviews ?? []).map(\.observation) }
    var pendingSSHReviewMatches: [DeviceDiscoveryMatch] { (snapshot.sshReviews ?? []).map(\.match) }

    init(fileURL: URL? = nil) throws {
        let environment = fileURL.map { StorageEnvironment(rootDirectory: $0.deletingLastPathComponent()) }
        try self.init(database: AppDatabase.open(environment: environment), legacyFileURL: fileURL)
    }

    init(database: AppDatabase, legacyFileURL: URL? = nil) throws {
        let legacyFileURL = legacyFileURL ?? database.environment.rootDirectory
            .appendingPathComponent("Devices", isDirectory: true)
            .appendingPathComponent("Directory.json", isDirectory: false)
        let repository = Repository(database: database)
        do {
            let loaded = try repository.loadOrImport { try Self.readLegacyDirectory(at: legacyFileURL).records() }
            snapshot = try Snapshot.fromRecords(loaded.records)
            revision = loaded.revision
            self.repository = repository
            var migrated = snapshot
            for index in migrated.profiles.indices { migrated.profiles[index].migrateLinks() }
            try commit(migrated)
        } catch DeviceDirectoryRepositoryError.invalidRecord {
            throw DeviceDirectoryError.invalidDirectory
        }
    }

    private static func readLegacyDirectory(at fileURL: URL) throws -> Snapshot {
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch CocoaError.fileReadNoSuchFile {
            return .empty
        }
        guard let decoded = try? JSONDecoder().decode(Snapshot.self, from: data), decoded.isValid else {
            throw DeviceDirectoryError.invalidDirectory
        }
        return decoded
    }

    func match(_ observation: DeviceObservation) -> DeviceDiscoveryMatch {
        Self.match(observation, in: snapshot)
    }

    private static func match(_ observation: DeviceObservation, in snapshot: Snapshot) -> DeviceDiscoveryMatch {
        let identity = Self.identities(in: observation)
        let sameProtocol = snapshot.entries.filter { $0.observation.kind == observation.kind }
        let identityMatches = sameProtocol.filter {
            !Self.identities(in: $0.observation).isDisjoint(with: identity)
        }
        let reviewedIDs: Set<UUID>
        if observation.kind == .ssh, identityMatches.isEmpty {
            reviewedIDs = Set((snapshot.sshReviews ?? [])
                .filter { Self.sameLocator($0.observation, observation) }
                .flatMap(\.candidateEntryIDs))
        } else {
            reviewedIDs = []
        }
        let locatorMatches = sameProtocol.filter {
            reviewedIDs.contains($0.id)
                || Self.isConfirmationCandidate($0.observation, for: observation, identity: identity)
        }
        let candidateIDs = Set((identityMatches + locatorMatches).map(\.id))
        let candidates = sameProtocol.map(\.id).filter(candidateIDs.contains)

        if Self.conflicts(identity, with: identity) || identityMatches.count > 1 {
            return .needsConfirmation(
                observation: observation, candidateEntryIDs: candidates, reason: .conflictingEvidence
            )
        }

        if let entry = identityMatches.first {
            if candidates.count == 1, !Self.conflicts(identity, with: Self.identities(in: entry.observation)) {
                return .matched(entryID: entry.id)
            }
            return .needsConfirmation(
                observation: observation, candidateEntryIDs: candidates, reason: .conflictingEvidence
            )
        }

        guard !locatorMatches.isEmpty else { return .nearby(observation) }
        let conflicting = !identity.isEmpty && locatorMatches.contains {
            !Self.identities(in: $0.observation).isEmpty
        }
        return .needsConfirmation(
            observation: observation,
            candidateEntryIDs: candidates,
            reason: conflicting ? .conflictingEvidence : .insufficientEvidence
        )
    }

    mutating func ingest(_ observations: [DeviceObservation]) throws -> [DeviceDiscoveryMatch] {
        let observations = Self.coalesced(observations)
        let matches = observations.map(match)
        var indicesByEntry: [UUID: [Int]] = [:]
        var conflictingEntries: Set<UUID> = []
        for (index, result) in matches.enumerated() {
            switch result {
            case .matched(let entryID):
                indicesByEntry[entryID, default: []].append(index)
            case .needsConfirmation(_, let candidateIDs, .conflictingEvidence):
                conflictingEntries.formUnion(candidateIDs)
            case .nearby, .needsConfirmation:
                break
            }
        }

        var updated = snapshot
        var results = matches
        for (entryID, indices) in indicesByEntry {
            let observationsForEntry = indices.map { observations[$0] }
            let observationsAgree = observationsForEntry.allSatisfy { first in
                observationsForEntry.allSatisfy { second in
                    Self.sameLocator(first, second) && Self.locationsAgree(first, second)
                        && !Self.conflicts(Self.identities(in: first), with: Self.identities(in: second))
                }
            }
            if conflictingEntries.contains(entryID) || (indices.count > 1 && !observationsAgree) {
                for index in indices {
                    results[index] = .needsConfirmation(
                        observation: observations[index],
                        candidateEntryIDs: [entryID],
                        reason: .conflictingEvidence
                    )
                }
            } else if let entryIndex = updated.entries.firstIndex(where: { $0.id == entryID }) {
                for observation in observationsForEntry.sorted(by: { $0.observedAt < $1.observedAt }) {
                    let previous = updated.entries[entryIndex].observation
                    guard observation.observedAt >= previous.observedAt else { continue }
                    let next = Self.refresh(previous, with: observation)
                    Self.updateObservation(next, in: &updated.entries[entryIndex])
                }
            }
        }
        Self.updateSSHReviews(in: &updated, observations: observations, matches: results)
        try commit(updated)
        return results
    }

    /// A directed check applies only to the entry at the address that was queried.
    mutating func recordSSHIdentityCheck(_ observation: DeviceObservation, for entryID: UUID) throws -> Bool {
        guard let index = entries.firstIndex(where: { $0.id == entryID }) else { return false }
        let saved = entries[index].observation
        let observedKeys = Self.identities(in: observation)
        guard saved.kind == .ssh, observation.kind == .ssh, Self.sameEndpoint(saved, observation),
              observation.observedAt >= saved.observedAt, !observedKeys.isEmpty,
              !Self.conflicts(observedKeys, with: observedKeys) else { return false }

        let baseline = Self.identities(in: saved)
        var updated = snapshot
        if baseline.isEmpty {
            // Older entries can have a saved address but no recorded host key.
            Self.updateObservation(Self.refresh(saved, with: observation), in: &updated.entries[index])
        } else {
            let reviews = updated.sshReviews ?? []
            let applies: (SSHReview) -> Bool = { review in
                review.candidateEntryIDs.contains(entryID) && Self.sameEndpoint(saved, review.observation)
            }
            let hasChanged = Self.conflicts(baseline, with: observedKeys)
            guard !reviews.contains(where: { applies($0) && $0.observation.observedAt > observation.observedAt }) else {
                return false
            }
            if hasChanged, reviews.contains(where: {
                applies($0) && Self.identities(in: $0.observation) == observedKeys
            }) {
                return false
            }

            var remaining = reviews.compactMap { review -> SSHReview? in
                guard applies(review) else { return review }
                let disputed = Self.identities(in: review.observation)
                let disputedBaseline = baseline.filter { key in disputed.contains(where: key.conflicts(with:)) }
                let keysToRestore = disputedBaseline.isEmpty ? baseline : disputedBaseline
                guard hasChanged || keysToRestore.isSubset(of: observedKeys) else { return review }
                let otherCandidates = review.candidateEntryIDs.filter { $0 != entryID }
                return otherCandidates.isEmpty ? nil : SSHReview(
                    observation: review.observation, candidateEntryIDs: otherCandidates
                )
            }
            if hasChanged {
                remaining.append(SSHReview(observation: observation, candidateEntryIDs: [entryID]))
                updated.entries[index].invalidateSSHLogin()
            }
            updated.sshReviews = remaining.isEmpty ? nil : remaining
        }
        guard updated != snapshot else { return false }
        try commit(updated)
        return true
    }

    @discardableResult
    mutating func save(
        _ observation: DeviceObservation, nickname: String?, sshLogin: DeviceSSHLoginRecord? = nil
    ) throws -> UUID {
        try saveEntry(observation, nickname: nickname, sshLogin: sshLogin).id
    }

    mutating func saveEntry(
        _ observation: DeviceObservation, nickname: String?, sshLogin: DeviceSSHLoginRecord? = nil
    ) throws -> DeviceServiceEntry {
        try addEntries(
            [observation], to: nil, nickname: nickname, requiringUnclaimed: false, sshLogin: sshLogin
        ).entries[0]
    }

    @discardableResult
    mutating func associate(
        _ observation: DeviceObservation, with deviceID: UUID, sshLogin: DeviceSSHLoginRecord? = nil
    ) throws -> UUID {
        try addEntries(
            [observation], to: deviceID, nickname: nil, requiringUnclaimed: false, sshLogin: sshLogin
        ).entries[0].id
    }

    mutating func saveConnections(
        _ observations: [DeviceObservation], to deviceID: UUID?, nickname: String?, sshLogin: DeviceSSHLoginRecord? = nil
    ) throws -> (deviceID: UUID, entries: [DeviceServiceEntry]) {
        try addEntries(observations, to: deviceID, nickname: nickname, requiringUnclaimed: true, sshLogin: sshLogin)
    }

    private mutating func addEntries(
        _ observations: [DeviceObservation], to deviceID: UUID?, nickname: String?, requiringUnclaimed: Bool,
        sshLogin: DeviceSSHLoginRecord?
    ) throws -> (deviceID: UUID, entries: [DeviceServiceEntry]) {
        guard let first = observations.first else { throw DeviceDirectoryError.noConnectionsSelected }
        if let sshLogin {
            let ssh = observations.filter { $0.kind == .ssh }
            guard ssh.count == 1 else { throw DeviceDirectoryError.staleConfirmation }
            try Self.validateSSHLogin(sshLogin, for: ssh[0])
        }
        let profile: DeviceProfile
        if let deviceID {
            guard let existing = profiles.first(where: { $0.id == deviceID }) else {
                throw DeviceDirectoryError.deviceNotFound
            }
            profile = existing
        } else {
            profile = Self.newProfile(for: first, nickname: nickname)
        }

        var updated = snapshot
        if deviceID == nil { updated.profiles.append(profile) }
        var added: [DeviceServiceEntry] = []
        for observation in observations {
            try Self.validateNewEntry(observation, in: updated, requiringUnclaimed: requiringUnclaimed)
            let entry = DeviceServiceEntry(
                id: UUID(), deviceID: profile.id, observation: observation, addedSource: observation.source,
                sshLogin: observation.kind == .ssh ? sshLogin : nil
            )
            updated.entries.append(entry)
            added.append(entry)
        }
        updated.record(.init(
            deviceID == nil ? .created : .associated, recordedAt: deviceID == nil ? profile.createdAt : Date(),
            targetProfileID: profile.id, entryIDs: added.map(\.id)
        ))
        try commit(updated)
        return (profile.id, added)
    }

    @discardableResult
    mutating func move(
        entryID: UUID, from sourceDeviceID: UUID, to destination: DeviceOwnershipDestination,
        emptyPolicy: DeviceEmptyProfilePolicy? = nil
    ) throws -> UUID {
        guard let index = entries.firstIndex(where: { $0.id == entryID }) else {
            throw DeviceDirectoryError.entryNotFound
        }
        let entry = entries[index]
        guard entry.deviceID == sourceDeviceID,
              let sourceIndex = profiles.firstIndex(where: { $0.id == sourceDeviceID }) else {
            throw DeviceDirectoryError.staleOwnership
        }

        let targetID: UUID
        let newProfile: DeviceProfile?
        switch destination {
        case .existing(let deviceID):
            guard profiles.contains(where: { $0.id == deviceID }) else {
                throw DeviceDirectoryError.deviceNotFound
            }
            guard deviceID != sourceDeviceID else { throw DeviceDirectoryError.sameOwnershipDestination }
            targetID = deviceID
            newProfile = nil
        case .newProfile(let nickname):
            guard let nickname = Self.nonempty(nickname) else { throw DeviceDirectoryError.newProfileNameRequired }
            let profile = Self.newProfile(for: entry.observation, nickname: nickname)
            targetID = profile.id
            newProfile = profile
        }

        let isLastEntry = !profiles[sourceIndex].ownsOtherLinks && !entries.contains { $0.deviceID == sourceDeviceID && $0.id != entryID }
        if isLastEntry && emptyPolicy == nil { throw DeviceDirectoryError.emptyProfilePolicyRequired }
        let appliedPolicy = isLastEntry ? emptyPolicy : nil
        var updated = snapshot
        if appliedPolicy == .keep {
            let source = profiles[sourceIndex]
            let fallbackName = Self.observedName(entry.observation) ?? Self.nonempty(source.fallbackName)
            guard fallbackName != nil || Self.nonempty(source.nickname) != nil else {
                throw DeviceDirectoryError.retainedProfileNameRequired
            }
            updated.profiles[sourceIndex].fallbackName = fallbackName
        }

        let transactionID = UUID()
        let recordedAt = newProfile?.createdAt ?? Date()
        if let newProfile {
            updated.profiles.append(newProfile)
            updated.record(.init(.created, transactionID: transactionID, recordedAt: recordedAt,
                                 targetProfileID: targetID, entryIDs: [entryID]))
        }
        updated.entries[index].deviceID = targetID
        updated.entries[index].airPlay = nil
        updated.entries[index].invalidateSSHLogin()
        updated.record(.init(.moved, transactionID: transactionID, recordedAt: recordedAt,
                             sourceProfileID: sourceDeviceID, targetProfileID: targetID,
                             entryIDs: [entryID], emptyPolicy: appliedPolicy))
        if appliedPolicy == .archive {
            updated.profiles.remove(at: sourceIndex)
            updated.record(.init(.archived, transactionID: transactionID, recordedAt: recordedAt,
                                 sourceProfileID: sourceDeviceID, targetProfileID: targetID,
                                 entryIDs: [entryID], emptyPolicy: .archive))
        }
        try commit(updated)
        return targetID
    }

    mutating func deleteProfile(_ deviceID: UUID) throws {
        guard let index = profiles.firstIndex(where: { $0.id == deviceID }) else {
            throw DeviceDirectoryError.deviceNotFound
        }
        var updated = snapshot
        updated.profiles.remove(at: index)
        let removedEntryIDs = entries.filter { $0.deviceID == deviceID }.map(\.id)
        updated.entries.removeAll { $0.deviceID == deviceID }
        let survivingIDs = Set(updated.entries.map(\.id))
        let remaining = (updated.sshReviews ?? []).compactMap { review -> SSHReview? in
            let candidates = review.candidateEntryIDs.filter(survivingIDs.contains)
            guard !candidates.isEmpty else { return nil }
            return SSHReview(observation: review.observation, candidateEntryIDs: candidates)
        }
        updated.sshReviews = remaining.isEmpty ? nil : remaining
        updated.record(.init(.deleted, sourceProfileID: deviceID, entryIDs: removedEntryIDs))
        try commit(updated)
    }

    @discardableResult
    mutating func confirm(
        _ observation: DeviceObservation, replacing entryID: UUID, sshLogin: DeviceSSHLoginRecord? = nil
    ) throws -> UUID {
        guard let index = entries.firstIndex(where: { $0.id == entryID }) else {
            throw DeviceDirectoryError.entryNotFound
        }
        try Self.validateIdentity(observation)
        let previous = entries[index].observation
        guard observation.observedAt >= previous.observedAt else {
            throw DeviceDirectoryError.staleConfirmation
        }
        var updated = snapshot
        let confirmed: DeviceObservation
        switch match(observation) {
        case .matched(let matchedID) where matchedID == entryID:
            confirmed = Self.refresh(previous, with: observation)
        case .needsConfirmation(_, let candidates, .insufficientEvidence) where candidates.contains(entryID):
            confirmed = Self.refresh(previous, with: observation)
        case .needsConfirmation(_, let candidates, .conflictingEvidence) where candidates.contains(entryID):
            confirmed = Self.preservingBonjourDetails(previous, in: observation)
        default:
            throw DeviceDirectoryError.staleConfirmation
        }
        Self.updateObservation(confirmed, in: &updated.entries[index])
        if let sshLogin {
            try Self.validateSSHLogin(sshLogin, for: observation)
            guard sshLogin.verifiedAt > (entries[index].sshLogin?.verifiedAt ?? .distantPast) else {
                throw DeviceDirectoryError.staleConfirmation
            }
            updated.entries[index].sshLogin = sshLogin
            updated.entries[index].sshLoginInvalidated = nil
            updated.entries[index].sshAuthenticationFailedAt = nil
        }
        Self.clearSSHReviews(in: &updated, for: observation, candidateEntryIDs: [entryID])
        try commit(updated)
        return updated.entries[index].deviceID
    }

    mutating func rejectAccount(_ route: SSHRoute, for entry: DeviceServiceEntry) throws {
        guard let i = entries.firstIndex(of: entry), let index = entry.accounts?.firstIndex(where: { route.matches($0.login) }) else { return }
        var updated = snapshot
        updated.entries[i].accounts?[index].invalid = true
        try commit(updated)
    }

    mutating func recordSSHLogin(_ login: DeviceSSHLoginRecord, for entry: DeviceServiceEntry) throws {
        try Self.validateSSHLogin(login, for: entry.observation)
        try updateSSHLogin(for: entry, login: login)
    }

    mutating func invalidateSSHLogin(for entry: DeviceServiceEntry, rejectedAt: Date? = nil) throws {
        try updateSSHLogin(for: entry, login: nil, rejectedAt: rejectedAt)
    }

    private mutating func updateSSHLogin(
        for entry: DeviceServiceEntry, login: DeviceSSHLoginRecord?, rejectedAt: Date? = nil
    ) throws {
        guard let index = entries.firstIndex(where: { $0.id == entry.id }) else {
            throw DeviceDirectoryError.entryNotFound
        }
        let current = entries[index]
        guard entry.deviceID == current.deviceID, Self.sameSSHLoginTarget(entry.observation, current.observation),
              entry.accounts == current.accounts, entry.sshLogin == current.sshLogin, entry.sshLoginInvalidated == current.sshLoginInvalidated,
              entry.sshAuthenticationFailedAt == current.sshAuthenticationFailedAt else {
            throw DeviceDirectoryError.staleConfirmation
        }
        var updated = snapshot
        if let login {
            guard (snapshot.sshReviews ?? []).allSatisfy({ !$0.candidateEntryIDs.contains(entry.id) }),
                  login.verifiedAt > (current.sshLogin?.verifiedAt ?? .distantPast) else {
                throw DeviceDirectoryError.staleConfirmation
            }
            updated.entries[index].remember(login)
            updated.entries[index].sshLogin = login
            updated.entries[index].sshLoginInvalidated = nil
            updated.entries[index].sshAuthenticationFailedAt = nil
        } else {
            if let login = entry.sshLogin { updated.entries[index].remember(login) }
            let saved = updated.entries[index].accounts
            updated.entries[index].invalidateSSHLogin()
            if rejectedAt != nil {
                updated.entries[index].accounts = saved?.map { account in
                    var result = account
                    if account.login == entry.sshLogin { result.invalid = true }
                    return result
                }
            }
            updated.entries[index].sshAuthenticationFailedAt = rejectedAt
        }
        try commit(updated)
    }

    mutating func rename(_ deviceID: UUID, nickname: String?) throws {
        guard let index = profiles.firstIndex(where: { $0.id == deviceID }) else {
            throw DeviceDirectoryError.deviceNotFound
        }
        let nickname = Self.nonempty(nickname)
        guard profiles[index].nickname != nickname else { return }
        var updated = snapshot
        updated.profiles[index].nickname = nickname
        updated.record(.init(.configured, targetProfileID: deviceID))
        try commit(updated)
    }

    mutating func setAppearance(_ appearance: DeviceAppearance, for deviceID: UUID) throws {
        guard let index = profiles.firstIndex(where: { $0.id == deviceID }) else {
            throw DeviceDirectoryError.deviceNotFound
        }
        let normalized = try Self.normalizedAppearance(appearance)
        guard profiles[index].appearance != normalized else { return }
        var updated = snapshot
        updated.profiles[index].appearance = normalized
        updated.record(.init(.configured, targetProfileID: deviceID))
        try commit(updated)
    }

    mutating func setLinkOptions(_ options: LinkOptions?, method: LinkMethod, profileID: UUID) throws {
        guard let index = profiles.firstIndex(where: { $0.id == profileID }) else { throw DeviceDirectoryError.deviceNotFound }
        if let options, method.scheme != nil, LinkDestination.url(method: method, address: options.address) == nil {
            throw DeviceDirectoryError.invalidDirectory
        }
        var updated = snapshot
        if method.service == nil && method != .control {
            try updated.profiles[index].editLink(options, method: method, replacing: profiles[index].instances(method).first)
            return try commit(updated)
        }
        var all = profiles[index].linkOptions ?? [:]
        all[method.rawValue] = options
        updated.profiles[index].linkOptions = all.isEmpty ? nil : all
        try commit(updated)
    }

    mutating func addCustomDevice(name: String, methods: Set<String>) throws -> UUID {
        guard let name = Self.nonempty(name) else { throw DeviceDirectoryError.newProfileNameRequired }
        let profile = DeviceProfile(id: UUID(), nickname: name, createdAt: Date(), fallbackName: name,
                                    suggestedMethods: methods.sorted())
        var updated = snapshot
        updated.profiles.append(profile)
        updated.record(.init(.created, targetProfileID: profile.id))
        try commit(updated)
        return profile.id
    }

    mutating func toggleSuggestion(_ method: LinkMethod, for owner: UUID) throws {
        guard let i = profiles.firstIndex(where: { $0.id == owner }) else { throw DeviceDirectoryError.deviceNotFound }
        var updated = snapshot
        var hidden = Set(profiles[i].ignoredSuggestions ?? [])
        if !hidden.insert(method.id).inserted { hidden.remove(method.id) }
        updated.profiles[i].ignoredSuggestions = hidden.sorted()
        try commit(updated)
    }

    mutating func changeInstance(_ value: LinkOptions?, method: LinkMethod, owner: UUID, replacing original: ConfiguredLink?, provider: LinkContribution? = nil) throws {
        guard let index = profiles.firstIndex(where: { $0.id == owner }), method.service == nil, method != .control else {
            throw DeviceDirectoryError.staleConfirmation
        }
        var updated = snapshot
        try updated.profiles[index].editLink(value, method: method, replacing: original, provider: provider)
        try commit(updated)
    }

    mutating func recordControl(_ snapshot: ControlSnapshot) throws {
        var updated = self.snapshot
        for index in updated.profiles.indices {
            guard let peer = updated.profiles[index].controlPeer else { continue }
            updated.profiles[index].noteControl(snapshot.peers.contains(peer), at: snapshot.observedAt)
        }
        try commit(updated)
    }

    mutating func setContinuity(_ id: UUID, peer: String?, handoff: Bool?, explicitLinkChange: Bool = false) throws {
        guard let index = profiles.firstIndex(where: { $0.id == id }) else { throw DeviceDirectoryError.deviceNotFound }
        if let peer {
            guard !profiles.contains(where: { $0.id != id && $0.controlPeer == peer })
            else { throw DeviceDirectoryError.conflictingIdentityEvidence }
        }
        var updated = snapshot
        if let peer, profiles[index].controlPeer != peer {
            updated.profiles[index].noteControl(true, at: .now)
        }
        if explicitLinkChange { updated.profiles[index].controlAutoLinkDisabled = peer == nil ? true : nil }
        updated.profiles[index].controlPeer = peer
        updated.profiles[index].handoffSupported = handoff
        try commit(updated)
    }

    mutating func updateAirPlay(_ entry: DeviceServiceEntry, _ record: AirPlayRecord) throws {
        guard entry.observation.kind == .airplay, let index = entries.firstIndex(of: entry)
        else { throw DeviceDirectoryError.staleConfirmation }
        var updated = snapshot
        updated.entries[index].airPlay = record
        try commit(updated)
    }

    private mutating func commit(_ updated: Snapshot) throws {
        guard updated != snapshot else { return }
        let replaceDirectory = updated.profiles != snapshot.profiles || updated.entries != snapshot.entries
        let replaceReviews = updated.sshReviews != snapshot.sshReviews
        let records = try updated.records(
            replaceDirectory: replaceDirectory, replaceReviews: replaceReviews, after: lifecycleEvents.count
        )
        do {
            revision = try repository.commit(
                records, replaceDirectory: replaceDirectory, replaceReviews: replaceReviews, at: revision
            )
        } catch DeviceDirectoryRepositoryError.changedSinceLoad {
            throw DeviceDirectoryError.storageChanged
        }
        snapshot = updated
    }

    private static func newProfile(for observation: DeviceObservation, nickname: String?) -> DeviceProfile {
        DeviceProfile(
            id: UUID(),
            nickname: nonempty(nickname),
            createdAt: Date(),
            fallbackName: observedName(observation)
        )
    }

    private static func observedName(_ observation: DeviceObservation) -> String? {
        nonempty(observation.name) ?? nonempty(observation.host)
    }

    private static func normalizedAppearance(_ appearance: DeviceAppearance) throws -> DeviceAppearance {
        guard let icon = nonempty(appearance.icon) else { throw DeviceDirectoryError.invalidAppearanceIcon }
        guard let color = nonempty(appearance.colorHex)?.uppercased(),
              color.range(of: "^#([0-9A-F]{3}|[0-9A-F]{6})$", options: .regularExpression) != nil else {
            throw DeviceDirectoryError.invalidAppearanceColor
        }
        let colorHex = color.count == 4 ? "#" + color.dropFirst().map { String(repeating: $0, count: 2) }.joined() : color
        if let emoji = appearance.emoji, !DeviceAppearance.isValidCustomGlyph(emoji) {
            throw DeviceDirectoryError.invalidAppearanceEmoji
        }
        if let data = appearance.hardware?.png, data.count > HardwareImageImport.limit {
            throw DeviceDirectoryError.invalidAppearanceIcon
        }
        return DeviceAppearance(icon: icon, colorHex: colorHex, emoji: nonempty(appearance.emoji), hardware: appearance.hardware)
    }

    private static func validateNewEntry(
        _ observation: DeviceObservation, in snapshot: Snapshot, requiringUnclaimed: Bool
    ) throws {
        try Self.validateIdentity(observation)
        switch match(observation, in: snapshot) {
        case .matched(let entryID):
            if requiringUnclaimed || snapshot.entries.contains(where: {
                $0.id == entryID && sameLocator($0.observation, observation) && locationsAgree($0.observation, observation)
            }) {
                throw DeviceDirectoryError.entryAlreadySaved
            }
        case .needsConfirmation(_, _, let reason) where requiringUnclaimed:
            throw reason == .conflictingEvidence
                ? DeviceDirectoryError.conflictingIdentityEvidence : DeviceDirectoryError.staleConfirmation
        case .nearby, .needsConfirmation:
            break
        }
    }

    private static func validateIdentity(_ observation: DeviceObservation) throws {
        let identity = identities(in: observation)
        if observation.kind == .ssh, identity.isEmpty {
            throw DeviceDirectoryError.sshFingerprintRequired
        }
        if conflicts(identity, with: identity) {
            throw DeviceDirectoryError.conflictingIdentityEvidence
        }
    }

    private static func validateSSHLogin(_ login: DeviceSSHLoginRecord, for observation: DeviceObservation) throws {
        guard observation.kind == .ssh, let address = observation.host,
              (try? DeviceDiscovery.sshHost(address)) != nil,
              let port = observation.port, (1...65535).contains(port),
              login.verifiedAt >= observation.observedAt else {
            throw DeviceDirectoryError.staleConfirmation
        }
        try validateIdentity(observation)
    }

    static func matchesSSHIdentity(_ response: DeviceObservation, of entry: DeviceServiceEntry) -> Bool {
        let saved = entry.observation
        guard saved.kind == .ssh, response.kind == .ssh, sameEndpoint(saved, response) else { return false }
        let keys = identities(in: response)
        let expected = identities(in: saved)
        return !expected.isDisjoint(with: keys) && !conflicts(expected, with: keys) && !conflicts(keys, with: keys)
    }

    private static func sameSSHLoginTarget(_ first: DeviceObservation, _ second: DeviceObservation) -> Bool {
        first.kind == .ssh && second.kind == .ssh && first.host == second.host && first.port == second.port
            && identities(in: first) == identities(in: second)
    }

    private static func updateObservation(_ observation: DeviceObservation, in entry: inout DeviceServiceEntry) {
        if entry.sshLogin != nil || entry.sshAuthenticationFailedAt != nil, !sameSSHLoginTarget(entry.observation, observation) {
            entry.invalidateSSHLogin()
        }
        if entry.airPlay != nil && (entry.observation.name != observation.name ||
            Set(entry.observation.evidence) != Set(observation.evidence)) {
            entry.airPlay = nil
        }
        entry.observation = observation
    }

    private static func updateSSHReviews(
        in snapshot: inout Snapshot, observations: [DeviceObservation], matches: [DeviceDiscoveryMatch]
    ) {
        for (observation, match) in zip(observations, matches) where observation.kind == .ssh {
            guard !identities(in: observation).isEmpty else { continue }
            switch match {
            case .matched(let entryID):
                clearSSHReviews(in: &snapshot, for: observation, candidateEntryIDs: [entryID])
            case .needsConfirmation(_, let ids, .conflictingEvidence):
                let candidates = Set(snapshot.entries.filter {
                    ids.contains($0.id) && $0.observation.observedAt <= observation.observedAt
                }.map(\.id))
                guard !candidates.isEmpty else { continue }
                let reviews = snapshot.sshReviews ?? []
                guard !reviews.contains(where: {
                    reviewMatches($0, observation, candidateEntryIDs: candidates)
                        && $0.observation.observedAt > observation.observedAt
                }) else { continue }
                clearSSHReviews(in: &snapshot, for: observation, candidateEntryIDs: candidates)
                for index in snapshot.entries.indices where candidates.contains(snapshot.entries[index].id) {
                    snapshot.entries[index].invalidateSSHLogin()
                }
                snapshot.sshReviews = (snapshot.sshReviews ?? []) + [
                    SSHReview(observation: observation, candidateEntryIDs: ids.filter(candidates.contains))
                ]
            case .nearby, .needsConfirmation:
                break
            }
        }
    }

    private static func clearSSHReviews(
        in snapshot: inout Snapshot, for observation: DeviceObservation, candidateEntryIDs: Set<UUID>
    ) {
        guard observation.kind == .ssh, let reviews = snapshot.sshReviews else { return }
        let remaining = reviews.filter {
            !reviewMatches($0, observation, candidateEntryIDs: candidateEntryIDs)
                || $0.observation.observedAt > observation.observedAt
        }
        snapshot.sshReviews = remaining.isEmpty ? nil : remaining
    }

    private static func reviewMatches(
        _ review: SSHReview, _ observation: DeviceObservation, candidateEntryIDs: Set<UUID>
    ) -> Bool {
        !candidateEntryIDs.isDisjoint(with: review.candidateEntryIDs)
            && sameLocator(review.observation, observation)
    }

    private static func identities(in observation: DeviceObservation) -> Set<Identity> {
        Set(observation.evidence.compactMap { evidence in
            guard let value = nonempty(evidence.value) else { return nil }
            switch observation.kind {
            case .airplay:
                guard evidence.kind == "airplay.deviceid" else { return nil }
                return Identity(kind: evidence.kind, source: observation.source, value: value.lowercased())
            case .ssh:
                guard evidence.kind.hasPrefix("ssh."), evidence.kind.count > "ssh.".count,
                      value.hasPrefix("SHA256:"), value.count > "SHA256:".count else { return nil }
                return Identity(kind: evidence.kind, source: nil, value: value)
            }
        })
    }

    private static func conflicts(_ lhs: Set<Identity>, with rhs: Set<Identity>) -> Bool {
        lhs.contains { existing in rhs.contains(where: existing.conflicts(with:)) }
    }

    private static func isConfirmationCandidate(
        _ saved: DeviceObservation, for observation: DeviceObservation, identity: Set<Identity>
    ) -> Bool {
        if sameLocator(saved, observation) { return true }
        // A name can suggest a saved entry for review when the source supplied no locator.
        return identity.isEmpty && identities(in: saved).isEmpty
            && saved.host == nil && observation.host == nil
            && saved.discoveryInstance == nil && observation.discoveryInstance == nil
            && saved.source == observation.source && saved.name == observation.name
    }

    private static func sameLocator(_ first: DeviceObservation, _ second: DeviceObservation) -> Bool {
        guard first.kind == second.kind else { return false }
        if first.kind == .ssh {
            return sameEndpoint(first, second) || sameDiscoveryInstance(first, second)
        }
        guard first.source == second.source else { return false }
        if first.discoveryInstance != nil, second.discoveryInstance != nil {
            return sameDiscoveryInstance(first, second)
        }
        return first.name == second.name && sameEndpoint(first, second)
    }

    private static func sameDiscoveryInstance(_ first: DeviceObservation, _ second: DeviceObservation) -> Bool {
        guard first.source == second.source, let instance = first.discoveryInstance else { return false }
        return instance == second.discoveryInstance
    }

    private static func sameEndpoint(_ first: DeviceObservation, _ second: DeviceObservation) -> Bool {
        guard let host = normalizedHost(first.host), let port = first.port else { return false }
        return host == normalizedHost(second.host) && port == second.port
    }

    private static func locationsAgree(_ first: DeviceObservation, _ second: DeviceObservation) -> Bool {
        if let firstHost = normalizedHost(first.host), let secondHost = normalizedHost(second.host),
           firstHost != secondHost { return false }
        if let firstPort = first.port, let secondPort = second.port, firstPort != secondPort { return false }
        return true
    }

    static func coalesced(_ observations: [DeviceObservation]) -> [DeviceObservation] {
        var result: [DeviceObservation] = []
        for observation in observations {
            if let index = result.firstIndex(where: { isRepeat($0, observation) }) {
                let previous = result[index]
                if previous.observedAt <= observation.observedAt {
                    result[index] = refresh(previous, with: observation)
                } else {
                    result[index] = refresh(observation, with: previous)
                }
            } else {
                result.append(observation)
            }
        }
        return result
    }

    private static func isRepeat(_ first: DeviceObservation, _ second: DeviceObservation) -> Bool {
        guard first.kind == second.kind, first.source == second.source,
              locationsAgree(first, second) else { return false }
        let firstIdentity = identities(in: first)
        let secondIdentity = identities(in: second)
        let sharesIdentity = !firstIdentity.isDisjoint(with: secondIdentity)
            && !conflicts(firstIdentity, with: secondIdentity)
        let sameNamedEndpoint = first.name == second.name && sameEndpoint(first, second)
        if first.discoveryInstance != nil, second.discoveryInstance != nil {
            // A receiver can publish the same service on several network interfaces.
            guard sameDiscoveryInstance(first, second) || (sharesIdentity && sameNamedEndpoint) else {
                return false
            }
        } else {
            guard sameNamedEndpoint else { return false }
        }
        return firstIdentity.isEmpty || secondIdentity.isEmpty || sharesIdentity
    }

    private static func refresh(_ previous: DeviceObservation, with latest: DeviceObservation) -> DeviceObservation {
        let latest = preservingBonjourDetails(previous, in: latest)
        let knownKinds = Set(identities(in: previous).map(\.kind))
        let updatedKinds = Set(identities(in: latest).map(\.kind))
        let preservedKinds = knownKinds.subtracting(updatedKinds)
        let evidence = latest.evidence.filter { !preservedKinds.contains($0.kind) }
            + previous.evidence.filter { preservedKinds.contains($0.kind) }
        return DeviceObservation(
            kind: latest.kind,
            name: latest.name,
            host: latest.host ?? previous.host,
            port: latest.port ?? previous.port,
            model: latest.model ?? previous.model,
            evidence: evidence,
            source: latest.source,
            observedAt: latest.observedAt,
            discoveryInstance: latest.discoveryInstance ?? (latest.source == previous.source ? previous.discoveryInstance : nil)
        )
    }

    private static func preservingBonjourDetails(
        _ previous: DeviceObservation, in latest: DeviceObservation
    ) -> DeviceObservation {
        guard latest.kind == .ssh, latest.source == "manual", previous.source.hasPrefix("bonjour:") else {
            return latest
        }
        return DeviceObservation(
            kind: latest.kind,
            name: previous.name,
            host: latest.host,
            port: latest.port,
            model: previous.model,
            evidence: latest.evidence,
            source: previous.source,
            observedAt: latest.observedAt,
            discoveryInstance: previous.discoveryInstance
        )
    }

    private static func normalizedHost(_ host: String?) -> String? {
        nonempty(host)?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
    }

    private static func nonempty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }
}
