import Combine
import BlocksCore
import Foundation
import Network
import AppKit

enum DeviceScanState: Equatable { case idle, scanning, complete, partial }

enum DeviceReachabilityScope: Equatable {
    case directory
    case profile(UUID)
}

enum DeviceActivityKind: Equatable {
    case noAddresses, unchecked, checking, seen, sshVerified, notSeen, inconclusive, sshFailed, needsReview

    fileprivate var priority: Int {
        switch self {
        case .noAddresses, .unchecked: 0
        case .notSeen: 1
        case .inconclusive: 2
        case .sshFailed: 3
        case .seen, .sshVerified: 4
        case .checking: 5
        case .needsReview: 6
        }
    }
}

struct DeviceActivity: Equatable {
    let kind: DeviceActivityKind
    let at: Date?

    init(_ kind: DeviceActivityKind, at: Date? = nil) {
        self.kind = kind
        self.at = at
    }

    fileprivate func hasLowerPriority(than other: Self) -> Bool {
        if kind.priority != other.kind.priority { return kind.priority < other.kind.priority }
        let time = at ?? .distantPast
        let otherTime = other.at ?? .distantPast
        if time != otherTime { return time < otherTime }
        return kind == .seen && other.kind == .sshVerified
    }
}

extension DeviceServiceEntry {
    var isBonjourDiscoverable: Bool {
        observation.source.hasPrefix("bonjour:") || addedSource?.hasPrefix("bonjour:") == true
    }
}

struct DeviceCandidate: Identifiable {
    // Two advertisements can share a locator and still disagree about identity.
    let id: String
    let observation: DeviceObservation
    let candidateEntryIDs: [UUID]
    let needsConfirmation: Bool
    let conflictingEvidence: Bool
    let matchedEntryID: UUID?
    let isHistoricalReview: Bool
    fileprivate let activity: DeviceActivity?

    init(_ observation: DeviceObservation, match: DeviceDiscoveryMatch, id: String = UUID().uuidString,
         isHistoricalReview: Bool = false, activity: DeviceActivity? = nil) {
        self.id = id
        self.observation = observation
        self.isHistoricalReview = isHistoricalReview
        self.activity = activity
        switch match {
        case .nearby:
            (candidateEntryIDs, needsConfirmation, conflictingEvidence, matchedEntryID) = ([], false, false, nil)
        case .matched(let entryID):
            (candidateEntryIDs, needsConfirmation, conflictingEvidence, matchedEntryID) = ([], false, false, entryID)
        case let .needsConfirmation(_, ids, reason):
            (candidateEntryIDs, needsConfirmation, conflictingEvidence, matchedEntryID) = (ids, true, reason == .conflictingEvidence, nil)
        }
    }
}

@MainActor
final class DeviceManagementModel: ObservableObject {
    static let shared = DeviceManagementModel()
    @Published private(set) var controlSnapshot: ControlSnapshot?
    @Published private(set) var incomingSockets = Set<SocketObservation>()
    @Published private(set) var incomingDisplay: IncomingDisplay?
    private(set) var mountsComplete = false
    @Published private(set) var mountedLinks: [URL]?
    private let controlReader = ControlObserver()
    @Published var opening = Set<UUID>()
    @Published var providers: [LinkContribution] = []
    private(set) var networkEpoch: UInt64 = 0
    private(set) var sampleGeneration: UInt64 = 0
    @Published private(set) var sampledAt: Date?
    private var sampleID = UUID()
    private var sampleExpiry: Task<Void, Never>?
    private var eventRefresh: Task<Void, Never>?
    private var reachabilityBoundary = Date.distantPast
    private var interruptions: [ReachabilityEndpoint: Int] = [:]
    private(set) var sleeping = false

    func invalidateEnvironment(sleep: Bool = false, preserveControlBoundary: Bool = false) {
        networkEpoch &+= 1
        reachabilityBoundary = Date()
        sleeping = sleep
        reachabilityEvidence.removeAll()
        interruptions.removeAll()
        sessions.removeAll()
        clearInteractions(resetControl: !preserveControlBoundary)
        restartReachabilityMonitor()
        if !sleep && reachabilityScope != nil { requestSystemRefresh() }
    }

