import ColorSync
import CoreGraphics
import Foundation

/// Captured before confirmation and checked again immediately before the one
/// CoreGraphics transaction. A display number alone can be reused on reconnect.
struct AirPlayModeRoute: Equatable, Sendable {
    struct Screen: Equatable, Sendable {
        let id: CGDirectDisplayID
        let uuid: UUID
        let bounds: CGRect
        let active: Bool
        let inMirrorSet: Bool
        let mirrors: CGDirectDisplayID
    }

    let main: Screen
    let target: Screen
    let others: [Screen]
    let mode: AirPlayMode

    init?(mainID: CGDirectDisplayID, targetID: UUID, screens: [Screen]) {
        guard Set(screens.map(\.id)).count == screens.count,
              Set(screens.map(\.uuid)).count == screens.count,
              let main = screens.first(where: { $0.id == mainID }),
              let target = screens.first(where: { $0.uuid == targetID }),
              target.id != main.id, main.active, main.mirrors == kCGNullDirectDisplay else { return nil }

        let others = screens.filter { $0.id != main.id && $0.id != target.id }.sorted { $0.id < $1.id }
        guard others.allSatisfy({ !$0.inMirrorSet && $0.mirrors == kCGNullDirectDisplay }) else { return nil }
        if target.inMirrorSet && target.mirrors == main.id {
            mode = .mirror
        } else if target.active && !target.inMirrorSet && !main.inMirrorSet && target.mirrors == kCGNullDirectDisplay {
            mode = .extended
        } else {
            return nil
        }
        self.main = main
        self.target = target
        self.others = others
    }

    static func current(for displayID: UUID) -> Self? {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 1 else { return nil }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success, ids.count == Int(count) else { return nil }
        var screens: [Screen] = []
        for id in ids {
            guard let raw = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue(),
                  let uuid = UUID(uuidString: CFUUIDCreateString(nil, raw) as String) else { return nil }
            if uuid == displayID && (CGDisplayIsAlwaysInMirrorSet(id) != 0 || CGDisplayIsAsleep(id) != 0) {
                return nil
            }
            screens.append(Screen(
                id: id, uuid: uuid, bounds: CGDisplayBounds(id),
                active: CGDisplayIsActive(id) != 0 && CGDisplayIsAsleep(id) == 0,
                inMirrorSet: CGDisplayIsInMirrorSet(id) != 0, mirrors: CGDisplayMirrorsDisplay(id)
            ))
        }
        return Self(mainID: CGMainDisplayID(), targetID: displayID, screens: screens)
    }

    /// The previous position belongs to one session and one main display.
    /// If another display now occupies that space, place the target on the right.
    func extensionOrigin(previous: Self?) -> CGPoint {
        let occupied = ([main] + others).map(\.bounds)
        if let previous, previous.mode == .extended, previous.main.uuid == main.uuid,
           previous.target.uuid == target.uuid,
           occupied.allSatisfy({ $0.intersection(previous.target.bounds).isEmpty }) {
            return previous.target.bounds.origin
        }
        return CGPoint(x: occupied.map(\.maxX).max() ?? main.bounds.maxX, y: main.bounds.minY)
    }
}

struct AirPlayModeRequest: Equatable, Sendable {
    let sessionID: UUID
    let entryID: UUID
    let owner: UUID?
    let name: String
    let route: AirPlayModeRoute
    let destination: AirPlayMode

    func matches(_ session: AirPlaySession?, for entry: DeviceServiceEntry?) -> Bool {
        guard session?.id == sessionID, session?.displayID == route.target.uuid else { return false }
        guard let entry else { return owner == nil && entryID == sessionID }
        return entry.id == entryID && entry.deviceID == owner && entry.airPlay?.displayID == route.target.uuid
    }
}

/// In-memory only. Geometry and mode change during a round trip, identity must not.
struct AirPlayMirrorConsent: Equatable {
    let session: UUID
    let owner: UUID?
    let entry: UUID
    let main: UUID
    let target: UUID
    let name: String

    init(_ request: AirPlayModeRequest) {
        session = request.sessionID
        owner = request.owner
        entry = request.entryID
        main = request.route.main.uuid
        target = request.route.target.uuid
        name = request.name
    }
}

enum AirPlayModeError: Error {
    case changed, rejected, unconfirmed

    var event: AirPlayEvent.Kind {
        switch self {
        case .changed: .modeTargetChanged
        case .rejected: .modeRejected
        case .unconfirmed: .modeUnconfirmed
        }
    }
}

enum AirPlayModeControl {
    static func apply(_ request: AirPlayModeRequest, previous: AirPlayModeRoute?) throws {
        let route = request.route
        guard request.destination != .unknown, route.mode != request.destination,
              AirPlayModeRoute.current(for: route.target.uuid) == route else { throw AirPlayModeError.changed }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { throw AirPlayModeError.rejected }
        var submitted = false
        defer { if !submitted { CGCancelDisplayConfiguration(config) } }

        let source = request.destination == .mirror ? route.main.id : kCGNullDirectDisplay
        guard CGConfigureDisplayMirrorOfDisplay(config, route.target.id, source) == .success else {
            throw AirPlayModeError.rejected
        }
        if request.destination == .extended {
            let point = route.extensionOrigin(previous: previous)
            guard let x = Int32(exactly: point.x), let y = Int32(exactly: point.y),
                  CGConfigureDisplayOrigin(config, route.target.id, x, y) == .success else {
                throw AirPlayModeError.rejected
            }
        }
        try Task.checkCancellation()
        guard AirPlayModeRoute.current(for: route.target.uuid) == route else { throw AirPlayModeError.changed }
        // The configuration is consumed even when the window server rejects it.
        submitted = true
        guard CGCompleteDisplayConfiguration(config, .forSession) == .success else { throw AirPlayModeError.rejected }
    }
}

