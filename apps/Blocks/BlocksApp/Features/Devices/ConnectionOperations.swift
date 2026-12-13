import AppKit

struct ClientExecutor: ConnectionExecutor {
    let method: LinkMethod
    var actions: Set<LinkAction> {
        switch method {
        case .smb, .webdav, .control: [.observe, .openClient]
        case .sidecar, .phone, .rdp, .vnc, .sftp: [.openClient]
        case .agent, .provided, .airplay, .ssh: []
        }
    }

    @MainActor func open(address: String) async -> Bool {
        guard actions.contains(.openClient) else { return false }
        return await LinkDestination.open(method, address: address)
    }
}

struct LinkOccupancy {
    let airPlay: Bool
    let sidecar: Bool
    let phone: Bool

    func blocks(_ method: LinkMethod) -> Bool {
        switch method {
        case .phone: airPlay || sidecar
        case .airplay, .sidecar: phone
        default: false
        }
    }
}

enum ClientReceipt: String {
    case requested, mounted, unavailable, conflict, changed, awaitingConfirmation
}

extension DeviceManagementModel {
    var occupancy: LinkOccupancy {
        LinkOccupancy(
            airPlay: !airPlay.sessions.isEmpty || incomingDisplay != nil ||
                airPlay.displays?.contains { $0.markedAirPlay && $0.active } == true,
            sidecar: airPlay.displays?.contains { $0.markedSidecar && $0.active } == true,
            phone: false // No target-specific session API. Process lifetime is not a session.
        )
    }

    func requestOpen(_ instance: ConfiguredLink, owner: UUID, using executor: any ConnectionExecutor,
                     pause: () async throws -> Void = { try await Task.sleep(for: .seconds(1)) }) async -> ClientReceipt {
        let method = executor.method
        let epoch = networkEpoch
        func valid() -> Bool {
            !sleeping && !Task.isCancelled && networkEpoch == epoch && instance.methodID == method.id &&
                profiles.first { $0.id == owner }?.instances(method).contains(instance) == true
        }
        guard valid(), !opening.contains(instance.id) else { return .changed }
        let decision = ConnectionPolicy.decide(.openClient, supported: executor.actions,
                                               session: .unknown, conflict: occupancy.blocks(method))
        guard decision == .allow else { return .conflict }
        if method.mountable && mountState(instance, method: method) == .active { return .mounted }
        opening.insert(instance.id)
        defer { opening.remove(instance.id) }
        let accepted = await executor.open(address: instance.options.address)
        guard valid() else { return .changed }
        guard accepted else { return .unavailable }
        guard method.mountable else { return .requested }
        // Finder may wait for a password. Never open it twice or infer success from launch.
        for attempt in 0..<5 {
            if attempt > 0 { do { try await pause() } catch { return .changed } }
            guard valid() else { return .changed }
            await refreshInteractions()
            guard valid() else { return .changed }
            if mountState(instance, method: method) == .active { return .mounted }
        }
        return .awaitingConfirmation
    }
}