    func requestSystemRefresh() {
        eventRefresh?.cancel()
        eventRefresh = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(450)) } catch { return }
            guard let self, !self.sleeping else { return }
            await self.refreshInteractions()
        }
    }

    private var visibilityID = UUID()
    private let sessionStorage: StorageEnvironment?
    @Published private(set) var terminalSessions: [DeviceSSHSession] = []

    func watchTerminalSessions() async {
        guard let sessionStorage else { return }
        for await found in DeviceSSHSession.changes(in: sessionStorage) {
            guard !Task.isCancelled else { return }
            if terminalSessions != found { terminalSessions = found }
        }
    }

    func setLink(_ value: LinkOptions?, method: LinkMethod, profileID: UUID) throws {
        try mutate { try $0.setLinkOptions(value, method: method, profileID: profileID) }
    }

    func addCustomDevice(name: String, methods: Set<String>) throws -> UUID {
        try mutate { try $0.addCustomDevice(name: name, methods: methods) }
    }

    func toggleSuggestion(_ method: LinkMethod, for owner: UUID) throws {
        try mutate { try $0.toggleSuggestion(method, for: owner) }
    }

    func bindSidecar(_ display: AirPlayDisplay, to owner: UUID) throws {
        guard display.active, display.markedSidecar, airPlay.displays?.filter({ $0.id == display.id }) == [display],
              let profile = profiles.first(where: { $0.id == owner }),
              !profiles.contains(where: { $0.instances(.sidecar).contains { $0.options.displayID == display.id } })
        else { throw DeviceDirectoryError.staleConfirmation }
        let original = profile.instances(.sidecar).first
        var value = original?.options ?? LinkOptions()
        guard value.displayID == nil else { throw DeviceDirectoryError.staleConfirmation }
        value.displayID = display.id
        try changeInstance(value, method: .sidecar, owner: owner, replacing: original)
    }

    func bindVolume(_ url: URL, to owner: UUID) throws {
        guard ConnectionSuggestions.unclaimed(mountedLinks ?? [], profiles: profiles).contains(url),
              let method = LinkMethod.allCases.first(where: { $0.mountable && $0.scheme == url.scheme }),
              let raw = url.absoluteString.removingPercentEncoding else { throw DeviceDirectoryError.staleConfirmation }
        try changeInstance(.init(address: raw), method: method, owner: owner, replacing: nil)
    }

    func changeInstance(_ value: LinkOptions?, method: LinkMethod, owner: UUID, replacing original: ConfiguredLink?) throws {
        let provider = providers.first { $0.definition.methodID == method.id }
        try mutate { try $0.changeInstance(value, method: method, owner: owner, replacing: original, provider: provider) }
    }

    func refreshInteractions() async {
        guard !sleeping else { return }
        let id = UUID()
        sampleID = id
        let mounts = await LinkDestination.mountedSources()
        guard !Task.isCancelled, id == sampleID else { return }
        applyMounts(mounts?.sources, complete: mounts?.complete == true)
        let (snapshot, sockets) = await controlReader.sample(known: Set(profiles.compactMap(\.controlPeer)))
        guard !Task.isCancelled, id == sampleID else { return }
        applyInteractions(snapshot, sockets: sockets)
    }

    func applyMounts(_ mounts: [URL]?, complete: Bool = true) {
        mountsComplete = complete
        sampleGeneration &+= 1
        sampledAt = Date()
        sampleExpiry?.cancel()
        let generation = sampleGeneration
        sampleExpiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(20)) } catch { return }
            guard let self, self.sampleGeneration == generation else { return }
            self.mountedLinks = nil
            self.applyInteractions(nil, sockets: [])
        }
        if mounts != mountedLinks { mountedLinks = mounts }
    }

    func applyInteractions(_ snapshot: ControlSnapshot?, sockets: Set<SocketObservation>) {
        if let snapshot, snapshot.peers != controlSnapshot?.peers, profiles.contains(where: { $0.controlPeer != nil }) {
            do { try mutate { try $0.recordControl(snapshot) } }
            catch { storageError = error.localizedDescription }
        }
        if snapshot?.peers != controlSnapshot?.peers || snapshot?.confirmedLocalHost != controlSnapshot?.confirmedLocalHost {
            controlSnapshot = snapshot
        }
        if sockets != incomingSockets { incomingSockets = sockets }
        if let current = incomingDisplay, !sockets.contains(current.token) {
            incomingDisplay = nil
        }
    }

    func confirmIncoming(_ token: SocketObservation, for entry: DeviceServiceEntry, content: IncomingDisplay.Content) throws {
        guard incomingCandidate == token, entries.contains(entry), entry.observation.kind == .airplay,
              airPlay.sessions[entry.id] == nil else { throw DeviceDirectoryError.staleConfirmation }
        incomingDisplay = .init(token: token, entryID: entry.id, owner: entry.deviceID, content: content, confirmedAt: .now)
        airPlay.record(content == .screen ? .receivingScreen : .receivingWindow, id: entry.id)
    }

    func forgetIncoming() {
        incomingDisplay = nil
    }

    func watchInteractions(visible: Bool) async {
        let token = UUID()
        visibilityID = token
        defer {
            if token == visibilityID {
                sampleID = UUID()
                eventRefresh?.cancel()
                sampleExpiry?.cancel()
                mountedLinks = nil
                applyInteractions(nil, sockets: [])
            }
        }
        guard visible else { return }
        while !Task.isCancelled, visibilityID == token {
            if !profiles.isEmpty { await refreshInteractions() }
            let interval: Duration = if case .profile = reachabilityScope { .seconds(5) } else { .seconds(10) }
            do { try await Task.sleep(for: interval) } catch { return }
        }
    }

    func clearInteractions(resetControl: Bool = true) {
        mountedLinks = nil
        sampleExpiry?.cancel()
        eventRefresh?.cancel()
        sampleID = UUID()
        applyInteractions(nil, sockets: [])
        guard resetControl else { return }
        let now = Date()
        Task { await controlReader.reset(at: now) }
    }

    func setControlPeer(_ peer: String?, for id: UUID) throws {
        guard let profile = profiles.first(where: { $0.id == id }),
              peer == nil || (peer == singleUnassignedPeer && profile.controlPeer == nil)
        else { throw DeviceDirectoryError.staleConfirmation }
        try mutate { try $0.setContinuity(id, peer: peer, handoff: profile.handoffSupported, explicitLinkChange: true) }
    }

    func setHandoff(_ enabled: Bool, for id: UUID) throws {
        guard let profile = profiles.first(where: { $0.id == id }) else { throw DeviceDirectoryError.deviceNotFound }
        try mutate { try $0.setContinuity(id, peer: profile.controlPeer, handoff: enabled) }
    }

    lazy var airPlay = AirPlayMonitor(model: self)

    func updateAirPlay(_ entry: DeviceServiceEntry, record: AirPlayRecord) throws {
        guard var value = directory else { throw DeviceDirectoryError.invalidDirectory }
        try value.updateAirPlay(entry, record)
        directory = value
    }

    private struct SSHRecheck {
        let entryID: UUID
        let observation: DeviceObservation
        let token = UUID()
    }

    private struct ReachabilityEndpoint: Hashable, Sendable {
        let host: String
        let port: Int

        init?(_ observation: DeviceObservation) {
            guard let address = observation.host, let host = try? DeviceDiscovery.sshHost(address),
                  let port = observation.port, (1...65535).contains(port) else { return nil }
            self.host = host
            self.port = port
        }
    }

    private struct ReachabilityTarget: Equatable {
        let endpoint: ReachabilityEndpoint
        let kind: DeviceServiceKind
        let identity: Set<DeviceIdentityEvidence>

        init?(_ observation: DeviceObservation) {
            guard let endpoint = ReachabilityEndpoint(observation) else { return nil }
            self.endpoint = endpoint
            self.kind = observation.kind
            self.identity = Set(observation.evidence)
        }
    }

    private struct ReachabilityEvidence {
        let target: ReachabilityTarget
        let result: DeviceReachabilityResult
    }

    private struct ReachabilityCheck: Sendable {
        let endpoint: ReachabilityEndpoint
        let result: DeviceReachabilityResult
        let sshObservations: [UUID: DeviceObservation]
    }

    @Published private var directory: DeviceDirectory?
    @Published private var nearby: [DeviceCandidate] = []
    @Published private(set) var matchedEntryIDs: Set<UUID> = []
    @Published private(set) var scanState: DeviceScanState = .idle
    @Published private(set) var issues: [String] = []
    @Published private(set) var storageError: String?
    @Published private(set) var isCheckingSSH = false
    @Published private(set) var isCheckingReachability = false
    @Published private var latestActivities: [UUID: DeviceActivity] = [:]
    @Published private var sshRechecks: [UUID: UUID] = [:]
    @Published private var sessions: [UUID: DeviceConnectionSession] = [:]
    @Published private var reachabilityEvidence: [UUID: ReachabilityEvidence] = [:]

    var profiles: [DeviceProfile] { directory?.profiles ?? [] }
    var entries: [DeviceServiceEntry] { directory?.entries ?? [] }

    var pendingReviews: [DeviceCandidate] {
        (directory?.pendingSSHReviewMatches ?? []).compactMap { match in
            guard case let .needsConfirmation(observation, ids, _) = match else { return nil }
            let identity = ids.map { $0.uuidString }.sorted().joined(separator: "/")
            return DeviceCandidate(observation, match: match, id: "review/" + identity + "/" + observation.id, isHistoricalReview: true)
        }
    }

    var candidates: [DeviceCandidate] {
        let reviews = pendingReviews
        return nearby.filter { item in
            !reviews.contains { review in
                guard item.observation.kind == .ssh else { return false }
                let ids = Set(item.candidateEntryIDs)
                return !ids.isEmpty && ids == Set(review.candidateEntryIDs)
                    && item.observation.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
                        == review.observation.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
                    && item.observation.port == review.observation.port
            }
        }
    }

    private let scan: () async throws -> DeviceDiscoveryResult
    private let probeAddress: (String, Int) async throws -> DeviceObservation
    private let probeEntry: @MainActor @Sendable (DeviceObservation) async throws -> DeviceObservation
    private let probeReachability: @Sendable (String, Int) async -> DeviceReachabilityKind
    private let waitForReachabilityInterval: (ContinuousClock.Instant) async throws -> Void

    private static let reachabilityConcurrency = 4
    private var reachabilityScope: DeviceReachabilityScope?
    private var reachabilityMonitor: Task<Void, Never>?
    private var currentScan = UUID()
    private var scanningEntryIDs: Set<UUID> = []
    private var activeChecks = 0

    init(fileURL: URL? = nil,
         scan: @escaping () async throws -> DeviceDiscoveryResult = { try await DeviceDiscovery().scan() },
         probeAddress: @escaping (String, Int) async throws -> DeviceObservation = { try await DeviceDiscovery().probeSSH(host: $0, port: $1) },
         probeEntry: @escaping @MainActor @Sendable (DeviceObservation) async throws -> DeviceObservation = {
             try await DeviceDiscovery().probeSSH($0)
         },
         probeReachability: @escaping @Sendable (String, Int) async -> DeviceReachabilityKind = {
             await DeviceTCPCheck().run(host: $0, port: $1)
         },
         waitForReachabilityInterval: @escaping (ContinuousClock.Instant) async throws -> Void = {
             try await ContinuousClock().sleep(until: $0, tolerance: .seconds(2))
         }) {
        sessionStorage = fileURL.map { StorageEnvironment(rootDirectory: $0.deletingLastPathComponent()) }
            ?? (try? StorageEnvironment.appSupport())
        self.scan = scan
        self.probeAddress = probeAddress
        self.probeEntry = probeEntry
        self.probeReachability = probeReachability
        self.waitForReachabilityInterval = waitForReachabilityInterval
        do { directory = try DeviceDirectory(fileURL: fileURL) }
        catch { storageError = error.localizedDescription }
    }

    deinit {
        reachabilityMonitor?.cancel()
    }

    func deviceStatus(for entries: [DeviceServiceEntry], profileID: UUID? = nil, now: Date = .now) -> DeviceStatusResult {
        if let owner = profileID ?? entries.first?.deviceID, entries.allSatisfy({ $0.deviceID == owner }),
           let profile = profiles.first(where: { $0.id == owner }) {
            return snapshot(profile, entries: entries, now: now).summary
        }
        return DeviceStatusResolver.resolve(entries.map { connectionStatus(for: $0, now: now) })
    }

    func connectionStatus(for entry: DeviceServiceEntry, now: Date = .now) -> DeviceConnectionStatus {
        guard let current = entries.first(where: { $0.id == entry.id }), current.deviceID == entry.deviceID,
              !conflictedEntryIDs.contains(entry.id),
              let target = ReachabilityTarget(current.observation) else { return .unknown }
        let evidence = reachabilityEvidence[entry.id]
        let related = sessions.values.filter { $0.entryID == entry.id }
        var session = related.max { ($0.connectedAt ?? .distantPast) < ($1.connectedAt ?? .distantPast) }
        if !sleeping, current.observation.kind == .ssh,
           let live = terminalSessions.last(where: { $0.entry == current.id && $0.device == current.deviceID }) {
            var observed = DeviceConnectionSession(id: live.id, entryID: current.id)
            observed.connected(at: live.connectedAt)
            session = observed
        }
        if current.observation.kind == .airplay, let live = airPlay.sessions[current.id] {
            var observed = DeviceConnectionSession(id: live.id, entryID: current.id)
            observed.connected(at: live.observedAt)
            session = observed
        }
        if let incomingDisplay, incomingDisplay.matches(current), session == nil {
            var observed = DeviceConnectionSession(entryID: current.id)
            observed.connected(at: incomingDisplay.confirmedAt)
            session = observed
        }
        return DeviceProtocolStatusMapper.map(
            entry: current, service: evidence?.target == target ? evidence?.result : nil, session: session, now: now, since: reachabilityBoundary
        )
    }

    func reachabilityExpirationDates(for entries: [DeviceServiceEntry]) -> [Date] {
        let currentEntries = Dictionary(uniqueKeysWithValues: self.entries.map { ($0.id, $0) })
        return entries.flatMap { entry -> [Date] in
            guard let current = currentEntries[entry.id] else { return [] }
            let service = reachabilityEvidence[entry.id]?.result.at
            return [service, current.validSSHLogin?.verifiedAt, current.sshAuthenticationFailedAt].compactMap {
                $0?.addingTimeInterval(DeviceProtocolStatusMapper.lifetime)
            }
        }
    }

    // Only the owner of a live connection can confirm it. Probes and short login tests
    // never start a session, and a late notification cannot revive an ended session.
    func beginSession(for entry: DeviceServiceEntry) -> UUID? {
        guard entries.contains(entry), !conflictedEntryIDs.contains(entry.id),
              ReachabilityTarget(entry.observation) != nil else { return nil }
        let session = DeviceConnectionSession(entryID: entry.id)
        sessions[session.id] = session
        return session.id
    }

    func sessionConnected(_ id: UUID, at date: Date = .now) {
        sessions[id]?.connected(at: date)
    }

    func endSession(_ id: UUID) {
        sessions.removeValue(forKey: id)
    }

    func hasReachabilityTargets(in scope: DeviceReachabilityScope) -> Bool {
        !reachabilityTargets(in: scope).isEmpty
    }

    func monitorReachability(in scope: DeviceReachabilityScope?) {
        guard reachabilityScope != scope else { return }
        reachabilityScope = scope
        restartReachabilityMonitor()
    }

    func requestReachabilityCheck() {
        guard reachabilityScope != nil, !isCheckingReachability else { return }
        restartReachabilityMonitor()
    }

    private func restartReachabilityMonitor() {
        let previous = reachabilityMonitor
        previous?.cancel()
        guard let scope = reachabilityScope, !sleeping else { return }
        let wait = waitForReachabilityInterval
        reachabilityMonitor = Task { [weak self] in
            // Let the previous batch release its connections before starting this scope.
            await previous?.value
            let clock = ContinuousClock()
            let cadence = ProbeCadence(scope: scope)
            var round = 0
            while !Task.isCancelled, self != nil {
                let deadline = clock.now + cadence.interval
                await self?.checkReachability(in: scope, round: round)
                round &+= 1
                guard !Task.isCancelled else { return }
                let now = clock.now
                do {
                    try await wait(now < deadline ? deadline : now + cadence.interval)
                } catch {
                    return
                }
            }
        }
    }

    private func reachabilityTargets(in scope: DeviceReachabilityScope) -> [UUID: ReachabilityTarget] {
        let saved: [DeviceServiceEntry]
        switch scope {
        case .directory: saved = entries
        case .profile(let id): saved = entries.filter { $0.deviceID == id }
        }
        let conflicts = conflictedEntryIDs
        return saved.reduce(into: [UUID: ReachabilityTarget]()) { result, entry in
            // Never probe a proxy-only destination directly or start a jump host from the timer.
            guard entry.sshLogin?.usesProxy != true else { return }
            if !conflicts.contains(entry.id) || entry.observation.kind == .ssh {
                result[entry.id] = ReachabilityTarget(entry.observation)
            }
        }
    }

    func checkReachability(in scope: DeviceReachabilityScope = .directory, round: Int = 0) async {
        let epoch = networkEpoch
        guard !sleeping else { return }
        guard !Task.isCancelled, !isCheckingReachability else { return }
        var targets = reachabilityTargets(in: scope).filter {
            ProbeCadence(scope: scope).due(round: round, failures: interruptions[$0.value.endpoint] ?? 0)
        }
        let owners = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0.deviceID) })
        guard !targets.isEmpty else { return }
        isCheckingReachability = true
        defer { isCheckingReachability = false }

        let savedSSHEntries = entries.filter { entry in
            targets[entry.id]?.kind == .ssh && sshRechecks[entry.id] == nil
        }
        let sshEntriesByEndpoint = savedSSHEntries.reduce(into: [ReachabilityEndpoint: [DeviceServiceEntry]]()) {
            entriesByEndpoint, entry in
            if let target = targets[entry.id] {
                entriesByEndpoint[target.endpoint, default: []].append(entry)
            }
        }
        let probe = probeReachability
        // The background check uses only TCP and the server's public host keys.
        let probeSSH = probeEntry
        let check: @Sendable (ReachabilityEndpoint) async -> ReachabilityCheck = { endpoint in
            let kind = await probe(endpoint.host, endpoint.port)
            let result = DeviceReachabilityResult(kind, at: .now)
            var sshObservations: [UUID: DeviceObservation] = [:]
            if kind == .reachable, let saved = sshEntriesByEndpoint[endpoint] {
                for entry in saved where !Task.isCancelled {
                    guard let observed = try? await probeSSH(entry.observation),
                          observed.kind == .ssh, ReachabilityEndpoint(observed) == endpoint else { continue }
                    let previous = entry.observation
                    sshObservations[entry.id] = DeviceObservation(
                        kind: .ssh, name: previous.name, host: previous.host, port: previous.port,
                        model: previous.model, evidence: observed.evidence, source: previous.source,
                        observedAt: observed.observedAt, discoveryInstance: previous.discoveryInstance
                    )
                }
            }
            return ReachabilityCheck(endpoint: endpoint, result: result, sshObservations: sshObservations)
        }
        let endpoints = Set(targets.values.map(\.endpoint))
        let results = await withTaskGroup(
            of: ReachabilityCheck.self, returning: [ReachabilityEndpoint: ReachabilityCheck].self
        ) { group in
            var remaining = endpoints.makeIterator()
            for _ in 0..<Self.reachabilityConcurrency {
                if let endpoint = remaining.next() {
                    _ = group.addTaskUnlessCancelled { await check(endpoint) }
                }
            }
            var results: [ReachabilityEndpoint: ReachabilityCheck] = [:]
            while let checked = await group.next() {
                results[checked.endpoint] = checked
                if let endpoint = remaining.next() {
                    _ = group.addTaskUnlessCancelled { await check(endpoint) }
                }
            }
            return results
        }
        guard !Task.isCancelled, epoch == networkEpoch else { return }
        for (endpoint, check) in results {
            interruptions[endpoint] = check.result.kind == .unreachable ? min(6, (interruptions[endpoint] ?? 0) + 1) : 0
        }

        for saved in savedSSHEntries {
            guard let target = targets[saved.id], let observation = results[target.endpoint]?.sshObservations[saved.id],
                  sshRechecks[saved.id] == nil, let current = entries.first(where: { $0.id == saved.id }),
                  current == saved else { continue }
            do {
                var updatedDirectory = directory
                if try updatedDirectory?.recordSSHIdentityCheck(observation, for: saved.id) == true {
                    directory = updatedDirectory
                    let current = updatedDirectory?.entries.first { $0.id == saved.id }
                    targets[saved.id] = current.flatMap { ReachabilityTarget($0.observation) }
                }
            } catch {
                storageError = error.localizedDescription
            }
        }
        let currentConflicts = conflictedEntryIDs
        var updated = reachabilityEvidence
        for id in currentConflicts { updated.removeValue(forKey: id) }
        for entry in entries where !currentConflicts.contains(entry.id) {
            guard owners[entry.id] == entry.deviceID, let target = targets[entry.id], target == ReachabilityTarget(entry.observation),
                  let check = results[target.endpoint] else { continue }
            let result = DeviceProtocolStatusMapper.serviceCheck(
                for: entry, tcp: check.result, ssh: check.sshObservations[entry.id]
            )
            // An open port supersedes a prior refusal but provides no new proof of SSH identity.
            if target.kind == .ssh, check.result.kind == .reachable, result.kind == .unknown {
                if let previous = updated[entry.id]?.result, previous.kind == .unreachable,
                   let at = check.result.at, at >= (previous.at ?? .distantPast) {
                    updated.removeValue(forKey: entry.id)
                }
                continue
            }
            guard let at = result.at, at >= (updated[entry.id]?.result.at ?? .distantPast) else { continue }
            if target.kind == .ssh, result.kind == .unreachable,
               let reply = entry.validSSHLogin?.verifiedAt ?? entry.sshAuthenticationFailedAt, at >= reply {
                do {
                    try mutate { try $0.invalidateSSHLogin(for: entry) }
                } catch {
                    storageError = error.localizedDescription
                }
            }
            updated[entry.id] = ReachabilityEvidence(target: target, result: result)
        }
        reachabilityEvidence = updated
        discardConflictedSessions()
    }

    private var conflictedEntryIDs: Set<UUID> {
        Set((pendingReviews + nearby.filter(\.conflictingEvidence)).flatMap(\.candidateEntryIDs))
    }

    func activity(for entries: [DeviceServiceEntry]) -> DeviceActivity {
        guard !entries.isEmpty else { return DeviceActivity(.noAddresses) }
        let ids = Set(entries.map(\.id))
        let pendingConflict = pendingReviews.filter { !ids.isDisjoint(with: $0.candidateEntryIDs) }
            .map(\.observation.observedAt).max()
        if let conflict = pendingConflict {
            return DeviceActivity(.needsReview, at: conflict)
        }
        if ids.contains(where: { sshRechecks[$0] != nil })
            || (scanState == .scanning && !ids.isDisjoint(with: scanningEntryIDs)) {
            return DeviceActivity(.checking)
        }
        let results = entries.map { entry in
            let latest = latestActivities[entry.id] ?? DeviceActivity(.unchecked)
            let reviewAt = nearby.filter {
                $0.candidateEntryIDs.contains(entry.id) && !$0.isUnverifiedSSHEntry(entry.id, at: entry.observation)
            }
                .map(\.observation.observedAt).max()
            if let reviewAt, reviewAt >= (latest.at ?? .distantPast) {
                return DeviceActivity(.needsReview, at: reviewAt)
            }
            return latest
        }
        return results.max { $0.hasLowerPriority(than: $1) } ?? DeviceActivity(.unchecked)
    }

    func discoverConnections() async throws -> [DeviceCandidate] {
        try Task.checkCancellation()
        let result = try await scan()
        try Task.checkCancellation()
        guard let directory else { throw DeviceDirectoryError.invalidDirectory }
        return DeviceDirectory.coalesced(result.observations).map { observation in
            DeviceCandidate(
                observation, match: directory.match(observation),
                activity: DeviceActivity(.seen, at: observation.observedAt)
            )
        }
    }

    func refresh() async {
        guard !Task.isCancelled else { return }
        let token = UUID()
        currentScan = token
        let entryIDs = Set(entries.filter(\.isBonjourDiscoverable).map(\.id))
        scanningEntryIDs = entryIDs
        scanState = .scanning
        issues = []
        matchedEntryIDs = []
        nearby = []
        do {
            let result = try await scan()
            try Task.checkCancellation()
            guard token == currentScan else { return }
            issues = result.issues
            let observedAt = discoveryObservationTimes(result.observations)
            let matches = try mutate { try $0.ingest(result.observations) }
            var unresolvedEntryIDs: Set<UUID> = []
            for match in matches {
                switch match {
                case .matched(let id):
                    matchedEntryIDs.insert(id)
                    record(DeviceActivity(.seen, at: observedAt[id] ?? Date()), for: id)
                case .nearby(let observation):
                    nearby.append(DeviceCandidate(observation, match: match, activity: DeviceActivity(.seen, at: observation.observedAt)))
                case .needsConfirmation(let observation, let ids, _):
                    unresolvedEntryIDs.formUnion(ids)
                    for id in ids { record(DeviceActivity(.inconclusive, at: observation.observedAt), for: id) }
                    nearby.append(DeviceCandidate(observation, match: match, activity: DeviceActivity(.seen, at: observation.observedAt)))
                }
            }
            for id in conflictedEntryIDs { reachabilityEvidence.removeValue(forKey: id) }
            discardConflictedSessions()
            let complete = result.isComplete && issues.isEmpty
            let checkedAt = Date()
            for id in Set(entries.map(\.id)).intersection(entryIDs).subtracting(matchedEntryIDs) {
                if !unresolvedEntryIDs.contains(id) {
                    record(DeviceActivity(complete ? .notSeen : .inconclusive, at: checkedAt), for: id)
                }
            }
            scanState = complete ? .complete : .partial
        } catch {
            guard token == currentScan else { return }
            if Task.isCancelled || error is CancellationError { scanState = .idle; return }
            issues.append(error.localizedDescription)
            let checkedAt = Date()
            for id in Set(entries.map(\.id)).intersection(entryIDs) {
                record(DeviceActivity(.inconclusive, at: checkedAt), for: id)
            }
            scanState = .partial
        }
    }

    private func discoveryObservationTimes(_ observations: [DeviceObservation]) -> [UUID: Date] {
        guard let directory else { return [:] }
        var times: [UUID: Date] = [:]
        for observation in observations {
            if case let .matched(id) = directory.match(observation) {
                times[id] = max(times[id] ?? .distantPast, observation.observedAt)
            }
        }
        return times
    }

    func probeSSH(host: String, port: Int) async throws -> DeviceCandidate {
        try await checked(id: nil) { try await probeAddress(host, port) }
    }

    func probeConfiguredSSH(_ configuration: DeviceSSHResolvedConfig) async throws -> DeviceCandidate {
        try Task.checkCancellation()
        let observation = try await DeviceDiscovery().probeConfiguredSSH(configuration)
        try Task.checkCancellation()
        guard let directory else { throw DeviceDirectoryError.invalidDirectory }
        // Looking at another alias must not change a saved endpoint before the user confirms.
        return DeviceCandidate(observation, match: directory.match(observation),
                               activity: DeviceActivity(.sshVerified, at: observation.observedAt))
    }

    func prepare(_ candidate: DeviceCandidate) async throws -> DeviceCandidate {
        guard candidate.observation.kind == .ssh else { return candidate }
        try Task.checkCancellation()
        let recheck = candidate.matchedEntryID.map { SSHRecheck(entryID: $0, observation: candidate.observation) }
        if let recheck { sshRechecks[recheck.entryID] = recheck.token }
        defer {
            if let recheck, sshRechecks[recheck.entryID] == recheck.token {
                sshRechecks.removeValue(forKey: recheck.entryID)
            }
        }
        return try await checked(id: candidate.id, recheck: recheck) { try await probeEntry(candidate.observation) }
    }

    private func checked(
        id: String?, recheck: SSHRecheck? = nil, _ operation: () async throws -> DeviceObservation
    ) async throws -> DeviceCandidate {
        try Task.checkCancellation()
        activeChecks += 1
        isCheckingSSH = true
        defer { activeChecks -= 1; isCheckingSSH = activeChecks > 0 }
        let observation: DeviceObservation
        do {
            observation = try await operation()
            try Task.checkCancellation()
            guard observation.kind == .ssh, !observation.evidence.isEmpty else { throw DeviceSSHProbeError.noKeys }
        } catch {
            if let recheck {
                guard !Task.isCancelled, !(error is CancellationError), isCurrent(recheck) else {
                    throw CancellationError()
                }
                record(DeviceActivity(.sshFailed, at: Date()), for: recheck.entryID)
            }
            throw error
        }
        if let recheck, !isCurrent(recheck) { throw CancellationError() }
        guard let match = try mutate({ try $0.ingest([observation]).first }) else {
            throw DeviceDirectoryError.staleConfirmation
        }
        // Rechecking a manually entered address updates the outstanding review for that address.
        let rowID = id ?? nearby.first(where: { $0.observation.id == observation.id })?.id
        let activity = DeviceActivity(.sshVerified, at: observation.observedAt)
        let candidate = DeviceCandidate(observation, match: match, id: rowID ?? UUID().uuidString, activity: activity)
        if let matched = candidate.matchedEntryID {
            matchedEntryIDs.insert(matched)
            record(activity, for: matched)
            recordSSHResponse(observation, for: matched)
            nearby.removeAll { $0.id == rowID || $0.isUnverifiedSSHEntry(matched, at: observation) }
        } else {
            if candidate.needsConfirmation { matchedEntryIDs.subtract(candidate.candidateEntryIDs) }
            if candidate.conflictingEvidence {
                for id in candidate.candidateEntryIDs { reachabilityEvidence.removeValue(forKey: id) }
                discardConflictedSessions()
            }
            if let index = nearby.firstIndex(where: { $0.id == rowID }) {
                nearby[index] = candidate
            }
        }
        return candidate
    }

    private func isCurrent(_ recheck: SSHRecheck) -> Bool {
        guard sshRechecks[recheck.entryID] == recheck.token,
              let current = entries.first(where: { $0.id == recheck.entryID })?.observation else { return false }
        return current.host == recheck.observation.host && current.port == recheck.observation.port
            && current.discoveryInstance == recheck.observation.discoveryInstance
    }

    @discardableResult
    func save(_ candidate: DeviceCandidate, nickname: String?, sshLogin: DeviceSSHLoginRecord? = nil) throws -> UUID {
        let entry = try mutate { try $0.saveEntry(candidate.observation, nickname: nickname, sshLogin: sshLogin) }
        accepted(candidate, entryID: entry.id)
        return entry.deviceID
    }

    @discardableResult
    func associate(
        _ candidate: DeviceCandidate, with deviceID: UUID, sshLogin: DeviceSSHLoginRecord? = nil
    ) throws -> UUID {
        let id = try mutate { try $0.associate(candidate.observation, with: deviceID, sshLogin: sshLogin) }
        accepted(candidate, entryID: id)
        return deviceID
    }

    @discardableResult
    func saveConnections(
        _ candidates: [DeviceCandidate], to deviceID: UUID?, nickname: String?, sshLogin: DeviceSSHLoginRecord? = nil
    ) throws -> UUID {
        let saved = try mutate {
            try $0.saveConnections(candidates.map(\.observation), to: deviceID, nickname: nickname, sshLogin: sshLogin)
        }
        for (candidate, entry) in zip(candidates, saved.entries) {
            accepted(candidate, entryID: entry.id)
        }
        return saved.deviceID
    }

    @discardableResult
    func confirm(
        _ candidate: DeviceCandidate, replacing entryID: UUID, sshLogin: DeviceSSHLoginRecord? = nil
    ) throws -> UUID {
        guard candidate.candidateEntryIDs.contains(entryID) else { throw DeviceDirectoryError.staleConfirmation }
        if candidate.isHistoricalReview, !pendingReviews.contains(where: {
            $0.observation == candidate.observation && $0.candidateEntryIDs.contains(entryID)
        }) {
            throw DeviceDirectoryError.staleConfirmation
        }
        let deviceID = try mutate { try $0.confirm(candidate.observation, replacing: entryID, sshLogin: sshLogin) }
        accepted(candidate, entryID: entryID)
        return deviceID
    }

    func rejectAccount(_ route: SSHRoute, for entry: DeviceServiceEntry) throws {
        try mutate { try $0.rejectAccount(route, for: entry) }
    }

    func recordSSHLogin(_ login: DeviceSSHLoginRecord, for entry: DeviceServiceEntry) throws {
        guard !conflictedEntryIDs.contains(entry.id) else { throw DeviceDirectoryError.staleConfirmation }
        try mutate { try $0.recordSSHLogin(login, for: entry) }
        record(DeviceActivity(.sshVerified, at: login.verifiedAt), for: entry.id)
    }

    func invalidateSSHLogin(for entry: DeviceServiceEntry, authenticationRejected: Bool = false) throws {
        let now = Date()
        try mutate { try $0.invalidateSSHLogin(for: entry, rejectedAt: authenticationRejected ? now : nil) }
        record(DeviceActivity(.sshFailed, at: now), for: entry.id)
    }

    @discardableResult
    func move(
        entryID: UUID, from sourceID: UUID, to destination: DeviceOwnershipDestination,
        emptyPolicy: DeviceEmptyProfilePolicy? = nil
    ) throws -> UUID {
        try mutate { try $0.move(entryID: entryID, from: sourceID, to: destination, emptyPolicy: emptyPolicy) }
    }

    func deleteProfile(_ id: UUID) throws {
        let removed = Set(entries.filter { $0.deviceID == id }.map(\.id))
        try mutate { try $0.deleteProfile(id) }
        matchedEntryIDs.subtract(removed)
        for entryID in removed {
            latestActivities.removeValue(forKey: entryID)
            sshRechecks.removeValue(forKey: entryID)
        }
        nearby = nearby.compactMap { candidate in
            guard !removed.isDisjoint(with: candidate.candidateEntryIDs) else { return candidate }
            let remaining = candidate.candidateEntryIDs.filter { !removed.contains($0) }
            guard !remaining.isEmpty else { return nil }
            let match = DeviceDiscoveryMatch.needsConfirmation(
                observation: candidate.observation, candidateEntryIDs: remaining,
                reason: candidate.conflictingEvidence ? .conflictingEvidence : .insufficientEvidence
            )
            return DeviceCandidate(candidate.observation, match: match, id: candidate.id, activity: candidate.activity)
        }
    }

    func rename(_ id: UUID, nickname: String?) throws {
        try mutate { try $0.rename(id, nickname: nickname) }
    }

    func setAppearance(_ appearance: DeviceAppearance, for id: UUID) throws {
        try mutate { try $0.setAppearance(appearance, for: id) }
    }

    private func accepted(_ candidate: DeviceCandidate, entryID: UUID) {
        reachabilityEvidence.removeValue(forKey: entryID)
        // Accepting a previous fingerprint says nothing about today's network.
        guard !candidate.isHistoricalReview else {
            if let kind = latestActivities[entryID]?.kind, kind == .seen || kind == .sshVerified {
                latestActivities.removeValue(forKey: entryID)
            }
            nearby.removeAll { $0.isUnverifiedSSHEntry(entryID, at: candidate.observation) }
            return
        }
        matchedEntryIDs.insert(entryID)
        if let activity = candidate.activity {
            record(activity, for: entryID)
            if activity.kind == .sshVerified { recordSSHResponse(candidate.observation, for: entryID) }
        }
        nearby.removeAll { item in
            item.id == candidate.id || item.isUnverifiedSSHEntry(entryID, at: candidate.observation)
        }
    }

    private func recordSSHResponse(_ observation: DeviceObservation, for id: UUID) {
        guard let entry = entries.first(where: { $0.id == id }),
              !conflictedEntryIDs.contains(id), DeviceDirectory.matchesSSHIdentity(observation, of: entry),
              let target = ReachabilityTarget(entry.observation),
              observation.observedAt >= (reachabilityEvidence[id]?.result.at ?? .distantPast) else { return }
        reachabilityEvidence[id] = ReachabilityEvidence(
            target: target, result: .init(.reachable, at: observation.observedAt)
        )
    }

    private func discardConflictedSessions() {
        guard !sessions.isEmpty else { return }
        let conflicts = conflictedEntryIDs
        if !conflicts.isEmpty { sessions = sessions.filter { !conflicts.contains($0.value.entryID) } }
    }

    private func record(_ activity: DeviceActivity, for entryID: UUID) {
        guard let observedAt = activity.at,
              observedAt >= (latestActivities[entryID]?.at ?? .distantPast) else { return }
        latestActivities[entryID] = activity
    }

    private func mutate<T>(_ operation: (inout DeviceDirectory) throws -> T) throws -> T {
        guard var value = directory else { throw DeviceDirectoryError.invalidDirectory }
        let result = try operation(&value)
        let previousOwners = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0.deviceID) })
        let changedOwners = Set(value.entries.compactMap { next -> UUID? in
            guard let old = previousOwners[next.id], old != next.deviceID else { return nil }
            return next.id
        })
        if !changedOwners.isEmpty {
            reachabilityEvidence = reachabilityEvidence.filter { !changedOwners.contains($0.key) }
        }
        if !reachabilityEvidence.isEmpty {
            let targets = Dictionary(uniqueKeysWithValues: value.entries.compactMap { entry in
                ReachabilityTarget(entry.observation).map { (entry.id, $0) }
            })
            let validEvidence = reachabilityEvidence.filter { id, evidence in targets[id] == evidence.target }
            if validEvidence.count != reachabilityEvidence.count { reachabilityEvidence = validEvidence }
        }
        if !sessions.isEmpty {
            let original = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
            let valid = Set(value.entries.compactMap { current -> UUID? in
                guard let old = original[current.id], old.deviceID == current.deviceID,
                      ReachabilityTarget(old.observation) == ReachabilityTarget(current.observation)
                else { return nil }
                return current.id
            })
            sessions = sessions.filter { valid.contains($0.value.entryID) }
        }
        let needsWatch = value.profiles.isEmpty != profiles.isEmpty
        let displayBindingsChanged = value.profiles.flatMap { $0.instances(.sidecar) + $0.instances(.phone) } !=
            profiles.flatMap { $0.instances(.sidecar) + $0.instances(.phone) }
        let airPlayChanged = entries.filter { $0.observation.kind == .airplay } !=
            value.entries.filter { $0.observation.kind == .airplay }
        directory = value
        if airPlayChanged || needsWatch {
            if let incomingDisplay, !value.entries.contains(where: incomingDisplay.matches) { forgetIncoming() }
            airPlay.targetsChanged()
        }
        if displayBindingsChanged && !airPlayChanged { airPlay.refresh() }
        discardConflictedSessions()
        return result
    }
}