extension AirPlayMonitor {
    func standaloneDisplay(in screens: [AirPlayDisplay]?) -> AirPlayDisplay? {
        guard let screens else { return nil }
        let targets = screens.filter { $0.active && $0.markedAirPlay && !$0.markedSidecar }
        guard targets.count == 1, let target = targets.first,
              !AirPlayDisplay.normalized(target.name).isEmpty,
              screens.filter({ $0.id == target.id }).count == 1,
              !entries.contains(where: { $0.airPlay?.displayID == target.id }) else { return nil }
        return target
    }

    private func modeDisplay(_ entry: DeviceServiceEntry?, in screens: [AirPlayDisplay]?) -> AirPlayDisplay? {
        guard let entry else { return standaloneDisplay(in: screens) }
        return AirPlayDisplay.candidate(for: entry, among: entries, displays: screens ?? [])
    }

    private func modeSession(_ entry: DeviceServiceEntry?) -> AirPlaySession? {
        guard let entry else { return standaloneSession }
        return sessions[entry.id]
    }

    func modeRequest(for entry: DeviceServiceEntry?, destination: AirPlayMode) -> AirPlayModeRequest? {
        guard pending == nil, destination != .unknown,
              let session = modeSession(entry), session.mode != destination, session.mode != .unknown,
              let route = driver.modeRoute(session.displayID), route.mode == session.mode,
              let display = eligibleDisplay(entry: entry, route: route) else { return nil }
        return AirPlayModeRequest(sessionID: session.id, entryID: entry?.id ?? session.id, owner: entry?.deviceID,
                                  name: display.name, route: route, destination: destination)
    }

    func needsMirrorConfirmation(_ request: AirPlayModeRequest) -> Bool {
        request.destination == .mirror && mirrorConsent != AirPlayMirrorConsent(request)
    }

    func approveMirror(_ request: AirPlayModeRequest, entry: DeviceServiceEntry?, remember: Bool) {
        guard request.destination == .mirror, modeRequest(for: entry, destination: .mirror) == request else {
            mirrorConsent = nil
            return
        }
        mirrorConsent = remember ? AirPlayMirrorConsent(request) : nil
        perform(.changeMode(request), for: entry)
    }

    func invalidateChangedMirrorConsent() {
        guard let consent = mirrorConsent else { return }
        let entry = entries.first { $0.id == consent.entry }
        guard let live = modeSession(entry), live.id == consent.session, live.mode != .unknown,
              entry?.deviceID == consent.owner, live.displayID == consent.target,
              let display = modeDisplay(entry, in: displays), display.name == consent.name, display.markedAirPlay,
              let route = driver.modeRoute(consent.target), route.main.uuid == consent.main,
              route.target.uuid == consent.target, route.mode == live.mode else {
            mirrorConsent = nil
            return
        }
    }

    private func eligibleDisplay(entry: DeviceServiceEntry?, route: AirPlayModeRoute) -> AirPlayDisplay? {
        guard let displays, let model, !model.sleeping, model.incomingDisplay == nil,
              let display = modeDisplay(entry, in: displays), display.markedAirPlay,
              display.id == route.target.uuid, display.mode == route.mode else { return nil }
        let conflict = displays.contains {
            $0.active && $0.id != display.id && ($0.markedAirPlay || $0.markedSidecar)
        }
        let presence: SessionPresence = modeSession(entry)?.displayID == display.id ? .active : .unknown
        let decision = ConnectionPolicy.decide(.changeMode, supported: [.changeMode], session: presence,
                                               conflict: conflict || model.occupancy.blocks(.airplay))
        return decision == .allow ? display : nil
    }

    func switchMode(_ request: AirPlayModeRequest, entry: DeviceServiceEntry?) async throws {
        guard request.matches(modeSession(entry), for: entry),
              request.destination != .unknown, request.destination != request.route.mode else {
            throw AirPlayModeError.changed
        }
        // A user can disconnect, rearrange displays, or change the main screen
        // while the confirmation dialog is open. Re-observe before sharing.
        let fresh = await driver.snapshot()
        try Task.checkCancellation()
        let current = entry.flatMap { original in entries.first { $0.id == original.id } }
        guard current?.observation == entry?.observation, request.matches(modeSession(current), for: current)
        else { throw AirPlayModeError.changed }
        accept(fresh, now: .now)
        guard request.matches(modeSession(current), for: current) else { throw AirPlayModeError.changed }
        if modeSession(current)?.mode == request.destination { return }
        guard eligibleDisplay(entry: current, route: request.route)?.name == request.name,
              driver.modeRoute(request.route.target.uuid) == request.route else { throw AirPlayModeError.changed }

        if let current { record(.modeRequested, id: current.id, mode: request.destination) }
        try Task.checkCancellation()
        let prior = savedLayout?.sessionID == request.sessionID ? savedLayout?.route : nil
        try driver.applyMode(request, prior)
        savedLayout = request.destination == .mirror ? (request.sessionID, request.route) : nil

        // Submit only once. Mode and identity must both match a fresh observation.
        for attempt in 1...3 {
            try await driver.pause()
            try Task.checkCancellation()
            let observed = await driver.snapshot()
            try Task.checkCancellation()
            let display = modeDisplay(current, in: observed)
            let confirmed = display?.id == request.route.target.uuid && display?.markedAirPlay == true &&
                display?.mode == request.destination
            if confirmed || attempt == 3 {
                accept(observed, now: .now)
                guard confirmed, request.matches(modeSession(current), for: current),
                      modeSession(current)?.mode == request.destination else { throw AirPlayModeError.unconfirmed }
                return
            }
        }
    }
}
