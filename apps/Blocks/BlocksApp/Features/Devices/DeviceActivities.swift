import AppKit
import Darwin

/// Capability tags, transport checks and current activities are independent.
enum DeviceLinkActivity: Equatable {
    enum Direction { case sending, receiving, bidirectional }
    case control
    case sending(UUID, AirPlayMode)
    case receiving(UUID, IncomingDisplay.Content)
    case ssh(UUID)

    enum Recovery: Equatable {
        case managedBySystem, managedBySender, manual, wakeCandidate(UUID)
    }

    var recovery: Recovery {
        switch self {
        case .control: .managedBySystem
        case .receiving: .managedBySender
        case .sending(let id, .mirror), .sending(let id, .extended): .wakeCandidate(id)
        case .sending(_, .unknown), .ssh: .manual
        }
    }

    var entryID: UUID? {
        switch self {
        case .control: nil
        case .sending(let id, _), .receiving(let id, _), .ssh(let id): id
        }
    }

    var direction: Direction {
        switch self {
        case .sending: .sending
        case .receiving: .receiving
        case .control, .ssh: .bidirectional
        }
    }

    var titleKey: String {
        switch self {
        case .control: "control.active"
        case .receiving(_, .screen): "receive.screen"
        case .receiving(_, .window): "receive.window"
        case .sending(_, .mirror): "send.mirror"
        case .sending(_, .extended): "send.extended"
        case .sending(_, .unknown): "send.unknown"
        case .ssh: "ssh.active"
        }
    }
}

struct IncomingDisplay: Equatable, Sendable {
    enum Content: Sendable { case screen, window }
    let token: SocketObservation
    let entryID: UUID
    let owner: UUID
    let content: Content
    let confirmedAt: Date

    func matches(_ entry: DeviceServiceEntry) -> Bool {
        entry.id == entryID && entry.deviceID == owner && entry.observation.kind == .airplay
    }
}

/// Socket state is corroboration, never evidence of a specific device or media
/// mode. No packet inspection, outbound probe, endpoint address or durable ID.
struct SocketObservation: Hashable, Sendable {
    let pid: pid_t
    let descriptor: Int32
    let remotePort: UInt16
    let generation: UInt64
    var controlEndpoint: ControlEndpoint? = nil

    static func established(pid: pid_t, localPort: UInt16? = nil) -> Set<Self>? {
        let count = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        let stride = Int32(MemoryLayout<proc_fdinfo>.stride)
        guard count > 0, count < 16_777_216 else { return nil }
        var list = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(count / stride) + 32)
        let size = list.withUnsafeMutableBytes {
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
        }
        guard size > 0, size % stride == 0, Int(size / stride) < list.count else { return nil }
        var found = Set<Self>()
        for fd in list.prefix(Int(size / stride)) where fd.proc_fdtype == PROX_FDTYPE_SOCKET {
            var socket = socket_fdinfo()
            let length = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &socket, length) == length,
                  socket.psi.soi_kind == SOCKINFO_TCP else { continue }
            let tcp = socket.psi.soi_proto.pri_tcp
            let port = UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.tcpsi_ini.insi_lport))
            guard tcp.tcpsi_state == TCPS_ESTABLISHED, localPort == nil || port == localPort else { continue }
            found.insert(.init(pid: pid, descriptor: fd.proc_fd,
                               remotePort: UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.tcpsi_ini.insi_fport)),
                               generation: tcp.tcpsi_ini.insi_gencnt,
                               controlEndpoint: localPort == nil ? ControlEndpoint(tcp.tcpsi_ini) : nil))
        }
        return found
    }

    static func canRestoreOutgoing() -> Bool {
        // Do not toggle the Control Center receiver while this Mac may itself
        // be receiving content. Unknown visibility disables automatic control.
        incoming()?.isEmpty == true
    }

    static func incoming() -> Set<Self>? {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.controlcenter")
                .first(where: { $0.executableURL?.path == "/System/Library/CoreServices/ControlCenter.app/Contents/MacOS/ControlCenter" })
        else { return nil }
        return established(pid: app.processIdentifier, localPort: 7000)
    }
}

extension DeviceManagementModel {
    func activities(for profile: DeviceProfile) -> [DeviceLinkActivity] {
        let entries = savedEntries(for: profile.id)
        var items: [DeviceLinkActivity] = []
        for entry in entries {
            if let session = airPlay.sessions[entry.id], connectionStatus(for: entry).session == .connected {
                items.append(.sending(entry.id, session.mode))
            }
            if let incomingDisplay, incomingDisplay.matches(entry) {
                items.append(.receiving(entry.id, incomingDisplay.content))
            }
        }
        if linkedControl(profile) { items.append(.control) }
        for entry in entries where entry.observation.kind == .ssh && connectionStatus(for: entry).session == .connected {
            items.append(.ssh(entry.id))
        }
        return items
    }

    var incomingCandidate: SocketObservation? {
        guard incomingDisplay == nil, incomingSockets.count == 1 else { return nil }
        return incomingSockets.first
    }
}
