import AppKit
import Combine
import Network

@MainActor
final class AirPlayMonitor: ObservableObject {
    var driver = AirPlayDriver()
    var ticket: AirPlayRecovery?
    var suppressed = Set<UUID>()
    private var wakeDeadline: ContinuousClock.Instant?
    var action: Task<Void, Never>?
    var disconnecting: UUID?
    var mirrorConsent: AirPlayMirrorConsent?
    var savedLayout: (sessionID: UUID, route: AirPlayModeRoute)?
    @Published var modePending: AirPlayModeRequest?
    @Published var pending: UUID?
    @Published var feedback: [UUID: AirPlayEvent.Kind] = [:]
    weak var model: DeviceManagementModel?
    private var observers = Set<AnyCancellable>()
    private var scan: Task<Void, Never>?
    private var started = false
    private var paneVisible = false
    private(set) var standaloneSession: AirPlaySession?

    func showLiveDisplays(_ visible: Bool) {
        guard visible != paneVisible else { return }
        paneVisible = visible
        if visible { refresh() }
    }
    private var sleeping = false
    private var path: NWPathMonitor?
    private var receivedPath = false
    private var unobserved: [UUID: AirPlaySession] = [:]
    private(set) var network: String?
    @Published private(set) var savingFailed = false
    private(set) var displays: [AirPlayDisplay]?
    private(set) var sessions: [UUID: AirPlaySession] = [:]
    var entries: [DeviceServiceEntry] { model?.entries.filter { $0.observation.kind == .airplay } ?? [] }

    init(model: DeviceManagementModel) { self.model = model }

