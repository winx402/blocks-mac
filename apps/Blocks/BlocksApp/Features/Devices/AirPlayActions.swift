import AppKit

struct AirPlayDriver {
    var modeRoute: (UUID) -> AirPlayModeRoute? = AirPlayModeRoute.current
    var applyMode: (AirPlayModeRequest, AirPlayModeRoute?) throws -> Void = AirPlayModeControl.apply
    var snapshot: () async -> [AirPlayDisplay]? = { await AirPlayDisplays.snapshot() }
    var permitted: () -> Bool = { AXIsProcessTrusted() }
    var available: (DeviceObservation) async -> Bool = { await AirPlayReceiver.available($0) }
    var request: (String, Bool, String?) async throws -> Void = {
        try await AirPlayControl.request(name: $0, connect: $1, requiredNetwork: $2)
    }
    var currentNetwork: () -> String? = { AirPlayNetwork.current() }
    var present: (UUID) -> Bool? = { AirPlayDisplays.present($0) }
    var receiverIdle: () -> Bool = { SocketObservation.canRestoreOutgoing() }
    var pause: () async throws -> Void = { try await Task.sleep(for: .seconds(1)) }
}

enum AirPlayAction: Equatable {
    case connect, disconnect, reconnect
    case changeMode(AirPlayModeRequest)
    case recover(mode: AirPlayMode, network: String)

    var network: String? {
        if case .recover(_, let network) = self { return network }
        return nil
    }
}

extension AirPlayMonitor {
    func cancelAction(log: Bool = true) {
        guard let id = pending else { return }
        if modePending != nil { mirrorConsent = nil }
        action?.cancel()
        action = nil
        modePending = nil
        pending = nil
        disconnecting = nil
        if log {
            feedback[id] = .cancelled
            record(.cancelled, id: id)
        } else { feedback[id] = nil }
    }

    func perform(_ command: AirPlayAction, for entry: DeviceServiceEntry?) {
        guard pending == nil else { return }
        let id: UUID
        if let entry, entries.contains(entry) {
            id = entry.id
        } else if entry == nil, case .changeMode(let request) = command, request.owner == nil,
                  request.sessionID == standaloneSession?.id {
            id = request.sessionID
        } else { return }
        if command.network == nil { ticket = nil }
        if command == .disconnect || command == .reconnect { suppressed.insert(id) }
        if case .changeMode(let request) = command {
            beginModeChange(request)
        }
        pending = id
        feedback[id] = nil
        action = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            do {
                try await execute(command, entry: entry)
            } catch {
                guard !Task.isCancelled else { return }
                let event = (error as? AirPlayModeError)?.event ?? (error as? AirPlayControlError)?.event ?? .unsupported
                feedback[id] = event
                record(event, id: id)
            }
            guard !Task.isCancelled else { return }
            let needsRefresh = modePending != nil && feedback[id] != nil
            disconnecting = nil
            modePending = nil
            pending = nil
            action = nil
            if needsRefresh { mirrorConsent = nil; refresh() }
        }
    }

    private func execute(_ command: AirPlayAction, entry: DeviceServiceEntry?) async throws {
        if case .changeMode(let request) = command {
            try await switchMode(request, entry: entry)
            return
        }
        guard let entry else { throw AirPlayControlError.ambiguous }
        let id = entry.id
        let original = sessions[id]?.mode
        let wantsDisconnect = command == .disconnect || command == .reconnect
        if wantsDisconnect { record(.disconnectRequested, id: id) }
        else { record(command.network == nil ? .connectRequested : .recoveryStarted, id: id) }
        guard driver.permitted() else { throw AirPlayControlError.denied }
        let target = entry.observation
        let names = entries.filter { AirPlayDisplay.normalized($0.observation.name) == AirPlayDisplay.normalized(target.name) }
        guard names.count == 1 else { throw AirPlayControlError.ambiguous }
        if wantsDisconnect {
            guard original != nil else { throw AirPlayControlError.ambiguous }
            try await setConnection(false, entry: entry, network: nil)
            disconnecting = nil
            if command == .disconnect { return }
            record(.connectRequested, id: id)
        }
        try await setConnection(true, entry: entry, network: command.network)
        let expected: AirPlayMode?
        if case .recover(let mode, _) = command { expected = mode } else { expected = original }
        if let expected {
            let result: AirPlayEvent.Kind = expected != .unknown && sessions[id]?.mode == expected ? .restored : .modeDiffers
            record(result, id: id, mode: sessions[id]?.mode)
            feedback[id] = result
        }
    }

    private func setConnection(_ connect: Bool, entry: DeviceServiceEntry, network: String?) async throws {
        let id = entry.id
        if let network, !driver.receiverIdle() || network != driver.currentNetwork() || network != entry.airPlay?.allowedNetwork {
            throw AirPlayControlError.cancelled
        }
        guard await driver.available(entry.observation) else { throw AirPlayControlError.unavailable }
        try Task.checkCancellation()
        guard let initial = await driver.snapshot() else { throw AirPlayControlError.unsupported }
        try Task.checkCancellation()
        accept(initial, now: .now)
        guard let current = entries.first(where: { $0.id == id }), current.deviceID == entry.deviceID,
              current.observation == entry.observation, current.airPlay?.displayID == entry.airPlay?.displayID
        else { throw AirPlayControlError.cancelled }
        let intent: LinkAction = network == nil ? (connect ? .connect : .disconnect) : .recover
        let decision = ConnectionPolicy.decide(intent, supported: [.connect, .disconnect, .recover],
            session: sessions[id] != nil ? .active : .inactive,
            conflict: connect && (model?.occupancy.blocks(.airplay) == true ||
                initial.contains { $0.markedSidecar && $0.active } || model?.incomingDisplay != nil))
        if decision == .satisfied && connect { return }
        guard decision == .allow else { throw AirPlayControlError.ambiguous }
        if connect {
            guard sessions.isEmpty, !initial.contains(where: {
                $0.id == entry.airPlay?.displayID || $0.markedAirPlay ||
                    AirPlayDisplay.normalized($0.name) == AirPlayDisplay.normalized(entry.observation.name)
            }) else { throw AirPlayControlError.ambiguous }
        } else {
            guard sessions[id] != nil else { throw AirPlayControlError.ambiguous }
        }
        if let network, network != driver.currentNetwork() || network != current.airPlay?.allowedNetwork {
            throw AirPlayControlError.cancelled
        }
        if let network, !driver.receiverIdle() || network != self.network || savingFailed { throw AirPlayControlError.cancelled }
        record(.receiverVerified, id: id)
        if !connect { disconnecting = id }
        try await driver.request(entry.observation.name, connect, network)
        try Task.checkCancellation()
        // An accepted AXPress is only a request. Never repeat a toggle while waiting.
        for attempt in 1...15 {
            try await driver.pause()
            try Task.checkCancellation()
            if attempt == 3 || attempt == 8 || attempt == 15 {
                let fresh = await driver.snapshot()
                try Task.checkCancellation()
                accept(fresh, now: .now)
            }
            if connect {
                if sessions[id] != nil { return }
                if let display = candidate(for: current), current.airPlay?.displayID == nil {
                    guard display.markedAirPlay, !initial.contains(where: { $0.id == display.id }),
                          let latest = entries.first(where: { $0.id == id }) else { throw AirPlayControlError.ambiguous }
                    try bind(display, to: latest, duringAction: true)
                    if sessions[id] != nil { return }
                }
            } else if sessions[id] == nil, displays?.contains(where: { $0.id == entry.airPlay?.displayID }) == false {
                return
            }
        }
        throw AirPlayControlError.timeout
    }
}