/// A single TCP connect with no protocol data. The queue owns the connection and continuation.
final class DeviceTCPCheck: @unchecked Sendable {
    private static let queue = DispatchQueue(label: "blocks.devices.reachability")
    private var connection: NWConnection?
    private var continuation: CheckedContinuation<DeviceReachabilityKind, Never>?
    private var cancelled = false

    func run(host: String, port: Int) async -> DeviceReachabilityKind {
        guard let rawPort = UInt16(exactly: port), rawPort != 0,
              let endpointPort = NWEndpoint.Port(rawValue: rawPort) else { return .unknown }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                Self.queue.async {
                    guard !self.cancelled else {
                        continuation.resume(returning: .unknown)
                        return
                    }
                    self.continuation = continuation
                    self.start(host: host, port: endpointPort)
                }
            }
        } onCancel: {
            Self.queue.async {
                self.cancelled = true
                self.finish(.unknown)
            }
        }
    }

    private func start(host: String, port: NWEndpoint.Port) {
        let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
        self.connection = connection
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.finish(.reachable)
            case .failed(let error):
                guard let self else { return }
                self.finish(self.result(for: error))
            case .cancelled:
                self?.finish(.unknown)
            // A waiting connection can still succeed after a path change.
            case .setup, .preparing, .waiting:
                break
            @unknown default:
                break
            }
        }
        connection.start(queue: Self.queue)
        Self.queue.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self else { return }
            self.finish(self.timeoutResult)
        }
    }

    private var timeoutResult: DeviceReachabilityKind {
        guard let connection else { return .unknown }
        switch connection.state {
        case .ready:
            return .reachable
        case .waiting(let error):
            return result(for: error)
        case .preparing where hasResolvedPath:
            return .unreachable
        default:
            return .unknown
        }
    }

    private func result(for error: NWError) -> DeviceReachabilityKind {
        switch error {
        case .posix(.ECONNREFUSED):
            return .unreachable
        case .posix(.ETIMEDOUT), .posix(.EHOSTDOWN):
            return hasResolvedPath ? .unreachable : .unknown
        default:
            return .unknown
        }
    }

    private var hasResolvedPath: Bool {
        guard let connection, let path = connection.currentPath, path.status == .satisfied else { return false }
        // A usable interface alone is insufficient for a name that may still be resolving.
        for endpoint in [path.remoteEndpoint, connection.endpoint] {
            if case .hostPort(let host, _)? = endpoint {
                switch host {
                case .ipv4, .ipv6: return true
                default: break
                }
            }
        }
        return false
    }

    private func finish(_ result: DeviceReachabilityKind) {
        guard let continuation else { return }
        self.continuation = nil
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
        continuation.resume(returning: result)
    }
}

private extension DeviceCandidate {
    func isUnverifiedSSHEntry(_ id: UUID, at checked: DeviceObservation) -> Bool {
        guard observation.kind == .ssh, checked.kind == .ssh, observation.evidence.isEmpty,
              candidateEntryIDs == [id], let host = observation.host, let checkedHost = checked.host,
              observation.port == checked.port else { return false }
        let dot = CharacterSet(charactersIn: ".")
        return host.lowercased().trimmingCharacters(in: dot) == checkedHost.lowercased().trimmingCharacters(in: dot)
    }
}