    func start() {
        guard !started else { refresh(); return }
        started = true
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in self?.refresh(delay: 500) }.store(in: &observers)
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.publisher(for: NSWorkspace.sessionDidResignActiveNotification)
            .sink { [weak self] _ in
                self?.ticket = nil
                self?.cancelAction()
            }.store(in: &observers)
        workspace.publisher(for: NSWorkspace.willSleepNotification)
            .sink { [weak self] _ in self?.willSleep() }.store(in: &observers)
        workspace.publisher(for: NSWorkspace.didWakeNotification)
            .sink { [weak self] _ in self?.didWake() }.store(in: &observers)
        targetsChanged()
    }

    func willSleep() {
        guard !sleeping else { return }
        mirrorConsent = nil
        unobserved.removeAll()
        let receiving = model?.incomingDisplay != nil
        model?.invalidateEnvironment(sleep: true)
        ticket = nil
        wakeDeadline = nil
        if !receiving, pending == nil, sessions.count == 1, let (id, live) = sessions.first,
           let entry = entries.first(where: { $0.id == id }), entry.airPlay?.allowedNetwork != nil,
           network == driver.currentNetwork(), driver.present(live.displayID) == true, driver.receiverIdle() {
            ticket = AirPlayRecovery(entry: entry, session: live, network: network, suppressed: suppressed.contains(id))
        }
        cancelAction()
        sleeping = true
        scan?.cancel()
        for id in sessions.keys { record(.sleep, id: id) }
    }

    func didWake() {
        guard sleeping else { return }
        sleeping = false
        model?.invalidateEnvironment()
        if let ticket {
            // If still online at wake, a later removal could be intentional.
            if driver.present(ticket.displayID) == false {
                wakeDeadline = .now.advanced(by: .seconds(12))
            } else {
                self.ticket = nil
            }
        }
        for id in sessions.keys { record(.wake, id: id) }
        networkChanged(driver.currentNetwork())
        refresh(delay: 1800)
    }

    func networkChanged(_ new: String?) {
        guard network != new else { return }
        mirrorConsent = nil
        if let ticket { record(.recoveryStopped, id: ticket.entryID) }
        ticket = nil
        cancelAction()
        unobserved.removeAll()
        network = new
        model?.invalidateEnvironment(sleep: sleeping)
        for id in sessions.keys { record(.networkChanged, id: id) }
        refresh(delay: 800)
    }

    func record(_ kind: AirPlayEvent.Kind, id: UUID, at time: Date = .now, mode: AirPlayMode? = nil, sessionID: UUID? = nil) {
        guard let model, let entry = entries.first(where: { $0.id == id }) else { return }
        var state = entry.airPlay ?? AirPlayRecord()
        state.append(.init(kind, time: time, mode: mode, network: network, sessionID: sessionID ?? sessions[id]?.id))
        do { try model.updateAirPlay(entry, record: state) }
        catch { savingFailed = true }
    }

    func targetsChanged() {
        invalidateChangedMirrorConsent()
        ticket = nil
        cancelAction(log: false)
        suppressed.formIntersection(entries.map(\.id))
        feedback = feedback.filter { item in entries.contains { $0.id == item.key } }
        sessions = sessions.filter { id, session in
            entries.contains { $0.id == id && $0.airPlay?.displayID == session.displayID }
        }
        unobserved = unobserved.filter { id, session in
            entries.contains { $0.id == id && $0.airPlay?.displayID == session.displayID }
        }
        guard started else { return }
        if model?.profiles.isEmpty != false {
            path?.cancel()
            path = nil
            network = nil
        } else if path == nil {
            network = driver.currentNetwork()
            receivedPath = false
            let watcher = NWPathMonitor()
            watcher.pathUpdateHandler = { [weak self, weak watcher] _ in
                Task { @MainActor in
                    guard let self, let watcher, self.path === watcher else { return }
                    let next = AirPlayNetwork.current()
                    // AWDL route changes also arrive when keyboard sharing stops.
                    // Do not discard the peer disconnect event on the same network.
                    if self.receivedPath && next == self.network && !self.sleeping {
                        self.model?.invalidateEnvironment(preserveControlBoundary: true)
                    }
                    self.receivedPath = true
                    self.networkChanged(next)
                }
            }
            watcher.start(queue: DispatchQueue(label: "blocks.airplay.path"))
            path = watcher
        }
        refresh()
    }

    func beginModeChange(_ request: AirPlayModeRequest) {
        scan?.cancel()
        modePending = request
    }

    func refresh(delay: Int = 0) {
        // The active mode transaction owns the display samples until verification.
        guard modePending == nil else { return }
        scan?.cancel()
        let watchDisplays = model?.profiles.contains { $0.linkOptions?["sidecar"] != nil || $0.linkOptions?["phone"] != nil } == true
        guard !sleeping, paneVisible || !entries.isEmpty || watchDisplays else {
            displays = nil
            standaloneSession = nil
            return
        }
        scan = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(delay))
                var displays = await self?.driver.snapshot()
                if displays == nil {
                    try await Task.sleep(for: .seconds(1))
                    displays = await self?.driver.snapshot()
                }
                try Task.checkCancellation()
                self?.accept(displays, now: Date())
            } catch {}
        }
    }

    func candidate(for entry: DeviceServiceEntry) -> AirPlayDisplay? {
        AirPlayDisplay.candidate(for: entry, among: entries, displays: displays ?? [])
    }

    func bind(_ display: AirPlayDisplay?, to entry: DeviceServiceEntry, duringAction: Bool = false) throws {
        guard let model, display == nil || candidate(for: entry) == display else {
            throw DeviceDirectoryError.staleConfirmation
        }
        if !duringAction { ticket = nil; cancelAction() }
        guard let latest = entries.first(where: { $0.id == entry.id }),
              latest.deviceID == entry.deviceID, latest.observation == entry.observation,
              latest.airPlay?.displayID == entry.airPlay?.displayID else { throw DeviceDirectoryError.staleConfirmation }
        var state = latest.airPlay ?? AirPlayRecord()
        state.displayID = display?.id
        state.allowedNetwork = nil
        state.append(.init(display == nil ? .unbound : .bound, time: .now, network: network))
        try model.updateAirPlay(latest, record: state)
        unobserved[entry.id] = nil
        sessions[entry.id] = nil
        feedback[entry.id] = nil
        accept(displays, now: Date())
    }

    func accept(_ snapshot: [AirPlayDisplay]?, now: Date) {
        guard !sleeping else { return }
        model?.objectWillChange.send()
        objectWillChange.send()
        displays = snapshot
        var next: [UUID: AirPlaySession] = [:]
        for entry in entries {
            let prior = unobserved[entry.id]
            let current = AirPlaySession.resolve(previous: sessions[entry.id] ?? prior, display: candidate(for: entry),
                                                 binding: entry.airPlay?.displayID, now: now)
            next[entry.id] = current
            if let prior, let snapshot {
                if let current {
                    unobserved[entry.id] = nil
                    next[entry.id] = current
                    record(.observationRestored, id: entry.id, at: now, mode: current.mode, sessionID: current.id)
                    continue
                }
                if !snapshot.contains(where: { $0.id == prior.displayID }) {
                    unobserved[entry.id] = nil
                    record(.endedUnknown, id: entry.id, at: now, sessionID: prior.id)
                }
            }
            switch (sessions[entry.id], current) {
            case (nil, let active?):
                suppressed.remove(entry.id)
                feedback[entry.id] = nil
                record(.detected, id: entry.id, at: now, mode: active.mode, sessionID: active.id)
            case (let old?, let active?) where old.mode != active.mode:
                record(.modeChanged, id: entry.id, at: now, mode: active.mode)
            case (_?, nil):
                let removed = snapshot?.contains { $0.id == entry.airPlay?.displayID } == false
                let kind: AirPlayEvent.Kind
                if !removed {
                    unobserved[entry.id] = sessions[entry.id]
                    kind = .unreadable
                }
                else if disconnecting == entry.id { kind = .disconnected }
                else if ticket?.entryID == entry.id { kind = .wakeMissing }
                else { kind = .endedUnknown }
                record(kind, id: entry.id, at: now)
            default: break
            }
        }
        sessions = next
        // A live display can be controlled directly. It does not prove ownership
        // of a saved profile, even if both names happen to match.
        let standalone = standaloneDisplay(in: snapshot)
        let oldID = standaloneSession?.id
        standaloneSession = AirPlaySession.resolve(previous: standaloneSession, display: standalone,
                                                   binding: standalone?.id, now: now)
        invalidateChangedMirrorConsent()
        if let oldID, standaloneSession?.id != oldID { feedback[oldID] = nil }
        if let savedLayout, standaloneSession?.id != savedLayout.sessionID,
           !next.values.contains(where: { $0.id == savedLayout.sessionID }) {
            self.savedLayout = nil
        }
        guard !sleeping, let ticket, let wakeDeadline else { return }
        self.ticket = nil
        self.wakeDeadline = nil
        guard sessions[ticket.entryID] == nil else { return }
        guard ContinuousClock.now < wakeDeadline, pending == nil, sessions.isEmpty,
              !suppressed.contains(ticket.entryID), !savingFailed, driver.receiverIdle(),
              let target = entries.first(where: { $0.id == ticket.entryID }),
              ticket.allows(target, network: driver.currentNetwork(), displays: snapshot)
        else {
            record(.recoveryStopped, id: ticket.entryID)
            return
        }
        perform(.recover(mode: ticket.mode, network: ticket.network), for: target)
    }

    func setRestore(_ enabled: Bool, entry: DeviceServiceEntry) throws {
        guard let model, var state = entry.airPlay else { throw DeviceDirectoryError.staleConfirmation }
        if enabled {
            guard let session = sessions[entry.id],
                  DeviceLinkActivity.sending(entry.id, session.mode).recovery == .wakeCandidate(entry.id),
                  model.incomingDisplay == nil, let network = driver.currentNetwork(), network == self.network,
                  sessions[entry.id]?.displayID == state.displayID, state.displayID != nil,
                  AirPlayReceiver.unique(entry.observation, in: [entry.observation])
            else { throw DeviceDirectoryError.staleConfirmation }
            state.allowedNetwork = network
        } else {
            state.allowedNetwork = nil
            ticket = nil
            if pending == entry.id { cancelAction() }
        }
        guard let latest = entries.first(where: { $0.id == entry.id }),
              latest.deviceID == entry.deviceID, latest.observation == entry.observation,
              latest.airPlay?.displayID == state.displayID else { throw DeviceDirectoryError.staleConfirmation }
        state.events = latest.airPlay?.events ?? state.events
        try model.updateAirPlay(latest, record: state)
    }
}
